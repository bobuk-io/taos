//
//  TaoIOSTimeline.swift
//  TaoSiOS
//
//  The message timeline (design-spec §4.7.6): day sections with a floating day capsule, the unread
//  band, the open position, the follow rules, the render window, the jump button and the
//  scroll-to-message highlight.
//
//  Split out of TaoIOSContentView.swift in step 0a-3; rewritten in I3. The preference-key bridge
//  (`TaoIOSScrollBottomPreferenceKey`) is gone: `onScrollGeometryChange` reports the same numbers
//  through `TaoIOSScrollMetrics`, and cannot latch onto the wrong scroll view.
//

import Foundation
import SwiftUI
import UIKit

/// One chat's messages, grouped into day sections with the unread band in place (§4.7.6).
///
/// Built once per `body` of the timeline, never inside a row: `TaoUIGrouping` is O(n) over the root
/// messages and every row reads its position out of the dictionary. The twin of `TaoTimelineLayout`.
struct TaoIOSTimelineLayout {
    let messages: [TaoIOSChatMessage]
    let sections: [TaoUIDaySection]
    let positions: [UUID: TaoUIGroupPosition]
    /// The message the "Unread Messages" band is drawn above, when this chat has one **and** it is
    /// inside the render window.
    let bandAnchor: UUID?

    init(messages: [TaoIOSChatMessage], bandAnchor: UUID?) {
        self.messages = messages
        let entries = messages.map { message in
            TaoUITimelineEntry(
                id: message.id,
                isOutgoing: message.isOutgoing,
                timestamp: message.timestamp,
                breaksGroupAfter: TaoIOSTimelineLayout.breaksGroupAfter(message),
                author: message.authorAccountID
            )
        }
        let sections = TaoUIGrouping.daySections(entries)
        self.sections = sections
        // A day capsule and the band always break a group (spec §2.5): both put a full-width row
        // between two bubbles.
        var breaks = Set(sections.compactMap { section -> UUID? in
            guard section.range.lowerBound < entries.count else { return nil }
            return entries[section.range.lowerBound].id
        })
        let anchor = messages.contains { $0.id == bandAnchor } ? bandAnchor : nil
        if let anchor {
            breaks.insert(anchor)
        }
        self.bandAnchor = anchor
        self.positions = TaoUIGrouping.positions(entries, breakBefore: breaks)
    }

    /// Reaction chips, a bot keyboard, a thread link or an origin caption under a bubble end its
    /// group (spec §2.5, §4.8.12).
    static func breaksGroupAfter(_ message: TaoIOSChatMessage) -> Bool {
        !message.reactions.isEmpty
            || !message.parsedMessage.buttons.isEmpty
            || message.threadReplyCount > 0
            || TaoUIMessageOrigin.hasCaption(message.origin)
    }

    func position(of message: TaoIOSChatMessage) -> TaoUIGroupPosition {
        positions[message.id] ?? TaoUIGroupPosition(isFirst: true, isLast: true)
    }

    func slice(_ section: TaoUIDaySection) -> ArraySlice<TaoIOSChatMessage> {
        let lower = min(section.range.lowerBound, messages.count)
        let upper = min(section.range.upperBound, messages.count)
        return messages[lower..<upper]
    }
}


private enum TaoIOSTimelineSheet: Identifiable {
    case selectText(TaoIOSSelectTextTarget)
    case ai(TaoAIRequest)

    var id: String {
        switch self {
        case .selectText(let target): "select-\(target.id)"
        case .ai(let request): "ai-\(request.id)"
        }
    }
}

struct TaoIOSTimeline: View {
    @Bindable var model: TaoIOSModel
    let contact: TaoIOSContact
    let messages: [TaoIOSChatMessage]

    init(model: TaoIOSModel, contact: TaoIOSContact, messages: [TaoIOSChatMessage]) {
        self.model = model
        self.contact = contact
        self.messages = messages
        _window = State(initialValue: TaoUIRenderWindow(messages, height: Self.estimatedHeight))
    }

    @State private var scrollPosition = ScrollPosition()
    @State private var readingViewport = TaoUIReadingViewport()
    @State private var scrollBookkeeping = TaoIOSScrollBookkeeping()
    @State private var isOpening = true
    @State private var hasSavedReadingPosition = false
    @State private var readingRestoreTask: Task<Void, Never>?
    /// The stack's own space: a row's place in the **content**, which only moves when something above
    /// it changes height — never while the view scrolls (see `rowMoved`).
    private var contentCoordinateSpace: String { "content-" + contact.id }

    /// The timeline's own width, measured once and handed to the rows as a plain value (§4.8.1);
    /// `UIScreen.main` is gone with it (I-BUB-01).
    @State private var timelineWidth: CGFloat = 0
    @State private var containerHeight: CGFloat = 0
    /// How much of the viewport the floating top stack covers (`.taoTopBar` is a `safeAreaBar`, so the
    /// content scrolls **under** it). The band's anchor has to clear it, or the opening scroll parks
    /// "Unread Messages" behind the pinned bar and the bot banner.
    @State private var topInset: CGFloat = 0
    @State private var isNearBottom = true
    /// The number of roots when the user scrolled away, so the jump button can count what arrived.
    @State private var jumpBaseline: Int?
    @State private var window: TaoUIRenderWindow
    /// The day whose inline capsule has scrolled away under the top edge (G-03, `TaoUIFloatingDay`).
    @State private var floatingDay: Date?
    /// Only one quick-reaction popover is ever presented (§4.13); iPad pointer only.
    @State private var reactingMessageID: UUID?
    @State private var highlightedMessageID: UUID?
    @Environment(\.taoScope) private var scope
    @State private var highlightTask: Task<Void, Never>?
    /// The iPad hover bar hides while the timeline is moving (§4.8.7).
    @State private var isScrolling = false
    @State private var lastGrowthFollow = Date.distantPast
    @State private var trailingFollowTask: Task<Void, Never>?
    /// The band has been on screen at least once, so "Jump to latest" means the bottom (§4.7.6).
    @State private var didReachBand = false
    /// The opening scroll to the band still has to be repeated once the viewport height is known.
    @State private var needsBandPosition = false
    @State private var pendingBandAnchor: UUID?
    /// If the band has not appeared shortly after the opening scroll, the chat opens at the bottom
    /// instead of wherever the failed scroll left it (§4.7.6 open position).
    @State private var bandFallbackTask: Task<Void, Never>?
    /// The measured height of the band row, so the scroll to the anchor **message** lands the band
    /// itself 8 pt under the floating day capsule.
    @State private var bandRowHeight: CGFloat = TaoIOSUnreadBand.estimatedRowHeight
    @State private var didOpenAtBand = false
    /// When this chat's timeline appeared: the band is created by `markChatRead` a beat later, and
    /// only a band that arrives inside this window may still claim the opening position.
    @State private var openedAt = Date()
    /// §4.14.1 item 3 — the sheet is hosted here, not in a row that can be torn down.
    @State private var activeSheet: TaoIOSTimelineSheet?
    /// §6.1: polite announcements of incoming messages, at most one per three seconds.
    @State private var lastAnnouncement = Date.distantPast
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverRunning
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if DEBUG
    /// `-TaoSDemoStage hover|reactionPopover`: the bubble whose hover bar the screenshot shows.
    @State private var stagedHoverMessageID: UUID?
    #endif

    /// The kept ids: a pin jump and the open position still address the same anchors.
    private static let bottomAnchorID = "ios-message-list-bottom-anchor"
    static let unreadBandID = "unread-band"
    /// The kept iOS near-bottom threshold (I-MSG-03).
    private static let nearBottomThreshold: CGFloat = 64
    /// Content growth follows at most ten times a second (spec §4.7.6).
    private static let growthFollowInterval: TimeInterval = 0.1
    /// "At the bottom" for content growth to follow: resting there, give or take a few points.
    private static let atBottomTolerance: CGFloat = 8
    /// How many times a scroll to the latest message follows the end at once before the rate limit.
    private static let maximumChaseSteps = 40
    /// A page more is rendered once the reader is this close to an end of what is rendered.
    private static let growthReach: CGFloat = 900
    private static let announcementInterval: TimeInterval = 3

