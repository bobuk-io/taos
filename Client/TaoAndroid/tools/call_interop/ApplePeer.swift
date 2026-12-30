// The Apple clients' own call engine (TaoCalls.swift, TaoCallVideo.swift) as the other side of the Android
// interop test (call_interop.py). It takes one JSON command a line on stdin and answers each with its state.
// The microphone is a tone from LiveKit's manual rendering mode and the camera a drawing: no device, keychain,
// user database or production server is touched.
import AVFoundation
import CryptoKit
import Foundation
import LiveKit
@testable import TaoS

/// A 440 Hz sine where the microphone would be. Manual rendering opens no audio device.
final class ToneSource: AudioEngineObserver, @unchecked Sendable {
    var next: (any AudioEngineObserver)?
    nonisolated(unsafe) static var frequency = 440.0
    private let node: AVAudioSourceNode

    init() {
        var phase = 0.0
        node = AVAudioSourceNode(format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!) { _, _, count, list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            for frame in 0..<Int(count) {
                let value = Float(sin(phase) * 0.4)
                phase += 2 * Double.pi * ToneSource.frequency / 48_000
                if phase > 2 * Double.pi { phase -= 2 * Double.pi }
                for buffer in buffers { buffer.mData?.assumingMemoryBound(to: Float.self)[frame] = value }
            }
            return noErr
        }
    }

    func engineDidCreate(_ engine: AVAudioEngine) -> Int { engine.attach(node); return 0 }
    func engineWillRelease(_ engine: AVAudioEngine) -> Int { engine.detach(node); return 0 }
    func engineWillConnectInput(_ engine: AVAudioEngine, src _: AVAudioNode?, dst: AVAudioNode, format: AVAudioFormat,
                                context _: [AnyHashable: Any]) -> Int {
        engine.connect(node, to: dst, format: format)
        return 0
    }
}

/// What is heard of the other side: how loud, and at which pitch.
final class Ear: NSObject, AudioRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var rate = 48_000.0

    func render(pcmBuffer: AVAudioPCMBuffer) {
        let count = Int(pcmBuffer.frameLength)
        var next: [Float] = []
        if let floats = pcmBuffer.floatChannelData {
            next = (0..<count).map { floats[0][$0 * pcmBuffer.stride] }
        } else if let words = pcmBuffer.int16ChannelData {
            next = (0..<count).map { Float(words[0][$0 * pcmBuffer.stride]) / 32768 }
        }
        lock.withLock {
            rate = pcmBuffer.format.sampleRate
            samples.append(contentsOf: next)
            samples = Array(samples.suffix(Int(rate)))
        }
    }

    func reset() { lock.withLock { samples = [] } }

    /// The last second: its level, and its pitch by zero crossings.
    var heard: (level: Double, pitch: Double) {
        lock.withLock {
            guard samples.count > 1000 else { return (0, 0) }
            let level = sqrt(samples.reduce(0) { $0 + Double($1 * $1) } / Double(samples.count))
            let rises = zip(samples, samples.dropFirst()).count { $0 < 0 && $1 >= 0 }
            return (level, Double(rises) * rate / Double(samples.count))
        }
    }
}

final class Eye: NSObject, VideoRenderer, @unchecked Sendable {
    @MainActor var isAdaptiveStreamEnabled: Bool { true }
    @MainActor var adaptiveStreamSize: CGSize { CGSize(width: 1280, height: 720) }
    private let lock = NSLock()
    private var count = 0
    func render(frame: VideoFrame) { lock.withLock { count += 1 } }
    var frames: Int { lock.withLock { count } }
}

