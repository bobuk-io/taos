import Foundation
import CryptoKit
import SwiftUI

nonisolated extension TaoEncryptedFileReference {
    /// The plaintext when every part is in this account's cache.
    func cachedData(in files: TaoRemoteFileCache) -> Data? {
        guard let cacheScope, (try? validate()) != nil else { return nil }
        // No `reserveCapacity(sizeBytes)`: the size is the sender's word. Parts are appended
        // as they open, so memory follows what is really here.
        var plaintext = Data()
        for part in partReferences {
            guard let ciphertext = files.load(scope: cacheScope, id: part.fileID),
                  let bytes = try? part.decrypt(ciphertext) else { return nil }
            if parts == nil { return bytes }
            plaintext.append(bytes)
        }
        return plaintext
    }

    /// Streams every cached part's plaintext straight to `destination` (one part in memory at a time),
    /// returning `false` when any part is not yet in `TaoRemoteFileCache`.
    func writeCachedPlaintext(to destination: URL, from files: TaoRemoteFileCache) throws -> Bool {
        guard let cacheScope else { return false }
        try validate()
        guard files.contains(scope: cacheScope, reference: self) else { return false }
        let refs = partReferences
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let partial = parent.appendingPathComponent(".part-\(UUID().uuidString)")
        fm.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600])
        defer { try? fm.removeItem(at: partial) }
        var written = 0
        do {
            let handle = try FileHandle(forWritingTo: partial)
            defer { try? handle.close() }
            for part in refs {
                let count: Int? = try autoreleasepool {
                    guard let ciphertext = files.load(scope: cacheScope, id: part.fileID) else {
                        return nil
                    }
                    let bytes = try part.decrypt(ciphertext)
                    try handle.write(contentsOf: bytes)
                    return bytes.count
                }
                guard let count else { return false }
                written += count
            }
        }
        guard written == sizeBytes else { throw TaoClientError.invalidFile }
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: partial, to: destination)
        return true
    }
}

/// Local history stays separate when importing another identity. Archives contain the same
/// decrypted snapshot metadata as the existing local store, never a private identity key, and are
/// sealed like it: `history-accounts/<scope>.tsl`, purpose `history-account/<scope>`
/// (docs/client.md "Local store encryption"). An earlier build's `<scope>.json` is converted when
/// it is found.
nonisolated struct TaoSavedHistoryPartitions {
    private let root: URL
    private let store: TaoLocalStore
    init(root: URL, store: TaoLocalStore) {
        self.root = root
        self.store = store
    }
    private static func isScope(_ scope: String) -> Bool {
        scope.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
    }
    private func sealedURL(_ scope: String) -> URL { root.appendingPathComponent(scope + "." + TaoLocalSeal.fileExtension) }
    private func plaintextURL(_ scope: String) -> URL { root.appendingPathComponent(scope + ".json") }
    private static func purpose(_ scope: String) -> String { "history-account/\(scope)" }
    func save(_ parts: [String: Data], scope: String) throws {
        guard Self.isScope(scope) else { throw TaoClientError.invalidFile }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try store.write(JSONEncoder().encode(parts), to: sealedURL(scope), purpose: Self.purpose(scope))
        try? FileManager.default.removeItem(at: plaintextURL(scope))
    }
    func load(scope: String) throws -> [String: Data]? {
        guard Self.isScope(scope) else { throw TaoClientError.invalidFile }
        try? store.convert(plain: plaintextURL(scope), to: sealedURL(scope), purpose: Self.purpose(scope))
        if FileManager.default.fileExists(atPath: plaintextURL(scope).path) {
            return try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: plaintextURL(scope)))
        }
        guard let data = try store.read(sealedURL(scope), purpose: Self.purpose(scope)) else { return nil }
        return try JSONDecoder().decode([String: Data].self, from: data)
    }
    var hasArchives: Bool {
        ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .contains { $0.pathExtension == TaoLocalSeal.fileExtension || $0.pathExtension == "json" }
    }
    /// A deleted account's archive goes with it (docs/client.md "Deleting the account").
    func remove(scope: String) {
        guard Self.isScope(scope) else { return }
        try? FileManager.default.removeItem(at: sealedURL(scope))
        try? FileManager.default.removeItem(at: plaintextURL(scope))
    }
    static func owner(in data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["history_owner_account_id"] as? String
    }
    static func assigningOwner(_ data: Data, accountID: String?) throws -> Data {
        guard let accountID, var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return data }
        object["history_owner_account_id"] = accountID
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

