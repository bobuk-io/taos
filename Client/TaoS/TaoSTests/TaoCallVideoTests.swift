//
//  TaoCallVideoTests.swift
//  TaoSTests
//
//  docs/protocol.md "Video" and docs/client.md "Video calls": a camera starts only by the person's
//  tap, what the room publishes is judged before it is subscribed, a voice call stays one with an old
//  server, an old app or a bot, and the camera is released on every way out. The engine runs against
//  a scripted host and a drawn camera; the same flows against a real broker and LiveKit are in
//  LayoutChecks/video_call_smoke.py.
//

import CoreGraphics
import Foundation
import LiveKit
import SwiftUI
import Testing
@testable import TaoS

@MainActor
private final class VideoCallHost: TaoCallHost {
    let scope = TaoAppScope.hermetic()
    var account: TaoAccount? = TaoAccount.generate()
    let owner: TaoAccount
    let peer = TaoAccount.generate()
    var notes: [String] = []
    var records: [TaoCallRecord] = []
    var requests: [(method: String, path: String, body: [String: Any])] = []
    /// What the broker answers, by the end of the path; anything else is a server error.
    var answers: [String: Result<Any, TaoClientError>] = [:]
    /// A broker that takes a request and never answers, whatever becomes of the caller.
    var isSilent = false

    init() { owner = account! }

    var callAccount: TaoAccount? { account }
    var callDeviceID: String { "mac" }

    func callRequest<T: Decodable>(method: String, path: String, body: Data) async throws -> T {
        requests.append((method, path, (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]))
        while isSilent { await withCheckedContinuation { next in DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { next.resume() } } }
        guard let (_, answer) = answers.first(where: { path.hasSuffix($0.key) }) else {
            throw TaoClientError.server("offline")
        }
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: answer.get()))
    }

    func callPeer(accountID: String) -> TaoCallPeer? {
        accountID == peer.accountID
            ? TaoCallPeer(accountID: accountID, name: "Alice", encryptionPublicKey: peer.encryptionPublicKey,
                          signingPublicKey: peer.signingPublicKey)
            : nil
    }

    func recordCall(_ record: TaoCallRecord, peerAccountID: String) async { records.append(record) }
    func callIsBlocked(_ accountID: String) -> Bool { false }
    func callNote(_ line: String) { notes.append(line) }

    func count(_ suffix: String) -> Int { requests.count { $0.path.hasSuffix(suffix) } }

    /// A call object as the broker sends it. `video`: what each side said, nil for an old broker.
    func call(id: String = "call-1", media: String = "audio", state: String = "active", outgoing: Bool = true,
              video: (caller: Bool, callee: Bool)? = nil, revision: Int = 5) -> [String: Any] {
        var call: [String: Any] = [
            "call_id": id, "media": media, "state": state,
            "caller_account_id": outgoing ? owner.accountID : peer.accountID, "caller_device_id": outgoing ? "mac" : "phone",
            "callee_account_id": outgoing ? peer.accountID : owner.accountID, "callee_device_id": outgoing ? "phone" : "mac",
            "created_at_ms": 1, "ring_expires_at_ms": 60_001, "revision": revision,
        ]
        if let video {
            call["caller_video"] = video.caller
            call["callee_video"] = video.callee
        }
        return call
    }

    func payload(_ call: [String: Any]) throws -> TaoCallPayload {
        try JSONDecoder().decode(TaoCallPayload.self, from: JSONSerialization.data(withJSONObject: call))
    }

    func ringingCall(sealedMedia: String, media: String) throws -> TaoCallPayload {
        let id = UUID().uuidString.lowercased()
        let invite = try peer.messageEnvelope(
            senderDeviceID: "phone", recipientAccountID: owner.accountID, recipientEncryptionPublicKey: owner.encryptionPublicKey,
            plaintext: JSON.data(TaoCallInvitePayload(callID: id, media: sealedMedia, key: "k3y"))
        )
        return TaoCallPayload(callID: id, media: media, state: "ringing", callerAccountID: peer.accountID,
                              callerDeviceID: "phone", calleeAccountID: owner.accountID,
                              createdAtMs: 1, ringExpiresAtMs: 60_001, revision: 1, invite: invite)
    }
}

