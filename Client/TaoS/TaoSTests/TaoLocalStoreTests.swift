//
//  TaoLocalStoreTests.swift
//  TaoSTests
//
//  docs/client.md "Local store encryption": the sealed format on the shared `local_store` vectors
//  (`Bot/tests/envelope_vectors.json`, embedded as `TaoEnvelopeVectors`), the streamed file form,
//  the one-time migration of every plaintext store and the table "When a key is missing or wrong".
//  Every test works in its own temporary directory with a key in memory: nothing here reads the
//  Keychain or the container.
//

import CryptoKit
import Foundation
import Testing
@testable import TaoS

private func base64URL(_ value: String) throws -> Data {
    var text = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while text.count % 4 != 0 { text += "=" }
    guard let data = Data(base64Encoded: text) else { throw TaoLocalStoreError.notSealed }
    return data
}

private func base64URLString(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("TaoLocalStoreTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func memoryStore(_ key: SymmetricKey? = SymmetricKey(size: .bits256)) -> (TaoLocalStore, TaoMemoryLocalStoreKey) {
    let source = TaoMemoryLocalStoreKey(key)
    return (TaoLocalStore(keySource: source), source)
}

private func freshDefaults() -> (UserDefaults, String) {
    let name = "TaoLocalStoreTests-\(UUID().uuidString)"
    return (UserDefaults(suiteName: name)!, name)
}

/// A state the way the clients write it: `history_owner_account_id` when an account owns it.
private func stateJSON(owner: String?, text: String = "hello") -> Data {
    var object: [String: Any] = ["messages": [["text": text]], "server_url": "https://chat.example.org"]
    if let owner { object["history_owner_account_id"] = owner }
    return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

private let owner: (Data) -> String? = { TaoSavedHistoryPartitions.owner(in: $0) }

/// A Keychain that cannot answer (before the first unlock).
private final class LockedKeySource: TaoLocalStoreKeySource {
    func loadKey() throws -> SymmetricKey? { throw TaoLocalStoreError.keychainUnavailable(-25308) }
    func saveKey(_ key: SymmetricKey) throws { throw TaoLocalStoreError.keychainUnavailable(-25308) }
    func deleteKey() {}
}

struct TaoLocalStoreSealTests {
    private struct Case: Decodable {
        let column: String
        let nonce: String
        let plaintext: String
        let purpose: String
        let sealed: String
    }
    private struct LocalStore: Decodable {
        let key: String
        let cases: [Case]
    }
    private struct Vectors: Decodable {
        let localStore: LocalStore
        enum CodingKeys: String, CodingKey { case localStore = "local_store" }
    }

    private func vectors() throws -> LocalStore {
        try JSONDecoder().decode(Vectors.self, from: Data(TaoEnvelopeVectors.json.utf8)).localStore
    }

    @Test func theSharedVectorsSealByteForByte() throws {
        let vectors = try vectors()
        let key = SymmetricKey(data: try base64URL(vectors.key))
        #expect(vectors.cases.count >= 3)
        for vector in vectors.cases {
            let plaintext = Data(vector.plaintext.utf8)
            let sealed = try TaoLocalSeal.seal(plaintext, purpose: vector.purpose, key: key,
                                               nonce: AES.GCM.Nonce(data: base64URL(vector.nonce)))
            #expect(sealed == (try base64URL(vector.sealed)), "file bytes of \(vector.purpose)")
            #expect("TSL1." + base64URLString(sealed.dropFirst(4)) == vector.column, "column form of \(vector.purpose)")
            #expect(try TaoLocalSeal.open(base64URL(vector.sealed), purpose: vector.purpose, key: key) == plaintext)
        }
    }

    @Test func aValueOpensOnlyUnderItsOwnPurposeAndKey() throws {
        let vectors = try vectors()
        let key = SymmetricKey(data: try base64URL(vectors.key))
        for vector in vectors.cases {
            let sealed = try base64URL(vector.sealed)
            #expect(throws: TaoLocalStoreError.unreadable) {
                try TaoLocalSeal.open(sealed, purpose: vector.purpose + "x", key: key)
            }
            #expect(throws: TaoLocalStoreError.unreadable) {
                try TaoLocalSeal.open(sealed, purpose: vector.purpose, key: SymmetricKey(size: .bits256))
            }
        }
        #expect(throws: TaoLocalStoreError.notSealed) {
            try TaoLocalSeal.open(Data("{\"plain\":true}".utf8), purpose: "snapshot/state", key: key)
        }
    }

    @Test func everyWriteTakesANewNonce() throws {
        let key = SymmetricKey(size: .bits256)
        let plaintext = Data("same".utf8)
        let first = try TaoLocalSeal.seal(plaintext, purpose: "snapshot/state", key: key)
        let second = try TaoLocalSeal.seal(plaintext, purpose: "snapshot/state", key: key)
        #expect(first.prefix(4) == Data("TSL1".utf8))
        #expect(first.count == plaintext.count + TaoLocalSeal.overhead)
        #expect(first.subdata(in: 4..<16) != second.subdata(in: 4..<16))
        #expect(first != second)
        #expect(try TaoLocalSeal.open(second, purpose: "snapshot/state", key: key) == plaintext)
    }

    /// The Share extension seals a long video in pieces; the bytes are the one-shot form's.
    @Test func aStreamedFileIsTheOneShotValue() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = SymmetricKey(size: .bits256)
        let nonce = (0..<12).map { UInt8($0 * 7) }
        for size in [0, 1, 15, 16, 17, (1 << 20) + 5] {
            let plaintext = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 1) })
            let source = directory.appendingPathComponent("plain-\(size)")
            let sealed = directory.appendingPathComponent("sealed-\(size).tsl")
            let opened = directory.appendingPathComponent("opened-\(size)")
            try plaintext.write(to: source)
            try TaoLocalSealedFile.seal(source, to: sealed, purpose: "share/x/video.mov", key: key, nonce: nonce)
            let oneShot = try TaoLocalSeal.seal(plaintext, purpose: "share/x/video.mov", key: key, nonce: AES.GCM.Nonce(data: nonce))
            #expect(try Data(contentsOf: sealed) == oneShot, "size \(size)")
            try TaoLocalSealedFile.open(sealed, to: opened, purpose: "share/x/video.mov", key: key)
            #expect(try Data(contentsOf: opened) == plaintext)
            #expect(throws: TaoLocalStoreError.unreadable) {
                try TaoLocalSealedFile.open(sealed, to: directory.appendingPathComponent("wrong-\(size)"), purpose: "share/x/other", key: key)
            }
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("wrong-\(size)").path),
                    "a file that fails its tag leaves no plaintext behind")
        }
    }
}

