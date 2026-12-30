//
//  TaoGroupModelTests.swift
//  TaoSTests
//
//  docs/group-chats.md §6.7 on the Mac: a group's copy lands in the group only from a member at the
//  time of the copy and with both markers agreeing; documents from another admin, a rollback and a
//  broken chain are not applied; a send seals to the document's people and this account, to the bot
//  only when addressed (with the history package); a member's held key defers only that member's
//  copy, and accepting it sends the copy; leaving removes the chat here and on a sibling; the admin
//  issues the revision without a leaver; the system lines sit where the broker accepted the change;
//  a snapshot with a group survives a relaunch. Driven through the DEBUG request handler of a
//  hermetic `TaoClientModel()` playing the broker.
//

import Foundation
import Testing
@testable import TaoS

/// The broker's half of a group, as the tests need it: the signed chain, the leaves, the accounts.
@MainActor
final class TaoFakeGroupBroker {
    let admin: TaoAccount
    var accounts: [String: (account: TaoAccount, name: String, kind: String)] = [:]
    var revisions: [TaoGroupRevisionRecord] = []
    var leaves: [TaoGroupLeaveRecord] = []
    var manager = false
    var posts: [[MessageEnvelopePayload]] = []
    var puts: [TaoGroupDocument] = []
    var leaveStatements: [TaoGroupLeave] = []
    var missingOnFirstPost: [String] = []
    var rejectOnFirstPost: [String] = []
    var groupsReads = 0
    /// The server admin `GET /v1/groups` names, when it is not the one who signs (a hand-over test).
    var serverAdmin: TaoAccount?
    /// `hand_over` of `GET /v1/groups`.
    var handOver: [String] = []

    init(admin: TaoAccount, adminName: String = "Admin") {
        self.admin = admin
        accounts[admin.accountID] = (admin, adminName, "person")
    }

    func add(_ account: TaoAccount, _ name: String, kind: String = "person") {
        accounts[account.accountID] = (account, name, kind)
    }

    var latest: TaoGroupDocument { revisions[revisions.count - 1].document }
    var groupID: String { latest.groupID }

    @discardableResult
    func issue(members: [TaoAccount], bot: TaoAccount? = nil, title: String = "Family", archived: Bool = false,
               afterSequence: Int, groupID: String? = nil) throws -> TaoGroupDocument {
        let previous = revisions.last?.document
        let document = TaoGroupDocument(
            groupID: groupID ?? previous?.groupID ?? TaoGroups.newGroupID(), revision: (previous?.revision ?? 0) + 1,
            previous: previous.map(TaoGroups.documentHash) ?? "", adminAccountID: admin.accountID, title: title,
            archived: archived, members: members.map(\.accountID), botAccountID: bot?.accountID,
            issuedAt: 1_794_000_000_000 + revisions.count
        )
        let signed = try admin.signGroupDocument(document)
        revisions.append(TaoGroupRevisionRecord(document: signed, afterSequence: afterSequence))
        return signed
    }

    func leave(_ account: TaoAccount, afterSequence: Int) throws {
        let statement = try account.signGroupLeave(groupID: groupID, revision: latest.revision, issuedAt: 1_794_100_000_000)
        leaves.append(TaoGroupLeaveRecord(statement: statement, afterSequence: afterSequence))
    }

    private func payload(_ accountID: String) -> TaoGroupAccountPayload? {
        guard let entry = accounts[accountID] else { return nil }
        return TaoGroupAccountPayload(accountID: accountID, displayName: entry.name, kind: entry.kind,
                                      signingPublicKey: entry.account.signingPublicKey,
                                      encryptionPublicKey: entry.account.encryptionPublicKey,
                                      keyBundle: try? entry.account.keyBundle())
    }

