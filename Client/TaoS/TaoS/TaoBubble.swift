//
//  TaoBubble.swift
//  TaoS
//
//  The message row and everything that hangs off it (design-spec §4.8, §4.13, §4.14.2): the bubble,
//  its footer layout, the reaction chips and who reacted, the bot keyboard, the thread link, the
//  hover actions with their quick-reaction popover, and the one context-menu list both menus build from.
//
//  Split out of ContentView.swift in step 0a-3; rewritten in M3. M4 wired in the new media leaves of
//  `TaoMessageMedia.swift` (§4.9), the media bubble with its overlaid footer (§4.8.4) and the four
//  attachment items 10–13 of the merged menu (§4.14.2).
//

import AppKit
import SwiftUI

// MARK: - Row

/// One timeline row: the bubble plus everything the spec puts **below** it — reaction chips, the bot
/// keyboard and the thread link (§4.8.2). They are tappable controls and therefore siblings of the
/// bubble, not children of its double-click layer (§4.8.6).
struct TaoMessageRow: View, Equatable {
    @Environment(\.taoScope) private var scope
    @Bindable var model: TaoClientModel
    let message: TaoChatMessage
    var position = TaoUIGroupPosition(isFirst: true, isLast: true)
    /// The width limit of §4.8.1, measured once by the timeline and passed down as a plain value.
    let maxWidth: CGFloat
    var showsThreadSummary = true
    /// False for replies inside a thread: the two thread items make no sense there (UX-22).
    var allowsThreadActions = true
    /// The thread view's root when this row is shown in a thread view (the inspector panel or the
    /// detached window): a reply here quotes in that view's composer (docs/client.md "Replies").
    var threadRoot: TaoChatMessage? = nil
    var isHighlighted = false
    var isScrolling = false
    /// DEBUG demo stages only (`-TaoSDemoStage hover`): a screenshot has no pointer to hover with.
    var forcesHoverBar = false
    /// List-level state, so only one quick-reaction popover is ever presented (§4.13).
    @Binding var reactingMessageID: UUID?
    var onAIRequest: ((TaoAIRequest) -> Void)? = nil

    @Environment(\.openWindow) private var openWindow
    /// The Quick Look panel of §4.20, hosted by the chat detail (and by the Thread window).
    @Environment(\.taoQuickLook) private var quickLook
    /// A pin started from this menu spins the pinned bar (M2 → M3 carried requirement).
    @EnvironmentObject private var pinActivity: TaoPinActivity
    /// Where `NSSharingServicePicker` points: at **this** bubble, not the window centre (§4.14.2
    /// item 13). The box is a reference the AppKit view fills in; it is never read during layout.
    @State private var shareAnchor = TaoSharingAnchorBox()
    /// The message's only inline markdown image once it has loaded, so Copy Image / Quick Look /
    /// Save… / Share… can reach it from the menu (§4.14 image-items rule).
    @State private var inlineImage: TaoImageAttachment?
    /// The pointer is over the bubble, its hover actions included (§4.8.7).
    @State private var isHoveringBubble = false
    @State private var showsHoverBar = false
    @State private var hoverTask: Task<Void, Never>?
    /// §6.1 "Show Reactions": the reactor list a VoiceOver user (and anyone without a right-click)
    /// can reach without the chip's context menu.
    @State private var showsReactorList = false
    /// The bubble's own (hugging) width, so the bot keyboard is never narrower than it (§4.8.8).
    @State private var bubbleWidth: CGFloat = 0
    /// A blocked member's message in We or a group, opened by its Show (§4.22.10).
    @State private var revealsBlocked = false

