import SwiftUI

@MainActor
protocol TaoSavedFilesHost: TaoMiniAppHost, TaoFileVaultHost {
    var fileVault: TaoFileVaultController { get }
    func ensureSavedMessagesContact()
    func openSavedMessages()
    func persistOfflinePinMetadata(_ reference: TaoEncryptedFileReference) throws
    func offlinePinWasRemoved()
}
#if os(macOS)
extension TaoClientModel: TaoSavedFilesHost {}
extension TaoImageAttachment {
    func resolved(with bytes: Data) -> Self { var result = self; result.data = bytes; result.blob = nil; return result }
    func loadedForInteraction(using load: (TaoEncryptedFileReference) async throws -> Data) async throws -> Self {
        let result: Self
        if let blob { result = resolved(with: try await load(blob)) } else { result = self }
        guard result.image != nil else { throw TaoClientError.invalidImage }
        return result
    }
}
extension TaoClientModel {
    func imageForInteraction(_ image: TaoImageAttachment) async throws -> TaoImageAttachment {
        try await image.loadedForInteraction { try await bytesForRemoteAttachment($0) }
    }
}
extension TaoAudioAttachment {
    func resolved(with bytes: Data) -> Self { var result = self; result.data = bytes; result.blob = nil; return result }
}
#else
extension TaoIOSModel: TaoSavedFilesHost {}
extension TaoIOSImageAttachment {
    func resolved(with bytes: Data) -> Self { var result = self; result.data = bytes; result.blob = nil; return result }
    func loadedForInteraction(using load: (TaoEncryptedFileReference) async throws -> Data) async throws -> Self {
        let result: Self
        if let blob { result = resolved(with: try await load(blob)) } else { result = self }
        guard result.image != nil else { throw TaoClientError.invalidImage }
        return result
    }
}
extension TaoIOSModel {
    func imageForInteraction(_ image: TaoIOSImageAttachment) async throws -> TaoIOSImageAttachment {
        try await image.loadedForInteraction { try await bytesForRemoteAttachment($0) }
    }
}
extension TaoIOSAudioAttachment {
    func resolved(with bytes: Data) -> Self { var result = self; result.data = bytes; result.blob = nil; return result }
}
#endif

nonisolated struct TaoSavedClientSession: Equatable, Sendable {
    let accountID: String
    let serverURL: String
    let deviceID: String
}

extension TaoSavedFilesHost {
    var savedClientSession: TaoSavedClientSession? {
        account.map { TaoSavedClientSession(accountID: $0.accountID, serverURL: serverURL, deviceID: deviceID) }
    }
    func validateSavedClientSession(_ session: TaoSavedClientSession) throws {
        try Task.checkCancellation()
        guard savedClientSession == session else { throw CancellationError() }
    }
    var fileCacheScope: String? {
        account.map { TaoRemoteFileCache.scope(server: serverURL, account: $0.accountID) }
    }

    func bytesForRemoteAttachment(_ reference: TaoEncryptedFileReference,
                                  progress: (@Sendable (Double) -> Void)? = nil) async throws -> Data {
        guard let account else { throw TaoClientError.missingAccount }
        let server = serverURL
        var local = reference
        local.cacheScope = TaoRemoteFileCache.scope(server: server, account: account.accountID)
        let candidate = local
        let files = scope.files
        if let bytes = await Task.detached(priority: .userInitiated, operation: { candidate.cachedData(in: files) }).value {
            guard self.account?.accountID == account.accountID, serverURL == server else { throw CancellationError() }
            return bytes
        }
        // A download this call runs hands back the plaintext it verified, so it is not read back from
        // the cache and opened a second time; one joined to a transfer another view started (a
        // video bubble's prefetch) reads the cache that transfer filled.
        if let bytes = try await downloadRemoteAttachment(reference, account: account, server: server, progress: progress) {
            return bytes
        }
        guard let bytes = await Task.detached(priority: .userInitiated, operation: { candidate.cachedData(in: files) }).value else {
            throw TaoClientError.invalidFile
        }
        return bytes
    }

