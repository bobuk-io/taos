//
//  TaoWeTests.swift
//  TaoSTests
//
//  docs/client.md "We": a copy belongs to We, the server's shared chat, only when the broker's
//  `chat_id` and the payload's `chat` both say "we"; a message is sealed once for every member and
//  sent in one request; a member the broker says is missing gets a copy of the same message; a removed
//  member cannot write; and We's state and authors survive a relaunch. Driven through the DEBUG
//  request handler of a hermetic `TaoClientModel()`.
//

import Foundation
import Testing
@testable import TaoS

struct TaoWeRoutingTests {
    @Test func bothMarkersDecide() {
        #expect(TaoWe.route(envelopeChatID: nil, payloadChat: nil) == .direct)
        #expect(TaoWe.route(envelopeChatID: "we", payloadChat: "we") == .we)
        #expect(TaoWe.route(envelopeChatID: "we", payloadChat: nil) == .drop)
        #expect(TaoWe.route(envelopeChatID: nil, payloadChat: "we") == .drop)
        #expect(TaoWe.route(envelopeChatID: "later", payloadChat: "later") == .drop)
    }

    @Test func theWireCarriesTheChat() throws {
        let envelope = try JSONDecoder().decode(MessageEnvelopePayload.self, from: Data("""
        {"message_id":"m","sender_account_id":"a","sender_device_id":"d","recipient_account_id":"b",
         "sent_at":1,"nonce":"n","ciphertext":"c","envelope_signature":"s","chat_id":"we"}
        """.utf8))
        #expect(envelope.chatID == "we")
        // docs/protocol.md "Envelope v2": a copy in We carries its chat, signed and in the AAD; a
        // direct envelope carries none.
        let account = TaoAccount.generate()
        let copy = try #require(try account.weCopies(plaintext: Data("{}".utf8), deviceID: "d", members: [
            TaoWeMember(accountID: account.accountID, displayName: "Me", signingPublicKey: account.signingPublicKey,
                        encryptionPublicKey: account.encryptionPublicKey, addedAt: 1),
        ]).first)
        #expect(copy.chatID == "we" && taoEnvelopeHeader(copy).contains("\nchat-id:we\n"))
        let wire = String(decoding: try JSON.data(copy), as: UTF8.self)
        #expect(wire.contains(#""chat_id":"we""#))
        #expect(TaoEnvelopeVerification.check(copy, signingPublicKey: account.signingPublicKey) == .verified)
        let opened = try account.decrypt(envelope: copy)
        #expect(opened == Data("{}".utf8))
        var moved = copy
        moved.chatID = nil
        #expect(TaoEnvelopeVerification.check(moved, signingPublicKey: account.signingPublicKey) != .verified)
        let direct = try account.messageEnvelope(senderDeviceID: "d", recipientAccountID: account.accountID,
            recipientEncryptionPublicKey: account.encryptionPublicKey, plaintext: Data("x".utf8))
        let directWire = String(decoding: try JSON.data(direct), as: UTF8.self)
        #expect(direct.chatID == nil && !directWire.contains("chat_id"))
        #expect(TaoPlaintextProbe(Data(#"{"version":"v1","kind":"tao-silence-message","chat":"we"}"#.utf8)).chat == "we")
        #expect(TaoPlaintextProbe(Data("plain text".utf8)).chat == nil)
    }

    @Test func copiesGoInRequestsOfAThousand() throws {
        let account = TaoAccount.generate()
        let one = try account.messageEnvelope(senderDeviceID: "d", recipientAccountID: account.accountID,
            recipientEncryptionPublicKey: account.encryptionPublicKey, plaintext: Data("x".utf8))
        let batches = TaoWe.batches(Array(repeating: one, count: 2_345))
        #expect(batches.map(\.count) == [1_000, 1_000, 345])
        #expect(TaoWe.batches([]).isEmpty)
    }

    @Test func outOfWeTheLastListStillNamesTheAuthors() {
        let anna = TaoWeMember(accountID: "ANNA", displayName: "Anna", signingPublicKey: "s",
                               encryptionPublicKey: "e", addedAt: 1)
        let removed = TaoWeState.from(TaoWeChatPayload(chatID: "we", member: false, members: []),
                                      previous: TaoWeState(member: true, members: [anna]))
        #expect(!removed.member)
        #expect(removed.name(of: "ANNA") == "Anna")
        let back = TaoWeState.from(TaoWeChatPayload(chatID: "we", member: true, members: []), previous: removed)
        #expect(back.member && back.members.isEmpty)
    }

    @Test func aSendOwesEveryMemberWithoutACopy() {
        let members = ["a", "b", "c"].map {
            TaoWeMember(accountID: $0, displayName: nil, signingPublicKey: "s", encryptionPublicKey: "e", addedAt: 1)
        }
        #expect(TaoWe.recipientsOwed(members: members, accepted: ["b"]).map(\.accountID) == ["a", "c"])
        #expect(TaoWe.preview(author: "Anna", text: "hello") == "Anna: hello")
    }
}

