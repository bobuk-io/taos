//
//  TaoIOSBubble.swift
//  TaoSiOS
//
//  The message row and everything that hangs off it (design-spec §4.8, §4.13, §4.14.1): the bubble,
//  its footer layout, the reaction chips and who reacted, the bot keyboard, the thread link, the
//  swipe-to-thread recogniser, the iPad pointer hover bar with its quick-reaction popover, and the
//  one context-menu list.
//
//  Split out of TaoIOSContentView.swift in step 0a-3; rewritten in I3. Step I4 put the media leaves
//  (`TaoIOSBubbleMediaImage`, `TaoIOSVoiceRow`, `TaoIOSMessageFile`) on the media viewer, Quick Look
//  and the one playback controller, and added items 10–11 of §4.14.1 (Share…, Save to Photos).
//

import Foundation
import SwiftUI
import UIKit

// MARK: - Row

/// One timeline row: the bubble plus everything the spec puts **below** it — reaction chips, the bot
/// keyboard and the thread link (§4.8.2). They are tappable controls and therefore siblings of the
/// bubble, not children of its double-tap layer (§4.8.6).
struct TaoIOSMessageRow: View, Equatable {
    @Environment(\.taoScope) private var scope
    @Bindable var model: TaoIOSModel
    let message: TaoIOSChatMessage
    var position = TaoUIGroupPosition(isFirst: true, isLast: true)
    /// The width limit of §4.8.1, measured once by the timeline and passed down as a plain value.
    let maxWidth: CGFloat
    var showsThreadSummary = true
    /// False for replies inside a thread: the two thread items make no sense there (UX-22).
    var allowsThreadActions = true
    /// The thread view's root when this row is in a thread view: there the reply doors quote into
    /// that thread's composer and Reply in Thread is not offered (docs/client.md "Replies").
    var threadRoot: TaoIOSChatMessage? = nil
    var isHighlighted = false
    var isScrolling = false
    /// DEBUG demo stages only (`-TaoSDemoStage hover`): a screenshot has no pointer to hover with.
    var forcesHoverBar = false
    /// List-level state, so only one quick-reaction popover is ever presented (§4.13, iPad).
    @Binding var reactingMessageID: UUID?
    /// §4.14.1 item 3 — the sheet is hosted by the timeline, never by a lazy row.
    let selectText: (TaoIOSChatMessage) -> Void
    var onAIRequest: ((TaoAIRequest) -> Void)? = nil

    /// A pin started from this menu spins the pinned bar (spec §4.7.4).
    @EnvironmentObject private var pinActivity: TaoIOSPinActivity
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// §6 RTL: swipe-to-thread follows the **reading** direction, so the recogniser, the bubble's
    /// offset and the cue all mirror with the layout.
    @Environment(\.layoutDirection) private var layoutDirection

    /// +1 left-to-right, −1 right-to-left.
    private var layoutSign: CGFloat { layoutDirection == .rightToLeft ? -1 : 1 }
    /// §4.20: the media viewer, Quick Look and the share sheet belong to the surface, never to a lazy
    /// row that can be torn down while its sheet is up (step I4).
    @Environment(\.taoIOSMedia) private var media
    /// The message's only inline markdown image once it has loaded, so Copy Image / Save to Photos /
    /// Share… can reach it from the menu (§4.14 image-items rule, step F). The twin of
    /// `TaoBubble.inlineImage` on the Mac.
    @State private var inlineImage: TaoIOSImageAttachment?
    /// The two halves of one hover region (§4.8.7): the bubble and the bar beside it.
    @State private var isHoveringBubble = false
    @State private var isHoveringBar = false
    @State private var showsHoverBar = false
    @State private var hoverTask: Task<Void, Never>?
    /// §6.1 "Show Reactions": the reactor list a VoiceOver user can reach without a long-press.
    @State private var showsReactorList = false
    @State private var showsMessageDetails = false
    /// §4.14.8: Delete… asks first.
    @State private var isConfirmingDelete = false
    /// The bubble's own (hugging) width, so the bot keyboard is never narrower than it (§4.8.8).
    @State private var bubbleWidth: CGFloat = 0
    /// The bubble is taller than its menu's preview may be (`menuPreviewHeight`).
    @State private var isTallerThanMenuPreview = false
    /// Swipe toward the leading edge to Reply in Thread (§4.8.6): how far the finger has dragged,
    /// 0…64 pt. A **progress**, not a view-space offset, so one number works in both reading
    /// directions (§6 RTL).
    @State private var swipeProgress: CGFloat = 0
    @State private var swipeThresholdCount = 0
    /// The local "tapped" lock of a bot keyboard, set only after the model accepts (§7.3 #2).
    @State private var pendingButtonID: String?
    @State private var pendingButtonDeadline: Task<Void, Never>?
    @State private var miniAppLaunch: TaoMiniAppLaunch?
    @State private var miniAppError: String?
    /// The haptic triggers of §2.8 (`.selection` on a reaction, `.impact(.light)` on a bot button).
    @State private var reactionFeedbackCount = 0
    @State private var buttonFeedbackCount = 0
    @State private var pinFeedbackCount = 0
    /// A blocked member's message in We or a group, opened by its Show (§4.22.10).
    @State private var revealsBlocked = false

    /// The timeline lays out every row of its render window and re-runs its body on every geometry
    /// settle, near-bottom change and model publish; without this each of those passes rebuilt every
    /// bubble in the window (the closures and the `@Binding` compare as changed). The model is
    /// `@Observable` and tracked by the row itself, so comparing the plain inputs is enough; of the
    /// binding only "is it this row" matters. The twin of `TaoMessageRow.==`.
    static func == (lhs: TaoIOSMessageRow, rhs: TaoIOSMessageRow) -> Bool {
        lhs.model === rhs.model
            && lhs.message == rhs.message
            && lhs.position == rhs.position
            && lhs.maxWidth == rhs.maxWidth
            && lhs.showsThreadSummary == rhs.showsThreadSummary
            && lhs.allowsThreadActions == rhs.allowsThreadActions
            && lhs.threadRoot?.id == rhs.threadRoot?.id
            && lhs.isHighlighted == rhs.isHighlighted
            && lhs.isScrolling == rhs.isScrolling
            && lhs.forcesHoverBar == rhs.forcesHoverBar
            && (lhs.reactingMessageID == lhs.message.id) == (rhs.reactingMessageID == rhs.message.id)
            && (lhs.onAIRequest != nil) == (rhs.onAIRequest != nil)
    }

    /// One line of the bubble's body text, for the footer layout (§4.8.4). Recomputed whenever the
    /// Dynamic Type size changes, which is why it is a function of the environment value.
    private var singleLineHeight: CGFloat { bodyFont.lineHeight }

    private var bodyFont: UIFont {
        UIFont.preferredFont(
            forTextStyle: .body,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        )
    }

    private var parsedText: TaoIOSParsedMessage {
        message.parsedMessage
    }

    private var isOutgoing: Bool {
        message.isOutgoing
    }

    /// The message's buttons, less any Mini App button that did not come from a bot.
    private var shownButtons: [TaoIOSMessageButton] {
        TaoMessageButton.shown(parsedText.buttons, miniAppsAllowed: model.mayOpenMiniApps(
            authorAccountID: message.authorAccountID, chatID: message.contactID, isOutgoing: message.isOutgoing))
    }

    /// docs/client.md "Blocking and reporting": a blocked member's message in We or a group.
    private var isCollapsedAsBlocked: Bool {
        !revealsBlocked && !isOutgoing
            && model.collapsesAsBlocked(authorAccountID: message.authorAccountID, chatID: message.contactID)
    }

    private var alignment: Alignment {
        isOutgoing ? .trailing : .leading
    }

    var body: some View {
        #if DEBUG
        let _ = TaoIOSPerf.shared.record("rowBody")
        #endif
        // One read per body pass instead of one per use (risk register R11): the chips below ask for
        // it twice, and `bubbleAccessibility` takes it as a parameter for the same reason.
        let rowSummaries = summaries
        HStack(spacing: 0) {
            if isOutgoing {
                Spacer(minLength: TaoUIMetrics.minHitTarget + 4)
            }

            VStack(alignment: isOutgoing ? .trailing : .leading, spacing: TaoUIMetrics.space[1]) {
                if let origin = message.forwardedFrom {
                    TaoIOSForwardedHeader(name: model.forwardedName(for: origin))
                        .frame(maxWidth: maxWidth, alignment: alignment)
                }

                // We: the author over the first bubble of each of their runs (design-spec §4.17.1).
                if position.isFirst, let author = message.authorAccountID {
                    TaoWeAuthorHeader(name: model.weAuthorName(author), isBot: model.isGroupBot(author, in: message.contactID))
                        .frame(maxWidth: maxWidth, alignment: alignment)
                }

                if isCollapsedAsBlocked {
                    TaoBlockedMessageNotice(maxWidth: maxWidth, alignment: alignment) { revealsBlocked = true }
                } else {
                    bubble
                }

                if let caption = TaoUIMessageOrigin.caption(for: message.origin) {
                    TaoIOSOriginCaption(
                        text: caption,
                        systemImage: TaoUIMessageOrigin.systemImage(for: message.origin),
                        detail: TaoUIMessageOrigin.detail(for: message.origin)
                    )
                    .frame(maxWidth: maxWidth, alignment: alignment)
                }

                if !rowSummaries.isEmpty {
                    TaoIOSReactionChips(
                        summaries: rowSummaries,
                        isOutgoing: isOutgoing,
                        maxWidth: maxWidth
                    ) { emoji in
                        toggleReaction(emoji)
                    }
                }

                // We has no buttons (docs/protocol.md "Message features in We").
                if !shownButtons.isEmpty, !isWeMessage, !isCollapsedAsBlocked {
                    TaoIOSBotKeyboard(
                        message: message,
                        buttons: shownButtons,
                        maxWidth: maxWidth,
                        bubbleWidth: bubbleWidth,
                        pendingButtonID: pendingButtonID,
                        tap: tapButton(_:),
                        model: model
                    )
                }

                if let secretRequest = message.secretRequest, !isCollapsedAsBlocked {
                    TaoIOSSecretRequestButton(
                        isAnswered: model.isSecretRequestAnswered(secretRequest.requestID)
                    ) {
                        model.beginSecretEntry(for: message)
                    }
                    .frame(maxWidth: maxWidth, alignment: alignment)
                }

                if showsThreadSummary, message.threadReplyCount > 0, let summary = message.threadSummary {
                    TaoIOSThreadLink(
                        count: message.threadReplyCount,
                        summary: summary,
                        lastReplyDate: model.threadMessages(for: message).last?.timestamp,
                        hasNotice: model.hasThreadReplyNotice(for: message)
                    ) {
                        model.openThread(for: message)
                    }
                    .frame(maxWidth: maxWidth, alignment: alignment)
                }
            }

            if !isOutgoing {
                Spacer(minLength: TaoUIMetrics.minHitTarget + 4)
            }
        }
        // §6.1: the row is a container; the bubble inside it carries the sentence, and the buttons,
        // chips, play button and thread link stay separately focusable (fixes UX-71).
        .accessibilityElement(children: .contain)
        .sensoryFeedback(.selection, trigger: reactionFeedbackCount)
        .sensoryFeedback(.impact(weight: .light), trigger: buttonFeedbackCount)
        .sensoryFeedback(.selection, trigger: pinFeedbackCount)
        .sensoryFeedback(.impact(weight: .light), trigger: swipeThresholdCount)
        .taoMiniAppCover(item: $miniAppLaunch) { launch in
            TaoMiniAppSheet(
                launch: launch,
                close: { miniAppLaunch = nil },
                getState: { try await model.miniAppState(instanceID: launch.instanceID) },
                setState: { state, version in
                    try await model.setMiniAppState(instanceID: launch.instanceID, state: state, expectedVersion: version)
                },
                sendEvent: { event in try await model.sendMiniAppEvent(instanceID: launch.instanceID, event: event) },
                pinControl: AnyView(TaoMiniAppHeaderControl(model: model, instanceID: launch.instanceID, title: launch.title)),
                titleIcon: AnyView(TaoMiniAppIconView(model: model, instanceID: launch.instanceID, title: launch.title, size: 30)),
                origin: model.miniAppOrigin(instanceID: launch.instanceID, buttonTitle: launch.title,
                                            senderAccountID: message.authorAccountID ?? message.contactID)
            )
        }
        .alert("Mini App", isPresented: Binding(
            get: { miniAppError != nil },
            set: { if !$0 { miniAppError = nil } }
        )) {
            Button("OK") { miniAppError = nil }
        } message: {
            Text(miniAppError ?? String(localized: "Could not open Mini App."))
        }
    }

    // MARK: Bubble

