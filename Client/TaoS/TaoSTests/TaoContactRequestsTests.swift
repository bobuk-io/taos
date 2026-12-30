//
//  TaoContactRequestsTests.swift
//  TaoSTests
//
//  docs/client.md "Contact Requests": the account id that Add Contact's link field now takes, the
//  shared triage of the pending list, and the macOS model's refresh / Accept / Decline driven
//  through the DEBUG request handler of a hermetic `TaoClientModel()`.
//

import Foundation
import Testing
@testable import TaoS

struct TaoContactRequestClassificationTests {
    @Test func aRealAccountIDIsAnAccountID() {
        let accountID = TaoAccount.generate().accountID
        #expect(TaoQRCodePayload.accountID(from: accountID) == accountID)
        #expect(TaoQRCodePayload.accountID(from: "  \(accountID)\n") == accountID)
    }

    @Test func accountIDsAreFortyToSixtyFourASCIILettersAndDigits() {
        #expect(TaoQRCodePayload.accountID(from: String(repeating: "a", count: 40)) != nil)
        #expect(TaoQRCodePayload.accountID(from: String(repeating: "Z", count: 64)) != nil)
        #expect(TaoQRCodePayload.accountID(from: String(repeating: "7", count: 39)) == nil)
        #expect(TaoQRCodePayload.accountID(from: String(repeating: "7", count: 65)) == nil)
        // Letters outside ASCII, punctuation and inner spaces are not an id.
        #expect(TaoQRCodePayload.accountID(from: String(repeating: "ж", count: 43)) == nil)
        #expect(TaoQRCodePayload.accountID(from: String(repeating: "a", count: 42) + "-") == nil)
        #expect(TaoQRCodePayload.accountID(from: String(repeating: "a", count: 21) + " " + String(repeating: "a", count: 21)) == nil)
    }

    @Test func bundleCodesAndLinksStayBundles() throws {
        // A bundle code is 16 base64url characters (12 random bytes), `-` and `_` included.
        for code in ["AbCdEfGh12345678", "Ab-d_fGh1234567_"] {
            #expect(TaoQRCodePayload.accountID(from: code) == nil)
            #expect(try TaoQRCodePayload.contactBundleCode(from: code) == code)
        }
        let accountID = TaoAccount.generate().accountID
        for link in [
            "taos://contact-bundle/AbCdEfGh12345678",
            "https://tao.example/contact-bundles/AbCdEfGh12345678",
            "https://tao.example/?code=\(accountID)",
        ] {
            #expect(TaoQRCodePayload.accountID(from: link) == nil)
        }
        // The QR path is unchanged.
        guard case .contactBundle(let code) = try TaoQRCodePayload.parse("taos://contact-bundle/AbCdEfGh12345678") else {
            Issue.record("Expected a contact bundle payload")
            return
        }
        #expect(code == "AbCdEfGh12345678")
    }

    @Test func triageAcceptsContactsSilentlyAndListsTheRestInBrokerOrder() {
        let triage = TaoContactRequestTriage.split(
            pending: ["stranger", "mom", "stranger", "me", "other"],
            contactIDs: ["mom", "dad"],
            ownAccountID: "me"
        )
        #expect(triage.silentlyAccepted == ["mom"])
        #expect(triage.listed == ["stranger", "other"])
    }

    @Test func wirePayloadsUseProtocolKeys() throws {
        let revoke = try JSONEncoder().encode(SubscriptionRevokePayload(otherAccountID: "peer"))
        let object = try #require(JSONSerialization.jsonObject(with: revoke) as? [String: Any])
        #expect(object["other_account_id"] as? String == "peer")

        let pending = try JSONDecoder().decode(
            PendingSubscriptionsResponsePayload.self,
            from: Data(#"{"requests":[{"requester_account_id":"a"},{"requester_account_id":"b"}]}"#.utf8)
        )
        #expect(pending.requests.map(\.requesterAccountID) == ["a", "b"])
    }
}

@MainActor
struct TaoContactRequestModelTests {
    private static let momID = "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"

    /// What the fake broker was asked, in order, and how it answers.
    @MainActor
    private final class Broker {
        let own: TaoAccount
        let stranger = TaoAccount.generate()
        var pending: [String] = []
        var subscriptionError: String?
        var revokeError: String?
        var calls: [String] = []
        var revokeBodies: [Data] = []

