//
//  TaoIOSWalkieTalkie.swift
//  TaoSiOS
//
//  The Walkie-Talkie full-screen cover (design-spec §4.19, I-AUD-03/04).
//  Split out of TaoIOSContentView.swift (mechanical split, redesign step 0a-3).
//
//  Step I5 restyled it and applied G-26 to it: the ensō watermark, the 88 pt avatar, the status line
//  that carries the elapsed timer and — for the first time — the errors that used to be invisible
//  here ("Microphone access denied." with **Open Settings**, "Recording failed: …"), slide-away
//  cancel, the too-short discard and the race fix. The behaviour the inventory PRESERVEs is
//  unchanged: hold to record, release to send, the VoiceOver default action toggles, Close discards.
//
//  Since Nov 2026 it also shows what arrives while it is open as the call screen's tiles (§4.19
//  "Tiles"): pictures, files, links and cards, the newest on top, over a compact header and a
//  smaller button.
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

struct TaoIOSWalkieTalkieView: View {
    @Bindable var model: TaoIOSModel
    let contactID: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// How far the finger has slid away from the button while holding it (§4.19).
    @State private var slideDistance: CGFloat = 0
    @State private var isHeld = false
    /// Latched when a slide past the cancel distance cancelled **this** hold, and cleared only by the
    /// finger lifting — the composer's rule (`TaoIOSComposer.didCancelHold`) for the same gesture:
    /// without it the next `onChanged` of the same drag would start a second recording.
    @State private var didCancelHold = false
    @State private var lastGestureEnd = Date.distantPast
    @State private var pressCount = 0
    @State private var releaseCount = 0
    @State private var cancelCount = 0
    /// The tiles' layout (§4.19 "Tiles"): on from the first tile, but never while the button is held,
    /// so it does not shrink under the finger; once on, it stays for as long as the cover is open.
    @State private var showsTiles = false

    /// §4.19 numbers.
    private static let buttonSize: CGFloat = 198
    private static let avatarSize: CGFloat = 88
    private static let watermarkSize: CGFloat = 320
    private static let slideToCancelDistance: CGFloat = 100
    /// §4.19 "Tiles": the header's avatar and the button while the tiles are on screen.
    private static let compactAvatarSize: CGFloat = 44
    private static let compactButtonSize: CGFloat = 150
    private static let compactWatermarkSize: CGFloat = 240

    private var contact: TaoIOSContact? {
        model.contact(withID: contactID)
    }