    private var bubble: some View {
        bubbleSurface
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                bubbleWidth = width
            }
            .onGeometryChange(for: Bool.self) { [menuPreviewHeight] proxy in
                proxy.size.height > menuPreviewHeight
            } action: { isTaller in
                isTallerThanMenuPreview = isTaller
            }
            // Hover, the menu and the bar hang off the **hugging** bubble, not off the width cap
            // below: a short bubble's hover bar sits beside the bubble, not beside the 520 pt frame.
            .onHover { hovering in
                isHoveringBubble = hovering
                hoverChanged()
            }
            .contextMenu {
                menuItems
            } preview: {
                // §4.14.1: the preview is the bubble alone — no chips, no keyboard, no thread link.
                Group {
                    if isTallerThanMenuPreview, !isMediaOnlyBubble {
                        bubbleBeginning
                    } else {
                        bubbleSurface
                            .frame(maxWidth: maxWidth, alignment: alignment)
                    }
                }
                .padding(TaoUIMetrics.space[1])
            }
            .overlay(alignment: isOutgoing ? .topLeading : .topTrailing) {
                hoverBarOverlay
            }
            // §4.8.6: the bubble follows the finger up to 64 pt; §2.8 Reduce Motion is "icon only,
            // bubble does not move". With motion the offset sits on the **hugging** bubble and the
            // cue is a background of the same (unmoved) bounds, so the glyph is literally revealed in
            // the gap the bubble vacates at its own trailing edge — for an incoming bubble too.
            // Overlaying it on the max-width frame instead put it at the far right of the 295 pt cap,
            // ~16 pt past the row's inset and at the screen edge (I3 review round 1).
            // Under Reduce Motion nothing vacates anything, so that same background would stay behind
            // the bubble's opaque fill and never be seen — only the haptic and the commit would be
            // left (I3 review round 2). There the cue is drawn **over** the bubble's trailing edge
            // instead, on its own paper disc, so it reads on ink and on paper alike.
            .offset(x: reduceMotion ? 0 : -swipeProgress * layoutSign)
            .background(alignment: .trailing) { if !reduceMotion { swipeCue } }
            .overlay(alignment: .trailing) { if reduceMotion { swipeCue } }
            .frame(maxWidth: maxWidth, alignment: alignment)
            .modifier(TaoIOSSwipeToThreadModifier(
                isEnabled: canSwipeToThread,
                directionSign: layoutSign,
                progress: $swipeProgress,
                onThreshold: { swipeThresholdCount += 1 },
                // docs/client.md "Replies": the chat's default reply — a quote, or Reply in Thread
                // in a direct chat with a bot.
                onCommit: performDefaultReply
            ))
            .onChange(of: isScrolling) {
                hoverChanged()
            }
            .onChange(of: reactingMessageID) {
                hoverChanged()
            }
            // §6.1 "Show Reactions": the same rows the chip's long-press menu lists.
            .popover(isPresented: $showsReactorList, arrowEdge: .top) {
                TaoIOSReactorList(summaries: summaries)
                    .presentationCompactAdaptation(.popover)
            }
            .alert("Message Details", isPresented: $showsMessageDetails) {
                Button("Done", role: .cancel) {}
            } message: {
                Text(TaoUIDate.fullTimestamp(message.timestamp) + (isOutgoing ? "\n" + deliveryState.label : ""))
            }
            // §4.14.8: deleting is for both sides, so there is no "delete for me" to offer; a thread
            // root with replies goes with its whole thread, and the dialog says so.
            .confirmationDialog(
                model.deleteConfirmationTitle(for: message),
                isPresented: $isConfirmingDelete,
                titleVisibility: .visible
            ) {
                Button(String(localized: "Delete", comment: "Delete-message confirmation button"), role: .destructive) {
                    model.deleteMessage(messageID: message.id)
                }
                Button(String(localized: "Cancel", comment: "Delete-message confirmation button"), role: .cancel) {}
            } message: {
                Text(model.deleteConfirmationMessage(for: message))
            }
            .onChange(of: message.areButtonsDisabled) {
                settlePendingButton()
            }
            // §4.9.2: a message written while it is watched stays open when it is finished.
            .onChange(of: message.isStreaming, initial: true) {
                if message.isStreaming { scope.longTexts.reveal(message.id) }
            }
    }

    /// Fill, stroke, clip, hit shape and the iOS preview/hover shapes — applied **before** the width
    /// cap, so a short bubble still hugs its content while the cap limits what is proposed to the
    /// text (§4.8.1).
    private var bubbleSurface: some View {
        bubbleContent
            // §4.8.3: ink bubble → white text, paper bubble → ink text. Jumbo emoji have no bubble.
            .foregroundStyle(bubbleTextColor)
            .padding(bubblePadding)
            // The taps a double-tap may consume: the text layer (below) and the padding around it.
            // Media, buttons, chips and the thread link are siblings and answer a single tap at once
            // (§4.8.6).
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .simultaneousGesture(doubleTap)
            }
            .modifier(TaoIOSBubbleSurface(
                isEnabled: !isJumbo,
                isOutgoing: isOutgoing,
                tail: tail,
                // §4.9: a photo with nothing under it **is** the bubble's fill, so the shape clips the
                // content (tail included) instead of painting a ground behind it.
                isMediaOnly: isMediaOnlyBubble,
                highlighted: isHighlighted
            ))
    }

    /// How much of a bubble its menu's preview shows. iOS puts the menu **under** the preview, so a
    /// preview as tall as the screen pushes Copy below the edge (§4.14.1). A photo keeps more room, so
    /// that it is still a photo above its caption.
    private var menuPreviewHeight: CGFloat {
        hasBubbleMedia ? 360 : 240
    }

    /// The beginning of a long bubble, fading into the bubble's own ground: its menu's preview. The
    /// width is the bubble's measured one, because iOS proposes a tall preview only a narrow strip.
    private var bubbleBeginning: some View {
        bubbleContent
            .foregroundStyle(bubbleTextColor)
            .padding(bubblePadding)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: bubbleWidth, height: menuPreviewHeight, alignment: .top)
            .clipped()
            .overlay(alignment: .bottom) {
                let ground = isOutgoing ? TaoUIColor.outgoingBubble : TaoUIColor.incomingBubble
                LinearGradient(colors: [ground.opacity(0), ground], startPoint: .top, endPoint: .bottom)
                    .frame(height: 48)
            }
            .modifier(TaoIOSBubbleSurface(isEnabled: true, isOutgoing: isOutgoing, tail: .none, highlighted: false))
    }

    /// Jumbo emoji and the typing bubble have no tail (spec §2.5); everything else carries the tail
    /// on the last bubble of its group.
    private var tail: TaoUIBubbleTail {
        guard !isJumbo, !isTypingBubble, position.hasTail else { return .none }
        return isOutgoing ? .trailing : .leading
    }

    /// §4.9: a media bubble's photo runs edge to edge, so the padding moves off the bubble and onto
    /// the caption / voice / file block underneath it.
    private var bubblePadding: EdgeInsets {
        (isJumbo || hasBubbleMedia) ? EdgeInsets() : TaoUIMetrics.bubblePadding
    }

    /// The message's photos and videos (§4.9 "Album"): one is drawn on its own, several as a grid.
    /// A jumbo-emoji or typing bubble never has any.
    private var bubbleAlbum: [TaoIOSAlbumItem] {
        (isJumbo || isTypingBubble) ? [] : message.albumItems
    }

    /// The photo of a media bubble, when it is the message's only picture.
    private var bubbleImage: TaoIOSImageAttachment? {
        guard bubbleAlbum.count == 1, case .image(let image) = bubbleAlbum.first else { return nil }
        return image
    }

    /// A video message, drawn as its poster in the photo's place (docs/protocol.md "Video
    /// attachments"), when it is the message's only picture; any other file keeps its chip.
    private var bubbleVideo: TaoIOSFileAttachment? {
        guard bubbleAlbum.count == 1, case .video(let video) = bubbleAlbum.first else { return nil }
        return video
    }

    private var hasBubbleMedia: Bool {
        !bubbleAlbum.isEmpty
    }

    /// Photos or videos and nothing else: no caption, no voice note, no other file. Their footer is
    /// overlaid on the picture in a `mediaOverlay` capsule (§4.8.4) and the bubble shape clips it (§4.9).
    private var isMediaOnlyBubble: Bool {
        hasBubbleMedia
            && !hasQuote
            && parsedText.text.isEmpty
            && message.audio == nil
            && message.documentFiles.isEmpty
    }

    /// Whether anything is drawn under a media bubble's pictures.
    private var hasBodyBelowMedia: Bool {
        // A reply's media bubble is not media-only (it starts with the quote), so its footer is
        // drawn under the picture rather than on it.
        message.audio != nil || !message.documentFiles.isEmpty || !parsedText.text.isEmpty || hasQuote
    }

    /// The message quotes another (`reply_to`): the bubble starts with the quote block (§4.8.6a).
    private var hasQuote: Bool {
        message.replyTo != nil
    }

    private var bubbleTextColor: Color {
        if isJumbo {
            return .primary
        }
        return isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.incomingText
    }

    @ViewBuilder
    private var bubbleContent: some View {
        if isJumbo {
            jumboBody
        } else if isTypingBubble {
            typingBody
        } else {
            standardBody
        }
    }

    /// I-BUB-01 PRESERVE: image → audio → file → text → footer inside the bubble.
    private var standardBody: some View {
        VStack(alignment: contentAlignment, spacing: hasBubbleMedia ? 0 : TaoUIMetrics.space[2]) {
            // §4.8.6a: the quote, a sibling of the text layer — one tap jumps to the quoted message.
            if let quote = model.replyQuote(for: message) {
                TaoReplyQuoteBlock(quote: quote, isOutgoing: isOutgoing) {
                    model.jumpToQuoted(message)
                }
                // A media bubble gave its padding away to the picture; the quote takes it back.
                .padding(hasBubbleMedia ? EdgeInsets(
                    top: TaoUIMetrics.bubblePadding.top, leading: TaoUIMetrics.bubblePadding.leading,
                    bottom: TaoUIMetrics.space[2], trailing: TaoUIMetrics.bubblePadding.trailing
                ) : EdgeInsets())
            }

            if bubbleAlbum.count > 1 {
                mediaAlbum(bubbleAlbum)
            } else if let image = bubbleImage {
                mediaImage(image)
            } else if let video = bubbleVideo {
                mediaVideo(video)
            }

            if !hasBubbleMedia || hasBodyBelowMedia {
                VStack(alignment: contentAlignment, spacing: TaoUIMetrics.space[2]) {
                    if let audio = message.audio { voiceRow(audio) }

                    // Every file that is not a video message, as a chip of its own.
                    ForEach(Array(message.documentFiles.enumerated()), id: \.offset) { _, file in
                        HStack {
                            TaoIOSMessageFile(attachment: file, isOutgoing: isOutgoing) {
                                media.openQuickLook(file, model: model, contactID: message.contactID)
                            }
                            if let blob = file.blob { TaoOfflineFileButton(model: model, reference: blob) }
                        }
                    }

                    // §4.9: the card, with any comment under it like a caption.
                    if let card = message.contactCard {
                        TaoIOSContactCardView(model: model, card: card, contactID: message.contactID, isOutgoing: isOutgoing)
                    }

                    // docs/protocol.md "Locations": the map card. A location has no caption, so only
                    // the footer follows it.
                    if let location = message.location {
                        TaoIOSLocationCard(
                            model: model, location: location, isOutgoing: isOutgoing, maxWidth: maxWidth,
                            // docs/client.md "Live locations": the author's own running share stops here.
                            onStopLive: isOutgoing && location.live != nil ? { model.stopLiveLocation(message) } : nil
                        )
                    }

                    // docs/protocol.md "The call summary": a header with the
                    // call's length over the text, then a chip for each thing shown in the call.
                    if let callSummary = message.callSummary {
                        VStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
                            TaoCallSummaryHeader(summary: callSummary)
                            textAndFooter
                        }
                        .modifier(bubbleAccessibility(summaries))
                        TaoCallSummaryChips(
                            chips: model.callSummaryChips(callSummary, contactID: message.contactID),
                            tint: bubbleTextColor
                        ) { model.showMessage($0, contactID: message.contactID) }
                    } else {
                        textAndFooter
                            .modifier(bubbleAccessibility(summaries))
                    }

                    // docs/client-ui.md §4.9.1: the first link's card, made on this device.
                    if let previewURL = TaoLinkPreviewRules.previewURL(
                        text: message.text, chatID: message.contactID,
                        messageIDs: [message.clientMessageID, message.transportMessageID], scope: scope
                    ) {
                        TaoLinkPreviewCard(url: previewURL, isOutgoing: isOutgoing)
                            .frame(maxWidth: maxWidth - 24, alignment: .leading)
                    }
                }
                // The bubble gave its padding away to the photo above; the rest of the content takes
                // it back here (§4.9 "the caption sits below inside the bubble").
                .padding(hasBubbleMedia ? TaoUIMetrics.bubblePadding : EdgeInsets())
            }
        }
    }

    @ViewBuilder
    private func voiceRow(_ audio: TaoIOSAudioAttachment) -> some View {
        if let blob = audio.blob {
            TaoLazyRemoteAttachment(model: model, reference: blob, filename: audio.filename) { bytes in
                loadedVoiceRow(audio.resolved(with: bytes))
            }
        } else { loadedVoiceRow(audio) }
    }

    private func loadedVoiceRow(_ audio: TaoIOSAudioAttachment) -> some View {
        TaoIOSVoiceRow(playback: model.playback, attachment: audio, messageID: message.id,
                       contactID: message.contactID, isOutgoing: isOutgoing, surface: .timeline)
    }

    private var contentAlignment: HorizontalAlignment {
        parsedText.text.isEmpty ? .trailing : .leading
    }

    /// The photo of a media bubble (§4.9): edge to edge, with the footer overlaid when there is no
    /// caption (§4.8.4) and the top corners rounded when there is one.
    @ViewBuilder
    private func mediaImage(_ image: TaoIOSImageAttachment) -> some View {
        if let blob = image.blob {
            TaoLazyRemoteAttachment(model: model, reference: blob, filename: image.filename) { bytes in
                loadedMediaImage(image.resolved(with: bytes))
            }
        } else { loadedMediaImage(image) }
    }

    private func loadedMediaImage(_ image: TaoIOSImageAttachment) -> some View {
        TaoIOSBubbleMediaImage(
            attachment: image,
            sourceID: message.id.uuidString,
            topCornerRadius: isMediaOnlyBubble || hasQuote ? nil : TaoUIMetrics.bubbleRadius
        ) {
            media.openViewer(TaoIOSMediaViewerTarget(
                contactID: message.contactID,
                messageID: message.id,
                attachment: image,
                sourceURL: nil,
                sourceID: message.id.uuidString
            ))
        }
        .overlay(alignment: .bottomTrailing) {
            if isMediaOnlyBubble {
                mediaFooter
            }
        }
    }

    /// Several photos and videos as one grid (§4.9 "Album"): square tiles in rows of two or three
    /// (`TaoAlbumLayout`), each downloading on its own; a tap opens the full-screen viewer on that
    /// tile, and it pages through the album. Like a lone photo it rounds its top corners when
    /// something sits under it, and carries the time when nothing does.
    private func mediaAlbum(_ items: [TaoIOSAlbumItem]) -> some View {
        TaoAlbumGrid(count: items.count, width: min(maxWidth, TaoIOSMediaMetrics.albumWidth)) { index in
            albumTile(items[index], index: index)
        }
        .modifier(TaoIOSMediaClip(topCornerRadius: isMediaOnlyBubble || hasQuote ? nil : TaoUIMetrics.bubbleRadius))
        .overlay(alignment: .bottomTrailing) {
            if isMediaOnlyBubble {
                mediaFooter
            }
        }
    }

    @ViewBuilder
    private func albumTile(_ item: TaoIOSAlbumItem, index: Int) -> some View {
        let sourceID = index == 0 ? message.id.uuidString : "album-\(index)-\(message.id.uuidString)"
        switch item {
        case .image(let image):
            if let blob = image.blob {
                TaoLazyRemoteAttachment(model: model, reference: blob, filename: image.filename, compact: true) { bytes in
                    albumImage(image.resolved(with: bytes), index: index, sourceID: sourceID)
                }
            } else {
                albumImage(image, index: index, sourceID: sourceID)
            }
        case .video(let video):
            // A plain button, like a lone photo's: the bubble's double-tap stays simultaneous.
            Button {
                media.openViewer(TaoIOSMediaViewerTarget(
                    contactID: message.contactID, messageID: message.id, attachment: nil,
                    video: video, albumIndex: index, sourceURL: nil, sourceID: sourceID
                ))
            } label: {
                TaoVideoPrefetch(model: model, video: video.videoSource) { progress in
                    TaoVideoPosterTile(details: video.video, progress: progress)
                }
            }
            .buttonStyle(.plain)
            .modifier(TaoIOSOptionalZoomSource(id: sourceID))
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(Text(String(localized: "Play video", comment: "Album tile of a video")))
            .accessibilityValue(Text(video.filename))
        }
    }

    private func albumImage(_ image: TaoIOSImageAttachment, index: Int, sourceID: String) -> some View {
        Button {
            media.openViewer(TaoIOSMediaViewerTarget(
                contactID: message.contactID, messageID: message.id, attachment: image,
                albumIndex: index, sourceURL: nil, sourceID: sourceID
            ))
        } label: {
            ZStack {
                if let picture = TaoIOSImageThumbnail.image(image.data, maxPoints: TaoIOSMediaMetrics.albumWidth) {
                    Image(uiImage: picture)
                        .resizable()
                        .scaledToFill()
                        .accessibilityIgnoresInvertColors()
                } else {
                    TaoAlbumTilePlaceholder(failed: true)
                }
            }
        }
        .buttonStyle(.plain)
        .modifier(TaoIOSOptionalZoomSource(id: sourceID))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Text(String(localized: "Open image", comment: "Album tile of a photo")))
        .accessibilityValue(Text(image.filename))
    }

    /// The poster of a video message (docs/protocol.md "Video attachments"): its file downloads as
    /// soon as the bubble shows, the ring on the poster saying how far, and a tap opens it in the
    /// full-screen viewer, which plays it with sound (joining the download if it is still running).
    /// Under a photo it squares its corners; alone or first it rounds the top two like a photo.
    private func mediaVideo(_ video: TaoIOSFileAttachment) -> some View {
        let sourceID = bubbleImage == nil ? message.id.uuidString : "video-\(message.id.uuidString)"
        return TaoVideoPrefetch(model: model, video: video.videoSource) { progress in
            TaoIOSBubbleMediaVideo(
                attachment: video,
                sourceID: sourceID,
                topCornerRadius: isMediaOnlyBubble || hasQuote || bubbleImage != nil ? nil : TaoUIMetrics.bubbleRadius,
                progress: progress
            ) {
                media.openViewer(TaoIOSMediaViewerTarget(
                    contactID: message.contactID,
                    messageID: message.id,
                    attachment: nil,
                    video: video,
                    sourceURL: nil,
                    sourceID: sourceID
                ))
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if isMediaOnlyBubble {
                mediaFooter
            }
        }
    }

    /// The time over a media-only bubble's picture, in its `mediaOverlay` capsule (§4.8.4).
    private var mediaFooter: some View {
        footerView(overlaid: true)
            .padding(.horizontal, TaoUIMetrics.space[2])
            .padding(.vertical, 1)
            .background(Capsule().fill(TaoUIColor.mediaOverlay))
            .padding(TaoUIMetrics.space[2])
            // The bubble's §6.1 sentence and its custom actions: with no text under the photo
            // this capsule is the only element left to carry them (the same rule the
            // text-less branch of `textAndFooter` follows).
            .modifier(bubbleAccessibility(summaries))
            // The capsule sits **on** the photo, and a filled `Capsule` behind a `Text` is
            // hit-testable: without this a tap in that corner would land on the time instead
            // of opening the viewer (§4.9 "tap → viewer"). Accessibility is unaffected — the
            // element above still carries the §6.1 sentence and every custom action. Same
            // rule as the macOS twin (`TaoBubble.imageArea`).
            .allowsHitTesting(false)
    }

    private var showsMetadata: Bool {
        TaoUIMessageMetadata.isVisible(
            isLast: position.isLast,
            isPending: message.deliveryState == .pending,
            isStreaming: message.isStreaming,
            isRevealed: false
        ) || message.image != nil || message.audio != nil || message.file != nil || message.contactCard != nil
            || message.location != nil || isJumbo
    }

    @ViewBuilder
    private var messageText: some View {
        if isLongText {
            let isOpen = scope.longTexts.isOpen(message.id)
            TaoLongTextView(
                messageID: message.id, isOpen: isOpen, isOutgoing: isOutgoing,
                fontSize: bodyFont.pointSize, lineHeight: singleLineHeight
            ) {
                textBody(isOpen ? parsedText.text : TaoLongText.beginning(parsedText.text, columns: textColumns))
            }
        } else {
            textBody(parsedText.text)
        }
    }

    /// docs/client-ui.md §4.9.2: a long text starts folded. Never one being written, nor one with a
    /// picture in it.
    private var isLongText: Bool {
        !message.isStreaming
            && TaoLongText.isLong(parsedText.text, columns: textColumns)
            && !(parsedText.text.contains("![") && TaoIOSMarkdownImageParser.parts(in: parsedText.text).contains {
                if case .image = $0.kind { return true }
                return false
            })
    }

    private var textColumns: Int {
        TaoLongText.columns(
            width: maxWidth - TaoUIMetrics.bubblePadding.leading - TaoUIMetrics.bubblePadding.trailing,
            fontSize: bodyFont.pointSize
        )
    }

    private func textBody(_ text: String) -> some View {
        TaoIOSMessageText(
            text: text,
            isOutgoing: isOutgoing,
            contactID: message.contactID,
            messageID: message.id,
            onInlineImageLoaded: { attachment in
                guard inlineImage != attachment else { return }
                inlineImage = attachment
            }
        )
        .simultaneousGesture(doubleTap)
    }

    @ViewBuilder
    private var textAndFooter: some View {
        if !parsedText.text.isEmpty {
            if showsMetadata {
                TaoIOSBubbleFooterLayout(
                    singleLineHeight: singleLineHeight,
                    allowsInline: allowsInlineFooter
                ) {
                    messageText
                    footer
                }
            } else {
                messageText
            }
        } else {
            footer
        }
    }

    /// A cheap pre-filter for the footer layout: anything with a line break or more than a short line
    /// of text is measured as a block, so the layout never probes a code block's ideal width.
    private var allowsInlineFooter: Bool {
        let text = parsedText.text
        return !text.contains("\n") && text.count <= 120
    }

    /// One to three emoji and nothing else: no bubble, 48 pt, footer in a small material capsule
    /// under it (§4.9).
    private var jumboBody: some View {
        VStack(alignment: isOutgoing ? .trailing : .leading, spacing: TaoUIMetrics.space[1]) {
            Text(parsedText.text)
                .font(.system(size: 48))
                .simultaneousGesture(doubleTap)
            footer
                .padding(.horizontal, TaoUIMetrics.space[2])
                .padding(.vertical, 1)
                .background(Capsule().fill(.thinMaterial))
        }
        .modifier(bubbleAccessibility(summaries))
    }

    /// An empty streaming message: the incoming bubble with the three dots (§4.8.9).
    private var typingBody: some View {
        TaoIOSTypingIndicator()
            .font(.system(size: 17))
            .frame(
                minWidth: 48 - TaoUIMetrics.bubblePadding.leading - TaoUIMetrics.bubblePadding.trailing,
                minHeight: 36 - TaoUIMetrics.bubblePadding.top - TaoUIMetrics.bubblePadding.bottom,
                alignment: .leading
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(typingWord))
    }

    private var isJumbo: Bool {
        guard message.image == nil, message.audio == nil, message.file == nil, message.contactCard == nil,
              message.location == nil, shownButtons.isEmpty, !message.isStreaming else { return false }
        return TaoIOSEmoji.jumboCount(parsedText.text) != nil
    }

    private var isTypingBubble: Bool {
        message.isStreaming
            && parsedText.text.isEmpty
            && message.image == nil
            && message.audio == nil
            && message.file == nil
            && shownButtons.isEmpty
    }

    // MARK: Footer (§4.8.4)

    private var footer: some View {
        footerView(overlaid: false)
    }

    /// `overlaid` is the media-only case of §4.8.4: white on the `mediaOverlay` capsule instead of the
    /// bubble's own secondary colour, which is unreadable over a photograph.
    private func footerView(overlaid: Bool) -> some View {
        HStack(spacing: TaoUIMetrics.space[1]) {
            if message.isEdited {
                Text(String(localized: "edited", comment: "Footer of a message that was edited"))
            }
            Text(TaoUIDate.bubbleTime(message.timestamp))
                .monospacedDigit()
            if isStreamingWithText {
                TaoIOSTypingIndicator()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(typingWord))
            } else if isOutgoing, message.deliveryState == .blockedByPeer {
                // client-ui.md §4.22.4: a message refused with `403 blocked` — no Retry; a tap says why.
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(TaoUIColor.destructive)
                    .onTapGesture {
                        model.report(TaoSecurityStrings.blockedByPeer(model.displayName(ofAccount: message.contactID)), kind: .error)
                    }
                    .accessibilityLabel(TaoSecurityStrings.blockedByPeer(model.displayName(ofAccount: message.contactID)))
            } else if isOutgoing, message.deliveryState == .frozenPeer {
                // client-ui.md §4.22.7: refused with `403 account_frozen` — no Retry; a tap says why.
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(TaoUIColor.destructive)
                    .onTapGesture {
                        model.report(TaoSecurityStrings.frozenPeer, kind: .error)
                    }
                    .accessibilityLabel(TaoSecurityStrings.frozenPeer)
            } else if isOutgoing {
                TaoIOSDeliveryGlyph(state: deliveryState, size: 12)
            }
        }
        .font(.caption2)
        .foregroundStyle(overlaid ? Color.white : footerColor)
        // Not `.accessibilityHidden(true)`: every use of the footer sits inside the subtree that
        // `TaoIOSBubbleAccessibility` collapses with `children: .ignore`, which already drops it from
        // the tree — and for an image-, voice- or file-only message the footer is that subtree's
        // *only* child, where a `hidden` child can carry the flag up into the element built above it
        // and take the §6.1 sentence and every custom action with it (I3 review round 2). The time is
        // spoken once, inside the sentence, either way.
    }

    /// `outgoingSecondary` is white at 74 %: it reads on the ink bubble and nowhere else. A jumbo
    /// message has no bubble — its footer sits in a thin-material capsule over the paper — so there
    /// the ink secondary is the only legible colour (spec §2.1, §4.9).
    private var footerColor: Color {
        if isJumbo {
            return TaoUIColor.incomingSecondary
        }
        return isOutgoing ? TaoUIColor.outgoingSecondary : TaoUIColor.incomingSecondary
    }

    private var typingWord: String {
        String(localized: "typing", comment: "Accessibility label of the streaming indicator")
    }

    private var isStreamingWithText: Bool {
        message.isStreaming && !parsedText.text.isEmpty
    }

    private var deliveryState: TaoIOSDeliveryState {
        TaoIOSDeliveryState(
            isOutgoing: isOutgoing,
            isPending: message.deliveryState == .pending,
            // I-BUB-02 PRESERVE: "read" is `readBy` being non-empty, i.e. the message reached a
            // device of the peer.
            isRead: message.isRead
        )
    }

    // MARK: Reactions

    private var summaries: [TaoIOSReactionSummary] {
        model.reactionSummary(for: message)
    }

    private func toggleReaction(_ emoji: String) {
        reactionFeedbackCount += 1
        model.toggleReaction(messageID: message.id, emoji: emoji)
    }

    // MARK: Bot keyboard (§4.8.8, §7.3 #2)

    /// The local lock is set **only** when the model accepted the reply, which fixes "looks used but
    /// nothing sent" (I-BOT-01 BUG, UX-60).
    private func tapButton(_ button: TaoIOSMessageButton) {
        guard pendingButtonID == nil, !message.areButtonsDisabled else { return }
        if button.messageText.hasPrefix("tao-mini-app:") {
            let instanceID = String(button.messageText.dropFirst("tao-mini-app:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            pendingButtonID = button.id
            pendingButtonDeadline?.cancel()
            pendingButtonDeadline = Task { @MainActor in
                do {
                    miniAppLaunch = try await model.launchMiniApp(instanceID: instanceID, title: button.title)
                } catch {
                    miniAppError = error.localizedDescription
                }
                pendingButtonID = nil
            }
            return
        }
        let accepted = model.sendButtonReply(
            button,
            contactID: message.contactID,
            sourceMessageID: message.id
        )
        guard accepted else { return }
        buttonFeedbackCount += 1
        pendingButtonID = button.id
        pendingButtonDeadline?.cancel()
        pendingButtonDeadline = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            pendingButtonID = nil
        }
    }

    private func settlePendingButton() {
        pendingButtonDeadline?.cancel()
        pendingButtonDeadline = nil
        if pendingButtonID != nil {
            pendingButtonID = nil
        }
    }

    // MARK: Accessibility (§6.1)

    /// The fixed action names, looked up **once per process** rather than once per row per body pass.
    /// `bubbleAccessibility` is a computed property of a lazy row, so every one of these was a bundle
    /// lookup on every render of every visible bubble (I3 review round 1, risk register R11). Only
    /// "Answer: <title>" is interpolated and stays inline.
    private enum ActionName {
        static let react = String(localized: "React", comment: "Hover bar button")
        static let reply = TaoReplies.reply
        static let replyInThread = String(
            localized: "Reply in Thread",
            comment: "Hover bar button and context menu item"
        )
        static let openThread = String(
            localized: "Open Thread",
            comment: "Accessibility action of a message with replies"
        )
        static let forward = String(
            localized: "Forward…",
            comment: "Message context menu item that opens the chat picker"
        )
        static let copy = String(localized: "Copy", comment: "Message context menu item")
        static let openInMaps = TaoIOSLocationActions.openInMapsTitle
        static let copyCoordinates = TaoIOSLocationActions.copyCoordinatesTitle
        static let translate = String(localized: "Translate", comment: "Translate message with AI")
        static let extractTasks = String(localized: "Extract Tasks", comment: "Extract tasks from message with AI")
        static let selectText = String(
            localized: "Select Text",
            comment: "Message context menu item that opens the selectable full text"
        )
        static let edit = String(localized: "Edit", comment: "Message context menu item")
        static let pin = String(localized: "Pin", comment: "Message context menu item")
        static let unpin = String(localized: "Unpin", comment: "Message context menu item")
        static let showReactions = String(
            localized: "Show Reactions",
            comment: "Accessibility action listing who reacted to a message"
        )
        static let share = String(localized: "Share…", comment: "Media viewer and message menu item")
        static let saveToPhotos = String(
            localized: "Save to Photos",
            comment: "Media viewer and message menu item"
        )
        static let delete = String(localized: "Delete…", comment: "Message context menu item; opens the confirmation")
    }

    /// The bubble reads as one sentence, with every door of the context menu as a custom action. The
    /// media leaves, the bot buttons, the chips and the thread link stay separately focusable, which
    /// is why this labels the text-and-footer element rather than the whole row (UX-71).
    ///
    /// The actions are built unconditionally: they are reached by Switch Control, Full Keyboard
    /// Access and Voice Control as well as VoiceOver, so gating them on `accessibilityVoiceOverEnabled`
    /// would take affordances away from the other assistive technologies (I-A11Y-01).
    private func bubbleAccessibility(_ summaries: [TaoIOSReactionSummary]) -> TaoIOSBubbleAccessibility {
        var actions: [TaoIOSBubbleAccessibility.Action] = [
            .init(name: String(localized: "Message Details", comment: "Accessibility action of a message")) { showsMessageDetails = true }
        ]
        if message.targetMessageID != nil {
            actions.append(.init(name: ActionName.react) {
                reactingMessageID = message.id
            })
        }
        // The two replies, the chat's default first (docs/client.md "Replies").
        for kind in replyKinds {
            switch kind {
            case .quote:
                actions.append(.init(name: ActionName.reply) {
                    model.startReply(to: message, threadRoot: threadRoot)
                })
            case .thread:
                actions.append(.init(name: ActionName.replyInThread) {
                    model.openThread(for: message)
                })
            }
        }
        if message.threadReplyCount > 0 {
            actions.append(.init(name: ActionName.openThread) {
                model.openThread(for: message)
            })
        }
        if model.canForward(message) {
            actions.append(.init(name: ActionName.forward) {
                model.beginForward(message)
            })
        }
        if let location = message.location {
            actions.append(.init(name: ActionName.openInMaps) {
                TaoIOSLocationActions.openInMaps(location)
            })
            actions.append(.init(name: ActionName.copyCoordinates) {
                UIPasteboard.general.string = location.coordinateText
            })
        }
        if !parsedText.text.isEmpty {
            actions.append(.init(name: ActionName.copy) {
                UIPasteboard.general.string = parsedText.text
            })
            actions.append(.init(name: ActionName.selectText) {
                selectText(message)
            })
            if isLongText {
                actions.append(.init(name: TaoLongTexts.title(isOpen: scope.longTexts.isOpen(message.id))) {
                    scope.longTexts.toggle(message.id)
                })
            }
        }
        if let onAIRequest, !parsedText.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            actions.append(.init(name: ActionName.translate) {
                onAIRequest(TaoAIRequest(action: .translate, text: parsedText.text))
            })
            actions.append(.init(name: ActionName.extractTasks) {
                onAIRequest(TaoAIRequest(action: .extractTasks, text: parsedText.text))
            })
        }
        if canEdit {
            actions.append(.init(name: ActionName.edit) {
                model.beginEdit(messageID: message.id)
            })
        }
        if message.targetMessageID != nil, !isWeMessage {
            let pinned = model.pin(for: message) != nil
            actions.append(.init(name: pinned ? ActionName.unpin : ActionName.pin) {
                togglePin()
            })
        }
        // Items 10–11 of §4.14.1: every door of the menu is also a custom action (§6.1), so a
        // VoiceOver user reaches Share… and Save to Photos without the long press. The gate is the
        // menu's own (`hasAttachment || menuImage != nil`) — and since step F that is a stored
        // `@State`, not a parse, so this body pass costs nothing.
        if media.isAvailable, hasAttachment || menuImage != nil {
            actions.append(.init(name: ActionName.share) {
                share()
            })
            if let image = menuImage {
                actions.append(.init(name: ActionName.saveToPhotos) {
                    media.saveToPhotos(image, model: model, contactID: message.contactID)
                })
            } else if let video = bubbleVideo {
                actions.append(.init(name: ActionName.saveToPhotos) {
                    media.saveVideoToPhotos(video, model: model, contactID: message.contactID)
                })
            }
        }
        if model.canDelete(message) {
            actions.append(.init(name: ActionName.delete) {
                isConfirmingDelete = true
            })
        }
        // §6.1 keeps these two last. Buttons only while they can still be pressed — a used (or my
        // own, preview-only) keyboard has nothing to activate.
        if !isOutgoing, !message.areButtonsDisabled, !isWeMessage {
            for button in shownButtons {
                actions.append(.init(name: String(
                    localized: "Answer: \(button.title)",
                    comment: "Accessibility action for one bot button of a message"
                )) {
                    tapButton(button)
                })
            }
        }
        if !summaries.isEmpty {
            actions.append(.init(name: ActionName.showReactions) {
                showsReactorList = true
            })
        }
        return TaoIOSBubbleAccessibility(label: accessibilitySentence(summaries), actions: actions)
    }

    /// "<Outgoing|Incoming> message, <preview>, <time>[, Sent][, edited][, reactions: …][, thread
    /// with 3 replies]" — the I-BUB-07 format, extended (§6.1).
    private func accessibilitySentence(_ summaries: [TaoIOSReactionSummary]) -> String {
        var parts: [String] = [
            isOutgoing
                ? String(localized: "Outgoing message", comment: "Accessibility label of my own bubble")
                : String(localized: "Incoming message", comment: "Accessibility label of a received bubble"),
            message.previewText(parsedText: parsedText),
            // The **short** time, as I-BUB-07 PRESERVEs it and as the footer shows it. The date is
            // one stop away in the day capsule, which is `.isHeader` and in the Headings rotor for
            // exactly this reason; a full "Saturday 13 September 2026 at 14:32" on every bubble is
            // tiring to listen to. macOS says the same thing (unified at S1).
            TaoUIDate.bubbleTime(message.timestamp),
        ]
        if isOutgoing {
            parts.append(deliveryState.label)
        }
        if message.isEdited {
            parts.append(String(localized: "edited", comment: "Footer of a message that was edited"))
        }
        if !summaries.isEmpty {
            let list = summaries
                .map { "\($0.emoji) \($0.joinedNames)" }
                .joined(separator: ", ")
            parts.append(String(
                localized: "reactions: \(list)",
                comment: "Reaction part of a bubble's accessibility label"
            ))
        }
        if message.threadReplyCount > 0, let summary = message.threadSummary {
            parts.append(String(
                localized: "thread with \(summary)",
                comment: "Thread part of a bubble's accessibility label"
            ))
        }
        return parts.joined(separator: ", ")
    }

    // MARK: Gestures (§4.8.6)

    /// I-BUB-04 PRESERVE: a double-tap opens this message's thread. Simultaneous, so a single tap on
    /// a link inside the text still opens the link immediately.
    private var doubleTap: some Gesture {
        TapGesture(count: 2).onEnded {
            model.openThread(for: message)
        }
    }

    /// Swipe-left does the chat's default reply (docs/client.md "Replies"), only while the kill
    /// switch is on.
    private var canSwipeToThread: Bool {
        TaoIOSSwipeToThread.isEnabled && canDefaultReply
    }

    /// Reply (a quote) or Reply in Thread: what the swipe, the iPad hover bar's button and the first
    /// reply item of the menu do here, by Settings › Quick reply. Inside a thread view it always quotes.
    private var defaultReply: TaoReplies.DefaultReply {
        model.defaultReply(for: message, threadRoot: threadRoot)
    }

    private var canQuote: Bool {
        model.canReply(to: message)
    }

    private var canDefaultReply: Bool {
        defaultReply == .quote ? canQuote : canReplyInThread
    }

    /// The reply items this message offers, the default first (§4.14).
    private var replyKinds: [TaoReplies.DefaultReply] {
        let kinds: [TaoReplies.DefaultReply] = defaultReply == .quote ? [.quote, .thread] : [.thread, .quote]
        return kinds.filter { $0 == .quote ? canQuote : canReplyInThread }
    }

    private func performDefaultReply() {
        model.performDefaultReply(to: message, threadRoot: threadRoot)
    }

    /// We has everything a direct chat has but pins (design-spec §4.17.1).
    private var isWeMessage: Bool {
        TaoSharedChat.isShared(message.contactID)
    }

    @ViewBuilder
    private var swipeCue: some View {
        if canSwipeToThread, swipeProgress > 2 {
            // `.background(alignment: .trailing)` above is already direction-aware, so the gap the
            // bubble vacates and the cue drawn in it stay on the same side in both directions.
            Image(systemName: "arrowshape.turn.up.left")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(TaoUIColor.accentText)
                // Reduce Motion only: the disc carries the chat's own paper ground over the bubble,
                // so the accent glyph sits on exactly the colour it would have been revealed on.
                .modifier(TaoIOSSwipeCueBackdrop(isEnabled: reduceMotion))
                .opacity(min(1, Double(swipeProgress) / Double(TaoIOSSwipeToThread.threshold)))
                // Inset from the bubble's resting trailing edge, so at the 56 pt threshold the glyph
                // sits inside the revealed gap rather than over the bubble or past the row.
                .padding(.trailing, TaoUIMetrics.space[2])
                // A cue, not a control: it must never take a tap from the bubble under it — which it
                // could, as an overlay, during the 0.25 s spring back to zero.
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// Every hover change — bubble, bar, scrolling, the popover opening or closing — is decided in
    /// one place by `TaoIOSHoverBarLogic`, and the timers it asks for are run here.
    private func hoverChanged() {
        hoverTask?.cancel()
        switch TaoIOSHoverBarLogic.decide(
            isHovering: isHoveringBubble || isHoveringBar,
            isShown: showsHoverBar,
            isReacting: reactingMessageID == message.id,
            isScrolling: isScrolling
        ) {
        case .none:
            return
        case .show(let delay):
            hoverTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, isHoveringBubble || isHoveringBar, !isScrolling else { return }
                withAnimation(.easeIn(duration: 0.1)) { showsHoverBar = true }
            }
        case .hide(let delay) where delay <= 0:
            withAnimation(.easeOut(duration: 0.1)) { showsHoverBar = false }
        case .hide(let delay):
            hoverTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, !isHoveringBubble, !isHoveringBar,
                      reactingMessageID != message.id else { return }
                withAnimation(.easeOut(duration: 0.1)) { showsHoverBar = false }
            }
        }
    }

    // MARK: Hover bar (§4.8.7, iPad pointer)

    @ViewBuilder
    private var hoverBarOverlay: some View {
        if showsHoverBar || forcesHoverBar || reactingMessageID == message.id {
            TaoIOSMessageHoverBar(
                canReact: canReact,
                canReplyInThread: canDefaultReply,
                replyLabel: defaultReply == .quote ? ActionName.reply : ActionName.replyInThread,
                isReacting: Binding(
                    get: { reactingMessageID == message.id },
                    set: { isPresented in
                        reactingMessageID = isPresented ? message.id : nil
                    }
                ),
                hasReacted: { emoji in
                    summaries.first { $0.emoji == emoji }?.includesMe ?? false
                },
                react: { emoji in
                    toggleReaction(emoji)
                    reactingMessageID = nil
                },
                replyInThread: performDefaultReply,
                menu: { AnyView(menuItems) }
            )
            // The gap between bubble and bar is padding **inside** this view, and the whole padded
            // rectangle hover-tests, so the pointer never crosses a strip that belongs to neither.
            .padding(isOutgoing ? .trailing : .leading, TaoIOSHoverBarMetrics.gap)
            .contentShape(Rectangle())
            .onHover { hovering in
                isHoveringBar = hovering
                hoverChanged()
            }
            .offset(x: isOutgoing ? -hoverBarOffset : hoverBarOffset, y: -2)
            .transition(.opacity)
        }
    }

    private var hoverBarOffset: CGFloat {
        TaoIOSHoverBarMetrics.offset(buttons: (canReact ? 1 : 0) + (canDefaultReply ? 1 : 0) + 1)
    }

    /// Reply in Thread: a root that can start one, never inside a thread view (no nested threads).
    private var canReplyInThread: Bool {
        allowsThreadActions && threadRoot == nil && message.canStartThread
    }

    /// §4.13: a message without a `targetMessageID` cannot carry a reaction, so its reaction controls
    /// are hidden rather than shown and refused.
    private var canReact: Bool {
        message.targetMessageID != nil
    }

    // MARK: Context menu (§4.14.1)

    @ViewBuilder
    private var menuItems: some View {
        // §4.14: "hidden items leave no gaps". The one divider of items 0–9 sits before Pin/Unpin and
        // is drawn under the same condition as Pin itself, which is also the condition of the palette
        // above it — so it never opens the menu. The parsing lookups are made once and reused.
        let link = onlyInlineImageLink
        let code = TaoIOSFencedCode.code(in: parsedText.text)
        let transcript = message.audio?.description?.nilIfEmpty
        let hasReactions = message.targetMessageID != nil
        // §4.14 image-items rule: "the message's one and only image", which is either its attachment
        // or — when it has none — the single inline markdown image that has loaded (step F; the Mac
        // has had the same `menuImage` since M4).
        let image = menuImage

        // 0 — the quick set, one level up from the old React submenu (I-REACT-01 Changed).
        if hasReactions {
            switch TaoIOSReactionMenuStyle.current {
            case .palette:
                ControlGroup {
                    ForEach(TaoIOSReactionEmoji.choices, id: \.self) { emoji in
                        Toggle(isOn: reactionBinding(emoji)) {
                            Text(emoji)
                        }
                    }
                }
                .controlGroupStyle(.palette)
            case .submenu:
                Menu {
                    ForEach(TaoIOSReactionEmoji.choices, id: \.self) { emoji in
                        Toggle(isOn: reactionBinding(emoji)) {
                            Text(emoji)
                        }
                    }
                } label: {
                    Label("React", systemImage: "face.smiling")
                }
            }
        }

        Button {
            showsMessageDetails = true
        } label: {
            Label("Message Details", systemImage: "info.circle")
        }

        // 1 — Reply and Reply in Thread, the chat's default first (docs/client.md "Replies").
        ForEach(replyKinds, id: \.self) { kind in
            switch kind {
            case .quote:
                Button {
                    model.startReply(to: message, threadRoot: threadRoot)
                } label: {
                    Label(TaoReplies.reply, systemImage: "arrowshape.turn.up.left")
                }
            case .thread:
                Button {
                    model.openThread(for: message)
                } label: {
                    Label("Reply in Thread", systemImage: "bubble.left.and.bubble.right")
                }
            }
        }

        // 1a — Forward… (G-21). It opens the chat picker on the window root; the copy carries the
        // first author's name, never the forwarder's.
        if model.canForward(message) {
            Button {
                model.beginForward(message)
            } label: {
                Label("Forward…", systemImage: "arrowshape.turn.up.forward")
            }
        }

        // §4.14.1 puts a divider in exactly two places — before Pin/Unpin and before Share… — and
        // there is none between Reply in Thread and Copy. Round 1 had one here, mirrored from the
        // macOS list of §4.14.2 (I3 review round 2).

        // 1b — a location's two doors (docs/protocol.md "Locations"): its text is only the fallback
        // line, so Copy is the point itself.
        if let location = message.location {
            Button {
                TaoIOSLocationActions.openInMaps(location)
            } label: {
                Label(TaoIOSLocationActions.openInMapsTitle, systemImage: "map")
            }
            Button {
                UIPasteboard.general.string = location.coordinateText
            } label: {
                Label(TaoIOSLocationActions.copyCoordinatesTitle, systemImage: "doc.on.doc")
            }
        }

        // 2 — Copy (I-REACT-04 PRESERVE: the parsed text, without the `:::` markup).
        if !parsedText.text.isEmpty {
            Button {
                UIPasteboard.general.string = parsedText.text
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }

            // 3 — Select Text: the whole message, selectable, with Copy (a second door for long
            // messages, §4.8.6).
            Button {
                selectText(message)
            } label: {
                Label("Select Text", systemImage: "text.cursor")
            }
        }

        // 4 — Copy Album, Copy Video or Copy Image (the attachment, or the message's single loaded
        // inline image): docs/client.md "Copy and paste of photos and videos".
        if bubbleAlbum.count > 1 {
            Button {
                copyFiles(of: bubbleAlbum)
            } label: {
                Label(String(localized: "Copy Album", comment: "Message menu: copies every photo and video"),
                      systemImage: "doc.on.clipboard")
            }
        } else if case .video? = bubbleAlbum.first {
            Button {
                copyFiles(of: bubbleAlbum)
            } label: {
                Label(String(localized: "Copy Video", comment: "Message menu: copies the video file"),
                      systemImage: "doc.on.clipboard")
            }
        } else if let image {
            Button {
                copyImage(image)
            } label: {
                Label("Copy Image", systemImage: "doc.on.clipboard")
            }
        }

        // 5 — Copy Link, when the message's only image is an inline http(s) one (§4.14).
        if let link {
            Button {
                UIPasteboard.general.url = link
            } label: {
                Label("Copy Link", systemImage: "link")
            }
        }

        // §4.14 link items: the text's first link, in every chat.
        if let first = TaoLinkCandidate.first(in: message.text), let url = URL(string: first) {
            if link == nil {
                Button {
                    let link = url
                    UIPasteboard.general.url = link
                } label: {
                    Label("Copy Link", systemImage: "link")
                }
            }
            if TaoYouTubeWebView.isSafeExternalURL(url) {
                Button {
                    UIApplication.shared.open(url)
                } label: {
                    Label("Open in Browser", systemImage: "safari")
                }
            }
            if TaoYouTubeLink.parse(first) != nil, scope.settings.youtubeInApp {
                Button {
                    TaoYouTubePresenter.shared.current = TaoYouTubeLink.parse(first).map {
                        TaoYouTubePresenter.Item(link: $0, url: first, title: scope.linkPreviews.preview(for: first)?.title,
                                                 author: scope.linkPreviews.preview(for: first)?.author)
                    }
                } label: {
                    Label("Watch in TaoS", systemImage: "play.rectangle")
                }
            }
        }

        // 6 — Copy Transcript.
        if let transcript {
            Button {
                UIPasteboard.general.string = transcript
            } label: {
                Label("Copy Transcript", systemImage: "doc.on.doc")
            }
        }

        // 7 — Copy Code.
        if let code {
            Button {
                UIPasteboard.general.string = code
            } label: {
                Label("Copy Code", systemImage: "doc.on.doc")
            }
        }

        if let onAIRequest, !parsedText.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Divider()
            Button {
                onAIRequest(TaoAIRequest(action: .translate, text: parsedText.text))
            } label: {
                Label("Translate", systemImage: "character.bubble")
            }
            Button {
                onAIRequest(TaoAIRequest(action: .extractTasks, text: parsedText.text))
            } label: {
                Label("Extract Tasks", systemImage: "checklist")
            }
        }

        // 8 — Edit.
        if canEdit {
            Button {
                model.beginEdit(messageID: message.id)
            } label: {
                Label("Edit", systemImage: "pencil")
            }
        }

        // 9 — Pin / Unpin. Hidden without a target id (**Changed**, UX-24), and in We, which has no
        // pins (design-spec §4.17.1).
        if message.targetMessageID != nil, !isWeMessage {
            Divider()
            Button {
                togglePin()
            } label: {
                if model.pin(for: message) == nil {
                    Label("Pin", systemImage: "pin")
                } else {
                    Label("Unpin", systemImage: "pin.slash")
                }
            }
        }

        // 10 / 11 — Share… and Save to Photos, after the second divider of §4.14.1. This is where the
        // share sheet of the pre-redesign image long-press lives now (I-ATT-03 **Changed**, UX-21):
        // the gesture opens this menu, and the sheet is one tap further under Share….
        //
        // §4.14.1 item 10 says "any attachment", and an **inline markdown** image is not one — but
        // I-CONTENT-02 PRESERVEs "long-press share incl. source URL" for it. Step F takes the §4.14
        // image-items rule the Mac already applies: the image items act on the message's attachment
        // or, when it has none, on its **only** inline markdown image, whose bytes `inlineImage`
        // holds. So Save to Photos is offered there too (I4 round 3 gated it on the attachment
        // because the link alone carried no bytes; the loaded attachment does).
        if media.isAvailable, hasAttachment || image != nil {
            Divider()
            Button {
                share()
            } label: {
                Label("Share…", systemImage: "square.and.arrow.up")
            }

            if let image {
                Button {
                    media.saveToPhotos(image, model: model, contactID: message.contactID)
                } label: {
                    Label("Save to Photos", systemImage: "photo.badge.arrow.down")
                }
            } else if let video = bubbleVideo {
                Button {
                    media.saveVideoToPhotos(video, model: model, contactID: message.contactID)
                } label: {
                    Label("Save to Photos", systemImage: "photo.badge.arrow.down")
                }
            }
        }

        // 11a — Report…, others' messages only, not one's own, not Saved (client-ui.md §4.22.4).
        if let target = model.reportTarget(for: message) {
            Divider()
            Button {
                model.reportTarget = target
            } label: {
                Label(TaoSecurityStrings.reportMessage, systemImage: "exclamationmark.bubble")
            }
        }

        // 12 — Delete…, after its own divider and last (§4.14.1): any message of a direct chat or
        // Saved Messages, only mine in We; a root takes its thread. It asks first (§4.14.8).
        if model.canDelete(message) {
            Divider()
            Button(role: .destructive) {
                isConfirmingDelete = true
            } label: {
                Label("Delete…", systemImage: "trash")
            }
        }
    }

    /// The message's one and only image: its attachment, or — when it has none — the single inline
    /// markdown image that has finished loading (§4.14). The twin of `TaoBubble.menuImage`.
    private var menuImage: TaoIOSImageAttachment? {
        message.image ?? inlineImage
    }

    /// §4.14.1 item 10: "any attachment".
    private var hasAttachment: Bool {
        message.image != nil || message.audio != nil || message.file != nil
    }

    /// Files, videos and voice notes are shared as their materialised temp-file URL (which is what
    /// gives the system sheet "Save to Files"); an image keeps the pre-redesign items, `[http(s)
    /// source URL?, UIImage]` plus the custom "Copy Image" activity (I-ATT-03 PRESERVE) — and for a
    /// message whose only image is an inline markdown one those items are the **inline** image plus
    /// its source URL (I-CONTENT-02 "incl. source URL"), which is what `MessageText`/`TaoBubble`
    /// already do on the Mac. A `data:;base64` inline image has no URL, so it shares its bytes alone.
    private func share() {
        if let file = message.file {
            media.shareFile(file, model: model, contactID: message.contactID)
        } else if let audio = message.audio {
            media.shareAudio(audio, model: model, contactID: message.contactID)
        } else if let image = message.image {
            media.shareImage(image, model: model, contactID: message.contactID)
        } else if let inlineImage {
            media.shareImage(inlineImage, model: model, contactID: message.contactID, sourceURL: onlyInlineImageLink)
        } else if let link = onlyInlineImageLink {
            media.shareLink(link)
        }
    }

    private var canEdit: Bool {
        isOutgoing
            && message.targetMessageID != nil
            && !message.isStreaming
            && !parsedText.text.isEmpty
    }

    /// §4.14 image-items rule: the link item appears only when the message's one and only image is an
    /// inline http(s) markdown image.
    /// Also read on every body pass (the menu is built eagerly), and it parses the markdown a second
    /// time, so the answer is memoised per text (G-37).
    private var onlyInlineImageLink: URL? {
        guard message.image == nil else { return nil }
        return TaoIOSInlineImageLinkMemo.link(in: parsedText.text)
    }

    /// Fetches what is still on the broker and puts the files on the clipboard, in album order.
    private func copyFiles(of items: [TaoIOSAlbumItem]) {
        Task { @MainActor in
            do {
                var providers: [NSItemProvider] = []
                for item in items {
                    let url: URL
                    switch item {
                    case .image(let image): url = try await model.temporaryFileURL(for: image)
                    case .video(let video): url = try await model.temporaryFileURL(for: video)
                    }
                    guard let provider = NSItemProvider(contentsOf: url) else { throw TaoClientError.invalidFile }
                    provider.suggestedName = url.lastPathComponent
                    providers.append(provider)
                    // The pasteboard reads the file later: it stays until the next launch.
                    TaoTemporaryFileHandOver.keep([url])
                }
                // Decrypted files stay on this device: never on Universal Clipboard.
                UIPasteboard.general.setItemProviders(providers, localOnly: true, expirationDate: nil)
            } catch where taoMiniAppIsCancellation(error) {
            } catch {
                model.report(TaoIOSMediaStrings.couldNotOpenFile, kind: .error, contactID: message.contactID)
            }
        }
    }

    private func copyImage(_ image: TaoIOSImageAttachment) {
        Task { @MainActor in
            do {
                let resolved = try await model.imageForInteraction(image)
                guard let uiImage = resolved.image else { throw TaoClientError.invalidImage }
                UIPasteboard.general.image = uiImage
            } catch where taoMiniAppIsCancellation(error) {}
            catch { model.report(TaoIOSMediaStrings.couldNotOpenFile, kind: .error, contactID: message.contactID) }
        }
    }

    private func reactionBinding(_ emoji: String) -> Binding<Bool> {
        Binding(
            get: { summaries.first { $0.emoji == emoji }?.includesMe ?? false },
            set: { _ in toggleReaction(emoji) }
        )
    }

    private func togglePin() {
        // The bar spins until `pins(for:)` changes or five seconds pass (spec §4.7.4); pins stay
        // non-optimistic (I-PIN-02 PRESERVE).
        pinFeedbackCount += 1
        pinActivity.begin(signature: model.pins(for: message.contactID).map(\.pinID))
        model.togglePin(messageID: message.id)
    }
}