@MainActor
private final class RecordingPlatform: TaoCallPlatform {
    var changes: [(media: String, hasPicture: Bool)] = []
    func callDidStartOutgoing(_ session: TaoCallSession) {}
    func callDidReceiveIncoming(_ session: TaoCallSession) {}
    func callDidConnect(_ session: TaoCallSession) {}
    func callDidEnd(_ session: TaoCallSession) {}
    func callWillJoinRoom() {}
    var canAskForMicrophone: Bool { true }
    func callVideoDidChange(_ session: TaoCallSession) { changes.append((session.media, session.hasPicture)) }
}

@MainActor
@Suite(.serialized)
struct TaoCallVideoTests {
    @MainActor
    private struct Setup {
        let engine = TaoCallEngine()
        let host = VideoCallHost()
        let devices = TaoSyntheticCallDevices()
        let platform = RecordingPlatform()
        var peerIdentity: String { "\(host.peer.accountID):phone" }
    }

    /// A call in progress without a room.
    private func talking(outgoing: Bool = true, video: Bool = true, videoInvite: Bool = false, phase: TaoCallPhase = .talking) -> Setup {
        let setup = Setup()
        var session = TaoCallSession(id: "call-1", uuid: UUID(), peerAccountID: setup.host.peer.accountID, peerName: "Alice",
                                     isOutgoing: outgoing, phase: phase, talkingSince: phase == .talking ? Date() : nil, key: "k")
        session.isVideoInvite = videoInvite
        session.media = videoInvite ? "video" : "audio"
        session.callerVideo = video
        session.calleeVideo = video
        session.peerDeviceID = "phone"
        setup.engine.host = setup.host
        setup.engine.devices = setup.devices
        setup.engine.platform = setup.platform
        setup.engine.serverSupportsVideo = true
        setup.engine.debugPresent(session)
        setup.engine.debugSetCallAccount(setup.host.owner.accountID)
        return setup
    }

    private func settled(_ what: String = "", within limit: Duration = .seconds(5), _ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + limit
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(condition(), "\(what)")
    }

    /// A camera that is running, by the person's tap, in a call whose token allows it.
    private func withCamera(videoInvite: Bool = true) async -> Setup {
        let setup = talking(videoInvite: videoInvite)
        setup.engine.video.isGranted = true
        await setup.engine.setCameraOn(true)
        await settled("the camera runs") { setup.engine.session?.camera == .on }
        #expect(setup.devices.openCameras == 1)
        return setup
    }

    // MARK: What is taken from the room

    @Test func onlyThePeersOneMicrophoneAndOneCameraAreTaken() {
        typealias Rule = TaoCallRoomPolicy
        func track(_ source: Track.Source, sid: String = "a", encryption: EncryptionType = .gcm, peer: Bool = true) -> Rule.Track {
            Rule.Track(sid: sid, source: source, encryption: encryption, isFromPeer: peer)
        }
        #expect(Rule.verdict(track(.microphone), held: [:], canVideo: false) == .take)
        #expect(Rule.verdict(track(.camera), held: [:], canVideo: true) == .take)
        #expect(Rule.verdict(track(.camera), held: [:], canVideo: false) == .notYet, "an old app or server: no picture")
        #expect(Rule.verdict(track(.camera, encryption: .none), held: [:], canVideo: true) == .refuse(.notEncrypted))
        #expect(Rule.verdict(track(.microphone, encryption: .none), held: [:], canVideo: true) == .refuse(.notEncrypted))
        #expect(Rule.verdict(track(.camera, peer: false), held: [:], canVideo: true) == .refuse(.notPeer))
        for source in [Track.Source.screenShareVideo, .screenShareAudio, .unknown] {
            #expect(Rule.verdict(track(source), held: [:], canVideo: true) == .refuse(.source))
        }
        #expect(Rule.verdict(track(.camera, sid: "b"), held: [.camera: "a"], canVideo: true) == .refuse(.second))
        #expect(Rule.verdict(track(.microphone, sid: "b"), held: [.microphone: "a"], canVideo: true) == .refuse(.second))
        #expect(Rule.verdict(track(.camera), held: [.camera: "a"], canVideo: true) == .take, "the same one again")
    }

