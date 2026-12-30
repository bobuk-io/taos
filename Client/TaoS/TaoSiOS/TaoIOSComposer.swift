//
//  TaoIOSComposer.swift
//  TaoSiOS
//
//  The composer (design-spec §4.10) in its two modes — the chat's own and a thread's — plus the
//  `UITextView` bridge underneath it. Rewritten in step I5; it was the pre-redesign
//  `TaoIOSComposerBar` / `TaoIOSThreadComposerBar` with their global draft, their always-visible
//  disabled Send beside an always-visible mic (UX-32), and a mic that was an `Image` with a
//  `DragGesture` — unreachable by VoiceOver, Switch Control and Voice Control (M-AUD-04 / I-AUD-02).
//
//  Everything it holds now lives in the model, keyed by chat or by thread root (G-05): the text, the
//  edit in progress, the staged attachment and the recording state. This file only draws them.
//
//  The bridge itself (`TaoIOSComposerTextView` / `TaoIOSImagePastingTextView`) keeps **every**
//  keyboard-stability invariant of backlog #24/#30 and takes exactly the four behavioural edits
//  §4.10 lists; the diff against checkpoint 0c is those four plus the binding.
//

import AVFoundation
import Combine
import CoreImage.CIFilterBuiltins
import Foundation
// `GCKeyboard.coalesced` is how §4.10 asks whether an iPad has a hardware keyboard attached.
import GameController
import PhotosUI
import Speech
import SwiftUI
import Textual
import UIKit
import UniformTypeIdentifiers
import UniformTypeIdentifiers
import UserNotifications

// MARK: - Metrics (§4.10 at the iOS numbers of §2.4)

nonisolated enum TaoIOSComposerMetrics {
    /// Composer padding, `+` circle, capsule and the mic / Send glyph inside it (§2.4 "Composer").
    static let horizontalPadding: CGFloat = 12
    static let verticalPadding: CGFloat = 8
    static let attachButton: CGFloat = 36
    static let capsuleRadius: CGFloat = 18
    static let capsuleMinHeight: CGFloat = 36
    static let actionButton: CGFloat = 30
    /// Every icon button keeps the 44 pt target of §2.4 whatever its glyph measures.
    static let hitTarget: CGFloat = TaoUIMetrics.minHitTarget
    /// The staged tray thumbnail (§2.4; the Mac uses 56).
    static let stagedImage: CGFloat = 64
    static let stagedImageRadius: CGFloat = 12
    static let recordingDot: CGFloat = 10
    /// §4.10 ⑤: sliding this far left while holding the mic cancels the recording.
    static let slideToCancelDistance: CGFloat = 100

    /// The growing field's clamp (§4.10 edit 4): 5 lines on iPhone, 8 on iPad, 3 at accessibility
    /// Dynamic Type sizes, where three scaled lines are already most of the screen.
    static func lineClamp(isPad: Bool, accessibilitySize: Bool) -> Int {
        if accessibilitySize { return 3 }
        return isPad ? 8 : 5
    }
}

// MARK: - The composer

/// One composer. `mode` says whether it belongs to a chat or to a thread; everything else follows
/// from the model state for that key (G-05).
struct TaoIOSComposer: View {
    @Environment(\.taoScope) private var scope
    enum Mode: Equatable {
        /// The chat's own composer: `+` attachments, mic, "Message".
        case chat(contact: TaoIOSContact)
        /// A thread's: no attachments (iOS threads take none, kept), a thread-scoped mic,
        /// "Reply in thread".
        case thread(root: TaoIOSChatMessage)
    }

    @Bindable var model: TaoIOSModel
    let mode: Mode
    /// Esc with no edit running: the thread closes, the chat composer does nothing (§5.2.2).
    var onEscape: (() -> Void)?
    /// `+` opens these; the chat screen owns the pickers because they are presentations (§3.7).
    var chooseCamera: (() -> Void)?
    var choosePhoto: (() -> Void)?
    var chooseFile: (() -> Void)?
    /// Shares this iPhone's position (docs/protocol.md "Locations"); nil hides the item.
    var chooseLocation: (() -> Void)?

    @FocusState private var isFocused: Bool
    @State private var composerHeight = TaoIOSComposerMetrics.capsuleMinHeight
    /// How far left the finger has slid while holding the mic (§4.10 ⑤).
    @State private var slideOffset: CGFloat = 0
    /// True between the mic's touch-down and its release.
    @State private var isMicHeld = false
    /// Latched when a slide past the cancel distance cancelled **this** hold, and cleared only by the
    /// finger lifting. Without it the very next `onChanged` of the same still-active drag would find
    /// `isMicHeld == false` (the cancel clears it) and start a **new** recording — so a finger parked
    /// past the threshold would start and cancel a recorder on every drag update, and sliding back
    /// inside the threshold would send the clip it had just started (review round 1).
    @State private var didCancelHold = false
    /// When the hold gesture last ended, so an accessibility activation that arrives in the same
    /// moment as a finger's release cannot start a second recording (see `activateMic`).
    @State private var lastMicGestureEnd = Date.distantPast
    /// `.sensoryFeedback` triggers (spec §2.8 "Haptics").
    @State private var recordingStartCount = 0
    @State private var recordingCancelCount = 0
    @State private var voiceSentCount = 0
    @Namespace private var glassNamespace

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
            // docs/group-chats.md §6.3: the `@` suggestions and the bot line in a group.
            if let groupID, !isEditing {
                TaoGroupComposerAccessory(host: model, groupID: groupID, text: text,
                                          threadRootID: threadRoot?.threadIdentifier) { newText in
                    textBinding.wrappedValue = newText
                }
            }
            if isEditing {
                editAccessory
            } else {
                // docs/client.md "Replies": the message the next send quotes.
                if let replyTo {
                    replyBar(replyTo)
                }
                if hasStagedAttachment {
                    stagedTray
                }
            }
            // §4.10 ⑧: the draft's first link, with ✕ for a message without its preview.
            if case .chat(let contact) = mode, !isEditing,
               let url = TaoLinkPreviewRules.draftURL(text: text, chatID: contact.id, scope: scope),
               !scope.linkPreviews.isDraftLinkRemoved(url, chat: contact.id) {
                TaoComposerLinkPreviewStrip(url: url) {
                    scope.linkPreviews.removeDraftLink(url, chat: contact.id)
                }
            }