/// A metadata-only proof: pinning encrypted bytes must also retain their key/reference across
/// ordinary timeline snapshot trimming. Never decodes legacy attachment data or touches a loader.
nonisolated enum TaoOfflinePinMetadata {
    private struct Attachment: Decodable { var blob: TaoEncryptedFileReference? }
    private struct Row: Decodable { var image: Attachment?; var audio: Attachment?; var file: Attachment? }
    private struct Snapshot: Decodable { var messages: [Row]? }
    static func preserves(_ reference: TaoEncryptedFileReference, in data: Data) throws -> Bool {
        let rows = try JSONDecoder().decode(Snapshot.self, from: data).messages ?? []
        return rows.contains { row in
            [row.image?.blob, row.audio?.blob, row.file?.blob].compactMap { $0 }.contains {
                $0.fileID == reference.fileID && $0.key == reference.key && $0.sha256 == reference.sha256 && $0.sizeBytes == reference.sizeBytes
            }
        }
    }
}

nonisolated struct TaoFileCachePolicy: Codable, Equatable, Sendable {
    var maxAgeDays = 30
    var maxBytes: Int64 = 1_073_741_824
}

/// Ciphertext cache lives in Application Support (not OS-purgeable Caches). Airplane pins never
/// enter automatic eviction; neither do old inline or pending attachments, whose only copy is local.
nonisolated final class TaoRemoteFileCache: @unchecked Sendable {
    private struct Entry: Codable { var accessed: Date; var bytes: Int64; var pinned: Bool }
    private struct Index: Codable { var entries: [String: Entry] = [:]; var policy = TaoFileCachePolicy() }
    private let root: URL
    private let lock = NSLock()
    init(root: URL) { self.root = root }
    static func scope(server: String, account: String) -> String {
        SHA256.hash(data: Data((server.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "\n" + account).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
    private func directory(_ scope: String) -> URL? {
        guard scope.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { return nil }
        return root.appendingPathComponent(scope, isDirectory: true)
    }
    private func validID(_ id: String) -> Bool { id.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil }
    private func index(_ directory: URL) -> Index {
        (try? JSONDecoder().decode(Index.self, from: Data(contentsOf: directory.appendingPathComponent("index.json")))) ?? Index()
    }
    private func save(_ index: Index, directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(index).write(to: directory.appendingPathComponent("index.json"), options: .atomic)
    }
    func policy(scope: String) -> TaoFileCachePolicy {
        lock.lock(); defer { lock.unlock() }
        guard let directory = directory(scope) else { return TaoFileCachePolicy() }
        return index(directory).policy
    }
    func maintain(scope: String, now: Date = Date()) throws {
        lock.lock(); defer { lock.unlock() }
        guard let directory = directory(scope), FileManager.default.fileExists(atPath: directory.appendingPathComponent("index.json").path) else { return }
        var state = index(directory)
        evict(&state, directory: directory, now: now)
        try save(state, directory: directory)
    }
    func setPolicy(_ policy: TaoFileCachePolicy, scope: String, now: Date = Date()) throws {
        lock.lock(); defer { lock.unlock() }
        guard let directory = directory(scope), policy.maxAgeDays >= 1, policy.maxBytes >= 1 else { throw TaoClientError.invalidFile }
        var state = index(directory); state.policy = policy
        evict(&state, directory: directory, now: now)
        try save(state, directory: directory)
    }
    func store(_ ciphertext: Data, scope: String, id: String, pinned: Bool = false, now: Date = Date()) throws {
        lock.lock(); defer { lock.unlock() }
        guard let directory = directory(scope), validID(id) else { throw TaoClientError.invalidFile }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(id)
        try ciphertext.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        var state = index(directory)
        state.entries[id] = Entry(accessed: now, bytes: Int64(ciphertext.count), pinned: pinned || state.entries[id]?.pinned == true)
        // Do not evict the file currently being opened; normal maintenance will run next access.
        evict(&state, directory: directory, now: now, protected: id)
        try save(state, directory: directory)
    }
    func load(scope: String, id: String, now: Date = Date()) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard let directory = directory(scope), validID(id),
              FileManager.default.fileExists(atPath: directory.appendingPathComponent("index.json").path) else { return nil }
        var state = index(directory)
        let indexed = state.entries.count
        evict(&state, directory: directory, now: now)
        let evicted = state.entries.count != indexed
        guard var entry = state.entries[id],
              let data = try? Data(contentsOf: directory.appendingPathComponent(id), options: .mappedIfSafe) else {
            if evicted { try? save(state, directory: directory) }
            return nil
        }
        // Eviction works in days: the index is rewritten when that is worth it, not on every
        // read of every cached file.
        if evicted || now.timeIntervalSince(entry.accessed) > Self.accessResolution {
            entry.accessed = now; state.entries[id] = entry
            try? save(state, directory: directory)
        }
        return data
    }
    /// Whether the file is cached with its full ciphertext size, without reading or decrypting it:
    /// a video bubble asks before it fetches, so a cached video shows no download ring.
    func contains(scope: String, id: String, bytes: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let directory = directory(scope), validID(id), index(directory).entries[id] != nil,
              let size = (try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(id).path))?[.size] as? Int
        else { return false }
        return size == bytes
    }
    /// How stale a cached file's last-access time may get before a read records it again.
    static let accessResolution: TimeInterval = 3600
    /// Every cached file of one account, pinned ones included: the account was deleted
    /// (docs/client.md "Deleting the account").
    func remove(scope: String) {
        lock.lock(); defer { lock.unlock() }
        guard let directory = directory(scope) else { return }
        try? FileManager.default.removeItem(at: directory)
    }
    /// One file, pinned or not: the message it belonged to was deleted (docs/client.md "Deleting
    /// Messages").
    func remove(scope: String, id: String) {
        lock.lock(); defer { lock.unlock() }
        guard let directory = directory(scope), validID(id) else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(id))
        var state = index(directory)
        guard state.entries.removeValue(forKey: id) != nil else { return }
        try? save(state, directory: directory)
    }
    /// Every encrypted file of `reference` — each part of a file in parts — cached at its full size.
    func contains(scope: String, reference: TaoEncryptedFileReference) -> Bool {
        reference.partReferences.allSatisfy { contains(scope: scope, id: $0.fileID, bytes: $0.ciphertextBytes) }
    }
    func isPinned(scope: String, reference: TaoEncryptedFileReference) -> Bool {
        reference.fileIDs.allSatisfy { isPinned(scope: scope, id: $0) }
    }
    /// Pins every part (each must be cached), or unpins whichever of them are.
    func setPinned(_ pinned: Bool, scope: String, reference: TaoEncryptedFileReference) throws {
        for id in reference.fileIDs {
            if pinned { try setPinned(true, scope: scope, id: id) } else { try? setPinned(false, scope: scope, id: id) }
        }
    }
    func remove(scope: String, reference: TaoEncryptedFileReference) {
        for id in reference.fileIDs { remove(scope: scope, id: id) }
    }
    func pinnedIDs(scope: String) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        guard let directory = directory(scope) else { return [] }
        return Set(index(directory).entries.filter { $0.value.pinned && validID($0.key) }.keys)
    }
    func isPinned(scope: String, id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let directory = directory(scope) else { return false }
        return index(directory).entries[id]?.pinned == true
    }
    func setPinned(_ pinned: Bool, scope: String, id: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard let directory = directory(scope), validID(id) else { throw TaoClientError.invalidFile }
        var state = index(directory)
        guard var entry = state.entries[id], FileManager.default.fileExists(atPath: directory.appendingPathComponent(id).path) else { throw TaoClientError.invalidFile }
        entry.pinned = pinned; state.entries[id] = entry
        if !pinned { evict(&state, directory: directory, now: Date()) }
        try save(state, directory: directory)
    }
    private func evict(_ state: inout Index, directory: URL, now: Date, protected: String? = nil) {
        let candidates = state.entries.filter { !$0.value.pinned && $0.key != protected }.sorted { $0.value.accessed < $1.value.accessed }
        var bytes = state.entries.values.filter { !$0.pinned }.reduce(Int64(0)) { $0 + $1.bytes }
        for (id, entry) in candidates where now.timeIntervalSince(entry.accessed) > Double(state.policy.maxAgeDays) * 86400 || bytes > state.policy.maxBytes {
            do {
                try FileManager.default.removeItem(at: directory.appendingPathComponent(id))
                state.entries[id] = nil; bytes -= entry.bytes
            } catch { /* Retry on next maintenance; never falsify disk accounting. */ }
        }
    }
}

