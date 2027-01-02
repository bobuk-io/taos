//
//  TaoServerClient.swift
//  TaoS
//
//  Shared HTTP client for TaoS server requests.
//

import Foundation
import CryptoKit
import SwiftUI
import UserNotifications
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

nonisolated enum TaoAIAction: String, Codable, Hashable, Sendable {
    case translate
    case extractTasks

    var prompt: String {
        switch self {
        case .translate:
            let languageCode = Locale.current.language.languageCode?.identifier ?? "en"
            let language = Locale.current.localizedString(forLanguageCode: languageCode) ?? "English"
            return "Translate the supplied message into \(language). Preserve its meaning, tone, names, and formatting. Return only the translation."
        case .extractTasks:
            return "Extract actionable tasks and any dates or deadlines from the supplied text. Reply in concise Markdown as a checklist. Do not invent tasks or dates. If there are no actionable tasks, say so."
        }
    }

    var title: String {
        switch self {
        case .translate: String(localized: "Translate")
        case .extractTasks: String(localized: "Extract Tasks")
        }
    }
}

nonisolated struct TaoAIRequest: Identifiable, Hashable, Sendable {
    var id = UUID()
    var action: TaoAIAction
    var text: String
}

nonisolated struct TaoAICompleteRequest: Encodable, Sendable {
    var model = "openai/gpt-4o-mini"
    var prompt: String
    var text: String
}

nonisolated struct TaoAICompleteResponse: Decodable, Sendable {
    var model: String
    var text: String
}

nonisolated struct TaoMiniAppStateUpdate: Encodable, Sendable {
    var expectedVersion: Int64
    var state: [String: TaoJSONValue]

    enum CodingKeys: String, CodingKey {
        case expectedVersion = "expected_version"
        case state
    }
}

nonisolated struct TaoMiniAppEventRequest: Encodable, Sendable {
    var eventID: String
    var event: [String: TaoJSONValue]

    enum CodingKeys: String, CodingKey {
        case eventID = "event_id"
        case event
    }
}

nonisolated struct TaoMiniAppEventResponse: Decodable, Sendable {
    var eventID: String
    enum CodingKeys: String, CodingKey { case eventID = "event_id" }
}

nonisolated struct TaoMiniAppLaunchResponse: Decodable, Sendable {
    var ticket: String
    var expiresAt: Int64
    var url: String

    enum CodingKeys: String, CodingKey {
        case ticket
        case expiresAt = "expires_at"
        case url
    }
}

nonisolated struct TaoMiniAppSummary: Decodable, Identifiable, Hashable, Sendable {
    var instanceID: String
    var title: String
    var botAccountID: String
    var createdAt: Int64
    var pinnedAt: Int64?
    var iconSHA256: String? = nil
    var position: Int64? = nil // Older launchpad servers do not send a rank.
    var id: String { instanceID }
    enum CodingKeys: String, CodingKey {
        case instanceID = "instance_id", title, botAccountID = "bot_account_id"
        case createdAt = "created_at", pinnedAt = "pinned_at", iconSHA256 = "icon_sha256", position
    }

    static func reorderedIDs(_ apps: [Self], moving id: String, to target: String) -> [String]? {
        guard let source = apps.firstIndex(where: { $0.id == id }),
              let destination = apps.firstIndex(where: { $0.id == target }), source != destination,
              (apps[source].pinnedAt != nil) == (apps[destination].pinnedAt != nil) else { return nil }
        var ids = apps.map(\.id)
        ids.insert(ids.remove(at: source), at: destination)
        return ids
    }
}

nonisolated struct TaoMiniAppOrderRequest: Encodable, Sendable {
    var instanceIDs: [String]
    enum CodingKeys: String, CodingKey { case instanceIDs = "instance_ids" }
}

nonisolated struct TaoMiniAppDeleteResponse: Decodable, Sendable {
    var deletedInstanceID: String
    enum CodingKeys: String, CodingKey { case deletedInstanceID = "deleted_instance_id" }
}

nonisolated struct TaoMiniAppListResponse: Decodable, Sendable {
    var instances: [TaoMiniAppSummary]
}

nonisolated struct TaoMiniAppPinRequest: Encodable, Sendable { var pinned: Bool }

nonisolated struct TaoMiniAppLaunch: Identifiable, Hashable, Sendable {
    var instanceID: String
    var title: String
    var url: URL
    var id: String { instanceID }
}

nonisolated struct TaoMiniAppStateResponse: Decodable, Sendable {
    var instanceID: String
    var state: [String: TaoJSONValue]
    var version: Int64

    enum CodingKeys: String, CodingKey {
        case instanceID = "instance_id"
        case state
        case version
    }
}