    /// What a message is worth on screen, roughly: only the size of a render-window page depends on
    /// it (`TaoUIRenderWindow`). A 295 pt bubble at the body size wraps at about 32 characters.
    nonisolated static func estimatedHeight(_ message: TaoIOSChatMessage) -> CGFloat {
        var height: CGFloat = 52
        // A long text is folded (§4.9.2); one that is open is only taller than this.
        height += TaoLongText.isLong(message.text, columns: 32) && !message.isStreaming
            ? CGFloat(TaoLongText.foldedLines + 2) * 22
            : TaoUIRenderWindow.estimatedTextHeight(message.text, charactersPerLine: 32, lineHeight: 22)
        if message.image != nil { height += 240 }
        if message.audio != nil { height += 56 }
        if message.file != nil { height += 56 }
        return height
    }

    private var renderedRange: Range<Int> {
        window.range(in: messages, height: Self.estimatedHeight)
    }

    private var visibleMessages: [TaoIOSChatMessage] {
        Array(messages[renderedRange])
    }

    /// The floating thread-notice banner's number: replies that arrived in this chat's threads
    /// while the chat itself suppressed unread (the chat is on screen).
    private var threadNoticeCount: Int {
        model.threadReplyNoticeCount(for: contact.id)
    }

    /// Spec §2.4: 12 pt on iPhone, 16 pt on iPad.
    private var horizontalInset: CGFloat {
        UIDevice.current.userInterfaceIdiom == .pad ? TaoUIMetrics.space[6] : TaoUIMetrics.space[5]
    }