            inputRow
        }
        .padding(.horizontal, TaoIOSComposerMetrics.horizontalPadding)
        .padding(.vertical, TaoIOSComposerMetrics.verticalPadding)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: showsRecordingBar)
        .sensoryFeedback(.impact(weight: .medium), trigger: recordingStartCount)
        .sensoryFeedback(.warning, trigger: recordingCancelCount)
        .sensoryFeedback(.impact(flexibility: .soft), trigger: voiceSentCount)
        // Scoped to **this** composer's recording: on iPad the chat's and a thread's are on screen
        // at once, and only the one that started it should buzz (§2.8 "recording start").
        .onChange(of: isRecording) { wasRecording, nowRecording in
            guard !wasRecording, nowRecording else { return }
            recordingStartCount += 1
        }
        // Focus requests are edge-triggered counters on the model (§4.10 "Focus"): Edit and a chosen
        // attachment give the field the keyboard; nothing else does on iPhone.
        .onChange(of: focusRequest) { _, _ in
            isFocused = true
        }
        .onAppear(perform: focusOnAppearIfNeeded)
        // §4.10 / §6.1: Magic Tap toggles recording anywhere in the chat. iOS-only API, and this
        // whole file is iOS-only — the guard is the spec's own wording, kept so a future shared
        // version of this view cannot lose it.
        #if os(iOS)
        .accessibilityAction(.magicTap) {
            guard case .chat = mode else { return }
            activateMic()
        }
        #endif
    }

    // MARK: Rows

    /// One row, whatever state the composer is in. The **structure** is fixed on purpose: the mic is
    /// always the last child of the capsule, so pressing it — which turns the middle into the
    /// recording bar — never destroys the very button the finger is holding, and its release still
    /// arrives (§4.10 "Release → stop + send").
    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: TaoUIMetrics.space[3]) {
            leadingControl
            capsule
        }
    }

    /// `+` normally, and the toggled recording's 🗑 Cancel in its place (§4.10 ⑥).
    @ViewBuilder
    private var leadingControl: some View {
        if showsRecordingBar, model.isToggledRecording {
            Button {
                cancelRecording()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(TaoUIColor.recording)
                    .frame(
                        width: TaoIOSComposerMetrics.hitTarget,
                        height: TaoIOSComposerMetrics.hitTarget
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(String(
                localized: "Cancel Recording",
                comment: "Accessibility action while recording a voice message"
            )))
        } else if isChatMode {
            attachMenu
        }
    }

    /// `+` — Camera / Photo Library / Files (I-ATT-05) / Location, **disabled while editing** so an
    /// attachment cannot leak into the next message (UX-34, **Changed**: the pre-redesign menu stayed
    /// enabled).
    private var attachMenu: some View {
        Menu {
            Button {
                chooseCamera?()
            } label: {
                Label(String(localized: "Camera", comment: "Composer attach menu item"), systemImage: "camera")
            }
            Button {
                choosePhoto?()
            } label: {
                Label(
                    String(localized: "Photo Library", comment: "Composer attach menu item"),
                    systemImage: "photo.on.rectangle"
                )
            }
            Button {
                chooseFile?()
            } label: {
                Label(String(localized: "Files", comment: "Composer attach menu item"), systemImage: "folder")
            }
            if let chooseLocation {
                Button {
                    chooseLocation()
                } label: {
                    Label(String(localized: "Location", comment: "Composer attach menu item"), systemImage: "location")
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(isEditing ? Color.secondary : TaoUIColor.accentText)
                .frame(
                    width: TaoIOSComposerMetrics.attachButton,
                    height: TaoIOSComposerMetrics.attachButton
                )
                .frame(
                    width: TaoIOSComposerMetrics.hitTarget,
                    height: TaoIOSComposerMetrics.hitTarget
                )
                .contentShape(Rectangle())
        }
        .disabled(isEditing)
        .accessibilityLabel(Text(String(localized: "Attach", comment: "Composer attach menu")))
        .accessibilityHint(Text(isEditing
            ? String(localized: "Finish editing first", comment: "Why the attach menu is disabled")
            : String(localized: "Adds a photo or a file", comment: "Accessibility hint of the attach menu")))
        .accessibilityShowsLargeContentViewer {
            Label(String(localized: "Attach", comment: "Composer attach menu"), systemImage: "plus")
        }
        .hoverEffect(.highlight)
    }

    /// Field and mic **beside** each other inside one capsule — never over it (backlog #17, UX-31) —
    /// and the home of the mic ↔ Send morph (UX-32).
    private var capsule: some View {
        HStack(alignment: .bottom, spacing: TaoUIMetrics.space[1]) {
            middle
                .padding(.leading, TaoUIMetrics.space[5])
                .padding(.vertical, TaoUIMetrics.space[2])

            trailingAction
                .padding(.trailing, TaoUIMetrics.space[0])
                .padding(.bottom, 1)
                // §2.8 "Mic ↔ Send swap": the two are different controls (one holds, one taps), so
                // the swap cross-fades rather than morphing one glyph into the other. The
                // `taoGlassID` below is the hook §2.8's glass morph needs; neither platform gives
                // these two buttons a glass surface of their own yet (requests-ios.md → step F).
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: canSend)
        }
        .frame(minHeight: TaoIOSComposerMetrics.capsuleMinHeight)
        .background {
            let shape = RoundedRectangle(cornerRadius: TaoIOSComposerMetrics.capsuleRadius, style: .continuous)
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
            RoundedRectangle(cornerRadius: TaoIOSComposerMetrics.capsuleRadius, style: .continuous)
                .stroke(showsRecordingBar ? TaoUIColor.recording.opacity(0.35) : TaoUIColor.incomingStroke, lineWidth: 1)
        }
    }

    /// The growing field, the recording readout (⑤/⑥) or the hint a discard leaves behind.
    @ViewBuilder
    private var middle: some View {
        if let hint = hintForThisComposer {
            Text(hint)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: composerHeight, alignment: .leading)
        } else if showsRecordingBar {
            recordingReadout
        } else {
            field
        }
    }

    /// The discard hint, but only when it belongs to **this** composer: it replaces the field for
    /// 1.4 s, and on iPad a thread's discard must not freeze the chat's field beside it.
    private var hintForThisComposer: String? {
        guard let hint = model.recordingHint,
              model.recordingHintThreadRootMessageID == threadRootTransportID else { return nil }
        return hint
    }

    /// The whole capsule is tappable (fixes UX-36): the padding around the text view takes the tap
    /// and hands the keyboard to the field, which the pre-redesign pill did not.
    private var field: some View {
        ZStack(alignment: .topLeading) {
            TaoIOSComposerTextView(
                text: textBinding,
                height: $composerHeight,
                isFocused: $isFocused,
                lineClamp: lineClamp,
                stagePastedImage: stagePastedImage,
                stagePastedItems: stagePastedItems,
                send: submit,
                cancel: escapeHandler
            )
            .frame(height: composerHeight)

            if text.isEmpty {
                Text(placeholder)
                    .foregroundStyle(.tertiary)
                    .allowsHitTesting(false)
            }
        }
        .frame(minHeight: composerHeight)
        .contentShape(Rectangle())
        .onTapGesture {
            isFocused = true
        }
    }

    /// Send when there is something to send, ✓ while editing, Send again in the toggled recording
    /// (nothing is holding the mic there), and the mic when the draft is empty — I-COMP-01
    /// **Changed**: mic and a disabled Send are no longer both visible.
    @ViewBuilder
    private var trailingAction: some View {
        if showsRecordingBar, model.isToggledRecording {
            actionButton(
                systemImage: "arrow.up.circle.fill",
                label: String(localized: "Send", comment: "Composer send button")
            ) {
                toggleRecording()
            }
            .accessibilityInputLabels(["Send", "Send message"])
        } else if canSend, !showsRecordingBar {
            actionButton(
                systemImage: isEditing ? "checkmark.circle.fill" : "arrow.up.circle.fill",
                label: sendLabel,
                action: submit
            )
            .accessibilityInputLabels(["Send", "Send message"])
            .taoGlassID("composer-action", in: glassNamespace)
        } else if !showsRecordingBar || !model.isToggledRecording {
            micButton
                .taoGlassID("composer-action", in: glassNamespace)
        }
    }

    private func actionButton(
        systemImage: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            // Monochrome on purpose: `…circle.fill` in `accentFill` is §4.10's filled accent disc
            // with the glyph knocked out of it. `.hierarchical` would invert that into a pale disc
            // with an accent glyph, which is not the "white on accentFill" rule of §2.1.
            Image(systemName: systemImage)
                .font(.system(size: TaoIOSComposerMetrics.actionButton, weight: .regular))
                .foregroundStyle(TaoUIColor.accentFill)
                .contentTransition(.symbolEffect(.replace))
                .frame(
                    width: TaoIOSComposerMetrics.hitTarget,
                    height: TaoIOSComposerMetrics.hitTarget
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .accessibilityShowsLargeContentViewer {
            Label(label, systemImage: systemImage)
        }
        .hoverEffect(.highlight)
    }

    /// A real `Button` (fixes the a11y half of I-AUD-02: the pre-redesign mic was an `Image` with a
    /// `DragGesture`, so VoiceOver, Switch Control, Voice Control and Full Keyboard Access could not
    /// reach it at all).
    ///
    /// * press-and-hold → record, release → send, slide left ≥ 100 pt → cancel (§4.10 ⑤);
    /// * the **default action** — VoiceOver's double-tap, Switch Control, "Tap Record Voice" — toggles
    ///   instead, because none of them can hold (§4.10 ⑥);
    /// * "Cancel Recording" is a custom action while a recording runs.
    ///
    /// The hold is a `highPriorityGesture`, which wins over the button's own tap recogniser but is
    /// invisible to accessibility activation — so the finger path and the assistive path stay
    /// separate without a second view.
    private var micButton: some View {
        Image(systemName: isRecording ? "stop.circle.fill" : "mic.fill")
            .font(.system(size: isRecording ? 22 : 19, weight: .medium))
            .foregroundStyle(isRecording ? TaoUIColor.recording : Color.secondary)
            .scaleEffect(micScale)
            .animation(reduceMotion ? nil : .spring(duration: 0.24), value: micScale)
            .frame(
                width: TaoIOSComposerMetrics.hitTarget,
                height: TaoIOSComposerMetrics.hitTarget
            )
            .contentShape(Rectangle())
            .modifier(TaoIOSMicButton(
                isRecording: isRecording,
                activate: activateMic,
                cancel: cancelRecording,
                hold: micHoldChanged,
                release: micReleased
            ))
    }

    /// §2.8: the held mic scales 1.0 → 1.5; under Reduce Motion it does not move.
    private var micScale: CGFloat {
        guard isRecording, !model.isToggledRecording, !reduceMotion else { return 1 }
        return 1.5
    }

    /// The middle of states ⑤ and ⑥ of §4.10: the pulsing dot, the live timer and — while a finger
    /// is holding the mic — the slide-to-cancel hint that slides with it. The 🗑 and the Send of ⑥
    /// are the row's own leading and trailing controls, which is what keeps the mic alive under a
    /// finger that is holding it.
    private var recordingReadout: some View {
        HStack(spacing: TaoUIMetrics.space[4]) {
            TaoIOSRecordingDot()

            // The timer is **not** hidden from VoiceOver: inside the `children: .contain` element
            // below it is the only thing that can tell an assistive user how long the recording has
            // been running, and `Text(timerInterval:)` keeps reporting the elapsed time as it counts
            // (review round 1 — it used to be `accessibilityHidden`, leaving only the word
            // "Recording").
            if let startedAt = model.recordingStartedAt {
                Text(timerInterval: startedAt...Date.distantFuture, countsDown: false)
                    .font(.body.monospacedDigit())
                    .fixedSize()
            } else {
                Text(verbatim: "0:00")
                    .font(.body.monospacedDigit())
                    .fixedSize()
            }

            Spacer(minLength: 0)

            if !model.isToggledRecording {
                Text(String(
                    localized: "‹ Slide to cancel",
                    comment: "Recording bar hint while the mic is held"
                ))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .opacity(slideCancelOpacity)
                .offset(x: -slideOffset * 0.5)
            }
        }
        .frame(minHeight: TaoIOSComposerMetrics.capsuleMinHeight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(String(localized: "Recording", comment: "Accessibility label of the recording indicator")))
    }

    /// The hint fades out as the finger approaches the cancel distance, so the gesture says how far
    /// it has got without a second indicator.
    private var slideCancelOpacity: Double {
        guard slideOffset > 0 else { return 1 }
        let progress = min(slideOffset / TaoIOSComposerMetrics.slideToCancelDistance, 1)
        return 1 - 0.75 * Double(progress)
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
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .frame(
                        width: TaoIOSComposerMetrics.hitTarget,
                        height: TaoIOSComposerMetrics.hitTarget
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(String(
                localized: "Cancel Edit",
                comment: "Composer edit accessory button"
            )))
        }
        .padding(.leading, TaoUIMetrics.space[4])
        .background(TaoUIColor.bannerBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    /// §4.10 ③. Up to `TaoAttachmentLimit.perMessage` photos and files, all going as one message;
    /// each carries the kept "Remove Attachment" control. A full tray scrolls sideways. While editing
    /// this tray is hidden, not cleared (**Changed**).
    @ViewBuilder
    private var stagedTray: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: TaoUIMetrics.space[3]) {
                ForEach(stagedItems) { item in
                    stagedTile(item)
                }

                if let preparation = videoPreparation, case .chat(let contact) = mode {
                    // docs/protocol.md "Video attachments": the movie is being converted; ✕ stops it.
                    TaoVideoPreparationRow(preparation: preparation, height: TaoIOSComposerMetrics.stagedImage)
                        .padding(.trailing, TaoUIMetrics.space[2])
                        .background(
                            TaoUIColor.bannerBackground,
                            in: RoundedRectangle(
                                cornerRadius: TaoIOSComposerMetrics.stagedImageRadius,
                                style: .continuous
                            )
                        )
                        .overlay(alignment: .topTrailing) {
                            removeStagedButton { model.cancelVideoPreparation(for: contact.id) }
                        }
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
            in: RoundedRectangle(cornerRadius: TaoIOSComposerMetrics.capsuleRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: TaoIOSComposerMetrics.capsuleRadius, style: .continuous)
                .stroke(TaoUIColor.incomingStroke, lineWidth: 1)
        }
    }

    /// One tray item: a photo's thumbnail, a converted video's poster, or a file's chip.
    @ViewBuilder
    private func stagedTile(_ item: TaoIOSStagedAttachment) -> some View {
        if let image = item.image {
            TaoIOSMessageImage(attachment: image)
                .frame(
                    width: TaoIOSComposerMetrics.stagedImage,
                    height: TaoIOSComposerMetrics.stagedImage
                )
                .clipShape(RoundedRectangle(
                    cornerRadius: TaoIOSComposerMetrics.stagedImageRadius,
                    style: .continuous
                ))
                .overlay(alignment: .topTrailing) {
                    removeStagedButton { removeStaged(item.id) }
                }
        } else if let file = item.file, file.isVideoMessage {
            // A converted video is staged as its poster, like a photo's thumbnail.
            TaoVideoPosterTile(details: file.video)
                .frame(
                    width: TaoIOSComposerMetrics.stagedImage * 16 / 9,
                    height: TaoIOSComposerMetrics.stagedImage
                )
                .clipShape(RoundedRectangle(
                    cornerRadius: TaoIOSComposerMetrics.stagedImageRadius,
                    style: .continuous
                ))
                .accessibilityLabel(Text(file.filename))
                .overlay(alignment: .topTrailing) {
                    removeStagedButton { removeStaged(item.id) }
                }
        } else if let file = item.file {
            // No `open:` closure: a staged attachment is not a door to anything yet. The tray
            // gives the chip a ground of its own; inside a bubble it has the bubble's.
            TaoIOSMessageFile(attachment: file, isOutgoing: false)
                .background(
                    TaoUIColor.bannerBackground,
                    in: RoundedRectangle(
                        cornerRadius: TaoIOSComposerMetrics.stagedImageRadius,
                        style: .continuous
                    )
                )
                .overlay(alignment: .topTrailing) {
                    removeStagedButton { removeStaged(item.id) }
                }
        }
    }

    private func removeStagedButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 20))
                .symbolRenderingMode(.palette)
                .foregroundStyle(Color.white, Color.black.opacity(0.55))
                // 20 pt glyph, 44 pt hit (§4.10 "Staged tray").
                .frame(
                    width: TaoIOSComposerMetrics.hitTarget,
                    height: TaoIOSComposerMetrics.hitTarget,
                    alignment: .topTrailing
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(String(
            localized: "Remove Attachment",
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

    private var threadRoot: TaoIOSChatMessage? {
        if case .thread(let root) = mode { return root }
        return nil
    }

    /// The group this composer writes to, when it does.
    private var groupID: String? {
        switch mode {
        case .chat(let contact): return contact.isGroup ? contact.id : nil
        case .thread(let root): return TaoGroups.isGroupID(root.contactID) ? root.contactID : nil
        }
    }

    private var text: String {
        switch mode {
        case .chat(let contact): return model.composer(for: contact.id).text
        case .thread(let root): return model.threadComposer(for: root.id).text
        }
    }

    /// The §7.2 G-05 binding: read the state for this key, write it back through the model, which
    /// drops a write of an identical string (§5.2.2 "writes are equality-gated").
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

    private var isEditing: Bool {
        switch mode {
        case .chat(let contact): return model.composer(for: contact.id).isEditing
        case .thread(let root): return model.threadComposer(for: root.id).isEditing
        }
    }

    /// The reply bar's target (docs/client.md "Replies"); an edit hides it (Edit replaces it).
    private var replyTo: TaoReplyReference? {
        guard !isEditing else { return nil }
        switch mode {
        case .chat(let contact): return model.composer(for: contact.id).replyTo
        case .thread(let root): return model.threadComposer(for: root.id).replyTo
        }
    }

    /// §4.8.6a: `arrowshape.turn.up.left` · "Reply to <name>" over the quote's line · ✕.
    private func replyBar(_ reference: TaoReplyReference) -> some View {
        let contactID: String
        switch mode {
        case .chat(let contact): contactID = contact.id
        case .thread(let root): contactID = root.contactID
        }
        let bar = model.replyBar(for: reference, in: contactID)
        return TaoReplyComposerBar(
            authorName: bar.name, line: bar.line,
            glyphSize: 17, buttonSize: TaoIOSComposerMetrics.hitTarget, cornerRadius: 12,
            cancel: cancelReply
        )
    }

    private func cancelReply() {
        switch mode {
        case .chat(let contact): model.cancelReply(for: contact.id)
        case .thread(let root): model.cancelThreadReply(for: root.id)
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
    /// every cached message of every chat — plus a markdown re-parse — per keystroke (final audit;
    /// the Mac twin fixed the same defect in M5 fix round 1).
    private var editedOriginalText: String {
        switch mode {
        case .chat(let contact): return model.composer(for: contact.id).editingOriginalText ?? ""
        case .thread(let root): return model.threadComposer(for: root.id).editingOriginalText ?? ""
        }
    }

    /// "Save Edit" while editing; otherwise "Send" in a chat and the kept **"Send Thread Reply"** in
    /// a thread (I-THR-04 PRESERVE).
    private var sendLabel: String {
        if isEditing {
            return String(localized: "Save Edit", comment: "Composer button while editing a message")
        }
        switch mode {
        case .chat:
            return String(localized: "Send", comment: "Composer send button")
        case .thread:
            return String(localized: "Send Thread Reply", comment: "Thread composer send button")
        }
    }

    private var canSend: Bool {
        switch mode {
        case .chat(let contact): return model.canSendDraft(for: contact.id)
        case .thread(let root): return model.canSendThreadDraft(for: root.id)
        }
    }

    private var stagedItems: [TaoIOSStagedAttachment] {
        guard !isEditing, case .chat(let contact) = mode else { return [] }
        return model.composer(for: contact.id).staged
    }

    private var hasStagedAttachment: Bool {
        !stagedItems.isEmpty || videoPreparation != nil
    }

    /// The movie this chat's composer is converting before it can be staged (docs/protocol.md).
    private var videoPreparation: TaoVideoPreparation? {
        guard !isEditing, case .chat(let contact) = mode else { return nil }
        return model.videoPreparation(for: contact.id)
    }

    /// "Message" / "Reply in thread" (both kept), and "Add a caption…" whenever something is staged.
    private var placeholder: String {
        if hasStagedAttachment {
            return String(localized: "Add a caption…", comment: "Composer placeholder with a staged attachment")
        }
        // Writing from the wrong account is the mistake to guard against with several of them.
        if case .chat = mode, let account = model.accountsHost?.titleAmongSeveral(of: model) {
            return TaoAccountsText.messageAs(account)
        }
        switch mode {
        case .chat:
            return String(localized: "Message", comment: "Composer placeholder")
        case .thread:
            return String(localized: "Reply in thread", comment: "Thread composer placeholder")
        }
    }

    private var threadRootTransportID: String? {
        threadRoot?.threadIdentifier
    }

    /// This composer's own recording — a thread's mic records into the thread (I-AUD-02 PRESERVE).
    private var isRecording: Bool {
        switch mode {
        case .chat(let contact):
            return model.isRecordingAudio(for: contact.id)
        case .thread(let root):
            guard let threadRootTransportID else { return false }
            return model.isRecordingAudio(for: root.contactID, threadRootMessageID: threadRootTransportID)
        }
    }

    private var showsRecordingBar: Bool {
        isRecording
    }

    private var lineClamp: Int {
        TaoIOSComposerMetrics.lineClamp(
            isPad: UIDevice.current.userInterfaceIdiom == .pad,
            accessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
    }

    private var focusRequest: Int {
        switch mode {
        case .chat: return model.composerFocusRequest
        case .thread: return model.threadComposerFocusRequest
        }
    }

    // MARK: Actions

    /// iPhone never auto-focuses on chat open (the keyboard would cover the history); iPad does when
    /// a hardware keyboard is attached; a thread composer always does (kept, I-THR-02).
    private func focusOnAppearIfNeeded() {
        switch mode {
        case .chat:
            guard UIDevice.current.userInterfaceIdiom == .pad, GCKeyboard.coalesced != nil else { return }
            isFocused = true
        case .thread:
            isFocused = true
        }
    }

    private func submit() {
        switch mode {
        case .chat(let contact):
            model.sendOrSubmitDraft(to: contact.id)
        case .thread(let root):
            model.submitThreadComposer(for: root)
        }
    }

    /// Esc is only ours when there is something for it to do: an edit to cancel (new, §5.2.2), or a
    /// thread to close (kept). Otherwise it passes through the text view untouched.
    private var escapeHandler: (() -> Void)? {
        guard isEditing || replyTo != nil || onEscape != nil else { return nil }
        return cancelKey
    }

    /// Esc: the edit first, then the reply bar (§4.8.6a), then whatever the host does with it.
    private func cancelKey() {
        if isEditing {
            cancelEdit()
            return
        }
        if replyTo != nil {
            cancelReply()
            return
        }
        onEscape?()
    }

    private func cancelEdit() {
        switch mode {
        case .chat(let contact): model.cancelEdit(for: contact.id)
        case .thread(let root): model.cancelThreadEdit(for: root.id)
        }
    }

    private func removeStaged(_ id: UUID) {
        guard let chatContactID else { return }
        model.removeStagedAttachment(id, for: chatContactID)
    }

    /// §4.10 edit 3: a chat composer stages a pasted image; a **thread** composer passes `nil`, which
    /// makes the text view fall back to the system's text paste and ignore images.
    private var stagePastedImage: ((UIImage) -> Void)? {
        guard let chatContactID else { return nil }
        return { image in
            model.stagePastedImage(image, for: chatContactID)
            model.requestComposerFocus(for: chatContactID)
        }
    }

    /// Everything on the clipboard that is a photo or a video (docs/client.md "Copy and paste of
    /// photos and videos"); nil in a thread composer, like the image's.
    private var stagePastedItems: (([NSItemProvider]) -> Void)? {
        guard let chatContactID else { return nil }
        return { providers in
            Task {
                await model.stageDroppedItems(providers, for: chatContactID)
                model.requestComposerFocus(for: chatContactID)
            }
        }
    }

    // MARK: The mic's press / release / activate dance

    private func micHoldChanged(_ translation: CGSize) {
        guard !model.isToggledRecording else { return }
        // The cancel is latched for the rest of the hold: this gesture is over, whatever the finger
        // does next, and only its release re-arms the mic.
        guard !didCancelHold else { return }
        if !isMicHeld {
            isMicHeld = true
            slideOffset = 0
            beginRecording()
        }
        let distance = max(0, -translation.width)
        if abs(distance - slideOffset) > 1 {
            slideOffset = distance
        }
        if distance >= TaoIOSComposerMetrics.slideToCancelDistance {
            didCancelHold = true
            cancelRecording()
        }
    }

    private func micReleased(_ translation: CGSize) {
        lastMicGestureEnd = Date()
        let cancelledDuringHold = didCancelHold
        didCancelHold = false
        guard isMicHeld else { return }
        isMicHeld = false
        slideOffset = 0
        // A hold the slide already cancelled sends nothing, even if the finger came back.
        guard !cancelledDuringHold, isRecording else { return }
        if -translation.width >= TaoIOSComposerMetrics.slideToCancelDistance {
            cancelRecording()
            return
        }
        endRecording()
    }

    /// The Button's action: an accessibility activation (VoiceOver, Switch Control, Voice Control,
    /// Full Keyboard Access), which toggles because none of them can hold. A finger never gets here
    /// — the hold gesture has priority — but the guard makes that independent of gesture ordering.
    private func activateMic() {
        guard !isMicHeld, Date().timeIntervalSince(lastMicGestureEnd) > 0.4 else { return }
        toggleRecording()
    }

    private func beginRecording() {
        switch mode {
        case .chat(let contact):
            model.beginAudioRecording(to: contact.id)
        case .thread(let root):
            guard let threadRootTransportID else { return }
            model.beginAudioRecording(to: root.contactID, threadRootMessageID: threadRootTransportID)
        }
    }

    private func endRecording() {
        // §2.8's "voice note sent" haptic — not for a release the gate will discard as too short.
        if let startedAt = model.recordingStartedAt,
           Date().timeIntervalSince(startedAt) >= TaoIOSRecordingGate.minimumDuration {
            voiceSentCount += 1
        }
        switch mode {
        case .chat(let contact):
            Task { await model.endAudioRecording(to: contact.id) }
        case .thread(let root):
            guard let threadRootTransportID else { return }
            Task {
                await model.endAudioRecording(to: root.contactID, threadRootMessageID: threadRootTransportID)
            }
        }
    }

    private func cancelRecording() {
        guard isRecording else { return }
        isMicHeld = false
        slideOffset = 0
        recordingCancelCount += 1
        switch mode {
        case .chat(let contact):
            Task { await model.cancelAudioRecordingIfNeeded(for: contact.id) }
        case .thread(let root):
            guard let threadRootTransportID else { return }
            Task {
                await model.cancelAudioRecordingIfNeeded(
                    for: root.contactID,
                    threadRootMessageID: threadRootTransportID
                )
            }
        }
    }

    private func toggleRecording() {
        switch mode {
        case .chat(let contact):
            Task { await model.toggleAudioRecording(to: contact.id) }
        case .thread(let root):
            guard let threadRootTransportID else { return }
            Task {
                await model.toggleAudioRecording(
                    to: root.contactID,
                    threadRootMessageID: threadRootTransportID
                )
            }
        }
    }
}

/// The mic's button wrapper: a real `Button` for every assistive technology, with the hold gesture
/// layered on top at high priority so a finger never triggers the button's own action.
private struct TaoIOSMicButton: ViewModifier {
    let isRecording: Bool
    let activate: () -> Void
    let cancel: () -> Void
    let hold: (CGSize) -> Void
    let release: (CGSize) -> Void

    func body(content: Content) -> some View {
        Button(action: activate) {
            content
        }
        .buttonStyle(.plain)
        .highPriorityGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in hold(value.translation) }
                .onEnded { value in release(value.translation) }
        )
        .accessibilityLabel(Text(isRecording
            ? String(localized: "Stop Recording", comment: "Composer mic button while recording")
            : String(localized: "Record Voice", comment: "Composer mic button")))
        .accessibilityHint(Text(String(
            localized: "Hold to record and send a voice message",
            comment: "Accessibility hint of the composer mic button"
        )))
        .accessibilityAddTraits(.isButton)
        .accessibilityInputLabels(["Record", "Voice message"])
        // §4.10: the custom action "is available **while recording**" — offering it on an idle mic
        // gave VoiceOver a rotor entry that did nothing (review round 1). `accessibilityActions`
        // takes the conditional without an `if` around the button itself, which would change the
        // mic's view identity mid-hold and tear the held control out from under the finger.
        .accessibilityActions {
            if isRecording {
                Button(String(
                    localized: "Cancel Recording",
                    comment: "Accessibility action while recording a voice message"
                )) {
                    cancel()
                }
            }
        }
        .accessibilityShowsLargeContentViewer {
            Label(
                String(localized: "Record Voice", comment: "Composer mic button"),
                systemImage: "mic.fill"
            )
        }
        .hoverEffect(.highlight)
    }
}

/// The recording bar's pulsing dot (§2.8), still under Reduce Motion — where it simply stays lit.
struct TaoIOSRecordingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                Circle().fill(TaoUIColor.recording)
            } else {
                TimelineView(.periodic(from: .now, by: 0.4)) { context in
                    Circle()
                        .fill(TaoUIColor.recording)
                        .opacity(Self.phase(context.date) ? 1 : 0.35)
                        .animation(.easeInOut(duration: 0.35), value: Self.phase(context.date))
                }
            }
        }
        .frame(width: TaoIOSComposerMetrics.recordingDot, height: TaoIOSComposerMetrics.recordingDot)
        .accessibilityHidden(true)
    }

    private static func phase(_ date: Date) -> Bool {
        Int(date.timeIntervalSinceReferenceDate * 2.5) % 2 == 0
    }
}

