//
//  TaoComposer.swift
//  TaoS
//
//  The composer (design-spec §4.10) in its two modes — the chat's own and a thread's — plus the
//  `NSTextView` bridge underneath it. Rewritten in step M5; it was the pre-redesign `ComposerView`
//  with its global draft, its always-visible disabled Send and the mic **over** the text (UX-31/32).
//
//  Everything it holds now lives in the model, keyed by chat or by thread root (G-05): the text, the
//  edit in progress, the staged attachments and the recording state. This file only draws them.
//

import AppKit
import AVFoundation
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Metrics (§4.10 at the Mac numbers of §2.4)

nonisolated enum TaoComposerMetrics {
    /// The growing field, unchanged (M-COMP-02 PRESERVE).
    static let fieldMinHeight: CGFloat = 30
    static let fieldMaxHeight: CGFloat = 92
    /// The capsule around field + mic.
    static let capsuleRadius: CGFloat = 16
    /// The mic / Send glyph, the Mac hit target of §2.4.
    static let actionButton: CGFloat = TaoUIMetrics.minHitTarget
    /// The staged image thumbnail (Mac column of §4.10; iOS uses 64).
    static let stagedImage: CGFloat = 56
    static let stagedImageRadius: CGFloat = 12
    /// The recording bar's pulsing dot.
    static let recordingDot: CGFloat = 10
}

/// Which composer a text view belongs to. The key monitor reads it off the first responder to decide
/// where ⌘V should stage (§4.11 "Mac staging into **this** composer").
enum TaoComposerTarget: Hashable {
    case chat(String)
    case thread(UUID)
}

// MARK: - The composer

/// One composer. `mode` says whether it belongs to a chat or to a thread; everything else follows
/// from the model state for that key.
struct TaoComposer: View {
    @Environment(\.taoScope) private var scope
    enum Mode: Equatable {
        /// The chat's own composer: attachments, mic, "Message <name>".
        case chat(contact: TaoContact)
        /// A thread's: attachments, no mic (⌘R always records into the main chat), "Reply in thread".
        case thread(root: TaoChatMessage)
    }

    @Bindable var model: TaoClientModel
    let mode: Mode
    /// Esc with no edit running: the thread closes, the chat composer does nothing.
    var onEscape: (() -> Void)?
    /// The thread panel's own focus counter, summed with the model's (M-THR-05 PRESERVE).
    var focusRequest = 0

    @State private var composerHeight = TaoComposerMetrics.fieldMinHeight
    /// True while the mic is held down: it tells a release-inside from a release-outside, and picks
    /// the mic's wording of the recording hint.
    @State private var isMicPressed = false
    /// The pointer has been dragged **off** the mic while the mouse button is still down. §4.10
    /// cancels on "dragging outside the button **and releasing**", so the take keeps running and
    /// `micRelease` waits for the mouse-up (M5 fix round 1).
    @State private var isMicPointerOutside = false
    @State private var pendingMicCancel: DispatchWorkItem?
    @StateObject private var micRelease = TaoMicReleaseWatch()
    @Namespace private var glassNamespace

    var body: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
            // docs/group-chats.md §6.3: the `@` suggestions and the bot line in a group.
            if let groupID, !isEditing {
                TaoGroupComposerAccessory(host: model, groupID: groupID, text: text, threadRootID: threadRootID) { newText in
                    textBinding.wrappedValue = newText
                }
            }
            if isEditing {
                editAccessory
            } else {
                // §4.8.6a: the reply bar, above the tray (Edit replaces it).
                if let replyTo {
                    let bar = model.replyBar(for: replyTo, in: chatID)
                    TaoReplyComposerBar(
                        authorName: bar.name, line: bar.line, glyphSize: 14,
                        buttonSize: TaoComposerMetrics.actionButton, cornerRadius: 10, cancel: cancelReply
                    )
                }
                if hasStagedAttachment {
                    stagedTray
                }
            }
            // §4.10 ⑧: the draft's first link, with ✕ for a message without its preview.
            if let chatContactID, !isEditing, let url = TaoLinkPreviewRules.draftURL(text: text, chatID: chatContactID, scope: scope),
               !scope.linkPreviews.isDraftLinkRemoved(url, chat: chatContactID) {
                TaoComposerLinkPreviewStrip(url: url) {
                    scope.linkPreviews.removeDraftLink(url, chat: chatContactID)
                }
            }

