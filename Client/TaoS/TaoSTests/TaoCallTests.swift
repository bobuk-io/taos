//
//  TaoCallTests.swift
//  TaoSTests
//
//  docs/protocol.md "Calls": an invite opens only for its own call and from its own caller; the call
//  line goes out with its fallback text and reads from each side; and the engine rings for a new
//  call, refuses a second one as busy, stops when another device answers and ends with the broker.
//  The engine runs against a fake host: no network, no LiveKit room.
//

import AVFoundation
import Foundation
import Testing
@testable import TaoS

@MainActor
private final class FakeCallHost: TaoCallHost {
    let scope = TaoAppScope.hermetic()
    let account = TaoAccount.generate()
    let caller = TaoAccount.generate()
    var requests: [(method: String, path: String, body: String)] = []

    var callAccount: TaoAccount? { account }
    var callDeviceID: String { "mac" }

    func callRequest<T: Decodable>(method: String, path: String, body: Data) async throws -> T {
        requests.append((method, path, String(decoding: body, as: UTF8.self)))
        throw TaoClientError.server("offline")
    }

    func callPeer(accountID: String) -> TaoCallPeer? {
        accountID == caller.accountID
            ? TaoCallPeer(
                accountID: accountID,
                name: "Alice",
                encryptionPublicKey: caller.encryptionPublicKey,
                signingPublicKey: caller.signingPublicKey
            )
            : nil
    }

    func recordCall(_ record: TaoCallRecord, peerAccountID: String) async {}

    /// A ringing call from `caller` to this account, its invite sealed for `account`.
    func ringingCall(id: String = UUID().uuidString.lowercased(), inviteFor callID: String? = nil,
                     key: String = "k3y", revision: Int = 1) throws -> TaoCallPayload {
        let plaintext = try JSON.data(TaoCallInvitePayload(callID: callID ?? id, media: "audio", key: key))
        let invite = try caller.messageEnvelope(senderDeviceID: "phone", recipientAccountID: account.accountID,
                                                recipientEncryptionPublicKey: account.encryptionPublicKey,
                                                plaintext: plaintext)
        return TaoCallPayload(callID: id, media: "audio", state: "ringing", callerAccountID: caller.accountID,
                              callerDeviceID: "phone", calleeAccountID: account.accountID,
                              createdAtMs: 1, ringExpiresAtMs: 60_001, revision: revision, invite: invite)
    }
}

@MainActor
struct TaoCallTests {
    @Test func anInviteOpensOnlyForItsOwnCallAndCaller() throws {
        let host = FakeCallHost()
        let call = try host.ringingCall(key: "secret")
        #expect(TaoCallInvitePayload.key(of: call, account: host.account, signingPublicKey: host.caller.signingPublicKey) == "secret")

        // The broker cannot move a key to another call…
        let moved = try host.ringingCall(id: "other-call", inviteFor: call.callID)
        #expect(TaoCallInvitePayload.key(of: moved, account: host.account, signingPublicKey: host.caller.signingPublicKey) == nil)
        // …or pass off another account's invite as the caller's.
        var forged = call
        forged.callerAccountID = TaoAccount.generate().accountID
        #expect(TaoCallInvitePayload.key(of: forged, account: host.account, signingPublicKey: host.caller.signingPublicKey) == nil)
        // A tampered signature or missing/wrong signing key is rejected before decrypting.
        var tampered = call
        tampered.invite?.envelopeSignature = Data(repeating: 0, count: 64).base64URLString()
        #expect(TaoCallInvitePayload.key(of: tampered, account: host.account, signingPublicKey: host.caller.signingPublicKey) == nil)
        #expect(TaoCallInvitePayload.key(of: call, account: host.account, signingPublicKey: nil) == nil)
        #expect(TaoCallInvitePayload.key(of: call, account: host.account, signingPublicKey: TaoAccount.generate().signingPublicKey) == nil)
        // An invite for someone else does not open here.
        #expect(TaoCallInvitePayload.key(of: call, account: TaoAccount.generate(), signingPublicKey: host.caller.signingPublicKey) == nil)
    }

    @Test func aTamperedCallInviteNeverRings() async throws {
        let host = FakeCallHost()
        let engine = TaoCallEngine()
        engine.host = host
        var tampered = try host.ringingCall(key: "secret")
        tampered.invite?.envelopeSignature = Data(repeating: 0, count: 64).base64URLString()
        engine.apply([tampered])
        try await Task.sleep(for: .milliseconds(20))
        #expect(engine.session == nil)
    }

    @Test func theCallLineReadsFromEachSide() throws {
        let answered = TaoCallRecord(callID: "c", media: "audio", outcome: "answered", durationMs: 204_000)
        #expect(answered.fallbackText == "📞 Call · 3:24")
        #expect(answered.label(isOutgoing: true) == "📞 Outgoing call · 3:24")
        #expect(answered.label(isOutgoing: false) == "📞 Incoming call · 3:24")
        let cancelled = TaoCallRecord(callID: "c", media: "audio", outcome: "cancelled")
        #expect(cancelled.isMissedByCallee)
        #expect(cancelled.label(isOutgoing: true) == "📞 Cancelled call")
        #expect(cancelled.label(isOutgoing: false) == "📞 Missed call")
        #expect(TaoCallRecord(callID: "c", media: "audio", outcome: "missed").label(isOutgoing: true) == "📞 No answer")
        #expect(TaoCallRecord.durationText(milliseconds: 3_723_000) == "1:02:03")

        let plaintext = try answered.messagePlaintext(clientMessageID: "m1", syncRecipientAccountID: "bob")
        let wire = try #require(try JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
        #expect(wire["kind"] as? String == "tao-silence-message")
        #expect(wire["text"] as? String == "📞 Call · 3:24")
        #expect(wire["client_message_id"] as? String == "m1")
        #expect(wire["sync_recipient_account_id"] as? String == "bob")
        let call = try #require(wire["call"] as? [String: Any])
        #expect(call["outcome"] as? String == "answered" && call["duration_ms"] as? Int == 204_000)
        #expect(TaoCallRecord.from(plaintext: plaintext) == answered)
        // A malformed call costs only the call line.
        #expect(TaoCallRecord.from(plaintext: Data(#"{"version":"v1","kind":"tao-silence-message","text":"x","call":7}"#.utf8)) == nil)
    }