    /// Streams a remote encrypted attachment to `destination` on disk part-by-part so large multipart
    /// files and videos never materialize their full plaintext in RAM.
    func writeRemoteAttachment(_ reference: TaoEncryptedFileReference,
                               to destination: URL,
                               progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard let account else { throw TaoClientError.missingAccount }
        let server = serverURL
        var local = reference
        local.cacheScope = TaoRemoteFileCache.scope(server: server, account: account.accountID)
        let candidate = local
        let files = scope.files
        if try await Task.detached(priority: .userInitiated, operation: { try candidate.writeCachedPlaintext(to: destination, from: files) }).value {
            guard self.account?.accountID == account.accountID, serverURL == server else { throw CancellationError() }
            progress?(1)
            return
        }
        try await downloadRemoteAttachmentToCache(reference, account: account, server: server, progress: progress)
        let wrote = try await Task.detached(priority: .userInitiated, operation: { try candidate.writeCachedPlaintext(to: destination, from: files) }).value
        guard wrote else { throw TaoClientError.invalidFile }
    }

    /// Whether the file's ciphertext is already in this account's cache; reads and decrypts nothing.
    func remoteAttachmentIsCached(_ reference: TaoEncryptedFileReference) async -> Bool {
        guard let cacheScope = fileCacheScope else { return false }
        let files = scope.files
        return await Task.detached(priority: .utility) { files.contains(scope: cacheScope, reference: reference) }.value
    }

    /// Puts the file's ciphertext in the cache unless it is there, without decrypting it into memory:
    /// a video bubble does this as it comes on screen, so the player starts at once.
    func prefetchRemoteAttachment(_ reference: TaoEncryptedFileReference,
                                  progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard let account else { throw TaoClientError.missingAccount }
        guard await !remoteAttachmentIsCached(reference) else { return }
        try await downloadRemoteAttachmentToCache(reference, account: account, server: serverURL, progress: progress)
    }

    private func downloadRemoteAttachmentToCache(_ reference: TaoEncryptedFileReference, account: TaoAccount, server: String,
                                                 progress: (@Sendable (Double) -> Void)?) async throws {
        try validateMiniAppNetwork()
        let deviceID = deviceID
        let key = TaoRemoteFileCache.scope(server: server, account: account.accountID) + "/" + reference.fileID
        try await TaoRemoteFileDownloads.shared.join(key, progress: progress) { report in
            _ = try await TaoServerClient(serverURL: server, scope: self.scope).fetchEncryptedFileToCache(reference, account: account,
                deviceID: deviceID, progress: report)
        }
        guard self.account?.accountID == account.accountID, serverURL == server else { throw CancellationError() }
    }

    /// One transfer per file (`TaoRemoteFileDownloads`): a bubble and the player opened on it share it.
    /// The plaintext, when this call started the transfer; nil when it joined one already running.
    @discardableResult
    private func downloadRemoteAttachment(_ reference: TaoEncryptedFileReference, account: TaoAccount, server: String,
                                          progress: (@Sendable (Double) -> Void)?) async throws -> Data? {
        try validateMiniAppNetwork()
        let deviceID = deviceID
        let key = TaoRemoteFileCache.scope(server: server, account: account.accountID) + "/" + reference.fileID
        let fetched = TaoFetchedPlaintext()
        try await TaoRemoteFileDownloads.shared.join(key, progress: progress) { report in
            fetched.data = try await TaoServerClient(serverURL: server, scope: self.scope).fetchEncryptedFileData(reference, account: account,
                deviceID: deviceID, progress: report).data
        }
        guard self.account?.accountID == account.accountID, serverURL == server else { throw CancellationError() }
        return fetched.data
    }
}

/// Carries a download's plaintext out of the shared transfer that produced it, to the call that
/// started it.
private nonisolated final class TaoFetchedPlaintext: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    var data: Data? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// One download per file at a time. A video bubble starts fetching its file as it comes on screen;
/// the player opened on it a moment later joins that transfer, and hears its progress, instead of
/// starting a second one. A transfer stops once nobody has waited for it during `grace` (every
/// bubble scrolled away, no player open); the next request starts afresh.
@MainActor
final class TaoRemoteFileDownloads {
    static let shared = TaoRemoteFileDownloads()

    /// A transfer left alone runs on this long before it stops, so the bubble handing over to the
    /// player opening over it (which may hide the bubble first) or a quick scroll back keeps it.
    private let grace: Duration

    init(grace: Duration = .seconds(2)) { self.grace = grace }

    /// How many transfers are running, for tests.
    var running: Int { transfers.count }

