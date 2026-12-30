import CryptoKit
import Foundation
import Observation
import SwiftUI

nonisolated struct TaoFileVaultPreference: Codable { var enabled: Bool }
nonisolated struct TaoVaultAttachment: Codable, Equatable, Sendable {
    var kind: String
    var filename: String
    var mimeType: String
    var documentType: String? = nil
    var data = ""
    var description: String? = nil
    var blob: TaoEncryptedFileReference
    init(kind: String, filename: String, mimeType: String, documentType: String? = nil, data: String = "", description: String? = nil, blob: TaoEncryptedFileReference) {
        self.kind = kind; self.filename = filename; self.mimeType = mimeType; self.documentType = documentType
        self.data = data; self.description = description?.isEmpty == true ? nil : description; self.blob = blob
    }
    enum CodingKeys: String, CodingKey {
        case kind, filename, data, description, blob
        case mimeType = "mime_type", documentType = "document_type"
    }
}
nonisolated struct TaoFileVaultCandidate: Codable, Sendable {
    var attachment: TaoVaultAttachment
    var sourceMessageID: String
    var savedAt: Int64
    func payload() throws -> Data {
        try attachment.blob.validate()
        guard attachment.data.isEmpty, !sourceMessageID.isEmpty else { throw TaoClientError.invalidFile }
        struct Grant: Encodable {
            let version = "v1", kind = "tao-silence-file-grant", quiet = true, source = "saved"
            var attachment: TaoVaultAttachment
            var source_message_id: String
            var saved_at: Int64
        }
        return try JSON.data(Grant(attachment: attachment, source_message_id: sourceMessageID, saved_at: savedAt))
    }
}
nonisolated func taoIsFileGrant(_ plaintext: Data) -> Bool {
    (try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any])?["kind"] as? String == "tao-silence-file-grant"
}

/// File keys, never account keys. Scoped by account/server/device/vault; envelopes persist before POST.
nonisolated struct TaoFileVaultJournal: Codable, Sendable {
    struct Job: Codable, Sendable { var candidate: TaoFileVaultCandidate; var envelope: MessageEnvelopePayload? = nil }
    var jobs: [String: Job] = [:]
    var completed: Set<String> = []
    var skipped: Set<String> = []
    mutating func enqueue(_ candidates: [TaoFileVaultCandidate]) throws {
        for candidate in candidates {
            let id = candidate.attachment.blob.fileID
            guard jobs[id] == nil, !completed.contains(id), !skipped.contains(id) else { continue }
            _ = try candidate.payload()
            jobs[id] = Job(candidate: candidate)
        }
    }
    static func scope(session: TaoSavedClientSession, vault: String) -> String {
        TaoRemoteFileCache.scope(server: session.serverURL, account: session.accountID + "|" + session.deviceID + "|" + vault)
    }
    /// Sealed like the rest of the store: `file-vault/<scope>.tsl`, purpose `file-vault/<scope>`
    /// (docs/client.md "Local store encryption"); an earlier build's `<scope>.json` is converted.
    static func readSealed(root: URL, name: String, store: TaoLocalStore) throws -> Data? {
        let sealed = root.appendingPathComponent(name + "." + TaoLocalSeal.fileExtension)
        let plain = root.appendingPathComponent(name + ".json")
        try? store.convert(plain: plain, to: sealed, purpose: "file-vault/\(name)")
        if FileManager.default.fileExists(atPath: plain.path) { return try Data(contentsOf: plain) }
        return try store.read(sealed, purpose: "file-vault/\(name)")
    }
    static func writeSealed(_ data: Data, root: URL, name: String, store: TaoLocalStore) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try store.write(data, to: root.appendingPathComponent(name + "." + TaoLocalSeal.fileExtension), purpose: "file-vault/\(name)")
        try? FileManager.default.removeItem(at: root.appendingPathComponent(name + ".json"))
    }
    static func load(root: URL, scope: String, store: TaoLocalStore) throws -> Self {
        guard let data = try readSealed(root: root, name: scope, store: store) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: data)
    }
    func save(root: URL, scope: String, store: TaoLocalStore) throws {
        try Self.writeSealed(JSON.data(self), root: root, name: scope, store: store)
    }
}