struct TaoLocalStoreMigrationTests {
    @Test func theIOSUserDefaultsSnapshotBecomesTwoSealedFiles() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (store, _) = memoryStore(nil)
        let layout = TaoLocalStoreLayout.iOS(root: root)
        let metadata = stateJSON(owner: "acct-1", text: "metadata")
        let messages = stateJSON(owner: nil, text: "messages")
        defaults.set(metadata, forKey: "TaoIOSClientMetadataSnapshot")
        defaults.set(messages, forKey: "TaoIOSClientMessageSnapshot")
        defaults.set(Data("stale".utf8), forKey: "TaoIOSClientSnapshot")

        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .present, defaults: defaults, stateOwner: owner) == .ready)

        #expect(try store.read(layout.stateFiles[0].sealed, purpose: "snapshot/metadata") == metadata)
        #expect(try store.read(layout.stateFiles[1].sealed, purpose: "snapshot/messages") == messages)
        for key in ["TaoIOSClientMetadataSnapshot", "TaoIOSClientMessageSnapshot", "TaoIOSClientSnapshot"] {
            #expect(defaults.data(forKey: key) == nil, "\(key) still holds plaintext")
        }
        #expect(!String(decoding: try Data(contentsOf: layout.stateFiles[0].sealed), as: UTF8.self).contains("metadata"))
    }

    @Test func theLegacyCombinedSnapshotFeedsBothFiles() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (store, _) = memoryStore()
        let layout = TaoLocalStoreLayout.iOS(root: root)
        let legacy = stateJSON(owner: nil, text: "legacy")
        defaults.set(legacy, forKey: "TaoIOSClientSnapshot")

        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .present, defaults: defaults, stateOwner: owner) == .ready)
        #expect(try store.read(layout.stateFiles[0].sealed, purpose: "snapshot/metadata") == legacy)
        #expect(try store.read(layout.stateFiles[1].sealed, purpose: "snapshot/messages") == legacy)
        #expect(defaults.data(forKey: "TaoIOSClientSnapshot") == nil)
    }

    @Test func theMacClientStateJSONBecomesClientStateTSL() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _) = memoryStore()
        let layout = TaoLocalStoreLayout.mac(root: root)
        let state = stateJSON(owner: "acct-1")
        try state.write(to: root.appendingPathComponent("client-state.json"))

        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .present, stateOwner: owner) == .ready)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("client-state.json").path))
        #expect(layout.stateFiles[0].sealed.lastPathComponent == "client-state.tsl")
        #expect(try store.read(layout.stateFiles[0].sealed, purpose: "snapshot/state") == state)
    }

    @Test func archivesJournalsAndAttachmentsAreSealed() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _) = memoryStore()
        let layout = TaoLocalStoreLayout.mac(root: root)
        let scope = String(repeating: "ab", count: 32)
        let archive = Data(#"{"snapshot":"e30="}"#.utf8)
        let journal = Data(#"{"jobs":{}}"#.utf8)
        let attachmentID = UUID().uuidString
        let photo = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3])
        for (directory, name, data) in [(layout.historyAccounts, scope + ".json", archive),
                                        (layout.fileVault, "device-" + scope + ".json", journal),
                                        (layout.attachments, attachmentID, photo)] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(name))
        }

        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .present, stateOwner: owner) == .ready)
        #expect(TaoAttachmentStore.convertPlaintextFiles(in: layout.attachments, store: store) == 1)

        #expect(try store.read(layout.historyAccounts.appendingPathComponent(scope + ".tsl"), purpose: "history-account/\(scope)") == archive)
        #expect(try store.read(layout.fileVault.appendingPathComponent("device-\(scope).tsl"), purpose: "file-vault/device-\(scope)") == journal)
        #expect(try store.read(layout.attachments.appendingPathComponent(attachmentID + ".tsl"), purpose: "attachment/\(attachmentID)") == photo)
        for directory in [layout.historyAccounts, layout.fileVault, layout.attachments] {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            #expect(names.allSatisfy { $0.hasSuffix(".tsl") }, "plaintext left in \(directory.lastPathComponent): \(names)")
        }
    }

    @Test func theArchiveStoreReadsAndWritesSealed() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _) = memoryStore()
        let partitions = TaoSavedHistoryPartitions(root: root, store: store)
        let scope = String(repeating: "cd", count: 32)
        try partitions.save(["snapshot": Data("secret history".utf8)], scope: scope)
        #expect(try partitions.load(scope: scope)?["snapshot"] == Data("secret history".utf8))
        let file = try Data(contentsOf: root.appendingPathComponent(scope + ".tsl"))
        #expect(TaoLocalSeal.isSealed(file))
        #expect(partitions.hasArchives)
        partitions.remove(scope: scope)
        #expect(!partitions.hasArchives)
    }

    /// Step 3: the plaintext goes only after a sealed copy was read back. A write that fails leaves
    /// the plaintext where it was, and the next launch converts it.
    @Test func plaintextIsDeletedOnlyAfterTheSealedCopyIsVerified() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (store, _) = memoryStore()
        let layout = TaoLocalStoreLayout.iOS(root: root)
        let metadata = stateJSON(owner: "acct-1")
        defaults.set(metadata, forKey: "TaoIOSClientMetadataSnapshot")
        // The sealed file's place is taken by a directory: the write fails.
        try FileManager.default.createDirectory(at: layout.stateFiles[0].sealed, withIntermediateDirectories: true)

        _ = TaoLocalStoreBoot.run(layout: layout, store: store, identity: .present, defaults: defaults, stateOwner: owner)
        #expect(defaults.data(forKey: "TaoIOSClientMetadataSnapshot") == metadata, "plaintext deleted without a sealed copy")

        try FileManager.default.removeItem(at: layout.stateFiles[0].sealed)
        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .present, defaults: defaults, stateOwner: owner) == .ready)
        #expect(defaults.data(forKey: "TaoIOSClientMetadataSnapshot") == nil)
        #expect(try store.read(layout.stateFiles[0].sealed, purpose: "snapshot/metadata") == metadata)
    }

    /// A crash after the sealed copy was written but before the plaintext went: the next launch
    /// finishes, and the plaintext (the authority) wins.
    @Test func aConversionCutShortFinishesOnTheNextLaunch() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _) = memoryStore()
        let layout = TaoLocalStoreLayout.mac(root: root)
        let state = stateJSON(owner: "acct-1", text: "newest")
        try store.write(stateJSON(owner: "acct-1", text: "older"), to: layout.stateFiles[0].sealed, purpose: "snapshot/state")
        try state.write(to: root.appendingPathComponent("client-state.json"))

        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .present, stateOwner: owner) == .ready)
        #expect(try store.read(layout.stateFiles[0].sealed, purpose: "snapshot/state") == state)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("client-state.json").path))
        // And once more: nothing left to do, nothing changes.
        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .present, stateOwner: owner) == .ready)
        #expect(try store.read(layout.stateFiles[0].sealed, purpose: "snapshot/state") == state)
    }

    @Test func theStoreIsKeptOutOfBackups() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _) = memoryStore()
        let group = root.appendingPathComponent("group", isDirectory: true)
        let layout = TaoLocalStoreLayout.iOS(root: root.appendingPathComponent("TaoS", isDirectory: true), appGroup: group)
        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .present, stateOwner: owner) == .ready)
        for directory in [layout.root] + layout.otherRoots {
            let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
            #expect(values.isExcludedFromBackup == true, "\(directory.lastPathComponent) is backed up")
        }
        #expect(layout.otherRoots.map(\.lastPathComponent) == ["TaoS", "SharedInbox"])
    }
}

