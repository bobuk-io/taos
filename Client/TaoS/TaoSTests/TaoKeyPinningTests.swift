//
//  TaoKeyPinningTests.swift
//  TaoSTests
//
//  docs/client.md "Key pinning and the safety code": the decision a client takes on the keys a payload
//  offers for a contact, and the model keeping a changed key aside until the person compares the
//  safety code or accepts it.
//

import Foundation
import Testing
@testable import TaoS

struct TaoKeyPinningTests {
    private let alice = TaoAccount.generate()
    private let bob = TaoAccount.generate()

    private func offered(_ account: TaoAccount, encryption: String? = nil, bundle: TaoKeyBundlePayload? = nil) -> TaoKeyPinning.Offered {
        TaoKeyPinning.Offered(
            accountID: account.accountID, signingPublicKey: account.signingPublicKey,
            encryptionPublicKey: encryption ?? account.encryptionPublicKey, keyBundle: bundle
        )
    }

    @Test func theFirstKeysAreKeptAndTheSameKeysPass() throws {
        let bundle = try alice.keyBundle(issuedAt: 1_790_000_000_000)
        #expect(TaoKeyPinning.decide(pinned: nil, offered: offered(alice, bundle: bundle))
            == .apply(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: alice.encryptionPublicKey, keyBundle: bundle))
        // Without a bundle the keys still pin; a bundle that comes later for the same keys is adopted.
        #expect(TaoKeyPinning.decide(pinned: nil, offered: offered(alice))
            == .apply(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: alice.encryptionPublicKey, keyBundle: nil))
        let pinned = TaoKeyPinning.Pinned(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: alice.encryptionPublicKey, keyBundle: nil)
        #expect(TaoKeyPinning.decide(pinned: pinned, offered: offered(alice, bundle: bundle))
            == .apply(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: alice.encryptionPublicKey, keyBundle: bundle))
        // A snapshot from before contacts kept the signing key learns it from the payload.
        let legacy = TaoKeyPinning.Pinned(signingPublicKey: nil, encryptionPublicKey: alice.encryptionPublicKey, keyBundle: nil)
        #expect(TaoKeyPinning.decide(pinned: legacy, offered: offered(alice))
            == .apply(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: alice.encryptionPublicKey, keyBundle: nil))
    }

    @Test func anotherEncryptionKeyIsHeldUnlessTheAccountSignedTheRotation() throws {
        let pinned = TaoKeyPinning.Pinned(
            signingPublicKey: alice.signingPublicKey, encryptionPublicKey: alice.encryptionPublicKey,
            keyBundle: try alice.keyBundle(issuedAt: 1_790_000_000_000)
        )
        let other = TaoAccount.generate().encryptionPublicKey
        let now = Date()
        // Offered without a bundle: held, with when it came.
        #expect(TaoKeyPinning.decide(pinned: pinned, offered: offered(alice, encryption: other), now: now)
            == .hold(TaoKeyPinning.Pending(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: other, keyBundle: nil, seenAt: now)))
        // Signed by Alice over the new key and newer than the pinned bundle: a rotation, taken.
        let rotation = TaoKeyBundlePayload(
            version: 2, issuedAt: 1_790_000_000_001,
            signature: try alice.sign(canonicalKeyBundleV2(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: other, issuedAt: 1_790_000_000_001))
        )
        #expect(TaoKeyPinning.decide(pinned: pinned, offered: offered(alice, encryption: other, bundle: rotation))
            == .apply(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: other, keyBundle: rotation))
        // The same rotation dated before the pinned bundle is not newer: held.
        let stale = TaoKeyBundlePayload(
            version: 2, issuedAt: 1_789_999_999_999,
            signature: try alice.sign(canonicalKeyBundleV2(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: other, issuedAt: 1_789_999_999_999))
        )
        guard case .hold = TaoKeyPinning.decide(pinned: pinned, offered: offered(alice, encryption: other, bundle: stale)) else {
            Issue.record("an older bundle must not rotate the key"); return
        }
    }

    @Test func keysThatAreNotTheAccountsAreRefused() throws {
        // Bob's signing key under Alice's id names another account.
        let mislabelled = TaoKeyPinning.Offered(
            accountID: alice.accountID, signingPublicKey: bob.signingPublicKey, encryptionPublicKey: alice.encryptionPublicKey, keyBundle: nil
        )
        #expect(TaoKeyPinning.decide(pinned: nil, offered: mislabelled) == .refuse(TaoKeyBundleVerification.keyNamesAnotherAccount))
        // A bundle Bob signed for Alice's keys.
        let forged = TaoKeyBundlePayload(
            version: 2, issuedAt: 1_790_000_000_000,
            signature: try bob.sign(canonicalKeyBundleV2(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: alice.encryptionPublicKey, issuedAt: 1_790_000_000_000))
        )
        #expect(TaoKeyPinning.decide(pinned: nil, offered: offered(alice, bundle: forged)) == .refuse(TaoKeyBundleVerification.bundleDoesNotVerify))
        // A source with no signing key at all can only compare encryption keys.
        let unsigned = TaoKeyPinning.Offered(accountID: alice.accountID, signingPublicKey: nil, encryptionPublicKey: alice.encryptionPublicKey, keyBundle: nil)
        #expect(TaoKeyPinning.decide(pinned: nil, offered: unsigned)
            == .apply(signingPublicKey: nil, encryptionPublicKey: alice.encryptionPublicKey, keyBundle: nil))
    }

    /// The right signing key, `key_bundle: null` and a foreign X25519 — what a broker serves for
    /// an account it wants to read. On a broker that keeps bundles (`key-bundle-v2`) such first keys
    /// are held as unsigned; an older broker's are taken as before.
    @Test func firstKeysWithoutABundleAreHeldOnABrokerThatKeepsBundles() throws {
        let foreign = TaoAccount.generate().encryptionPublicKey
        let offer = offered(alice, encryption: foreign)
        let now = Date()
        #expect(TaoKeyPinning.decide(pinned: nil, offered: offer, bundleRequired: true, now: now)
            == .unsigned(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: foreign))
        #expect(TaoKeyPinning.decide(pinned: nil, offered: offer, bundleRequired: false)
            == .apply(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: foreign, keyBundle: nil))
        // A bundle that verifies is the account's own word: taken.
        let bundle = try alice.keyBundle(issuedAt: 1_790_000_000_000)
        #expect(TaoKeyPinning.decide(pinned: nil, offered: offered(alice, bundle: bundle), bundleRequired: true)
            == .apply(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: alice.encryptionPublicKey, keyBundle: bundle))
        // An unsigned pin is no pin: still unsigned without a bundle (even if the broker stops listing
        // the capability), applied once the account's bundle comes.
        let unsignedPin = TaoKeyPinning.Pinned(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: foreign,
                                               keyBundle: nil, unsigned: true)
        #expect(TaoKeyPinning.decide(pinned: unsignedPin, offered: offer, bundleRequired: false)
            == .unsigned(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: foreign))
        #expect(TaoKeyPinning.decide(pinned: unsignedPin, offered: offered(alice, bundle: bundle), bundleRequired: true)
            == .apply(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: alice.encryptionPublicKey, keyBundle: bundle))
        // A pinned account without a bundle behaves as before.
        let pinned = TaoKeyPinning.Pinned(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: alice.encryptionPublicKey, keyBundle: nil)
        #expect(TaoKeyPinning.decide(pinned: pinned, offered: offered(alice), bundleRequired: true)
            == .apply(signingPublicKey: alice.signingPublicKey, encryptionPublicKey: alice.encryptionPublicKey, keyBundle: nil))
    }

    @MainActor
    @Test func theModelStoresUnsignedFirstKeysWithSendingPaused() throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugSetServerCapabilities([TaoKeyPinning.bundleCapability])
        let peer = TaoAccount.generate()
        let foreign = TaoAccount.generate().encryptionPublicKey
        // Stored — receiving works under the signing key the id names — but nothing is sealed yet.
        #expect(model.debugDiscoverContact(displayName: "Peer", accountID: peer.accountID,
                                           signingPublicKey: peer.signingPublicKey, encryptionPublicKey: foreign))
        let held = try #require(model.contacts.first { $0.accountID == peer.accountID })
        #expect(held.signingPublicKey == peer.signingPublicKey)
        #expect(held.pendingKeys?.isUnsigned == true)
        #expect(model.isSendingPausedByKeyChange(peer.accountID))
        #expect(model.isKeyUnsigned(peer.accountID))
        #expect(model.activity.entries.map(\.text).contains("Peer has no signed key yet."))
        // The same unbound keys again: still held, no second toast.
        let toasts = model.activity.entries.count
        #expect(model.debugDiscoverContact(displayName: "Peer", accountID: peer.accountID,
                                           signingPublicKey: peer.signingPublicKey, encryptionPublicKey: foreign))
        #expect(model.isSendingPausedByKeyChange(peer.accountID))
        #expect(model.activity.entries.count == toasts)
        // The account's own bundle arrives: its key is taken and sending resumes.
        #expect(model.debugDiscoverContact(displayName: "Peer", accountID: peer.accountID,
                                           signingPublicKey: peer.signingPublicKey, encryptionPublicKey: peer.encryptionPublicKey,
                                           keyBundle: try peer.keyBundle(issuedAt: 1_790_000_000_000)))
        let signed = try #require(model.contacts.first { $0.accountID == peer.accountID })
        #expect(signed.encryptionPublicKey == peer.encryptionPublicKey && signed.pendingKeys == nil)
        #expect(!model.isSendingPausedByKeyChange(peer.accountID))

        // Comparing the safety code of unsigned keys vouches for them.
        let other = TaoAccount.generate()
        #expect(model.debugDiscoverContact(displayName: "Other", accountID: other.accountID,
                                           signingPublicKey: other.signingPublicKey, encryptionPublicKey: other.encryptionPublicKey))
        #expect(model.isSendingPausedByKeyChange(other.accountID))
        model.setKeysVerified(true, for: other.accountID)
        #expect(!model.isSendingPausedByKeyChange(other.accountID))
    }

    @MainActor
    @Test func theModelHoldsAChangedKeyUntilThePersonDecides() throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let peer = TaoAccount.generate()
        #expect(model.debugDiscoverContact(displayName: "Peer", accountID: peer.accountID, signingPublicKey: peer.signingPublicKey, encryptionPublicKey: peer.encryptionPublicKey))
        let digits = try #require(model.safetyCode(for: peer.accountID))
        #expect(digits.count == 60)
        let own = try #require(model.account)
        #expect(digits == TaoSafetyCode.digits(
            signingA: peer.signingPublicKey, encryptionA: peer.encryptionPublicKey,
            signingB: own.signingPublicKey, encryptionB: own.encryptionPublicKey
        ))
        #expect(model.safetyCodeLink(for: peer.accountID) == "taos://safety-code/\(own.accountID)/\(peer.accountID)/\(digits)")
        #expect(!model.isSendingPausedByKeyChange(peer.accountID))

        // The broker offers another encryption key for Peer: kept aside, sending paused, one toast.
        let other = TaoAccount.generate().encryptionPublicKey
        #expect(model.debugDiscoverContact(displayName: "Peer", accountID: peer.accountID, signingPublicKey: peer.signingPublicKey, encryptionPublicKey: other))
        let held = try #require(model.contacts.first { $0.accountID == peer.accountID })
        #expect(held.encryptionPublicKey == peer.encryptionPublicKey)
        #expect(held.pendingKeys?.encryptionPublicKey == other)
        #expect(model.isSendingPausedByKeyChange(peer.accountID))
        #expect(model.activity.entries.map(\.text).contains { $0 == "Peer's security key has changed." })
        // The code is still the pinned keys'.
        #expect(model.safetyCode(for: peer.accountID) == digits)

        // Verified, then accepted: the new key is the pin, the badge is gone, sending resumes.
        model.setKeysVerified(true, for: peer.accountID)
        #expect(model.contacts.first { $0.accountID == peer.accountID }?.keysVerifiedAt != nil)
        model.acceptPendingKeys(for: peer.accountID)
        let accepted = try #require(model.contacts.first { $0.accountID == peer.accountID })
        #expect(accepted.encryptionPublicKey == other && accepted.pendingKeys == nil && accepted.keysVerifiedAt == nil)
        #expect(!model.isSendingPausedByKeyChange(peer.accountID))
        #expect(model.safetyCode(for: peer.accountID) != digits)

        // Keys that are not Peer's never get in: Bob's signing key under Peer's id.
        let bob = TaoAccount.generate()
        #expect(model.debugDiscoverContact(displayName: "Peer", accountID: peer.accountID, signingPublicKey: bob.signingPublicKey, encryptionPublicKey: bob.encryptionPublicKey))
        #expect(model.contacts.first { $0.accountID == peer.accountID }?.encryptionPublicKey == other)
        // And a brand-new contact with somebody else's keys is not stored at all.
        #expect(!model.debugDiscoverContact(displayName: "Fake", accountID: bob.accountID, signingPublicKey: peer.signingPublicKey, encryptionPublicKey: bob.encryptionPublicKey))
        #expect(!model.contacts.contains { $0.accountID == bob.accountID })
    }
}
