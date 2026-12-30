//
//  TaoCallVideo.swift
//  TaoS
//
//  The pictures of a call (docs/protocol.md "Video", docs/client.md "Video calls"), shared by the Mac
//  and the iPhone: this device's camera and its one owner (`TaoCallCamera`), the turn of a voice call
//  into a video call, which tracks of the room are taken, and the wait for a peer that joins again.
//
//  A camera starts only from `TaoCallEngine.call(video: true)`, `answer(withCamera: true)` and
//  `setCameraOn(true)`, each of them a tap of the person. Nothing the broker, the room or the peer says
//  leads there.
//

@preconcurrency import AVFoundation
import Foundation
import LiveKit

// MARK: - What the call screen knows

/// This device's own camera in the call.
enum TaoCallCameraState: Equatable, Sendable {
    case off, starting, on
}

/// The other side's camera as the room shows it.
enum TaoCallPeerCamera: Equatable, Sendable {
    /// It never turned one on, or took it back.
    case none
    /// Turned off for now: its avatar shows.
    case off
    case on
}

/// A line over the pictures for a few seconds.
enum TaoCallVideoNotice: Equatable, Sendable {
    case peerStarted, peerUnsupported, failed

    func text(peerName: String) -> String {
        switch self {
        case .peerStarted:
            String(localized: "\(peerName) turned the camera on.", comment: "peer_started_video")
        case .peerUnsupported:
            String(localized: "\(peerName)'s app can't do video. The call goes on with voice.", comment: "video_peer_unsupported")
        case .failed:
            String(localized: "Couldn't turn the video on. The call goes on with voice.", comment: "video_failed")
        }
    }
}

/// The camera permission is off.
enum TaoCallCameraAlert: Equatable, Sendable {
    /// Nothing was placed: the alert offers a voice call instead.
    case placing(accountID: String)
    case inCall
}

/// Why the camera is held although the person has it on.
enum TaoCallCameraPause: Hashable, Sendable {
    /// The app is in the background and the system does not let the camera run there.
    case background
    case appLock
    /// No call screen is on show: a camera nobody sees the controls of does not run.
    case noScreen
}

extension TaoCallSession {
    /// Either side may turn its camera on.
    var canVideo: Bool { callerVideo && calleeVideo }

    var isLive: Bool { phase == .calling || phase == .connecting || phase == .talking }

    /// Whether there is a camera button: in a call where both can do video, and in a video call this
    /// side placed, before the other side's answer is known.
    var offersCamera: Bool {
        guard isLive else { return false }
        return canVideo || camera != .off || (phase == .calling && isVideoInvite)
    }

    var hasPicture: Bool { camera != .off || peerCamera == .on }

    /// The call screen shows pictures instead of the big avatar.
    var showsVideo: Bool { isLive && (camera != .off || peerCamera != .none) }

    mutating func endVideo() {
        camera = .off
        isCameraPaused = false
        peerCamera = .none
        isPeerAway = false
        isPeerPicturePaused = false
        videoNotice = nil
    }
}

enum TaoCallVideoStrings {
    static var videoCall: String { String(localized: "Video call", comment: "video_call") }
    static var voiceCall: String { String(localized: "Voice call", comment: "voice_call") }
    static var answerWithVideo: String { String(localized: "Answer with video", comment: "answer_video") }
    static var cameraOn: String { String(localized: "Turn camera on", comment: "camera_on") }
    static var cameraOff: String { String(localized: "Turn camera off", comment: "camera_off") }
    static var switchCamera: String { String(localized: "Switch camera", comment: "camera_switch") }
    static var camera: String { String(localized: "Camera", comment: "camera") }
    static var paused: String { String(localized: "Poor connection: video is paused.", comment: "video_paused") }
    static var keepOnTop: String { String(localized: "Keep on Top", comment: "call_keep_on_top") }
    static var deniedTitle: String { String(localized: "Camera access is off", comment: "camera_denied_title") }
    static var denied: String {
        String(localized: "TaoS needs the camera for video calls. Allow it in the settings or call with voice.", comment: "camera_denied")
    }
    static func peerCameraOff(_ name: String) -> String {
        String(localized: "Camera is off: \(name)", comment: "peer_camera_off")
    }
}

// MARK: - The devices

