package team.oranges.tao

import org.json.JSONObject
import team.oranges.tao.core.EnvelopeKeyVerdict
import team.oranges.tao.core.MessageEnvelopeData
import team.oranges.tao.core.accountIdForSigningPublicKeyData
import team.oranges.tao.core.envelopeKeyVerdictData
import team.oranges.tao.core.verifyEnvelopeSignatureData

/**
 * docs/client.md "Message authenticity": who signed an envelope, whether the signature holds under
 * that account's key, and what the policy makes of the answer. The signature math is tao-core's
 * (the Python vectors run there and on the Mac); this is the verdict and the policy.
 */
internal object TaoEnvelopeVerification {
    enum class Policy { WARN, DROP }

    /**
     * Drop since 2026-11-10; warn was the first day. A failed envelope is acknowledged and dropped
     * (never shown, never stored); one whose signer's key nobody has waits in the inbox and is
     * skipped in history.
     */
    val policy: Policy = Policy.DROP

    sealed class Outcome {
        /** The envelope is its signer's. */
        object Verified : Outcome()
        /** Nobody's envelope: the key is not the signer's, or the signature does not hold under it. */
        data class Failed(val reason: String) : Outcome()
        /** The signer's key is not known here (yet): nothing could be checked. */
        object UnknownKey : Outcome()
    }

    enum class Disposition {
        /** Open and ingest it. */
        TAKE,
        /** Acknowledge it so the inbox moves on, and drop it. */
        DROP_ACKED,
        /** Leave it in the inbox for a poll that has the key. */
        RETRY_LATER
    }

    const val KEY_NAMES_ANOTHER_ACCOUNT = "the signing key is not the one the account id names"
    const val SIGNATURE_DOES_NOT_VERIFY = "the signature does not verify under the signer's key"
    /** docs/protocol.md "Retired keys": from the inbox, a retired key whose retirement this device learned of 7 days ago or more. */
    const val RETIRED_WINDOW_CLOSED = "a retired key, learned of more than 7 days ago"
    const val V1_NOT_FROM_HISTORY = "a v1 envelope is read from history only"
    const val V1_AFTER_FLAG_DAY = "a v1 envelope sent after the flag day (2026-11-11)"

    /** docs/protocol.md "Envelope v1, read only": 2026-11-11T00:00Z in Unix ms (tao-core's `ENVELOPE_V1_CUTOFF_MS`). */
    const val ENVELOPE_V1_CUTOFF_MS = 1_794_355_200_000L

    /**
     * Why a v1 envelope (no `version`) is not taken here, or null: it is read from history alone (a
     * history page, `history/around`, Saved Messages, a report, a bot's banner) and only with its signed
     * `sent_at` before the flag day; the inbox and the live socket never take one. v2 is not this rule's business.
     */
    fun v1Problem(envelope: RemoteEnvelope, fromHistory: Boolean): String? = when {
        envelope.version != null -> null
        !fromHistory -> V1_NOT_FROM_HISTORY
        taoTimestampMillis(envelope.sentAt) >= ENVELOPE_V1_CUTOFF_MS -> V1_AFTER_FLAG_DAY
        else -> null
    }

    /** The account whose key signed the envelope: the delegate of a delegated copy, else the sender. */
    fun signer(envelope: RemoteEnvelope): String = envelope.delegatedBy ?: envelope.senderAccountId

    fun disposition(outcome: Outcome, policy: Policy = this.policy): Disposition = when (outcome) {
        Outcome.Verified -> Disposition.TAKE
        is Outcome.Failed -> if (policy == Policy.DROP) Disposition.DROP_ACKED else Disposition.TAKE
        Outcome.UnknownKey -> if (policy == Policy.DROP) Disposition.RETRY_LATER else Disposition.TAKE
    }

    /**
     * The verdict on `envelope` under `signingPublicKey`, the key this device holds for its signer.
     * The key must name the signer's account id (the id is the hash of the key) before any
     * signature math; a null or empty key is no verdict at all. `fromHistory`: the envelope came
     * from a stored page (history, `history/around`, a report, a banner), not the inbox or the live
     * socket; before anything else, a v1 envelope fails where `v1Problem` says so. `nowMs`: the clock the retired-key
     * window is read with.
     */
    fun check(
        envelope: RemoteEnvelope,
        signingPublicKey: String?,
        /** The chains the account's sessions hold (docs/client.md "Key rotation"). */
        keyChains: TaoKeyChains,
        fromHistory: Boolean = false,
        nowMs: Long = System.currentTimeMillis(),
        accountIdFor: (String) -> String? = ::coreAccountId,
        verify: (MessageEnvelopeData, String) -> Boolean = ::coreVerify
    ): Outcome {
        v1Problem(envelope, fromHistory)?.let { return Outcome.Failed(it) }
        if (signingPublicKey.isNullOrEmpty()) return Outcome.UnknownKey
        // docs/client.md "Key rotation": a signer that reissued its keys is named by its chain, and a retired key
        // verifies only what was sent before it was retired.
        // docs/protocol.md "Retired keys": a retired key also needs the device to have learned of its retirement less than
        // 7 days ago — from the inbox; a stored page takes it by its sent_at.
        keyChains.chain(signer(envelope))?.let { (chainJson, keys) ->
            if (signingPublicKey !in keys) return Outcome.Failed(KEY_NAMES_ANOTHER_ACCOUNT)
            val verdict = try {
                envelopeKeyVerdictData(envelope.toCore(), signer(envelope), keys.last(), chainJson, fromHistory,
                    keyChains.learnedAt(signer(envelope), chainJson, nowMs), nowMs)
            } catch (_: Exception) { EnvelopeKeyVerdict.INVALID } catch (_: LinkageError) { EnvelopeKeyVerdict.INVALID }
            return outcome(verdict)
        }
        if (accountIdFor(signingPublicKey) != signer(envelope)) return Outcome.Failed(KEY_NAMES_ANOTHER_ACCOUNT)
        return if (verify(envelope.toCore(), signingPublicKey)) Outcome.Verified else Outcome.Failed(SIGNATURE_DOES_NOT_VERIFY)
    }

