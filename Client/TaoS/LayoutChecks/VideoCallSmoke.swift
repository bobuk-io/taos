// The Apple clients' call engine with video against a disposable loopback broker and a real
// livekit-server (video_call_smoke.py): docs/protocol.md "Video". Two engines, each with a drawn
// camera, in one process. Never uses a user's model, keychain, microphone or camera.
import CryptoKit
import Foundation
import LiveKit
@testable import TaoS

/// What a call screen's view is to LiveKit: without one its adaptive stream stops the picture.
final class Screen: NSObject, VideoRenderer, @unchecked Sendable {
    @MainActor var isAdaptiveStreamEnabled: Bool { true }
    @MainActor var adaptiveStreamSize: CGSize { CGSize(width: 1280, height: 720) }
    nonisolated(unsafe) private(set) var hasPicture = false
    func render(frame: VideoFrame) { hasPicture = true }
}

/// What each call had come to at the moment it ended; nil while only the broker knows.
@MainActor
final class Ends: TaoCallPlatform {
    var outcomes: [String?] = []
    func callDidStartOutgoing(_ session: TaoCallSession) {}
    func callDidReceiveIncoming(_ session: TaoCallSession) {}
    func callDidConnect(_ session: TaoCallSession) {}
    func callDidEnd(_ session: TaoCallSession) { outcomes.append(session.outcome) }
    func callWillJoinRoom() {}
    var canAskForMicrophone: Bool { false }
}

@MainActor
final class Side: TaoCallHost {
    let name: String
    let scope = TaoAppScope.hermetic()
    let account = TaoAccount.generate()
    let deviceID: String
    let client: TaoServerClient
    let engine = TaoCallEngine()
    let devices = TaoSyntheticCallDevices()
    var peers: [TaoCallPeer] = []
    var notes: [String] = []
    var records: [TaoCallRecord] = []
    var paths: [String] = []
    /// An app from before video: its answers say nothing about it.
    var isOldApp = false
    /// The broker's `camera_granted` read as false: LiveKit did not take the new permission.
    var losesGrant = false
    private var poll: Task<Void, Never>?
    private let screen = Screen()
    private weak var shown: RemoteVideoTrack?

    init(name: String, client: TaoServerClient) {
        self.name = name
        self.client = client
        deviceID = "\(name)-device"
        engine.host = self
        engine.devices = devices
        engine.serverSupportsVideo = true
        Task { [weak self] in
            while let self {
                self.show()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func show() {
        guard let track = engine.peerPicture as? RemoteVideoTrack, track !== shown else { return }
        shown = track
        let screen = self.screen
        Task.detached { track.add(videoRenderer: screen) }
    }

    var callAccount: TaoAccount? { account }
    var callDeviceID: String { deviceID }

    func callRequest<T: Decodable>(method: String, path: String, body: Data) async throws -> T {
        paths.append("\(method) \(path)")
        let body = isOldApp && path.hasSuffix("/answer") ? Data("{}".utf8) : body
        if losesGrant, path.hasSuffix("/video") {
            var answer: TaoCallVideoJoinPayload = try await client.signedRequest(
                method: method, path: path, body: body, account: account, deviceID: deviceID)
            answer.cameraGranted = false
            return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(answer))
        }
        return try await client.signedRequest(method: method, path: path, body: body, account: account, deviceID: deviceID)
    }

    func callPeer(accountID: String) -> TaoCallPeer? { peers.first { $0.accountID == accountID } }
    func recordCall(_ record: TaoCallRecord, peerAccountID: String) async { records.append(record) }
    func callIsBlocked(_ accountID: String) -> Bool { false }
    func callNote(_ line: String) { notes.append(line) }

    var asPeer: TaoCallPeer {
        TaoCallPeer(accountID: account.accountID, name: name, encryptionPublicKey: account.encryptionPublicKey,
                    signingPublicKey: account.signingPublicKey)
    }

    /// The app's inbox loop: it reads the calls while none is on.
    func startPolling() {
        poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, !self.engine.isBusy else { continue }
                if let listed: TaoCallsResponsePayload = try? await self.client.signedRequest(
                    method: "GET", path: "/v1/calls", body: Data(), account: self.account, deviceID: self.deviceID) {
                    self.engine.apply(listed.calls)
                }
            }
        }
    }