/// The bubble surface, or nothing at all for a jumbo-emoji message (§4.9).
private struct TaoIOSBubbleSurface: ViewModifier {
    let isEnabled: Bool
    let isOutgoing: Bool
    let tail: TaoUIBubbleTail
    var isMediaOnly = false
    let highlighted: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.taoBubble(
                isOutgoing: isOutgoing,
                tail: tail,
                isMediaOnly: isMediaOnly,
                highlighted: highlighted
            )
        } else {
            content.contentShape(Rectangle())
        }
    }
}

/// One labelled bubble element plus its custom actions (§6.1).
struct TaoIOSBubbleAccessibility: ViewModifier {
    struct Action: Identifiable {
        /// The name, not a fresh `UUID()`: the list is rebuilt on every body pass of every visible
        /// row, and the names are already unique within one bubble (I3 review round 1, R11).
        var id: String { name }
        let name: String
        let perform: () -> Void
    }

    let label: String
    let actions: [Action]

    func body(content: Content) -> some View {
        actions.reduce(
            AnyView(
                content
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(label))
            )
        ) { view, action in
            AnyView(view.accessibilityAction(named: Text(action.name), action.perform))
        }
    }
}

// MARK: - Footer layout (§4.8.4)

/// Puts the footer inline after a single line of text, or on its own compact trailing row.
///
/// The layout never injects spacer or figure-space characters into the markdown, because that would
/// pollute text selection and Copy; it measures instead. The twin of `TaoBubbleFooterLayout`.
struct TaoIOSBubbleFooterLayout: Layout {
    /// One line of the bubble's text font, at the current Dynamic Type size.
    let singleLineHeight: CGFloat
    /// False when the caller already knows the text is a block (a line break, a long line).
    var allowsInline = true
    /// The gap between the text and an inline footer.
    var spacing: CGFloat = 6
    /// The gap above a footer on its own row.
    var rowSpacing: CGFloat = 2

