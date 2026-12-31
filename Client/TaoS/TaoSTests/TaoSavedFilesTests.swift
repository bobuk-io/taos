import Foundation
import Observation
import CryptoKit
import Testing
@testable import TaoS

struct TaoSavedFileCacheTests {
    @Test func uploadReceiptReaderBoundsDeclaredChunkedAndErrorBodies() async throws {
        func body(_ count: Int) -> AsyncStream<UInt8> { AsyncStream { stream in for _ in 0..<count { stream.yield(32) }; stream.finish() } }
        let url = URL(string: "https://files.invalid/v1/files")!
        let json = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        #expect(try await TaoRemoteFileTransport.boundedUploadBody(body(2), response: json).count == 2)
        for status in [200, 400, 302] {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json", "Transfer-Encoding": "chunked"])!
            do {
                _ = try await TaoRemoteFileTransport.boundedUploadBody(body(65537), response: response)
                Issue.record("Unbounded upload response was accepted: \(status)")
            } catch { #expect(error is TaoClientError) }
        }
        let declared = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json", "Content-Length": "99999999"])!
        await #expect(throws: (any Error).self) { try await TaoRemoteFileTransport.boundedUploadBody(body(0), response: declared) }
    }

    @Test func encryptedReferencesValidateIntegrityAndNeverContainPlaintext() throws {
        let plaintext = Data("private saved note".utf8)
        let key = SymmetricKey(size: .bits256)
        let encrypted = try #require(AES.GCM.seal(plaintext, using: key).combined)
        let ref = TaoEncryptedFileReference(fileID: String(repeating: "a", count: 32),
            key: key.withUnsafeBytes { Data($0) }.base64URLString(),
            sha256: SHA256.hash(data: encrypted).map { String(format: "%02x", $0) }.joined(), sizeBytes: plaintext.count)
        #expect(try ref.decrypt(encrypted) == plaintext)
        var damaged = encrypted; damaged[damaged.startIndex] ^= 1
        #expect(throws: (any Error).self) { try ref.decrypt(damaged) }
        var incorrectSize = ref; incorrectSize.sizeBytes += 1
        #expect(throws: (any Error).self) { try incorrectSize.decrypt(encrypted) }
        var traversal = ref; traversal.fileID = "../notes"
        #expect(throws: (any Error).self) { try traversal.validate() }
        var local = ref; local.cacheScope = "local-scope"; local.uploadRecipient = "recipient"
        let json = String(decoding: try JSONEncoder().encode(local), as: UTF8.self)
        #expect(!json.contains("local-scope"))
        #expect(!json.contains("recipient"))
        #expect(!json.contains("private saved note"))
    }

    @Test func zeroByteFilesAreValidAndSavedControlsKeepRoutingMetadata() throws {
        let key = SymmetricKey(size: .bits256)
        let combined = try #require(AES.GCM.seal(Data(), using: key).combined)
        #expect(combined.count == 28)
        let reference = TaoEncryptedFileReference(fileID: String(repeating: "a", count: 32),
            key: key.withUnsafeBytes { Data($0) }.base64URLString(),
            sha256: SHA256.hash(data: combined).map { String(format: "%02x", $0) }.joined(), sizeBytes: 0)
        #expect(try reference.decrypt(combined).isEmpty)
        let edited = try TaoSavedMessagesWire.plaintext(Data(#"{"version":"v1","kind":"tao-silence-edit","target_message_id":"note","text":"new"}"#.utf8), ownAccountID: "alice")
        let object = try #require(JSONSerialization.jsonObject(with: edited) as? [String: String])
        #expect(object["kind"] == "tao-silence-edit")
        #expect(object["target_message_id"] == "note")
        #expect(object["sync_recipient_account_id"] == "alice")
    }

    @Test func cacheEvictsByAgeAndVolumeButNeverPinsAndSeparatesAccounts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = TaoRemoteFileCache(root: root)
        let scope = TaoRemoteFileCache.scope(server: "https://one", account: "alice")
        let other = TaoRemoteFileCache.scope(server: "https://one", account: "bob")
        #expect(scope != other)
        #expect(scope != TaoRemoteFileCache.scope(server: "https://two", account: "alice"))
        let date = Date()
        let old = String(repeating: "a", count: 32), pinned = String(repeating: "b", count: 32)
        try cache.store(Data([1, 2]), scope: scope, id: old, now: date.addingTimeInterval(-86400 * 4))
        try cache.store(Data([3, 4]), scope: scope, id: pinned, pinned: true, now: date.addingTimeInterval(-86400 * 4))
        try cache.setPolicy(TaoFileCachePolicy(maxAgeDays: 1, maxBytes: 1), scope: scope, now: date)
        #expect(cache.load(scope: scope, id: old, now: date) == nil)
        #expect(cache.load(scope: scope, id: pinned, now: date) == Data([3, 4]))
        #expect(cache.load(scope: other, id: pinned) == nil)
        #expect(cache.isPinned(scope: scope, id: pinned))
        #expect(cache.pinnedIDs(scope: scope) == [pinned])
        try cache.setPinned(false, scope: scope, id: pinned)
        try cache.setPolicy(TaoFileCachePolicy(maxAgeDays: 1, maxBytes: 1), scope: scope, now: date)
        #expect(cache.load(scope: scope, id: pinned) == nil)
        #expect(throws: (any Error).self) { try cache.setPinned(true, scope: scope, id: old) }
    }
}

@MainActor
struct TaoSavedMessagesTests {
    @Test func accountSwitchCannotExposePreviousHistoryAndImportingBackRestoresIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let partitions = TaoSavedHistoryPartitions(root: root)
        let model = TaoClientModel(); _ = model.debugInstallOwnAccount()
        let accountA = try #require(model.account), accountB = try TaoAccount.generate()
        let sharedPeer = TaoClientModel.DebugFixtureContact("Shared peer", "shared-peer")
        let message = TaoClientModel.DebugFixtureMessage(contactID: sharedPeer.accountID, text: "private-only-A", isOutgoing: true)
        model.debugInstallFixture(contacts: [sharedPeer], messages: [message]); model.ensureSavedMessagesContact()
        #expect(model.historySearchDocuments.contains { $0.text == "private-only-A" })
        try model.debugSwitchSavedHistory(to: accountB, partitions: partitions)
        #expect(model.account?.accountID == accountB.accountID)
        #expect(!model.historySearchDocuments.contains { $0.text == "private-only-A" })
        // Both accounts can have the same peer without sharing any of its message rows.
        model.debugInstallFixture(contacts: [sharedPeer], messages: [.init(contactID: sharedPeer.accountID, text: "private-only-B", isOutgoing: true)])
        try model.debugSwitchSavedHistory(to: accountA, partitions: partitions)
        #expect(model.historySearchDocuments.contains { $0.text == "private-only-A" })
        #expect(!model.historySearchDocuments.contains { $0.text == "private-only-B" })
        let archive = try #require(partitions.load(scope: TaoRemoteFileCache.scope(server: model.serverURL, account: accountA.accountID))?["snapshot"])
        #expect(TaoSavedHistoryPartitions.owner(in: archive) == accountA.accountID)
        #expect(!(String(decoding: archive, as: UTF8.self).contains("signing_private_key")))
    }

    @Test func startupOwnerMismatchPreservesForeignSnapshotAndRestoresOnlyActiveOwner() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let partitions = TaoSavedHistoryPartitions(root: root)
        let a = TaoClientModel(); _ = a.debugInstallOwnAccount()
        a.debugInstallFixture(contacts: [.init("Peer", "peer")], messages: [.init(contactID: "peer", text: "only-A")])
        let aIdentity = try #require(a.account)
        let aBytes = try TaoSavedHistoryPartitions.assigningOwner(a.debugEncodeLegacySnapshot(), accountID: aIdentity.accountID)
        try partitions.save(["snapshot": aBytes], scope: TaoRemoteFileCache.scope(server: a.serverURL, account: aIdentity.accountID))
        let b = TaoClientModel()
        try b.debugSwitchSavedHistory(to: TaoAccount.generate(), partitions: partitions)
        b.debugInstallFixture(contacts: [.init("Peer", "peer")], messages: [.init(contactID: "peer", text: "only-B")])
        let bIdentity = try #require(b.account)
        let bBytes = try TaoSavedHistoryPartitions.assigningOwner(b.debugEncodeLegacySnapshot(), accountID: bIdentity.accountID)
        let recovered = TaoClientModel()
        recovered.debugRestoreOwnedSnapshot(bBytes, identity: aIdentity, partitions: partitions)
        #expect(recovered.account?.accountID == aIdentity.accountID)
        #expect(recovered.historySearchDocuments.map(\.text) == ["only-A"])
        #expect(try partitions.load(scope: TaoRemoteFileCache.scope(server: b.serverURL, account: bIdentity.accountID))?["snapshot"] == bBytes)
    }