    /// One line of the Mac's fixed 14 pt message text: the footer sits inline only while the text is
    /// one line (§4.8.4).
    @MainActor
    static func singleLineHeight(for fontSize: CGFloat) -> CGFloat {
        if let cached = lineHeights[fontSize] { return cached }
        let height = NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: fontSize))
        lineHeights[fontSize] = height
        return height
    }

    @MainActor private static var lineHeights: [CGFloat: CGFloat] = [:]
    @Environment(\.taoMessageFontSize) private var messageFontSize


    private var parsedText: TaoParsedMessage {
        message.parsedMessage
    }

    /// The timeline re-runs its body on every geometry settle of a chat opening (viewport height,
    /// width, near-bottom), and the `@Binding` made SwiftUI treat every row as changed, so each of
    /// those passes rebuilt every visible bubble. The model is `@Observable` and tracked by the row
    /// itself, so comparing the plain inputs is enough; of the binding only "is it this row" matters.
    static func == (lhs: TaoMessageRow, rhs: TaoMessageRow) -> Bool {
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

    private var isOutgoing: Bool {
        message.isOutgoing
    }

    /// The message's buttons, less any Mini App button that did not come from a bot.
    private var shownButtons: [TaoMessageButton] {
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
        // One read per body pass instead of one per use (risk register R11): the chips below ask for
        // it twice, and `bubbleAccessibility` takes it as a parameter for the same reason.
        let rowSummaries = summaries
        HStack(spacing: 0) {
            if isOutgoing {
                Spacer(minLength: min(80, maxWidth * 0.3))
            }

            VStack(alignment: isOutgoing ? .trailing : .leading, spacing: TaoUIMetrics.space[1]) {
                if let origin = message.forwardedFrom {
                    TaoForwardedHeader(name: model.forwardedName(for: origin))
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
                    TaoOriginCaption(
                        text: caption,
                        systemImage: TaoUIMessageOrigin.systemImage(for: message.origin),
                        detail: TaoUIMessageOrigin.detail(for: message.origin)
                    )
                    .frame(maxWidth: maxWidth, alignment: alignment)
                }

                if !rowSummaries.isEmpty {
                    TaoReactionChips(
                        summaries: rowSummaries,
                        isOutgoing: isOutgoing,
                        maxWidth: maxWidth
                    ) { emoji in
                        model.toggleReaction(messageID: message.id, emoji: emoji)
                    }
                }

                // We has no buttons (docs/protocol.md "Message features in We").
                if !shownButtons.isEmpty, !isWeMessage, !isCollapsedAsBlocked {
                    TaoBotKeyboard(
                        model: model,
                        message: message,
                        buttons: shownButtons,
                        maxWidth: maxWidth,
                        bubbleWidth: bubbleWidth
                    )
                }

                if message.secretRequest != nil, !isCollapsedAsBlocked {
                    TaoSecretRequestButton(model: model, message: message, maxWidth: maxWidth)
                }

                if showsThreadSummary, message.threadReplyCount > 0, let summary = message.threadSummary {
                    TaoThreadLink(
                        count: message.threadReplyCount,
                        summary: summary,
                        lastReplyDate: model.threadMessages(for: message).last?.timestamp,
                        hasUnread: model.hasThreadReplyNotice(for: message)
                    ) {
                        model.openThread(for: message)
                    }
                    .frame(maxWidth: maxWidth, alignment: alignment)
                }
            }

            if !isOutgoing {
                // A fixed 80 pt opposing gutter squeezed 300 pt thread/chat columns beyond
                // the bubble cap. Keep the familiar alignment without imposing a wide row.
                Spacer(minLength: min(80, maxWidth * 0.3))
            }
        }
        // §6.1: the row is a container; the bubble inside it carries the sentence, and the buttons,
        // chips, play button and thread link stay separately focusable (fixes UX-71).
        .accessibilityElement(children: .contain)
    }

    // MARK: Bubble

    private var bubble: some View {
        bubbleContent
            // §4.8.3: ink bubble → white text, paper bubble → ink text. Jumbo emoji have no bubble,
            // so they keep the label colour.
            .foregroundStyle(bubbleTextColor)
            .padding(bubblePadding)
            // The clicks a double-click may consume: the text layer (below) and the padding around
            // it. Media, buttons, chips and the thread link are siblings and answer a single click
            // at once (§4.8.6).
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .simultaneousGesture(doubleClick)
        .help(TaoUIDate.fullTimestamp(message.timestamp))
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                bubbleWidth = width
            }
            // Jumbo emoji have no bubble at all (§4.9); everything else gets fill, stroke, clip and
            // hit shape here — **before** the width cap, so a short bubble still hugs its content
            // while the cap limits what is proposed to the text (§4.8.1).
            .modifier(TaoBubbleSurface(
                isEnabled: !isJumbo,
                isOutgoing: isOutgoing,
                tail: tail,
                isMediaOnly: isMediaOnly,
                highlighted: isHighlighted
            ))
            // §4.8.7: the hover actions are drawn **on** the bubble, in its bottom trailing corner.
            // They sit inside the view `.onHover` watches, so moving onto them never ends the hover.
            .overlay(alignment: hoverActionsAlignment) {
                hoverActionsOverlay
            }
            // §4.14.2 item 13: a zero-size AppKit view the size of the bubble, so the share picker
            // opens on the bubble. It never hit-tests, so it takes nothing from the bubble above it.
            .background {
                TaoSharingAnchor(box: shareAnchor)
                    .allowsHitTesting(false)
            }
            // Hover, the menu and the actions hang off the **hugging** bubble, not off the width cap
            // below: a short bubble's actions sit in its own corner, not in the 520 pt frame's.
            .onHover { hovering in
                isHoveringBubble = hovering
                hoverChanged()
                // ⌫ deletes the bubble under the pointer (§4.14.8).
                if hovering {
                    model.hoveredMessageID = message.id
                } else if model.hoveredMessageID == message.id {
                    model.hoveredMessageID = nil
                }
            }
            .contextMenu {
                menuItems
            }
            .frame(maxWidth: maxWidth, alignment: alignment)
            // Scrolling hides the actions at once; a closing quick-reaction popover releases the
            // actions the hover state was holding open (§4.8.7).
            .onChange(of: isScrolling) {
                hoverChanged()
            }
            .onChange(of: reactingMessageID) {
                hoverChanged()
            }
            // §6.1 "Show Reactions": the same rows the chip's right-click menu lists.
            .popover(isPresented: $showsReactorList, arrowEdge: .top) {
                TaoReactorList(summaries: summaries)
            }
    }

    /// Jumbo emoji and the typing bubble have no tail (spec §2.5); everything else carries the tail
    /// on the last bubble of its group.
    private var tail: TaoUIBubbleTail {
        guard !isJumbo, !isTypingBubble, position.hasTail else { return .none }
        return isOutgoing ? .trailing : .leading
    }

    /// A photo runs edge to edge (§4.9), so a bubble that leads with one has **no** outer padding:
    /// whatever sits under the photo pads itself instead.
    private var bubblePadding: EdgeInsets {
        if isJumbo || hasImage {
            return EdgeInsets()
        }
        return TaoUIMetrics.bubblePadding
    }

    /// A photo, a video message's poster or an album: they run edge to edge at the top of the bubble.
    private var hasImage: Bool {
        !album.isEmpty
    }

    /// The message's photos and videos (§4.9 "Album"): one is drawn on its own, several as a grid.
    private var album: [TaoAlbumItem] {
        message.albumItems
    }

    /// A `video` attachment is drawn as its poster, in the photo's place (docs/protocol.md "Video
    /// attachments"); every other file keeps its chip.
    private var video: TaoFileAttachment? {
        guard album.count == 1, case .video(let video) = album.first else { return nil }
        return video
    }

    /// Photos or videos with nothing else in the bubble: the picture **is** the bubble, and the
    /// time rides on it in the `mediaOverlay` capsule (§4.8.4).
    private var isMediaOnly: Bool {
        // A reply's quote sits above the picture, inside a filled bubble (§4.8.6a).
        message.replyTo == nil
            && !album.isEmpty
            && message.audio == nil
            && message.documentFiles.isEmpty
            && parsedText.text.isEmpty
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

    /// M-BUB-02 PRESERVE: image → audio → file → text → footer inside the bubble.
    ///
    /// The photo is the one element that leaves the padding: it runs edge to edge and is clipped by
    /// the bubble shape, tail included (§4.9). Everything under it — the caption, a voice row, a file
    /// chip — carries the bubble padding itself. With no caption at all there is nothing under the
    /// photo, and the footer rides on it in the `mediaOverlay` capsule (§4.8.4).
    private var standardBody: some View {
        VStack(alignment: parsedText.text.isEmpty ? .trailing : .leading, spacing: 0) {
            // §4.8.6a: the quote of a reply, above its text or media — a sibling of the text layer,
            // so one click jumps at once. A photo runs edge to edge, so the quote pads itself then.
            if let quote = model.replyQuote(for: message) {
                TaoReplyQuoteBlock(quote: quote, isOutgoing: isOutgoing) {
                    model.jumpToQuoted(message)
                }
                .padding(hasImage ? TaoUIMetrics.bubblePadding : EdgeInsets())
                .padding(.bottom, hasImage ? 0 : TaoUIMetrics.space[2])
            }
            if album.count > 1 {
                albumArea(album)
            } else if let image = message.image {
                imageArea(image)
            } else if let video {
                videoArea(video)
            }

            if !isMediaOnly {
                VStack(
                    alignment: parsedText.text.isEmpty ? .trailing : .leading,
                    spacing: TaoUIMetrics.space[2]
                ) {
                    if let audio = message.audio {
                        voiceRow(audio)
                    }

                    // Every file that is not a video message, as a chip of its own. The message's first
                    // file opens with the chat's other media around it; a further one opens alone.
                    ForEach(Array(message.documentFiles.enumerated()), id: \.offset) { _, file in
                        HStack {
                            MessageFile(attachment: file, isOutgoing: isOutgoing) {
                                if file == message.file {
                                    quickLook(.message(id: message.id, contactID: message.contactID))
                                } else {
                                    quickLook(.file(file))
                                }
                            }
                            if let blob = file.blob { TaoOfflineFileButton(model: model, reference: blob) }
                        }
                    }

                    // A contact card (§4.9): its comment, if any, follows like a caption.
                    if let card = message.contactCard {
                        TaoContactCardView(model: model, card: card, isOutgoing: isOutgoing)
                    }

                    // docs/protocol.md "Locations": the map card. A location has no caption, so only
                    // the footer follows it.
                    if let location = message.location {
                        TaoLocationCardView(
                            location: location, isOutgoing: isOutgoing,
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
                            .frame(maxWidth: min(maxWidth, 420) - 24, alignment: .leading)
                    }
                }
                .padding(hasImage ? TaoUIMetrics.bubblePadding : EdgeInsets())
            }
        }
    }

    /// The photo, plus — when it is the whole bubble — the overlaid footer (§4.8.4).
    ///
    /// The corners: a media-**only** bubble is clipped as a whole by `taoBubble(isMediaOnly:)`, tail
    /// included, so the picture needs no clip of its own. With a caption (or a voice row, or a file
    /// chip) under it the bubble is filled and stroked instead of clipped, so the photo rounds its
    /// own **top** two corners to meet the bubble's outline — the tail is at the bottom corner and
    /// never reaches the picture. Same rule as the iOS twin (`topCornerRadius` of
    /// `TaoIOSBubbleMediaImage`).
    @ViewBuilder
    private func imageArea(_ image: TaoImageAttachment) -> some View {
        if let blob = image.blob {
            TaoLazyRemoteAttachment(model: model, reference: blob, filename: image.filename) { bytes in
                loadedImageArea(image.resolved(with: bytes))
            }
        } else { loadedImageArea(image) }
    }

    private func loadedImageArea(_ image: TaoImageAttachment) -> some View {
        InteractiveMessageImage(
            attachment: image,
            fit: CGSize(width: min(maxWidth, TaoMediaMetrics.imageFit.width), height: TaoMediaMetrics.imageFit.height),
            topCornerRadius: isMediaOnly ? nil : TaoUIMetrics.bubbleRadius,
            shareAnchor: shareAnchor
        ) {
            quickLook(.message(id: message.id, contactID: message.contactID))
        }
        // §2.4's "min 120 wide", but only where the bubble has a fill to show beside the photo. A
        // media-**only** bubble *is* the photo — `taoBubble(isMediaOnly:)` clips the content instead
        // of filling the shape — so for a sliver narrower than the floor the gutter would be a
        // transparent hole inside the bubble outline rather than a band of bubble colour. iOS has
        // applied the floor on the captioned branch alone since I4 round 3; step F takes the twin's
        // rule here (`TaoIOSBubbleMediaImage.content`).
        .frame(minWidth: isMediaOnly ? nil : TaoMediaMetrics.imageMinWidth)
        .overlay(alignment: .bottomTrailing) {
            if isMediaOnly {
                mediaFooter
                    .modifier(bubbleAccessibility(summaries))
                    // The capsule sits **on** the photo: without this a click in that corner would
                    // land on the time instead of opening the picture (§4.8.6 "the whole bubble is
                    // the content shape"). Accessibility is unaffected — the element above still
                    // carries the §6.1 sentence and every custom action.
                    .allowsHitTesting(false)
            }
        }
    }

    /// Several photos and videos as one grid (§4.9 "Album"): square tiles in rows of two or three
    /// (`TaoAlbumLayout`), each downloading on its own and opening on a click — a photo in Quick
    /// Look, a video in the player. Like a lone photo it rounds its top corners when something sits
    /// under it, and carries the time when nothing does.
    private func albumArea(_ items: [TaoAlbumItem]) -> some View {
        TaoAlbumGrid(count: items.count, width: min(maxWidth, TaoMediaMetrics.imageFit.width)) { index in
            albumTile(items[index])
        }
        .modifier(TaoMediaTopCornerClip(radius: isMediaOnly ? nil : TaoUIMetrics.bubbleRadius))
        .overlay(alignment: .bottomTrailing) {
            if isMediaOnly {
                mediaFooter
                    .modifier(bubbleAccessibility(summaries))
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func albumTile(_ item: TaoAlbumItem) -> some View {
        switch item {
        case .image(let image):
            if let blob = image.blob {
                TaoLazyRemoteAttachment(model: model, reference: blob, filename: image.filename, compact: true) { bytes in
                    albumImage(image.resolved(with: bytes))
                }
            } else {
                albumImage(image)
            }
        case .video(let video):
            TaoVideoPrefetch(model: model, video: video.videoSource) { progress in
                TaoVideoPosterTile(details: video.video, progress: progress)
            }
            // High priority, as on a lone photo: the bubble's own double-click must not swallow it.
            .contentShape(Rectangle())
            .highPriorityGesture(TapGesture().onEnded { quickLook(.video(video)) })
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(Text(String(localized: "Play video", comment: "Album tile of a video")))
            .accessibilityValue(Text(video.filename))
        }
    }

    private func albumImage(_ image: TaoImageAttachment) -> some View {
        ZStack {
            if let picture = TaoImageThumbnail.image(image.data, maxPoints: TaoMediaMetrics.imageFit.width) {
                Image(nsImage: picture)
                    .resizable()
                    .scaledToFill()
                    .accessibilityIgnoresInvertColors()
            } else {
                TaoAlbumTilePlaceholder(failed: true)
            }
        }
        .contentShape(Rectangle())
        .highPriorityGesture(TapGesture().onEnded {
            let images = message.images
            quickLook(.album(images, selected: images.firstIndex { $0.storageID == image.storageID } ?? 0))
        })
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Open image")
        .accessibilityValue(Text(image.filename))
        .help("\(image.filename) · \(image.sizeDescription)")
    }

    /// The poster of a video message, sized like a photo (§4.9) and played in the app on a click.
    /// Its file downloads as soon as the bubble shows, the ring on the poster saying how far.
    /// Under a photo it squares its corners; alone or first it rounds the top two like a photo.
    private func videoArea(_ video: TaoFileAttachment) -> some View {
        let fit = CGSize(width: min(maxWidth, TaoMediaMetrics.imageFit.width), height: TaoMediaMetrics.imageFit.height)
        return TaoVideoPrefetch(model: model, video: video.videoSource) { progress in
            MessageVideo(
                attachment: video,
                fit: fit,
                topCornerRadius: isMediaOnly || message.image != nil ? nil : TaoUIMetrics.bubbleRadius,
                progress: progress
            ) {
                quickLook(.video(video))
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if isMediaOnly {
                mediaFooter
                    .modifier(bubbleAccessibility(summaries))
                    .allowsHitTesting(false)
            }
        }
    }

    /// The time (and ticks) over a photo: white on the §2.1 `mediaOverlay` capsule, which is what
    /// makes it readable over a bright sky as well as a dark one.
    private var mediaFooter: some View {
        footerRow(overMedia: true)
            .padding(.horizontal, TaoUIMetrics.space[2])
            .padding(.vertical, 1)
            .background(Capsule().fill(TaoUIColor.mediaOverlay))
            // Spec §4.8.4: inset 6 pt from the photo's corner.
            .padding(TaoUIMetrics.space[2])
    }

    @ViewBuilder
    private func voiceRow(_ audio: TaoAudioAttachment) -> some View {
        if let blob = audio.blob {
            TaoLazyRemoteAttachment(model: model, reference: blob, filename: audio.filename) { bytes in
                loadedVoiceRow(audio.resolved(with: bytes))
            }
        } else { loadedVoiceRow(audio) }
    }

    private func loadedVoiceRow(_ audio: TaoAudioAttachment) -> some View {
        MessageAudio(
            playback: model.playback,
            attachment: audio,
            messageID: message.id,
            contactID: message.contactID,
            isOutgoing: isOutgoing
        ) {
            model.toggleVoicePlayback(audio, messageID: message.id, contactID: message.contactID)
        }
    }

    private var showsMetadata: Bool {
        TaoUIMessageMetadata.isVisible(
            isLast: position.isLast,
            isPending: message.deliveryState == .pending,
            isStreaming: message.isStreaming,
            isRevealed: false
        ) || message.image != nil || message.audio != nil || message.file != nil || message.location != nil || isJumbo
    }

    @ViewBuilder
    private var messageText: some View {
        if isLongText {
            let isOpen = scope.longTexts.isOpen(message.id)
            TaoLongTextView(
                messageID: message.id, isOpen: isOpen, isOutgoing: isOutgoing,
                fontSize: messageFontSize, lineHeight: Self.singleLineHeight(for: messageFontSize)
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
            && !(parsedText.text.contains("![") && TaoMarkdownImageParser.parts(in: parsedText.text).contains {
                if case .image = $0.kind { return true }
                return false
            })
    }

    private var textColumns: Int {
        TaoLongText.columns(
            width: maxWidth - TaoUIMetrics.bubblePadding.leading - TaoUIMetrics.bubblePadding.trailing,
            fontSize: messageFontSize
        )
    }

    private func textBody(_ text: String) -> some View {
        MessageText(
            text: text,
            isOutgoing: isOutgoing,
            opensLargeText: isLongText,
            shareAnchor: shareAnchor,
            onInlineImageLoaded: { attachment in
                guard inlineImage != attachment else { return }
                inlineImage = attachment
            }
        )
        .simultaneousGesture(doubleClick)
        .help(TaoUIDate.fullTimestamp(message.timestamp))
    }

    @ViewBuilder
    private var textAndFooter: some View {
        if !parsedText.text.isEmpty {
            if showsMetadata {
                TaoBubbleFooterLayout(
                    singleLineHeight: Self.singleLineHeight(for: messageFontSize),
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

    /// A cheap pre-filter for the footer layout: anything with a line break or more than a short
    /// line of text is measured as a block, so the layout never probes a code block's ideal width.
    private var allowsInlineFooter: Bool {
        let text = parsedText.text
        return !text.contains("\n") && text.count <= 120
    }

    /// One to three emoji and nothing else: no bubble, 40 pt, footer in a small material capsule
    /// under it (§4.9).
    private var jumboBody: some View {
        VStack(alignment: isOutgoing ? .trailing : .leading, spacing: TaoUIMetrics.space[1]) {
            Text(parsedText.text)
                .font(.system(size: 40))
                .simultaneousGesture(doubleClick)
            footer
                .padding(.horizontal, TaoUIMetrics.space[2])
                .padding(.vertical, 1)
                .background(Capsule().fill(.thinMaterial))
        }
        .modifier(bubbleAccessibility(summaries))
    }

    /// An empty streaming message: the incoming bubble with the three dots (§4.8.9).
    private var typingBody: some View {
        TaoTypingIndicator()
            .font(.system(size: 17))
            .frame(minWidth: 48 - TaoUIMetrics.bubblePadding.leading - TaoUIMetrics.bubblePadding.trailing,
                   minHeight: 36 - TaoUIMetrics.bubblePadding.top - TaoUIMetrics.bubblePadding.bottom,
                   alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(typingWord))
    }

    private var isJumbo: Bool {
        guard message.image == nil, message.audio == nil, message.file == nil, message.contactCard == nil,
              message.location == nil, shownButtons.isEmpty, !message.isStreaming else { return false }
        return TaoEmoji.jumboCount(parsedText.text) != nil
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
        footerRow(overMedia: false)
        // Not `.accessibilityHidden(true)`: every use of the footer sits inside the subtree that
        // `bubbleAccessibility` collapses with `children: .ignore`, which already drops it from
        // the tree — and for an image-, voice- or file-only message the footer is that subtree's
        // *only* child, where a `hidden` child can carry the flag up into the element built above it
        // and take the §6.1 sentence and every custom action with it (S1 mirror of I3 round 2). The
        // time is spoken once, inside the sentence, either way.
    }

    /// The footer's one row, used both inline in a bubble and inside the `mediaOverlay` capsule over
    /// a photo (§4.8.4).
    private func footerRow(overMedia: Bool) -> some View {
        HStack(spacing: TaoUIMetrics.space[1]) {
            if message.isEdited {
                Text(String(localized: "edited", comment: "Footer of a message that was edited"))
            }
            Text(TaoUIDate.bubbleTime(message.timestamp))
                .monospacedDigit()
                .help(TaoUIDate.fullTimestamp(message.timestamp))
            if isStreamingWithText {
                TaoTypingIndicator()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(typingWord))
            } else if isOutgoing, message.deliveryState == .blockedByPeer {
                // client-ui.md §4.22.4: a message refused with `403 blocked` — no Retry.
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(TaoUIColor.destructive)
                    .help(TaoSecurityStrings.blockedByPeer(model.displayName(ofAccount: message.contactID)))
                    .accessibilityLabel(TaoSecurityStrings.blockedByPeer(model.displayName(ofAccount: message.contactID)))
            } else if isOutgoing, message.deliveryState == .frozenPeer {
                // client-ui.md §4.22.7: refused with `403 account_frozen` — the blocked footer, no Retry.
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(TaoUIColor.destructive)
                    .help(TaoSecurityStrings.frozenPeer)
                    .accessibilityLabel(TaoSecurityStrings.frozenPeer)
            } else if isOutgoing {
                TaoDeliveryGlyph(state: deliveryState)
            }
        }
        .font(.caption2)
        .foregroundStyle(footerColor(overMedia: overMedia))
    }

    /// `outgoingSecondary` is white at 74 %: it reads on the ink bubble and nowhere else. A jumbo
    /// message has no bubble — its footer sits in a thin-material capsule over the paper — so there
    /// the ink secondary is the only legible colour (spec §2.1, §4.9; S1 mirror of I3). Over a photo
    /// the ground is the dark `mediaOverlay` capsule, so the text is plain white in both appearances.
    private func footerColor(overMedia: Bool) -> Color {
        if overMedia {
            return .white
        }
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

    private var deliveryState: TaoDeliveryState {
        TaoDeliveryState(
            isOutgoing: isOutgoing,
            isPending: message.deliveryState == .pending,
            isRead: message.isRead
        )
    }

    // MARK: Reactions

    private var summaries: [TaoReactionSummary] {
        model.reactionSummary(for: message)
    }

    // MARK: Accessibility (§6.1)

    /// The fixed action names, looked up **once per process** rather than once per row per body pass.
    /// `bubbleAccessibility` is called from the body of a lazy row, so every one of these was a
    /// bundle lookup on every render of every visible bubble (I3 review round 1, risk register R11;
    /// mirrored here at S1). Only "Answer: <title>" is interpolated and stays inline.
    private enum ActionName {
        static let react = String(localized: "React", comment: "Hover bar button")
        static var reply: String { TaoReplies.reply }
        static let replyInThread = String(
            localized: "Reply in Thread",
            comment: "Hover bar button and context menu item"
        )
        static let openThread = String(
            localized: "Open Thread",
            comment: "Accessibility action of a message with replies"
        )
        static let copy = String(localized: "Copy", comment: "Message context menu item")
        static let translate = String(localized: "Translate", comment: "Translate message with AI")
        static let extractTasks = String(localized: "Extract Tasks", comment: "Extract tasks from message with AI")
        static let edit = String(localized: "Edit", comment: "Message context menu item")
        static let pin = String(localized: "Pin", comment: "Message context menu item")
        static let unpin = String(localized: "Unpin", comment: "Message context menu item")
        static let delete = String(localized: "Delete…", comment: "Message context menu item")
        static let showReactions = String(
            localized: "Show Reactions",
            comment: "Accessibility action listing who reacted to a message"
        )
    }

    /// The bubble reads as one sentence, with every door of the context menu as a custom action.
    /// The media leaves, the bot buttons, the chips and the thread link stay separately focusable,
    /// which is why this labels the text-and-footer element rather than the whole row (UX-71).
    ///
    /// The actions are built unconditionally: they are reached by Switch Control, Full Keyboard
    /// Access and Voice Control as well as VoiceOver, so gating them on `accessibilityVoiceOverEnabled`
    /// would take affordances away from the other assistive technologies (M-A11Y-01).
    private func bubbleAccessibility(_ summaries: [TaoReactionSummary]) -> TaoBubbleAccessibility {
        var actions: [TaoBubbleAccessibility.Action] = []
        if canReact {
            actions.append(.init(name: ActionName.react) {
                reactingMessageID = message.id
            })
        }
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
        if let location = message.location {
            actions.append(.init(name: TaoLocationActions.openInMapsTitle) {
                TaoLocationActions.openInMaps(location)
            })
            actions.append(.init(name: TaoLocationActions.copyCoordinatesTitle) {
                model.copy(location.coordinateText)
            })
        }
        if !parsedText.text.isEmpty {
            actions.append(.init(name: ActionName.copy) {
                model.copy(parsedText.text)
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
        if canPin {
            let pinned = model.pin(for: message) != nil
            actions.append(.init(name: pinned ? ActionName.unpin : ActionName.pin) {
                togglePin()
            })
        }
        if model.canDelete(message) {
            actions.append(.init(name: ActionName.delete) {
                model.beginDelete(message)
            })
        }
        // §6.1 keeps these two last: "one action per bot button ("Answer: Yes please"), Show
        // Reactions". The keyboard and the chips stay separately focusable; these are the doors from
        // the bubble sentence itself. Buttons only while they can still be pressed — a used (or my
        // own, preview-only) keyboard has nothing to activate.
        if !isOutgoing, !message.areButtonsDisabled, !isWeMessage {
            for button in shownButtons where !button.messageText.hasPrefix("tao-mini-app:") {
                actions.append(.init(name: String(
                    localized: "Answer: \(button.title)",
                    comment: "Accessibility action for one bot button of a message"
                )) {
                    model.sendButtonReply(button, contactID: message.contactID, sourceMessageID: message.id)
                })
            }
        }
        if !summaries.isEmpty {
            actions.append(.init(name: ActionName.showReactions) {
                showsReactorList = true
            })
        }
        return TaoBubbleAccessibility(label: accessibilitySentence(summaries), actions: actions)
    }

    /// "<Outgoing|Incoming> message, <preview>, <time>[, Sent][, edited][, reactions: …][, thread
    /// with 3 replies]" — the I-BUB-07 format, extended (§6.1).
    private func accessibilitySentence(_ summaries: [TaoReactionSummary]) -> String {
        var parts: [String] = [
            isOutgoing
                ? String(localized: "Outgoing message", comment: "Accessibility label of my own bubble")
                : String(localized: "Incoming message", comment: "Accessibility label of a received bubble"),
            message.previewText,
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

    /// A double-click does the chat's default reply (docs/client.md "Replies", Settings › Quick
    /// reply): Reply — the reply bar over this chat's composer, or over the thread view's when the
    /// bubble is shown in one — or Reply in Thread. Simultaneous, so a single click on a link inside
    /// the text still opens the link immediately.
    private var doubleClick: some Gesture {
        TapGesture(count: 2).onEnded {
            model.performDefaultReply(to: message, threadRoot: threadRoot)
        }
    }

    /// Every hover change — bubble, bar, scrolling, the popover opening or closing — is decided in
    /// one place by `TaoHoverBarLogic`, and the timers it asks for are run here. The grace period on
    /// the way out is what makes the bar clickable: the pointer may leave the bubble, cross the gap
    /// and land on React / Reply in Thread / More without the bar disappearing underneath it.
    private func hoverChanged() {
        hoverTask?.cancel()
        switch TaoHoverBarLogic.decide(
            isHovering: isHoveringBubble,
            isShown: showsHoverBar,
            isReacting: reactingMessageID == message.id,
            isScrolling: isScrolling
        ) {
        case .none:
            return
        case .show(let delay):
            hoverTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, isHoveringBubble, !isScrolling else { return }
                withAnimation(.easeIn(duration: 0.1)) { showsHoverBar = true }
            }
        case .hide(let delay) where delay <= 0:
            // Scrolling: gone at once, pointer or no pointer (§4.8.7).
            withAnimation(.easeOut(duration: 0.1)) { showsHoverBar = false }
        case .hide(let delay):
            hoverTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, !isHoveringBubble,
                      reactingMessageID != message.id else { return }
                withAnimation(.easeOut(duration: 0.1)) { showsHoverBar = false }
            }
        }
    }

    // MARK: Hover bar (§4.8.7)

    /// We has every item of a direct chat but Pin (design-spec §4.17.1).
    private var isWeMessage: Bool {
        TaoSharedChat.isShared(message.contactID)
    }

    /// Pin / Unpin: a target id, and never in We, which has no pins.
    private var canPin: Bool {
        message.targetMessageID != nil && !isWeMessage
    }

    /// Out of We its messages stay readable but take no reaction, edit or delete (§4.17.1).
    private var isReadOnly: Bool {
        isWeMessage && !model.canWrite(to: message.contactID)
    }

    /// The reaction palette, the hover bar's React and the chips' toggles.
    private var canReact: Bool {
        message.targetMessageID != nil && !isReadOnly
    }

    /// The corner the hover actions sit in: the footer's. A jumbo message's footer capsule hangs
    /// under the emoji on the bubble side, so an incoming one is on the leading edge (§4.9).
    private var hoverActionsAlignment: Alignment {
        isJumbo && !isOutgoing ? .bottomLeading : .bottomTrailing
    }

    /// What the hover actions are drawn on: the bubble's own fill, the dark capsule over a photo, or
    /// the thin-material capsule of a jumbo message — the same ground its footer has (§4.8.4).
    private var hoverActionsGround: TaoBubbleHoverActions.Ground {
        if isJumbo { return .material }
        if isMediaOnly { return .media }
        return .fill(isOutgoing ? TaoUIColor.outgoingBubble : TaoUIColor.incomingBubble)
    }

    /// The text or picture the hover bar's Copy takes: the same thing the menu's first Copy item
    /// copies (§4.14.2 items 3–4). Nil when the message has nothing to copy.
    private var hoverCopyAction: (() -> Void)? {
        if !parsedText.text.isEmpty {
            let text = parsedText.text
            return { model.copy(text) }
        }
        if album.count > 1 || video != nil {
            let items = album
            return { copyFiles(of: items) }
        }
        if let image = menuImage {
            return { copyImage(image) }
        }
        return nil
    }

    @ViewBuilder
    private var hoverActionsOverlay: some View {
        if !isReadOnly, !isTypingBubble, showsHoverBar || forcesHoverBar || reactingMessageID == message.id {
            TaoBubbleHoverActions(
                ground: hoverActionsGround,
                isOutgoing: isOutgoing,
                // At most two thirds of the bubble, so a short message stays readable under them.
                maxWidth: isJumbo ? nil : max(0, bubbleWidth * TaoBubbleHoverActions.maxShare
                    - hoverActionsInsets.leading - hoverActionsInsets.trailing),
                footerLeads: isJumbo && !isOutgoing,
                footer: showsMetadata ? AnyView(footerRow(overMedia: isMediaOnly)) : nil,
                iconColor: footerColor(overMedia: isMediaOnly),
                canReact: canReact,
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
                    model.toggleReaction(messageID: message.id, emoji: emoji)
                    reactingMessageID = nil
                },
                reply: canQuote ? { model.startReply(to: message, threadRoot: threadRoot) } : nil,
                replyInThread: canReplyInThread ? { model.openThread(for: message) } : nil,
                copy: hoverCopyAction,
                menu: { AnyView(menuItems) }
            )
            .padding(hoverActionsInsets)
            .transition(.opacity)
        }
    }

    /// Where the footer itself sits, so the copy of it the actions carry lands on top of it: the
    /// text inset in a bubble, 6 pt from a photo's corner, nothing under a jumbo message.
    private var hoverActionsInsets: EdgeInsets {
        if isJumbo { return EdgeInsets() }
        if isMediaOnly {
            let inset = TaoUIMetrics.space[2]
            return EdgeInsets(top: inset, leading: inset, bottom: inset, trailing: inset)
        }
        return TaoUIMetrics.bubblePadding
    }

    private var canReplyInThread: Bool {
        allowsThreadActions && threadRoot == nil && message.canStartThread
    }

    /// Reply (a quote) or Reply in Thread: what a double-click and the first
    /// reply item of the menu do here, by Settings › Quick reply. Inside a thread view it quotes.
    private var defaultReply: TaoReplies.DefaultReply {
        model.defaultReply(for: message, threadRoot: threadRoot)
    }

    private var canQuote: Bool {
        model.canReply(to: message)
    }

    /// The reply items this message offers, the default first (§4.8.6a, §4.14).
    private var replyKinds: [TaoReplies.DefaultReply] {
        let kinds: [TaoReplies.DefaultReply] = defaultReply == .quote ? [.quote, .thread] : [.thread, .quote]
        return kinds.filter { $0 == .quote ? canQuote : canReplyInThread }
    }

    // MARK: Context menu (§4.14.2)

    /// Open Thread in New Window is offered only once the thread has replies: an empty thread in a
    /// window of its own is nothing to look at (§4.14.2 item 2).
    private var offersThreadWindow: Bool {
        canReplyInThread && message.threadReplyCount > 0
    }

    @ViewBuilder
    private var menuItems: some View {
        // §4.14: "hidden items leave no gaps" — a divider appears only between two groups that both
        // have something in them. The parsing lookups are made once and reused.
        let link = onlyInlineImageLink
        let code = TaoFencedCode.code(in: parsedText.text)
        let transcript = message.audio?.description?.nilIfEmpty
        // §4.14 image-items rule: "the message's one and only image", which is either its attachment
        // or — when it has no attachment — the single inline markdown image that has loaded.
        let image = menuImage
        let linkItems = menuLinkItems(inlineImageLink: link)
        let offersAI = !parsedText.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && onAIRequest != nil

        // The six groups of §4.14.2, in order.
        let hasReactions = canReact
        let hasReplies = !replyKinds.isEmpty || offersThreadWindow || model.canForward(message)
        let hasCopyGroup = !parsedText.text.isEmpty
            || message.location != nil
            || image != nil
            || !album.isEmpty
            || !linkItems.isEmpty
            || transcript != nil
            || code != nil
            || canEdit
            || canPin
        let hasAttachments = image != nil || message.file != nil || message.audio != nil
        let reportTarget = model.reportTarget(for: message)
        let hasDestructive = reportTarget != nil || model.canDelete(message)

        // 0 — the quick set, one level up from the old React submenu (M-REACT-02 Changed). The Mac
        // draws a palette row only from images, so each emoji is drawn into one (§4.13).
        if hasReactions {
            switch TaoReactionMenuStyle.current {
            case .palette:
                ControlGroup {
                    ForEach(TaoReactionEmoji.choices, id: \.self) { emoji in
                        Toggle(isOn: reactionBinding(emoji)) {
                            Image(nsImage: TaoEmojiMenuImage.image(for: emoji))
                                .accessibilityLabel(Text(emoji))
                        }
                    }
                }
                .controlGroupStyle(.palette)
            case .submenu:
                Menu {
                    ForEach(TaoReactionEmoji.choices, id: \.self) { emoji in
                        Toggle(isOn: reactionBinding(emoji)) {
                            Text(emoji)
                        }
                    }
                } label: {
                    Label("React", systemImage: "face.smiling")
                }
            }
        }

        // 1–2a — the two replies, the chat's default first (§4.8.6a), the thread window, Forward….
        if hasReplies {
            if hasReactions {
                Divider()
            }
            ForEach(replyKinds, id: \.self) { kind in
                switch kind {
                case .quote:
                    Button {
                        model.startReply(to: message, threadRoot: threadRoot)
                    } label: {
                        Label(ActionName.reply, systemImage: "arrowshape.turn.up.left")
                    }
                case .thread:
                    Button {
                        model.openThread(for: message)
                    } label: {
                        Label(ActionName.replyInThread, systemImage: "bubble.left.and.bubble.right")
                    }
                }
            }
            if offersThreadWindow {
                Button {
                    openThreadInWindow()
                } label: {
                    Label("Open Thread in New Window", systemImage: "rectangle.on.rectangle")
                }
            }
            // Forward… (G-21). It opens the chat picker on the main window; the copy carries the
            // first author's name, never the forwarder's.
            if model.canForward(message) {
                Button {
                    model.beginForward(message)
                } label: {
                    Label("Forward…", systemImage: "arrowshape.turn.up.forward")
                }
            }
        }

        // 3–9 — what the message holds, copied or changed, and Pin.
        if hasCopyGroup {
            if hasReactions || hasReplies {
                Divider()
            }
            copyGroupItems(image: image, linkItems: linkItems, transcript: transcript, code: code)
        }

        // 10–13 — the attachment group (§4.14.2, G-23). It replaces the image's own menu of the
        // pre-redesign client, which used to hide React / Edit / Pin / Thread from the image area
        // altogether (M-ATT-02 **Changed**, UX-21).
        if hasAttachments {
            if hasReactions || hasReplies || hasCopyGroup {
                Divider()
            }
            attachmentMenuItems(image: image)
        }

        // 14 — AI ›: Translate and Extract Tasks (§4.14.2 "AI actions").
        if offersAI, let onAIRequest {
            if hasReactions || hasReplies || hasCopyGroup || hasAttachments {
                Divider()
            }
            Menu {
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
            } label: {
                Label(String(localized: "AI", comment: "Message menu: the submenu with Translate and Extract Tasks"),
                      systemImage: "sparkles")
            }
        }

        // 15–16 — Report… (others' messages only, not one's own, not Saved, client-ui.md §4.22.4)
        // and Delete… (destructive, last, §4.14.8): one group.
        if hasDestructive {
            if hasReactions || hasReplies || hasCopyGroup || hasAttachments || offersAI {
                Divider()
            }
            if let reportTarget {
                Button {
                    model.reportTarget = reportTarget
                } label: {
                    Label(TaoSecurityStrings.reportMessage, systemImage: "exclamationmark.bubble")
                }
            }
            if model.canDelete(message) {
                Button(role: .destructive) {
                    model.beginDelete(message)
                } label: {
                    Label("Delete…", systemImage: "trash")
                }
            }
        }
    }

    /// One item of the Link group: Copy Link, Open in Browser, Watch in TaoS.
    private struct MenuLinkItem: Identifiable {
        enum Kind { case copy, browser, youtube }
        let kind: Kind
        let action: () -> Void
        var id: Kind { kind }

        var title: String {
            switch kind {
            case .copy: String(localized: "Copy Link")
            case .browser: String(localized: "Open in Browser")
            case .youtube: String(localized: "Watch in TaoS")
            }
        }

        var systemImage: String {
            switch kind {
            case .copy: "link"
            case .browser: "safari"
            case .youtube: "play.rectangle"
            }
        }
    }

    /// §4.14 link items: Copy Link for the message's only inline http(s) image, else for the text's
    /// first link; then that link's Open in Browser and, for YouTube, Watch in TaoS.
    private func menuLinkItems(inlineImageLink: URL?) -> [MenuLinkItem] {
        var items: [MenuLinkItem] = []
        if let inlineImageLink {
            items.append(MenuLinkItem(kind: .copy) { TaoImageSharePresenter.copyLink(inlineImageLink) })
        }
        guard let first = TaoLinkCandidate.first(in: message.text), let url = URL(string: first) else {
            return items
        }
        if inlineImageLink == nil {
            items.append(MenuLinkItem(kind: .copy) { TaoImageSharePresenter.copyLink(url) })
        }
        if TaoYouTubeWebView.isSafeExternalURL(url) {
            items.append(MenuLinkItem(kind: .browser) { NSWorkspace.shared.open(url) })
        }
        if TaoYouTubeLink.parse(first) != nil, scope.settings.youtubeInApp {
            items.append(MenuLinkItem(kind: .youtube) {
                TaoYouTubePresenter.shared.current = TaoYouTubeLink.parse(first).map {
                    TaoYouTubePresenter.Item(link: $0, url: first, title: scope.linkPreviews.preview(for: first)?.title,
                                             author: scope.linkPreviews.preview(for: first)?.author)
                }
            })
        }
        return items
    }

    /// Location · Copy · Copy Album/Video/Image · Link › · Copy Transcript · Copy Code · Edit · Pin.
    @ViewBuilder
    private func copyGroupItems(
        image: TaoImageAttachment?,
        linkItems: [MenuLinkItem],
        transcript: String?,
        code: String?
    ) -> some View {
        // A location's two doors (docs/protocol.md "Locations"): its text is only the fallback
        // line, so Copy is the point itself.
        if let location = message.location {
            Button {
                TaoLocationActions.openInMaps(location)
            } label: {
                Label(TaoLocationActions.openInMapsTitle, systemImage: "map")
            }
            Button {
                model.copy(location.coordinateText)
            } label: {
                Label(TaoLocationActions.copyCoordinatesTitle, systemImage: "doc.on.doc")
            }
        }

        // 3 — Copy. **Changed** (M-REACT-04, UX-23): the parsed text, without the `:::` markup, and
        // the item is called "Copy" on both platforms now.
        if !parsedText.text.isEmpty {
            Button {
                model.copy(parsedText.text)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
        }

        // 4 — Copy Album, Copy Video or Copy Image (the attachment, or the message's single loaded
        // inline image): docs/client.md "Copy and paste of photos and videos".
        if album.count > 1 {
            Button {
                copyFiles(of: album)
            } label: {
                Label(String(localized: "Copy Album", comment: "Message menu: copies every photo and video"),
                      systemImage: "doc.on.clipboard")
            }
        } else if case .video? = album.first {
            Button {
                copyFiles(of: album)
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

        // 5 — the link: one item stays an item, two or three become the Link submenu.
        if linkItems.count == 1, let item = linkItems.first {
            Button(action: item.action) {
                Label(item.title, systemImage: item.systemImage)
            }
        } else if linkItems.count > 1 {
            Menu {
                ForEach(linkItems) { item in
                    Button(action: item.action) {
                        Label(item.title, systemImage: item.systemImage)
                    }
                }
            } label: {
                Label(String(localized: "Link", comment: "Message menu: the submenu with Copy Link, Open in Browser and Watch in TaoS"),
                      systemImage: "link")
            }
        }

        // 6 — Copy Transcript.
        if let transcript {
            Button {
                model.copy(transcript)
            } label: {
                Label("Copy Transcript", systemImage: "doc.on.doc")
            }
        }

        // 7 — Copy Code.
        if let code {
            Button {
                model.copy(code)
            } label: {
                Label("Copy Code", systemImage: "doc.on.doc")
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

        // 9 — Pin / Unpin, in this group rather than one of its own. Hidden without a target id
        // (**Changed**, UX-24), and in We.
        if canPin {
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
    }

    /// Fetches the picture and puts it on the clipboard (the menu's Copy Image, the hover bar's Copy).
    private func copyImage(_ image: TaoImageAttachment) {
        Task { @MainActor in
            do { TaoImageSharePresenter.copyImage(try await model.imageForInteraction(image)) }
            catch where taoMiniAppIsCancellation(error) {}
            catch { model.report(String(localized: "Couldn't open the file."), kind: .error, contactID: message.contactID) }
        }
    }

    /// Fetches what is still on the broker and puts the files on the clipboard, in album order.
    private func copyFiles(of items: [TaoAlbumItem]) {
        Task { @MainActor in
            do {
                var urls: [URL] = []
                for item in items {
                    switch item {
                    case .image(let image): urls.append(try await model.temporaryFileURL(for: image))
                    case .video(let video): urls.append(try await model.temporaryFileURL(for: video))
                    }
                }
                TaoImageSharePresenter.copyFiles(urls)
            } catch where taoMiniAppIsCancellation(error) {
            } catch {
                model.report(String(localized: "Couldn't open the file."), kind: .error, contactID: message.contactID)
            }
        }
    }

    /// Quick Look · Open · Save… · Share… — for the photo, the file or the video of
    /// this message, and for a voice note the two items that make sense for it (§4.9 "menu: Copy
    /// Transcript, Share…").
    @ViewBuilder
    private func attachmentMenuItems(image: TaoImageAttachment?) -> some View {
        let file = message.file
        let audio = message.audio
        if image != nil || file != nil || audio != nil {
            // 10 — Quick Look: image / file / video (spec §4.14.2). Hidden when no surface above
            // this row hosts the panel, so the item is never dead (§9).
            if quickLook.isAvailable, image != nil || file != nil {
                Button {
                    if message.image != nil || message.file != nil {
                        // An attachment gets the whole window of §4.20, so the panel's arrow keys
                        // walk the chat's other media.
                        quickLook(.message(id: message.id, contactID: message.contactID))
                    } else if let image {
                        // An inline markdown image belongs to no attachment list: a single item.
                        quickLook(.image(image))
                    }
                } label: {
                    Label("Quick Look", systemImage: "eye")
                }
            }

            // 11 — Open: the default app, as Finder's Open.
            if image != nil || file != nil {
                Button {
                    Task {
                        if let file {
                            await model.openAttachment(file)
                        } else if let image {
                            await model.openAttachment(image)
                        }
                    }
                } label: {
                    Label(String(localized: "Open", comment: "Message menu: opens the attachment in its default app"),
                          systemImage: "arrow.up.right.square")
                }
            }

            // 12 — Save…
            Button {
                if let file {
                    model.saveAttachment(file)
                } else if let image {
                    model.saveImage(image)
                } else if let audio {
                    model.saveAudio(audio)
                }
            } label: {
                Label("Save…", systemImage: "square.and.arrow.down")
            }

            // 13 — Share…, anchored at this bubble.
            Button {
                shareAttachment(image: image, file: file, audio: audio)
            } label: {
                Label("Share…", systemImage: "square.and.arrow.up")
            }
        }
    }

    /// Images share as `[source NSURL?, NSImage]` (kept, M-ATT-04); a file, a video or a voice note
    /// shares as its temp-file URL, which is written only now that the user asked (§7.2 G-23).
    private func shareAttachment(image: TaoImageAttachment?, file: TaoFileAttachment?, audio: TaoAudioAttachment?) {
        if let image {
            Task { @MainActor in
                do {
                    TaoImageSharePresenter.present(attachment: try await model.imageForInteraction(image),
                        sourceURL: onlyInlineImageLink, anchor: shareAnchor)
                } catch where taoMiniAppIsCancellation(error) {}
                catch { model.report(String(localized: "Couldn't open the file."), kind: .error, contactID: message.contactID) }
            }
            return
        }
        Task {
            do {
                let url: URL
                if let file {
                    url = try await model.temporaryFileURL(for: file)
                } else if let audio {
                    url = try await model.temporaryFileURL(for: audio)
                } else {
                    return
                }
                TaoImageSharePresenter.present(items: [url], anchor: shareAnchor)
            } catch {
                model.report(
                    String(
                        localized: "Couldn't open the file.",
                        comment: "Error when an attachment cannot be opened"
                    ),
                    kind: .error
                )
            }
        }
    }

    /// The message's one and only image: its attachment, or — when it has none — the single inline
    /// markdown image that has finished loading (§4.14).
    private var menuImage: TaoImageAttachment? {
        message.image ?? inlineImage
    }

    private var canEdit: Bool {
        isOutgoing
            && message.targetMessageID != nil
            && !message.isStreaming
            && !parsedText.text.isEmpty
            && !isReadOnly
    }

    /// §4.14 image-items rule: the link item appears only when the message's one and only image is
    /// an inline http(s) markdown image.
    private var onlyInlineImageLink: URL? {
        guard message.image == nil else { return nil }
        let references = TaoMarkdownImageParser.parts(in: parsedText.text).compactMap { part -> TaoMarkdownImageReference? in
            guard case .image(let reference) = part.kind else { return nil }
            return reference
        }
        guard references.count == 1 else { return nil }
        return references[0].shareURL
    }

    private func reactionBinding(_ emoji: String) -> Binding<Bool> {
        Binding(
            get: { summaries.first { $0.emoji == emoji }?.includesMe ?? false },
            set: { _ in model.toggleReaction(messageID: message.id, emoji: emoji) }
        )
    }

    private func togglePin() {
        // The bar spins until `pins(for:)` changes or five seconds pass (spec §4.7.4); pins stay
        // non-optimistic (M-PIN-02 PRESERVE).
        pinActivity.begin(signature: model.pins(for: message.contactID).map(\.pinID))
        model.togglePin(messageID: message.id)
    }

    private func openThreadInWindow() {
        model.openDetachedThread(for: message)
        model.closeThread()
        DispatchQueue.main.async {
            openWindow(id: TaoWindowIdentifiers.thread)
        }
    }
}

/// The bubble surface, or nothing at all for a jumbo-emoji message (§4.9).
private struct TaoBubbleSurface: ViewModifier {
    let isEnabled: Bool
    let isOutgoing: Bool
    let tail: TaoUIBubbleTail
    /// A photo with no caption: the picture is the fill, clipped by the bubble shape including the
    /// tail, with no padding around it (spec §4.9, §2.5).
    let isMediaOnly: Bool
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
struct TaoBubbleAccessibility: ViewModifier {
    struct Action: Identifiable {
        /// The name, not a fresh `UUID()`: the list is rebuilt on every body pass of every visible
        /// row, and the names are already unique within one bubble (I3 review round 1, R11;
        /// mirrored here at S1).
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
/// pollute text selection and Copy; it measures instead.
struct TaoBubbleFooterLayout: Layout {
    /// One line of the bubble's text font.
    let singleLineHeight: CGFloat
    /// False when the caller already knows the text is a block (a line break, a long line): the
    /// ideal-size probe of a markdown block is the expensive measurement, so it is skipped.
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
struct TaoReactionChips: View {
    let summaries: [TaoReactionSummary]
    let isOutgoing: Bool
    let maxWidth: CGFloat
    let toggle: (String) -> Void

    var body: some View {
        HStack(spacing: 0) {
            if isOutgoing { Spacer(minLength: 0) }
            FlowLayout(spacing: TaoUIMetrics.space[1]) {
                ForEach(summaries) { summary in
                    chip(summary)
                }
            }
            if !isOutgoing { Spacer(minLength: 0) }
        }
        .frame(maxWidth: maxWidth)
    }

    private func chip(_ summary: TaoReactionSummary) -> some View {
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
            .padding(.horizontal, TaoUIMetrics.space[2])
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
        .help(helpText(summary))
        .accessibilityLabel(Text("\(summary.emoji), \(summary.joinedNames)"))
        .accessibilityHint(Text(hint(summary)))
        .contextMenu {
            whoReacted(summary)
        }
    }

    /// "You and Mom reacted with ❤️" (§4.13).
    private func helpText(_ summary: TaoReactionSummary) -> String {
        String(
            localized: "\(summary.joinedNames) reacted with \(summary.emoji)",
            comment: "Tooltip of a reaction chip naming who reacted"
        )
    }

    private func hint(_ summary: TaoReactionSummary) -> String {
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
    private func whoReacted(_ summary: TaoReactionSummary) -> some View {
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

// MARK: - Bot keyboard (§4.8.8)

/// The buttons under an incoming bot message — and the read-only preview of the same buttons under
/// my own reply (**Changed**: the Mac used to let me press my own buttons, R-33).
struct TaoBotKeyboard: View {
    @Bindable var model: TaoClientModel
    let message: TaoChatMessage
    let buttons: [TaoMessageButton]
    let maxWidth: CGFloat
    /// The bubble's own width, so a keyboard is never narrower than its bubble (§4.8.8).
    var bubbleWidth: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var pendingButtonID: String?
    @State private var pendingDeadline: Task<Void, Never>?
    @State private var miniAppLaunch: TaoMiniAppLaunch?
    @State private var miniAppError: String?
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    /// A keyboard is at least this wide on the Mac, and never wider than the bubble limit.
    private static let minimumWidth: CGFloat = 260

    var body: some View {
        Group {
            if message.isOutgoing {
                preview
            } else {
                keyboard
            }
        }
        .frame(width: min(maxWidth, max(Self.minimumWidth, bubbleWidth)), alignment: .leading)
        .onChange(of: message.areButtonsDisabled) {
            settlePending()
        }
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

    private var keyboard: some View {
        TaoInlineKeyboardLayout(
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
                            if button.messageText.hasPrefix("tao-mini-app:") {
                                TaoMiniAppIconView(model: model, instanceID: String(button.messageText.dropFirst("tao-mini-app:".count)).trimmingCharacters(in: .whitespacesAndNewlines), title: button.title, size: 20)
                            }
                            Text(button.title)
                        }
                    }
                }
                .buttonStyle(TaoBotButtonStyle())
                .contextMenu {
                    if button.messageText.hasPrefix("tao-mini-app:") {
                        TaoMiniAppPinButton(model: model, instanceID: String(button.messageText.dropFirst("tao-mini-app:".count)).trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
                // Used → the native "dimmed" trait; pending → every other button waits.
                .disabled(isUsed || (pendingButtonID != nil && pendingButtonID != button.id))
                .accessibilityLabel(Text(button.title))
                .modifier(TaoUsedButtonHint(isUsed: isUsed, hint: alreadyAnswered))
            }
        }
        // Used: 45 % and not hit-testable, one-shot for **all** buttons of the message (M-BOT-02
        // PRESERVE).
        .opacity(isUsed ? 0.45 : 1)
        .allowsHitTesting(!isUsed)
    }

    private var isUsed: Bool {
        message.areButtonsDisabled
    }

    /// My own outgoing message shows what the recipient sees, at 60 %, with nothing to press.
    private var preview: some View {
        TaoInlineKeyboardLayout(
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
                    .frame(maxWidth: .infinity)
                    .frame(height: TaoUIMetrics.keyboardButtonHeight)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(TaoUIColor.incomingBubble)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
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

    private func tap(_ button: TaoMessageButton) {
        guard pendingButtonID == nil, !message.areButtonsDisabled else { return }
        pendingButtonID = button.id
        if button.messageText.hasPrefix("tao-mini-app:") {
            let instanceID = String(button.messageText.dropFirst("tao-mini-app:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            #if os(macOS)
            // A window of its own, which the person sizes as they like (`TaoMiniAppWindow`); the same app
            // already open comes forward.
            openWindow(id: TaoWindowIdentifiers.miniApp, value: TaoMiniAppWindowRequest(
                instanceID: instanceID, title: button.title, senderAccountID: message.authorAccountID ?? message.contactID,
                slot: model.scope.slot))
            pendingButtonID = nil
            return
            #endif
            Task { @MainActor in
                do {
                    miniAppLaunch = try await model.launchMiniApp(instanceID: instanceID, title: button.title)
                } catch {
                    miniAppError = error.localizedDescription
                }
                pendingButtonID = nil
            }
        } else {
            model.sendButtonReply(button, contactID: message.contactID, sourceMessageID: message.id)
        }
        pendingDeadline?.cancel()
        pendingDeadline = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            pendingButtonID = nil
        }
    }

    private func settlePending() {
        pendingDeadline?.cancel()
        pendingDeadline = nil
        if pendingButtonID != nil {
            pendingButtonID = nil
        }
    }
}

/// "Already answered" on a used bot button (§4.8.8) — applied only when it is true, so an enabled
/// button carries no empty hint.
private struct TaoUsedButtonHint: ViewModifier {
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

// MARK: - Secret request

/// The "Enter secret" button under a secret-request bubble: one row of the bot keyboard's width
/// and look (§4.8.8). One-shot like that keyboard — once answered (tracked per device), it stays
/// disabled as "Sent". Tapping opens the model's `TaoSecretInputSheet`.
struct TaoSecretRequestButton: View {
    @Bindable var model: TaoClientModel
    let message: TaoChatMessage
    let maxWidth: CGFloat

    /// The same floor as `TaoBotKeyboard.minimumWidth`.
    private static let minimumWidth: CGFloat = 260

    private var isAnswered: Bool {
        guard let request = message.secretRequest else { return true }
        return message.isOutgoing || model.isSecretRequestAnswered(request.requestID)
    }

    var body: some View {
        Button {
            model.beginSecretAnswer(for: message)
        } label: {
            Text(isAnswered
                ? String(localized: "Sent", comment: "Secret request button once answered")
                : String(localized: "Enter Secret", comment: "Secret request button"))
        }
        .buttonStyle(TaoBotButtonStyle())
        .disabled(isAnswered)
        .opacity(isAnswered ? 0.45 : 1)
        .allowsHitTesting(!isAnswered)
        .frame(width: min(maxWidth, Self.minimumWidth), alignment: .leading)
        .modifier(TaoUsedButtonHint(
            isUsed: isAnswered,
            hint: String(localized: "Already answered", comment: "Accessibility hint of an answered secret request")
        ))
    }
}

/// The bot banner's buttons (design-spec §4.7.5, §4.8.8): equal-width rows in the banner card, never
/// disabled (M-BOT-03 PRESERVE) — the tapped one shows a `ProgressView` in its place and swallows
/// further taps until the banner is re-fetched or the host's 5 s deadline passes (UX-60).
struct BannerButtons: View {
    let buttons: [TaoMessageButton]
    /// The button that is waiting for its banner refresh, if any.
    let pendingButtonID: String?
    let onTap: (TaoMessageButton) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        TaoInlineKeyboardLayout(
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
                .buttonStyle(TaoBotButtonStyle())
                .accessibilityLabel(Text(button.title))
            }
        }
    }
}

/// Equal-width rows of bot-keyboard buttons (design-spec §4.8.8). Row membership is decided by the
/// unit-tested `TaoKeyboardRows`; this layout only measures (an ideal width per title) and places.
/// The subviews must be in the same order as `titles`.
struct TaoInlineKeyboardLayout: Layout {
    let titles: [String]
    var spacing: CGFloat = TaoUIMetrics.space[2]
    var rowHeight: CGFloat = TaoUIMetrics.keyboardButtonHeight
    var accessibilityLayout = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = resolvedWidth(proposal: proposal, subviews: subviews)
        let rows = rows(width: width, subviews: subviews)
        guard !rows.isEmpty else { return .zero }
        let height = CGFloat(rows.count) * rowHeight + CGFloat(rows.count - 1) * spacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = rows(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            let columns = CGFloat(row.count)
            let columnWidth = max(0, (bounds.width - spacing * (columns - 1)) / columns)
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
        return TaoKeyboardRows.rows(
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
struct TaoBotButtonStyle: ButtonStyle {
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(TaoUIColor.accentText)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, TaoUIMetrics.space[3])
            .frame(maxWidth: .infinity)
            .frame(height: TaoUIMetrics.keyboardButtonHeight)
            .background(shape.fill(TaoUIColor.incomingBubble))
            .overlay(shape.stroke(TaoUIColor.incomingStroke, lineWidth: 1))
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: - Thread link (§4.8.10)

/// "💬 3 Replies · 14:10 ›" — one idiom on both platforms, replacing the Mac's 3 pt leading bar
/// (M-BUB-04 **Changed**) and keeping the a11y wording of M-BUB-05.
struct TaoThreadLink: View {
    let count: Int
    /// The model's own summary ("3 replies"), used verbatim in the accessibility label.
    let summary: String
    let lastReplyDate: Date?
    /// Replies arrived while nobody was reading the thread (§4.7.6 banner): the link gets an
    /// accent dot so the thread is findable without scrolling for the banner's target.
    var hasUnread = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: TaoUIMetrics.space[1]) {
                Image(systemName: "bubble.left.and.bubble.right")
                    .overlay(alignment: .topTrailing) {
                        if hasUnread {
                            Circle()
                                .fill(TaoUIColor.accentFill)
                                .frame(width: 7, height: 7)
                                .offset(x: 4, y: -2)
                                .accessibilityHidden(true)
                        }
                    }
                Text("\(count) Replies", comment: "Number of replies in a thread")
                if let lastReplyDate {
                    Text(verbatim: "· \(TaoUIDate.bubbleTime(lastReplyDate))")
                        .monospacedDigit()
                }
                Image(systemName: "chevron.forward")
                    .font(.caption2.weight(.semibold))
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(TaoUIColor.accentText)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(accessibilityLabel))
    }

    private var accessibilityLabel: String {
        let base = String(
            localized: "Open thread, \(summary)",
            comment: "Accessibility label of the thread link under a message"
        )
        guard hasUnread else { return base }
        return String(
            localized: "\(base), new replies",
            comment: "Accessibility label of the thread link when unread replies arrived"
        )
    }
}

// MARK: - Hover bar (§4.8.7)

/// When the hover bar appears and disappears — the whole of it, so the dwell, the grace period and
/// the two hover regions can be tested without a pointer (the review of M3 could not verify the bar
/// by hand: a gated demo launch is a background app and receives no hover events).
///
/// The rules of §4.8.7, in order: a bubble whose quick-reaction popover is open keeps its bar; a
/// scrolling timeline loses it at once; a hovered bubble **or bar** shows it after the dwell; and
/// leaving both hides it only after a grace period, which is the time the pointer needs to travel
/// from the bubble to the bar.
enum TaoHoverBarLogic {
    /// The dwell before the bar appears (§4.8.7).
    static let dwell: TimeInterval = 0.15
    /// The grace before it disappears again. Long enough to cross the gap, short enough that a bar
    /// left behind by a moving pointer is gone before it can be mistaken for another bubble's.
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

/// The width limit of §4.8.1 on the Mac, for a row `container` points wide (the timeline less its
/// two insets). An outgoing bubble keeps `TaoUIMetrics.bubbleMaxWidth`. An incoming one — an answer,
/// often with a table or code — may take the whole row except a strip on the far side, so wide
/// content rarely has to scroll sideways; it is never narrower than an outgoing one.
enum TaoBubbleWidth {
    /// A legacy scroller (a mouse, or "Show scroll bars: Always") takes this much from the content,
    /// while the timeline is measured with it.
    static let legacyScrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
    /// The strip an incoming bubble leaves free on its trailing side, a legacy scroller included.
    /// It was the room the hover bar opened into before the hover actions moved onto the bubble
    /// (§4.8.7); the width is kept so the reading measure of a long answer did not change.
    static let incomingGutter: CGFloat = 90 + legacyScrollerWidth

    static func maxWidth(container: CGFloat, isOutgoing: Bool) -> CGFloat {
        let outgoing = TaoUIMetrics.bubbleMaxWidth(container: container, accessibilitySize: false)
        return isOutgoing ? outgoing : max(outgoing, container - incomingGutter)
    }
}

/// The hover actions of §4.8.7, drawn on the bubble itself in its footer's corner, with no capsule
/// of their own: React · Reply · Reply in Thread · Copy · More, in the footer's colour, left of the
/// time. The ground under them is the bubble's fill fading in from the left (or the footer's own
/// capsule over a photo or under a jumbo emoji), and a copy of the footer sits on top of the real
/// one, so the time stays where it was while the text under the icons gives way.
///
/// A narrow bubble drops the actions it has no room for, Reply in Thread first and More never: the
/// widest arrangement that fits is the one shown (`TaoBubbleHoverActions.layouts`).
struct TaoBubbleHoverActions: View {
    enum Ground {
        /// The bubble's own fill colour.
        case fill(Color)
        /// The dark `mediaOverlay` capsule over a photo or a video poster.
        case media
        /// The thin-material capsule under a jumbo emoji.
        case material
    }

    nonisolated enum Action: Hashable {
        case react, reply, thread, copy, more
    }

    let ground: Ground
    let isOutgoing: Bool
    /// The room the actions may take; nil under a jumbo emoji, which has no bubble to fit, so every
    /// action shows.
    let maxWidth: CGFloat?
    /// The footer comes first (left) under an incoming jumbo emoji, whose capsule hangs from the
    /// leading edge.
    let footerLeads: Bool
    let footer: AnyView?
    let iconColor: Color
    let canReact: Bool
    @Binding var isReacting: Bool
    let hasReacted: (String) -> Bool
    let react: (String) -> Void
    let reply: (() -> Void)?
    let replyInThread: (() -> Void)?
    let copy: (() -> Void)?
    let menu: () -> AnyView

    /// One icon cell. Smaller than the 28 pt hit target of the toolbar: the actions have to fit on a
    /// short bubble, and the context menu holds every one of them as well (principle 6).
    static let cell = CGSize(width: 24, height: 20)
    /// How far the bubble's fill fades in from the left of the actions.
    static let fade: CGFloat = 18
    /// The share of the bubble's width the actions may cover.
    static let maxShare: CGFloat = 2.0 / 3.0

    /// The actions this message offers, in order.
    private var available: [Action] {
        var actions: [Action] = []
        if canReact { actions.append(.react) }
        if reply != nil { actions.append(.reply) }
        if replyInThread != nil { actions.append(.thread) }
        if copy != nil { actions.append(.copy) }
        actions.append(.more)
        return actions
    }

    var body: some View {
        let layouts = Self.layouts(available: available, hasFooter: footer != nil)
        if let maxWidth {
            ViewThatFits(in: .horizontal) {
                ForEach(Array(layouts.enumerated()), id: \.offset) { _, layout in
                    row(layout)
                }
            }
            .frame(maxWidth: maxWidth, alignment: footerLeads ? .leading : .trailing)
        } else if let first = layouts.first {
            row(first)
        }
    }

    /// Every arrangement, widest first: all actions with the footer, then Reply in Thread, Copy and
    /// Reply dropped one by one; then the same without the footer copy (the icons then cover the
    /// time); React and More, and More alone, last.
    static func layouts(available: [Action], hasFooter: Bool) -> [(actions: [Action], footer: Bool)] {
        var lists: [[Action]] = [available]
        var current = available
        for drop in [Action.thread, .copy, .reply] where current.contains(drop) {
            current.removeAll { $0 == drop }
            lists.append(current)
        }
        var layouts: [(actions: [Action], footer: Bool)] = []
        if hasFooter {
            layouts += lists.map { ($0, true) }
        }
        layouts += lists.map { ($0, false) }
        if current.contains(.react) {
            layouts.append(([.more], false))
        }
        return layouts
    }

    @ViewBuilder
    private func row(_ layout: (actions: [Action], footer: Bool)) -> some View {
        let content = HStack(spacing: TaoUIMetrics.space[1]) {
            if layout.footer, footerLeads, let footer {
                footer
            }
            HStack(spacing: 0) {
                ForEach(layout.actions, id: \.self) { action in
                    button(action)
                }
            }
            if layout.footer, !footerLeads, let footer {
                footer
            }
        }
        .fixedSize()

        switch ground {
        case .fill(let color):
            content
                .padding(.leading, Self.fade)
                .background {
                    HStack(spacing: 0) {
                        LinearGradient(colors: [color.opacity(0), color], startPoint: .leading, endPoint: .trailing)
                            .frame(width: Self.fade)
                        color
                    }
                    // Over the bubble's padding too, so no letter shows between icons and edge.
                    .padding(.vertical, -2)
                }
        case .media:
            content
                .padding(.horizontal, TaoUIMetrics.space[2])
                .padding(.vertical, 1)
                .background(Capsule().fill(TaoUIColor.mediaOverlay))
        case .material:
            content
                .padding(.horizontal, TaoUIMetrics.space[2])
                .padding(.vertical, 1)
                .background(Capsule().fill(.thinMaterial))
        }
    }

    @ViewBuilder
    private func button(_ action: Action) -> some View {
        switch action {
        case .react:
            TaoBubbleHoverIcon(systemName: "face.smiling", color: iconColor, isOutgoing: isOutgoing, isActive: isReacting) {
                isReacting = true
            }
            .help(String(localized: "React", comment: "Hover bar button"))
            .accessibilityLabel(Text(String(localized: "React", comment: "Hover bar button")))
            .popover(isPresented: $isReacting) {
                TaoQuickReactions(hasReacted: hasReacted, react: react)
            }
        case .reply:
            TaoBubbleHoverIcon(systemName: "arrowshape.turn.up.left", color: iconColor, isOutgoing: isOutgoing) {
                reply?()
            }
            .help(String(localized: "Reply", comment: "Hover bar button and context menu item"))
            .accessibilityLabel(Text(String(localized: "Reply", comment: "Hover bar button and context menu item")))
        case .thread:
            TaoBubbleHoverIcon(systemName: "bubble.left.and.bubble.right", color: iconColor, isOutgoing: isOutgoing) {
                replyInThread?()
            }
            .help(String(localized: "Reply in Thread", comment: "Hover bar button and context menu item"))
            .accessibilityLabel(Text(String(localized: "Reply in Thread", comment: "Hover bar button and context menu item")))
        case .copy:
            TaoBubbleHoverIcon(systemName: "doc.on.doc", color: iconColor, isOutgoing: isOutgoing) {
                copy?()
            }
            .help(String(localized: "Copy", comment: "Hover bar button"))
            .accessibilityLabel(Text(String(localized: "Copy", comment: "Hover bar button")))
        case .more:
            Menu {
                menu()
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(iconColor)
                    .frame(width: Self.cell.width, height: Self.cell.height)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(width: Self.cell.width, height: Self.cell.height)
            .modifier(TaoBubbleHoverHighlight(isOutgoing: isOutgoing))
            .help(String(localized: "More", comment: "Hover bar button"))
            .accessibilityLabel(Text(String(localized: "More", comment: "Hover bar button")))
        }
    }
}

/// One hover action: a plain glyph in the footer colour that darkens (or, on my ink bubble,
/// whitens) on a soft rounded wash while the pointer is on it.
private struct TaoBubbleHoverIcon: View {
    let systemName: String
    let color: Color
    let isOutgoing: Bool
    var isActive = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: TaoBubbleHoverActions.cell.width, height: TaoBubbleHoverActions.cell.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(TaoBubbleHoverHighlight(isOutgoing: isOutgoing, isActive: isActive))
    }
}

/// The pointer-over wash of a hover action.
private struct TaoBubbleHoverHighlight: ViewModifier {
    let isOutgoing: Bool
    var isActive = false
    @State private var isHovering = false

    func body(content: Content) -> some View {
        content
            .background {
                if isHovering || isActive {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isOutgoing ? Color.white.opacity(0.18) : Color.primary.opacity(0.08))
                }
            }
            .brightness(isHovering || isActive ? (isOutgoing ? 0.25 : -0.25) : 0)
            .onHover { isHovering = $0 }
    }
}

/// The quick-reaction popover of the hover bar (§4.13): the same eight emoji as the menu palette,
/// in 40 pt glyph cells (the spec's size; well past the Mac's 28 pt minimum target).
struct TaoQuickReactions: View {
    let hasReacted: (String) -> Bool
    let react: (String) -> Void

    /// §4.13: "a capsule of the 8 emoji, 40 pt glyph cells".
    private static let cell: CGFloat = 40

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[1]) {
            ForEach(TaoReactionEmoji.choices, id: \.self) { emoji in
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
                .accessibilityLabel(Text(emoji))
            }
        }
        .padding(.horizontal, TaoUIMetrics.space[3])
        .padding(.vertical, TaoUIMetrics.space[2])
    }
}

/// Who reacted, as a popover (§4.13, §6.1). The chip's right-click menu is the pointer door to the
/// same rows; this one is what the bubble's "Show Reactions" accessibility action opens, so the
/// reactor names are reachable without a right-click.
struct TaoReactorList: View {
    let summaries: [TaoReactionSummary]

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
        .padding(TaoUIMetrics.space[4])
        .frame(minWidth: 160, alignment: .leading)
    }
}

// MARK: - Shared leaves

/// Which shape the eight quick reactions take in a context menu (§4.13). One compile-time constant
/// per platform, decided by the `mac-07-context-menu` acceptance shot — not by taste.
enum TaoReactionMenuStyle {
    case palette
    case submenu

    static let current: TaoReactionMenuStyle = .palette
}

enum TaoReactionEmoji {
    static let choices = ["👍", "❤️", "😂", "🎉", "🔥", "😮", "😢", "🙏"]
}

/// An emoji drawn into a picture for the context menu's palette row (§4.13). macOS builds a
/// palette's cells from images only: a `Text` label is dropped, and the row of eight came out as a
/// single empty cell. Drawn once per emoji, in colour (never a template, which the menu would tint).
enum TaoEmojiMenuImage {
    static let pointSize: CGFloat = 16
    private static var cache: [String: NSImage] = [:]

    static func image(for emoji: String) -> NSImage {
        if let cached = cache[emoji] { return cached }
        let text = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: pointSize)])
        let bounds = text.size()
        let size = NSSize(width: ceil(bounds.width), height: ceil(bounds.height))
        let image = NSImage(size: size, flipped: false) { rect in
            text.draw(at: NSPoint(x: (rect.width - bounds.width) / 2, y: (rect.height - bounds.height) / 2))
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = emoji
        cache[emoji] = image
        return image
    }
}

/// Wrapping rows of leading-aligned subviews (the kept layout of the reaction chips). It reports the
/// width it actually uses, so a caller can push a short row to the trailing edge.
struct FlowLayout: Layout {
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
        let maxWidth = proposal.width ?? 320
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

/// A shared account inside a bubble (§4.9, docs/protocol.md "Contact Cards"): its 40 pt avatar —
/// initials until the public avatar has loaded —, the name and its kind, and one full-width button:
/// **Message** for an account in the roster, **Add** for any other, none for one's own.
struct TaoContactCardView: View {
    @Bindable var model: TaoClientModel
    let card: TaoContactCard
    let isOutgoing: Bool

    @State private var avatar: Data?

    private static let avatarSize: CGFloat = 40

    var body: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
            HStack(spacing: TaoUIMetrics.space[3]) {
                TaoUIAvatar(
                    image: avatar
                        .flatMap { TaoImageThumbnail.filling($0, points: Self.avatarSize) }
                        .map(Image.init(nsImage:)),
                    name: card.name,
                    seed: card.accountID,
                    size: Self.avatarSize,
                    shape: isBot ? .squircle : .circle,
                    accessibilityHidden: true
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text(card.name)
                        .font(.headline)
                        .lineLimit(1)
                    Text(kindText)
                        .font(.caption)
                        .foregroundStyle(captionColor)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(String(
                localized: "Contact \(card.name)",
                comment: "Accessibility label of a contact card in a message"
            )))
            .accessibilityValue(Text(kindText))

            action
        }
        .frame(minWidth: 200, alignment: .leading)
        .task(id: card.accountID) {
            avatar = await model.contactCardAvatar(card)
        }
    }

    @ViewBuilder
    private var action: some View {
        if model.contactCardIsOwn(card) {
            Text(String(localized: "This is you", comment: "Contact card of the reader's own account"))
                .font(.caption)
                .foregroundStyle(captionColor)
        } else if model.contactCardIsTechnical(card) {
            // docs/client.md "Technical accounts": not a contact to suggest — no button.
            EmptyView()
        } else if model.contactCardContact(card) != nil {
            Button {
                model.openContactCardChat(card)
            } label: {
                Text(String(localized: "Message", comment: "Contact card button that opens the chat"))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        } else {
            Button {
                model.addContact(from: card)
            } label: {
                Text(String(localized: "Add", comment: "Contact card button that adds the contact"))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(model.addingContactCardIDs.contains(card.accountID))
        }
    }

    /// The card's kind, else what the roster knows of the account.
    private var isBot: Bool {
        card.kind.map { $0 == "bot" } ?? (model.contactCardContact(card)?.isBot ?? false)
    }

    /// "Bot" / "Person" / "Contact" (§4.9), as Contact Info words it.
    private var kindText: String {
        switch card.kind ?? model.contactCardContact(card).map({ $0.isBot ? "bot" : "person" }) {
        case "bot":
            String(localized: "Bot", comment: "Contact card kind")
        case "person":
            String(localized: "Person", comment: "Contact card kind")
        default:
            String(localized: "Contact", comment: "Contact card kind when it is not known")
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
struct TaoForwardedHeader: View {
    let name: String

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[1]) {
            Image(systemName: "arrowshape.turn.up.forward")
                .imageScale(.small)
            Text("Forwarded from \(name)")
                .lineLimit(1)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }
}

/// "from the browser" **under** a message that was written somewhere else (§4.8.12). Outside the
/// bubble for the reason the forwarded header is, and lighter than it: it is a footnote about the
/// message, not part of it. The sender's own label ("Chrome · macOS") is the tooltip.
struct TaoOriginCaption: View {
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
        .font(.caption)
        .foregroundStyle(.secondary)
        .help(detail ?? "")
        .accessibilityElement(children: .combine)
        .accessibilityHint(detail.map { Text($0) } ?? Text(""))
    }
}