    var body: some View {
        let rendered = visibleMessages
        let layout = TaoIOSTimelineLayout(
            messages: rendered,
            bandAnchor: model.unreadSeparatorMessageID(for: contact.id)
        )
        // docs/group-chats.md §6.2: a group's changes, each before the first message stored after it
        // (the earlier ones above the render window are left out with their messages).
        let events = (contact.isGroup || contact.isWe) && !messages.isEmpty
            ? TaoGroupEvents.placement(model.groupEvents(contact.id), messages: rendered.map { ($0.id, $0.sortSequence) })
            : nil
        ScrollViewReader { proxy in
            ScrollView {
                // Eager, not lazy: a lazy stack estimated every row it had not built, and a long
                // answer built thousands of points taller than its estimate threw the reader about,
                // left empty screens where the estimates had misplaced an edge, and after a fling
                // could re-place its rows every frame for good. The render window keeps what is laid
                // out to a few screens (`TaoUIRenderWindow`).
                VStack(spacing: 0) {
                    if messages.isEmpty {
                        emptyState.padding(.horizontal, horizontalInset)
                    }

                    ForEach(layout.sections) { section in
                        // G-03: the inline capsule of each day; the one of the day being read floats
                        // over the top edge once this one has scrolled away (`floatingDay`).
                        TaoIOSDayCapsule(date: section.day)
                            .onGeometryChange(for: CGRect.self) { geometry in
                                geometry.frame(in: .named(contentCoordinateSpace))
                            } action: { frame in
                                scrollBookkeeping.capsuleFrames[section.day] = frame
                            }
                            .onDisappear {
                                scrollBookkeeping.capsuleFrames[section.day] = nil
                            }
                        ForEach(layout.slice(section), id: \.id) { message in
                            ForEach(events?.before[message.id] ?? []) { event in
                                TaoGroupEventRow(text: event.text)
                                    .padding(.horizontal, horizontalInset)
                            }
                            row(message, layout: layout)
                                .padding(.horizontal, horizontalInset)
                        }
                    }
                    ForEach(events?.trailing ?? []) { event in
                        TaoGroupEventRow(text: event.text)
                            .padding(.horizontal, horizontalInset)
                    }

                    // §2.6: the composer's `.soft` scroll edge blurs a band well above the bar
                    // itself, and the **newest** bubble used to come to rest inside it — visibly out
                    // of focus, its tail tucked under the composer (final audit). The clearance, and
                    // the stack's bottom margin with it, is the bottom anchor, so the resting position
                    // (`showBottom`) is the content's bottom edge.
                    Color.clear
                        .frame(height: 1 + TaoUIMetrics.softScrollEdgeClearance + TaoUIMetrics.space[4])
                        .id(Self.bottomAnchorID)
                }
                .background(TaoIOSEnclosingScrollView { scrollView in
                    scrollBookkeeping.scrollView = scrollView
                    // docs/client-ui.md §4.10 "Keyboard": a tap in the timeline hides the keyboard.
                    TaoIOSKeyboardDismissal.install(on: scrollView)
                })
                // Principle 1 "Familiar first": a chat shorter than the viewport is **bottom**-
                // anchored, the way every messenger the spec names lays one out — the newest message
                // just above the composer, where the eye and the thumb already are. `minHeight`
                // binds only while the content is shorter than the viewport, i.e. exactly when there
                // is nothing to scroll (final audit).
                .frame(minHeight: containerHeight > 0 ? containerHeight : nil, alignment: .bottom)
                // The scroll content's own space, so a row's frame and the scroll geometry agree even
                // while a short chat sits at the bottom of the frame above.
                .coordinateSpace(name: contentCoordinateSpace)
            }
            // A chat opens at its newest message: the scroll view's first layout already sits at the
            // bottom.
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: TaoUIReadingScrollGeometry.self) { geometry in
                TaoUIReadingScrollGeometry(
                    contentOffset: geometry.contentOffset.y,
                    topInset: geometry.contentInsets.top
                )
            } action: { _, geometry in
                readingViewport.contentOffset = geometry.contentOffset
                readingViewport.topInset = geometry.topInset
            }
            .background(TaoUIColor.chatBackground)
            // I-MSG-06 PRESERVE.
            .scrollDismissesKeyboard(.interactively)
            // I-MSG-05 PRESERVE: attached unconditionally, so the view identity never changes —
            // the empty and loading states live *inside* this scroll view for the same reason.
            .refreshable {
                await model.pollInbox(reportNoMessages: true)
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                timelineWidth = width
            }
            // `visibleRect` is the viewport **including** the inset areas the content scrolls under
            // (the top stack is a `safeAreaBar`), so `distanceToBottom` is exactly
            // `contentHeight - visibleRect.maxY` and `bottomInset` stays 0.
            .onScrollGeometryChange(for: TaoIOSScrollMetrics.self) { geometry in
                TaoIOSScrollMetrics(
                    contentHeight: geometry.contentSize.height,
                    offsetY: geometry.visibleRect.minY,
                    containerHeight: geometry.visibleRect.height,
                    bottomInset: 0
                )
            } action: { _, new in
                apply(new, proxy: proxy)
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentInsets.top
            } action: { _, new in
                guard new != topInset else { return }
                topInset = new
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentInsets.bottom
            } action: { _, new in
                scrollBookkeeping.bottomInset = new
            }
            .onScrollPhaseChange { _, phase in
                #if DEBUG
                TaoIOSScrollTrace.log("phase \(phase)")
                #endif
                if phase == .tracking || phase == .interacting || phase == .decelerating {
                    scrollBookkeeping.isHeldAtBottom = false
                }
                let scrolling = phase != .idle
                if scrolling != isScrolling {
                    isScrolling = scrolling
                }
                if !scrolling { rememberReadingPosition() }
            }
            .overlay(alignment: .top) {
                // The overlay sits inside the safe area the top stack adds: no inset of its own. The
                // fade is the capsule's alone — on the scroll view it animated whatever else changed in
                // the same pass, the content's height included, and a page laid out above the reader
                // grew in steps the scroll position could not follow.
                ZStack {
                    if let floatingDay {
                        TaoIOSDayCapsule(date: floatingDay, isFloating: true)
                            .transition(.opacity)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .animation(.easeInOut(duration: 0.16), value: floatingDay)
            }
            // §6.1: the three chat rotors. VoiceOver's rotor jumps by message id, the same id the
            // rows carry for pin and notification jumps.
            .accessibilityRotor(Text(String(
                localized: "Unread Messages",
                comment: "VoiceOver rotor and the label of the unread band"
            ))) {
                ForEach(isVoiceOverRunning ? unreadRotorEntries(layout) : [], id: \.id) { entry in
                    AccessibilityRotorEntry(Text(entry.label), id: entry.id)
                }
            }
            .accessibilityRotor(Text(String(
                localized: "Voice Messages",
                comment: "VoiceOver rotor over the voice notes of a chat"
            ))) {
                ForEach(isVoiceOverRunning ? voiceRotorEntries(rendered) : [], id: \.id) { entry in
                    AccessibilityRotorEntry(Text(entry.label), id: entry.id)
                }
            }
            .accessibilityRotor(Text(String(
                localized: "Pinned Messages",
                comment: "VoiceOver rotor over the pinned messages of a chat"
            ))) {
                ForEach(isVoiceOverRunning ? pinnedRotorEntries(rendered) : [], id: \.id) { entry in
                    AccessibilityRotorEntry(Text(entry.label), id: entry.id)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                // The thread-reply notice stacks above the jump button: the top of the chat already
                // belongs to the pinned bar, the bot banner and the toast host (§4.21).
                VStack(alignment: .trailing, spacing: TaoUIMetrics.space[3]) {
                    if threadNoticeCount > 0 {
                        TaoIOSThreadNoticeBanner(count: threadNoticeCount) {
                            model.jumpToThreadNotice(contactID: contact.id)
                        }
                        .transition(.scale(scale: 0.88).combined(with: .opacity))
                    }
                    if showsJumpButton {
                        TaoIOSJumpButton(count: jumpCount) {
                            jump(proxy, layout: layout)
                        }
                        .transition(.scale(scale: 0.88).combined(with: .opacity))
                    }
                }
                .padding(.trailing, TaoUIMetrics.space[6])
                .padding(.bottom, TaoUIMetrics.space[5])
                .zIndex(10)
                .animation(.easeInOut(duration: 0.16), value: threadNoticeCount > 0)
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .selectText(let target):
                    TaoIOSSelectTextSheet(text: target.text)
                case .ai(let request):
                    TaoAIResultSheet(request: request) { aiRequest in
                        try await model.completeAI(aiRequest)
                    }
                }
            }
            // I-MSG-03 PRESERVE: the follow trigger is the **last** id and nothing else. Watching the
            // whole id array made an older-history merge (the `around/` fetch behind a pin jump) look
            // like a new message and jump to the bottom whenever the newest root happened to be mine
            // (I3 review round 1). Content growth — streaming deltas, edits, late decodes — is
            // followed by `apply`'s own growth-follow, which is near-bottom-only and throttled.
            .onChange(of: messages.last?.id) {
                followLatestIfNeeded(proxy)
                announceLatestIfNeeded()
            }
            .onChange(of: messages.last?.isStreaming) { old, new in
                announceStreamEndIfNeeded(wasStreaming: old ?? false, isStreaming: new ?? false)
            }
            // A chat whose history arrived after it opened gets its first page now.
            .onChange(of: messages.isEmpty) { _, isEmpty in
                guard !isEmpty, window.firstID == nil else { return }
                window.reset(messages, height: Self.estimatedHeight)
            }
            .onReceive(scope.longTexts.toggles) { keepPlace($0) }
            .onChange(of: model.scrollTargetMessageID) {
                consumeScrollTarget(proxy)
            }
            .onAppear {
                isOpening = true
                hasSavedReadingPosition = model.readingPositions[contact.id] != nil
                openPosition(proxy, layout: layout)
                if readingRestoreTask == nil {
                    readingRestoreTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(180))
                        guard !Task.isCancelled else { return }
                        isOpening = false
                        rememberReadingPosition()
                    }
                }
            }
            .onDisappear {
                readingRestoreTask?.cancel()
                bandFallbackTask?.cancel()
                highlightTask?.cancel()
                trailingFollowTask?.cancel()
            }
            // The chat's `.task(id:)` calls `enterChat` → `markChatRead`, which turns the anchor into
            // the band — sometimes a beat after this timeline appeared. Opening at the band is that
            // late band's job, not the bottom's.
            .onChange(of: model.unreadSeparatorMessageID(for: contact.id)) { _, new in
                guard let anchor = new, messages.contains(where: { $0.id == anchor }),
                      !didOpenAtBand, !hasSavedReadingPosition, Date().timeIntervalSince(openedAt) < 2 else { return }
                didOpenAtBand = true
                window.ensureIncludes(anchor, in: messages, height: Self.estimatedHeight)
                scrollToBand(proxy, anchor: anchor, fallsBackToBottom: true)
            }
            .task {
                await applyDemoStage(layout, proxy: proxy)
            }
        }
    }

    /// A chat with no messages at all (spec §4.7.7), inside the scroll view so pull-to-refresh keeps
    /// working and the view identity never changes (I-MSG-05 PRESERVE).
    private var emptyState: some View {
        Group {
            if model.syncPhase.isSyncing {
                // UX-03: "no messages yet" was a lie while the history was still on its way.
                TaoIOSChatLoadingState()
            } else if contact.isGroup {
                VStack(spacing: TaoUIMetrics.space[4]) {
                    TaoGroupAvatar(groupID: contact.id, size: TaoUIMetrics.infoAvatar, accessibilityHidden: true)
                    Text(contact.displayName).font(.system(.title2, design: .serif))
                    ForEach(model.groupEvents(contact.id)) { event in
                        TaoGroupEventRow(text: event.text)
                    }
                }
            } else {
                TaoIOSEmptyChatState(contact: contact)
            }
        }
        // §4.7.7 asks for a centred state. The row is as tall as the scroll view's container, so the
        // invitation sits in the middle of the conversation instead of at the top of a mostly empty
        // scroll view — and the refresh control above it still works.
        .containerRelativeFrame(.vertical, alignment: .center)
    }

    /// DEBUG only: puts the iPad hover bar (and, for `reactionPopover`, the popover) of §4.8.7 on the
    /// bubble the spec names, or opens the Select Text sheet — a screenshot has no pointer to hover
    /// with and no finger to long-press with.
    private func applyDemoStage(_ layout: TaoIOSTimelineLayout, proxy: ScrollViewProxy) async {
        #if DEBUG
        guard TaoIOSDemoBubbleStage.name != nil else { return }
        // Waits for the opening scroll: a state change in the middle of the first layout pass
        // cancels the pending `scrollTo`, and the shot then showed the top of the conversation.
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        guard !Task.isCancelled else { return }
        // `-TaoSDemoStage table|reactions` parks the timeline on a message instead of decorating one.
        if let parked = TaoIOSDemoBubbleStage.parkedMessageID(messages: messages) {
            window.ensureIncludes(parked, in: messages, height: Self.estimatedHeight)
            scroll(proxy, to: parked) { .center }
            try? await Task.sleep(nanoseconds: 400_000_000)
            TaoIOSDemoBubbleStage.announce()
            return
        }
        guard let staged = TaoIOSDemoBubbleStage.stagedMessageID(
            messages: visibleMessages,
            bandAnchor: model.unreadSeparatorMessageID(for: contact.id) ?? layout.bandAnchor
        ) else { return }
        if TaoIOSDemoBubbleStage.opensSelectText {
            activeSheet = visibleMessages
                .first { $0.id == staged }
                .map { TaoIOSTimelineSheet.selectText(TaoIOSSelectTextTarget(text: $0.parsedMessage.text)) }
        } else {
            stagedHoverMessageID = staged
            if TaoIOSDemoBubbleStage.opensReactionPopover {
                reactingMessageID = staged
            }
        }
        TaoIOSDemoBubbleStage.announce()
        #endif
    }

    // MARK: Rows

    @ViewBuilder
    private func row(_ message: TaoIOSChatMessage, layout: TaoIOSTimelineLayout) -> some View {
        if layout.bandAnchor == message.id {
            TaoIOSUnreadBand(isThreadReplies: model.unreadSeparatorIsThreadReply(for: contact.id))
                .id(Self.unreadBandID)
                .padding(.top, TaoUIMetrics.betweenGroups)
                .padding(.bottom, TaoUIMetrics.space[2])
                .onGeometryChange(for: CGRect.self) { geometry in
                    geometry.frame(in: .named(contentCoordinateSpace))
                } action: { frame in
                    scrollBookkeeping.bandFrame = frame
                    guard frame.height > 0, frame.height != bandRowHeight else { return }
                    bandRowHeight = frame.height
                }
                .onDisappear {
                    scrollBookkeeping.bandFrame = nil
                }
        }

        TaoIOSMessageRow(
            model: model,
            message: message,
            position: layout.position(of: message),
            maxWidth: bubbleMaxWidth,
            isHighlighted: highlightedMessageID == message.id,
            // Only the iPad pointer has a hover bar to hide; on a phone every row would otherwise
            // be rebuilt as each scroll starts and stops.
            isScrolling: UIDevice.current.userInterfaceIdiom == .pad && isScrolling,
            forcesHoverBar: forcesHoverBar(message),
            reactingMessageID: $reactingMessageID,
            selectText: { activeSheet = .selectText(TaoIOSSelectTextTarget(text: $0.parsedMessage.text)) },
            onAIRequest: { activeSheet = .ai($0) }
        )
        .equatable()
        .modifier(TaoIOSMessageTextSizeModifier())
        .id(message.id)
        .padding(.top, layout.position(of: message).isFirst ? TaoUIMetrics.betweenGroups : TaoUIMetrics.groupSpacing)
        // The row's place in the content, not on screen: it changes only when something above it
        // changes height, so scrolling costs nothing per row (`rowMoved`).
        .onGeometryChange(for: CGRect.self) { geometry in
            geometry.frame(in: .named(contentCoordinateSpace))
        } action: { old, new in
            rowMoved(message.id, from: old, to: new)
        }
        .onDisappear {
            scrollBookkeeping.contentFrames[message.id] = nil
            if scrollBookkeeping.anchorID == message.id {
                scrollBookkeeping.anchorID = nil
            }
        }
    }

    private func forcesHoverBar(_ message: TaoIOSChatMessage) -> Bool {
        #if DEBUG
        return stagedHoverMessageID == message.id
        #else
        return false
        #endif
    }

    private var bubbleMaxWidth: CGFloat {
        let container = timelineWidth - 2 * horizontalInset
        guard container > 0 else { return 520 }
        return TaoUIMetrics.bubbleMaxWidth(
            container: container,
            accessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
    }

    // MARK: Holding the content still

    /// SwiftUI keeps the scroll offset, not what is on screen, when something **above** the viewport
    /// changes height: a page of older messages rendered above, an image decoding, an edit. So the
    /// message under the top edge of the viewport is the anchor; when its place in the content moves,
    /// everything above it changed by exactly as much and the offset follows, so the screen does not.
    /// Growth below it (a streaming answer, a new message) never moves it. A view held at the bottom
    /// is the follow's to place, and an opening owns the position until it lands.
    private func rowMoved(_ id: UUID, from old: CGRect, to new: CGRect) {
        let bookkeeping = scrollBookkeeping
        bookkeeping.contentFrames[id] = new
        guard id == bookkeeping.anchorID else { return }
        let delta = new.minY - bookkeeping.anchorContentTop
        bookkeeping.anchorContentTop = new.minY
        // A chat shorter than the viewport has nothing to scroll: its rows move as the viewport does.
        guard abs(delta) >= 0.5, !isOpening, !bookkeeping.isHeldAtBottom,
              bookkeeping.contentHeight > containerHeight + 1 else { return }
        shiftOffset(by: delta)
    }

    /// The anchor is the message crossing the top edge of the unobscured viewport — or, between two
    /// messages, the first one below it. Re-picked only once the current one has left the edge.
    private func refreshAnchor() {
        let bookkeeping = scrollBookkeeping
        let edge = bookkeeping.visibleTop + readingViewport.topInset
        if let id = bookkeeping.anchorID, let frame = bookkeeping.contentFrames[id],
           frame.minY <= edge + TaoUIMetrics.betweenGroups, frame.maxY > edge {
            return
        }
        var best: (id: UUID, frame: CGRect)?
        for (id, frame) in bookkeeping.contentFrames where frame.maxY > edge {
            if best == nil || frame.minY < best!.frame.minY {
                best = (id, frame)
            }
        }
        bookkeeping.anchorID = best?.id
        bookkeeping.anchorContentTop = best?.frame.minY ?? 0
    }

    /// Moves the offset by `delta` without the screen moving with it — see `rowMoved`.
    private func shiftOffset(by delta: CGFloat) {
        #if DEBUG
        TaoIOSScrollTrace.log(String(
            format: "shift d=%.1f anchor=%@", delta, TaoIOSScrollTrace.short(scrollBookkeeping.anchorID)
        ))
        #endif
        scrollBookkeeping.visibleTop += delta
        // On the UIKit scroll view itself when there is one: a finger is usually still moving the
        // view, and UIKit keeps an offset set under a drag, while SwiftUI's `scrollTo` was undone by the
        // drag's next move. `scrollTo(y:)` places that content point under the top inset (the
        // floating top stack), not at the top of the visible rect the scroll metrics report.
        if let scrollView = scrollBookkeeping.scrollView {
            scrollView.contentOffset.y += delta
        } else {
            scrollPosition.scrollTo(y: scrollBookkeeping.visibleTop + readingViewport.topInset)
        }
    }

    /// A page more of the history once the reader comes within `growthReach` of the top of what is
    /// rendered — or of its bottom, when a jump far up detached the window from the newest message.
    /// The rows added above move the anchor down, and `rowMoved` keeps the screen where it was.
    private func growWindowIfNeeded(_ metrics: TaoIOSScrollMetrics) {
        let bookkeeping = scrollBookkeeping
        guard !isOpening, !bookkeeping.isHeldAtBottom, bookkeeping.pendingGrowth == nil,
              metrics.containerHeight > 0, metrics.contentHeight > metrics.containerHeight else { return }
        var grown = window
        if metrics.offsetY + readingViewport.topInset < Self.growthReach {
            guard grown.growUp(messages, height: Self.estimatedHeight) else { return }
        } else if metrics.distanceToBottom < Self.growthReach, !window.reachesLatest(in: messages) {
            guard grown.growDown(messages, height: Self.estimatedHeight) else { return }
        } else {
            return
        }
        #if DEBUG
        TaoIOSScrollTrace.log("grow \(renderedRange) of \(messages.count)")
        #endif
        bookkeeping.pendingGrowth = metrics.contentHeight
        window = grown
        // The next content height clears it; this is only the fallback for a page that changed nothing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            bookkeeping.pendingGrowth = nil
        }
    }

    /// §4.9.2: opening a long message leaves its first line where it is, so a chat at its bottom stops
    /// following it; folding one brings its beginning back if it is above the screen.
    private func keepPlace(_ toggle: TaoLongTexts.Toggle) {
        guard let frame = scrollBookkeeping.contentFrames[toggle.messageID] else { return }
        if toggle.opens {
            unpinFromBottom()
            let bookkeeping = scrollBookkeeping
            let opening = TaoScrollOpening(messageID: toggle.messageID, place: frame.minY - bookkeeping.visibleTop)
            bookkeeping.opening = opening
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard bookkeeping.opening === opening else { return }
                bookkeeping.opening = nil
                // What the geometry said last: a chat shorter than its window reports no change.
                setNearBottom(bookkeeping.isNearLatest)
            }
        } else if frame.minY < scrollBookkeeping.visibleTop + readingViewport.topInset {
            unpinFromBottom()
            // Once the message is short again: nothing above it moves, so its place stays right.
            DispatchQueue.main.async {
                scrollPosition.scrollTo(y: frame.minY - TaoUIMetrics.space[3])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [scrollBookkeeping] in
                setNearBottom(scrollBookkeeping.isNearLatest)
            }
        }
    }

    // MARK: Reading position

    /// The message at the top of the unobscured viewport and how far below the edge it starts.
    private func currentReadingPosition() -> TaoUIReadingPosition? {
        if isNearBottom {
            return TaoUIReadingPosition(messageID: nil, offset: 0, isAtBottom: true)
        }
        let bookkeeping = scrollBookkeeping
        let edge = bookkeeping.visibleTop + readingViewport.topInset
        guard let top = bookkeeping.contentFrames
            .filter({ $0.value.maxY > edge })
            .min(by: { $0.value.minY < $1.value.minY }) else { return nil }
        return TaoUIReadingPosition(messageID: top.key, offset: top.value.minY - edge, isAtBottom: false)
    }

    /// This cache belongs to the model, so it survives removal of a chat's SwiftUI subtree.
    private func rememberReadingPosition() {
        guard !isOpening, model.selectedChatID == contact.id, !messages.isEmpty,
              let position = currentReadingPosition() else { return }
        model.readingPositions[contact.id] = position
    }

    @discardableResult
    private func restoreReadingPosition(_ proxy: ScrollViewProxy) -> Bool {
        guard let saved = model.readingPositions[contact.id] else { return false }
        if saved.isAtBottom {
            scrollToBottom(proxy)
            return true
        }
        guard let id = saved.messageID, messages.contains(where: { $0.id == id }) else {
            model.readingPositions[contact.id] = nil
            hasSavedReadingPosition = false
            return false
        }
        window.ensureIncludes(id, in: messages, height: Self.estimatedHeight)
        didOpenAtBand = true
        unpinFromBottom()
        readingRestoreTask?.cancel()
        readingRestoreTask = Task { @MainActor in
            // Give the window a layout pass, then put the saved message where it was: everything in
            // the window is laid out, so its place in the content is exact — straight there, with
            // no stop at the message's top on the way. Twice more, for rows that finish late.
            await Task.yield()
            guard !Task.isCancelled else { return }
            if scrollBookkeeping.contentFrames[id] == nil {
                proxy.scrollTo(id, anchor: .top)
            }
            for attempt in 0..<3 {
                if attempt > 0 {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                guard !Task.isCancelled else { return }
                if let frame = scrollBookkeeping.contentFrames[id] {
                    // `scrollTo(y:)` places that content point under the top inset.
                    scrollPosition.scrollTo(y: frame.minY - saved.offset)
                }
            }
            isOpening = false
            readingRestoreTask = nil
            rememberReadingPosition()
        }
        return true
    }

    // MARK: Scroll position

    /// Where a chat opens (§4.7.6): explicit jump, saved reading position, unread band, then the latest
    /// message. Each scroll is still issued twice (next runloop + 50 ms, I-MSG-03 PRESERVE).
    private func openPosition(_ proxy: ScrollViewProxy, layout: TaoIOSTimelineLayout) {
        if model.scrollTargetMessageID != nil, consumeScrollTarget(proxy) {
            return
        }
        guard !messages.isEmpty else { return }
        if restoreReadingPosition(proxy) { return }
        // Validated against the **whole** chat, not against `layout`: the window is grown to reach
        // the anchor a line below, so an anchor outside the first page is still a good target. An
        // anchor no loaded message carries at all is not — only the newest 500 messages across all
        // chats are persisted, and a re-ingested history gets fresh local ids (final audit).
        if let anchor = model.unreadSeparatorMessageID(for: contact.id),
           messages.contains(where: { $0.id == anchor }) {
            didOpenAtBand = true
            window.ensureIncludes(anchor, in: messages, height: Self.estimatedHeight)
            scrollToBand(proxy, anchor: anchor, fallsBackToBottom: true)
            return
        }
        scrollToBottom(proxy)
    }

    /// Open (or jump) at the band. The **message** the band sits above is the target the stack can
    /// always resolve; `"unread-band"` is the refinement.
    private func scrollToBand(_ proxy: ScrollViewProxy, anchor: UUID, fallsBackToBottom: Bool = false) {
        readingRestoreTask?.cancel()
        readingRestoreTask = nil
        isOpening = false
        // Away from the bottom on purpose: a view still pinned would follow the bottom instead.
        unpinFromBottom()
        pendingBandAnchor = anchor
        // Before the first layout pass the viewport height is unknown and the anchor point is a
        // guess; `apply` re-issues this scroll with the measured height.
        needsBandPosition = containerHeight <= 0
        let pass = { @MainActor in
            proxy.scrollTo(anchor, anchor: bandMessageAnchorPoint)
            proxy.scrollTo(Self.unreadBandID, anchor: bandAnchorPoint)
        }
        DispatchQueue.main.async(execute: pass)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: pass)
        guard fallsBackToBottom else { return }
        bandFallbackTask?.cancel()
        bandFallbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            // `apply` sets `didReachBand` once the band is on screen: if it never came, the opening
            // scroll did not happen and the chat opens at its latest message instead.
            guard !Task.isCancelled, !didReachBand else { return }
            scrollToBottom(proxy)
        }
    }

    /// The band sits 8 pt below the day capsule — which itself sits below the floating top stack —
    /// and never lower than 40 % of the viewport.
    private var bandAnchorPoint: UnitPoint {
        guard containerHeight > 0 else { return UnitPoint(x: 0.5, y: 0.4) }
        return UnitPoint(
            x: 0.5,
            y: min(0.4, (topInset + TaoUIMetrics.dayCapsuleHeight + 8) / containerHeight)
        )
    }

    /// The same position expressed for the anchor **message**: the band row sits directly above it.
    private var bandMessageAnchorPoint: UnitPoint {
        guard containerHeight > 0 else { return UnitPoint(x: 0.5, y: 0.4) }
        return UnitPoint(
            x: 0.5,
            y: min(0.4, (topInset + TaoUIMetrics.dayCapsuleHeight + 8 + bandRowHeight) / containerHeight)
        )
    }

    private var showsJumpButton: Bool {
        !messages.isEmpty && !isNearBottom
    }

    private var jumpCount: Int {
        guard let jumpBaseline else { return 0 }
        return max(0, messages.count - jumpBaseline)
    }

    /// One scroll geometry change: the near-bottom state, the viewport height the band anchor needs,
    /// the anchor, the floating day, the render window, and the growth-follow of streaming text,
    /// edits and late images (§4.7.6).
    private func apply(_ metrics: TaoIOSScrollMetrics, proxy: ScrollViewProxy) {
        let bookkeeping = scrollBookkeeping
        bookkeeping.visibleTop = metrics.offsetY
        #if DEBUG
        traceGeometry(metrics)
        #endif
        if metrics.containerHeight != containerHeight {
            containerHeight = metrics.containerHeight
        }
        if needsBandPosition, containerHeight > 0, let anchor = pendingBandAnchor {
            needsBandPosition = false
            scrollToBand(proxy, anchor: anchor)
        }
        refreshAnchor()
        noteBandIfOnScreen(metrics)
        let day = TaoUIFloatingDay.day(
            capsules: bookkeeping.capsuleFrames,
            edge: metrics.offsetY + readingViewport.topInset,
            capsuleHeight: TaoUIMetrics.dayCapsuleHeight + 2 * TaoUIMetrics.space[2]
        )
        if day != floatingDay {
            floatingDay = day
        }
        let changed = metrics.contentHeight != bookkeeping.contentHeight
        if changed {
            bookkeeping.contentHeight = metrics.contentHeight
            bookkeeping.pendingGrowth = nil
        }
        // Moved up with the content unchanged, and no longer at the end: the reader did that, whether
        // or not a gesture phase came with it — a mouse wheel's notches report none, and held at the
        // bottom the view was pulled straight back down after each of them. (Content that shrank
        // moves the offset up too, but only as far as the new end.) Unchanged, because while a chat
        // opens its viewport settles in the same passes as its rows measure, and the offset moves up
        // with it: counted as the reader's, that let go of the opening and left it mid-history.
        if bookkeeping.isHeldAtBottom, !changed, metrics.offsetY < bookkeeping.lastOffsetY - 2,
           metrics.distanceToBottom + bookkeeping.bottomInset > Self.atBottomTolerance {
            bookkeeping.isHeldAtBottom = false
        }
        bookkeeping.lastOffsetY = metrics.offsetY
        if isOpening, hasSavedReadingPosition {
            return
        }
        let reachesLatest = window.reachesLatest(in: messages)
        let nearBottom = reachesLatest && metrics.isNearBottom(threshold: Self.nearBottomThreshold)
        // `distanceToBottom` is measured from the bottom of the visible rect, which runs on under the
        // composer: at rest at the bottom it is minus the composer's inset.
        let atBottom = reachesLatest
            && metrics.distanceToBottom + bookkeeping.bottomInset <= Self.atBottomTolerance
        bookkeeping.isNearLatest = nearBottom
        let wasAtBottom = bookkeeping.isAtBottom
        bookkeeping.isAtBottom = atBottom
        if let opening = bookkeeping.opening {
            if isScrolling {
                bookkeeping.opening = nil
            } else {
                if let frame = bookkeeping.contentFrames[opening.messageID] {
                    let end = metrics.contentHeight - metrics.containerHeight + bookkeeping.bottomInset
                    let top = max(-readingViewport.topInset, frame.minY - opening.place)
                    if top <= end, abs(metrics.offsetY - top) > 1 {
                        scrollPosition.scrollTo(y: top + readingViewport.topInset)
                    }
                }
                return
            }
        }
        // While a finger moves the view it alone decides: following the bottom under it pulled every
        // drag away from the latest message straight back.
        if !isScrolling, isNearBottom {
            if bookkeeping.isHeldAtBottom {
                // A scroll to the latest message follows the end, at once, while the rows there
                // finish (late images, the first pass of a long answer) — until a finger moves the
                // view. Shrinking counts too, or the view was left beyond the end of the content.
                if !atBottom {
                    bookkeeping.chaseSteps += 1
                    followBottom(proxy, immediately: bookkeeping.chaseSteps <= Self.maximumChaseSteps)
                } else if changed {
                    followBottom(proxy)
                }
                return
            }
            // Content that changes height under a view resting at the bottom — streaming deltas, an
            // edit, a late image decode — follows it and **stays** at the bottom (fixes UX-15). A
            // reader a little way up is left where they are: `rowMoved` holds what they read still.
            if changed, wasAtBottom {
                followBottom(proxy)
                return
            }
        }
        setNearBottom(nearBottom)
        growWindowIfNeeded(metrics)
        if !isScrolling {
            rememberReadingPosition()
        }
    }

    /// "Jump to latest" means the bottom once the band has been on screen (§4.7.6).
    private func noteBandIfOnScreen(_ metrics: TaoIOSScrollMetrics) {
        guard !didReachBand, let band = scrollBookkeeping.bandFrame, band.height > 0 else { return }
        let top = metrics.offsetY + readingViewport.topInset
        let bottom = metrics.offsetY + metrics.containerHeight - scrollBookkeeping.bottomInset
        if band.maxY > top, band.minY < bottom {
            didReachBand = true
        }
    }

    #if DEBUG
    /// `-TaoSScrollTrace YES`: the metrics, the follow state and the window.
    private func traceGeometry(_ metrics: TaoIOSScrollMetrics) {
        guard TaoIOSScrollTrace.isEnabled else { return }
        let bookkeeping = scrollBookkeeping
        let edge = metrics.offsetY + readingViewport.topInset
        let bottom = metrics.offsetY + metrics.containerHeight - bookkeeping.bottomInset
        let visible = bookkeeping.contentFrames.values.filter { $0.maxY > edge && $0.minY < bottom }.count
        let anchor = bookkeeping.anchorID.flatMap { bookkeeping.contentFrames[$0] }
        TaoIOSScrollTrace.log(String(
            format: "geo off=%.1f ch=%.1f vh=%.1f d2b=%.1f scrolling=%d near=%d held=%d open=%d vis=%d anchor=%@@%.1f rows=%d win=%d-%d/%d",
            metrics.offsetY, metrics.contentHeight, metrics.containerHeight,
            metrics.distanceToBottom + bookkeeping.bottomInset,
            isScrolling ? 1 : 0, isNearBottom ? 1 : 0, bookkeeping.isHeldAtBottom ? 1 : 0, isOpening ? 1 : 0,
            visible, TaoIOSScrollTrace.short(bookkeeping.anchorID), (anchor?.minY ?? 0) - edge,
            bookkeeping.contentFrames.count, renderedRange.lowerBound, renderedRange.upperBound, messages.count
        ) + (visible == 0 && !messages.isEmpty && metrics.contentHeight > metrics.containerHeight ? " BLANK" : ""))
    }
    #endif

    /// At most ten follows a second (spec §4.7.6). A change inside the interval is followed when the
    /// interval ends instead of being dropped: the last change of a burst used to be the one lost,
    /// and the view came to rest short of the bottom. A scroll to the latest message still short of
    /// it follows at once.
    private func followBottom(_ proxy: ScrollViewProxy, immediately: Bool = false) {
        let wait = immediately ? 0 : Self.growthFollowInterval - Date().timeIntervalSince(lastGrowthFollow)
        guard wait > 0 else {
            lastGrowthFollow = Date()
            showBottom(proxy)
            return
        }
        guard trailingFollowTask == nil else { return }
        trailingFollowTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(wait))
            trailingFollowTask = nil
            guard !Task.isCancelled, isNearBottom, !isScrolling else { return }
            lastGrowthFollow = Date()
            showBottom(proxy)
        }
    }

    /// The bottom: the bottom anchor's id, whose place in the content is exact — everything rendered
    /// is laid out.
    private func showBottom(_ proxy: ScrollViewProxy) {
        #if DEBUG
        TaoIOSScrollTrace.log("showBottom held=\(scrollBookkeeping.isHeldAtBottom ? 1 : 0) chase=\(scrollBookkeeping.chaseSteps)")
        #endif
        proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
    }

    /// A programmatic scroll away from the latest message: the band, a pin or search jump, a restored
    /// reading position. Geometry alone only ever pins (see `apply`).
    private func unpinFromBottom() {
        scrollBookkeeping.isHeldAtBottom = false
        isNearBottom = false
        jumpBaseline = messages.count
    }

    private func setNearBottom(_ value: Bool) {
        guard value != isNearBottom else { return }
        withAnimation(.easeInOut(duration: 0.16)) {
            isNearBottom = value
        }
        // The jump badge counts what arrives while the user is reading further up.
        jumpBaseline = value ? nil : messages.count
    }

    /// A new last root follows when the view is near the bottom or the message is mine — including a
    /// message self-synced from a sibling device (I-MSG-03 PRESERVE).
    private func followLatestIfNeeded(_ proxy: ScrollViewProxy) {
        guard !isOpening || !hasSavedReadingPosition else { return }
        guard let last = messages.last else {
            isNearBottom = true
            jumpBaseline = nil
            return
        }
        guard isNearBottom || last.isOutgoing else { return }
        scrollToBottom(proxy)
    }

    @discardableResult
    private func consumeScrollTarget(_ proxy: ScrollViewProxy) -> Bool {
        guard let target = model.scrollTargetMessageID else { return false }
        // A pin on a thread reply targets a message this list never shows: the thread view consumes
        // it (design-spec §4.7.4). Clearing it here would swallow the jump.
        guard messages.contains(where: { $0.id == target }) else { return false }
        // I-MSG-04 fix: the window first takes the target in …
        readingRestoreTask?.cancel()
        isOpening = false
        hasSavedReadingPosition = true
        unpinFromBottom()
        // docs/client-ui.md §4.9.2: what is looked for may be in the folded part.
        scope.longTexts.reveal(target)
        window.ensureIncludes(target, in: messages, height: Self.estimatedHeight)
        // … then the target is centred (**Changed** from `.bottom`, so it is not hidden under the
        // composer) and flashes for 1.2 s.
        scroll(proxy, to: target) { .center }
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

    /// The jump button: to the band while it has not been seen, otherwise to the latest message.
    private func jump(_ proxy: ScrollViewProxy, layout: TaoIOSTimelineLayout) {
        if let anchor = model.unreadSeparatorMessageID(for: contact.id), !didReachBand {
            window.ensureIncludes(anchor, in: messages, height: Self.estimatedHeight)
            scrollToBand(proxy, anchor: anchor)
            return
        }
        scrollToBottom(proxy)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        guard !messages.isEmpty else { return }
        #if DEBUG
        TaoIOSScrollTrace.log("scrollToBottom")
        #endif
        readingRestoreTask?.cancel()
        readingRestoreTask = nil
        isOpening = false
        // Nothing is waiting for the band any more.
        bandFallbackTask?.cancel()
        needsBandPosition = false
        isNearBottom = true
        jumpBaseline = nil
        model.readingPositions[contact.id] = TaoUIReadingPosition(messageID: nil, offset: 0, isAtBottom: true)
        // I-MSG-03 PRESERVE: a forced scroll to the latest message drops the pages read above it.
        window.reset(messages, height: Self.estimatedHeight)
        scrollBookkeeping.isHeldAtBottom = true
        scrollBookkeeping.chaseSteps = 0
        // Twice, as every scroll here (I-MSG-03 PRESERVE); the follow takes over while the rows at
        // the end finish.
        DispatchQueue.main.async { showBottom(proxy) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { showBottom(proxy) }
    }

    /// I-MSG-03 PRESERVE: every scroll is issued twice (next runloop + 50 ms). The anchor is
    /// recomputed for the second pass, because the band's anchor depends on the viewport height.
    private func scroll<ID: Hashable>(
        _ proxy: ScrollViewProxy,
        to id: ID,
        anchor: @escaping @MainActor () -> UnitPoint
    ) {
        DispatchQueue.main.async {
            proxy.scrollTo(id, anchor: anchor())
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            proxy.scrollTo(id, anchor: anchor())
        }
    }

    // MARK: Announcements (§6.1)

    /// "Mom: See you at 7" for an incoming message while this chat is open, at most one per 3 s.
    /// Streaming deltas are never announced (the stream's end is, below), and neither is a bot's
    /// quiet message, which the person already read elsewhere (docs/protocol.md `quiet`).
    private func announceLatestIfNeeded() {
        guard isVoiceOverRunning, let last = messages.last else { return }
        guard !last.isOutgoing, !last.isStreaming, !last.isQuiet else { return }
        let now = Date()
        guard now.timeIntervalSince(lastAnnouncement) >= Self.announcementInterval else { return }
        lastAnnouncement = now
        AccessibilityNotification.Announcement(
            String(
                localized: "\(contact.displayName): \(last.previewText)",
                comment: "VoiceOver announcement of a message that arrived in the open chat"
            )
        ).post()
    }

    /// "Weather replied" when a stream finishes in the open chat (§6.1). A quiet stream's `done`
    /// inherits its anchor's silence.
    private func announceStreamEndIfNeeded(wasStreaming: Bool, isStreaming: Bool) {
        guard isVoiceOverRunning, wasStreaming, !isStreaming, messages.last?.isQuiet != true else { return }
        let now = Date()
        guard now.timeIntervalSince(lastAnnouncement) >= Self.announcementInterval else { return }
        lastAnnouncement = now
        AccessibilityNotification.Announcement(
            String(
                localized: "\(contact.displayName) replied",
                comment: "VoiceOver announcement when a bot's streamed answer finishes"
            )
        ).post()
    }

    // MARK: Rotors (§6.1)

    private struct RotorEntry: Identifiable {
        let id: UUID
        let label: String
    }

    private func unreadRotorEntries(_ layout: TaoIOSTimelineLayout) -> [RotorEntry] {
        guard let anchor = layout.bandAnchor,
              let index = layout.messages.firstIndex(where: { $0.id == anchor }) else { return [] }
        return layout.messages[index...].map { RotorEntry(id: $0.id, label: $0.previewText) }
    }

    private func voiceRotorEntries(_ rendered: [TaoIOSChatMessage]) -> [RotorEntry] {
        rendered
            .filter { $0.audio != nil }
            .map { message in
                RotorEntry(
                    id: message.id,
                    label: message.audio?.description?.nilIfEmpty
                        ?? String(localized: "Voice message", comment: "Placeholder for a voice note")
                )
            }
    }

    private func pinnedRotorEntries(_ rendered: [TaoIOSChatMessage]) -> [RotorEntry] {
        guard !model.pins(for: contact.id).isEmpty else { return [] }
        return rendered
            .filter { model.pin(for: $0) != nil }
            .map { RotorEntry(id: $0.id, label: $0.previewText) }
    }
}


/// The capsule of one day (G-03, spec §4.7.6): inline at the start of the day's messages, and a
/// floating copy over the top edge while the day it names scrolls past. Glass, because it floats over
/// the conversation (spec §2.6).
struct TaoIOSDayCapsule: View {
    let date: Date
    /// The copy over the top edge: just the capsule, no row around it.
    var isFloating = false

    var body: some View {
        Text(TaoUIDate.daySeparator(date))
            .font(.caption.weight(.semibold))
            .foregroundStyle(TaoUIColor.incomingSecondary)
            .padding(.horizontal, TaoUIMetrics.space[4])
            .frame(minHeight: TaoUIMetrics.dayCapsuleHeight)
            .taoGlass(Capsule())
            .frame(maxWidth: .infinity)
            .padding(.vertical, TaoUIMetrics.space[2])
            .accessibilityAddTraits(isFloating ? [] : .isHeader)
    }
}

/// "Unread Messages" — the full-width band that marks where reading stopped (G-07, spec §4.7.6).
struct TaoIOSUnreadBand: View {
    /// A band anchored on a thread root whose unread messages are replies reads differently.
    var isThreadReplies = false
    @Environment(\.colorSchemeContrast) private var contrast

    /// What the opening scroll assumes the band row is worth before it has been measured.
    static let estimatedRowHeight: CGFloat = 44

    var body: some View {
        Text(label)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(TaoUIColor.accentText)
            .frame(maxWidth: .infinity)
            .padding(.vertical, TaoUIMetrics.space[2])
            .background(TaoUIColor.unreadBandFill)
            .overlay(alignment: .top) { hairline }
            .overlay(alignment: .bottom) { hairline }
            .accessibilityAddTraits(.isHeader)
    }

    private var hairline: some View {
        Rectangle()
            .fill(TaoUIColor.unreadBandHairline)
            .frame(height: TaoUIMetrics.hairline(contrast))
    }

    private var label: String {
        isThreadReplies
            ? String(
                localized: "New Replies in a Thread",
                comment: "Unread band when the unread messages are thread replies"
            )
            : String(localized: "Unread Messages", comment: "VoiceOver rotor and the label of the unread band")
    }
}

/// Jump to the latest message (I-MSG-03): a 40 pt glass circle with a count of what arrived while
/// the user was reading further up. The VoiceOver label stays "Jump to latest" (I-A11Y-01 PRESERVE).
struct TaoIOSJumpButton: View {
    var count: Int = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(TaoUIColor.accentText)
                .frame(width: TaoUIMetrics.jumpButton, height: TaoUIMetrics.jumpButton)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .taoGlass(Circle(), interactive: true)
        .overlay(alignment: .topTrailing) {
            if count > 0 {
                TaoIOSUnreadBadge(unreadCount: count)
                    .offset(x: 6, y: -4)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityShowsLargeContentViewer()
    }

    private var accessibilityLabel: String {
        guard count > 0 else {
            return String(localized: "Jump to latest", comment: "The button that scrolls to the newest message")
        }
        return String(
            localized: "Jump to latest, \(count) new messages",
            comment: "Accessibility label of the jump button when messages arrived below the viewport"
        )
    }
}

/// A reply landed in a thread of the chat that is on screen: the unread count stays silent for the
/// open chat (G-09), so this glass pill is the signal instead. Tapping it scrolls to the thread's
/// root with the flash and opens the thread (`TaoIOSModel.jumpToThreadNotice`).
struct TaoIOSThreadNoticeBanner: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: TaoUIMetrics.space[2]) {
                Image(systemName: "bubble.left.and.bubble.right")
                Text(String(
                    localized: "New Replies in a Thread",
                    comment: "Unread band when the unread messages are thread replies"
                ))
                TaoIOSUnreadBadge(unreadCount: count)
                    .accessibilityHidden(true)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(TaoUIColor.accentText)
            .padding(.horizontal, TaoUIMetrics.space[4])
            .padding(.vertical, TaoUIMetrics.space[2])
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .taoGlass(Capsule(), interactive: true)
        .accessibilityLabel(Text(String(
            localized: "New replies in a thread, \(count) new",
            comment: "Accessibility label of the banner over the timeline when thread replies arrived"
        )))
        .accessibilityShowsLargeContentViewer()
    }
}

