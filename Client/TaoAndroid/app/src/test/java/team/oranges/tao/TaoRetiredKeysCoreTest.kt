package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import team.oranges.tao.core.ChainReplacement
import team.oranges.tao.core.TaoIdentity
import team.oranges.tao.core.chainReplacementData
import team.oranges.tao.core.verifyEnvelopeSignatureData
import java.io.File
import java.util.Base64

/**
 * docs/protocol.md "Retired keys (December 2026)" with tao-core itself: the envelope check's verdicts under the retired-key
 * window from the shared vectors, the chain replacement rule and what [TaoKeyChains] keeps by it, the `learned_at` marks, and
 * the outbox's envelope signed again.
 */
class TaoRetiredKeysCoreTest {
    private val vectors = JSONObject(File("../../tao-core/tests/vectors/envelope_vectors.json").readText()).getJSONObject("retired_keys")
    private val account = vectors.getString("account_id")

    private val chains = TaoKeyChains()

    private fun remote(json: JSONObject) = RemoteEnvelope(
        version = json.optString("version").takeIf(String::isNotEmpty),
        messageId = json.getString("message_id"),
        senderAccountId = json.getString("sender_account_id"),
        senderDeviceId = json.getString("sender_device_id"),
        recipientAccountId = json.getString("recipient_account_id"),
        sentAt = json.getLong("sent_at"),
        nonce = json.getString("nonce"),
        ciphertext = json.getString("ciphertext"),
        envelopeSignature = json.getString("envelope_signature"),
        serverSequence = null,
        delegatedBy = null
    )

    /** The marks the vector names, put where [TaoKeyChains.learnedAt] reads them, before the chain is registered. */
    private fun seedMarks(learned: JSONObject) {
        val chain = vectors.getJSONArray("key_chain")
        val marks = HashMap<String, Long>()
        for (index in 0 until chain.length()) {
            val record = chain.getJSONObject(index)
            val generation = record.getLong("generation")
            if (learned.has(generation.toString())) marks[TaoKeyChains.markKey(account, generation, record.getString("signing_public_key"))] = learned.getLong(generation.toString())
        }
        chains.markStore = object : TaoKeyChainMarkStore {
            override fun load(): Map<String, Long> = marks
            override fun save(marks: Map<String, Long>) = Unit
        }
    }

