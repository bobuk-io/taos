//
//  TaoCalls.swift
//  TaoS
//
//  Voice and video calls (docs/protocol.md "Calls"), shared by the Mac and the iPhone: the broker's wire types,
//  the call line a chat shows, and `TaoCallEngine`, which rings, answers and talks. The audio goes
//  through LiveKit with frame encryption under a key only the two parties know: the caller seals it
//  into the invite, an ordinary encrypted envelope the broker carries but cannot open.
//
//  The engine knows nothing of either model: each one is its `TaoCallHost` (signed requests, the
//  keys, the contacts, the call line in the chat), and each platform adds its own surface as the
//  `TaoCallPlatform` — CallKit and PushKit on the iPhone, a ringtone and the dock on the Mac. The
//  pictures of a call — the cameras, the turn from voice to video — are in TaoCallVideo.swift.
//

import AVFoundation
import Foundation
import LiveKit

nonisolated enum TaoCalls {
    /// `GET /v1/server-info` lists it when the broker has a LiveKit server.
    static let capability = "calls"
    /// Beside `calls`: this broker's calls can have video (docs/protocol.md "Video").
    static let videoCapability = "calls-video"
    static let inviteKind = "tao-silence-call"
    static let audio = "audio"
    static let video = "video"
    /// An ended call stays on screen this long before the call view goes away.
    static let endedLinger: Duration = .seconds(2)
    /// A call the broker no longer lists is over, but only once it has had time to appear there:
    /// an inbox poll that started before `POST /v1/calls` answered does not know the call yet.
    static let missingGrace: TimeInterval = 10
    /// While a call is on, the engine reads `GET /v1/calls` this often itself: an iPhone woken by
    /// PushKit has no inbox loop running, and an answer elsewhere has to stop the ringing soon.
    static let watchInterval: Duration = .milliseconds(1500)
    /// The other side in the room this long without a microphone track has none: its access is off
    /// or its device failed. Sooner would flash "off" before an ordinary track is published.
    static let peerMicrophoneGrace: Duration = .seconds(3)
    /// In a call that can have video, the other side may leave the room only to join it again with a
    /// token that allows its camera.
    static let peerReturnWindow: Duration = .seconds(8)
    /// How long the line of a call that ended without a word waits for the broker's (`finishAsking`).
    static let outcomeWait: Duration = .seconds(3)
    /// How long LiveKit may take to tell this device that it may publish its camera.
    static let cameraPermissionWait: Duration = .seconds(3)
    /// A connection lost this long pauses the picture on screen.
    static let pictureLostGrace: Duration = .seconds(5)
    static let videoNoticeTime: Duration = .seconds(5)

    /// docs/protocol.md `accepts_calls`: a person can always be called, a bot only when it said it
    /// takes calls — a broker that does not say reads as no.
    static func offersCall(isBot: Bool, acceptsCalls: Bool?) -> Bool {
        !isBot || acceptsCalls == true
    }
}

/// Who and what in a call's LiveKit room counts (docs/client.md "Calls"): the broker mints
/// every identity as `<account_id>:<device_id>` and could put anyone in the room, so only the call's
/// peer — its known device once there is one — moves the call, and only frame-encrypted audio plays.
nonisolated enum TaoCallRoomPolicy {
    static func isPeer(_ identity: String?, peerAccountID: String, peerDeviceID: String?) -> Bool {
        guard let identity, identity.hasPrefix(peerAccountID + ":") else { return false }
        let device = identity.dropFirst(peerAccountID.count + 1)
        guard !device.isEmpty else { return false }
        return peerDeviceID.map { device == $0 } ?? true
    }

    /// LiveKit plays a track without encryption as it is: such a track is unsubscribed instead.
    static func takesTrack(encryption: EncryptionType) -> Bool {
        encryption != .none
    }

    /// A track somebody in the room published, as this side judges it before it subscribes.
    struct Track: Equatable, Sendable {
        var sid: String
        var source: LiveKit.Track.Source
        var encryption: EncryptionType
        var isFromPeer: Bool
    }

    enum Verdict: Equatable, Sendable {
        case take
        /// The peer's camera before both devices said they can do video: left alone, not reported.
        case notYet
        case refuse(Refusal)
    }

    enum Refusal: Equatable, Sendable {
        case notPeer, notEncrypted, source, second
    }

    /// docs/client.md "Who counts in the room": one microphone and one camera of the peer, encrypted
    /// frame by frame. `held` are the sids already taken, by source. The room is joined without
    /// automatic subscription, so nothing else is ever decoded.
    static func verdict(_ track: Track, held: [LiveKit.Track.Source: String], canVideo: Bool) -> Verdict {
        guard track.isFromPeer else { return .refuse(.notPeer) }
        guard takesTrack(encryption: track.encryption) else { return .refuse(.notEncrypted) }
        guard track.source == .microphone || track.source == .camera else { return .refuse(.source) }
        if let sid = held[track.source], sid != track.sid { return .refuse(.second) }
        return track.source == .camera && !canVideo ? .notYet : .take
    }
}

/// The name CallKit shows for an incoming call: the contact's own on this device, else the
/// name the notification directory keeps, and only then the push's `caller_display_name`.
nonisolated enum TaoCallerName {
    static func forCallKit(contactName: String?, directoryName: String?, pushName: String?) -> String {
        for name in [contactName, directoryName, pushName] {
            if let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty { return trimmed }
        }
        return "TaoS"
    }
}

/// The microphone permission, the same on the iPhone and the Mac.
nonisolated enum TaoMicrophoneAccess {
    static var isGranted: Bool { AVAudioApplication.shared.recordPermission == .granted }

    /// Whether this app may record, asking first when it has never asked (the system's prompt).
    static func request() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: true
        case .denied: false
        default: await AVAudioApplication.requestRecordPermission()
        }
    }
}

// MARK: - Wire


nonisolated struct TaoLiveKitJoinPayload: Codable, Sendable {
    var url: String
    var room: String
    var identity: String
    var token: String
    var expiresAt: Int

    enum CodingKeys: String, CodingKey {
        case url, room, identity, token
        case expiresAt = "expires_at"
    }
}

/// What `POST /v1/calls` and `/answer` return: the call and the way into its room.
nonisolated struct TaoCallJoinPayload: Codable, Sendable {
    var call: TaoCallPayload
    var livekit: TaoLiveKitJoinPayload
}

nonisolated struct TaoCallResponsePayload: Codable, Sendable {
    var call: TaoCallPayload
}

nonisolated struct TaoCallsResponsePayload: Codable, Sendable {
    var calls: [TaoCallPayload]
}

nonisolated struct TaoCallStartRequestPayload: Encodable {
    var callID: String
    var media: String
    var invite: MessageEnvelopePayload
    /// This device can show and send video (docs/protocol.md "Video"), with a camera or without one.
    var video = true

    enum CodingKeys: String, CodingKey {
        case callID = "call_id"
        case media, invite, video
    }
}

/// `POST /v1/calls/{call_id}/answer`: this device can show and send video.
nonisolated struct TaoCallAnswerRequestPayload: Encodable {
    var video = true
}

/// What `POST /v1/calls/{call_id}/video` returns (docs/protocol.md "Video"). `cameraGranted` false:
/// this device has to join the room again with the token of this answer.
nonisolated struct TaoCallVideoJoinPayload: Codable, Sendable {
    var call: TaoCallPayload
    var livekit: TaoLiveKitJoinPayload
    var cameraGranted: Bool

    enum CodingKeys: String, CodingKey {
        case call, livekit
        case cameraGranted = "camera_granted"
    }

    var join: TaoCallJoinPayload { TaoCallJoinPayload(call: call, livekit: livekit) }
}

nonisolated struct TaoCallEndRequestPayload: Encodable {
    var reason: String
}

