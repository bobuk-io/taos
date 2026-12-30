//
//  TaoWeSignedTests.swift
//  TaoSTests
//
//  docs/client.md "We's signed member list" on the Mac: a member seals We's copies only to the people
//  of the list the admin signed, whatever else the broker names; a list that does not hold stops the
//  send, and an applied one stays when the broker names none or an older one; the admin's own client
//  signs Server Admin's list — removals at once, additions only after the admin's yes. Driven through
//  the DEBUG request handler of a hermetic `TaoClientModel()` playing the broker.
//

import Foundation
import Testing
@testable import TaoS

/// The broker's half of We's signed list: the members it names, the chain the admin signed, the
/// admin's list in Server Admin, and the copies it was sent.
@MainActor
final class TaoFakeWeBroker {
    let admin: TaoAccount
    var names: [String: String] = [:]
    var accounts: [String: TaoAccount] = [:]
    var members: [TaoAccount] = []
    var documents: [TaoGroupDocument] = []
    /// The broker's latest document: the chain's last, unless a test makes it say something else.
    var served: TaoGroupDocument??
    var manager = false
    var list: [TaoAccount] = []
    var posts: [[MessageEnvelopePayload]] = []
    var puts: [TaoGroupDocument] = []
    /// The server admin `GET /v1/we` names, when it is not the one who signed (a hand-over test).
    var serverAdmin: TaoAccount?
    /// `hand_over` of `GET /v1/we` while the latest list is the caller's own.
    var handOver = false
    /// Whether `GET /v1/we/revisions` answers (a broker before it does not).
    var servesChain = true

    init(admin: TaoAccount) {
        self.admin = admin
        add(admin, "Admin")
    }

    func add(_ account: TaoAccount, _ name: String) {
        names[account.accountID] = name
        accounts[account.accountID] = account
    }

    @discardableResult
    func sign(_ people: [TaoAccount], by signer: TaoAccount? = nil) throws -> TaoGroupDocument {
        var document = TaoGroups.nextWeDocument(adminAccountID: admin.accountID, members: people.map(\.accountID),
                                                issuedAt: 1_794_000_000_000 + documents.count, applied: documents.last)
        document = try (signer ?? admin).signGroupDocument(document, as: admin.accountID)
        documents.append(document)
        return document
    }

    private func account(_ account: TaoAccount) -> [String: Any] {
        ["account_id": account.accountID, "display_name": names[account.accountID] ?? "", "kind": "person",
         "signing_public_key": account.signingPublicKey, "encryption_public_key": account.encryptionPublicKey]
    }

    private func we(me: String) throws -> Data {
        let isMember = members.contains { $0.accountID == me }
        var value: [String: Any] = [
            "chat_id": "we", "member": isMember,
            "members": isMember ? members.map { account($0).merging(["added_at": 1_792_000_000_000]) { $1 } } : [],
            "admin": account(serverAdmin ?? admin), "manager": manager,
            "hand_over": handOver && documents.last?.adminAccountID == me,
        ]
        let document: TaoGroupDocument? = served ?? documents.last
        if let document {
            value["document"] = try JSONSerialization.jsonObject(with: JSON.data(document))
            value["after_sequence"] = 10 * documents.count
        }
        if manager { value["list"] = list.map { ["account_id": $0.accountID, "display_name": names[$0.accountID] ?? ""] } }
        return try JSONSerialization.data(withJSONObject: value)
    }

