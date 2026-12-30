import CryptoKit
import Foundation
import Testing
@testable import TaoS

/// Big files in parts (docs/protocol.md "Big files in parts", `blob.parts`): the descriptor, its
/// checks, the parts each opening on their own under the file's one key, the cache helpers that go
/// over every part, and the `file_ids` hint. The transfer itself runs against a real broker in
/// `LayoutChecks/SavedTransportSmoke.swift` (a 200 MiB file).
struct TaoFilePartsTests {
    private let key = Data(repeating: 7, count: 32).base64URLString()
    private let digest = String(repeating: "a", count: 64)
    private func id(_ c: Character) -> String { String(repeating: c, count: 32) }

    @Test func aFileInPartsDecodesByItsPartsAndEncodesTheFirstOneOnTop() throws {
        let json = """
        {"key_b64":"\(key)","size_bytes":67108846,"file_id":"\(id("f"))","sha256":"\(String(repeating: "b", count: 64))",
         "parts":[{"file_id":"\(id("1"))","sha256":"\(digest)","size_bytes":67108864},
                  {"file_id":"\(id("2"))","sha256":"\(digest)","size_bytes":38}]}
        """
        let reference = try JSONDecoder().decode(TaoEncryptedFileReference.self, from: Data(json.utf8))
        // The parts decide: the top file_id and sha256 are the first part's whatever the top said.
        #expect(reference.fileID == id("1"))
        #expect(reference.sha256 == digest)
        #expect(reference.fileIDs == [id("1"), id("2")])
        #expect(reference.ciphertextBytes == 67108864 + 38)
        try reference.validate()
        #expect(reference.partReferences.map(\.sizeBytes) == [TaoEncryptedFileReference.partPlaintextBytes, 10])
        #expect(reference.partReferences.allSatisfy { $0.parts == nil && $0.key == key })

        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reference)) as! [String: Any]
        #expect(encoded["file_id"] as? String == id("1"))
        #expect(encoded["sha256"] as? String == digest)
        #expect((encoded["parts"] as? [[String: Any]])?.map { $0["file_id"] as? String } == [id("1"), id("2")])
        #expect(encoded["cacheScope"] == nil && encoded["uploadRecipient"] == nil)
        // A descriptor without the top ids (the plan's first sketch) reads the same.
        let bare = """
        {"key_b64":"\(key)","size_bytes":10,"parts":[{"file_id":"\(id("3"))","sha256":"\(digest)","size_bytes":38}]}
        """
        #expect(try JSONDecoder().decode(TaoEncryptedFileReference.self, from: Data(bare.utf8)).fileID == id("3"))
    }

    @Test func aSmallFileKeepsOneFileIDAndNoParts() throws {
        let reference = TaoEncryptedFileReference(fileID: id("a"), key: key, sha256: digest, sizeBytes: 3)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reference)) as! [String: Any]
        #expect(encoded["parts"] == nil)
        #expect(reference.fileIDs == [id("a")])
        #expect(reference.partReferences == [reference])
        var big = reference
        big.sizeBytes = TaoEncryptedFileReference.partPlaintextBytes + 1
        #expect(throws: TaoClientError.self) { try big.validate() }
    }

    @Test func partsThatDoNotAddUpRepeatOrDisagreeAreRefused() {
        let part = TaoEncryptedFilePart(fileID: id("1"), sha256: digest, sizeBytes: 38)
        func reference(_ parts: [TaoEncryptedFilePart], size: Int, top: String? = nil) -> TaoEncryptedFileReference {
            TaoEncryptedFileReference(fileID: top ?? parts.first?.fileID ?? id("1"), key: key, sha256: digest, sizeBytes: size, parts: parts)
        }
        #expect((try? reference([part], size: 10).validate()) != nil)
        for bad in [
            reference([], size: 0),
            reference([part], size: 11),
            reference([part, part], size: 20),
            reference([part], size: 10, top: id("9")),
            reference([TaoEncryptedFilePart(fileID: id("1"), sha256: digest, sizeBytes: 27)], size: -1),
            reference([TaoEncryptedFilePart(fileID: id("1"), sha256: digest, sizeBytes: 64 * 1024 * 1024 + 1)],
                      size: 64 * 1024 * 1024 - 27),
            reference([TaoEncryptedFilePart(fileID: "ABC", sha256: digest, sizeBytes: 38)], size: 10),
        ] {
            #expect(throws: TaoClientError.self) { try bad.validate() }
        }
    }

    /// The number of parts is capped (docs/protocol.md "Big files in parts": at most 500), so a
    /// forged descriptor cannot make a reader reserve or walk whatever the sender likes.
    @Test func moreThanFiveHundredPartsAreRefused() throws {
        func reference(parts count: Int) -> TaoEncryptedFileReference {
            let parts = (0..<count).map { index in
                TaoEncryptedFilePart(fileID: String(format: "%032x", index), sha256: digest,
                                     sizeBytes: TaoEncryptedFileReference.maxCiphertextBytes)
            }
            return TaoEncryptedFileReference(fileID: parts[0].fileID, key: key, sha256: digest,
                                             sizeBytes: count * TaoEncryptedFileReference.partPlaintextBytes, parts: parts)
        }
        #expect(TaoEncryptedFileReference.maxParts == 500)
        try reference(parts: 500).validate()
        #expect(throws: TaoClientError.self) { try reference(parts: 501).validate() }
        #expect(throws: TaoClientError.self) { try reference(parts: 5000).validate() }
        // The biggest file a sender may write is exactly what a reader takes.
        #expect(TaoEncryptedFileReference.maxPlaintextBytes == 500 * TaoEncryptedFileReference.partPlaintextBytes)
    }

    @Test func eachPartOpensOnItsOwnUnderTheOneKeyAndTheyJoinInOrder() throws {
        let fileKey = SymmetricKey(size: .bits256)
        let plaintext = Data((0..<250).map { UInt8($0) })
        let chunks = [plaintext.prefix(100), plaintext.dropFirst(100).prefix(100), plaintext.suffix(50)]
        let sealed = try chunks.map { try AES.GCM.seal($0, using: fileKey).combined! }
        let parts = sealed.enumerated().map { index, ciphertext in
            TaoEncryptedFilePart(fileID: String(repeating: Character(String(index + 1)), count: 32),
                                 sha256: TaoEncryptedFileReference.digest(ciphertext), sizeBytes: ciphertext.count)
        }
        let reference = TaoEncryptedFileReference(fileID: parts[0].fileID, key: fileKey.withUnsafeBytes { Data($0) }.base64URLString(),
                                                  sha256: parts[0].sha256, sizeBytes: 250, parts: parts)
        try reference.validate()
        var joined = Data()
        for (part, ciphertext) in zip(reference.partReferences, sealed) { joined.append(try part.decrypt(ciphertext)) }
        #expect(joined == plaintext)
        // A part in another's place fails its own check; the whole reference is never opened at once.
        #expect(throws: TaoClientError.self) { try reference.partReferences[0].decrypt(sealed[1]) }
        #expect(throws: TaoClientError.self) { try reference.decrypt(sealed[0]) }
        #expect(Set(sealed.map { $0.prefix(12) }).count == 3, "each part has its own nonce")
    }

    @Test func theCacheHelpersGoOverEveryPart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = TaoRemoteFileCache(root: root)
        let scope = TaoRemoteFileCache.scope(server: "https://one", account: "alice")
        let parts = [TaoEncryptedFilePart(fileID: id("1"), sha256: digest, sizeBytes: 30),
                     TaoEncryptedFilePart(fileID: id("2"), sha256: digest, sizeBytes: 29)]
        let reference = TaoEncryptedFileReference(fileID: id("1"), key: key, sha256: digest, sizeBytes: 3, parts: parts)
        try cache.store(Data(count: 30), scope: scope, id: id("1"))
        #expect(!cache.contains(scope: scope, reference: reference))
        #expect(throws: TaoClientError.self) { try cache.setPinned(true, scope: scope, reference: reference) }
        try cache.store(Data(count: 29), scope: scope, id: id("2"))
        #expect(cache.contains(scope: scope, reference: reference))
        try cache.setPinned(true, scope: scope, reference: reference)
        #expect(cache.isPinned(scope: scope, reference: reference))
        #expect(cache.pinnedIDs(scope: scope) == [id("1"), id("2")])
        try cache.setPinned(false, scope: scope, reference: reference)
        #expect(!cache.isPinned(scope: scope, reference: reference))
        cache.remove(scope: scope, reference: reference)
        #expect(cache.load(scope: scope, id: id("1")) == nil && cache.load(scope: scope, id: id("2")) == nil)
    }

    @Test func theFileIDsHintNamesEveryPartInOrder() throws {
        let parts = [TaoEncryptedFilePart(fileID: id("1"), sha256: digest, sizeBytes: 38),
                     TaoEncryptedFilePart(fileID: id("2"), sha256: digest, sizeBytes: 38)]
        let big = TaoEncryptedFileReference(fileID: id("1"), key: key, sha256: digest, sizeBytes: 20, parts: parts)
        let small = TaoEncryptedFileReference(fileID: id("3"), key: key, sha256: digest, sizeBytes: 1)
        let payload: [String: Any] = ["version": "v1", "kind": "tao-silence-message", "attachments": [
            ["kind": "file", "data": "", "blob": try JSONSerialization.jsonObject(with: JSONEncoder().encode(big))],
            ["kind": "image", "data": "", "blob": try JSONSerialization.jsonObject(with: JSONEncoder().encode(small))],
        ]]
        let plaintext = try JSONSerialization.data(withJSONObject: payload)
        #expect(TaoEnvelopeFileIDs.of(plaintext) == [id("1"), id("2"), id("3")])
    }

    @Test func multipartReferenceStreamsCachedPlaintextDirectlyToDisk() throws {
        let fileKey = SymmetricKey(size: .bits256)
        let chunks = [Data(repeating: 0x11, count: 120), Data(repeating: 0x22, count: 95), Data(repeating: 0x33, count: 40)]
        let expected = chunks.reduce(into: Data()) { $0.append($1) }
        let sealed = try chunks.map { try AES.GCM.seal($0, using: fileKey).combined! }
        let scope = TaoRemoteFileCache.scope(server: "https://stream.test.\(UUID().uuidString)", account: "alice")
        let parts = sealed.enumerated().map { index, ciphertext in
            TaoEncryptedFilePart(
                fileID: String(format: "%032x", index + 100),
                sha256: TaoEncryptedFileReference.digest(ciphertext),
                sizeBytes: ciphertext.count
            )
        }
        var ref = TaoEncryptedFileReference(
            fileID: parts[0].fileID,
            key: fileKey.withUnsafeBytes { Data($0) }.base64URLString(),
            sha256: parts[0].sha256,
            sizeBytes: expected.count,
            parts: parts,
            cacheScope: scope
        )
        defer { TaoTest.scope.files.remove(scope: scope, reference: ref) }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("stream-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dest) }

        // Missing parts: returns false and writes nothing.
        #expect(try !ref.writeCachedPlaintext(to: dest, from: TaoTest.scope.files))
        #expect(!FileManager.default.fileExists(atPath: dest.path))

        for (part, ciphertext) in zip(parts, sealed) {
            try TaoTest.scope.files.store(ciphertext, scope: scope, id: part.fileID)
        }
        #expect(try ref.writeCachedPlaintext(to: dest, from: TaoTest.scope.files))
        #expect(try Data(contentsOf: dest) == expected)
    }
}