// MARK: - Camera capture (I-ATT-06, unchanged)

struct TaoIOSCameraCaptureView: UIViewControllerRepresentable {
    let capture: (UIImage) -> Void
    /// Given, the camera records videos too (docs/protocol.md "Video attachments"): the recording
    /// arrives as a copy the receiver owns. Nil keeps the camera photo-only.
    var captureVideo: ((URL) -> Void)?
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(capture: capture, captureVideo: captureVideo, dismiss: dismiss)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        if captureVideo != nil,
           let available = UIImagePickerController.availableMediaTypes(for: .camera),
           available.contains(UTType.movie.identifier) {
            picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
            picker.videoQuality = .typeHigh
        }
        picker.cameraCaptureMode = .photo
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let capture: (UIImage) -> Void
        let captureVideo: ((URL) -> Void)?
        let dismiss: DismissAction

        init(capture: @escaping (UIImage) -> Void, captureVideo: ((URL) -> Void)?, dismiss: DismissAction) {
            self.capture = capture
            self.captureVideo = captureVideo
            self.dismiss = dismiss
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let movie = info[.mediaURL] as? URL, let captureVideo {
                // The picker's own file may go with the picker, so the copy is ours.
                if let copy = try? TaoIOSPickedMovie.copy(movie) {
                    captureVideo(copy)
                }
            } else if let image = info[.originalImage] as? UIImage {
                capture(image)
            }
            dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            dismiss()
        }
    }
}

