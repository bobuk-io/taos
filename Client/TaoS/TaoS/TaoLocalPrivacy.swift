//
//  TaoLocalPrivacy.swift
//  TaoS, TaoSiOS, TaoSiOSNotificationService
//
//  What the device keeps outside the sealed store, kept short and close (docs/client.md "Local
//  store encryption", "Remote wipe", "Notifications"):
//
//  - `TaoTemporaryFiles`: decrypted copies made for Quick Look, Share, the video player and the
//    outgoing staging paths. On iOS they live in the App Group (so the notification extension's wipe
//    removes them too) with complete file protection; the decrypted ones go as soon as the last
//    viewer, player or share sheet closes, and when the app goes to the background.
//  - `TaoNotificationPrivacy`: "Hide message text in notifications", read by the iPhone's
//    notification extension from the App Group.
//  - `TaoAPISession`: the one session API requests go through — ephemeral, no URL cache, no
//    cookies, and a signed request never follows a redirect.
//

import Foundation

// MARK: - Temporary files

nonisolated enum TaoTemporaryFiles {
    /// The folders, by their historical names.
    enum Folder: String, CaseIterable, Sendable {
        /// Quick Look, Share, Open With (iOS; the Mac keeps its own scoped store).
        case attachments = "TaoSAttachments"
        /// A received video, decrypted for the player.
        case videoPlayback = "TaoSVideoPlayback"
        /// A movie picked from Photos, copied before it is converted and sent.
        case pickedMovies = "TaoSPickedMovies"
        /// A dropped or shared-in file, copied until it is read.
        case droppedItems = "TaoSDroppedItems"
        /// A pasted file (the Mac).
        case pasted = "TaoSPasted"

        /// Received content, decrypted to be looked at: removed when the viewer closes and when the
        /// app goes to the background. The rest are the person's own outgoing copies, removed when
        /// read and at launch.
        var holdsDecryptedContent: Bool { self == .attachments || self == .videoPlayback }
    }

    /// The App Group folder the iPhone's temporary files live in; the notification extension's wipe
    /// removes it with `TaoS` and `SharedInbox`.
    static let groupFolderName = "TaoSTemp"

    /// Set by the iPhone at launch for a hermetic run (demo, self-test): it never writes into the
    /// App Group, which the real app on the same device shares.
    nonisolated(unsafe) static var isHermetic = false

    /// `<App Group>/TaoSTemp` on the iPhone (the process's `tmp` in a hermetic run or without the
    /// group); the process's `tmp` on the Mac.
    static var root: URL {
        #if os(iOS)
        if !isHermetic, let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TaoNotificationDirectory.appGroup) {
            return group.appendingPathComponent(groupFolderName, isDirectory: true)
        }
        #endif
        return FileManager.default.temporaryDirectory
    }

    static func directory(_ folder: Folder) -> URL {
        root.appendingPathComponent(folder.rawValue, isDirectory: true)
    }

    /// Where an older build kept the same folder: straight in `tmp`. Purged at launch.
    static func legacyDirectory(_ folder: Folder) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(folder.rawValue, isDirectory: true)
    }

    /// Writes made here: atomic, and on the iPhone readable only while the device is unlocked.
    static var writeOptions: Data.WritingOptions {
        #if os(iOS)
        [.atomic, .completeFileProtection]
        #else
        [.atomic]
        #endif
    }

    /// Creates `url` (and its parents); on the iPhone each folder carries complete protection, so a
    /// file copied or exported into it (not written by `writeOptions`) inherits it.
    static func makeDirectory(_ url: URL) throws {
        #if os(iOS)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        #else
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #endif
    }

    /// Removes every decrypted copy (Quick Look, Share, the player), except the files handed to
    /// another app or the pasteboard (`keep`), which go at the next launch.
    static func purgeDecrypted() {
        let kept = TaoTemporaryFileHandOver.paths()
        for folder in Folder.allCases where folder.holdsDecryptedContent {
            remove(directory(folder), keeping: kept)
        }
    }

    /// Everything, at launch: this run's folders and an older build's in `tmp`.
    static func purgeAll() {
        TaoTemporaryFileHandOver.clear()
        for folder in Folder.allCases {
            try? FileManager.default.removeItem(at: directory(folder))
            try? FileManager.default.removeItem(at: legacyDirectory(folder))
        }
    }

    /// Removes `directory`'s items, or — when some of them are kept — every file but those.
    static func remove(_ directory: URL, keeping kept: Set<String>) {
        let fm = FileManager.default
        guard !kept.isEmpty else {
            try? fm.removeItem(at: directory)
            return
        }
        guard let walker = fm.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        var files: [URL] = []
        for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true {
            files.append(url)
        }
        for file in files where !kept.contains(file.standardizedFileURL.path) {
            try? fm.removeItem(at: file)
        }
    }
}