    func view(for accountID: String) -> TaoGroupViewPayload {
        let document = latest
        let named = Set(document.members + [document.bot, document.adminAccountID].compactMap { $0 })
        let left = leaves.filter { $0.statement.revision == document.revision }.map(\.statement)
        let member = document.members.contains(accountID) && !left.contains { $0.accountID == accountID }
        return TaoGroupViewPayload(
            groupID: document.groupID, member: member, archived: document.archived, document: document,
            leaves: left, members: named.sorted().compactMap(payload), afterSequence: revisions.last?.afterSequence ?? 0
        )
    }

    func handle(_ method: String, _ path: String, _ body: Data, me: String) throws -> Data? {
        switch (method, path) {
        case ("GET", "/v1/groups"):
            groupsReads += 1
            let list = TaoGroupsListPayload(revision: revisions.count + leaves.count, admin: payload((serverAdmin ?? admin).accountID),
                                            manager: manager, groups: revisions.isEmpty ? [] : [view(for: me)],
                                            handOver: handOver)
            return try JSON.data(list)
        case ("GET", "/v1/groups/\(groupID)/revisions"):
            return try JSON.data(TaoGroupRevisionsPayload(revisions: revisions, leaves: leaves))
        case ("POST", "/v1/groups/\(groupID)/messages"):
            let copies = try JSONDecoder().decode(TaoWeSendRequestPayload.self, from: body).copies
            posts.append(copies)
            let rejectedIDs = posts.count == 1 ? Set(rejectOnFirstPost) : []
            let accepted = copies.filter { !rejectedIDs.contains($0.recipientAccountID) }.enumerated().map { index, copy in
                TaoWeCopyAcceptedPayload(messageID: copy.messageID, recipientAccountID: copy.recipientAccountID,
                                         serverSequence: 1_000 * posts.count + index, acceptedAtMS: nil)
            }
            let rejected = copies.filter { rejectedIDs.contains($0.recipientAccountID) }.map {
                TaoWeCopyRejectedPayload(messageID: $0.messageID, recipientAccountID: $0.recipientAccountID,
                                         error: "not a member of this group")
            }
            let missing = posts.count == 1 ? missingOnFirstPost : []
            return try JSON.data(TaoWeSendResponsePayload(accepted: accepted, rejected: rejected, missingAccountIDs: missing))
        case ("PUT", "/v1/groups/\(groupID)"):
            struct Put: Decodable { var document: TaoGroupDocument }
            let document = try JSONDecoder().decode(Put.self, from: body).document
            puts.append(document)
            revisions.append(TaoGroupRevisionRecord(document: document, afterSequence: 9_000 + puts.count))
            return try JSON.data(view(for: me))
        case ("POST", "/v1/groups/\(groupID)/leave"):
            struct Leave: Decodable { var statement: TaoGroupLeave }
            let statement = try JSONDecoder().decode(Leave.self, from: body).statement
            leaveStatements.append(statement)
            leaves.append(TaoGroupLeaveRecord(statement: statement, afterSequence: 8_000))
            return try JSON.data(view(for: me))
        default:
            if method == "GET", path.hasPrefix("/v1/accounts/") {
                let id = String(path.dropFirst("/v1/accounts/".count))
                guard let entry = accounts[id] else { throw TaoClientError.server("account not found") }
                return try JSON.data(AccountPublicPayload(
                    accountID: id, displayName: entry.name, signingPublicKey: entry.account.signingPublicKey,
                    encryptionPublicKey: entry.account.encryptionPublicKey, activeDeviceIDs: [], kind: entry.kind,
                    keyBundle: try? entry.account.keyBundle()
                ))
            }
            return nil
        }
    }
}

@MainActor
struct TaoGroupModelTests {
    private func model(_ broker: TaoFakeGroupBroker, own: TaoAccount? = nil,
                       extra: @escaping @MainActor (String, String, Data) throws -> Data? = { _, _, _ in nil })
        throws -> (TaoClientModel, String) {
        let model = TaoClientModel()
        let me = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [], messages: [])
        model.debugSetSupportsGroups(true)
        model.debugSetRequestHandler { method, path, body in
            if let data = try extra(method, path, body) { return data }
            if let data = try broker.handle(method, path, body, me: me) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        return (model, me)
    }

