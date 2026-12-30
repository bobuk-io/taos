//
//  TaoCallAccountsTests.swift
//  TaoSTests
//
//  docs/client.md "Several accounts", Calls: one call on the device. It belongs to its account whichever
//  one is shown, ends with it and only with it, and keeps every other account's callers waiting. Real
//  models and spaces under `tmp`, a drawn camera, no room.
//

import AppKit
import Foundation
import Testing
@testable import TaoS

/// The model's account and a contact who calls it; the broker is a list of requests.
@MainActor
private final class CallHost: TaoCallHost {
    let model: TaoClientModel
    let peer = TaoAccount.generate()
    var requests: [(path: String, body: [String: Any])] = []

    init(_ model: TaoClientModel) { self.model = model }

    var scope: TaoAppScope { model.scope }
    var callAccount: TaoAccount? { model.account }
    var callDeviceID: String { "mac" }

    func callRequest<T: Decodable>(method: String, path: String, body: Data) async throws -> T {
        requests.append((path, (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]))
        throw TaoClientError.server("offline")
    }

    func callPeer(accountID: String) -> TaoCallPeer? {
        guard accountID == peer.accountID else { return nil }
        return TaoCallPeer(accountID: accountID, name: "Alice", encryptionPublicKey: peer.encryptionPublicKey, signingPublicKey: peer.signingPublicKey)
    }

    func recordCall(_ record: TaoCallRecord, peerAccountID: String) async {}

    /// A ringing video call from `peer`, sealed for this account.
    func incoming() throws -> TaoCallPayload {
        let owner = try #require(model.account), id = UUID().uuidString.lowercased()
        let invite = try peer.messageEnvelope(
            senderDeviceID: "phone", recipientAccountID: owner.accountID, recipientEncryptionPublicKey: owner.encryptionPublicKey,
            plaintext: JSON.data(TaoCallInvitePayload(callID: id, media: TaoCalls.video, key: "k3y"))
        )
        return TaoCallPayload(callID: id, media: TaoCalls.video, state: "ringing", callerAccountID: peer.accountID, callerDeviceID: "phone",
                              calleeAccountID: owner.accountID, createdAtMs: 1, ringExpiresAtMs: 60_001, revision: 1, invite: invite)
    }
}

@MainActor
private final class EndedCalls: TaoCallPlatform {
    var ended: [String] = []
    func callDidStartOutgoing(_ session: TaoCallSession) {}
    func callDidReceiveIncoming(_ session: TaoCallSession) {}
    func callDidConnect(_ session: TaoCallSession) {}
    func callDidEnd(_ session: TaoCallSession) { ended.append(session.id) }
    func callWillJoinRoom() {}
    var canAskForMicrophone: Bool { true }
}

/// Within the suite that sets `TaoAccountsHost.current` too, so the two never run at the same time.
extension TaoMultiAccountTests {
@MainActor
@Suite(.serialized)
struct TaoCallAccountsTests {
    private let slot = TaoAccountSlot.make()

    @MainActor
    private struct Setup {
        let phone: Phone
        let home: TaoClientModel, work: TaoClientModel
        let homeHost: CallHost, workHost: CallHost
        let devices = TaoSyntheticCallDevices()
        let platform = EndedCalls()
        var host: TaoAccountsHost { phone.host }
    }

    /// "Home" is shown; "Work" is the other account.
    private func setup() throws -> Setup {
        let phone = Phone()
        try phone.add("primary", name: "Home", server: "https://home.example")
        try phone.add(slot, name: "Work", server: "https://work.example")
        let host = phone.launch()
        let home = try #require(host.model(slot: "primary")), work = try #require(host.model(slot: slot))
        let setup = Setup(phone: phone, home: home, work: work, homeHost: CallHost(home), workHost: CallHost(work))
        for (model, callHost) in [(home, setup.homeHost), (work, setup.workHost)] {
            model.calls.host = callHost
            model.calls.devices = setup.devices
            model.calls.platform = setup.platform
            model.calls.serverSupportsVideo = true
        }
        #expect(host.active === home)
        return setup
    }

    /// Work talks with its camera on, while Home is on the screen.
    private func workOnVideo() async throws -> Setup {
        let setup = try setup()
        var session = TaoCallSession(id: "call-1", uuid: UUID(), peerAccountID: setup.workHost.peer.accountID, peerName: "Alice", isOutgoing: true,
                                     phase: .talking, talkingSince: Date(), key: "k")
        (session.media, session.callerVideo, session.calleeVideo) = (TaoCalls.video, true, true)
        setup.work.calls.debugPresent(session)
        setup.work.calls.debugSetCallAccount(setup.work.account?.accountID)
        setup.work.calls.video.isGranted = true
        await setup.work.calls.setCameraOn(true)
        await settled("the camera runs") { setup.work.calls.session?.camera == .on && setup.devices.openCameras == 1 }
        return setup
    }

