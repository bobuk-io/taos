//
//  TaoSecurityBlockTests.swift
//  TaoSTests
//
//  The Apple half of the security block and "any domain" (Apple tests):
//  the transfer payload's server_url (shared vector), the server's address and following public_url,
//  the notification text table and the extension's checks, the message key (shared vector), remote
//  wipe's order and marker, blocking and reporting, and frozen accounts. Pure functions, temporary folders and a
//  hermetic `TaoClientModel()`; nothing reaches a server or the real Keychain.
//

import CryptoKit
import Foundation
import Testing
@testable import TaoS

private struct Vectors: Decodable {
    struct Party: Decodable {
        let accountID: String
        let signingPublicKey: String
        enum CodingKeys: String, CodingKey { case accountID = "account_id", signingPublicKey = "signing_public_key" }
    }
    struct TransferCase: Decodable {
        let payload: String
        let serverURL: String?
        let accountID: String?
        let error: String?
        enum CodingKeys: String, CodingKey {
            case payload, error
            case serverURL = "server_url"
            case accountID = "account_id"
        }
    }
    struct Transfer: Decodable {
        let checkAt: Int
        let valid: [TransferCase]
        let invalid: [TransferCase]
        enum CodingKeys: String, CodingKey { case checkAt = "check_at", valid, invalid }
    }
    struct MessageKey: Decodable {
        let envelope: MessageEnvelopePayload
        let messageKey: String
        let recipientEncryptionPrivateKey: String
        let text: String
        enum CodingKeys: String, CodingKey {
            case envelope, text
            case messageKey = "message_key"
            case recipientEncryptionPrivateKey = "recipient_encryption_private_key"
        }
    }
    let alice: Party
    let transferPayload: Transfer
    let messageKey: MessageKey

    enum CodingKeys: String, CodingKey {
        case alice
        case transferPayload = "transfer_payload"
        case messageKey = "message_key"
    }

    static func load() throws -> Vectors {
        try JSONDecoder().decode(Vectors.self, from: Data(TaoEnvelopeVectors.json.utf8))
    }
}

/// Bob of the vectors, who can decrypt what Alice sealed to him (his signing key is not in the
/// vectors and not needed for that).
private func bob(_ vectors: Vectors) throws -> TaoAccount {
    TaoAccount(
        signingKey: Curve25519.Signing.PrivateKey(),
        encryptionKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64URL: vectors.messageKey.recipientEncryptionPrivateKey))
    )
}

// MARK: - The transfer payload (docs/protocol.md "Account Transfer QR")

struct TaoTransferPayloadTests {
    @Test func theSharedVectorMovesTheAccountWithItsServer() throws {
        let vectors = try Vectors.load().transferPayload
        let now = Date(timeIntervalSince1970: TimeInterval(vectors.checkAt))
        #expect(!vectors.valid.isEmpty)
        for vector in vectors.valid {
            let moved = try TaoAccount.importTransferPayload(vector.payload, now: now)
            #expect(moved.account.accountID == vector.accountID)
            #expect(moved.serverURL == vector.serverURL)
        }
    }

    @Test func aPayloadWithoutAUsableServerIsRefused() throws {
        let vectors = try Vectors.load().transferPayload
        let now = Date(timeIntervalSince1970: TimeInterval(vectors.checkAt))
        #expect(vectors.invalid.count == 3, "without the field, with a path, http on a host that is not local")
        for vector in vectors.invalid {
            #expect(vector.error == "no_server_url")
            #expect {
                try TaoAccount.importTransferPayload(vector.payload, now: now)
            } throws: { error in
                if case TaoClientError.transferNoServer = error { return true }
                return false
            }
        }
    }

    @Test func theQRCarriesThisDevicesServerNormalized() throws {
        let account = TaoAccount.generate()
        let now = Date()
        let link = try account.transferQRPayload(deviceID: "d", label: "Mac", serverURL: "HTTPS://Chat.Example.org:443/", now: now)
        let moved = try TaoAccount.importTransferPayload(String(link.dropFirst("taos://transfer-account?payload=".count)), now: now)
        #expect(moved.serverURL == "https://chat.example.org")
        // No server, no QR: the importer could not know where the account lives.
        #expect(throws: TaoClientError.self) {
            _ = try account.transferQRPayload(deviceID: "d", label: "Mac", serverURL: "", now: now)
        }
    }
}

// MARK: - The server's address (docs/client.md "The server's address")