/// Decrypted files handed to something that outlives our viewer — the pasteboard, another app (the
/// Mac's Open With, a share service): kept until the next launch's purge.
nonisolated enum TaoTemporaryFileHandOver {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handedOver: Set<String> = []

    static func keep(_ urls: [URL]) {
        lock.withLock { handedOver.formUnion(urls.map { $0.standardizedFileURL.path }) }
    }

    static func paths() -> Set<String> {
        lock.withLock { handedOver }
    }

    static func clear() {
        lock.withLock { handedOver.removeAll() }
    }
}

/// Counts what is showing decrypted files right now — a media viewer, Quick Look, a share sheet, a
/// video player. When the last one closes, or the app goes to the background with none open, the
/// decrypted copies go (docs/client.md "Local store encryption", temporary files).
@MainActor
enum TaoTemporaryFileViewers {
    private(set) static var open = 0
    /// Runs the purge; the models replace it to drop their URL caches too. Tests count calls.
    static var purge: @MainActor () -> Void = { TaoTemporaryFiles.purgeDecrypted() }

    static func begin() {
        open += 1
    }

    static func end() {
        guard open > 0 else { return }
        open -= 1
        if open == 0 { purge() }
    }

    /// The app went to the background: nothing open, nothing decrypted left behind.
    static func appDidEnterBackground() {
        if open == 0 { purge() }
    }

    #if DEBUG
    static func resetForTesting() {
        open = 0
        purge = { TaoTemporaryFiles.purgeDecrypted() }
    }
    #endif
}

// MARK: - Notification text

/// "Hide message text in notifications" (Settings › Notifications on the iPhone): the extension
/// writes the sender and `push.new_message`, never the message. Kept in the App Group's defaults
/// so the extension reads it; off unless the person turns it on.
nonisolated enum TaoNotificationPrivacy {
    static let hideTextKey = "TaoHideNotificationText"

    static var defaults: UserDefaults {
        UserDefaults(suiteName: TaoNotificationDirectory.appGroup) ?? .standard
    }

    static func hidesText(_ defaults: UserDefaults = TaoNotificationPrivacy.defaults) -> Bool {
        defaults.bool(forKey: hideTextKey)
    }

    static func setHidesText(_ hide: Bool, _ defaults: UserDefaults = TaoNotificationPrivacy.defaults) {
        defaults.set(hide, forKey: hideTextKey)
    }

    /// The category every message notification carries, whose `hiddenPreviewsBodyPlaceholder` is
    /// what the system shows when it hides previews (locked phone, "Show Previews: Never").
    static let messageCategory = "taos.message"
}

// MARK: - API session