// MARK: - The UITextView bridge (I-COMP-02 PRESERVE)

/// The growing field. **Every** stability invariant of backlog #24/#30 is unchanged — text written
/// only when different, the height clamped in `sizeThatFits` *and* in the coordinator and applied
/// async with a 0.5 pt threshold, `isScrollEnabled` only past the clamp, the `FocusState` mirror,
/// `updateUIView` never resigning, the Dynamic Type font re-applied — and it takes exactly the four
/// behavioural edits of spec §4.10:
///
/// 1. `returnKeyType = .default`, and a software `"\n"` **inserts a newline** instead of sending;
/// 2. hardware `keyCommands` Return (send) / ⇧Return (newline) / Esc (cancel), with
///    `wantsPriorityOverSystemBehavior` and ignored while `markedTextRange != nil` (IME);
/// 3. `pasteImage` became the optional `stagePastedImage` — it stages instead of sending, and when
///    it is nil (thread composers) the paste falls back to the system's text behaviour;
/// 4. the line clamp is a parameter (5 iPhone / 8 iPad / 3 at accessibility sizes).
///
/// The only other change is its binding, which now reads and writes the model's per-chat composer
/// state (G-05) instead of one global draft.
struct TaoIOSComposerTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    var isFocused: FocusState<Bool>.Binding
    /// Edit 4.
    var lineClamp: Int
    /// Edit 3 — nil in a thread composer.
    var stagePastedImage: ((UIImage) -> Void)?
    var stagePastedItems: (([NSItemProvider]) -> Void)?
    var send: () -> Void
    /// Edit 2 — Esc; nil means the key is not ours. (⇧Return needs no closure: the text view
    /// inserts the newline itself.)
    var cancel: (() -> Void)?

    func makeUIView(context: Context) -> TaoIOSImagePastingTextView {
        let textView = TaoIOSImagePastingTextView()
        textView.backgroundColor = .clear
        textView.delegate = context.coordinator
        textView.font = UIFont.preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.isScrollEnabled = false
        // Edit 1: the Return key is a newline key on iOS now (§4.10 "iPhone software keyboard").
        textView.returnKeyType = .default
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.defaultLow, for: .vertical)
        textView.stagePastedImage = stagePastedImage
        textView.stagePastedItems = stagePastedItems
        textView.onHardwareReturn = send
        textView.onHardwareEscape = cancel
        DispatchQueue.main.async {
            context.coordinator.updateHeight(for: textView)
        }
        return textView
    }

    func updateUIView(_ uiView: TaoIOSImagePastingTextView, context: Context) {
        context.coordinator.parent = self
        uiView.stagePastedImage = stagePastedImage
        uiView.stagePastedItems = stagePastedItems
        uiView.onHardwareReturn = send
        uiView.onHardwareEscape = cancel
        uiView.font = UIFont.preferredFont(forTextStyle: .body)
        if uiView.text != text {
            uiView.text = text
        }

        if isFocused.wrappedValue, !uiView.isFirstResponder {
            uiView.becomeFirstResponder()
        }

        DispatchQueue.main.async {
            context.coordinator.updateHeight(for: uiView)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TaoIOSImagePastingTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 240
        let fittingSize = uiView.sizeThatFits(
            CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        )
        let lineHeight = uiView.font?.lineHeight ?? 20
        let minHeight = ceil(lineHeight)
        let maxHeight = ceil(lineHeight * CGFloat(lineClamp))
        return CGSize(width: width, height: min(max(fittingSize.height, minHeight), maxHeight))
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: TaoIOSComposerTextView

        init(parent: TaoIOSComposerTextView) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            updateHeight(for: textView)
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            parent.isFocused.wrappedValue = true
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            parent.isFocused.wrappedValue = false
        }

        // Edit 1: a software Return inserts a newline — the convention of Messages, WhatsApp,
        // Telegram and Signal (I-COMP-03 **Changed**); the Send button is the send path.
        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText replacement: String
        ) -> Bool {
            true
        }

        func updateHeight(for textView: UITextView) {
            let width = max(textView.bounds.width, 1)
            let fittingSize = textView.sizeThatFits(
                CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            )
            let lineHeight = textView.font?.lineHeight ?? 20
            let minHeight = ceil(lineHeight)
            let maxHeight = ceil(lineHeight * CGFloat(parent.lineClamp))
            let contentHeight = ceil(fittingSize.height)
            let nextHeight = min(max(contentHeight, minHeight), maxHeight)
            if abs(parent.height - nextHeight) > 0.5 {
                parent.height = nextHeight
            }
            textView.isScrollEnabled = contentHeight > maxHeight
            if textView.isScrollEnabled {
                textView.scrollRangeToVisible(textView.selectedRange)
            }
        }
    }
}