    @Test func archiveWriteFailureCannotClaimOrOverwriteUnknownHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([0]).write(to: root) // Deliberately not a directory.
        let source = TaoClientModel()
        source.debugInstallFixture(contacts: [.init("Peer", "peer")], messages: [.init(contactID: "peer", text: "unknown-owner")])
        let bytes = try source.debugEncodeLegacySnapshot()
        let target = TaoClientModel(), partitions = TaoSavedHistoryPartitions(root: root)
        target.debugRestoreOwnedSnapshot(bytes, identity: nil, partitions: partitions)
        #expect(target.debugSnapshotOwnershipFailure != nil)
        #expect(target.historySearchDocuments.isEmpty)
        #expect(throws: (any Error).self) { try target.debugSwitchSavedHistory(to: TaoAccount.generate(), partitions: partitions) }
        #expect(target.account == nil)
    }

    @Test func identitylessLegacyHistoryIsPreservedButNeverClaimedByAnImportedAccount() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let partitions = TaoSavedHistoryPartitions(root: root), model = TaoClientModel()
        let unknown = (0..<620).map { TaoClientModel.DebugFixtureMessage(contactID: "shared-peer", text: "unclaimed-private \($0)") }
        model.debugInstallFixture(contacts: [.init("Peer", "shared-peer")], messages: unknown)
        #expect(model.account == nil)
        try model.debugSwitchSavedHistory(to: TaoAccount.generate(), partitions: partitions)
        #expect(!model.historySearchDocuments.contains { $0.text.contains("unclaimed-private") })
        let unclaimed = try #require(partitions.load(scope: TaoRemoteFileCache.scope(server: model.serverURL, account: "unclaimed"))?["snapshot"])
        #expect(TaoSavedHistoryPartitions.owner(in: unclaimed) == "unclaimed")
        #expect(try TaoClientModel.debugDecodeLegacySnapshot(unclaimed).messages == 620)
    }

    @Test func remoteMetadataSurvivesSnapshotWithoutFetchingAnyAttachment() throws {
        let model = TaoClientModel(); _ = model.debugInstallOwnAccount(); model.debugInstallFixture(contacts: [], messages: [])
        model.ensureSavedMessagesContact()
        let own = try #require(model.account)
        let blob: [String: Any] = ["file_id": String(repeating: "a", count: 32), "key_b64": Data(repeating: 1, count: 32).base64URLString(), "sha256": String(repeating: "b", count: 64), "size_bytes": 17]
        let attachments = ["image", "audio", "file"].map { kind -> [String: Any] in
            ["kind": kind, "filename": kind + "-private-name", "mime_type": "application/octet-stream", "description": "searchable transcript", "data": "", "blob": blob]
        }
        let payload = try JSONSerialization.data(withJSONObject: ["version": "v1", "kind": "tao-silence-message", "text": "caption", "sync_recipient_account_id": own.accountID, "attachments": attachments])
        var envelope = try own.messageEnvelope(senderDeviceID: "sibling", recipientAccountID: own.accountID,
            recipientEncryptionPublicKey: own.encryptionPublicKey, plaintext: payload, pushBehavior: "suppress")
        envelope.serverSequence = 43
        model.debugIngestHistoryEnvelope(envelope)
        let message = try #require(model.messages(for: own.accountID).first)
        #expect(message.image?.data.isEmpty == true && message.image?.blob != nil)
        #expect(message.audio?.data.isEmpty == true && message.audio?.blob != nil)
        #expect(message.file?.data.isEmpty == true && message.file?.blob != nil)
        #expect(model.historySearchDocuments.first?.text.contains("searchable transcript") == true)
        #expect(try TaoClientModel.debugDecodeLegacySnapshot(model.debugEncodeLegacySnapshot()).messages == 1)
    }

    @Test func replayedOldSavedEnvelopeCannotBecomeNewestOrUnread() throws {
        let model = TaoClientModel(); let ownID = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [], messages: []); model.ensureSavedMessagesContact()
        let own = try #require(model.account)
        func saved(_ text: String, sequence: Int, sentAt: Int) throws -> MessageEnvelopePayload {
            let payload = try JSONSerialization.data(withJSONObject: ["version": "v1", "kind": "tao-silence-message", "text": text, "client_message_id": text, "sync_recipient_account_id": ownID])
            var envelope = try own.messageEnvelope(senderDeviceID: "sibling", recipientAccountID: ownID,
                recipientEncryptionPublicKey: own.encryptionPublicKey, plaintext: payload, pushBehavior: "suppress")
            envelope.sentAt = sentAt; envelope.serverSequence = sequence
            // docs/protocol.md "Envelope v2": the time is bound to the ciphertext, so seal it again.
            envelope.ciphertext = try TaoEnvelopeV2.sealCiphertext(envelope,
                recipientEncryptionPublicKey: own.encryptionPublicKey, plaintext: payload)
            let signer = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64URL: own.rawExport().signingPrivateKey))
            envelope.envelopeSignature = try signer.signature(for: Data(canonicalMessage(envelope).utf8)).base64URLString()
            return envelope
        }
        let current = try saved("new-note", sequence: 91, sentAt: 1792506000000)
        let old = try saved("old-note", sequence: 20, sentAt: 1782730113)
        model.debugIngestHistoryEnvelope(current)
        model.debugIngestHistoryEnvelope(old)
        model.debugIngestHistoryEnvelope(old)
        #expect(model.messages(for: ownID).map(\.text) == ["old-note", "new-note"])
        #expect(model.messages(for: ownID).map(\.sortSequence) == [20, 91])
        #expect(model.messages(for: ownID).first?.timestamp == Date(timeIntervalSince1970: 1782730113))
        #expect(model.unreadCount(for: ownID) == 0)
    }

    @Test func imageCopyAndShareResolveRemoteBytesOnlyAtExplicitInteraction() async throws {
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        var remote = TaoImageAttachment(filename: "photo.png", mimeType: "image/png", data: Data())
        remote.blob = TaoEncryptedFileReference(fileID: String(repeating: "a", count: 32), key: Data(repeating: 1, count: 32).base64URLString(), sha256: String(repeating: "b", count: 64), sizeBytes: png.count)
        var loads = 0
        #expect(remote.data.isEmpty)
        let resolved = try await remote.loadedForInteraction { _ in loads += 1; return png }
        #expect(loads == 1 && resolved.data == png && resolved.blob == nil && resolved.image != nil)
        #expect(remote.data.isEmpty && remote.blob != nil, "Sharing must not turn the retained model into an unbounded plaintext file cache")
        _ = try await resolved.loadedForInteraction { _ in loads += 1; return Data() }
        #expect(loads == 1, "Legacy inline/previously resolved photos need no remote loader")
    }

    @Test func pinnedPeerFilesKeepTheirKeysAndThreadRootBeyondTheSnapshotWindow() throws {
        let model = TaoClientModel(); _ = model.debugInstallOwnAccount()
        let recent = (0..<500).map { TaoClientModel.DebugFixtureMessage(contactID: "peer", text: "Recent \($0)", secondsAgo: Double($0)) }
        model.debugInstallFixture(contacts: [.init("Peer", "peer")], messages: [
            .init(contactID: "peer", text: "Offline file thread", secondsAgo: 20000, clientMessageID: "offline-root"),
            .init(contactID: "peer", text: "pinned-file", secondsAgo: 19000, threadRootMessageID: "offline-root")
        ] + recent)
        let fileID = String(repeating: "d", count: 32)
        let reference = TaoEncryptedFileReference(fileID: fileID, key: Data(repeating: 1, count: 32).base64URLString(), sha256: String(repeating: "e", count: 64), sizeBytes: 10)
        let row = try #require(model.messagesByContact["peer"]?.firstIndex { $0.text == "pinned-file" })
        var file = TaoFileAttachment(kind: "file", filename: "offline.pdf", mimeType: "application/pdf", data: Data())
        file.blob = reference
        model.messagesByContact["peer"]?[row].file = file
        let ordinary = try model.debugEncodeLegacySnapshot()
        #expect(try TaoClientModel.debugDecodeLegacySnapshot(ordinary).messages == 500)
        let pinned = try model.debugEncodeLegacySnapshot(pinnedFileIDs: [fileID])
        #expect(try TaoClientModel.debugDecodeLegacySnapshot(pinned).messages == 502)
        #expect(String(decoding: pinned, as: UTF8.self).contains(reference.key), "Offline bytes are useless if automatic snapshot trimming deletes their decryption key")
        #expect(String(decoding: pinned, as: UTF8.self).contains("offline-root"), "The retained file reply must remain navigable through its thread")
        #expect(try TaoOfflinePinMetadata.preserves(reference, in: pinned))
        #expect(try !TaoOfflinePinMetadata.preserves(reference, in: ordinary))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let recovered = TaoClientModel()
        recovered.debugRestoreOwnedSnapshot(pinned, identity: model.account, partitions: TaoSavedHistoryPartitions(root: root), pinnedFileIDs: [fileID])
        let result = try #require(recovered.historySearchDocuments.first { $0.text.contains("offline.pdf") })
        recovered.openHistorySearchResult(result)
        #expect(recovered.selectedThreadRootMessage(for: "peer")?.clientMessageID == "offline-root")
        #expect(recovered.scrollTargetMessageID == result.id)
    }

    @Test func savedNotesAreExcludedFromTheOrdinarySnapshotWindow() throws {
        let model = TaoClientModel(); let own = model.debugInstallOwnAccount()
        let saved = (0..<620).map { TaoClientModel.DebugFixtureMessage(contactID: own, text: "Saved \($0)", isOutgoing: true, secondsAgo: Double(2000 + $0)) }
        let ordinary = (0..<600).map { TaoClientModel.DebugFixtureMessage(contactID: "peer", text: "Chat \($0)", secondsAgo: Double($0)) }
        model.debugInstallFixture(contacts: [.init("Saved", own), .init("Peer", "peer")], messages: saved + ordinary)
        #expect(try TaoClientModel.debugDecodeLegacySnapshot(model.debugEncodeLegacySnapshot()).messages == 1120)
    }

    /// Every inbox poll calls it. A write that changes nothing still redrew every row of the open chat.
    @MainActor @Test func anUnchangedSavedMessagesContactIsNotWrittenAgain() throws {
        final class Flag: @unchecked Sendable { var isSet = false }
        let model = TaoClientModel()
        model.debugInstallFixture(contacts: [], messages: [])
        let own = model.debugInstallOwnAccount()
        model.ensureSavedMessagesContact()

        let changed = Flag()
        withObservationTracking { _ = model.contacts } onChange: { changed.isSet = true }
        model.ensureSavedMessagesContact()
        #expect(!changed.isSet)

        let index = try #require(model.contacts.firstIndex { $0.accountID == own })
        let name = model.contacts[index].displayName
        model.contacts[index].displayName = "Renamed elsewhere"
        model.ensureSavedMessagesContact()
        #expect(model.contacts[index].displayName == name)
    }

    @Test func savedIsOwnAccountContactAndHistoryDoesNotRaiseUnread() throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let own = try #require(model.account)
        model.debugInstallFixture(contacts: [], messages: [])
        model.openSavedMessages()
        #expect(model.contacts.count == 1)
        #expect(model.contacts[0].accountID == own.accountID)
        #expect(model.selectedContactID == own.accountID)
        model.ensureSavedMessagesContact()
        #expect(model.contacts.count == 1)
        let text = Data(#"{"version":"v1","kind":"tao-silence-message","text":"A note to myself","client_message_id":"saved-note","sync_recipient_account_id":"ACCOUNT"}"#.replacingOccurrences(of: "ACCOUNT", with: own.accountID).utf8)
        var envelope = try own.messageEnvelope(senderDeviceID: "sibling", recipientAccountID: own.accountID,
            recipientEncryptionPublicKey: own.encryptionPublicKey, plaintext: text, pushBehavior: "suppress")
        envelope.serverSequence = 42
        model.debugIngestHistoryEnvelope(envelope)
        #expect(model.messages(for: own.accountID).map(\.text) == ["A note to myself"])
        #expect(model.messages(for: own.accountID)[0].isOutgoing)
        #expect(model.unreadCount(for: own.accountID) == 0)
        #expect(model.historySearchDocuments.contains { $0.text.contains("A note to myself") })
    }
}