nonisolated struct TaoServerClient {
    var serverURL: String
    /// The canon and the clock requests are signed with (docs/protocol.md "Request canon v2", "The
    /// device's clock").
    var clock: TaoRequestClock { scope.clock }
    /// The space of the account that asks: its clock, its key chains, its file cache.
    let scope: TaoAppScope

    init(serverURL: String, scope: TaoAppScope) {
        self.serverURL = serverURL.hasSuffix("/") ? String(serverURL.dropLast()) : serverURL
        self.scope = scope
    }

    /// Every successful answer sets the clock's offset from `server_time` and says whether this
    /// broker takes the v2 canon.
    func serverInfo() async throws -> ServerInfoPayload {
        let info: ServerInfoPayload = try await request(method: "GET", path: "/v1/server-info", body: Data(), headers: [:])
        clock.noteServerInfo(info, serverURL: serverURL)
        return info
    }

    /// Settings › Server Info (docs/protocol.md "Server stats"): the public answer, its counts from
    /// the signed `GET /v1/server-info/stats` when the broker lists `signed-stats`. `countsKnown` is
    /// false while that read fails (or there is no account to sign it): the public counts are zeros
    /// then, and the page shows "—" (docs/client-ui.md §4.17).
    func serverInfoWithStats(account: TaoAccount?, deviceID: String) async throws -> (info: ServerInfoPayload, countsKnown: Bool) {
        var info = try await serverInfo()
        guard info.capabilities?.contains(Self.signedStatsCapability) == true else { return (info, true) }
        guard let account,
              let stats: ServerStatsPayload = try? await signedRequest(method: "GET", path: "/v1/server-info/stats", body: Data(),
                                                                        account: account, deviceID: deviceID) else {
            return (info, false)
        }
        info.stats = stats
        return (info, true)
    }

    static let signedStatsCapability = "signed-stats"

    /// docs/protocol.md "Invites": whether this broker registers new accounts only by invitation.
    func registersByInvite() async throws -> Bool {
        try await serverInfo().registersByInvite
    }

    /// `GET /v1/invites/{code}`: public, answered `200` whether or not the code is good.
    func lookUpInvite(code: String) async throws -> TaoInviteLookupPayload {
        guard TaoInviteLink.isCode(code) else { return TaoInviteLookupPayload(valid: false) }
        return try await request(method: "GET", path: "/v1/invites/\(code)", body: Data(), headers: [:])
    }

    func completeAI(
        action: TaoAIAction,
        text: String,
        account: TaoAccount,
        deviceID: String
    ) async throws -> TaoAICompleteResponse {
        try await signedJSON(
            method: "POST",
            path: "/v1/ai/complete",
            payload: TaoAICompleteRequest(prompt: action.prompt, text: text),
            account: account,
            deviceID: deviceID
        )
    }

    func launchMiniApp(
        instanceID: String,
        account: TaoAccount,
        deviceID: String
    ) async throws -> TaoMiniAppLaunchResponse {
        guard let segment = taoPathSegment(instanceID) else { throw TaoClientError.invalidURL }
        let info = try await serverInfo()
        guard info.capabilities?.contains("mini-apps") == true else {
            throw TaoClientError.server(String(localized: "This TaoS server does not support Mini Apps yet."))
        }
        return try await signedRequest(
            method: "POST",
            path: "/v1/mini-apps/\(segment)/launch",
            body: Data(),
            account: account,
            deviceID: deviceID
        )
    }

    func miniAppIcon(instanceID: String, hash: String, account: TaoAccount, deviceID: String) async throws -> Data {
        guard instanceID.range(of: "^[A-Za-z0-9_-]{8,128}$", options: .regularExpression) != nil,
              let url = URL(string: serverURL + "/v1/mini-apps/\(instanceID)/icon") else { throw TaoClientError.invalidURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let path = "/v1/mini-apps/\(instanceID)/icon"
        for (name, value) in try account.signedHeaders(method: "GET", path: path, body: Data(), deviceID: deviceID, url: url, clock: clock) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (data, response) = try await TaoAPISession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TaoClientError.invalidResponse }
        if http.statusCode != 200, let security = Self.securityError(status: http.statusCode, body: data) {
            throw security
        }
        guard http.statusCode == 200,
              ["image/png", "image/jpeg", "image/webp"].contains(http.mimeType ?? ""),
              data.count <= 65536,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == hash else { throw TaoClientError.invalidResponse }
        return data
    }

    func miniApps(account: TaoAccount, deviceID: String) async throws -> TaoMiniAppListResponse {
        try await signedRequest(method: "GET", path: "/v1/mini-apps", body: Data(), account: account, deviceID: deviceID)
    }

    func orderMiniApps(instanceIDs: [String], account: TaoAccount, deviceID: String) async throws -> TaoMiniAppListResponse {
        try await signedJSON(method: "PUT", path: "/v1/mini-apps/order",
            payload: TaoMiniAppOrderRequest(instanceIDs: instanceIDs), account: account, deviceID: deviceID)
    }

    func deleteMiniApp(instanceID: String, account: TaoAccount, deviceID: String) async throws -> TaoMiniAppDeleteResponse {
        guard instanceID.range(of: "^[A-Za-z0-9_-]{8,128}$", options: .regularExpression) != nil else { throw TaoClientError.invalidURL }
        return try await signedRequest(method: "DELETE", path: "/v1/mini-apps/\(instanceID)",
            body: Data(), account: account, deviceID: deviceID)
    }

    func pinMiniApp(instanceID: String, pinned: Bool, account: TaoAccount, deviceID: String) async throws -> TaoMiniAppSummary {
        guard instanceID.count >= 8, instanceID.count <= 128,
              instanceID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            throw TaoClientError.invalidURL
        }
        return try await signedJSON(method: "PUT", path: "/v1/mini-apps/\(instanceID)/pin",
            payload: TaoMiniAppPinRequest(pinned: pinned), account: account, deviceID: deviceID)
    }

    func miniAppState(
        instanceID: String,
        account: TaoAccount,
        deviceID: String
    ) async throws -> TaoMiniAppStateResponse {
        guard let segment = taoPathSegment(instanceID) else { throw TaoClientError.invalidURL }
        return try await signedRequest(
            method: "GET",
            path: "/v1/mini-apps/\(segment)/state",
            body: Data(),
            account: account,
            deviceID: deviceID
        )
    }

    func setMiniAppState(
        instanceID: String,
        state: [String: TaoJSONValue],
        expectedVersion: Int64,
        account: TaoAccount,
        deviceID: String
    ) async throws -> TaoMiniAppStateResponse {
        guard let segment = taoPathSegment(instanceID) else { throw TaoClientError.invalidURL }
        return try await signedJSON(
            method: "PUT",
            path: "/v1/mini-apps/\(segment)/state",
            payload: TaoMiniAppStateUpdate(expectedVersion: expectedVersion, state: state),
            account: account,
            deviceID: deviceID
        )
    }

    func sendMiniAppEvent(
        instanceID: String,
        eventID: String,
        event: [String: TaoJSONValue],
        account: TaoAccount,
        deviceID: String
    ) async throws {
        guard let segment = taoPathSegment(instanceID) else { throw TaoClientError.invalidURL }
        let _: TaoMiniAppEventResponse = try await signedJSON(
            method: "POST",
            path: "/v1/mini-apps/\(segment)/events",
            payload: TaoMiniAppEventRequest(eventID: eventID, event: event),
            account: account,
            deviceID: deviceID
        )
    }

    func unsignedJSON<T: Decodable, U: Encodable>(
        method: String,
        path: String,
        payload: U
    ) async throws -> T {
        try await request(method: method, path: path, body: try Self.jsonData(payload), headers: [:])
    }

    /// The requests themselves, as an extension of the app makes them too.
    var requests: TaoSignedRequests {
        TaoSignedRequests(serverURL: serverURL, clock: clock, keyChains: scope.keyChains)
    }

    func signedJSON<T: Decodable, U: Encodable>(
        method: String, path: String, payload: U, account: TaoAccount, deviceID: String, signer: TaoRequestSigner? = nil
    ) async throws -> T {
        try await requests.signedJSON(method: method, path: path, payload: payload, account: account, deviceID: deviceID, signer: signer)
    }

    func signedRequest<T: Decodable>(
        method: String, path: String, body: Data, account: TaoAccount, deviceID: String, query: String = "",
        contentType: String = "application/json", signer: TaoRequestSigner? = nil
    ) async throws -> T {
        try await requests.signedRequest(method: method, path: path, body: body, account: account, deviceID: deviceID,
                                         query: query, contentType: contentType, signer: signer)
    }

    func request<T: Decodable>(
        method: String, path: String, body: Data, headers: [String: String], query: String = "",
        contentType: String = "application/json"
    ) async throws -> T {
        try await requests.request(method: method, path: path, body: body, headers: headers, query: query, contentType: contentType)
    }

    static func securityError(status: Int, body: Data) -> TaoClientError? {
        TaoSignedRequests.securityError(status: status, body: body)
    }

    private static func jsonData<T: Encodable>(_ value: T) throws -> Data { try TaoSignedRequests.jsonData(value) }
}

nonisolated func taoMiniAppIsCancellation(_ error: Error) -> Bool {
    error is CancellationError || (error as? URLError)?.code == .cancelled
}

struct TaoMiniAppRefreshSnapshot: Sendable {
    var launchpad: Bool
    var icons: Bool
    var order: Bool
    var instances: [TaoMiniAppSummary]
    /// The server has Mini Apps at all (`mini-apps`): the entry to the launchpad shows, even when
    /// there is no app yet and the launchpad has only its empty state.
    var available = false
}

/// Model-owned work survives a transient toolbar/sheet task disappearing. Coalesce concurrent
/// foreground/pull/button refreshes; a different account/server cancels only its old context.
@MainActor
final class TaoMiniAppRefreshState {
    private(set) var context: String?
    private var generation = UUID()
    private var pending: Task<TaoMiniAppRefreshSnapshot, Error>?

    func reset() {
        pending?.cancel()
        pending = nil
        context = nil
        generation = UUID()
    }

    func load(context key: String,
              fetch: @escaping @MainActor () async throws -> TaoMiniAppRefreshSnapshot) async throws -> TaoMiniAppRefreshSnapshot {
        if context == key, let pending { return try await pending.value }
        pending?.cancel()
        context = key
        let token = UUID()
        generation = token
        let task = Task { @MainActor in
            do { return try await fetch() }
            catch where taoMiniAppIsCancellation(error) && !Task.isCancelled {
                // URLSession can cancel a transient connection independently of user intent.
                await Task.yield()
                return try await fetch()
            }
        }
        pending = task
        defer { if generation == token { pending = nil } }
        return try await task.value
    }
}

@MainActor
protocol TaoMiniAppHost: TaoScopedHost, Observable {
    var serverURL: String { get }
    var account: TaoAccount? { get }
    var deviceID: String { get }
    var miniApps: [TaoMiniAppSummary] { get set }
    /// Whether the main screen shows its Apps entry: the server advertises Mini Apps.
    var supportsMiniApps: Bool { get set }
    var supportsMiniAppLaunchpad: Bool { get set }
    var supportsMiniAppIcons: Bool { get set }
    var supportsMiniAppOrder: Bool { get set }
    var miniAppRefreshState: TaoMiniAppRefreshState { get }
    func validateMiniAppNetwork() throws
    func miniAppBotName(_ accountID: String) -> String
    func miniAppBotAvatar(_ accountID: String) -> Data?
    func launchMiniApp(instanceID: String, title: String) async throws -> TaoMiniAppLaunch
    func miniAppState(instanceID: String) async throws -> TaoMiniAppStateResponse
    func setMiniAppState(instanceID: String, state: [String: TaoJSONValue], expectedVersion: Int64) async throws -> TaoMiniAppStateResponse
    func sendMiniAppEvent(instanceID: String, event: [String: TaoJSONValue]) async throws
    func miniAppLeavingIfDeleted<T>(_ request: @escaping () async throws -> T) async throws -> T
}

