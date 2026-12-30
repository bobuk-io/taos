//
//  TaoAccountDeletionTests.swift
//  TaoSTests
//
//  docs/client.md "Deleting the account": a 410 from the broker is its own error, and the macOS
//  model leaves the account — after Delete Account, or when anything it signs or registers answers
//  410 — keeping only what belongs to the device and creating no identity silently afterwards.
//  Driven through the DEBUG request handler of a hermetic `TaoClientModel()`.
//

import Foundation
import Testing
@testable import TaoS

/// A broker on an `.invalid` host: 410 for everything, except a contact that is gone, which is 404.
private final class AccountDeletedProtocol: URLProtocol, @unchecked Sendable {
    static let host = "account-deleted.invalid"

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let isGoneContact = request.url?.path == "/v1/accounts/gone-contact"
        let body = isGoneContact ? #"{"error":"account not found"}"# : #"{"error":"account deleted"}"#
        client?.urlProtocol(
            self,
            didReceive: HTTPURLResponse(
                url: request.url!,
                statusCode: isGoneContact ? 404 : 410,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct TaoAccountDeletedErrorTests {
    @Test func a410IsTheOwnAccountDeletedAndA404StaysAServerError() async throws {
        #expect(URLProtocol.registerClass(AccountDeletedProtocol.self))
        TaoAPISession.register(AccountDeletedProtocol.self)
        defer { URLProtocol.unregisterClass(AccountDeletedProtocol.self); TaoAPISession.unregister(AccountDeletedProtocol.self) }
        let client = TaoServerClient(serverURL: "https://\(AccountDeletedProtocol.host)")
        let account = TaoAccount.generate()

        do {
            let _: RosterResponsePayload = try await client.signedRequest(
                method: "GET", path: "/v1/roster", body: Data(), account: account, deviceID: "mac"
            )
            Issue.record("A 410 answer was not an error")
        } catch TaoClientError.accountDeleted {
        } catch {
            Issue.record("A signed 410 must be accountDeleted, not \(error)")
        }

        // Registration is the one unsigned request, and its 410 means the same.
        do {
            let _: AccountResponsePayload = try await client.unsignedJSON(
                method: "POST", path: "/v1/accounts", payload: try account.registration(displayName: "Me")
            )
            Issue.record("A 410 registration was not an error")
        } catch TaoClientError.accountDeleted {
        } catch {
            Issue.record("A registration 410 must be accountDeleted, not \(error)")
        }

        // Another account that is gone is a 404, which never makes a client leave its own.
        do {
            let _: AccountPublicPayload = try await client.signedRequest(
                method: "GET", path: "/v1/accounts/gone-contact", body: Data(), account: account, deviceID: "mac"
            )
            Issue.record("A 404 answer was not an error")
        } catch TaoClientError.server(let body) {
            #expect(body.contains("account not found"))
        } catch {
            Issue.record("A 404 must stay a server error, not \(error)")
        }
    }

    @Test func errorTextsAreTheOnesTheUserSees() {
        #expect(TaoClientError.accountDeleted(TaoDeletionProof()).localizedDescription == "This account was deleted.")
        let refusal = "this account is the server admin (TAO_ADMIN_ACCOUNT_ID) and cannot be deleted"
        #expect(taoServerErrorText(TaoClientError.server(#"{"error":"\#(refusal)"}"#)) == refusal)
        #expect(taoServerErrorText(TaoClientError.server("Bad Gateway\n")) == "Bad Gateway")
        #expect(taoServerErrorText(TaoClientError.server("")) == "Server error: ")
        #expect(taoServerErrorText(TaoClientError.missingAccount) == "Local account is not ready.")
        #expect(TaoLeftAccount.deleted.notice == "Your account was deleted.")
        #expect(TaoLeftAccount.deletedElsewhere.notice == "This account was deleted.")
        #expect(TaoLeftAccount(rawValue: "deleted_elsewhere") == .deletedElsewhere)
    }
}

@MainActor
struct TaoAccountDeletionModelTests {
    private static let momID = "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"

    /// A hermetic model holding an account with a chat, an unread message, a Mini App, a transfer
    /// QR and a profile name — the kinds of state that belong to the account.
    private func modelWithAnAccount() -> (TaoClientModel, String) {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID)],
            messages: [.init(contactID: Self.momID, text: "Dinner at seven?")],
            unread: [Self.momID: 1]
        )
        model.selectedContactID = Self.momID
        model.miniApps = [TaoMiniAppSummary(
            instanceID: "server-admin-1", title: "Server Admin", botAccountID: own,
            createdAt: 1, pinnedAt: 1, position: 0
        )]
        model.supportsMiniApps = true
        model.transferQRPayload = "taos://transfer-account/fixture"
        model.displayName = "Anna"
        return (model, own)
    }

