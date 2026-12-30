//
//  TaoIOSThreadView.swift
//  TaoSiOS
//
//  Thread view.
//  Split out of TaoIOSContentView.swift (mechanical split, redesign step 0a-3).
//
//  Step I2 moved it from its own `.sheet(item:)` into the chat's single thread / Contact Info
//  container (design-spec §4.11): the inspector column on iPad, a large sheet on iPhone. Closing
//  therefore goes through `model.closeThread()` — the container's binding reacts to that — and no
//  longer through the environment's `dismiss`, which only ever knew about the old sheet.
//
//  Step I3 put its timeline on the redesigned bubbles (`TaoIOSMessageRow`) and replaced the
//  preference-key scroll bridge with `onScrollGeometryChange`.
//
//  Step I5 restyled the chrome to §4.11 — "Thread" over "with <name>", the centred "N Replies"
//  divider — and put the composer on the model's per-root thread state (G-05), so a thread draft now
//  survives closing and reopening the thread (**Changed** from the view-local `@State` that was lost
//  on dismiss) and editing a reply happens in **this** composer instead of the hidden main one
//  (UX-22).
//

import AVFoundation
import Combine
import CoreImage.CIFilterBuiltins
import Foundation
import PhotosUI
import Speech
import SwiftUI
import Textual
import UIKit
import UniformTypeIdentifiers
import UserNotifications

struct TaoIOSThreadView: View {
    @Bindable var model: TaoIOSModel
    let root: TaoIOSChatMessage
    /// True in the iPad inspector column, where this view's own navigation bar **merges** into the
    /// chat detail's toolbar: the principal item below is then swallowed and §4.11's "Thread /
    /// with <name>" heading disappears. The column therefore draws the heading in its content
    /// instead (the same two-placements split I2 made for Contact Info).
    var isInspectorColumn = false
    @State private var isNearBottom = true
    @State private var timelineWidth: CGFloat = 0
    @State private var highlightedMessageID: UUID?
    @Environment(\.taoScope) private var scope
    @State private var highlightTask: Task<Void, Never>?
    @State private var isScrolling = false
    /// Following the newest reply (§4.11), written on every geometry change and never observed.
    @State private var scrollState = TaoIOSThreadScrollState()
    /// Only one quick-reaction popover at a time (§4.13), as in the main timeline.
    @State private var reactingMessageID: UUID?
    @State private var selectTextTarget: TaoIOSSelectTextTarget?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static let bottomAnchorID = "ios-thread-bottom-anchor"
    /// The kept iOS near-bottom threshold.
    private static let nearBottomThreshold: CGFloat = 64

    private var replies: [TaoIOSChatMessage] {
        model.threadMessages(for: root)
    }

    private var threadRootID: String? {
        root.threadIdentifier
    }

