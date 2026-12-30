//
//  TaoThreadView.swift
//  TaoS
//
//  The thread panel (design-spec §4.11) — the inspector's thread mode and the detached
//  `Window("Thread")` — with the full bubble anatomy, the §4.10 composer in thread mode, and the
//  staging doors of G-27: drop, ⌘V and Edit › Paste all land in **this** thread (fixes UX-30).
//
//  Split out of ContentView.swift in 0a-3; M2 gave it the "with <name>" subtitle and the kept
//  scroll behaviour, M3 the real message rows, M5 the composer, the divider and the drops.
//

import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct ThreadWindowView: View {
    @Bindable var model: TaoClientModel
    @Environment(\.dismiss) private var dismiss
    /// This window has no pinned bar, but its bubbles can still pin: the spinner host has to exist
    /// (M2 → M3 carried requirement), and settles on its own after five seconds.
    @StateObject private var pinActivity = TaoPinActivity()
    /// Its own Quick Look host: this is a separate window, and the detail's host lives in the other
    /// one (spec §4.20; plan §3.2 M4 "one Quick Look host per detail").
    @StateObject private var quickLook = TaoQuickLookController()

    var body: some View {
        Group {
            if let threadRoot = model.detachedThreadRootMessage {
                ThreadPanel(
                    model: model,
                    root: threadRoot,
                    replies: model.threadMessages(for: threadRoot),
                    contactName: model.contacts.first { $0.id == threadRoot.contactID }?.displayName,
                    onClose: closeWindow,
                    onOpenInWindow: nil,
                    showsCloseButton: false
                )
            } else {
                ContentUnavailableView(
                    "No Thread Selected",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("Open a thread from a chat to show it here.")
                )
            }
        }
        .frame(minWidth: 380, minHeight: 520)
        // §4.11: the window is titled "Thread — <name>", so two windows of the same app are told
        // apart in Mission Control and in the Window menu.
        .navigationTitle(windowTitle)
        .environmentObject(pinActivity)
        .taoQuickLookHost(model: model, controller: quickLook)
        // §5.1.3: the Thread window gets its **own** monitor instance, handling only ⌘V (stage into
        // this window's composer) and hold ⌘R (which still records into the main selected chat).
        .background(TaoKeyboardShortcutBridge(model: model, mode: .threadWindow))
        // M-WIN-01 BUG fix: the red title-bar close button left the root behind, so Window › Thread
        // reopened a thread the user had closed. Closing the window closes the thread (§4.11).
        .onDisappear {
            model.closeDetachedThreadWindow()
        }
    }

    private var windowTitle: String {
        guard let root = model.detachedThreadRootMessage,
              let name = model.contacts.first(where: { $0.id == root.contactID })?.displayName else {
            return String(localized: "Thread", comment: "Title of the detached Thread window")
        }
        return String(
            localized: "Thread — \(name)",
            comment: "Title of the detached Thread window, naming the chat"
        )
    }

    private func closeWindow() {
        model.closeDetachedThreadWindow()
        dismiss()
    }
}

struct ThreadPanel: View {
    @Bindable var model: TaoClientModel
    let root: TaoChatMessage
    let replies: [TaoChatMessage]
    /// The chat this thread belongs to — the header's "with <name>" line (fixes UX-49).
    let contactName: String?
    let onClose: () -> Void
    let onOpenInWindow: (() -> Void)?
    /// The inspector's only door out. The **detached window** already has a title bar with a red
    /// close button two rows above it, and `.onDisappear` closes the thread with the window, so a
    /// third closing affordance there was pure duplication (final audit). Esc still closes both.
    var showsCloseButton = true
    @State private var focusRequest = 0
    @State private var isNearBottom = true
    /// Following the newest reply (§4.11), written on every geometry change and never observed.
    @State private var scrollState = TaoThreadScrollState()
    /// The thread's own list-level popover state and width measurement (§4.8.1, §4.13).
    @State private var reactingMessageID: UUID?
    /// The flash on a message a quote or a pin jumped to (§4.8.6a), as the main timeline has.
    @State private var highlightedMessageID: UUID?
    @Environment(\.taoScope) private var scope
    @State private var highlightTask: Task<Void, Never>?
    /// §5.1.6: a drop over the thread goes into this thread composer's tray.
    @State private var isDropTargeted = false
    private static let bottomAnchorID = "thread-panel-bottom-anchor"
    /// The kept near-bottom threshold of the panel (M-THR-03).
    private static let nearBottomThreshold: CGFloat = 96