/// The microphone and the camera with their permissions. The app has one (`TaoSystemCallDevices`);
/// the tests and the loopback smoke bring a synthetic picture and never touch a real device.
@MainActor
protocol TaoCallDevices {
    var isMicrophoneGranted: Bool { get }
    func requestMicrophone() async -> Bool
    /// Whether the room gets the microphone at all.
    var publishesMicrophone: Bool { get }
    var hasCamera: Bool { get }
    /// The camera permission, asking when it was never asked.
    func requestCamera() async -> Bool
    /// A track that has not started yet. `deviceID` is the Mac's choice; empty for the system's.
    func makeCameraTrack(deviceID: String) async throws -> LocalVideoTrack
}

struct TaoSystemCallDevices: TaoCallDevices {
    var isMicrophoneGranted: Bool { TaoMicrophoneAccess.isGranted }
    func requestMicrophone() async -> Bool { await TaoMicrophoneAccess.request() }
    var publishesMicrophone: Bool { true }

    /// Looks at the devices only: it neither opens one nor asks for the permission.
    var hasCamera: Bool { !TaoCallCameras.all.isEmpty }

    func requestCamera() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .video)
        default: false
        }
    }

    func makeCameraTrack(deviceID: String) async throws -> LocalVideoTrack {
        let track = await LocalVideoTrack.createCameraTrack(options: TaoCallVideoFormat.capture(deviceID: deviceID))
        // iOS 18 lets an app with the `voip` background mode keep its camera in picture in picture.
        if let capturer = track.capturer as? CameraCapturer, capturer.isMultitaskingAccessSupported {
            capturer.isMultitaskingAccessEnabled = true
        }
        return track
    }
}

/// The cameras of this device.
enum TaoCallCameras {
    static var all: [AVCaptureDevice] {
        #if os(macOS)
        // Continuity Camera is a `.continuityCamera`, a USB one an `.external`.
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .continuityCamera, .external]
        #else
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        #endif
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
    }
}

/// What goes out: VP8, 720p, 30 frames a second, at most 1.7 Mbit/s, one layer — two people need no
/// simulcast.
nonisolated enum TaoCallVideoFormat {
    static let publish = VideoPublishOptions(
        encoding: VideoEncoding(maxBitrate: 1_700_000, maxFps: 30), simulcast: false, preferredCodec: .vp8
    )

    static func capture(deviceID: String) -> CameraCaptureOptions {
        var device = deviceID.isEmpty ? nil : AVCaptureDevice(uniqueID: deviceID)
        #if os(macOS)
        // The camera the person last chose in any app, or the one macOS puts first.
        device = device ?? AVCaptureDevice.systemPreferredCamera
        #endif
        return CameraCaptureOptions(device: device, position: .front, dimensions: .h720_169, fps: 30)
    }
}

// MARK: - The own camera

/// One owner of one camera, from the tap that starts it to its release. Its steps run one after
/// another; `stop` does not wait for them, and `finish` closes the capture once more after the last of
/// them, so that a step that was under way cannot leave the camera running.
@MainActor
final class TaoCallCamera {
    struct Stopped: Error {}

    private let devices: any TaoCallDevices
    private(set) var track: LocalVideoTrack?
    private(set) var isFront = true
    private(set) var isStopped = false
    private weak var publishedRoom: Room?
    private var deviceID: String
    private var openedDeviceID = ""
    private var chain: Task<Void, any Error>?

    init(devices: any TaoCallDevices, deviceID: String = "") {
        self.devices = devices
        self.deviceID = deviceID
    }

    var isCapturing: Bool { track?.capturer.captureState == .started }

    var runsInBackground: Bool { (track?.capturer as? CameraCapturer)?.isMultitaskingAccessEnabled ?? false }

    /// Starts or holds the capture, and publishes the picture to `room` when there is one. Held, a
    /// published track is muted, which the other side sees.
    func apply(capturing: Bool, room: Room?) async throws {
        try await step { [self] in
            guard capturing else {
                guard let track else { return }
                if isPublished(track) { try await track.mute() }
                await Self.close(track)
                // LiveKit's own publishing starts the track once more.
                if await waitForRepublishing(track) { try await track.mute() }
                await Self.close(track)
                return
            }
            let track = try await openTrack()
            _ = await waitForRepublishing(track)
            try checkStopped()
            do {
                if track.isMuted { try await track.unmute() }
                try await track.start()
                try checkStopped()
                try await useChosenDevice(track)
                if let room, !isPublished(track) || publishedRoom !== room {
                    try await room.localParticipant.publish(videoTrack: track, options: TaoCallVideoFormat.publish)
                    publishedRoom = room
                }
                try checkStopped()
            } catch let error as LiveKitError where error.type == .insufficientPermissions {
                // The camera itself is fine; the room does not take it yet.
                throw error
            } catch {
                await discard(track)
                throw error
            }
        }
    }

