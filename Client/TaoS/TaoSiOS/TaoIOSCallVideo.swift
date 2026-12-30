//
//  TaoIOSCallVideo.swift
//  TaoSiOS
//
//  A video call on the iPhone and iPad (docs/client-ui.md §4.19.2): the full-screen pictures with
//  their controls, picture in picture, where the sound goes, and when the camera is held — in the
//  background without picture in picture, behind the app lock, on a locked phone. The camera and the
//  room are the engine's (`TaoCallVideo.swift`).
//

import AVFoundation
import AVKit
import SwiftUI
import UIKit

// MARK: - Where the sound goes

/// The call's loudspeaker. A picture moves the sound from the earpiece to the speaker, never away from
/// a headset, and its end does not move it back (docs/client.md "Video calls").
@MainActor
@Observable
final class TaoIOSCallAudioRoute {
    private(set) var isSpeakerOn = false
    @ObservationIgnored private var hasPicture = false
    @ObservationIgnored private var observer: NSObjectProtocol?

    /// Only the phone's own earpiece or speaker plays the call: no headset, car or hearing aid.
    nonisolated static func isBuiltIn(_ outputs: [AVAudioSession.Port]) -> Bool {
        outputs.allSatisfy { $0 == .builtInReceiver || $0 == .builtInSpeaker }
    }

    nonisolated static func mode(hasPicture: Bool) -> AVAudioSession.Mode { hasPicture ? .videoChat : .voiceChat }

    var mode: AVAudioSession.Mode { Self.mode(hasPicture: hasPicture) }

    private var outputs: [AVAudioSession.Port] { AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType) }

    func setSpeaker(_ on: Bool) {
        isSpeakerOn = on
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
    }

    /// `configure` sets the session's mode, which picks a route of its own; the choice goes on top.
    func pictureChanged(_ hasPicture: Bool, configure: () -> Void) {
        guard hasPicture != self.hasPicture else { return }
        self.hasPicture = hasPicture
        let isBuiltIn = Self.isBuiltIn(outputs)
        configure()
        if hasPicture, isBuiltIn { isSpeakerOn = true }
        if isBuiltIn { setSpeaker(isSpeakerOn) }
    }

    /// CallKit activated the session: a choice made while it was not active takes effect.
    func sessionActivated() {
        if isSpeakerOn, Self.isBuiltIn(outputs) { setSpeaker(true) }
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let isOn = self.outputs.contains(.builtInSpeaker)
                if self.isSpeakerOn != isOn { self.isSpeakerOn = isOn }
            }
        }
    }

    /// Every call starts on the earpiece.
    func callEnded() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        hasPicture = false
        if isSpeakerOn { setSpeaker(false) }
    }
}

// MARK: - When the camera is held

/// Holds the camera while nobody can see the call: in the background without picture in picture (or
/// where the system gives no camera there), on a locked phone, and behind the app lock. One for the
/// phone, over the engine of every account: which of them has the next call is not known.
@MainActor
final class TaoIOSCallCameraGuard {
    private struct Watched { weak var engine: TaoCallEngine? }
    private var watched: [Watched] = []
    private var engines: [TaoCallEngine] { watched.compactMap(\.engine) }
    private let picture: TaoIOSCallPictureInPicture
    private var isInBackground = false
    private var isDeviceLocked = false
    private var observers: [NSObjectProtocol] = []
    private var check: Task<Void, Never>?

    private let isAppLocked: @MainActor () -> Bool

    init(picture: TaoIOSCallPictureInPicture, isAppLocked: @escaping @MainActor () -> Bool = { TaoIOSAppLock.shared.isLocked }) {
        self.isAppLocked = isAppLocked
        self.picture = picture
        observe(UIApplication.didEnterBackgroundNotification) { $0.backgroundChanged(true) }
        observe(UIApplication.willEnterForegroundNotification) { $0.backgroundChanged(false) }
        observe(UIApplication.protectedDataWillBecomeUnavailableNotification) { $0.deviceLocked(true) }
        observe(UIApplication.protectedDataDidBecomeAvailableNotification) { $0.deviceLocked(false) }
        picture.onActiveChange = { [weak self] in self?.refresh() }
        watchAppLock()
    }