    var body: some View {
        VStack(spacing: 0) {
            header

            Divider()

            // Keep scrolling and stationary chrome in disjoint rectangles: a long markdown
            // reply must never draw over the header or through the composer.
            transcript
                .clipped()

            Divider()
            // Out of We its threads stay readable, like the chat (design-spec §4.17.1).
            if TaoGroups.isGroupID(root.contactID), !model.canWrite(to: root.contactID) {
                TaoGroupReadOnlyFooter(text: model.groupReadOnlyText(root.contactID) ?? TaoGroupText.notInGroup)
            } else if TaoSharedChat.isShared(root.contactID), !model.canWrite(to: root.contactID) {
                TaoNotInWeFootnote()
            } else {
                TaoComposer(
                    model: model,
                    mode: .thread(root: root),
                    // Esc closes the thread — after cancelling an edit.
                    onEscape: onClose,
                    focusRequest: focusRequest
                )
                .id(root.id)
            }
        }
        .background(TaoUIColor.chatBackground)
        // The innermost drop target wins, so a file let go over the thread stays in the thread
        // (§5.1.6, **Changed**: these used to go to the main chat).
        .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
            model.loadDroppedFileURLs(from: providers, contactID: root.contactID) { urls in
                receiveDroppedFiles(urls)
            }
        }
        // SwiftUI routes Edit › Paste to the modifier closest to the focused view, so the chat
        // detail's own handler is not reached from here (§4.11).
        .onPasteCommand(of: [UTType.image, UTType.movie, UTType.fileURL]) { _ in
            model.stageClipboardMedia(into: .thread(root.id))
        }
        .overlay {
            // Not while editing: the drop would be refused, so it is not advertised (fix round 2).
            if isDropTargeted, !model.isThreadComposerEditing(for: root.id) {
                TaoDropTarget(title: dropTargetTitle)
            }
        }
        .onAppear {
            focusThreadComposer()
        }
        .onChange(of: root.id) {
            focusThreadComposer()
        }
    }

    // MARK: Header (§4.11)

    private var header: some View {
        HStack(spacing: TaoUIMetrics.space[3]) {
            VStack(alignment: .leading, spacing: 0) {
                Text(String(localized: "Thread", comment: "Thread panel title"))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if let contactName {
                    Text(String(
                        localized: "with \(contactName)",
                        comment: "Thread header subtitle naming the chat"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
            Spacer()
            if let onOpenInWindow {
                Button(action: onOpenInWindow) {
                    Label("Open Thread in New Window", systemImage: "rectangle.on.rectangle")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Open thread in new window")
            }
            if showsCloseButton {
                Button {
                    onClose()
                } label: {
                    Label("Close Thread", systemImage: "xmark")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Close thread")
            }
        }
        .padding(.horizontal, TaoUIMetrics.space[6])
        .padding(.vertical, TaoUIMetrics.space[2])
        .frame(minHeight: 34)
        .background(TaoUIColor.pageBackground ?? Color(nsColor: .windowBackgroundColor))
    }

    // MARK: Transcript

    /// Replies in We show their author over each run, as the timeline does (design-spec §4.17.1):
    /// a reply starts a run when the one before it has another author. Elsewhere every reply is a
    /// group of its own.
    private func position(of reply: TaoChatMessage) -> TaoUIGroupPosition {
        guard TaoSharedChat.isShared(reply.contactID),
              let index = replies.firstIndex(where: { $0.id == reply.id }), index > 0 else {
            return TaoUIGroupPosition(isFirst: true, isLast: true)
        }
        let previous = replies[index - 1]
        let sameAuthor = previous.isOutgoing == reply.isOutgoing && previous.authorAccountID == reply.authorAccountID
        return TaoUIGroupPosition(isFirst: !sameAuthor, isLast: true)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            // The bubble width comes from **this** proxy, in the same layout pass. It used to come
            // from a `@State` an `onGeometryChange` on the ScrollView wrote: opening the inspector
            // latched an intermediate column width (bubbles ~58 pt, text broken mid-word) and the
            // final width never fired again, so the panel stayed wrong for seconds until some
            // unrelated model publish forced another pass (M5 fix round 1).
            GeometryReader { geo in
                let containerWidth = geo.size.width
                ZStack(alignment: .bottomTrailing) {
                    ScrollView {
                        // Eager, not lazy, like the main timeline: a lazy stack estimated the replies it
                        // had not built, a long answer came out thousands of points taller, and a scroll
                        // to an end landed where the estimates put it — on an empty panel, or with the
                        // last reply drawn under the root. A thread is short enough to lay out whole.
                        VStack(alignment: .leading, spacing: TaoUIMetrics.betweenGroups) {
                            TaoMessageRow(
                                model: model,
                                message: root,
                                maxWidth: bubbleMaxWidth(container: containerWidth, isOutgoing: root.isOutgoing),
                                showsThreadSummary: false,
                                threadRoot: root,
                                isHighlighted: highlightedMessageID == root.id,
                                reactingMessageID: $reactingMessageID
                            )
                            .id(root.id)

                            if replies.isEmpty {
                                // Spec §4.11: the iOS wording on both platforms (Changed from
                                // the Mac's "No replies yet", M-THR-03).
                                ContentUnavailableView(
                                    "No Replies Yet",
                                    systemImage: "bubble.left.and.bubble.right",
                                    description: Text("Replies to this message will appear here.")
                                )
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 22)
                            } else {
                                replyCountDivider
                            }

                            ForEach(replies) { reply in
                                TaoMessageRow(
                                    model: model,
                                    message: reply,
                                    position: position(of: reply),
                                    maxWidth: bubbleMaxWidth(container: containerWidth, isOutgoing: reply.isOutgoing),
                                    showsThreadSummary: false,
                                    // UX-22: a reply is not a root, so the two thread items go.
                                    allowsThreadActions: false,
                                    threadRoot: root,
                                    isHighlighted: highlightedMessageID == reply.id,
                                    reactingMessageID: $reactingMessageID
                                )
                                .id(reply.id)
                            }

                            bottomAnchor
                        }
                        // §2.4 "Timeline horizontal inset": 20 on macOS, the same as the main
                        // window's. At 14 the tail of an outgoing bubble came within 7 pt of the
                        // detached window's edge (final audit).
                        .padding(.horizontal, TaoUIMetrics.space[7])
                        .padding(.vertical, TaoUIMetrics.space[6])
                    }
                    // See `TaoTimeline`: the visible rect spans the inset areas too, so the
                    // distance to the bottom is `contentHeight - visibleRect.maxY`.
                    // A thread opens at its newest reply: the first layout already sits there.
                    .defaultScrollAnchor(.bottom, for: .initialOffset)
                    .onScrollGeometryChange(for: TaoScrollMetrics.self) { geometry in
                        TaoScrollMetrics(
                            contentHeight: geometry.contentSize.height,
                            offsetY: geometry.visibleRect.minY,
                            containerHeight: geometry.visibleRect.height,
                            bottomInset: 0
                        )
                    } action: { _, new in
                        setNearBottom(new.isNearBottom(threshold: Self.nearBottomThreshold))
                        follow(scrollState.follow.step(
                            contentHeight: new.contentHeight,
                            offsetY: new.offsetY,
                            distanceToBottom: new.distanceToBottom,
                            isScrolling: scrollState.isScrolling
                        ), proxy: proxy)
                    }
                    .onScrollPhaseChange { _, phase in
                        scrollState.isScrolling = phase != .idle
                        // The reader took the view: the bottom is no longer held for them.
                        if phase == .tracking || phase == .interacting || phase == .decelerating {
                            scrollState.follow.release()
                        }
                    }

                    if shouldShowJumpToLatestButton {
                        TaoJumpButton {
                            scrollToLatest(proxy, force: true)
                        }
                        .padding(.trailing, 14)
                        .padding(.bottom, 16)
                        .transition(.scale(scale: 0.88).combined(with: .opacity))
                        .zIndex(10)
                    }
                }
            }
            .onChange(of: replies.map(\.id)) {
                followLatestIfNeeded(proxy)
            }
            .onChange(of: root.id) {
                scrollToLatest(proxy, force: true)
            }
            // §4.9.2: an opened message keeps its first line in place; a folded one shows it again.
            .onReceive(scope.longTexts.toggles) { toggle in
                guard toggle.messageID == root.id || replies.contains(where: { $0.id == toggle.messageID }) else { return }
                scrollState.follow.pause()
                if !toggle.opens { DispatchQueue.main.async { proxy.scrollTo(toggle.messageID) } }
            }
            .onChange(of: model.scrollTargetMessageID) {
                consumeScrollTarget(proxy)
            }
            .onAppear {
                scrollToLatest(proxy, force: true)
                // A pin on one of these replies opened this thread and left its target behind
                // (design-spec §4.7.4).
                consumeScrollTarget(proxy)
            }
        }
    }

    /// The centred "N Replies" rule of §4.11, between the root and its replies.
    private var replyCountDivider: some View {
        let count = replies.count
        return HStack(spacing: TaoUIMetrics.space[4]) {
            line
            Text("\(count) Replies", comment: "Thread divider above the replies")
                .font(.caption.weight(.semibold))
                .foregroundStyle(TaoUIColor.incomingSecondary)
                .fixedSize()
            line
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, TaoUIMetrics.space[1])
        .accessibilityElement(children: .combine)
    }

    private var line: some View {
        Rectangle()
            .fill(TaoUIColor.unreadBandHairline)
            .frame(height: 1)
    }

    // MARK: Drops (§5.1.6)

    private var dropTargetTitle: String {
        String(
            localized: "Drop to attach to this thread",
            comment: "Drop-target capsule over a thread"
        )
    }

    private func receiveDroppedFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        // Refused while this thread composer is editing — at the drop, not at Send (fix round 2).
        guard !model.refuseDropWhileEditing(threadRoot: root.id) else { return }
        model.stageDroppedFiles(urls, into: .thread(root.id))
    }

    // MARK: Scrolling (kept)

    private func focusThreadComposer() {
        DispatchQueue.main.async {
            focusRequest += 1
        }
    }

    /// Scrolls to a pinned (or otherwise targeted) message that belongs to **this** thread and hands
    /// the target back. Targets of other chats and of the main timeline are left alone.
    private func consumeScrollTarget(_ proxy: ScrollViewProxy) {
        guard let target = model.scrollTargetMessageID else { return }
        guard target == root.id || replies.contains(where: { $0.id == target }) else { return }
        scrollState.follow.release()
        // docs/client-ui.md §4.9.2: what is looked for may be in the folded part.
        scope.longTexts.reveal(target)
        DispatchQueue.main.async {
            proxy.scrollTo(target, anchor: .center)
            model.scrollTargetMessageID = nil
            flashHighlight(target)
        }
    }

    private func flashHighlight(_ messageID: UUID) {
        highlightTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            highlightedMessageID = messageID
        }
        highlightTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.3)) {
                highlightedMessageID = nil
            }
        }
    }

    private var shouldShowJumpToLatestButton: Bool {
        !replies.isEmpty && !isNearBottom
    }

    /// The thread column is narrow, so its bubbles use the same rule against its own width (§4.8.1).
    /// Use the actual 20 pt transcript insets, just like the main timeline.
    private func bubbleMaxWidth(container width: CGFloat, isOutgoing: Bool) -> CGFloat {
        let container = width - 2 * TaoUIMetrics.space[7]
        guard container > 0 else { return 300 }
        return TaoBubbleWidth.maxWidth(container: container, isOutgoing: isOutgoing)
    }

    private func setNearBottom(_ value: Bool) {
        guard value != isNearBottom else { return }
        withAnimation(.easeInOut(duration: 0.16)) {
            isNearBottom = value
        }
    }

    private var bottomAnchor: some View {
        Color.clear
            .frame(height: 1)
            .id(Self.bottomAnchorID)
    }

    private func followLatestIfNeeded(_ proxy: ScrollViewProxy) {
        guard let last = replies.last else {
            isNearBottom = true
            return
        }
        guard isNearBottom || last.isOutgoing else { return }
        scrollToLatest(proxy, force: true)
    }

    private func scrollToLatest(_ proxy: ScrollViewProxy, force: Bool = false) {
        if force {
            isNearBottom = true
        }
        // Held until the reader moves the view: the follow takes over while the replies at the end
        // finish their layout.
        scrollState.follow.hold()
        DispatchQueue.main.async {
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
    }

    /// One step of `TaoUIBottomFollow`: at once, or at most ten times a second — a change inside the
    /// interval is followed when it ends rather than dropped, or the view came to rest short of the end.
    private func follow(_ step: TaoUIBottomFollow.Step, proxy: ScrollViewProxy) {
        let wait: TimeInterval
        switch step {
        case .stay:
            return
        case .follow:
            wait = 0
        case .followSoon:
            wait = TaoUIBottomFollow.interval - Date().timeIntervalSince(scrollState.lastFollow)
        }
        guard wait > 0 else {
            scrollState.lastFollow = Date()
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            return
        }
        guard scrollState.trailingFollow == nil else { return }
        scrollState.trailingFollow = Task { @MainActor in
            try? await Task.sleep(for: .seconds(wait))
            scrollState.trailingFollow = nil
            guard !Task.isCancelled, !scrollState.isScrolling, isNearBottom else { return }
            scrollState.lastFollow = Date()
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
    }
}

/// The thread panel's scroll bookkeeping: written on every geometry change, so a plain reference the
/// view never observes — scrolling does not re-render the panel.
private final class TaoThreadScrollState {
    var follow = TaoUIBottomFollow()
    var isScrolling = false
    var lastFollow = Date.distantPast
    var trailingFollow: Task<Void, Never>?
}

// MARK: - Threads list (§4.7.2)

/// The chat header's Threads button (spec §4.7.2): a popover of the chat's threads with the newest
/// replies, so a reply that came into an old thread is found without scrolling for its root. The
/// toolbar shows it only while the chat has a thread.
struct TaoThreadsButton: View {
    var model: TaoClientModel
    let contactID: String
    @State private var isPresented = false

    var body: some View {
        // Read here, not in the chat's toolbar: a notice repaints this button and nothing else.
        let hasNotice = model.threadReplyNoticeCount(for: contactID) > 0
        Button {
            isPresented.toggle()
        } label: {
            Label {
                Text(Self.title)
            } icon: {
                Image(systemName: "bubble.left.and.bubble.right")
                    .overlay(alignment: .topTrailing) {
                        if hasNotice {
                            TaoThreadNoticeDot()
                        }
                    }
            }
        }
        .help("Recent threads")
        .accessibilityLabel(Text(Self.title))
        .accessibilityValue(hasNotice ? Text(TaoThreadsList.newRepliesWord) : Text(verbatim: ""))
        .accessibilityHint(Text(String(
            localized: "Lists the threads with the latest replies",
            comment: "Accessibility hint of the chat toolbar's Threads button"
        )))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            TaoThreadsList(model: model, contactID: contactID) { root in
                isPresented = false
                model.jumpToThread(root)
            }
        }
        #if DEBUG
        .task {
            // `-TaoSDemoStage threads`: a screenshot has no pointer to click the button with.
            if TaoClientLaunchEnvironment.current.demoOptions?.stage == .threads {
                isPresented = true
            }
        }
        #endif
    }

    private static var title: String {
        String(localized: "Threads", comment: "Chat toolbar button that lists the chat's latest threads")
    }
}

