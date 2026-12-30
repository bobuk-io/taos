package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * docs/client.md "Key pinning and the safety code": the decision on the keys a payload offers, and the
 * engine keeping a changed key aside until the person decides. The core's math is stood in for; it runs
 * on the shared vectors in tao-core.
 */
class TaoKeyPinningTest {
    private val me = "me-account"
    private val alice = "alice-account"
    private val bundle = TaoKeyBundle(2, 1_790_000_000_000L, "sig")

    /** Alice's signing key is `alice-signing`; a bundle verifies when its signature is "sig". */
    private val check = TaoKeyCheck { accountId, signing, _, offered ->
        when {
            !(accountId == alice && signing == "alice-signing") -> TaoKeyCheck.Outcome.KEY_NAMES_ANOTHER_ACCOUNT
            offered == null -> TaoKeyCheck.Outcome.UNBOUND
            offered.signature == "sig" -> TaoKeyCheck.Outcome.VERIFIED
            else -> TaoKeyCheck.Outcome.BUNDLE_INVALID
        }
    }

    private fun contact(encryption: String = "alice-enc", signing: String = "alice-signing", bundle: TaoKeyBundle? = null) =
        TaoContact(alice, "Alice", encryption, signing, "person", keyBundle = bundle)

    @Test fun theFirstKeysAreKeptAndTheSameKeysPass() {
        assertEquals(TaoKeyPinning.Decision.Apply("alice-signing", "alice-enc", bundle), TaoKeyPinning.decide(null, contact(bundle = bundle), check = check))
        assertEquals(TaoKeyPinning.Decision.Apply("alice-signing", "alice-enc", null), TaoKeyPinning.decide(null, contact(), check = check))
        // A bundle that comes later for the same keys is adopted; an older one is not.
        assertEquals(TaoKeyPinning.Decision.Apply("alice-signing", "alice-enc", bundle), TaoKeyPinning.decide(contact(), contact(bundle = bundle), check = check))
        val older = bundle.copy(issuedAt = 1L)
        assertEquals(TaoKeyPinning.Decision.Apply("alice-signing", "alice-enc", bundle), TaoKeyPinning.decide(contact(bundle = bundle), contact(bundle = older), check = check))
    }

    @Test fun anotherEncryptionKeyIsHeldUnlessTheAccountSignedTheRotation() {
        val pinned = contact(bundle = bundle)
        val held = TaoKeyPinning.decide(pinned, contact(encryption = "other-enc"), now = 42L, check = check)
        assertEquals(TaoKeyPinning.Decision.Hold(TaoPendingKeys("alice-signing", "other-enc", null, 42L)), held)
        val rotation = bundle.copy(issuedAt = bundle.issuedAt + 1)
        assertEquals(TaoKeyPinning.Decision.Apply("alice-signing", "other-enc", rotation), TaoKeyPinning.decide(pinned, contact(encryption = "other-enc", bundle = rotation), check = check))
        // A signed bundle that is not newer than the pinned one does not rotate.
        assertTrue(TaoKeyPinning.decide(pinned, contact(encryption = "other-enc", bundle = bundle.copy(issuedAt = 1L)), check = check) is TaoKeyPinning.Decision.Hold)
    }

    @Test fun keysThatAreNotTheAccountsAreRefused() {
        assertEquals(TaoKeyPinning.Decision.Refuse(TaoKeyPinning.KEY_NAMES_ANOTHER_ACCOUNT), TaoKeyPinning.decide(null, contact(signing = "mallory-signing"), check = check))
        assertEquals(TaoKeyPinning.Decision.Refuse(TaoKeyPinning.BUNDLE_INVALID), TaoKeyPinning.decide(null, contact(bundle = bundle.copy(signature = "forged")), check = check))
        // No signing key at all: only the encryption keys can be compared.
        assertEquals(TaoKeyPinning.Decision.Apply(null, "alice-enc", null), TaoKeyPinning.decide(null, contact(signing = ""), check = check))
    }