/// Opens every `tao.call` packet of the room, as the engine does for an agent's.
final class PacketReader: NSObject, RoomDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    private var encryptions: [String] = []
    let key: String, callID: String
    init(key: String, callID: String) { (self.key, self.callID) = (key, callID) }
    var opened: [String] { lock.withLock { texts } }
    var seals: [String] { lock.withLock { encryptions } }

    func room(_ room: Room, participant: RemoteParticipant?, didReceiveData data: Data, forTopic topic: String, encryptionType: EncryptionType) {
        // LiveKit for Swift reads the sender from inside the sealed packet, where Android's LiveKit does not write it,
        // and then names nobody: TaoS on Apple skips such a packet. Only agents are sent any, and theirs do name it.
        guard topic == TaoCallData.topic,
              let identity = (participant ?? room.remoteParticipants.values.first)?.identity?.stringValue else { return }
        let text = TaoCallData.open(data, callKey: key, callID: callID, senderIdentity: identity).map { String(decoding: $0, as: UTF8.self) }
        lock.withLock {
            texts.append(text ?? "unreadable")
            encryptions.append(encryptionType == .gcm ? "gcm" : "other")
        }
    }
}

@MainActor
final class Peer: TaoCallHost {
    let scope = TaoAppScope.hermetic()
    let account = TaoAccount.generate()
    let deviceID = "apple-device"
    let client: TaoServerClient
    let engine = TaoCallEngine()
    let devices = TaoSyntheticCallDevices()
    var peers: [TaoCallPeer] = []
    var notes: [String] = []
    var records: [TaoCallRecord] = []
    var isOldApp = false
    let ear = Ear(), eye = Eye()
    private var packets: PacketReader?
    private weak var shown: RemoteVideoTrack?
    private weak var played: RemoteAudioTrack?

    init(url: String) {
        client = TaoServerClient(serverURL: url, scope: scope)
        engine.host = self
        engine.devices = devices
        devices.publishesMicrophone = true
        engine.serverSupportsVideo = true
        engine.ringback.isAudioSessionReady = false
        Task { while true { attach(); try? await Task.sleep(for: .milliseconds(50)) } }
        Task {
            while true {
                try? await Task.sleep(for: .milliseconds(200))
                guard !engine.isBusy, let listed: TaoCallsResponsePayload = try? await callRequest(method: "GET", path: "/v1/calls", body: Data()) else { continue }
                engine.apply(listed.calls)
            }
        }
    }

    private func attach() {
        if let track = engine.peerPicture as? RemoteVideoTrack, track !== shown {
            shown = track
            let eye = eye
            Task.detached { track.add(videoRenderer: eye) }
        }
        let audio = engine.peerParticipant?.audioTracks.compactMap { $0.track as? RemoteAudioTrack }.first
        if let audio, audio !== played {
            played = audio
            ear.reset()
            audio.add(audioRenderer: ear)
        }
        if let room = engine.room, let session = engine.session, packets?.callID != session.id {
            let reader = PacketReader(key: session.key, callID: session.id)
            packets = reader
            room.add(delegate: reader)
        }
    }

    var callAccount: TaoAccount? { account }
    var callDeviceID: String { deviceID }
    func callRequest<T: Decodable>(method: String, path: String, body: Data) async throws -> T {
        let body = isOldApp && path.hasSuffix("/answer") ? Data("{}".utf8) : body
        return try await client.signedRequest(method: method, path: path, body: body, account: account, deviceID: deviceID)
    }
    func callPeer(accountID: String) -> TaoCallPeer? { peers.first { $0.accountID == accountID } }
    func recordCall(_ record: TaoCallRecord, peerAccountID: String) async { records.append(record) }
    func callIsBlocked(_ accountID: String) -> Bool { false }
    func callNote(_ line: String) { notes.append(line) }

    func register(adminToken: String) async throws {
        var registration = URLRequest(url: URL(string: client.serverURL + "/v1/accounts")!)
        registration.httpMethod = "POST"
        registration.httpBody = try JSON.data(account.registration(displayName: "Apple"))
        registration.setValue("application/json", forHTTPHeaderField: "content-type")
        registration.setValue(adminToken, forHTTPHeaderField: "x-tao-admin-token")
        let (answer, response) = try await URLSession.shared.data(for: registration)
        guard (response as? HTTPURLResponse)?.statusCode ?? 500 < 300 else { fatalError(String(decoding: answer, as: UTF8.self)) }
        let _: DeviceResponsePayload = try await client.signedJSON(
            method: "POST", path: "/v1/devices", payload: DeviceRegistrationRequest(deviceID: deviceID, label: "apple"), account: account, deviceID: deviceID)
    }

