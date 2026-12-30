//
//  TaoEncryptedFiles.swift
//  TaoS, TaoSiOS, TaoSiOSShare
//
//  A file on the broker (docs/protocol.md "Opaque file transport", "Big files in parts"): its
//  descriptor, the session files travel over, and the upload of one encrypted file. What an app keeps
//  of it — the cache, the downloads — is `TaoRemoteFiles.swift`.
//

import CryptoKit
import Foundation

/// One part of a file that went in parts (docs/protocol.md "Big files in parts"): an ordinary
/// encrypted file of its own. `sizeBytes` counts its ciphertext, as the upload receipt does.
nonisolated struct TaoEncryptedFilePart: Codable, Hashable, Sendable {
    var fileID: String
    var sha256: String
    var sizeBytes: Int
    enum CodingKeys: String, CodingKey {
        case fileID = "file_id", sha256, sizeBytes = "size_bytes"
    }
    var isValid: Bool {
        TaoEnvelopeFileIDs.isFileID(fileID)
            && sha256.utf8.count == 64 && sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && (TaoEncryptedFileReference.overhead...TaoEncryptedFileReference.maxCiphertextBytes).contains(sizeBytes)
    }
}

/// The `blob` of an attachment. A file whose ciphertext fits one upload is one encrypted file; a
/// bigger one has `parts`, each an encrypted file under this one key with its own nonce, and then
/// `fileID` and `sha256` repeat the first part's — for a client from before parts, and as the
/// file's name in local bookkeeping. `sizeBytes` is the whole plaintext either way.
nonisolated struct TaoEncryptedFileReference: Codable, Hashable, Sendable {
    var fileID: String
    var key: String
    var sha256: String
    var sizeBytes: Int
    var parts: [TaoEncryptedFilePart]? = nil
    // Local routing only, never encoded inside an outgoing reference.
    var cacheScope: String? = nil
    var uploadRecipient: String? = nil
    enum CodingKeys: String, CodingKey {
        case fileID = "file_id", key = "key_b64", sha256, sizeBytes = "size_bytes", parts
    }
    /// The broker's largest encrypted file, and so the largest part.
    static let maxCiphertextBytes = 64 * 1024 * 1024
    /// AES-GCM's nonce and tag around every encrypted file.
    static let overhead = 28
    /// The plaintext of one encrypted file at most, and of every part but the last.
    static let partPlaintextBytes = maxCiphertextBytes - overhead
    /// docs/protocol.md "Big files in parts": a file has at most 500 parts (the most one message
    /// deletion can name), about 31.25 GiB. A descriptor with more is invalid.
    static let maxParts = 500
    /// The largest plaintext a file may have, and so the largest a sender writes.
    static let maxPlaintextBytes = maxParts * partPlaintextBytes

    func validate() throws {
        guard TaoEnvelopeFileIDs.isFileID(fileID),
              sha256.utf8.count == 64, sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              sizeBytes >= 0,
              (43...44).contains(key.utf8.count), try Data(base64URL: key).count == 32 else { throw TaoClientError.invalidFile }
        guard let parts else {
            guard sizeBytes <= Self.partPlaintextBytes else { throw TaoClientError.invalidFile }
            return
        }
        // Checked before anything walks the list: the count, then the size it can stand for.
        guard parts.count <= Self.maxParts, sizeBytes <= parts.count * Self.partPlaintextBytes else {
            throw TaoClientError.invalidFile
        }
        guard let first = parts.first, first.fileID == fileID, first.sha256 == sha256,
              parts.allSatisfy(\.isValid), Set(parts.map(\.fileID)).count == parts.count,
              parts.reduce(0, { $0 + $1.sizeBytes - Self.overhead }) == sizeBytes else { throw TaoClientError.invalidFile }
    }
    /// Every encrypted file this reference stands for: its parts in order, or its one file.
    var fileIDs: [String] { parts.map { $0.map(\.fileID) } ?? [fileID] }
    /// All its ciphertext on the broker, parts together.
    var ciphertextBytes: Int { parts.map { $0.reduce(0) { $0 + $1.sizeBytes } } ?? sizeBytes + Self.overhead }
    /// Each part as the one-file reference it is (the file's key, the part's id, digest and
    /// plaintext length); a file that is not in parts is its own only part.
    var partReferences: [TaoEncryptedFileReference] {
        guard let parts else { return [self] }
        return parts.map {
            TaoEncryptedFileReference(fileID: $0.fileID, key: key, sha256: $0.sha256, sizeBytes: $0.sizeBytes - Self.overhead,
                                      cacheScope: cacheScope, uploadRecipient: uploadRecipient)
        }
    }
    /// The lowercase hex SHA-256 the broker records for a ciphertext.
    static func digest(_ ciphertext: Data) -> String {
        SHA256.hash(data: ciphertext).map { String(format: "%02x", $0) }.joined()
    }
    /// Opens one encrypted file — a whole one, or one of `partReferences`.
    func decrypt(_ ciphertext: Data) throws -> Data {
        try validate()
        guard parts == nil, ciphertext.count == sizeBytes + Self.overhead, Self.digest(ciphertext) == sha256 else { throw TaoClientError.invalidFile }
        let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: ciphertext), using: SymmetricKey(data: Data(base64URL: key)))
        guard bytes.count == sizeBytes else { throw TaoClientError.invalidFile }
        return bytes
    }
}