    private func settled(_ what: String, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<250 where !condition() { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(condition(), "\(what)")
    }

    private func finish(_ setup: Setup) async {
        setup.work.calls.hangUp()
        setup.home.calls.hangUp()
        await settled("released") { setup.devices.openCameras == 0 }
        TaoAccountsHost.current = nil
    }

    enum Leave: CaseIterable, Sendable { case wipe, freeze, signOut, deletion, replacement }

    private func leave(_ model: TaoClientModel, _ how: Leave) throws {
        let owner = try #require(model.account?.accountID)
        switch how {
        case .wipe: model.wipeThisDevice(by: "admin")
        case .freeze: model.applyAccountFrozen(owner, frozenAt: nil, persist: false)
        case .signOut: model.finishSignOut()
        case .deletion: model.leaveAccount(owner, reason: .deletedElsewhere, notice: "gone")
        case .replacement: model.account = TaoAccount.generate()
        }
    }

    // MARK: The account on the call goes

    @Test(arguments: Leave.allCases) func theCallEndsWithItsAccount(how: Leave) async throws {
        let setup = try await workOnVideo()
        try leave(setup.work, how)
        #expect(setup.work.calls.session?.phase == .ended && setup.work.calls.session?.camera == .off && setup.work.calls.room == nil)
        #expect(setup.work.calls.ownPicture == nil && setup.platform.ended == ["call-1"], "CallKit and the ringer hear of it once")
        await settled("\(how) releases the camera") { setup.devices.openCameras == 0 }
        #expect(setup.home.account != nil && setup.home.calls.isFreeToCall, "the other account may call at once")
        #expect(setup.workHost.requests.isEmpty, "nothing is left to sign a request with")
        await finish(setup)
    }

    @Test(arguments: Leave.allCases) func theCallOutlivesAnotherAccount(how: Leave) async throws {
        let setup = try await workOnVideo()
        try leave(setup.home, how)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(setup.work.calls.session?.phase == .talking && setup.work.calls.session?.camera == .on && setup.devices.openCameras == 1)
        #expect(setup.platform.ended.isEmpty && setup.host.callModel === setup.work)
        await finish(setup)
    }

    // MARK: Another account is shown

    @Test func showingAnotherAccountLeavesTheCallAlone() async throws {
        let setup = try await workOnVideo()
        let before = setup.work.calls.session
        for shown in [slot, "primary", slot, "primary"] {
            setup.host.activate(shown)
            #expect(setup.host.shown.scope.slot == shown && setup.host.callModel === setup.work)
            #expect(setup.work.calls.session == before && setup.work.calls.session?.isMuted == false)
        }
        setup.host.addAccount()
        #expect(setup.host.callModel === setup.work, "Add Account covers no call")
        setup.host.cancelAdding()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(setup.work.calls.session == before && setup.devices.openCameras == 1)
        await finish(setup)
        #expect(setup.host.callModel === setup.work, "an ended call stays on the screen a moment")
        setup.work.calls.dismissEnded()
        #expect(setup.host.callModel === setup.home)
    }

    @Test func theWindowOfAVideoCallIsItsAccounts() async throws {
        let setup = try await workOnVideo()
        let window = TaoMacCallWindow()
        window.attach(accounts: setup.host)
        await settled("the window opens") { window.window != nil }
        #expect(window.model === setup.work)
        let first = window.window
        setup.host.activate(slot)
        setup.host.activate("primary")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(window.window === first && window.model === setup.work)
        try leave(setup.work, .wipe)
        await settled("the window goes with the account") { window.window == nil && window.model == nil }
        await finish(setup)
    }

    // MARK: One call on the device

    @Test func anotherAccountsCallerHearsBusy() async throws {
        let setup = try await workOnVideo()
        setup.home.calls.apply([try setup.homeHost.incoming()])
        await settled("busy") { setup.homeHost.requests.contains { $0.path.hasSuffix("/end") && $0.body["reason"] as? String == "busy" } }
        #expect(setup.home.calls.session == nil && setup.workHost.requests.isEmpty, "told by the account that was called")
        #expect(!setup.home.calls.isFreeToCall && setup.work.calls.session?.phase == .talking)
        await setup.home.calls.call(accountID: setup.homeHost.peer.accountID, video: true)
        #expect(setup.home.calls.session == nil && !setup.homeHost.requests.contains { $0.path == "/v1/calls" }, "and it places none")
        #expect(TaoCallEngine().isFreeToCall, "an engine of no account here is not held up")
        await finish(setup)
    }

    @Test func aVideoInviteRingsInItsAccount() async throws {
        let setup = try setup()
        let call = try setup.workHost.incoming()
        setup.home.calls.apply([call])
        #expect(setup.home.calls.session == nil, "not this account's")
        setup.work.calls.apply([call])
        #expect(setup.work.calls.session?.phase == .ringing && setup.work.calls.session?.isVideoInvite == true)
        #expect(setup.host.callModel === setup.work && setup.host.active === setup.home, "it rings over the account that is shown")
        #expect(setup.devices.cameraRequests == 0)
        setup.work.calls.decline()
        await settled("declined by its account") { setup.workHost.requests.contains { $0.path == "/v1/calls/\(call.callID)/end" } }
        #expect(setup.homeHost.requests.isEmpty)
        await finish(setup)
    }
}
}