/// One encrypted file on its way down, collected from the chunks the network delivers — never one
/// byte per async step, which on the main actor held the clients to about 0.1 MB/s whatever the
/// link — and resumed with `Range` when the connection breaks (docs/client.md "File transfer").
/// Each `attempt` is one HTTP request; `received` says where the next one has to continue.
nonisolated final class TaoFileDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Failure: Error, Equatable {
        /// The broker answered with this status (`404`, `410`, …): the file is not there for us.
        case status(Int)
        /// The response is not the file it should be: wrong type, length or range.
        case invalid
    }
    /// How many times a broken download is resumed before it fails.
    static let maxRetries = 3
    private let lock = NSLock()
    let expected: Int
    private let progress: (@Sendable (Double) -> Void)?
    private var buffer = Data()
    private var failure: Failure?
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var continuation: CheckedContinuation<Void, Error>?
    private var reported = 0

    /// `expected` is the ciphertext's length: plaintext plus the 28 bytes of nonce and tag.
    init(expected: Int, progress: (@Sendable (Double) -> Void)?) {
        self.expected = expected
        self.progress = progress
        buffer.reserveCapacity(expected)
    }

    var received: Int { lock.withLock { buffer.count } }
    var data: Data { lock.withLock { buffer } }

    /// The `Range` header that continues after what has arrived, or nil for a fresh download.
    var rangeHeader: String? {
        let count = received
        return count > 0 && count < expected ? "bytes=\(count)-" : nil
    }

    /// Whether a failed attempt is worth resuming: the link dropped or stalled, not the broker
    /// refusing or the bytes being wrong.
    static func isTransient(_ error: Error) -> Bool { TaoRemoteFileTransport.isTransient(error) }

    /// The first byte of `Content-Range: bytes a-b/size` and the size, when the size is `expected`.
    static func rangeStart(_ value: String?, expected: Int) -> Int? {
        guard let value, value.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = value.dropFirst(6)
        guard let slash = spec.firstIndex(of: "/"), let dash = spec.firstIndex(of: "-"), dash < slash,
              let start = Int(spec[spec.startIndex..<dash]), let size = Int(spec[spec.index(after: slash)...]),
              size == expected else { return nil }
        return start
    }

    /// Runs one request to its end. A `200` starts the file over, a `206` must continue exactly where
    /// the bytes so far end; anything else fails with `Failure`.
    func attempt(_ request: URLRequest, session: URLSession) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let task = session.dataTask(with: request)
                task.delegate = self
                let start: Bool = lock.withLock {
                    self.failure = nil
                    self.task = task
                    self.continuation = continuation
                    return !cancelled
                }
                if start { task.resume() } else { task.cancel() }
            }
        } onCancel: {
            let running = lock.withLock { () -> URLSessionDataTask? in
                cancelled = true
                return task
            }
            running?.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let verdict: Failure? = lock.withLock {
            guard let http = response as? HTTPURLResponse else { return .invalid }
            guard http.statusCode == 200 || http.statusCode == 206 else { return .status(http.statusCode) }
            guard http.value(forHTTPHeaderField: "Content-Type")?.split(separator: ";").first?.lowercased() == "application/octet-stream" else { return .invalid }
            if http.statusCode == 200 {
                guard response.expectedContentLength < 0 || response.expectedContentLength == Int64(expected) else { return .invalid }
                buffer.removeAll(keepingCapacity: true)
                reported = 0
            } else {
                guard buffer.count > 0,
                      Self.rangeStart(http.value(forHTTPHeaderField: "Content-Range"), expected: expected) == buffer.count,
                      response.expectedContentLength < 0 || response.expectedContentLength == Int64(expected - buffer.count) else { return .invalid }
            }
            return nil
        }
        if let verdict { lock.withLock { failure = verdict } }
        completionHandler(verdict == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (overflow, fraction): (Bool, Double?) = lock.withLock {
            guard buffer.count + data.count <= expected else {
                failure = .invalid
                return (true, nil)
            }
            buffer.append(data)
            // Now and then, not per chunk: a video's player redraws with every report.
            guard buffer.count - reported >= 262_144 || buffer.count == expected else { return (false, nil) }
            reported = buffer.count
            return (false, Double(buffer.count) / Double(max(expected, 1)))
        }
        if overflow { dataTask.cancel(); return }
        if let fraction { progress?(fraction) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, failure) = lock.withLock {
            defer { self.continuation = nil; self.task = nil }
            return (self.continuation, self.failure)
        }
        if let failure { continuation?.resume(throwing: failure) }
        else if let error { continuation?.resume(throwing: error) }
        else { continuation?.resume() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// The parts of a big file already on the broker, kept while the app runs: a send that failed half
/// way (the link dropped on part 3 of 4) uploads only what is missing when it is tried again, under
/// the same key (docs/protocol.md "Big files in parts"). Keyed by the account's cache scope, the
/// recipient and the plaintext's digest; a finished upload takes its entry away.
nonisolated final class TaoFilePartUploads: @unchecked Sendable {
    struct Progress { var key: SymmetricKey; var parts: [TaoEncryptedFilePart] }
    private let lock = NSLock()
    private var uploads: [String: Progress] = [:]
    func progress(_ id: String) -> Progress? { lock.withLock { uploads[id] } }
    func record(_ id: String, _ progress: Progress?) { lock.withLock { uploads[id] = progress } }
}

/// The heavy work here — sealing, hashing, opening and caching up to 64 MiB at a time — runs on the
/// concurrent executor (`@concurrent`), never on the main actor that calls it (docs/client.md "File
/// transfer"). A file bigger than one upload goes in parts of at most 64 MiB, one after another
/// (docs/protocol.md "Big files in parts").
nonisolated extension TaoServerClient {
    /// `recipient` is an account id, or `TaoWe.chatID` for a We file: uploaded once with `chat_id:
    /// "we"`, every member reads it, and every copy of the message carries the same descriptor (the
    /// broker lists `TaoWe.filesCapability`). An account id is never "we", so the two cannot mix.
    /// `raw`: the broker lists `TaoRemoteFileTransport.rawUploadCapability`, so the ciphertext goes
    /// as the body itself, a quarter smaller than base64 in JSON.
    @concurrent
    func uploadEncryptedFile(_ plaintext: Data, recipient: String, account: TaoAccount, deviceID: String,
                             raw: Bool = false) async throws -> TaoEncryptedFileReference {
        if raw {
            // The recipient is in the signed path; an account id is base62, the We chat is "we" and a
            // group's id is grp_ and base62.
            guard !recipient.isEmpty, TaoGroups.isGroupID(recipient) || recipient.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
                throw TaoClientError.invalidFile
            }
        }
        let cacheScope = TaoRemoteFileCache.scope(server: serverURL, account: account.accountID)
        let partSize = TaoEncryptedFileReference.partPlaintextBytes
        guard plaintext.count > partSize else {
            let key = SymmetricKey(size: .bits256)
            let part = try await uploadPart(plaintext, key: key, recipient: recipient, account: account, deviceID: deviceID,
                                            raw: raw, cacheScope: cacheScope)
            let ref = TaoEncryptedFileReference(fileID: part.fileID, key: key.withUnsafeBytes { Data($0) }.base64URLString(),
                sha256: part.sha256, sizeBytes: plaintext.count, cacheScope: cacheScope, uploadRecipient: recipient)
            try ref.validate()
            return ref
        }
        // Past 500 parts no reader would take it (docs/protocol.md "Big files in parts"): refused
        // before a single part goes up.
        guard plaintext.count <= TaoEncryptedFileReference.maxPlaintextBytes else { throw TaoClientError.invalidFile }
        let resumeID = cacheScope + "/" + recipient + "/" + TaoEncryptedFileReference.digest(plaintext)
        var progress = scope.partUploads.progress(resumeID)
            ?? TaoFilePartUploads.Progress(key: SymmetricKey(size: .bits256), parts: [])
        var offset = progress.parts.count * partSize
        while offset < plaintext.count {
            let end = min(offset + partSize, plaintext.count)
            let chunk = plaintext[(plaintext.startIndex + offset)..<(plaintext.startIndex + end)]
            progress.parts.append(try await uploadPart(chunk, key: progress.key, recipient: recipient, account: account,
                                                      deviceID: deviceID, raw: raw, cacheScope: cacheScope))
            scope.partUploads.record(resumeID, progress)
            offset = end
        }
        scope.partUploads.record(resumeID, nil)
        let ref = TaoEncryptedFileReference(fileID: progress.parts[0].fileID, key: progress.key.withUnsafeBytes { Data($0) }.base64URLString(),
            sha256: progress.parts[0].sha256, sizeBytes: plaintext.count, parts: progress.parts, cacheScope: cacheScope,
            uploadRecipient: recipient)
        try ref.validate()
        return ref
    }

    /// Streams a file from disk in 64 MiB chunks so large uploads never load the full file into RAM.
    @concurrent
    func uploadEncryptedFile(from fileURL: URL, recipient: String, account: TaoAccount, deviceID: String,
                             raw: Bool = false) async throws -> TaoEncryptedFileReference {
        if raw {
            guard !recipient.isEmpty, TaoGroups.isGroupID(recipient) || recipient.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
                throw TaoClientError.invalidFile
            }
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        guard let totalBytes = (attrs[.size] as? NSNumber)?.intValue, totalBytes >= 0 else {
            throw TaoClientError.invalidFile
        }
        let cacheScope = TaoRemoteFileCache.scope(server: serverURL, account: account.accountID)
        let partSize = TaoEncryptedFileReference.partPlaintextBytes
        if totalBytes <= partSize {
            let data = try Data(contentsOf: fileURL)
            return try await uploadEncryptedFile(data, recipient: recipient, account: account, deviceID: deviceID, raw: raw)
        }
        guard totalBytes <= TaoEncryptedFileReference.maxPlaintextBytes else { throw TaoClientError.invalidFile }
        // Compute streaming SHA-256 of the file for resume tracking without loading it into RAM.
        var hasher = SHA256()
        do {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            while let slice = try autoreleasepool(invoking: { try handle.read(upToCount: 1024 * 1024) }), !slice.isEmpty {
                hasher.update(data: slice)
            }
        }
        let fileDigest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let resumeID = cacheScope + "/" + recipient + "/" + fileDigest
        var progress = scope.partUploads.progress(resumeID)
            ?? TaoFilePartUploads.Progress(key: SymmetricKey(size: .bits256), parts: [])
        var offset = progress.parts.count * partSize
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        if offset > 0 { try handle.seek(toOffset: UInt64(offset)) }
        while offset < totalBytes {
            try Task.checkCancellation()
            let remaining = min(partSize, totalBytes - offset)
            guard let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: remaining) }),
                  !chunk.isEmpty else { throw TaoClientError.invalidFile }
            progress.parts.append(try await uploadPart(chunk, key: progress.key, recipient: recipient, account: account,
                                                      deviceID: deviceID, raw: raw, cacheScope: cacheScope))
            scope.partUploads.record(resumeID, progress)
            offset += chunk.count
        }
        scope.partUploads.record(resumeID, nil)
        let ref = TaoEncryptedFileReference(fileID: progress.parts[0].fileID, key: progress.key.withUnsafeBytes { Data($0) }.base64URLString(),
            sha256: progress.parts[0].sha256, sizeBytes: totalBytes, parts: progress.parts, cacheScope: cacheScope,
            uploadRecipient: recipient)
        try ref.validate()
        return ref
    }

    /// Re-encrypts and uploads a cached multi-part blob for a new recipient part-by-part (zero full-file RAM buffer).
    @concurrent
    func reuploadCachedEncryptedFile(_ source: TaoEncryptedFileReference, recipient: String, account: TaoAccount,
                                     deviceID: String, raw: Bool = false) async throws -> TaoEncryptedFileReference {
        try source.validate()
        let cacheScope = TaoRemoteFileCache.scope(server: serverURL, account: account.accountID)
        var scoped = source
        scoped.cacheScope = cacheScope
        if !scope.files.contains(scope: cacheScope, reference: scoped) {
            scoped = try await fetchEncryptedFileToCache(scoped, account: account, deviceID: deviceID)
        }
        guard scoped.parts != nil else {
            guard let cached = scoped.cachedData(in: scope.files) else { throw TaoClientError.invalidFile }
            return try await uploadEncryptedFile(cached, recipient: recipient, account: account, deviceID: deviceID, raw: raw)
        }
        if raw {
            guard !recipient.isEmpty, TaoGroups.isGroupID(recipient) || recipient.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
                throw TaoClientError.invalidFile
            }
        }
        let newKey = SymmetricKey(size: .bits256)
        var uploadedParts: [TaoEncryptedFilePart] = []
        for part in scoped.partReferences {
            try Task.checkCancellation()
            let plaintext: Data = try autoreleasepool {
                guard let ciphertext = scope.files.load(scope: cacheScope, id: part.fileID) else {
                    throw TaoClientError.invalidFile
                }
                return try part.decrypt(ciphertext)
            }
            uploadedParts.append(try await uploadPart(plaintext, key: newKey, recipient: recipient, account: account,
                                                      deviceID: deviceID, raw: raw, cacheScope: cacheScope))
        }
        let ref = TaoEncryptedFileReference(fileID: uploadedParts[0].fileID, key: newKey.withUnsafeBytes { Data($0) }.base64URLString(),
            sha256: uploadedParts[0].sha256, sizeBytes: scoped.sizeBytes, parts: uploadedParts, cacheScope: cacheScope,
            uploadRecipient: recipient)
        try ref.validate()
        return ref
    }

    /// One encrypted file on its way up (`TaoSignedRequests.uploadPart`), kept in this account's cache.
    private func uploadPart(_ plaintext: Data, key: SymmetricKey, recipient: String, account: TaoAccount, deviceID: String,
                            raw: Bool, cacheScope: String) async throws -> TaoEncryptedFilePart {
        let sent = try await requests.uploadPart(plaintext, key: key, recipient: recipient, account: account, deviceID: deviceID, raw: raw)
        try scope.files.store(sent.ciphertext, scope: cacheScope, id: sent.part.fileID)
        return sent.part
    }

    /// `progress` hears the downloaded fraction (0…1) now and then — a video can be large, and its
    /// player shows how far the download has got. It is not called for a file already cached.
    @concurrent
    func fetchEncryptedFile(_ reference: TaoEncryptedFileReference, account: TaoAccount, deviceID: String, pin: Bool = false,
                            progress: (@Sendable (Double) -> Void)? = nil) async throws -> TaoEncryptedFileReference {
        try await fetchEncryptedFileToCache(reference, account: account, deviceID: deviceID, pin: pin, progress: progress)
    }

    /// Downloads and verifies every missing part into `TaoRemoteFileCache` one part at a time,
    /// without assembling the entire decrypted file in RAM (prevents iOS Jetsam OOM on large files).
    @concurrent
    func fetchEncryptedFileToCache(_ reference: TaoEncryptedFileReference, account: TaoAccount, deviceID: String, pin: Bool = false,
                                   progress: (@Sendable (Double) -> Void)? = nil) async throws -> TaoEncryptedFileReference {
        try reference.validate()
        var ref = reference
        let cacheScope = TaoRemoteFileCache.scope(server: serverURL, account: account.accountID)
        ref.cacheScope = cacheScope
        if scope.files.contains(scope: cacheScope, reference: ref) {
            if pin { try scope.files.setPinned(true, scope: cacheScope, reference: ref) }
            return ref
        }
        guard ref.parts != nil else {
            _ = try await fetchPart(ref, account: account, deviceID: deviceID, pin: pin, cacheScope: cacheScope, progress: progress)
            progress?(1)
            return ref
        }
        let total = Double(max(ref.ciphertextBytes, 1))
        var done = 0
        for part in ref.partReferences {
            try Task.checkCancellation()
            let before = done
            let partBytes = part.ciphertextBytes
            let cachedValid: Bool = autoreleasepool {
                guard let ciphertext = scope.files.load(scope: cacheScope, id: part.fileID),
                      (try? part.decrypt(ciphertext)) != nil else { return false }
                return true
            }
            if cachedValid {
                if pin { try scope.files.setPinned(true, scope: cacheScope, id: part.fileID) }
            } else {
                _ = try await fetchPart(part, account: account, deviceID: deviceID, pin: pin, cacheScope: cacheScope,
                    progress: progress.map { report in { @Sendable fraction in report((Double(before) + fraction * Double(partBytes)) / total) } })
            }
            done += partBytes
            progress?(Double(done) / total)
        }
        return ref
    }

    /// The file's plaintext, from the cache or the broker, with the reference scoped to this account's
    /// cache. A download is verified and opened once, and its ciphertext cached; the plaintext comes
    /// back from here rather than being read back from the cache and opened a second time. A file in
    /// parts is fetched part by part: each is checked and opened on its own, a part already cached is
    /// not fetched again — so a download that stopped carries on at the part where it stopped — and
    /// the parts are joined in order.
    @concurrent
    func fetchEncryptedFileData(_ reference: TaoEncryptedFileReference, account: TaoAccount, deviceID: String, pin: Bool = false,
                                progress: (@Sendable (Double) -> Void)? = nil) async throws -> (reference: TaoEncryptedFileReference, data: Data) {
        try reference.validate()
        var ref = reference
        let cacheScope = TaoRemoteFileCache.scope(server: serverURL, account: account.accountID)
        ref.cacheScope = cacheScope
        if let cached = ref.cachedData(in: scope.files) {
            if pin { try scope.files.setPinned(true, scope: cacheScope, reference: ref) }
            return (ref, cached)
        }
        guard ref.parts != nil else {
            let plaintext = try await fetchPart(ref, account: account, deviceID: deviceID, pin: pin, cacheScope: cacheScope, progress: progress)
            progress?(1)
            return (ref, plaintext)
        }
        let total = Double(max(ref.ciphertextBytes, 1))
        var done = 0
        var plaintext = Data()
        // Never the descriptor's whole `size_bytes` up front: it is the sender's word, and
        // up to 500 parts of 64 MiB. One part's worth at most; the rest grows as parts open.
        plaintext.reserveCapacity(min(ref.sizeBytes, TaoEncryptedFileReference.partPlaintextBytes))
        for part in ref.partReferences {
            try Task.checkCancellation()
            let before = done
            let partBytes = part.ciphertextBytes
            if let ciphertext = scope.files.load(scope: cacheScope, id: part.fileID), let bytes = try? part.decrypt(ciphertext) {
                if pin { try scope.files.setPinned(true, scope: cacheScope, id: part.fileID) }
                plaintext.append(bytes)
            } else {
                plaintext.append(try await fetchPart(part, account: account, deviceID: deviceID, pin: pin, cacheScope: cacheScope,
                    progress: progress.map { report in { @Sendable fraction in report((Double(before) + fraction * Double(partBytes)) / total) } }))
            }
            done += partBytes
            progress?(Double(done) / total)
        }
        guard plaintext.count == ref.sizeBytes else { throw TaoClientError.invalidFile }
        return (ref, plaintext)
    }

    /// One encrypted file (a whole one or a part) from the broker, resumed with `Range` when the link
    /// drops, verified, opened and its ciphertext cached.
    private func fetchPart(_ ref: TaoEncryptedFileReference, account: TaoAccount, deviceID: String, pin: Bool, cacheScope: String,
                           progress: (@Sendable (Double) -> Void)?) async throws -> Data {
        let path = "/v1/files/\(ref.fileID)"
        guard let url = URL(string: serverURL + path) else { throw TaoClientError.invalidURL }
        let download = TaoFileDownload(expected: ref.sizeBytes + TaoEncryptedFileReference.overhead, progress: progress)
        var retries = 0
        // A link that dropped just as the last bytes arrived leaves nothing to resume.
        while retries == 0 || download.received < download.expected {
            // Every attempt is signed afresh: the broker refuses a nonce it has seen.
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            for (name, value) in try account.signedHeaders(method: "GET", path: path, body: Data(), deviceID: deviceID, url: url, clock: scope.clock) {
                request.setValue(value, forHTTPHeaderField: name)
            }
            if let range = download.rangeHeader { request.setValue(range, forHTTPHeaderField: "Range") }
            do {
                try await download.attempt(request, session: TaoRemoteFileTransport.session)
                break
            } catch TaoFileDownload.Failure.status {
                throw TaoClientError.server(String(localized: "File is unavailable."))
            } catch TaoFileDownload.Failure.invalid {
                throw TaoClientError.invalidFile
            } catch where TaoFileDownload.isTransient(error) && retries < TaoFileDownload.maxRetries && !Task.isCancelled {
                retries += 1
                try await Task.sleep(for: .milliseconds(500 << (retries - 1)))
            }
        }
        let encrypted = download.data
        let plaintext = try ref.decrypt(encrypted)
        try scope.files.store(encrypted, scope: cacheScope, id: ref.fileID, pinned: pin)
        return plaintext
    }
}