    @Test func aRefusedTrackIsNotedOnceAndStartsNothing() {
        let setup = talking(phase: .calling)
        let engine = setup.engine
        let identity = setup.peerIdentity
        #expect(!engine.trackSubscribed(callID: "call-1", identity: identity, encryption: .none, source: .camera, sid: "plain"))
        #expect(!engine.trackSubscribed(callID: "call-1", identity: identity, encryption: .none, source: .camera, sid: "plain"))
        #expect(!engine.trackSubscribed(callID: "call-1", identity: identity, encryption: .gcm, source: .screenShareVideo, sid: "screen"))
        #expect(!engine.trackSubscribed(callID: "call-1", identity: "Stranger:x", encryption: .gcm, source: .camera, sid: "foreign"))
        #expect(!engine.trackSubscribed(callID: "call-1", identity: "\(setup.host.peer.accountID):other", encryption: .gcm, source: .camera, sid: "device"))
        #expect(engine.session?.phase == .calling)
        #expect(setup.host.notes.count == 4, "\(setup.host.notes)")
        #expect(engine.trackSubscribed(callID: "call-1", identity: identity, encryption: .gcm, source: .camera, sid: "one"))
        #expect(!engine.trackSubscribed(callID: "call-1", identity: identity, encryption: .gcm, source: .camera, sid: "two"))
        #expect(setup.host.notes.last?.contains("second camera") == true)
        #expect(setup.devices.cameraRequests == 0 && setup.devices.tracks.isEmpty)
    }

    // MARK: A camera starts only by a tap

    @Test func nothingTheOtherSideDoesStartsACamera() async throws {
        let setup = Setup()
        setup.engine.host = setup.host
        setup.engine.devices = setup.devices
        setup.engine.serverSupportsVideo = true
        let ringing = try setup.host.ringingCall(sealedMedia: "video", media: "video")
        setup.engine.applyPushed(ringing)
        #expect(setup.engine.session?.isVideoInvite == true)
        #expect(setup.engine.session?.statusText == String(localized: "Incoming video call"))
        #expect(setup.engine.session?.offersCamera == false, "no camera button before the answer")
        await setup.engine.setCameraOn(true)

        let upgraded = talking(video: false)
        upgraded.engine.apply([try upgraded.host.payload(upgraded.host.call(media: "video", video: (true, true)))])
        #expect(upgraded.engine.session?.media == "video")
        #expect(upgraded.engine.session?.canVideo == true)
        #expect(upgraded.engine.trackSubscribed(callID: "call-1", identity: upgraded.peerIdentity, encryption: .gcm, source: .camera, sid: "s"))
        upgraded.engine.participantJoined(callID: "call-1", identity: upgraded.peerIdentity)
        upgraded.engine.roomConnectionChanged(callID: "call-1", isConnected: true)
        upgraded.engine.pauseCamera(true, for: .background)
        upgraded.engine.pauseCamera(false, for: .background)
        try await Task.sleep(for: .milliseconds(200))
        for devices in [setup.devices, upgraded.devices] {
            #expect(devices.cameraRequests == 0)
            #expect(devices.tracks.isEmpty)
        }
        #expect(upgraded.engine.session?.camera == .off)
    }

    @Test func theSealedInviteDecidesWhatRings() throws {
        for (sealed, broker, rings) in [("audio", "video", false), ("video", "audio", true)] {
            let setup = Setup()
            setup.engine.host = setup.host
            setup.engine.apply([try setup.host.ringingCall(sealedMedia: sealed, media: broker)])
            #expect(setup.engine.session?.isVideoInvite == rings)
        }
    }

    @Test func aPlainAnswerOfAVideoCallKeepsTheCameraOff() async throws {
        for withCamera in [false, true] {
            let setup = Setup()
            setup.engine.host = setup.host
            setup.engine.devices = setup.devices
            let ringing = try setup.host.ringingCall(sealedMedia: "video", media: "video")
            setup.engine.apply([ringing])
            await setup.engine.answer(withCamera: withCamera)
            #expect(setup.devices.cameraRequests == (withCamera ? 1 : 0))
            #expect(setup.host.requests.first { $0.path.hasSuffix("/answer") }?.body["video"] as? Bool == true, "says it can show video")
            #expect(setup.devices.openCameras == 0, "the answer failed: nothing was opened")
        }
        let voice = Setup()
        voice.engine.host = voice.host
        voice.engine.devices = voice.devices
        voice.engine.apply([try voice.host.ringingCall(sealedMedia: "audio", media: "audio")])
        await voice.engine.answer(withCamera: true)
        #expect(voice.devices.cameraRequests == 0, "there is no video to answer a voice call with")
    }

