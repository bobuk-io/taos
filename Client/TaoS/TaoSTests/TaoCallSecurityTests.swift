//
//  TaoCallSecurityTests.swift
//  TaoSTests
//
//  Only the call's peer, and
//  only with encrypted audio, moves a call to talking; a pushed call never ends the one in progress;
//  CallKit names the caller as this device knows them; the call screen takes no tile while ringing;
//  a blocked account's call never rings. The engine runs against a fake host: no LiveKit room.
//

import Foundation
import LiveKit
import Testing
@testable import TaoS

@MainActor
private final class SecurityCallHost: TaoCallHost {
    let scope = TaoAppScope.hermetic()
    let account = TaoAccount.generate()
    let caller = TaoAccount.generate()
    var blocked: Set<String> = []
    var notes: [String] = []
    var requests: [(method: String, path: String, body: String)] = []

    var callAccount: TaoAccount? { account }
    var callDeviceID: String { "iphone" }

    func callRequest<T: Decodable>(method: String, path: String, body: Data) async throws -> T {
        requests.append((method, path, String(decoding: body, as: UTF8.self)))
        throw TaoClientError.server("offline")
    }

    func callPeer(accountID: String) -> TaoCallPeer? {
        accountID == caller.accountID
            ? TaoCallPeer(accountID: accountID, name: "Alice", encryptionPublicKey: caller.encryptionPublicKey,
                          signingPublicKey: caller.signingPublicKey)
            : nil
    }

    func recordCall(_ record: TaoCallRecord, peerAccountID: String) async {}
    func callIsBlocked(_ accountID: String) -> Bool { blocked.contains(accountID) }
    func callNote(_ line: String) { notes.append(line) }

    func ringingCall(id: String = UUID().uuidString.lowercased(), revision: Int = 1) throws -> TaoCallPayload {
        let plaintext = try JSON.data(TaoCallInvitePayload(callID: id, media: "audio", key: "k3y"))
        let invite = try caller.messageEnvelope(senderDeviceID: "phone", recipientAccountID: account.accountID,
                                                recipientEncryptionPublicKey: account.encryptionPublicKey,
                                                plaintext: plaintext)
        return TaoCallPayload(callID: id, media: "audio", state: "ringing", callerAccountID: caller.accountID,
                              callerDeviceID: "phone", calleeAccountID: account.accountID,
                              createdAtMs: 1, ringExpiresAtMs: 60_001, revision: revision, invite: invite)
    }
}

@MainActor
struct TaoCallSecurityTests {
    private static let peer = "PeerAccount"

    private func outgoing(phase: TaoCallPhase = .calling, peerDeviceID: String? = nil) -> TaoCallEngine {
        let engine = TaoCallEngine()
        var session = TaoCallSession(id: "call-1", uuid: UUID(), peerAccountID: Self.peer, peerName: "Peer",
                                     isOutgoing: true, phase: phase, key: "k")
        session.peerDeviceID = peerDeviceID
        engine.debugPresent(session)
        return engine
    }

    // MARK: S-08

    @Test func onlyThePeersIdentityCounts() {
        #expect(TaoCallRoomPolicy.isPeer("A:d1", peerAccountID: "A", peerDeviceID: "d1"))
        #expect(!TaoCallRoomPolicy.isPeer("A:d2", peerAccountID: "A", peerDeviceID: "d1"), "another device of the peer")
        #expect(TaoCallRoomPolicy.isPeer("A:any", peerAccountID: "A", peerDeviceID: nil), "device not known yet")
        #expect(!TaoCallRoomPolicy.isPeer("AB:x", peerAccountID: "A", peerDeviceID: nil))
        #expect(!TaoCallRoomPolicy.isPeer("A:", peerAccountID: "A", peerDeviceID: nil))
        #expect(!TaoCallRoomPolicy.isPeer("A", peerAccountID: "A", peerDeviceID: nil))
        #expect(!TaoCallRoomPolicy.isPeer(nil, peerAccountID: "A", peerDeviceID: nil))
        #expect(TaoCallRoomPolicy.takesTrack(encryption: .gcm))
        #expect(!TaoCallRoomPolicy.takesTrack(encryption: .none))
    }

    @Test func aParticipantWhoIsNotThePeerDoesNotStartTheTalk() {
        let engine = outgoing()
        engine.participantJoined(callID: "call-1", identity: "Stranger:dev")
        #expect(engine.session?.phase == .calling)
        #expect(!engine.trackSubscribed(callID: "call-1", identity: "Stranger:dev", encryption: .gcm))
        #expect(engine.session?.phase == .calling)
        #expect(engine.session?.talkingSince == nil)
    }

    @Test func anUnencryptedTrackIsRefusedAndLogged() {
        let host = SecurityCallHost()
        let engine = outgoing()
        engine.host = host
        #expect(!engine.trackSubscribed(callID: "call-1", identity: "\(Self.peer):phone", encryption: .none))
        #expect(engine.session?.phase == .calling, "unencrypted audio never makes the call talk")
        #expect(host.notes.contains { $0.contains("not encrypted") })
        // The peer's encrypted audio does.
        #expect(engine.trackSubscribed(callID: "call-1", identity: "\(Self.peer):phone", encryption: .gcm))
        #expect(engine.session?.phase == .talking)
    }