struct TaoServerAddressTests {
    @Test func anAddressIsAnHTTPSOriginNormalized() {
        #expect(TaoServerAddress.normalized("https://Chat.Example.ORG/") == "https://chat.example.org")
        #expect(TaoServerAddress.normalized("https://chat.example.org:443") == "https://chat.example.org")
        #expect(TaoServerAddress.normalized(" https://chat.example.org:8443 ") == "https://chat.example.org:8443")
        #expect(TaoServerAddress.normalized("http://localhost:8080") == "http://localhost:8080")
        #expect(TaoServerAddress.normalized("http://127.0.0.1") == "http://127.0.0.1")
        #expect(TaoServerAddress.normalized("http://[::1]:8080") == "http://[::1]:8080")
        // Only https off this machine, and nothing but an origin.
        #expect(TaoServerAddress.normalized("http://chat.example.org") == nil)
        #expect(TaoServerAddress.normalized("https://chat.example.org/taos") == nil)
        #expect(TaoServerAddress.normalized("https://chat.example.org/?a=1") == nil)
        #expect(TaoServerAddress.normalized("https://user:pw@chat.example.org") == nil)
        #expect(TaoServerAddress.normalized("ftp://chat.example.org") == nil)
        #expect(TaoServerAddress.normalized("") == nil)
        #expect(TaoServerAddress.same("https://CHAT.example.org/", "https://chat.example.org:443"))
        #expect(!TaoServerAddress.same("https://a.example", "https://b.example"))
    }

    @Test func aLinkToAServerInTheClearIsSaidSo() {
        let code = "7Gx2kQ9mPz4LwT1vRb8N"
        #expect(TaoInviteLink.namesRefusedServer("http://chat.example.org/invite/\(code)"))
        #expect(TaoInviteLink.namesRefusedServer("taos://invite?server=http%3A%2F%2Fchat.example.org&code=\(code)"))
        #expect(!TaoInviteLink.namesRefusedServer("https://chat.example.org/invite/\(code)"))
        #expect(!TaoInviteLink.namesRefusedServer(code))
    }

    @Test func aBareCodeNeedsAServerAlreadySet() async {
        await #expect(throws: TaoInviteProblem.needLink) {
            _ = try await TaoInviteLink.check("7Gx2kQ9mPz4LwT1vRb8N", currentServer: "", canChangeServer: true) { _, _ in
                TaoInviteLookupPayload(valid: true)
            }
        }
        await #expect(throws: TaoInviteProblem.httpsOnly) {
            _ = try await TaoInviteLink.check("http://chat.example.org/invite/7Gx2kQ9mPz4LwT1vRb8N", currentServer: "", canChangeServer: true) { _, _ in
                TaoInviteLookupPayload(valid: true)
            }
        }
        let accepted = try? await TaoInviteLink.check("https://chat.example.org/invite/7Gx2kQ9mPz4LwT1vRb8N", currentServer: "", canChangeServer: true) { _, _ in
            TaoInviteLookupPayload(valid: true)
        }
        #expect(accepted?.serverURL == "https://chat.example.org")
    }

    @Test func onlyAValidNewPublicURLIsChecked() {
        #expect(TaoPublicURLFollow.decide(stored: "https://old.example", publicURL: nil) == .stay)
        #expect(TaoPublicURLFollow.decide(stored: "https://old.example", publicURL: "https://OLD.example/") == .stay)
        #expect(TaoPublicURLFollow.decide(stored: "https://old.example", publicURL: "http://new.example") == .stay)
        #expect(TaoPublicURLFollow.decide(stored: "https://old.example", publicURL: "https://New.example") == .check("https://new.example"))
    }

    private func info(publicURL: String?) -> ServerInfoPayload {
        ServerInfoPayload(
            name: "t", version: "1", protocolVersion: "v1", serverTime: 0,
            stats: ServerStatsPayload(accountCount: 0, deviceCount: 0, activeDeviceCount: 0, pushTokenCount: 0, subscriptionCount: 0,
                                      requestedSubscriptionCount: 0, acceptedSubscriptionCount: 0, revokedSubscriptionCount: 0,
                                      messageCount: 0, pendingDeliveryCount: 0, contactBundleCount: 0, onlineAccountCount: 0, onlineDeviceCount: 0),
            publicURL: publicURL
        )
    }

    @Test func theNewAddressIsFollowedOnlyWhenItIsTheSameBrokerAndKnowsTheAccount() async {
        let next = "https://new.example"
        // Step 1 fails: no answer, or another public_url.
        #expect(await !TaoPublicURLFollow.confirm(next, serverInfo: { throw URLError(.cannotConnectToHost) }, accountKnown: {}))
        #expect(await !TaoPublicURLFollow.confirm(next, serverInfo: { info(publicURL: "https://other.example") }, accountKnown: {}))
        // Step 2 fails: the signed lookup does not answer 200.
        #expect(await !TaoPublicURLFollow.confirm(next, serverInfo: { info(publicURL: next) }, accountKnown: { throw TaoClientError.server("account not found") }))
        #expect(await TaoPublicURLFollow.confirm(next, serverInfo: { info(publicURL: next + "/") }, accountKnown: {}))
    }

    @Test func theLocalStateKeyedByTheAddressMoves() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = "https://old.example", new = "https://new.example", account = "acct", device = "dev"
        let oldScope = TaoRemoteFileCache.scope(server: old, account: account)
        let newScope = TaoRemoteFileCache.scope(server: new, account: account)
        // The encrypted-file cache, the history archive and a file-vault journal under the old key.
        let cache = root.appendingPathComponent("encrypted-file-cache/\(oldScope)", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: cache.appendingPathComponent("index.json"))
        let archives = TaoSavedHistoryPartitions(root: root.appendingPathComponent("history-accounts", isDirectory: true))
        try archives.save(["snapshot": Data("history".utf8)], scope: oldScope)
        let vaultRoot = root.appendingPathComponent("file-vault", isDirectory: true)
        let oldVault = TaoFileVaultJournal.scope(session: TaoSavedClientSession(accountID: account, serverURL: old, deviceID: device), vault: "vault")
        let newVault = TaoFileVaultJournal.scope(session: TaoSavedClientSession(accountID: account, serverURL: new, deviceID: device), vault: "vault")
        try TaoFileVaultJournal.writeSealed(Data("journal".utf8), root: vaultRoot, name: oldVault, store: TaoTest.scope.store)

        TaoServerMove.moveLocalState(from: old, to: new, accountID: account, deviceID: device, vaultIDs: ["vault"], appSupport: root, store: TaoTest.scope.store)

        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("encrypted-file-cache/\(newScope)/index.json").path))
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        #expect(try archives.load(scope: newScope)?["snapshot"] == Data("history".utf8))
        #expect(try archives.load(scope: oldScope) == nil)
        #expect(try TaoFileVaultJournal.readSealed(root: vaultRoot, name: newVault, store: TaoTest.scope.store) == Data("journal".utf8))
        #expect(try TaoFileVaultJournal.readSealed(root: vaultRoot, name: oldVault, store: TaoTest.scope.store) == nil)
    }

    @Test func theServerInfoCarriesPublicURL() throws {
        let decoded = try JSONDecoder().decode(ServerInfoPayload.self, from: JSON.data(info(publicURL: "https://chat.example.org")))
        #expect(decoded.publicURL == "https://chat.example.org")
    }
}