    // MARK: Old servers, old apps, bots

    @Test func withoutBothSidesThereIsNoCameraButton() async {
        for setup in [talking(video: false), talking(outgoing: false, video: false)] {
            #expect(setup.engine.session?.offersCamera == false)
            await setup.engine.setCameraOn(true)
            #expect(setup.devices.cameraRequests == 0)
            #expect(setup.host.requests.isEmpty)
        }
        #expect(talking().engine.offersCamera)
        let blind = talking()
        blind.devices.hasCamera = false
        #expect(!blind.engine.offersCamera, "it still watches")
    }

    @Test func anOldServerPlacesAVoiceCall() async throws {
        let setup = Setup()
        setup.engine.host = setup.host
        setup.engine.devices = setup.devices
        await setup.engine.call(accountID: setup.host.peer.accountID, video: true)
        let start = try #require(setup.host.requests.first { $0.path.hasSuffix("/v1/calls") && $0.method == "POST" })
        #expect(start.body["media"] as? String == "audio")
        #expect(setup.devices.cameraRequests == 0)
    }

    @Test func anOldAppMakesAVideoCallAVoiceCall() async throws {
        let setup = talking(video: false, videoInvite: true, phase: .calling)
        setup.engine.beginCamera(callID: "call-1")
        await settled("the preview runs") { setup.devices.openCameras == 1 }
        setup.engine.apply([try setup.host.payload(setup.host.call(media: "video"))])
        await settled("the camera is released") { setup.devices.openCameras == 0 }
        #expect(setup.engine.session?.phase == .connecting, "the call goes on")
        #expect(setup.engine.session?.camera == .off)
        #expect(setup.engine.session?.videoNotice == .peerUnsupported)
        #expect(setup.engine.session?.offersCamera == false)
    }

    @Test func theVideoFieldsAreOptionalOnTheWire() throws {
        let host = VideoCallHost()
        let old = try host.payload(host.call())
        #expect(old.callerVideo == nil && old.calleeVideo == nil)
        let new = try host.payload(host.call(media: "video", video: (true, false)))
        #expect(new.callerVideo == true && new.calleeVideo == false)
        let body = try JSONSerialization.jsonObject(with: JSON.data(TaoCallAnswerRequestPayload())) as? [String: Any]
        #expect(body?["video"] as? Bool == true)
    }

    // MARK: Placing

    @Test func placingAsksForTheCameraFirst() async throws {
        let setup = Setup()
        setup.engine.host = setup.host
        setup.engine.devices = setup.devices
        setup.engine.serverSupportsVideo = true
        setup.devices.grantsCamera = false
        await setup.engine.call(accountID: setup.host.peer.accountID, video: true)
        #expect(setup.engine.cameraAccessAlert == .placing(accountID: setup.host.peer.accountID))
        #expect(setup.engine.session == nil && setup.host.requests.isEmpty, "nothing was placed")

        setup.devices.hasCamera = false
        await setup.engine.call(accountID: setup.host.peer.accountID, video: true)
        let start = try #require(setup.host.requests.first { $0.method == "POST" })
        #expect(start.body["media"] as? String == "video", "a Mac without a camera watches")
        #expect(start.body["video"] as? Bool == true)
        #expect(setup.devices.tracks.isEmpty)
    }

    @Test func aCallThatFailsToStartReleasesThePreview() async {
        let setup = Setup()
        setup.engine.host = setup.host
        setup.engine.devices = setup.devices
        setup.engine.serverSupportsVideo = true
        setup.devices.openingTime = .milliseconds(150)
        await setup.engine.call(accountID: setup.host.peer.accountID, video: true)
        #expect(setup.engine.session?.phase == .ended)
        try? await Task.sleep(for: .milliseconds(400))
        #expect(setup.devices.openCameras == 0, "also when it opened after the end")
        #expect(setup.engine.ownPicture == nil)
    }

