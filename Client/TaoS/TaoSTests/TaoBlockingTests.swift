//
//  TaoBlockingTests.swift
//  TaoSTests
//
//  docs/client.md "Blocking and reporting" on the client: the block
//  list is kept sealed on the device, a direct envelope a blocked account signed is acked and dropped
//  on every incoming path, a blocked member's message in We or a group is kept but drawn collapsed,
//  and nothing — a read receipt, a reaction — goes to a blocked account. Hermetic models and
//  temporary folders; nothing reaches a server or the real Keychain.
//

import CryptoKit
import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoBlockingTests {
    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("taos-block-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("block-list.tsl")
    }

    @Test func theListIsKeptSealedForItsAccountOnly() throws {
        let store = TaoLocalStore(keySource: TaoMemoryLocalStoreKey(SymmetricKey(size: .bits256)))
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(TaoBlockList.load(for: "me", at: url, store: store) == nil, "nothing kept yet")

        TaoBlockList.save(["spammer", "troll"], for: "me", at: url, store: store)
        #expect(TaoBlockList.load(for: "me", at: url, store: store) == ["spammer", "troll"])
        // Sealed: the ids are not on disk in the clear, and the file is TSL1.
        let raw = try Data(contentsOf: url)
        #expect(TaoLocalSeal.isSealed(raw))
        #expect(raw.range(of: Data("spammer".utf8)) == nil)
        // Another account's list reads as none; another key cannot open it.
        #expect(TaoBlockList.load(for: "someone-else", at: url, store: store) == nil)
        let other = TaoLocalStore(keySource: TaoMemoryLocalStoreKey(SymmetricKey(size: .bits256)))
        #expect(TaoBlockList.load(for: "me", at: url, store: other) == nil)
    }

    @Test func aBlockedSignersDirectEnvelopeIsDroppedButNotTheirSharedChatCopies() throws {
        let own = TaoAccount.generate()
        let peer = TaoAccount.generate()
        let bot = TaoAccount.generate()
        func envelope(from signer: TaoAccount, chat: String? = nil, delegatedBy: String? = nil) throws -> MessageEnvelopePayload {
            var made = try signer.messageEnvelope(senderDeviceID: "d", recipientAccountID: own.accountID,
                                                  recipientEncryptionPublicKey: own.encryptionPublicKey,
                                                  plaintext: Data("hi".utf8))
            made.chatID = chat
            made.delegatedBy = delegatedBy
            return made
        }
        let blocked: Set<String> = [peer.accountID, bot.accountID]
        #expect(TaoBlockList.drops(try envelope(from: peer), ownAccountID: own.accountID, blocked: blocked))
        #expect(!TaoBlockList.drops(try envelope(from: own), ownAccountID: own.accountID, blocked: [own.accountID]),
                "the account itself is never blocked")
        // We and groups keep the copy (threads hold); it is collapsed instead.
        #expect(!TaoBlockList.drops(try envelope(from: peer, chat: "we"), ownAccountID: own.accountID, blocked: blocked))
        #expect(TaoBlockList.collapses(authorAccountID: peer.accountID, chatID: "we", ownAccountID: own.accountID, blocked: blocked))
        #expect(!TaoBlockList.collapses(authorAccountID: peer.accountID, chatID: peer.accountID, ownAccountID: own.accountID, blocked: blocked))
        #expect(!TaoBlockList.collapses(authorAccountID: own.accountID, chatID: "we", ownAccountID: own.accountID, blocked: [own.accountID]))
        // A delegate's self-sync copy is the delegate's: a blocked bot's is dropped.
        var delegated = try envelope(from: own, delegatedBy: bot.accountID)
        delegated.senderAccountID = own.accountID
        #expect(TaoBlockList.drops(delegated, ownAccountID: own.accountID, blocked: blocked))
    }

    /// The inbox: the blocked peer's envelopes are acked so the broker stops handing them out, nothing
    /// of them is shown, nobody is asked for their key, and the envelopes behind them still arrive.
    @Test func aBlockedSignersEnvelopeFromTheInboxIsAckedAndNeverShown() async throws {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        let ownKey = try #require(model.account?.encryptionPublicKey)
        let spammer = TaoAccount.generate()
        let friend = TaoAccount.generate()
        model.debugDiscoverContact(displayName: "Spammer", accountID: spammer.accountID, signingPublicKey: spammer.signingPublicKey)
        model.debugDiscoverContact(displayName: "Friend", accountID: friend.accountID, signingPublicKey: friend.signingPublicKey)
        model.debugSetBlocked([spammer.accountID])

        let queued = try spammer.messageEnvelope(senderDeviceID: "s", recipientAccountID: own,
                                                 recipientEncryptionPublicKey: ownKey, plaintext: Data("buy now".utf8))
        let reaction = try spammer.messageEnvelope(
            senderDeviceID: "s", recipientAccountID: own, recipientEncryptionPublicKey: ownKey,
            plaintext: try TaoClientModel().reactionPlaintext(target: "x", emoji: "👍", add: true)
        )
        let hello = try friend.messageEnvelope(senderDeviceID: "f", recipientAccountID: own,
                                               recipientEncryptionPublicKey: ownKey, plaintext: Data("hello".utf8))
        let inbox = InboxResponsePayload(messages: [queued, reaction, hello].map {
            InboxMessagePayload(deliveryID: UUID().uuidString, deviceID: model.deviceID, envelope: $0)
        })
        var acked: [String] = []
        var other: [String] = []
        model.debugSetRequestHandler { method, path, body in
            if method == "GET", path.hasPrefix("/v1/inbox/") { return try JSON.data(inbox) }
            if method == "POST", path.hasSuffix("/ack") {
                let ids = (try JSONSerialization.jsonObject(with: body) as? [String: Any])?["message_ids"] as? [String] ?? []
                acked += ids
                return try JSONSerialization.data(withJSONObject: ["acked_message_ids": ids])
            }
            other.append("\(method) \(path)")
            throw TaoClientError.server(#"{"error":"not part of this test"}"#)
        }

        let received = try await model.debugPollSavedInbox()

        #expect(received == 1)
        #expect(Set(acked) == [queued.messageID, reaction.messageID, hello.messageID])
        #expect(model.messages(for: spammer.accountID).isEmpty)
        #expect(model.messages(for: friend.accountID).map(\.text) == ["hello"])
        // The read receipt for Friend's message is the only send; nothing went to the spammer.
        #expect(!other.contains { $0.contains(spammer.accountID) }, "\(other)")
        #expect(model.activity.entries.contains { $0.text.contains(queued.messageID) && $0.text.contains("blocked") })
    }

    /// History, the chat's banner and the history around a message go through the same check.
    @Test func everyOtherPathDropsTheBlockedSignerToo() throws {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        let ownKey = try #require(model.account?.encryptionPublicKey)
        let spammer = TaoAccount.generate()
        model.debugSetBlocked([spammer.accountID])
        let envelope = try spammer.messageEnvelope(senderDeviceID: "s", recipientAccountID: own,
                                                   recipientEncryptionPublicKey: ownKey, plaintext: Data("old spam".utf8))
        #expect(model.noteVerification(of: envelope, outcome: .verified) == .dropAcked)
        var inWe = envelope
        inWe.chatID = "we"
        #expect(model.noteVerification(of: inWe, outcome: .verified) == .take)
        model.debugSetBlocked([])
        #expect(model.noteVerification(of: envelope, outcome: .verified) == .take)
    }

    @Test func noReadReceiptGoesToABlockedAccount() async throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let spammer = TaoAccount.generate()
        model.debugDiscoverContact(displayName: "Spammer", accountID: spammer.accountID, signingPublicKey: spammer.signingPublicKey)
        var sends = 0
        model.debugSetRequestHandler { method, path, _ in
            if method == "POST", path == "/v1/messages" { sends += 1 }
            return try JSONSerialization.data(withJSONObject: ["message_id": UUID().uuidString])
        }
        model.debugSetBlocked([spammer.accountID])
        await model.sendReadReceipts(contactID: spammer.accountID, clientMessageIDs: ["m1"])
        #expect(sends == 0)
    }

    @Test func aReactionToABlockedContactsMessageIsNotMade() throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let peer = "spammer00000000000000000000000000000000000001"
        model.debugInstallFixture(contacts: [.init("Spammer", peer)],
                                  messages: [.init(contactID: peer, text: "spam", transportMessageID: "tx-1")])
        model.debugSetBlocked([peer])
        let message = try #require(model.messages(for: peer).first)
        model.toggleReaction(messageID: message.id, emoji: "👍")
        #expect(model.messages(for: peer).first?.reactions.isEmpty == true)
        model.debugSetBlocked([])
        model.toggleReaction(messageID: message.id, emoji: "👍")
        #expect(model.messages(for: peer).first?.reactions["👍"] != nil)
    }

    @Test func aBlockedMembersMessageInWeIsCollapsedNotDropped() {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        let member = "member0000000000000000000000000000000000001"
        model.debugSetBlocked([member])
        #expect(model.collapsesAsBlocked(authorAccountID: member, chatID: TaoWe.chatID))
        #expect(!model.collapsesAsBlocked(authorAccountID: "someoneElse", chatID: TaoWe.chatID))
        #expect(!model.collapsesAsBlocked(authorAccountID: own, chatID: TaoWe.chatID))
    }
}