/// `POST /v1/devices/{device_id}/voip-token`: an iPhone's PushKit token.
nonisolated struct TaoVoipTokenRegistrationPayload: Encodable, Equatable {
    var token: String
    var environment: String
    var bundleID: String
    /// docs/protocol.md "Push tags and extra pushes": only for a broker that lists `push-tags`.
    var pushTag: String? = nil

    enum CodingKeys: String, CodingKey {
        case token, environment
        case bundleID = "bundle_id"
        case pushTag = "push_tag"
    }
}

/// The invite's plaintext: the call it belongs to and the key its media is encrypted with. Its `media`
/// is the caller's own word for what rings; the call object's is the broker's.
nonisolated struct TaoCallInvitePayload: Codable, Sendable {
    var version = "v1"
    var kind = TaoCalls.inviteKind
    var callID: String
    var media: String
    var key: String

    enum CodingKeys: String, CodingKey {
        case version, kind, media, key
        case callID = "call_id"
    }

    /// The key of `call`, when `invite` is a verified envelope for this call from its caller.
    static func key(of call: TaoCallPayload, account: TaoAccount, signingPublicKey: String?, chains: TaoKeyChains) -> String? {
        opened(from: call, account: account, signingPublicKey: signingPublicKey, chains: chains)?.key
    }

    /// The whole invite of `call`, under the same conditions.
    static func opened(from call: TaoCallPayload, account: TaoAccount, signingPublicKey: String?, chains: TaoKeyChains) -> Self? {
        guard let invite = call.invite,
              invite.senderAccountID == call.callerAccountID,
              invite.recipientAccountID == account.accountID,
              TaoEnvelopeVerification.check(invite, signingPublicKey: signingPublicKey, chains: chains) == .verified,
              let plaintext = try? account.decrypt(envelope: invite),
              let payload = try? JSONDecoder().decode(Self.self, from: plaintext),
              payload.version == "v1",
              payload.kind == TaoCalls.inviteKind,
              payload.callID == call.callID,
              !payload.key.isEmpty else {
            return nil
        }
        return payload
    }
}

// MARK: - The call in the chat

/// The `call` object of the message a caller writes into the chat once a call is over
/// (docs/protocol.md "The call in the chat").
nonisolated struct TaoCallRecord: Codable, Hashable, Sendable {
    var callID: String
    var media: String
    /// `answered`, or how a call that never got an answer ended.
    var outcome: String
    /// The talk time, only for `answered`.
    var durationMs: Int?

    enum CodingKeys: String, CodingKey {
        case callID = "call_id"
        case media, outcome
        case durationMs = "duration_ms"
    }

    var isAnswered: Bool { outcome == "answered" }
    /// The callee did not pick up: the message to them is the missed-call notification.
    var isMissedByCallee: Bool { outcome == "missed" || outcome == "cancelled" }

    /// "3:24", or "1:02:03" past an hour.
    static func durationText(milliseconds: Int) -> String {
        let seconds = max(0, milliseconds / 1000)
        let (hours, minutes, rest) = (seconds / 3600, seconds / 60 % 60, seconds % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }

    var isVideo: Bool { media == TaoCalls.video }

    /// The fallback `text` for clients that do not render calls, in this app's language.
    var fallbackText: String {
        if isVideo { return "📹 " + videoText(isOutgoing: false) }
        switch outcome {
        case "answered":
            let duration = Self.durationText(milliseconds: durationMs ?? 0)
            return "📞 " + String(localized: "Call · \(duration)", comment: "Fallback text of a call message: a call that was answered, with its length")
        case "missed", "cancelled":
            return "📞 " + String(localized: "Missed call", comment: "Fallback text of a call message nobody answered")
        case "declined":
            return "📞 " + String(localized: "Declined call", comment: "Fallback text of a call message the callee declined")
        case "busy":
            return "📞 " + String(localized: "Busy", comment: "Fallback text of a call message the callee's device refused because it was in another call")
        default:
            return "📞 " + String(localized: "Call failed", comment: "Fallback text of a call message that could not connect")
        }
    }

    /// docs/client.md "Strings", `call_line_video…`: a video call's line without its 📹. Outcomes the
    /// table has no words of their own for read as a voice call's.
    private func videoText(isOutgoing: Bool) -> String {
        switch (outcome, isOutgoing) {
        case ("answered", _):
            let duration = Self.durationText(milliseconds: durationMs ?? 0)
            return String(localized: "Video call · \(duration)", comment: "call_line_video: a video call that was answered, with its length")
        case ("missed", true):
            return String(localized: "No answer", comment: "A call message: a call this account made that nobody answered")
        case ("cancelled", true):
            return String(localized: "Cancelled call", comment: "A call message: a call this account hung up before an answer")
        case ("declined", true):
            return String(localized: "Call declined", comment: "A call message: a call this account made that the other side declined")
        case ("missed", false), ("cancelled", false):
            return String(localized: "Missed video call", comment: "call_line_video_missed")
        case ("declined", false):
            return String(localized: "Declined video call", comment: "call_line_video_declined")
        case ("busy", _):
            return String(localized: "Busy", comment: "A call message: a call this account made to someone already in a call")
        default:
            return String(localized: "Video call failed", comment: "call_line_video_failed")
        }
    }

    /// The line a chat shows for this call, from this side of it.
    func label(isOutgoing: Bool) -> String {
        if isVideo {
            // A device in another call refused it: missed, from its own side.
            if outcome == "busy", !isOutgoing {
                return "📹 " + String(localized: "Missed video call", comment: "call_line_video_missed")
            }
            return "📹 " + videoText(isOutgoing: isOutgoing)
        }
        switch (outcome, isOutgoing) {
        case ("answered", true):
            let duration = Self.durationText(milliseconds: durationMs ?? 0)
            return "📞 " + String(localized: "Outgoing call · \(duration)", comment: "A call message: a call this account made, with its length")
        case ("answered", false):
            let duration = Self.durationText(milliseconds: durationMs ?? 0)
            return "📞 " + String(localized: "Incoming call · \(duration)", comment: "A call message: a call this account took, with its length")
        case ("missed", true):
            return "📞 " + String(localized: "No answer", comment: "A call message: a call this account made that nobody answered")
        case ("cancelled", true):
            return "📞 " + String(localized: "Cancelled call", comment: "A call message: a call this account hung up before an answer")
        case ("missed", false), ("cancelled", false), ("busy", false):
            return "📞 " + String(localized: "Missed call", comment: "A call message: a call to this account that it did not answer")
        case ("declined", true):
            return "📞 " + String(localized: "Call declined", comment: "A call message: a call this account made that the other side declined")
        case ("declined", false):
            return "📞 " + String(localized: "Declined call", comment: "A call message: a call to this account that it declined")
        case ("busy", true):
            return "📞 " + String(localized: "Busy", comment: "A call message: a call this account made to someone already in a call")
        default:
            return "📞 " + String(localized: "Call failed", comment: "A call message: a call that could not connect")
        }
    }

    /// The whole `tao-silence-message` plaintext of the call line, or its self-sync copy.
    func messagePlaintext(clientMessageID: String, syncRecipientAccountID: String? = nil) throws -> Data {
        try JSON.data(TaoCallMessagePayload(
            text: fallbackText,
            clientMessageID: clientMessageID,
            syncRecipientAccountID: syncRecipientAccountID,
            call: self
        ))
    }

    /// The call of a decrypted `tao-silence-message`, if it is a call line.
    static func from(plaintext: Data) -> TaoCallRecord? {
        (try? JSONDecoder().decode(TaoCallMessageProbe.self, from: plaintext))?.call
    }
}

/// The call line as it is sent: an ordinary message with a `call` object.
private nonisolated struct TaoCallMessagePayload: Encodable {
    var version = "v1"
    var kind = "tao-silence-message"
    var text: String
    var clientMessageID: String
    var syncRecipientAccountID: String?
    var call: TaoCallRecord

    enum CodingKeys: String, CodingKey {
        case version, kind, text, call
        case clientMessageID = "client_message_id"
        case syncRecipientAccountID = "sync_recipient_account_id"
    }
}

/// Reads only `call` out of a message, leniently: a malformed one costs the call line, never the
/// message, which then shows its fallback text.
private nonisolated struct TaoCallMessageProbe: Decodable {
    var call: TaoCallRecord?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        call = try? container.decodeIfPresent(TaoCallRecord.self, forKey: .call)
    }

    enum CodingKeys: String, CodingKey { case call }
}