    // MARK: Voice becomes video

    @Test func theFirstCameraAsksTheBroker() async {
        let setup = talking()
        setup.host.answers["/video"] = .failure(.server("{\"error\":\"video_unsupported\"}"))
        await setup.engine.setCameraOn(true)
        #expect(setup.host.count("/video") == 1)
        #expect(setup.devices.tracks.isEmpty, "no camera before the broker agreed")
        #expect(setup.engine.session?.phase == .talking && setup.engine.session?.camera == .off)
        #expect(setup.engine.session?.videoNotice == .peerUnsupported)

        let refused = talking()
        await refused.engine.setCameraOn(true)
        #expect(refused.engine.session?.videoNotice == .failed && refused.engine.session?.phase == .talking)

        let ended = talking()
        ended.host.answers["/video"] = .failure(.server("{\"error\":\"call_ended\"}"))
        await ended.engine.setCameraOn(true)
        #expect(ended.engine.session?.phase == .ended && ended.devices.tracks.isEmpty)
    }

    @Test func aDeniedCameraInACallChangesNothing() async {
        let setup = talking()
        setup.devices.grantsCamera = false
        await setup.engine.setCameraOn(true)
        #expect(setup.engine.cameraAccessAlert == .inCall)
        #expect(setup.host.requests.isEmpty)
        #expect(setup.engine.session?.camera == .off && setup.engine.session?.phase == .talking)
    }

    @Test func aBrokenCameraLeavesTheVoice() async {
        let setup = talking(videoInvite: true)
        setup.engine.video.isGranted = true
        setup.devices.isBroken = true
        await setup.engine.setCameraOn(true)
        await settled("said so") { setup.engine.session?.videoNotice == .failed }
        #expect(setup.engine.session?.camera == .off && setup.engine.session?.phase == .talking)
        // And the button works again.
        setup.devices.isBroken = false
        await setup.engine.setCameraOn(true)
        await settled { setup.engine.session?.camera == .on }
        setup.engine.hangUp()
        await settled { setup.devices.openCameras == 0 }
    }

    // MARK: The camera in the call

    @Test func offStopsTheCaptureAndOnStartsItAgain() async {
        let setup = await withCamera()
        #expect(setup.engine.ownPicture != nil && setup.engine.session?.hasPicture == true)
        await setup.engine.setCameraOn(false)
        #expect(setup.engine.session?.camera == .off && setup.engine.ownPicture == nil)
        await settled("the light is out") { setup.devices.openCameras == 0 }
        await setup.engine.setCameraOn(true)
        await settled { setup.devices.openCameras == 1 }
        setup.engine.hangUp()
        await settled { setup.devices.openCameras == 0 }
        #expect(setup.platform.changes.map(\.hasPicture) == [true, false, true, false])
    }

    @Test func aPausedCameraComesBackOnlyWhenItWasOn() async {
        let setup = await withCamera()
        setup.engine.pauseCamera(true, for: .appLock)
        setup.engine.pauseCamera(true, for: .background)
        await settled("held") { setup.devices.openCameras == 0 }
        #expect(setup.engine.session?.isCameraPaused == true && setup.engine.session?.camera == .on)
        setup.engine.pauseCamera(false, for: .background)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(setup.devices.openCameras == 0, "still locked")
        setup.engine.pauseCamera(false, for: .appLock)
        await settled("back") { setup.devices.openCameras == 1 }
        setup.engine.pauseCamera(true, for: .appLock)
        await setup.engine.setCameraOn(false)
        setup.engine.pauseCamera(false, for: .appLock)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(setup.devices.openCameras == 0, "the person had turned it off")
    }

    @Test func aCallScreenThatGoesAwayHoldsTheCamera() async {
        let setup = await withCamera()
        setup.engine.callScreenChanged(isShown: true)
        setup.engine.callScreenChanged(isShown: false)
        await settled("held within a second", within: .seconds(1)) { setup.devices.openCameras == 0 }
        setup.engine.callScreenChanged(isShown: true)
        await settled { setup.devices.openCameras == 1 }
        setup.engine.hangUp()
        await settled { setup.devices.openCameras == 0 }
    }

    // MARK: Released on every way out