    @Test fun theEnvelopeVerdictsAreTheVectors() {
        val cases = vectors.getJSONArray("envelopes")
        assertTrue(cases.length() >= 10)
        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            chains.clear()
            seedMarks(case.getJSONObject("learned_at"))
            val now = case.getLong("now")
            assertEquals(ChainReplacement.REPLACE, chains.register(account, vectors.getJSONArray("key_chain").toString(), now))
            val envelope = remote(case.getJSONObject("envelope"))
            assertEquals(account, TaoEnvelopeVerification.signer(envelope))
            // Every envelope names alice (mallory's too): checked with the key this device holds for her, her current one.
            val outcome = TaoEnvelopeVerification.check(envelope, vectors.getString("signing_public_key"), chains, case.getBoolean("from_history"), now)
            val expected = when (case.getString("verdict")) {
                "current", "retired" -> TaoEnvelopeVerification.Outcome.Verified
                "retired_window_closed" -> TaoEnvelopeVerification.Outcome.Failed(TaoEnvelopeVerification.RETIRED_WINDOW_CLOSED)
                else -> TaoEnvelopeVerification.Outcome.Failed(TaoEnvelopeVerification.SIGNATURE_DOES_NOT_VERIFY)
            }
            assertEquals(case.getString("name"), expected, outcome)
        }
    }

    @Test fun aRecordWithoutAMarkIsMarkedOnceAndKept() {
        val saved = HashMap<String, Long>()
        chains.markStore = object : TaoKeyChainMarkStore {
            override fun load(): Map<String, Long> = emptyMap()
            override fun save(marks: Map<String, Long>) { saved.clear(); saved.putAll(marks) }
        }
        val chain = vectors.getJSONArray("key_chain").toString()
        chains.register(account, chain, now = 1_000L)
        val first = chains.learnedAt(account, chain, now = 5_000L)
        assertEquals(setOf(1u, 2u), first.keys)
        assertTrue(first.values.all { it == 1_000L })
        assertEquals(2, saved.size)
        // Set once, never moved.
        chains.register(account, chain, now = 9_000L)
        assertEquals(first, chains.learnedAt(account, chain, now = 9_000L))
        // A launch reads them back.
        chains.markStore = object : TaoKeyChainMarkStore {
            override fun load(): Map<String, Long> = HashMap(saved)
            override fun save(marks: Map<String, Long>) = Unit
        }
        chains.clear()
        assertEquals(first, chains.learnedAt(account, chain, now = 99_000L))
    }

    @Test fun chainReplacementIsTheVectors() {
        val cases = vectors.getJSONArray("chain_replacement")
        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            val expected = ChainReplacement.valueOf(case.getString("replacement").uppercase())
            assertEquals(case.getString("name"), expected,
                chainReplacementData(case.getJSONArray("held").toString(), case.getJSONArray("offered").toString()))
        }
    }

    /** What [TaoKeyChains] keeps: only a `replace` replaces; a `conflict` keeps the held chain and sets the offered one aside. */
    @Test fun theRegistryReplacesOnlyByContinuation() {
        val cases = vectors.getJSONArray("chain_replacement")
        val conflicts = mutableListOf<String>()
        chains.onConflict = { conflicts += it }
        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            val held = case.getJSONArray("held")
            val offered = case.getJSONArray("offered")
            if (held.length() == 0 || offered.length() == 0) continue
            chains.clear()
            assertEquals(ChainReplacement.REPLACE, chains.register(account, held.toString()))
            val outcome = chains.register(account, offered.toString())
            val expected = ChainReplacement.valueOf(case.getString("replacement").uppercase())
            if (outcome == null) continue // An offered chain that does not hold for its own last key is refused before (none in the vectors).
            assertEquals(case.getString("name"), expected, outcome)
            val kept = JSONArray(chains.chain(account)!!.first)
            if (expected == ChainReplacement.REPLACE) {
                assertEquals(offered.toString(), kept.toString())
                assertNull(chains.conflict(account))
            } else {
                assertEquals(case.getString("name"), held.toString(), kept.toString())
            }
            if (expected == ChainReplacement.CONFLICT) {
                assertEquals(offered.toString(), chains.conflict(account))
                assertEquals(account, conflicts.last())
                // Accepting the offered key takes the chain set aside.
                val last = offered.getJSONObject(offered.length() - 1).getString("signing_public_key")
                chains.acceptConflict(account, "another key")
                assertEquals(held.toString(), JSONArray(chains.chain(account)!!.first).toString())
                chains.acceptConflict(account, last)
                assertEquals(offered.toString(), JSONArray(chains.chain(account)!!.first).toString())
                assertNull(chains.conflict(account))
            }
        }
        assertTrue(conflicts.isNotEmpty())
    }

    /** A conflicting chain's keys go the changed-key path: held aside against the pin, never applied. */
    @Test fun aConflictingChainsKeysAreHeld() {
        val conflict = (0 until vectors.getJSONArray("chain_replacement").length())
            .map { vectors.getJSONArray("chain_replacement").getJSONObject(it) }
            .first { it.getString("replacement") == "conflict" }
        val held = conflict.getJSONArray("held")
        val offered = conflict.getJSONArray("offered")
        chains.register(account, held.toString())
        assertEquals(ChainReplacement.CONFLICT, chains.register(account, offered.toString()))
        val pinnedRecord = held.getJSONObject(held.length() - 1)
        val offeredRecord = offered.getJSONObject(offered.length() - 1)
        val pinned = TaoContact(account, "Alice", pinnedRecord.getString("encryption_public_key"), pinnedRecord.getString("signing_public_key"), "person")
        val keys = TaoContact(account, "Alice", offeredRecord.getString("encryption_public_key"), offeredRecord.getString("signing_public_key"), "person")
        val decision = TaoKeyPinning.decide(pinned, keys, check = TaoKeyCheck.core(chains), chained = chains.chain(account) != null)
        assertTrue(decision.toString(), decision is TaoKeyPinning.Decision.Hold)
        assertEquals(offeredRecord.getString("signing_public_key"), (decision as TaoKeyPinning.Decision.Hold).pending.signingPublicKey)
        // The held chain's own keys still apply.
        assertTrue(TaoKeyPinning.decide(pinned, pinned, check = TaoKeyCheck.core(chains), chained = chains.chain(account) != null) is TaoKeyPinning.Decision.Apply)
    }

    /** The outbox's envelope signed again: the same envelope, a signature under the current key; another account's is refused. */
    @Test fun anOutgoingEnvelopeIsSignedAgain() {
        fun seed(start: Int) = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32) { ((start + it) % 256).toByte() })
        fun identity(start: Int) = TaoIdentity.importRawJson(JSONObject().put("version", "v1").put("signing_private_key", seed(start))
            .put("encryption_private_key", seed(start + 100)).toString())
        val old = identity(1)
        val current = identity(7)
        val bob = identity(40).publicIdentity()
        try {
            val sealed = old.createMessageEnvelopeAt("phone", bob.accountId, bob.encryptionPublicKey, "hi", null, null, 1_795_000_000_000)
            val json = JSONObject().put("version", sealed.version).put("message_id", sealed.messageId).put("sender_account_id", sealed.senderAccountId)
                .put("sender_device_id", sealed.senderDeviceId).put("recipient_account_id", sealed.recipientAccountId).put("sent_at", sealed.sentAt)
                .put("nonce", sealed.nonce).put("ciphertext", sealed.ciphertext).put("envelope_signature", sealed.envelopeSignature)
            val data = taoEnvelopeData(json)!!
            assertEquals(sealed, data)
            assertTrue(verifyEnvelopeSignatureData(data, old.publicIdentity().signingPublicKey))
            // Another identity of another account: the core refuses to sign what is not its own.
            assertTrue(runCatching { current.resignEnvelope(data) }.isFailure)
            val again = old.resignEnvelope(data)
            assertEquals(data.copy(envelopeSignature = again.envelopeSignature), again)
            assertTrue(verifyEnvelopeSignatureData(again, old.publicIdentity().signingPublicKey))
            assertFalse(taoEnvelopeData(JSONObject(json.toString()).apply { remove("nonce") }) != null)
        } finally {
            old.close(); current.close()
        }
    }
}
