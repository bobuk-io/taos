//
//  TaoCallVideoDemo.swift
//  TaoS
//
//  A drawn picture in place of a camera: for the demo stages, the unit tests and the loopback smoke
//  (`LayoutChecks/video_call_smoke.py`). It goes through the same LiveKit tracks and views as a real
//  one, and no device is ever opened. Debug builds only.
//

#if DEBUG
import CoreGraphics
import CoreVideo
import Foundation
import LiveKit

/// Devices that are not there: the microphone is granted and never published, the camera is drawn.
@MainActor
final class TaoSyntheticCallDevices: TaoCallDevices {
    enum Failure: Error { case broken }

    var isMicrophoneGranted = true
    var publishesMicrophone = false
    var hasCamera = true
    var grantsCamera = true
    /// The camera does not open.
    var isBroken = false
    var size = CGSize(width: 1280, height: 720)
    /// A camera that takes its time to open, for what happens meanwhile.
    var openingTime: Duration = .zero
    private(set) var cameraRequests = 0
    private(set) var tracks: [LocalVideoTrack] = []

    /// How many of the cameras handed out are capturing now.
    var openCameras: Int { tracks.count { $0.capturer.captureState != .stopped } }

    func requestMicrophone() async -> Bool { isMicrophoneGranted }

    func requestCamera() async -> Bool {
        cameraRequests += 1
        return grantsCamera
    }

    func makeCameraTrack(deviceID: String) async throws -> LocalVideoTrack {
        if openingTime > .zero { try? await Task.sleep(for: openingTime) }
        if isBroken { throw Failure.broken }
        let track = await TaoSyntheticPicture.track(size: size, hue: 0.58)
        tracks.append(track)
        return track
    }
}

enum TaoSyntheticPicture {
    /// A track with a slowly moving drawing, which runs while the track captures.
    @MainActor
    static func track(size: CGSize, hue: CGFloat, source: Track.Source = .camera) async -> LocalVideoTrack {
        let track = await LocalVideoTrack.createBufferTrack(name: Track.cameraName, source: source)
        if let capturer = track.capturer as? BufferCapturer { pump(capturer, size: size, hue: hue) }
        return track
    }

    private static func pump(_ capturer: BufferCapturer, size: CGSize, hue: CGFloat) {
        Task.detached { [weak capturer] in
            var step = 0
            while capturer != nil {
                if let capturer, capturer.captureState == .started, let frame = picture(size: size, hue: hue, step: step) {
                    capturer.capture(frame)
                }
                step += 1
                try? await Task.sleep(for: .milliseconds(66))
            }
        }
    }

    /// A light head and shoulders before a coloured wall; the disc on the left shows which side is
    /// which, for the mirror.
    nonisolated static func picture(size: CGSize, hue: CGFloat, step: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        let red: CGFloat = 0.25 + 0.5 * (1 - hue)
        let blue: CGFloat = 0.2 + 0.6 * hue
        context.setFillColor(CGColor(red: red, green: 0.42, blue: blue, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        // Each oval by its own typed numbers: as one expression a slower Mac's compiler gives up on it.
        let unit: CGFloat = min(size.width, size.height)
        let middle: CGFloat = size.width / 2 + CGFloat(sin(Double(step) / 20)) * unit * 0.02
        func oval(_ color: CGColor, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
            context.setFillColor(color)
            context.fillEllipse(in: CGRect(x: x, y: y, width: width * unit, height: height * unit))
        }
        oval(CGColor(red: 0.93, green: 0.86, blue: 0.78, alpha: 1),
             x: middle - unit * 0.17, y: size.height * 0.42, width: 0.34, height: 0.4)
        oval(CGColor(red: 0.2, green: 0.23, blue: 0.3, alpha: 1),
             x: middle - unit * 0.36, y: -unit * 0.3, width: 0.72, height: 0.68)
        oval(CGColor(red: 1, green: 0.8, blue: 0.2, alpha: 1),
             x: unit * 0.08, y: size.height - unit * 0.24, width: 0.14, height: 0.14)
        return buffer
    }
}

/// The demo stages of video calls, the same on both platforms (docs/client-ui.md, the stage table).
enum TaoCallVideoDemoStage: String {
    /// Both pictures, mid-call.
    case callVideo
    /// Placed and ringing at the other side: the own picture is the big one.
    case callVideoCalling
    case callVideoIncoming
    /// The other side turned its camera off.
    case callVideoOff
    /// The connection is lost: the last picture is blurred.
    case callVideoPaused

    func session(peerAccountID: String, peerName: String, now: Date) -> TaoCallSession {
        let phase: TaoCallPhase = switch self {
        case .callVideoCalling: .calling
        case .callVideoIncoming: .ringing
        case .callVideo, .callVideoOff, .callVideoPaused: .talking
        }
        var session = TaoCallSession(id: "demo-call", uuid: UUID(), peerAccountID: peerAccountID, peerName: peerName,
                                     isOutgoing: phase != .ringing, phase: phase,
                                     talkingSince: phase == .talking ? now.addingTimeInterval(-42) : nil, key: "")
        session.isVideoInvite = true
        session.media = TaoCalls.video
        session.callerVideo = true
        session.calleeVideo = phase == .talking
        if phase != .ringing { session.camera = .on }
        if phase == .talking { session.peerCamera = self == .callVideoOff ? .off : .on }
        session.isPeerPicturePaused = self == .callVideoPaused
        return session
    }
}

extension TaoCallEngine {
    /// Puts a demo stage on screen; false when `stage` is none of them. The devices are drawn ones.
    func debugPresentVideo(stage: String?, peerAccountID: String, peerName: String, now: Date) -> Bool {
        guard let stage = stage.flatMap(TaoCallVideoDemoStage.init(rawValue:)) else { return false }
        devices = TaoSyntheticCallDevices()
        serverSupportsVideo = true
        debugPresentVideo(stage.session(peerAccountID: peerAccountID, peerName: peerName, now: now))
        return true
    }

    /// The demo stages: a call with pictures and without a room.
    func debugPresentVideo(_ session: TaoCallSession, peerSize: CGSize = CGSize(width: 720, height: 1280)) {
        debugPresent(session)
        Task { [weak self] in
            if session.camera == .on {
                let own = await TaoSyntheticPicture.track(size: CGSize(width: 1280, height: 720), hue: 0.9)
                try? await own.start()
                self?.ownPicture = own
            }
            if session.peerCamera == .on {
                let peer = await TaoSyntheticPicture.track(size: peerSize, hue: 0.3)
                try? await peer.start()
                self?.peerPicture = peer
                self?.peerPictureSize = peerSize
            }
        }
    }
}
#endif