    func stopPolling() { poll?.cancel() }

    /// For a check that failed.
    var state: String {
        let session = engine.session
        let remote = engine.room?.remoteParticipants.values.flatMap { participant in
            participant.trackPublications.values.compactMap { $0 as? RemoteTrackPublication }.map {
                "\(participant.identity?.stringValue.suffix(12) ?? "?") \($0.source) subscribed \($0.isSubscribed) muted \($0.isMuted)"
            }
        } ?? []
        return "\(name): \(String(describing: session?.phase)) camera \(String(describing: session?.camera)) peer \(String(describing: session?.peerCamera)) away \(session?.isPeerAway ?? false)"
            + " size \(String(describing: engine.peerPictureSize)) published \(publishedCameras) open \(devices.openCameras)"
            + " room \(String(describing: engine.room?.connectionState)) remote \(remote) notes \(notes) notice \(String(describing: session?.videoNotice))"
    }

    var publishedCameras: Int { engine.room?.localParticipant.localVideoTracks.count { !$0.isMuted } ?? 0 }
    /// The other side's picture is on screen and its frames were opened: the size comes with a decoded one.
    var sees: Bool { engine.session?.peerCamera == .on && engine.peerPictureSize != nil }
}

@main @MainActor struct VideoCallSmoke {
    static var sides: [Side] = []
    static var url = "", listenerURL = "", key = "", secret = ""