/// A chat with no messages at all (spec §4.7.7): the invitation to start, and for bots the honest
/// note about who can read what is sent.
struct TaoIOSEmptyChatState: View {
    let contact: TaoIOSContact

    /// Spec §4.7.7 names 72 pt for both platforms — `TaoUIMetrics.infoAvatar` is the Contact Info
    /// size (96 on iOS, §4.15) and would be a different circle.
    private static let avatar: CGFloat = 72

    var body: some View {
        VStack(spacing: TaoUIMetrics.space[4]) {
            TaoIOSContactAvatar(contact: contact, size: Self.avatar, accessibilityHidden: true)
            Text(contact.displayName)
                .font(.system(.title2, design: .serif))
            Text(invitation)
                .foregroundStyle(TaoUIColor.incomingSecondary)
            if contact.isBot {
                Text(String(
                    localized: "\(contact.displayName) is a bot. Whoever runs it can read what you send.",
                    comment: "Footnote under the empty state of a bot chat"
                ))
                .font(.footnote)
                .foregroundStyle(TaoUIColor.incomingSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
        .accessibilityElement(children: .combine)
    }

    private var invitation: String {
        contact.isBot
            ? String(localized: "Send a message to get started.", comment: "Empty state of a bot chat")
            : String(localized: "Say hello 👋", comment: "Empty state of a person's chat")
    }
}

/// History is still syncing and there is nothing to show yet (UX-03).
struct TaoIOSChatLoadingState: View {
    var body: some View {
        VStack(spacing: TaoUIMetrics.space[4]) {
            ProgressView()
            Text(String(localized: "Loading messages…", comment: "Chat state while the history syncs"))
                .foregroundStyle(TaoUIColor.incomingSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
        .accessibilityElement(children: .combine)
    }
}


#if DEBUG
/// `-TaoSScrollTrace YES` (DEBUG builds): one stdout line per scroll event of the timeline — the
/// numbers behind a jump or an empty screen, for a run that can be compared with the next.
nonisolated enum TaoIOSScrollTrace {
    static let isEnabled = UserDefaults.standard.bool(forKey: "TaoSScrollTrace")

    static func log(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        print(String(format: "SCROLL t=%.3f ", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 10_000)) + message())
        fflush(stdout)
    }

    static func short(_ id: UUID?) -> String {
        id.map { String($0.uuidString.prefix(4)) } ?? "-"
    }
}
#endif

/// The timeline's scroll bookkeeping that must never invalidate it: a plain reference.
final class TaoIOSScrollBookkeeping {
    /// Where the viewport starts in the content: written on every scroll, and moved by each
    /// correction at once, before the scroll view reports it.
    var visibleTop: CGFloat = 0
    var contentHeight: CGFloat = 0
    /// The offset the last scroll geometry reported, to tell the reader's moves from the follow's.
    var lastOffsetY: CGFloat = 0
    /// A long message is being opened (`keepPlace`).
    var opening: TaoScrollOpening?
    /// Whether the last scroll geometry was near the latest message.
    var isNearLatest = true
    /// Every rendered row's frame in the content (`rowMoved`), the band's and the day capsules'.
    var contentFrames: [UUID: CGRect] = [:]
    var bandFrame: CGRect?
    var capsuleFrames: [Date: CGRect] = [:]
    /// A scroll to the latest message holds the view at the end, as the rows there finish, until a
    /// finger or a scroll elsewhere moves it.
    var isHeldAtBottom = false
    var chaseSteps = 0
    /// `rowMoved`'s anchor: the message under the top edge and where it starts in the content.
    var anchorID: UUID?
    var anchorContentTop: CGFloat = 0
    /// The content height when the render window last grew, until the page shows up in it.
    var pendingGrowth: CGFloat?
    /// The UIKit scroll view behind the timeline's `ScrollView` (`TaoIOSEnclosingScrollView`).
    weak var scrollView: UIScrollView?
    /// The composer's inset under the visible rect, and whether the view rests at the very bottom.
    var bottomInset: CGFloat = 0
    var isAtBottom = true
}

/// Finds the UIKit scroll view a SwiftUI `ScrollView` is drawn in, from inside its content: the one
/// thing `rowMoved` needs that SwiftUI does not offer — moving the offset under a finger
/// that is still dragging — and where the timelines' tap-to-hide-the-keyboard is installed.
struct TaoIOSEnclosingScrollView: UIViewRepresentable {
    let found: (UIScrollView) -> Void

    func makeUIView(context: Context) -> Finder {
        Finder(found: found)
    }

    func updateUIView(_ uiView: Finder, context: Context) {}

    final class Finder: UIView {
        let found: (UIScrollView) -> Void

        init(found: @escaping (UIScrollView) -> Void) {
            self.found = found
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not supported")
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var view = superview
            while let current = view {
                if let scrollView = current as? UIScrollView {
                    found(scrollView)
                    return
                }
                view = current.superview
            }
        }
    }
}

// MARK: - Hiding the keyboard (docs/client-ui.md §4.10 "Keyboard")

/// A tap anywhere in a chat's or a thread's timeline hides the keyboard, the way Messages, Telegram
/// and WhatsApp do; the draft, a reply bar and an edit stay as they are. Dragging the timeline down
/// hides it interactively (`.scrollDismissesKeyboard(.interactively)`). Either way the keyboard
/// comes back only when the person taps the composer: the field's `didEndEditing` writes its
/// `FocusState` mirror to false, and only a tap or an explicit focus request (Edit, a chosen
/// attachment) sets it again — `updateUIView` never resigns and never focuses on its own.
///
/// The tap is a plain `UITapGestureRecognizer` on the UIKit scroll view behind the SwiftUI
/// `ScrollView`. It recognises simultaneously with every other recognizer and never cancels or
/// delays touches, so a tap on a link, an image, a voice note, a file, a bot button or a reaction
/// chip acts at once, a double tap still opens a thread, and the swipe-to-reply and the long-press
/// menus are untouched (a tap fails as soon as the finger moves or is held).
enum TaoIOSKeyboardDismissal {
    /// Installs the tap once per scroll view; a second call (the finder's view moving to a window
    /// again) is a no-op.
    static func install(on scrollView: UIScrollView) {
        guard !(scrollView.gestureRecognizers ?? []).contains(where: { $0 is TaoIOSKeyboardDismissTap }) else { return }
        scrollView.addGestureRecognizer(TaoIOSKeyboardDismissTap())
    }

    /// Resigns the first responder when it is something one types into (the composer, a search
    /// field). Anything else — nothing at all, or a responder holding an iPad's key commands — is
    /// left alone. Returns whether a field was resigned.
    @discardableResult
    static func dismiss() -> Bool {
        guard let responder = UIResponder.taoCurrentFirstResponder, responder is UIKeyInput else { return false }
        return responder.resignFirstResponder()
    }
}

/// The timelines' tap (see `TaoIOSKeyboardDismissal`).
final class TaoIOSKeyboardDismissTap: UITapGestureRecognizer, UIGestureRecognizerDelegate {
    init() {
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(tapped))
        name = "TaoIOSKeyboardDismissTap"
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    @objc private func tapped() {
        guard state == .ended else { return }
        TaoIOSKeyboardDismissal.dismiss()
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

private extension UIResponder {
    private static weak var taoCapturedFirstResponder: UIResponder?

    /// The current first responder, through the public responder chain: an action sent to `nil`
    /// goes to it first.
    static var taoCurrentFirstResponder: UIResponder? {
        taoCapturedFirstResponder = nil
        UIApplication.shared.sendAction(#selector(taoCaptureFirstResponder), to: nil, from: nil, for: nil)
        defer { taoCapturedFirstResponder = nil }
        return taoCapturedFirstResponder
    }

    @objc func taoCaptureFirstResponder() {
        UIResponder.taoCapturedFirstResponder = self
    }
}