    func watch(_ engine: TaoCallEngine) {
        watched.removeAll { $0.engine == nil || $0.engine === engine }
        watched.append(Watched(engine: engine))
        engine.pauseCamera(isAppLocked(), for: .appLock)
        refresh()
    }

    /// The rule itself.
    nonisolated static func holdsInBackground(isInBackground: Bool, isDeviceLocked: Bool,
                                              hasPictureInPicture: Bool, cameraRunsThere: Bool) -> Bool {
        isInBackground && (isDeviceLocked || !hasPictureInPicture || !cameraRunsThere)
    }

    private func observe(_ name: Notification.Name, _ work: @escaping @MainActor (TaoIOSCallCameraGuard) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                if let self { work(self) }
            }
        })
    }

    private func backgroundChanged(_ isInBackground: Bool) {
        self.isInBackground = isInBackground
        check?.cancel()
        guard isInBackground, engines.contains(where: \.cameraRunsInBackground), !picture.isActive else {
            refresh()
            return
        }
        // Picture in picture comes up while the app leaves; without it the camera is held.
        check = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { self?.refresh() }
        }
    }

    private func deviceLocked(_ isLocked: Bool) {
        isDeviceLocked = isLocked
        refresh()
    }

    private func refresh() {
        for engine in engines {
            engine.pauseCamera(Self.holdsInBackground(isInBackground: isInBackground, isDeviceLocked: isDeviceLocked,
                                                      hasPictureInPicture: picture.isActive,
                                                      cameraRunsThere: engine.cameraRunsInBackground), for: .background)
        }
    }

    private func watchAppLock() {
        let isLocked = withObservationTracking {
            isAppLocked()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.watchAppLock() }
        }
        for engine in engines { engine.pauseCamera(isLocked, for: .appLock) }
    }
}

// MARK: - Picture in picture

/// The peer's picture over other apps, or its avatar while there is none; never the own one. It starts
/// by itself when the person leaves the app during a video call.
@MainActor
final class TaoIOSCallPictureInPicture: NSObject, AVPictureInPictureControllerDelegate {
    private var controller: AVPictureInPictureController?
    private var content: AVPictureInPictureVideoCallViewController?
    private weak var source: UIView?
    private(set) var isActive = false
    var onActiveChange: () -> Void = {}

    /// `source` is the call screen's own surface, which the window grows out of.
    func attach(to source: UIView, model: TaoIOSModel) {
        guard AVPictureInPictureController.isPictureInPictureSupported(), self.source !== source else { return }
        detach()
        let content = AVPictureInPictureVideoCallViewController()
        content.preferredContentSize = CGSize(width: 9, height: 16)
        let host = UIHostingController(rootView: TaoIOSCallPictureContent(model: model) { [weak content] size in
            content?.preferredContentSize = size
        })
        host.view.backgroundColor = .black
        host.view.translatesAutoresizingMaskIntoConstraints = false
        content.addChild(host)
        content.view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: content.view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: content.view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: content.view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: content.view.bottomAnchor),
        ])
        host.didMove(toParent: content)
        let controller = AVPictureInPictureController(contentSource: .init(
            activeVideoCallSourceView: source, contentViewController: content
        ))
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.delegate = self
        self.controller = controller
        self.content = content
        self.source = source
    }

    /// The call screen went away: the call ended, or has no pictures any more.
    func detach(from source: UIView? = nil) {
        if let source, source !== self.source { return }
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        if isActive { controller?.stopPictureInPicture() }
        controller?.delegate = nil
        controller = nil
        content = nil
        self.source = nil
        change(false)
    }

    private func change(_ isActive: Bool) {
        guard isActive != self.isActive else { return }
        self.isActive = isActive
        onActiveChange()
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { change(true) }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: any Error) {
        MainActor.assumeIsolated { change(false) }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { change(false) }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        // The call screen is still where it was.
        completionHandler(true)
    }
}