    @Test fun theEngineHoldsAChangedKeyUntilThePersonDecides() {
        val engine = TaoChatEngine(me, keyCheck = check)
        assertTrue(engine.upsertContact(contact()))
        assertTrue(engine.drainKeyNotices().isEmpty())
        assertTrue(engine.upsertContact(contact(encryption = "other-enc")))
        val held = engine.contact(alice)!!
        assertEquals("alice-enc", held.encryptionPublicKey)
        assertEquals("other-enc", held.pendingKeys?.encryptionPublicKey)
        assertEquals(listOf(TaoKeyNotice(alice, "Alice", null)), engine.drainKeyNotices())
        // The same held key again is no second notice; verified, then accepted: the pin moves, the mark goes.
        assertTrue(engine.upsertContact(contact(encryption = "other-enc")))
        assertTrue(engine.drainKeyNotices().isEmpty())
        engine.setKeysVerified(alice, true)
        assertNotNull(engine.contact(alice)!!.keysVerifiedAt)
        val accepted = engine.acceptPendingKeys(alice)!!
        assertEquals("other-enc", accepted.encryptionPublicKey)
        assertNull(accepted.pendingKeys)
        assertNull(accepted.keysVerifiedAt)
        // Keys that are not Alice's never get in, and a new contact with somebody else's keys is not stored.
        assertTrue(engine.upsertContact(contact(signing = "mallory-signing", encryption = "mallory-enc")))
        assertEquals("other-enc", engine.contact(alice)!!.encryptionPublicKey)
        assertFalse(engine.upsertContact(TaoContact("bob-account", "Bob", "bob-enc", "alice-signing", "person")))
        assertNull(engine.contact("bob-account"))
        assertEquals(2, engine.drainKeyNotices().count { it.refusedReason != null })
    }

    @Test fun firstKeysWithoutASignedBundleAreHeldOnABrokerThatRequiresOne() {
        // docs/client.md "Key pinning and the safety code": the right signing key, `key_bundle: null` and somebody
        // else's X25519 — the broker's word alone — is stored with sending paused, not taken.
        val forged = contact(encryption = "mallory-enc")
        val unsigned = TaoKeyPinning.Decision.Unsigned("alice-signing", "mallory-enc", TaoPendingKeys("alice-signing", "mallory-enc", null, 7L, unsigned = true))
        assertEquals(unsigned, TaoKeyPinning.decide(null, forged, now = 7L, check = check, bundleRequired = true, chained = false))
        // An older broker without `key-bundle-v2`: as before, the first keys are taken.
        assertEquals(TaoKeyPinning.Decision.Apply("alice-signing", "mallory-enc", null),
            TaoKeyPinning.decide(null, forged, check = check, bundleRequired = false, chained = false))
        // A signed bundle, or a chain that binds both keys, is taken as before.
        assertEquals(TaoKeyPinning.Decision.Apply("alice-signing", "alice-enc", bundle),
            TaoKeyPinning.decide(null, contact(bundle = bundle), check = check, bundleRequired = true, chained = false))
        assertTrue(TaoKeyPinning.decide(null, contact(), check = check, bundleRequired = true, chained = true) is TaoKeyPinning.Decision.Apply)
        // An unsigned pin is no pin: a verified bundle later is taken, another unbound offer stays held.
        val pinned = contact(encryption = "mallory-enc").copy(pendingKeys = unsigned.pending)
        assertEquals(TaoKeyPinning.Decision.Apply("alice-signing", "alice-enc", bundle),
            TaoKeyPinning.decide(pinned, contact(bundle = bundle), check = check, bundleRequired = true, chained = false))
        assertEquals(unsigned, TaoKeyPinning.decide(pinned, forged, now = 99L, check = check, bundleRequired = true, chained = false))
        // A pinned account without a bundle keeps behaving as today.
        assertEquals(TaoKeyPinning.Decision.Apply("alice-signing", "alice-enc", null),
            TaoKeyPinning.decide(contact(), contact(), check = check, bundleRequired = true, chained = false))
    }