// MARK: - Engine

/// What the engine needs from a model.
@MainActor
protocol TaoCallHost: TaoScopedHost {
    /// nil while there is no account, and in a hermetic launch: no calls then.
    var callAccount: TaoAccount? { get }
    var callDeviceID: String { get }
    func callRequest<T: Decodable>(method: String, path: String, body: Data) async throws -> T
    /// The contact behind an account id, if this account has it.
    func callPeer(accountID: String) -> TaoCallPeer?
    /// The caller's signing key after asking the broker about it again, for an invite that failed under
    /// the pinned one; nil when there is no key or no answer.
    func callSigningKey(for accountID: String) async -> String?
    /// The caller writes a finished call into the chat: the message, its self-sync copy, and the
    /// line in its own timeline.
    func recordCall(_ record: TaoCallRecord, peerAccountID: String) async
    /// Whether this account blocked `accountID` (docs/client.md "Blocking and reporting"): its calls
    /// never ring.
    func callIsBlocked(_ accountID: String) -> Bool
    /// A line for the Activity log.
    func callNote(_ line: String)
}

extension TaoCallHost {
    func callSigningKey(for accountID: String) async -> String? {
        callPeer(accountID: accountID)?.signingPublicKey
    }

    func callIsBlocked(_ accountID: String) -> Bool { false }
    func callNote(_ line: String) {}
}

nonisolated struct TaoCallPeer: Sendable {
    var accountID: String
    var name: String
    var encryptionPublicKey: String
    var signingPublicKey: String? = nil
}

/// A platform's own surface for calls: CallKit on the iPhone, a ringtone on the Mac.
@MainActor
protocol TaoCallPlatform: AnyObject {
    func callDidStartOutgoing(_ session: TaoCallSession)
    func callDidReceiveIncoming(_ session: TaoCallSession)
    /// The other side answered (an outgoing call) or this side did (an incoming one).
    func callDidConnect(_ session: TaoCallSession)
    func callDidEnd(_ session: TaoCallSession)
    /// The engine is about to join the room: CallKit holds the audio session until it activates it.
    func callWillJoinRoom()
    /// Whether the microphone prompt can be shown now: not on a phone answered on its lock screen.
    var canAskForMicrophone: Bool { get }
    /// The call became a video call, or a picture came or went: the audio route, CallKit's `hasVideo`,
    /// the screen that stays awake, picture in picture.
    func callVideoDidChange(_ session: TaoCallSession)
}

extension TaoCallPlatform {
    func callVideoDidChange(_ session: TaoCallSession) {}
}

enum TaoCallPhase: Equatable, Sendable {
    /// This side is calling and the other one rings.
    case calling
    /// The other side is calling and this one rings.
    case ringing
    /// Answered; the audio is on its way.
    case connecting
    case talking
    case ended
}

/// The other side's microphone as the room shows it.
enum TaoCallMicrophone: Equatable, Sendable {
    case on
    /// It muted itself.
    case muted
    /// In the room with no microphone track: its access is off, or its device failed.
    case off
}

struct TaoCallSession: Identifiable, Equatable {
    let id: String
    /// CallKit's id of the call: the call id itself when it is a UUID.
    let uuid: UUID
    let peerAccountID: String
    var peerName: String
    /// The peer's device in the room, once known: the caller's for an incoming call, the answering
    /// one for an outgoing call. Until then any device of the peer's account counts.
    var peerDeviceID: String?
    let isOutgoing: Bool
    var phase: TaoCallPhase
    /// When the two sides started to hear each other.
    var talkingSince: Date?
    var isMuted = false
    /// How it ended: an `end_reason`, `answered_elsewhere` or `answered` for a finished talk.
    var outcome: String?
    let key: String
    var startedAt = Date()
    var serverRevision = 0
    var wasAnswered = false
    /// This device cannot record (microphone access is off, or could not be asked for on a locked
    /// phone): the call goes on, but the other side does not hear this one.
    var isMicrophoneUnavailable = false
    /// The other side's microphone, once it is in the room; nil until the room has said.
    var peerMicrophone: TaoCallMicrophone?
    /// The other side is a call agent (a bot that talks): its state and captions, from the call's
    /// data packets (docs/protocol.md "Call data packets"). nil for a person, always.
    var agent: TaoCallAgent?
    /// What the other side showed during the call (`in_call` messages), oldest first.
    var artifacts: [TaoCallArtifact] = []

    /// The invite said "video": what rings, and what the words say. Never a reason to start a camera.
    var isVideoInvite = false
    /// The call object's `media`: `audio` becomes `video` with the first camera, and stays so.
    var media = TaoCalls.audio
    /// Which sides said that they can show and send video (`caller_video`, `callee_video`).
    var callerVideo = false
    var calleeVideo = false
    var camera = TaoCallCameraState.off
    /// The camera is on, and held for a moment: the app is in the background or locked.
    var isCameraPaused = false
    var isFrontCamera = true
    var peerCamera = TaoCallPeerCamera.none
    /// The other side left the room of a video call and may come back (`TaoCalls.peerReturnWindow`).
    var isPeerAway = false
    /// The connection is lost for more than a moment: the last picture is blurred.
    var isPeerPicturePaused = false
    var videoNotice: TaoCallVideoNotice?

    /// The call screen's agent layout: an agent spoke up, or something was shown.
    var showsAgentLayout: Bool { agent != nil || !artifacts.isEmpty }

    /// What the call screen says about the microphones, this side's first; nil when both work.
    var microphoneNotice: String? {
        guard phase != .ended, phase != .ringing else { return nil }
        if isMicrophoneUnavailable {
            return String(localized: "Microphone access is off: \(peerName) can't hear you.",
                          comment: "Call notice: this device may not record, so the other side hears nothing")
        }
        switch peerMicrophone {
        case .off:
            return String(localized: "\(peerName)'s microphone is off: you can't hear them.",
                          comment: "Call notice: the other side is in the call without a microphone")
        case .muted:
            return String(localized: "\(peerName) muted their microphone.",
                          comment: "Call notice: the other side muted itself")
        case .on, nil:
            return nil
        }
    }

    /// The status line under the name.
    var statusText: String {
        switch phase {
        case .calling:
            String(localized: "Calling…", comment: "Call status while the other side rings")
        case .ringing:
            isVideoInvite
                ? String(localized: "Incoming video call", comment: "incoming_video_call")
                : String(localized: "Incoming call", comment: "Call status of a call ringing on this device")
        case .connecting:
            String(localized: "Connecting…", comment: "Call status after an answer, before the audio is through")
        case .talking where isPeerAway:
            String(localized: "Connecting…", comment: "Call status after an answer, before the audio is through")
        case .talking:
            String(localized: "Encrypted call", comment: "Call status while talking; the timer is shown next to it")
        case .ended:
            Self.endedText(outcome)
        }
    }

    static func endedText(_ outcome: String?) -> String {
        switch outcome {
        case "declined":
            String(localized: "Call declined", comment: "Call status: the call was declined")
        case "busy":
            String(localized: "Busy", comment: "Call status: the other side is in another call")
        case "missed":
            String(localized: "No answer", comment: "Call status: nobody answered")
        case "failed":
            String(localized: "Call failed", comment: "Call status: the call could not connect")
        case "answered_elsewhere":
            String(localized: "Answered on another device", comment: "Call status: another device of this account took the call")
        default:
            String(localized: "Call ended", comment: "Call status after hanging up")
        }
    }
}

