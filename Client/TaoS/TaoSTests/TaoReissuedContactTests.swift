//
//  TaoReissuedContactTests.swift
//  TaoSTests
//
//  docs/client.md "Key rotation", Contacts: a contact that reissued its keys while this device was not
//  looking. Its next message is signed by a key newer than the pinned one; the client asks the broker
//  about it once and then decides, instead of dropping a message it only could not check.
//

import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoReissuedContactTests {
    /// A contact before and after it reissued its keys, with the chain that leads from one to the other.
    struct Peer {
        var before = TaoAccount.generate()
        var now: TaoAccount
        var chain: [TaoKeyRotationRecord] = []

        init(rotations: Int) throws {
            now = before
            for step in 0..<rotations {
                let outcome = try TaoKeyRotation.rotate(
                    now, devices: TaoDevicesPayload(devices: [], wiped: nil, keyChain: chain), ownDeviceID: "mac",
                    now: Date().addingTimeInterval(TimeInterval(step * 60 - 3600))
                )
                let body = try JSONSerialization.jsonObject(with: outcome.body) as? [String: Any]
                chain.append(try JSONDecoder().decode(
                    TaoKeyRotationRecord.self, from: JSONSerialization.data(withJSONObject: body?["rotation"] as Any)
                ))
                now = outcome.account
            }
        }

        var bundle: TaoKeyBundlePayload? { try? now.keyBundle() }
    }

    /// A hermetic model with the peer pinned at the keys it had before, and a broker that holds the new ones.
    @MainActor
    final class Broker {
        let model = TaoClientModel()
        let own: String
        let peer: Peer
        var inbox: [MessageEnvelopePayload] = []
        var history: [MessageEnvelopePayload] = []
        var acked: [String] = []
        var lookups = 0
        /// What `GET /v1/accounts/{id}` does: answers, or fails like a broker out of reach.
        var isReachable = true
        /// What the broker says of the peer; nil: the truth.
        var offered: (signing: String, encryption: String, chain: [TaoKeyRotationRecord])?

        init(peer: Peer) throws {
            self.peer = peer
            own = model.debugInstallOwnAccount()
            model.debugDiscoverContact(displayName: "Peer", accountID: peer.before.accountID,
                                       signingPublicKey: peer.before.signingPublicKey, encryptionPublicKey: peer.before.encryptionPublicKey)
            model.debugSetRequestHandler { [unowned self] method, path, body in try self.answer(method, path, body) }
        }

        private func answer(_ method: String, _ path: String, _ body: Data) throws -> Data {
            let keys = offered ?? (peer.now.signingPublicKey, peer.now.encryptionPublicKey, peer.chain)
            if method == "GET", path.hasPrefix("/v1/inbox/") {
                return try JSON.data(InboxResponsePayload(messages: inbox.filter { !acked.contains($0.messageID) }.map {
                    InboxMessagePayload(deliveryID: UUID().uuidString, deviceID: model.deviceID, envelope: $0)
                }))
            }
            if method == "POST", path.hasSuffix("/ack") {
                let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let ids = object?["message_ids"] as? [String] ?? []
                acked += ids
                return try JSONSerialization.data(withJSONObject: ["acked_message_ids": ids])
            }
            if method == "GET", path == "/v1/accounts/\(peer.before.accountID)" {
                lookups += 1
                guard isReachable else { throw URLError(.notConnectedToInternet) }
                var payload = AccountPublicPayload(accountID: peer.before.accountID, displayName: "Peer", avatar: nil,
                                                   signingPublicKey: keys.signing, encryptionPublicKey: keys.encryption, activeDeviceIDs: [])
                payload.keyChain = keys.chain
                // A real request registers the chains of its answer (`TaoSignedRequests`); this one stands in for it.
                payload.registerKeyChains(in: model.scope.keyChains)
                return try JSONEncoder().encode(payload)
            }
            if method == "GET", path == "/v1/roster" {
                var entry = RosterContactPayload(accountID: peer.before.accountID, displayName: "Peer", profileDisplayName: "Peer",
                                                 rosterDisplayName: nil, avatar: nil, signingPublicKey: keys.signing,
                                                 encryptionPublicKey: keys.encryption, activeDeviceIDs: [], kind: "person",
                                                 createdAt: 1, updatedAt: 1)
                entry.keyChain = keys.chain
                entry.keyBundle = offered == nil ? peer.bundle : nil
                let roster = RosterResponsePayload(contacts: [entry], removed: [])
                roster.registerKeyChains(in: model.scope.keyChains)
                return try JSONEncoder().encode(roster)
            }
            throw TaoClientError.server(#"{"error":"not part of this test"}"#)
        }

        func message(_ text: String, signedBy account: TaoAccount? = nil, sequence: Int? = nil) throws -> MessageEnvelopePayload {
            var envelope = try (account ?? peer.now).messageEnvelope(
                senderDeviceID: "peer-device", recipientAccountID: own,
                recipientEncryptionPublicKey: #require(model.account?.encryptionPublicKey), plaintext: Data(text.utf8)
            )
            envelope.serverSequence = sequence
            return envelope
        }
        var shown: [String] { model.messages(for: peer.before.accountID).map(\.text) }
    }

    /// The roster came first: nothing is left to look up, however often the keys were reissued.
    @Test(arguments: [1, 2]) func aPulledRosterIsEnough(rotations: Int) async throws {
        let broker = try Broker(peer: Peer(rotations: rotations))
        await broker.model.debugPullThenPushRoster()
        let contact = try #require(broker.model.contacts.first { $0.accountID == broker.peer.before.accountID })
        #expect(contact.signingPublicKey == broker.peer.now.signingPublicKey)
        #expect(contact.encryptionPublicKey == broker.peer.now.encryptionPublicKey)
        broker.inbox = [try broker.message("after the roster")]
        _ = try await broker.model.debugPollSavedInbox()
        #expect(broker.shown == ["after the roster"])
        #expect(broker.lookups == 0)
    }

    /// Without a roster pull: one question to the broker for the whole page, and both messages arrive.
    @Test(arguments: [1, 2]) func theFirstMessagesUnderNewKeysArrive(rotations: Int) async throws {
        let broker = try Broker(peer: Peer(rotations: rotations))
        broker.model.rosterPullDueAt = .distantFuture
        broker.inbox = [try broker.message("one", sequence: 1), try broker.message("two", sequence: 2)]
        #expect(try await broker.model.debugPollSavedInbox() == 2)
        #expect(broker.shown == ["one", "two"])
        #expect(broker.lookups == 1)
        #expect(broker.acked.count == 2)
        #expect(broker.model.rosterPullDueAt == nil, "the roster brings the contact's new encryption key")
        #expect(broker.model.reportedUnverifiedSigners.isEmpty)
    }

    /// The broker does not answer the question: the message waits in the inbox and arrives with the next poll.
    @Test func aMessageThatCannotBeCheckedNowWaits() async throws {
        let broker = try Broker(peer: Peer(rotations: 1))
        broker.isReachable = false
        broker.inbox = [try broker.message("patience")]
        _ = try await broker.model.debugPollSavedInbox()
        #expect(broker.acked.isEmpty)
        #expect(broker.shown.isEmpty)
        #expect(broker.model.reportedUnverifiedSigners.isEmpty)
        broker.isReachable = true
        _ = try await broker.model.debugPollSavedInbox()
        #expect(broker.shown == ["patience"])
        #expect(broker.acked.count == 1)
    }

    /// Asking again proves nothing by itself: a key the account never signed for is not taken on the
    /// broker's word, with or without a chain of its own.
    @Test func aKeyTheAccountDidNotSignForIsNotTaken() async throws {
        let stranger = try Peer(rotations: 1)
        for chain in [[], stranger.chain] {
            let broker = try Broker(peer: Peer(rotations: 0))
            broker.offered = (stranger.now.signingPublicKey, stranger.now.encryptionPublicKey, chain)
            var forged = try broker.message("trust me", signedBy: stranger.now)
            forged.senderAccountID = broker.peer.before.accountID
            forged.envelopeSignature = try stranger.now.sign(canonicalMessage(forged))
            broker.inbox = [forged]
            _ = try await broker.model.debugPollSavedInbox()
            #expect(broker.shown.isEmpty)
            #expect(broker.acked == [forged.messageID])
            #expect(broker.model.reportedUnverifiedSigners == [broker.peer.before.accountID])
        }
    }

    /// A call from such a contact: the key that opens its invite is asked for the same way.
    @Test func aCallersNewKeyIsAskedFor() async throws {
        let broker = try Broker(peer: Peer(rotations: 2))
        let key = await broker.model.callSigningKey(for: broker.peer.before.accountID)
        #expect(broker.lookups == 1)
        let envelope = try broker.message("ring")
        #expect(TaoEnvelopeVerification.check(envelope, signingPublicKey: key, chains: broker.model.scope.keyChains) == .verified)
        broker.isReachable = false
        #expect(await broker.model.callSigningKey(for: broker.peer.before.accountID) == nil)
    }

    // MARK: What a real request keeps (`TaoSignedRequests`)

    /// How many records of `accountID`'s chain are held after a request that was answered `payload`,
    /// called from the main actor as the models do, or from elsewhere.
    private static func recordsHeld<T: Codable & Sendable>(
        after payload: T, of accountID: String, offMainActor: Bool
    ) async throws -> Int {
        let scope = TaoAppScope.hermetic(), account = TaoAccount.generate()
        let body = try JSONEncoder().encode(payload)
        let requests = TaoSignedRequests(serverURL: "https://broker.test", clock: scope.clock, keyChains: scope.keyChains, load: { request in
            await Task.yield()
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        if offMainActor {
            _ = try await Task.detached {
                let _: T = try await requests.signedRequest(method: "GET", path: "/v1/roster", body: Data(), account: account, deviceID: "phone")
            }.value
        } else {
            let _: T = try await requests.signedRequest(method: "GET", path: "/v1/roster", body: Data(), account: account, deviceID: "phone")
        }
        return scope.keyChains.chain(for: accountID).count
    }

    /// The roster and an account's answer leave the key chains they carry with the client. The helpers
    /// above register them by hand, so only this test sees the request do it.
    @Test(arguments: [false, true]) func anAnswersKeyChainsAreKept(offMainActor: Bool) async throws {
        let peer = try Peer(rotations: 2)
        let id = peer.before.accountID, signing = peer.now.signingPublicKey, encryption = peer.now.encryptionPublicKey
        var account = AccountPublicPayload(accountID: id, displayName: "Peer", avatar: nil, signingPublicKey: signing,
                                           encryptionPublicKey: encryption, activeDeviceIDs: [])
        account.keyChain = peer.chain
        #expect(try await Self.recordsHeld(after: account, of: id, offMainActor: offMainActor) == 2, "GET /v1/accounts/{id}")
        var entry = RosterContactPayload(accountID: id, displayName: "Peer", profileDisplayName: nil, rosterDisplayName: nil, avatar: nil,
                                         signingPublicKey: signing, encryptionPublicKey: encryption, activeDeviceIDs: [], kind: "person",
                                         createdAt: 1, updatedAt: 1)
        entry.keyChain = peer.chain
        #expect(try await Self.recordsHeld(after: RosterResponsePayload(contacts: [entry], removed: []), of: id, offMainActor: offMainActor) == 2,
                "GET /v1/roster")
    }
}
