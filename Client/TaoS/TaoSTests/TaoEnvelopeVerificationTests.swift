//
//  TaoEnvelopeVerificationTests.swift
//  TaoSTests
//
//  docs/client.md "Message authenticity": the envelopes the Python library signed
//  (`Bot/tests/envelope_vectors.json`, embedded as `TaoEnvelopeVectors`) verify here under the
//  signer's key and under no other; the forged ones do not; a key is checked against the account id
//  it must name. The same vectors run in tao-core, so the three implementations agree on the canon.
//

import Foundation
import Testing
@testable import TaoS

struct TaoEnvelopeVerificationTests {
    private struct Vectors: Decodable {
        struct Key: Decodable {
            let signingPublicKey: String
            let accountID: String
            enum CodingKeys: String, CodingKey { case signingPublicKey = "signing_public_key", accountID = "account_id" }
        }
        struct Invalid: Decodable {
            let why: String
            let envelope: MessageEnvelopePayload
        }
        let alice: Key
        let mallory: Key
        let canonicalOfGood: String
        let valid: [MessageEnvelopePayload]
        let invalid: [Invalid]
        enum CodingKeys: String, CodingKey { case alice, mallory, valid, invalid, canonicalOfGood = "canonical_of_good" }
    }

    private func vectors() throws -> Vectors {
        try JSONDecoder().decode(Vectors.self, from: Data(TaoEnvelopeVectors.json.utf8))
    }

    /// These vectors are v1 envelopes from before the flag day: what a history page hands out.
    private func historyCheck(_ envelope: MessageEnvelopePayload, signingPublicKey: String?) -> TaoEnvelopeVerification.Outcome {
        TaoEnvelopeVerification.check(envelope, signingPublicKey: signingPublicKey, fromHistory: true)
    }