extension TaoMiniAppHost {
    /// Whose Mini Apps are on screen: they are read again when the server, account or device changes.
    var miniAppsOwner: String { "\(serverURL)|\(account?.accountID ?? "")|\(deviceID)" }
}

extension TaoMiniAppHost {
    func miniAppLeavingIfDeleted<T>(_ request: @escaping () async throws -> T) async throws -> T {
        try await request()
    }

    /// The app-owned line over an open Mini App (docs/client.md "Mini Apps"): "<app> · <bot> ·
    /// not end-to-end encrypted". The app's name and its bot come from the launchpad's record of the
    /// instance; without one, the button's title and the bot that sent it.
    func miniAppOrigin(instanceID: String, buttonTitle: String, senderAccountID: String?) -> String {
        let record = miniApps.first { $0.id == instanceID }
        let app = record?.title.nilIfEmpty ?? buttonTitle
        let bot = (record?.botAccountID ?? senderAccountID).map(miniAppBotName)
        return ([app] + (bot.map { [$0] } ?? []) + [TaoMiniAppSheet.notEndToEnd]).joined(separator: " · ")
    }

    func refreshMiniApps() async throws {
        try validateMiniAppNetwork()
        guard let account else {
            miniAppRefreshState.reset()
            miniApps = []; supportsMiniApps = false; supportsMiniAppLaunchpad = false; supportsMiniAppIcons = false; supportsMiniAppOrder = false
            return
        }
        let server = serverURL
        let device = deviceID
        let ownerID = account.accountID
        let key = server + "|" + ownerID + "|" + device
        if let previous = miniAppRefreshState.context, previous != key {
            miniApps = []; supportsMiniApps = false; supportsMiniAppLaunchpad = false; supportsMiniAppIcons = false; supportsMiniAppOrder = false
        }
        let result = try await miniAppRefreshState.load(context: key) {
            let client = TaoServerClient(serverURL: server, scope: self.scope)
            let info = try await client.serverInfo()
            let capabilities = Set(info.capabilities ?? [])
            let supported = capabilities.contains("mini-apps-launchpad")
            let instances: [TaoMiniAppSummary]
            if supported {
                instances = try await self.miniAppLeavingIfDeleted {
                    guard let current = self.account, current.accountID == ownerID else { throw TaoClientError.missingAccount }
                    return try await client.miniApps(account: current, deviceID: device).instances
                }
            } else {
                instances = []
            }
            return TaoMiniAppRefreshSnapshot(launchpad: supported, icons: capabilities.contains("mini-apps-icons"),
                order: capabilities.contains("mini-apps-order"), instances: instances,
                available: capabilities.contains("mini-apps"))
        }
        guard serverURL == server, deviceID == device, self.account?.accountID == ownerID else { return }
        // No suspension between flags and list: a view never sees a half-completed refresh.
        supportsMiniApps = result.available || result.launchpad
        supportsMiniAppLaunchpad = result.launchpad
        supportsMiniAppIcons = result.icons
        supportsMiniAppOrder = result.order
        miniApps = result.instances
    }

    func pinMiniApp(_ id: String, pinned: Bool) async throws {
        try validateMiniAppNetwork()
        guard let ownerID = account?.accountID, supportsMiniAppLaunchpad else { throw TaoClientError.missingAccount }
        let server = serverURL
        let result = try await miniAppLeavingIfDeleted {
            guard let current = self.account, current.accountID == ownerID else { throw TaoClientError.missingAccount }
            return try await TaoServerClient(serverURL: server, scope: self.scope).pinMiniApp(instanceID: id, pinned: pinned, account: current, deviceID: self.deviceID)
        }
        guard serverURL == server, self.account?.accountID == ownerID else { return }
        if let index = miniApps.firstIndex(where: { $0.id == id }) { miniApps[index] = result }
        else { miniApps.insert(result, at: 0) }
        if supportsMiniAppOrder { try await refreshMiniApps() }
    }

    func orderMiniApps(_ ids: [String]) async throws {
        try validateMiniAppNetwork()
        guard let ownerID = account?.accountID, supportsMiniAppOrder else { throw TaoClientError.missingAccount }
        let server = serverURL
        let result = try await miniAppLeavingIfDeleted {
            guard let current = self.account, current.accountID == ownerID else { throw TaoClientError.missingAccount }
            return try await TaoServerClient(serverURL: server, scope: self.scope).orderMiniApps(instanceIDs: ids, account: current, deviceID: self.deviceID)
        }
        guard serverURL == server, self.account?.accountID == ownerID else { return }
        miniApps = result.instances
    }

    func deleteMiniApp(_ id: String) async throws {
        try validateMiniAppNetwork()
        guard let ownerID = account?.accountID, supportsMiniAppOrder else { throw TaoClientError.missingAccount }
        let server = serverURL
        _ = try await miniAppLeavingIfDeleted {
            guard let current = self.account, current.accountID == ownerID else { throw TaoClientError.missingAccount }
            return try await TaoServerClient(serverURL: server, scope: self.scope).deleteMiniApp(instanceID: id, account: current, deviceID: self.deviceID)
        }
        guard serverURL == server, self.account?.accountID == ownerID else { return }
        miniApps.removeAll { $0.id == id }
        try await refreshMiniApps()
    }
}

@MainActor
final class TaoMiniAppIconCache {
    private let cache = NSCache<NSString, NSData>()
    private var pending: [String: Task<Data, Error>] = [:]
    init() { cache.countLimit = 256; cache.totalCostLimit = 16 * 1024 * 1024 }
    func load(key: String, fetch: @escaping @MainActor () async throws -> Data) async throws -> Data {
        if let data = cache.object(forKey: key as NSString) { return data as Data }
        if let task = pending[key] { return try await task.value }
        let task = Task { try await fetch() }
        pending[key] = task
        defer { pending[key] = nil }
        let data = try await task.value
        cache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
        return data
    }
}

struct TaoMiniAppIconView<Model: TaoMiniAppHost>: View {
    @Bindable var model: Model
    let instanceID: String
    let title: String
    var size: CGFloat = 60
    @State private var data: Data?
    private var hash: String? { model.miniApps.first { $0.id == instanceID }?.iconSHA256 }
    private var key: String { model.serverURL + "|" + (model.account?.accountID ?? "") + "|" + (hash ?? "") + "|" + String(model.supportsMiniAppIcons) }
    private var tint: Color {
        let seed = instanceID.utf8.reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 }
        return Color(hue: Double(seed % 360) / 360, saturation: 0.58, brightness: 0.47)
    }
    var body: some View {
        ZStack {
            tint
            if let image { image.resizable().scaledToFill() }
            else { Text(String((model.miniApps.first { $0.id == instanceID }?.title ?? title).trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()).font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(.white) }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.23, style: .continuous))
        .accessibilityHidden(true)
        .task(id: key) {
            data = nil
            guard model.supportsMiniAppIcons, let hash, let account = model.account else { return }
            do {
                try model.validateMiniAppNetwork()
                let server = TaoServerClient(serverURL: model.serverURL, scope: model.scope)
                let device = model.deviceID
                let ownerID = account.accountID
                let result = try await model.scope.miniAppIcons.load(key: key) {
                    try await model.miniAppLeavingIfDeleted {
                        guard let current = model.account, current.accountID == ownerID else { throw TaoClientError.missingAccount }
                        return try await server.miniAppIcon(instanceID: instanceID, hash: hash, account: current, deviceID: device)
                    }
                }
                if !Task.isCancelled { data = result }
            } catch { /* Offline, revoked, changed hash, or decode failure: keep the generated tile. */ }
        }
    }
    private var image: Image? {
        guard let data else { return nil }
        #if os(macOS)
        return NSImage(data: data).map { Image(nsImage: $0) }
        #else
        return UIImage(data: data).map { Image(uiImage: $0) }
        #endif
    }
}