/// What the small window shows.
private struct TaoIOSCallPictureContent: View {
    let model: TaoIOSModel
    let onSize: (CGSize) -> Void

    var body: some View {
        ZStack {
            Color.black
            if let session = model.calls.session {
                if let track = model.calls.peerPicture, session.peerCamera == .on {
                    TaoCallPicture(track: track, usesSampleBuffers: true)
                        .blur(radius: session.isPeerPicturePaused ? 12 : 0)
                } else {
                    TaoIOSCallAvatar(model: model, session: session, size: 72)
                }
            }
        }
        .ignoresSafeArea()
        .onChange(of: model.calls.peerPictureSize, initial: true) { _, size in
            if let size { onSize(size) }
        }
    }
}

/// The surface under the pictures that picture in picture starts from.
private struct TaoIOSCallPictureSource: UIViewRepresentable {
    let model: TaoIOSModel

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        TaoIOSCallCenter.shared.picture.attach(to: view, model: model)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}

    static func dismantleUIView(_ view: UIView, coordinator: ()) {
        TaoIOSCallCenter.shared.picture.detach(from: view)
    }
}

// MARK: - The screen

struct TaoIOSCallAvatar: View {
    let model: TaoIOSModel
    let session: TaoCallSession
    let size: CGFloat

    var body: some View {
        if let contact = model.contacts.first(where: { $0.accountID == session.peerAccountID }) {
            TaoIOSContactAvatar(contact: contact, size: size, accessibilityHidden: true)
        } else {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: size * 0.92))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }
}

/// The call screen while there are pictures: they fill it, the name and the controls stand over them
/// and fade while the call goes on.
struct TaoIOSCallVideoScreen<Status: View, Notice: View>: View {
    let model: TaoIOSModel
    let session: TaoCallSession
    @ViewBuilder let status: () -> Status
    /// Why somebody cannot be heard (§4.19.1).
    @ViewBuilder let microphoneNotice: () -> Notice

    @State private var showsControls = true
    @State private var topHeight: CGFloat = 0
    @State private var bottomHeight: CGFloat = 0
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var engine: TaoCallEngine { model.calls }
    private var center: TaoIOSCallCenter { .shared }

