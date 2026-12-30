import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoSavedSessionTests {
    private func publicAccount(_ identity: TaoAccount, name: String) throws -> Data {
        try JSONEncoder().encode(AccountPublicPayload(accountID: identity.accountID, displayName: name, avatar: nil,
            signingPublicKey: identity.signingPublicKey, encryptionPublicKey: identity.encryptionPublicKey, activeDeviceIDs: []))
    }

    @Test(arguments: [false, true])
    func cancelledRosterLookupCannotAppendOrApplyOldAccountContent(isEdit: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let partitions = TaoSavedHistoryPartitions(root: root)
        let model = TaoClientModel(); _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [], messages: [])
        let a = try #require(model.account), b = TaoAccount.generate(), peer = TaoAccount.generate()
        let payload: [String: Any] = isEdit
            ? ["version": "v1", "kind": "tao-silence-edit", "target_client_message_id": "same-target", "text": "private-only-A", "edited_at": Int(Date().timeIntervalSince1970 * 1000)]
            : ["version": "v1", "kind": "tao-silence-message", "text": "private-only-A", "client_message_id": "A-message"]
        let plaintext = try JSONSerialization.data(withJSONObject: payload)
        var envelope = try peer.messageEnvelope(senderDeviceID: "peer-device", recipientAccountID: a.accountID,
            recipientEncryptionPublicKey: a.encryptionPublicKey, plaintext: plaintext)
        envelope.serverSequence = 70
        let inbox = try JSONEncoder().encode(InboxResponsePayload(messages: [InboxMessagePayload(deliveryID: "delivery", deviceID: model.deviceID, envelope: envelope)]))
        let publicPeer = try publicAccount(peer, name: "Shared peer")
        var paused = false, ackRequests = 0
        model.debugSetRequestHandler { method, path, _ in
            if method == "GET", path.hasPrefix("/v1/inbox/") { return inbox }
            if path == "/v1/accounts/\(peer.accountID)" { return publicPeer }
            if method == "PUT", path == "/v1/roster/\(peer.accountID)" {
                paused = true
                try await Task.sleep(for: .seconds(30))
                throw CancellationError()
            }
            if path.hasSuffix("/ack") { ackRequests += 1 }
            throw TaoClientError.server("Unexpected test request \(method) \(path)")
        }
        let poll = Task { try await model.debugPollSavedInbox() }
        defer { poll.cancel() }
        for _ in 0..<300 where !paused { try await Task.sleep(for: .milliseconds(2)) }
        #expect(paused, "Exercise the real suspended roster upsert, not only serial snapshot replacement")
        guard paused else { return }
        try model.debugSwitchSavedHistory(to: b, partitions: partitions)
        model.debugInstallFixture(contacts: [.init("Shared peer", peer.accountID)], messages: [
            .init(contactID: peer.accountID, text: "keep-B", clientMessageID: "same-target")
        ])
        poll.cancel()
        do { _ = try await poll.value; Issue.record("Old inbox completed after identity switch") }
        catch { #expect(taoMiniAppIsCancellation(error)) }
        #expect(model.account?.accountID == b.accountID)
        #expect(model.messages(for: peer.accountID).map(\.text) == ["keep-B"])
        #expect(!model.historySearchDocuments.contains { $0.text.contains("private-only-A") })
        #expect(ackRequests == 0)
    }

    @Test(arguments: [false, true])
    func importedProfileIsHydratedBeforeAnyPublication(removedAvatar: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = TaoClientModel(); _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [], messages: [])
        model.displayName = "private-A-name"
        model.profileAvatar = TaoImageAttachment(filename: "private-A-photo.png", mimeType: "image/png", data: Data([1, 2, 3]))
        if removedAvatar { model.clearProfileAvatar() }
        let b = TaoAccount.generate()
        try model.debugSwitchSavedHistory(to: b, partitions: TaoSavedHistoryPartitions(root: root))
        #expect(model.displayName.isEmpty && model.profileAvatar == nil)
        let ownProfile = try publicAccount(b, name: "B profile")
        var calls: [String] = []
        model.debugSetRequestHandler { method, path, body in
            calls.append(method + " " + path)
            if method == "GET", path == "/v1/accounts/\(b.accountID)" { return ownProfile }
            if method == "PUT", path == "/v1/accounts/me/profile" {
                let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                #expect(object["display_name"] as? String == "B profile")
                #expect(object["clear_avatar"] as? Bool != true)
                #expect(object["avatar"] == nil || object["avatar"] is NSNull)
                #expect(!String(decoding: body, as: UTF8.self).contains("private-A"))
                return ownProfile
            }
            throw TaoClientError.server("Unexpected profile request")
        }
        try await model.debugUpdateImportedProfile()
        #expect(calls == ["GET /v1/accounts/\(b.accountID)", "PUT /v1/accounts/me/profile"])
        #expect(model.displayName == "B profile")
    }

    @Test func firstImportLoadsAlreadyAcknowledgedSavedHistoryWithoutRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = TaoClientModel(); _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [], messages: [])
        let b = TaoAccount.generate()
        try model.debugSwitchSavedHistory(to: b, partitions: TaoSavedHistoryPartitions(root: root))
        let plaintext = try TaoSavedMessagesWire.plaintext(Data("Saved from another device".utf8), ownAccountID: b.accountID)
        var saved = try b.messageEnvelope(senderDeviceID: "sibling", recipientAccountID: b.accountID,
            recipientEncryptionPublicKey: b.encryptionPublicKey, plaintext: plaintext, pushBehavior: "suppress")
        saved.serverSequence = 91
        let history = try JSONEncoder().encode(HistoryResponsePayload(messages: [saved], hasMore: false, serverSequences: nil, nextBeforeSequence: nil))
        let ownProfile = try publicAccount(b, name: "B profile")
        var historyRequests = 0
        model.debugSetRequestHandler { method, path, _ in
            if method == "POST", path == "/v1/accounts" { throw TaoClientError.server("account already exists") }
            if method == "POST", path == "/v1/devices" { throw TaoClientError.server("device already exists") }
            if path == "/v1/accounts/\(b.accountID)" || path == "/v1/accounts/me/profile" { return ownProfile }
            if path == "/v1/roster" { return Data(#"{"contacts":[],"removed":[]}"#.utf8) }
            if path.hasPrefix("/v1/history/") { historyRequests += 1; return history }
            throw TaoClientError.server("Unexpected import request \(path)")
        }
        await model.debugRefreshTransferredAccount()
        #expect(historyRequests == 1)
        #expect(model.messages(for: b.accountID).map(\.text) == ["Saved from another device"])
        #expect(model.messages(for: b.accountID).first?.sortSequence == 91)
        #expect(model.historySearchDocuments.contains { $0.text == "Saved from another device" })
        #expect(model.unreadCount(for: b.accountID) == 0)
    }
}