/// The ringback (docs/client.md "Calls"): a guqin harmonic, G5 then C6, played to the caller while the
/// other side rings — `tao-ringback.caf`, a 4.5 s cycle looped. It stops when the call is answered,
/// declined, missed or hung up. docs/notification-sounds.md "Ringback" has the recipe.
@MainActor
final class TaoRingback {
    static let volume: Float = 0.6

    /// On the iPhone CallKit owns the audio session: nothing can play before it is activated.
    var isAudioSessionReady = true {
        didSet { apply() }
    }
    /// The Mac's call speaker (Settings › Audio), a CoreAudio UID; empty for the system default.
    var outputDeviceID = "" {
        didSet {
            #if os(macOS)
            player?.currentDevice = outputDeviceID.isEmpty ? nil : outputDeviceID
            #endif
        }
    }
    private(set) var isWanted = false
    private var player: (any TaoAudioPlayer)?

    var isPlaying: Bool { player?.isPlaying ?? false }

    func setWanted(_ wanted: Bool) {
        guard wanted != isWanted else { return }
        isWanted = wanted
        apply()
    }

    private func apply() {
        if isWanted, isAudioSessionReady { start() } else { stop() }
    }

    private func start() {
        if player == nil {
            guard let url = Bundle.main.url(forResource: "tao-ringback", withExtension: "caf"),
                  let loaded = try? TaoAudioPlayers.make(contentsOf: url, repeats: true, volume: Self.volume) else { return }
            #if os(macOS)
            if !outputDeviceID.isEmpty { loaded.currentDevice = outputDeviceID }
            #endif
            player = loaded
        }
        guard let player, !player.isPlaying else { return }
        player.currentTime = 0
        player.play()
    }

    private func stop() {
        player?.stop()
        player = nil
    }
}

/// One call at a time: rings, answers, talks and hangs up, and writes the call into the chat.
@MainActor
@Observable
final class TaoCallEngine {
    /// Set only by the engine: here and in TaoCallVideo.swift.
    var session: TaoCallSession? {
        // The caller hears the ringback while the other side rings, and only for a call this device
        // placed (a demo puts calls on screen without one).
        didSet {
            ringback.setWanted(session.map { $0.id == ringbackCallID && $0.isOutgoing && $0.phase == .calling } ?? false)
        }
    }
    /// The guqin ringback (`TaoRingback`); the iPhone gates it on CallKit's audio session.
    @ObservationIgnored let ringback = TaoRingback()
    @ObservationIgnored private var ringbackCallID: String?
    /// The last thing that went wrong, for the status line.
    var lastError: String?
    /// A call this side tried to place without microphone access: the platform shows why, with the
    /// way to Settings, and clears it.
    var isMicrophoneAccessAlertPresented = false

    @ObservationIgnored weak var host: TaoCallHost?
    @ObservationIgnored weak var platform: TaoCallPlatform?

    @ObservationIgnored private(set) var room: Room?
    @ObservationIgnored private var observer: TaoCallRoomObserver?
    /// The account the call belongs to: a call never outlives it (`accountDidChange`).
    @ObservationIgnored private var callAccountID: String?

    // MARK: Video (TaoCallVideo.swift)

    /// `GET /v1/server-info` lists `calls-video`: the chat may offer a video call.
    var serverSupportsVideo = false
    /// Why a camera could not start for want of the permission; the platform's alert clears it.
    var cameraAccessAlert: TaoCallCameraAlert?
    /// The pictures the call screen draws: the peer's camera, and this device's own.
    var peerPicture: (any VideoTrack)?
    var ownPicture: (any VideoTrack)?
    /// The peer's picture in pixels, upright; nil before its first frame.
    var peerPictureSize: CGSize?
    /// The microphone, the camera and their permissions; tests and the smoke put their own here.
    @ObservationIgnored var devices: any TaoCallDevices = TaoSystemCallDevices()
    @ObservationIgnored var peerReturnWindow = TaoCalls.peerReturnWindow
    @ObservationIgnored var outcomeWait = TaoCalls.outcomeWait
    @ObservationIgnored let video = TaoCallVideoState()
    /// Incoming calls that already rang here, or were refused: the broker lists a call for a minute
    /// after it ends and every poll lists it again.
    @ObservationIgnored private var seenCallIDs: Set<String> = []
    @ObservationIgnored private var lingerTask: Task<Void, Never>?
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var peerMicrophoneTask: Task<Void, Never>?
    /// The current call's data packets: the peer's last `seq`s, and this side's own counter.
    @ObservationIgnored private var dataReceiver: TaoCallDataReceiver?
    @ObservationIgnored private var dataSequence = 0
    /// The room identity the agent's packets came from: where `interrupt` goes.
    @ObservationIgnored private var agentIdentity: String?

    #if os(macOS)
    /// The microphone and the speaker calls use: CoreAudio UIDs, empty for the system default (the
    /// Mac's Settings › Audio). Applied as a room's audio engine starts, and at once when changed.
    @ObservationIgnored var preferredInputDeviceID = "" {
        didSet { applyAudioDevices() }
    }
    @ObservationIgnored var preferredOutputDeviceID = "" {
        didSet {
            applyAudioDevices()
            ringback.outputDeviceID = preferredOutputDeviceID
        }
    }
    #endif

    var isBusy: Bool { session.map { $0.phase != .ended } ?? false }
    /// One call on the device, whichever account has it (docs/client.md "Several accounts"). Asked again
    /// after every wait before a call takes the screen.
    var isFreeToCall: Bool { !isBusy && !TaoAccountsHost.isOnCall(besides: self) }

    // MARK: Placing a call

    /// Calls a contact: seals the invite, starts the call at the broker and waits in the room.
    /// `video`: the person tapped Video call; the camera starts at once, as their own preview.
    func call(accountID: String, video wantsVideo: Bool = false) async {
        guard isFreeToCall, let host, let account = host.callAccount,
              let peer = host.callPeer(accountID: accountID), peer.accountID != account.accountID else { return }
        // Nobody would hear this side: say so, and place nothing.
        guard await devices.requestMicrophone() else {
            isMicrophoneAccessAlertPresented = true
            return
        }
        let isVideo = wantsVideo && serverSupportsVideo
        // A device without a camera places a video call too: it watches.
        if isVideo, devices.hasCamera, await !devices.requestCamera() {
            cameraAccessAlert = .placing(accountID: accountID)
            return
        }
        guard isFreeToCall, host.callAccount?.accountID == account.accountID else { return }
        let media = isVideo ? TaoCalls.video : TaoCalls.audio
        let uuid = UUID()
        let callID = uuid.uuidString.lowercased()
        let key = Data.secureRandom(count: 32).base64URLString()
        clearLingeringSession()
        lastError = nil
        ringbackCallID = callID
        callAccountID = account.accountID
        var next = TaoCallSession(id: callID, uuid: uuid, peerAccountID: peer.accountID, peerName: peer.name,
                                  isOutgoing: true, phase: .calling, key: key)
        next.isVideoInvite = isVideo
        next.media = media
        session = next
        platform?.callDidStartOutgoing(next)
        if isVideo, devices.hasCamera { beginCamera(callID: callID) }
        watch()
        do {
            let plaintext = try JSON.data(TaoCallInvitePayload(callID: callID, media: media, key: key))
            let invite = try account.messageEnvelope(
                senderDeviceID: host.callDeviceID,
                recipientAccountID: peer.accountID,
                recipientEncryptionPublicKey: peer.encryptionPublicKey,
                plaintext: plaintext, clock: host.scope.clock
            )
            let request = TaoCallStartRequestPayload(callID: callID, media: media, invite: invite)
            let join: TaoCallJoinPayload = try await host.callRequest(
                method: "POST", path: "/v1/calls", body: JSON.data(request)
            )
            guard session?.id == callID, session?.phase != .ended else {
                // Hung up while the broker was still starting it.
                tellBroker(callID: callID, reason: "cancelled")
                return
            }
            session?.serverRevision = join.call.revision
            adoptVideo(of: join.call, grantsCamera: true)
            try await joinRoom(join, key: key, recording: true)
        } catch TaoClientError.callAlreadyRinging {
            // docs/protocol.md "Calls": one ringing call per pair; the call screen says so.
            fail(callID: callID, message: String(localized: "A call between you and \(peer.name) is already ringing.", comment: "call_already_ringing"))
        } catch TaoClientError.blocked {
            fail(callID: callID, message: TaoSecurityStrings.blockedByPeer(peer.name))
        } catch TaoClientError.accountFrozen {
            // docs/client.md "Frozen accounts": a refused call shows `frozen_peer`.
            fail(callID: callID, message: TaoSecurityStrings.frozenPeer)
        } catch {
            fail(callID: callID, error: error)
        }
    }