    /** What asking the broker about a signer again came to. */
    enum class Lookup {
        /** Its keys came, and its chain with them. */
        ANSWERED,
        /** The broker knows no such account. */
        GONE,
        /** No answer: nothing is known about the signer's keys yet. */
        UNREACHABLE
    }

    /**
     * `outcomes`, where every envelope that failed under the key held here is checked once more after asking the broker
     * about its signer, who may have reissued the keys since (docs/client.md "Key rotation", Contacts): one `lookUp` per
     * signer, whose answer is newer than the page the envelopes came in. No answer leaves the envelope unchecked, so the
     * inbox keeps it. Not for a v1 envelope out of place or a retired key past its window, which no newer key changes,
     * nor for the own account, whose new keys a `401 key_rotated` brings.
     */
    suspend fun settle(
        outcomes: List<Pair<RemoteEnvelope, Outcome>>,
        ownAccountId: String,
        fromHistory: Boolean,
        lookUp: suspend (signer: String) -> Lookup,
        recheck: suspend (RemoteEnvelope) -> Outcome
    ): List<Outcome> {
        val lookups = HashMap<String, Lookup>()
        return outcomes.map { (envelope, outcome) ->
            val signer = signer(envelope)
            if (outcome !is Outcome.Failed || outcome.reason == RETIRED_WINDOW_CLOSED || signer == ownAccountId ||
                v1Problem(envelope, fromHistory) != null) return@map outcome
            when (lookups[signer] ?: lookUp(signer).also { lookups[signer] = it }) {
                Lookup.ANSWERED -> recheck(envelope)
                Lookup.GONE -> outcome
                Lookup.UNREACHABLE -> Outcome.UnknownKey
            }
        }
    }

    /** What the core's verdict on a signer with a chain comes to (docs/protocol.md "Retired keys"). */
    fun outcome(verdict: EnvelopeKeyVerdict): Outcome = when (verdict) {
        EnvelopeKeyVerdict.CURRENT, EnvelopeKeyVerdict.RETIRED -> Outcome.Verified
        EnvelopeKeyVerdict.RETIRED_WINDOW_CLOSED -> Outcome.Failed(RETIRED_WINDOW_CLOSED)
        EnvelopeKeyVerdict.INVALID -> Outcome.Failed(SIGNATURE_DOES_NOT_VERIFY)
    }

    private fun coreAccountId(signingPublicKey: String): String? =
        try { accountIdForSigningPublicKeyData(signingPublicKey) } catch (_: Exception) { null }

    private fun coreVerify(envelope: MessageEnvelopeData, signingPublicKey: String): Boolean =
        try { verifyEnvelopeSignatureData(envelope, signingPublicKey) } catch (_: Exception) { false }

    /**
     * The signed fields as the core takes them, `version` and `chat_id` with them (docs/protocol.md
     * "Envelope v2": the core checks and opens by the version, and v2 signs the chat); the broker's
     * unsigned ones stay behind.
     */
    fun RemoteEnvelope.toCore() = MessageEnvelopeData(
        version, messageId, senderAccountId, senderDeviceId, recipientAccountId, sentAt, nonce, ciphertext, envelopeSignature,
        pushBehavior = null, pushPreview = null, chatId = chatId
    )
}

/**
 * An envelope as JSON (docs/protocol.md "Messages") as the core takes it, or null when a field it needs is missing: the
 * outbox's copies, read back to be checked and signed again (docs/client.md "Retired keys").
 */
internal fun taoEnvelopeData(json: JSONObject): MessageEnvelopeData? {
    fun text(key: String): String? = if (json.has(key) && !json.isNull(key)) json.optString(key).takeIf(String::isNotEmpty) else null
    return MessageEnvelopeData(
        version = text("version"),
        messageId = text("message_id") ?: return null,
        senderAccountId = text("sender_account_id") ?: return null,
        senderDeviceId = text("sender_device_id") ?: return null,
        recipientAccountId = text("recipient_account_id") ?: return null,
        sentAt = if (json.has("sent_at")) json.optLong("sent_at") else return null,
        nonce = text("nonce") ?: return null,
        ciphertext = text("ciphertext") ?: return null,
        envelopeSignature = text("envelope_signature") ?: return null,
        pushBehavior = text("push_behavior"),
        pushPreview = text("push_preview"),
        chatId = text("chat_id")
    )
}