/// The one `URLSession` for broker API requests: ephemeral (nothing on
/// disk), no URL cache, no cookies, and a signed request is never redirected — a `3xx` comes back as
/// the answer, so the signature and its body never reach another host or path.
nonisolated enum TaoAPISession {
    static let shared: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        // Protocols registered with `URLProtocol.registerClass` reach `URLSession.shared` only; the
        // bridge hands them the requests of this session too (the hermetic backstop, test brokers).
        configuration.protocolClasses = [TaoAPISessionProtocolBridge.self] + (configuration.protocolClasses ?? [])
        return URLSession(configuration: configuration, delegate: TaoAPISessionDelegate(), delegateQueue: nil)
    }()

    /// Whether a request carries the account's signature.
    static func isSigned(_ request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "x-tao-signature") != nil
    }

    // MARK: Registered protocols

    private static let lock = NSLock()
    nonisolated(unsafe) private static var registered: [URLProtocol.Type] = []

    /// Makes this session's requests go through `protocolClass` as well (the hermetic backstop,
    /// test brokers); idempotent.
    static func register(_ protocolClass: URLProtocol.Type) {
        lock.withLock {
            guard !registered.contains(where: { $0 == protocolClass }) else { return }
            registered.insert(protocolClass, at: 0)
        }
    }

    static func unregister(_ protocolClass: URLProtocol.Type) {
        lock.withLock { registered.removeAll { $0 == protocolClass } }
    }

    static func handler(for request: URLRequest) -> URLProtocol.Type? {
        lock.withLock { registered.first { $0.canInit(with: request) } }
    }
}

/// Refuses every redirect of a signed request; an unsigned one (`server-info`, registration) follows
/// as before.
nonisolated final class TaoAPISessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    // The completion-handler form: the async one's @objc thunk crashes on a redirect under the apps'
    // NonisolatedNonsendingByDefault (as TaoLinkPreviewFetcher's did, 2026-12-08).
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let original = task.originalRequest, !TaoAPISession.isSigned(original) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// Hands a request of `TaoAPISession` to a protocol registered there, as `URLSession.shared` would.
nonisolated final class TaoAPISessionProtocolBridge: URLProtocol, @unchecked Sendable {
    private var inner: URLProtocol?

    override class func canInit(with request: URLRequest) -> Bool {
        TaoAPISession.handler(for: request) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = TaoAPISession.handler(for: request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let inner = handler.init(request: request, cachedResponse: nil, client: TaoAPISessionForwardingClient(outer: self))
        self.inner = inner
        inner.startLoading()
    }

    override func stopLoading() {
        inner?.stopLoading()
        inner = nil
    }
}

/// The inner protocol's client: every callback goes to the session's client in the bridge's name.
nonisolated private final class TaoAPISessionForwardingClient: NSObject, URLProtocolClient, @unchecked Sendable {
    private weak var outer: URLProtocol?

    init(outer: URLProtocol) {
        self.outer = outer
    }

    func urlProtocol(_ protocol: URLProtocol, wasRedirectedTo request: URLRequest, redirectResponse: URLResponse) {
        guard let outer else { return }
        outer.client?.urlProtocol(outer, wasRedirectedTo: request, redirectResponse: redirectResponse)
    }

    func urlProtocol(_ protocol: URLProtocol, cachedResponseIsValid cachedResponse: CachedURLResponse) {
        guard let outer else { return }
        outer.client?.urlProtocol(outer, cachedResponseIsValid: cachedResponse)
    }

    func urlProtocol(_ protocol: URLProtocol, didReceive response: URLResponse, cacheStoragePolicy policy: URLCache.StoragePolicy) {
        guard let outer else { return }
        outer.client?.urlProtocol(outer, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    func urlProtocol(_ protocol: URLProtocol, didLoad data: Data) {
        guard let outer else { return }
        outer.client?.urlProtocol(outer, didLoad: data)
    }

    func urlProtocolDidFinishLoading(_ protocol: URLProtocol) {
        guard let outer else { return }
        outer.client?.urlProtocolDidFinishLoading(outer)
    }

    func urlProtocol(_ protocol: URLProtocol, didFailWithError error: Error) {
        guard let outer else { return }
        outer.client?.urlProtocol(outer, didFailWithError: error)
    }

    func urlProtocol(_ protocol: URLProtocol, didReceive challenge: URLAuthenticationChallenge) {
        guard let outer else { return }
        outer.client?.urlProtocol(outer, didReceive: challenge)
    }

    func urlProtocol(_ protocol: URLProtocol, didCancel challenge: URLAuthenticationChallenge) {
        guard let outer else { return }
        outer.client?.urlProtocol(outer, didCancel: challenge)
    }
}
