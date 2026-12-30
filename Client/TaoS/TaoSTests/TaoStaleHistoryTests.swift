import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoStaleHistoryTests {
    @MainActor private struct Fixture {
        let model = TaoClientModel()
        let bot = TaoAccount.generate()
        let me: TaoAccount
        init() throws {
            model.debugInstallOwnAccount()
            me = try #require(model.account)
            model.debugInstallFixture(contacts: [.init("Tent", bot.accountID, isBot: true)], messages: [])
        }
        func envelope(_ payload: [String: Any], time: Int, sequence: Int?) throws -> MessageEnvelopePayload {
            let plaintext = try JSONSerialization.data(withJSONObject: payload)
            var result = try bot.messageEnvelope(senderDeviceID: "tent",
                recipientAccountID: me.accountID, recipientEncryptionPublicKey: me.encryptionPublicKey,
                plaintext: plaintext)
            result.sentAt = time
            // docs/protocol.md "Envelope v2": the time is bound to the ciphertext, so seal it again.
            result.ciphertext = try TaoEnvelopeV2.sealCiphertext(result,
                recipientEncryptionPublicKey: me.encryptionPublicKey, plaintext: plaintext)
            result.serverSequence = sequence
            return result
        }
        func normal(_ text: String, id: String, time: Int = 1_792_506_388_000, sequence: Int?) throws -> MessageEnvelopePayload {
            try envelope(["version":"v1", "kind":"tao-silence-message", "text":text, "client_message_id":id], time: time, sequence: sequence)
        }
        func stream(_ text: String, target: String = "glucose", time: Int = 1_782_730_113, sequence: Int? = 400) throws -> MessageEnvelopePayload {
            try envelope(["version":"v1", "kind":"tao-silence-stream", "state":"done", "target_client_message_id":target, "text":text], time: time, sequence: sequence)
        }
    }

    @Test func orphanStreamFromLegacyHistoryNeverBecomesNewestOrUnread() throws {
        let f = try Fixture(), model = f.model, id = f.bot.accountID
        let today = try f.normal("Today", id: "today", sequence: 9071)
        model.debugIngestHistoryEnvelope(today)
        // Old anchor was pruned; its retained stream completion still has a broker position.
        let old = try f.stream("Old glucose answer")
        model.debugIngestHistoryEnvelope(old)
        #expect(model.messages(for: id).map(\.text) == ["Old glucose answer", "Today"])
        #expect(model.lastMessage(for: id) == "Today")
        #expect(model.unreadCount(for: id) == 0)
        let restored = try #require(model.messagesByContact[id]?.first { $0.clientMessageID == "glucose" })
        #expect(restored.timestamp == taoSentAtDate(1_782_730_113))
        #expect(restored.sortSequence == 400)
        model.debugReceiveMessage(contactID: id, text: "Fresh live reply", clientMessageID: "live", sortSequence: 9090)
        #expect(model.lastMessage(for: id) == "Fresh live reply")
        #expect(model.unreadCount(for: id) == 1)
        // A repeated history pass neither invents a later rank nor counts another arrival.
        model.debugIngestHistoryEnvelope(old)
        model.debugIngestHistoryEnvelope(today)
        #expect(model.lastMessage(for: id) == "Fresh live reply")
        #expect(model.unreadCount(for: id) == 1)
    }

    @Test func replayRepairsPoisonedCachedOrphanAndAnActualAnchorWins() throws {
        let f = try Fixture(), model = f.model, id = f.bot.accountID
        // Shape of a pre-fix persisted orphan: no transport ID, Date.now + fabricated max+1.
        model.debugIngestHistoryEnvelope(try f.stream("Stale cached answer"))
        var poison = try #require(model.messages(for: id).first)
        poison.timestamp = Date()
        poison.sortSequence = 99_999
        poison.streamPosition = nil
        model.messagesByContact[id] = [poison]
        model.debugIngestHistoryEnvelope(try f.normal("Today", id: "today", sequence: 9071))
        model.debugIngestHistoryEnvelope(try f.stream("Old glucose answer"))
        #expect(model.lastMessage(for: id) == "Today")
        #expect(model.messages(for: id).first?.id == poison.id)
        #expect(model.messages(for: id).first?.sortSequence == 400)
        // Later stream events do not move the orphan's start time or initial sequence.
        model.debugIngestHistoryEnvelope(try f.stream("Final old answer", time: 1_782_730_114_123, sequence: 417))
        #expect(model.messages(for: id).first?.sortSequence == 400)
        let snapshot = try #require(JSONSerialization.jsonObject(with: model.debugEncodeLegacySnapshot()) as? [String: Any])
        let cached = try #require((snapshot["messages"] as? [[String: Any]])?.first { $0["client_message_id"] as? String == "glucose" })
        #expect((cached["stream_position"] as? [String: Any])?["sortSequence"] as? Int == 400)
        let anchor = try f.normal("Initial answer", id: "glucose", time: 1_782_730_112, sequence: 399)
        model.debugIngestHistoryEnvelope(anchor)
        model.debugIngestHistoryEnvelope(try f.stream("Final old answer", time: 1_782_730_114_123, sequence: 417))
        let repaired = try #require(model.messagesByContact[id]?.first { $0.clientMessageID == "glucose" })
        #expect(repaired.id == poison.id)
        #expect(repaired.transportMessageID == anchor.messageID)
        #expect(repaired.timestamp == taoSentAtDate(anchor.sentAt))
        #expect(repaired.sortSequence == 399)
        #expect(repaired.streamPosition == nil)
        #expect(model.unreadCount(for: id) == 0)
    }

    @Test func missingSequenceNeverGetsFabricatedAndInlineHistoryMetadataIsUsed() throws {
        let f = try Fixture(), model = f.model, id = f.bot.accountID
        let today = try f.normal("Today", id: "today", sequence: 9071)
        let old = try f.normal("Old message", id: "old", time: 1_782_730_113, sequence: nil)
        model.debugIngestHistoryEnvelope(today)
        model.debugIngestHistoryEnvelope(old)
        #expect(model.messages(for: id).first?.sortSequence == nil)
        #expect(model.lastMessage(for: id) == "Today")
        #expect(model.unreadCount(for: id) == 0)
        let positionedOld = try f.normal("Old message", id: "old", time: 1_782_730_113, sequence: 400)
        let items = taoHistoryReplayItems(messages: [today, positionedOld], serverSequences: nil)
        #expect(taoHistoryReplayOrder(items, fallbackOrder: .newestFirst).map(\.serverSequence) == [400, 9071])
        let position = TaoStreamPosition(timestamp: taoSentAtDate(1_782_730_113), sortSequence: 400)
        #expect(try JSONDecoder().decode(TaoStreamPosition.self, from: JSONEncoder().encode(position)) == position)
        let unsequenced = TaoStreamPosition(timestamp: position.timestamp, sortSequence: nil)
        #expect(unsequenced.earliest(position).sortSequence == 400)
        model.debugIngestHistoryEnvelope(try f.stream("Legacy orphan", target: "no-sequence", sequence: nil))
        #expect(model.messages(for: id).first { $0.clientMessageID == "no-sequence" }?.sortSequence == nil)
        #expect(model.lastMessage(for: id) == "Today")
        model.debugIngestHistoryEnvelope(try f.stream("Legacy orphan", target: "no-sequence", sequence: 401))
        #expect(model.messages(for: id).first { $0.clientMessageID == "no-sequence" }?.sortSequence == 401)
    }
}
