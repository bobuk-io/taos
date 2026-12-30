// Native Swift transport against a disposable loopback broker. Never uses a user's model/keychain.
import CryptoKit
import Foundation
@testable import TaoS

private struct SmokeManifest: Codable {
    var account: RawKeyExport
    var accountID: String
    var readerDeviceID: String
    var reference: TaoEncryptedFileReference
    var expected: Data
    /// A 200 MiB file that went in parts, pinned, and the SHA-256 of its plaintext.
    var partsReference: TaoEncryptedFileReference
    var partsDigest: String
}

@main struct SavedTransportSmoke {
    static func main() async throws {
        let url = CommandLine.arguments[1], manifestURL = URL(fileURLWithPath: CommandLine.arguments[2])
        precondition(URL(string: url)?.host == "127.0.0.1", "Fixture may only contact its own loopback broker")
        // Optional: a loopback proxy that cuts the first whole-file response short.
        let proxy = CommandLine.arguments.count > 4 ? CommandLine.arguments[3] : nil
        precondition(proxy.map { URL(string: $0)?.host == "127.0.0.1" } ?? true, "The proxy must be loopback too")
        // The fixture's own home, so the second run finds what the first one pinned; keys in memory.
        let space = TaoAppScope(places: TaoAccountPlaces(applicationSupport: TaoLocalStoreLayout.applicationSupportRoot, appGroup: nil,
                                                         defaults: nil, sharedDefaults: nil, keys: TaoMemoryKeyStore(), isHermetic: false))
        let client = TaoServerClient(serverURL: url, scope: space)
        if CommandLine.arguments.last == "offline" {
            let manifest = try JSONDecoder().decode(SmokeManifest.self, from: Data(contentsOf: manifestURL))
            let account = try TaoAccount.importRaw(manifest.account)
            let ref = try await client.fetchEncryptedFile(manifest.reference, account: account, deviceID: manifest.readerDeviceID)
            precondition(ref.cachedData(in: space.files) == manifest.expected, "Pinned file must open with the broker stopped")
            let parts = try await client.fetchEncryptedFileData(manifest.partsReference, account: account, deviceID: manifest.readerDeviceID)
            precondition(TaoEncryptedFileReference.digest(parts.data) == manifest.partsDigest, "A pinned file in parts must open offline")
            print("Native pinned offline open passed (a file in parts too)")
            return
        }
        let account = TaoAccount.generate()
        let writer = UUID().uuidString, reader = UUID().uuidString
        let info = try await client.serverInfo()
        precondition(info.capabilities?.contains("saved-messages") == true && info.capabilities?.contains("encrypted-files") == true)
        try await register(account, name: "Disposable Saved fixture", at: url)
        for device in [writer, reader] {
            let _: DeviceResponsePayload = try await client.signedJSON(method: "POST", path: "/v1/devices",
                payload: DeviceRegistrationRequest(deviceID: device, label: "Saved fixture"), account: account, deviceID: device)
        }
        let expected = Data("native private file fixture".utf8)
        let reference = try await client.uploadEncryptedFile(expected, recipient: account.accountID, account: account, deviceID: writer)
        let blob = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reference))
        let payload = try JSONSerialization.data(withJSONObject: ["version": "v1", "kind": "tao-silence-message", "text": "Saved native note", "client_message_id": UUID().uuidString,
            "sync_recipient_account_id": account.accountID, "attachments": [["kind": "file", "filename": "fixture-private.txt", "mime_type": "text/plain", "data": "", "blob": blob]]])
        let envelope = try account.messageEnvelope(senderDeviceID: writer, recipientAccountID: account.accountID,
            recipientEncryptionPublicKey: account.encryptionPublicKey, plaintext: payload, pushBehavior: "suppress", clock: space.clock)
        let sent: SendMessageResponsePayload = try await client.signedJSON(method: "POST", path: "/v1/saved-messages", payload: envelope, account: account, deviceID: writer)
        precondition(sent.deliveredDeviceIDs == [reader] && (sent.serverSequence ?? 0) > 0)
        // A low ordinary-history cap must not prune the Saved envelope.
        for index in 0..<3 {
            let copy = try account.messageEnvelope(senderDeviceID: writer, recipientAccountID: account.accountID,
                recipientEncryptionPublicKey: account.encryptionPublicKey, plaintext: Data("ordinary \(index)".utf8), pushBehavior: "suppress", clock: space.clock)
            let _: SendMessageResponsePayload = try await client.signedJSON(method: "POST", path: "/v1/messages", payload: copy, account: account, deviceID: writer)
        }
        let history: HistoryResponsePayload = try await client.signedRequest(method: "GET", path: "/v1/history/\(reader)", body: Data(), account: account, deviceID: reader, query: "?limit=100")
        precondition(history.messages.contains { $0.messageID == sent.messageID }, "Saved must survive ordinary retention")
        let inbox: InboxResponsePayload = try await client.signedRequest(method: "GET", path: "/v1/inbox/\(reader)", body: Data(), account: account, deviceID: reader)
        guard let delivery = inbox.messages.first(where: { $0.envelope.messageID == sent.messageID }) else { throw TaoClientError.invalidResponse }
        let decoded = try account.decrypt(envelope: delivery.envelope)
        let decodedObject = try JSONSerialization.jsonObject(with: decoded) as! [String: Any]
        precondition(decodedObject["text"] as? String == "Saved native note")
        let _: AckResponsePayload = try await client.signedJSON(method: "POST", path: "/v1/inbox/\(reader)/ack", payload: AckRequestPayload(messageIDs: [sent.messageID]), account: account, deviceID: reader)
        // This is a dedicated process with an isolated CFFIXED_USER_HOME. Remove the writer's test
        // ciphertext cache to force a real signed reader GET rather than accidentally testing a hit.
        let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]!
        let cache = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TaoS/encrypted-file-cache")
            .appendingPathComponent(TaoRemoteFileCache.scope(server: url, account: account.accountID))
        let isolatedHome = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        precondition(cache.resolvingSymlinksInPath().path.hasPrefix(isolatedHome + "/"), "Never remove a real user's cache")
        try FileManager.default.removeItem(at: cache)
        let fetched = try await client.fetchEncryptedFile(reference, account: account, deviceID: reader, pin: true)
        precondition(fetched.cachedData(in: space.files) == expected)
        try space.files.setPolicy(TaoFileCachePolicy(maxAgeDays: 1, maxBytes: 1), scope: fetched.cacheScope!)
        precondition(fetched.cachedData(in: space.files) == expected, "Pinned bytes must be exempt from a one-byte budget")
        let empty = try await client.uploadEncryptedFile(Data(), recipient: account.accountID, account: account, deviceID: writer)
        let emptyFetched = try await client.fetchEncryptedFile(empty, account: account, deviceID: reader, pin: true)
        precondition(emptyFetched.cachedData(in: space.files)?.isEmpty == true)
        // A file of real size (docs/client.md "File transfer"): the ciphertext goes up as the raw body,
        // and comes down in chunks off the main actor — the old byte-at-a-time loop on the main actor
        // managed about 0.1 MB/s, so 24 MiB would take minutes.
        precondition(info.capabilities?.contains(TaoRemoteFileTransport.rawUploadCapability) == true, "The broker takes raw uploads")
        let large = try AES.GCM.seal(Data(count: 24 << 20), using: SymmetricKey(size: .bits256)).ciphertext
        let largeReference = try await client.uploadEncryptedFile(large, recipient: account.accountID, account: account,
                                                                  deviceID: writer, raw: true)
        space.files.remove(scope: largeReference.cacheScope!, id: largeReference.fileID)
        let started = Date()
        let largeFetched = try await client.fetchEncryptedFileData(largeReference, account: account, deviceID: reader)
        let seconds = Date().timeIntervalSince(started)
        precondition(largeFetched.data == large, "The large file must come back as it went up")
        let rate = Double(large.count) / seconds / 1_048_576
        print(String(format: "Native 24 MiB raw upload + chunked download: %.2f s down, %.0f MiB/s", seconds, rate))
        precondition(rate > 8, "A loopback download of 24 MiB must not crawl")
        if let proxy {
            // Another server URL, so another cache scope: this is a real download, cut and resumed.
            let resumed = try await TaoServerClient(serverURL: proxy, scope: space).fetchEncryptedFileData(largeReference, account: account,
                                                                                               deviceID: reader)
            precondition(resumed.data == large, "A download that broke off must resume to the same bytes")
            print("Native download resumed with Range after the proxy cut it")
        }
        // A file bigger than one upload goes in parts (docs/protocol.md "Big files in parts"): 200 MiB
        // is three parts of 64 MiB of ciphertext and a fourth with the rest, each a raw upload.
        try space.files.setPolicy(TaoFileCachePolicy(), scope: fetched.cacheScope!)
        let huge = try AES.GCM.seal(Data(count: 200 << 20), using: SymmetricKey(size: .bits256)).ciphertext
        let hugeDigest = TaoEncryptedFileReference.digest(huge)
        let uploadStarted = Date()
        let hugeReference = try await client.uploadEncryptedFile(huge, recipient: account.accountID, account: account,
                                                                 deviceID: writer, raw: true)
        let full = 64 << 20
        precondition(hugeReference.parts?.map(\.sizeBytes) == [full, full, full, huge.count - 3 * (full - 28) + 28],
                     "200 MiB goes as three full parts and the rest")
        precondition(hugeReference.fileID == hugeReference.parts?.first?.fileID && hugeReference.sizeBytes == huge.count)
        print(String(format: "Native 200 MiB upload in %d parts: %.2f s", hugeReference.parts!.count, Date().timeIntervalSince(uploadStarted)))
        // A download that stops half way keeps the parts it has, and the next one carries on from there.
        space.files.remove(scope: hugeReference.cacheScope!, reference: hugeReference)
        let halfway = Task {
            try await client.fetchEncryptedFileData(hugeReference, account: account, deviceID: reader) { fraction in
                if fraction > 0.6 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        _ = try? await halfway.value
        let partIDs = hugeReference.parts!.map(\.fileID)
        let scope = hugeReference.cacheScope!
        precondition(space.files.load(scope: scope, id: partIDs[0]) != nil
                     && space.files.load(scope: scope, id: partIDs[1]) != nil, "The parts already fetched stay cached")
        precondition(!space.files.contains(scope: scope, reference: hugeReference), "The stopped download did not finish")
        let downloadStarted = Date()
        let hugeFetched = try await client.fetchEncryptedFileData(hugeReference, account: account, deviceID: reader, pin: true)
        precondition(hugeFetched.data == huge, "The file in parts must come back as it went up")
        precondition(space.files.isPinned(scope: scope, reference: hugeReference), "Every part is pinned")
        print(String(format: "Native 200 MiB download in parts (resumed after a stop): %.2f s", Date().timeIntervalSince(downloadStarted)))
        // A descriptor in a message decodes back to the same reference.
        let wire = try JSONDecoder().decode(TaoEncryptedFileReference.self, from: JSONEncoder().encode(hugeReference))
        precondition(wire.parts == hugeReference.parts && wire.fileID == hugeReference.fileID)
        let manifest = SmokeManifest(account: account.rawExport(), accountID: account.accountID, readerDeviceID: reader, reference: fetched,
                                     expected: expected, partsReference: hugeFetched.reference, partsDigest: hugeDigest)
        try JSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)
        print("Native registration/Saved fanout/history/ack/lazy GET/empty-file/pin flow passed")
    }

    /// A TaoS broker registers nobody uninvited; the fixture's own broker takes its disposable operator token.
    private static func register(_ account: TaoAccount, name: String, at url: String) async throws {
        var request = URLRequest(url: URL(string: url + "/v1/accounts")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(account.registration(displayName: name))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(ProcessInfo.processInfo.environment["FIXTURE_ADMIN_TOKEN"], forHTTPHeaderField: "x-tao-admin-token")
        let (data, response) = try await URLSession.shared.data(for: request)
        precondition((response as? HTTPURLResponse)?.statusCode == 200, "registration: \(String(decoding: data, as: UTF8.self))")
    }
}
