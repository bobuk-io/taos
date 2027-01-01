//
//  TaoTransferV2Flow.swift
//  TaoS
//
//  docs/protocol.md "Account transfer v2" (schema 46), both sides, shared by macOS (`TaoClientModel`)
//  and iOS (`TaoIOSModel`): the device with the account (A) offers a rendezvous and shows its link as
//  the QR, checks the join, asks "Add …?" with the code and sends the payload sealed to the new
//  device; the new device (N) joins, shows the same code and waits for the payload, which then goes
//  through the ordinary transfer import. The crypto is `TaoTransferV2` (TaoCore.swift).
//

import CryptoKit
import Foundation
import SwiftUI

/// Where the Mac shows the new device's sheet: the main window for a link opened there, Settings for
/// a QR or link read on its Account tab. The iPhone has one place.
enum TaoTransferV2Place: Equatable, Sendable {
    case main
    case settings
}

/// What the flow needs from the app's model.
@MainActor protocol TaoTransferV2Host: TaoScopedHost {
    var account: TaoAccount? { get }
    var serverURL: String { get }
    var deviceID: String { get }
    /// The label this device gives itself: N's join label, A's payload label.
    var deviceRegistrationLabel: String { get }
    /// A request signed as every request of this device (A's routes).
    func transferV2Signed<T: Decodable>(method: String, path: String, body: Data) async throws -> T
    /// The account's own key chain, for a reissued account's payload.
    func transferV2KeyChain() async -> [TaoKeyRotationRecord]
    func transferV2Report(_ message: String, kind: TaoSharedFeedbackKind)
    /// The opened payload (base64url of its JSON), into the ordinary import with its confirmation.
    func transferV2Import(_ payload: String, viaLink: Bool, place: TaoTransferV2Place)
}

@MainActor
@Observable
final class TaoTransferV2Flow {
    // MARK: A — the device with the account

    /// The question A asks once a join holds: "Add “<label>”?" with the code A computed.
    struct Question: Identifiable, Equatable {
        var id: String { transferID }
        var transferID: String
        var label: String
        var code: String
        var joinPublicKey: Data

        var title: String {
            String(localized: "Add “\(label)”?", comment: "transfer_v2_add_title: asked on the device with the account once a new device joined; its name")
        }

        var message: String {
            String(
                localized: "The new device must show the code \(TaoTransferV2.displayCode(code)). Add it only if it shows the same code: it gets this account.",
                comment: "transfer_v2_add_body: the six-digit code, as 123 456"
            )
        }
    }

    enum OfferPhase: Equatable {
        case waiting
        case asking(Question)
        case sending
    }

    struct Offer {
        var link: TaoTransferV2.Link
        var privateKey: Curve25519.KeyAgreement.PrivateKey
        var expiresAt: Date
        var phase: OfferPhase
        var transferID: String { link.transferID }
    }

    private(set) var offer: Offer?
    private(set) var isStartingOffer = false

    /// What the QR shows: the link, or "" with no offer.
    var offerLink: String { offer?.link.url ?? "" }

    /// The open question, for the alert.
    var question: Question? {
        guard case .asking(let question) = offer?.phase else { return nil }
        return question
    }

    /// Whether the alert is up. Any button ends the alert, Add too, and an iPhone clears this before it
    /// runs a task the button started: so the alert's end is no answer. Cancel (Esc as well) is a
    /// button, and leaving the page cancels the offer itself.
    var isAsking: Binding<Bool> {
        Binding(get: { self.question != nil }, set: { _ in })
    }

    /// The line under the QR.
    var offerStatusLine: String? {
        switch offer?.phase {
        case .waiting, .asking:
            String(localized: "Waiting for the new device…", comment: "transfer_v2_waiting: under the transfer QR")
        case .sending:
            String(localized: "Sending…", comment: "transfer_v2_sending: after Add")
        case nil:
            nil
        }
    }

    // MARK: N — the new device

    enum JoinPhase: Equatable {
        case joining
        case waiting
        case opening
        case failed(String)
    }

