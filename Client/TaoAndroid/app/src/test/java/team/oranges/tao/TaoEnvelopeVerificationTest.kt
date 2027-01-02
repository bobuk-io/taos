package team.oranges.tao

import java.io.File
import java.math.BigInteger
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.Signature
import java.security.spec.X509EncodedKeySpec
import java.util.Base64
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test
import team.oranges.tao.TaoEnvelopeVerification.Disposition
import team.oranges.tao.TaoEnvelopeVerification.Outcome
import team.oranges.tao.TaoEnvelopeVerification.Policy
import team.oranges.tao.TaoEnvelopeVerification.toCore

/**
 * docs/client.md "Message authenticity": the verdict and the policy, with the signature math stood
 * in for — the real math runs on the Python vectors in tao-core (`cargo test`).
 */
class TaoEnvelopeVerificationTest {
    private val alice = "alice-account"
    private val mallory = "mallory-account"
    private val accountOfKey = mapOf("alice-key" to alice, "mallory-key" to mallory)

    private fun envelope(sender: String = alice, delegatedBy: String? = null, version: String? = "v2", sentAt: Long = 1_800_000_000_000L) =
        RemoteEnvelope(
            "m1", sender, "alice-phone", "bob-account", sentAt, "nonce", "ciphertext", "signature",
            serverSequence = 41, delegatedBy = delegatedBy, chatId = "we", version = version
        )

    private fun check(
        envelope: RemoteEnvelope, key: String?, holds: Boolean, verified: MutableList<String> = mutableListOf(), fromHistory: Boolean = false
    ) = TaoEnvelopeVerification.check(
        envelope, key, TaoKeyChains(), fromHistory = fromHistory, accountIdFor = { accountOfKey[it] }, verify = { _, k -> verified += k; holds }
    )

    /**
     * docs/protocol.md "Envelope v1, read only": a v1 envelope comes from history alone (a history page,
     * `history/around`, Saved Messages, a report), and only with its signed `sent_at` before the flag day,
     * 2026-11-11T00:00Z. From the inbox or the live socket it fails before any key or math: acknowledged and dropped.
     */
    @Test fun v1IsTakenFromHistoryAloneAndOnlyBeforeTheFlagDay() {
        assertEquals(1_794_355_200_000L, TaoEnvelopeVerification.ENVELOPE_V1_CUTOFF_MS)
        val before = TaoEnvelopeVerification.ENVELOPE_V1_CUTOFF_MS - 1
        val verified = mutableListOf<String>()
        for (key in listOf("alice-key", null)) {
            val live = check(envelope(version = null, sentAt = before), key, holds = true, verified)
            assertEquals(Outcome.Failed(TaoEnvelopeVerification.V1_NOT_FROM_HISTORY), live)
            assertEquals(Disposition.DROP_ACKED, TaoEnvelopeVerification.disposition(live))
        }
        assertEquals(emptyList<String>(), verified)
        assertEquals(Outcome.Verified, check(envelope(version = null, sentAt = before), "alice-key", holds = true, fromHistory = true))
        // Old clients' seconds count as milliseconds.
        assertEquals(Outcome.Verified, check(envelope(version = null, sentAt = 1_793_000_001L), "alice-key", holds = true, fromHistory = true))
        for (late in listOf(TaoEnvelopeVerification.ENVELOPE_V1_CUTOFF_MS, 1_800_000_000_000L, 1_795_000_000L)) {
            assertEquals(Outcome.Failed(TaoEnvelopeVerification.V1_AFTER_FLAG_DAY),
                check(envelope(version = null, sentAt = late), "alice-key", holds = true, fromHistory = true))
        }
        // v2 is none of this rule's business, wherever it comes from.
        assertEquals(Outcome.Verified, check(envelope(), "alice-key", holds = true))
        assertEquals(Outcome.Verified, check(envelope(), "alice-key", holds = true, fromHistory = true))
    }

    @Test fun noKeyIsNoVerdict() {
        assertEquals(Outcome.UnknownKey, check(envelope(), null, holds = true))
        assertEquals(Outcome.UnknownKey, check(envelope(), "", holds = true))
    }

    @Test fun aKeyThatNamesAnotherAccountIsRefusedBeforeAnyMath() {
        val verified = mutableListOf<String>()
        assertEquals(Outcome.Failed(TaoEnvelopeVerification.KEY_NAMES_ANOTHER_ACCOUNT), check(envelope(), "mallory-key", holds = true, verified))
        assertEquals(Outcome.Failed(TaoEnvelopeVerification.KEY_NAMES_ANOTHER_ACCOUNT), check(envelope(), "unknown-key", holds = true, verified))
        assertEquals(emptyList<String>(), verified)
    }