    func switchPosition() async throws {
        try await step { [self] in
            guard let capturer = track?.capturer as? CameraCapturer, capturer.captureState == .started else { return }
            try await capturer.switchCameraPosition()
            isFront = capturer.position != .back
        }
    }

    /// The Mac's camera choice: at once while it runs, else when it starts next.
    func use(deviceID: String) async throws {
        self.deviceID = deviceID
        try await step { [self] in
            guard let track, track.capturer.captureState == .started else { return }
            try await useChosenDevice(track)
        }
    }

    /// Releases the camera now, whatever else is under way.
    func stop() async {
        isStopped = true
        if let track { await Self.close(track) }
    }

    /// After `stop` and the end of the room: waits for the step under way and closes what it opened.
    func finish() async {
        isStopped = true
        _ = try? await chain?.value
        if let track { await Self.close(track) }
        track = nil
    }

    private func step(_ work: @escaping @MainActor () async throws -> Void) async throws {
        let previous = chain
        let task = Task { @MainActor [self] in
            _ = try? await previous?.value
            try checkStopped()
            do {
                try await work()
            } catch {
                // Stopped meanwhile: `stop` may have closed the capture before this step opened it.
                if isStopped, let track { await Self.close(track) }
                throw error
            }
            if isStopped, let track { await Self.close(track) }
        }
        chain = task
        try await task.value
    }

    private func checkStopped() throws {
        if isStopped { throw Stopped() }
    }

    private func openTrack() async throws -> LocalVideoTrack {
        if let track { return track }
        openedDeviceID = deviceID
        let next = try await devices.makeCameraTrack(deviceID: deviceID)
        try checkStopped()
        track = next
        isFront = true
        return next
    }

    private func useChosenDevice(_ track: LocalVideoTrack) async throws {
        guard deviceID != openedDeviceID, let capturer = track.capturer as? CameraCapturer else { return }
        openedDeviceID = deviceID
        try await capturer.set(options: TaoCallVideoFormat.capture(deviceID: deviceID))
        try checkStopped()
    }

    private func isPublished(_ track: LocalVideoTrack) -> Bool {
        publishedRoom?.localParticipant.localVideoTracks.contains { $0.track === track } ?? false
    }

    private func discard(_ track: LocalVideoTrack) async {
        await Self.close(track)
        if let publication = publishedRoom?.localParticipant.localVideoTracks.first(where: { $0.track === track }) {
            try? await publishedRoom?.localParticipant.unpublish(publication: publication)
        }
        publishedRoom = nil
        self.track = nil
    }

    /// After a full reconnect LiveKit takes the published tracks down and publishes them again on its
    /// own, except muted ones. Publishing the same track meanwhile would make two senders of it, and
    /// only one of them gets the frame encryption: so wait until it is back, or has been left out.
    /// Whether it is back.
    private func waitForRepublishing(_ track: LocalVideoTrack) async -> Bool {
        guard publishedRoom != nil, !isPublished(track) else { return false }
        let deadline = ContinuousClock.now + (track.isMuted ? .seconds(1) : .seconds(10))
        while !isStopped, publishedRoom?.connectionState == .connected, ContinuousClock.now < deadline {
            if isPublished(track) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        publishedRoom = nil
        return false
    }

    /// `Track.stop` alone is not enough: LiveKit's capturer counts its starts, and a start that failed
    /// or a restart for another device leaves the count and the track's own state apart.
    private static func close(_ track: LocalVideoTrack) async {
        try? await track.stop()
        while track.capturer.captureState != .stopped {
            guard (try? await track.capturer.stopCapture()) != nil else { return }
        }
    }
}

// MARK: - The engine's video

/// What the engine keeps about the pictures and no view reads.
@MainActor
final class TaoCallVideoState {
    var camera: TaoCallCamera?
    /// The person has the camera on, held or not.
    var isWanted = false
    /// The token or LiveKit's permission change lets this device publish its camera.
    var isGranted = false
    var isAsking = false
    var didAskAgain = false
    var pauses: Set<TaoCallCameraPause> = []
    /// The Mac's camera (its unique id); empty for the system's.
    var deviceID = ""
    /// The peer's taken tracks, by source.
    var held: [Track.Source: String] = [:]
    var refused: Set<String> = []
    var hadPeerPicture = false
    var didSayUnsupported = false
    var isRefreshing = false
    var lost: Set<Bool> = []
    var screens = 0
    var shown = Shown()
    var subscriptions: Task<Void, Never>?
    var awayTask: Task<Void, Never>?
    var lostTask: Task<Void, Never>?
    var noticeTask: Task<Void, Never>?
    var screenTask: Task<Void, Never>?
    var size: TaoCallPictureSize?