    struct Join: Identifiable, Equatable {
        let id = UUID()
        var link: TaoTransferV2.Link
        var viaLink: Bool
        var place: TaoTransferV2Place
        var label: String
        var code: String?
        var phase: JoinPhase
        let startedAt: Date
    }

    private(set) var join: Join?

    // MARK: Plumbing

    @ObservationIgnored weak var host: TaoTransferV2Host?
    /// The space the new account goes into: the join and the clock are its own.
    @ObservationIgnored let scope: TaoAppScope
    /// Shorter in tests.
    @ObservationIgnored var pollInterval: Duration = TaoTransferV2.pollInterval
    /// The corrected clock (docs/protocol.md "The device's clock").
    @ObservationIgnored var now: () -> Date = { Date() }
    @ObservationIgnored private var offerTask: Task<Void, Never>?
    @ObservationIgnored private var joinTask: Task<Void, Never>?

    init(scope: TaoAppScope) {
        self.scope = scope
        now = { scope.clock.now() }
    }

    // MARK: A

    /// `POST /v1/transfers`, then the link as the QR and the polling. The owner check has run.
    func startOffer() async {
        guard let host, host.account != nil else { return }
        cancelOffer()
        isStartingOffer = true
        defer { isStartingOffer = false }
        do {
            guard let server = TaoServerAddress.normalized(host.serverURL) else { throw TaoClientError.invalidURL }
            let created: TaoTransferV2.Created = try await host.transferV2Signed(
                method: "POST", path: "/v1/transfers", body: Data("{}".utf8)
            )
            guard TaoTransferV2.isTransferID(created.transferID) else { throw TaoClientError.invalidResponse }
            let privateKey = Curve25519.KeyAgreement.PrivateKey()
            let link = TaoTransferV2.Link(
                server: server, transferID: created.transferID,
                secret: Data.secureRandom(count: 32), offerPublicKey: privateKey.publicKey.rawRepresentation
            )
            // The broker's ten minutes, never more than ten of this device's own.
            let brokerEnd = Date(timeIntervalSince1970: TimeInterval(created.expiresAt) / 1000)
            let expiresAt = min(brokerEnd, now().addingTimeInterval(TaoAccountTransfer.lifetime))
            offer = Offer(link: link, privateKey: privateKey, expiresAt: expiresAt, phase: .waiting)
            let id = created.transferID
            offerTask = Task { [weak self] in await self?.pollOffer(id) }
        } catch {
            host.transferV2Report(
                String(localized: "Couldn't start the transfer: \(error.localizedDescription)", comment: "transfer_v2_start_failed"),
                kind: .error
            )
        }
    }

    private func pollOffer(_ transferID: String) async {
        while !Task.isCancelled, let offer, offer.transferID == transferID {
            if now() >= offer.expiresAt {
                endOffer(cancel: true)
                return
            }
            do {
                guard let host else { return }
                let status: TaoTransferV2.Status = try await host.transferV2Signed(
                    method: "GET", path: "/v1/transfers/\(transferID)", body: Data()
                )
                guard self.offer?.transferID == transferID else { return }
                switch status.state {
                case "joined":
                    if self.offer?.phase == .waiting { checkJoin(status.joiner) }
                case "delivered":
                    let label = status.joiner?.label ?? question?.label ?? ""
                    endOffer(cancel: false)
                    host.transferV2Report(
                        String(localized: "The account is on “\(label)” now.", comment: "transfer_v2_delivered: the new device's name"),
                        kind: .success
                    )
                    return
                case "cancelled":
                    endOffer(cancel: false)
                    return
                default:
                    break
                }
            } catch TaoTransferV2Error.broker {
                // Expired, gone or cancelled at the broker: nothing more to show.
                endOffer(cancel: false)
                return
            } catch {
                // Offline for a moment: ask again.
            }
            try? await Task.sleep(for: pollInterval)
        }
    }