/// The open app's trailing controls. On iOS the icon stands at the top left instead (`TaoMiniAppSheet`'s
/// `titleIcon`), so only the pin is here.
struct TaoMiniAppHeaderControl<Model: TaoMiniAppHost>: View {
    @Bindable var model: Model
    let instanceID: String
    let title: String
    var body: some View {
        #if os(iOS)
        HStack(spacing: 8) {
            TaoMiniAppPinButton(model: model, instanceID: instanceID)
            TaoMiniAppSafetyMenu(model: model, instanceID: instanceID, title: title)
        }
        #else
        HStack(spacing: 8) {
            TaoMiniAppIconView(model: model, instanceID: instanceID, title: title, size: 24)
            TaoMiniAppPinButton(model: model, instanceID: instanceID)
            TaoMiniAppSafetyMenu(model: model, instanceID: instanceID, title: title)
        }
        #endif
    }
}

/// client-ui.md §4.22.4: a bot's app has an `ellipsis.circle` menu with Report This App… and Block
/// for its bot — not the Server Admin app, which is the server's own.
struct TaoMiniAppSafetyMenu<Model: TaoMiniAppHost>: View {
    @Bindable var model: Model
    let instanceID: String
    let title: String
    @State private var isConfirmingBlock = false
    /// Presented from here: the app is itself a sheet or a cover, so the report goes over it.
    @State private var reportTarget: TaoReportTarget?

    private var host: (any TaoSecurityHost)? { (model as AnyObject) as? any TaoSecurityHost }

    private var botAccountID: String? {
        guard let bot = model.miniApps.first(where: { $0.id == instanceID })?.botAccountID,
              bot != model.account?.accountID else { return nil }
        return bot
    }

    var body: some View {
        if let host, let bot = botAccountID, host.supportsReports || host.supportsBlocks {
            let name = model.miniAppBotName(bot)
            Menu {
                if host.supportsReports {
                    Button {
                        reportTarget = TaoReportTarget(accountID: bot, name: name, chatID: nil, miniAppInstanceID: instanceID)
                    } label: {
                        Label(TaoSecurityStrings.reportApp, systemImage: "exclamationmark.bubble")
                    }
                }
                if host.supportsBlocks, !host.isBlocked(bot) {
                    Button(role: .destructive) {
                        isConfirmingBlock = true
                    } label: {
                        Label(TaoSecurityStrings.block(name), systemImage: "hand.raised")
                    }
                }
            } label: {
                Label(String(localized: "More", comment: "Mini App header menu"), systemImage: "ellipsis.circle")
            }
            .taoBlockConfirmation(name: name, isPresented: $isConfirmingBlock) {
                Task { await host.setBlocked(bot, true) }
            }
            .sheet(item: $reportTarget) { target in
                TaoReportSheet(host: host, target: target)
            }
        }
    }
}

struct TaoMiniAppPinButton<Model: TaoMiniAppHost>: View {
    @Bindable var model: Model
    let instanceID: String
    @State private var busy = false
    @State private var error: String?
    private var pinned: Bool { model.miniApps.contains { $0.id == instanceID && $0.pinnedAt != nil } }
    var body: some View {
        if model.supportsMiniAppLaunchpad {
            Button {
                busy = true
                Task { @MainActor in
                    do { try await model.pinMiniApp(instanceID, pinned: !pinned) }
                    catch where taoMiniAppIsCancellation(error) {}
                    catch { self.error = error.localizedDescription }
                    busy = false
                }
            } label: {
                Label(pinned ? String(localized: "Unpin Mini App") : String(localized: "Pin Mini App"), systemImage: pinned ? "pin.slash" : "pin")
            }
            .disabled(busy)
            .alert("Mini App", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }
    }
}

struct TaoMiniAppAppsButton<Model: TaoMiniAppHost>: View {
    @Bindable var model: Model
    @State private var presented = false
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        ZStack {
            if model.supportsMiniApps {
                Button { presented = true } label: { Label("Apps", systemImage: "square.grid.2x2") }
            }
        }
        // The presentation owner must not be the conditional button removed by capability refresh.
        .sheet(isPresented: $presented) { TaoMiniAppLaunchpad(model: model) }
        .task(id: model.miniAppsOwner) {
            try? await model.refreshMiniApps()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { try? await model.refreshMiniApps() } }
        }
    }
}