    private var contactName: String {
        model.contact(withID: root.contactID)?.displayName ?? ""
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ZStack(alignment: .bottomTrailing) {
                    ScrollView {
                        // Eager, not lazy, like the main timeline: a lazy stack estimated the replies it
                        // had not built, a long answer came out far taller, and a scroll to an end
                        // landed where the estimates put it — mid-answer, or on an empty screen. A
                        // thread is short enough to lay out whole.
                        VStack(spacing: 0) {
                            row(root, isReply: false)

                            if replies.isEmpty {
                                // §4.11 names the glyph: `bubble.left.and.bubble.right`, the same
                                // one the Mac's `TaoThreadView` and §2.3's thread-summary row use
                                // (review round 1 — this was the narrower `bubble.left`, which §2.3
                                // reserves for "Show in chat" / "Message").
                                ContentUnavailableView(
                                    "No Replies Yet",
                                    systemImage: "bubble.left.and.bubble.right",
                                    description: Text("Replies to this message will appear here.")
                                )
                                .padding(.vertical, 24)
                            } else {
                                // §4.11: a centred "N Replies" divider between the root and the
                                // replies, so the root is visibly the thing being replied to.
                                repliesDivider(replies.count)
                            }

                            ForEach(replies) { reply in
                                row(reply, isReply: true)
                            }

                            Color.clear
                                .frame(height: 1)
                                .id(Self.bottomAnchorID)
                        }
                        .padding(.horizontal, TaoUIMetrics.space[5])
                        .padding(.vertical, TaoUIMetrics.space[6])
                        // docs/client-ui.md §4.10 "Keyboard": a tap in the replies hides the
                        // keyboard, as in the chat's timeline.
                        .background(TaoIOSEnclosingScrollView { TaoIOSKeyboardDismissal.install(on: $0) })
                    }
                    // A thread opens at its newest reply: the first layout already sits there.
                    .defaultScrollAnchor(.bottom, for: .initialOffset)
                    .background(TaoUIColor.chatBackground)
                    .scrollDismissesKeyboard(.interactively)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.width
                    } action: { width in
                        timelineWidth = width
                    }
                    // See `TaoIOSTimeline`: the visible rect spans the inset areas too, so the
                    // distance to the bottom is `contentHeight - visibleRect.maxY`.
                    .onScrollGeometryChange(for: TaoIOSScrollMetrics.self) { geometry in
                        TaoIOSScrollMetrics(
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
                            isScrolling: isScrolling
                        ), proxy: proxy)
                    }
                    .onScrollPhaseChange { _, phase in
                        let scrolling = phase != .idle
                        if scrolling != isScrolling {
                            isScrolling = scrolling
                        }
                        // The reader took the view: the bottom is no longer held for them.
                        if phase == .tracking || phase == .interacting || phase == .decelerating {
                            scrollState.follow.release()
                        }
                    }

