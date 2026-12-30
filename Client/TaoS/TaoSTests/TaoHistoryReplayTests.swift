//
//  TaoHistoryReplayTests.swift
//  TaoSTests
//
//  The launch path of a client's history replay (`TaoClientModel.loadHistoryIfNeeded`): every
//  envelope opened off the main actor (`TaoHistoryDecryption`), decoded through one probe of its
//  plaintext (`TaoPlaintextProbe`) and applied to a copy of the chats that is published once. Whatever
//  the route, the chats have to come out exactly as the envelope-by-envelope ingest builds them.
//  Also the roster's avatar reuse (`taoRosterAvatarSource`), the shrink that leaves a fitting JPEG
//  alone, and the one-pass base64url decoder both paths lean on.
//

import AppKit
import Foundation
import ImageIO
import Testing
@testable import TaoS

@MainActor
struct TaoHistoryReplayTests {
    private static func plaintext(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    /// Everything a launch replays, in broker order: a message and its edit, a self-sync copy of one
    /// of ours with the peer's reaction and read receipt, a stream without its anchor, and what the
    /// replay must drop — an IAM, a file grant, an envelope for other keys — plus a plaintext that is
    /// not JSON at all, which shows as text.
    private static func history(own: TaoAccount, peer: TaoAccount) throws -> [MessageEnvelopePayload] {
        let fromPeer: [[String: Any]?] = [
            ["version": "v1", "kind": "tao-silence-message", "text": "Hello", "client_message_id": "m1"],
            nil, // our self-sync copy, below
            ["version": "v1", "kind": "tao-silence-stream", "target_client_message_id": "s1", "state": "delta", "delta": "Hel"],
            ["version": "v1", "kind": "tao-silence-stream", "target_client_message_id": "s1", "state": "delta", "delta": "lo"],
            ["version": "v1", "kind": "tao-silence-stream", "target_client_message_id": "s1", "state": "done", "text": "Hello there"],
            ["version": "v1", "kind": "tao-silence-reaction", "target_client_message_id": "o1", "emoji": "👍", "action": "add"],
            ["version": "v1", "kind": "tao-silence-read", "client_message_ids": ["o1"]],
            ["version": "v1", "kind": "tao-silence-edit", "target_client_message_id": "m1", "text": "Hello, edited"],
            ["version": "v1", "kind": "tao-silence-iam", "display_name": "Renamed by an IAM"],
            ["version": "v1", "kind": "tao-silence-file-grant", "file_id": "f1"],
        ]
        var envelopes: [MessageEnvelopePayload] = []
        for (index, object) in fromPeer.enumerated() {
            var envelope: MessageEnvelopePayload
            if let object {
                envelope = try peer.messageEnvelope(senderDeviceID: "peer-device", recipientAccountID: own.accountID,
                    recipientEncryptionPublicKey: own.encryptionPublicKey, plaintext: try plaintext(object))
            } else {
                envelope = try own.messageEnvelope(senderDeviceID: "sibling", recipientAccountID: own.accountID,
                    recipientEncryptionPublicKey: own.encryptionPublicKey, plaintext: try plaintext([
                        "version": "v1", "kind": "tao-silence-message", "text": "Mine", "client_message_id": "o1",
                        "sync_recipient_account_id": peer.accountID, "sync_server_sequence": 11,
                    ]))
            }
            envelope.serverSequence = 10 + index
            envelopes.append(envelope)
        }
        var foreign = try peer.messageEnvelope(senderDeviceID: "peer-device", recipientAccountID: own.accountID,
            recipientEncryptionPublicKey: TaoAccount.generate().encryptionPublicKey, plaintext: Data("not for us".utf8))
        foreign.serverSequence = 30
        var raw = try peer.messageEnvelope(senderDeviceID: "peer-device", recipientAccountID: own.accountID,
            recipientEncryptionPublicKey: own.encryptionPublicKey, plaintext: Data("just text".utf8))
        raw.serverSequence = 31
        return envelopes + [foreign, raw]
    }

    private struct Row: Equatable {
        let text: String
        let isOutgoing: Bool
        let isEdited: Bool
        let isStreaming: Bool
        let reactions: [String: Set<String>]
        let readBy: Set<String>
        let clientMessageID: String?
        let transportMessageID: String?
        let sortSequence: Int?
        let timestamp: Date

        init(_ message: TaoChatMessage) {
            text = message.text
            isOutgoing = message.isOutgoing
            isEdited = message.isEdited
            isStreaming = message.isStreaming
            reactions = message.reactions
            readBy = message.readBy
            clientMessageID = message.clientMessageID
            transportMessageID = message.transportMessageID
            sortSequence = message.sortSequence
            timestamp = message.timestamp
        }
    }

    /// A model on an account of its own, so its first sync loads history as a real launch does: the
    /// test host's model starts with history marked loaded, and switching accounts resets that.
    private static func model(peer: TaoAccount, root: URL) throws -> (TaoClientModel, TaoAccount) {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let own = TaoAccount.generate()
        try model.debugSwitchSavedHistory(to: own, partitions: TaoSavedHistoryPartitions(root: root))
        model.debugInstallFixture(contacts: [.init("Peer", peer.accountID, signingPublicKey: peer.signingPublicKey)], messages: [])
        return (model, own)
    }

    /// The requests a transferred account's first sync makes, answered like an existing account.
    private static func answer(
        history: Data,
        roster: Data = Data(#"{"contacts":[],"removed":[]}"#.utf8),
        own: TaoAccount
    ) throws -> @MainActor (String, String, Data) async throws -> Data {
        let profile = try JSONEncoder().encode(AccountPublicPayload(accountID: own.accountID, displayName: "Me",
            avatar: nil, signingPublicKey: own.signingPublicKey, encryptionPublicKey: own.encryptionPublicKey,
            activeDeviceIDs: []))
        return { method, path, _ in
            if method == "POST", path == "/v1/accounts" { throw TaoClientError.server("account already exists") }
            if method == "POST", path == "/v1/devices" { throw TaoClientError.server("device already exists") }
            if path == "/v1/accounts/\(own.accountID)" || path == "/v1/accounts/me/profile" { return profile }
            if path == "/v1/roster" { return roster }
            if path.hasPrefix("/v1/history/") { return history }
            throw TaoClientError.server("Unexpected request \(method) \(path)")
        }
    }

    @Test func launchReplayBuildsTheSameChatsAsIngestingEachEnvelope() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = TaoAccount.generate()
        let (replayed, own) = try Self.model(peer: peer, root: root.appendingPathComponent("replayed"))
        let envelopes = try Self.history(own: own, peer: peer)
        // Newest first, as the broker pages them: the replay orders them by sequence itself.
        let page = try JSONEncoder().encode(HistoryResponsePayload(
            messages: envelopes.reversed(), hasMore: false, serverSequences: nil, nextBeforeSequence: nil
        ))
        replayed.debugSetRequestHandler(try Self.answer(history: page, own: own))
        await replayed.debugRefreshTransferredAccount()

        // The same keys, so the same envelopes open: one account, a second partition.
        let ingested = TaoClientModel()
        _ = ingested.debugInstallOwnAccount()
        try ingested.debugSwitchSavedHistory(to: own, partitions: TaoSavedHistoryPartitions(root: root.appendingPathComponent("ingested")))
        ingested.debugInstallFixture(contacts: [.init("Peer", peer.accountID, signingPublicKey: peer.signingPublicKey)], messages: [])
        for envelope in envelopes {
            ingested.debugIngestHistoryEnvelope(envelope)
        }

        let rows = replayed.messages(for: peer.accountID).map(Row.init)
        #expect(rows == ingested.messages(for: peer.accountID).map(Row.init))
        #expect(rows.map(\.text) == ["Hello, edited", "Mine", "Hello there", "just text"])
        let mine = try #require(rows.first { $0.clientMessageID == "o1" })
        #expect(mine.isOutgoing)
        #expect(mine.reactions["👍"] == [peer.accountID])
        #expect(mine.readBy == [peer.accountID])
        #expect(rows.first { $0.clientMessageID == "m1" }?.isEdited == true)
        #expect(rows.first { $0.clientMessageID == "s1" }?.isStreaming == false)
        // The IAM is dropped with the rest, not applied to the roster.
        #expect(replayed.contacts.first { $0.id == peer.accountID }?.displayName == "Peer")
        // History is what was read elsewhere; replaying it raises nothing.
        #expect(replayed.unreadCount(for: peer.accountID) == 0)
    }

    private static func image(side: Int, gray: CGFloat, type: NSBitmapImageRep.FileType) throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        for x in 0..<side {
            for y in 0..<side {
                let tint = CGFloat((x ^ y) % 7) / 40
                bitmap.setColor(NSColor(deviceRed: gray + tint, green: 1 - gray, blue: tint * 4, alpha: 1), atX: x, y: y)
            }
        }
        return try #require(bitmap.representation(using: type, properties: [.compressionFactor: 0.9]))
    }

