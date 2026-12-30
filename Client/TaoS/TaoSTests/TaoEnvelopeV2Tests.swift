//
//  TaoEnvelopeV2Tests.swift
//  TaoSTests
//
//  docs/protocol.md "Envelope v2" on the shared vectors (`Bot/tests/envelope_vectors.json`
//  `envelope_v2`, embedded as `TaoEnvelopeVectors`; also run by the bot library, tao-core and the
//  broker): the canon names the version, the header is the AAD, the key is bound to both public keys,
//  the plaintext is padded, and the sealed bytes come out byte for byte; a signed envelope whose
//  header changed does not open; a forged or unknown version never verifies; a stored v1 envelope
//  still opens.
//

import CryptoKit
import Foundation
import Testing
@testable import TaoS

struct TaoEnvelopeV2Tests {
    private struct Vectors: Decodable {
        struct Key: Decodable {
            let signingPublicKey: String
            enum CodingKeys: String, CodingKey { case signingPublicKey = "signing_public_key" }
        }
        struct Case: Decodable {
            let name: String
            let plaintext: String
            let paddedLength: Int
            let envelope: MessageEnvelopePayload
            let ephemeralPrivateKey: String
            let ephemeralPublicKey: String
            let aad: String
            let messageKey: String
            let sealed: String
            enum CodingKeys: String, CodingKey {
                case name, plaintext, envelope, aad, sealed
                case paddedLength = "padded_length"
                case ephemeralPrivateKey = "ephemeral_private_key"
                case ephemeralPublicKey = "ephemeral_public_key"
                case messageKey = "message_key"
            }
        }
        struct Bad: Decodable {
            let why: String
            let envelope: MessageEnvelopePayload
        }
        struct V2: Decodable {
            let recipientEncryptionPrivateKey: String
            let recipientEncryptionPublicKey: String
            let canonicalOfFirst: String
            let padding: [[Int]]
            let cases: [Case]
            let mustNotOpen: [Bad]
            let invalid: [Bad]
            enum CodingKeys: String, CodingKey {
                case padding, cases, invalid
                case recipientEncryptionPrivateKey = "recipient_encryption_private_key"
                case recipientEncryptionPublicKey = "recipient_encryption_public_key"
                case canonicalOfFirst = "canonical_of_first"
                case mustNotOpen = "must_not_open"
            }
        }
        struct Legacy: Decodable {
            let envelope: MessageEnvelopePayload
            let plaintext: String
            let recipientEncryptionPrivateKey: String
            enum CodingKeys: String, CodingKey {
                case envelope, plaintext
                case recipientEncryptionPrivateKey = "recipient_encryption_private_key"
            }
        }
        let alice: Key
        let envelopeV2: V2
        let messageKey: Legacy
        enum CodingKeys: String, CodingKey { case alice, envelopeV2 = "envelope_v2", messageKey = "message_key" }
    }

    private func vectors() throws -> Vectors {
        try JSONDecoder().decode(Vectors.self, from: Data(TaoEnvelopeVectors.json.utf8))
    }