    @Test func everyEndReleasesTheCamera() async throws {
        let ends: [(String, @MainActor (Setup) throws -> Void)] = [
            ("hang up", { $0.engine.hangUp() }),
            ("the broker ended it", { setup in
                setup.engine.apply([try setup.host.payload(setup.host.call(state: "ended", revision: 9))])
            }),
            ("the broker forgot it", { setup in
                var session = setup.engine.session
                session?.startedAt = Date().addingTimeInterval(-60)
                setup.engine.debugPresent(session)
                setup.engine.apply([])
            }),
            ("the room failed", { $0.engine.roomDisconnected(callID: "call-1", message: "network") }),
            ("the room was closed", { $0.engine.roomDisconnected(callID: "call-1", message: nil, wasClosed: true) }),
            ("a failure", { $0.engine.fail(callID: "call-1", error: TaoClientError.server("x")) }),
            ("frozen", { $0.engine.endForAccount() }),
            ("wiped", { setup in
                setup.host.account = nil
                setup.engine.accountDidChange()
            }),
            ("another account", { setup in
                setup.host.account = TaoAccount.generate()
                setup.engine.accountDidChange()
            }),
        ]
        for (name, end) in ends {
            let setup = await withCamera()
            try end(setup)
            #expect(setup.engine.session?.phase == .ended, "\(name)")
            #expect(setup.engine.session?.camera == .off && setup.engine.ownPicture == nil, "\(name)")
            await settled("released: \(name)", within: .seconds(1)) { setup.devices.openCameras == 0 }
        }
    }

    @Test func anEndWhileTheCameraOpensReleasesItToo() async {
        let setup = talking(videoInvite: true)
        setup.engine.video.isGranted = true
        setup.devices.openingTime = .milliseconds(200)
        await setup.engine.setCameraOn(true)
        #expect(setup.engine.session?.camera == .starting)
        setup.engine.hangUp()
        try? await Task.sleep(for: .milliseconds(500))
        #expect(setup.devices.openCameras == 0)
    }

    @Test func anAccountThatIsStillThereKeepsItsCall() async {
        let setup = await withCamera()
        setup.engine.accountDidChange()
        #expect(setup.engine.session?.phase == .talking)
        setup.engine.hangUp()
        await settled { setup.devices.openCameras == 0 }
    }

    @Test func aFrozenAccountWritesNoLineAndAsksNothing() async throws {
        let setup = await withCamera()
        setup.engine.endForAccount()
        try await Task.sleep(for: .milliseconds(100))
        #expect(setup.host.records.isEmpty && setup.host.count("/end") == 0)
    }

    // MARK: The peer that joins again

    @Test func aPeerThatRejoinsKeepsTheCall() async throws {
        let setup = talking()
        setup.engine.peerReturnWindow = .milliseconds(600)
        setup.engine.participantLeft(callID: "call-1", identity: setup.peerIdentity)
        #expect(setup.engine.session?.phase == .talking && setup.engine.session?.isPeerAway == true)
        #expect(setup.engine.session?.statusText == String(localized: "Connecting…"))
        setup.engine.participantJoined(callID: "call-1", identity: setup.peerIdentity)
        #expect(setup.engine.session?.isPeerAway == false)
        try await Task.sleep(for: .milliseconds(800))
        #expect(setup.engine.session?.phase == .talking)
    }

    @Test func aPeerThatDoesNotComeBackEndsTheCall() async throws {
        #expect(TaoCalls.peerReturnWindow == .seconds(8))
        let setup = talking()
        setup.engine.peerReturnWindow = .milliseconds(300)
        setup.engine.participantLeft(callID: "call-1", identity: setup.peerIdentity)
        await settled(within: .seconds(2)) { setup.engine.session?.phase == .ended }

        // The broker's word ends it at once.
        let hungUp = talking()
        hungUp.host.answers["/v1/calls"] = .success(["calls": [hungUp.host.call(state: "ended", revision: 9)]])
        hungUp.engine.participantLeft(callID: "call-1", identity: hungUp.peerIdentity)
        await settled(within: .seconds(1)) { hungUp.engine.session?.phase == .ended }

        let voice = talking(video: false)
        voice.engine.participantLeft(callID: "call-1", identity: voice.peerIdentity)
        #expect(voice.engine.session?.phase == .ended, "a voice call as before")
    }