    func handle(_ method: String, _ path: String, _ body: Data, me: String) throws -> Data? {
        switch (method, path) {
        case ("GET", "/v1/server-info"):
            return Data(#"{"capabilities":["we-chat","we-signed"]}"#.utf8)
        case ("GET", "/v1/we"):
            return try we(me: me)
        case ("GET", "/v1/we/revisions") where servesChain:
            return try JSON.data(TaoGroupRevisionsPayload(
                revisions: documents.enumerated().map { TaoGroupRevisionRecord(document: $0.element, afterSequence: 10 * ($0.offset + 1)) },
                leaves: []
            ))
        case ("POST", "/v1/we/messages"):
            let copies = try JSONDecoder().decode(TaoWeSendRequestPayload.self, from: body).copies
            posts.append(copies)
            let accepted = copies.enumerated().map { index, copy in
                TaoWeCopyAcceptedPayload(messageID: copy.messageID, recipientAccountID: copy.recipientAccountID,
                                         serverSequence: 100 * posts.count + index, acceptedAtMS: nil)
            }
            return try JSON.data(TaoWeSendResponsePayload(accepted: accepted, rejected: [], missingAccountIDs: []))
        case ("PUT", "/v1/we/document"):
            struct Put: Decodable { var document: TaoGroupDocument }
            let document = try JSONDecoder().decode(Put.self, from: body).document
            puts.append(document)
            documents.append(document)
            return try we(me: me)
        default:
            if method == "GET", path.hasPrefix("/v1/accounts/") {
                let id = String(path.dropFirst("/v1/accounts/".count))
                guard let entry = accounts[id] else { throw TaoClientError.server("account not found") }
                return try JSON.data(AccountPublicPayload(
                    accountID: id, displayName: names[id], signingPublicKey: entry.signingPublicKey,
                    encryptionPublicKey: entry.encryptionPublicKey, activeDeviceIDs: [], kind: "person",
                    keyBundle: try? entry.keyBundle()
                ))
            }
            return nil
        }
    }
}

private extension TaoAccount {
    /// Signs `document` as it is, in another account's name too: what an impostor's broker could serve.
    func signGroupDocument(_ document: TaoGroupDocument, as adminAccountID: String) throws -> TaoGroupDocument {
        if accountID == adminAccountID { return try signGroupDocument(document) }
        var forged = document
        forged.signature = try sign(TaoGroups.canonicalDocument(forged))
        return forged
    }
}

@MainActor
struct TaoWeSignedTests {
    private func model(_ broker: TaoFakeWeBroker, own: TaoAccount? = nil) throws -> (TaoClientModel, TaoAccount) {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [], messages: [])
        let me = try #require(model.account)
        model.debugSetRequestHandler { method, path, body in
            if let data = try broker.handle(method, path, body, me: me.accountID) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        return (model, me)
    }

    @Test func aMemberSealsOnlyToThePeopleOfTheSignedList() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), mallory = TaoAccount.generate()
        let broker = TaoFakeWeBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(mallory, "Anna")
        let (model, me) = try model(broker)
        broker.add(me, "Me")
        // The broker names a reader the admin never signed in.
        broker.members = [anna, mallory, me]
        let signed = try broker.sign([admin, anna, me])
        try await model.debugLoadWeState()
        #expect(model.weState?.document == signed)