    func run(_ command: [String: Any]) async throws {
        switch command["do"] as? String {
        case "meet":
            let peer = TaoCallPeer(accountID: command["account_id"] as! String, name: "Android",
                                   encryptionPublicKey: command["encryption_public_key"] as! String,
                                   signingPublicKey: command["signing_public_key"] as? String)
            peers = [peer]
            let _: SubscriptionResponsePayload = try await client.signedJSON(
                method: "POST", path: "/v1/subscriptions/request", payload: SubscriptionRequestPayload(targetAccountID: peer.accountID),
                account: account, deviceID: deviceID)
        case "call": Task { await engine.call(accountID: peers[0].accountID, video: command["video"] as? Bool ?? false) }
        case "answer": await engine.answer(withCamera: command["camera"] as? Bool ?? false)
        case "decline": engine.decline()
        case "hangup": engine.hangUp()
        case "camera": await engine.setCameraOn(command["on"] as! Bool)
        case "mute": engine.setMuted(command["on"] as! Bool)
        case "old": isOldApp = command["on"] as! Bool
        case "reconnect":
            try await engine.room?.debug_simulate(scenario: command["full"] as? Bool == true ? .fullReconnect : .quickReconnect)
        case "packet":
            guard let room = engine.room, let session = engine.session, let local = room.localParticipant.identity?.stringValue else { return }
            let packet = try TaoCallData.seal(Data((command["text"] as! String).utf8), callKey: session.key, callID: session.id, senderIdentity: local)
            try await room.localParticipant.publish(data: packet, options: DataPublishOptions(topic: TaoCallData.topic, reliable: true))
        default: break
        }
    }

    var state: [String: Any] {
        let session = engine.session
        let heard = ear.heard
        return [
            "account_id": account.accountID, "device_id": deviceID,
            "encryption_public_key": account.encryptionPublicKey, "signing_public_key": account.signingPublicKey,
            "call_id": session?.id ?? "", "phase": session.map { "\($0.phase)" } ?? "none", "outcome": session?.outcome ?? "",
            "video_invite": session?.isVideoInvite ?? false,
            "camera": session.map { "\($0.camera)" } ?? "off", "peer_camera": session.map { "\($0.peerCamera)" } ?? "none",
            "peer_microphone": session?.peerMicrophone.map { "\($0)" } ?? "unknown", "peer_away": session?.isPeerAway ?? false,
            "notice": session?.videoNotice.map { "\($0)" } ?? "",
            "picture": engine.peerPictureSize.map { "\(Int($0.width))x\(Int($0.height))" } ?? "", "frames": eye.frames,
            "level": heard.level, "pitch": heard.pitch, "packets": packets?.opened ?? [], "packet_seals": packets?.seals ?? [],
            "agent": session?.agent.map { "\($0.state)" } ?? "", "error": engine.lastError ?? "", "notes": notes,
            "records": records.map { ["media": $0.media, "outcome": $0.outcome, "duration_ms": $0.durationMs ?? 0] },
            "senders": engine.room?.localParticipant.trackPublications.count ?? 0,
        ]
    }
}

@main @MainActor struct ApplePeer {
    static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let url = CommandLine.arguments[1]
        precondition(URL(string: url)?.host == "127.0.0.1", "only this test's own loopback broker")
        try AudioManager.shared.setManualRenderingMode(true)
        AudioManager.shared.set(engineObservers: [ToneSource()])
        let peer = Peer(url: url)
        try await peer.register(adminToken: CommandLine.arguments[2])
        say(peer)
        for try await line in FileHandle.standardInput.bytes.lines {
            guard let command = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            var failure = ""
            do { try await peer.run(command) } catch { failure = "\(error)" }
            say(peer, failure: failure)
        }
    }

    /// The answer's marker keeps it apart from anything LiveKit prints.
    static func say(_ peer: Peer, failure: String = "") {
        var state = peer.state
        state["failure"] = failure
        print("PEER " + String(decoding: try! JSONSerialization.data(withJSONObject: state), as: UTF8.self))
    }
}