// MARK: - Notification text (docs/client.md "Notification text comes from the device")

struct TaoNotificationContentTests {
    private func body(_ object: [String: Any]) throws -> String? {
        TaoNotificationText.body(for: try JSONSerialization.data(withJSONObject: object))
    }

    @Test func theTableWritesTheBody() throws {
        let message: [String: Any] = ["version": "v1", "kind": "tao-silence-message"]
        #expect(try body(message.merging(["text": "**Hi**  there\n_you_"]) { $1 }) == "Hi there you")
        #expect(try body(message.merging(["text": "Pick one :::[Yes](yes)[No](no)"]) { $1 }) == "Pick one")
        let long = String(repeating: "a", count: 300)
        let compact = try #require(try body(message.merging(["text": long]) { $1 }))
        #expect(compact.count == 180 && compact.hasSuffix("..."))
        #expect(try body(message.merging(["text": "", "contact": ["account_id": "x", "display_name": "Wika"]]) { $1 }) == "Contact: Wika")
        #expect(try body(message.merging(["text": "📍 52.5, 13.4", "location": ["latitude": 52.5, "longitude": 13.4]]) { $1 }) == "📍 Location")
        #expect(try body(message.merging(["location": ["latitude": 1, "longitude": 2, "title": "Home"]]) { $1 }) == "📍 Home")
        #expect(try body(message.merging(["attachments": [["kind": "image"]]]) { $1 }) == "Photo")
        #expect(try body(message.merging(["attachments": [["kind": "audio"]]]) { $1 }) == "Voice message")
        #expect(try body(message.merging(["attachments": [["kind": "video"]]]) { $1 }) == "Video")
        #expect(try body(message.merging(["attachments": [["kind": "file", "mime_type": "application/pdf"]]]) { $1 }) == "File")
        #expect(try body(message.merging(["text": "📞 Missed call", "call": ["outcome": "missed"]]) { $1 }) == "Missed call")
        #expect(try body(["version": "v1", "kind": "tao-silence-secret-response", "text": "hunter2"]) == "Secret received")
        #expect(TaoNotificationText.body(for: Data("plain legacy text".utf8)) == "plain legacy text")
        // Anything else is the last row: the caller says "New message".
        #expect(try body(["version": "v1", "kind": "tao-silence-reaction"]) == nil)
        #expect(try body(message) == nil)
        #expect(TaoNotificationText.body(for: Data("{broken".utf8)) == nil)
    }