    // MARK: Answering

    /// `withCamera`: the person tapped Answer with video. Any other answer, CallKit's included, leaves
    /// the camera off.
    func answer(withCamera: Bool = false) async {
        guard let current = session, !current.isOutgoing, current.phase == .ringing, let host else { return }
        // Without the microphone the call is still taken, listening only, and the screen says why.
        // A phone answered on its lock screen cannot show the prompt: it asks once it is opened.
        var recording = devices.isMicrophoneGranted
        if !recording, platform?.canAskForMicrophone ?? true {
            recording = await devices.requestMicrophone()
        }
        var startsCamera = withCamera && current.isVideoInvite && devices.hasCamera
        if startsCamera, await !devices.requestCamera() {
            startsCamera = false
            cameraAccessAlert = .inCall
        }
        guard session?.id == current.id, session?.phase == .ringing else { return }
        session?.isMicrophoneUnavailable = !recording
        session?.phase = .connecting
        session?.wasAnswered = true
        platform?.callDidConnect(current)
        do {
            let join: TaoCallJoinPayload = try await host.callRequest(
                method: "POST", path: "/v1/calls/\(current.id)/answer", body: JSON.data(TaoCallAnswerRequestPayload())
            )
            guard session?.id == current.id, session?.phase != .ended else { return }
            session?.serverRevision = join.call.revision
            adoptVideo(of: join.call, grantsCamera: true)
            if startsCamera, session?.canVideo == true { beginCamera(callID: current.id) }
            try await joinRoom(join, key: current.key, recording: recording)
        } catch TaoClientError.server(let message) where message.contains("call_answered") {
            finish(callID: current.id, outcome: "answered_elsewhere", tellBroker: nil)
        } catch TaoClientError.server(let message) where message.contains("call_ended") {
            finish(callID: current.id, outcome: "missed", tellBroker: nil)
        } catch {
            fail(callID: current.id, error: error)
        }
    }

    func decline() {
        guard let current = session, current.phase == .ringing else { return }
        finish(callID: current.id, outcome: "declined", tellBroker: "declined")
    }

    /// Ends the call from this side, whatever its phase.
    func hangUp() {
        guard let current = session, current.phase != .ended else { return }
        let reason: String
        switch current.phase {
        case .calling: reason = "cancelled"
        case .ringing: reason = "declined"
        default: reason = "hangup"
        }
        finish(callID: current.id, outcome: reason, tellBroker: reason)
    }

    func setMuted(_ muted: Bool) {
        guard session != nil, session?.phase != .ended else { return }
        session?.isMuted = muted
        guard let room else { return }
        Task {
            _ = try? await room.localParticipant.setMicrophone(enabled: !muted)
        }
    }