struct TaoMiniAppLaunchpad<Model: TaoMiniAppHost>: View {
    @Bindable var model: Model
    var showsCloseButton = true
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var launch: TaoMiniAppLaunch?
    @State private var error: String?
    @State private var loading = true
    @State private var opening: String?
    @State private var editing = false
    @State private var mutating = false
    @State private var deleting: TaoMiniAppSummary?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var busy: Bool { loading || mutating || opening != nil }
    private var dragEnabled: Bool {
        #if os(macOS)
        model.supportsMiniAppOrder
        #else
        model.supportsMiniAppOrder && editing
        #endif
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if editing { Text("Drag icons to rearrange within a group.").font(.subheadline).foregroundStyle(.secondary) }
                    grid("Pinned Apps", apps: model.miniApps.filter { $0.pinnedAt != nil })
                    grid("Other Apps", apps: model.miniApps.filter { $0.pinnedAt == nil })
                    if !model.miniApps.isEmpty {
                        Text("Mini App content and state are readable by the server and bot.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }.padding(24)
            }
            .overlay {
                if loading || mutating { ProgressView() }
                else if model.miniApps.isEmpty {
                    ContentUnavailableView("No Mini Apps", systemImage: "square.grid.2x2", description: Text("Apps shared by your subscribed bots will appear here."))
                }
            }
            .navigationTitle("Apps")
            .toolbar {
                if showsCloseButton {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                }
                ToolbarItem(placement: .primaryAction) {
                    if model.supportsMiniAppOrder && !model.miniApps.isEmpty {
                        Button(editing ? String(localized: "Done") : String(localized: "Edit Apps")) { editing.toggle() }
                            .disabled(busy)
                    }
                }
                ToolbarItem(placement: .primaryAction) { Button { Task { await reload() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }.disabled(busy) }
            }
            .task { await reload() }
            .refreshable { if !busy { await reload() } }
            .onChange(of: model.supportsMiniAppOrder) { _, supported in if !supported { editing = false; deleting = nil } }
            .sheet(item: $deleting) { app in
                TaoMiniAppDeleteConfirmation(model: model, app: app, cancel: { deleting = nil }) {
                    deleting = nil
                    mutate { try await model.deleteMiniApp(app.id) }
                }
            }
            .taoMiniAppCover(item: $launch) { item in
                TaoMiniAppSheet(launch: item, close: { launch = nil },
                    getState: { try await model.miniAppState(instanceID: item.id) },
                    setState: { try await model.setMiniAppState(instanceID: item.id, state: $0, expectedVersion: $1) },
                    sendEvent: { try await model.sendMiniAppEvent(instanceID: item.id, event: $0) },
                    pinControl: AnyView(TaoMiniAppHeaderControl(model: model, instanceID: item.id, title: item.title)),
                    titleIcon: AnyView(TaoMiniAppIconView(model: model, instanceID: item.id, title: item.title, size: 30)),
                    origin: model.miniAppOrigin(instanceID: item.id, buttonTitle: item.title, senderAccountID: nil))
            }
            .alert("Mini App", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }

    private func reload() async {
        loading = true
        error = nil
        defer { loading = false }
        do { try await model.refreshMiniApps() }
        catch where taoMiniAppIsCancellation(error) { /* View/connection cancellation is not a user error. */ }
        catch { self.error = error.localizedDescription }
    }

    private func open(_ app: TaoMiniAppSummary) {
        guard !busy else { return }
        #if os(macOS)
        // A window of its own, which the person sizes as they like (`TaoMiniAppWindow`).
        openWindow(id: TaoWindowIdentifiers.miniApp,
                   value: TaoMiniAppWindowRequest(instanceID: app.id, title: app.title, senderAccountID: nil,
                                                  slot: model.scope.slot))
        if showsCloseButton { dismiss() }
        return
        #else
        opening = app.id
        Task { @MainActor in
            do { launch = try await model.launchMiniApp(instanceID: app.id, title: app.title) }
            catch where taoMiniAppIsCancellation(error) {}
            catch { self.error = error.localizedDescription; try? await model.refreshMiniApps() }
            opening = nil
        }
        #endif
    }

    @ViewBuilder private func grid(_ heading: LocalizedStringKey, apps: [TaoMiniAppSummary]) -> some View {
        if !apps.isEmpty {
            VStack(alignment: .leading, spacing: 16) {
                Text(heading).font(.headline).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 88, maximum: 112), spacing: 16)], spacing: 24) {
                    ForEach(apps) { app in tile(app) }
                }
                .animation(reduceMotion ? nil : .snappy, value: apps.map(\.id))
                .disabled(busy)
            }
        }
    }

    /// An app the account owns itself: the server's own Server Admin app (docs/protocol.md "Server
    /// Admin"). It has no bot to name, and it is part of the server, so it is never offered for
    /// deletion.
    private func isOwn(_ app: TaoMiniAppSummary) -> Bool {
        app.botAccountID == model.account?.accountID
    }

    /// The title and the bot behind the app.
    private func label(_ app: TaoMiniAppSummary) -> String {
        isOwn(app) ? app.title : app.title + " · " + model.miniAppBotName(app.botAccountID)
    }

    @ViewBuilder private func tile(_ app: TaoMiniAppSummary) -> some View {
        if dragEnabled {
            appButton(app)
                .draggable(app.id)
                .dropDestination(for: String.self) { ids, _ in
                    guard ids.count == 1, let id = ids.first else { return false }
                    return move(id, to: app.id)
                }
                .accessibilityAction(named: Text("Move earlier")) { move(app, offset: -1) }
                .accessibilityAction(named: Text("Move later")) { move(app, offset: 1) }
        } else { appButton(app) }
    }

    private func appButton(_ app: TaoMiniAppSummary) -> some View {
        Button { if !editing { open(app) } } label: {
            VStack(spacing: 8) {
                TaoMiniAppIconView(model: model, instanceID: app.id, title: app.title)
                    .modifier(TaoMiniAppJiggle(active: editing))
                    .overlay { if opening == app.id { ProgressView().controlSize(.small) } }
                Text(app.title).font(.caption).lineLimit(2).multilineTextAlignment(.center)
                    .frame(height: 32, alignment: .top)
            }.frame(maxWidth: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topLeading) {
            if editing && model.supportsMiniAppOrder && !isOwn(app) {
                Button { deleting = app } label: {
                    Image(systemName: "minus.circle.fill").font(.title2)
                        .symbolRenderingMode(.palette).foregroundStyle(.primary, .regularMaterial)
                        .frame(width: 32, height: 32).contentShape(Circle())
                }
                .buttonStyle(.plain).offset(x: 4, y: -12)
                .accessibilityLabel("\(String(localized: "Delete Mini App")): \(app.title)")
            }
        }
        .help(label(app))
        .accessibilityLabel(label(app))
        .contextMenu {
            Button("Open") { open(app) }
            TaoMiniAppPinButton(model: model, instanceID: app.id)
            if model.supportsMiniAppOrder {
                Divider()
                Button("Edit Apps") { editing = true }
                Button("Move earlier") { move(app, offset: -1) }.disabled(neighbor(app, offset: -1) == nil)
                Button("Move later") { move(app, offset: 1) }.disabled(neighbor(app, offset: 1) == nil)
                if !isOwn(app) { Button("Delete Mini App", role: .destructive) { deleting = app } }
            }
        }
    }

    private func neighbor(_ app: TaoMiniAppSummary, offset: Int) -> String? {
        let group = model.miniApps.filter { ($0.pinnedAt != nil) == (app.pinnedAt != nil) }
        guard let index = group.firstIndex(where: { $0.id == app.id }), group.indices.contains(index + offset) else { return nil }
        return group[index + offset].id
    }

    private func move(_ app: TaoMiniAppSummary, offset: Int) {
        if let target = neighbor(app, offset: offset) { _ = move(app.id, to: target) }
    }

    @discardableResult private func move(_ id: String, to target: String) -> Bool {
        guard !busy, model.supportsMiniAppOrder,
              let ids = TaoMiniAppSummary.reorderedIDs(model.miniApps, moving: id, to: target) else { return false }
        mutate { try await model.orderMiniApps(ids) }
        return true
    }

    private func mutate(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        mutating = true
        Task { @MainActor in
            do { try await action() }
            catch where taoMiniAppIsCancellation(error) {}
            catch { self.error = error.localizedDescription; try? await model.refreshMiniApps() }
            mutating = false
        }
    }
}

private struct TaoMiniAppJiggle: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tilt = false
    func body(content: Content) -> some View {
        content.rotationEffect(.degrees(active && !reduceMotion ? (tilt ? 1.5 : -1.5) : 0))
            .animation(active && !reduceMotion ? .easeInOut(duration: 0.16).repeatForever(autoreverses: true) : .default, value: tilt)
            .onChange(of: active, initial: true) { _, value in tilt = value }
    }
}

struct TaoMiniAppDeleteConfirmation<Model: TaoMiniAppHost>: View {
    @Bindable var model: Model
    let app: TaoMiniAppSummary
    let cancel: () -> Void
    let delete: () -> Void
    var body: some View {
        VStack(spacing: 16) {
            TaoMiniAppIconView(model: model, instanceID: app.id, title: app.title, size: 48)
            Text("Delete Mini App").font(.headline)
            Text("Delete “\(app.title)” and its data for this account on all devices? This cannot be undone.")
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) {
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Delete", role: .destructive, action: delete)
            }.controlSize(.large)
        }
        .padding(28)
        #if os(macOS)
        .frame(width: 400)
        #else
        .presentationDetents([.height(300)])
        #endif
    }
}

extension View {
    /// How a Mini App opens: over the whole screen on iOS — in a sheet, a finger tracing a stroke or panning
    /// a map pulled the sheet down and closed the app (the Android dialog has no such gesture either); it
    /// closes with its Close button. macOS keeps the sheet.
    func taoMiniAppCover<Item: Identifiable, Content: View>(
        item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        #if os(iOS)
        fullScreenCover(item: item, content: content)
        #else
        sheet(item: item, content: content)
        #endif
    }
}

struct TaoMiniAppSheet: View {
    let launch: TaoMiniAppLaunch
    let close: () -> Void
    let getState: () async throws -> TaoMiniAppStateResponse
    let setState: ([String: TaoJSONValue], Int64) async throws -> TaoMiniAppStateResponse
    let sendEvent: ([String: TaoJSONValue]) async throws -> Void
    var pinControl: AnyView? = nil
    /// The app's icon, shown on iOS at the top left in place of the title (`TaoMiniAppTitle`).
    var titleIcon: AnyView? = nil
    /// The app-owned line over the page (`TaoMiniAppHost.miniAppOrigin`): which app, whose bot, and
    /// that it is not end-to-end encrypted — drawn by TaoS, never by the page or the button.
    var origin: String? = nil

    static var notEndToEnd: String {
        String(localized: "not end-to-end encrypted", comment: "mini_app_not_e2e: the app-owned line over an open Mini App")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let origin {
                    Label(origin, systemImage: "lock.open")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.bar)
                        .accessibilityAddTraits(.isStaticText)
                    Divider()
                }
                TaoMiniAppWebView(
                    url: launch.url,
                    getState: getState,
                    setState: setState,
                    sendEvent: sendEvent,
                    close: close
                )
            }
            .modifier(TaoMiniAppTitle(title: launch.title, icon: titleIcon))
            .toolbar {
                ToolbarItem(placement: .primaryAction) { pinControl }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Close", action: close)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #else
        .frame(minHeight: 520)
        #endif
    }
}

/// Who the open app is. On iPhone its icon stands at the top left: an inline title beside the toolbar's
/// buttons had room for one letter and an ellipsis. VoiceOver still reads the app's name there, as a
/// heading. Without an icon, and on the Mac, the name is the navigation title.
private struct TaoMiniAppTitle: ViewModifier {
    let title: String
    let icon: AnyView?

    func body(content: Content) -> some View {
        #if os(iOS)
        if let icon {
            let item = icon.accessibilityRepresentation { Text(title).accessibilityAddTraits(.isHeader) }
            if #available(iOS 26.0, *) {
                // The icon is not a button, so it gets no glass behind it.
                content
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .topBarLeading) { item }.sharedBackgroundVisibility(.hidden) }
            } else {
                content
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .topBarLeading) { item } }
            }
        } else {
            content.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        }
        #else
        content.navigationTitle(title)
        #endif
    }
}