/// The popover of `TaoThreadsButton`: at most `TaoUIThreadsList.limit` rows, newest reply first.
struct TaoThreadsList: View {
    var model: TaoClientModel
    let contactID: String
    let open: (TaoChatMessage) -> Void

    static var newRepliesWord: String {
        String(localized: "New replies", comment: "Accessibility value of the Threads button and its rows while replies are unread")
    }

    var body: some View {
        let threads = model.recentThreads(for: contactID)
        VStack(alignment: .leading, spacing: 0) {
            Text(String(localized: "Recent Threads", comment: "Title of the chat's Threads popover"))
                .font(.headline)
                .padding(.horizontal, TaoUIMetrics.space[6])
                .padding(.top, TaoUIMetrics.space[5])
                .padding(.bottom, TaoUIMetrics.space[2])
                .accessibilityAddTraits(.isHeader)
            if threads.isEmpty {
                // The button goes with the last thread, but an open popover can outlive it.
                Text(String(localized: "No threads yet", comment: "Threads popover with nothing to list"))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, TaoUIMetrics.space[6])
                    .padding(.vertical, TaoUIMetrics.space[3])
            } else {
                ForEach(threads, id: \.root.id) { thread in
                    TaoThreadsListRow(
                        thread: thread,
                        hasNotice: model.hasThreadReplyNotice(for: thread.root)
                    ) {
                        open(thread.root)
                    }
                }
            }
        }
        .padding(.bottom, TaoUIMetrics.space[3])
        .frame(width: TaoUIThreadsList.width, alignment: .leading)
    }
}