            inputRow
        }
        .padding(.horizontal, TaoUIMetrics.space[6])
        .padding(.vertical, TaoUIMetrics.space[3])
        .animation(.easeInOut(duration: 0.16), value: showsRecordingBar)
        // A composer that goes away (chat switch, thread close) takes its mouse-up watch with it.
        .onDisappear {
            pendingMicCancel?.cancel()
            pendingMicCancel = nil
            micRelease.stop()
        }
    }

    // MARK: Rows

    /// One row, whatever state the composer is in. The **structure** is fixed on purpose: the mic is
    /// always the second child of the capsule, so pressing it — which turns the middle into the
    /// recording bar — never destroys the very button the finger is holding, and its release still
    /// arrives (§4.10 "Release → stop + send").
    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: TaoUIMetrics.space[3]) {
            leadingControl
            capsule
        }
    }

    /// `+`, and **nothing** in the toggled recording — whose 🗑 Cancel sits inside the capsule as the
    /// leading child of the readout, exactly as §4.10 ⑥ draws it (`( 🗑 ● 0:07 (↑) )`, M5 fix round
    /// 1). The **held** recording ⑤ keeps its `+`: changing the row's leading slot while a finger is
    /// on the mic would slide the mic out from under it, and nothing holds the mic in ⑥.
    @ViewBuilder
    private var leadingControl: some View {
        if !(showsRecordingBar && model.isToggledRecording) {
            attachMenu
        }
    }

    /// The 🗑 of §4.10 ⑥.
    private var cancelRecordingButton: some View {
        Button {
            model.cancelHoldRecording()
        } label: {
            Image(systemName: "trash")
                .font(.system(size: 14))
                .foregroundStyle(TaoUIColor.recording)
                .frame(
                    width: TaoComposerMetrics.actionButton,
                    height: TaoComposerMetrics.actionButton
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Cancel Recording")
        .accessibilityLabel(Text(String(
            localized: "Cancel Recording",
            comment: "Accessibility action while recording a voice message"
        )))
    }

    /// `+` — "Photo or Video…" / "File…", disabled while editing so an attachment cannot leak into
    /// the next message (UX-34, **Changed**).
    private var attachMenu: some View {
        Menu {
            Button {
                choosePhotoVideo()
            } label: {
                Label(
                    String(localized: "Photo or Video…", comment: "Composer attach menu item"),
                    systemImage: "photo.on.rectangle"
                )
            }

            Button {
                chooseFile()
            } label: {
                Label(String(localized: "File…", comment: "Composer attach menu item"), systemImage: "doc")
            }
        } label: {
            Label("Attach", systemImage: "plus")
        }
        .labelStyle(.iconOnly)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: TaoComposerMetrics.actionButton, height: TaoComposerMetrics.actionButton)
        .disabled(isEditing)
        .help(isEditing ? "Finish editing first" : "Attach")
        .accessibilityLabel(Text(String(localized: "Attach", comment: "Composer attach menu")))
    }

    /// Field and mic **beside** each other inside one capsule — the fix for "text runs under the
    /// mic" (UX-31) and the home of the mic ↔ Send morph (UX-32).
    private var capsule: some View {
        HStack(alignment: .bottom, spacing: TaoUIMetrics.space[1]) {
            middle
                .padding(.leading, TaoUIMetrics.space[4])
                .padding(.vertical, TaoUIMetrics.space[0])

            trailingAction
                .padding(.trailing, TaoUIMetrics.space[1])
                .padding(.bottom, TaoUIMetrics.space[0])
        }
        .background {
            let shape = RoundedRectangle(cornerRadius: TaoComposerMetrics.capsuleRadius, style: .continuous)
            shape.fill(TaoUIColor.incomingBubble)
            // §2.6 "Recording bar": the capsule is **tinted red** while a note is being recorded.
            // Without it the recording state was pixel-identical to the idle composer and the only
            // cues were the small red dot and the stop glyph (final audit). The tint sits above the
            // opaque fill and below the content, so it needs no Reduce-Transparency branch of its
            // own — it is already opaque.
            if showsRecordingBar {
                shape.fill(TaoUIColor.recording.opacity(0.12))
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: TaoComposerMetrics.capsuleRadius, style: .continuous)
                .stroke(showsRecordingBar ? TaoUIColor.recording.opacity(0.35) : TaoUIColor.incomingStroke, lineWidth: 1)
        }
    }

    /// The growing field, the recording readout (⑤/⑥) or the hint a discard leaves behind.
    @ViewBuilder
    private var middle: some View {
        if let hint = model.recordingHint, isChatMode, model.recordingHintContactID == chatContactID {
            Text(hint)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(
                    maxWidth: .infinity,
                    minHeight: TaoComposerMetrics.fieldMinHeight,
                    alignment: .leading
                )
        } else if showsRecordingBar {
            recordingReadout
        } else {
            field
        }
    }

    private var field: some View {
        ZStack(alignment: .topLeading) {
            GrowingMessageEditor(
                text: textBinding,
                height: $composerHeight,
                minHeight: TaoComposerMetrics.fieldMinHeight,
                maxHeight: TaoComposerMetrics.fieldMaxHeight,
                focusRequest: totalFocusRequest,
                target: target,
                accessibilityLabel: placeholder,
                onCancel: escapeHandler,
                onPasteMedia: { model.stageClipboardMedia(into: target) },
                onOpenFocusEditor: openFocusEditor,
                onEditLast: { model.editLastMessage(from: target) },
                onSubmit: submit
            )
            .frame(height: composerHeight)

            if text.isEmpty {
                Text(placeholder)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 6)
                    .allowsHitTesting(false)
            }
        }
    }

    /// Send when there is something to send, ✓ while editing, Send again in the toggled recording
    /// (nothing is holding the mic there), and the mic when the draft is empty (M-COMP-05
    /// **Changed**: the always-visible disabled Send is gone).
    @ViewBuilder
    private var trailingAction: some View {
        if showsRecordingBar, model.isToggledRecording {
            Button {
                Task { await model.toggleHoldRecording() }
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(TaoUIColor.accentFill)
                    .frame(
                        width: TaoComposerMetrics.actionButton,
                        height: TaoComposerMetrics.actionButton
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Send")
            .accessibilityLabel(Text(String(localized: "Send", comment: "Composer send button")))
            // §6.1 Voice Control, the same two aliases the iOS twin carries.
            .accessibilityInputLabels(["Send", "Send message"])
        } else if canSend, !showsRecordingBar {
            Button(action: submit) {
                Image(systemName: isEditing ? "checkmark.circle.fill" : "arrow.up.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(TaoUIColor.accentFill)
                    .frame(
                        width: TaoComposerMetrics.actionButton,
                        height: TaoComposerMetrics.actionButton
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Send")
            .accessibilityLabel(Text(isEditing
                ? String(localized: "Save Edit", comment: "Composer button while editing a message")
                : String(localized: "Send", comment: "Composer send button")))
            .accessibilityInputLabels(["Send", "Send message"])
            .taoGlassID("composer-action", in: glassNamespace)
        } else if isChatMode {
            micButton
                .taoGlassID("composer-action", in: glassNamespace)
        }
    }

    /// A real `Button` (fixes the a11y half of M-AUD-04: the pre-redesign mic was an `Image` with a
    /// `DragGesture`, so VoiceOver, Voice Control and Full Keyboard Access could not reach it).
    ///
    /// * press-and-hold → record, release inside → send, release outside → cancel (§4.10);
    /// * the **default action** — what VoiceOver's double-tap, Switch Control and "Tap Record Voice"
    ///   send — toggles instead, because none of them can hold;
    /// * "Cancel Recording" is a custom action while a recording runs.
    private var micButton: some View {
        Button(action: activateMic) {
            Image(systemName: isRecording ? "stop.circle.fill" : "mic.fill")
                .font(.system(size: isRecording ? 20 : 16, weight: .medium))
                .foregroundStyle(isRecording ? TaoUIColor.recording : Color.secondary)
                .frame(
                    width: TaoComposerMetrics.actionButton,
                    height: TaoComposerMetrics.actionButton
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(TaoPressReportingButtonStyle(onPressChange: micPressChanged))
        .help(isRecording ? "Release to send voice message" : "Hold to record voice message")
        .accessibilityLabel(Text(isRecording
            ? String(localized: "Stop Recording", comment: "Composer mic button while recording")
            : String(localized: "Record Voice", comment: "Composer mic button")))
        // §6.1 Voice Control, the same two aliases the iOS twin carries.
        .accessibilityInputLabels(["Record", "Voice message"])
        // No `.accessibilityHint` here: §6.1 gives "Hold to record and send a voice message" to iOS
        // and the Mac the two `.help` strings above (AppKit reads `help` out as the element's
        // accessibility help). The hint would also be addressed to exactly the users who cannot
        // hold — an assistive activation toggles instead (§4.10 G-26, `activateMic`).
        .accessibilityAction(named: Text(String(
            localized: "Cancel Recording",
            comment: "Accessibility action while recording a voice message"
        ))) {
            model.cancelHoldRecording()
        }
    }

    /// The middle of states ⑤ and ⑥ of §4.10: ⑥'s 🗑, the pulsing dot, the live timer and the hint
    /// that says how to finish. The Send of ⑥ is the capsule's own trailing control — the slot the
    /// mic occupies in ⑤ — which is what keeps the mic alive under a finger that is holding it.
    private var recordingReadout: some View {
        HStack(spacing: TaoUIMetrics.space[4]) {
            if model.isToggledRecording {
                cancelRecordingButton
            }

            TaoRecordingDot()

            if let startedAt = model.recordingStartedAt {
                Text(timerInterval: startedAt...Date.distantFuture, countsDown: false)
                    .font(.body.monospacedDigit())
                    .fixedSize()
                    .accessibilityHidden(true)
            } else {
                Text(verbatim: "0:00")
                    .font(.body.monospacedDigit())
                    .fixedSize()
                    .accessibilityHidden(true)
            }

            if !recordingHintText.isEmpty {
                Text(recordingHintText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .frame(minHeight: TaoComposerMetrics.fieldMinHeight)
        .accessibilityElement(children: .contain)
    }

    /// §4.10 ④: pencil · "Edit Message" · the original text on one line · Cancel Edit.
    private var editAccessory: some View {
        HStack(spacing: TaoUIMetrics.space[3]) {
            Image(systemName: "pencil")
                .font(.caption)
                .foregroundStyle(TaoUIColor.accentText)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0) {
                Text(String(localized: "Edit Message", comment: "Composer edit accessory title"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(TaoUIColor.accentText)
                Text(editedOriginalText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            Button(action: cancelEdit) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(
                        width: TaoComposerMetrics.actionButton,
                        height: TaoComposerMetrics.actionButton
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Cancel Edit")
            .accessibilityLabel(Text(String(
                localized: "Cancel Edit",
                comment: "Composer edit accessory button"
            )))
        }
        .padding(.leading, TaoUIMetrics.space[4])
        .background(TaoUIColor.bannerBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    /// §4.10 ③. Up to `TaoAttachmentLimit.perMessage` photos and files, all going as one message;
    /// each carries the kept "Remove attachment" control. A full tray scrolls sideways. While editing
    /// this tray is hidden, not cleared.
    private var stagedTray: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: TaoUIMetrics.space[3]) {
                ForEach(stagedItems) { item in
                    stagedTile(item)
                }

                if let preparation = videoPreparation {
                    // docs/protocol.md "Video attachments": the movie is being converted; ✕ stops it.
                    TaoVideoPreparationRow(preparation: preparation, height: TaoComposerMetrics.stagedImage)
                        .padding(.trailing, TaoUIMetrics.space[2])
                        .background(
                            TaoUIColor.bannerBackground,
                            in: RoundedRectangle(cornerRadius: TaoComposerMetrics.stagedImageRadius, style: .continuous)
                        )
                        .overlay(alignment: .topTrailing) {
                            removeStagedButton { model.cancelVideoPreparation(target) }
                        }
                }

                if let audio = stagedAudio {
                    HStack(spacing: TaoUIMetrics.space[3]) {
                        Image(systemName: "waveform")
                            .foregroundStyle(TaoUIColor.accentText)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(audio.filename)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(audio.sizeDescription)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, TaoUIMetrics.space[3])
                    .frame(width: 200, height: TaoComposerMetrics.stagedImage, alignment: .leading)
                    .background(TaoUIColor.bannerBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        removeStagedButton {
                            // Only a chat composer has an audio slot (`stagedAudio` returns nil in a
                            // thread), so this id is always there.
                            if let contactID = chatContactID {
                                model.clearStagedAudio(for: contactID)
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        // §4.10 ③: the tray is part of the composer, not something dropped on the paper above it.
        // It carries the capsule's own fill and hairline so the two read as one control; on bare
        // `chatBackground` a staged thumbnail looked like a stray image in the timeline (final
        // audit). The ✕ badge deliberately keeps overlapping the thumbnail's corner.
        .padding(TaoUIMetrics.space[2])
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            TaoUIColor.incomingBubble,
            in: RoundedRectangle(cornerRadius: TaoComposerMetrics.capsuleRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: TaoComposerMetrics.capsuleRadius, style: .continuous)
                .stroke(TaoUIColor.incomingStroke, lineWidth: 1)
        }
    }

    /// One tray item: a photo's thumbnail, a converted video's poster, or a file's chip.
    @ViewBuilder
    private func stagedTile(_ item: TaoStagedAttachment) -> some View {
        if let image = item.image {
            stagedThumbnail(image)
                .overlay(alignment: .topTrailing) {
                    removeStagedButton { removeStaged(item.id) }
                }
        } else if let file = item.file, file.isVideoMessage {
            // A converted video is staged as its poster, like a photo's thumbnail.
            TaoVideoPosterTile(details: file.video)
                .frame(width: TaoComposerMetrics.stagedImage * 16 / 9, height: TaoComposerMetrics.stagedImage)
                .clipShape(RoundedRectangle(cornerRadius: TaoComposerMetrics.stagedImageRadius, style: .continuous))
                .accessibilityLabel(Text(file.filename))
                .overlay(alignment: .topTrailing) {
                    removeStagedButton { removeStaged(item.id) }
                }
        } else if let file = item.file {
            // No `open:` closure: a staged attachment is not a door to anything (M4 → M5 note).
            // The tray gives the chip a ground of its own; inside a bubble it has the bubble's.
            MessageFile(attachment: file)
                .background(
                    TaoUIColor.bannerBackground,
                    in: RoundedRectangle(cornerRadius: TaoComposerMetrics.stagedImageRadius, style: .continuous)
                )
                .overlay(alignment: .topTrailing) {
                    removeStagedButton { removeStaged(item.id) }
                }
        }
    }

    /// §4.10: a **56 pt rounded square**. The picture therefore fills the tile (`scaledToFill`)
    /// rather than fitting inside it — a landscape photo fitted into the box only covered 56 × 42,
    /// so the rounded corners fell outside the picture and the thumbnail read as a plain square
    /// (M5 fix round 1). `MessageImage` keeps its fit rule for bubbles, where nothing is cropped.
    @ViewBuilder
    private func stagedThumbnail(_ image: TaoImageAttachment) -> some View {
        Group {
            if let preview = image.image {
                Image(nsImage: preview)
                    .resizable()
                    .scaledToFill()
                    .accessibilityLabel(image.filename)
                    .accessibilityIgnoresInvertColors()
            } else {
                // The kept "Image unavailable" leaf, clipped to the same tile.
                MessageImage(
                    attachment: image,
                    fit: CGSize(
                        width: TaoComposerMetrics.stagedImage,
                        height: TaoComposerMetrics.stagedImage
                    )
                )
            }
        }
        .frame(width: TaoComposerMetrics.stagedImage, height: TaoComposerMetrics.stagedImage)
        .clipShape(RoundedRectangle(cornerRadius: TaoComposerMetrics.stagedImageRadius, style: .continuous))
    }

    private func removeStagedButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 14))
                .symbolRenderingMode(.palette)
                .foregroundStyle(Color.white, Color.black.opacity(0.55))
                .padding(3)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Remove attachment")
        .accessibilityLabel(Text(String(
            localized: "Remove attachment",
            comment: "Composer staged-attachment button"
        )))
    }

    // MARK: Values

    private var isChatMode: Bool {
        if case .chat = mode { return true }
        return false
    }

    private var chatContactID: String? {
        if case .chat(let contact) = mode { return contact.id }
        return nil
    }

    private var threadRoot: TaoChatMessage? {
        if case .thread(let root) = mode { return root }
        return nil
    }

    private var target: TaoComposerTarget {
        switch mode {
        case .chat(let contact): return .chat(contact.id)
        case .thread(let root): return .thread(root.id)
        }
    }

    /// The group this composer writes to, when it does.
    private var groupID: String? {
        switch mode {
        case .chat(let contact): return contact.isGroup ? contact.id : nil
        case .thread(let root): return TaoGroups.isGroupID(root.contactID) ? root.contactID : nil
        }
    }

    private var threadRootID: String? {
        if case .thread(let root) = mode { return root.threadIdentifier }
        return nil
    }

    private var text: String {
        switch mode {
        case .chat(let contact): return model.composer(for: contact.id).text
        case .thread(let root): return model.threadComposer(for: root.id).text
        }
    }

    /// The §7.2 G-05 binding: read the state for this key, write it back through the model.
    private var textBinding: Binding<String> {
        switch mode {
        case .chat(let contact):
            return Binding(
                get: { model.composer(for: contact.id).text },
                set: { model.setDraftText($0, for: contact.id) }
            )
        case .thread(let root):
            return Binding(
                get: { model.threadComposer(for: root.id).text },
                set: { model.setThreadDraftText($0, for: root.id) }
            )
        }
    }

    /// The message the next send quotes (docs/client.md "Replies").
    private var replyTo: TaoReplyReference? {
        switch mode {
        case .chat(let contact): return model.composer(for: contact.id).replyTo
        case .thread(let root): return model.threadComposer(for: root.id).replyTo
        }
    }

    /// The chat this composer writes into.
    private var chatID: String {
        switch mode {
        case .chat(let contact): return contact.id
        case .thread(let root): return root.contactID
        }
    }

    private func cancelReply() {
        switch mode {
        case .chat(let contact): model.cancelReply(for: contact.id)
        case .thread(let root): model.cancelThreadReply(for: root.id)
        }
    }

    private var isEditing: Bool {
        switch mode {
        case .chat(let contact): return model.composer(for: contact.id).isEditing
        case .thread(let root): return model.threadComposer(for: root.id).isEditing
        }
    }

    private var editingMessageID: UUID? {
        switch mode {
        case .chat(let contact): return model.composer(for: contact.id).editingMessageID
        case .thread(let root): return model.threadComposer(for: root.id).editingMessageID
        }
    }

    /// Resolved once by `beginEdit` and carried in the composer state: this runs in `body` on every
    /// model publish while an edit is open, and looking the message up here was a linear scan over
    /// every cached message of every chat per keystroke (M5 fix round 1).
    private var editedOriginalText: String {
        switch mode {
        case .chat(let contact): return model.composer(for: contact.id).editingOriginalText ?? ""
        case .thread(let root): return model.threadComposer(for: root.id).editingOriginalText ?? ""
        }
    }

    private var canSend: Bool {
        switch mode {
        case .chat(let contact): return model.canSendDraft(for: contact.id)
        case .thread(let root): return model.canSendThreadDraft(for: root.id)
        }
    }

    private var stagedItems: [TaoStagedAttachment] {
        guard !isEditing else { return [] }
        switch mode {
        case .chat(let contact): return model.composer(for: contact.id).staged
        case .thread(let root): return model.threadComposer(for: root.id).staged
        }
    }

    private var stagedAudio: TaoAudioAttachment? {
        guard !isEditing, case .chat(let contact) = mode else { return nil }
        return model.composer(for: contact.id).stagedAudio
    }

    private var hasStagedAttachment: Bool {
        !stagedItems.isEmpty || stagedAudio != nil || videoPreparation != nil
    }

    /// The movie this composer is converting before it can be staged (docs/protocol.md).
    private var videoPreparation: TaoVideoPreparation? {
        guard !isEditing else { return nil }
        switch mode {
        case .chat(let contact): return model.videoPreparation(for: contact.id)
        case .thread(let root): return model.videoPreparation(forThreadRoot: root.id)
        }
    }

    /// "Message <name>" / "Reply in thread", and "Add a caption…" whenever something is staged.
    private var placeholder: String {
        if hasStagedAttachment {
            return String(localized: "Add a caption…", comment: "Composer placeholder with a staged attachment")
        }
        // Writing from the wrong account is the mistake to guard against with several of them.
        if case .chat = mode, let account = model.accountsHost?.titleAmongSeveral(of: model) {
            return TaoAccountsText.messageAs(account)
        }
        switch mode {
        case .chat(let contact):
            return String(
                localized: "Message \(contact.displayName)",
                comment: "Composer placeholder naming the chat"
            )
        case .thread:
            return String(localized: "Reply in thread", comment: "Thread composer placeholder")
        }
    }

    private var isRecording: Bool {
        isChatMode && model.isRecordingActive
    }

    private var showsRecordingBar: Bool {
        isChatMode && (model.isRecordingActive || model.recordingStartedAt != nil || model.isToggledRecording)
    }

    /// The two wordings of §4.10: the mic's, and ⌘R's.
    private var recordingHintText: String {
        if model.isToggledRecording {
            return ""
        }
        if model.isKeyboardRecording, !isMicPressed {
            return String(
                localized: "Release R to send · Esc to cancel",
                comment: "Recording bar hint while ⌘R is held"
            )
        }
        return String(
            localized: "Release to send · drag away to cancel",
            comment: "Recording bar hint while the mic is held"
        )
    }

    private var totalFocusRequest: Int {
        switch mode {
        case .chat: return model.composerFocusRequest
        case .thread: return focusRequest + model.threadComposerFocusRequest
        }
    }

    // MARK: Actions

    private func submit() {
        switch mode {
        case .chat(let contact):
            model.sendOrSubmitDraft(for: contact.id)
        case .thread(let root):
            model.submitThreadComposer(for: root)
        }
    }

    /// Esc is only ours when there is something for it to do: an edit to cancel (new, §5.1.2), or a
    /// thread to close (kept, M-THR-04). Otherwise it passes through the text view untouched.
    private var escapeHandler: (() -> Void)? {
        guard isEditing || replyTo != nil || onEscape != nil else { return nil }
        return cancelKey
    }

    /// Esc: cancel the edit first, then whatever the host does with it — nothing in a chat, closing
    /// the thread or the detached window in a thread (§5.1.2, M-THR-04 PRESERVE).
    private func cancelKey() {
        if isEditing {
            cancelEdit()
            return
        }
        // §4.8.6a: Esc cancels the reply bar before it closes anything.
        if replyTo != nil {
            cancelReply()
            return
        }
        onEscape?()
    }

    /// ⌘E (docs/client-ui.md §4.10.1): this composer's text, caret and selection in the focus editor.
    private func openFocusEditor(_ textView: MessageTextView) {
        let title: String
        switch mode {
        case .chat(let contact): title = TaoFocusEditorText.windowTitle(contact.displayName)
        case .thread: title = TaoFocusEditorText.threadWindowTitle
        }
        TaoFocusEditorController.shared.open(
            model: model,
            target: target,
            title: title,
            selection: textView.selectedRange(),
            source: textView
        )
    }

    private func cancelEdit() {
        switch mode {
        case .chat(let contact): model.cancelEdit(for: contact.id)
        case .thread(let root): model.cancelThreadEdit(for: root.id)
        }
    }

    private func choosePhotoVideo() {
        switch mode {
        case .chat(let contact):
            model.choosePhotoVideoAttachment(for: contact.id)
        case .thread(let root):
            model.choosePhotoVideoAttachment(forThreadRoot: root.id)
        }
    }

    private func chooseFile() {
        switch mode {
        case .chat(let contact):
            model.chooseFileAttachment(for: contact.id)
        case .thread(let root):
            model.chooseFileAttachment(forThreadRoot: root.id)
        }
    }

    private func removeStaged(_ id: UUID) {
        switch mode {
        case .chat(let contact): model.removeStagedAttachment(id, for: contact.id)
        case .thread(let root): model.removeThreadStagedAttachment(id, for: root.id)
        }
    }

    // MARK: The mic's press / release / activate dance

    private func micPressChanged(_ pressing: Bool) {
        if pressing {
            pendingMicCancel?.cancel()
            pendingMicCancel = nil
            // Dragged back **onto** the mic while still holding: the same take simply continues, and
            // this is not a second press (it used to start a second recording, M5 fix round 1).
            guard !isMicPressed else {
                isMicPointerOutside = false
                micRelease.stop()
                return
            }
            isMicPressed = true
            model.beginHoldRecording()
            return
        }
        guard isMicPressed, !isMicPointerOutside, pendingMicCancel == nil else { return }
        // Two very different things look alike here, because `TaoPressReportingButtonStyle` reports
        // `isPressed == false` for both: a release **on** the mic (which also fires the Button's
        // action on this same runloop turn — `activateMic` then defuses this work item), and the
        // pointer being dragged **off** it with the mouse still down. One runloop turn later a
        // mouse-up, if there was one, has been delivered, so `NSEvent.pressedMouseButtons` tells
        // them apart: still down means the pointer only left the button, and §4.10 cancels on
        // "dragging outside the button **and releasing**" — so the recording runs on and the
        // mouse-up decides.
        let work = DispatchWorkItem {
            pendingMicCancel = nil
            guard isMicPressed else { return }
            guard NSEvent.pressedMouseButtons & 0x1 == 0 else {
                isMicPointerOutside = true
                micRelease.start {
                    isMicPointerOutside = false
                    guard isMicPressed else { return }
                    isMicPressed = false
                    // A hold that became a **toggled** recording while the pointer was away (§5.1.3
                    // "lost keyUp") is no longer the mic's to throw away: it has its own 🗑 and Send.
                    guard !model.isToggledRecording else { return }
                    model.cancelHoldRecording()
                }
                return
            }
            isMicPressed = false
            model.cancelHoldRecording()
        }
        pendingMicCancel = work
        DispatchQueue.main.async(execute: work)
    }

    /// The Button's action: a release inside the mic, or an accessibility activation.
    private func activateMic() {
        isMicPointerOutside = false
        micRelease.stop()
        if isMicPressed {
            pendingMicCancel?.cancel()
            pendingMicCancel = nil
            isMicPressed = false
            Task { await model.endHoldRecording() }
            return
        }
        // Nothing was held: VoiceOver, Voice Control, Full Keyboard Access or Switch Control — none
        // of which can hold — so this toggles (G-26).
        Task { await model.toggleHoldRecording() }
    }
}

/// The mouse-up that ends a hold whose pointer has wandered off the mic.
///
/// `TaoPressReportingButtonStyle` reports `isPressed == false` the moment the pointer leaves the
/// button, but §4.10 cancels a held recording on "dragging outside the button **and releasing**" —
/// so a small drift during a hold must not discard the take, and dragging back must not start a
/// second one. While the pointer is outside, this watches for the release. A **local** monitor is
/// enough: AppKit delivers the mouse-up of a drag to the window that saw the mouse-down.
///
/// It is a class, not a closure the view holds, for the reason `TaoKeyboardShortcutBridge` is one:
/// an `NSEvent` monitor has to be removed exactly once, by whoever installed it.
@MainActor
final class TaoMicReleaseWatch: ObservableObject {
    private var monitor: Any?
    private var onRelease: (() -> Void)?

    func start(onRelease: @escaping () -> Void) {
        guard monitor == nil else { return }
        self.onRelease = onRelease
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                let handler = self.onRelease
                self.stop()
                handler?()
            }
            return event
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        onRelease = nil
    }
}

/// A plain button that reports its pressed state. The mic needs press-down and release separately,
/// and a `DragGesture` on the glyph would cost it its button trait (M-AUD-04's a11y bug).
struct TaoPressReportingButtonStyle: ButtonStyle {
    let onPressChange: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.75 : 1)
            .onChange(of: configuration.isPressed) { _, isPressed in
                onPressChange(isPressed)
            }
    }
}

/// The recording bar's pulsing dot (§4.10), still under Reduce Motion — where it simply stays lit.
struct TaoRecordingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                Circle().fill(TaoUIColor.recording)
            } else {
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    Circle()
                        .fill(TaoUIColor.recording)
                        .opacity(Self.phase(context.date) ? 1 : 0.35)
                        .animation(.easeInOut(duration: 0.45), value: Self.phase(context.date))
                }
            }
        }
        .frame(width: TaoComposerMetrics.recordingDot, height: TaoComposerMetrics.recordingDot)
        .accessibilityLabel(Text(String(
            localized: "Recording",
            comment: "Accessibility label of the recording indicator"
        )))
    }

    private static func phase(_ date: Date) -> Bool {
        Int(date.timeIntervalSinceReferenceDate * 2) % 2 == 0
    }
}

// MARK: - The NSTextView bridge (M-COMP-02 PRESERVE)

/// Unchanged in every way that matters (plain text, undo, the 30 → 92 pt growth, focus-on-create and
/// the focus counter of M-COMP-04, and the write-only-when-different rule that keeps the caret
/// still). M5 adds one thing: the composer target the key monitor reads off the first responder to
/// decide where ⌘V stages (§4.11).
///
/// Focus-on-create is what makes a chat switch focus the new chat's composer — the composer is keyed
/// `.id(contactID)`, so the counter `commitRosterSelection` bumps is already spent by the time the
/// new editor exists. §4.10's "does not steal focus when the inspector opens or closes" is satisfied
/// by *identity* instead: the chat composer is no longer inside the pane the inspector rebuilds, so
/// opening or closing a thread never re-creates it.
struct GrowingMessageEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let focusRequest: Int
    var target: TaoComposerTarget?
    /// What VoiceOver calls this field. The Mac shows two composers at once (a chat and its thread),
    /// so "text field" twice would be useless; the placeholder is already the right sentence.
    var accessibilityLabel: String = ""
    var onCancel: (() -> Void)?
    /// A paste of photos or videos (docs/client.md "Copy and paste of photos and videos"): true when
    /// it took the clipboard, false to paste it as text.
    var onPasteMedia: (() -> Bool)?
    /// ⌘E (docs/client-ui.md §4.10.1): opens this field's text in the focus editor.
    var onOpenFocusEditor: ((MessageTextView) -> Void)?
    /// ↑ in the empty field: true when an edit of the last sent message began.
    var onEditLast: (() -> Bool)?
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text,
            height: $height,
            minHeight: minHeight,
            maxHeight: maxHeight,
            focusRequest: focusRequest
        )
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false

        let textView = MessageTextView()
        textView.delegate = context.coordinator
        textView.onSubmit = onSubmit
        textView.onCancel = onCancel
        textView.onPasteMedia = onPasteMedia
        textView.onOpenFocusEditor = onOpenFocusEditor
        textView.onEditLast = onEditLast
        textView.composerTarget = target
        textView.setAccessibilityLabel(accessibilityLabel)
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textColor = .textColor
        textView.backgroundColor = .clear
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 0, height: 6)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.autoresizingMask = [.width]
        textView.string = text
        takeFocusEditorSelection(into: textView)
        scrollView.documentView = textView
        if onOpenFocusEditor != nil {
            TaoFocusEditorController.shared.installKeyMonitor()
        }

        DispatchQueue.main.async {
            textView.window?.makeFirstResponder(textView)
            context.coordinator.updateHeight(for: textView)
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? MessageTextView else { return }
        textView.onSubmit = onSubmit
        textView.onCancel = onCancel
        textView.onPasteMedia = onPasteMedia
        textView.onOpenFocusEditor = onOpenFocusEditor
        textView.onEditLast = onEditLast
        textView.composerTarget = target
        if textView.accessibilityLabel() != accessibilityLabel {
            textView.setAccessibilityLabel(accessibilityLabel)
        }
        // Kept, and load-bearing: writing an equal string resets the caret and the undo stack.
        if textView.string != text {
            textView.string = text
        }
        takeFocusEditorSelection(into: textView)
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
        DispatchQueue.main.async {
            context.coordinator.updateHeight(for: textView)
        }
    }

    /// Back from the focus editor (⌘E / Esc): the caret and selection it had there.
    private func takeFocusEditorSelection(into textView: NSTextView) {
        guard let target, let range = TaoFocusEditorController.shared.takePendingSelection(for: target) else { return }
        let clamped = TaoFocusEditorSelection.clamp(range, toLength: (textView.string as NSString).length)
        textView.setSelectedRange(clamped)
        textView.scrollRangeToVisible(clamped)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        @Binding private var text: String
        @Binding private var height: CGFloat
        private let minHeight: CGFloat
        private let maxHeight: CGFloat
        var focusRequest: Int

        init(
            text: Binding<String>,
            height: Binding<CGFloat>,
            minHeight: CGFloat,
            maxHeight: CGFloat,
            focusRequest: Int
        ) {
            _text = text
            _height = height
            self.minHeight = minHeight
            self.maxHeight = maxHeight
            self.focusRequest = focusRequest
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            text = textView.string
            updateHeight(for: textView)
        }

        func updateHeight(for textView: NSTextView) {
            guard let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer else { return }
            layoutManager.ensureLayout(for: textContainer)
            let contentHeight = layoutManager.usedRect(for: textContainer).height
                + textView.textContainerInset.height * 2
            let nextHeight = min(max(minHeight, contentHeight), maxHeight)
            if abs(height - nextHeight) > 0.5 {
                height = nextHeight
            }
            textView.enclosingScrollView?.hasVerticalScroller = contentHeight > maxHeight
        }
    }
}

/// The composer's text view. Return sends, ⇧Return is a newline, Esc calls `onCancel` — all kept —
/// and **new**: Return during IME composition types instead of sending (M-COMP-03 BUG).
final class MessageTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?
    /// Which composer this field belongs to, for the key monitor's ⌘V branch (§4.11).
    var composerTarget: TaoComposerTarget?
    /// Edit › Paste and the field's own Paste: the key monitor only sees ⌘V.
    var onPasteMedia: (() -> Bool)?
    /// ⌘E: `TaoFocusEditorController`'s key monitor calls it while this field has the keys.
    var onOpenFocusEditor: ((MessageTextView) -> Void)?
    /// ↑ in the empty field: true when an edit of the last sent message began.
    var onEditLast: (() -> Bool)?

    override func paste(_ sender: Any?) {
        if onPasteMedia?() == true { return }
        super.paste(sender)
    }

    /// A plain-text field greys Paste out when the clipboard holds no text, and a photo is not text.
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), onPasteMedia != nil {
            if case .nothing = TaoPastedMedia.read(from: .general) {} else { return true }
        }
        return super.validateUserInterfaceItem(item)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, let onCancel {
            onCancel()
            return
        }
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        // `hasMarkedText()` is the composition guard: while Japanese, Chinese or Korean input is
        // being composed, Return commits the candidate and must not send the message.
        if isReturn, !event.modifierFlags.contains(.shift), !hasMarkedText() {
            onSubmit?()
            return
        }
        if isPlainUpArrow(event), string.isEmpty, !hasMarkedText(), onEditLast?() == true {
            return
        }
        super.keyDown(with: event)
    }

    /// A fresh press with no modifier: ⇧↑ selects, ⌥↑ and ⌘↑ move the caret, and a held key repeats.
    private func isPlainUpArrow(_ event: NSEvent) -> Bool {
        event.keyCode == 126 && !event.isARepeat
            && event.modifierFlags.isDisjoint(with: [.shift, .control, .option, .command])
    }
}
