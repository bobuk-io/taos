//
//  TaoMessageDeletionTests.swift
//  TaoSTests
//
//  docs/protocol.md "Deleting Messages" and "Contact Cards", docs/client.md "Deleting Messages":
//  every envelope carries its deletion keys; a tombstone removes its targets from its own chat only
//  (in We only the sender's own), a root takes its whole thread, and every deletion is remembered, so
//  a later copy, reply, reaction, edit or stream chunk stays gone; the deleting Mac sends the
//  tombstones and calls the broker from its outbox. Driven through the DEBUG request handler of a
//  hermetic `TaoClientModel()`.
//

import Foundation
import Testing
@testable import TaoS

struct TaoMessageDeletionWireTests {
    private func probe(_ object: [String: Any]) throws -> TaoPlaintextProbe {
        TaoPlaintextProbe(try JSONSerialization.data(withJSONObject: object))
    }

    /// "client|target|thread", "-" for a key that is not there.
    private func keys(_ probe: TaoPlaintextProbe) -> String {
        let keys = TaoMessageDeletion.keys(for: probe)
        return "\(keys.clientMessageID ?? "-")|\(keys.targetClientMessageID ?? "-")|\(keys.threadRootID ?? "-")"
    }

    @Test func theKeysComeFromThePlaintext() throws {
        let message = try probe(["version": "v1", "kind": "tao-silence-message", "client_message_id": "m-1"])
        #expect(keys(message) == "m-1|-|-")
        let reply = try probe(["version": "v1", "kind": "tao-silence-message", "client_message_id": "m-2",
                               "thread_root_id": "m-1"])
        #expect(keys(reply) == "m-2|-|m-1", "a reply names its root, so the broker finds the thread")
        for kind in ["tao-silence-reaction", "tao-silence-edit", "tao-silence-stream"] {
            let update = try probe(["version": "v1", "kind": kind, "target_client_message_id": "m-1"])
            #expect(keys(update) == "-|m-1|-")
        }
        for kind in ["tao-silence-delete", "tao-silence-read", "tao-silence-secret-request"] {
            let other = try probe(["version": "v1", "kind": kind, "client_message_id": "m-1",
                                   "target_client_message_id": "m-1"])
            #expect(keys(other) == "-|-|-")
        }
        #expect(keys(TaoPlaintextProbe(Data("legacy text".utf8))) == "-|-|-")
        // An id the broker would refuse with 400 is not sent as a key.
        let bad = try probe(["version": "v1", "kind": "tao-silence-message", "client_message_id": "no spaces"])
        #expect(keys(bad) == "-|-|-")
    }

    @Test func aKeyIsShortAndPlain() {
        #expect(TaoMessageDeletion.isValidKey("6F0F2B3E-2B1A-4C59-9A80-0D1C2A1E2F01"))
        #expect(TaoMessageDeletion.isValidKey("a.b_c:d-1"))
        #expect(!TaoMessageDeletion.isValidKey(""))
        #expect(!TaoMessageDeletion.isValidKey(String(repeating: "a", count: 129)))
        #expect(!TaoMessageDeletion.isValidKey("ü"))
    }