    private var isRecording: Bool {
        model.isRecordingAudio(for: contactID)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            TaoUIColor.chatBackground
                .ignoresSafeArea()

            // One stack for both layouts: the status line and the button keep their place in it, so a
            // switch never resets the button's gesture.
            VStack(spacing: 0) {
                header

                if showsTiles {
                    TaoIOSWalkieTileList(model: model, artifacts: model.walkieArtifacts)
                        .frame(maxWidth: 520, maxHeight: .infinity)
                        .padding(.vertical, TaoUIMetrics.space[6])
                } else {
                    Spacer(minLength: TaoUIMetrics.space[6])
                }

                statusLine

                Spacer(minLength: TaoUIMetrics.space[6])
                    .frame(maxHeight: showsTiles ? TaoUIMetrics.space[6] : .infinity)

                recordButton
                    .padding(.bottom, showsTiles ? 0 : TaoUIMetrics.space[8])

                if !showsTiles {
                    Spacer(minLength: 0)
                }
            }
            // The cover's whole width, so the avatar, the hint and the 198 pt button stay centred
            // (§4.19). Without it this stack hugs its widest child and the `.topTrailing` alignment
            // the **close button** needs pushes the whole cover into the trailing edge — invisible on
            // an iPhone, where the stack is already screen-wide, and a third of the screen out of
            // place on an iPad (found in step F's matrix, `ipad-F-walkie-*`).
            .frame(maxWidth: .infinity)
            .padding(TaoUIMetrics.space[8])

            closeButton
        }
        .sensoryFeedback(.impact(weight: .heavy), trigger: pressCount)
        .sensoryFeedback(.impact(weight: .light), trigger: releaseCount)
        .sensoryFeedback(.warning, trigger: cancelCount)
        .onAppear {
            model.enterWalkieTalkie(contactID: contactID)
        }
        .onDisappear {
            model.leaveWalkieTalkie(contactID: contactID)
        }
        .onChange(of: model.walkieArtifacts.isEmpty) { updateShowsTiles() }
        .onChange(of: isRecording) { updateShowsTiles() }
        .onChange(of: isHeld) { updateShowsTiles() }
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: showsTiles)
        // The tiles open the media viewer, Quick Look and the share sheet over the cover.
        .taoIOSMediaHost(model: model, contactID: contactID)
        .taoIOSDemoStage(showsTiles
            ? "walkie \(contact?.displayName ?? contactID) tiles \(model.walkieArtifacts.count)"
            : "walkie \(contact?.displayName ?? contactID)")
    }

    private func updateShowsTiles() {
        guard !showsTiles, !model.walkieArtifacts.isEmpty, !isRecording, !isHeld else { return }
        showsTiles = true
    }

    // MARK: Pieces

    /// The 88 pt avatar over the name; with the tiles (§4.19 "Tiles") a 44 pt avatar beside it, on
    /// the close button's line.
    @ViewBuilder
    private var header: some View {
        if let contact {
            if showsTiles {
                HStack(spacing: TaoUIMetrics.space[4]) {
                    TaoIOSContactAvatar(
                        contact: contact,
                        size: Self.compactAvatarSize,
                        isOnline: model.isContactOnline(contact.id)
                    )
                    Text(contact.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                // Level with the close button, and clear of it.
                .padding(.top, -TaoUIMetrics.space[3])
                .padding(.trailing, 44 + TaoUIMetrics.space[6])
            } else {
                VStack(spacing: TaoUIMetrics.space[4]) {
                    TaoIOSContactAvatar(
                        contact: contact,
                        size: Self.avatarSize,
                        isOnline: model.isContactOnline(contact.id)
                    )
                    Text(contact.displayName)
                        .font(.title2)
                        .lineLimit(1)
                }
                .padding(.top, TaoUIMetrics.space[9])
            }
        }
    }

    /// The one place the walkie speaks: the hint, "Recording… 0:07", "Sending…", — new in I5 — the
    /// microphone and recording errors, with **Open Settings** where it helps (§4.19, G-17), and,
    /// while a reply is being read aloud or a voice note auto-plays, what is sounding with **Stop**
    /// (§4.19 "Stop").
    @ViewBuilder
    private var statusLine: some View {
        VStack(spacing: TaoUIMetrics.space[3]) {
            if isRecording {
                HStack(spacing: TaoUIMetrics.space[3]) {
                    Text(String(localized: "Recording…", comment: "Walkie-Talkie status while recording"))
                    if let startedAt = model.recordingStartedAt {
                        Text(timerInterval: startedAt...Date.distantFuture, countsDown: false)
                            .monospacedDigit()
                    }
                }
                .font(.headline)
                .foregroundStyle(TaoUIColor.recording)
            } else {
                // The output line observes the player itself, so its 10 Hz tick redraws that line
                // and not the cover (spec §7.1 rule 4); it falls back to the states below.
                TaoIOSWalkieOutputLine(model: model, playback: model.playback, contact: contact) {
                    idleStatus
                }
            }

            if isRecording, !model.isToggledRecording {
                Text(String(
                    localized: "‹ Slide away to cancel",
                    comment: "Walkie-Talkie hint while the button is held"
                ))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .opacity(slideCancelOpacity)
            }
        }
        .frame(maxWidth: 320)
        .accessibilityElement(children: .contain)
    }

    /// §4.19's states after "Recording…", in order: "Sending…", the errors, the hint.
    @ViewBuilder
    private var idleStatus: some View {
        if let notice = walkieNotice {
            // §4.19's third state, between the release and the hint: neutral, not an error.
            Text(notice)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        } else if let error = walkieError {
            Text(error)
                .font(.callout)
                .foregroundStyle(TaoUIColor.recording)
                .multilineTextAlignment(.center)

            if showsOpenSettings {
                Button(String(localized: "Open Settings", comment: "Toast and walkie action for a denied permission")) {
                    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                    UIApplication.shared.open(url)
                }
                .taoGlassButtonStyle()
            }
        } else {
            Text(String(
                localized: "Hold the button and speak.\nLet go to send.",
                comment: "Walkie-Talkie hint"
            ))
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
    }

    /// The catalogue lines §4.19 wants here — never a general status dump: the walkie shows the
    /// errors of *its own* recording (spec §4.21 class A "Errors of the walkie … show in the walkie
    /// status line") and the playback failure of its auto-play.
    private var walkieError: String? {
        switch model.statusKind {
        case .microphoneDenied, .voiceError: model.status
        case .startup, .sending, .other: nil
        }
    }

    /// §4.19's status-line progression is "hint → 'Recording… 0:07' → **'Sending…'** → errors". The
    /// third state is the model's own kept send line (§4.21 class H "Sending...", written by
    /// `sendVoiceMessage`), read the same way `walkieError` reads the catalogue's error lines; it
    /// gives way to the hint as soon as the send resolves (review round 1 — the state existed in the
    /// model and had nothing showing it).
    private var walkieNotice: String? {
        model.statusKind == .sending ? model.status : nil
    }

    private var showsOpenSettings: Bool {
        model.statusKind == .microphoneDenied
    }

    private var slideCancelOpacity: Double {
        guard slideDistance > 0 else { return 1 }
        let progress = min(slideDistance / Self.slideToCancelDistance, 1)
        return 1 - 0.75 * Double(progress)
    }

    private var closeButton: some View {
        Button {
            Task { await model.cancelWalkieTalkieRecordingIfNeeded(for: contactID) }
            dismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 16, weight: .semibold))
                .frame(width: TaoUIMetrics.minHitTarget, height: TaoUIMetrics.minHitTarget)
                .taoGlass(Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .padding(.top, TaoUIMetrics.space[6])
        .padding(.trailing, TaoUIMetrics.space[6])
        .accessibilityLabel("Close")
        .accessibilityShowsLargeContentViewer()
    }

    /// The 198 pt push-to-talk button of §4.19, over the 6 % ensō watermark — the one decorative
    /// brand moment inside the app (§2.9).
    private var recordButton: some View {
        ZStack {
            TaoIOSEnsoMark(size: watermarkSize)
                .foregroundStyle(TaoUIColor.incomingText.opacity(0.06))
                .accessibilityHidden(true)

            if isRecording {
                rings
            }

            buttonSurface

            Image(systemName: isRecording ? "stop.fill" : "mic.fill")
                .font(.system(size: 74 * buttonScale, weight: .bold))
                .foregroundStyle(.white)
                .allowsHitTesting(false)
        }
        .frame(width: watermarkSize, height: watermarkSize)
        .contentShape(Circle())
        .modifier(TaoIOSWalkieButtonGestures(
            isRecording: isRecording,
            activate: activate,
            cancel: cancelRecording,
            hold: holdChanged,
            release: released,
            contact: contact
        ))
    }

    private var buttonSize: CGFloat { showsTiles ? Self.compactButtonSize : Self.buttonSize }
    private var watermarkSize: CGFloat { showsTiles ? Self.compactWatermarkSize : Self.watermarkSize }
    /// The rings and the symbol follow the button's size.
    private var buttonScale: CGFloat { buttonSize / Self.buttonSize }

    /// iOS 26 tints the glass with `accentFill` and keeps it interactive; iOS 18 falls back to the
    /// solid accent circle with the shadow it has always had (§4.19, §2.6).
    @ViewBuilder
    private var buttonSurface: some View {
        if isRecording {
            Circle()
                .fill(TaoUIColor.recording)
                .frame(width: buttonSize, height: buttonSize)
                .shadow(color: TaoUIColor.recording.opacity(0.34), radius: 28, y: 14)
                .scaleEffect(reduceMotion ? 1 : 1.08)
                .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.72), value: isRecording)
        } else {
            Circle()
                .fill(TaoUIColor.accentFill)
                .frame(width: buttonSize, height: buttonSize)
                .shadow(color: TaoUIColor.accentFill.opacity(0.34), radius: 28, y: 14)
                .taoGlass(Circle(), interactive: true, tint: TaoUIColor.accentFill, shadow: false)
        }
    }

    /// Two pulsing rings while recording; static under Reduce Motion (§2.8).
    @ViewBuilder
    private var rings: some View {
        if reduceMotion {
            ringPair(scale: 1.06, outerScale: 1.12)
        } else {
            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                let up = Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
                ringPair(scale: up ? 1.10 : 1.02, outerScale: up ? 1.18 : 1.08)
                    .animation(.easeInOut(duration: 0.45), value: up)
            }
        }
    }

    private func ringPair(scale: CGFloat, outerScale: CGFloat) -> some View {
        ZStack {
            Circle()
                .stroke(TaoUIColor.recording.opacity(0.18), lineWidth: 22 * buttonScale)
                .frame(width: 230 * buttonScale, height: 230 * buttonScale)
                .scaleEffect(scale)
            Circle()
                .stroke(TaoUIColor.recording.opacity(0.10), lineWidth: 18 * buttonScale)
                .frame(width: 276 * buttonScale, height: 276 * buttonScale)
                .scaleEffect(outerScale)
        }
        .accessibilityHidden(true)
    }

    // MARK: Actions

    private func holdChanged(_ translation: CGSize) {
        guard !model.isToggledRecording else { return }
        guard !didCancelHold else { return }
        if !isHeld {
            isHeld = true
            slideDistance = 0
            pressCount += 1
            model.beginAudioRecording(to: contactID)
        }
        let distance = hypot(translation.width, translation.height)
        if abs(distance - slideDistance) > 1 {
            slideDistance = distance
        }
        if distance >= Self.slideToCancelDistance {
            didCancelHold = true
            cancelRecording()
        }
    }

    private func released(_ translation: CGSize) {
        lastGestureEnd = Date()
        let cancelledDuringHold = didCancelHold
        didCancelHold = false
        guard isHeld else { return }
        isHeld = false
        slideDistance = 0
        // A hold the slide already cancelled sends nothing, even if the finger came back.
        guard !cancelledDuringHold, isRecording else { return }
        if hypot(translation.width, translation.height) >= Self.slideToCancelDistance {
            cancelRecording()
            return
        }
        releaseCount += 1
        Task { await model.endAudioRecording(to: contactID) }
    }

    /// The Button's action: VoiceOver's double-tap, Switch Control, Voice Control — none of which
    /// can hold, so they toggle (I-AUD-03 PRESERVE "the VoiceOver default action toggles").
    private func activate() {
        guard !isHeld, Date().timeIntervalSince(lastGestureEnd) > 0.4 else { return }
        Task { await model.toggleWalkieTalkieRecording(to: contactID) }
    }

    private func cancelRecording() {
        guard isRecording else { return }
        isHeld = false
        slideDistance = 0
        cancelCount += 1
        Task { await model.cancelWalkieTalkieRecordingIfNeeded(for: contactID) }
    }
}

