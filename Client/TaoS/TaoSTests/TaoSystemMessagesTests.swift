//
//  TaoSystemMessagesTests.swift
//  TaoSTests
//
//  docs/protocol.md "Request canon v2" on the shared vectors (`TaoEnvelopeVectors`, `request_v2`,
//  from `Bot/tests/envelope_vectors.json`), "The device's clock" (the offset, one retry only) and
//  docs/client.md "System messages" (the words, the feed, the local clock line).
//

import CryptoKit
import Foundation
import Testing
@testable import TaoS

struct TaoRequestV2Tests {
    private struct Case: Decodable {
        let name: String
        let method: String
        let path: String
        let query: String
        let url: String?
        let body: String
        let timestamp: Int
        let nonce: String
        let canonical: String?
        let signedCanonical: String?
        let signature: String
        let signatureVersion: String?
        enum CodingKeys: String, CodingKey {
            case name, method, path, query, url, body, timestamp, nonce, canonical, signature
            case signedCanonical = "signed_canonical", signatureVersion = "signature_version"
        }
    }
    private struct Section: Decodable {
        let accountID: String
        let deviceID: String
        let valid: [Case]
        let invalid: [Case]
        enum CodingKeys: String, CodingKey { case accountID = "account_id", deviceID = "device_id", valid, invalid }
    }
    private struct Person: Decodable {
        let signingPublicKey: String
        enum CodingKeys: String, CodingKey { case signingPublicKey = "signing_public_key" }
    }
    private struct Vectors: Decodable {
        let alice: Person
        let requestV2: Section
        enum CodingKeys: String, CodingKey { case alice, requestV2 = "request_v2" }
    }

    private func vectors() throws -> Vectors {
        try JSONDecoder().decode(Vectors.self, from: Data(TaoEnvelopeVectors.json.utf8))
    }