    struct Shown: Equatable {
        var media = TaoCalls.audio
        var hasPicture = false
    }

    func reset() {
        for task in [awayTask, lostTask, noticeTask, screenTask] { task?.cancel() }
        (awayTask, lostTask, noticeTask, screenTask) = (nil, nil, nil, nil)
        camera = nil
        isWanted = false
        isGranted = false
        isAsking = false
        didAskAgain = false
        // The background and the lock outlive a call; a missing screen does not.
        pauses.remove(.noScreen)
        held = [:]
        refused = []
        hadPeerPicture = false
        didSayUnsupported = false
        lost = []
        size = nil
    }
}

/// Reads the size of the peer's picture, upright, as its frames come.
nonisolated final class TaoCallPictureSize: NSObject, VideoRenderer, @unchecked Sendable {
    private let onChange: @Sendable (CGSize) -> Void

    init(onChange: @escaping @Sendable (CGSize) -> Void) { self.onChange = onChange }

    /// Not a view: it never makes the server send anything.
    @MainActor var isAdaptiveStreamEnabled: Bool { false }
    @MainActor var adaptiveStreamSize: CGSize { .zero }
    func set(size: CGSize) { onChange(size) }
}

extension TaoCallEngine {
    /// The call screen's camera button.
    var offersCamera: Bool { (session?.offersCamera ?? false) && devices.hasCamera }

    // MARK: The person's camera

    /// The camera button. The first time in a voice call it asks the broker for the permission to
    /// publish, which makes the call a video call.
    func setCameraOn(_ on: Bool) async {
        guard let current = session, current.isLive else { return }
        guard on else {
            turnCameraOff()
            return
        }
        guard current.offersCamera, !video.isWanted, devices.hasCamera else { return }
        guard await devices.requestCamera() else {
            cameraAccessAlert = .inCall
            return
        }
        guard let now = session, now.id == current.id, now.offersCamera, !video.isWanted else { return }
        video.didAskAgain = false
        guard video.isGranted || now.phase == .calling else {
            video.isWanted = true
            session?.camera = .starting
            noteVideoChange()
            guard await askForVideo(callID: current.id) else {
                if session?.id == current.id { turnCameraOff() }
                return
            }
            // Turned off again while the broker answered.
            guard session?.id == current.id, session?.isLive == true, video.isWanted else { return }
            beginCamera(callID: current.id)
            return
        }
        beginCamera(callID: current.id)
    }

    func switchCamera() async {
        guard let current = session, current.camera == .on, let camera = video.camera else { return }
        do {
            try await camera.switchPosition()
            if session?.id == current.id { session?.isFrontCamera = camera.isFront }
        } catch {
            cameraFailed(callID: current.id, camera: camera, error: error)
        }
    }

    /// The Mac's camera choice: now, and for the next calls.
    func useCamera(deviceID: String) {
        video.deviceID = deviceID
        guard let callID = session?.id, let camera = video.camera else { return }
        Task { [weak self] in
            do {
                try await camera.use(deviceID: deviceID)
            } catch {
                self?.cameraFailed(callID: callID, camera: camera, error: error)
            }
        }
    }

    /// Holds the camera or lets it go on; it comes back only when the person had it on.
    func pauseCamera(_ paused: Bool, for reason: TaoCallCameraPause) {
        let changed = paused ? video.pauses.insert(reason).inserted : video.pauses.remove(reason) != nil
        guard changed else { return }
        if session?.isLive == true { session?.isCameraPaused = video.isWanted && !video.pauses.isEmpty }
        settleCamera()
    }