    /// The guqin ringback ships in the app, and nothing plays until the audio session is there.
    @Test func theRingbackIsBundledAndWaitsForTheAudioSession() throws {
        let url = try #require(Bundle.main.url(forResource: "tao-ringback", withExtension: "caf"))
        let player = try AVAudioPlayer(contentsOf: url)
        #expect(abs(player.duration - 4.5) < 0.01, "one 4.5 s cycle, looped")
        #expect(player.format.sampleRate == 48000 && player.format.channelCount == 1)

        let ringback = TaoRingback()
        ringback.isAudioSessionReady = false
        ringback.setWanted(true)
        #expect(ringback.isWanted && !ringback.isPlaying)
        ringback.isAudioSessionReady = true
        #expect(ringback.isPlaying)
        ringback.setWanted(false)
        #expect(!ringback.isWanted && !ringback.isPlaying)
    }

    @Test func aNewCallRingsOnceAndASecondOneIsBusy() async throws {
        let host = FakeCallHost()
        let engine = TaoCallEngine()
        engine.host = host
        let first = try host.ringingCall()
        engine.apply([first])
        let session = try #require(engine.session)
        #expect(session.phase == .ringing && !session.isOutgoing)
        #expect(session.peerName == "Alice" && session.key == "k3y")
        #expect(session.uuid == UUID(uuidString: first.callID))

        // The next poll lists it again: still the one ringing call.
        engine.apply([first])
        #expect(engine.session?.id == first.callID)

        let second = try host.ringingCall()
        engine.apply([first, second])
        #expect(engine.session?.id == first.callID)
        try await Task.sleep(for: .milliseconds(50))
        #expect(host.requests.contains { $0.path == "/v1/calls/\(second.callID)/end" && $0.body.contains("busy") })
    }

    @Test func anAnswerElsewhereStopsTheRinging() throws {
        let host = FakeCallHost()
        let engine = TaoCallEngine()
        engine.host = host
        var call = try host.ringingCall()
        engine.apply([call])
        call.state = "active"
        call.answeredDeviceID = "iphone"
        call.revision = 2
        engine.apply([call])
        #expect(engine.session?.phase == .ended)
        #expect(engine.session?.outcome == "answered_elsewhere")
    }

    @Test func theBrokerEndsAndAStaleCopyChangesNothing() throws {
        let host = FakeCallHost()
        let engine = TaoCallEngine()
        engine.host = host
        var call = try host.ringingCall(revision: 5)
        engine.apply([call])
        var stale = call
        stale.state = "ended"
        stale.endReason = "cancelled"
        stale.revision = 4
        engine.apply([stale])
        #expect(engine.session?.phase == .ringing, "an older revision is ignored")
        call.state = "ended"
        call.endReason = "cancelled"
        call.revision = 6
        engine.apply([call])
        #expect(engine.session?.phase == .ended && engine.session?.outcome == "cancelled")
        // Declining tells the broker; an ended call is not rung again.
        engine.apply([call])
        #expect(engine.session?.outcome == "cancelled")
    }

    @Test func theMicrophoneNoticeSaysWhoCannotBeHeard() {
        var session = TaoCallSession(id: "c", uuid: UUID(), peerAccountID: "a", peerName: "Alice",
                                     isOutgoing: true, phase: .talking, key: "k")
        #expect(session.microphoneNotice == nil, "unknown until the room has said")
        session.peerMicrophone = .on
        #expect(session.microphoneNotice == nil)
        session.peerMicrophone = .muted
        #expect(session.microphoneNotice == "Alice muted their microphone.")
        session.peerMicrophone = .off
        #expect(session.microphoneNotice == "Alice's microphone is off: you can't hear them.")
        // This side's own missing access comes first: it is the one the person can fix.
        session.isMicrophoneUnavailable = true
        #expect(session.microphoneNotice == "Microphone access is off: Alice can't hear you.")
        // Nothing while it rings, or once it has ended.
        session.phase = .ringing
        #expect(session.microphoneNotice == nil)
        session.phase = .ended
        #expect(session.microphoneNotice == nil)
    }

    @Test func declineTellsTheBroker() async throws {
        let host = FakeCallHost()
        let engine = TaoCallEngine()
        engine.host = host
        let call = try host.ringingCall()
        engine.apply([call])
        engine.decline()
        #expect(engine.session?.phase == .ended && engine.session?.outcome == "declined")
        try await Task.sleep(for: .milliseconds(50))
        #expect(host.requests.contains { $0.path == "/v1/calls/\(call.callID)/end" && $0.body.contains("declined") })
    }
}