@MainActor
struct TaoWeModelTests {
    private func member(_ account: TaoAccount, _ name: String) -> TaoWeMember {
        TaoWeMember(accountID: account.accountID, displayName: name, signingPublicKey: account.signingPublicKey,
                    encryptionPublicKey: account.encryptionPublicKey, addedAt: 1_792_000_000_000)
    }

    private func copy(
        _ payload: [String: Any],
        from sender: TaoAccount,
        to recipient: TaoAccount,
        chat: String?,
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

    private func modelInWe() throws -> (TaoClientModel, TaoAccount) {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [], messages: [])
        return (model, try #require(model.account))
    }

    @Test func aCopyIsWesOnlyWhenBothMarkersSaySo() async throws {
        let (model, me) = try modelInWe()
        let anna = TaoAccount.generate()
        model.debugApplyWeState(TaoWeState(member: true, members: [member(anna, "Anna"), member(me, "Me")]))
        #expect(model.contacts.contains { $0.isWe })

        let we: [String: Any] = ["version": "v1", "kind": "tao-silence-message", "chat": "we"]
        let envelopes = [
            try copy(we.merging(["text": "Hello, everyone", "client_message_id": "w1"]) { $1 },
                     from: anna, to: me, chat: "we", sequence: 1),
            // One marker only, either way: dropped.
            try copy(["version": "v1", "kind": "tao-silence-message", "text": "Disguised", "client_message_id": "x1"],
                     from: anna, to: me, chat: "we", sequence: 3),
            try copy(we.merging(["text": "Smuggled", "client_message_id": "x2"]) { $1 },
                     from: anna, to: me, chat: nil, sequence: 4),
            // This account's own copy, from another of its devices.
            try copy(we.merging(["text": "Mine", "client_message_id": "w2"]) { $1 },
                     from: me, to: me, chat: "we", sequence: 5),
            // The first message sealed again under another transport id: shown once, where it was.
            try copy(we.merging(["text": "Hello, everyone", "client_message_id": "w1"]) { $1 },
                     from: anna, to: me, chat: "we", sequence: 6),
        ]
        let inbox = try JSON.data(InboxResponsePayload(messages: envelopes.enumerated().map {
            InboxMessagePayload(deliveryID: "delivery-\($0.offset)", deviceID: model.deviceID, envelope: $0.element)
        }))
        var acked: [String] = []
        model.debugSetRequestHandler { method, path, body in
            if method == "GET", path.hasPrefix("/v1/inbox/") { return inbox }
            if path.hasSuffix("/ack") {
                acked = try JSONDecoder().decode(AckRequestPayload.self, from: body).messageIDs
                return try JSON.data(AckResponsePayload(ackedMessageIDs: acked))
            }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }

        _ = try await model.debugPollSavedInbox()

        #expect(Set(acked) == Set(envelopes.map(\.messageID)), "every copy is acknowledged, kept or not")
        let rows = model.messages(for: TaoWe.chatID)
        #expect(rows.map(\.text) == ["Hello, everyone", "Mine"])
        #expect(rows.first?.authorAccountID == anna.accountID && rows.first?.isOutgoing == false)
        #expect(rows.last?.isOutgoing == true && rows.last?.authorAccountID == nil)
        #expect(model.unreadCount(for: TaoWe.chatID) == 1)
        #expect(model.messages(for: anna.accountID).isEmpty, "a We copy leaked into a direct chat")
        #expect(!model.contacts.contains { $0.accountID == anna.accountID }, "a member became a contact")
        #expect(model.weAuthorName(anna.accountID) == "Anna")
        #expect(model.chatListContacts.contains { $0.isWe })
    }

    @Test func aMessageIsSealedOnceForEveryMemberAndAMissingOneIsSentLater() async throws {
        let (model, me) = try modelInWe()
        let anna = TaoAccount.generate()
        let bob = TaoAccount.generate()
        var members = [member(anna, "Anna"), member(me, "Me")]
        var posts: [[MessageEnvelopePayload]] = []
        var weReads = 0
        model.debugSetRequestHandler { method, path, body in
            switch (method, path) {
            case ("GET", "/v1/server-info"):
                return Data(#"{"capabilities":["we-chat"]}"#.utf8)
            case ("GET", "/v1/we"):
                weReads += 1
                return try JSON.data(TaoWeChatPayload(chatID: "we", member: true, members: members))
            case ("POST", "/v1/we/messages"):
                let copies = try JSONDecoder().decode(TaoWeSendRequestPayload.self, from: body).copies
                posts.append(copies)
                let accepted = copies.enumerated().map { index, copy in
                    TaoWeCopyAcceptedPayload(messageID: copy.messageID, recipientAccountID: copy.recipientAccountID,
                                             serverSequence: 100 * posts.count + index, acceptedAtMS: nil)
                }
                // Bob joined We while the first copies were being sealed.
                let missing = posts.count == 1 ? [bob.accountID] : []
                if posts.count == 1 { members.append(member(bob, "Bob")) }
                return try JSON.data(TaoWeSendResponsePayload(accepted: accepted, rejected: [], missingAccountIDs: missing))
            default:
                throw TaoClientError.server("unexpected \(method) \(path)")
            }
        }
        model.debugApplyWeState(TaoWeState(member: true, members: members))
        let id = model.debugAppendPendingWeMessage("Hello, everyone")

        #expect(try await model.debugSendWeCopies(messageID: id))

        #expect(posts.count == 2)
        #expect(Set(posts[0].map(\.recipientAccountID)) == [anna.accountID, me.accountID])
        #expect(posts[1].map(\.recipientAccountID) == [bob.accountID], "only the missing member is sealed for again")
        #expect(weReads == 1, "the list is read again once, after the broker named a missing member")
        let all = posts.flatMap { $0 }
        #expect(Set(all.map(\.messageID)).count == all.count, "every copy has a transport id of its own")
        #expect(all.allSatisfy { !String(decoding: (try? JSON.data($0)) ?? Data(), as: UTF8.self).contains("push_preview") && $0.senderAccountID == me.accountID })
        #expect(all.first { $0.recipientAccountID == me.accountID }?.pushBehavior == "suppress")
        #expect(all.filter { $0.recipientAccountID != me.accountID }.allSatisfy { $0.pushBehavior == "notify" })
        // Each copy opens for its own recipient, and they all carry the one message.
        var clientIDs: Set<String> = []
        for (envelope, account) in [(posts[0][0], posts[0][0].recipientAccountID == me.accountID ? me : anna),
                                    (posts[1][0], bob)] {
            let payload = try #require(
                try JSONSerialization.jsonObject(with: account.decrypt(envelope: envelope)) as? [String: Any]
            )
            #expect(payload["chat"] as? String == "we")
            #expect(payload["text"] as? String == "Hello, everyone")
            clientIDs.insert(try #require(payload["client_message_id"] as? String))
        }
        #expect(clientIDs.count == 1)
        let sent = try #require(model.messages(for: TaoWe.chatID).first { $0.id == id })
        #expect(sent.deliveryState == .sent)
        let own = try #require(posts[0].firstIndex { $0.recipientAccountID == me.accountID })
        #expect(sent.sortSequence == 100 + own, "the own copy's sequence orders the message")
    }

    @Test func aRemovedMemberCannotWrite() async throws {
        let (model, me) = try modelInWe()
        model.debugSetRequestHandler { method, path, _ in
            switch (method, path) {
            case ("GET", "/v1/server-info"): return Data(#"{"capabilities":["we-chat"]}"#.utf8)
            case ("GET", "/v1/we"): return Data(#"{"chat_id":"we","member":false,"members":[]}"#.utf8)
            default: throw TaoClientError.server("unexpected \(method) \(path)")
            }
        }
        model.debugApplyWeState(TaoWeState(member: true, members: [member(me, "Me")]))
        let id = model.debugAppendPendingWeMessage("Anyone?")
        model.debugApplyWeState(TaoWeState(member: false, members: []))

        await #expect(throws: TaoClientError.self) { _ = try await model.debugSendWeCopies(messageID: id) }
        #expect(model.messages(for: TaoWe.chatID).first { $0.id == id }?.deliveryState == .pending)
        #expect(!model.canWriteToWe)
        #expect(model.contacts.contains { $0.isWe }, "We stays, read-only, while it has history")
    }

    @Test func weGoesWithoutMembershipOrHistory() throws {
        let (model, me) = try modelInWe()
        model.debugApplyWeState(TaoWeState(member: true, members: [member(me, "Me")]))
        #expect(model.contacts.contains { $0.isWe })

        model.debugApplyWeState(TaoWeState(member: false, members: []))

        #expect(!model.contacts.contains { $0.isWe })
    }

    /// docs/protocol.md "Message features in We": reactions, own edits and threads as in a direct
    /// chat — but no pins.
    @Test func weReactsEditsAndThreadsButHasNoPins() throws {
        let (model, me) = try modelInWe()
        model.debugApplyWeState(TaoWeState(member: true, members: [member(me, "Me")]))
        let id = model.debugAppendPendingWeMessage("Hello, everyone")

        model.toggleReaction(messageID: id, emoji: "👍")
        model.togglePin(messageID: id)
        model.beginEdit(messageID: id)

        let message = try #require(model.messages(for: TaoWe.chatID).first { $0.id == id })
        #expect(message.reactions["👍"] == [me.accountID])
        #expect(model.pins(for: TaoWe.chatID).isEmpty)
        #expect(model.composer(for: TaoWe.chatID).isEditing)
        #expect(message.canStartThread)
        #expect(model.canForward(message))
    }

    /// A reaction from anyone lands; an edit lands only from the message's author.
    @Test func aReactionFromAnyoneAnEditOnlyFromTheAuthor() async throws {
        let (model, me) = try modelInWe()
        let anna = TaoAccount.generate()
        let bob = TaoAccount.generate()
        model.debugApplyWeState(TaoWeState(member: true, members: [member(anna, "Anna"), member(bob, "Bob"), member(me, "Me")]))
        let we: [String: Any] = ["version": "v1", "chat": "we"]
        let envelopes = [
            try copy(we.merging(["kind": "tao-silence-message", "text": "Anna's", "client_message_id": "a1"]) { $1 },
                     from: anna, to: me, chat: "we", sequence: 1),
            try copy(we.merging(["kind": "tao-silence-reaction", "target_client_message_id": "a1",
                                 "emoji": "🎉", "action": "add"]) { $1 },
                     from: bob, to: me, chat: "we", sequence: 2),
            try copy(we.merging(["kind": "tao-silence-edit", "target_client_message_id": "a1", "text": "Bob's now"]) { $1 },
                     from: bob, to: me, chat: "we", sequence: 3),
            try copy(we.merging(["kind": "tao-silence-edit", "target_client_message_id": "a1", "text": "Anna's, edited"]) { $1 },
                     from: anna, to: me, chat: "we", sequence: 4),
        ]
        let inbox = try JSON.data(InboxResponsePayload(messages: envelopes.enumerated().map {
            InboxMessagePayload(deliveryID: "delivery-\($0.offset)", deviceID: model.deviceID, envelope: $0.element)
        }))
        model.debugSetRequestHandler { method, path, body in
            if method == "GET", path.hasPrefix("/v1/inbox/") { return inbox }
            if path.hasSuffix("/ack") {
                let ids = try JSONDecoder().decode(AckRequestPayload.self, from: body).messageIDs
                return try JSON.data(AckResponsePayload(ackedMessageIDs: ids))
            }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }

        _ = try await model.debugPollSavedInbox()

        let message = try #require(model.messages(for: TaoWe.chatID).first)
        #expect(message.reactions["🎉"] == [bob.accountID])
        #expect(message.text == "Anna's, edited")
        #expect(message.isEdited)
    }

    @Test func weStateAndAuthorsSurviveARelaunch() throws {
        let partitions = TaoSavedHistoryPartitions(
            root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let identity = TaoAccount.generate()
        let snapshot = """
        {"display_name":"Me","server_url":"https://tao.example","device_id":"DEVICE-1","device_label":"Mac",
         "contacts":[{"account_id":"we","display_name":"We","encryption_public_key":"","kind":"person"}],
         "sent_iam_account_ids":[],
         "messages":[{"id":"6F0F2B3E-2B1A-4C59-9A80-0D1C2A1E2F01","contact_id":"we","text":"Hello",
                      "is_outgoing":false,"timestamp":0,"sort_sequence":7,"client_message_id":"w1",
                      "author_account_id":"ANNA"}],
         "we_state":{"member":true,"members":[{"account_id":"ANNA","display_name":"Anna",
                     "signing_public_key":"s","encryption_public_key":"e","added_at":1}]}}
        """
        let model = TaoClientModel()

        model.debugRestoreOwnedSnapshot(Data(snapshot.utf8), identity: identity, partitions: partitions)

        #expect(model.weState?.member == true)
        #expect(model.contacts.contains { $0.isWe })
        #expect(model.messages(for: TaoWe.chatID).first?.authorAccountID == "ANNA")
        #expect(model.weAuthorName("ANNA") == "Anna")
        #expect(try TaoClientModel.debugDecodeLegacySnapshot(Data(snapshot.utf8)) == (contacts: 1, messages: 1))
    }
}