final class TaoIOSImagePastingTextView: UITextView {
    /// Edit 3: staging, not sending — and nil in a thread composer, where images are ignored.
    var stagePastedImage: ((UIImage) -> Void)?
    var stagePastedItems: (([NSItemProvider]) -> Void)?
    /// These are asked for by type, which unlike reading the clipboard shows no paste banner.
    private static let movieTypes = [UTType.movie, .mpeg4Movie, .quickTimeMovie, .video].map(\.identifier)
    /// Edit 2: hardware Return / Esc.
    var onHardwareReturn: (() -> Void)?
    var onHardwareEscape: (() -> Void)?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        // Edit 3: with no staging closure this is an ordinary text view again, so the system decides
        // what Paste means and an image on the pasteboard is simply not offered.
        if action == #selector(paste(_:)), stagePastedImage != nil,
           UIPasteboard.general.hasImages || UIPasteboard.general.contains(pasteboardTypes: Self.movieTypes) {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        let pasteboard = UIPasteboard.general
        let media = pasteboard.itemProviders.filter { provider in
            provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
                || provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
        }
        if let stagePastedItems, let first = media.first {
            // Spreadsheet cells carry a picture of themselves after their text, and stay text.
            let textWins = TaoPasteRules.textWinsOverImage(
                typeIdentifiers: first.registeredTypeIdentifiers, text: { _ in pasteboard.string }
            )
            if !textWins {
                stagePastedItems(media)
                return
            }
        } else if let stagePastedImage, pasteboard.hasImages, let image = pasteboard.images?.first ?? pasteboard.image {
            stagePastedImage(image)
            return
        }
        super.paste(sender)
    }