#if os(macOS)
@MainActor
private struct TaoMiniAppWebView: NSViewRepresentable {
    let url: URL
    let getState: () async throws -> TaoMiniAppStateResponse
    let setState: ([String: TaoJSONValue], Int64) async throws -> TaoMiniAppStateResponse
    let sendEvent: ([String: TaoJSONValue]) async throws -> Void
    let close: () -> Void

    func makeCoordinator() -> TaoMiniAppWebCoordinator {
        TaoMiniAppWebCoordinator(url: url, getState: getState, setState: setState, sendEvent: sendEvent, close: close)
    }

    func makeNSView(context: Context) -> WKWebView {
        let view = context.coordinator.makeWebView()
        view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        return view
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    static func dismantleNSView(_ nsView: WKWebView, coordinator: TaoMiniAppWebCoordinator) {
        coordinator.tearDown(nsView)
    }
}
#else
@MainActor
private struct TaoMiniAppWebView: UIViewRepresentable {
    let url: URL
    let getState: () async throws -> TaoMiniAppStateResponse
    let setState: ([String: TaoJSONValue], Int64) async throws -> TaoMiniAppStateResponse
    let sendEvent: ([String: TaoJSONValue]) async throws -> Void
    let close: () -> Void

    func makeCoordinator() -> TaoMiniAppWebCoordinator {
        TaoMiniAppWebCoordinator(url: url, getState: getState, setState: setState, sendEvent: sendEvent, close: close)
    }

    func makeUIView(context: Context) -> WKWebView {
        let view = context.coordinator.makeWebView()
        view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: TaoMiniAppWebCoordinator) {
        coordinator.tearDown(uiView)
    }
}
#endif

@MainActor
private final class TaoMiniAppWebCoordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    private let url: URL
    private let getState: () async throws -> TaoMiniAppStateResponse
    private let setState: ([String: TaoJSONValue], Int64) async throws -> TaoMiniAppStateResponse
    private let sendEvent: ([String: TaoJSONValue]) async throws -> Void
    private let close: () -> Void
    private weak var webView: WKWebView?

    init(
        url: URL,
        getState: @escaping () async throws -> TaoMiniAppStateResponse,
        setState: @escaping ([String: TaoJSONValue], Int64) async throws -> TaoMiniAppStateResponse,
        sendEvent: @escaping ([String: TaoJSONValue]) async throws -> Void,
        close: @escaping () -> Void
    ) {
        self.url = url
        self.getState = getState
        self.setState = setState
        self.sendEvent = sendEvent
        self.close = close
    }

    func makeWebView() -> WKWebView {
        let controller = WKUserContentController()
        controller.add(self, name: "tao")
        controller.addUserScript(WKUserScript(source: Self.bridgeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController = controller
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = false
        webView = view
        return view
    }

    func tearDown(_ view: WKWebView) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "tao")
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.stopLoading()
        webView = nil
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
              let requestID = body["requestId"] as? String,
              let method = body["method"] as? String else { return }
        Task { @MainActor in
            do {
                let result: Any
                switch method {
                case "getState":
                    let response = try await getState()
                    result = ["state": response.state.mapValues(\.foundationValue), "version": response.version] as [String: Any]
                case "setState":
                    guard let expectedVersion = body["expectedVersion"] as? Int64,
                          let rawState = body["state"],
                          let stateData = try? JSONSerialization.data(withJSONObject: rawState),
                          let state = try? JSONDecoder().decode([String: TaoJSONValue].self, from: stateData) else {
                        throw TaoClientError.invalidResponse
                    }
                    let response = try await setState(state, expectedVersion)
                    result = ["state": response.state.mapValues(\.foundationValue), "version": response.version] as [String: Any]
                case "sendEvent":
                    guard let rawEvent = body["event"],
                          let eventData = try? JSONSerialization.data(withJSONObject: rawEvent),
                          let event = try? JSONDecoder().decode([String: TaoJSONValue].self, from: eventData) else {
                        throw TaoClientError.invalidResponse
                    }
                    try await sendEvent(event)
                    result = ["accepted": true]
                case "close":
                    close()
                    result = ["closed": true]
                default:
                    throw TaoClientError.invalidResponse
                }
                reply(requestID: requestID, result: result, error: nil)
            } catch {
                reply(requestID: requestID, result: nil, error: error.localizedDescription)
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.request.url == url ? .allow : .cancel)
    }

    #if os(macOS)
    // Typing goes to the page at once: the field it focuses takes the keys without a click first.
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.window?.makeFirstResponder(webView)
    }