    @Test func aMessageThatFailsItsCheckShowsNoText() throws {
        let vectors = try Vectors.load()
        let sender = TaoAccount.generate(), recipient = TaoAccount.generate()
        let plaintext = try JSONSerialization.data(withJSONObject: [
            "version": "v1", "kind": "tao-silence-message", "text": vectors.messageKey.text,
        ])
        let envelope = try sender.messageEnvelope(senderDeviceID: "alice-phone", recipientAccountID: recipient.accountID,
                                                  recipientEncryptionPublicKey: recipient.encryptionPublicKey, plaintext: plaintext)
        // Verified under the sender's key, it is the pushed message and decrypts.
        #expect(TaoNotificationText.body(of: envelope, pushedMessageID: envelope.messageID,
                                         signingPublicKey: sender.signingPublicKey, account: recipient) == vectors.messageKey.text)
        // Another message than the push named, no key, the wrong key, a changed field: no text.
        #expect(TaoNotificationText.body(of: envelope, pushedMessageID: "another", signingPublicKey: sender.signingPublicKey, account: recipient) == nil)
        #expect(TaoNotificationText.body(of: envelope, pushedMessageID: envelope.messageID, signingPublicKey: nil, account: recipient) == nil)
        #expect(TaoNotificationText.body(of: envelope, pushedMessageID: envelope.messageID,
                                         signingPublicKey: TaoAccount.generate().signingPublicKey, account: recipient) == nil)
        var forged = envelope
        forged.sentAt += 1
        #expect(TaoNotificationText.body(of: forged, pushedMessageID: envelope.messageID, signingPublicKey: sender.signingPublicKey, account: recipient) == nil)
        // docs/protocol.md "Envelope v1, read only": a push is live, so a v1 envelope shows nothing,
        // genuine and from before the flag day as it is.
        let legacy = vectors.messageKey.envelope
        #expect(TaoNotificationText.body(of: legacy, pushedMessageID: legacy.messageID,
                                         signingPublicKey: vectors.alice.signingPublicKey, account: try bob(vectors)) == nil)
        #expect(TaoNotificationText.envelopeByteLimit == 4 * 1024 * 1024)
        #expect(TaoNotificationText.inlineImageByteLimit == 2 * 1024 * 1024)
    }

    @Test func envelopesCarryFileIDsAndNoPreview() throws {
        let me = TaoAccount.generate(), peer = TaoAccount.generate()
        let fileID = String(repeating: "ab", count: 16)
        let plaintext = try JSONSerialization.data(withJSONObject: [
            "version": "v1", "kind": "tao-silence-message",
            "attachments": [["kind": "image", "blob": ["file_id": fileID]], ["kind": "file", "blob": ["file_id": fileID]], ["kind": "file", "blob": ["file_id": "NOT-HEX"]]],
        ])
        let envelope = try me.messageEnvelope(senderDeviceID: "d", recipientAccountID: peer.accountID,
                                              recipientEncryptionPublicKey: peer.encryptionPublicKey, plaintext: plaintext)
        #expect(envelope.fileIDs == [fileID])
        let wire = String(decoding: try JSON.data(envelope), as: UTF8.self)
        #expect(wire.contains("\"file_ids\"") && !wire.contains("push_preview"))
        let plain = try me.messageEnvelope(senderDeviceID: "d", recipientAccountID: peer.accountID,
                                           recipientEncryptionPublicKey: peer.encryptionPublicKey, plaintext: Data("hi".utf8))
        #expect(plain.fileIDs == nil)
        // The unsigned hints are outside the signature.
        #expect(TaoEnvelopeVerification.check(envelope, signingPublicKey: me.signingPublicKey) == .verified)
    }

    @Test func theNotificationDirectoryRoundTrips() throws {
        var directory = TaoNotificationDirectory()
        directory.contacts["a"] = .init(name: "Anna", signingPublicKey: "key")
        directory.weMembers["b"] = .init(name: "Bob", signingPublicKey: nil)
        let data = try JSONEncoder().encode(directory)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["we_members"] != nil && object["contacts"] != nil)
        let decoded = try JSONDecoder().decode(TaoNotificationDirectory.self, from: data)
        #expect(decoded.entry(for: "a")?.signingPublicKey == "key")
        #expect(decoded.entry(for: "b")?.name == "Bob")
        #expect(decoded.entry(for: "c") == nil)
    }
}

// MARK: - The message key (docs/protocol.md "Reports")

struct TaoMessageKeyTests {
    @Test func theSharedVectorsKeyOpensItsEnvelope() throws {
        let vectors = try Vectors.load()
        let key = try bob(vectors).messageKey(for: vectors.messageKey.envelope)
        #expect(key.withUnsafeBytes { Data($0) }.base64URLString() == vectors.messageKey.messageKey)
    }