/// One thread: the root's preview over "💬 3 Replies · 14:10" — the thread link's words (§4.8.10),
/// with the time of the newest reply as the chat rows show times.
private struct TaoThreadsListRow: View {
    let thread: TaoThreadActivity<TaoChatMessage>
    let hasNotice: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[1]) {
                Text(title)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                HStack(spacing: TaoUIMetrics.space[1]) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .overlay(alignment: .topTrailing) {
                            if hasNotice {
                                TaoThreadNoticeDot()
                            }
                        }
                    Text("\(thread.replyCount) Replies", comment: "Number of replies in a thread")
                    Text(verbatim: "· \(time)")
                        .monospacedDigit()
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(TaoUIColor.accentText)
            }
            .padding(.horizontal, TaoUIMetrics.space[4])
            .padding(.vertical, TaoUIMetrics.space[3])
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, TaoUIMetrics.space[2])
        .onHover { isHovered = $0 }
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityHint(Text(String(localized: "Opens the thread", comment: "Accessibility hint of a row in the Threads popover")))
    }

    /// The chat row's preview words (§4.3.1), "You: " included.
    private var title: String {
        let preview = TaoUIThreadsList.title(thread.root.rosterPreviewText ?? "")
        guard thread.root.isOutgoing else { return preview }
        return String(localized: "You: \(preview)", comment: "Chat row preview of my own last message")
    }

    private var time: String {
        TaoUIDate.rowTimestamp(thread.latestReply.timestamp)
    }

    private var accessibilityLabel: String {
        var parts = [title, TaoUIThreadsList.replySummary(thread.replyCount), time]
        if hasNotice {
            parts.append(TaoThreadsList.newRepliesWord)
        }
        return parts.joined(separator: ", ")
    }
}

/// The accent dot of a thread with replies nobody has read — the thread link's (§4.8.10).
private struct TaoThreadNoticeDot: View {
    var body: some View {
        Circle()
            .fill(TaoUIColor.accentFill)
            .frame(width: 7, height: 7)
            .offset(x: 4, y: -2)
            .accessibilityHidden(true)
    }
}