        init(own: TaoAccount) { self.own = own }

        func publicAccount(_ identity: TaoAccount, name: String?) throws -> Data {
            try JSONEncoder().encode(AccountPublicPayload(
                accountID: identity.accountID, displayName: name, avatar: nil,
                signingPublicKey: identity.signingPublicKey, encryptionPublicKey: identity.encryptionPublicKey,
                activeDeviceIDs: []
            ))
        }

        func rosterEntry(_ identity: TaoAccount) -> RosterContactPayload {
            RosterContactPayload(
                accountID: identity.accountID, displayName: nil, profileDisplayName: "Stranger",
                rosterDisplayName: nil, avatar: nil, signingPublicKey: identity.signingPublicKey,
                encryptionPublicKey: identity.encryptionPublicKey, activeDeviceIDs: [], kind: "person",
                createdAt: 0, updatedAt: 0
            )
        }

        func subscription(_ state: String) throws -> Data {
            try JSONEncoder().encode(SubscriptionResponsePayload(accountA: own.accountID, accountB: stranger.accountID, state: state))
        }

        func answer(_ method: String, _ path: String, _ body: Data) throws -> Data {
            calls.append("\(method) \(path)")
            switch (method, path) {
            case ("POST", "/v1/accounts"): throw TaoClientError.server("account already exists")
            case ("POST", "/v1/devices"): throw TaoClientError.server("device already exists")
            case ("GET", "/v1/accounts/\(own.accountID)"), ("PUT", "/v1/accounts/me/profile"):
                return try publicAccount(own, name: "Me")
            case ("GET", "/v1/subscriptions/pending"):
                let requests = pending.map { ["requester_account_id": $0] }
                return try JSONSerialization.data(withJSONObject: ["requests": requests])
            case ("GET", "/v1/accounts/\(stranger.accountID)"):
                return try publicAccount(stranger, name: "Stranger")
            case ("POST", "/v1/subscriptions/request"):
                if let subscriptionError { throw TaoClientError.server(subscriptionError) }
                return try subscription("accepted")
            case ("POST", "/v1/subscriptions/revoke"):
                revokeBodies.append(body)
                if let revokeError { throw TaoClientError.server(revokeError) }
                return try subscription("revoked")
            case ("PUT", "/v1/roster/\(stranger.accountID)"):
                return try JSONEncoder().encode(rosterEntry(stranger))
            case ("GET", "/v1/roster"):
                return try JSONEncoder().encode(RosterResponsePayload(contacts: [rosterEntry(stranger)], removed: []))
            default:
                throw TaoClientError.server("no such account")
            }
        }
    }

    private func makeModel() throws -> (TaoClientModel, Broker) {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [.init("Mom", Self.momID)], messages: [])
        let broker = Broker(own: try #require(model.account))
        model.debugSetRequestHandler { method, path, body in try broker.answer(method, path, body) }
        return (model, broker)
    }

    @Test func refreshListsStrangersAndAcceptsContactsSilently() async throws {
        let (model, broker) = try makeModel()
        let unknown = TaoAccount.generate().accountID
        broker.pending = [Self.momID, broker.stranger.accountID, unknown]

        await model.debugRefreshContactRequests()

        // Mom is a contact already: answered at once, never shown. The account that cannot be
        // looked up is left out until the next refresh.
        #expect(model.contactRequests.map(\.id) == [broker.stranger.accountID])
        #expect(model.contactRequests.first?.contact.displayName == "Stranger")
        #expect(broker.calls.filter { $0 == "POST /v1/subscriptions/request" }.count == 1)
        #expect(model.feedback == nil)
    }

    @Test func aFailedRefreshKeepsTheListAndSaysNothing() async throws {
        let (model, broker) = try makeModel()
        broker.pending = [broker.stranger.accountID]
        await model.debugRefreshContactRequests()
        model.debugSetRequestHandler { _, _, _ in throw TaoClientError.server("offline") }

        await model.debugRefreshContactRequests()

        #expect(model.contactRequests.map(\.id) == [broker.stranger.accountID])
        #expect(model.feedback == nil)
    }

