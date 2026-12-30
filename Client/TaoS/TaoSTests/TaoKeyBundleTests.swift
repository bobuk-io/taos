//
//  TaoKeyBundleTests.swift
//  TaoSTests
//
//  docs/protocol.md "Key bundle v2" and "Safety code" on the shared vectors (`TaoEnvelopeVectors`,
//  from `Bot/tests/envelope_vectors.json`): the good bundle verifies, the forged ones do not, the
//  60 digits agree with the Python library and tao-core from either side, and the registration this
//  Mac makes carries a bundle that verifies.
//

import Foundation
import Testing
@testable import TaoS

struct TaoKeyBundleTests {
    private struct Person: Decodable {
        let accountID: String
        let signingPublicKey: String
        let encryptionPublicKey: String
        enum CodingKeys: String, CodingKey {
            case accountID = "account_id", signingPublicKey = "signing_public_key", encryptionPublicKey = "encryption_public_key"
        }
    }
    private struct Case: Decodable {
        let why: String?
        let accountID: String
        let signingPublicKey: String
        let encryptionPublicKey: String
        let keyBundle: TaoKeyBundlePayload
        enum CodingKeys: String, CodingKey {
            case why, accountID = "account_id", signingPublicKey = "signing_public_key"
            case encryptionPublicKey = "encryption_public_key", keyBundle = "key_bundle"
        }
    }
    private struct Bundles: Decodable {
        let canonicalOfGood: String
        let valid: [Case]
        let invalid: [Case]
        enum CodingKeys: String, CodingKey { case canonicalOfGood = "canonical_of_good", valid, invalid }
    }
    private struct Pair: Decodable { let a: String; let b: String; let code: String }
    private struct Codes: Decodable { let pairs: [Pair] }
    private struct Vectors: Decodable {
        let alice: Person
        let bob: Person
        let mallory: Person
        let keyBundleV2: Bundles
        let safetyCode: Codes
        enum CodingKeys: String, CodingKey { case alice, bob, mallory, keyBundleV2 = "key_bundle_v2", safetyCode = "safety_code" }
        func person(_ name: String) -> Person { ["alice": alice, "bob": bob, "mallory": mallory][name]! }
    }

    private func vectors() throws -> Vectors {
        try JSONDecoder().decode(Vectors.self, from: Data(TaoEnvelopeVectors.json.utf8))
    }

    @Test func theGoodBundleVerifiesAndTheForgedOnesDoNot() throws {
        let vectors = try vectors()
        let good = vectors.keyBundleV2.valid[0]
        #expect(canonicalKeyBundleV2(
            signingPublicKey: good.signingPublicKey, encryptionPublicKey: good.encryptionPublicKey, issuedAt: good.keyBundle.issuedAt
        ) == vectors.keyBundleV2.canonicalOfGood)
        #expect(TaoKeyBundleVerification.check(
            accountID: good.accountID, signingPublicKey: good.signingPublicKey,
            encryptionPublicKey: good.encryptionPublicKey, bundle: good.keyBundle
        ) == .verified)
        // No bundle: the id still has to name the key; then the encryption key is merely unbound.
        #expect(TaoKeyBundleVerification.check(
            accountID: good.accountID, signingPublicKey: good.signingPublicKey,
            encryptionPublicKey: good.encryptionPublicKey, bundle: nil
        ) == .unbound)
        #expect(TaoKeyBundleVerification.check(
            accountID: vectors.mallory.accountID, signingPublicKey: good.signingPublicKey,
            encryptionPublicKey: good.encryptionPublicKey, bundle: nil
        ) == .failed(TaoKeyBundleVerification.keyNamesAnotherAccount))
        for forged in vectors.keyBundleV2.invalid {
            let outcome = TaoKeyBundleVerification.check(
                accountID: forged.accountID, signingPublicKey: forged.signingPublicKey,
                encryptionPublicKey: forged.encryptionPublicKey, bundle: forged.keyBundle
            )
            #expect(outcome != .verified && outcome != .unbound, "\(forged.why ?? "")")
        }
    }

    @Test func theSafetyCodeMatchesFromEitherSide() throws {
        let vectors = try vectors()
        for pair in vectors.safetyCode.pairs {
            let (a, b) = (vectors.person(pair.a), vectors.person(pair.b))
            let code = TaoSafetyCode.digits(
                signingA: a.signingPublicKey, encryptionA: a.encryptionPublicKey,
                signingB: b.signingPublicKey, encryptionB: b.encryptionPublicKey
            )
            #expect(code == pair.code)
            #expect(code == TaoSafetyCode.digits(
                signingA: b.signingPublicKey, encryptionA: b.encryptionPublicKey,
                signingB: a.signingPublicKey, encryptionB: a.encryptionPublicKey
            ))
        }
        #expect(TaoSafetyCode.digits(signingA: "x", encryptionA: "y", signingB: "z", encryptionB: "w") == nil)
        let formatted = TaoSafetyCode.formatted(vectors.safetyCode.pairs[0].code)
        #expect(formatted.split(separator: "\n").count == 3)
        #expect(formatted.split(separator: "\n")[0].split(separator: " ").count == 4)
        #expect(formatted.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\n", with: "") == vectors.safetyCode.pairs[0].code)
    }

    @Test func aRegistrationMadeHereCarriesABundleThatVerifies() throws {
        let me = TaoAccount.generate()
        let registration = try me.registration(displayName: "Me")
        let bundle = try #require(registration.keyBundle)
        #expect(bundle.version == 2 && bundle.issuedAt > 1_700_000_000_000)
        #expect(TaoKeyBundleVerification.check(
            accountID: me.accountID, signingPublicKey: me.signingPublicKey,
            encryptionPublicKey: me.encryptionPublicKey, bundle: bundle
        ) == .verified)
        let dated = try me.keyBundle(issuedAt: 1_790_000_000_000)
        #expect(dated.issuedAt == 1_790_000_000_000)
        let encoded = try JSONEncoder().encode(registration)
        let object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        #expect((object?["key_bundle"] as? [String: Any])?["issued_at"] as? Int == bundle.issuedAt)
        #expect(object?["key_bundle_signature"] as? String == registration.keyBundleSignature)
    }
}