    /// docs/protocol.md "Envelope v1, read only": a v1 envelope comes from history alone, and only
    /// with its signed `sent_at` before 2026-11-11T00:00Z; from the inbox, the live socket, a push or
    /// an invite it fails before any key is looked at — acknowledged and dropped.
    @Test func v1IsTakenFromHistoryAloneAndOnlyBeforeTheFlagDay() throws {
        let vectors = try vectors()
        #expect(TaoEnvelopeVerification.envelopeV1CutoffMs == 1_794_355_200_000)
        for envelope in vectors.valid {
            #expect(envelope.version == nil)
            for key in [vectors.alice.signingPublicKey, nil] {
                let live = TaoEnvelopeVerification.check(envelope, signingPublicKey: key)
                #expect(live == .failed(TaoEnvelopeVerification.v1NotFromHistory), "\(envelope.messageID)")
                #expect(TaoEnvelopeVerification.disposition(for: live) == .dropAcked)
            }
            #expect(historyCheck(envelope, signingPublicKey: vectors.alice.signingPublicKey) == .verified)
        }
        var late = vectors.valid[0]
        for sentAt in [Int(TaoEnvelopeVerification.envelopeV1CutoffMs), 1_800_000_000_000, 1_795_000_000] {
            late.sentAt = sentAt
            #expect(historyCheck(late, signingPublicKey: vectors.alice.signingPublicKey)
                == .failed(TaoEnvelopeVerification.v1AfterFlagDay), "\(sentAt)")
        }
        late.sentAt = Int(TaoEnvelopeVerification.envelopeV1CutoffMs) - 1
        #expect(TaoEnvelopeVerification.v1Problem(late, fromHistory: true) == nil)
        // An old client's seconds count as milliseconds.
        late.sentAt = 1_793_000_001
        #expect(TaoEnvelopeVerification.v1Problem(late, fromHistory: true) == nil)
        // v2 is none of this rule's business, wherever it comes from.
        let sender = TaoAccount.generate(), recipient = TaoAccount.generate()
        let v2 = try sender.messageEnvelope(senderDeviceID: "mac", recipientAccountID: recipient.accountID,
                                            recipientEncryptionPublicKey: recipient.encryptionPublicKey, plaintext: Data("hi".utf8))
        #expect(TaoEnvelopeVerification.check(v2, signingPublicKey: sender.signingPublicKey) == .verified)
        #expect(TaoEnvelopeVerification.check(v2, signingPublicKey: sender.signingPublicKey, fromHistory: true) == .verified)
    }

    @Test func aKeyNamesItsAccount() throws {
        let vectors = try vectors()
        #expect(TaoEnvelopeVerification.accountID(forSigningPublicKey: vectors.alice.signingPublicKey) == vectors.alice.accountID)
        #expect(TaoEnvelopeVerification.accountID(forSigningPublicKey: vectors.mallory.signingPublicKey) == vectors.mallory.accountID)
        #expect(TaoEnvelopeVerification.accountID(forSigningPublicKey: "not base64!") == nil)
        #expect(TaoEnvelopeVerification.accountID(forSigningPublicKey: Data(repeating: 1, count: 31).base64URLString()) == nil)
    }

    @Test func thePythonEnvelopesVerifyUnderAliceAndUnderNobodyElse() throws {
        let vectors = try vectors()
        #expect(canonicalMessage(vectors.valid[0]) == vectors.canonicalOfGood)
        for envelope in vectors.valid {
            #expect(historyCheck(envelope, signingPublicKey: vectors.alice.signingPublicKey) == .verified,
                    "\(envelope.messageID) must verify under Alice's key")
            // Mallory's key does not name Alice's account, so it is refused before any signature math.
            #expect(historyCheck(envelope, signingPublicKey: vectors.mallory.signingPublicKey)
                == .failed("the signing key is not the one the account id names"))
            #expect(historyCheck(envelope, signingPublicKey: nil) == .unknownKey)
            #expect(historyCheck(envelope, signingPublicKey: "") == .unknownKey)
        }
    }

    @Test func theForgedEnvelopesDoNot() throws {
        let vectors = try vectors()
        for invalid in vectors.invalid {
            #expect(historyCheck(invalid.envelope, signingPublicKey: vectors.alice.signingPublicKey)
                == .failed("the signature does not verify under the signer's key"), "\(invalid.why)")
        }
        // A broker's unsigned fields do not take part: adding them changes nothing.
        var decorated = vectors.valid[0]
        decorated.serverSequence = 41
        decorated.chatID = "we"
        decorated.pushImageURL = "https://example.test/x.png"
        #expect(historyCheck(decorated, signingPublicKey: vectors.alice.signingPublicKey) == .verified)
        // A delegated copy is the delegate's to sign.
        var delegated = vectors.valid[0]
        delegated.delegatedBy = vectors.mallory.accountID
        #expect(TaoEnvelopeVerification.signerAccountID(delegated) == vectors.mallory.accountID)
        #expect(historyCheck(delegated, signingPublicKey: vectors.alice.signingPublicKey)
            == .failed("the signing key is not the one the account id names"))
    }

    /// docs/client.md "Message authenticity": the policy is drop. The genuine envelopes are taken;
    /// every forgery, and a genuine one under a key that does not name its signer, is acknowledged
    /// and dropped; one whose signer's key nobody has waits in the inbox. Warn took everything.
    @Test func dropTakesTheGenuineEnvelopesAndDropsTheForgeries() throws {
        let vectors = try vectors()
        #expect(TaoEnvelopeVerification.policy == .drop)
        for envelope in vectors.valid {
            #expect(TaoEnvelopeVerification.disposition(for: historyCheck(
                envelope, signingPublicKey: vectors.alice.signingPublicKey)) == .take, "\(envelope.messageID)")
            #expect(TaoEnvelopeVerification.disposition(for: historyCheck(
                envelope, signingPublicKey: vectors.mallory.signingPublicKey)) == .dropAcked, "\(envelope.messageID)")
            #expect(TaoEnvelopeVerification.disposition(for: historyCheck(
                envelope, signingPublicKey: nil)) == .retryLater, "\(envelope.messageID)")
        }
        for invalid in vectors.invalid {
            #expect(TaoEnvelopeVerification.disposition(for: historyCheck(
                invalid.envelope, signingPublicKey: vectors.alice.signingPublicKey)) == .dropAcked, "\(invalid.why)")
        }
        for outcome: TaoEnvelopeVerification.Outcome in [.verified, .failed("x"), .unknownKey] {
            #expect(TaoEnvelopeVerification.disposition(for: outcome, under: .warn) == .take)
        }
    }

    @Test func anEnvelopeThisMacSignsVerifiesUnderItsOwnKey() throws {
        let sender = TaoAccount.generate()
        let recipient = TaoAccount.generate()
        let envelope = try sender.messageEnvelope(
            senderDeviceID: "mac", recipientAccountID: recipient.accountID,
            recipientEncryptionPublicKey: recipient.encryptionPublicKey, plaintext: Data("hi".utf8)
        )
        #expect(TaoEnvelopeVerification.check(envelope, signingPublicKey: sender.signingPublicKey) == .verified)
        #expect(TaoEnvelopeVerification.check(envelope, signingPublicKey: recipient.signingPublicKey)
            == .failed("the signing key is not the one the account id names"))
    }
}