    @Test func acceptSubscribesFirstThenAddsThePersonAndOpensTheChat() async throws {
        let (model, broker) = try makeModel()
        broker.pending = [broker.stranger.accountID]
        await model.debugRefreshContactRequests()
        let request = try #require(model.contactRequests.first)
        broker.calls = []

        await model.acceptContactRequest(request)

        let subscribe = try #require(broker.calls.firstIndex(of: "POST /v1/subscriptions/request"))
        let roster = try #require(broker.calls.firstIndex(of: "PUT /v1/roster/\(broker.stranger.accountID)"))
        #expect(subscribe < roster)
        #expect(broker.calls.contains("GET /v1/roster"))
        #expect(model.contactRequests.isEmpty)
        #expect(model.contacts.contains { $0.id == broker.stranger.accountID && $0.kind == .person })
        #expect(model.selectedContactID == broker.stranger.accountID)
        #expect(model.feedback?.message == "Stranger added.")
    }

    @Test func aFailedAcceptKeepsTheRequestAndReportsIt() async throws {
        let (model, broker) = try makeModel()
        broker.pending = [broker.stranger.accountID]
        await model.debugRefreshContactRequests()
        let request = try #require(model.contactRequests.first)
        broker.subscriptionError = "accepted subscription required"

        await model.acceptContactRequest(request)

        #expect(model.contactRequests.map(\.id) == [broker.stranger.accountID])
        #expect(model.contactRequests.first?.isAnswering == false)
        #expect(!model.contacts.contains { $0.id == broker.stranger.accountID })
        #expect(model.feedback?.kind == .error)
        #expect(model.feedback?.message.hasPrefix("Could not accept the request: ") == true)
    }

    @Test func declineRevokesAndDropsTheRequest() async throws {
        let (model, broker) = try makeModel()
        broker.pending = [broker.stranger.accountID]
        await model.debugRefreshContactRequests()
        let request = try #require(model.contactRequests.first)

        await model.declineContactRequest(request)

        #expect(model.contactRequests.isEmpty)
        let body = try #require(broker.revokeBodies.first)
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["other_account_id"] as? String == broker.stranger.accountID)
        #expect(!model.contacts.contains { $0.id == broker.stranger.accountID })
    }

    @Test func aFailedDeclineKeepsTheRequestAndReportsIt() async throws {
        let (model, broker) = try makeModel()
        broker.pending = [broker.stranger.accountID]
        await model.debugRefreshContactRequests()
        let request = try #require(model.contactRequests.first)
        broker.revokeError = "subscription_not_found"

        await model.declineContactRequest(request)

        #expect(model.contactRequests.map(\.id) == [broker.stranger.accountID])
        #expect(model.contactRequests.first?.isAnswering == false)
        #expect(model.feedback?.message.hasPrefix("Could not decline the request: ") == true)
    }

    @Test func anAccountIDInTheLinkFieldAddsThatPersonAndAnswersTheirRequest() async throws {
        let (model, broker) = try makeModel()
        broker.pending = [broker.stranger.accountID]
        await model.debugRefreshContactRequests()
        model.beginAddingContact()
        model.contactBundleDraft = broker.stranger.accountID

        await model.addContactBundleFromDraft()

        #expect(broker.calls.contains("GET /v1/accounts/\(broker.stranger.accountID)"))
        #expect(broker.calls.contains("POST /v1/subscriptions/request"))
        #expect(model.contacts.contains { $0.id == broker.stranger.accountID })
        #expect(model.contactRequests.isEmpty)
        #expect(model.selectedContactID == broker.stranger.accountID)
        #expect(!model.isAddingContact)
        #expect(model.contactBundleError == nil)
    }

    @Test func aBundleCodeInTheLinkFieldStillOpensABundle() async throws {
        let (model, broker) = try makeModel()
        model.beginAddingContact()
        model.contactBundleDraft = "AbCdEfGh12345678"

        await model.addContactBundleFromDraft()

        // The bundle fetch is unsigned and has no fixture, so it fails — as a bundle, with no
        // account lookup on the way.
        #expect(!broker.calls.contains { $0.hasPrefix("GET /v1/accounts/") })
        #expect(model.feedback?.message.hasPrefix("Could not add bundle: ") == true)
        #expect(model.isAddingContact)
    }
}