    // MARK: The chat's line

    @Test func theRecordOfAVideoCallSaysSo() async throws {
        let setup = await withCamera()
        setup.engine.hangUp()
        await settled { setup.host.records.count == 1 }
        #expect(setup.host.records.first?.media == "video")
        for outcome in ["answered", "missed", "cancelled", "declined", "busy", "failed"] {
            let video = TaoCallRecord(callID: "c", media: "video", outcome: outcome, durationMs: 134_000)
            let audio = TaoCallRecord(callID: "c", media: "audio", outcome: outcome, durationMs: 134_000)
            #expect(video.fallbackText.hasPrefix("📹 "), "\(outcome)")
            #expect(video.label(isOutgoing: true).hasPrefix("📹 "))
            #expect(!audio.fallbackText.contains("📹"))
        }
    }

    // MARK: The stage

    @Test func aPictureFillsWhenThatCropsAThirdAtMost() {
        let phone = CGSize(width: 393, height: 852)
        #expect(TaoCallPictureLayout.fills(CGSize(width: 720, height: 1280), in: phone))
        #expect(!TaoCallPictureLayout.fills(CGSize(width: 1280, height: 720), in: phone), "a Mac's picture on a phone has bars")
        #expect(TaoCallPictureLayout.fills(CGSize(width: 1280, height: 720), in: CGSize(width: 480, height: 270)))
        #expect(TaoCallPictureLayout.fills(CGSize(width: 3, height: 2), in: CGSize(width: 1, height: 1)))
        #expect(TaoCallPictureLayout.fills(nil, in: phone))
    }

    @Test func thePreviewGoesToTheNearestCornerAndStaysInside() {
        let place = CGSize(width: 393, height: 852)
        let size = CGSize(width: 96, height: 128)
        let insets = EdgeInsets(top: 60, leading: 0, bottom: 140, trailing: 0)
        for corner in TaoCallPictureLayout.Corner.allCases {
            let center = TaoCallPictureLayout.center(of: corner, size: size, in: place, insets: insets)
            #expect(center.x - 48 >= 16 && center.x + 48 <= place.width - 16)
            #expect(center.y - 64 >= 60 + 16 && center.y + 64 <= place.height - 140 - 16)
            #expect(TaoCallPictureLayout.nearestCorner(to: center, size: size, in: place, insets: insets) == corner)
        }
    }

    // MARK: Why an unanswered call ended

    /// Rings out with the camera on, as the broker's room goes.
    private func ringingOut() async -> Setup {
        let setup = talking(videoInvite: true, phase: .calling)
        var session = setup.engine.session!
        session.serverRevision = 1
        setup.engine.debugPresent(session)
        setup.engine.video.isGranted = true
        await setup.engine.setCameraOn(true)
        await settled("the preview runs") { setup.devices.openCameras == 1 }
        return setup
    }

    private func ended(_ setup: Setup, _ reason: String) {
        var call = setup.host.call(media: "video", state: "ended", revision: 2)
        call["end_reason"] = reason
        setup.host.answers["/v1/calls"] = .success(["calls": [call]])
    }

    @Test(arguments: ["declined", "busy", "missed", "failed"], [true, false])
    func theBrokerSaysWhyTheRoomIsGone(reason: String, wasClosed: Bool) async {
        let setup = await ringingOut()
        ended(setup, reason)
        // The room goes under a call that waits in it, or before this side had joined.
        if wasClosed { setup.engine.roomDisconnected(callID: "call-1", message: "gone", wasClosed: true) }
        else { setup.engine.fail(callID: "call-1", error: TaoClientError.server("no such room")) }
        #expect(setup.engine.session?.phase == .ended && !setup.engine.isBusy, "it does not wait for the answer")
        await settled("the line is written") { !setup.host.records.isEmpty }
        #expect(setup.host.records.map(\.outcome) == [reason] && setup.engine.session?.outcome == reason)
        #expect(setup.host.count("/end") == 0, "the broker ended it itself")
        #expect((setup.engine.lastError == nil) == (reason != "failed"), "a decline is no error")
        await settled("released") { setup.devices.openCameras == 0 }
    }