    /// The broker cannot know the secret, so a proof that does not verify is somebody else's join.
    private func checkJoin(_ joiner: TaoTransferV2.Joiner?) {
        guard var offer else { return }
        guard let joiner, let publicKey = joiner.publicKey, let proof = joiner.proof,
              TaoTransferV2.proofHolds(proof, secret: offer.link.secret, transferID: offer.transferID, publicKey: publicKey, label: joiner.label),
              let joinPublicKey = try? Data(base64URL: publicKey), joinPublicKey.count == 32,
              let shared = try? TaoTransferV2.sharedSecret(privateKey: offer.privateKey, publicKey: joinPublicKey) else {
            endOffer(cancel: true)
            host?.transferV2Report(TaoTransferV2Error.someoneElseAnswered.localizedDescription, kind: .error)
            return
        }
        let code = TaoTransferV2.code(
            shared: shared, secret: offer.link.secret,
            offerPublicKey: offer.link.offerPublicKey, joinPublicKey: joinPublicKey
        )
        offer.phase = .asking(Question(transferID: offer.transferID, label: joiner.label, code: code, joinPublicKey: joinPublicKey))
        self.offer = offer
    }

    /// The question's Add. The question is answered before this returns, so that nothing that follows
    /// the button finds it still open.
    func add(_ question: Question) {
        guard self.question == question, let offer = beginSending() else { return }
        Task { await send(offer, to: question) }
    }

    /// `add`, awaited.
    func confirmJoin() async {
        guard let question, let offer = beginSending() else { return }
        await send(offer, to: question)
    }

    private func beginSending() -> Offer? {
        guard host?.account != nil else { return nil }
        offer?.phase = .sending
        return offer
    }

    /// The payload, sealed to the new device's key, `PUT …/payload`. The polling goes on and sees it
    /// delivered.
    private func send(_ offer: Offer, to question: Question) async {
        guard let host, let account = host.account else { return }
        do {
            let chain = account.keyGeneration > 0 ? await host.transferV2KeyChain() : []
            let payload = try account.transferPayloadJSON(
                deviceID: host.deviceID, label: host.deviceRegistrationLabel, serverURL: host.serverURL,
                keyChain: chain, now: now()
            )
            let shared = try TaoTransferV2.sharedSecret(privateKey: offer.privateKey, publicKey: question.joinPublicKey)
            let key = TaoTransferV2.payloadKey(
                shared: shared, secret: offer.link.secret,
                offerPublicKey: offer.link.offerPublicKey, joinPublicKey: question.joinPublicKey
            )
            let sealed = try TaoTransferV2.seal(payload, key: key, transferID: offer.transferID)
            let _: TaoTransferV2.Fetched = try await host.transferV2Signed(
                method: "PUT", path: "/v1/transfers/\(offer.transferID)/payload",
                body: JSON.data(TaoTransferV2.SealRequest(sealed: sealed))
            )
        } catch {
            guard self.offer?.transferID == offer.transferID else { return }
            endOffer(cancel: true)
            host.transferV2Report(
                String(localized: "Transfer failed: \(error.localizedDescription)", comment: "transfer_v2_send_failed"),
                kind: .error
            )
        }
    }

    /// The question's Cancel, leaving the transfer page, a new export: the rendezvous is cancelled.
    func cancelOffer() {
        endOffer(cancel: true)
    }

    private func endOffer(cancel: Bool) {
        guard let offer else { return }
        self.offer = nil
        offerTask?.cancel()
        offerTask = nil
        guard cancel, let host else { return }
        let transferID = offer.transferID
        Task {
            let _: TaoTransferV2.Fetched? = try? await host.transferV2Signed(
                method: "DELETE", path: "/v1/transfers/\(transferID)", body: Data()
            )
        }
    }

    // MARK: N