    @Test fun theEngineStoresAnUnsignedContactWithSendingPausedUntilABundleComes() {
        val engine = TaoChatEngine(me, keyCheck = check).apply { bundleRequired = true }
        assertTrue(engine.upsertContact(contact()))
        val held = engine.contact(alice)!!
        assertEquals("alice-enc", held.encryptionPublicKey)
        assertEquals(true, held.pendingKeys?.unsigned)
        assertEquals(listOf(TaoKeyNotice(alice, "Alice", null, unsigned = true)), engine.drainKeyNotices())
        assertTrue(engine.upsertContact(contact()))
        assertTrue("the same unsigned keys are no second notice", engine.drainKeyNotices().isEmpty())
        assertNotNull(engine.contact(alice)!!.pendingKeys)
        // The account signs its bundle: the hold goes.
        assertTrue(engine.upsertContact(contact(bundle = bundle)))
        assertNull(engine.contact(alice)!!.pendingKeys)
        assertEquals(bundle, engine.contact(alice)!!.keyBundle)
    }

    @Test fun aRotationAlongTheChainClearsTheVerifiedMarkAndSaysSo() {
        // The chain (checked by the core) makes Alice's new signing key hers.
        val chainCheck = TaoKeyCheck { accountId, signing, _, offered ->
            when {
                accountId != alice || signing !in setOf("alice-signing", "alice-signing-2") -> TaoKeyCheck.Outcome.KEY_NAMES_ANOTHER_ACCOUNT
                offered == null -> TaoKeyCheck.Outcome.UNBOUND
                else -> TaoKeyCheck.Outcome.VERIFIED
            }
        }
        val engine = TaoChatEngine(me, keyCheck = chainCheck)
        assertTrue(engine.upsertContact(contact(bundle = bundle)))
        engine.setKeysVerified(alice, true)
        val rotated = bundle.copy(issuedAt = bundle.issuedAt + 1)
        assertTrue(engine.upsertContact(contact(signing = "alice-signing-2", encryption = "alice-enc-2", bundle = rotated)))
        val after = engine.contact(alice)!!
        assertEquals("alice-signing-2", after.signingPublicKey)
        assertNull("the verified mark goes with a reissue", after.keysVerifiedAt)
        assertNotNull("the chat says so", after.keysReissuedAt)
        // It stays through the next roster write, and OK dismisses it.
        assertTrue(engine.upsertContact(contact(signing = "alice-signing-2", encryption = "alice-enc-2", bundle = rotated)))
        assertNotNull(engine.contact(alice)!!.keysReissuedAt)
        engine.dismissKeysReissued(alice)
        assertNull(engine.contact(alice)!!.keysReissuedAt)
    }

    @Test fun theLinkAndTheGroupsOfTheCode() {
        val digits = "803980625326578984140489804850154215949988092315438762497538"
        assertEquals("taos://safety-code/a/b/$digits", TaoKeyPinning.link("a", "b", digits))
        assertEquals("80398 06253 26578 98414\n04898 04850 15421 59499\n88092 31543 87624 97538", TaoKeyPinning.formatted(digits))
    }

    @Test fun anUnsignedHoldRoundTripsThroughJson() {
        val pending = TaoPendingKeys("s", "e", null, 5L, unsigned = true)
        assertEquals(pending, TaoPendingKeys.fromJson(pending.toJson()))
        assertFalse(TaoPendingKeys.fromJson(TaoPendingKeys("s", "e", null, 5L).toJson())!!.unsigned)
    }

    @Test fun pendingKeysAndBundlesRoundTripThroughJson() {
        val pending = TaoPendingKeys("s", "e", bundle, 7L)
        assertEquals(pending, TaoPendingKeys.fromJson(pending.toJson()))
        assertEquals(TaoPendingKeys(null, "e", null, 7L), TaoPendingKeys.fromJson(TaoPendingKeys(null, "e", null, 7L).toJson()))
        assertEquals(bundle, TaoKeyBundle.fromJson(bundle.toJson()))
        assertNull(TaoKeyBundle.fromJson(null))
    }
}