    @Test func aReportSendsTheKeyOnlyForAVerifiedEnvelope() throws {
        let vectors = try Vectors.load()
        let envelope = vectors.messageKey.envelope
        let bob = try bob(vectors)
        let proven = TaoReportMessage.make(messageID: envelope.messageID, plaintext: nil, shownText: "The card",
                                           attachments: [TaoReportAttachment(kind: "image", filename: "card.jpg", mimeType: "image/jpeg")],
                                           envelope: envelope, signingPublicKey: vectors.alice.signingPublicKey, account: bob, chains: TaoTest.scope.keyChains)
        #expect(proven.messageKey == vectors.messageKey.messageKey)
        let unproven = TaoReportMessage.make(messageID: envelope.messageID, plaintext: nil, shownText: "The card", attachments: [],
                                             envelope: envelope, signingPublicKey: nil, account: bob, chains: TaoTest.scope.keyChains)
        #expect(unproven.messageKey == nil)
        let gone = TaoReportMessage.make(messageID: envelope.messageID, plaintext: nil, shownText: "x", attachments: [],
                                         envelope: nil, signingPublicKey: nil, account: bob, chains: TaoTest.scope.keyChains)
        #expect(gone.messageKey == nil && gone.text == "x")
    }
}

// MARK: - Remote wipe (docs/client.md "Remote wipe")

struct TaoWipeTests {
    @Test func theAcknowledgementIsSignedBeforeTheKeysGo() async throws {
        var steps: [String] = []
        let account = TaoAccount.generate()
        var sent: URLRequest?
        let send = TaoWipeSteps(
            signAcknowledgement: {
                steps.append("sign")
                return TaoWipe.acknowledgement(account: account, deviceID: "dev-1", serverURL: "https://chat.example.org")
            },
            shredKeys: { steps.append("shred") },
            eraseEverything: { steps.append("erase") },
            writeMarker: { steps.append("marker") },
            sendAcknowledgement: { steps.append("send"); sent = $0 }
        ).run()
        #expect(steps == ["sign", "shred", "erase", "marker"], "nothing is sent before the marker")
        await send()
        #expect(steps.last == "send")
        let request = try #require(sent)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://chat.example.org/v1/devices/dev-1/wiped")
        #expect(request.value(forHTTPHeaderField: "x-tao-account-id") == account.accountID)
        #expect(request.value(forHTTPHeaderField: "x-tao-device-id") == "dev-1")
        #expect(request.value(forHTTPHeaderField: "x-tao-signature") != nil)
        #expect(request.httpBody == Data("{}".utf8))
    }

    @Test func aPushActsOnlyOnItsOwnDevice() {
        #expect(TaoWipe.isForThisDevice(pushDeviceID: "dev-1", ownDeviceID: "dev-1"))
        #expect(!TaoWipe.isForThisDevice(pushDeviceID: "dev-2", ownDeviceID: "dev-1"))
        #expect(!TaoWipe.isForThisDevice(pushDeviceID: nil, ownDeviceID: "dev-1"))
        #expect(!TaoWipe.isForThisDevice(pushDeviceID: "", ownDeviceID: ""))
    }

    @Test func theMarkerIsWhatIsLeftAndShowsOnce() throws {
        let suite = "taos.tests.wipe.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(TaoWipe.readMarker(defaults) == nil)
        TaoWipe.writeMarker(by: "account", at: Date(timeIntervalSince1970: 1_793_000_000), defaults)
        #expect(TaoWipe.readMarker(defaults) == TaoWipe.Marker(by: "account", at: 1_793_000_000_000))
        #expect(TaoWipe.readMarker(defaults)?.byAccount == true)
        TaoWipe.writeMarker(by: "keys", at: Date(timeIntervalSince1970: 1_793_000_001), defaults)
        #expect(TaoWipe.readMarker(defaults) == TaoWipe.Marker(by: "keys", at: 1_793_000_001_000))
        #expect(TaoWipe.readMarker(defaults)?.byKeys == true)
        TaoWipe.writeMarker(by: "anything else", defaults)
        #expect(TaoWipe.readMarker(defaults)?.by == "admin")
        TaoWipe.clearMarker(defaults)
        #expect(TaoWipe.readMarker(defaults) == nil)
    }