    /// Joins the rendezvous the link names and waits for the payload. `viaLink`: an opened or pasted
    /// link rather than the in-app scanner (docs/protocol.md "Account Transfer QR", "Confirmation").
    func startJoin(_ link: TaoTransferV2.Link, viaLink: Bool, place: TaoTransferV2Place = .main) {
        guard let host else { return }
        cancelJoin()
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let token = TaoTransferV2.newFetchToken()
        let label = TaoTransferV2.joinLabel(host.deviceRegistrationLabel)
        var join = Join(link: link, viaLink: viaLink, place: place, label: label, code: nil, phase: .joining, startedAt: now())
        guard let shared = try? TaoTransferV2.sharedSecret(privateKey: privateKey, publicKey: link.offerPublicKey) else {
            join.phase = .failed(TaoTransferV2Error.notTransferCode.localizedDescription)
            self.join = join
            return
        }
        join.code = TaoTransferV2.code(
            shared: shared, secret: link.secret,
            offerPublicKey: link.offerPublicKey, joinPublicKey: privateKey.publicKey.rawRepresentation
        )
        self.join = join
        let id = join.id
        joinTask = Task { [weak self] in
            await self?.runJoin(id: id, privateKey: privateKey, shared: shared, token: token)
        }
    }

    private func runJoin(id: UUID, privateKey: Curve25519.KeyAgreement.PrivateKey, shared: Data, token: String) async {
        guard let join, join.id == id else { return }
        let link = join.link
        let client = TaoServerClient(serverURL: link.server, scope: scope)
        let publicKey = privateKey.publicKey.rawRepresentation.base64URLString()
        do {
            _ = try await client.joinTransfer(link.transferID, request: TaoTransferV2.JoinRequest(
                publicKey: publicKey, label: join.label, fetchTokenHash: TaoTransferV2.fetchTokenHash(token),
                proof: TaoTransferV2.proof(secret: link.secret, transferID: link.transferID, publicKey: publicKey, label: join.label)
            ))
            setJoinPhase(.waiting, id: id)
            let key = TaoTransferV2.payloadKey(
                shared: shared, secret: link.secret,
                offerPublicKey: link.offerPublicKey, joinPublicKey: privateKey.publicKey.rawRepresentation
            )
            while true {
                try Task.checkCancellation()
                // Past the rendezvous's ten minutes and the clocks' leeway: the broker would say so too.
                if now().timeIntervalSince(join.startedAt) > TaoAccountTransfer.lifetime + TaoAccountTransfer.clockLeeway {
                    throw TaoTransferV2Error.broker("transfer_expired")
                }
                let fetched: TaoTransferV2.Fetched
                do {
                    fetched = try await client.fetchTransferPayload(link.transferID, token: token)
                } catch let error as TaoTransferV2Error {
                    throw error
                } catch is CancellationError {
                    return
                } catch {
                    // Offline for a moment: ask again.
                    try await Task.sleep(for: pollInterval)
                    continue
                }
                if fetched.state == "sealed", let sealed = fetched.sealed {
                    setJoinPhase(.opening, id: id)
                    let plaintext = try TaoTransferV2.open(sealed, key: key, transferID: link.transferID)
                    let payload = try TaoTransferV2.importablePayload(plaintext, link: link)
                    guard let current = self.join, current.id == id else { return }
                    self.join = nil
                    joinTask = nil
                    host?.transferV2Import(payload, viaLink: current.viaLink, place: current.place)
                    return
                }
                try await Task.sleep(for: pollInterval)
            }
        } catch is CancellationError {
            return
        } catch {
            setJoinPhase(.failed(error.localizedDescription), id: id)
        }
    }

    private func setJoinPhase(_ phase: JoinPhase, id: UUID) {
        guard var join, join.id == id else { return }
        join.phase = phase
        self.join = join
    }

    /// N's Cancel or Close: stop waiting. The rendezvous expires on its own.
    func cancelJoin() {
        joinTask?.cancel()
        joinTask = nil
        join = nil
    }

    #if DEBUG
    /// Tests: an offer the flow made, its secret and key, to answer as a stranger would.
    var debugOfferLink: TaoTransferV2.Link? { offer?.link }

