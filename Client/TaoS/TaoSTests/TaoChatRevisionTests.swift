//
//  TaoChatRevisionTests.swift
//  TaoSTests
//
//  docs/protocol.md "The chat's revision in a payload" on the Mac: every group and We copy
//  this device sends names the revision it is sealed under; a received copy is judged by the
//  revision it names, not by the broker's sequence — a member who left since is not shown, with a
//  line; a forged hash or an author the revision does not list is dropped; a copy naming a revision
//  not read yet waits, unseen, until it is, or a week; after the date the field became mandatory a
//  copy without it is dropped with a line. The verdict itself is the shared vectors'
//  (`TaoGroupTests`). Driven through the DEBUG request handler of a hermetic `TaoClientModel()`
//  playing the broker (`TaoFakeGroupBroker`, `TaoFakeWeBroker`).
//

import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoChatRevisionTests {
    private func model(serving handle: @escaping @MainActor (String, String, Data, String) throws -> Data?)
        throws -> (TaoClientModel, TaoAccount) {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [], messages: [])
        model.debugSetSupportsGroups(true)
        let me = try #require(model.account)
        model.debugSetRequestHandler { method, path, body in
            if let data = try handle(method, path, body, me.accountID) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        return (model, me)
    }

    private func copy(
        _ payload: [String: Any], from sender: TaoAccount, to me: TaoAccount, chat: String, sequence: Int
    ) throws -> MessageEnvelopePayload {
        var envelope = try sender.messageEnvelope(
            senderDeviceID: "elsewhere", recipientAccountID: me.accountID, recipientEncryptionPublicKey: me.encryptionPublicKey,
            plaintext: try JSONSerialization.data(withJSONObject: payload), chatID: chat
        )
        envelope.serverSequence = sequence
        return envelope
    }

    /// Hands `envelopes` to the model as one inbox poll; every one is acknowledged.
    private func deliver(_ envelopes: [MessageEnvelopePayload], to model: TaoClientModel, me: TaoAccount,
                         broker: @escaping @MainActor (String, String, Data) throws -> Data?) async throws {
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
            if let data = try broker(method, path, body) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        _ = try await model.debugPollSavedInbox()
        #expect(Set(acked) == Set(envelopes.map(\.messageID)), "every copy is acknowledged, kept or not")
    }

    private func named(_ document: TaoGroupDocument) -> [String: Any] { TaoChatRevision(document).payload }

    @Test func aGroupCopyIsJudgedByTheRevisionItNames() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), bob = TaoAccount.generate()
        let carol = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(bob, "Bob"); broker.add(carol, "Carol")
        let (model, me) = try model { method, path, body, me in try broker.handle(method, path, body, me: me) }
        broker.add(me, "Me")
        let first = try broker.issue(members: [admin, anna, bob, me], afterSequence: 0)
        try broker.leave(bob, afterSequence: 50)
        // Revision 2, which the broker does not serve yet: a copy naming it waits.
        let second = try broker.issue(members: [admin, anna, me], title: "Family", afterSequence: 70)
        let unserved = broker.revisions.removeLast()
        let group = broker.groupID
        try await model.debugLoadGroups()
        #expect(model.groupRecord(group)?.latest.revision == 1)

        func message(_ text: String, _ id: String, _ revision: [String: Any]?) -> [String: Any] {
            var payload: [String: Any] = ["version": "v1", "kind": "tao-silence-message", "chat": group,
                                          "text": text, "client_message_id": id]
            payload["chat_revision"] = revision
            return payload
        }
        var forged = named(first)
        forged["hash"] = String(repeating: "0", count: 64)
        let envelopes = [
            try copy(message("Hello, family", "g1", named(first)), from: anna, to: me, chat: group, sequence: 10),
            // Bob wrote before his leave was accepted — and the broker stored it before, too — but he
            // left against the revision he names: not shown, with a line.
            try copy(message("Before I go", "x1", named(first)), from: bob, to: me, chat: group, sequence: 40),
            // A hash that is not revision 1's: a forked member list.
            try copy(message("Forked", "x2", forged), from: anna, to: me, chat: group, sequence: 41),
            // Not in the revision it names.
            try copy(message("Intruder", "x3", named(first)), from: carol, to: me, chat: group, sequence: 42),
            // A revision this device has not read yet.
            try copy(message("From revision 2", "g2", named(second)), from: anna, to: me, chat: group, sequence: 80),
        ]
        try await deliver(envelopes, to: model, me: me) { method, path, body in try broker.handle(method, path, body, me: me.accountID) }

        #expect(model.messages(for: group).map(\.text) == ["Hello, family"])
        let lines = model.groupEvents(group).map(\.text)
        #expect(lines.contains(TaoGroupText.removedFromGroup("Bob")), "\(lines)")
        #expect(lines.contains(TaoGroupText.waitingForMemberList), "\(lines)")
        #expect(model.groupsState.held.map(\.messageID) == [envelopes[4].messageID])

        // Revision 2 comes: the held copy goes in, its line goes away.
        broker.revisions.append(unserved)
        try await model.debugLoadGroups()
        #expect(model.groupRecord(group)?.latest.revision == 2)
        #expect(model.messages(for: group).map(\.text) == ["Hello, family", "From revision 2"])
        #expect(model.groupsState.held.isEmpty)
        #expect(!model.groupEvents(group).map(\.text).contains(TaoGroupText.waitingForMemberList))
        #expect(model.groupsState.notices.map(\.kind) == [.removed], "the line stays")
    }

    @Test func aHeldCopyWhoseRevisionNeverComesGoesAfterAWeek() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(anna, "Anna")
        let (model, me) = try model { method, path, body, me in try broker.handle(method, path, body, me: me) }
        broker.add(me, "Me")
        let first = try broker.issue(members: [admin, anna, me], afterSequence: 0)
        let group = broker.groupID
        try await model.debugLoadGroups()
        let ahead = TaoChatRevision(revision: 7, hash: TaoGroups.documentHash(first)).payload
        let held = try copy(["version": "v1", "kind": "tao-silence-message", "chat": group, "text": "Ahead",
                             "client_message_id": "a1", "chat_revision": ahead], from: anna, to: me, chat: group, sequence: 10)
        try await deliver([held], to: model, me: me) { method, path, body in try broker.handle(method, path, body, me: me.accountID) }
        #expect(model.groupsState.held.count == 1)

        model.releaseHeldSharedCopies(now: Date().addingTimeInterval(TaoSharedChatHold.keptFor - 60))
        #expect(model.groupsState.held.count == 1, "dropped before a week")
        model.releaseHeldSharedCopies(now: Date().addingTimeInterval(TaoSharedChatHold.keptFor + 60))
        #expect(model.groupsState.held.isEmpty)
        #expect(model.messages(for: group).isEmpty)
        #expect(model.groupEvents(group).map(\.text).contains(TaoGroupText.memberListNeverCame))
    }

    @Test func afterTheDateACopyWithoutTheFieldIsDroppedWithALine() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(anna, "Anna")
        let (model, me) = try model { method, path, body, me in try broker.handle(method, path, body, me: me) }
        broker.add(me, "Me")
        try broker.issue(members: [admin, anna, me], afterSequence: 0)
        let group = broker.groupID
        try await model.debugLoadGroups()
        let old = try copy(["version": "v1", "kind": "tao-silence-message", "chat": group, "text": "Old app",
                            "client_message_id": "o1"], from: anna, to: me, chat: group, sequence: 10)
        try await TaoGroups.$chatRevisionRequiredFromOverride.withValue(0) {
            try await deliver([old], to: model, me: me) { method, path, body in try broker.handle(method, path, body, me: me.accountID) }
        }
        #expect(model.messages(for: group).isEmpty)
        #expect(model.groupEvents(group).map(\.text).contains(TaoGroupText.senderOutdated("Anna")))
    }

    @Test func aGroupSendNamesTheRevisionItIsSealedUnder() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), wika = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(wika, "Wika", kind: "bot")
        let (model, me) = try model { method, path, body, me in try broker.handle(method, path, body, me: me) }
        broker.add(me, "Me")
        try broker.issue(members: [anna, me], bot: wika, afterSequence: 0)
        try await model.debugLoadGroups()
        let group = broker.groupID
        let latest = try #require(model.groupRecord(group)?.latest)

        let id = model.debugAppendPendingGroupMessage("@Wika hello", groupID: group)
        #expect(try await model.debugSendGroupCopies(messageID: id, groupID: group))
        let copies = broker.posts.flatMap { $0 }
        for (account, name) in [(anna, "anna"), (wika, "the bot")] {
            let sent = try #require(copies.first { $0.recipientAccountID == account.accountID }, "no copy for \(name)")
            let plaintext = try account.decrypt(envelope: sent)
            #expect(TaoChatRevision.named(in: plaintext) == TaoChatRevision(latest), "\(name)'s copy")
        }
    }

    @Test func aWeCopyIsJudgedByTheSignedListItNamesAndAWeSendNamesIt() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), bob = TaoAccount.generate()
        let broker = TaoFakeWeBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(bob, "Bob")
        let (model, me) = try model { method, path, body, me in try broker.handle(method, path, body, me: me) }
        broker.add(me, "Me")
        broker.members = [anna, bob, me]
        let first = try broker.sign([anna, me])
        let second = try broker.sign([anna, bob, me])
        try await model.debugLoadWeState()
        #expect(model.weState?.revisions?.count == 2)

        func message(_ text: String, _ id: String, _ revision: [String: Any]) -> [String: Any] {
            ["version": "v1", "kind": "tao-silence-message", "chat": "we", "text": text, "client_message_id": id,
             "chat_revision": revision]
        }
        let envelopes = [
            try copy(message("Bob under revision 2", "w1", named(second)), from: bob, to: me, chat: "we", sequence: 30),
            // Revision 1 does not list Bob.
            try copy(message("Bob under revision 1", "x1", named(first)), from: bob, to: me, chat: "we", sequence: 31),
            // Anna under the older list she is still in.
            try copy(message("Anna under revision 1", "w2", named(first)), from: anna, to: me, chat: "we", sequence: 32),
        ]
        try await deliver(envelopes, to: model, me: me) { method, path, body in try broker.handle(method, path, body, me: me.accountID) }
        #expect(model.messages(for: TaoWe.chatID).map(\.text) == ["Bob under revision 2", "Anna under revision 1"])

        model.debugSetRequestHandler { method, path, body in
            if let data = try broker.handle(method, path, body, me: me.accountID) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        let id = model.debugAppendPendingWeMessage("Hello, We")
        #expect(try await model.debugSendWeCopies(messageID: id))
        let annaCopy = try #require(broker.posts.flatMap { $0 }.first { $0.recipientAccountID == anna.accountID })
        #expect(TaoChatRevision.named(in: try anna.decrypt(envelope: annaCopy)) == TaoChatRevision(second))
    }

    @Test func heldCopiesAndLinesSurviveARelaunchAndOldStateReads() throws {
        var state = TaoGroupsState()
        TaoSharedChatHold.hold(TaoHeldSharedCopy(
            chatID: "grp_x", messageID: "m1", envelope: Data("{}".utf8), plaintext: Data("{}".utf8), heldAt: Date(timeIntervalSince1970: 1),
            fromHistory: false, legacyServerSequence: nil
        ), in: &state)
        TaoSharedChatHold.note(TaoSharedChatNotice(id: "m2", chatID: "grp_x", kind: .removed, authorAccountID: "bob",
                                                   afterSequence: 9), in: &state)
        TaoSharedChatHold.note(TaoSharedChatNotice(id: "m2", chatID: "grp_x", kind: .removed, authorAccountID: "bob",
                                                   afterSequence: 9), in: &state)
        let decoded = try JSONDecoder().decode(TaoGroupsState.self, from: JSONEncoder().encode(state))
        #expect(decoded.held.map(\.messageID) == ["m1"])
        #expect(decoded.notices.map(\.id) == ["m2"], "one line per copy")
        let old = try JSONDecoder().decode(TaoGroupsState.self, from: Data(#"{"groups":{},"held_copies":[{"bad":1}]}"#.utf8))
        #expect(old.held.isEmpty && old.notices.isEmpty)
    }
}