    @MainActor
    private final class Transfer {
        struct Waiter {
            let continuation: CheckedContinuation<Void, Error>
            let progress: (@Sendable (Double) -> Void)?
        }
        var task: Task<Void, Never>?
        var fraction: Double = 0
        var waiters: [UUID: Waiter] = [:]

        func report(_ value: Double) {
            fraction = value
            for waiter in waiters.values { waiter.progress?(value) }
        }
    }

    private var transfers: [String: Transfer] = [:]

    func join(_ key: String, progress: (@Sendable (Double) -> Void)?,
              operation: @escaping @Sendable (_ report: @escaping @Sendable (Double) -> Void) async throws -> Void) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let transfer = transfers[key] ?? start(key, operation: operation)
                transfer.waiters[id] = Transfer.Waiter(continuation: continuation, progress: progress)
                if transfer.fraction > 0 { progress?(transfer.fraction) }
            }
        } onCancel: {
            Task { @MainActor in self.leave(key, id) }
        }
    }

    private func start(_ key: String,
                       operation: @escaping @Sendable (_ report: @escaping @Sendable (Double) -> Void) async throws -> Void) -> Transfer {
        let transfer = Transfer()
        transfers[key] = transfer
        transfer.task = Task {
            let result: Result<Void, Error>
            do {
                try await operation { value in Task { @MainActor in transfer.report(value) } }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            finish(key, transfer, result)
        }
        return transfer
    }

    private func finish(_ key: String, _ transfer: Transfer, _ result: Result<Void, Error>) {
        if transfers[key] === transfer { transfers[key] = nil }
        let waiters = transfer.waiters.values
        transfer.waiters = [:]
        for waiter in waiters { waiter.continuation.resume(with: result) }
    }

    private func leave(_ key: String, _ id: UUID) {
        guard let transfer = transfers[key], let waiter = transfer.waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(throwing: CancellationError())
        guard transfer.waiters.isEmpty else { return }
        Task {
            try? await Task.sleep(for: grace)
            guard transfer.waiters.isEmpty, transfers[key] === transfer else { return }
            transfers[key] = nil
            transfer.task?.cancel()
        }
    }
}

/// A server-held photo or voice message, fetched as soon as it is on screen (docs/client.md
/// "Attachments"): a spinner holds its place meanwhile, and a failed download offers Try Again.
/// Merely constructing a timeline/search row downloads nothing — only showing this view does;
/// the plaintext stays in view memory.
struct TaoLazyRemoteAttachment<Model: TaoSavedFilesHost, Content: View>: View {
    @Bindable var model: Model
    let reference: TaoEncryptedFileReference
    let filename: String
    /// An album tile (docs/client-ui.md §4.9 "Album"): a square placeholder while it downloads, a
    /// retry glyph after a failure, and no offline pin under it — the tile has no room for one.
    var compact = false
    let content: (Data) -> Content
    init(model: Model, reference: TaoEncryptedFileReference, filename: String, compact: Bool = false,
         @ViewBuilder content: @escaping (Data) -> Content) {
        self.model = model; self.reference = reference; self.filename = filename; self.compact = compact
        self.content = content
    }
    @State private var bytes: Data?
    @State private var loadedKey: String?
    @State private var failed = false
    @State private var attempt = 0

    private var key: String { (model.fileCacheScope ?? "") + reference.fileID }

    var body: some View {
        if compact {
            Group {
                if let bytes, loadedKey == key { content(bytes) }
                else {
                    TaoAlbumTilePlaceholder(failed: failed)
                        .onTapGesture {
                            guard failed else { return }
                            failed = false
                            attempt += 1
                        }
                        .accessibilityLabel(Text(filename))
                }
            }
            .task(id: "\(key)#\(attempt)") { await load() }
        } else {
            full
        }
    }

    private var full: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let bytes, loadedKey == key { content(bytes) }
            else {
                Button {
                    failed = false
                    attempt += 1
                } label: {
                    HStack {
                        if failed { Image(systemName: "arrow.clockwise") }
                        else { ProgressView().controlSize(.small) }
                        VStack(alignment: .leading) {
                            Text(filename).lineLimit(1)
                            (failed ? Text("Try Again") : Text("Downloading…")).font(.caption)
                        }
                    }.padding(8)
                }.buttonStyle(.plain).disabled(!failed)
            }
            TaoOfflineFileButton(model: model, reference: reference)
        }
        .task(id: "\(key)#\(attempt)") { await load() }
    }

    private func load() async {
        let key = key
        guard loadedKey != key || bytes == nil else { return }
        bytes = nil
        failed = false
        do {
            let loaded = try await model.bytesForRemoteAttachment(reference)
            guard !Task.isCancelled, self.key == key else { return }
            bytes = loaded
            loadedKey = key
        } catch where taoMiniAppIsCancellation(error) {
        } catch {
            guard !Task.isCancelled, self.key == key else { return }
            failed = true
        }
    }
}