    private func copy(
        _ payload: [String: Any], from sender: TaoAccount, to recipient: String, encryptionKey: String,
        chat: String?, sequence: Int
    ) throws -> MessageEnvelopePayload {
        var envelope = try sender.messageEnvelope(
            senderDeviceID: "elsewhere", recipientAccountID: recipient, recipientEncryptionPublicKey: encryptionKey,
            plaintext: try JSONSerialization.data(withJSONObject: payload), chatID: chat
        )
        envelope.serverSequence = sequence
        return envelope
    }

    private func ownAccount(_ model: TaoClientModel) throws -> TaoAccount { try #require(model.account) }

    @Test func aGroupCopyLandsOnlyFromAMemberAtTheTimeOfTheCopy() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), bob = TaoAccount.generate()
        let carol = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(bob, "Bob"); broker.add(carol, "Carol")
        let (model, meID) = try model(broker)
        let me = try ownAccount(model)
        broker.add(me, "Me")
        try broker.issue(members: [admin, anna, bob, me], afterSequence: 0)
        try broker.leave(bob, afterSequence: 50)
        let group = broker.groupID
        let other = TaoGroups.newGroupID()

        try await model.debugLoadGroups()
        #expect(model.contacts.contains { $0.id == group && $0.displayName == "Family" })

        let base: [String: Any] = ["version": "v1", "kind": "tao-silence-message", "chat": group]
        func message(_ text: String, _ id: String) -> [String: Any] { base.merging(["text": text, "client_message_id": id]) { $1 } }
        var forged = try copy(message("Forged", "x3"), from: carol, to: meID, encryptionKey: me.encryptionPublicKey, chat: group, sequence: 13)
        forged.senderAccountID = anna.accountID
        let envelopes = [
            try copy(message("Hello, family", "g1"), from: anna, to: meID, encryptionKey: me.encryptionPublicKey, chat: group, sequence: 10),
            // Not a member at all.
            try copy(message("Intruder", "x1"), from: carol, to: meID, encryptionKey: me.encryptionPublicKey, chat: group, sequence: 11),
            // The markers disagree.
            try copy(message("Moved", "x2"), from: anna, to: meID, encryptionKey: me.encryptionPublicKey, chat: other, sequence: 12),
            // Signed by another key than the author's.
            forged,
            // Bob before his leave was accepted, and after it.
            try copy(message("Before I go", "g2"), from: bob, to: meID, encryptionKey: me.encryptionPublicKey, chat: group, sequence: 40),
            try copy(message("Still here?", "x4"), from: bob, to: meID, encryptionKey: me.encryptionPublicKey, chat: group, sequence: 60),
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
            if let data = try broker.handle(method, path, body, me: meID) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }

        // These copies name no `chat_revision` (an older sender): the old rule judges them, before
        // the date the field became mandatory (TaoChatRevisionTests has the new rule).
        _ = try await TaoGroups.$chatRevisionRequiredFromOverride.withValue(Int.max) {
            try await model.debugPollSavedInbox()
        }