    /// The camera may stay on in the background (iOS 18 and later, where the device can).
    var cameraRunsInBackground: Bool { video.camera?.runsInBackground ?? false }

    /// A call screen came or went. With none for a moment the camera is held: a screen that failed
    /// never leaves a camera on behind it.
    func callScreenChanged(isShown: Bool) {
        video.screens = max(0, video.screens + (isShown ? 1 : -1))
        video.screenTask?.cancel()
        video.screenTask = nil
        guard video.screens == 0 else {
            pauseCamera(false, for: .noScreen)
            return
        }
        guard session?.isLive == true else { return }
        video.screenTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let self, self.video.screens == 0 else { return }
            self.pauseCamera(true, for: .noScreen)
        }
    }

    /// Opens the camera for a call the person has just asked it for.
    func beginCamera(callID: String) {
        guard session?.id == callID, session?.isLive == true else { return }
        video.isWanted = true
        session?.camera = .starting
        session?.isCameraPaused = !video.pauses.isEmpty
        if video.camera == nil { video.camera = TaoCallCamera(devices: devices, deviceID: video.deviceID) }
        noteVideoChange()
        settleCamera()
    }

    private func turnCameraOff() {
        video.isWanted = false
        session?.camera = .off
        session?.isCameraPaused = false
        ownPicture = nil
        noteVideoChange()
        settleCamera()
    }

    /// Brings the camera to what the call wants now: capturing or held, and published once the other
    /// side is in the room and can show it.
    func settleCamera() {
        guard let current = session, current.isLive, let camera = video.camera else { return }
        let capturing = video.isWanted && video.pauses.isEmpty
        let isReady = video.isGranted && current.canVideo && peerParticipant != nil && room?.connectionState == .connected
        let target = capturing && isReady ? room : nil
        Task { [weak self] in
            do {
                try await camera.apply(capturing: capturing, room: target)
                self?.cameraSettled(callID: current.id, camera: camera)
            } catch {
                self?.cameraFailed(callID: current.id, camera: camera, error: error)
            }
        }
    }

    private func cameraSettled(callID: String, camera: TaoCallCamera) {
        guard session?.id == callID, session?.isLive == true, video.camera === camera, video.isWanted else { return }
        if session?.camera != .on { session?.camera = .on }
        session?.isFrontCamera = camera.isFront
        ownPicture = camera.track
        noteVideoChange()
    }

    private func cameraFailed(callID: String, camera: TaoCallCamera, error: Error) {
        guard session?.id == callID, session?.isLive == true, video.camera === camera, !camera.isStopped else { return }
        if let error = error as? LiveKitError, error.type == .insufficientPermissions, !video.didAskAgain {
            // A reconnect came back with a token without the camera: asking again is allowed.
            video.didAskAgain = true
            video.isGranted = false
            Task { [weak self] in
                guard let self, await self.askForVideo(callID: callID) else {
                    self?.giveUpOnCamera(callID: callID)
                    return
                }
                self.settleCamera()
            }
            return
        }
        host?.callNote("The camera could not start: \(error.localizedDescription)")
        giveUpOnCamera(callID: callID)
        say(.failed)
    }

    private func giveUpOnCamera(callID: String) {
        guard session?.id == callID else { return }
        turnCameraOff()
        release(takeCameraAway())
    }

    /// Takes the camera out of the call; the caller stops it.
    func takeCameraAway() -> TaoCallCamera? {
        let camera = video.camera
        video.camera = nil
        video.isWanted = false
        ownPicture = nil
        return camera
    }

    private func release(_ camera: TaoCallCamera?) {
        guard let camera else { return }
        Task {
            await camera.stop()
            await camera.finish()
        }
    }

    /// The end of a call: `finish` has taken the camera already.
    func resetVideo() {
        video.reset()
        ownPicture = nil
        peerPicture = nil
        peerPictureSize = nil
        cameraAccessAlert = nil
        if let session { reportShown(TaoCallVideoState.Shown(), session) }
    }

    // MARK: What the broker says about video

