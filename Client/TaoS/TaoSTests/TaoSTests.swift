//
//  TaoSTests.swift
//  TaoSTests
//
//  Created by Grigoriy Bakunov on 04.06.2026.
//

import Foundation
import Testing
@testable import TaoS

struct TaoSTests {
    @Test func contactBundleCreateRequestUsesProtocolKeys() throws {
        let payload = ContactBundleCreateRequestPayload(
            title: "Alice",
            accountIDs: ["account-1"],
            expiresAt: nil
        )

        let data = try JSONEncoder().encode(payload)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(object["title"] as? String == "Alice")
        #expect(object["account_ids"] as? [String] == ["account-1"])
        #expect(object["expires_at"] == nil)
    }

    @Test func miniAppWireModelsUseProtocolKeysAndDecodeNestedState() throws {
        let update = TaoMiniAppStateUpdate(
            expectedVersion: 7,
            state: [
                "tasks": .array([.object(["id": .string("task-1"), "done": .bool(true)])]),
                "count": .number(2),
            ]
        )
        let encoded = try JSONEncoder().encode(update)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["expected_version"] as? Int == 7)
        #expect(object["state"] != nil)

        let response = try JSONDecoder().decode(
            TaoMiniAppStateResponse.self,
            from: Data(#"{"instance_id":"instance-1","state":{"tasks":[{"done":true}]},"version":8}"#.utf8)
        )
        #expect(response.instanceID == "instance-1")
        #expect(response.version == 8)
        #expect(response.state["tasks"] == .array([.object(["done": .bool(true)])]))
    }