// MARK: - Following the broker's public_url (docs/client.md "The server's address")

/// Step 3 of following a changed `public_url`: the local state keyed by the address moves to the new
/// key before anything uses it — the encrypted-file cache, the account's history archive and the
/// file-vault journals — so nothing downloads again and no history is lost. Each sealed value is
/// opened under its old purpose and sealed again under the new one (the purpose names the scope).
nonisolated enum TaoServerMove {
    static func moveLocalState(from oldServer: String, to newServer: String, accountID: String, deviceID: String,
                               vaultIDs: [String], appSupport: URL, store: TaoLocalStore) {
        let fm = FileManager.default
        let oldScope = TaoRemoteFileCache.scope(server: oldServer, account: accountID)
        let newScope = TaoRemoteFileCache.scope(server: newServer, account: accountID)
        guard oldScope != newScope else { return }

        let cache = appSupport.appendingPathComponent("encrypted-file-cache", isDirectory: true)
        let oldCache = cache.appendingPathComponent(oldScope, isDirectory: true)
        let newCache = cache.appendingPathComponent(newScope, isDirectory: true)
        if fm.fileExists(atPath: oldCache.path), !fm.fileExists(atPath: newCache.path) {
            try? fm.moveItem(at: oldCache, to: newCache)
        }

        let archives = TaoSavedHistoryPartitions(root: appSupport.appendingPathComponent("history-accounts", isDirectory: true), store: store)
        if let parts = try? archives.load(scope: oldScope), (try? archives.load(scope: newScope)) == nil {
            if (try? archives.save(parts, scope: newScope)) != nil { archives.remove(scope: oldScope) }
        }

        let vaultRoot = appSupport.appendingPathComponent("file-vault", isDirectory: true)
        for vault in Set(vaultIDs + ["device-state"]) {
            let old = TaoFileVaultJournal.scope(session: TaoSavedClientSession(accountID: accountID, serverURL: oldServer, deviceID: deviceID), vault: vault)
            let new = TaoFileVaultJournal.scope(session: TaoSavedClientSession(accountID: accountID, serverURL: newServer, deviceID: deviceID), vault: vault)
            for (from, to) in [(old, new), ("device-" + old, "device-" + new)] {
                guard let data = try? TaoFileVaultJournal.readSealed(root: vaultRoot, name: from, store: store),
                      (try? TaoFileVaultJournal.readSealed(root: vaultRoot, name: to, store: store)) == nil,
                      (try? TaoFileVaultJournal.writeSealed(data, root: vaultRoot, name: to, store: store)) != nil else { continue }
                try? fm.removeItem(at: vaultRoot.appendingPathComponent(from + "." + TaoLocalSeal.fileExtension))
            }
        }
    }
}

