import Foundation
import Observation
import Testing
@testable import TaoS

private final class MiniAppRefreshProtocol: URLProtocol, @unchecked Sendable {
    @MainActor static var listRequested = false
    @MainActor static var releaseList = false
    @MainActor static var listRequests = 0
    private var work: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "miniapp-refresh.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        work = Task { @MainActor [self] in
            let data: Data
            if request.url?.path == "/v1/server-info" {
                data = Data(#"{"name":"fixture","version":"1","protocol_version":"v1","server_time":1,"capabilities":["mini-apps-launchpad","mini-apps-icons","mini-apps-order"],"stats":{"account_count":0,"device_count":0,"active_device_count":0,"push_token_count":0,"subscription_count":0,"requested_subscription_count":0,"accepted_subscription_count":0,"revoked_subscription_count":0,"message_count":0,"pending_delivery_count":0,"contact_bundle_count":0,"online_account_count":0,"online_device_count":0}}"#.utf8)
            } else {
                Self.listRequested = true
                Self.listRequests += 1
                while !Self.releaseList {
                    do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
                }
                data = Data(#"{"instances":[{"instance_id":"notes-app","title":"notes","bot_account_id":"b","created_at":1,"pinned_at":1,"position":0},{"instance_id":"pi-app123","title":"Pi","bot_account_id":"b","created_at":2,"pinned_at":2,"position":1},{"instance_id":"todo-app12","title":"Todo list","bot_account_id":"b","created_at":3,"pinned_at":null,"position":2}]}"#.utf8)
            }
            guard !Task.isCancelled else { return }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type":"application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { work?.cancel() }
}

/// A server-info that advertises exactly `capabilities`, for the main screen's Apps entry.
private final class MiniAppCapabilityProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var capabilities: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "miniapp-capability.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let list = Self.capabilities.map { "\"\($0)\"" }.joined(separator: ",")
        let data = Data(#"{"name":"fixture","version":"1","protocol_version":"v1","server_time":1,"capabilities":[\#(list)],"stats":{"account_count":0,"device_count":0,"active_device_count":0,"push_token_count":0,"subscription_count":0,"requested_subscription_count":0,"accepted_subscription_count":0,"revoked_subscription_count":0,"message_count":0,"pending_delivery_count":0,"contact_bundle_count":0,"online_account_count":0,"online_device_count":0}}"#.utf8)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type":"application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor @Observable
private final class MiniAppRefreshHost: TaoMiniAppHost {
    let scope = TaoAppScope.hermetic()
    var serverURL = "https://miniapp-refresh.invalid"
    var account: TaoAccount? = .generate()
    var deviceID = "fixture"
    var miniApps: [TaoMiniAppSummary] = []
    var supportsMiniApps = true
    var supportsMiniAppLaunchpad = true
    var supportsMiniAppIcons = false
    var supportsMiniAppOrder = false
    @ObservationIgnored let miniAppRefreshState = TaoMiniAppRefreshState()
    func validateMiniAppNetwork() throws {}
    func miniAppBotName(_ id: String) -> String { id }
    func miniAppBotAvatar(_ id: String) -> Data? { nil }
    func launchMiniApp(instanceID: String, title: String) async throws -> TaoMiniAppLaunch { throw CancellationError() }
    func miniAppState(instanceID: String) async throws -> TaoMiniAppStateResponse { throw CancellationError() }
    func setMiniAppState(instanceID: String, state: [String: TaoJSONValue], expectedVersion: Int64) async throws -> TaoMiniAppStateResponse { throw CancellationError() }
    func sendMiniAppEvent(instanceID: String, event: [String: TaoJSONValue]) async throws {}
}

@Suite(.serialized) @MainActor
struct TaoMiniAppRefreshTests {
    @Test func capabilitiesAndListPublishTogetherAndSurviveCancelledSheetTask() async throws {
        #expect(URLProtocol.registerClass(MiniAppRefreshProtocol.self))
        TaoAPISession.register(MiniAppRefreshProtocol.self)
        defer { URLProtocol.unregisterClass(MiniAppRefreshProtocol.self); TaoAPISession.unregister(MiniAppRefreshProtocol.self) }
        MiniAppRefreshProtocol.listRequested = false
        MiniAppRefreshProtocol.releaseList = false
        MiniAppRefreshProtocol.listRequests = 0
        defer { MiniAppRefreshProtocol.releaseList = true }
        let host = MiniAppRefreshHost()
        let refresh = Task { try await host.refreshMiniApps() }
        for _ in 0..<200 where !MiniAppRefreshProtocol.listRequested {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(MiniAppRefreshProtocol.listRequested)
        #expect(!host.supportsMiniAppOrder, "Do not publish partial capabilities before the list request completes")
        let simultaneousRefresh = Task { try await host.refreshMiniApps() }
        await Task.yield()
        refresh.cancel() // A toolbar/sheet-owned structured task disappears during a view update.
        MiniAppRefreshProtocol.releaseList = true
        var failure: Error?
        do { try await refresh.value } catch { failure = error }
        #expect(failure == nil, "A disappearing view must not cancel the model-owned fetch: \(String(describing: failure))")
        #expect(host.miniApps.map(\.title) == ["notes", "Pi", "Todo list"])
        try await simultaneousRefresh.value
        #expect(host.supportsMiniAppOrder)
        #expect(MiniAppRefreshProtocol.listRequests == 1)
    }

    /// §4.3.2: the Apps entry shows whenever the server has Mini Apps, with no app yet and before
    /// the launchpad listing exists; and only then.
    @Test func theAppsEntryFollowsTheMiniAppsCapability() async throws {
        #expect(URLProtocol.registerClass(MiniAppCapabilityProtocol.self))
        TaoAPISession.register(MiniAppCapabilityProtocol.self)
        defer { URLProtocol.unregisterClass(MiniAppCapabilityProtocol.self); TaoAPISession.unregister(MiniAppCapabilityProtocol.self) }

        MiniAppCapabilityProtocol.capabilities = ["mini-apps"]
        let host = MiniAppRefreshHost()
        host.serverURL = "https://miniapp-capability.invalid"
        host.supportsMiniApps = false
        try await host.refreshMiniApps()
        #expect(host.supportsMiniApps, "advertised Mini Apps show the entry")
        #expect(!host.supportsMiniAppLaunchpad)
        #expect(host.miniApps.isEmpty, "the launchpad opens on its empty state")

        MiniAppCapabilityProtocol.capabilities = []
        let bare = MiniAppRefreshHost()
        bare.serverURL = "https://miniapp-capability.invalid"
        try await bare.refreshMiniApps()
        #expect(!bare.supportsMiniApps, "a server without Mini Apps has no entry")
    }

    @Test func transientCancellationRetriesButRealErrorsAreNotHidden() async throws {
        let state = TaoMiniAppRefreshState()
        var attempts = 0
        let result = try await state.load(context: "account") {
            attempts += 1
            if attempts == 1 { throw URLError(.cancelled) }
            return TaoMiniAppRefreshSnapshot(launchpad: true, icons: true, order: true, instances: [])
        }
        #expect(attempts == 2)
        #expect(result.order)
        #expect(taoMiniAppIsCancellation(CancellationError()))
        #expect(taoMiniAppIsCancellation(URLError(.cancelled)))
        #expect(!taoMiniAppIsCancellation(URLError(.notConnectedToInternet)))
        do {
            _ = try await state.load(context: "account") { throw URLError(.notConnectedToInternet) }
            Issue.record("Real network failure was swallowed")
        } catch { #expect((error as? URLError)?.code == .notConnectedToInternet) }
    }

    @Test func switchingAccountCancelsOnlyOldWork() async throws {
        let state = TaoMiniAppRefreshState()
        let old = Task {
            try await state.load(context: "old-account") {
                try await Task.sleep(for: .seconds(30))
                return TaoMiniAppRefreshSnapshot(launchpad: true, icons: true, order: false, instances: [])
            }
        }
        while state.context != "old-account" { await Task.yield() }
        let result = try await state.load(context: "new-account") {
            TaoMiniAppRefreshSnapshot(launchpad: true, icons: true, order: true, instances: [])
        }
        #expect(state.context == "new-account")
        #expect(result.order)
        do { _ = try await old.value; Issue.record("Old context was not cancelled") }
        catch { #expect(taoMiniAppIsCancellation(error)) }
    }
}
