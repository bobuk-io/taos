//
//  TaoTransferV2Tests.swift
//  TaoSTests
//
//  docs/protocol.md "Account transfer v2" (schema 46): the shared vectors (`TaoTransferV2Vectors`,
//  from `Bot/tests/transfer_v2_vectors.json`), the transfer routes' refusals, and both sides of a
//  transfer — A offers, N joins, A checks the proof and asks with the code, A seals, N opens and
//  imports — against a scripted rendezvous broker.
//

import AppKit
import CryptoKit
import Foundation
import SwiftUI
import Testing
@testable import TaoS

struct TaoTransferV2VectorTests {
    @Test func theSharedVectorsPass() {
        let failures = TaoTransferV2Vectors.failures()
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
    }

    @Test func theEmbeddedVectorsAreTheFile() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = try String(contentsOf: repository.appendingPathComponent("Bot/tests/transfer_v2_vectors.json"), encoding: .utf8)
        #expect(TaoTransferV2Vectors.json + "\n" == file, "copy Bot/tests/transfer_v2_vectors.json into TaoGroupVectors.swift")
    }

    @Test func theCodeIsSixDigitsWithLeadingZeros() throws {
        let vectors = try TaoTransferV2Vectors.decoded()
        #expect(vectors.code == "090718")
        #expect(TaoTransferV2.displayCode(vectors.code) == "090 718")
    }

    @Test func aTransferLinkIsReadAsAnInvitationAndABrokenOneIsRefused() throws {
        let vectors = try TaoTransferV2Vectors.decoded()
        guard case .transferInvitation(let link) = try TaoQRCodePayload.parse(vectors.link) else {
            Issue.record("expected a transfer invitation"); return
        }
        #expect(link.transferID == vectors.transfer_id && link.server == vectors.server)
        for item in vectors.links.invalid where TaoTransferV2.Link.isLinkDevice(item.link) {
            #expect(throws: TaoTransferV2Error.notTransferCode) { try TaoQRCodePayload.parse(item.link) }
        }
        #expect(TaoTransferV2Error.notTransferCode.localizedDescription == "This is not a TaoS transfer code.")
    }

    @Test func theJoinLabelIsAtMostSixtyFourCodePointsWithoutControls() {
        #expect(TaoTransferV2.joinLabel("  Mac\u{0007}Book \n") == "MacBook")
        #expect(TaoTransferV2.joinLabel(String(repeating: "й", count: 80)).unicodeScalars.count == 64)
        #expect(TaoTransferV2.joinLabel("\u{0001}") == "TaoS")
    }

    @Test func theRoutesRefusalsAreTheirOwnNotAnAccountDeleted() {
        func refusal(_ status: Int, _ body: String) -> TaoTransferV2Error? {
            TaoTransferV2Error.refusal(status: status, body: Data(body.utf8))
        }
        #expect(refusal(410, #"{"error":"transfer_expired"}"#) == .broker("transfer_expired"))
        #expect(refusal(409, #"{"error":"transfer_taken"}"#)?.localizedDescription
            == "This transfer code was already used. Show a new one on the other device.")
        #expect(refusal(410, #"{"error":"transfer_cancelled"}"#)?.localizedDescription == "The other device cancelled the transfer.")
        #expect(refusal(404, #"{"error":"transfer_not_found"}"#)?.localizedDescription
            == "This transfer code has expired. Show a new one on the other device.")
        #expect(refusal(403, #"{"error":"transfer_token_invalid"}"#)?.localizedDescription
            == "This transfer did not come through. Show a new code on the other device.")
        #expect(refusal(410, #"{"error":"account deleted"}"#) == nil)
        #expect(refusal(200, #"{"error":"transfer_expired"}"#) == nil)
    }

    /// 3.6-1: a broker that lists `transfer-v2` gets v2 only.
    @Test func v2IsOfferedExactlyWhenTheBrokerListsIt() {
        #expect(TaoTransferV2.offersV2(capabilities: ["transfer-v2", "groups"]))
        #expect(!TaoTransferV2.offersV2(capabilities: ["groups"]))
    }

    @MainActor
    @Test func theMacExportsV2OnABrokerWithTransferV2AndV1Otherwise() async {
        let model = TaoClientModel()
        model.debugSetServerCapabilities([TaoTransferV2.capability])
        #expect(await model.exportsTransferV2())
        model.debugSetServerCapabilities([])
        #expect(!(await model.exportsTransferV2()))
    }
}

// MARK: - The rendezvous, scripted