    @Test func aBrokerThatNeverAnswersKeepsNothingAlive() async {
        let setup = await ringingOut()
        setup.host.isSilent = true
        setup.engine.outcomeWait = .milliseconds(600)
        setup.engine.roomDisconnected(callID: "call-1", message: "gone", wasClosed: true)
        #expect(setup.engine.session?.phase == .ended && setup.engine.room == nil && !setup.engine.isBusy)
        await settled("the camera is released") { setup.devices.openCameras == 0 }
        #expect(setup.host.records.isEmpty, "released before the line is written")
        await settled("the line is written after the limit") { setup.host.records.map(\.outcome) == ["failed"] }
        #expect(setup.engine.lastError == "gone")
        await settled("the broker is told after all") { setup.host.count("/end") == 1 }
        // The late answer changes nothing.
        ended(setup, "declined")
        setup.host.isSilent = false
        try? await Task.sleep(for: .milliseconds(200))
        #expect(setup.host.records.count == 1 && setup.engine.session?.outcome != "declined")
    }

    @Test func aCallTheBrokerDidNotEndIsEndedAsFailed() async {
        let setup = await ringingOut()
        setup.host.answers["/v1/calls"] = .success(["calls": [setup.host.call(media: "video", state: "ringing", revision: 1)]])
        setup.engine.roomDisconnected(callID: "call-1", message: "network")
        await settled("told and written") { setup.host.count("/end") == 1 && setup.host.records.map(\.outcome) == ["failed"] }
        #expect(setup.host.requests.last { $0.path.hasSuffix("/end") }?.body["reason"] as? String == "failed")
    }

    @Test func anAccountThatLeftWhileTheBrokerWasAskedWritesNothing() async {
        let setup = await ringingOut()
        setup.host.isSilent = true
        setup.engine.outcomeWait = .milliseconds(100)
        setup.engine.roomDisconnected(callID: "call-1", message: "gone", wasClosed: true)
        setup.host.account = nil
        try? await Task.sleep(for: .milliseconds(400))
        #expect(setup.host.records.isEmpty && setup.host.count("/end") == 0)
        setup.host.isSilent = false
    }

    // MARK: The Mac's window and buttons

    @Test func theMacsWindowLivesAsLongAsThePictures() async {
        let accounts = TaoAccountsHost(places: .hermetic())
        accounts.start()
        defer { withExtendedLifetime(accounts) {} }
        let model = accounts.shown
        #expect(model.isHermeticLaunch)
        let controller = TaoMacCallWindow()
        controller.attach(accounts: accounts)
        #expect(controller.window == nil)
        #expect(model.calls.debugPresentVideo(stage: "callVideo", peerAccountID: "mom", peerName: "Mom", now: Date()))
        await settled("opens") { controller.window != nil }
        #expect(controller.window?.contentMinSize == CGSize(width: 480, height: 270))
        controller.setOnTop(true)
        #expect(controller.window?.level == .floating)
        #expect(!TaoMacCallSettings.isOnTop(isHermetic: true), "a hermetic launch keeps nothing")
        controller.window?.performClose(nil)
        #expect(model.calls.session?.phase == .ended, "closing the window hangs up")
        await settled("closes") { controller.window == nil }
        #expect(!model.calls.debugPresentVideo(stage: "call", peerAccountID: "mom", peerName: "Mom", now: Date()))
    }

    @Test func aChatOffersVideoOnlyToAPersonOnAServerWithIt() throws {
        let model = TaoClientModel()
        func contact(_ kind: String) throws -> TaoContact {
            let entry = try JSONDecoder().decode(RosterContactPayload.self, from: Data(
                #"{"account_id":"\#(kind)","display_name":"\#(kind)","encryption_public_key":"e","signing_public_key":"s","active_device_ids":[],"kind":"\#(kind)","created_at":1,"updated_at":2,"accepts_calls":true}"#.utf8))
            return TaoClientModel.debugContact(fromRoster: entry)
        }
        let (person, bot) = (try contact("person"), try contact("bot"))
        model.supportsCalls = true
        #expect(model.canCall(person) && !model.canVideoCall(person))
        model.calls.serverSupportsVideo = true
        #expect(model.canVideoCall(person))
        #expect(model.canCall(bot) && !model.canVideoCall(bot))
        model.supportsCalls = false
        #expect(!model.canVideoCall(person))
    }
}