    @Test func deleteAccountLeavesTheAccountAndKeepsTheDevice() async throws {
        let (model, own) = modelWithAnAccount()
        let device = (model.deviceID, model.deviceLabel, model.serverURL)
        var calls: [String] = []
        var sent = Data()
        let account = try #require(model.account)
        model.debugSetRequestHandler { method, path, body in
            calls.append("\(method) \(path)")
            sent = body
            return Data(#"{"account_id":"\#(own)","deleted":true}"#.utf8)
        }

        await model.deleteAccount()

        #expect(calls == ["DELETE /v1/accounts/me"])
        // docs/protocol.md "Signed orders": the statement the account's other devices follow.
        let object = try #require(try JSONSerialization.jsonObject(with: sent) as? [String: Any])
        let statement: TaoDeletionStatement = try #require(TaoSignedOrders.decode(object["statement"]))
        #expect(statement.accountID == own && statement.deletedBy == "account" && statement.signerAccountID == own)
        let holder = TaoSignedOrders.Holder(accountID: own, deviceID: "other", signingPublicKey: account.signingPublicKey,
                                            keyGeneration: account.keyGeneration)
        #expect(TaoSignedOrders.deletionStatementProblem(
            statement, signer: TaoOrderSigner(accountID: own, signingPublicKey: account.signingPublicKey, keyChain: []),
            holder: holder) == nil)
        #expect(model.account == nil)
        #expect(model.leftAccount == .deleted)
        #expect(!model.isDeletingAccount)
        #expect(model.contacts.isEmpty)
        #expect(model.messagesByContact.isEmpty)
        #expect(model.totalUnreadCount == 0)
        #expect(model.selectedContactID == nil)
        #expect(model.miniApps.isEmpty)
        #expect(!model.supportsMiniApps)
        #expect(model.transferQRPayload.isEmpty)
        #expect(model.displayName.isEmpty)
        #expect(model.feedback?.message == "Account deleted.")
        // What belongs to the device stays.
        #expect(model.deviceID == device.0 && model.deviceLabel == device.1 && model.serverURL == device.2)