    /// Tries the microphone again after its access was off: the app came to the front (the person
    /// may have turned it on in Settings, or a locked phone can ask now).
    func retryMicrophone() async {
        // Only a call that is really in its room: never a demo's, and never a prompt for nothing.
        guard let current = session, current.isMicrophoneUnavailable, current.phase != .ended,
              current.phase != .ringing, let room, host?.callAccount != nil,
              platform?.canAskForMicrophone ?? true else { return }
        guard await devices.requestMicrophone(), session?.id == current.id else { return }
        do {
            _ = try await room.localParticipant.setMicrophone(enabled: true)
            if session?.isMuted == true {
                _ = try? await room.localParticipant.setMicrophone(enabled: false)
            }
            if session?.id == current.id {
                session?.isMicrophoneUnavailable = room.localParticipant.audioTracks.isEmpty
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Takes away the view of a call that has ended.
    func dismissEnded() {
        guard session?.phase == .ended else { return }
        clearLingeringSession()
    }

    #if DEBUG
    /// Demo mode puts a call on screen without one (`-TaoSDemoStage call|callIncoming|callAgent`).
    func debugPresent(_ session: TaoCallSession?) {
        self.session = session
    }

    /// The tests' stand-in for the account a real call belongs to.
    func debugSetCallAccount(_ accountID: String?) { callAccountID = accountID }
    #endif

    // MARK: A call with an agent

    /// A sealed packet on topic `tao.call` from `identity` (docs/protocol.md "Call data packets"):
    /// taken only from the call's peer, only once per `seq`, and only while the call is on.
    func receiveCallData(_ packet: Data, from identity: String, callID: String) {
        guard let current = session, current.id == callID, current.phase != .ended else { return }
        if dataReceiver?.callID != callID {
            dataReceiver = TaoCallDataReceiver(callKey: current.key, callID: callID,
                                               peerAccountID: current.peerAccountID)
        }
        guard let event = dataReceiver?.open(packet, from: identity),
              let agent = TaoCallAgent.applying(event, to: current.agent) else { return }
        agentIdentity = identity
        if session?.agent != agent { session?.agent = agent }
    }

    /// The person cut the agent off while it thought or spoke: `interrupt` for its current turn.
    func interrupt() {
        guard let current = session, current.phase == .talking, let agent = current.agent, agent.canInterrupt,
              let room, let local = room.localParticipant.identity?.stringValue,
              let peer = agentIdentity ?? peerParticipant?.identity?.stringValue else { return }
        dataSequence += 1
        guard let plaintext = try? JSON.data(TaoCallInterruptPacket(seq: dataSequence, turn: agent.turn)),
              let packet = try? TaoCallData.seal(plaintext, callKey: current.key, callID: current.id,
                                                 senderIdentity: local) else { return }
        let options = DataPublishOptions(destinationIdentities: [Participant.Identity(from: peer)],
                                         topic: TaoCallData.topic, reliable: true)
        Task { try? await room.localParticipant.publish(data: packet, options: options) }
    }

    /// Whether a message with `in_call` for `callID` from `senderAccountID` belongs on the call
    /// screen: only for the current call, and only from its peer (docs/protocol.md "Messages in a
    /// call"). Anything else is an ordinary message only. Nothing while the call still rings or rings
    /// out: a tile may load the peer's picture, and nobody has picked up yet.
    func acceptsArtifact(callID: String?, from senderAccountID: String) -> Bool {
        guard let callID, let current = session,
              current.phase == .connecting || current.phase == .talking else { return false }
        return current.id == callID && current.peerAccountID == senderAccountID
    }

    /// A message the peer showed during the call, in addition to the chat. A second copy of the same
    /// message changes nothing.
    func addArtifact(_ artifact: TaoCallArtifact) {
        guard session != nil, !artifact.tiles.isEmpty else { return }
        if let index = session?.artifacts.firstIndex(where: { $0.clientMessageID == artifact.clientMessageID }) {
            if session?.artifacts[index] != artifact { session?.artifacts[index] = artifact }
            return
        }
        session?.artifacts.append(artifact)
    }

    /// Whether the call screen shows this message: then it counts as read like one in an open chat.
    func showsArtifact(clientMessageID: String?) -> Bool {
        guard let clientMessageID else { return false }
        return session?.artifacts.contains { $0.clientMessageID == clientMessageID } ?? false
    }

    // MARK: What the broker says

    /// The account's calls as an inbox poll (or a PushKit wake-up) lists them.
    func apply(_ calls: [TaoCallPayload]) {
        guard let host, let account = host.callAccount else { return }
        var listed = false
        for call in calls {
            if let current = session, current.id == call.callID {
                listed = true
                update(current, with: call, ownDeviceID: host.callDeviceID)
            } else if call.calleeAccountID == account.accountID, call.isRinging,
                      !seenCallIDs.contains(call.callID) {
                ring(call, account: account, host: host)
            }
        }
        if let current = session, !listed, current.phase != .ended,
           Date().timeIntervalSince(current.startedAt) > TaoCalls.missingGrace {
            // Gone from the broker (it restarted, or forgot a call that ended long ago).
            finish(callID: current.id, outcome: current.wasAnswered ? "hangup" : "missed", tellBroker: nil)
        }
    }

    /// One call a PushKit wake-up carries: it updates the current call or rings, like a poll's
    /// entry, but it is not the account's list — a call it does not name is never ended for that.
    func applyPushed(_ call: TaoCallPayload) {
        guard let host, let account = host.callAccount else { return }
        if let current = session, current.id == call.callID {
            update(current, with: call, ownDeviceID: host.callDeviceID)
        } else if call.calleeAccountID == account.accountID, call.isRinging, !seenCallIDs.contains(call.callID) {
            ring(call, account: account, host: host)
        }
    }

    /// An incoming call this device learnt about: rings unless it is busy or the call is not for it.
    private func ring(_ call: TaoCallPayload, account: TaoAccount, host: TaoCallHost) {
        seenCallIDs.insert(call.callID)
        // docs/client.md "Blocking and reporting": a blocked account's call never rings, and the
        // broker is told nothing (no busy, no decline) about it.
        if host.callIsBlocked(call.callerAccountID) {
            host.callNote("Ignored a call from \(shortAccount(call.callerAccountID)), who is blocked.")
            return
        }
        let peer = host.callPeer(accountID: call.callerAccountID)
        if let invite = TaoCallInvitePayload.opened(from: call, account: account, signingPublicKey: peer?.signingPublicKey, chains: host.scope.keyChains) {
            beginRinging(call, invite: invite, host: host)
            return
        }
        // Signing key missing or rotated since the local pin: ask the host once before dropping.
        Task { [weak self, weak host] in
            guard let self, let host else { return }
            guard let signingKey = await host.callSigningKey(for: call.callerAccountID) else {
                // Nobody could say: the next poll that lists the call asks again while it rings.
                self.seenCallIDs.remove(call.callID)
                return
            }
            guard let currentAccount = host.callAccount,
                  currentAccount.accountID == account.accountID,
                  let invite = TaoCallInvitePayload.opened(from: call, account: currentAccount, signingPublicKey: signingKey, chains: host.scope.keyChains) else {
                return
            }
            self.beginRinging(call, invite: invite, host: host)
        }
    }

    private func beginRinging(_ call: TaoCallPayload, invite: TaoCallInvitePayload, host: TaoCallHost) {
        if !isFreeToCall {
            tellBroker(callID: call.callID, reason: "busy")
            return
        }
        clearLingeringSession()
        lastError = nil
        let name = host.callPeer(accountID: call.callerAccountID)?.name ?? shortAccount(call.callerAccountID)
        callAccountID = host.callAccount?.accountID
        var next = TaoCallSession(id: call.callID, uuid: UUID(uuidString: call.callID) ?? UUID(),
                                  peerAccountID: call.callerAccountID, peerName: name,
                                  peerDeviceID: call.callerDeviceID.isEmpty ? nil : call.callerDeviceID,
                                  isOutgoing: false, phase: .ringing, key: invite.key,
                                  serverRevision: call.revision)
        // The sealed word of the caller decides what rings, not the broker's (docs/protocol.md "Video").
        next.isVideoInvite = invite.media == TaoCalls.video
        next.media = call.media == TaoCalls.video ? TaoCalls.video : TaoCalls.audio
        next.callerVideo = call.callerVideo ?? false
        session = next
        platform?.callDidReceiveIncoming(next)
        watch()
    }

    private func update(_ current: TaoCallSession, with call: TaoCallPayload, ownDeviceID: String) {
        guard call.revision > current.serverRevision, current.phase != .ended else { return }
        session?.serverRevision = call.revision
        adoptVideo(of: call)
        if call.isEnded {
            let reason = call.endReason ?? "hangup"
            finish(callID: current.id, outcome: current.wasAnswered && reason != "failed" ? "hangup" : reason,
                   tellBroker: nil)
        } else if call.isActive {
            session?.wasAnswered = true
            // The callee's answering device is the one whose audio this side takes from now on.
            if current.isOutgoing, let answered = call.answeredDeviceID, !answered.isEmpty {
                session?.peerDeviceID = answered
            }
            if !current.isOutgoing, call.answeredDeviceID != ownDeviceID {
                finish(callID: current.id, outcome: "answered_elsewhere", tellBroker: nil)
            } else if current.phase == .calling {
                session?.phase = .connecting
                platform?.callDidConnect(current)
            }
            videoAnswerIsKnown(callID: current.id)
        }
    }

    /// Reads the account's calls until the current one ends.
    private func watch() {
        watchTask?.cancel()
        watchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: TaoCalls.watchInterval)
                guard let self, self.isBusy, self.host != nil else { return }
                self.accountDidChange()
                await self.refreshCalls()
            }
        }
    }

    /// One read of the account's calls.
    func refreshCalls() async {
        guard isBusy, let host,
              let listed: TaoCallsResponsePayload = try? await host.callRequest(
                  method: "GET", path: "/v1/calls", body: Data()
              ) else { return }
        apply(listed.calls)
    }

    /// The account this call belongs to left the device (a wipe, a deletion, another account's
    /// import): the call is over here, the camera first. Nothing is left to sign a request with.
    func accountDidChange() {
        guard let callAccountID, isBusy, host?.callAccount?.accountID != callAccountID else { return }
        endForAccount()
    }

    /// The account cannot call any more (it was frozen, or `accountDidChange`): the broker ended its
    /// calls itself, and no line is written.
    func endForAccount() {
        guard let current = session else { return }
        finish(callID: current.id, outcome: "hangup", tellBroker: nil, writesRecord: false)
    }

    // MARK: The room

    /// `recording`: this side publishes its microphone; without access it only listens. Nothing is
    /// subscribed by itself (`reviewTracks`), and LiveKit does not touch the camera on its own when the
    /// app goes to the background: the engine pauses it.
    func joinRoom(_ join: TaoCallJoinPayload, key: String, recording: Bool) async throws {
        let observer = TaoCallRoomObserver(engine: self, callID: join.call.callID)
        // A muted person who joins again for the camera is not heard, not even for a moment.
        let publishesMicrophone = recording && session?.isMuted != true
        let room = Room(
            delegate: observer,
            connectOptions: ConnectOptions(autoSubscribe: false, enableMicrophone: publishesMicrophone && devices.publishesMicrophone),
            roomOptions: RoomOptions(defaultVideoPublishOptions: TaoCallVideoFormat.publish, adaptiveStream: true,
                                     suspendLocalVideoTracksInBackground: false, encryptionOptions: .sharedKey(key))
        )
        self.room = room
        video.held = [:]
        self.observer = observer
        platform?.callWillJoinRoom()
        try await room.connect(url: join.livekit.url, token: join.livekit.token)
        guard session?.id == join.call.callID, session?.phase != .ended, self.room === room else {
            await room.disconnect()
            return
        }
        if recording, !publishesMicrophone, session?.isMuted == false {
            // Unmuted while it connected.
            _ = try? await room.localParticipant.setMicrophone(enabled: true)
        } else if publishesMicrophone, room.localParticipant.audioTracks.isEmpty {
            // Granted, yet nothing was published: the device would not open.
            session?.isMicrophoneUnavailable = true
        }
        if session?.isMuted == true {
            _ = try? await room.localParticipant.setMicrophone(enabled: false)
        }
        #if os(macOS)
        applyAudioDevices()
        #endif
        // The other side may have been in the room first: then no event says that it joined.
        for participant in room.remoteParticipants.values {
            participantJoined(callID: join.call.callID, identity: participant.identity?.stringValue)
        }
        settleCamera()
    }