    /// Reads the video fields of a call object. `grantsCamera`: it came with a token for this device,
    /// which allows the camera in a video call.
    func adoptVideo(of call: TaoCallPayload, grantsCamera: Bool = false) {
        guard var current = session, current.id == call.callID else { return }
        let couldVideo = current.canVideo
        if call.callerVideo == true { current.callerVideo = true }
        if call.calleeVideo == true { current.calleeVideo = true }
        if call.media == TaoCalls.video { current.media = TaoCalls.video }
        let ownSide = current.isOutgoing ? current.callerVideo : current.calleeVideo
        if grantsCamera, current.media == TaoCalls.video, ownSide { video.isGranted = true }
        if current != session { session = current }
        noteVideoChange()
        if current.canVideo, !couldVideo {
            reviewTracks()
            settleCamera()
        }
    }

    /// The callee answered: a video call to an app without video goes on with voice.
    func videoAnswerIsKnown(callID: String) {
        guard let current = session, current.id == callID, current.isOutgoing, current.isVideoInvite, current.isLive,
              !current.canVideo, !video.didSayUnsupported else { return }
        video.didSayUnsupported = true
        turnCameraOff()
        release(takeCameraAway())
        say(.peerUnsupported)
    }

    /// `POST /v1/calls/{id}/video`, and the camera permission that follows it: LiveKit's word in the
    /// room, or joining the room again with the token of the answer.
    private func askForVideo(callID: String) async -> Bool {
        guard !video.isAsking, let host else { return false }
        video.isAsking = true
        defer { video.isAsking = false }
        var hasLeftRoom = false
        do {
            var answer: TaoCallVideoJoinPayload = try await host.callRequest(
                method: "POST", path: "/v1/calls/\(callID)/video", body: Data("{}".utf8)
            )
            guard let current = session, current.id == callID, current.isLive else { return false }
            session?.serverRevision = max(current.serverRevision, answer.call.revision)
            adoptVideo(of: answer.call)
            if answer.cameraGranted, await cameraPermissionCame(callID: callID) {
                video.isGranted = true
                return true
            }
            guard session?.id == callID, session?.isLive == true else { return false }
            hasLeftRoom = true
            do {
                try await rejoin(answer.join)
            } catch {
                // The token lives a minute and the way to the room may have failed for a moment: once more.
                guard session?.id == callID, session?.isLive == true else { return false }
                answer = try await host.callRequest(method: "POST", path: "/v1/calls/\(callID)/video", body: Data("{}".utf8))
                guard session?.id == callID, session?.isLive == true else { return false }
                try await rejoin(answer.join)
            }
            guard session?.id == callID, session?.isLive == true else { return false }
            video.isGranted = true
            return true
        } catch {
            guard session?.id == callID, session?.isLive == true else { return false }
            // Out of the room for good: there is no call without one.
            guard !hasLeftRoom else {
                fail(callID: callID, error: error)
                return false
            }
            videoRefused(callID: callID, error: error)
            return false
        }
    }

    private func videoRefused(callID: String, error: Error) {
        if case TaoClientError.server(let message) = error {
            if message.contains("call_answered") {
                finish(callID: callID, outcome: "answered_elsewhere", tellBroker: nil)
                return
            }
            if message.contains("call_ended") {
                finish(callID: callID, outcome: "hangup", tellBroker: nil)
                return
            }
            if message.contains("video_unsupported") {
                say(.peerUnsupported)
                return
            }
        }
        host?.callNote("The call could not become a video call: \(error.localizedDescription)")
        say(.failed)
    }

    private var mayPublishCamera: Bool {
        guard let permissions = room?.localParticipant.permissions, permissions.canPublish else { return false }
        let sources = permissions.canPublishSources
        return sources.isEmpty || sources.contains(Track.Source.camera.rawValue)
    }