/// docs/client.md "When a key is missing or wrong", row by row.
struct TaoLocalStoreMissingKeyTests {
    @Test func accountKeysAndStoreKeyPresentCarriesOn() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, source) = memoryStore()
        let layout = TaoLocalStoreLayout.mac(root: root)
        let state = stateJSON(owner: "acct-1")
        try store.write(state, to: layout.stateFiles[0].sealed, purpose: "snapshot/state")
        let key = try source.loadKey()

        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .present, stateOwner: owner) == .ready)
        #expect(try store.read(layout.stateFiles[0].sealed, purpose: "snapshot/state") == state)
        #expect(try source.loadKey() == key, "a working key must not be replaced")
    }

    @Test func aMissingStoreKeyRebuilds() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = TaoLocalStoreLayout.mac(root: root)
        let (old, _) = memoryStore()
        try old.write(stateJSON(owner: "acct-1"), to: layout.stateFiles[0].sealed, purpose: "snapshot/state")
        let attachment = layout.attachments.appendingPathComponent(UUID().uuidString + ".tsl")
        try old.write(Data([1, 2, 3]), to: attachment, purpose: "attachment/x")
        let (store, source) = memoryStore(nil)

        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .present, stateOwner: owner) == .rebuilt)
        #expect(!FileManager.default.fileExists(atPath: layout.stateFiles[0].sealed.path))
        #expect(!FileManager.default.fileExists(atPath: attachment.path))
        #expect(try source.loadKey() != nil, "a new store key is made")
    }

    @Test func aWrongStoreKeyRebuilds() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = TaoLocalStoreLayout.iOS(root: root)
        let (old, _) = memoryStore()
        try old.write(stateJSON(owner: "acct-1"), to: layout.stateFiles[0].sealed, purpose: "snapshot/metadata")
        let wrongKey = SymmetricKey(size: .bits256)
        let (store, source) = memoryStore(wrongKey)

        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .present, stateOwner: owner) == .rebuilt)
        #expect(!FileManager.default.fileExists(atPath: layout.stateFiles[0].sealed.path))
        #expect(try source.loadKey() != wrongKey, "the wrong key is replaced")
    }

    @Test func noAccountKeysErasesEverythingOfTheAccount() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let group = root.appendingPathComponent("group", isDirectory: true)
        let layout = TaoLocalStoreLayout.iOS(root: root.appendingPathComponent("TaoS", isDirectory: true), appGroup: group)
        let (store, source) = memoryStore()
        try store.write(stateJSON(owner: "acct-1"), to: layout.stateFiles[0].sealed, purpose: "snapshot/metadata")
        try FileManager.default.createDirectory(at: layout.otherRoots[1], withIntermediateDirectories: true)

        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .missing, defaults: defaults, stateOwner: owner) == .erased)
        #expect(!FileManager.default.fileExists(atPath: layout.root.path))
        #expect(!FileManager.default.fileExists(atPath: layout.otherRoots[1].path))
        #expect(try source.loadKey() == nil, "the store key goes with the data")
    }

    /// Without the store key nobody can tell whose the sealed state was: it is unreadable anyway.
    @Test func noAccountKeysAndNoStoreKeyErasesTheSealedData() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = TaoLocalStoreLayout.mac(root: root)
        let (old, _) = memoryStore()
        try old.write(stateJSON(owner: nil), to: layout.stateFiles[0].sealed, purpose: "snapshot/state")
        let (store, _) = memoryStore(nil)
        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .missing, stateOwner: owner) == .erased)
        #expect(!FileManager.default.fileExists(atPath: layout.stateFiles[0].sealed.path))
    }

    /// A device before its first account (onboarding, a pending invitation) or after its account
    /// was deleted keeps its device state: no account owns it.
    @Test func noAccountKeysKeepsAStateNoAccountOwns() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = TaoLocalStoreLayout.mac(root: root)
        let (store, _) = memoryStore()
        let state = stateJSON(owner: nil)
        try store.write(state, to: layout.stateFiles[0].sealed, purpose: "snapshot/state")
        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .missing, stateOwner: owner) == .ready)
        #expect(try store.read(layout.stateFiles[0].sealed, purpose: "snapshot/state") == state)
    }

    /// Before the first unlock the Keychain cannot answer: that is never "missing", and nothing
    /// is converted, deleted or made.
    @Test func aKeychainThatCannotAnswerTouchesNothing() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = TaoLocalStoreLayout.mac(root: root)
        let plain = root.appendingPathComponent("client-state.json")
        try stateJSON(owner: "acct-1").write(to: plain)
        let locked = TaoLocalStore(keySource: LockedKeySource())
        #expect(TaoLocalStoreBoot.run(layout: layout, store: locked, identity: .present, stateOwner: owner) == .unavailable)
        let (store, _) = memoryStore()
        #expect(TaoLocalStoreBoot.run(layout: layout, store: store, identity: .unavailable, stateOwner: owner) == .unavailable)
        #expect(FileManager.default.fileExists(atPath: plain.path))
        #expect(!FileManager.default.fileExists(atPath: layout.stateFiles[0].sealed.path))
    }
}