    @Test func oncePeerDeviceIsKnownAnotherDeviceIsAStranger() {
        let engine = outgoing(phase: .connecting, peerDeviceID: "phone")
        engine.participantJoined(callID: "call-1", identity: "\(Self.peer):laptop")
        #expect(engine.session?.phase == .connecting)
        engine.participantJoined(callID: "call-1", identity: "\(Self.peer):phone")
        #expect(engine.session?.phase == .talking)
    }

    @Test func aStrangerLeavingDoesNotHangUp() {
        let engine = outgoing(phase: .talking)
        engine.participantLeft(callID: "call-1", identity: "Stranger:dev")
        #expect(engine.session?.phase == .talking)
        engine.participantLeft(callID: "call-1", identity: "\(Self.peer):phone")
        #expect(engine.session?.phase == .ended)
    }

    @Test func anIncomingCallExpectsTheCallersDevice() throws {
        let host = SecurityCallHost()
        let engine = TaoCallEngine()
        engine.host = host
        engine.apply([try host.ringingCall()])
        #expect(engine.session?.peerDeviceID == "phone")
    }

    // MARK: S-24

    @Test func aPushedCallNeverEndsTheCallInProgress() throws {
        let host = SecurityCallHost()
        let engine = TaoCallEngine()
        engine.host = host
        var talking = TaoCallSession(id: "talking", uuid: UUID(), peerAccountID: host.caller.accountID, peerName: "Alice",
                                     isOutgoing: false, phase: .talking, talkingSince: Date(), key: "k")
        talking.startedAt = Date().addingTimeInterval(-60)
        engine.debugPresent(talking)
        let second = try host.ringingCall()

        // A poll's full list without the current call ends it (the broker forgot it): fine for a poll,
        // but a push carries one call, and the iPhone used to hand it over as if it were the list.
        let polled = TaoCallEngine()
        polled.host = host
        polled.debugPresent(talking)
        polled.apply([second])
        #expect(polled.session?.id == "talking" && polled.session?.phase == .ended, "S-24: the old path ended the talk")

        engine.applyPushed(second)
        #expect(engine.session?.id == "talking")
        #expect(engine.session?.phase == .talking)
    }

    @Test func aPushedCallRingsWhenIdleAndUpdatesTheCurrentOne() throws {
        let host = SecurityCallHost()
        let engine = TaoCallEngine()
        engine.host = host
        var call = try host.ringingCall()
        engine.applyPushed(call)
        #expect(engine.session?.phase == .ringing)
        call.state = "ended"
        call.endReason = "cancelled"
        call.revision = 2
        engine.applyPushed(call)
        #expect(engine.session?.phase == .ended)
    }

    // MARK: S-11

    @Test func aCallFromABlockedAccountDoesNotRing() async throws {
        let host = SecurityCallHost()
        host.blocked = [host.caller.accountID]
        let engine = TaoCallEngine()
        engine.host = host
        let call = try host.ringingCall()
        engine.apply([call])
        #expect(engine.session == nil)
        engine.applyPushed(call)
        #expect(engine.session == nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(host.requests.isEmpty, "nothing tells the blocked caller this device exists")
    }

    // MARK: S-27

    @Test func callKitNamesTheCallerAsThisDeviceKnowsThem() {
        #expect(TaoCallerName.forCallKit(contactName: "Mum", directoryName: "Mother", pushName: "Bank") == "Mum")
        #expect(TaoCallerName.forCallKit(contactName: nil, directoryName: "Mother", pushName: "Bank") == "Mother")
        #expect(TaoCallerName.forCallKit(contactName: nil, directoryName: nil, pushName: "Bank") == "Bank")
        #expect(TaoCallerName.forCallKit(contactName: " ", directoryName: nil, pushName: nil) == "TaoS")
    }

    // MARK: S-28

    @Test func noTileWhileTheCallStillRings() {
        let ringing = TaoCallEngine()
        ringing.debugPresent(TaoCallSession(id: "c", uuid: UUID(), peerAccountID: Self.peer, peerName: "Peer",
                                            isOutgoing: false, phase: .ringing, key: "k"))
        #expect(!ringing.acceptsArtifact(callID: "c", from: Self.peer))
        let calling = outgoing()
        #expect(!calling.acceptsArtifact(callID: "call-1", from: Self.peer))
        let talking = outgoing(phase: .talking)
        #expect(talking.acceptsArtifact(callID: "call-1", from: Self.peer))
    }

    @Test func aPushImageIsTakenOnlyFromABotWithPreviewsOn() {
        var directory = TaoNotificationDirectory()
        directory.contacts["bot"] = .init(name: "Bot", signingPublicKey: nil, isBot: true)
        directory.contacts["person"] = .init(name: "Person", signingPublicKey: nil)
        #expect(!directory.takesPushImage(from: "bot"), "previews not known to be on")
        directory.linkPreviews = true
        #expect(directory.takesPushImage(from: "bot"))
        #expect(!directory.takesPushImage(from: "person"))
        #expect(!directory.takesPushImage(from: "stranger"))
        directory.linkPreviews = false
        #expect(!directory.takesPushImage(from: "bot"))
    }
}