    private struct Plan {
        var isInline: Bool
        var contentSize: CGSize
        var footerSize: CGSize
        var size: CGSize
        var baseline: CGFloat
        var contentBaseline: CGFloat
        var footerBaseline: CGFloat
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        return plan(proposal: proposal, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let plan = plan(proposal: proposal, subviews: subviews)
        if plan.isInline {
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + plan.baseline - plan.contentBaseline),
                proposal: ProposedViewSize(plan.contentSize)
            )
            subviews[1].place(
                at: CGPoint(
                    x: bounds.maxX - plan.footerSize.width,
                    y: bounds.minY + plan.baseline - plan.footerBaseline
                ),
                proposal: ProposedViewSize(plan.footerSize)
            )
        } else {
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                proposal: ProposedViewSize(plan.contentSize)
            )
            subviews[1].place(
                at: CGPoint(
                    x: bounds.maxX - plan.footerSize.width,
                    y: bounds.minY + plan.contentSize.height + rowSpacing
                ),
                proposal: ProposedViewSize(plan.footerSize)
            )
        }
    }

    private func plan(proposal: ProposedViewSize, subviews: Subviews) -> Plan {
        let footerSize = subviews[1].sizeThatFits(.unspecified)
        let footerDimensions = subviews[1].dimensions(in: ProposedViewSize(footerSize))
        let limit = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }

        if allowsInline {
            let ideal = subviews[0].sizeThatFits(.unspecified)
            let fits = limit.map { ideal.width + spacing + footerSize.width <= $0 } ?? true
            if ideal.height <= 1.5 * singleLineHeight, fits {
                let contentDimensions = subviews[0].dimensions(in: ProposedViewSize(ideal))
                let contentBaseline = contentDimensions[.lastTextBaseline]
                let footerBaseline = footerDimensions[.lastTextBaseline]
                let baseline = max(contentBaseline, footerBaseline)
                let height = baseline + max(
                    ideal.height - contentBaseline,
                    footerSize.height - footerBaseline
                )
                return Plan(
                    isInline: true,
                    contentSize: ideal,
                    footerSize: footerSize,
                    size: CGSize(width: ideal.width + spacing + footerSize.width, height: height),
                    baseline: baseline,
                    contentBaseline: contentBaseline,
                    footerBaseline: footerBaseline
                )
            }
        }

        let contentSize = subviews[0].sizeThatFits(ProposedViewSize(width: limit, height: nil))
        return Plan(
            isInline: false,
            contentSize: contentSize,
            footerSize: footerSize,
            size: CGSize(
                width: max(contentSize.width, footerSize.width),
                height: contentSize.height + rowSpacing + footerSize.height
            ),
            baseline: 0,
            contentBaseline: 0,
            footerBaseline: footerDimensions[.lastTextBaseline]
        )
    }
}