    /// Leaves the room without ending the call, to join it again with another token.
    func leaveRoomToRejoin() async {
        let room = self.room
        self.room = nil
        observer = nil
        video.held = [:]
        await room?.disconnect()
    }

    /// Whether a delegate call comes from the room this call is in now: the one left before a rejoin
    /// still reports its own end.
    fileprivate func isCurrent(_ observer: TaoCallRoomObserver) -> Bool { self.observer === observer }

    func isPeer(_ identity: String?) -> Bool {
        guard let current = session else { return false }
        return TaoCallRoomPolicy.isPeer(identity, peerAccountID: current.peerAccountID, peerDeviceID: current.peerDeviceID)
    }

    /// The peer's participant in the room, if it is there.
    var peerParticipant: RemoteParticipant? {
        room?.remoteParticipants.values.first { isPeer($0.identity?.stringValue) }
    }

    /// Someone joined the call's room: only the call's peer counts.
    func participantJoined(callID: String, identity: String?) {
        guard session?.id == callID else { return }
        guard isPeer(identity) else {
            host?.callNote("Someone who is not this call's peer (\(identity ?? "no identity")) is in its room; ignored.")
            return
        }
        peerJoined(callID: callID)
    }

    /// A track of `identity` was subscribed: kept (true) only when `TaoCallRoomPolicy.verdict` takes
    /// it, else it is unsubscribed and the Activity log says why. Subscribing is already by
    /// that rule; this is the second look, at what really arrived.
    @discardableResult
    func trackSubscribed(callID: String, identity: String?, encryption: EncryptionType,
                         source: Track.Source = .microphone, sid: String = "") -> Bool {
        guard let current = session, current.id == callID, current.phase != .ended else { return false }
        let track = TaoCallRoomPolicy.Track(sid: sid, source: source, encryption: encryption, isFromPeer: isPeer(identity))
        guard judge(track, identity: identity) == .take else { return false }
        peerJoined(callID: callID)
        peerMicrophoneChanged(callID: callID)
        peerCameraChanged(callID: callID)
        return true
    }

    /// The other side is in the room: the call is on, whether or not its microphone works.
    private func peerJoined(callID: String) {
        guard let current = session, current.id == callID, current.phase != .ended else { return }
        peerIsBack()
        if current.phase == .connecting || current.phase == .calling {
            session?.phase = .talking
            session?.wasAnswered = true
            session?.talkingSince = Date()
            if current.phase == .calling, let connected = session {
                platform?.callDidConnect(connected)
            }
            #if os(macOS)
            applyAudioDevices()
            #endif
        }
        reviewTracks()
        settleCamera()
        peerMicrophoneChanged(callID: callID)
        // "Off" only after a grace: an ordinary track is published a moment after the join.
        peerMicrophoneTask?.cancel()
        peerMicrophoneTask = Task { [weak self] in
            try? await Task.sleep(for: TaoCalls.peerMicrophoneGrace)
            guard !Task.isCancelled, let self, self.session?.id == callID,
                  let state = self.peerMicrophoneState() else { return }
            self.session?.peerMicrophone = state
        }
    }

    /// A microphone track of the other side was published, subscribed, muted or taken away.
    func peerMicrophoneChanged(callID: String) {
        guard session?.id == callID, let state = peerMicrophoneState() else { return }
        // A join without a track yet is not "off" before the grace is over.
        if state == .off, session?.peerMicrophone == nil { return }
        if session?.peerMicrophone != state { session?.peerMicrophone = state }
    }

    /// The peer's microphone: only its frame-encrypted audio counts as a microphone.
    private func peerMicrophoneState() -> TaoCallMicrophone? {
        guard let peer = peerParticipant else { return nil }
        guard let track = peer.audioTracks.first(where: {
            $0.source == .microphone && TaoCallRoomPolicy.takesTrack(encryption: $0.encryptionType)
        }) else {
            return .off
        }
        return track.isMuted ? .muted : .on
    }

    #if os(macOS)
    /// Puts the call on the chosen microphone and speaker. LiveKit lists the devices only while its
    /// audio engine runs, so this is tried again as the room comes up.
    private func applyAudioDevices() {
        guard room != nil else { return }
        let manager = AudioManager.shared
        if let input = Self.audioDevice(preferredInputDeviceID, in: manager.inputDevices),
           input.deviceId != manager.inputDevice.deviceId {
            manager.inputDevice = input
        }
        if let output = Self.audioDevice(preferredOutputDeviceID, in: manager.outputDevices),
           output.deviceId != manager.outputDevice.deviceId {
            manager.outputDevice = output
        }
    }

    /// LiveKit's devices are named by their CoreAudio UID, plus "default" for the system's choice.
    private static func audioDevice(_ id: String, in devices: [AudioDevice]) -> AudioDevice? {
        devices.first { $0.deviceId == (id.isEmpty ? "default" : id) }
    }
    #endif

    /// Someone left the room: the call ends when it is the peer; anyone else changes nothing. In a
    /// call that can have video the peer may only be joining again, for its camera: it gets a moment.
    func participantLeft(callID: String, identity: String?) {
        guard let current = session, current.id == callID, current.phase == .talking, isPeer(identity) else { return }
        guard !current.canVideo else {
            waitForPeer(callID: callID)
            return
        }
        finish(callID: callID, outcome: "hangup", tellBroker: "hangup")
    }

    /// `wasClosed`: the server deleted the room, which the broker does when the call has ended.
    func roomDisconnected(callID: String, message: String?, wasClosed: Bool = false) {
        guard let current = session, current.id == callID, current.phase != .ended else { return }
        if wasClosed, current.wasAnswered {
            finish(callID: callID, outcome: "hangup", tellBroker: "hangup")
            return
        }
        fail(callID: callID, message: message)
    }

    fileprivate func encryptionFailed(callID: String, state: String) {
        guard session?.id == callID else { return }
        lastError = String(localized: "The call's encryption failed (\(state)).",
                           comment: "Call error: LiveKit frame encryption reported a failure")
    }

    // MARK: Ending

    func fail(callID: String, error: Error) {
        fail(callID: callID, message: error.localizedDescription)
    }

    private func fail(callID: String, message: String?) {
        guard let current = session, current.id == callID, current.phase != .ended else { return }
        // The broker has the call (a revision) and nobody answered: a decline, a busy callee or the end of
        // the ringing deletes the room, and this side may see that before it hears why.
        if current.isOutgoing, !current.wasAnswered, current.serverRevision > 0, let host {
            finish(callID: callID, outcome: nil, tellBroker: nil, writesRecord: false)
            learnOutcome(of: current, message: message, host: host)
            return
        }
        lastError = message
        finish(callID: callID, outcome: "failed", tellBroker: "failed")
    }

    /// Why a call that is over here ended, from the broker. Everything of the call is released already:
    /// only its line and the words on the ended screen wait, and no longer than `outcomeWait`.
    private func learnOutcome(of call: TaoCallSession, message: String?, host: TaoCallHost) {
        let owner = host.callAccount?.accountID
        var isSettled = false
        let settle: @MainActor (TaoCallPayload?) -> Void = { [weak self, weak host] answer in
            guard !isSettled else { return }
            isSettled = true
            // The account may have left meanwhile: nothing is written or sent for it.
            guard let self, let host, let owner, host.callAccount?.accountID == owner else { return }
            let reason = answer?.isEnded == true ? answer?.endReason : nil
            if reason == nil { self.tellBroker(callID: call.id, reason: "failed") }
            let outcome = reason ?? "failed"
            if self.session?.id == call.id {
                self.session?.outcome = outcome
                if outcome == "failed" { self.lastError = message }
            }
            let record = TaoCallRecord(callID: call.id, media: call.media, outcome: Self.recordOutcome(outcome))
            Task { await host.recordCall(record, peerAccountID: call.peerAccountID) }
        }
        let limit = outcomeWait
        let asking = Task {
            let listed: TaoCallsResponsePayload? = try? await host.callRequest(method: "GET", path: "/v1/calls", body: Data())
            settle(listed?.calls.first { $0.callID == call.id })
        }
        Task {
            try? await Task.sleep(for: limit)
            asking.cancel()
            settle(nil)
        }
    }