@MainActor protocol TaoFileVaultHost: TaoScopedHost {
    var serverURL: String { get }
    var deviceID: String { get }
    var account: TaoAccount? { get }
    var fileVaultCandidates: [TaoFileVaultCandidate] { get }
    func validateFileVaultNetwork() throws
    func fileVaultLeavingIfDeleted<T>(_ request: @escaping () async throws -> T) async throws -> T
}
extension TaoFileVaultHost {
    func fileVaultLeavingIfDeleted<T>(_ request: @escaping () async throws -> T) async throws -> T {
        try await request()
    }
}
extension TaoSavedFilesHost {
    func validateFileVaultNetwork() throws { try validateMiniAppNetwork() }
}

@MainActor @Observable final class TaoFileVaultController {
    typealias Request = @MainActor (String, String, Data, TaoAccount, TaoSavedClientSession) async throws -> Data
    var configuration: TaoFileVaultConfiguration?
    var enabled = false
    var busy = false
    var sharedCount = 0
    var retrying = false
    private(set) var context: TaoSavedClientSession?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var taskToken: UUID?
    @ObservationIgnored private var lastRefresh = Date.distantPast
    @ObservationIgnored private var lastDiscovery = Date.distantPast
    @ObservationIgnored private var setting = false
    @ObservationIgnored private let gate = TaoFileVaultSerialGate()
    @ObservationIgnored private let root: URL
    @ObservationIgnored private let request: Request
    @ObservationIgnored private let disk: TaoFileVaultDisk
    init(root: URL, disk: TaoFileVaultDisk, clock: TaoRequestClock, request: @escaping Request) {
        self.root = root; self.disk = disk; self.clock = clock; self.request = request
    }
    @ObservationIgnored private let clock: TaoRequestClock
    convenience init(scope: TaoAppScope) {
        let clock = scope.clock
        self.init(root: scope.layout.fileVault, disk: scope.vaultDisk, clock: clock) {
            try await Self.network($0, $1, $2, $3, $4, clock: clock)
        }
    }
    static func advertised(_ info: ServerInfoPayload) -> TaoFileVaultConfiguration? {
        guard info.capabilities?.contains("file-vault") == true,
              let config = info.fileVault, !config.accountID.isEmpty else { return nil }
        return config
    }
    func reset() {
        task?.cancel(); task = nil; taskToken = nil; context = nil; configuration = nil; enabled = false
        busy = false; setting = false; sharedCount = 0; retrying = false; lastRefresh = .distantPast; lastDiscovery = .distantPast
    }
    private func session(_ host: any TaoFileVaultHost) -> TaoSavedClientSession? {
        host.account.map { .init(accountID: $0.accountID, serverURL: host.serverURL, deviceID: host.deviceID) }
    }
    private func deviceScope(_ session: TaoSavedClientSession) -> String { TaoFileVaultJournal.scope(session: session, vault: "device-state") }
    func kick(host: any TaoFileVaultHost, force: Bool = false) {
        guard let account = host.account, let session = session(host) else { reset(); return }
        if context != session { reset(); context = session }
        guard task == nil, !busy, !setting, force || Date().timeIntervalSince(lastRefresh) >= 60 else { return }
        lastRefresh = Date()
        let token = UUID(); taskToken = token
        task = Task { @MainActor [weak self, weak host] in
            guard let self, let host else { return }
            await self.refreshAndFlush(host: host, account: account, session: session, forceDiscovery: force)
            if self.taskToken == token { self.task = nil; self.taskToken = nil }
        }
    }
    func waitForPendingWork() async { await task?.value }
    /// Invoked only by this device's successful Saved sender, never by history replay.
    func noteSaved(_ candidates: [TaoFileVaultCandidate], host: any TaoFileVaultHost, expected: TaoSavedClientSession) async {
        guard !candidates.isEmpty, let session = session(host), session == expected else { return }
        if context != session { reset(); context = session }
        do {
            try validate(host, session)
            try await disk.noteLocal(candidates, root: root, scope: deviceScope(session))
            try validate(host, session)
            kick(host: host, force: true)
        } catch where taoMiniAppIsCancellation(error) { }
        catch { if context == session { retrying = true } }
    }
    func setEnabled(_ value: Bool, host: any TaoFileVaultHost) async {
        guard !setting, let session = context, let config = configuration else { return }
        task?.cancel(); task = nil; taskToken = nil; setting = true; busy = true
        await gate.acquire()
        defer { gate.release(); if context == session { setting = false; busy = false; kick(host: host, force: true) } }
        do {
            try validate(host, session)
            let backfill = value ? host.fileVaultCandidates : []
            try await disk.desire(value, vaultID: config.accountID, backfill: backfill, root: root, scope: deviceScope(session))
            try validate(host, session)
            enabled = value; retrying = false
        } catch where taoMiniAppIsCancellation(error) { }
        catch { if context == session { retrying = true } }
    }
    private func validate(_ host: any TaoFileVaultHost, _ session: TaoSavedClientSession) throws {
        try Task.checkCancellation()
        guard context == session, host.account?.accountID == session.accountID,
              host.serverURL == session.serverURL, host.deviceID == session.deviceID else { throw CancellationError() }
        try host.validateFileVaultNetwork()
    }
    private func signed(
        _ method: String, _ path: String, _ body: Data = Data(),
        host: any TaoFileVaultHost, session: TaoSavedClientSession
    ) async throws -> Data {
        try await host.fileVaultLeavingIfDeleted {
            guard let currentAccount = host.account, currentAccount.accountID == session.accountID else {
                throw CancellationError()
            }
            return try await self.request(method, path, body, currentAccount, session)
        }
    }
    private func refreshAndFlush(host: any TaoFileVaultHost, account: TaoAccount, session: TaoSavedClientSession, forceDiscovery: Bool) async {
        await gate.acquire()
        defer { gate.release(); if !setting && context == session { busy = false } }
        do {
            try validate(host, session)
            let ds = deviceScope(session)
            let state = try await disk.device(root: root, scope: ds)
            try validate(host, session)
            if forceDiscovery || lastDiscovery == .distantPast || Date().timeIntervalSince(lastDiscovery) >= 300 || !state.local.isEmpty || state.desired != nil {
                let info = try JSONDecoder().decode(ServerInfoPayload.self, from: await signed("GET", "/v1/server-info", host: host, session: session))
                try validate(host, session)
                configuration = Self.advertised(info); lastDiscovery = Date()
            }
            guard let config = configuration else { enabled = false; try await disk.discardLocal(root: root, scope: ds); return }
            if let desired = state.desired {
                enabled = desired.enabled; busy = true
                let data = try await signed("PUT", "/v1/accounts/me/file-vault", JSON.data(TaoFileVaultPreference(enabled: desired.enabled)), host: host, session: session)
                try validate(host, session)
                enabled = try JSONDecoder().decode(TaoFileVaultPreference.self, from: data).enabled
                try await disk.confirm(desired.revision, currentVault: config.accountID, root: root, scope: ds)
                try validate(host, session)
                busy = false
            } else {
                enabled = try await preference(host: host, session: session)
                try validate(host, session)
            }
            retrying = false
            let scope = TaoFileVaultJournal.scope(session: session, vault: config.accountID)
            let journal = try await disk.stage(enabled: enabled, vaultID: config.accountID, root: root, deviceScope: ds, journalScope: scope)
            try validate(host, session)
            sharedCount = journal.completed.count
            guard enabled, !journal.jobs.isEmpty else { return }
            guard let vaultSegment = taoPathSegment(config.accountID) else { throw TaoClientError.invalidURL }
            struct Recipient: Decodable { var encryption_public_key: String }
            let recipient = try JSONDecoder().decode(Recipient.self, from: await signed("GET", "/v1/accounts/" + vaultSegment, host: host, session: session))
            try validate(host, session)
            for id in journal.jobs.keys.sorted() {
                guard let job = journal.jobs[id] else { continue }
                try validate(host, session)
                if try await disk.device(root: root, scope: ds).desired?.enabled == false { enabled = false; return }
                let stillEnabled = try await preference(host: host, session: session)
                try validate(host, session)
                guard stillEnabled else { enabled = false; return }
                do {
                    // A file in parts is every part's reader (docs/protocol.md "Big files in parts").
                    for fileID in job.candidate.attachment.blob.fileIDs {
                        guard let fileSegment = taoPathSegment(fileID) else { throw TaoClientError.invalidFile }
                        _ = try await signed("POST", "/v1/files/" + fileSegment + "/readers", JSON.data(["account_id": config.accountID]), host: host, session: session)
                    }
                } catch let error as TaoFileVaultHTTPError where error.status == 404 && ["file_not_found", "file not found"].contains(error.code ?? "") {
                    try validate(host, session)
                    let count = try await disk.finish(id, shared: false, root: root, scope: scope)
                    try validate(host, session); sharedCount = count; continue
                } catch let error as TaoFileVaultHTTPError where error.status == 403 {
                    lastDiscovery = .distantPast; return
                }
                try validate(host, session)
                let signingAccount = host.account ?? account
                let proposed = try job.envelope ?? signingAccount.messageEnvelope(senderDeviceID: session.deviceID, recipientAccountID: config.accountID,
                    recipientEncryptionPublicKey: recipient.encryption_public_key, plaintext: job.candidate.payload(), pushBehavior: "suppress", clock: clock)
                guard let envelope = try await disk.envelope(proposed, fileID: id, root: root, scope: scope) else { continue }
                try validate(host, session)
                // docs/client.md "Retired keys": the stored envelope goes signed with the keys held now.
                let outgoing = TaoOutboxResign.resigned(envelope, account: signingAccount) ?? envelope
                _ = try await signed("POST", "/v1/messages", JSON.data(outgoing), host: host, session: session)
                try validate(host, session)
                let count = try await disk.finish(id, shared: true, root: root, scope: scope)
                try validate(host, session); sharedCount = count
            }
        } catch where taoMiniAppIsCancellation(error) { }
        catch { if context == session, !Task.isCancelled { retrying = true } }
    }
    private func preference(host: any TaoFileVaultHost, session: TaoSavedClientSession) async throws -> Bool {
        try JSONDecoder().decode(TaoFileVaultPreference.self,
            from: await signed("GET", "/v1/accounts/me/file-vault", host: host, session: session)).enabled
    }
    private static func errorCode(_ data: Data) -> String? {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return object?["code"] as? String ?? object?["error"] as? String
    }
    static func network(_ method: String, _ path: String, _ body: Data, _ account: TaoAccount, _ session: TaoSavedClientSession, clock: TaoRequestClock) async throws -> Data {
        guard let url = URL(string: session.serverURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path) else { throw TaoClientError.invalidURL }
        var request = URLRequest(url: url); request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        if !body.isEmpty { request.httpBody = body }
        if path != "/v1/server-info" {
            for (key, value) in try account.signedHeaders(method: method, path: path, body: body, deviceID: session.deviceID, url: url, clock: clock) { request.setValue(value, forHTTPHeaderField: key) }
        }
        let (data, response) = try await TaoRemoteFileTransport.uploadResponse(for: request, limit: 1024 * 1024)
        guard let http = response as? HTTPURLResponse else { throw TaoClientError.invalidResponse }
        if !(200..<300).contains(http.statusCode) {
            if let security = TaoServerClient.securityError(status: http.statusCode, body: data) {
                throw security
            }
            throw TaoFileVaultHTTPError(status: http.statusCode, code: Self.errorCode(data))
        }
        return data
    }
}
nonisolated struct TaoFileVaultHTTPError: Error { var status: Int; var code: String? = nil }