// MARK: - Reaction chips (§4.13)

/// The chips under a bubble, in `reactionSummary` order (count desc → quick set → emoji).
struct TaoIOSReactionChips: View {
    let summaries: [TaoIOSReactionSummary]
    let isOutgoing: Bool
    let maxWidth: CGFloat
    let toggle: (String) -> Void

    var body: some View {
        HStack(spacing: 0) {
            if isOutgoing { Spacer(minLength: 0) }
            TaoIOSFlowLayout(spacing: TaoUIMetrics.space[1]) {
                ForEach(summaries) { summary in
                    chip(summary)
                }
            }
            if !isOutgoing { Spacer(minLength: 0) }
        }
        .frame(maxWidth: maxWidth)
    }

    private func chip(_ summary: TaoIOSReactionSummary) -> some View {
        Button {
            toggle(summary.emoji)
        } label: {
            HStack(spacing: 3) {
                Text(summary.emoji)
                    .font(.callout)
                if summary.count >= 2 {
                    Text("\(summary.count)")
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(TaoUIColor.incomingSecondary)
                }
            }
            .padding(.horizontal, TaoUIMetrics.space[3])
            .frame(height: TaoUIMetrics.reactionChipHeight)
            .background(
                Capsule().fill(
                    summary.includesMe ? TaoUIColor.reactionChipMineFill : TaoUIColor.reactionChipFill
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    summary.includesMe ? TaoUIColor.reactionChipMineStroke : .clear,
                    lineWidth: 1
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(Text("\(summary.emoji), \(summary.joinedNames)"))
        .accessibilityHint(Text(hint(summary)))
        .contextMenu {
            whoReacted(summary)
        }
    }

    private func hint(_ summary: TaoIOSReactionSummary) -> String {
        summary.includesMe
            ? String(
                localized: "Double-tap to remove your reaction",
                comment: "Accessibility hint of a reaction chip I am part of"
            )
            : String(
                localized: "Double-tap to add your reaction",
                comment: "Accessibility hint of a reaction chip I am not part of"
            )
    }

    /// §4.14.7: who reacted, then the one action.
    @ViewBuilder
    private func whoReacted(_ summary: TaoIOSReactionSummary) -> some View {
        Section(String(
            localized: "\(summary.emoji) Reactions",
            comment: "Header of the who-reacted menu of one reaction chip"
        )) {
            ForEach(summary.reactorNames, id: \.self) { name in
                Button(name) {}
                    .disabled(true)
            }
        }

        Divider()

        Button {
            toggle(summary.emoji)
        } label: {
            if summary.includesMe {
                Text(String(localized: "Remove My Reaction", comment: "Who-reacted menu action"))
            } else {
                Text(String(localized: "Add \(summary.emoji)", comment: "Who-reacted menu action"))
            }
        }
    }
}

/// Who reacted, as a popover (§4.13, §6.1). The chip's long-press menu is the touch door to the same
/// rows; this one is what the bubble's "Show Reactions" accessibility action opens.
struct TaoIOSReactorList: View {
    let summaries: [TaoIOSReactionSummary]

    var body: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
            ForEach(summaries) { summary in
                VStack(alignment: .leading, spacing: TaoUIMetrics.space[0]) {
                    Text(String(
                        localized: "\(summary.emoji) Reactions",
                        comment: "Header of the who-reacted menu of one reaction chip"
                    ))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(TaoUIColor.incomingSecondary)
                    ForEach(summary.reactorNames, id: \.self) { name in
                        Text(name)
                            .font(.callout)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(TaoUIMetrics.space[5])
        .frame(minWidth: 180, alignment: .leading)
    }
}

// MARK: - Bot keyboard (§4.8.8)

/// The buttons under an incoming bot message — and the read-only preview of the same buttons under
/// my own reply (**Changed**: iOS used to hide them on outgoing messages, R-33).
struct TaoIOSBotKeyboard: View {
    let message: TaoIOSChatMessage
    let buttons: [TaoIOSMessageButton]
    let maxWidth: CGFloat
    /// The bubble's own width, so a keyboard is never narrower than its bubble (§4.8.8).
    var bubbleWidth: CGFloat = 0
    /// The row's local lock, set only after the model accepted the reply (§7.3 #2).
    let pendingButtonID: String?
    let tap: (TaoIOSMessageButton) -> Void
    var model: TaoIOSModel? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// A keyboard is at least this wide on iOS, and never wider than the bubble limit.
    private static let minimumWidth: CGFloat = 240

    var body: some View {
        Group {
            if message.isOutgoing {
                preview
            } else {
                keyboard
            }
        }
        .frame(width: min(maxWidth, max(Self.minimumWidth, bubbleWidth)), alignment: .leading)
    }

    private var keyboard: some View {
        TaoIOSInlineKeyboardLayout(
            titles: buttons.map(\.title),
            accessibilityLayout: dynamicTypeSize.isAccessibilitySize
        ) {
            ForEach(buttons) { button in
                Button {
                    tap(button)
                } label: {
                    if pendingButtonID == button.id {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityHidden(true)
                    } else {
                        HStack(spacing: 6) {
                            if let model, button.messageText.hasPrefix("tao-mini-app:") {
                                TaoMiniAppIconView(model: model, instanceID: String(button.messageText.dropFirst("tao-mini-app:".count)).trimmingCharacters(in: .whitespacesAndNewlines), title: button.title, size: 20)
                            }
                            Text(button.title)
                        }
                    }
                }
                .buttonStyle(TaoIOSBotButtonStyle())
                .contextMenu {
                    if let model, button.messageText.hasPrefix("tao-mini-app:") {
                        TaoMiniAppPinButton(model: model, instanceID: String(button.messageText.dropFirst("tao-mini-app:".count)).trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
                .hoverEffect(.highlight)
                // Used → the native "dimmed" trait; pending → every other button waits.
                .disabled(isUsed || (pendingButtonID != nil && pendingButtonID != button.id))
                .accessibilityLabel(Text(button.title))
                .modifier(TaoIOSUsedButtonHint(isUsed: isUsed, hint: alreadyAnswered))
            }
        }
        // Used: 45 % and not hit-testable, one-shot for **all** buttons of the message (I-BOT-01
        // PRESERVE).
        .opacity(isUsed ? 0.45 : 1)
        .allowsHitTesting(!isUsed)
    }

    private var isUsed: Bool {
        message.areButtonsDisabled
    }

    /// My own outgoing message shows what the recipient sees, at 60 %, with nothing to press.
    private var preview: some View {
        TaoIOSInlineKeyboardLayout(
            titles: buttons.map(\.title),
            accessibilityLayout: dynamicTypeSize.isAccessibilitySize
        ) {
            ForEach(buttons) { button in
                Text(button.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(TaoUIColor.accentText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, TaoUIMetrics.space[3])
                    .padding(.vertical, TaoUIMetrics.space[1])
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: TaoUIMetrics.keyboardButtonHeight)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(TaoUIColor.incomingBubble)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(TaoUIColor.incomingStroke, lineWidth: 1)
                    )
                    .accessibilityLabel(Text(String(
                        localized: "Button preview: \(button.title)",
                        comment: "Accessibility label of a bot button shown on my own message"
                    )))
                    .accessibilityHint(Text(String(
                        localized: "Buttons are for the recipient",
                        comment: "Accessibility hint of a bot button shown on my own message"
                    )))
            }
        }
        .opacity(0.6)
        .allowsHitTesting(false)
    }

    private var alreadyAnswered: String {
        String(localized: "Already answered", comment: "Accessibility hint of a used bot keyboard")
    }
}

/// "Already answered" on a used bot button (§4.8.8) — applied only when it is true, so an enabled
/// button carries no empty hint.
private struct TaoIOSUsedButtonHint: ViewModifier {
    let isUsed: Bool
    let hint: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if isUsed {
            content.accessibilityHint(Text(hint))
        } else {
            content
        }
    }
}

/// The one button of a `tao-silence-secret-request` bubble: "Enter secret" opens the entry sheet,
/// and once the model has sent the answer it locks to "Sent" — the lock is the model's
/// UserDefaults set, so it survives a relaunch and a history replay. Same look as a bot button
/// (`TaoIOSBotButtonStyle`, §4.8.8).
private struct TaoIOSSecretRequestButton: View {
    let isAnswered: Bool
    let onTap: () -> Void

    var body: some View {
        let button = Button(action: onTap) {
            Text(isAnswered
                ? String(localized: "Sent", comment: "Secret request button once answered")
                : String(localized: "Enter Secret", comment: "Secret request button"))
        }
        .buttonStyle(TaoIOSBotButtonStyle())
        .disabled(isAnswered)
        .opacity(isAnswered ? 0.6 : 1)

        if isAnswered {
            button.accessibilityHint(Text(String(
                localized: "Already answered",
                comment: "Accessibility hint of an answered secret request button"
            )))
        } else {
            button
        }
    }
}

/// The bot banner's buttons (design-spec §4.7.5, §4.8.8): equal-width rows in the banner card, never
/// disabled (I-PIN-03 PRESERVE) — the tapped one shows a `ProgressView` in its place and swallows
/// further taps until the banner is re-fetched or the host's 5 s deadline passes (UX-60).
struct TaoIOSBannerButtons: View {
    let buttons: [TaoIOSMessageButton]
    /// The button that is waiting for its banner refresh, if any.
    let pendingButtonID: String?
    let onTap: (TaoIOSMessageButton) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        TaoIOSInlineKeyboardLayout(
            titles: buttons.map(\.title),
            accessibilityLayout: dynamicTypeSize.isAccessibilitySize
        ) {
            ForEach(buttons) { button in
                Button {
                    onTap(button)
                } label: {
                    if pendingButtonID == button.id {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityHidden(true)
                    } else {
                        Text(button.title)
                    }
                }
                .buttonStyle(TaoIOSBotButtonStyle())
                .hoverEffect(.highlight)
                .accessibilityLabel(Text(button.title))
            }
        }
    }
}

/// Equal-width rows of bot-keyboard buttons (design-spec §4.8.8). Row membership is decided by the
/// twin `TaoIOSKeyboardRows`; this layout only measures (an ideal width per title) and places. The
/// subviews must be in the same order as `titles`.
struct TaoIOSInlineKeyboardLayout: Layout {
    let titles: [String]
    var spacing: CGFloat = TaoUIMetrics.space[2]
    var rowHeight: CGFloat = TaoUIMetrics.keyboardButtonHeight
    var accessibilityLayout = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = resolvedWidth(proposal: proposal, subviews: subviews)
        let rows = rows(width: width, subviews: subviews)
        guard !rows.isEmpty else { return .zero }
        let heights = rows.map { height(of: $0, width: width, subviews: subviews) }
        return CGSize(
            width: width,
            height: heights.reduce(0, +) + CGFloat(rows.count - 1) * spacing
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = rows(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            let columns = CGFloat(row.count)
            let columnWidth = max(0, (bounds.width - spacing * (columns - 1)) / columns)
            let rowHeight = height(of: row, width: bounds.width, subviews: subviews)
            var x = bounds.minX
            for index in row where index < subviews.count {
                subviews[index].place(
                    at: CGPoint(x: x, y: y),
                    proposal: ProposedViewSize(width: columnWidth, height: rowHeight)
                )
                x += columnWidth + spacing
            }
            y += rowHeight + spacing
        }
    }

    /// 36 pt is the button's **floor**, not a clamp (the rule I2 found for the pinned bar and the
    /// collapsed banner): at accessibility Dynamic Type sizes a title needs two lines' worth of
    /// height, and a fixed row drew it outside its own tile (§6.1 "no fixed-width text containers").
    private func height(of row: Range<Int>, width: CGFloat, subviews: Subviews) -> CGFloat {
        let columns = CGFloat(row.count)
        let columnWidth = max(0, (width - spacing * (columns - 1)) / columns)
        let tallest = row.reduce(CGFloat.zero) { result, index in
            guard index < subviews.count else { return result }
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: columnWidth, height: nil))
            return max(result, size.height)
        }
        return max(rowHeight, tallest)
    }

    /// A layout with no width proposal (a `sizeThatFits(.unspecified)` probe) falls back to the sum of
    /// the buttons' ideal widths, so the banner card can still measure itself.
    private func resolvedWidth(proposal: ProposedViewSize, subviews: Subviews) -> CGFloat {
        if let width = proposal.width, width > 0, width < .infinity {
            return width
        }
        let ideal = subviews.reduce(CGFloat.zero) { $0 + $1.sizeThatFits(.unspecified).width }
        return ideal + spacing * CGFloat(max(0, subviews.count - 1))
    }

    private func rows(width: CGFloat, subviews: Subviews) -> [Range<Int>] {
        var idealByTitle: [String: CGFloat] = [:]
        for (index, title) in titles.enumerated() where index < subviews.count {
            let ideal = subviews[index].sizeThatFits(.unspecified).width
            idealByTitle[title] = max(idealByTitle[title] ?? 0, ideal)
        }
        return TaoIOSKeyboardRows.rows(
            for: titles,
            accessibilityLayout: accessibilityLayout
        ) { title, buttonsInRow in
            let columns = CGFloat(buttonsInRow)
            let columnWidth = (width - spacing * (columns - 1)) / columns
            // Half a point of slack: an equal column that matches the ideal width to the pixel is
            // not a truncation.
            return (idealByTitle[title] ?? 0) > columnWidth + 0.5
        }
    }
}

/// The one bot-button look (design-spec §4.8.8): an incoming-bubble tile with the accent title, never
/// glass — bot buttons are content (spec §2.6).
struct TaoIOSBotButtonStyle: ButtonStyle {
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(TaoUIColor.accentText)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, TaoUIMetrics.space[3])
            .padding(.vertical, TaoUIMetrics.space[1])
            .frame(maxWidth: .infinity)
            // A floor, not a clamp: at accessibility sizes the title is taller than 36 pt and a
            // fixed height drew it outside the tile (§6.1).
            .frame(minHeight: TaoUIMetrics.keyboardButtonHeight)
            .background(shape.fill(TaoUIColor.incomingBubble))
            .overlay(shape.stroke(TaoUIColor.incomingStroke, lineWidth: 1))
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: - Thread link (§4.8.10)

/// "💬 3 Replies · 14:10 ›" — one idiom on both platforms, replacing the iOS border / stripe /
/// shadow / capsule (I-BUB-05 **Changed**) and keeping the a11y wording.
struct TaoIOSThreadLink: View {
    let count: Int
    /// The model's own summary ("3 replies"), used verbatim in the accessibility label.
    let summary: String
    let lastReplyDate: Date?
    /// Replies arrived while the thread was not open (the chat suppressed unread): the accent dot.
    var hasNotice: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: TaoUIMetrics.space[1]) {
                Image(systemName: "bubble.left.and.bubble.right")
                Text("\(count) Replies", comment: "Number of replies in a thread")
                if let lastReplyDate {
                    Text(verbatim: "· \(TaoUIDate.bubbleTime(lastReplyDate))")
                        .monospacedDigit()
                }
                Image(systemName: "chevron.forward")
                    .font(.caption2.weight(.semibold))
                if hasNotice {
                    Circle()
                        .fill(TaoUIColor.accentFill)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                }
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(TaoUIColor.accentText)
            // §4.8.10: a 44 pt hit height on iOS.
            .frame(minHeight: TaoUIMetrics.minHitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(Text(hasNotice
            ? String(
                localized: "Open thread, \(summary), new replies",
                comment: "Accessibility label of the thread link under a message when new replies arrived"
            )
            : String(
                localized: "Open thread, \(summary)",
                comment: "Accessibility label of the thread link under a message"
            )))
    }
}

/// One markdown-image scan per distinct text: the only inline image a message has, when it has
/// exactly one and no attachment (§4.14.1's image-items rule), memoised because the menu that needs
/// it is built on every body pass (G-37).
nonisolated enum TaoIOSInlineImageLinkMemo {
    private final class Entry {
        let text: String
        let url: URL?

        init(text: String, url: URL?) {
            self.text = text
            self.url = url
        }
    }

    private static let cache: NSCache<NSNumber, Entry> = {
        let cache = NSCache<NSNumber, Entry>()
        cache.countLimit = 600
        return cache
    }()

    static func link(in text: String) -> URL? {
        let key = NSNumber(value: text.hashValue)
        if let entry = cache.object(forKey: key), entry.text == text {
            return entry.url
        }
        let references = TaoIOSMarkdownImageParser.parts(in: text)
            .compactMap { part -> TaoIOSMarkdownImageReference? in
                guard case .image(let reference) = part.kind else { return nil }
                return reference
            }
        let url = references.count == 1 ? references[0].shareURL : nil
        cache.setObject(Entry(text: text, url: url), forKey: key)
        return url
    }
}

// MARK: - Contact card (§4.9, docs/protocol.md "Contact Cards")

/// A shared account inside the bubble: its 40 pt avatar (the account's public one, initials until it
/// has loaded), the name and its kind in the caption colour, and one full-width bordered button —
/// **Message** when the roster has the account, **Add** when it does not, none for this account's own,
/// which says "This is you" instead. The button is its own accessibility element.
struct TaoIOSContactCardView: View {
    @Bindable var model: TaoIOSModel
    let card: TaoContactCard
    /// The chat the card is in, where **Add**'s toast goes.
    let contactID: String
    let isOutgoing: Bool

    var body: some View {
        let contact = model.contactCardContact(card)
        let action = model.contactCardAction(card)
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
            HStack(spacing: TaoUIMetrics.space[3]) {
                TaoIOSContactAvatar(contact: contact, size: 40, accessibilityHidden: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(contact.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(kindLabel(contact))
                        .font(.caption)
                        .foregroundStyle(captionColor)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(String(
                localized: "Contact \(contact.displayName)",
                comment: "Accessibility label of a contact card in a message"
            )))
            .accessibilityValue(Text(kindLabel(contact)))

            switch action {
            case .message:
                button(String(localized: "Message", comment: "Contact card button that opens the chat")) {
                    model.openContactCardChat(card)
                }
            case .add:
                button(String(localized: "Add", comment: "Contact card button that adds the contact")) {
                    model.addContact(from: card, contactID: contactID)
                }
                .disabled(model.addingContactCardIDs.contains(card.accountID))
            case .own:
                Text(String(localized: "This is you", comment: "Contact card of the reader's own account"))
                    .font(.caption)
                    .foregroundStyle(captionColor)
            case .technical:
                // docs/client.md "Technical accounts": no Message, no Add.
                EmptyView()
            }
        }
        .frame(minWidth: 200, alignment: .leading)
        .task(id: card.accountID) {
            await model.loadContactCardAvatar(card)
        }
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        // White on the ink bubble, the accent on the paper one (§2.1).
        .tint(isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentText)
    }

    /// "Bot" / "Person" / "Contact" when the kind is unknown (§4.9).
    private func kindLabel(_ contact: TaoIOSContact) -> String {
        switch contact.kind {
        case .bot: String(localized: "Bot", comment: "Kind of a contact")
        case .person: String(localized: "Person", comment: "Kind of a contact")
        case nil: String(localized: "Contact", comment: "Kind of a contact that is not known")
        }
    }

    private var captionColor: Color {
        isOutgoing ? TaoUIColor.outgoingSecondary : TaoUIColor.incomingSecondary
    }
}

/// "Forwarded from <name>" above a forwarded copy (§4.8.11, G-21).
///
/// It sits **above** the bubble rather than inside it, next to the reaction chips and the thread
/// link: a photo bubble runs its picture edge to edge and is clipped as a whole, so a line inside it
/// would have to break that rule for every media shape. Outside, one small line covers them all.
/// `.footnote` is the small-label token this file already uses under a bubble (the thread link).
struct TaoIOSForwardedHeader: View {
    let name: String

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[1]) {
            Image(systemName: "arrowshape.turn.up.forward")
                .imageScale(.small)
            Text("Forwarded from \(name)")
                .lineLimit(1)
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }
}

/// "from the browser" **under** a message that was written somewhere else (§4.8.12). Outside the
/// bubble for the reason the forwarded header is, and lighter than it: it is a footnote about the
/// message, not part of it. The sender's own label ("Chrome · macOS") is the VoiceOver hint.
struct TaoIOSOriginCaption: View {
    let text: String
    let systemImage: String?
    let detail: String?

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[1]) {
            if let systemImage {
                Image(systemName: systemImage)
                    .imageScale(.small)
            }
            Text(text)
                .lineLimit(1)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityHint(detail.map { Text($0) } ?? Text(""))
    }
}

// MARK: - Swipe to thread (§4.8.6, §5.2.1)

/// The kill switch and the metrics of the swipe-left-to-reply gesture. A `UIPanGestureRecognizer`
/// through `UIGestureRecognizerRepresentable` (iOS 18), never a SwiftUI `DragGesture` inside the
/// scroll view: only a real recogniser can refuse to run simultaneously with the scroll pan and
/// with the system's back swipes.
enum TaoIOSSwipeToThread {
    /// One switch, so the gesture can be turned off without touching the rows (spec §4.8.6).
    static let isEnabled = true
    /// How far the bubble follows the finger.
    static let maximumOffset: CGFloat = 64
    /// Crossing this plays `.impact(weight: .light)`; releasing past it opens the thread.
    static let threshold: CGFloat = 56
}

/// Attaches the recogniser only where the gesture applies, so a reply or a message that cannot start
/// a thread carries no extra recogniser at all.
/// The paper disc behind the swipe cue, under Reduce Motion only (§2.8). With motion the glyph is
/// revealed on the chat ground itself and needs nothing behind it; standing still over the bubble it
/// would otherwise be accent-on-ink for my own messages.
private struct TaoIOSSwipeCueBackdrop: ViewModifier {
    let isEnabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content
                .padding(5)
                .background(Circle().fill(TaoUIColor.chatBackground))
        } else {
            content
        }
    }
}