    @Test func everythingTheStoreKeepsIsErased() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = TaoLocalStoreLayout.mac(root: root.appendingPathComponent("TaoS", isDirectory: true))
        for folder in ["attachments", "history-accounts", "file-vault", "encrypted-file-cache", "avatar-videos"] {
            let dir = layout.root.appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: dir.appendingPathComponent("f"))
        }
        try Data("x".utf8).write(to: layout.stateFiles[0].sealed)
        layout.eraseAll(defaults: UserDefaults(suiteName: "taos.tests.erase.\(UUID().uuidString)")!, keepingOthers: false)
        #expect(!FileManager.default.fileExists(atPath: layout.root.path))
    }

    @MainActor @Test func aHermeticLaunchNeverWipes() {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.wipeThisDevice(by: "admin")
        #expect(model.account != nil && model.wipeMarker == nil)
    }

    @Test func device403IsTheWipeSignal() {
        let body = Data(#"{"error":"device_wiped","by":"account"}"#.utf8)
        guard case .deviceWiped(let refusal) = TaoServerClient.securityError(status: 403, body: body) else {
            Issue.record("403 device_wiped is a wipe"); return
        }
        #expect(refusal.by == "account")
        #expect(refusal.order == nil && refusal.signer == nil)
    }

    /// docs/client.md "Signed orders": a 403 device_wiped without an order this device can check
    /// erases nothing; the screen asks, and Erase This Device does the wipe (hermetic: never).
    @MainActor @Test func anUnsignedWipeStopsAndAsks() {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        model.followWipe(TaoWipeRefusal(by: "admin"))
        #expect(model.account?.accountID == own && model.wipeMarker == nil)
        #expect(model.keysLeftOutNotice?.kind == .unconfirmedWipe(by: "admin"))
    }

    /// docs/client.md "Signed orders": with `signed-orders`, a key_rotated without a chain that proves
    /// it changes nothing — no package fetch — and says `key_rotated_unproven`, at most once a minute.
    @MainActor @Test func anUnprovenKeyRotationChangesNothing() async {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        model.serverCapabilities = [TaoSignedOrders.capability]
        var calls: [String] = []
        model.debugSetRequestHandler { method, path, _ in
            calls.append("\(method) \(path)")
            throw TaoClientError.keyRotated(TaoKeyRotatedRefusal(generation: 1, keyChain: nil))
        }

        await #expect(throws: TaoClientError.self) { _ = try await model.debugPollSavedInbox() }

        #expect(model.account?.accountID == own)
        #expect(!calls.contains { $0.contains("key-package") })
        #expect(model.status == TaoSecurityStrings.keyRotatedUnproven)
        model.status = ""
        #expect(model.lastUnprovenKeyRotation != nil)
        // The minute has only begun, however long the machine keeps this test waiting.
        model.lastUnprovenKeyRotation = Date().addingTimeInterval(3_600)
        await #expect(throws: TaoClientError.self) { _ = try await model.debugPollSavedInbox() }
        #expect(model.status.isEmpty)
        model.noteUnprovenKeyRotation(at: Date().addingTimeInterval(3_661))
        #expect(model.status == TaoSecurityStrings.keyRotatedUnproven, "a minute later it is said again")
        #expect(!model.keyRotationProven(TaoKeyRotatedRefusal(generation: 1, keyChain: [])))
        model.serverCapabilities = []
        #expect(model.keyRotationProven(TaoKeyRotatedRefusal(generation: 1, keyChain: nil)))
    }

    @MainActor @Test func aWipeOrderOfThisAccountIsFollowed() throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let account = try #require(model.account)
        let order = try TaoSignedOrders.wipeOrder(account: account, accountID: account.accountID, deviceID: model.deviceID,
                                                  orderedBy: "account", orderedAt: 1_795_000_000_000)
        model.followWipe(TaoWipeRefusal(by: "account", order: order, signer: TaoOrderSigner(
            accountID: account.accountID, signingPublicKey: account.signingPublicKey, keyChain: [])))
        // Followed: no question (the hermetic launch itself never wipes).
        #expect(model.keysLeftOutNotice == nil)
    }
}

// MARK: - Blocking and reporting (docs/client.md "Blocking and reporting")

@MainActor
struct TaoBlockReportTests {
    private static let peer = "peerAccount000000000000000000000000000000001"