    /// The one way a call ends here: leaves the room, tells the broker when this side ended it,
    /// writes the call into the chat when this side placed it, and lingers on screen a moment. The
    /// camera goes first, before anything that waits for a network.
    func finish(callID: String, outcome: String?, tellBroker reason: String?, writesRecord: Bool = true) {
        guard var ended = session, ended.id == callID, ended.phase != .ended else { return }
        let camera = takeCameraAway()
        let talked = ended.talkingSince.map { Int(Date().timeIntervalSince($0) * 1000) }
        ended.phase = .ended
        ended.outcome = talked != nil ? "answered" : outcome
        ended.endVideo()
        session = ended
        if let reason { tellBroker(callID: callID, reason: reason) }
        let room = self.room
        self.room = nil
        observer = nil
        Task {
            await camera?.stop()
            await room?.disconnect()
            await camera?.finish()
        }
        callAccountID = nil
        resetVideo()
        watchTask?.cancel()
        watchTask = nil
        peerMicrophoneTask?.cancel()
        peerMicrophoneTask = nil
        dataReceiver = nil
        dataSequence = 0
        agentIdentity = nil
        platform?.callDidEnd(ended)
        if writesRecord, let outcome, ended.isOutgoing, outcome != "answered_elsewhere" {
            let record = TaoCallRecord(
                callID: callID,
                media: ended.media,
                outcome: talked != nil ? "answered" : Self.recordOutcome(outcome),
                durationMs: talked
            )
            let peer = ended.peerAccountID
            Task { [weak self] in await self?.host?.recordCall(record, peerAccountID: peer) }
        }
        lingerTask?.cancel()
        lingerTask = Task { [weak self] in
            try? await Task.sleep(for: TaoCalls.endedLinger)
            guard !Task.isCancelled, self?.session?.id == callID, self?.session?.phase == .ended else { return }
            self?.session = nil
        }
    }

    /// The protocol's outcomes are the broker's end reasons; a local hang-up of a call that was
    /// still ringing out reads as `cancelled`.
    private static func recordOutcome(_ outcome: String) -> String {
        switch outcome {
        case "declined", "busy", "cancelled", "missed": outcome
        case "hangup": "cancelled"
        default: "failed"
        }
    }

    private func tellBroker(callID: String, reason: String) {
        guard let host else { return }
        Task {
            let body = (try? JSON.data(TaoCallEndRequestPayload(reason: reason))) ?? Data()
            let _: TaoCallResponsePayload? = try? await host.callRequest(
                method: "POST", path: "/v1/calls/\(callID)/end", body: body
            )
        }
    }

    private func clearLingeringSession() {
        lingerTask?.cancel()
        lingerTask = nil
        if session?.phase == .ended { session = nil }
    }
}

/// LiveKit's delegate calls come on its own queues; this hops them onto the engine's actor.
private nonisolated final class TaoCallRoomObserver: NSObject, RoomDelegate, @unchecked Sendable {
    private weak var engine: TaoCallEngine?
    private let callID: String

    init(engine: TaoCallEngine, callID: String) {
        self.engine = engine
        self.callID = callID
    }

    private func onEngine(_ work: @escaping @MainActor (TaoCallEngine, String) -> Void) {
        let engine = engine
        let callID = callID
        Task { @MainActor in
            if let engine, engine.isCurrent(self) { work(engine, callID) }
        }
    }

    func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        let identity = participant.identity?.stringValue
        onEngine { engine, callID in engine.participantJoined(callID: callID, identity: identity) }
    }

    /// A track without frame encryption is unsubscribed here at once, before the hop to the
    /// engine; the engine then refuses anything that is not the peer's one microphone or camera.
    func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        let identity = participant.identity?.stringValue
        let encryption = publication.encryptionType
        let (source, sid) = (publication.source, publication.sid.stringValue)
        if !TaoCallRoomPolicy.takesTrack(encryption: encryption) {
            Task { try? await publication.set(subscribed: false) }
        }
        onEngine { engine, callID in
            guard !engine.trackSubscribed(callID: callID, identity: identity, encryption: encryption, source: source, sid: sid),
                  TaoCallRoomPolicy.takesTrack(encryption: encryption) else { return }
            Task { try? await publication.set(subscribed: false) }
        }
    }

    func room(_ room: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        onEngine { engine, callID in engine.peerTracksChanged(callID: callID) }
    }

    func room(_ room: Room, participant: RemoteParticipant, didPublishTrack publication: RemoteTrackPublication) {
        onEngine { engine, callID in engine.peerTracksChanged(callID: callID) }
    }

    func room(_ room: Room, participant: RemoteParticipant, didUnpublishTrack publication: RemoteTrackPublication) {
        onEngine { engine, callID in engine.peerTracksChanged(callID: callID) }
    }

    func room(_ room: Room, participant: Participant, trackPublication: TrackPublication, didUpdateIsMuted isMuted: Bool) {
        guard participant is RemoteParticipant else { return }
        onEngine { engine, callID in
            engine.peerMicrophoneChanged(callID: callID)
            engine.peerCameraChanged(callID: callID)
        }
    }

    /// A full reconnect makes the participants anew and names their tracks before the room counts as
    /// connected, so no event says that a track was published.
    func room(_ room: Room, didUpdateConnectionState connectionState: ConnectionState, from oldConnectionState: ConnectionState) {
        guard connectionState == .connected || connectionState == .reconnecting else { return }
        onEngine { engine, callID in engine.roomConnectionChanged(callID: callID, isConnected: connectionState == .connected) }
    }

    func room(_ room: Room, participant: Participant, didUpdateConnectionQuality quality: ConnectionQuality) {
        let identity = participant is RemoteParticipant ? participant.identity?.stringValue : nil
        let isOwn = participant is LocalParticipant
        onEngine { engine, callID in
            guard isOwn || engine.isPeer(identity) else { return }
            engine.connectionQualityChanged(callID: callID, isOwn: isOwn, isLost: quality == .lost)
        }
    }

    /// docs/protocol.md "Call data packets": the engine opens them with the call key and checks the
    /// sender and the `seq`.
    func room(_ room: Room, participant: RemoteParticipant?, didReceiveData data: Data, forTopic topic: String,
              encryptionType: EncryptionType) {
        guard topic == TaoCallData.topic, let identity = participant?.identity?.stringValue else { return }
        onEngine { engine, callID in engine.receiveCallData(data, from: identity, callID: callID) }
    }

    func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        let identity = participant.identity?.stringValue
        onEngine { engine, callID in engine.participantLeft(callID: callID, identity: identity) }
    }

    func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        // A disconnect this side asked for finds the call already ended.
        let message = error?.localizedDescription
        let wasClosed = error?.type == .roomDeleted
        onEngine { engine, callID in engine.roomDisconnected(callID: callID, message: message, wasClosed: wasClosed) }
    }

    func room(_ room: Room, trackPublication: TrackPublication, didUpdateE2EEState state: E2EEState) {
        guard state == .decryption_failed || state == .encryption_failed || state == .missing_key
            || state == .internal_error else { return }
        let name = state.toString()
        onEngine { engine, callID in engine.encryptionFailed(callID: callID, state: name) }
    }
}