struct TaoFileVaultSettings<Model: TaoSavedFilesHost>: View {
    @Bindable var model: Model
    var body: some View {
        Group {
            if model.fileVault.context == model.savedClientSession, let config = model.fileVault.configuration {
                Section {
                    Toggle("Allow the server to access files", isOn: Binding(get: { model.fileVault.enabled }, set: { value in
                        Task { await model.fileVault.setEnabled(value, host: model) }
                    })).disabled(model.fileVault.busy)
                    Text(String(localized: "Files in Saved Messages become available to \(config.label): you can open them in the browser and show them to assistants. Your chats stay hidden from the server. Files already shared stay on the server when you turn this off.")).font(.caption).foregroundStyle(.secondary)
                    if model.fileVault.enabled {
                        Text(String(localized: "Files shared: \(model.fileVault.sharedCount)")).font(.caption).foregroundStyle(.secondary)
                    }
                    if model.fileVault.retrying { Text("File access update will retry when connected.").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }.task(id: model.savedClientSession) { model.fileVault.kick(host: model, force: true) }
    }
}

#if os(macOS)
extension TaoClientModel {
    var fileVaultCandidates: [TaoFileVaultCandidate] {
        guard let own = account?.accountID else { return [] }
        return (messagesByContact[own] ?? []).sorted { $0.timestamp < $1.timestamp }.flatMap { message -> [TaoFileVaultCandidate] in
            guard message.isOutgoing, message.deliveryState != .pending, let source = message.clientMessageID ?? message.transportMessageID else { return [] }
            var values: [TaoVaultAttachment] = []
            for image in message.images { if let blob = image.blob { values.append(.init(kind: "image", filename: image.filename, mimeType: image.mimeType, blob: blob)) } }
            if let audio = message.audio, let blob = audio.blob { values.append(.init(kind: "audio", filename: audio.filename, mimeType: audio.mimeType, description: audio.description, blob: blob)) }
            for file in message.files { if let blob = file.blob { values.append(.init(kind: file.kind, filename: file.filename, mimeType: file.mimeType, documentType: file.documentType, blob: blob)) } }
            return values.map { .init(attachment: $0, sourceMessageID: source, savedAt: Int64((message.timestamp.timeIntervalSince1970 * 1000).rounded())) }
        }
    }
}
#else
extension TaoIOSModel {
    var fileVaultCandidates: [TaoFileVaultCandidate] {
        guard let own = account?.accountID else { return [] }
        return (messagesByContact[own] ?? []).sorted { $0.timestamp < $1.timestamp }.flatMap { message -> [TaoFileVaultCandidate] in
            guard message.isOutgoing, message.deliveryState != .pending, let source = message.clientMessageID ?? message.transportMessageID else { return [] }
            var values: [TaoVaultAttachment] = []
            for image in message.images { if let blob = image.blob { values.append(.init(kind: "image", filename: image.filename, mimeType: image.mimeType, blob: blob)) } }
            if let audio = message.audio, let blob = audio.blob { values.append(.init(kind: "audio", filename: audio.filename, mimeType: audio.mimeType, description: audio.description, blob: blob)) }
            for file in message.files { if let blob = file.blob { values.append(.init(kind: file.kind, filename: file.filename, mimeType: file.mimeType, documentType: file.documentType, blob: blob)) } }
            return values.map { .init(attachment: $0, sourceMessageID: source, savedAt: Int64((message.timestamp.timeIntervalSince1970 * 1000).rounded())) }
        }
    }
}
#endif