private struct TaoIOSSwipeToThreadModifier: ViewModifier {
    let isEnabled: Bool
    let directionSign: CGFloat
    @Binding var progress: CGFloat
    let onThreshold: () -> Void
    let onCommit: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.gesture(TaoIOSSwipeToThreadGesture(
                directionSign: directionSign,
                progress: $progress,
                onThreshold: onThreshold,
                onCommit: onCommit
            ))
        } else {
            content
        }
    }
}

private struct TaoIOSSwipeToThreadGesture: UIGestureRecognizerRepresentable {
    /// +1 left-to-right, −1 right-to-left: spec §6 asks the swipe to follow the reading direction,
    /// so everything below is expressed as "toward the leading edge" times this.
    let directionSign: CGFloat
    @Binding var progress: CGFloat
    let onThreshold: () -> Void
    let onCommit: () -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var didCrossThreshold = false
        var directionSign: CGFloat = 1

        /// §4.8.6: toward the **leading** edge and horizontally dominant, or the gesture never
        /// begins — which is what keeps it away from the scroll pan, the iOS 18 edge back-swipe and
        /// the iOS 26 content-area back swipe (both of them toward the trailing edge).
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let translation = pan.translation(in: pan.view)
            return translation.x * directionSign < 0 && abs(translation.x) > 1.5 * abs(translation.y)
        }

        /// Never at the same time as the scroll view's pan (or any other recogniser).
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        let coordinator = Coordinator()
        coordinator.directionSign = directionSign
        return coordinator
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.delegate = context.coordinator
        recognizer.maximumNumberOfTouches = 1
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        // The layout direction can change under the app (a language switch), and the coordinator
        // outlives one body pass.
        context.coordinator.directionSign = directionSign
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let translation = recognizer.translation(in: recognizer.view)
        /// Distance dragged toward the leading edge, never negative.
        let towardsLeading = -translation.x * directionSign
        switch recognizer.state {
        case .began, .changed:
            let followed = max(0, min(TaoIOSSwipeToThread.maximumOffset, towardsLeading))
            progress = followed
            if followed >= TaoIOSSwipeToThread.threshold {
                if !context.coordinator.didCrossThreshold {
                    context.coordinator.didCrossThreshold = true
                    onThreshold()
                }
            } else {
                context.coordinator.didCrossThreshold = false
            }
        case .ended:
            let crossed = towardsLeading >= TaoIOSSwipeToThread.threshold
            context.coordinator.didCrossThreshold = false
            withAnimation(.spring(duration: 0.25)) { progress = 0 }
            if crossed { onCommit() }
        case .cancelled, .failed:
            context.coordinator.didCrossThreshold = false
            withAnimation(.spring(duration: 0.25)) { progress = 0 }
        default:
            break
        }
    }
}