/// docs/client.md "Attachments": a video bubble's prefetch and the player opened on it share one
/// download, and a download nobody waits for stops.
@MainActor
struct TaoRemoteFileDownloadsTests {
    /// Waits on the main actor until `condition` holds, failing after about five seconds.
    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    @Test func aSecondRequestJoinsTheRunningTransferAndHearsItsProgress() async throws {
        let downloads = TaoRemoteFileDownloads(grace: .zero)
        let gate = AsyncStream<Void>.makeStream()
        let fetches = Counter()
        let heard = Counter()
        let operation: @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void = { report in
            await fetches.bump()
            report(0.4)
            for await _ in gate.stream { break }
        }
        let first = Task { try await downloads.join("file", progress: nil, operation: operation) }
        try await eventually { downloads.running == 1 }
        while await fetches.value == 0 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(50)) // let the 0.4 report land on the main actor
        let second = Task { try await downloads.join("file", progress: { _ in Task { await heard.bump() } }, operation: operation) }
        try await Task.sleep(for: .milliseconds(50))
        gate.continuation.yield()
        try await first.value
        try await second.value
        #expect(await fetches.value == 1)
        #expect(await heard.value >= 1)
        #expect(downloads.running == 0)
    }

    @Test func aTransferNobodyWaitsForStops() async throws {
        let downloads = TaoRemoteFileDownloads(grace: .zero)
        let cancelled = Counter()
        let waiter = Task {
            try await downloads.join("file", progress: nil) { _ in
                // It never ends by itself, however long the machine keeps this test waiting.
                do { try await Task.sleep(for: .seconds(1_000_000)) } catch { await cancelled.bump(); throw error }
            }
        }
        try await eventually { downloads.running == 1 }
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        try await eventually { downloads.running == 0 }
        for _ in 0..<500 { if await cancelled.value == 1 { break }; try await Task.sleep(for: .milliseconds(10)) }
        #expect(await cancelled.value == 1)
    }

    @Test func aTransferLeftAloneBrieflyIsJoinedNotRestarted() async throws {
        let downloads = TaoRemoteFileDownloads(grace: .seconds(60))
        let gate = AsyncStream<Void>.makeStream()
        let fetches = Counter()
        let operation: @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void = { _ in
            await fetches.bump()
            for await _ in gate.stream { break }
        }
        let bubble = Task { try await downloads.join("file", progress: nil, operation: operation) }
        try await eventually { downloads.running == 1 }
        bubble.cancel()
        _ = try? await bubble.value
        let player = Task { try await downloads.join("file", progress: nil, operation: operation) }
        try await Task.sleep(for: .milliseconds(50))
        gate.continuation.yield()
        try await player.value
        #expect(await fetches.value == 1)
    }

    private actor Counter {
        private(set) var value = 0
        func bump() { value += 1 }
    }
}