    @Test func structuredMiniAppActionRendersAnExplicitValidatedButton() throws {
        let marker = try #require(
            taoMiniAppButtonMarkup(type: "mini_app", title: "Open Pi", instanceID: "instance_123")
        )
        let parsed = TaoParsedMessage.parse("Panel" + marker)
        #expect(parsed.text == "Panel")
        #expect(parsed.buttons == [TaoMessageButton(title: "Open Pi", chatText: "Open Pi", messageText: "tao-mini-app:instance_123")])
        #expect(taoMiniAppButtonMarkup(type: "external", title: "Open", instanceID: "instance_123") == nil)
        #expect(taoMiniAppButtonMarkup(type: "mini_app", title: "Open", instanceID: "../bad") == nil)
    }

    @Test func mixedSecondAndMillisecondEpochsSortAndDisplayWithoutRewritingEnvelopes() throws {
        let seconds = 1_782_730_113
        let millis = 1_782_730_113_123
        #expect(taoTimestampMillis(seconds) == 1_782_730_113_000)
        #expect(taoTimestampMillis(millis) == millis)
        #expect(taoTimestampMillis(100_000_000_000) == 100_000_000_000)
        #expect(taoSentAtDate(seconds) == Date(timeIntervalSince1970: 1_782_730_113))
        #expect(abs(taoSentAtDate(millis).timeIntervalSince1970 - 1_782_730_113.123) < 0.00001)
        let ordered = [millis, seconds].sorted { taoSentAtDate($0) < taoSentAtDate($1) }
        #expect(ordered == [seconds, millis])
        let causal = taoOrderedByCausalSequence([millis, seconds, millis + 1000],
            sequence: { $0 == millis ? 10 : nil }, timestamp: { taoSentAtDate($0) }, identifier: { String($0) })
        #expect(causal == [seconds, millis, millis + 1000])
        #expect(taoSentAtNow() > 100_000_000_000)
        let raw = Data(#"{"message_id":"old","sender_account_id":"s","sender_device_id":"d","recipient_account_id":"r","sent_at":1782730113,"nonce":"n","ciphertext":"c","envelope_signature":"unchanged"}"#.utf8)
        let envelope = try JSONDecoder().decode(MessageEnvelopePayload.self, from: raw)
        #expect(envelope.sentAt == seconds)
        #expect(envelope.envelopeSignature == "unchanged")
    }

    @Test func serverCapabilitiesAdvertiseMiniApps() throws {
        let json = """
        {"name":"tao","version":"1","protocol_version":"v1","server_time":1,
         "capabilities":["mini-apps"],
         "stats":{"account_count":0,"device_count":0,"active_device_count":0,
         "push_token_count":0,"subscription_count":0,"requested_subscription_count":0,
         "accepted_subscription_count":0,"revoked_subscription_count":0,"message_count":0,
         "pending_delivery_count":0,"contact_bundle_count":0,"online_account_count":0,
         "online_device_count":0}}
        """
        let info = try JSONDecoder().decode(ServerInfoPayload.self, from: Data(json.utf8))
        #expect(info.capabilities?.contains("mini-apps") == true)
    }

    @Test func miniAppLaunchpadDecodesPinsAndEncodesBooleanUpdates() throws {
        let data = Data(#"{"instances":[{"instance_id":"instance-123","title":"Pi","bot_account_id":"bot","created_at":42,"pinned_at":null},{"instance_id":"instance-456","title":"Todo","bot_account_id":"bot","created_at":40,"pinned_at":43}]}"#.utf8)
        let apps = try JSONDecoder().decode(TaoMiniAppListResponse.self, from: data).instances
        #expect(apps.map(\.id) == ["instance-123", "instance-456"])
        #expect(apps[0].pinnedAt == nil)
        #expect(apps[1].pinnedAt == 43)
        #expect(apps[0].botAccountID == "bot")
        let pin = try JSONSerialization.jsonObject(with: JSONEncoder().encode(TaoMiniAppPinRequest(pinned: false))) as? [String: Bool]
        #expect(pin == ["pinned": false])
    }

    @Test func miniAppSummariesDecodeOptionalIconHashes() throws {
        for field in ["", ",\"icon_sha256\":null", ",\"icon_sha256\":\"abc123\""] {
            let json = "{\"instance_id\":\"instance-123\",\"title\":\"Pi\",\"bot_account_id\":\"bot\",\"created_at\":42,\"pinned_at\":null\(field)}"
            let app = try JSONDecoder().decode(TaoMiniAppSummary.self, from: Data(json.utf8))
            #expect(app.iconSHA256 == (field.contains("abc123") ? "abc123" : nil))
        }
    }

    @Test func miniAppOrderIsBackwardCompatibleAndPreservesGroups() throws {
        let old = Data(#"{"instance_id":"old-app1","title":"Old","bot_account_id":"bot","created_at":1,"pinned_at":null}"#.utf8)
        #expect(try JSONDecoder().decode(TaoMiniAppSummary.self, from: old).position == nil)
        let data = Data(#"{"instances":[{"instance_id":"first-app1","title":"A","bot_account_id":"bot","created_at":1,"pinned_at":1,"position":0},{"instance_id":"second-app2","title":"B","bot_account_id":"bot","created_at":2,"pinned_at":2,"position":1},{"instance_id":"other-app3","title":"C","bot_account_id":"bot","created_at":3,"pinned_at":null,"position":2}]}"#.utf8)
        let apps = try JSONDecoder().decode(TaoMiniAppListResponse.self, from: data).instances
        #expect(apps.map(\.position) == [0, 1, 2])
        let moved = try #require(TaoMiniAppSummary.reorderedIDs(apps, moving: apps[0].id, to: apps[1].id))
        #expect(moved == [apps[1].id, apps[0].id, apps[2].id])
        #expect(TaoMiniAppSummary.reorderedIDs(apps, moving: apps[2].id, to: apps[0].id) == nil)
        #expect(TaoMiniAppSummary.reorderedIDs(apps, moving: "stale-app", to: apps[0].id) == nil)
        #expect(TaoMiniAppSummary.reorderedIDs(apps, moving: apps[0].id, to: apps[0].id) == nil)
        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(TaoMiniAppOrderRequest(instanceIDs: moved))) as? [String: [String]]
        #expect(payload == ["instance_ids": moved])
        let deleted = try JSONDecoder().decode(TaoMiniAppDeleteResponse.self, from: Data(#"{"deleted_instance_id":"first-app1"}"#.utf8))
        #expect(deleted.deletedInstanceID == apps[0].id)
    }

    @Test func miniAppLaunchResponseDecodesTicketAndRelativeURL() throws {
        let response = try JSONDecoder().decode(
            TaoMiniAppLaunchResponse.self,
            from: Data(#"{"ticket":"one-use","expires_at":1700000000,"url":"/mini-apps/i?ticket=one-use"}"#.utf8)
        )
        #expect(response.ticket == "one-use")
        #expect(response.expiresAt == 1_700_000_000)
        #expect(response.url.hasPrefix("/mini-apps/"))
    }

    @Test func accountProfileResponseDecodesNameAndAvatar() throws {
        let json = """
        {
          "account_id": "account-1",
          "display_name": "Bob",
          "avatar": {
            "kind": "image",
            "filename": "avatar.png",
            "mime_type": "image/png",
            "data": "aGVsbG8"
          },
          "signing_public_key": "signing-key",
          "encryption_public_key": "encryption-key",
          "active_device_ids": []
        }
        """
        let profile = try JSONDecoder().decode(AccountPublicPayload.self, from: Data(json.utf8))

        #expect(profile.displayName == "Bob")
        #expect(profile.avatar?.filename == "avatar.png")
        #expect(profile.avatar?.mimeType == "image/png")
    }

    @Test func profileUpdatePreservesAvatarUnlessExplicitlyRemoved() throws {
        let preserve = AccountProfileUpdatePayload(displayName: "Bob", avatar: nil, clearAvatar: false)
        let preserveObject = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(preserve)) as? [String: Any]
        )
        #expect(preserveObject["avatar"] == nil)

        let remove = AccountProfileUpdatePayload(displayName: "Bob", avatar: nil, clearAvatar: true)
        let removeObject = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(remove)) as? [String: Any]
        )
        #expect(removeObject["avatar"] is NSNull)
    }

    @Test func selfSyncUsesOriginalOutboundServerSequence() {
        let outgoing = taoEffectiveMessageSortSequence(
            isSelfSync: true,
            syncServerSequence: 40,
            envelopeServerSequence: 42
        )
        let reply = taoEffectiveMessageSortSequence(
            isSelfSync: false,
            syncServerSequence: nil,
            envelopeServerSequence: 41
        )

        #expect(outgoing == 40)
        #expect(reply == 41)
        #expect(outgoing! < reply!)
    }

    @Test func legacySelfSyncDoesNotUseItsLaterTransportSequence() {
        let sequence = taoEffectiveMessageSortSequence(
            isSelfSync: true,
            syncServerSequence: nil,
            envelopeServerSequence: 42
        )

        #expect(sequence == nil)
    }

    @Test func rosterResponseCarriesRemovalTombstones() throws {
        let json = """
        {"contacts": [], "removed": [{"account_id": "account-1", "removed_at": 1700000000}]}
        """
        let response = try JSONDecoder().decode(
            RosterResponsePayload.self,
            from: Data(json.utf8)
        )

        #expect(response.contacts.isEmpty)
        #expect(response.removed?.map(\.accountID) == ["account-1"])
        #expect(response.removed?.first?.removedAt == 1_700_000_000)
    }

    @Test func rosterResponseWithoutRemovalsStillDecodes() throws {
        let response = try JSONDecoder().decode(
            RosterResponsePayload.self,
            from: Data(#"{"contacts": []}"#.utf8)
        )

        #expect(response.removed == nil)
    }

    // MARK: - Timeline ordering

    private struct OrderedItem {
        let label: String
        let sequence: Int?
        let timestamp: Date
        let id: String
    }

    private func order(_ items: [OrderedItem]) -> [String] {
        taoOrderedByCausalSequence(
            items,
            sequence: \.sequence,
            timestamp: \.timestamp,
            identifier: \.id
        )
        .map(\.label)
    }

    /// The Wika chat from the bug report: each "!login" is accepted by the broker before the reply
    /// it triggers, but the bot's `sentAt` lands slightly earlier than the sender's.
    private func loginConversation(selfSyncSequences: Bool) -> [OrderedItem] {
        var items: [OrderedItem] = []
        var sequence = 100
        for round in 0..<4 {
            let base = Date(timeIntervalSince1970: Double(round) * 600)
            items.append(
                OrderedItem(
                    label: "!login \(round)",
                    sequence: selfSyncSequences ? sequence : nil,
                    timestamp: base.addingTimeInterval(0.9),
                    id: "a\(round)"
                )
            )
            sequence += 1
            items.append(
                OrderedItem(
                    label: "reply \(round)",
                    sequence: sequence,
                    timestamp: base.addingTimeInterval(0.1),
                    id: "b\(round)"
                )
            )
            sequence += 1
        }
        return items
    }

    @Test func causalSequenceKeepsMyMessageAboveTheReplyItTriggered() {
        #expect(
            order(loginConversation(selfSyncSequences: true)) == [
                "!login 0", "reply 0",
                "!login 1", "reply 1",
                "!login 2", "reply 2",
                "!login 3", "reply 3",
            ]
        )
    }

    /// A legacy self-sync copy has no causal sequence. It must still land next to its own round
    /// rather than being scattered, and the ordering must stay a total order.
    @Test func unsequencedMessagesStayGroupedWithTheirRound() {
        let ordered = order(loginConversation(selfSyncSequences: false))
        for round in 0..<4 {
            let login = try! #require(ordered.firstIndex(of: "!login \(round)"))
            let reply = try! #require(ordered.firstIndex(of: "reply \(round)"))
            #expect(abs(login - reply) == 1)
        }
    }

    /// The old comparator ("by sequence when both have one, by timestamp otherwise") is not a
    /// strict weak ordering: A<C, C<B and B<A form a cycle, so `sorted(by:)` was free to return any
    /// permutation. The resolved-key order must be self-consistent for the same input.
    @Test func mixedSequencedAndUnsequencedMessagesGetATotalOrder() {
        let items = [
            OrderedItem(label: "A", sequence: 1, timestamp: Date(timeIntervalSince1970: 10), id: "a"),
            OrderedItem(label: "B", sequence: nil, timestamp: Date(timeIntervalSince1970: 5), id: "b"),
            OrderedItem(label: "C", sequence: 2, timestamp: Date(timeIntervalSince1970: 1), id: "c"),
        ]
        let expected = order(items)

        // Every input permutation must produce the same output order.
        for rotation in 0..<items.count {
            let rotated = Array(items[rotation...] + items[..<rotation])
            #expect(order(rotated) == expected)
        }
        #expect(order(items.reversed()) == expected)
    }

    @Test func pendingMessageWithoutSequenceSortsLast() {
        let items = [
            OrderedItem(label: "accepted", sequence: 7, timestamp: Date(timeIntervalSince1970: 100), id: "a"),
            OrderedItem(label: "pending", sequence: nil, timestamp: Date(timeIntervalSince1970: 200), id: "b"),
        ]
        #expect(order(items) == ["accepted", "pending"])
    }

    /// Regression: replaying history must not erase the outbound sequence a sent message already
    /// carries. A legacy self-sync copy reports no sequence, and letting that nil win is what put
    /// bot replies above the message that triggered them a second after launch.
    @Test func historyReplayNeverErasesAKnownSortSequence() {
        #expect(taoMergedSortSequence(existing: 100, incoming: nil) == 100)
        #expect(taoMergedSortSequence(existing: 100, incoming: 142) == 142)
        #expect(taoMergedSortSequence(existing: nil, incoming: 142) == 142)
        #expect(taoMergedSortSequence(existing: nil, incoming: nil) == nil)
    }

    @Test func parsesSharedContactQRCode() throws {
        let parsed = try TaoQRCodePayload.parse("taos://contact-bundle/share-code")

        guard case .contactBundle(let code) = parsed else {
            Issue.record("Expected a contact bundle payload")
            return
        }
        #expect(code == "share-code")
    }
}

/// docs/protocol.md "Messages", `button`: a message sent by pressing a bot's button shows its
/// `chat_text` wherever it is decoded — the self-sync copy on the account's other devices and the
/// history replay — not the `text` the bot reads. The iOS twin is the `button-reply-copies`
/// self-test check.
@MainActor
struct TaoButtonReplyCopyTests {
    private static let botID = "6qXLrdJv5WZg2U4EvWEljaCBSAGeFUxMUFyAXGd7buG"

    private func makeModel() throws -> (TaoClientModel, TaoAccount) {
        let model = TaoClientModel()
        model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [.init("Wika", Self.botID, isBot: true)], messages: [])
        return (model, try #require(model.account))
    }

    /// Our own copy of a message to the bot, sealed to our key as a self-sync copy is.
    private func selfSyncCopy(from account: TaoAccount, text: String, button: [String: String]?) throws -> MessageEnvelopePayload {
        var payload: [String: Any] = [
            "version": "v1",
            "kind": "tao-silence-message",
            "text": text,
            "client_message_id": UUID().uuidString,
            "sync_recipient_account_id": Self.botID,
        ]
        if let button { payload["button"] = button }
        return try account.messageEnvelope(
            senderDeviceID: "other-device",
            recipientAccountID: account.accountID,
            recipientEncryptionPublicKey: account.encryptionPublicKey,
            plaintext: try JSONSerialization.data(withJSONObject: payload)
        )
    }

    @Test func aButtonPressShowsItsChatTextNotTheCommandTheBotReads() throws {
        let (model, me) = try makeModel()
        model.debugIngestHistoryEnvelope(try selfSyncCopy(
            from: me,
            text: "!call keep 4d2547557ca2",
            button: ["title": "Keep", "chat_text": "Сохрани запись", "message_text": "!call keep 4d2547557ca2"]
        ))

        let copy = try #require(model.messages(for: Self.botID).first)
        #expect(copy.isOutgoing)
        #expect(copy.text == "Сохрани запись")
    }

    @Test func aButtonWithoutChatTextShowsTheText() throws {
        let (model, me) = try makeModel()
        model.debugIngestHistoryEnvelope(try selfSyncCopy(
            from: me, text: "yes", button: ["title": "Yes", "chat_text": "  ", "message_text": "yes"]
        ))
        // A `button` short of its `chat_text` still decodes as a message (not as its JSON).
        model.debugIngestHistoryEnvelope(try selfSyncCopy(
            from: me, text: "no", button: ["title": "No", "message_text": "no"]
        ))
        model.debugIngestHistoryEnvelope(try selfSyncCopy(from: me, text: "typed", button: nil))

        #expect(Set(model.messages(for: Self.botID).map(\.text)) == ["yes", "no", "typed"])
    }
}