    /// Edit 2 (spec §4.10 "Hardware keyboard", §5.2.2). `wantsPriorityOverSystemBehavior` is what
    /// takes Return away from the text view's own insertion — which is exactly why the IME guard
    /// cannot live in the handlers: a command that has already won the key cannot hand it back, and
    /// inserting a newline there would *destroy* the marked (composing) segment instead of letting
    /// Return confirm the candidate (review round 1). The guard is therefore **structural**: while an
    /// input method is composing this view publishes no commands at all, so Return and Esc reach the
    /// candidate window untouched. UIKit re-reads `keyCommands` for every key event, so the state is
    /// always current.
    ///
    /// Esc is likewise offered only when there is something for it to do (an edit to cancel, or a
    /// thread to close); with no handler the key passes through to the system, as the composer's own
    /// `escapeHandler` intends.
    override var keyCommands: [UIKeyCommand]? {
        guard markedTextRange == nil else { return nil }
        let send = UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(taoHardwareReturn(_:)))
        send.wantsPriorityOverSystemBehavior = true
        let newline = UIKeyCommand(input: "\r", modifierFlags: .shift, action: #selector(taoHardwareShiftReturn(_:)))
        newline.wantsPriorityOverSystemBehavior = true
        guard onHardwareEscape != nil else { return [send, newline] }
        let escape = UIKeyCommand(
            input: UIKeyCommand.inputEscape,
            modifierFlags: [],
            action: #selector(taoHardwareEscape(_:))
        )
        escape.wantsPriorityOverSystemBehavior = true
        return [send, newline, escape]
    }

    @objc private func taoHardwareReturn(_ sender: UIKeyCommand) {
        onHardwareReturn?()
    }

    @objc private func taoHardwareShiftReturn(_ sender: UIKeyCommand) {
        insertText("\n")
    }

    @objc private func taoHardwareEscape(_ sender: UIKeyCommand) {
        onHardwareEscape?()
    }
}
