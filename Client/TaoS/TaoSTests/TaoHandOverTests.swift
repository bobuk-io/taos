//
//  TaoHandOverTests.swift
//  TaoSTests
//
//  docs/protocol.md "Handing over to a new admin" and "We's signed member list" on the Mac: a group
//  handed over follows its new admin (and the server admin pin with it), also on a device that first
//  meets it through its chain; a document another admin signed over is not applied; while the old
//  admin has not handed over, the group and We draw their frozen line; the previous admin's own
//  client asks before it hands its groups and We over, and signs the hand-overs; We's copies count
//  only from people the signed lists had in We at the copy's sequence; and We draws who came and
//  went. Driven through the DEBUG request handler of a hermetic `TaoClientModel()` playing the
//  broker (`TaoFakeGroupBroker`, `TaoFakeWeBroker`).
//

import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoHandOverTests {
    private func groupModel(_ broker: TaoFakeGroupBroker, own: TaoAccount? = nil) throws -> (TaoClientModel, TaoAccount) {
        let model = TaoClientModel()
        if let own { model.debugInstallOwnAccount(own) } else { _ = model.debugInstallOwnAccount() }
        model.debugInstallFixture(contacts: [], messages: [])
        model.debugSetSupportsGroups(true)
        let me = try #require(model.account)
        model.debugSetRequestHandler { method, path, body in
            if let data = try broker.handle(method, path, body, me: me.accountID) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        return (model, me)
    }

    private func weModel(_ broker: TaoFakeWeBroker, own: TaoAccount? = nil) throws -> (TaoClientModel, TaoAccount) {
        let model = TaoClientModel()
        if let own { model.debugInstallOwnAccount(own) } else { _ = model.debugInstallOwnAccount() }
        model.debugInstallFixture(contacts: [], messages: [])
        let me = try #require(model.account)
        model.debugSetRequestHandler { method, path, body in
            if let data = try broker.handle(method, path, body, me: me.accountID) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        return (model, me)
    }

    /// `previous` handed over to `newAdmin` by its admin, appended to the broker's chain.
    private func handOver(_ broker: TaoFakeGroupBroker, to newAdmin: TaoAccount, afterSequence: Int) throws {
        let previous = broker.latest
        let document = try broker.admin.signGroupHandOver(previous, to: newAdmin.accountID, issuedAt: previous.issuedAt + 10)
        broker.revisions.append(TaoGroupRevisionRecord(document: document, afterSequence: afterSequence))
    }

    @Test func aGroupHandedOverFollowsItsNewAdminAndIsFrozenUntilThen() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), nadia = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(nadia, "Nadia")
        let (model, me) = try groupModel(broker)
        broker.add(me, "Me")
        try broker.issue(members: [anna, me], afterSequence: 0)
        try await model.debugLoadGroups()
        let group = broker.groupID
        #expect(model.groupsState.serverAdminAccountID == admin.accountID)

        // The operator made Nadia the server admin: the group is frozen, and says so at its end.
        broker.serverAdmin = nadia
        try await model.debugLoadGroups()
        let record = try #require(model.groupRecord(group))
        #expect(model.groupsState.isFrozen(record))
        #expect(model.groupEvents(group).last?.text == TaoGroupText.frozen(
            server: model.groupMemberName(nadia.accountID), previous: model.groupMemberName(admin.accountID)
        ))

        // The previous admin hands it over: the group and the server admin pin follow.
        try handOver(broker, to: nadia, afterSequence: 30)
        try await model.debugLoadGroups()
        let handed = try #require(model.groupRecord(group))
        #expect(handed.adminAccountID == nadia.accountID && handed.latest.revision == 2)
        #expect(!model.groupsState.isFrozen(handed))
        #expect(model.groupsState.serverAdminAccountID == nadia.accountID)
        #expect(model.groupsState.formerServerAdmins == [admin.accountID])
        #expect(model.groupEvents(group).map(\.text).contains(TaoGroupEvents.nowManages("Nadia")))
        #expect(!model.groupEvents(group).contains { $0.afterSequence == Int.max })

        // Nadia's own revision applies from then on.
        let next = try nadia.signGroupDocument(TaoGroupAdmin.next(after: handed.latest) { $0.title = "Family, Nadia's" })
        broker.revisions.append(TaoGroupRevisionRecord(document: next, afterSequence: 40))
        try await model.debugLoadGroups()
        #expect(model.groupRecord(group)?.latest.title == "Family, Nadia's")
    }

    @Test func aDeviceThatMeetsAHandedOverGroupChecksItThroughItsChain() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), nadia = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(nadia, "Nadia")
        let (model, me) = try groupModel(broker)
        broker.add(me, "Me")
        try broker.issue(members: [anna, me], afterSequence: 0)
        try handOver(broker, to: nadia, afterSequence: 20)
        broker.serverAdmin = nadia
        try await model.debugLoadGroups()
        let record = try #require(model.groupRecord(broker.groupID))
        #expect(record.adminAccountID == nadia.accountID && record.revisions.count == 2)
        #expect(!record.foreignAdmin, "a group its pinned admin handed over is no other admin's")
        #expect(model.groupsState.serverAdminAccountID == nadia.accountID)
    }

    @Test func aGroupSignedOverWithoutThePreviousAdminIsNotApplied() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), mallory = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(mallory, "Mallory")
        let (model, me) = try groupModel(broker)
        broker.add(me, "Me")
        try broker.issue(members: [anna, me], afterSequence: 0)
        try await model.debugLoadGroups()
        // The broker shows a revision 2 naming Mallory as the admin, signed by Mallory alone.
        let forged = try mallory.signGroupDocument(TaoGroupAdmin.next(after: broker.latest) {
            $0.adminAccountID = mallory.accountID
            $0.members = [anna.accountID, me.accountID, mallory.accountID]
        })
        broker.revisions.append(TaoGroupRevisionRecord(document: forged, afterSequence: 10))
        try await model.debugLoadGroups()
        let record = try #require(model.groupRecord(broker.groupID))
        #expect(record.adminAccountID == admin.accountID && record.latest.revision == 1)
    }

    @Test func thePreviousAdminIsAskedAndHandsItsGroupsAndWeOver() async throws {
        let anna = TaoAccount.generate(), nadia = TaoAccount.generate()
        let me = TaoAccount.generate()
        let groups = TaoFakeGroupBroker(admin: me, adminName: "Me")
        groups.add(anna, "Anna"); groups.add(nadia, "Nadia")
        let we = TaoFakeWeBroker(admin: me)
        we.add(anna, "Anna"); we.add(nadia, "Nadia")
        let model = TaoClientModel()
        model.debugInstallOwnAccount(me)
        model.debugInstallFixture(contacts: [], messages: [])
        model.debugSetSupportsGroups(true)
        model.debugSetRequestHandler { method, path, body in
            if method == "GET", path == "/v1/server-info" {
                return Data(#"{"capabilities":["we-chat","we-signed","groups"]}"#.utf8)
            }
            if let data = try we.handle(method, path, body, me: me.accountID) { return data }
            if let data = try groups.handle(method, path, body, me: me.accountID) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        // This account signed a group it is not in, and We, as the server admin it was.
        try groups.issue(members: [anna], afterSequence: 0)
        we.members = [anna, me]
        try we.sign([anna, me])
        try await model.debugLoadGroups()
        try await model.debugLoadWeState()
        #expect(model.pendingHandOver == nil, "nothing to hand over while it is the server admin")

        // Nadia is the server admin now; the broker says what this account still has to hand over.
        groups.serverAdmin = nadia
        groups.handOver = [groups.groupID]
        we.serverAdmin = nadia
        we.handOver = true
        try await model.debugLoadGroups()
        try await model.debugLoadWeState()
        let request = try #require(model.pendingHandOver)
        #expect(request.groups == [groups.groupID] && request.we && request.newAdminAccountID == nadia.accountID)
        #expect(TaoHandOver.message(request).contains("Nadia (\(shortAccount(nadia.accountID)))"))
        #expect(groups.puts.isEmpty && we.puts.isEmpty, "nothing is handed over before the yes")

        // Not Now leaves it until something changes; the yes signs both hand-overs.
        model.declineHandOver()
        try await model.debugLoadGroups()
        #expect(model.pendingHandOver == nil)
        model.pendingHandOver = request
        await model.debugConfirmHandOver()
        let group = try #require(groups.puts.last)
        #expect(group.adminAccountID == nadia.accountID && group.revision == 2 && group.members == [anna.accountID])
        #expect(TaoGroups.verifyHandOver(group, previous: groups.revisions[0].document,
                                         previousAdminSigningPublicKey: me.signingPublicKey))
        let list = try #require(we.puts.last)
        #expect(list.adminAccountID == nadia.accountID && list.revision == 2)
        #expect(Set(list.members) == [anna.accountID, me.accountID])
        #expect(TaoGroups.verifyHandOver(list, previous: we.documents[0], previousAdminSigningPublicKey: me.signingPublicKey))
        #expect(model.weState?.document == list, "the hand-over this account signed is applied here too")
    }

    @Test func weCopiesCountOnlyFromPeopleTheSignedListsHadInWe() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), bob = TaoAccount.generate()
        let carol = TaoAccount.generate()
        let broker = TaoFakeWeBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(bob, "Bob"); broker.add(carol, "Carol")
        let (model, me) = try weModel(broker)
        broker.add(me, "Me")
        broker.members = [anna, bob, carol, me]
        // Revision 1 at sequence 10 (Anna and me), revision 2 at 20 (Bob in).
        try broker.sign([anna, me])
        try broker.sign([anna, bob, me])
        try await model.debugLoadWeState()
        #expect(model.weState?.revisions?.map(\.document.revision) == [1, 2])

        func copy(_ text: String, _ id: String, from sender: TaoAccount, sequence: Int) throws -> MessageEnvelopePayload {
            let payload: [String: Any] = ["version": "v1", "kind": "tao-silence-message", "chat": "we", "text": text,
                                          "client_message_id": id]
            var envelope = try sender.messageEnvelope(
                senderDeviceID: "elsewhere", recipientAccountID: me.accountID, recipientEncryptionPublicKey: me.encryptionPublicKey,
                plaintext: try JSONSerialization.data(withJSONObject: payload), chatID: "we"
            )
            envelope.serverSequence = sequence
            return envelope
        }
        let envelopes = [
            try copy("Before any list", "w1", from: carol, sequence: 5),
            try copy("Anna under revision 1", "w2", from: anna, sequence: 15),
            try copy("Bob too early", "x1", from: bob, sequence: 15),
            try copy("Bob once in", "w3", from: bob, sequence: 25),
            try copy("Carol never signed in", "x2", from: carol, sequence: 25),
        ]
        let inbox = try JSON.data(InboxResponsePayload(messages: envelopes.enumerated().map {
            InboxMessagePayload(deliveryID: "delivery-\($0.offset)", deviceID: model.deviceID, envelope: $0.element)
        }))
        var acked: [String] = []
        model.debugSetRequestHandler { method, path, body in
            if method == "GET", path.hasPrefix("/v1/inbox/") { return inbox }
            if path.hasSuffix("/ack") {
                acked += try JSONDecoder().decode(AckRequestPayload.self, from: body).messageIDs
                return try JSON.data(AckResponsePayload(ackedMessageIDs: acked))
            }
            if let data = try broker.handle(method, path, body, me: me.accountID) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        // These copies name no `chat_revision` (an older sender): the old rule judges them, before
        // the date the field became mandatory (TaoChatRevisionTests has the new rule).
        _ = try await TaoGroups.$chatRevisionRequiredFromOverride.withValue(Int.max) {
            try await model.debugPollSavedInbox()
        }
        #expect(Set(acked) == Set(envelopes.map(\.messageID)), "every copy is acknowledged, kept or not")
        #expect(model.messages(for: TaoWe.chatID).map(\.text) == ["Before any list", "Anna under revision 1", "Bob once in"])
    }

    @Test func weDrawsWhoCameAndWentAndItsFrozenLine() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), bob = TaoAccount.generate()
        let nadia = TaoAccount.generate()
        let broker = TaoFakeWeBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(bob, "Bob"); broker.add(nadia, "Nadia")
        let (model, me) = try weModel(broker)
        broker.add(me, "Me")
        broker.members = [anna, bob, me]
        try broker.sign([anna, me])
        try broker.sign([anna, bob, me])
        try await model.debugLoadWeState()
        // Anna is taken off; her name stays known to this device.
        broker.members = [bob, me]
        try broker.sign([bob, me])
        try await model.debugLoadWeState()
        let lines = model.groupEvents(TaoWe.chatID)
        #expect(lines.map(\.text) == [TaoWeEvents.nowInWe("Bob"), TaoWeEvents.noLongerInWe("Anna")])
        #expect(lines.map(\.afterSequence) == [20, 30])

        broker.serverAdmin = nadia
        try await model.debugLoadWeState()
        #expect(model.weState?.isFrozen == true)
        #expect(model.groupEvents(TaoWe.chatID).last?.text == TaoGroupText.frozenWe(
            server: model.groupMemberName(nadia.accountID), previous: model.groupMemberName(admin.accountID)
        ))
    }
}