/// A rendezvous broker on an `.invalid` host, as docs/protocol.md "Account transfer v2" describes it.
/// Signatures are not checked: the routes and their states are what is under test.
private final class RendezvousBroker: URLProtocol, @unchecked Sendable {
    static let host = "rendezvous-broker.invalid"
    struct Rendezvous {
        var state = "waiting"
        var publicKey: String?
        var label: String?
        var proof: String?
        var tokenHash: String?
        var sealed: String?
    }
    nonisolated(unsafe) static var transfers: [String: Rendezvous] = [:]
    nonisolated(unsafe) static var seen: [String] = []
    nonisolated(unsafe) static var next = 0
    static let lock = NSLock()

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        transfers = [:]; seen = []; next = 0
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private func body() -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            stream.close()
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func answer() -> (Int, Any) {
        let method = request.httpMethod ?? "GET"
        let parts = (request.url?.path ?? "").split(separator: "/").map(String.init)
        Self.seen.append("\(method) \(request.url?.path ?? "")")
        guard parts.count >= 2, parts[0] == "v1", parts[1] == "transfers" else { return (404, ["error": "not found"]) }
        if parts.count == 2, method == "POST" {
            Self.next += 1
            let id = "transfer\(Self.next)"
            Self.transfers[id] = Rendezvous()
            return (200, ["transfer_id": id, "expires_at": Int64(Date().timeIntervalSince1970 * 1000) + 600_000])
        }
        let id = parts[2]
        if id == "gone" { return (410, ["error": "transfer_expired"]) }
        guard var rendezvous = Self.transfers[id] else { return (404, ["error": "transfer_not_found"]) }
        defer { Self.transfers[id] = rendezvous }
        switch (method, parts.count > 3 ? parts[3] : "") {
        case ("POST", "join"):
            if rendezvous.state == "cancelled" { return (410, ["error": "transfer_cancelled"]) }
            let body = body()
            guard rendezvous.publicKey == nil else { return (409, ["error": "transfer_taken"]) }
            rendezvous.publicKey = body["public_key"] as? String
            rendezvous.label = body["label"] as? String
            rendezvous.proof = body["proof"] as? String
            rendezvous.tokenHash = body["fetch_token_hash"] as? String
            rendezvous.state = "joined"
            return (200, ["transfer_id": id, "expires_at": 0])
        case ("GET", ""):
            var status: [String: Any] = ["transfer_id": id, "expires_at": 0, "state": rendezvous.state]
            if let key = rendezvous.publicKey {
                status["joiner"] = ["public_key": key, "label": rendezvous.label ?? "", "proof": rendezvous.proof ?? "", "joined_at": 1]
            } else if rendezvous.state == "delivered" {
                status["joiner"] = ["label": rendezvous.label ?? "", "joined_at": 1]
            }
            return (200, status)
        case ("PUT", "payload"):
            guard rendezvous.state == "joined" else { return (409, ["error": "transfer_not_joined"]) }
            rendezvous.sealed = body()["sealed"] as? String
            rendezvous.state = "sealed"
            return (200, ["state": "sealed"])
        case ("DELETE", ""):
            rendezvous.state = "cancelled"
            rendezvous.publicKey = nil
            rendezvous.sealed = nil
            return (200, ["state": "cancelled"])
        case ("GET", "payload"):
            if rendezvous.state == "cancelled" { return (410, ["error": "transfer_cancelled"]) }
            if rendezvous.state == "delivered" { return (410, ["error": "transfer_delivered"]) }
            let token = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "token" }?.value ?? ""
            guard rendezvous.tokenHash == TaoTransferV2.fetchTokenHash(token) else { return (403, ["error": "transfer_token_invalid"]) }
            guard rendezvous.state == "sealed", let sealed = rendezvous.sealed else { return (200, ["state": "joined"]) }
            rendezvous.state = "delivered"
            rendezvous.publicKey = nil
            rendezvous.sealed = nil
            return (200, ["state": "sealed", "sealed": sealed])
        default:
            return (404, ["error": "not found"])
        }
    }

    override func startLoading() {
        Self.lock.lock()
        let (status, object) = answer()
        Self.lock.unlock()
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
        )!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
private final class TestTransferHost: TaoTransferV2Host {
    let scope = TaoAppScope.hermetic()
    var account: TaoAccount?
    var serverURL = "https://\(RendezvousBroker.host)"
    var deviceID = UUID().uuidString
    var deviceRegistrationLabel: String
    var reports: [(String, TaoSharedFeedbackKind)] = []
    var imported: [(payload: String, viaLink: Bool)] = []
    var onImport: ((String) -> Void)?

