//
//  TaoTimeline.swift
//  TaoS
//
//  The message timeline (design-spec §4.7.6): day sections with a floating day capsule, the unread
//  band, the open position, the follow rules, the render window, the jump button and the
//  scroll-to-message highlight.
//
//  Split out of ContentView.swift in step 0a-3; rewritten in M3. `TaoScrollPositionObserver` (the
//  NSScrollView introspection of M-MSG-04) is gone: `onScrollGeometryChange` reports the same
//  numbers through `TaoScrollMetrics`, and cannot latch onto the wrong scroll view.
//

import AppKit
import SwiftUI

/// One chat's messages, grouped into day sections with the unread band in place (§4.7.6).
///
/// Built once per `body` of the timeline, never inside a row: `TaoUIGrouping` is O(n) over the root
/// messages and every row reads its position out of the dictionary.
struct TaoTimelineLayout {
    let messages: [TaoChatMessage]
    let sections: [TaoUIDaySection]
    let positions: [UUID: TaoUIGroupPosition]
    /// The message the "Unread Messages" band is drawn above, when this chat has one.
    let bandAnchor: UUID?

    init(messages: [TaoChatMessage], bandAnchor: UUID?) {
        self.messages = messages
        let entries = messages.map { message in
            TaoUITimelineEntry(
                id: message.id,
                isOutgoing: message.isOutgoing,
                timestamp: message.timestamp,
                breaksGroupAfter: TaoTimelineLayout.breaksGroupAfter(message),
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
    static func breaksGroupAfter(_ message: TaoChatMessage) -> Bool {
        !message.reactions.isEmpty
            || !message.parsedMessage.buttons.isEmpty
            || message.threadReplyCount > 0
            || TaoUIMessageOrigin.hasCaption(message.origin)
    }

    func position(of message: TaoChatMessage) -> TaoUIGroupPosition {
        positions[message.id] ?? TaoUIGroupPosition(isFirst: true, isLast: true)
    }

    func slice(_ section: TaoUIDaySection) -> ArraySlice<TaoChatMessage> {
        slice(section, in: 0..<messages.count)
    }

    /// The part of a day section inside the render window (`TaoUIRenderWindow`).
    func slice(_ section: TaoUIDaySection, in window: Range<Int>) -> ArraySlice<TaoChatMessage> {
        let lower = min(max(section.range.lowerBound, window.lowerBound), messages.count)
        let upper = min(max(min(section.range.upperBound, window.upperBound), lower), messages.count)
        return messages[lower..<upper]
    }
}

struct TaoTimeline: View {
    @Bindable var model: TaoClientModel
    let contact: TaoContact
    let messages: [TaoChatMessage]

    init(model: TaoClientModel, contact: TaoContact, messages: [TaoChatMessage]) {
        self.model = model
        self.contact = contact
        self.messages = messages
        _window = State(initialValue: TaoUIRenderWindow(messages, height: Self.estimatedHeight))
    }

    @State private var scrollPosition = ScrollPosition()
    @State private var readingViewport = TaoUIReadingViewport()
    @State private var scrollBookkeeping = TaoScrollBookkeeping()
    @State private var isOpening = true
    @State private var hasSavedReadingPosition = false
    @State private var readingRestoreTask: Task<Void, Never>?
    /// The stack's own space: a row's place in the **content**, which only moves when something above
    /// it changes height — never while the view scrolls (see `rowMoved`).
    private var contentCoordinateSpace: String { "content-" + contact.id }

    /// The timeline's own width, measured once and handed to the rows as a plain value (§4.8.1).
    @State private var timelineWidth: CGFloat = 0
    @State private var containerHeight: CGFloat = 0
    @State private var isNearBottom = true
    /// The number of roots when the user scrolled away, so the jump button can count what arrived.
    @State private var jumpBaseline: Int?
    /// Which roots are laid out — the twin of the iOS timeline's window (`TaoUIRenderWindow`).
    @State private var window: TaoUIRenderWindow
    /// The day whose inline capsule has scrolled away under the top edge (G-03, `TaoUIFloatingDay`).
    @State private var floatingDay: Date?
    /// Only one quick-reaction popover is ever presented (§4.13).
    @State private var reactingMessageID: UUID?
    @State private var aiRequest: TaoAIRequest?
    @State private var highlightedMessageID: UUID?
    @Environment(\.taoScope) private var scope
    @State private var highlightTask: Task<Void, Never>?
    /// The hover bar hides while the timeline is moving (§4.8.7).
    @State private var isScrolling = false
    /// The three rotors walk every message, so they are built only for the reader that uses them.
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverRunning
    @State private var lastGrowthFollow = Date.distantPast
    @State private var trailingFollowTask: Task<Void, Never>?
    /// The band has been on screen at least once, so "Jump to latest" means the bottom (§4.7.6).
    @State private var didReachBand = false
    /// The opening scroll to the band still has to be repeated once the viewport height is known.
    @State private var needsBandPosition = false
    /// The message the band is drawn above, kept for the re-issued scroll in `apply`.
    @State private var pendingBandAnchor: UUID?
    /// If the band has not appeared shortly after the opening scroll, the chat opens at the bottom
    /// instead of wherever the failed scroll left it (§4.7.6 open position).
    @State private var bandFallbackTask: Task<Void, Never>?
    /// The measured height of the band row, so the scroll to the anchor **message** lands the band
    /// itself 8 pt under the day capsule.
    @State private var bandRowHeight: CGFloat = TaoUnreadBand.estimatedRowHeight
    /// The chat already opened at its band, so a later band never yanks the view.
    @State private var didOpenAtBand = false
    /// When this chat's timeline appeared: the band is created by `markChatRead` a beat later, and
    /// only a band that arrives inside this window may still claim the opening position (§4.7.6).
    @State private var openedAt = Date()
    #if DEBUG
    /// `-TaoSDemoStage hover|reactionPopover`: the bubble whose hover bar the screenshot shows.
    @State private var stagedHoverMessageID: UUID?
    #endif

    /// The kept ids: a pin jump and the open position still address the same anchors.
    private static let bottomAnchorID = "message-list-bottom-anchor"
    static let unreadBandID = "unread-band"
    /// The kept macOS near-bottom threshold (M-MSG-02).
    private static let nearBottomThreshold: CGFloat = 96
    /// Content growth follows at most ten times a second (spec §4.7.6).
    private static let growthFollowInterval: TimeInterval = 0.1
    /// "At the bottom" for content growth to follow: resting there, give or take a few points.
    private static let atBottomTolerance: CGFloat = 8
    /// How many times a scroll to the latest message follows the end at once before the rate limit.
    private static let maximumChaseSteps = 40
    /// A page more is rendered once the reader is this close to an end of what is rendered — and
    /// has let go: see `growWindowIfNeeded`.
    private static let growthReach: CGFloat = 1_400

    /// What a message is worth on screen, roughly: only the size of a render-window page depends on
    /// it (`TaoUIRenderWindow`). A 560 pt bubble at 14 pt wraps at about 80 characters.
    nonisolated static func estimatedHeight(_ message: TaoChatMessage) -> CGFloat {
        var height: CGFloat = 44
        // A long text is folded (§4.9.2); one that is open is only taller than this.
        height += TaoLongText.isLong(message.text, columns: 80) && !message.isStreaming
            ? CGFloat(TaoLongText.foldedLines + 2) * 19
            : TaoUIRenderWindow.estimatedTextHeight(message.text, charactersPerLine: 80, lineHeight: 19)
        if message.image != nil { height += 260 }
        if message.audio != nil { height += 52 }
        if message.file != nil { height += 52 }
        return height
    }

    var body: some View {
        // Memoised on the model and invalidated with `messagesByContact` — building it here cost an
        // O(n) regroup of the whole chat on every publish, keystrokes and streaming deltas included.
        let layout = model.timelineLayout(for: contact.id)
        let range = window.range(in: layout.messages, height: Self.estimatedHeight)
        // docs/group-chats.md §6.2: a group's changes (and We's, docs/client.md "We's signed member
        // list"), each before the first message stored after it.
        let events = contact.isGroup || contact.isWe
            ? TaoGroupEvents.placement(model.groupEvents(contact.id), messages: layout.messages.map { ($0.id, $0.sortSequence) })
            : nil
        ScrollViewReader { proxy in
            ScrollView {
                // Eager, not lazy: a lazy stack estimated every row it had not built, and a long
                // answer built thousands of points taller than its estimate threw the reader about
                // and left empty screens where the estimates had misplaced an edge. The render window
                // keeps what is laid out to a few screens (`TaoUIRenderWindow`).
                VStack(spacing: 0) {
                    ForEach(layout.sections) { section in
                        let rows = layout.slice(section, in: range)
                        if !rows.isEmpty {
                            // G-03: the inline capsule of each day; the one of the day being read
                            // floats over the top edge once this one has scrolled away.
                            TaoDayCapsule(date: section.day)
                                .onGeometryChange(for: CGRect.self) { geometry in
                                    geometry.frame(in: .named(contentCoordinateSpace))
                                } action: { frame in
                                    scrollBookkeeping.capsuleFrames[section.day] = frame
                                }
                                .onDisappear {
                                    scrollBookkeeping.capsuleFrames[section.day] = nil
                                }
                            ForEach(rows, id: \.id) { message in
                                ForEach(events?.before[message.id] ?? []) { event in
                                    TaoGroupEventRow(text: event.text)
                                        .padding(.horizontal, TaoUIMetrics.space[7])
                                }
                                row(message, layout: layout)
                                    .padding(.horizontal, TaoUIMetrics.space[7])
                            }
                        }
                    }
                    if range.upperBound >= layout.messages.count {
                        ForEach(events?.trailing ?? []) { event in
                            TaoGroupEventRow(text: event.text)
                                .padding(.horizontal, TaoUIMetrics.space[7])
                        }
                    }

                    Color.clear
                        .frame(height: 1 + TaoUIMetrics.space[4])
                        .id(Self.bottomAnchorID)
                }
                .background(TaoScrollHolder(bookkeeping: scrollBookkeeping))
                // Principle 1 "Familiar first": a chat shorter than the viewport is **bottom**-
                // anchored, the way every messenger the spec names lays one out — the newest message
                // just above the composer. `minHeight` binds only while the content is shorter than
                // the viewport, i.e. exactly when there is nothing to scroll (final audit).
                .frame(minHeight: containerHeight > 0 ? containerHeight : nil, alignment: .bottom)
                // The scroll content's own space, so a row's frame and the scroll geometry agree even
                // while a short chat sits at the bottom of the frame above.
                .coordinateSpace(name: contentCoordinateSpace)
            }
            // A chat opens at its newest message: the scroll view's first layout already sits there.
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .sheet(item: $aiRequest) { request in
                TaoAIResultSheet(request: request) { aiRequest in
                    try await model.completeAI(aiRequest)
                }
            }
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
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                timelineWidth = width
            }
            // `visibleRect` is the viewport **including** the inset areas the content scrolls
            // under (the top stack is a `safeAreaBar`, so `contentInsets.top` is ~100 here). Taking
            // its height and origin makes `distanceToBottom` exactly `contentHeight -
            // visibleRect.maxY`; `containerSize` alone would report "100 pt from the bottom" while
            // the last bubble sits on the composer. The inset is therefore already counted, and
            // `bottomInset` stays 0.
            .onScrollGeometryChange(for: TaoScrollMetrics.self) { geometry in
                TaoScrollMetrics(
                    contentHeight: geometry.contentSize.height,
                    offsetY: geometry.visibleRect.minY,
                    containerHeight: geometry.visibleRect.height,
                    bottomInset: 0
                )
            } action: { _, new in
                apply(new, proxy: proxy)
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentInsets.bottom
            } action: { _, new in
                scrollBookkeeping.bottomInset = new
            }
            .onScrollPhaseChange { _, phase in
                #if DEBUG
                TaoScrollTrace.log("phase \(phase)")
                #endif
                if phase == .tracking || phase == .interacting || phase == .decelerating {
                    scrollBookkeeping.isHeldAtBottom = false
                }
                let scrolling = phase != .idle
                if scrolling != isScrolling {
                    isScrolling = scrolling
                }
                if !scrolling {
                    rememberReadingPosition()
                    // The page a gesture came near waited for it to end (`growWindowIfNeeded`).
                    if let metrics = scrollBookkeeping.lastMetrics {
                        growWindowIfNeeded(metrics)
                    }
                }
            }
            .overlay(alignment: .top) {
                // The overlay sits inside the safe area the top stack adds: no inset of its own. The
                // fade is the capsule's alone — on the scroll view it animated whatever else changed in
                // the same pass, the content's height included, and a page laid out above the reader
                // grew in steps the scroll position could not follow.
                ZStack {
                    if let floatingDay {
                        TaoDayCapsule(date: floatingDay, isFloating: true)
                            .transition(.opacity)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .animation(.easeInOut(duration: 0.16), value: floatingDay)
            }
            // §6.1: the three chat rotors. VoiceOver's rotor jumps by message id, the same id the
            // rows carry for pin and notification jumps — so only rows the window lays out.
            .accessibilityRotor(Text(String(
                localized: "Unread Messages",
                comment: "VoiceOver rotor and the label of the unread band"
            ))) {
                ForEach(isVoiceOverRunning ? unreadRotorEntries(layout, range: range) : [], id: \.id) { entry in
                    AccessibilityRotorEntry(Text(entry.label), id: entry.id)
                }
            }
            .accessibilityRotor(Text(String(
                localized: "Voice Messages",
                comment: "VoiceOver rotor over the voice notes of a chat"
            ))) {
                ForEach(isVoiceOverRunning ? voiceRotorEntries(layout, range: range) : [], id: \.id) { entry in
                    AccessibilityRotorEntry(Text(entry.label), id: entry.id)
                }
            }
            .accessibilityRotor(Text(String(
                localized: "Pinned Messages",
                comment: "VoiceOver rotor over the pinned messages of a chat"
            ))) {
                ForEach(isVoiceOverRunning ? pinnedRotorEntries(layout, range: range) : [], id: \.id) { entry in
                    AccessibilityRotorEntry(Text(entry.label), id: entry.id)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                // The reply banner stacks above the jump button: the top edge belongs to the top
                // stack and the toast (§4.21), the trailing corner is where a floating action of
                // the timeline already lives.
                VStack(alignment: .trailing, spacing: TaoUIMetrics.space[3]) {
                    let noticeCount = model.threadReplyNoticeCount(for: contact.id)
                    if noticeCount > 0 {
                        TaoThreadNoticeBanner(count: noticeCount) {
                            model.jumpToThreadNotice(contactID: contact.id)
                        }
                        .transition(.scale(scale: 0.88).combined(with: .opacity))
                    }
                    if showsJumpButton {
                        TaoJumpButton(count: jumpCount) {
                            jump(proxy, layout: layout)
                        }
                        .transition(.scale(scale: 0.88).combined(with: .opacity))
                    }
                }
                .padding(.trailing, TaoUIMetrics.space[6])
                .padding(.bottom, TaoUIMetrics.space[5])
                .zIndex(10)
            }
            // M-MSG-03 PRESERVE: the follow trigger is the **last** id and nothing else. Watching the
            // whole id array made an older-history merge (the `around/` fetch behind a pin jump) look
            // like a new message and jump to the bottom whenever the newest root happened to be mine
            // (I3 review round 1, mirrored here at S1). Content growth — streaming deltas, edits, late
            // decodes — is followed by `apply`'s own growth-follow, which is bottom-only and throttled.
            .onChange(of: messages.last?.id) {
                followLatestIfNeeded(proxy)
            }
            .onReceive(scope.longTexts.toggles) { keepPlace($0) }
            .onChange(of: model.scrollTargetMessageID) {
                consumeScrollTarget(proxy)
            }
            .onChange(of: model.timelineJumpToLatestRequest) {
                scrollToBottom(proxy)
            }
            .onChange(of: model.timelineJumpToUnreadRequest) {
                guard let anchor = layout.bandAnchor else { return }
                scrollToBand(proxy, anchor: anchor)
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
            // The chat's `.task(id:)` calls `markChatRead`, which turns the anchor into the band —
            // sometimes a beat after this timeline appeared. Opening at the band is that late band's
            // job, not the bottom's.
            .onChange(of: model.unreadSeparatorMessageID(for: contact.id)) { _, new in
                guard let anchor = new, !didOpenAtBand, !hasSavedReadingPosition, Date().timeIntervalSince(openedAt) < 2 else { return }
                didOpenAtBand = true
                scrollToBand(proxy, anchor: anchor, fallsBackToBottom: true)
            }
            .task {
                await applyDemoStage(layout, proxy: proxy)
            }
        }
    }

    /// DEBUG only: puts the hover bar (and, for `reactionPopover`, the popover) of §4.8.7 on the
    /// bubble the spec names, because a screenshot has no pointer to hover with.
    ///
    /// It waits for the opening scroll first: a state change in the middle of the first layout pass
    /// cancels the pending `scrollTo`, and the shot then showed the top of the conversation with no
    /// hover bar on it. Waiting also means the band exists, so the staged bubble is the one the plan
    /// names (Mom's "Are you coming at 7?"). The `TaoS demo: stage` line is printed afterwards, so
    /// `mac-demo-shot.sh --expect` cannot capture before any of this has happened.
    private func applyDemoStage(_ layout: TaoTimelineLayout, proxy: ScrollViewProxy) async {
        #if DEBUG
        guard TaoDemoBubbleStage.name != nil else { return }
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        guard !Task.isCancelled else { return }
        // `-TaoSDemoStage table`: park on the markdown table, which a chat that opens at its latest
        // message keeps above the viewport (§4.9 has no other way to be photographed).
        if let table = TaoDemoBubbleStage.tableMessageID(messages: messages) {
            window.ensureIncludes(table, in: layout.messages, height: Self.estimatedHeight)
            scroll(proxy, to: table) { .center }
            try? await Task.sleep(nanoseconds: 400_000_000)
            if let name = TaoDemoBubbleStage.name {
                TaoDemoDirector.stage(name)
            }
            return
        }
        guard let staged = TaoDemoBubbleStage.stagedMessageID(
            messages: messages,
            bandAnchor: model.unreadSeparatorMessageID(for: contact.id) ?? layout.bandAnchor
        ) else { return }
        stagedHoverMessageID = staged
        if TaoDemoBubbleStage.opensReactionPopover {
            reactingMessageID = staged
        }
        if let name = TaoDemoBubbleStage.name {
            TaoDemoDirector.stage(name)
        }
        #endif
    }

    // MARK: Rows

    @ViewBuilder
    private func row(_ message: TaoChatMessage, layout: TaoTimelineLayout) -> some View {
        if layout.bandAnchor == message.id {
            TaoUnreadBand(isThreadReplies: model.unreadSeparatorIsThreadReply(for: contact.id))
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

        TaoMessageRow(
            model: model,
            message: message,
            position: layout.position(of: message),
            maxWidth: bubbleMaxWidth(isOutgoing: message.isOutgoing),
            isHighlighted: highlightedMessageID == message.id,
            isScrolling: isScrolling,
            forcesHoverBar: forcesHoverBar(message),
            reactingMessageID: $reactingMessageID,
            onAIRequest: { aiRequest = $0 }
        )
        .equatable()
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

    private func forcesHoverBar(_ message: TaoChatMessage) -> Bool {
        #if DEBUG
        return stagedHoverMessageID == message.id
        #else
        return false
        #endif
    }

    private func bubbleMaxWidth(isOutgoing: Bool) -> CGFloat {
        let container = timelineWidth - 2 * TaoUIMetrics.space[7]
        guard container > 0 else { return 520 }
        return TaoBubbleWidth.maxWidth(container: container, isOutgoing: isOutgoing)
    }

    // MARK: Holding the content still

    /// SwiftUI keeps the scroll offset, not what is on screen, when something **above** the viewport
    /// changes height: a page of older messages rendered above, an image decoding, an edit. So one
    /// message on screen is held — the topmost one wholly in view, or else the one under the top edge
    /// — with where it sits against that edge; when its place in the content moves, it is scrolled
    /// back to the same spot (`TaoScrollHolder`). Growth below it (a streaming answer, a new message) never
    /// moves it. A view held at the bottom is the follow's to place, and an opening owns the position
    /// until it lands.
    private func rowMoved(_ id: UUID, from old: CGRect, to new: CGRect) {
        let bookkeeping = scrollBookkeeping
        bookkeeping.contentFrames[id] = new
        guard id == bookkeeping.anchorID else { return }
        let delta = new.minY - bookkeeping.anchorContentTop
        bookkeeping.anchorContentTop = new.minY
        // A chat shorter than the viewport has nothing to scroll: its rows move as the viewport does.
        guard abs(delta) >= 0.5, !isOpening, !bookkeeping.isHeldAtBottom,
              bookkeeping.contentHeight > containerHeight + 1 else { return }
        #if DEBUG
        TaoScrollTrace.log(String(
            format: "restore d=%.1f anchor=%@ at=%.1f", delta, TaoScrollTrace.short(id), bookkeeping.anchorOffset
        ))
        #endif
        if bookkeeping.restoringSince == nil {
            bookkeeping.restoringSince = Date()
        }
        // `TaoScrollHolder` moves the clip view by as much in AppKit's layout pass that follows this
        // update — after SwiftUI has laid the rows out and before the frame is drawn.
        bookkeeping.pendingClipShift += delta
        bookkeeping.visibleTop += delta
        bookkeeping.holder?.needsLayout = true
    }

    /// Picks the held message (see `rowMoved`) and notes where it sits against the top edge — but
    /// never while it is being put back, until it is back (or that is given up on).
    private func refreshAnchor() {
        let bookkeeping = scrollBookkeeping
        let edge = bookkeeping.visibleTop + readingViewport.topInset
        let viewport = containerHeight - readingViewport.topInset - bookkeeping.bottomInset
        if let restoring = bookkeeping.restoringSince {
            if let id = bookkeeping.anchorID, let frame = bookkeeping.contentFrames[id],
               abs(frame.minY - edge - bookkeeping.anchorOffset) >= 1,
               Date().timeIntervalSince(restoring) < 0.5 {
                return
            }
            bookkeeping.restoringSince = nil
        }
        var whole: (id: UUID, frame: CGRect)?
        var crossing: (id: UUID, frame: CGRect)?
        for (id, frame) in bookkeeping.contentFrames where frame.maxY > edge && frame.height > 0 {
            if frame.minY >= edge, frame.maxY <= edge + viewport {
                if whole == nil || frame.minY < whole!.frame.minY { whole = (id, frame) }
            } else if frame.minY < edge {
                if crossing == nil || frame.minY > crossing!.frame.minY { crossing = (id, frame) }
            }
        }
        guard let held = whole ?? crossing else {
            bookkeeping.anchorID = nil
            return
        }
        bookkeeping.anchorID = held.id
        bookkeeping.anchorContentTop = held.frame.minY
        bookkeeping.anchorOffset = held.frame.minY - edge
    }

    /// A page more of the history once the reader comes within `growthReach` of the top of what is
    /// rendered — or of its bottom, when a jump far up detached the window from the newest message.
    /// The rows added above move the anchor down, and `rowMoved` keeps the screen where it was.
    /// Only between gestures: a trackpad gesture or its momentum goes on from where it started, and
    /// a position moved under it was put back a moment later — the page threw the reader thousands
    /// of points up and down. `onScrollPhaseChange` asks again when the view comes to rest.
    private func growWindowIfNeeded(_ metrics: TaoScrollMetrics) {
        let bookkeeping = scrollBookkeeping
        let roots = model.timelineLayout(for: contact.id).messages
        guard !isOpening, !isScrolling, !bookkeeping.isHeldAtBottom, bookkeeping.pendingGrowth == nil,
              bookkeeping.restoringSince == nil, bookkeeping.pendingClipShift == 0,
              Date().timeIntervalSince(bookkeeping.lastGrowth) > 0.3,
              metrics.containerHeight > 0 else { return }
        var grown = window
        if metrics.contentHeight < metrics.containerHeight + Self.growthReach
            || metrics.offsetY + readingViewport.topInset < Self.growthReach {
            // A page of short messages that does not fill the viewport leaves nothing to scroll, so
            // older rows are added until it does.
            guard grown.growUp(roots, height: Self.estimatedHeight) else { return }
        } else if metrics.distanceToBottom < Self.growthReach, !window.reachesLatest(in: roots) {
            guard grown.growDown(roots, height: Self.estimatedHeight) else { return }
        } else {
            return
        }
        #if DEBUG
        TaoScrollTrace.log("grow \(grown.range(in: roots, height: Self.estimatedHeight)) of \(roots.count)")
        #endif
        bookkeeping.pendingGrowth = metrics.contentHeight
        bookkeeping.lastGrowth = Date()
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
        guard !isOpening, model.selectedContactID == contact.id, !messages.isEmpty,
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
        window.ensureIncludes(id, in: model.timelineLayout(for: contact.id).messages, height: Self.estimatedHeight)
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

    /// Where a chat opens (§4.7.6): explicit jump, saved reading position, unread band, then the
    /// latest message. Each scroll is still issued twice (next runloop + 50 ms, M-MSG-02 PRESERVE).
    private func openPosition(_ proxy: ScrollViewProxy, layout: TaoTimelineLayout) {
        if model.scrollTargetMessageID != nil, consumeScrollTarget(proxy) {
            return
        }
        guard !messages.isEmpty else { return }
        if restoreReadingPosition(proxy) { return }
        if let anchor = layout.bandAnchor {
            // The anchor needs the viewport height, which the scroll geometry only reports after
            // the first layout pass; `apply` re-issues this scroll as soon as it knows it.
            didOpenAtBand = true
            scrollToBand(proxy, anchor: anchor, fallsBackToBottom: true)
            return
        }
        scrollToBottom(proxy)
    }

    /// Open (or jump) at the band. The **message** the band sits above is the target the stack can
    /// always resolve; `"unread-band"` is the refinement (a lone `"unread-band"` scroll silently did
    /// nothing and left the chat at the top of its history — M-MSG-02 PRESERVE).
    private func scrollToBand(_ proxy: ScrollViewProxy, anchor: UUID, fallsBackToBottom: Bool = false) {
        readingRestoreTask?.cancel()
        readingRestoreTask = nil
        isOpening = false
        window.ensureIncludes(anchor, in: model.timelineLayout(for: contact.id).messages, height: Self.estimatedHeight)
        // Away from the bottom on purpose: a view still pinned would follow the bottom instead.
        unpinFromBottom()
        pendingBandAnchor = anchor
        // Before the first layout pass the viewport height is unknown and the anchor point is a
        // guess; `apply` re-issues this scroll with the measured height (and clears the flag, so
        // the re-issue cannot loop).
        needsBandPosition = containerHeight <= 0
        let pass = { @MainActor in
            proxy.scrollTo(anchor, anchor: bandMessageAnchorPoint)
            proxy.scrollTo(Self.unreadBandID, anchor: bandAnchorPoint)
        }
        // M-MSG-02 PRESERVE: every scroll is still issued twice (next runloop + 50 ms).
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

    /// The band sits 8 pt below the day capsule, below the top stack, and never lower than 40 % of
    /// the viewport.
    private var bandAnchorPoint: UnitPoint {
        guard containerHeight > 0 else { return UnitPoint(x: 0.5, y: 0.4) }
        return UnitPoint(
            x: 0.5,
            y: min(0.4, (readingViewport.topInset + TaoUIMetrics.dayCapsuleHeight + 8) / containerHeight)
        )
    }

    /// The same position expressed for the anchor **message**: the band row sits directly above it,
    /// so the message starts one band-row lower than the band does.
    private var bandMessageAnchorPoint: UnitPoint {
        guard containerHeight > 0 else { return UnitPoint(x: 0.5, y: 0.4) }
        return UnitPoint(
            x: 0.5,
            y: min(0.4, (readingViewport.topInset + TaoUIMetrics.dayCapsuleHeight + 8 + bandRowHeight) / containerHeight)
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
    private func apply(_ metrics: TaoScrollMetrics, proxy: ScrollViewProxy) {
        let bookkeeping = scrollBookkeeping
        bookkeeping.visibleTop = metrics.offsetY
        bookkeeping.lastMetrics = metrics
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
        let reachesLatest = window.reachesLatest(in: model.timelineLayout(for: contact.id).messages)
        let nearBottom = reachesLatest && metrics.isNearBottom(threshold: Self.nearBottomThreshold)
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
        // While a gesture or its momentum moves the view it alone decides: following the bottom under
        // it pulled every scroll away from the latest message straight back, as the rows it uncovered
        // measured themselves — the view jumped to and fro.
        if !isScrolling, isNearBottom {
            if bookkeeping.isHeldAtBottom {
                // A scroll to the latest message follows the end, at once, while the rows there
                // finish (late images, the first pass of a long answer) — until the view is moved.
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
    private func noteBandIfOnScreen(_ metrics: TaoScrollMetrics) {
        guard !didReachBand, let band = scrollBookkeeping.bandFrame, band.height > 0 else { return }
        let top = metrics.offsetY + readingViewport.topInset
        let bottom = metrics.offsetY + metrics.containerHeight - scrollBookkeeping.bottomInset
        if band.maxY > top, band.minY < bottom {
            didReachBand = true
        }
    }

    #if DEBUG
    /// `-TaoSScrollTrace YES`: the metrics, the follow state and the window.
    private func traceGeometry(_ metrics: TaoScrollMetrics) {
        guard TaoScrollTrace.isEnabled else { return }
        let bookkeeping = scrollBookkeeping
        let roots = model.timelineLayout(for: contact.id).messages
        let range = window.range(in: roots, height: Self.estimatedHeight)
        let edge = metrics.offsetY + readingViewport.topInset
        let bottom = metrics.offsetY + metrics.containerHeight - bookkeeping.bottomInset
        let visible = bookkeeping.contentFrames.values.filter { $0.maxY > edge && $0.minY < bottom }.count
        let anchor = bookkeeping.anchorID.flatMap { bookkeeping.contentFrames[$0] }
        TaoScrollTrace.log(String(
            format: "geo off=%.1f ch=%.1f vh=%.1f d2b=%.1f scrolling=%d near=%d held=%d open=%d vis=%d anchor=%@@%.1f rows=%d win=%d-%d/%d",
            metrics.offsetY, metrics.contentHeight, metrics.containerHeight,
            metrics.distanceToBottom + bookkeeping.bottomInset,
            isScrolling ? 1 : 0, isNearBottom ? 1 : 0, bookkeeping.isHeldAtBottom ? 1 : 0, isOpening ? 1 : 0,
            visible, TaoScrollTrace.short(bookkeeping.anchorID), (anchor?.minY ?? 0) - edge,
            bookkeeping.contentFrames.count, range.lowerBound, range.upperBound, roots.count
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
        TaoScrollTrace.log("showBottom held=\(scrollBookkeeping.isHeldAtBottom ? 1 : 0) chase=\(scrollBookkeeping.chaseSteps)")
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

    /// A new last root follows when the view is near the bottom or the message is mine — including
    /// a message self-synced from a sibling device (M-MSG-02 PRESERVE).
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
        // it (design-spec §4.7.4, M2 → M3 carried requirement). Clearing it here swallows the jump.
        guard messages.contains(where: { $0.id == target }) else { return false }
        readingRestoreTask?.cancel()
        isOpening = false
        hasSavedReadingPosition = true
        unpinFromBottom()
        // docs/client-ui.md §4.9.2: what is looked for may be in the folded part.
        scope.longTexts.reveal(target)
        window.ensureIncludes(target, in: model.timelineLayout(for: contact.id).messages, height: Self.estimatedHeight)
        // **Changed** from `.bottom` (M-MSG-05): the target is centred, so it is never hidden under
        // the composer, and it flashes for 1.2 s.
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
    private func jump(_ proxy: ScrollViewProxy, layout: TaoTimelineLayout) {
        if let anchor = layout.bandAnchor, !didReachBand {
            scrollToBand(proxy, anchor: anchor)
            return
        }
        scrollToBottom(proxy)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        guard !messages.isEmpty else { return }
        #if DEBUG
        TaoScrollTrace.log("scrollToBottom")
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
        // A forced scroll to the latest message drops the pages read above it (iOS I-MSG-03).
        window.reset(model.timelineLayout(for: contact.id).messages, height: Self.estimatedHeight)
        scrollBookkeeping.isHeldAtBottom = true
        scrollBookkeeping.chaseSteps = 0
        // M-MSG-02 PRESERVE: twice (next runloop + 50 ms); the follow takes over while the rows at
        // the end finish.
        DispatchQueue.main.async { showBottom(proxy) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { showBottom(proxy) }
    }

    /// M-MSG-02 PRESERVE: every scroll is issued twice (next runloop + 50 ms). The anchor is
    /// recomputed for the second pass, because the band's anchor depends on the viewport height,
    /// which the scroll geometry only reports once the first pass has run.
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

    // MARK: Rotors (§6.1)

    private struct RotorEntry: Identifiable {
        let id: UUID
        let label: String
    }

    private func unreadRotorEntries(_ layout: TaoTimelineLayout, range: Range<Int>) -> [RotorEntry] {
        let rendered = layout.messages[range]
        guard let anchor = layout.bandAnchor,
              let index = rendered.firstIndex(where: { $0.id == anchor }) else { return [] }
        return rendered[index...].map { RotorEntry(id: $0.id, label: $0.previewText) }
    }

    private func voiceRotorEntries(_ layout: TaoTimelineLayout, range: Range<Int>) -> [RotorEntry] {
        layout.messages[range]
            .filter { $0.audio != nil }
            .map { message in
                RotorEntry(
                    id: message.id,
                    label: message.audio?.description?.nilIfEmpty
                        ?? String(localized: "Voice message", comment: "Placeholder for a voice note")
                )
            }
    }

    private func pinnedRotorEntries(_ layout: TaoTimelineLayout, range: Range<Int>) -> [RotorEntry] {
        guard !model.pins(for: contact.id).isEmpty else { return [] }
        return layout.messages[range]
            .filter { model.pin(for: $0) != nil }
            .map { RotorEntry(id: $0.id, label: $0.previewText) }
    }
}

/// The capsule of one day (G-03, spec §4.7.6): inline at the start of the day's messages, and a
/// floating copy over the top edge while the day it names scrolls past. Glass, because it floats over
/// the conversation (spec §2.6).
struct TaoDayCapsule: View {
    let date: Date
    /// The copy over the top edge: just the capsule, no row around it.
    var isFloating = false

    var body: some View {
        Text(TaoUIDate.daySeparator(date))
            .font(.caption.weight(.semibold))
            .foregroundStyle(TaoUIColor.incomingSecondary)
            .padding(.horizontal, TaoUIMetrics.space[4])
            .frame(height: TaoUIMetrics.dayCapsuleHeight)
            .taoGlass(Capsule())
            .frame(maxWidth: .infinity)
            .padding(.vertical, TaoUIMetrics.space[2])
            .accessibilityAddTraits(isFloating ? [] : .isHeader)
    }
}

/// "Unread Messages" — the full-width band that marks where reading stopped (G-07, spec §4.7.6).
struct TaoUnreadBand: View {
    /// A band anchored on a thread root whose unread messages are replies reads differently.
    var isThreadReplies = false
    @Environment(\.colorSchemeContrast) private var contrast

    /// What the opening scroll assumes the band row is worth before it has been measured: the label
    /// (footnote) with `space[2]` above and below, plus the row's own 10 / 6 pt paddings.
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

/// Jump to the latest message (M-MSG-03): a 36 pt glass circle with a count of what arrived while
/// the user was reading further up. Replaces the pre-redesign accent circle; the tooltip and the
/// VoiceOver label stay "Jump to latest" (M-A11Y-01 PRESERVE).
struct TaoJumpButton: View {
    var count: Int = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(TaoUIColor.accentText)
                .frame(width: TaoUIMetrics.jumpButton, height: TaoUIMetrics.jumpButton)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .taoGlass(Circle(), interactive: true)
        .overlay(alignment: .topTrailing) {
            if count > 0 {
                TaoUnreadBadge(count: count)
                    .offset(x: 6, y: -4)
                    .accessibilityHidden(true)
            }
        }
        .help("Jump to latest")
        .accessibilityLabel(Text(accessibilityLabel))
    }

    private var accessibilityLabel: String {
        guard count > 0 else { return String(localized: "Jump to latest") }
        return String(
            localized: "Jump to latest, \(count) new messages",
            comment: "Accessibility label of the jump button when messages arrived below the viewport"
        )
    }
}

/// "New Replies in a Thread" — the floating banner for replies that landed in a thread of the open
/// chat while its unread count was suppressed (the chat is on screen, §7.2 G-09) and the timeline
/// follows only roots. Same glass and transition as the jump button, stacked above it; the tap
/// opens the thread and scrolls the root into view with the flash highlight.
struct TaoThreadNoticeBanner: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: TaoUIMetrics.space[2]) {
                Image(systemName: "bubble.left.and.bubble.right")
                Text(String(
                    localized: "New Replies in a Thread",
                    comment: "Floating banner over the timeline when a thread of the open chat got replies"
                ))
                TaoUnreadBadge(count: count)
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
        .help("Open the thread")
        .accessibilityLabel(Text(String(
            localized: "New replies in a thread, \(count) new",
            comment: "Accessibility label of the thread-reply banner over the timeline"
        )))
    }
}

#if DEBUG
/// `-TaoSScrollTrace YES` (DEBUG builds): one stdout line per scroll event of the timeline — the
/// numbers behind a jump or an empty screen, for a run that can be compared with the next.
nonisolated enum TaoScrollTrace {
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
final class TaoScrollBookkeeping {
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
    /// gesture or a scroll elsewhere moves it.
    var isHeldAtBottom = false
    var chaseSteps = 0
    /// `rowMoved`'s held message: where it starts in the content and where it sits against the top
    /// edge; and since when it is being scrolled back there.
    var anchorID: UUID?
    var anchorContentTop: CGFloat = 0
    var anchorOffset: CGFloat = 0
    var restoringSince: Date?
    /// What the held message moved by, for `TaoScrollHolder` to scroll by in the next layout pass.
    var pendingClipShift: CGFloat = 0
    weak var holder: NSView?
    var lastGrowth = Date.distantPast
    /// The content height when the render window last grew, until the page shows up in it.
    var pendingGrowth: CGFloat?
    /// The last scroll geometry, for the page a gesture came near (`growWindowIfNeeded`).
    var lastMetrics: TaoScrollMetrics?
    /// The composer's inset under the visible rect, and whether the view rests at the very bottom.
    var bottomInset: CGFloat = 0
    var isAtBottom = true
}

/// Moves the timeline's clip view by `pendingClipShift` (see `TaoTimeline.rowMoved`) from AppKit's
/// layout pass: SwiftUI lays the rows out first, this view's layout runs after that and before the
/// frame is drawn, so the page above and the scroll that keeps the reader in place arrive together.
/// Set from inside SwiftUI's update instead, the origin was put back at the end of the update; asked
/// of SwiftUI (`scrollTo`), it was applied an update late — the reader saw the page for a frame, or
/// the end of the chat. The scroll view takes the new origin like a gesture's, so it sticks.
private struct TaoScrollHolder: NSViewRepresentable {
    let bookkeeping: TaoScrollBookkeeping

    func makeNSView(context: Context) -> Holder {
        let view = Holder()
        view.bookkeeping = bookkeeping
        bookkeeping.holder = view
        return view
    }

    func updateNSView(_ nsView: Holder, context: Context) {
        nsView.bookkeeping = bookkeeping
        bookkeeping.holder = nsView
    }

    final class Holder: NSView {
        weak var bookkeeping: TaoScrollBookkeeping?
        #if DEBUG
        /// `-TaoSScrollTrace YES`: what each display refresh drew — the clip view's origin and the
        /// document's height — so a shift that lands a frame late shows as a tick between the two.
        private var link: CADisplayLink?
        private var drawn = (origin: CGFloat(0), height: CGFloat(0))

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard TaoScrollTrace.isEnabled, window != nil, link == nil else { return }
            link = displayLink(target: self, selector: #selector(tick(_:)))
            link?.add(to: .main, forMode: .common)
        }

        @objc private func tick(_ link: CADisplayLink) {
            guard let scrollView = enclosingScrollView else { return }
            let now = (origin: scrollView.contentView.bounds.origin.y, height: scrollView.documentView?.frame.height ?? 0)
            guard now != drawn else { return }
            drawn = now
            TaoScrollTrace.log(String(format: "vsync origin=%.1f doc=%.1f", now.origin, now.height))
        }
        #endif

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            guard let bookkeeping, bookkeeping.pendingClipShift != 0,
                  let scrollView = enclosingScrollView else { return }
            let shift = bookkeeping.pendingClipShift
            bookkeeping.pendingClipShift = 0
            let clipView = scrollView.contentView
            var origin = clipView.bounds.origin
            origin.y += clipView.isFlipped ? shift : -shift
            clipView.scroll(to: origin)
            scrollView.reflectScrolledClipView(clipView)
            #if DEBUG
            TaoScrollTrace.log(String(format: "holder shift %.1f origin=%.1f", shift, clipView.bounds.origin.y))
            #endif
        }
    }
}