                    if shouldShowJumpToLatestButton {
                        TaoIOSJumpButton {
                            scrollToLatest(proxy, force: true)
                        }
                        .padding(.trailing, TaoUIMetrics.space[5])
                        .padding(.bottom, TaoUIMetrics.space[5])
                        .transition(.scale(scale: 0.88).combined(with: .opacity))
                        .zIndex(10)
                    }
                }
                .onAppear {
                    if !consumeScrollTarget(proxy) {
                        scrollToLatest(proxy, force: true)
                    }
                }
                // I-MSG-03 PRESERVE, same rule as the main timeline: the follow trigger is the
                // last id only, never the whole array.
                .onChange(of: replies.last?.id) {
                    followLatestIfNeeded(proxy)
                }
                // I2 → I5 carried requirement, discharged here because I3 owns this timeline: a
                // pin on a thread **reply** opens the thread and then scrolls to the reply
                // (design-spec §4.7.4). Only this view holds the replies, so only it can.
                // §4.9.2: an opened message keeps its first line in place; a folded one shows it again.
                .onReceive(scope.longTexts.toggles) { toggle in
                    guard toggle.messageID == root.id || replies.contains(where: { $0.id == toggle.messageID }) else { return }
                    scrollState.follow.pause()
                    if !toggle.opens { DispatchQueue.main.async { proxy.scrollTo(toggle.messageID) } }
                }
                .onChange(of: model.scrollTargetMessageID) {
                    consumeScrollTarget(proxy)
                }
            }
            .taoHardScrollEdge(.top)
            // §4.10 "Placement" / §4.11: the thread's composer is its bottom bar too, so it rides
            // the keyboard and the replies scroll under it with the same soft edge as the chat.
            .taoBottomBar {
                // A thread of We is read-only once the account is out of We, like its chat.
                if TaoGroups.isGroupID(root.contactID), !model.canWrite(to: root.contactID) {
                    TaoGroupReadOnlyFooter(text: model.groupReadOnlyText(root.contactID) ?? TaoGroupText.notInGroup)
                } else if root.contactID == TaoWe.chatID, !model.canWriteToWe {
                    TaoIOSNotInWeFootnote()
                } else {
                    // No `+` (iOS threads take no attachments, kept), the mic records into **this**
                    // thread, and Esc with no edit running closes the thread (I-THR-04).
                    TaoIOSComposer(
                        model: model,
                        mode: .thread(root: root),
                        onEscape: { model.closeThread() }
                    )
                    // Risk R7, the thread's half: keyed by root, so a second thread opened into the
                    // same column never inherits the first one's field state or focus.
                    .id(root.id)
                }
            }
            .taoTopBar {
                if isInspectorColumn {
                    heading
                        .background(TaoUIColor.chatBackground)
                        .overlay(alignment: .bottom) { Divider() }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(TaoUIColor.chatBackground, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                // §4.11: title "Thread", subtitle "with <name>" — the fix for UX-49, where the
                // thread never said which chat it belonged to.
                if !isInspectorColumn {
                    ToolbarItem(placement: .principal) {
                        heading
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        model.closeThread()
                    } label: {
                        Label("Close", systemImage: "xmark")
                    }
                    .accessibilityShowsLargeContentViewer()
                }
            }
            .sheet(item: $selectTextTarget) { target in
                TaoIOSSelectTextSheet(text: target.text)
            }
            .taoIOSDemoStage("thread \(model.contact(withID: root.contactID)?.displayName ?? "")")
        }
        // §4.20: the thread is its own surface — on iPhone a sheet over the chat — so it hosts its own
        // viewer, Quick Look panel and share sheet rather than reaching the chat's, which is covered.
        .taoIOSMediaHost(model: model, contactID: root.contactID)
        .onDisappear {
            guard let threadRootID else { return }
            Task {
                await model.cancelAudioRecordingIfNeeded(for: root.contactID, threadRootMessageID: threadRootID)
            }
        }
    }

    /// The root and its replies use the same bubble as the main timeline; the thread link is
    /// suppressed here (I-BUB-05 PRESERVE) and a reply offers no thread actions (UX-22).
    private func row(_ message: TaoIOSChatMessage, isReply: Bool) -> some View {
        TaoIOSMessageRow(
            model: model,
            message: message,
            maxWidth: bubbleMaxWidth,
            showsThreadSummary: false,
            allowsThreadActions: !isReply,
            threadRoot: root,
            isHighlighted: highlightedMessageID == message.id,
            isScrolling: isScrolling,
            reactingMessageID: $reactingMessageID,
            selectText: { selectTextTarget = TaoIOSSelectTextTarget(text: $0.parsedMessage.text) }
        )
        .modifier(TaoIOSMessageTextSizeModifier())
        .id(message.id)
        .padding(.top, TaoUIMetrics.betweenGroups)
    }

    private var bubbleMaxWidth: CGFloat {
        let container = timelineWidth - 2 * TaoUIMetrics.space[5]
        guard container > 0 else { return 520 }
        return TaoUIMetrics.bubbleMaxWidth(
            container: container,
            accessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
    }

    /// §4.11's heading: "Thread" over "with <name>". In the iPhone sheet it is the navigation bar's
    /// principal item; in the iPad inspector column it is the first thing in the content, because a
    /// merged toolbar has no room for it.
    private var heading: some View {
        VStack(spacing: 0) {
            Text(String(localized: "Thread", comment: "Title of the thread view"))
                .font(.headline)
            if !contactName.isEmpty {
                Text(String(localized: "with \(contactName)", comment: "Thread subtitle naming the chat"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: isInspectorColumn ? .infinity : nil)
        .padding(.vertical, isInspectorColumn ? TaoUIMetrics.space[2] : 0)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// §4.11's centred divider. "N Replies" is one format key so the plural rule is the catalog's
    /// (§6.2); the hairlines beside it are the day capsule's own colour.
    private func repliesDivider(_ count: Int) -> some View {
        HStack(spacing: TaoUIMetrics.space[4]) {
            line
            Text(String(localized: "\(count) Replies", comment: "Thread divider above the replies"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            line
        }
        .padding(.vertical, TaoUIMetrics.space[5])
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var line: some View {
        Rectangle()
            .fill(TaoUIColor.incomingStroke)
            .frame(height: 1)
            .accessibilityHidden(true)
    }

    private var shouldShowJumpToLatestButton: Bool {
        !replies.isEmpty && !isNearBottom
    }

    private func setNearBottom(_ value: Bool) {
        guard value != isNearBottom else { return }
        withAnimation(.easeInOut(duration: 0.16)) {
            isNearBottom = value
        }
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
        scroll(proxy, to: Self.bottomAnchorID, anchor: .bottom)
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
            guard !Task.isCancelled, !isScrolling, isNearBottom else { return }
            scrollState.lastFollow = Date()
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
    }

    /// Consumes a scroll target that belongs to **this** thread's replies and leaves anything else
    /// to the main timeline. The root itself is the main timeline's target: `jumpToThreadNotice`
    /// opens this view and targets the root at once, and only the timeline can scroll-and-flash it —
    /// a consume here would also yank an already-open thread away from the reply being read.
    @discardableResult
    private func consumeScrollTarget(_ proxy: ScrollViewProxy) -> Bool {
        guard let target = model.scrollTargetMessageID else { return false }
        guard replies.contains(where: { $0.id == target }) else { return false }
        scrollState.follow.release()
        // docs/client-ui.md §4.9.2: what is looked for may be in the folded part.
        scope.longTexts.reveal(target)
        scroll(proxy, to: target, anchor: .center)
        flashHighlight(target)
        DispatchQueue.main.async {
            model.scrollTargetMessageID = nil
        }
        return true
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

    /// Every scroll is issued twice (next runloop + 50 ms), the kept rule of the main timeline.
    private func scroll<ID: Hashable>(_ proxy: ScrollViewProxy, to id: ID, anchor: UnitPoint) {
        DispatchQueue.main.async {
            proxy.scrollTo(id, anchor: anchor)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            proxy.scrollTo(id, anchor: anchor)
        }
    }
}

/// The thread's scroll bookkeeping: written on every geometry change, so a plain reference the view
/// never observes — scrolling does not re-render the thread.
private final class TaoIOSThreadScrollState {
    var follow = TaoUIBottomFollow()
    var lastFollow = Date.distantPast
    var trailingFollow: Task<Void, Never>?
}

// MARK: - Threads list (§4.7.2)

/// The chat header's Threads button (spec §4.7.2): a popover — a popover on iPhone too — of the
/// chat's threads with the newest replies, so a reply that came into an old thread is found without
/// scrolling for its root. The toolbar shows it only while the chat has a thread.
struct TaoIOSThreadsButton: View {
    var model: TaoIOSModel
    let contactID: String
    @State private var isPresented = false
    /// The row picked in the popover. Its thread opens once the popover is gone: on iPhone the
    /// thread is a sheet, which is never asked for while the popover is still being dismissed.
    @State private var picked: TaoIOSChatMessage?

    var body: some View {
        // Read here, not in the chat's toolbar: a notice repaints this button and nothing else.
        let hasNotice = model.threadReplyNoticeCount(for: contactID) > 0
        Button {
            isPresented = true
        } label: {
            Image(systemName: "bubble.left.and.bubble.right")
                .overlay(alignment: .topTrailing) {
                    if hasNotice {
                        Circle()
                            .fill(TaoUIColor.accentFill)
                            .frame(width: 8, height: 8)
                            .offset(x: 4, y: -2)
                            .accessibilityHidden(true)
                    }
                }
                .frame(minWidth: TaoUIMetrics.minHitTarget, minHeight: TaoUIMetrics.minHitTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(Self.title))
        .accessibilityValue(hasNotice ? Text(TaoIOSThreadsList.newRepliesWord) : Text(verbatim: ""))
        .accessibilityHint(Text(String(
            localized: "Lists the threads with the latest replies",
            comment: "Accessibility hint of the chat header's Threads button"
        )))
        .accessibilityShowsLargeContentViewer {
            Label(Self.title, systemImage: "bubble.left.and.bubble.right")
        }
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            TaoIOSThreadsList(model: model, contactID: contactID) { root in
                picked = root
                isPresented = false
            }
            .presentationCompactAdaptation(.popover)
            .onDisappear {
                guard let root = picked else { return }
                picked = nil
                model.jumpToThread(root)
            }
        }
        #if DEBUG
        .task {
            // `-TaoSDemoStage threads`: a screenshot has no finger to tap the button with. The
            // navigation push has to settle first, or the popover has no button to point at.
            guard TaoIOSDemoLaunchOptions.current?.stage == .threads else { return }
            try? await Task.sleep(nanoseconds: 800_000_000)
            isPresented = true
        }
        #endif
    }

    private static var title: String {
        String(localized: "Threads", comment: "Chat header button that lists the chat's latest threads")
    }
}

/// The popover of `TaoIOSThreadsButton`: at most `TaoUIThreadsList.limit` rows, newest reply first.
/// It scrolls only when it does not fit (accessibility text sizes on a small phone).
struct TaoIOSThreadsList: View {
    var model: TaoIOSModel
    let contactID: String
    let open: (TaoIOSChatMessage) -> Void

    static var newRepliesWord: String {
        String(localized: "New replies", comment: "Accessibility value of the Threads button and its rows while replies are unread")
    }

    var body: some View {
        let threads = model.recentThreads(for: contactID)
        ViewThatFits(in: .vertical) {
            list(threads)
            ScrollView {
                list(threads)
            }
        }
        .frame(width: TaoUIThreadsList.width)
    }

    private func list(_ threads: [TaoThreadActivity<TaoIOSChatMessage>]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(String(localized: "Recent Threads", comment: "Title of the chat's Threads popover"))
                .font(.headline)
                .padding(.horizontal, TaoUIMetrics.space[6])
                .padding(.top, TaoUIMetrics.space[6])
                .padding(.bottom, TaoUIMetrics.space[2])
                .accessibilityAddTraits(.isHeader)
            if threads.isEmpty {
                // The button goes with the last thread, but an open popover can outlive it.
                Text(String(localized: "No threads yet", comment: "Threads popover with nothing to list"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, TaoUIMetrics.space[6])
                    .padding(.vertical, TaoUIMetrics.space[4])
            } else {
                ForEach(Array(threads.enumerated()), id: \.element.root.id) { index, thread in
                    if index > 0 {
                        Divider()
                            .padding(.leading, TaoUIMetrics.space[6])
                    }
                    TaoIOSThreadsListRow(
                        thread: thread,
                        hasNotice: model.hasThreadReplyNotice(for: thread.root)
                    ) {
                        open(thread.root)
                    }
                }
            }
        }
        .padding(.bottom, TaoUIMetrics.space[3])
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One thread: the root's chat-row preview over "💬 3 Replies · 14:10" — the thread link's words
/// (§4.8.10), with the time of the newest reply as the chat rows show times.
private struct TaoIOSThreadsListRow: View {
    let thread: TaoThreadActivity<TaoIOSChatMessage>
    let hasNotice: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[1]) {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                HStack(spacing: TaoUIMetrics.space[1]) {
                    Image(systemName: "bubble.left.and.bubble.right")
                    Text("\(thread.replyCount) Replies", comment: "Number of replies in a thread")
                    Text(verbatim: "· \(time)")
                        .monospacedDigit()
                    if hasNotice {
                        Circle()
                            .fill(TaoUIColor.accentFill)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                    }
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(TaoUIColor.accentText)
            }
            .padding(.horizontal, TaoUIMetrics.space[6])
            .padding(.vertical, TaoUIMetrics.space[4])
            .frame(maxWidth: .infinity, minHeight: TaoUIMetrics.minHitTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityHint(Text(String(localized: "Opens the thread", comment: "Accessibility hint of a row in the Threads popover")))
    }

    /// The chat row's preview words (§4.3.1), "You: " included.
    private var title: String {
        let preview = TaoIOSChatRowPreview.resolve(isTyping: false, draft: nil, lastMessage: thread.root, isBot: false)
        let words = TaoUIThreadsList.title(preview.text)
        guard thread.root.isOutgoing else { return words }
        return String(localized: "You: \(words)", comment: "Chat row preview of my own message")
    }

    private var time: String {
        TaoUIDate.rowTimestamp(thread.latestReply.timestamp)
    }

    private var accessibilityLabel: String {
        var parts = [title, TaoUIThreadsList.replySummary(thread.replyCount), time]
        if hasNotice {
            parts.append(TaoIOSThreadsList.newRepliesWord)
        }
        return parts.joined(separator: ", ")
    }
}