    init(account: TaoAccount?, label: String) {
        self.account = account
        self.deviceRegistrationLabel = label
    }

    func transferV2Signed<T: Decodable>(method: String, path: String, body: Data) async throws -> T {
        guard let account else { throw TaoClientError.missingAccount }
        let client = TaoServerClient(serverURL: serverURL, scope: .hermetic())
        return try await client.signedRequest(method: method, path: path, body: body, account: account, deviceID: deviceID)
    }

    func transferV2KeyChain() async -> [TaoKeyRotationRecord] { [] }

    func transferV2Report(_ message: String, kind: TaoSharedFeedbackKind) { reports.append((message, kind)) }

    func transferV2Import(_ payload: String, viaLink: Bool, place: TaoTransferV2Place) {
        imported.append((payload, viaLink))
        onImport?(payload)
    }
}

@MainActor
@Suite(.serialized)
struct TaoTransferV2FlowTests {
    private func withBroker(_ body: () async throws -> Void) async rethrows {
        URLProtocol.registerClass(RendezvousBroker.self)
        TaoAPISession.register(RendezvousBroker.self)
        RendezvousBroker.reset()
        defer {
            URLProtocol.unregisterClass(RendezvousBroker.self)
            TaoAPISession.unregister(RendezvousBroker.self)
        }
        try await body()
    }

    private func flow(_ host: TestTransferHost) -> TaoTransferV2Flow {
        let flow = TaoTransferV2Flow()
        flow.host = host
        flow.pollInterval = .milliseconds(20)
        return flow
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out waiting: \(what)")
    }

    @Test func theAccountMovesOnceTheCodesAreConfirmed() async throws {
        try await withBroker {
            let account = TaoAccount.generate()
            let hostA = TestTransferHost(account: account, label: "iPhone")
            let hostN = TestTransferHost(account: nil, label: "MacBook Алисы")
            let a = flow(hostA), n = flow(hostN)

            await a.startOffer()
            let link = try #require(TaoTransferV2.Link.parse(a.offerLink))
            #expect(link.server == hostA.serverURL && !a.offerLink.isEmpty)
            #expect(a.offerStatusLine == "Waiting for the new device…")

            n.startJoin(link, viaLink: false)
            await eventually("A's question") { a.question != nil }
            let question = try #require(a.question)
            #expect(question.label == "MacBook Алисы")
            #expect(question.code == n.join?.code, "both devices show the same code")
            #expect(question.title == "Add “MacBook Алисы”?")
            await eventually("N waits") { n.join?.phase == .waiting }

            await a.confirmJoin()
            await eventually("N imports") { !hostN.imported.isEmpty }
            let imported = try #require(hostN.imported.first)
            #expect(!imported.viaLink)
            let transferred = try TaoAccount.importTransferPayload(imported.payload)
            #expect(transferred.account.accountID == account.accountID)
            #expect(transferred.serverURL == hostA.serverURL)
            // 3.1: the device and request keys never travel; the new device makes and registers its
            // own (`registerThisDevice` → `ensureDeviceKeys`).
            #expect(transferred.account.requestKey == nil && transferred.account.deviceKey == nil)
            #expect(n.join == nil)

            await eventually("A hears it was delivered") { a.offer == nil }
            #expect(hostA.reports.last?.0 == "The account is on “MacBook Алисы” now.")
            // The payload went through the broker sealed: never in the clear.
            let sealedPuts = RendezvousBroker.seen.filter { $0.hasPrefix("PUT ") }
            #expect(sealedPuts.count == 1)
        }
    }

