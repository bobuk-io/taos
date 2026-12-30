//
//  TaoUpdateOrderTests.swift
//  TaoSTests
//
//  docs/protocol.md "Reactions, Edits, Read Receipts, and Streaming" on the Mac: the shared
//  vectors (`Bot/tests/update_order_vectors.json`, embedded as `TaoUpdateOrderVectors`; also run by
//  the bot library's reference implementation, Android and the iOS self-test), that the embedded
//  copy is the file, and the same rules through the model's real update path — an older or
//  replayed edit or reaction changes nothing, a stream applies in seq order and nothing after
//  `done`, a local change is ordered with the copies that come back — and that the memory survives
//  a relaunch.
//

import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoUpdateOrderTests {
    private static let momID = "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"

    @Test func theSharedVectorsPass() {
        let failures = TaoUpdateOrderVectors.failures()
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
    }

    @Test func theEmbeddedVectorsAreTheFile() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = try String(contentsOf: repository.appendingPathComponent("Bot/tests/update_order_vectors.json"), encoding: .utf8)
        #expect(TaoUpdateOrderVectors.json + "\n" == file, "copy Bot/tests/update_order_vectors.json into TaoGroupVectors.swift")
    }

    @Test func keysCompareTimeFirstThenTheTransportIDByteForByte() {
        #expect(TaoUpdateKey(at: 1, id: "z") < TaoUpdateKey(at: 2, id: "a"))
        #expect(TaoUpdateKey(at: 1, id: "a") < TaoUpdateKey(at: 1, id: "b"))
        #expect(TaoUpdateKey(at: 1, id: "") < TaoUpdateKey(at: 1, id: "a"), "a local change is older than its copy")
        #expect(TaoUpdateKey(at: 1, id: "B") < TaoUpdateKey(at: 1, id: "a"), "bytes, not a locale's order")
        // Seconds from an old sender are normalized as everywhere else.
        #expect(TaoUpdateKey(time: nil, sentAt: 1_790_000_000, messageID: "m").at == 1_790_000_000_000)
    }

    @Test func theStampReadsItsPayload() throws {
        let sender = TaoAccount.generate(), me = TaoAccount.generate()
        func envelope(_ payload: [String: Any]) throws -> MessageEnvelopePayload {
            try sender.messageEnvelope(
                senderDeviceID: "elsewhere", recipientAccountID: me.accountID, recipientEncryptionPublicKey: me.encryptionPublicKey,
                plaintext: try JSONSerialization.data(withJSONObject: payload)
            )
        }
        let edit: [String: Any] = ["version": "v1", "kind": "tao-silence-edit", "target_client_message_id": "m",
                                   "text": "x", "edited_at": 1_790_000_000_123]
        let editEnvelope = try envelope(edit)
        let stamp = TaoUpdateStamp(editEnvelope, plaintext: try JSONSerialization.data(withJSONObject: edit))
        #expect(stamp.key == TaoUpdateKey(at: 1_790_000_000_123, id: editEnvelope.messageID))
        let delta: [String: Any] = ["version": "v1", "kind": "tao-silence-stream", "target_client_message_id": "m",
                                    "state": "append", "delta": "x", "seq": 4]
        let deltaEnvelope = try envelope(delta)
        let deltaStamp = TaoUpdateStamp(deltaEnvelope, plaintext: try JSONSerialization.data(withJSONObject: delta))
        #expect(deltaStamp.seq == 4 && deltaStamp.time == nil && deltaStamp.key.at == taoTimestampMillis(deltaEnvelope.sentAt))
        // The sender's reaction and edit payloads carry their own time.
        let reaction = try JSONSerialization.jsonObject(
            with: TaoClientModel().reactionPlaintext(target: "m", emoji: "👍", add: true, at: 42)
        ) as? [String: Any]
        #expect(reaction?["reacted_at"] as? Int == 42)
        let edited = try JSONSerialization.jsonObject(with: TaoClientModel().editPlaintext(target: "m", text: "y", at: 43)) as? [String: Any]
        #expect(edited?["edited_at"] as? Int == 43)
    }

    @Test func anOlderOrReplayedEditDoesNotRollTheTextBack() throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID)],
            messages: [.init(contactID: Self.momID, text: "Dinner on Sunday?", clientMessageID: "theirs")]
        )
        func text() -> String? { model.messages(for: Self.momID).first?.text }
        func stamp(_ at: Int, _ id: String) -> TaoUpdateStamp { TaoUpdateStamp(time: at, sentAt: at, messageID: id) }

        model.debugApplyEdit(contactID: Self.momID, target: "theirs", text: "Saturday?", actorAccountID: Self.momID,
                             stamp: stamp(2_000, "e-2"))
        model.debugApplyEdit(contactID: Self.momID, target: "theirs", text: "Friday?", actorAccountID: Self.momID,
                             stamp: stamp(1_000, "e-1"))
        #expect(text() == "Saturday?", "an older edit replaced a newer one")
        model.debugApplyEdit(contactID: Self.momID, target: "theirs", text: "Forged", actorAccountID: Self.momID,
                             stamp: stamp(2_000, "e-2"))
        #expect(text() == "Saturday?", "the same edit again changed the text")
        model.debugApplyEdit(contactID: Self.momID, target: "theirs", text: "Sunday after all", actorAccountID: Self.momID,
                             stamp: stamp(3_000, "e-3"))
        #expect(text() == "Sunday after all")
    }

    @Test func aReplayedAddAfterARemoveDoesNotBringTheReactionBack() throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID)],
            messages: [.init(contactID: Self.momID, text: "Dinner on Sunday?", clientMessageID: "theirs")]
        )
        func reactions() -> [String: Set<String>] { model.messages(for: Self.momID).first?.reactions ?? [:] }
        let add = TaoUpdateStamp(time: 1_000, sentAt: 1_000, messageID: "r-1")
        let remove = TaoUpdateStamp(time: 2_000, sentAt: 2_000, messageID: "r-2")

        model.debugApplyReaction(contactID: Self.momID, target: "theirs", emoji: "👍", add: true, actorAccountID: Self.momID, stamp: add)
        model.debugApplyReaction(contactID: Self.momID, target: "theirs", emoji: "👍", add: false, actorAccountID: Self.momID, stamp: remove)
        model.debugApplyReaction(contactID: Self.momID, target: "theirs", emoji: "👍", add: true, actorAccountID: Self.momID, stamp: add)
        #expect(reactions().isEmpty, "a replayed add came back after the remove")

        // A remove that arrives before its add leaves nothing either.
        model.debugApplyReaction(contactID: Self.momID, target: "theirs", emoji: "❤️", add: false, actorAccountID: Self.momID,
                                 stamp: TaoUpdateStamp(time: 5_000, sentAt: 5_000, messageID: "r-5"))
        model.debugApplyReaction(contactID: Self.momID, target: "theirs", emoji: "❤️", add: true, actorAccountID: Self.momID,
                                 stamp: TaoUpdateStamp(time: 4_000, sentAt: 4_000, messageID: "r-4"))
        #expect(reactions().isEmpty)
    }

    @Test func aLocalReactionIsOrderedWithTheCopiesThatComeBack() throws {
        let model = TaoClientModel()
        let me = model.debugInstallOwnAccount()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID)],
            messages: [.init(contactID: Self.momID, text: "Dinner on Sunday?", clientMessageID: "theirs")]
        )
        let id = try #require(model.messages(for: Self.momID).first?.id)
        model.toggleReaction(messageID: id, emoji: "👍")
        model.toggleReaction(messageID: id, emoji: "👍")
        #expect(model.messages(for: Self.momID).first?.reactions.isEmpty == true)
        // A sibling's copy of an add made before the remove here, delivered late, is older.
        model.debugApplyReaction(contactID: Self.momID, target: "theirs", emoji: "👍", add: true, actorAccountID: me,
                                 stamp: TaoUpdateStamp(time: 1_000, sentAt: 1_000, messageID: "late"))
        #expect(model.messages(for: Self.momID).first?.reactions.isEmpty == true, "an old add undid the local remove")
    }

    @Test func aStreamAppliesInSeqOrderAndNothingAfterDone() throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [.init("Mom", Self.momID)], messages: [])
        func text() -> String? { model.messages(for: Self.momID).first(where: { $0.clientMessageID == "answer" })?.text }
        func delta(_ text: String, _ seq: Int?, _ id: String) {
            model.debugApplyStreamDelta(contactID: Self.momID, target: "answer", delta: text,
                                        stamp: TaoUpdateStamp(time: nil, sentAt: 1_000, messageID: id, seq: seq))
        }

        delta("A", 1, "s-1")
        delta("C", 3, "s-3")
        #expect(text() == "A", "a delta past a gap was applied before the gap filled")
        delta("A", 1, "s-1")
        delta("B", 2, "s-2")
        #expect(text() == "ABC")
        model.debugApplyStreamDone(contactID: Self.momID, target: "answer", text: "ABC!",
                                   stamp: TaoUpdateStamp(time: nil, sentAt: 1_000, messageID: "s-4"))
        delta("D", 4, "s-5")
        delta(" late", nil, "s-6")
        model.debugApplyStreamDone(contactID: Self.momID, target: "answer", text: "Something else",
                                   stamp: TaoUpdateStamp(time: nil, sentAt: 1_000, messageID: "s-7"))
        #expect(text() == "ABC!", "something applied after done")
        #expect(model.messages(for: Self.momID).first?.isStreaming == false)
    }

    @Test func theMemorySurvivesARelaunch() throws {
        let model = TaoClientModel()
        let identity = TaoAccount.generate()
        model.debugInstallOwnAccount(identity)
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID)],
            messages: [.init(contactID: Self.momID, text: "Dinner on Sunday?", clientMessageID: "theirs")]
        )
        model.debugApplyEdit(contactID: Self.momID, target: "theirs", text: "Saturday?", actorAccountID: Self.momID,
                             stamp: TaoUpdateStamp(time: 2_000, sentAt: 2_000, messageID: "e-2"))
        let data = try model.debugSnapshotData()

        let partitions = TaoSavedHistoryPartitions(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let restored = TaoClientModel()
        restored.debugRestoreOwnedSnapshot(data, identity: identity, partitions: partitions)
        #expect(restored.messages(for: Self.momID).first?.updateOrder?.edit
                    == TaoUpdateKey(time: 2_000, sentAt: 2_000, messageID: "e-2"))
        restored.debugApplyEdit(contactID: Self.momID, target: "theirs", text: "Friday?", actorAccountID: Self.momID,
                                stamp: TaoUpdateStamp(time: 1_000, sentAt: 1_000, messageID: "e-1"))
        #expect(restored.messages(for: Self.momID).first?.text == "Saturday?", "an older edit won after a relaunch")
    }
}