/// The steps that decide whether a changed `public_url` is followed (docs/client.md "The server's
/// address"): the broker names a valid address other than the stored one; the new address answers
/// `server-info` naming itself; a signed `GET /v1/accounts/{own id}` there answers 200.
nonisolated enum TaoPublicURLFollow {
    enum Decision: Equatable, Sendable {
        /// Nothing to follow: no `public_url`, an invalid one, or the stored address.
        case stay
        /// A new address to check.
        case check(String)
    }

    static func decide(stored: String, publicURL: String?) -> Decision {
        guard let named = publicURL.flatMap(TaoServerAddress.normalized) else { return .stay }
        return TaoServerAddress.same(named, stored) ? .stay : .check(named)
    }

    /// Steps 1 and 2 against the new address; true when it is the same broker and knows the account.
    static func confirm(_ newServer: String, account: TaoAccount, deviceID: String, scope: TaoAppScope) async -> Bool {
        let client = TaoServerClient(serverURL: newServer, scope: scope)
        return await confirm(newServer, serverInfo: { try await client.serverInfo() }, accountKnown: {
            let _: AccountPublicPayload = try await client.signedRequest(
                method: "GET", path: "/v1/accounts/\(account.accountID)", body: Data(), account: account, deviceID: deviceID)
        })
    }

    /// The same two steps over the calls that make them: `server-info` at the new address must name
    /// that address, and the signed account lookup there must answer 200 (not throw).
    static func confirm(_ newServer: String, serverInfo: () async throws -> ServerInfoPayload,
                        accountKnown: () async throws -> Void) async -> Bool {
        guard let info = try? await serverInfo(),
              info.publicURL.flatMap(TaoServerAddress.normalized) == newServer else { return false }
        do {
            try await accountKnown()
            return true
        } catch {
            return false
        }
    }
}