    var body: some View {
        ZStack {
            TaoIOSCallPictureSource(model: model).ignoresSafeArea()
            GeometryReader { geometry in
                let safe = geometry.safeAreaInsets
                TaoCallVideoStage(
                    engine: engine, session: session,
                    insets: EdgeInsets(top: safe.top + topHeight, leading: safe.leading,
                                       bottom: safe.bottom + bottomHeight, trailing: safe.trailing),
                    hiddenInsets: safe, isDrawing: scenePhase != .background, showsControls: $showsControls
                ) {
                    TaoIOSCallAvatar(model: model, session: session, size: 120)
                }
                .ignoresSafeArea()
            }
            VStack(spacing: 10) {
                if showsControls { header.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topHeight = $0 } }
                TaoCallVideoNoticeLine(session: session)
                Spacer(minLength: 0)
                microphoneNotice()
                    .padding(10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .opacity(session.microphoneNotice == nil ? 0 : 1)
                    .accessibilityHidden(session.microphoneNotice == nil)
                if showsControls { controls.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomHeight = $0 } }
            }
            .padding(.horizontal, 12)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: showsControls)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: session.videoNotice)
        .taoCallControlsFade(session: session, isShown: $showsControls)
        .environment(\.colorScheme, .dark)
        .statusBarHidden(!showsControls)
        .persistentSystemOverlays(showsControls ? .automatic : .hidden)
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        VStack(spacing: 2) {
            Text(session.peerName)
                .font(.headline)
                .lineLimit(1)
            status()
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .padding(.top, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var controls: some View {
        // The narrowest phone, or one with a larger display zoom, gets the small row.
        ViewThatFits(in: .horizontal) {
            controls(size: 56, spacing: 12)
            controls(size: 46, spacing: 8)
        }
    }

    private func controls(size: CGFloat, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            if engine.offersCamera {
                TaoIOSCallCameraButton(engine: engine, session: session, size: size)
                if session.camera == .on {
                    button("arrow.triangle.2.circlepath.camera.fill", isOn: false, size: size, label: TaoCallVideoStrings.switchCamera) {
                        Task { await engine.switchCamera() }
                    }
                }
            }
            button(session.isMuted ? "mic.slash.fill" : "mic.fill", isOn: session.isMuted, size: size,
                   label: session.isMuted
                       ? String(localized: "Unmute", comment: "Call button: turn the microphone back on")
                       : String(localized: "Mute", comment: "Call button: turn the microphone off")) {
                center.setMuted(!session.isMuted)
            }
            button(center.audio.isSpeakerOn ? "speaker.wave.3.fill" : "speaker.fill", isOn: center.audio.isSpeakerOn, size: size,
                   label: String(localized: "Speaker", comment: "Call button: play the call through the loudspeaker")) {
                center.audio.setSpeaker(!center.audio.isSpeakerOn)
            }
            TaoIOSCallRoundButton(symbol: "phone.down.fill", fill: .red, size: size,
                                  label: String(localized: "Hang Up", comment: "Call button: end the call")) {
                center.hangUp()
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.bottom, 12)
    }

    private func button(_ symbol: String, isOn: Bool, size: CGFloat, label: String, action: @escaping () -> Void) -> some View {
        TaoIOSCallRoundButton(symbol: symbol, fill: isOn ? .white : Color.white.opacity(0.2), foreground: isOn ? .black : .white,
                              size: size, label: label, action: action)
    }
}

/// Turns the own camera on and off: the only thing on the call screen that starts one.
struct TaoIOSCallCameraButton: View {
    let engine: TaoCallEngine
    let session: TaoCallSession
    let size: CGFloat

    private var isOn: Bool { session.camera != .off }

    var body: some View {
        TaoIOSCallRoundButton(symbol: isOn ? "video.fill" : "video.slash.fill",
                              fill: isOn ? .white : Color.secondary.opacity(0.35), foreground: isOn ? .black : .primary, size: size,
                              label: isOn ? TaoCallVideoStrings.cameraOff : TaoCallVideoStrings.cameraOn) {
            Task { await engine.setCameraOn(!isOn) }
        }
        .opacity(session.camera == .starting ? 0.6 : 1)
    }
}

struct TaoIOSCallRoundButton: View {
    let symbol: String
    let fill: Color
    var foreground: Color = .white
    var size: CGFloat = 72
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.36, weight: .semibold))
                .foregroundStyle(foreground)
                .frame(width: size, height: size)
                .background(fill, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
    }
}

// MARK: - Self-test

#if DEBUG
/// The iPhone's half of the Mac's TaoCallVideoTests, for `-TaoSSelfTest`.
@MainActor
enum TaoIOSCallVideoSelfTest {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    @Observable final class Lock { var isLocked = false }