    @Test func theBrokersRefusalsAreTheirOwnErrors() {
        func error(_ status: Int, _ json: String) -> TaoClientError? { TaoServerClient.securityError(status: status, body: Data(json.utf8)) }
        guard case .blocked = error(403, #"{"error":"blocked"}"#) else { Issue.record("403 blocked"); return }
        guard case .callAlreadyRinging = error(409, #"{"error":"call_already_ringing","call":{}}"#) else { Issue.record("409"); return }
        #expect(error(403, #"{"error":"invite_required"}"#) == nil)
        #expect(error(409, #"{"error":"blocked"}"#) == nil)
        #expect(error(500, #"{"error":"blocked"}"#) == nil)
    }

    private func model(capabilities: Set<String> = [TaoServerClient.blocksCapability, TaoServerClient.reportsCapability]) -> TaoClientModel {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(
            contacts: [.init("Spammer", Self.peer)],
            messages: (0..<25).map { index in
                .init(contactID: Self.peer, text: "spam \(index)", secondsAgo: TimeInterval(100 - index), transportMessageID: "tx-\(index)")
            } + [.init(contactID: Self.peer, text: "mine", isOutgoing: true, transportMessageID: "tx-mine"),
                 .init(contactID: Self.peer, text: "waiting", isOutgoing: true, isPending: true)]
        )
        model.debugSetServerCapabilities(capabilities)
        return model
    }

    @Test func aBlocked403LeavesTheOutboxForGood() throws {
        let model = model()
        let pending = try #require(model.debugOutboxMessageIDs.first)
        model.markBlockedByPeer(messageID: pending)
        #expect(model.debugOutboxMessageIDs.isEmpty, "never retried")
        #expect(model.messages(for: Self.peer).first { $0.id == pending }?.deliveryState == .blockedByPeer)
    }

    @Test func aReportOffersTheLast20OfTheirMessagesNewestFirst() throws {
        let model = model()
        let incoming = try #require(model.messages(for: Self.peer).first { $0.transportMessageID == "tx-3" })
        let target = try #require(model.reportTarget(for: incoming))
        #expect(target.accountID == Self.peer && target.checkedMessageID == "tx-3" && target.chatID == Self.peer)
        let candidates = model.reportCandidates(for: target)
        #expect(candidates.count == 20)
        #expect(candidates.first?.id == "tx-24" && candidates.last?.id == "tx-5")
        #expect(!candidates.contains { $0.id == "tx-mine" })
        // Not one's own message, and nothing without the broker's `reports`.
        let own = try #require(model.messages(for: Self.peer).first { $0.transportMessageID == "tx-mine" })
        #expect(model.reportTarget(for: own) == nil)
        #expect(self.model(capabilities: []).reportTarget(for: incoming) == nil)
    }

    @Test func theBlockListDecidesTheComposer() {
        let model = model()
        #expect(!model.isBlocked(Self.peer))
        model.debugSetBlocked([Self.peer])
        #expect(model.isBlocked(Self.peer))
        #expect(model.blockedEntries.map(\.name) == ["Spammer"])
    }

    @Test func theReportBodyWithAndWithoutAKey() throws {
        let messages = [
            TaoReportMessage(messageID: "m1", messageKey: "a2V5", text: "spam", attachments: [TaoReportAttachment(kind: "image", filename: "p.jpg", mimeType: "image/jpeg")]),
            TaoReportMessage(messageID: "m2", messageKey: nil, text: "more", attachments: []),
        ]
        let report = TaoReportRequestPayload(reportedAccountID: Self.peer, reason: .spam, comment: "  ", messages: messages + Array(repeating: messages[1], count: 30))
        #expect(report.messages.count == 20 && report.comment == nil)
        #expect(report.reportID == report.reportID.lowercased() && UUID(uuidString: report.reportID) != nil)
        let object = try #require(try JSONSerialization.jsonObject(with: JSON.data(report)) as? [String: Any])
        #expect(object["reason"] as? String == "spam" && object["reported_account_id"] as? String == Self.peer)
        let first = try #require((object["messages"] as? [[String: Any]])?.first)
        #expect(first["message_key"] as? String == "a2V5")
        #expect((first["attachments"] as? [[String: Any]])?.first?["mime_type"] as? String == "image/jpeg")
        let second = try #require((object["messages"] as? [[String: Any]])?[1])
        #expect(second["message_key"] == nil)
        #expect(TaoReportOutcome.failureMessage(TaoClientError.server(#"{"error":"too many reports"}"#)) == "Too many reports today. Try again tomorrow.")
    }
}

// MARK: - Frozen accounts (docs/client.md "Frozen accounts")

@MainActor
struct TaoFrozenAccountTests {
    private static let peer = "peerAccount000000000000000000000000000000002"

    private func model() -> (TaoClientModel, String) {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        model.debugInstallFixture(
            contacts: [.init("Switched Off", Self.peer)],
            messages: [.init(contactID: Self.peer, text: "waiting", isOutgoing: true, isPending: true)]
        )
        model.debugSetServerCapabilities([TaoFreeze.capability])
        return (model, own)
    }

    @Test func the403NamesWhoIsFrozen() {
        let body = Data(#"{"error":"account_frozen","account_id":"acc-1"}"#.utf8)
        guard case .accountFrozen(let named) = TaoServerClient.securityError(status: 403, body: body) else {
            Issue.record("403 account_frozen is its own error"); return
        }
        #expect(named == "acc-1")
        #expect(TaoFreeze.frozenAccountID(status: 403, body: body) == "acc-1")
        #expect(TaoFreeze.frozenAccountID(status: 409, body: body) == nil)
        #expect(TaoFreeze.frozenAccountID(status: 403, body: Data(#"{"error":"blocked"}"#.utf8)) == nil)
        #expect(TaoFreeze.subject(of: "acc-1", ownAccountID: "acc-1") == .thisAccount)
        #expect(TaoFreeze.subject(of: "acc-2", ownAccountID: "acc-1") == .contact("acc-2"))
        #expect(TaoClientError.accountFrozen("acc-2").localizedDescription == "Not delivered: this account is switched off.")
    }

    @Test func theFlagIsKeptWithTheAccount() throws {
        let suite = "taos.tests.freeze.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(TaoFreeze.readFlag(for: "acc-1", defaults) == nil)
        TaoFreeze.writeFlag(TaoFreeze.Flag(accountID: "acc-1", frozenAt: 1_793_280_000_000), defaults)
        #expect(TaoFreeze.readFlag(for: "acc-1", defaults)?.frozenAt == 1_793_280_000_000)
        #expect(TaoFreeze.readFlag(for: "acc-2", defaults) == nil, "another account's flag is stale")
        #expect(TaoFreeze.readFlag(for: nil, defaults) == nil)
        TaoFreeze.clearFlag(defaults)
        #expect(TaoFreeze.readFlag(for: "acc-1", defaults) == nil)
        #expect(TaoFreeze.sinceText(1_793_280_000_000) != nil)
        #expect(TaoFreeze.sinceText(nil) == nil)
    }

    @Test func aHermeticLaunchNeverShowsTheNotice() {
        let (model, own) = model()
        model.noteAccountFrozen(own)
        #expect(model.frozenNotice == nil)
    }

    @Test func theNoticeStopsSendingAndKeepsTheOutbox() async throws {
        let (model, own) = model()
        model.debugApplyAccountFrozen(own, frozenAt: 1_793_280_000_000)
        #expect(model.frozenNotice?.frozenAt == 1_793_280_000_000)
        #expect(model.debugOutboxMessageIDs.count == 1, "nothing is erased: the outbox keeps its message")
        #expect(model.isFrozenContact(Self.peer) == false, "this account's freeze marks nobody")
        model.debugApplyUnfrozen()
        #expect(model.frozenNotice == nil)
        #expect(model.debugOutboxMessageIDs.count == 1, "it goes once the account is back")
    }

    @Test func aFrozenContactIsMarkedUntilTheRosterSaysOtherwise() throws {
        let (model, _) = model()
        let contact = try #require(model.contacts.first { $0.accountID == Self.peer })
        model.debugSetSupportsCalls(true)
        #expect(model.canCall(contact))
        model.debugApplyAccountFrozen(Self.peer)
        #expect(model.isFrozenContact(Self.peer))
        #expect(model.frozenNotice == nil, "a contact's 403 is not the notice")
        #expect(!model.canCall(contact), "no call button for a frozen contact")
        var entry = RosterContactPayload(accountID: Self.peer, signingPublicKey: "s", encryptionPublicKey: "k",
                                         activeDeviceIDs: [], kind: "person", createdAt: 0, updatedAt: 0)
        model.debugApplyRosterFrozen([entry])
        #expect(!model.isFrozenContact(Self.peer), "the roster no longer says frozen")
        #expect(model.canCall(contact))
        entry.frozen = true
        model.debugApplyRosterFrozen([entry])
        #expect(model.isFrozenContact(Self.peer))
    }

    @Test func aRefusedMessageLeavesTheOutboxForGood() throws {
        let (model, _) = model()
        let pending = try #require(model.debugOutboxMessageIDs.first)
        model.markFrozenPeer(messageID: pending)
        #expect(model.debugOutboxMessageIDs.isEmpty, "never retried")
        #expect(model.messages(for: Self.peer).first { $0.id == pending }?.deliveryState == .frozenPeer)
        #expect(model.isFrozenContact(Self.peer))
    }

    @Test func theRosterAndTheLookupCarryFrozen() throws {
        let roster = try JSONDecoder().decode(RosterContactPayload.self, from: Data(#"""
        {"account_id":"a","signing_public_key":"s","encryption_public_key":"e","active_device_ids":[],"kind":"person","created_at":0,"updated_at":0,"frozen":true}
        """#.utf8))
        #expect(roster.frozen == true)
        let lookup = try JSONDecoder().decode(AccountPublicPayload.self, from: Data(#"""
        {"account_id":"a","signing_public_key":"s","encryption_public_key":"e","active_device_ids":[]}
        """#.utf8))
        #expect(lookup.frozen == nil, "absent unless frozen")
        let state = try JSONDecoder().decode(TaoFreezeStatePayload.self, from: Data(#"{"account_id":"a","frozen":true,"frozen_at":1793280000000}"#.utf8))
        #expect(state.frozen && state.frozenAt == 1_793_280_000_000)
        let back = try JSONDecoder().decode(TaoFreezeStatePayload.self, from: Data(#"{"account_id":"a","frozen":false,"frozen_at":null}"#.utf8))
        #expect(!back.frozen && back.frozenAt == nil)
    }

    @Test func weSealsNoCopyForAFrozenMember() throws {
        let members = [
            TaoWeMember(accountID: "a", displayName: "A", signingPublicKey: "s", encryptionPublicKey: "k", addedAt: 0),
            TaoWeMember(accountID: "b", displayName: "B", signingPublicKey: "s", encryptionPublicKey: "k", addedAt: 0, frozen: true),
        ]
        #expect(TaoWe.recipientsOwed(members: members, accepted: []).map(\.accountID) == ["a"])
        let response = try JSONDecoder().decode(TaoWeSendResponsePayload.self, from: Data(#"""
        {"accepted":[],"rejected":[{"message_id":"m","recipient_account_id":"b","error":"account_frozen"}],"missing_account_ids":[]}
        """#.utf8))
        #expect(TaoWe.frozenRecipients(response) == ["b"])
        #expect(!response.membershipChanged, "a frozen member's refusal does not move the list")
    }
}