// MARK: - Hover bar (§4.8.7, iPad pointer)

/// When the hover bar appears and disappears — the whole of it, so the dwell, the grace period and
/// the two hover regions can be reasoned about without a pointer. The twin of `TaoHoverBarLogic`.
enum TaoIOSHoverBarLogic {
    /// The dwell before the bar appears (§4.8.7).
    static let dwell: TimeInterval = 0.15
    /// The grace before it disappears again: the time the pointer needs to cross the gap.
    static let grace: TimeInterval = 0.25

    enum Decision: Equatable {
        case none
        case show(after: TimeInterval)
        case hide(after: TimeInterval)
    }

    static func decide(
        isHovering: Bool,
        isShown: Bool,
        isReacting: Bool,
        isScrolling: Bool
    ) -> Decision {
        // The popover is anchored to the bar's React button: hiding the bar would close it.
        if isReacting { return .none }
        if isScrolling { return isShown ? .hide(after: 0) : .none }
        if isHovering { return isShown ? .none : .show(after: dwell) }
        return isShown ? .hide(after: grace) : .none
    }
}

/// The bar's geometry (§4.8.7): the gap between bubble and bar is padding **inside** the bar's own
/// view, so `offset` equals the padded width and the two hover regions touch.
enum TaoIOSHoverBarMetrics {
    static let padding: CGFloat = 4
    static let gap: CGFloat = TaoUIMetrics.space[2]
    /// The circles are 36 pt here: three 44 pt ones beside a bubble would be wider than the gutter.
    static let button: CGFloat = 36