    @Test func everyEnvelopeCarriesItsKeysUnsigned() throws {
        let me = TaoAccount.generate()
        let plaintext = Data(#"{"version":"v1","kind":"tao-silence-message","text":"Hi","client_message_id":"client-message-0001"}"#.utf8)
        let envelope = try me.messageEnvelope(senderDeviceID: "d", recipientAccountID: me.accountID,
                                              recipientEncryptionPublicKey: me.encryptionPublicKey, plaintext: plaintext)
        #expect(envelope.clientMessageID == "client-message-0001")
        #expect(envelope.targetClientMessageID == nil)
        #expect(!canonicalMessage(envelope).contains("client-message-0001"), "the keys are outside the signature")
        let wire = try #require(try JSONSerialization.jsonObject(with: JSON.data(envelope)) as? [String: Any])
        #expect(wire["client_message_id"] as? String == "client-message-0001")
        #expect(wire["target_client_message_id"] == nil)

        let tombstone = try JSON.data(TaoDeletePayload(targetClientMessageIDs: ["m-1"], deletedAt: 1))
        let carrier = try me.messageEnvelope(senderDeviceID: "d", recipientAccountID: me.accountID,
                                             recipientEncryptionPublicKey: me.encryptionPublicKey, plaintext: tombstone)
        #expect(carrier.clientMessageID == nil && carrier.targetClientMessageID == nil, "a tombstone carries no keys")
    }

    @Test func weUpdatesAreNeverPushed() throws {
        let me = TaoAccount.generate()
        let anna = TaoAccount.generate()
        let members = [me, anna].map {
            TaoWeMember(accountID: $0.accountID, displayName: nil, signingPublicKey: $0.signingPublicKey,
                        encryptionPublicKey: $0.encryptionPublicKey, addedAt: 1)
        }
        let message = Data(#"{"version":"v1","kind":"tao-silence-message","chat":"we","text":"Hi","client_message_id":"w1"}"#.utf8)
        let reaction = Data(#"{"version":"v1","kind":"tao-silence-reaction","chat":"we","target_client_message_id":"w1","emoji":"👍","action":"add"}"#.utf8)
        let tombstone = try JSON.data(TaoDeletePayload(targetClientMessageIDs: ["w1"], deletedAt: 1, chat: "we"))

        let messageCopies = try me.weCopies(plaintext: message, deviceID: "d", members: members)
        #expect(messageCopies.first { $0.recipientAccountID == anna.accountID }?.pushBehavior == "notify")
        #expect(messageCopies.allSatisfy { $0.clientMessageID == "w1" })
        for update in [reaction, tombstone] {
            #expect(try me.weCopies(plaintext: update, deviceID: "d", members: members).allSatisfy { $0.pushBehavior == "suppress" })
        }
        #expect(try me.weCopies(plaintext: reaction, deviceID: "d", members: members).allSatisfy { $0.targetClientMessageID == "w1" })
    }

    /// The same line in a direct chat: a receipt, reaction, edit or profile update that notified would
    /// alert as "New message" and spend the sender's push window, so the reply after it came silent.
    @Test func onlyAMessageMayNotify() {
        func probe(_ json: String) -> TaoPlaintextProbe { TaoPlaintextProbe(Data(json.utf8)) }
        #expect(probe(#"{"version":"v1","kind":"tao-silence-message","text":"Hi"}"#).mayNotify)
        for kind in ["tao-silence-read", "tao-silence-reaction", "tao-silence-edit", "tao-silence-iam", "tao-silence-delete"] {
            #expect(!probe(#"{"version":"v1","kind":"\#(kind)"}"#).mayNotify, "\(kind)")
        }
        #expect(!probe(#"{"version":"v2","kind":"tao-silence-message"}"#).mayNotify)
        #expect(!probe("plain text").mayNotify)
    }

    @Test func aTombstoneBelongsToOneChat() {
        let me = "ME"
        func envelope(from sender: String, to recipient: String, chatID: String? = nil) -> MessageEnvelopePayload {
            MessageEnvelopePayload(messageID: "t", senderAccountID: sender, senderDeviceID: "d", recipientAccountID: recipient,
                                   sentAt: 1, nonce: "n", ciphertext: "c", envelopeSignature: "s", chatID: chatID)
        }
        let direct = TaoDeletePayload(targetClientMessageIDs: ["x"], deletedAt: 1)
        #expect(TaoMessageDeletion.chat(of: envelope(from: "ANNA", to: me), tombstone: direct, ownAccountID: me) == "ANNA")
        // A peer cannot point at another chat, whatever it writes into the payload.
        var claim = direct
        claim.syncRecipientAccountID = "BOB"
        #expect(TaoMessageDeletion.chat(of: envelope(from: "ANNA", to: me), tombstone: claim, ownAccountID: me) == "ANNA")
        // A self-sync copy names its chat; Saved Messages is the own id.
        #expect(TaoMessageDeletion.chat(of: envelope(from: me, to: me), tombstone: claim, ownAccountID: me) == "BOB")
        var saved = direct
        saved.syncRecipientAccountID = me
        #expect(TaoMessageDeletion.chat(of: envelope(from: me, to: me), tombstone: saved, ownAccountID: me) == me)
        #expect(TaoMessageDeletion.chat(of: envelope(from: me, to: me), tombstone: direct, ownAccountID: me) == nil)
        // We needs both markers.
        var we = direct
        we.chat = "we"
        #expect(TaoMessageDeletion.chat(of: envelope(from: "ANNA", to: me, chatID: "we"), tombstone: we, ownAccountID: me) == "we")
        #expect(TaoMessageDeletion.chat(of: envelope(from: "ANNA", to: me), tombstone: we, ownAccountID: me) == nil)
        #expect(TaoMessageDeletion.chat(of: envelope(from: "ANNA", to: me, chatID: "we"), tombstone: direct, ownAccountID: me) == nil)
        #expect(TaoMessageDeletion.mayDelete(chatID: "ANNA", isOwn: false))
        #expect(TaoMessageDeletion.mayDelete(chatID: "we", isOwn: true))
        #expect(!TaoMessageDeletion.mayDelete(chatID: "we", isOwn: false))
    }

    @Test func theBrokerCallNamesItsChatOneWay() throws {
        let direct = TaoDeleteMessagesRequestPayload(chat: "ANNA", clientMessageIDs: ["m-1"], messageIDs: [], fileIDs: [])
        let json = try #require(try JSONSerialization.jsonObject(with: JSON.data(direct)) as? [String: Any])
        #expect(json["peer_account_id"] as? String == "ANNA")
        #expect(json["chat_id"] == nil)
        #expect(json["client_message_ids"] as? [String] == ["m-1"])
        #expect(json["message_ids"] == nil && json["file_ids"] == nil, "empty lists stay off the wire")

        let we = TaoDeleteMessagesRequestPayload(chat: "we", clientMessageIDs: [], messageIDs: ["t-1"], fileIDs: [])
        let weJSON = try #require(try JSONSerialization.jsonObject(with: JSON.data(we)) as? [String: Any])
        #expect(weJSON["chat_id"] as? String == "we" && weJSON["peer_account_id"] == nil)

        let many = TaoDeleteMessagesRequestPayload(chat: "ANNA", clientMessageIDs: (0..<1_201).map { "m\($0)" },
                                                   messageIDs: ["t"], fileIDs: [])
        #expect(many.batches.map(\.clientMessageIDs.count) == [500, 500, 201])
        #expect(many.batches.map(\.messageIDs.count) == [1, 0, 0])
        #expect(TaoDeleteMessagesRequestPayload(chat: "ANNA", clientMessageIDs: [], messageIDs: [], fileIDs: []).batches.isEmpty)

        let answer = try JSONDecoder().decode(TaoDeleteMessagesResponsePayload.self, from: Data(#"{"deleted_message_ids":["t"]}"#.utf8))
        #expect(answer.deletedMessageIDs == ["t"] && answer.deletedFileIDs.isEmpty && answer.refusedClientMessageIDs.isEmpty)
    }

    @Test func theMemoryRoundTrips() throws {
        var memory = TaoDeletedMessageIDs()
        memory.insert(["b", "a", ""], chat: "ANNA")
        let decoded = try JSONDecoder().decode(TaoDeletedMessageIDs.self, from: JSON.data(memory))
        #expect(decoded == memory)
        #expect(decoded.contains("a", chat: "ANNA") && !decoded.contains("a", chat: "BOB"))
        #expect(decoded.containsAny([nil, "b"], chat: "ANNA"))
        #expect(!decoded.contains("", chat: "ANNA"))
        #expect(String(decoding: try JSON.data(memory), as: UTF8.self) == #"{"ANNA":["a","b"]}"#)
    }

    @Test func aCardIsLenientAndChecksBothKeys() throws {
        let broken = try JSONDecoder().decode(TaoContactCard.self, from: Data(#"{"account_id":"A","display_name":7}"#.utf8))
        #expect(!broken.isValid)
        let card = TaoContactCard(accountID: "A", displayName: "Wika", kind: "bot", signingPublicKey: "s", encryptionPublicKey: "e")
        #expect(card.isValid && card.isBot)
        #expect(card.pushPreview == "Contact: Wika")
        let account = AccountPublicPayload(accountID: "A", displayName: nil, avatar: nil, signingPublicKey: "s",
                                           encryptionPublicKey: "e", activeDeviceIDs: [])
        #expect(card.keysMatch(account))
        var other = account
        other.signingPublicKey = "x"
        #expect(!card.keysMatch(other))
        other = account
        other.encryptionPublicKey = "x"
        #expect(!card.keysMatch(other))
    }
}

@MainActor
struct TaoMessageDeletionModelTests {
    private func envelope(
        _ payload: [String: Any],
        from sender: TaoAccount,
        to recipient: TaoAccount,
        chat: String? = nil,
        sequence: Int
    ) throws -> MessageEnvelopePayload {
        var envelope = try sender.messageEnvelope(
            senderDeviceID: "elsewhere",
            recipientAccountID: recipient.accountID,
            recipientEncryptionPublicKey: recipient.encryptionPublicKey,
            plaintext: try JSONSerialization.data(withJSONObject: payload),
            chatID: chat
        )
        envelope.serverSequence = sequence
        return envelope
    }

    private func message(_ text: String, id: String) -> [String: Any] {
        ["version": "v1", "kind": "tao-silence-message", "text": text, "client_message_id": id]
    }

    private func tombstone(_ targets: [String], extra: [String: Any] = [:]) -> [String: Any] {
        (["version": "v1", "kind": "tao-silence-delete", "target_client_message_ids": targets,
          "deleted_at": 1_792_000_000_000] as [String: Any]).merging(extra) { $1 }
    }

    /// A hermetic model signed in as `me`, with Anna and Bob as contacts.
    private func model(anna: TaoAccount, bob: TaoAccount) throws -> (TaoClientModel, TaoAccount) {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(
            contacts: [.init("Anna", anna.accountID), .init("Bob", bob.accountID)],
            messages: []
        )
        return (model, try #require(model.account))
    }

    @Test func aTombstoneRemovesItsTargetsFromItsOwnChatOnly() throws {
        let anna = TaoAccount.generate()
        let bob = TaoAccount.generate()
        let (model, me) = try model(anna: anna, bob: bob)
        model.debugIngestHistoryEnvelope(try envelope(message("Hi from Anna", id: "a1"), from: anna, to: me, sequence: 1))
        model.debugIngestHistoryEnvelope(try envelope(message("Hi from Bob", id: "a1"), from: bob, to: me, sequence: 2))
        #expect(model.messages(for: anna.accountID).count == 1)

        // Bob names Anna's id: his own chat loses its message, Anna's keeps hers.
        model.debugIngestHistoryEnvelope(try envelope(tombstone(["a1"]), from: bob, to: me, sequence: 3))
        #expect(model.messages(for: bob.accountID).isEmpty)
        #expect(model.messages(for: anna.accountID).map(\.text) == ["Hi from Anna"])

        // Either side deletes any message of a direct chat: Anna deletes hers, a late copy stays gone.
        model.debugIngestHistoryEnvelope(try envelope(tombstone(["a1"]), from: anna, to: me, sequence: 4))
        #expect(model.messages(for: anna.accountID).isEmpty)
        model.debugIngestHistoryEnvelope(try envelope(message("Hi from Anna", id: "a1"), from: anna, to: me, sequence: 1))
        #expect(model.messages(for: anna.accountID).isEmpty, "a deleted message came back from history")
        #expect(model.debugDeletedIDs(in: anna.accountID).contains("a1"))
    }

    @Test func aTombstoneForAMessageNeverSeenIsRemembered() throws {
        let anna = TaoAccount.generate()
        let bob = TaoAccount.generate()
        let (model, me) = try model(anna: anna, bob: bob)
        model.debugIngestHistoryEnvelope(try envelope(tombstone(["later"]), from: anna, to: me, sequence: 1))
        model.debugIngestHistoryEnvelope(try envelope(message("Slow copy", id: "later"), from: anna, to: me, sequence: 2))
        // Nor do a reaction, an edit or a stream chunk bring it back.
        model.debugIngestHistoryEnvelope(try envelope(
            ["version": "v1", "kind": "tao-silence-stream", "target_client_message_id": "later", "state": "delta", "delta": "x"],
            from: anna, to: me, sequence: 3
        ))
        #expect(model.messages(for: anna.accountID).isEmpty)
    }

    @Test func aSelfSyncTombstoneDeletesInTheChatItNames() throws {
        let anna = TaoAccount.generate()
        let bob = TaoAccount.generate()
        let (model, me) = try model(anna: anna, bob: bob)
        var mine = message("Mine to Anna", id: "o1")
        mine["sync_recipient_account_id"] = anna.accountID
        model.debugIngestHistoryEnvelope(try envelope(mine, from: me, to: me, sequence: 1))
        #expect(model.messages(for: anna.accountID).first?.isOutgoing == true)

        model.debugIngestHistoryEnvelope(try envelope(tombstone(["o1"], extra: ["sync_recipient_account_id": anna.accountID]),
                                                      from: me, to: me, sequence: 2))
        #expect(model.messages(for: anna.accountID).isEmpty)
    }

    @Test func inWeOnlyTheAuthorDeletes() throws {
        let anna = TaoAccount.generate()
        let bob = TaoAccount.generate()
        let (model, me) = try model(anna: anna, bob: bob)
        let members = [anna, bob, me].map {
            TaoWeMember(accountID: $0.accountID, displayName: nil, signingPublicKey: $0.signingPublicKey,
                        encryptionPublicKey: $0.encryptionPublicKey, addedAt: 1)
        }
        model.debugApplyWeState(TaoWeState(member: true, members: members))
        var annas = message("Anna in We", id: "w1")
        annas["chat"] = "we"
        model.debugIngestHistoryEnvelope(try envelope(annas, from: anna, to: me, chat: "we", sequence: 1))

        // Bob may not delete Anna's message, and his tombstone does not stop it coming again.
        model.debugIngestHistoryEnvelope(try envelope(tombstone(["w1"], extra: ["chat": "we"]), from: bob, to: me,
                                                      chat: "we", sequence: 2))
        #expect(model.messages(for: TaoWe.chatID).map(\.text) == ["Anna in We"])
        model.debugIngestHistoryEnvelope(try envelope(tombstone(["w2"], extra: ["chat": "we"]), from: bob, to: me,
                                                      chat: "we", sequence: 3))
        var later = message("Anna again", id: "w2")
        later["chat"] = "we"
        model.debugIngestHistoryEnvelope(try envelope(later, from: anna, to: me, chat: "we", sequence: 4))
        #expect(model.messages(for: TaoWe.chatID).count == 2)

        // A tombstone without both markers is dropped.
        model.debugIngestHistoryEnvelope(try envelope(tombstone(["w1"]), from: anna, to: me, chat: "we", sequence: 5))
        #expect(model.messages(for: TaoWe.chatID).count == 2)

        model.debugIngestHistoryEnvelope(try envelope(tombstone(["w1"], extra: ["chat": "we"]), from: anna, to: me,
                                                      chat: "we", sequence: 6))
        #expect(model.messages(for: TaoWe.chatID).map(\.text) == ["Anna again"])

        let row = try #require(model.messages(for: TaoWe.chatID).first)
        #expect(!model.canDelete(row), "in We only one's own messages")
    }

    @Test func aRootTakesItsWholeThread() throws {
        let anna = TaoAccount.generate()
        let bob = TaoAccount.generate()
        let (model, me) = try model(anna: anna, bob: bob)
        model.debugIngestHistoryEnvelope(try envelope(message("Root", id: "r1"), from: anna, to: me, sequence: 1))
        var reply = message("Her reply", id: "r2")
        reply["thread_root_id"] = "r1"
        model.debugIngestHistoryEnvelope(try envelope(reply, from: anna, to: me, sequence: 2))
        var mine = message("My reply", id: "r3")
        mine["thread_root_id"] = "r1"
        mine["sync_recipient_account_id"] = anna.accountID
        model.debugIngestHistoryEnvelope(try envelope(mine, from: me, to: me, sequence: 3))
        let root = try #require(model.messages(for: anna.accountID).first)
        #expect(model.threadMessages(for: root).count == 2)
        #expect(model.deleteConfirmationTitle(for: root) == "Delete thread?")
        #expect(model.deleteConfirmationText(for: root)
                == "This message and its 2 replies will be deleted for you and Anna on every device.")

        // Her tombstone names the root only: every reply goes, whoever wrote it.
        model.debugIngestHistoryEnvelope(try envelope(tombstone(["r1"]), from: anna, to: me, sequence: 4))
        #expect(model.messages(for: anna.accountID).isEmpty)
        #expect(model.threadMessages(for: root).isEmpty)

        // A reply that comes later stays gone.
        var late = message("Late reply", id: "r4")
        late["thread_root_id"] = "r1"
        model.debugIngestHistoryEnvelope(try envelope(late, from: anna, to: me, sequence: 5))
        #expect(model.threadMessages(for: root).isEmpty)
    }

    @Test func inWeTheRootsAuthorTakesEveryonesReplies() throws {
        let anna = TaoAccount.generate()
        let bob = TaoAccount.generate()
        let (model, me) = try model(anna: anna, bob: bob)
        let members = [anna, bob, me].map {
            TaoWeMember(accountID: $0.accountID, displayName: nil, signingPublicKey: $0.signingPublicKey,
                        encryptionPublicKey: $0.encryptionPublicKey, addedAt: 1)
        }
        model.debugApplyWeState(TaoWeState(member: true, members: members))
        func we(_ text: String, id: String, root: String? = nil) -> [String: Any] {
            var payload = message(text, id: id)
            payload["chat"] = "we"
            if let root { payload["thread_root_id"] = root }
            return payload
        }
        model.debugIngestHistoryEnvelope(try envelope(we("Anna's root", id: "w1"), from: anna, to: me, chat: "we", sequence: 1))
        model.debugIngestHistoryEnvelope(try envelope(we("Bob's reply", id: "w2", root: "w1"), from: bob, to: me,
                                                      chat: "we", sequence: 2))

        // Bob cannot take Anna's thread by naming her root.
        model.debugIngestHistoryEnvelope(try envelope(tombstone(["w1"], extra: ["chat": "we"]), from: bob, to: me,
                                                      chat: "we", sequence: 3))
        let root = try #require(model.messages(for: TaoWe.chatID).first)
        #expect(model.threadMessages(for: root).map(\.text) == ["Bob's reply"])

        // Anna can: her root and Bob's reply go, and a later reply to it stays gone.
        model.debugIngestHistoryEnvelope(try envelope(tombstone(["w1"], extra: ["chat": "we"]), from: anna, to: me,
                                                      chat: "we", sequence: 4))
        #expect(model.messages(for: TaoWe.chatID).isEmpty)
        #expect(model.threadMessages(for: root).isEmpty)
        model.debugIngestHistoryEnvelope(try envelope(we("Bob again", id: "w3", root: "w1"), from: bob, to: me,
                                                      chat: "we", sequence: 5))
        #expect(model.threadMessages(for: root).isEmpty)
    }

    @Test func deletingMyWeRootTakesTheThreadHere() throws {
        let anna = TaoAccount.generate()
        let bob = TaoAccount.generate()
        let (model, me) = try model(anna: anna, bob: bob)
        model.debugApplyWeState(TaoWeState(member: true, members: [anna, me].map {
            TaoWeMember(accountID: $0.accountID, displayName: nil, signingPublicKey: $0.signingPublicKey,
                        encryptionPublicKey: $0.encryptionPublicKey, addedAt: 1)
        }))
        var mine = message("My root", id: "m1")
        mine["chat"] = "we"
        model.debugIngestHistoryEnvelope(try envelope(mine, from: me, to: me, chat: "we", sequence: 1))
        var reply = message("Anna's reply", id: "m2")
        reply["chat"] = "we"
        reply["thread_root_id"] = "m1"
        model.debugIngestHistoryEnvelope(try envelope(reply, from: anna, to: me, chat: "we", sequence: 2))
        let root = try #require(model.messages(for: TaoWe.chatID).first)
        #expect(model.canDelete(root))
        #expect(model.deleteConfirmationText(for: root) == "This message and its 1 reply will be deleted for everyone in We.")

        model.deleteMessage(root)

        #expect(model.messages(for: TaoWe.chatID).isEmpty)
        #expect(model.threadMessages(for: root).isEmpty)
    }

    @Test func deletingQueuesTheTombstonesAndTheBrokerCall() async throws {
        let anna = TaoAccount.generate()
        let bob = TaoAccount.generate()
        let (model, me) = try model(anna: anna, bob: bob)
        model.debugIngestHistoryEnvelope(try envelope(message("Delete me", id: "d1"), from: anna, to: me, sequence: 1))
        let row = try #require(model.messages(for: anna.accountID).first)
        #expect(model.canDelete(row), "either side deletes any message of a direct chat")
        #expect(model.deleteConfirmationText(for: row) == "It will be deleted for you and Anna on every device.")

        var sent: [(path: String, envelope: MessageEnvelopePayload)] = []
        var calls: [TaoDeleteMessagesRequestPayload] = []
        var failFirstCall = true
        model.debugSetRequestHandler { method, path, body in
            switch (method, path) {
            case ("POST", "/v1/messages"):
                let envelope = try JSONDecoder().decode(MessageEnvelopePayload.self, from: body)
                sent.append((path, envelope))
                return try JSON.data(SendMessageResponsePayload(messageID: envelope.messageID, deliveredDeviceIDs: [],
                                                                serverSequence: 10 + sent.count))
            case ("POST", "/v1/messages/delete"):
                if failFirstCall {
                    failFirstCall = false
                    throw TaoClientError.server("offline")
                }
                calls.append(try JSONDecoder().decode(TaoDeleteMessagesRequestPayload.self, from: body))
                return Data(#"{"deleted_message_ids":[],"deleted_file_ids":[],"refused_client_message_ids":[]}"#.utf8)
            default:
                throw TaoClientError.server("unexpected \(method) \(path)")
            }
        }

        model.debugDeleteAndQueue(row.id)
        #expect(model.messages(for: anna.accountID).isEmpty, "the bubble goes at once")
        #expect(model.debugPendingDeletions.count == 1)

        await model.debugFlushPendingDeletions()
        #expect(sent.count == 2, "the peer's tombstone and the self-sync copy")
        #expect(model.debugPendingDeletions.count == 1, "a failed broker call stays in the outbox")

        await model.debugFlushPendingDeletions()
        #expect(sent.count == 2, "the tombstones are not sent again")
        #expect(model.debugPendingDeletions.isEmpty)
        #expect(calls.first?.peerAccountID == anna.accountID)
        #expect(calls.first?.clientMessageIDs == ["d1"])

        // The fixture's Anna is sealed for with a stand-in key, so only the self-sync copy opens here.
        let toAnna = try #require(sent.first { $0.envelope.recipientAccountID == anna.accountID }?.envelope)
        #expect(toAnna.pushBehavior == "suppress")
        #expect(toAnna.clientMessageID == nil && toAnna.targetClientMessageID == nil)
        let selfCopy = try #require(sent.first { $0.envelope.recipientAccountID == me.accountID }?.envelope)
        let selfPayload = try #require(try JSONSerialization.jsonObject(with: me.decrypt(envelope: selfCopy)) as? [String: Any])
        #expect(selfPayload["kind"] as? String == "tao-silence-delete")
        #expect(selfPayload["target_client_message_ids"] as? [String] == ["d1"])
        #expect(selfPayload["sync_recipient_account_id"] as? String == anna.accountID)
        #expect(selfCopy.pushBehavior == "suppress")
    }

    @Test func aCardArrivesWithItsAccount() throws {
        let anna = TaoAccount.generate()
        let bob = TaoAccount.generate()
        let (model, me) = try model(anna: anna, bob: bob)
        let wika = TaoAccount.generate()
        var card = message("", id: "c1")
        card["contact"] = ["account_id": wika.accountID, "display_name": "Wika", "kind": "bot",
                           "signing_public_key": wika.signingPublicKey, "encryption_public_key": wika.encryptionPublicKey]
        model.debugIngestHistoryEnvelope(try envelope(card, from: anna, to: me, sequence: 1))

        let row = try #require(model.messages(for: anna.accountID).first)
        #expect(row.contactCard?.accountID == wika.accountID)
        #expect(row.previewText == "Contact: Wika")
        #expect(model.canForward(row))
        #expect(model.contactCardContact(try #require(row.contactCard)) == nil, "not in the roster: Add")
        #expect(model.contactCardContact(TaoContactCard(accountID: bob.accountID, displayName: "Bob", kind: nil,
                                                        signingPublicKey: "s", encryptionPublicKey: "e")) != nil)
    }
}