    static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        (url, key, secret) = (CommandLine.arguments[1], CommandLine.arguments[2], CommandLine.arguments[3])
        listenerURL = CommandLine.arguments[5]
        precondition(URL(string: url)?.host == "127.0.0.1", "The smoke may only contact its own loopback broker")
        let client = TaoServerClient(serverURL: url, scope: .hermetic())
        let info = try await client.serverInfo()
        check(info.capabilities?.contains(TaoCalls.videoCapability) == true, "the broker lists no calls-video")
        let (anna, boris) = (Side(name: "anna", client: client), Side(name: "boris", client: client))
        for side in [anna, boris] {
            // The broker takes new accounts by invitation only; the operator's token stands in for one.
            var registration = URLRequest(url: URL(string: url + "/v1/accounts")!)
            registration.httpMethod = "POST"
            registration.httpBody = try JSON.data(side.account.registration(displayName: side.name))
            registration.setValue("application/json", forHTTPHeaderField: "content-type")
            registration.setValue(CommandLine.arguments[4], forHTTPHeaderField: "x-tao-admin-token")
            let (answer, response) = try await URLSession.shared.data(for: registration)
            check((response as? HTTPURLResponse)?.statusCode ?? 0 < 300, String(decoding: answer, as: UTF8.self))
            let _: DeviceResponsePayload = try await client.signedJSON(
                method: "POST", path: "/v1/devices", payload: DeviceRegistrationRequest(deviceID: side.deviceID, label: side.name),
                account: side.account, deviceID: side.deviceID)
        }
        for (side, other) in [(anna, boris), (boris, anna)] {
            let _: SubscriptionResponsePayload = try await client.signedJSON(
                method: "POST", path: "/v1/subscriptions/request",
                payload: SubscriptionRequestPayload(targetAccountID: other.account.accountID), account: side.account, deviceID: side.deviceID)
            side.peers = [other.asPeer]
            side.startPolling()
        }
        sides = [anna, boris]
        try await videoFromTheStart(anna, boris)
        try await voiceBecomesVideo(anna, boris)
        try await rejoinWithANewToken(anna, boris)
        try await anOldApp(anna, boris)
        try await declined(anna, boris)
        boris.stopPolling()
        try await hostileTracks(anna, boris, encrypted: true)
        try await hostileTracks(anna, boris, encrypted: false)
        print("Video call smoke passed")
    }

    // MARK: Scenarios

    static func videoFromTheStart(_ anna: Side, _ boris: Side) async throws {
        async let placed: Void = anna.engine.call(accountID: boris.account.accountID, video: true)
        try await until("anna's preview runs while it rings") { anna.engine.ownPicture != nil }
        try await until("boris rings") { boris.engine.session?.phase == .ringing }
        check(boris.engine.session?.isVideoInvite == true, "the ring does not say video")
        check(boris.devices.cameraRequests == 0, "ringing touched the camera")
        await placed
        check(anna.publishedCameras == 0, "the camera was published before the answer")
        await boris.engine.answer(withCamera: true)
        try await until("both see each other") { anna.sees && boris.sees }
        try await until("the sizes are right") { anna.engine.peerPictureSize == CGSize(width: 1280, height: 720) }
        print("video from the start: both pictures decoded")

        await anna.engine.setCameraOn(false)
        try await until("anna's light is out", within: 1) { anna.devices.openCameras == 0 }
        try await until("boris sees no camera") { boris.engine.session?.peerCamera == .off && boris.engine.peerPicture == nil }
        await anna.engine.setCameraOn(true)
        try await until("anna is back") { boris.sees && anna.devices.openCameras == 1 }
        boris.engine.pauseCamera(true, for: .appLock)
        try await until("a locked phone sends nothing") { anna.engine.session?.peerCamera == .off && boris.devices.openCameras == 0 }
        boris.engine.pauseCamera(false, for: .appLock)
        try await until("unlocked") { anna.sees }
        check(!anna.paths.contains { $0.hasSuffix("/video") } && !boris.paths.contains { $0.hasSuffix("/video") },
              "a video call asked for a permission it had")
        print("camera off, on, held and back")

        for (scenario, name) in [(SimulateScenario.quickReconnect, "quick"), (.fullReconnect, "full")] {
            try await anna.engine.room?.debug_simulate(scenario: scenario)
            try await Task.sleep(for: .milliseconds(500))
            try await until("\(name) reconnect", within: 20) { anna.sees && boris.sees && anna.publishedCameras == 1 }
            check(anna.engine.session?.phase == .talking && boris.engine.session?.phase == .talking, "the \(name) reconnect ended the call")
        }
        print("a quick and a full reconnect keep both pictures")

        // LiveKit publishes the camera again by itself just when the person turns it off, and on again.
        try await anna.engine.room?.debug_simulate(scenario: .fullReconnect)
        await anna.engine.setCameraOn(false)
        try await Task.sleep(for: .seconds(3))
        check(anna.devices.openCameras == 0 && boris.engine.session?.peerCamera != .on, "the reconnect turned the camera on again")
        await anna.engine.setCameraOn(true)
        try await until("anna is back after the reconnect") { boris.sees && anna.publishedCameras == 1 }
        print("a camera turned off during a reconnect stays off")
        let listener = Room()
        let screen = Screen()
        let room = anna.engine.room!.name!
        try await listener.connect(url: listenerURL, token: token(identity: "eavesdropper:x", room: room))
        try await until("the eavesdropper gets a track") {
            listener.remoteParticipants.values.flatMap(\.videoTracks).contains { $0.track != nil }
        }
        for publication in listener.remoteParticipants.values.flatMap(\.videoTracks) {
            if let track = publication.track as? RemoteVideoTrack { await Task.detached { track.add(videoRenderer: screen) }.value }
        }
        try await Task.sleep(for: .seconds(3))
        check(!screen.hasPicture, "a picture was readable without the call's key")
        await listener.disconnect()
        print("a participant without the key: no picture")
        try await end(anna, by: boris)
        check(anna.records.last?.media == "video" && anna.records.last?.outcome == "answered", "the record \(String(describing: anna.records.last))")
        print("the end releases both cameras; the record says video")
    }

    static func voice(_ anna: Side, _ boris: Side) async throws {
        await anna.engine.call(accountID: boris.account.accountID)
        try await until("boris rings") { boris.engine.session?.phase == .ringing }
        check(boris.engine.session?.isVideoInvite == false, "a voice call rings as video")
        await boris.engine.answer()
        try await until("both talk") { anna.engine.session?.phase == .talking && boris.engine.session?.phase == .talking }
    }

    static func voiceBecomesVideo(_ anna: Side, _ boris: Side) async throws {
        let before = (anna.devices.cameraRequests, boris.devices.cameraRequests)
        try await voice(anna, boris)
        try await until("both offer a camera") { anna.engine.offersCamera && boris.engine.offersCamera }
        check((anna.devices.cameraRequests, boris.devices.cameraRequests) == before, "a voice call touched a camera")
        await boris.engine.setCameraOn(true)
        try await until("anna sees boris") { anna.sees }
        check(anna.engine.session?.videoNotice == .peerStarted, "anna was not told")
        check(anna.engine.session?.camera == .off && anna.devices.openCameras == 0, "anna's camera came on by itself")
        await anna.engine.setCameraOn(true)
        try await until("boris sees anna") { boris.sees && anna.sees }
        check(!boris.engine.session!.isPeerAway, "nobody had to rejoin")
        try await end(boris, by: anna)
        check(anna.records.last?.media == "video", "the record of an upgraded call")
        print("voice became video, from the callee and then the caller")
    }

    static func rejoinWithANewToken(_ anna: Side, _ boris: Side) async throws {
        try await voice(anna, boris)
        try await until("both offer a camera") { anna.engine.offersCamera && boris.engine.offersCamera }
        anna.losesGrant = true
        defer { anna.losesGrant = false }
        let first = anna.engine.room
        await anna.engine.setCameraOn(true)
        check(anna.engine.room !== first, "anna did not join again")
        try await until("boris sees anna after the rejoin") { boris.sees }
        try await Task.sleep(for: .seconds(1))
        check(anna.engine.session?.phase == .talking && boris.engine.session?.phase == .talking, "the rejoin ended the call")
        check(boris.engine.session?.isPeerAway == false, "boris still waits")
        // Now both ways, boris rejoining while anna's camera is on.
        boris.losesGrant = true
        defer { boris.losesGrant = false }
        await boris.engine.setCameraOn(true)
        try await until("both see each other after two rejoins") { anna.sees && boris.sees }
        try await end(anna, by: boris)
        print("camera_granted false: both joined again and kept the call")
    }

    static func anOldApp(_ anna: Side, _ boris: Side) async throws {
        boris.isOldApp = true
        defer { boris.isOldApp = false }
        await anna.engine.call(accountID: boris.account.accountID, video: true)
        try await until("boris rings") { boris.engine.session?.phase == .ringing }
        check(anna.devices.openCameras == 1, "no preview")
        await boris.engine.answer()
        try await until("anna learns it") { anna.engine.session?.videoNotice == .peerUnsupported }
        try await until("the camera is released", within: 1) { anna.devices.openCameras == 0 }
        check(!anna.engine.offersCamera && anna.publishedCameras == 0, "a dead camera button")
        try await until("the voice call goes on") { anna.engine.session?.phase == .talking }
        try await end(boris, by: anna)
        print("an app without video: a voice call, the camera released")
    }

    /// The decline deletes the room, mostly before anna reads the calls again.
    static func declined(_ anna: Side, _ boris: Side) async throws {
        let ends = Ends()
        anna.engine.platform = ends
        defer { anna.engine.platform = nil }
        for attempt in 1...6 {
            anna.records = []
            await anna.engine.call(accountID: boris.account.accountID, video: attempt % 2 == 0)
            try await until("boris rings") { boris.engine.session?.phase == .ringing }
            boris.engine.decline()
            try await until("anna's call ends") { anna.engine.session?.phase == .ended }
            try await until("the line is written") { !anna.records.isEmpty }
            check(anna.records.map(\.outcome) == ["declined"], "a decline was recorded as \(anna.records.map(\.outcome))")
            try await until("released") { anna.devices.openCameras == 0 }
            anna.engine.dismissEnded()
            boris.engine.dismissEnded()
        }
        print("six declines recorded as declined; the room went first \(ends.outcomes.count { $0 == nil }) times")
    }

    /// Boris's place in the room is taken by a hand-made participant with a token that allows
    /// everything, as only the media server's operator could make one.
    static func hostileTracks(_ anna: Side, _ boris: Side, encrypted: Bool) async throws {
        anna.notes = []
        await anna.engine.call(accountID: boris.account.accountID, video: true)
        let callID = anna.engine.session!.id
        let listed: TaoCallsResponsePayload = try await boris.callRequest(method: "GET", path: "/v1/calls", body: Data())
        let invite = TaoCallInvitePayload.opened(from: listed.calls.first { $0.callID == callID }!, account: boris.account, signingPublicKey: anna.account.signingPublicKey,
                                                 chains: boris.scope.keyChains)!
        let join: TaoCallJoinPayload = try await boris.callRequest(
            method: "POST", path: "/v1/calls/\(callID)/answer", body: JSON.data(TaoCallAnswerRequestPayload()))
        let encryption: EncryptionOptions? = encrypted ? .sharedKey(invite.key) : nil
        let peer = try await participant("\(boris.account.accountID):\(boris.deviceID)", join: join, encryption: encryption)
        let stranger = try await participant("stranger:device", join: join, encryption: .sharedKey(invite.key))
        try await publish(stranger, .camera)
        if encrypted {
            try await publish(peer, .screenShareVideo)
            try await publish(peer, .camera)
            try await until("anna sees the one camera") { anna.sees }
            try await publish(peer, .camera)
        } else {
            try await publish(peer, .camera)
        }
        try await until("the refusals are noted") { anna.notes.count >= (encrypted ? 3 : 2) }
        for name in ["", " after a reconnect"] {
            if !name.isEmpty {
                try await anna.engine.room?.debug_simulate(scenario: .quickReconnect)
                try await Task.sleep(for: .seconds(2))
            }
            let subscribed = anna.engine.room!.remoteParticipants.values.flatMap(\.trackPublications.values)
                .compactMap { $0 as? RemoteTrackPublication }.filter { $0.isSubscribed || $0.track != nil }
            check(subscribed.count == (encrypted ? 1 : 0), "subscribed to \(subscribed.map { "\($0.source) \($0.encryptionType)" })\(name)")
            check(subscribed.allSatisfy { $0.source == .camera && $0.encryptionType != .none }, "the wrong track\(name)")
        }
        if !encrypted { check(anna.engine.peerPicture == nil && anna.engine.session?.peerCamera != .on, "an open picture was shown") }
        print("\(encrypted ? "foreign, second and screen tracks" : "an unencrypted camera"): refused — \(anna.notes)")
        // The peer goes for good: the call ends after the wait, with the camera released.
        anna.engine.peerReturnWindow = .seconds(1)
        await peer.disconnect()
        try await until("anna waits") { anna.engine.session?.isPeerAway == true }
        try await until("the wait ends the call") { anna.engine.session?.phase == .ended }
        try await until("released", within: 1) { anna.devices.openCameras == 0 }
        await stranger.disconnect()
        anna.engine.dismissEnded()
        try await until("anna is free") { !anna.engine.isBusy }
    }

    // MARK: Tools

    static func end(_ other: Side, by side: Side) async throws {
        side.engine.hangUp()
        try await until("both cameras are released", within: 1.5) { side.devices.openCameras == 0 }
        try await until("the other side ends too") { other.engine.session.map { $0.phase == .ended } ?? true }
        try await until("its camera is released", within: 1) { other.devices.openCameras == 0 }
        check(other.engine.peerPicture == nil && side.engine.peerPicture == nil, "a picture stayed")
        side.engine.dismissEnded()
        other.engine.dismissEnded()
        try await Task.sleep(for: .milliseconds(600))
    }

    static func participant(_ identity: String, join: TaoCallJoinPayload, encryption: EncryptionOptions?) async throws -> Room {
        let room = Room()
        try await room.connect(url: join.livekit.url, token: token(identity: identity, room: join.livekit.room),
                               connectOptions: ConnectOptions(autoSubscribe: false),
                               roomOptions: RoomOptions(encryptionOptions: encryption))
        return room
    }

    static func publish(_ room: Room, _ source: Track.Source) async throws {
        let track = await TaoSyntheticPicture.track(size: CGSize(width: 640, height: 360), hue: 0.1, source: source)
        try await track.start()
        try await room.localParticipant.publish(videoTrack: track, options: VideoPublishOptions(simulcast: false))
    }

    static func token(identity: String, room: String) throws -> String {
        func encoded(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let now = Int(Date().timeIntervalSince1970)
        let claims: [String: Any] = ["iss": key, "sub": identity, "nbf": now - 5, "exp": now + 600,
                                     "video": ["room": room, "roomJoin": true, "canPublish": true, "canSubscribe": true]]
        let head = encoded(Data(#"{"alg":"HS256","typ":"JWT"}"#.utf8)) + "." + encoded(try JSONSerialization.data(withJSONObject: claims))
        return head + "." + encoded(Data(HMAC<SHA256>.authenticationCode(for: Data(head.utf8), using: SymmetricKey(data: Data(secret.utf8)))))
    }

    static func until(_ what: String, within seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                for side in sides { print(side.state) }
                fatalError("timed out: \(what)")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    static func check(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }
}