    static func width(buttons: Int) -> CGFloat {
        let count = max(1, buttons)
        return 2 * padding + CGFloat(count) * button + CGFloat(count - 1) * TaoUIMetrics.space[2]
    }

    static func offset(buttons: Int) -> CGFloat {
        width(buttons: buttons) + gap
    }
}

/// React · Reply in Thread · More, beside the bubble's top outer edge (iPad with a pointer).
struct TaoIOSMessageHoverBar: View {
    let canReact: Bool
    /// The chat's default reply is offered (docs/client.md "Replies"); `replyLabel` names it.
    let canReplyInThread: Bool
    var replyLabel = String(localized: "Reply in Thread", comment: "Hover bar button and context menu item")
    @Binding var isReacting: Bool
    let hasReacted: (String) -> Bool
    let react: (String) -> Void
    let replyInThread: () -> Void
    let menu: () -> AnyView

    var body: some View {
        TaoUIGlassGroup(spacing: TaoUIMetrics.space[2]) {
            HStack(spacing: TaoUIMetrics.space[2]) {
                if canReact {
                    Button {
                        isReacting = true
                    } label: {
                        icon("face.smiling")
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityLabel(Text(String(localized: "React", comment: "Hover bar button")))
                    .popover(isPresented: $isReacting) {
                        TaoIOSQuickReactions(hasReacted: hasReacted, react: react)
                            .presentationCompactAdaptation(.popover)
                    }
                }

                if canReplyInThread {
                    Button(action: replyInThread) {
                        icon("arrowshape.turn.up.left")
                    }
                    .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    .accessibilityLabel(Text(replyLabel))
                }

                Menu {
                    menu()
                } label: {
                    icon("ellipsis")
                }
                .menuStyle(.borderlessButton)
                .hoverEffect(.highlight)
                .accessibilityLabel(Text(String(localized: "More", comment: "Hover bar button")))
            }
            .padding(TaoIOSHoverBarMetrics.padding)
            .taoGlass(Capsule(), interactive: true)
        }
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(TaoUIColor.incomingText)
            .frame(width: TaoIOSHoverBarMetrics.button, height: TaoIOSHoverBarMetrics.button)
            .contentShape(Circle())
    }
}

/// The quick-reaction popover of the hover bar (§4.13): the same eight emoji as the menu palette, in
/// 44 pt glyph cells (the iOS minimum target; the spec's 40 pt is the Mac's).
struct TaoIOSQuickReactions: View {
    let hasReacted: (String) -> Bool
    let react: (String) -> Void

    private static let cell: CGFloat = 44

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[1]) {
            ForEach(TaoIOSReactionEmoji.choices, id: \.self) { emoji in
                Button {
                    react(emoji)
                } label: {
                    Text(emoji)
                        .font(.title3)
                        .frame(width: Self.cell, height: Self.cell)
                        .background {
                            if hasReacted(emoji) {
                                Circle().fill(TaoUIColor.accentFill.opacity(0.14))
                            }
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel(Text(emoji))
            }
        }
        .padding(.horizontal, TaoUIMetrics.space[3])
        .padding(.vertical, TaoUIMetrics.space[2])
    }
}

// MARK: - Shared leaves

/// Which shape the eight quick reactions take in a context menu (§4.13). One compile-time constant
/// per platform, decided by the `ios-18-context-menu` acceptance shot — not by taste.
enum TaoIOSReactionMenuStyle {
    case palette
    case submenu

    static let current: TaoIOSReactionMenuStyle = .palette
}

enum TaoIOSReactionEmoji {
    static let choices = ["👍", "❤️", "😂", "🎉", "🔥", "😮", "😢", "🙏"]
}

/// Wrapping rows of leading-aligned subviews (the kept layout of the reaction chips). It reports the
/// width it actually uses, so a caller can push a short row to the trailing edge.
struct TaoIOSFlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        layout(proposal: proposal, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let placements = layout(proposal: proposal, subviews: subviews).placements
        for placement in placements {
            subviews[placement.index].place(
                at: CGPoint(x: bounds.minX + placement.origin.x, y: bounds.minY + placement.origin.y),
                proposal: ProposedViewSize(placement.size)
            )
        }
    }

    private func layout(proposal: ProposedViewSize, subviews: Subviews) -> (size: CGSize, placements: [Placement]) {
        let maxWidth = proposal.width ?? 260
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        var placements: [Placement] = []

        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }

            placements.append(Placement(index: index, origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            usedWidth = max(usedWidth, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }

        return (CGSize(width: min(maxWidth, usedWidth), height: y + rowHeight), placements)
    }

    private struct Placement {
        var index: Int
        var origin: CGPoint
        var size: CGSize
    }
}