    private func verifies(_ canonical: String, signature: String, key: String) throws -> Bool {
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64URL: key))
        return publicKey.isValidSignature(try Data(base64URL: signature), for: Data(canonical.utf8))
    }

    /// alice of `key_bundle_v2.derivation`: ed25519 seed bytes((1 + i) % 256).
    private func alice() throws -> TaoAccount {
        TaoAccount(
            signingKey: try Curve25519.Signing.PrivateKey(rawRepresentation: Data((0..<32).map { UInt8((1 + $0) % 256) })),
            encryptionKey: Curve25519.KeyAgreement.PrivateKey()
        )
    }

    @Test func theValidRequestsReproduceTheirCanonAndVerify() throws {
        let vectors = try vectors()
        for item in vectors.requestV2.valid {
            let canonical = canonicalRequestV2(
                method: item.method, path: item.path, query: item.query, timestamp: item.timestamp, nonce: item.nonce,
                body: Data(item.body.utf8), accountID: vectors.requestV2.accountID, deviceID: vectors.requestV2.deviceID
            )
            #expect(canonical == item.canonical, "\(item.name)")
            #expect(try verifies(canonical, signature: item.signature, key: vectors.alice.signingPublicKey), "\(item.name)")
            // The query is the URL's own, byte for byte.
            let url = try #require(URL(string: "https://broker.example" + (item.url ?? item.path)))
            #expect(TaoRequestClock.rawQuery(of: url) == item.query, "\(item.name)")
        }
    }

    @Test func theInvalidRequestsDoNotVerify() throws {
        let vectors = try vectors()
        for item in vectors.requestV2.invalid {
            // As the broker checks it: v2 over the query that arrived when the header says v2, else v1.
            let canonical = item.signatureVersion == "v2"
                ? canonicalRequestV2(method: item.method, path: item.path, query: item.query, timestamp: item.timestamp,
                                     nonce: item.nonce, body: Data(item.body.utf8), accountID: vectors.requestV2.accountID,
                                     deviceID: vectors.requestV2.deviceID)
                : canonicalRequest(method: item.method, path: item.path, timestamp: item.timestamp, nonce: item.nonce,
                                   body: Data(item.body.utf8), accountID: vectors.requestV2.accountID,
                                   deviceID: vectors.requestV2.deviceID)
            #expect(try !verifies(canonical, signature: item.signature, key: vectors.alice.signingPublicKey), "\(item.name)")
        }
    }

    @Test func aliceSignsTheVectorRequestsTheSameWay() throws {
        let vectors = try vectors()
        let account = try alice()
        #expect(account.accountID == vectors.requestV2.accountID)
        let clock = TaoRequestClock(defaults: nil)
        clock.noteServerInfo(Self.info(capabilities: [TaoRequestClock.requestV2Capability]), serverURL: "https://broker.example")
        for item in vectors.requestV2.valid {
            let url = try #require(URL(string: "https://broker.example" + (item.url ?? item.path)))
            let body = Data(item.body.utf8)
            let headers = try account.signedHeaders(method: item.method, path: item.path, body: body,
                                                    deviceID: vectors.requestV2.deviceID, url: url, clock: clock)
            #expect(headers["x-tao-signature-version"] == "v2")
            let canonical = canonicalRequestV2(
                method: item.method, path: item.path, query: item.query,
                timestamp: Int(try #require(headers["x-tao-timestamp"]))!, nonce: try #require(headers["x-tao-nonce"]),
                body: body, accountID: account.accountID, deviceID: vectors.requestV2.deviceID
            )
            #expect(try verifies(canonical, signature: #require(headers["x-tao-signature"]), key: vectors.alice.signingPublicKey))
        }
    }

    @Test func aBrokerWithoutV2KeepsGettingV1() throws {
        let account = try alice()
        let clock = TaoRequestClock(defaults: nil)
        clock.noteServerInfo(Self.info(capabilities: ["groups"]), serverURL: "https://old.example")
        let url = try #require(URL(string: "https://old.example/v1/history/d?limit=200"))
        let headers = try account.signedHeaders(method: "GET", path: "/v1/history/d", body: Data(), deviceID: "d", url: url, clock: clock)
        #expect(headers["x-tao-signature-version"] == nil)
        let v1 = canonicalRequest(method: "GET", path: "/v1/history/d", timestamp: Int(headers["x-tao-timestamp"]!)!,
                                  nonce: headers["x-tao-nonce"]!, body: Data(), accountID: account.accountID, deviceID: "d")
        #expect(try verifies(v1, signature: headers["x-tao-signature"]!, key: account.signingPublicKey))
        // The capability is per broker: another origin listing it changes nothing here.
        clock.noteServerInfo(Self.info(capabilities: [TaoRequestClock.requestV2Capability]), serverURL: "https://new.example")
        #expect(!clock.signsV2(url))
        #expect(clock.signsV2(URL(string: "https://NEW.example/v1/roster")!))
    }

    static func info(capabilities: [String], serverTime: Int = Int(Date().timeIntervalSince1970)) -> ServerInfoPayload {
        ServerInfoPayload(
            name: "t", version: "1", protocolVersion: "v1", serverTime: serverTime,
            stats: ServerStatsPayload(accountCount: 0, deviceCount: 0, activeDeviceCount: 0, pushTokenCount: 0,
                                      subscriptionCount: 0, requestedSubscriptionCount: 0, acceptedSubscriptionCount: 0,
                                      revokedSubscriptionCount: 0, messageCount: 0, pendingDeliveryCount: 0,
                                      contactBundleCount: 0, onlineAccountCount: 0, onlineDeviceCount: 0),
            capabilities: capabilities
        )
    }
}

// MARK: - The device's clock