    /// An alert clears its binding when a button ends it, Add too: on an iPhone before a task the
    /// button started runs, and that counted as Cancel (Add sent `DELETE`, never the payload).
    @Test(arguments: [false, true])
    func theAlertsEndIsNoCancel(before: Bool) async throws {
        try await withBroker {
            let hostA = TestTransferHost(account: TaoAccount.generate(), label: "iPhone")
            let hostN = TestTransferHost(account: nil, label: "Mac")
            let a = flow(hostA), n = flow(hostN)
            await a.startOffer()
            n.startJoin(try #require(TaoTransferV2.Link.parse(a.offerLink)), viaLink: false)
            await eventually("A's question") { a.question != nil }
            let question = try #require(a.question)
            if before { a.isAsking.wrappedValue = false }
            a.add(question)
            #expect(a.question == nil && a.offerStatusLine == "Sending…")
            if !before { a.isAsking.wrappedValue = false }
            await eventually("N imports") { !hostN.imported.isEmpty }
            await eventually("A hears it was delivered") { a.offer == nil }
            #expect(hostA.reports.last?.0 == "The account is on “Mac” now.")
            #expect(!RendezvousBroker.seen.contains { $0.hasPrefix("DELETE ") })
        }
    }

    /// The same by the alert's own button, pressed in a window.
    @Test func pressingAddInTheAlertSendsTheAccount() async throws {
        try await withBroker {
            let account = TaoAccount.generate()
            let hostA = TestTransferHost(account: account, label: "iPhone")
            let hostN = TestTransferHost(account: nil, label: "Mac")
            let a = flow(hostA), n = flow(hostN)
            try await withWindow({ Color.clear.taoTransferV2Question(a) }) { window in
                await a.startOffer()
                n.startJoin(try #require(TaoTransferV2.Link.parse(a.offerLink)), viaLink: false)
                try await press("Add", in: window)
                await eventually("N imports or fails") {
                    if case .failed = n.join?.phase { return true }
                    return !hostN.imported.isEmpty
                }
                #expect(n.join == nil, "\(String(describing: n.join?.phase))")
                #expect(hostN.imported.count == 1)
                await eventually("A hears it was delivered") { a.offer == nil }
                #expect(hostA.reports.last?.0 == "The account is on “Mac” now.")
                #expect(!RendezvousBroker.seen.contains { $0.hasPrefix("DELETE ") })
                await eventually("the alert is gone") { window.attachedSheet == nil }
            }
        }
    }

    @Test func pressingCancelInTheAlertCancelsTheTransfer() async throws {
        try await withBroker {
            let hostA = TestTransferHost(account: TaoAccount.generate(), label: "iPhone")
            let hostN = TestTransferHost(account: nil, label: "Mac")
            let a = flow(hostA), n = flow(hostN)
            try await withWindow({ Color.clear.taoTransferV2Question(a) }) { window in
                await a.startOffer()
                n.startJoin(try #require(TaoTransferV2.Link.parse(a.offerLink)), viaLink: false)
                try await press("Cancel", in: window)
                await eventually("N hears it") { n.join?.phase == .failed("The other device cancelled the transfer.") }
                #expect(a.offer == nil && hostN.imported.isEmpty)
            }
        }
    }

    /// The new device's next step: the sheet with the code goes, and the question about the account
    /// comes up in the same window.
    @Test func theImportQuestionFollowsTheCodeSheet() async throws {
        try await withBroker {
            let hostA = TestTransferHost(account: TaoAccount.generate(), label: "iPhone")
            let hostN = TestTransferHost(account: nil, label: "Mac")
            let a = flow(hostA), n = flow(hostN)
            let model = TaoClientModel()
            hostN.onImport = { payload in
                guard let incoming = try? TaoAccount.importTransferPayload(payload) else { return }
                model.pendingAccountReplacement = TaoAccountReplacementRequest(
                    payload: payload,
                    question: TaoAccountTransfer.Question(
                        confirmation: .openedLink, currentAccountName: nil, incomingAccountID: incoming.account.accountID,
                        serverURL: incoming.serverURL, currentServerURL: ""
                    ),
                    origin: .link
                )
            }
            try await withWindow({
                Color.clear
                    .taoAccountReplacementAlert(model: model, origin: .link)
                    .background { Color.clear.frame(width: 0, height: 0).taoTransferV2JoinSheet(n, place: .main) }
            }) { window in
                await a.startOffer()
                n.startJoin(try #require(TaoTransferV2.Link.parse(a.offerLink)), viaLink: true)
                await eventually("the sheet with the code") { window.attachedSheet != nil && a.question != nil }
                await a.confirmJoin()
                try await press("Cancel", in: window, when: { model.pendingAccountReplacement != nil })
                await eventually("answered") { model.pendingAccountReplacement == nil }
            }
        }
    }

    /// The view is made in a body of its own, as in the app: what it reads of the flow is then observed.
    private struct Page<Content: View>: View {
        @ViewBuilder let content: () -> Content

        var body: some View { content().frame(width: 480, height: 320) }
    }

    private func withWindow(@ViewBuilder _ view: @escaping () -> some View, _ body: (NSWindow) async throws -> Void) async throws {
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -3000, width: 480, height: 320),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: Page(content: view))
        window.orderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.orderOut(nil)
            window.close()
        }
        try await body(window)
    }

    /// Clicks the button of the alert over the window, once it is there.
    private func press(_ title: String, in window: NSWindow, when ready: () -> Bool = { true }) async throws {
        func button(in view: NSView?) -> NSButton? {
            guard let view else { return nil }
            if let button = view as? NSButton, button.title == title { return button }
            return view.subviews.lazy.compactMap { button(in: $0) }.first
        }
        var found: NSButton?
        await eventually("the button \(title)") {
            found = ready() ? button(in: window.attachedSheet?.contentView) : nil
            return found != nil
        }
        try #require(found).performClick(nil)
    }

    @Test func aJoinWhoseProofDoesNotHoldIsSomebodyElseAndNothingIsSent() async throws {
        try await withBroker {
            let hostA = TestTransferHost(account: TaoAccount.generate(), label: "iPhone")
            let a = flow(hostA)
            await a.startOffer()
            let link = try #require(TaoTransferV2.Link.parse(a.offerLink))
            // A stranger who has the transfer id but not the secret.
            let stranger = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64URLString()
            let client = TaoServerClient(serverURL: link.server)
            _ = try await client.joinTransfer(link.transferID, request: TaoTransferV2.JoinRequest(
                publicKey: stranger, label: "Thief", fetchTokenHash: TaoTransferV2.fetchTokenHash("x"),
                proof: TaoTransferV2.proof(secret: Data(repeating: 7, count: 32), transferID: link.transferID, publicKey: stranger, label: "Thief")
            ))
            await eventually("A gives up") { a.offer == nil }
            #expect(a.question == nil)
            #expect(hostA.reports.last?.0 == "Somebody else answered this transfer code. Nothing was sent. Show a new code.")
            await eventually("the rendezvous is cancelled") { RendezvousBroker.seen.contains { $0.hasPrefix("DELETE ") } }
            #expect(!RendezvousBroker.seen.contains { $0.hasPrefix("PUT ") })
        }
    }

    @Test func cancellingOnTheOldDeviceTellsTheNewOne() async throws {
        try await withBroker {
            let hostA = TestTransferHost(account: TaoAccount.generate(), label: "iPhone")
            let a = flow(hostA)
            let hostN = TestTransferHost(account: nil, label: "Mac")
            let n = flow(hostN)
            defer { withExtendedLifetime(hostA) {} }
            await a.startOffer()
            n.startJoin(try #require(TaoTransferV2.Link.parse(a.offerLink)), viaLink: true)
            await eventually("A's question") { a.question != nil }
            a.cancelOffer()
            #expect(a.offer == nil)
            await eventually("N hears it") {
                if case .failed = n.join?.phase { return true }
                return false
            }
            #expect(n.join?.phase == .failed("The other device cancelled the transfer."))
            #expect(hostN.imported.isEmpty)
        }
    }

    /// A 410 from a transfer route, signed (A) or not (N), is the transfer's own refusal and never
    /// reaches the account-deleted handling.
    @Test func aTransfersFourTenIsNotAnAccountDeleted() async throws {
        try await withBroker {
            let host = TestTransferHost(account: TaoAccount.generate(), label: "iPhone")
            do {
                let _: TaoTransferV2.Status = try await host.transferV2Signed(method: "GET", path: "/v1/transfers/gone", body: Data())
                Issue.record("expected a refusal")
            } catch let error as TaoTransferV2Error {
                #expect(error == .broker("transfer_expired"))
            }
            let client = TaoServerClient(serverURL: host.serverURL)
            do {
                _ = try await client.fetchTransferPayload("gone", token: "x")
                Issue.record("expected a refusal")
            } catch let error as TaoTransferV2Error {
                #expect(error == .broker("transfer_expired"))
            }
        }
    }

    @Test func aSecondJoinIsRefusedAsTaken() async throws {
        try await withBroker {
            // The flow holds its host weakly: the test keeps them.
            let hosts = [TestTransferHost(account: TaoAccount.generate(), label: "iPhone"),
                         TestTransferHost(account: nil, label: "Mac"),
                         TestTransferHost(account: nil, label: "Other")]
            defer { withExtendedLifetime(hosts) {} }
            let a = flow(hosts[0])
            await a.startOffer()
            let link = try #require(TaoTransferV2.Link.parse(a.offerLink))
            let first = flow(hosts[1])
            first.startJoin(link, viaLink: false)
            await eventually("the first joins") { first.join?.phase == .waiting }
            let second = flow(hosts[2])
            second.startJoin(link, viaLink: false)
            await eventually("the second is refused") { second.join?.phase != .joining }
            #expect(second.join?.phase == .failed("This transfer code was already used. Show a new one on the other device."))
            first.cancelJoin()
            a.cancelOffer()
        }
    }
}
