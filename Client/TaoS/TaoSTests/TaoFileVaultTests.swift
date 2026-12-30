import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoFileVaultTests {
    private final class Host: TaoFileVaultHost {
        let scope = TaoAppScope.hermetic()
        var account: TaoAccount? = .generate()
        var serverURL = "https://file-vault.invalid"
        var deviceID = "test-device"
        var fileVaultCandidates: [TaoFileVaultCandidate] = []
        func validateFileVaultNetwork() throws { }
    }
    private func candidate(_ id: String = String(repeating: "a", count: 32)) -> TaoFileVaultCandidate {
        .init(attachment: .init(kind: "file", filename: "personal.pdf", mimeType: "application/pdf",
            blob: .init(fileID: id, key: Data(repeating: 7, count: 32).base64URLString(), sha256: String(repeating: "b", count: 64), sizeBytes: 123)),
            sourceMessageID: "saved-client-id", savedAt: 1_792_562_866_670)
    }
    private func info(_ vault: TaoAccount, capability: Bool = true) -> ServerInfoPayload {
        .init(name: "test", version: "1", protocolVersion: "v1", serverTime: 1,
            stats: .init(accountCount: 0, deviceCount: 0, activeDeviceCount: 0, pushTokenCount: 0,
                subscriptionCount: 0, requestedSubscriptionCount: 0, acceptedSubscriptionCount: 0,
                revokedSubscriptionCount: 0, messageCount: 0, pendingDeliveryCount: 0, contactBundleCount: 0,
                onlineAccountCount: 0, onlineDeviceCount: 0), capabilities: capability ? ["file-vault"] : [],
            fileVault: .init(accountID: vault.accountID, label: "household"))
    }

    @Test func hiddenWithoutCapabilityAndBackfillOnEnable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = Host(), vault = TaoAccount.generate()
        host.fileVaultCandidates = [candidate(), candidate()]
        var advertised = false, enabled = false
        var grants: [MessageEnvelopePayload] = [], calls: [String] = []
        let controller = TaoFileVaultController(root: root) { method, path, body, _, _ in
            calls.append(method + " " + path)
            if path == "/v1/server-info" { return try JSON.data(info(vault, capability: advertised)) }
            if path == "/v1/accounts/me/file-vault" {
                if method == "PUT" { enabled = try JSONDecoder().decode(TaoFileVaultPreference.self, from: body).enabled }
                return try JSON.data(TaoFileVaultPreference(enabled: enabled))
            }
            if path == "/v1/accounts/" + vault.accountID { return try JSON.data(["encryption_public_key": vault.encryptionPublicKey]) }
            if path.hasSuffix("/readers") { return Data("{}".utf8) }
            if path == "/v1/messages" { grants.append(try JSONDecoder().decode(MessageEnvelopePayload.self, from: body)); return Data("{}".utf8) }
            throw TaoClientError.invalidURL
        }
        controller.kick(host: host, force: true); await controller.waitForPendingWork()
        #expect(controller.configuration == nil && calls.count == 1 && grants.isEmpty)
        advertised = true
        controller.kick(host: host, force: true); await controller.waitForPendingWork()
        #expect(controller.configuration != nil && !controller.enabled && grants.isEmpty)
        await controller.setEnabled(true, host: host); await controller.waitForPendingWork()
        #expect(grants.count == 1 && controller.sharedCount == 1, "One backfill grant per file, even with repeated Saved references")
        let envelope = try #require(grants.first)
        #expect(envelope.pushBehavior == "suppress" && envelope.recipientAccountID == vault.accountID)
        let object = try #require(JSONSerialization.jsonObject(with: vault.decrypt(envelope: envelope)) as? [String: Any])
        #expect(object["kind"] as? String == "tao-silence-file-grant" && object["quiet"] as? Bool == true)
        #expect(object["source_message_id"] as? String == "saved-client-id" && object["saved_at"] as? Int64 == 1_792_562_866_670)
        #expect(!calls.contains { $0.contains("roster") || $0.contains("subscriptions") || $0.contains("saved-messages") })
        #expect(calls.firstIndex { $0.hasSuffix("/readers") }! < calls.firstIndex(of: "POST /v1/messages")!)
        controller.kick(host: host, force: true); await controller.waitForPendingWork()
        #expect(grants.count == 1)
        await controller.setEnabled(false, host: host); await controller.waitForPendingWork()
        host.fileVaultCandidates.append(candidate(String(repeating: "c", count: 32)))
        controller.kick(host: host, force: true); await controller.waitForPendingWork()
        #expect(!controller.enabled && grants.count == 1, "Off pauses all future grants; no revocation call")
    }

    @Test func durableRetryKeepsEnvelopeAndContextSwitchCannotSend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = Host(), vault = TaoAccount.generate()
        host.fileVaultCandidates = [candidate()]
        var ids: [String] = [], shouldFail = true, switchDuringReader = false
        let request: TaoFileVaultController.Request = { method, path, body, _, _ in
            if path == "/v1/server-info" { return try JSON.data(info(vault)) }
            if path == "/v1/accounts/me/file-vault" { return Data("{\"enabled\":true}".utf8) }
            if path == "/v1/accounts/" + vault.accountID { return try JSON.data(["encryption_public_key": vault.encryptionPublicKey]) }
            if path.hasSuffix("/readers") { if switchDuringReader { host.account = .generate() }; return Data("{}".utf8) }
            if path == "/v1/messages" {
                ids.append(try JSONDecoder().decode(MessageEnvelopePayload.self, from: body).messageID)
                if shouldFail { throw URLError(.networkConnectionLost) }
                return Data("{}".utf8)
            }
            throw TaoClientError.invalidURL
        }
        var controller = TaoFileVaultController(root: root, request: request)
        let session = TaoSavedClientSession(accountID: host.account!.accountID, serverURL: host.serverURL, deviceID: host.deviceID)
        await controller.noteSaved([candidate()], host: host, expected: session); await controller.waitForPendingWork()
        #expect(ids.count == 1 && controller.retrying)
        shouldFail = false
        controller = TaoFileVaultController(root: root, request: request)
        controller.kick(host: host, force: true); await controller.waitForPendingWork()
        #expect(ids.count == 2 && ids[0] == ids[1] && controller.sharedCount == 1, "Restart retries exactly the persisted envelope")
        switchDuringReader = true
        let next = candidate(String(repeating: "c", count: 32))
        host.fileVaultCandidates.append(next)
        await controller.noteSaved([next], host: host, expected: session); await controller.waitForPendingWork()
        #expect(ids.count == 2, "Changing account during ACL POST must never expose old-account file keys")
    }

    @Test func passiveDeviceAndVaultChangeDoNotBackfillAndFailedOffIsRetried() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = Host(); host.fileVaultCandidates = [candidate()]
        var vault = TaoAccount.generate(), enabled = true, failOff = false
        var grants = 0, puts = 0
        let request: TaoFileVaultController.Request = { method, path, _, _, _ in
            if path == "/v1/server-info" { return try JSON.data(info(vault)) }
            if path == "/v1/accounts/me/file-vault" {
                if method == "PUT" {
                    puts += 1
                    if failOff { throw TaoFileVaultHTTPError(status: 503) }
                    enabled = false
                }
                return try JSON.data(TaoFileVaultPreference(enabled: enabled))
            }
            if path == "/v1/accounts/" + vault.accountID { return try JSON.data(["encryption_public_key": vault.encryptionPublicKey]) }
            if path.hasSuffix("/readers") { return Data("{}".utf8) }
            if path == "/v1/messages" { grants += 1; return Data("{}".utf8) }
            throw TaoClientError.invalidURL
        }
        var controller = TaoFileVaultController(root: root, request: request)
        controller.kick(host: host, force: true); await controller.waitForPendingWork()
        #expect(controller.enabled && grants == 0, "A passive/sibling device must not backfill its retained history")
        vault = .generate()
        controller.kick(host: host, force: true); await controller.waitForPendingWork()
        #expect(grants == 0, "Changing configured vault must not disclose retained files automatically")
        failOff = true
        await controller.setEnabled(false, host: host); await controller.waitForPendingWork()
        #expect(!controller.enabled && controller.retrying && enabled && puts == 1)
        let session = TaoSavedClientSession(accountID: host.account!.accountID, serverURL: host.serverURL, deviceID: host.deviceID)
        await controller.noteSaved([candidate()], host: host, expected: session); await controller.waitForPendingWork()
        #expect(grants == 0 && !controller.enabled && puts == 2, "Pending OFF must not be replaced by an old GET/continue grants")
        failOff = false
        controller = TaoFileVaultController(root: root, request: request)
        controller.kick(host: host, force: true); await controller.waitForPendingWork()
        #expect(!enabled && !controller.enabled && !controller.retrying && puts == 3 && grants == 0, "Desired OFF survives restart and retries its PUT")
    }

    @Test func device404RetriesButFile404IsTerminal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = Host(), vault = TaoAccount.generate()
        var code = "device not found", readers = 0
        let request: TaoFileVaultController.Request = { _, path, _, _, _ in
            if path == "/v1/server-info" { return try JSON.data(info(vault)) }
            if path == "/v1/accounts/me/file-vault" { return Data("{\"enabled\":true}".utf8) }
            if path == "/v1/accounts/" + vault.accountID { return try JSON.data(["encryption_public_key": vault.encryptionPublicKey]) }
            if path.hasSuffix("/readers") { readers += 1; throw TaoFileVaultHTTPError(status: 404, code: code) }
            throw TaoClientError.invalidURL
        }
        let session = TaoSavedClientSession(accountID: host.account!.accountID, serverURL: host.serverURL, deviceID: host.deviceID)
        var controller = TaoFileVaultController(root: root, request: request)
        await controller.noteSaved([candidate()], host: host, expected: session); await controller.waitForPendingWork()
        #expect(controller.retrying && readers == 1)
        controller = TaoFileVaultController(root: root, request: request)
        code = "file not found"
        controller.kick(host: host, force: true); await controller.waitForPendingWork()
        #expect(!controller.retrying && readers == 2)
        controller.kick(host: host, force: true); await controller.waitForPendingWork()
        #expect(readers == 2, "Only a file-specific 404 is permanently skipped")
    }

    @Test func legacySavedWithoutClientIDUsesOriginalTransportReference() throws {
        let model = TaoClientModel(); _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [], messages: [])
        model.ensureSavedMessagesContact()
        let me = try #require(model.account)
        let audio = TaoVaultAttachment(kind: "audio", filename: "voice.m4a", mimeType: "audio/mp4", description: "", blob: candidate().attachment.blob)
        #expect(audio.description == nil, "Match the Saved audio wire's nilIfEmpty metadata")
        let attachment = try JSONSerialization.jsonObject(with: JSON.data(candidate().attachment))
        let payload = try JSONSerialization.data(withJSONObject: ["version": "v1", "kind": "tao-silence-message",
            "sync_recipient_account_id": me.accountID, "text": "private note", "attachments": [attachment]])
        var envelope = try me.messageEnvelope(senderDeviceID: "legacy-device", recipientAccountID: me.accountID,
            recipientEncryptionPublicKey: me.encryptionPublicKey, plaintext: payload, pushBehavior: "suppress")
        envelope.serverSequence = 123
        model.debugIngestHistoryEnvelope(envelope)
        let found = try #require(model.fileVaultCandidates.first)
        #expect(found.sourceMessageID == envelope.messageID)
        #expect(found.attachment.blob.fileID == candidate().attachment.blob.fileID)
    }

    @Test func grantIsHiddenBeforeContactDiscoveryAndAckedWithoutUnread() async throws {
        let model = TaoClientModel(); _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [], messages: [])
        let me = try #require(model.account), vault = TaoAccount.generate()
        let envelope = try vault.messageEnvelope(senderDeviceID: "vault-device", recipientAccountID: me.accountID,
            recipientEncryptionPublicKey: me.encryptionPublicKey, plaintext: candidate().payload(), pushBehavior: "suppress")
        model.debugIngestHistoryEnvelope(envelope)
        #expect(!model.contacts.contains { $0.accountID == vault.accountID } && model.historySearchDocuments.isEmpty)
        let inbox = try JSON.data(InboxResponsePayload(messages: [.init(deliveryID: "grant-delivery", deviceID: model.deviceID, envelope: envelope)]))
        var acked = false
        // The grant's signature is checked under the vault's key, which only the broker can name
        // (docs/client.md "Message authenticity"); that lookup is no discovery.
        let vaultAccount = try JSON.data(AccountPublicPayload(accountID: vault.accountID, displayName: nil, avatar: nil,
            signingPublicKey: vault.signingPublicKey, encryptionPublicKey: vault.encryptionPublicKey, activeDeviceIDs: []))
        model.debugSetRequestHandler { method, path, _ in
            if path.hasPrefix("/v1/inbox/") && method == "GET" { return inbox }
            if path == "/v1/accounts/\(vault.accountID)" && method == "GET" { return vaultAccount }
            if path.hasSuffix("/ack") { acked = true; return try JSON.data(AckResponsePayload(ackedMessageIDs: [envelope.messageID])) }
            throw TaoClientError.server("Unexpected discovery/network call: " + path)
        }
        let received = try await model.debugPollSavedInbox()
        #expect(acked && received == 0 && model.historySearchDocuments.isEmpty)
        #expect(!model.contacts.contains { $0.accountID == vault.accountID } && model.debugFirstUnreadAnchor(for: vault.accountID) == nil)
        #expect(taoIsFileGrant(Data("{\"kind\":\"tao-silence-file-grant\",\"attachment\":null}".utf8)), "Malformed controls must not fall through into visible text")
    }
}