    // A page's `<input type=file>` (a photo for a post): WKWebView on the Mac shows no picker by itself. The
    // page gets the file's bytes only — it still has no network, so what it does with them goes through the
    // bridge like anything else.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        let answer: (NSApplication.ModalResponse) -> Void = { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
        if let window = webView.window {
            panel.beginSheetModal(for: window, completionHandler: answer)
        } else {
            answer(panel.runModal())
        }
    }
    #endif

    private func reply(requestID: String, result: Any?, error: String?) {
        guard let webView,
              let data = try? JSONSerialization.data(withJSONObject: ["requestId": requestID, "result": result as Any? ?? NSNull(), "error": error as Any? ?? NSNull()], options: [.fragmentsAllowed]),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__taoReply(\(json))")
    }

    private static let bridgeScript = #"""
    (() => {
      let nextId = 0;
      const pending = new Map();
      window.__taoReply = message => {
        const item = pending.get(message.requestId);
        if (!item) return;
        pending.delete(message.requestId);
        if (message.error && message.error !== null) item.reject(new Error(message.error));
        else item.resolve(message.result);
      };
      const call = (method, params = {}) => new Promise((resolve, reject) => {
        const requestId = String(++nextId);
        pending.set(requestId, {resolve, reject});
        window.webkit.messageHandlers.tao.postMessage({requestId, method, ...params});
      });
      Object.defineProperty(window, 'tao', {value: Object.freeze({
        getState: () => call('getState'),
        setState: (state, expectedVersion) => call('setState', {state, expectedVersion}),
        sendEvent: event => call('sendEvent', {event}),
        close: () => call('close')
      }), configurable: false, writable: false});
    })();
    """#
}

extension TaoServerClient {
    /// `POST /v1/messages/delete`, signed by an active device. Idempotent: deleting what is already
    /// gone answers with empty lists.
    func deleteMessages(
        _ request: TaoDeleteMessagesRequestPayload,
        account: TaoAccount,
        deviceID: String
    ) async throws -> TaoDeleteMessagesResponsePayload {
        try await signedJSON(method: "POST", path: "/v1/messages/delete", payload: request,
                             account: account, deviceID: deviceID)
    }
}

// MARK: - Devices, wipes, blocks and reports (schema 27)

nonisolated extension TaoServerClient {
    /// Brokers that list these capabilities offer the controls (docs/client.md "Remote wipe",
    /// "Blocking and reporting").
    static let deviceWipeCapability = "device-wipe"
    static let blocksCapability = "blocks"
    /// docs/protocol.md "Push tags and extra pushes".
    static let pushTagsCapability = "push-tags"
    static let reportsCapability = "reports"
    /// docs/protocol.md "App lock interval": the device list says which devices the admin exempts.
    static let appLockExemptCapability = "app-lock-exempt"

    func devices(account: TaoAccount, deviceID: String) async throws -> TaoDevicesPayload {
        try await signedRequest(method: "GET", path: "/v1/devices", body: Data(), account: account, deviceID: deviceID)
    }

    /// `POST /v1/devices/{device_id}/wipe`, from another device of the account, with the order signed
    /// by this account (docs/protocol.md "Signed orders"; a broker without it ignores the body).
    func wipeDevice(_ target: String, account: TaoAccount, deviceID: String) async throws -> TaoWipeOrderResponsePayload {
        guard let encoded = Self.pathSegment(target) else { throw TaoClientError.invalidURL }
        let order = try TaoSignedOrders.wipeOrder(account: account, accountID: account.accountID, deviceID: target,
                                                  orderedBy: "account", orderedAt: TaoSignedOrders.nowMillis)
        return try await signedRequest(method: "POST", path: "/v1/devices/\(encoded)/wipe",
                                       body: try TaoSignedOrders.body(order: order),
                                       account: account, deviceID: deviceID)
    }

    /// `GET /v1/server-admin/wipe-orders`: what waits for the server admin's signature.
    func unsignedOrders(account: TaoAccount, deviceID: String) async throws -> TaoUnsignedOrdersPayload {
        try await signedRequest(method: "GET", path: "/v1/server-admin/wipe-orders", body: Data(), account: account, deviceID: deviceID)
    }

    /// `PUT /v1/server-admin/accounts/{a}/devices/{d}/wipe/order`: the admin signs an order it made.
    func signWipeOrder(_ item: TaoUnsignedOrdersPayload.Wipe, account: TaoAccount, deviceID: String) async throws {
        guard let target = Self.pathSegment(item.accountID), let device = Self.pathSegment(item.deviceID) else {
            throw TaoClientError.invalidURL
        }
        let order = try TaoSignedOrders.wipeOrder(account: account, accountID: item.accountID, deviceID: item.deviceID,
                                                  orderedBy: "admin", orderedAt: item.orderedAt)
        let _: TaoEmptyResponse = try await signedRequest(
            method: "PUT", path: "/v1/server-admin/accounts/\(target)/devices/\(device)/wipe/order",
            body: try TaoSignedOrders.body(order: order), account: account, deviceID: deviceID)
    }

    /// `PUT /v1/server-admin/accounts/{a}/statement`: the admin signs a deletion it made.
    func signDeletionStatement(_ item: TaoUnsignedOrdersPayload.Deletion, account: TaoAccount, deviceID: String) async throws {
        guard let target = Self.pathSegment(item.accountID) else { throw TaoClientError.invalidURL }
        let statement = try TaoSignedOrders.deletionStatement(account: account, accountID: item.accountID,
                                                              deletedBy: "admin", issuedAt: item.deletedAt)
        let _: TaoEmptyResponse = try await signedRequest(
            method: "PUT", path: "/v1/server-admin/accounts/\(target)/statement",
            body: try TaoSignedOrders.body(statement: statement), account: account, deviceID: deviceID)
    }

    /// docs/protocol.md "Frozen accounts": `GET /v1/accounts/me/freeze`, the one request a frozen
    /// account may sign.
    func freezeState(account: TaoAccount, deviceID: String) async throws -> TaoFreezeStatePayload {
        try await signedRequest(method: "GET", path: "/v1/accounts/me/freeze", body: Data(), account: account, deviceID: deviceID)
    }

    func blocks(account: TaoAccount, deviceID: String) async throws -> TaoBlocksPayload {
        try await signedRequest(method: "GET", path: "/v1/blocks", body: Data(), account: account, deviceID: deviceID)
    }

    func block(_ accountID: String, account: TaoAccount, deviceID: String) async throws -> TaoBlockEntry {
        guard let encoded = Self.pathSegment(accountID) else { throw TaoClientError.invalidURL }
        return try await signedRequest(method: "PUT", path: "/v1/blocks/\(encoded)", body: Data("{}".utf8),
                                       account: account, deviceID: deviceID)
    }

    func unblock(_ accountID: String, account: TaoAccount, deviceID: String) async throws -> TaoUnblockPayload {
        guard let encoded = Self.pathSegment(accountID) else { throw TaoClientError.invalidURL }
        return try await signedRequest(method: "DELETE", path: "/v1/blocks/\(encoded)", body: Data(),
                                       account: account, deviceID: deviceID)
    }

    func report(_ report: TaoReportRequestPayload, account: TaoAccount, deviceID: String) async throws -> TaoReportResponsePayload {
        try await signedJSON(method: "POST", path: "/v1/reports", payload: report, account: account, deviceID: deviceID)
    }

    /// One envelope by its transport id, `?limit=1`: what a report proves and what the iPhone's
    /// notification extension decrypts. nil when the broker no longer holds it.
    func envelope(_ messageID: String, account: TaoAccount, deviceID: String) async throws -> MessageEnvelopePayload? {
        guard let device = Self.pathSegment(deviceID), let message = Self.pathSegment(messageID) else { throw TaoClientError.invalidURL }
        let response: HistoryAroundResponsePayload = try await signedRequest(
            method: "GET", path: "/v1/history/\(device)/around/\(message)", body: Data(),
            account: account, deviceID: deviceID, query: "?limit=1")
        return response.messages.first { $0.messageID == messageID }
    }

    static func pathSegment(_ value: String) -> String? { taoPathSegment(value) }
}

// MARK: - Account transfer v2 (docs/protocol.md "Account transfer v2", schema 46)

nonisolated extension TaoServerClient {
    /// `POST /v1/transfers/{t}/join`, unsigned: the new device has no account yet. `self` is the
    /// link's server.
    func joinTransfer(_ transferID: String, request: TaoTransferV2.JoinRequest) async throws -> TaoTransferV2.Created {
        guard TaoTransferV2.isTransferID(transferID) else { throw TaoTransferV2Error.notTransferCode }
        return try await unsignedJSON(method: "POST", path: "/v1/transfers/\(transferID)/join", payload: request)
    }

    /// `GET /v1/transfers/{t}/payload?token=…`, unsigned: `joined` while A has not sealed, then the
    /// sealed payload, once.
    func fetchTransferPayload(_ transferID: String, token: String) async throws -> TaoTransferV2.Fetched {
        guard TaoTransferV2.isTransferID(transferID) else { throw TaoTransferV2Error.notTransferCode }
        return try await request(method: "GET", path: "/v1/transfers/\(transferID)/payload", body: Data(), headers: [:],
                                 query: "?token=\(token)")
    }
}

// MARK: - Key rotation (docs/client.md "Key rotation", schema 32)

nonisolated extension TaoServerClient {
    static let keyRotationCapability = "key-rotation"

    /// `PUT /v1/devices/{deviceID}/key`: this device's own key, certified by the current signing key.
    /// With `deviceKeysV2` (docs/client.md "Device request keys") the certificate v2, signed with
    /// the request key when the device knows it is bound and with the account's key otherwise (the
    /// claim): `device_key_unknown` forgets the binding and claims, `device_key_required` signs
    /// with the request key, and a request key the broker refuses then means another installation
    /// bound this id first (`deviceKeyBound`). A `200` remembers the binding.
    func registerDeviceKey(account: TaoAccount, deviceID: String, deviceKeysV2: Bool = false) async throws {
        guard let device = Self.pathSegment(deviceID) else { throw TaoClientError.invalidURL }
        let path = "/v1/devices/\(device)/key"
        guard deviceKeysV2, account.requestKey != nil, account.deviceKey != nil else {
            let _: TaoEmptyResponse = try await signedJSON(
                method: "PUT", path: path,
                payload: TaoDeviceKeyUpdatePayload(deviceKey: try account.deviceKeyCertificate(deviceID: deviceID)),
                account: account, deviceID: deviceID
            )
            return
        }
        func put(_ signer: TaoRequestSigner) async throws {
            let _: TaoEmptyResponse = try await signedJSON(
                method: "PUT", path: path,
                payload: TaoDeviceKeyUpdatePayload(deviceKey: try account.deviceKeyCertificateV2(deviceID: deviceID, issuedAt: clock.sentAtNow())),
                account: account, deviceID: deviceID, signer: signer
            )
        }
        let bound = clock.isBound(serverURL: serverURL, accountID: account.accountID, deviceID: deviceID)
        do {
            try await put(bound ? .device : .account)
        } catch TaoClientError.deviceKeyUnknown {
            clock.setBound(false, serverURL: serverURL, accountID: account.accountID, deviceID: deviceID)
            try await put(.account)
        } catch TaoClientError.deviceKeyRequired {
            do {
                try await put(.device)
            } catch TaoClientError.server(let body) where body.contains("invalid signature") {
                throw TaoClientError.deviceKeyBound
            } catch TaoClientError.deviceKeyUnknown {
                throw TaoClientError.deviceKeyBound
            }
        }
        clock.setBound(true, serverURL: serverURL, accountID: account.accountID, deviceID: deviceID)
    }

    /// `POST /v1/devices` for this device, with its certificate v2 when the broker lists
    /// `device-keys-v2` (docs/client.md "Device request keys"): signed with the account's key; a
    /// `200` binds the request key. A `409` "device already exists" is done, as before;
    /// `409 device_key_bound` is `deviceKeyBound`.
    func registerDevice(account: TaoAccount, deviceID: String, label: String, deviceKeysV2: Bool) async throws {
        var request = DeviceRegistrationRequest(deviceID: deviceID, label: label)
        if deviceKeysV2, account.requestKey != nil, account.deviceKey != nil {
            request.deviceKey = try account.deviceKeyCertificateV2(deviceID: deviceID, issuedAt: clock.sentAtNow())
        }
        do {
            let _: DeviceResponsePayload = try await signedJSON(
                method: "POST", path: "/v1/devices", payload: request, account: account, deviceID: deviceID
            )
            if request.deviceKey != nil {
                clock.setBound(true, serverURL: serverURL, accountID: account.accountID, deviceID: deviceID)
            }
        } catch TaoClientError.server(let message) where message.contains("device already exists") {
            return
        }
    }

    /// The identity another device's rotation left this one: `GET /v1/devices/{deviceID}/key-package`,
    /// signed with the key this device still holds, opened and checked. `keysLeftOut` when there is
    /// no package for this device, the device is gone, or the package does not check.
    func takeKeyPackage(account: TaoAccount, deviceID: String) async throws -> TaoAccount {
        guard let device = Self.pathSegment(deviceID) else { throw TaoClientError.invalidURL }
        let response: TaoKeyPackagePayload
        do {
            response = try await signedRequest(
                method: "GET", path: "/v1/devices/\(device)/key-package", body: Data(), account: account, deviceID: deviceID
            )
        } catch TaoClientError.server(let body) where body.contains("key_package_not_found") || body.contains("device not found") {
            throw TaoClientError.keysLeftOut
        } catch TaoClientError.keyRotated {
            throw TaoClientError.keysLeftOut
        }
        let installed = try TaoKeyRotation.install(account, response: response, deviceID: deviceID)
        scope.keyChains.register(installed.accountID, response.keyChain)
        return installed
    }

    /// docs/client.md "Key rotation", reissuing: the account's devices and chain, the new keys and
    /// their packages, `POST /v1/accounts/me/keys/rotate`. nil when another device was first
    /// (`409 key_rotation_stale`): this one then takes its package at the next `key_rotated`.
    func reissueKeys(account: TaoAccount, deviceID: String) async throws -> TaoKeyRotation.Outcome? {
        let devices = try await self.devices(account: account, deviceID: deviceID)
        scope.keyChains.register(account.accountID, devices.keyChain)
        let outcome = try TaoKeyRotation.rotate(account, devices: devices, ownDeviceID: deviceID)
        do {
            let answer: AccountPublicPayload = try await signedRequest(
                method: "POST", path: "/v1/accounts/me/keys/rotate", body: outcome.body, account: account, deviceID: deviceID
            )
            scope.keyChains.register(answer.accountID, answer.keyChain)
        } catch TaoClientError.server(let body) where body.contains("key_rotation_stale") {
            return nil
        }
        return outcome
    }

    /// docs/client.md "Key rotation": the labels of the devices a rotation now would reach — this one first —
    /// and of those it would leave without the account's keys. `erasing` is the one about to be erased.
    static func keyRecipients(
        _ devices: TaoDevicesPayload?, account: TaoAccount?, erasing: TaoDeviceEntry? = nil
    ) -> (reached: [String], leftBehind: [String]) {
        guard let devices, let account else { return ([], []) }
        let own = devices.devices.filter(\.isThisDevice)
        let others = TaoKeyRotation.packageKeys(account, devices: devices, ownDeviceID: own.first?.deviceID ?? "")
            .filter { $0.device.deviceID != erasing?.deviceID }
        return (
            own.map { _ in String(localized: "This device", comment: "devices_this") }
                + others.filter { $0.packageKey != nil }.map(\.device.name),
            others.filter { $0.packageKey == nil }.map(\.device.name)
        )
    }
}

// MARK: - Erasing this device (docs/client.md "Remote wipe")

/// The steps of a wipe in their order: the acknowledgement is signed while the keys are still in
/// memory, then the keys go, then everything TaoS keeps, then the marker is written, and only then is
/// the acknowledgement sent (best-effort, within its five-minute window). Each step is a closure so
/// the order itself is what the tests check.
nonisolated struct TaoWipeSteps {
    var signAcknowledgement: () -> URLRequest?
    var shredKeys: () -> Void
    var eraseEverything: () -> Void
    var writeMarker: () -> Void
    var sendAcknowledgement: (URLRequest?) async -> Void

    /// Runs the steps up to the marker now and hands back the sending, so a caller can switch its
    /// screen at once.
    func run() -> () async -> Void {
        let acknowledgement = signAcknowledgement()
        shredKeys()
        eraseEverything()
        writeMarker()
        return { await sendAcknowledgement(acknowledgement) }
    }
}

/// Everything TaoS keeps on this device but the Keychain (which `TaoWipe.shredKeys` empties): the
/// store's folders, the caches, temporary files (the iPhone's in the App Group too), the Mini Apps'
/// web storage and cookies, delivered notifications and the app's `UserDefaults` — the device id and
/// the server address included.
@MainActor enum TaoDeviceErase {
    /// WebKit's removal, started by `eraseEverything`: the acknowledgement waits for it.
    private static var websiteDataRemoval: Task<Void, Never>?

    /// The space's own files, whoever else is here.
    static func eraseFiles(scope: TaoAppScope, keepingOthers: Bool) {
        let fm = FileManager.default
        // docs/client.md "Retired keys": the chains and their `learned_at` marks go with the account.
        scope.keyChains.forgetAll()
        scope.notificationDirectory.clear()
        scope.eraseFolders(keepingOthers: keepingOthers)
        for folder in scope.cacheFolders {
            // The primary space's folder holds the others' under `spaces`.
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name != TaoAccountSlot.spacesFolder {
                try? fm.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }

    /// `notifications` and `keepingOthers` (`mayHaveOtherAccounts`) are made before the keys go: afterwards
    /// nothing says which notifications were this space's, nor whether another account is here.
    static func eraseEverything(scope: TaoAppScope, keepingOthers: Bool, notifications: TaoSpaceNotifications? = nil) {
        let fm = FileManager.default
        eraseFiles(scope: scope, keepingOthers: keepingOthers)
        guard scope.places.isSystem else { return }
        // What follows is the whole app's: another account here keeps it (docs/client.md "Account spaces"),
        // but for files written out for a viewer, which say nothing about whose they are.
        guard !keepingOthers else {
            TaoTemporaryFileHandOver.clear()
            TaoTemporaryFiles.purgeDecrypted()
            if let notifications {
                Task {
                    await notifications.removeDelivered()
                    await notifications.removePending()
                }
            }
            return
        }
        for directory in [fm.temporaryDirectory] + fm.urls(for: .cachesDirectory, in: .userDomainMask) {
            for item in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
                try? fm.removeItem(at: item)
            }
        }
        TaoTemporaryFileHandOver.clear()
        #if os(iOS)
        if let group = fm.containerURL(forSecurityApplicationGroupIdentifier: TaoNotificationDirectory.appGroup) {
            try? fm.removeItem(at: group.appendingPathComponent(TaoTemporaryFiles.groupFolderName, isDirectory: true))
        }
        #endif
        // Cookies set by a Mini App's page or any request of the app.
        HTTPCookieStorage.shared.removeCookies(since: .distantPast)
        if let domain = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: domain)
        }
        #if os(iOS)
        // The App Group's defaults hold the wipe marker after this; nothing else of TaoS stays there.
        if let shared = UserDefaults(suiteName: TaoNotificationDirectory.appGroup) {
            for key in shared.dictionaryRepresentation().keys { shared.removeObject(forKey: key) }
        }
        #endif
        let removal = Task { @MainActor in
            await WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        }
        websiteDataRemoval = removal
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
    }

    /// Waits until WebKit has removed the Mini Apps' storage (`eraseEverything` started it).
    static func websiteDataRemoved() async {
        await websiteDataRemoval?.value
        websiteDataRemoval = nil
    }
}