/// What arrived while the walkie is open (§4.19 "Tiles"): the call screen's tiles, the newest message
/// on top, each message's tiles in its own order; a new one scrolls the list back up to it. The model
/// keeps the last `TaoWalkieTiles.messageLimit` messages.
private struct TaoIOSWalkieTileList: View {
    let model: TaoIOSModel
    let artifacts: [TaoCallArtifact]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tileCount: Int {
        artifacts.reduce(0) { $0 + $1.tiles.count + $1.hiddenTileCount }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: TaoUIMetrics.space[6]) {
                    ForEach(artifacts) { artifact in
                        VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
                            ForEach(artifact.tiles) { tile in
                                TaoIOSCallTileView(model: model, artifact: artifact, tile: tile)
                            }
                            if artifact.hiddenTileCount > 0 {
                                Text(TaoCallAgentStrings.more(artifact.hiddenTileCount))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .id(artifact.id)
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }
                }
                .padding(.vertical, TaoUIMetrics.space[1])
                .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: artifacts.map(\.id))
            }
            .scrollIndicators(.hidden)
            .onChange(of: artifacts.first?.id) {
                guard let newest = artifacts.first?.id else { return }
                if reduceMotion {
                    proxy.scrollTo(newest, anchor: .top)
                } else {
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(newest, anchor: .top) }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(TaoWalkieTiles.sharedCount(tileCount)))
    }
}