        let id = model.debugAppendPendingWeMessage("Hello, everyone")
        #expect(try await model.debugSendWeCopies(messageID: id))
        let recipients = Set(broker.posts.flatMap { $0 }.map(\.recipientAccountID))
        #expect(recipients == [anna.accountID, me.accountID], "a copy went to someone the signed list does not name")
        #expect(model.messages(for: TaoWe.chatID).first { $0.id == id }?.deliveryState == .sent)
    }

    /// On a broker that lists `we-signed`, no applied list means the membership is unknown —
    /// nothing is sealed to the broker's word, and the message waits until a signed list applies.
    @Test func withoutASignedListNothingIsSealedOnABrokerThatKeepsOne() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), ghost = TaoAccount.generate()
        let broker = TaoFakeWeBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(ghost, "Ghost")
        let (model, me) = try model(broker)
        broker.add(me, "Me")
        broker.members = [anna, ghost, me]
        model.debugSetServerCapabilities([TaoWeSigned.capability])
        // No document yet: the broker names a ghost nobody signed in.
        try await model.debugLoadWeState()
        #expect(model.weState?.document == nil)
        #expect(model.weState?.sealableMembers(signedListRequired: true).isEmpty == true)
        #expect(model.weState?.sealableMembers(signedListRequired: false).count == 3, "an older broker keeps the broker's list")
        let id = model.debugAppendPendingWeMessage("Who is here?")
        await #expect(throws: TaoClientError.self) { _ = try await model.debugSendWeCopies(messageID: id) }
        #expect(broker.posts.isEmpty, "a copy was sealed to the broker's list")
        #expect(model.messages(for: TaoWe.chatID).first { $0.id == id }?.deliveryState == .pending, "the message waits")

        // The admin signs: the message goes, to the signed people only.
        try broker.sign([admin, anna, me])
        #expect(try await model.debugSendWeCopies(messageID: id))
        #expect(Set(broker.posts.flatMap { $0 }.map(\.recipientAccountID)) == [anna.accountID, me.accountID])
    }

    @Test func aListThatDoesNotHoldStopsTheSendAndAnAppliedOneStays() async throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate(), mallory = TaoAccount.generate()
        let broker = TaoFakeWeBroker(admin: admin)
        broker.add(anna, "Anna"); broker.add(mallory, "Mallory")
        let (model, me) = try model(broker)
        broker.add(me, "Me")
        broker.members = [anna, mallory, me]
        // Signed in the admin's name by another key: not applied, and with nothing applied We stops.
        try broker.sign([anna, mallory, me], by: mallory)
        try await model.debugLoadWeState()
        #expect(model.weState?.document == nil)
        #expect(model.weState?.documentRefused == true)
        let id = model.debugAppendPendingWeMessage("Anyone?")
        await #expect(throws: TaoClientError.self) { _ = try await model.debugSendWeCopies(messageID: id) }
        #expect(broker.posts.isEmpty, "a copy left on the broker's word")

        // The admin's own list holds; once applied, no list and an older list leave it be.
        broker.documents = []
        let first = try broker.sign([anna, me])
        let second = try broker.sign([anna, me, admin])
        try await model.debugLoadWeState()
        #expect(model.weState?.document == second)
        #expect(model.weState?.documentRefused == nil)
        broker.served = .some(nil)
        try await model.debugLoadWeState()
        #expect(model.weState?.document == second, "no list from the broker undid the applied one")
        broker.served = first
        try await model.debugLoadWeState()
        #expect(model.weState?.document == second, "an older list was applied")
        #expect(try await model.debugSendWeCopies(messageID: id))
        #expect(Set(broker.posts.flatMap { $0 }.map(\.recipientAccountID)) == [anna.accountID, me.accountID])
    }

    @Test func theAdminSignsRemovalsAtOnceAndAsksBeforeAdditions() async throws {
        let (model, me) = try model(TaoFakeWeBroker(admin: TaoAccount.generate()))
        let broker = TaoFakeWeBroker(admin: me)
        model.debugSetRequestHandler { method, path, body in
            if let data = try broker.handle(method, path, body, me: me.accountID) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        let anna = TaoAccount.generate(), bob = TaoAccount.generate(), carol = TaoAccount.generate()
        broker.add(anna, "Anna"); broker.add(bob, "Bob"); broker.add(carol, "Carol")
        broker.manager = true

        // Server Admin's list before any signed one: the admin is asked, nothing is signed yet.
        broker.list = [me, anna]
        try await model.debugLoadWeState()
        let question = try #require(model.pendingWeSigning)
        #expect(Set(question.added.map(\.accountID)) == [me.accountID, anna.accountID])
        #expect(broker.puts.isEmpty)
        #expect(TaoWeSigned.names(question.added).contains("Anna (\(shortAccount(anna.accountID)))"))
        await model.debugConfirmWeSigning()
        let first = try #require(broker.puts.last)
        #expect(first.revision == 1 && first.members == [me.accountID, anna.accountID].sorted())
        #expect(TaoGroups.verifyDocument(first, adminSigningPublicKey: me.signingPublicKey))
        #expect(model.weState?.document == first)
        #expect(model.pendingWeSigning == nil)

        // A removal is signed without asking.
        broker.list = [me]
        try await model.debugLoadWeState()
        #expect(model.pendingWeSigning == nil)
        let second = try #require(broker.puts.last)
        #expect(broker.puts.count == 2 && second.revision == 2 && second.members == [me.accountID])
        #expect(second.previous == TaoGroups.documentHash(first))

        // An addition put off is not asked again until the list changes.
        broker.list = [me, bob]
        try await model.debugLoadWeState()
        #expect(model.pendingWeSigning?.added.map(\.accountID) == [bob.accountID])
        model.declineWeSigning()
        try await model.debugLoadWeState()
        #expect(model.pendingWeSigning == nil)
        broker.list = [me, bob, carol]
        try await model.debugLoadWeState()
        #expect(Set(model.pendingWeSigning?.added.map(\.accountID) ?? []) == [bob.accountID, carol.accountID])
        #expect(broker.puts.count == 2)
    }
}