    @Test fun theSignersKeyDecides() {
        assertEquals(Outcome.Verified, check(envelope(), "alice-key", holds = true))
        assertEquals(Outcome.Failed(TaoEnvelopeVerification.SIGNATURE_DOES_NOT_VERIFY), check(envelope(), "alice-key", holds = false))
    }

    @Test fun aDelegatedCopyIsTheDelegatesToSign() {
        val delegated = envelope(sender = alice, delegatedBy = mallory)
        assertEquals(mallory, TaoEnvelopeVerification.signer(delegated))
        assertEquals(Outcome.Verified, check(delegated, "mallory-key", holds = true))
        assertEquals(Outcome.Failed(TaoEnvelopeVerification.KEY_NAMES_ANOTHER_ACCOUNT), check(delegated, "alice-key", holds = true))
        assertEquals(alice, TaoEnvelopeVerification.signer(envelope()))
    }

    @Test fun thePolicyIsDropAndWarnTookEverything() {
        assertEquals(Policy.DROP, TaoEnvelopeVerification.policy)
        assertEquals(Disposition.TAKE, TaoEnvelopeVerification.disposition(Outcome.Verified))
        assertEquals(Disposition.DROP_ACKED, TaoEnvelopeVerification.disposition(Outcome.Failed("x")))
        assertEquals(Disposition.RETRY_LATER, TaoEnvelopeVerification.disposition(Outcome.UnknownKey))
        for (outcome in listOf(Outcome.Verified, Outcome.Failed("x"), Outcome.UnknownKey)) {
            assertEquals(Disposition.TAKE, TaoEnvelopeVerification.disposition(outcome, Policy.WARN))
        }
    }

    /**
     * The envelopes the Python library signed (`Bot/tests/envelope_vectors.json`) under the policy:
     * the genuine ones are taken; every forgery, and a genuine one under a key that does not name its
     * signer, is dropped; one with no key waits. The core cannot load on the JVM, so the key-to-account
     * check and the Ed25519 math are the JDK's here, on the same canon (tao-core runs the same file).
     */
    @Test fun dropTakesThePythonEnvelopesAndDropsTheForgeries() {
        val vectors = JSONObject(File("../../../Bot/tests/envelope_vectors.json").readText())
        val aliceKey = vectors.getJSONObject("alice").getString("signing_public_key")
        val malloryKey = vectors.getJSONObject("mallory").getString("signing_public_key")
        assertEquals(vectors.getJSONObject("alice").getString("account_id"), jdkAccountId(aliceKey))
        // These vectors are v1 envelopes from before the flag day: taken from history, never from the inbox.
        fun verdict(envelope: RemoteEnvelope, key: String?, fromHistory: Boolean = true) = TaoEnvelopeVerification.disposition(
            TaoEnvelopeVerification.check(envelope, key, TaoKeyChains(), fromHistory = fromHistory, accountIdFor = ::jdkAccountId, verify = ::jdkVerify)
        )
        val valid = vectors.getJSONArray("valid")
        assertEquals(3, valid.length())
        for (index in 0 until valid.length()) {
            val envelope = remote(valid.getJSONObject(index))
            if (index == 0) assertEquals(vectors.getString("canonical_of_good"), canonical(envelope.toCore()))
            assertEquals(envelope.messageId, Disposition.TAKE, verdict(envelope, aliceKey))
            assertEquals(envelope.messageId, Disposition.DROP_ACKED, verdict(envelope, aliceKey, fromHistory = false))
            assertEquals(envelope.messageId, Disposition.DROP_ACKED, verdict(envelope, malloryKey))
            assertEquals(envelope.messageId, Disposition.RETRY_LATER, verdict(envelope, null))
            // The broker's unsigned fields do not take part.
            assertEquals(Disposition.TAKE, verdict(envelope.copy(serverSequence = 4242, chatId = "we"), aliceKey))
        }
        val invalid = vectors.getJSONArray("invalid")
        assertEquals(5, invalid.length())
        for (index in 0 until invalid.length()) {
            val forged = invalid.getJSONObject(index)
            assertEquals(forged.getString("why"), Disposition.DROP_ACKED, verdict(remote(forged.getJSONObject("envelope")), aliceKey))
        }
    }