    private static func roster(peer: TaoAccount, avatar: Data) throws -> Data {
        try JSONEncoder().encode(RosterResponsePayload(contacts: [RosterContactPayload(
            accountID: peer.accountID, displayName: "Peer", profileDisplayName: nil, rosterDisplayName: nil,
            avatar: AccountAvatarPayload(kind: "image", filename: "peer.png", mimeType: "image/png",
                data: avatar.base64URLString()),
            signingPublicKey: peer.signingPublicKey, encryptionPublicKey: peer.encryptionPublicKey,
            activeDeviceIDs: [], kind: "person", createdAt: 0, updatedAt: 0
        )], removed: []))
    }

    @Test func rosterSyncKeepsTheAvatarItAlreadyShrankUntilThePictureChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = TaoAccount.generate()
        let (model, own) = try Self.model(peer: peer, root: root)
        let empty = try JSONEncoder().encode(HistoryResponsePayload(
            messages: [], hasMore: false, serverSequences: nil, nextBeforeSequence: nil
        ))
        let first = try Self.image(side: 900, gray: 0.2, type: .png)
        model.debugSetRequestHandler(try Self.answer(history: empty, roster: try Self.roster(peer: peer, avatar: first), own: own))
        await model.debugRefreshTransferredAccount()
        let shrunk = try #require(model.contacts.first { $0.id == peer.accountID })
        let avatar = try #require(shrunk.avatar)
        #expect(avatar.mimeType == "image/jpeg")
        #expect(shrunk.avatarSource != nil)