struct TaoSavedMessagesButton<Model: TaoSavedFilesHost>: View {
    @Bindable var model: Model
    var body: some View {
        Button { model.openSavedMessages() } label: { Label("Saved Messages", systemImage: "bookmark.fill") }
            .disabled(model.account == nil)
            .task(id: model.account?.accountID) { model.ensureSavedMessagesContact() }
    }
}

struct TaoOfflineFileButton<Model: TaoSavedFilesHost>: View {
    @Bindable var model: Model
    let reference: TaoEncryptedFileReference
    @State private var pinned = false
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        Button {
            guard let account = model.account, let cacheScope = model.fileCacheScope, let session = model.savedClientSession else { return }
            let wasPinned = pinned
            busy = true
            Task { @MainActor in
                do {
                    try model.validateSavedClientSession(session)
                    if wasPinned {
                        try model.scope.files.setPinned(false, scope: cacheScope, reference: reference)
                        model.offlinePinWasRemoved()
                    } else {
                        var local = reference; local.cacheScope = cacheScope
                        if local.cachedData(in: model.scope.files) == nil { try model.validateMiniAppNetwork() }
                        _ = try await TaoServerClient(serverURL: model.serverURL, scope: model.scope).fetchEncryptedFile(reference,
                            account: account, deviceID: session.deviceID)
                        try model.validateSavedClientSession(session)
                        // Commit the ciphertext pin only AFTER its key/message metadata is durable.
                        // A failed or canceled operation cannot undo another view's existing pin.
                        try model.persistOfflinePinMetadata(reference)
                        try model.scope.files.setPinned(true, scope: cacheScope, reference: reference)
                    }
                    pinned = model.scope.files.isPinned(scope: cacheScope, reference: reference)
                } catch where taoMiniAppIsCancellation(error) {}
                catch { self.error = error.localizedDescription }
                busy = false
            }
        } label: {
            if busy { ProgressView().controlSize(.small) }
            else { Image(systemName: "airplane").foregroundStyle(pinned ? TaoUIColor.accent : .secondary) }
        }
        .buttonStyle(.plain)
        .frame(minWidth: 32, minHeight: 32)
        .disabled(busy)
        .help(pinned ? String(localized: "Available Offline") : String(localized: "Keep Offline"))
        .accessibilityLabel(pinned ? String(localized: "Remove Offline Pin") : String(localized: "Keep Offline"))
        .task(id: model.fileCacheScope) {
            pinned = model.fileCacheScope.map { model.scope.files.isPinned(scope: $0, reference: reference) } ?? false
        }
        .alert("File", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }
}

struct TaoFileCacheSettings<Model: TaoSavedFilesHost>: View {
    @Bindable var model: Model
    @State private var policy = TaoFileCachePolicy()
    @State private var error: String?
    var body: some View {
        Section("File Cache") {
            Picker("Keep Unpinned Files", selection: $policy.maxAgeDays) {
                ForEach([1, 7, 30, 90, 365], id: \.self) { Text("\($0) days").tag($0) }
            }
            Picker("Storage Limit", selection: $policy.maxBytes) {
                ForEach([128, 512, 1024, 5120], id: \.self) { size in
                    Text(ByteCountFormatter.string(fromByteCount: Int64(size) * 1024 * 1024, countStyle: .binary)).tag(Int64(size) * 1024 * 1024)
                }
            }
            Text("Files marked with an airplane stay on this device and are excluded from automatic cleanup.")
                .font(.footnote).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(TaoUIColor.destructive) }
        }
        .disabled(model.account == nil)
        .task(id: model.fileCacheScope) {
            if let cacheScope = model.fileCacheScope { policy = model.scope.files.policy(scope: cacheScope) }
        }
        .onChange(of: policy) { _, value in
            guard let cacheScope = model.fileCacheScope else { return }
            do { try model.scope.files.setPolicy(value, scope: cacheScope) }
            catch { self.error = error.localizedDescription }
        }
    }
}