    /**
     * docs/protocol.md "Envelope v2": the v2 envelopes alice sealed verify on the v2 canon and are taken
     * (the ones that must not open are still hers: the core refuses to open them, which the JVM cannot
     * run — tao-core's tests do); a removed or unknown version, the v1 canon and mallory's key are
     * dropped; the stored v1 envelope of `message_key` is taken on the v1 canon.
     */
    @Test fun envelopeV2VerifiesByItsVersion() {
        val vectors = JSONObject(File("../../../Bot/tests/envelope_vectors.json").readText())
        val v2 = vectors.getJSONObject("envelope_v2")
        val aliceKey = vectors.getJSONObject("alice").getString("signing_public_key")
        fun verdict(json: JSONObject, fromHistory: Boolean = false) = TaoEnvelopeVerification.disposition(
            TaoEnvelopeVerification.check(remote(json), aliceKey, TaoKeyChains(), fromHistory = fromHistory, accountIdFor = ::jdkAccountId, verify = ::jdkVerify)
        )
        val cases = v2.getJSONArray("cases")
        assertEquals(v2.getString("canonical_of_first"), canonical(remote(cases.getJSONObject(0).getJSONObject("envelope")).toCore()))
        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            assertEquals("v2", remote(case.getJSONObject("envelope")).version)
            assertEquals(case.getString("name"), Disposition.TAKE, verdict(case.getJSONObject("envelope")))
        }
        val mustNotOpen = v2.getJSONArray("must_not_open")
        for (index in 0 until mustNotOpen.length()) {
            val bad = mustNotOpen.getJSONObject(index)
            assertEquals(bad.getString("why"), Disposition.TAKE, verdict(bad.getJSONObject("envelope")))
        }
        val invalid = v2.getJSONArray("invalid")
        assertEquals(6, invalid.length())
        for (index in 0 until invalid.length()) {
            val forged = invalid.getJSONObject(index)
            assertEquals(forged.getString("why"), Disposition.DROP_ACKED, verdict(forged.getJSONObject("envelope")))
        }
        val legacy = vectors.getJSONObject("message_key").getJSONObject("envelope")
        assertNull(remote(legacy).version)
        assertEquals(Disposition.TAKE, verdict(legacy, fromHistory = true))
        assertEquals(Disposition.DROP_ACKED, verdict(legacy))
    }

    private fun remote(json: JSONObject) = RemoteEnvelope(
        json.getString("message_id"), json.getString("sender_account_id"), json.getString("sender_device_id"),
        json.getString("recipient_account_id"), json.getLong("sent_at"), json.getString("nonce"),
        json.getString("ciphertext"), json.optString("envelope_signature", ""), serverSequence = null, delegatedBy = null,
        chatId = if (json.has("chat_id") && !json.isNull("chat_id")) json.getString("chat_id") else null,
        version = if (json.has("version") && !json.isNull("version")) json.getString("version") else null
    )

    /**
     * docs/protocol.md "Messages": the canon the signature is over, its first line naming the version;
     * v2 signs the chat (`chat-id:`, empty for a direct message), v1 has no such line.
     */
    private fun canonical(envelope: team.oranges.tao.core.MessageEnvelopeData) = (listOf(
        "tao-silence:message:${envelope.version ?: "v1"}", "message-id:${envelope.messageId}", "sender-account-id:${envelope.senderAccountId}",
        "sender-device-id:${envelope.senderDeviceId}", "recipient-account-id:${envelope.recipientAccountId}"
    ) + (if (envelope.version == null) emptyList() else listOf("chat-id:${envelope.chatId ?: ""}")) + listOf(
        "sent-at:${envelope.sentAt}", "nonce:${envelope.nonce}", "ciphertext:${envelope.ciphertext}"
    )).joinToString("\n")

    private fun base64Url(text: String): ByteArray = Base64.getUrlDecoder().decode(text.trimEnd('='))

    /** docs/protocol.md "Identity": base62 of SHA-256 of the 32-byte signing key. */
    private fun jdkAccountId(signingPublicKey: String): String? {
        val key = try { base64Url(signingPublicKey) } catch (_: IllegalArgumentException) { return null }
        if (key.size != 32) return null
        val alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
        var number = BigInteger(1, MessageDigest.getInstance("SHA-256").digest(key))
        if (number.signum() == 0) return "0"
        val out = StringBuilder()
        val base = BigInteger.valueOf(62)
        while (number.signum() > 0) {
            val (quotient, remainder) = number.divideAndRemainder(base)
            out.append(alphabet[remainder.toInt()])
            number = quotient
        }
        return out.reverse().toString()
    }

    private fun jdkVerify(envelope: team.oranges.tao.core.MessageEnvelopeData, signingPublicKey: String): Boolean {
        // As the core: an unknown version has no canon (docs/protocol.md "Envelope v2").
        if (envelope.version != null && envelope.version != "v2") return false
        val signature = try { base64Url(envelope.envelopeSignature) } catch (_: IllegalArgumentException) { return false }
        if (signature.isEmpty()) return false
        // The X.509 prefix of a raw Ed25519 public key (RFC 8410).
        val spki = byteArrayOf(0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00) + base64Url(signingPublicKey)
        val key = KeyFactory.getInstance("Ed25519").generatePublic(X509EncodedKeySpec(spki))
        return try {
            Signature.getInstance("Ed25519").run { initVerify(key); update(canonical(envelope).toByteArray()); verify(signature) }
        } catch (_: java.security.SignatureException) { false }
    }

    @Test fun theCoreGetsTheSignedFieldsOnly() {
        val core = envelope(version = null).toCore()
        assertNull(core.version)
        assertEquals("v2", envelope().toCore().version)
        // The chat goes too: v2 signs it.
        assertEquals("we", core.chatId)
        assertEquals("m1", core.messageId)
        assertEquals(alice, core.senderAccountId)
        assertEquals("alice-phone", core.senderDeviceId)
        assertEquals("bob-account", core.recipientAccountId)
        assertEquals(1_800_000_000_000L, core.sentAt)
        assertEquals("nonce", core.nonce)
        assertEquals("ciphertext", core.ciphertext)
        assertEquals("signature", core.envelopeSignature)
        assertNull(core.pushBehavior)
        assertNull(core.pushPreview)
        assertFalse(core.toString().contains("41"))
    }

    /** What `settle` makes of `outcomes` when every lookup comes to `lookup`, with the signers it asked about. */
    private fun settled(
        outcomes: List<Pair<RemoteEnvelope, Outcome>>, lookup: TaoEnvelopeVerification.Lookup, fromHistory: Boolean = false
    ): Pair<List<Outcome>, List<String>> {
        val asked = mutableListOf<String>()
        return kotlinx.coroutines.runBlocking {
            TaoEnvelopeVerification.settle(outcomes, "bob-account", fromHistory, lookUp = { asked += it; lookup }, recheck = { Outcome.Verified })
        } to asked
    }

    /** docs/client.md "Key rotation", Contacts: a failed check asks the broker about the signer, once for the page. */
    @Test fun aFailedCheckIsSettledByAskingAboutTheSignerOnce() {
        val failed = Outcome.Failed(TaoEnvelopeVerification.SIGNATURE_DOES_NOT_VERIFY)
        val page = listOf(envelope() to failed, envelope() to failed, envelope(sender = mallory) to Outcome.Verified)
        assertEquals(List(3) { Outcome.Verified } to listOf(alice), settled(page, TaoEnvelopeVerification.Lookup.ANSWERED))
        assertEquals(listOf(failed, failed, Outcome.Verified) to listOf(alice), settled(page, TaoEnvelopeVerification.Lookup.GONE))
        val (waiting, asked) = settled(page, TaoEnvelopeVerification.Lookup.UNREACHABLE)
        assertEquals(listOf(Outcome.UnknownKey, Outcome.UnknownKey, Outcome.Verified), waiting)
        assertEquals(listOf(alice), asked)
        assertEquals(Disposition.RETRY_LATER, TaoEnvelopeVerification.disposition(waiting.first()))
    }

    /** No newer key changes these, so nobody is asked. */
    @Test fun nobodyIsAskedAboutWhatANewerKeyCannotChange() {
        val failed = Outcome.Failed(TaoEnvelopeVerification.SIGNATURE_DOES_NOT_VERIFY)
        for (pair in listOf(
            envelope(sender = "bob-account") to failed,
            envelope() to Outcome.Failed(TaoEnvelopeVerification.RETIRED_WINDOW_CLOSED),
            envelope(version = null) to Outcome.Failed(TaoEnvelopeVerification.V1_NOT_FROM_HISTORY),
            envelope() to Outcome.UnknownKey,
        )) assertEquals(listOf(pair.second) to emptyList<String>(), settled(listOf(pair), TaoEnvelopeVerification.Lookup.ANSWERED))
    }
}