        #expect(Set(acked) == Set(envelopes.map(\.messageID)), "every copy is acknowledged, kept or not")
        let rows = model.messages(for: group)
        #expect(rows.map(\.text) == ["Hello, family", "Before I go"])
        #expect(rows.first?.authorAccountID == anna.accountID)
        #expect(model.weAuthorName(anna.accountID) == "Anna")
        #expect(model.messages(for: anna.accountID).isEmpty, "a group copy leaked into a direct chat")
        #expect(!model.contacts.contains { $0.accountID == anna.accountID }, "a member became a contact")
    }

    @Test func anotherAdminARollbackAndABrokenChainAreNotApplied() async throws {
        let admin = TaoAccount.generate(), other = TaoAccount.generate(), anna = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(anna, "Anna")
        let (model, _) = try model(broker)
        let me = try ownAccount(model)
        broker.add(me, "Me")
        try broker.issue(members: [anna, me], afterSequence: 0)
        try broker.issue(members: [anna, me], title: "Family 2", afterSequence: 5)
        try await model.debugLoadGroups()
        let group = broker.groupID
        #expect(model.groupsState.serverAdminAccountID == admin.accountID, "the first group pins the server admin")
        #expect(model.groupRecord(group)?.latest.revision == 2)

        // A rollback: the broker answers revision 1 again.
        let rolledBack = broker.revisions
        broker.revisions = [rolledBack[0]]
        try await model.debugLoadGroups()
        #expect(model.groupRecord(group)?.latest.revision == 2, "a rollback was applied")
        broker.revisions = rolledBack

        // Revision 3 whose previous is not revision 2's hash.
        var broken = TaoGroupDocument(
            groupID: group, revision: 3, previous: String(repeating: "0", count: 64), adminAccountID: admin.accountID,
            title: "Broken", archived: false, members: [anna.accountID, me.accountID].sorted(by: TaoGroups.precedes),
            botAccountID: nil, issuedAt: 1_794_000_000_100
        )
        broken = try admin.signGroupDocument(broken)
        broker.revisions.append(TaoGroupRevisionRecord(document: broken, afterSequence: 9))
        try await model.debugLoadGroups()
        #expect(model.groupRecord(group)?.title == "Family 2", "a revision with the wrong previous was applied")

        // A new group from another admin: shown, paused until accepted.
        let foreign = TaoFakeGroupBroker(admin: other)
        foreign.add(anna, "Anna"); foreign.add(me, "Me")
        try foreign.issue(members: [anna, me], title: "Elsewhere", afterSequence: 0)
        model.debugSetRequestHandler { method, path, body in
            if let data = try foreign.handle(method, path, body, me: me.accountID) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        try await model.debugLoadGroups()
        let record = try #require(model.groupRecord(foreign.groupID))
        #expect(record.foreignAdmin && record.isAdminPaused)
        #expect(!model.canWrite(to: foreign.groupID))
        model.acceptGroupAdmin(foreign.groupID)
        #expect(model.canWrite(to: foreign.groupID))
        #expect(model.groupsState.serverAdminAccountID == admin.accountID, "another admin's group moved the pin")
    }

    @Test func aSendSealsForTheDocumentAndForTheBotOnlyWhenAddressed() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), wika = TaoAccount.generate()
        let outsider = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(wika, "Wika", kind: "bot"); broker.add(outsider, "Outsider")
        let (model, meID) = try model(broker)
        let me = try ownAccount(model)
        broker.add(me, "Me")
        try broker.issue(members: [anna, me], bot: wika, afterSequence: 0)
        try await model.debugLoadGroups()
        let group = broker.groupID

        // The broker names an account the document does not list: nobody seals to it.
        broker.missingOnFirstPost = [outsider.accountID]
        let plain = model.debugAppendPendingGroupMessage("Hello", groupID: group)
        #expect(try await model.debugSendGroupCopies(messageID: plain, groupID: group))
        let firstRound = broker.posts.flatMap { $0 }
        #expect(Set(firstRound.map(\.recipientAccountID)) == [anna.accountID, meID], "the bot got an unaddressed message")
        #expect(!firstRound.contains { $0.recipientAccountID == outsider.accountID })
        #expect(firstRound.allSatisfy { $0.chatID == group && taoEnvelopeHeader($0).contains("\nchat-id:\(group)\n") })
        #expect(firstRound.first { $0.recipientAccountID == meID }?.pushBehavior == "suppress")
        #expect(model.messages(for: group).first { $0.id == plain }?.deliveryState == .sent)

        broker.posts = []
        broker.missingOnFirstPost = []
        let addressed = model.debugAppendPendingGroupMessage("@Wika what's the weather?", groupID: group)
        #expect(try await model.debugSendGroupCopies(messageID: addressed, groupID: group))
        let copies = broker.posts.flatMap { $0 }
        #expect(Set(copies.map(\.recipientAccountID)) == [anna.accountID, meID, wika.accountID])
        let botCopy = try #require(copies.first { $0.recipientAccountID == wika.accountID })
        let botPayload = try #require(try JSONSerialization.jsonObject(with: wika.decrypt(envelope: botCopy)) as? [String: Any])
        #expect(botPayload["addressed_to"] as? [String] == [wika.accountID])
        let history = try #require(botPayload["history"] as? [[String: Any]])
        #expect(history.map { $0["text"] as? String } == ["Hello"], "the package is the conversation before the question")
        let annaCopy = try #require(copies.first { $0.recipientAccountID == anna.accountID })
        let annaPayload = try #require(try JSONSerialization.jsonObject(with: anna.decrypt(envelope: annaCopy)) as? [String: Any])
        #expect(annaPayload["history"] == nil, "a person's copy carries the history package")
        #expect(annaPayload["addressed_to"] as? [String] == [wika.accountID])
        #expect(model.groupBotNotice(group, text: "@Wika hi", threadRootID: nil) != nil)
        #expect(model.groupBotNotice(group, text: "hi", threadRootID: nil) == nil)
    }

    @Test func aHeldKeyDefersOnlyThatMembersCopy() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), bob = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(bob, "Bob")
        let (model, meID) = try model(broker)
        let me = try ownAccount(model)
        broker.add(me, "Me")
        try broker.issue(members: [anna, bob, me], afterSequence: 0)
        try await model.debugLoadGroups()
        let group = broker.groupID
        // Anna's encryption key changes without a bundle signed by her: held aside.
        let impostor = TaoAccount.generate()
        model.accountPins.offer(accountID: anna.accountID, signingPublicKey: anna.signingPublicKey,
                                encryptionPublicKey: impostor.encryptionPublicKey, keyBundle: nil)
        #expect(model.heldGroupMembers(group) == [anna.accountID])

        let id = model.debugAppendPendingGroupMessage("Hi all", groupID: group)
        #expect(try await model.debugSendGroupCopies(messageID: id, groupID: group))
        #expect(Set(broker.posts.flatMap { $0 }.map(\.recipientAccountID)) == [bob.accountID, meID])
        #expect(model.debugGroupHeldCopies[id.uuidString] == [anna.accountID])
        #expect(model.messages(for: group).first { $0.id == id }?.deliveryState == .sent)

        broker.posts = []
        // Accepting the key sends the copy that waited, under the same client_message_id.
        model.acceptGroupMemberKey(anna.accountID)
        for _ in 0..<200 where broker.posts.isEmpty || model.debugGroupHeldCopies[id.uuidString] != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let late = broker.posts.flatMap { $0 }
        #expect(late.map(\.recipientAccountID) == [anna.accountID])
        #expect(late.first?.clientMessageID == model.messages(for: group).first { $0.id == id }?.clientMessageID)
        #expect(model.debugGroupHeldCopies[id.uuidString] == nil)
    }

    @Test func leavingRemovesTheChatHereAndOnASibling() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(anna, "Anna")
        let (model, meID) = try model(broker)
        let me = try ownAccount(model)
        broker.add(me, "Me")
        try broker.issue(members: [anna, me], afterSequence: 0)
        try await model.debugLoadGroups()
        let group = broker.groupID
        #expect(model.canLeaveGroup(group))

        await model.leaveGroup(group)

        let statement = try #require(broker.leaveStatements.first)
        #expect(statement.accountID == meID && statement.revision == 1)
        #expect(TaoGroups.verifyLeave(groupID: group, statement, signingPublicKey: me.signingPublicKey))
        #expect(!model.contacts.contains { $0.id == group })
        #expect(model.groupsState.left.contains(group))

        // The sibling learns it from the groups: its chat goes too.
        let (sibling, _) = try self.model(broker)
        sibling.debugSetRequestHandler { method, path, body in
            if let data = try broker.handle(method, path, body, me: meID) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        try await sibling.debugLoadGroups()
        #expect(!sibling.contacts.contains { $0.id == group })
        #expect(sibling.groupsState.left.contains(group))
    }

    @Test func theAdminIssuesTheRevisionWithoutALeaver() async throws {
        let anna = TaoAccount.generate(), bob = TaoAccount.generate()
        let model = TaoClientModel()
        let meID = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [], messages: [])
        model.debugSetSupportsGroups(true)
        let me = try ownAccount(model)
        let broker = TaoFakeGroupBroker(admin: me, adminName: "Me")
        broker.add(anna, "Anna"); broker.add(bob, "Bob")
        broker.manager = true
        try broker.issue(members: [anna, bob, me], afterSequence: 0)
        try broker.leave(bob, afterSequence: 20)
        model.debugSetRequestHandler { method, path, body in
            if let data = try broker.handle(method, path, body, me: meID) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }

        try await model.debugLoadGroups()

        let put = try #require(broker.puts.first)
        #expect(put.revision == 2 && !put.members.contains(bob.accountID))
        #expect(put.previous == TaoGroups.documentHash(broker.revisions[0].document))
        #expect(model.groupRecord(broker.groupID)?.latest.revision == 2)
        // The system lines: created, Bob left, and nothing more (his leave is not repeated).
        let events = model.groupEvents(broker.groupID).map(\.text)
        #expect(events.contains(TaoGroupEvents.groupCreated))
        #expect(events.contains(TaoGroupEvents.leftGroup("Bob")))
        #expect(!events.contains(TaoGroupEvents.noLongerInGroup("Bob")))

        // Rename and archive are revisions too.
        await model.renameGroup(broker.groupID, to: "  Семья ")
        #expect(broker.puts.last?.title == "Семья" && broker.puts.last?.revision == 3)
        await model.setGroupArchived(broker.groupID, true)
        #expect(broker.puts.last?.archived == true)
        #expect(model.groupReadOnlyText(broker.groupID) == TaoGroupText.archivedFooter)
    }

    @Test func systemLinesSitWhereTheChangesHappenedAndAreNeverUnread() throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate()
        let first = try admin.signGroupDocument(TaoGroupDocument(
            groupID: TaoGroups.newGroupID(), revision: 1, previous: "", adminAccountID: admin.accountID, title: "Family",
            archived: false, members: [admin.accountID], botAccountID: nil, issuedAt: 1
        ))
        let second = try admin.signGroupDocument(TaoGroupAdmin.next(after: first, now: 2) {
            $0.members = [admin.accountID, anna.accountID]
            $0.title = "Home"
        })
        let record = TaoGroupRecord(
            groupID: first.groupID, adminAccountID: admin.accountID,
            revisions: [TaoGroupRevisionRecord(document: first, afterSequence: 0),
                        TaoGroupRevisionRecord(document: second, afterSequence: 15)],
            member: true
        )
        let events = TaoGroupEvents.events(record) { $0 == anna.accountID ? "Anna" : "Admin" }
        #expect(events.map(\.text) == [TaoGroupEvents.groupCreated, TaoGroupEvents.nowInGroup("Anna"),
                                       TaoGroupEvents.renamed("Home")])
        let early = UUID(), late = UUID(), pending = UUID()
        let placement = TaoGroupEvents.placement(events, messages: [(early, 10), (late, 20), (pending, nil)])
        #expect(placement.before[early]?.map(\.text) == [TaoGroupEvents.groupCreated])
        #expect(placement.before[late]?.count == 2)
        #expect(placement.trailing.isEmpty)
        #expect(TaoGroupEvents.placement(events, messages: []).trailing.count == 3)
    }

    @Test func aGroupSurvivesARelaunchWithItsPinAndDraft() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(anna, "Anna")
        let (model, _) = try model(broker)
        let me = try ownAccount(model)
        broker.add(me, "Me")
        try broker.issue(members: [anna, me], afterSequence: 0)
        try await model.debugLoadGroups()
        let group = broker.groupID
        model.setChatPinned(group, true)
        model.setDraftText("Draft for the family", for: group)
        model.flushDraft(for: group)
        let data = try model.debugSnapshotData()

        let partitions = TaoSavedHistoryPartitions(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let restored = TaoClientModel()
        restored.debugRestoreOwnedSnapshot(data, identity: me, partitions: partitions)
        #expect(restored.groupRecord(group)?.title == "Family")
        #expect(restored.contacts.contains { $0.id == group && $0.isGroup })
        #expect(restored.isChatPinned(group))
        #expect(restored.composer(for: group).text == "Draft for the family")
        #expect(restored.accountPins[anna.accountID]?.encryptionPublicKey == anna.encryptionPublicKey)

        // A snapshot from before groups reads as it did.
        let legacy = """
        {"display_name":"Me","server_url":"https://tao.example","device_id":"DEVICE-1","device_label":"Mac",
         "contacts":[],"sent_iam_account_ids":[],"messages":[]}
        """
        let old = TaoClientModel()
        old.debugRestoreOwnedSnapshot(Data(legacy.utf8), identity: me, partitions: partitions)
        #expect(old.groupsState.groups.isEmpty && old.accountPins.pins.isEmpty)
    }

    /// docs/group-chats.md §6.3: the member card's QR is the safety-code link of the keys pinned for
    /// the member; Group Info's Media / Files / Voice are the group chat's own.
    @Test func aMemberCardHasTheSafetyCodesLinkAndGroupInfoTheChatsSharedItems() async throws {
        let admin = TaoAccount.generate(), olga = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(olga, "Olga")
        let (model, meID) = try model(broker)
        let me = try ownAccount(model)
        broker.add(me, "Me")
        let group = TaoGroups.newGroupID()
        model.debugInstallFixture(contacts: [], messages: [
            .init(contactID: group, text: "", secondsAgo: 30, imageFilename: "Lake.jpg"),
            .init(contactID: group, text: "", secondsAgo: 20, fileFilename: "Checklist.pdf"),
            .init(contactID: group, text: "", secondsAgo: 10, audioFilename: "voice.wav"),
            .init(contactID: group, text: "Hello"),
        ])
        try broker.issue(members: [admin, olga, me], afterSequence: 0, groupID: group)
        try await model.debugLoadGroups()

        let digits = try #require(model.memberSafetyCode(olga.accountID))
        #expect(model.memberSafetyCodeLink(olga.accountID) == "taos://safety-code/\(meID)/\(olga.accountID)/\(digits)")
        #expect(model.memberSafetyCodeLink(TaoAccount.generate().accountID) == nil)
        #expect(model.sharedItems(for: group, kind: .media).map { $0.image?.filename } == ["Lake.jpg"])
        #expect(model.sharedItems(for: group, kind: .files).map { $0.file?.filename } == ["Checklist.pdf"])
        #expect(model.sharedItems(for: group, kind: .voice).count == 1)
    }

    @Test func mentionsAddressByTheirTokens() {
        let candidates = [
            TaoGroupMentions.Candidate(accountID: "W", name: "Wika", isBot: true),
            TaoGroupMentions.Candidate(accountID: "A", name: "Anna", isBot: false),
            TaoGroupMentions.Candidate(accountID: "B", name: "Anna Maria", isBot: false),
        ]
        #expect(TaoGroupMentions.activeQuery(in: "hello @An") == "An")
        #expect(TaoGroupMentions.activeQuery(in: "mail@example") == nil)
        #expect(TaoGroupMentions.suggestions(candidates, query: "", ownAccountID: "A").map(\.accountID) == ["W", "B"])
        #expect(TaoGroupMentions.insert(candidates[0], into: "hey @Wi") == "hey @Wika ")
        #expect(TaoGroupMentions.mentioned(in: "@Wika, what about @Anna?", candidates: candidates) == ["A", "W"])
        #expect(TaoGroupMentions.mentioned(in: "@Wikanda", candidates: candidates).isEmpty)
    }
}