extension TaoEncryptedFileReference {
    /// The parts decide: a reader takes their first `file_id` and `sha256` whatever the top says.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        sizeBytes = try container.decode(Int.self, forKey: .sizeBytes)
        parts = try container.decodeIfPresent([TaoEncryptedFilePart].self, forKey: .parts)
        if let first = parts?.first {
            fileID = first.fileID
            sha256 = first.sha256
        } else {
            fileID = try container.decode(String.self, forKey: .fileID)
            sha256 = try container.decode(String.self, forKey: .sha256)
        }
    }
}

/// File capabilities and signatures must never follow a redirect to another endpoint/origin.
nonisolated final class TaoRemoteFileTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    /// `timeoutIntervalForRequest` is an idle timeout: a transfer fails only when no bytes move for
    /// 60 s, so 64 MiB over a slow link may take as long as it needs (docs/client.md "File transfer").
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60
        return URLSession(configuration: config, delegate: TaoRemoteFileTransport(), delegateQueue: nil)
    }()
    /// The broker takes the ciphertext itself as the body (`POST /v1/files/raw/{recipient}`).
    static let rawUploadCapability = "raw-file-upload"
    static func boundedUploadBody<S: AsyncSequence>(_ bytes: S, response: URLResponse, limit: Int = 64 * 1024) async throws -> Data where S.Element == UInt8 {
        guard let http = response as? HTTPURLResponse,
              response.expectedContentLength < 0 || response.expectedContentLength <= limit else { throw TaoClientError.invalidResponse }
        if (200..<300).contains(http.statusCode) {
            guard http.value(forHTTPHeaderField: "Content-Type")?.split(separator: ";").first?.lowercased() == "application/json" else { throw TaoClientError.invalidResponse }
        }
        // A receipt or an error of at most `limit` bytes, never the file itself.
        var body = Data()
        for try await byte in bytes {
            guard body.count < limit else { throw TaoClientError.invalidResponse }
            body.append(byte)
        }
        return body
    }
    static func uploadResponse(for request: URLRequest, limit: Int = 64 * 1024) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        return (try await boundedUploadBody(bytes, response: response, limit: limit), response)
    }
    /// The upload routes that go through this session: the JSON body and the raw one.
    static func isUploadPath(_ path: String) -> Bool {
        path == "/v1/files" || path.hasPrefix("/v1/files/raw/")
    }
    /// Whether a transfer that failed is worth another attempt: the link dropped or stalled, not the
    /// broker refusing or the bytes being wrong.
    static func isTransient(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.networkConnectionLost, .timedOut, .notConnectedToInternet, .cannotConnectToHost,
                .dataNotAllowed, .cannotLoadFromNetwork].contains(error.code)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private nonisolated struct TaoFileUpload: Encodable {
    /// One of the two: a recipient account, or `chat_id: "we"` for a We file (docs/protocol.md
    /// "Opaque file transport").
    var recipient_account_id: String?
    var chat_id: String?
    var ciphertext: String
}
private nonisolated struct TaoFileUploadResult: Decodable {
    var file_id: String
    var sha256: String
    var size_bytes: Int
}

nonisolated extension TaoSignedRequests {
    /// Seals one encrypted file (a whole small file, or one part) under `key` with a fresh nonce,
    /// uploads it — again, as a freshly signed request, when the link drops — and checks the receipt.
    /// `raw`: the broker lists `TaoRemoteFileTransport.rawUploadCapability`.
    @concurrent
    func uploadPart(_ plaintext: Data, key: SymmetricKey, recipient: String, account: TaoAccount, deviceID: String,
                    raw: Bool) async throws -> (part: TaoEncryptedFilePart, ciphertext: Data) {
        guard plaintext.count <= TaoEncryptedFileReference.partPlaintextBytes else { throw TaoClientError.invalidFile }
        let encrypted = try autoreleasepool { try AES.GCM.seal(plaintext, using: key).combined! }
        var retries = 0
        var receipt: TaoFileUploadResult?
        while receipt == nil {
            do {
                let answer: TaoFileUploadResult
                if raw {
                    answer = try await signedRequest(method: "POST", path: "/v1/files/raw/" + recipient, body: encrypted,
                                                     account: account, deviceID: deviceID, contentType: "application/octet-stream")
                } else {
                    let isChat = recipient == TaoWe.chatID || TaoGroups.isGroupID(recipient)
                    let upload = TaoFileUpload(recipient_account_id: isChat ? nil : recipient, chat_id: isChat ? recipient : nil,
                                               ciphertext: encrypted.base64URLString())
                    answer = try await signedJSON(method: "POST", path: "/v1/files", payload: upload, account: account, deviceID: deviceID)
                }
                receipt = answer
            } catch where TaoRemoteFileTransport.isTransient(error) && retries < Self.maxUploadRetries && !Task.isCancelled {
                retries += 1
                try await Task.sleep(for: .milliseconds(500 << (retries - 1)))
            }
        }
        guard let result = receipt else { throw TaoClientError.invalidResponse }
        // The receipt must describe exactly the bytes sent.
        let part = TaoEncryptedFilePart(fileID: result.file_id, sha256: result.sha256, sizeBytes: result.size_bytes)
        guard part.isValid, result.size_bytes == encrypted.count, TaoEncryptedFileReference.digest(encrypted) == result.sha256 else {
            throw TaoClientError.invalidResponse
        }
        return (part, encrypted)
    }

    static let maxUploadRetries = 3
}

/// What a message to Saved Messages carries.
nonisolated enum TaoSavedMessagesWire {
    static func plaintext(_ data: Data, ownAccountID: String) throws -> Data {
        var object = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [
            "version": "v1", "kind": "tao-silence-message", "text": String(decoding: data, as: UTF8.self)
        ]
        object["sync_recipient_account_id"] = ownAccountID
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}