    /// Demo: an offer that is on no server and holds no key of anybody's, for the transfer page's shot.
    func debugShowOffer() {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let link = TaoTransferV2.Link(
            server: "https://demo.invalid", transferID: Data.secureRandom(count: 16).base64URLString(),
            secret: Data.secureRandom(count: 32), offerPublicKey: key.publicKey.rawRepresentation
        )
        offer = Offer(link: link, privateKey: key, expiresAt: now().addingTimeInterval(TaoAccountTransfer.lifetime), phase: .waiting)
    }
    #endif
}

// MARK: - The model's side

extension TaoSharedSecurityModel {
    func transferV2Signed<T: Decodable>(method: String, path: String, body: Data) async throws -> T {
        try await signedRequest(method: method, path: path, body: body)
    }

    func transferV2KeyChain() async -> [TaoKeyRotationRecord] {
        await ownKeyChainForTransfer()
    }

    func transferV2Report(_ message: String, kind: TaoSharedFeedbackKind) {
        reportShared(message, kind: kind)
    }

    /// Whether Export offers v2 (docs/protocol.md "Account transfer v2"): what the broker lists now,
    /// else what it listed last. A broker that lists `transfer-v2` never gets a v1 QR shown (3.6-1).
    func exportsTransferV2() async -> Bool {
        if !isHermeticLaunch, let info = try? await serverClient.serverInfo() {
            serverCapabilities = Set(info.capabilities ?? [])
        }
        return TaoTransferV2.offersV2(capabilities: serverCapabilities)
    }
}

// MARK: - Views (both platforms)

extension View {
    /// A's question once a join holds: **Add** / **Cancel**.
    func taoTransferV2Question(_ flow: TaoTransferV2Flow) -> some View {
        alert(
            flow.question?.title ?? "",
            isPresented: flow.isAsking,
            presenting: flow.question
        ) { question in
            Button(String(localized: "Add", comment: "transfer_v2_add: sends the account to the new device")) {
                flow.add(question)
            }
            Button(String(localized: "Cancel", comment: "transfer_v2_add_cancel: cancels the transfer"), role: .cancel) {
                flow.cancelOffer()
            }
        } message: { question in
            Text(question.message)
        }
    }

    /// N's sheet: the code to compare, then the wait for the other device. `place` picks the Mac's
    /// window; the iPhone passes `.main`. `isEnabled` lets the iPhone keep it off while its scanner
    /// cover is still up.
    func taoTransferV2JoinSheet(_ flow: TaoTransferV2Flow, place: TaoTransferV2Place, isEnabled: Bool = true) -> some View {
        sheet(isPresented: Binding(
            get: { isEnabled && flow.join?.place == place },
            set: { if !$0, flow.join?.place == place { flow.cancelJoin() } }
        )) {
            TaoTransferV2JoinView(flow: flow)
        }
    }
}

/// N's sheet (docs/client-ui.md §4.22.15).
struct TaoTransferV2JoinView: View {
    var flow: TaoTransferV2Flow

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "iphone.and.arrow.forward")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            if let join = flow.join {
                if case .failed(let message) = join.phase {
                    Text(message)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    if let code = join.code {
                        Text(String(localized: "Code \(TaoTransferV2.displayCode(code))", comment: "transfer_v2_join_title: the six digits, as 090 718"))
                            .font(.system(size: 40, weight: .semibold, design: .monospaced))
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                    }
                    Text(String(localized: "Confirm this code on your other device.", comment: "transfer_v2_join_body: under the code on the new device"))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    ProgressView().controlSize(.small)
                }
                Button(isFailed(join.phase)
                       ? String(localized: "Close", comment: "transfer_v2_join_close: closes the failed transfer sheet")
                       : String(localized: "Cancel", comment: "transfer_v2_join_cancel: stops waiting for the other device"),
                       role: .cancel) {
                    flow.cancelJoin()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(minWidth: 320, maxWidth: 420)
    }

    private func isFailed(_ phase: TaoTransferV2Flow.JoinPhase) -> Bool {
        if case .failed = phase { return true }
        return false
    }
}