        // The same picture again: the shrunk copy is kept as it is, file and all.
        await model.debugRefreshTransferredAccount()
        let kept = try #require(model.contacts.first { $0.id == peer.accountID })
        #expect(kept.avatar?.storageID == avatar.storageID)
        #expect(kept.avatarSource == shrunk.avatarSource)

        // Another picture is shrunk afresh.
        let second = try Self.image(side: 900, gray: 0.6, type: .png)
        model.debugSetRequestHandler(try Self.answer(history: empty, roster: try Self.roster(peer: peer, avatar: second), own: own))
        await model.debugRefreshTransferredAccount()
        let changed = try #require(model.contacts.first { $0.id == peer.accountID })
        #expect(changed.avatar?.storageID != avatar.storageID)
        #expect(changed.avatar?.data != avatar.data)
        #expect(changed.avatarSource != shrunk.avatarSource)
    }

    @Test func aJPEGThatAlreadyFitsIsNotEncodedAgain() throws {
        let fitting = try Self.image(side: 256, gray: 0.4, type: .jpeg)
        let kept = TaoImageAttachment(filename: "a.jpg", mimeType: "image/jpeg", data: fitting).avatarSized()
        #expect(kept.data == fitting)

        let large = try Self.image(side: 1200, gray: 0.4, type: .jpeg)
        let shrunk = TaoImageAttachment(filename: "b.jpg", mimeType: "image/jpeg", data: large).avatarSized()
        #expect(shrunk.data.count < large.count)
        let rep = try #require(NSBitmapImageRep(data: shrunk.data))
        #expect(max(rep.pixelsWide, rep.pixelsHigh) <= 512)
        // What came out fits, so a second pass keeps it byte for byte.
        #expect(shrunk.avatarSized().data == shrunk.data)
    }

    @Test func anOwnAvatarIsPublishedAsASmallJPEGWithoutTheCameraMetadata() throws {
        let large = try Self.image(side: 1200, gray: 0.5, type: .png)
        let shrunk = try #require(TaoImageAttachment(filename: "me.png", mimeType: "image/png", data: large).publishedProfileAvatar())
        #expect(shrunk.mimeType == "image/jpeg")
        let rep = try #require(NSBitmapImageRep(data: shrunk.data))
        #expect(max(rep.pixelsWide, rep.pixelsHigh) <= 512)

        // A small JPEG that already fits is re-encoded too: where it was taken stays behind.
        let source = try #require(CGImageSourceCreateWithData(try Self.image(side: 200, gray: 0.3, type: .jpeg) as CFData, nil))
        let tagged = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(tagged, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(destination, source, 0, [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 52.37, kCGImagePropertyGPSLongitude: 4.89],
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        func gps(_ data: Data) -> Any? {
            CGImageSourceCreateWithData(data as CFData, nil)
                .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }?[kCGImagePropertyGPSDictionary]
        }
        #expect(gps(tagged as Data) != nil)
        let published = try #require(TaoImageAttachment(filename: "me.jpg", mimeType: "image/jpeg", data: tagged as Data).publishedProfileAvatar())
        #expect(gps(published.data) == nil)
    }

    @Test func avatarSourceFollowsThePayload() {
        let avatar = AccountAvatarPayload(kind: "image", filename: "a.png", mimeType: "image/png", data: "AAAA")
        #expect(taoRosterAvatarSource(avatar) == taoRosterAvatarSource(avatar))
        var other = avatar
        other.data = "AAAB"
        #expect(taoRosterAvatarSource(other) != taoRosterAvatarSource(avatar))
        other = avatar
        other.mimeType = "image/jpeg"
        #expect(taoRosterAvatarSource(other) != taoRosterAvatarSource(avatar))
    }

    @Test func base64URLDecodesWhatItsEncoderWrites() throws {
        for count in 0..<70 {
            let bytes = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 251) })
            #expect(try Data(base64URL: bytes.base64URLString()) == bytes)
        }
        // Both URL-safe characters, and no padding.
        #expect(try Data(base64URL: "-_8") == Data([0xFB, 0xFF]))
        #expect(throws: TaoClientError.self) { try Data(base64URL: "a!b") }
    }

    @Test func probeReadsWhatTheDecodersNeedAndToleratesTheRest() throws {
        let full = TaoPlaintextProbe(try Self.plaintext([
            "version": "v1", "kind": "tao-silence-stream", "sync_recipient_account_id": "peer",
            "sync_server_sequence": 42, "delta": "x",
        ]))
        #expect(full.v1Kind == "tao-silence-stream")
        #expect(full.syncRecipientAccountID == "peer")
        #expect(full.syncServerSequence == 42)

        // A field of another type reads as missing instead of failing the probe.
        let odd = TaoPlaintextProbe(try Self.plaintext([
            "version": "v1", "kind": "tao-silence-message", "sync_server_sequence": "42", "sync_recipient_account_id": 7,
        ]))
        #expect(odd.v1Kind == "tao-silence-message")
        #expect(odd.syncServerSequence == nil)
        #expect(odd.syncRecipientAccountID == nil)

        #expect(TaoPlaintextProbe(try Self.plaintext(["version": "v2", "kind": "tao-silence-message"])).v1Kind == nil)
        #expect(TaoPlaintextProbe(Data("just text".utf8)).kind == nil)
        #expect(TaoPlaintextProbe(Data("[1, 2]".utf8)).kind == nil)
        #expect(TaoOpenedEnvelope(try Self.plaintext(["version": "v1", "kind": "tao-silence-file-grant"])).isFileGrant)
    }
}