    static func run(_ model: TaoIOSModel) async throws {
        func expect(_ condition: Bool, _ message: String) throws {
            if !condition { throw Failure(errorDescription: message) }
        }
        let engine = model.calls
        let saved = (account: model.account, supportsCalls: model.supportsCalls, video: engine.serverSupportsVideo,
                     session: engine.session, devices: engine.devices)
        let devices = TaoSyntheticCallDevices()
        engine.devices = devices
        defer {
            engine.debugSetCallAccount(nil)
            engine.dismissEnded()
            model.debugSetAccount(saved.account)
            model.supportsCalls = saved.supportsCalls
            engine.serverSupportsVideo = saved.video
            engine.devices = saved.devices
            engine.debugPresent(saved.session)
        }

        // The entry: a person, on a server with `calls-video`.
        let person = TaoIOSContact(accountID: "anna", displayName: "Anna", encryptionPublicKey: "e", kind: .person, signingPublicKey: "s")
        let bot = TaoIOSContact(accountID: "wika", displayName: "Wika", encryptionPublicKey: "e", kind: .bot, signingPublicKey: "s",
                                acceptsCalls: true)
        model.supportsCalls = true
        engine.serverSupportsVideo = false
        try expect(model.canCall(person) && !model.canVideoCall(person), "a server without calls-video offers video")
        engine.serverSupportsVideo = true
        try expect(model.canVideoCall(person), "no video call to a person")
        try expect(!model.canVideoCall(bot), "a video call to a bot")

        // The account goes: the call goes with it, and nothing opened a camera.
        let account = TaoAccount.generate()
        model.debugSetAccount(account)
        var session = TaoCallSession(id: "call-1", uuid: UUID(), peerAccountID: "anna", peerName: "Anna", isOutgoing: true,
                                     phase: .talking, talkingSince: Date(), key: "k")
        session.callerVideo = true
        session.calleeVideo = true
        engine.debugPresent(session)
        engine.debugSetCallAccount(account.accountID)
        try expect(engine.offersCamera, "no camera button where both can do video")
        model.debugSetAccount(TaoAccount.generate())
        try expect(engine.session?.phase == .ended, "the call outlived its account")
        try expect(devices.cameraRequests == 0 && devices.tracks.isEmpty, "a camera was opened without a tap")

        // docs/client.md "Several accounts": the lock and the background hold the camera of whichever
        // account has the call.
        let lock = Lock(), others = [TaoCallEngine(), TaoCallEngine()]
        let cameraGuard = TaoIOSCallCameraGuard(picture: TaoIOSCallPictureInPicture()) { lock.isLocked }
        cameraGuard.watch(others[0])
        lock.isLocked = true
        cameraGuard.watch(others[1])
        for _ in 0..<50 where !others.allSatisfy({ $0.video.pauses == [.appLock] }) { try? await Task.sleep(for: .milliseconds(10)) }
        try expect(others.allSatisfy { $0.video.pauses == [.appLock] }, "the app lock left an account's camera on")
        lock.isLocked = false
        for _ in 0..<50 where !others.allSatisfy({ $0.video.pauses.isEmpty }) { try? await Task.sleep(for: .milliseconds(10)) }
        try expect(others.allSatisfy { $0.video.pauses.isEmpty }, "an unlocked app holds a camera")

        // The background, and where the sound goes.
        typealias Guard = TaoIOSCallCameraGuard
        try expect(!Guard.holdsInBackground(isInBackground: false, isDeviceLocked: false, hasPictureInPicture: false, cameraRunsThere: false),
                   "held in front")
        try expect(!Guard.holdsInBackground(isInBackground: true, isDeviceLocked: false, hasPictureInPicture: true, cameraRunsThere: true),
                   "held in picture in picture")
        for (locked, picture, runs) in [(false, false, true), (false, true, false), (true, true, true)] {
            try expect(Guard.holdsInBackground(isInBackground: true, isDeviceLocked: locked, hasPictureInPicture: picture, cameraRunsThere: runs),
                       "a camera nobody sees runs on")
        }
        try expect(TaoIOSCallAudioRoute.isBuiltIn([.builtInReceiver]) && !TaoIOSCallAudioRoute.isBuiltIn([.bluetoothHFP])
                   && !TaoIOSCallAudioRoute.isBuiltIn([.headphones]), "a picture takes the sound from a headset")
        try expect(TaoIOSCallAudioRoute.mode(hasPicture: true) == .videoChat && TaoIOSCallAudioRoute.mode(hasPicture: false) == .voiceChat,
                   "the audio mode")
    }
}
#endif