    private func bob(_ privateKey: String) throws -> TaoAccount {
        TaoAccount(
            signingKey: Curve25519.Signing.PrivateKey(),
            encryptionKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64URL: privateKey))
        )
    }

    @Test func theCanonNamesTheVersion() throws {
        let v2 = try vectors().envelopeV2
        #expect(v2.cases[0].envelope.version == "v2")
        #expect(canonicalMessage(v2.cases[0].envelope) == v2.canonicalOfFirst)
    }

    @Test func thePaddingTable() {
        let v2 = try! vectors().envelopeV2
        for pair in v2.padding {
            #expect(TaoEnvelopeV2.paddedLength(pair[0]) == pair[1], "\(pair[0])")
            let plaintext = Data(repeating: 0x41, count: pair[0])
            #expect(TaoEnvelopeV2.pad(plaintext).count == pair[1])
            #expect(TaoEnvelopeV2.unpad(TaoEnvelopeV2.pad(plaintext)) == plaintext)
        }
        #expect(TaoEnvelopeV2.unpad(Data(count: 256)) == nil)
        #expect(TaoEnvelopeV2.unpad(Data([0x61, 0x81, 0, 0])) == nil)
        #expect(TaoEnvelopeV2.unpad(Data([0x61, 0, 0x80, 0, 0])) == Data([0x61, 0]))
    }

    @Test func eachCaseVerifiesOpensAndSealsByteForByte() throws {
        let vectors = try vectors()
        let v2 = vectors.envelopeV2
        let bob = try bob(v2.recipientEncryptionPrivateKey)
        #expect(bob.encryptionPublicKey == v2.recipientEncryptionPublicKey)
        for item in v2.cases {
            let envelope = item.envelope
            let plaintext = try Data(base64URL: item.plaintext)
            #expect(TaoEnvelopeVerification.check(envelope, signingPublicKey: vectors.alice.signingPublicKey) == .verified, "\(item.name)")
            #expect(taoEnvelopeHeader(envelope) == item.aad)
            let key = try bob.messageKey(for: envelope)
            #expect(key.withUnsafeBytes { Data($0) }.base64URLString() == item.messageKey, "\(item.name)")
            #expect(try bob.decrypt(envelope: envelope) == plaintext, "\(item.name)")
            #expect(TaoEnvelopeV2.paddedLength(plaintext.count) == item.paddedLength)

            var unsealed = envelope
            unsealed.ciphertext = ""
            let ephemeral = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64URL: item.ephemeralPrivateKey))
            let sealed = try TaoEnvelopeV2.sealCiphertext(
                unsealed,
                recipientEncryptionPublicKey: v2.recipientEncryptionPublicKey,
                plaintext: plaintext,
                ephemeralKey: ephemeral
            )
            let wrapper = try JSONDecoder().decode(MessageCiphertextPayload.self, from: Data(base64URL: sealed))
            #expect(wrapper.ciphertext == item.sealed, "\(item.name)")
            #expect(wrapper.ephemeralPublicKey == item.ephemeralPublicKey)
        }
    }

    @Test func aSignedEnvelopeThatMustNotOpenDoesNot() throws {
        let vectors = try vectors()
        let bob = try bob(vectors.envelopeV2.recipientEncryptionPrivateKey)
        for bad in vectors.envelopeV2.mustNotOpen {
            #expect(TaoEnvelopeVerification.check(bad.envelope, signingPublicKey: vectors.alice.signingPublicKey) == .verified, "\(bad.why)")
            #expect(throws: (any Error).self, "\(bad.why)") { try bob.decrypt(envelope: bad.envelope) }
        }
    }

    @Test func aForgedOrUnknownVersionNeverVerifies() throws {
        let vectors = try vectors()
        for bad in vectors.envelopeV2.invalid {
            #expect(TaoEnvelopeVerification.check(bad.envelope, signingPublicKey: vectors.alice.signingPublicKey) != .verified, "\(bad.why)")
            #expect(TaoEnvelopeVerification.disposition(for: TaoEnvelopeVerification.check(
                bad.envelope, signingPublicKey: vectors.alice.signingPublicKey), under: .drop) == .dropAcked)
        }
    }

    @Test func whatThisClientSealsIsV2AndOpens() throws {
        let alice = TaoAccount(signingKey: Curve25519.Signing.PrivateKey(), encryptionKey: Curve25519.KeyAgreement.PrivateKey())
        let bob = TaoAccount(signingKey: Curve25519.Signing.PrivateKey(), encryptionKey: Curve25519.KeyAgreement.PrivateKey())
        let envelope = try alice.messageEnvelope(
            senderDeviceID: "mac",
            recipientAccountID: bob.accountID,
            recipientEncryptionPublicKey: bob.encryptionPublicKey,
            plaintext: Data("hello".utf8)
        )
        #expect(envelope.version == "v2")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope)) as? [String: Any]
        #expect(json?["version"] as? String == "v2")
        #expect(canonicalMessage(envelope).hasPrefix("tao-silence:message:v2\n"))
        #expect(TaoEnvelopeVerification.check(envelope, signingPublicKey: alice.signingPublicKey) == .verified)
        #expect(try bob.decrypt(envelope: envelope) == Data("hello".utf8))
        // The broker sees a bucket, not the length.
        let wrapper = try JSONDecoder().decode(MessageCiphertextPayload.self, from: Data(base64URL: envelope.ciphertext))
        #expect(try Data(base64URL: wrapper.ciphertext).count == 256 + 16)
        // Moved into another envelope and signed again, the ciphertext does not open.
        var moved = envelope
        moved.messageID = UUID().uuidString
        moved.envelopeSignature = try alice.sign(canonicalMessage(moved))
        #expect(TaoEnvelopeVerification.check(moved, signingPublicKey: alice.signingPublicKey) == .verified)
        #expect(throws: (any Error).self) { try bob.decrypt(envelope: moved) }
        // Without its version it is no v1 envelope: the signature no longer holds.
        var unversioned = envelope
        unversioned.version = nil
        #expect(TaoEnvelopeVerification.check(unversioned, signingPublicKey: alice.signingPublicKey) != .verified)
    }

    /// docs/protocol.md "Envelope v1, read only": the `message_key` vector is a v1 envelope.
    @Test func aStoredV1EnvelopeStillOpens() throws {
        let vectors = try vectors()
        let legacy = vectors.messageKey
        #expect(legacy.envelope.version == nil)
        // From history, as it was stored before the flag day; never from the inbox.
        #expect(TaoEnvelopeVerification.check(legacy.envelope, signingPublicKey: vectors.alice.signingPublicKey, fromHistory: true) == .verified)
        #expect(TaoEnvelopeVerification.check(legacy.envelope, signingPublicKey: vectors.alice.signingPublicKey) != .verified)
        let bob = try bob(legacy.recipientEncryptionPrivateKey)
        #expect(String(decoding: try bob.decrypt(envelope: legacy.envelope), as: UTF8.self) == legacy.plaintext)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy.envelope)) as? [String: Any]
        #expect(json?["version"] == nil)
    }
}
