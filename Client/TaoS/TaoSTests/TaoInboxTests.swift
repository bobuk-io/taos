//
//  TaoInboxTests.swift
//  TaoSTests
//
//  The inbox poll (docs/client.md "Inbox And Outgoing Messages"): an envelope that does not open
//  with this account's key is acknowledged and dropped, and the envelopes behind it still arrive.
//  Before this, the throw aborted the poll before anything was acknowledged, so the broker returned
//  the same rows on every poll and nothing arrived any more — one bad ciphertext from any contact
//  (or the broker) was enough. Driven through the DEBUG request handler of a hermetic model.
//

import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoInboxTests {
    @Test func anEnvelopeThatDoesNotOpenIsAckedAndTheOthersStillArrive() async throws {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        let ownKey = try #require(model.account?.encryptionPublicKey)
        let peer = TaoAccount.generate()
        // A known contact, so the good message has a chat to land in without asking the broker.
        model.debugDiscoverContact(displayName: "Peer", accountID: peer.accountID, signingPublicKey: peer.signingPublicKey)

        let good = try peer.messageEnvelope(
            senderDeviceID: "peer-device", recipientAccountID: own,
            recipientEncryptionPublicKey: ownKey,
            plaintext: Data("hello after the bad one".utf8)
        )
        var bad = try peer.messageEnvelope(
            senderDeviceID: "peer-device", recipientAccountID: own,
            recipientEncryptionPublicKey: ownKey,
            plaintext: Data("never readable".utf8)
        )
        // Base64 of "not a ciphertext": nothing this account could open. Signed again by the peer, so
        // it passes the signature check (docs/client.md "Message authenticity") and fails at opening.
        bad.ciphertext = Data("not a ciphertext".utf8).base64URLString()
        bad.envelopeSignature = try peer.sign(canonicalMessage(bad))

        let inbox = InboxResponsePayload(messages: [bad, good].map {
            InboxMessagePayload(deliveryID: UUID().uuidString, deviceID: model.deviceID, envelope: $0)
        })
        var acked: [String] = []
        var acks = 0
        model.debugSetRequestHandler { method, path, body in
            if method == "GET", path.hasPrefix("/v1/inbox/") {
                return try JSON.data(inbox)
            }
            if method == "POST", path.hasSuffix("/ack") {
                acks += 1
                let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let ids = object?["message_ids"] as? [String] ?? []
                acked += ids
                return try JSONSerialization.data(withJSONObject: ["acked_message_ids": ids])
            }
            throw TaoClientError.server(#"{"error":"not part of this test: \#(method) \#(path)"}"#)
        }

        // The one poll a hermetic model runs: its loop never starts on its own.
        let received = try await model.debugPollSavedInbox()

        #expect(received == 1)
        #expect(acks == 1)
        #expect(Set(acked) == [bad.messageID, good.messageID])
        #expect(model.status.contains("does not open"))
        #expect(model.messages(for: peer.accountID).map(\.text) == ["hello after the bad one"])
    }

    /// docs/client.md "Message authenticity", drop: an envelope signed by somebody other than the
    /// account it names is acknowledged (so the broker does not hand it out again) and dropped — not
    /// shown, not stored; the Activity log says so and the person gets one toast per signer. One whose
    /// signer's key nobody has, the broker included, is left in the inbox for a later poll.
    @Test func aForgedEnvelopeIsAckedAndDroppedAndAnUncheckableOneWaits() async throws {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        let ownKey = try #require(model.account?.encryptionPublicKey)
        let peer = TaoAccount.generate()
        let mallory = TaoAccount.generate()
        let stranger = TaoAccount.generate()
        model.debugDiscoverContact(displayName: "Peer", accountID: peer.accountID, signingPublicKey: peer.signingPublicKey)

        // Mallory's envelopes, relabelled as the peer's: the signature is Mallory's, the sender is not.
        func forgery(_ text: String) throws -> MessageEnvelopePayload {
            var forged = try mallory.messageEnvelope(
                senderDeviceID: "mallory-device", recipientAccountID: own,
                recipientEncryptionPublicKey: ownKey,
                plaintext: Data(text.utf8)
            )
            forged.senderAccountID = peer.accountID
            return forged
        }
        let forged = try forgery("not really from your peer")
        let forgedAgain = try forgery("still not from your peer")
        let honest = try peer.messageEnvelope(
            senderDeviceID: "peer-device", recipientAccountID: own,
            recipientEncryptionPublicKey: ownKey,
            plaintext: Data("really from your peer".utf8)
        )
        // From an account the broker does not answer for (the lookup below fails): nothing to check.
        let uncheckable = try stranger.messageEnvelope(
            senderDeviceID: "stranger-device", recipientAccountID: own,
            recipientEncryptionPublicKey: ownKey,
            plaintext: Data("who is this".utf8)
        )
        #expect(TaoEnvelopeVerification.check(forged, signingPublicKey: peer.signingPublicKey)
            == .failed("the signature does not verify under the signer's key"))
        #expect(TaoEnvelopeVerification.check(honest, signingPublicKey: peer.signingPublicKey) == .verified)

        let inbox = InboxResponsePayload(messages: [forged, uncheckable, honest, forgedAgain].map {
            InboxMessagePayload(deliveryID: UUID().uuidString, deviceID: model.deviceID, envelope: $0)
        })
        var acked: [String] = []
        var lookups: [String] = []
        model.debugSetRequestHandler { method, path, body in
            if method == "GET", path.hasPrefix("/v1/inbox/") {
                return try JSON.data(inbox)
            }
            if method == "POST", path.hasSuffix("/ack") {
                let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let ids = object?["message_ids"] as? [String] ?? []
                acked += ids
                return try JSONSerialization.data(withJSONObject: ["acked_message_ids": ids])
            }
            if method == "GET", path.hasPrefix("/v1/accounts/") {
                lookups.append(path)
                throw TaoClientError.server(#"{"error":"account not found"}"#)
            }
            throw TaoClientError.server(#"{"error":"not part of this test: \#(method) \#(path)"}"#)
        }

        let received = try await model.debugPollSavedInbox()

        #expect(TaoEnvelopeVerification.policy == .drop)
        #expect(received == 1)
        #expect(Set(acked) == [forged.messageID, honest.messageID, forgedAgain.messageID])
        #expect(!acked.contains(uncheckable.messageID))
        // The peer once for both forgeries (it may have reissued its keys), the stranger for a first key.
        #expect(lookups.filter { $0.hasSuffix(peer.accountID) }.count == 1)
        #expect(Set(lookups) == ["/v1/accounts/\(peer.accountID)", "/v1/accounts/\(stranger.accountID)"])
        #expect(model.messages(for: peer.accountID).map(\.text) == ["really from your peer"])
        #expect(model.messages(for: stranger.accountID).isEmpty)
        // Both forgeries are in the Activity log, with the reason; the person got one toast about Peer.
        let activity = model.activity.entries.map(\.text)
        for dropped in [forged, forgedAgain] {
            #expect(activity.contains { $0.contains("did not verify and was dropped") && $0.contains(dropped.messageID) }, "\(activity)")
        }
        #expect(activity.filter { $0 == "A message from Peer failed its signature check and was not shown." }.count == 1,
                "\(activity)")
    }
}