struct TaoRequestClockTests {
    @Test func serverInfoSetsTheOffsetAndSmallOnesAreZero() {
        let clock = TaoRequestClock(defaults: nil)
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        clock.noteServerInfo(TaoRequestV2Tests.info(capabilities: [], serverTime: 1_790_000_600), serverURL: "https://a.example", now: now)
        #expect(clock.offset == 600)
        clock.noteServerInfo(TaoRequestV2Tests.info(capabilities: [], serverTime: 1_790_000_029), serverURL: "https://a.example", now: now)
        #expect(clock.offset == 0)
        clock.adopt(serverTime: 1_789_999_971, now: now)
        #expect(clock.offset == 0)
        clock.adopt(serverTime: 1_789_999_970, now: now)
        #expect(clock.offset == -30)
        clock.adopt(serverTime: 1_789_999_000, now: now)
        #expect(clock.offset == -1000)
        // A broker's clock before 2020 is no clock (a fixture's `server_time: 1`).
        clock.adopt(serverTime: 1, now: now)
        #expect(clock.offset == -1000)
    }

    @Test func theOffsetIsKeptInTheSettings() throws {
        let suite = "TaoRequestClockTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        TaoRequestClock(defaults: defaults).adopt(serverTime: Int(Date().timeIntervalSince1970) + 3600)
        let reopened = TaoRequestClock(defaults: defaults)
        #expect(abs(reopened.offset - 3600) <= 1)
        #expect(abs(reopened.now().timeIntervalSinceNow - 3600) <= 2)
    }

    @Test func aClockSkewAnswerIsRead() {
        #expect(TaoRequestClock.clockSkewServerTime(status: 400, body: Data(#"{"error":"clock_skew","server_time":1790000000}"#.utf8)) == 1_790_000_000)
        #expect(TaoRequestClock.clockSkewServerTime(status: 401, body: Data(#"{"error":"clock_skew","server_time":1790000000}"#.utf8)) == nil)
        #expect(TaoRequestClock.clockSkewServerTime(status: 400, body: Data("request timestamp is outside allowed skew".utf8)) == nil)
    }
}