/// What the cover is saying, and the way to make it stop (§4.19 "Stop"). A reply that arrives while
/// the cover is up is read aloud, a voice note auto-plays — and until this line there was nothing on
/// the cover to interrupt either; Close did not even end the sentence. While one of them sounds the
/// status line names it ("Reading Mom's reply…", "Playing Mom's voice message… 0:04") with a **Stop**
/// button; otherwise it shows `fallback`, the cover's ordinary states.
///
/// It observes the player itself, like a voice row: the 10 Hz elapsed-time tick redraws this line
/// alone (spec §7.1 rule 4).
private struct TaoIOSWalkieOutputLine<Fallback: View>: View {
    @Bindable var model: TaoIOSModel
    @ObservedObject var playback: TaoIOSAudioPlaybackController
    let contact: TaoIOSContact?
    @ViewBuilder let fallback: () -> Fallback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isPlayingVoiceNote: Bool {
        playback.source == .autoPlay && playback.isPlaying
    }

    var body: some View {
        if model.isSpeaking || isPlayingVoiceNote {
            VStack(spacing: TaoUIMetrics.space[4]) {
                HStack(spacing: TaoUIMetrics.space[3]) {
                    Image(systemName: "waveform")
                        .symbolEffect(.variableColor.iterative, isActive: !reduceMotion)
                        .accessibilityHidden(true)
                    Text(title)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    if isPlayingVoiceNote, playback.duration > 0 {
                        Text(TaoUIDate.duration(playback.currentTime))
                            .monospacedDigit()
                            .accessibilityHidden(true)
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)

                Button {
                    model.stopWalkieTalkieOutput()
                } label: {
                    Label(
                        String(localized: "Stop", comment: "Walkie-Talkie button that stops the reply being read aloud or the voice note playing"),
                        systemImage: "stop.fill"
                    )
                }
                .taoGlassButtonStyle()
                .accessibilityHint(Text(String(
                    localized: "Stops the reply that is playing",
                    comment: "Accessibility hint of the Walkie-Talkie Stop button"
                )))
            }
        } else {
            fallback()
        }
    }

    private var title: String {
        let name = contact?.displayName
        if isPlayingVoiceNote {
            if let name {
                return String(
                    localized: "Playing \(name)’s voice message…",
                    comment: "Walkie-Talkie status while an incoming voice message auto-plays"
                )
            }
            return String(localized: "Playing a voice message…", comment: "Walkie-Talkie status while an incoming voice message auto-plays")
        }
        if let name {
            return String(
                localized: "Reading \(name)’s reply…",
                comment: "Walkie-Talkie status while an incoming text reply is read aloud"
            )
        }
        return String(localized: "Reading the reply…", comment: "Walkie-Talkie status while an incoming text reply is read aloud")
    }
}

/// The walkie button's wrapper: a real `Button` for the assistive technologies, with the hold gesture
/// at high priority so a finger never triggers the button's own action. The labels and the hint are
/// the kept ones (I-AUD-03 PRESERVE).
private struct TaoIOSWalkieButtonGestures: ViewModifier {
    let isRecording: Bool
    let activate: () -> Void
    let cancel: () -> Void
    let hold: (CGSize) -> Void
    let release: (CGSize) -> Void
    let contact: TaoIOSContact?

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
        .accessibilityLabel(isRecording ? "Stop Recording" : "Record Audio")
        .accessibilityHint(contact.map { "Hold to send an audio message to \($0.displayName)" }
            ?? "Hold to send an audio message")
        .accessibilityAddTraits(.isButton)
        // Available **while recording** only (§4.10's wording, applied to the walkie's own button
        // by G-26): on an idle button the action was a no-op rotor entry. The conditional lives
        // inside `accessibilityActions` so the button's view identity never changes mid-hold.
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
    }
}