        // M-APP-03 is retired: the Mac waits for an invitation or a transfer instead of minting an
        // identity (docs/client.md "The server's address").
        #expect(model.account == nil)
        #expect(model.account?.accountID != own)
    }

    @Test func a410FromDeleteAccountIsTheSameLanding() async {
        let (model, _) = modelWithAnAccount()
        // The owner asked to delete: an unsigned 410 here is the same landing.
        let proof = TaoDeletionProof()
        model.debugSetRequestHandler { _, _, _ in throw TaoClientError.accountDeleted(proof) }

        await model.deleteAccount()

        #expect(model.account == nil)
        #expect(model.leftAccount == .deleted)
    }

    @Test func aFailedDeletionChangesNothing() async {
        let (model, own) = modelWithAnAccount()
        let refusal = "this account is the server admin (TAO_ADMIN_ACCOUNT_ID) and cannot be deleted"
        model.debugSetRequestHandler { _, _, _ in throw TaoClientError.server(#"{"error":"\#(refusal)"}"#) }

        await model.deleteAccount()

        #expect(model.account?.accountID == own)
        #expect(model.leftAccount == nil)
        #expect(model.contacts.count == 1)
        #expect(model.feedback?.kind == .error)
        #expect(model.feedback?.message == "Account deletion failed: \(refusal)")
    }

    @Test func a410OnAnySignedRequestLeavesTheAccount() async throws {
        let (model, _) = modelWithAnAccount()
        let proof = try Self.signedProof(model)
        model.debugSetRequestHandler { _, _, _ in throw TaoClientError.accountDeleted(proof) }

        await #expect(throws: TaoClientError.self) { _ = try await model.debugPollSavedInbox() }

        #expect(model.account == nil)
        #expect(model.leftAccount == .deletedElsewhere)
        #expect(model.contacts.isEmpty)
        #expect(model.status == "This account was deleted.")
    }

    @Test func registrationNeverRecreatesADeletedAccount() async throws {
        let (model, _) = modelWithAnAccount()
        let proof = try Self.signedProof(model)
        var calls: [String] = []
        model.debugSetRequestHandler { method, path, _ in
            calls.append("\(method) \(path)")
            throw TaoClientError.accountDeleted(proof)
        }

        await model.registerAccountOnServer()

        #expect(calls == ["POST /v1/accounts"])
        #expect(model.account == nil)
        #expect(model.leftAccount == .deletedElsewhere)
    }

    // MARK: Signed orders (docs/client.md "Signed orders")

    /// The statement the account itself signed, with its signer.
    static func signedProof(_ model: TaoClientModel) throws -> TaoDeletionProof {
        let account = try #require(model.account)
        let statement = try TaoSignedOrders.deletionStatement(account: account, accountID: account.accountID,
                                                              deletedBy: "account", issuedAt: 1_795_000_000_000)
        return TaoDeletionProof(statement: statement, signer: TaoOrderSigner(
            accountID: account.accountID, signingPublicKey: account.signingPublicKey, keyChain: []))
    }

    @Test func anUnsignedDeletionStopsAndAsks() async {
        let (model, own) = modelWithAnAccount()
        model.debugSetRequestHandler { _, _, _ in throw TaoClientError.accountDeleted(TaoDeletionProof()) }

        await #expect(throws: TaoClientError.self) { _ = try await model.debugPollSavedInbox() }

        // Nothing is removed: the account, its chats and keys stay; the screen asks.
        #expect(model.account?.accountID == own)
        #expect(model.leftAccount == nil)
        #expect(model.contacts.contains { $0.id == Self.momID })
        #expect(model.keysLeftOutNotice?.kind == .unconfirmedDeletion)
        #expect(model.keysLeftOutNotice?.isShown == true)

        // Keep: the screen goes for this launch, the account stays stopped, the status says why.
        model.keepUnconfirmedOrder()
        #expect(model.keysLeftOutNotice?.isShown == false)
        #expect(model.status == TaoSecurityStrings.orderUnconfirmedStatus)
        await #expect(throws: TaoClientError.self) { _ = try await model.debugPollSavedInbox() }
        #expect(model.account?.accountID == own)

        // Remove from This Device: the owner check (hermetic: confirmed), then the landing.
        await model.confirmUnconfirmedOrder()
        #expect(model.account == nil)
        #expect(model.leftAccount == .deletedElsewhere)
        #expect(model.keysLeftOutNotice == nil)
    }

    @Test func aDeletionSignedByAnUnpinnedAdminIsNotFollowed() async throws {
        let (model, own) = modelWithAnAccount()
        let stranger = TaoAccount.generate()
        let statement = try TaoSignedOrders.deletionStatement(account: stranger, accountID: own,
                                                              deletedBy: "admin", issuedAt: 1_795_000_000_000)
        let proof = TaoDeletionProof(statement: statement, signer: TaoOrderSigner(
            accountID: stranger.accountID, signingPublicKey: stranger.signingPublicKey, keyChain: []))
        model.debugSetRequestHandler { _, _, _ in throw TaoClientError.accountDeleted(proof) }

        await model.registerAccountOnServer()

        // No admin is pinned, so no admin statement counts.
        #expect(model.account?.accountID == own)
        #expect(model.leftAccount == nil)
        #expect(model.keysLeftOutNotice?.kind == .unconfirmedDeletion)
    }

    @Test func aDeletionSignedByThePinnedAdminIsFollowed() async throws {
        let (model, own) = modelWithAnAccount()
        let admin = TaoAccount.generate()
        model.groupsState.serverAdminAccountID = admin.accountID
        let statement = try TaoSignedOrders.deletionStatement(account: admin, accountID: own,
                                                              deletedBy: "admin", issuedAt: 1_795_000_000_000)
        let proof = TaoDeletionProof(statement: statement, signer: TaoOrderSigner(
            accountID: admin.accountID, signingPublicKey: admin.signingPublicKey, keyChain: []))
        model.debugSetRequestHandler { _, _, _ in throw TaoClientError.accountDeleted(proof) }

        await #expect(throws: TaoClientError.self) { _ = try await model.debugPollSavedInbox() }

        #expect(model.account == nil)
        #expect(model.leftAccount == .deletedElsewhere)
    }

    @Test func anAnswerAboutAnotherAccountChangesNothing() {
        let (model, own) = modelWithAnAccount()

        model.leaveDeletedAccount("someone-else", reason: .deletedElsewhere)

        #expect(model.account?.accountID == own)
        #expect(model.leftAccount == nil)
        #expect(model.contacts.count == 1)
    }

    @Test func aRelaunchAfterLeavingRestoresTheDeviceAndNoAccount() throws {
        let partitions = TaoSavedHistoryPartitions(
            root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let snapshot = """
        {"display_name":"","server_url":"https://tao.example","device_id":"DEVICE-1","device_label":"Anna's Mac",
         "speech_recognition_locale_identifier":"en-US","contacts":[],"sent_iam_account_ids":[],"messages":[],
         "left_account":"deleted_elsewhere"}
        """
        let model = TaoClientModel()

        model.debugRestoreOwnedSnapshot(Data(snapshot.utf8), identity: nil, partitions: partitions)

        #expect(model.account == nil)
        #expect(model.leftAccount == .deletedElsewhere)
        #expect(model.serverURL == "https://tao.example")
        #expect(model.deviceID == "DEVICE-1")
        #expect(model.deviceLabel == "Anna's Mac")
        #expect(!partitions.hasArchives, "a no-account file is not an unclaimed history to archive")
        #expect(model.account == nil)
    }

    @Test func anIdentityWinsOverAStaleNoAccountFlag() throws {
        let partitions = TaoSavedHistoryPartitions(
            root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let snapshot = """
        {"display_name":"Anna","server_url":"https://tao.example","device_id":"DEVICE-1","device_label":"Anna's Mac",
         "contacts":[],"sent_iam_account_ids":[],"messages":[],"left_account":"deleted"}
        """
        let identity = TaoAccount.generate()
        let model = TaoClientModel()

        model.debugRestoreOwnedSnapshot(Data(snapshot.utf8), identity: identity, partitions: partitions)

        #expect(model.account?.accountID == identity.accountID)
        #expect(model.leftAccount == nil)
    }
}