/// A broker on an `.invalid` host whose clock is an hour ahead: every signed request answers
/// `clock_skew` until `acceptAfter` requests have come.
private final class SkewedBrokerProtocol: URLProtocol, @unchecked Sendable {
    static let host = "skewed-broker.invalid"
    nonisolated(unsafe) static var serverTime = 0
    nonisolated(unsafe) static var acceptAfter = Int.max
    nonisolated(unsafe) static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        let accepted = Self.requests.count > Self.acceptAfter
        let (status, body) = accepted
            ? (200, #"{"messages":[],"has_more":false,"read_up_to_id":7}"#)
            : (400, #"{"error":"clock_skew","server_time":\#(Self.serverTime)}"#)
        client?.urlProtocol(
            self,
            didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct TaoClockSkewRetryTests {
    private func run(acceptAfter: Int) async throws -> (result: Result<TaoSystemMessagesPage, Error>, clock: TaoRequestClock) {
        #expect(URLProtocol.registerClass(SkewedBrokerProtocol.self))
        TaoAPISession.register(SkewedBrokerProtocol.self)
        defer { URLProtocol.unregisterClass(SkewedBrokerProtocol.self); TaoAPISession.unregister(SkewedBrokerProtocol.self) }
        SkewedBrokerProtocol.requests = []
        SkewedBrokerProtocol.acceptAfter = acceptAfter
        SkewedBrokerProtocol.serverTime = Int(Date().timeIntervalSince1970) + 3600
        let scope = TaoAppScope.hermetic()
        let clock = scope.clock
        let client = TaoServerClient(serverURL: "https://\(SkewedBrokerProtocol.host)", scope: scope)
        let account = TaoAccount.generate()
        do {
            let page: TaoSystemMessagesPage = try await client.signedRequest(
                method: "GET", path: "/v1/system-messages", body: Data(), account: account, deviceID: "mac", query: "?after=0"
            )
            return (.success(page), clock)
        } catch {
            return (.failure(error), clock)
        }
    }

    @Test func aSkewIsCorrectedAndTheRequestSignedAgainOnce() async throws {
        let (result, clock) = try await run(acceptAfter: 1)
        let page = try result.get()
        #expect(page.readUpToID == 7)
        let requests = SkewedBrokerProtocol.requests
        #expect(requests.count == 2)
        // A busy machine may take seconds to get here; the broker is an hour ahead.
        #expect(abs(clock.offset - 3600) <= 60)
        let first = try #require(requests.first), second = try #require(requests.last)
        #expect(first.value(forHTTPHeaderField: "x-tao-nonce") != second.value(forHTTPHeaderField: "x-tao-nonce"))
        let resigned = try #require(second.value(forHTTPHeaderField: "x-tao-timestamp").flatMap(Int.init))
        #expect(abs(resigned - SkewedBrokerProtocol.serverTime) <= 60)
    }

    @Test func aSecondSkewIsAnOrdinaryErrorNeverALoop() async throws {
        let (result, _) = try await run(acceptAfter: .max)
        #expect(SkewedBrokerProtocol.requests.count == 2)
        guard case .failure(let error) = result, case TaoClientError.server(let body) = error else {
            Issue.record("a second clock_skew must be TaoClientError.server, got \(result)")
            return
        }
        #expect(body.contains("clock_skew"))
    }
}

// MARK: - System messages

struct TaoSystemMessagesTests {
    private func message(_ id: Int, _ code: String, severity: String = "security", params: [String: TaoJSONValue] = [:],
                         text: String = "broker text", at ms: Int64 = 1_795_000_000_000) -> TaoSystemMessage {
        TaoSystemMessage(id: id, code: code, severity: severity, params: params, text: text, createdAtMs: ms)
    }

    @Test func thePageDecodesAndSkipsWhatItCannotRead() throws {
        let page = try JSONDecoder().decode(TaoSystemMessagesPage.self, from: Data("""
        {"messages":[
          {"id":41,"code":"device.added","severity":"security","params":{"device_id":"iphone-2","label":"iPhone"},
           "text":"A new device was connected to your account: iPhone.","created_at_ms":1795000000000},
          {"code":"no id"},
          {"id":42,"code":"admin_token.failures","severity":"security","params":{"count":11},"text":"t","created_at_ms":1795000000001}
        ],"has_more":true,"read_up_to_id":40}
        """.utf8))
        #expect(page.messages.map(\.id) == [41, 42])
        #expect(page.hasMore && page.readUpToID == 40)
        #expect(page.messages[0].isSecurity)
        #expect(page.messages[1].param("count") == "11")
        let inbox = try JSONDecoder().decode(InboxResponsePayload.self, from: Data(#"{"messages":[],"system_revision":41}"#.utf8))
        #expect(inbox.systemRevision == 41)
    }

    @Test func theWordsFollowTheCodeAndFallBackToText() {
        #expect(message(1, "device.added", params: ["device_id": .string("iphone-2"), "label": .string("iPhone")]).words
                == "A new device was connected to your account: iPhone. If it wasn't you, erase it in Settings › Devices.")
        // `label` falls back to `device_id`.
        #expect(message(1, "keys.rotated", params: ["device_id": .string("mac-1")]).words == "Your account's keys were reissued from mac-1.")
        #expect(message(1, "device.wiped", params: ["label": .string("iPad"), "by": .string("account")]).words
                == "iPad is being erased, as ordered from another of your devices.")
        #expect(message(1, "device.wiped", params: ["label": .string("iPad"), "by": .string("admin")]).words
                == "iPad is being erased, as ordered by the server admin.")
        #expect(message(1, "device.removed", params: ["label": .string("iPad")]).words == "The server admin removed iPad from your account.")
        #expect(message(1, "devices.forgotten", severity: "info", params: ["count": .number(4), "devices": .string("iPhone ×3, Mac")]).words
                == "Not used for a long time, so no longer among your devices: iPhone ×3, Mac. A device comes back by itself when TaoS opens on it.")
        #expect(message(1, "device.app_lock_off", params: ["label": .string("Kid's iPhone"), "by": .string("admin")]).words
                == "The server admin turned off the app lock on Kid's iPhone.")
        #expect(message(1, "device.app_lock_on", severity: "info", params: ["device_id": .string("kid-phone")]).words
                == "The server admin turned the app lock back on for kid-phone.")
        #expect(message(1, "account.joined", severity: "info", params: ["display_name": .string("Anna")]).words
                == "Anna joined the server by invitation.")
        #expect(message(1, "admin_token.failures", params: ["count": .number(11)]).words.hasPrefix("The operator token was tried and refused 11 times"))
        #expect(message(1, "announcement", severity: "info", text: "Maintenance at 22:00").words == "Maintenance at 22:00")
        #expect(message(1, "something.new", text: "Something new happened.").words == "Something new happened.")
        // A known code without what it needs: the broker's text.
        #expect(message(1, "device.added", text: "fallback").words == "fallback")
        #expect(TaoSystemMessageText.clockSkew(offsetSeconds: -720).contains("12 minutes"))
    }

    @MainActor @Test func theFeedMergesCountsUnreadAndOnlyGrowsItsReadMark() {
        let feed = TaoSystemFeedCenter(fileURL: nil)
        feed.load(accountID: "me")
        let fresh = feed.merge(TaoSystemMessagesPage(messages: [message(41, "device.added"), message(42, "keys.rotated")],
                                                     hasMore: false, readUpToID: 40))
        #expect(fresh.map(\.id) == [41, 42])
        #expect(feed.newestID == 42 && feed.unreadCount == 2)
        #expect(feed.merge(TaoSystemMessagesPage(messages: [message(42, "keys.rotated")], hasMore: false, readUpToID: 41)).isEmpty)
        #expect(feed.unreadCount == 1)
        feed.setReadUpTo(42)
        feed.setReadUpTo(10)
        #expect(feed.readUpToID == 42 && feed.unreadCount == 0)
        // Another account's feed is dropped.
        feed.load(accountID: "other")
        #expect(feed.lines.isEmpty && feed.newestID == 0)
    }

    @MainActor @Test func theClockLineIsLocalNeverUnreadAndAtMostOnceADay() {
        let feed = TaoSystemFeedCenter(fileURL: nil)
        feed.load(accountID: "me")
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        #expect(!feed.noteClockOffset(299, now: now))
        #expect(feed.noteClockOffset(-600, now: now))
        #expect(!feed.noteClockOffset(-600, now: now.addingTimeInterval(3600)))
        #expect(feed.noteClockOffset(-600, now: now.addingTimeInterval(25 * 3600)))
        #expect(feed.localLines.count == 2 && feed.localLines.allSatisfy { $0.id < 0 })
        #expect(feed.unreadCount == 0 && feed.newestID == 0)
        #expect(feed.lastLine?.words.contains("10 minutes") == true)
    }

    @Test func theRowSortsAmongTheChatsByItsLastLine() {
        let ids = ["pinned", "new", "old", "empty"]
        let dates: [String: Date] = ["pinned": .distantPast, "new": Date(timeIntervalSince1970: 300), "old": Date(timeIntervalSince1970: 100)]
        let index = TaoSystemFeed.rowIndex(ids: ids, isPinned: { $0 == "pinned" }, lastActivity: { dates[$0] },
                                           feedDate: Date(timeIntervalSince1970: 200))
        #expect(index == 2)
        #expect(TaoSystemFeed.rowIndex(ids: ids, isPinned: { $0 == "pinned" }, lastActivity: { dates[$0] },
                                       feedDate: Date(timeIntervalSince1970: 900)) == 1)
        #expect(TaoSystemFeed.rowIndex(ids: [], isPinned: { _ in false }, lastActivity: { _ in nil }, feedDate: .now) == 0)
    }
}