    private func cameraPermissionCame(callID: String) async -> Bool {
        let deadline = ContinuousClock.now + TaoCalls.cameraPermissionWait
        while ContinuousClock.now < deadline {
            guard session?.id == callID, session?.isLive == true else { return false }
            if mayPublishCamera { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return mayPublishCamera
    }

    /// Leaves the room and joins it again. The microphone goes first, as in any join; the camera, when
    /// one runs, starts anew in the new room.
    private func rejoin(_ join: TaoCallJoinPayload) async throws {
        guard let current = session else { return }
        if let camera = video.camera {
            video.camera = nil
            ownPicture = nil
            await camera.stop()
            await leaveRoomToRejoin()
            await camera.finish()
        } else {
            await leaveRoomToRejoin()
        }
        guard session?.id == current.id, session?.isLive == true else { return }
        try await joinRoom(join, key: current.key, recording: !current.isMicrophoneUnavailable)
        guard session?.id == current.id, session?.isLive == true else { return }
        if video.isWanted, video.camera == nil { beginCamera(callID: current.id) }
    }

    // MARK: The peer's tracks

    /// One track by the room's rule; a refused one is noted once.
    func judge(_ track: TaoCallRoomPolicy.Track, identity: String?) -> TaoCallRoomPolicy.Verdict {
        let verdict = TaoCallRoomPolicy.verdict(track, held: video.held, canVideo: session?.canVideo ?? false)
        switch verdict {
        case .take:
            video.held[track.source] = track.sid
        case .notYet:
            break
        case .refuse(let reason):
            guard track.sid.isEmpty || video.refused.insert(track.sid).inserted else { break }
            switch reason {
            case .notPeer:
                host?.callNote("A track from \(identity ?? "no identity"), who is not this call's peer, was not played.")
            case .notEncrypted:
                host?.callNote("The peer's \(track.source == .camera ? "video" : "audio") arrived not encrypted and was not played.")
            case .source:
                host?.callNote("The peer published something that is neither its microphone nor its camera; it was not played.")
            case .second:
                host?.callNote("The peer published a second \(track.source == .camera ? "camera" : "microphone"); it was not played.")
            }
        }
        return verdict
    }

    /// Subscribes to what the rule takes and to nothing else. The refusal is said to LiveKit too: a
    /// quick reconnect subscribes to every track this side has no word about.
    func reviewTracks() {
        guard let room, session?.isLive == true else { return }
        let published = room.remoteParticipants.values.flatMap { participant in
            participant.trackPublications.values.compactMap { $0 as? RemoteTrackPublication }
                .map { (identity: participant.identity?.stringValue, publication: $0) }
        }
        let present = Set(published.filter { isPeer($0.identity) }.map(\.publication.sid.stringValue))
        video.held = video.held.filter { present.contains($0.value) }
        var wishes: [(RemoteTrackPublication, Bool)] = []
        for (identity, publication) in published.sorted(by: { $0.publication.sid.stringValue < $1.publication.sid.stringValue }) {
            let track = TaoCallRoomPolicy.Track(sid: publication.sid.stringValue, source: publication.source,
                                                encryption: publication.encryptionType, isFromPeer: isPeer(identity))
            wishes.append((publication, judge(track, identity: identity) == .take))
        }
        let previous = video.subscriptions
        // In order: "not yet" must not overtake the "take" that follows it.
        video.subscriptions = Task {
            await previous?.value
            for (publication, isTaken) in wishes { try? await publication.set(subscribed: isTaken) }
        }
    }

    func peerTracksChanged(callID: String) {
        guard session?.id == callID else { return }
        reviewTracks()
        peerMicrophoneChanged(callID: callID)
        peerCameraChanged(callID: callID)
    }

    /// The peer's camera was subscribed, muted or taken away.
    func peerCameraChanged(callID: String) {
        // A peer that is away for a moment keeps its place on the screen.
        guard let current = session, current.id == callID, current.isLive, !current.isPeerAway else { return }
        let publication = video.held[.camera].flatMap { sid in
            peerParticipant?.trackPublications.values.first { $0.sid.stringValue == sid }
        }
        let track = publication?.track as? RemoteVideoTrack
        let state: TaoCallPeerCamera = switch (publication, track) {
        case (nil, _): .none
        case (.some(let publication), _) where publication.isMuted: .off
        case (_, .some): .on
        // Published and not here yet: what shows stays.
        case (_, nil): current.peerCamera == .on ? .off : current.peerCamera
        }
        showPeerPicture(state == .on ? track : nil)
        guard state != current.peerCamera else { return }
        session?.peerCamera = state
        if state == .on, !video.hadPeerPicture {
            video.hadPeerPicture = true
            if !current.isVideoInvite, current.camera == .off { say(.peerStarted) }
        }
        noteVideoChange()
    }

    private func showPeerPicture(_ track: RemoteVideoTrack?) {
        guard (peerPicture as? RemoteVideoTrack) !== track else { return }
        peerPicture = track
        peerPictureSize = nil
        video.size = nil
        guard let track else { return }
        let size = TaoCallPictureSize { [weak self] size in
            Task { @MainActor [weak self] in
                guard let self, (self.peerPicture as? RemoteVideoTrack) === track, size.width > 0, size.height > 0 else { return }
                if self.peerPictureSize != size { self.peerPictureSize = size }
            }
        }
        video.size = size
        // Attaching waits for WebRTC's own thread.
        Task.detached { track.add(videoRenderer: size) }
    }

    // MARK: The connection

    /// The peer is in the room: it is back, if it was away. A video call's caller asks the broker at
    /// once whether the other side can do video, rather than at the next poll.
    func peerIsBack() {
        video.awayTask?.cancel()
        video.awayTask = nil
        if session?.isPeerAway == true { session?.isPeerAway = false }
        guard let current = session, current.isOutgoing, current.isVideoInvite, !current.canVideo,
              !video.didSayUnsupported, !video.isRefreshing, host != nil else { return }
        video.isRefreshing = true
        Task { [weak self] in
            await self?.refreshCalls()
            self?.video.isRefreshing = false
        }
    }

    /// The peer left the room of a call that can have video. It gets `peerReturnWindow` to join again;
    /// the broker is asked meanwhile, since a peer that hung up leaves in the same way.
    func waitForPeer(callID: String) {
        guard session?.id == callID, session?.isPeerAway == false else { return }
        if session?.peerCamera == .on { session?.peerCamera = .off }
        showPeerPicture(nil)
        session?.isPeerAway = true
        noteVideoChange()
        let deadline = ContinuousClock.now + peerReturnWindow
        video.awayTask?.cancel()
        video.awayTask = Task { [weak self] in
            while ContinuousClock.now < deadline {
                await self?.refreshCalls()
                let rest = deadline - ContinuousClock.now
                guard rest > .zero else { break }
                try? await Task.sleep(for: min(rest, .milliseconds(500)))
                guard !Task.isCancelled, let self, self.session?.id == callID, self.session?.isPeerAway == true else { return }
            }
            guard !Task.isCancelled, let self, self.session?.id == callID, self.session?.isPeerAway == true else { return }
            self.finish(callID: callID, outcome: "hangup", tellBroker: "hangup")
        }
    }

    func roomConnectionChanged(callID: String, isConnected: Bool) {
        guard session?.id == callID, session?.isLive == true else { return }
        connectionQualityChanged(callID: callID, isOwn: true, isLost: !isConnected)
        guard isConnected else { return }
        peerTracksChanged(callID: callID)
        settleCamera()
    }

    /// After `pictureLostGrace` without a connection on either side the picture is paused on screen.
    func connectionQualityChanged(callID: String, isOwn: Bool, isLost: Bool) {
        guard session?.id == callID, session?.isLive == true else { return }
        if isLost { video.lost.insert(isOwn) } else { video.lost.remove(isOwn) }
        guard !video.lost.isEmpty else {
            video.lostTask?.cancel()
            video.lostTask = nil
            if session?.isPeerPicturePaused == true { session?.isPeerPicturePaused = false }
            return
        }
        guard video.lostTask == nil else { return }
        video.lostTask = Task { [weak self] in
            try? await Task.sleep(for: TaoCalls.pictureLostGrace)
            guard !Task.isCancelled, let self, self.session?.id == callID, self.session?.isLive == true else { return }
            self.session?.isPeerPicturePaused = true
        }
    }

    // MARK: Words and the platform

    private func say(_ notice: TaoCallVideoNotice) {
        guard session?.isLive == true else { return }
        session?.videoNotice = notice
        video.noticeTask?.cancel()
        video.noticeTask = Task { [weak self] in
            try? await Task.sleep(for: TaoCalls.videoNoticeTime)
            guard !Task.isCancelled, self?.session?.videoNotice == notice else { return }
            self?.session?.videoNotice = nil
        }
    }

    private func noteVideoChange() {
        guard let session, session.phase != .ended else { return }
        reportShown(TaoCallVideoState.Shown(media: session.media, hasPicture: session.hasPicture), session)
    }

    private func reportShown(_ shown: TaoCallVideoState.Shown, _ session: TaoCallSession) {
        guard shown != video.shown else { return }
        video.shown = shown
        platform?.callVideoDidChange(session)
    }
}
