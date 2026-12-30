package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject

/**
 * docs/protocol.md "The chat's revision in a payload": when a group or We payload without
 * `chat_revision` stops counting — 2026-12-28T00:00:00Z, the shared core's `CHAT_REVISION_REQUIRED_FROM_MS`
 * (a Rust constant the bindings do not carry).
 */
internal const val TAO_CHAT_REVISION_REQUIRED_FROM_MS = 1_798_416_000_000L

/**
 * A group or We copy whose `chat_revision` names a revision this device has not applied yet: kept
 * aside, acknowledged and unseen, and judged again whenever the groups or We change, for at most
 * [TaoSharedHold.KEPT_FOR_MS]. `live`: it came from the inbox rather than from history.
 */
internal data class TaoHeldCopy(
    val chatId: String,
    val envelope: RemoteEnvelope,
    val plaintext: String,
    val heldAt: Long,
    val live: Boolean,
    /** A `tao-silence-message`, rather than a reaction, an edit or a tombstone: only a message draws a line. */
    val isMessage: Boolean
) {
    val messageId: String get() = envelope.messageId

    fun toJson(): JSONObject = JSONObject().put("chat_id", chatId).put("envelope", envelopeJson(envelope)).put("plaintext", plaintext)
        .put("held_at", heldAt).put("live", live).put("message", isMessage)

    companion object {
        fun fromJson(json: JSONObject): TaoHeldCopy? = runCatching {
            TaoHeldCopy(json.getString("chat_id"), envelope(json.getJSONObject("envelope")), json.getString("plaintext"),
                json.getLong("held_at"), json.optBoolean("live"), json.optBoolean("message"))
        }.getOrNull()

        private fun envelopeJson(envelope: RemoteEnvelope): JSONObject = JSONObject()
            .put("message_id", envelope.messageId).put("sender_account_id", envelope.senderAccountId)
            .put("sender_device_id", envelope.senderDeviceId).put("recipient_account_id", envelope.recipientAccountId)
            .put("sent_at", envelope.sentAt).put("nonce", envelope.nonce).put("ciphertext", envelope.ciphertext)
            .put("envelope_signature", envelope.envelopeSignature).put("server_sequence", envelope.serverSequence ?: JSONObject.NULL)
            .put("delegated_by", envelope.delegatedBy ?: JSONObject.NULL).put("chat_id", envelope.chatId ?: JSONObject.NULL)
            .put("version", envelope.version ?: JSONObject.NULL)

        private fun JSONObject.text(key: String): String? = if (isNull(key)) null else optString(key)

        private fun envelope(json: JSONObject) = RemoteEnvelope(
            json.getString("message_id"), json.getString("sender_account_id"), json.getString("sender_device_id"),
            json.getString("recipient_account_id"), json.getLong("sent_at"), json.getString("nonce"), json.getString("ciphertext"),
            json.getString("envelope_signature"), if (json.isNull("server_sequence")) null else json.getLong("server_sequence"),
            json.text("delegated_by"), json.text("chat_id"), json.text("version")
        )
    }
}

/**
 * A line a group or We draws for a copy it did not show: its author was no longer in the chat, its
 * TaoS sends no `chat_revision`, or the member list it named never came. One per copy (`id`, its
 * transport id), drawn before the first message stored after it, never unread, never notified.
 */
internal data class TaoSharedNotice(val id: String, val chatId: String, val kind: Kind, val authorAccountId: String, val afterSequence: Long,
                                     /** The copy's signed `sent_at`, in milliseconds: the day the line falls on. */
                                     val at: Long) {
    enum class Kind { REMOVED, OUTDATED, EXPIRED }

    fun toJson(): JSONObject = JSONObject().put("id", id).put("chat_id", chatId).put("kind", kind.name.lowercase())
        .put("author_account_id", authorAccountId).put("after_sequence", afterSequence).put("at", at)

    companion object {
        fun fromJson(json: JSONObject): TaoSharedNotice? = runCatching {
            TaoSharedNotice(json.getString("id"), json.getString("chat_id"), Kind.valueOf(json.getString("kind").uppercase()),
                json.getString("author_account_id"), json.getLong("after_sequence"), json.optLong("at"))
        }.getOrNull()
    }
}

/** The copies held aside and the lines noted for copies not shown, across the account's groups and We; persisted with them. */
internal data class TaoSharedHold(val held: List<TaoHeldCopy> = emptyList(), val notices: List<TaoSharedNotice> = emptyList()) {
    /** With `copy` held, once per transport id; past [MAX_HELD] the oldest go. */
    fun holding(copy: TaoHeldCopy): TaoSharedHold {
        if (held.any { it.messageId == copy.messageId }) return this
        return copy(held = (held + copy).takeLast(MAX_HELD))
    }

    /** With a line for a copy not shown, once per transport id; past [MAX_NOTICES] in its chat the earliest go. */
    fun noting(notice: TaoSharedNotice): TaoSharedHold {
        if (notices.any { it.id == notice.id }) return this
        val next = notices + notice
        val inChat = next.filter { it.chatId == notice.chatId }
        if (inChat.size <= MAX_NOTICES) return copy(notices = next)
        val dropped = inChat.sortedBy { it.afterSequence }.take(inChat.size - MAX_NOTICES).mapTo(HashSet()) { it.id }
        return copy(notices = next.filterNot { it.chatId == notice.chatId && it.id in dropped })
    }

    /**
     * The lines of `chatId` as system lines: one per copy not shown, and — while a message of the chat
     * is held — one where the first of them sits. `name` names an author.
     */
    fun events(chatId: String, name: (String) -> String): List<TaoGroupEvent> {
        val we = chatId == TaoWe.CHAT_ID
        val lines = notices.filter { it.chatId == chatId }.map { notice ->
            val kind = when (notice.kind) {
                TaoSharedNotice.Kind.REMOVED -> if (we) TaoGroupEvent.Kind.MESSAGE_REMOVED_FROM_WE else TaoGroupEvent.Kind.MESSAGE_REMOVED_FROM_GROUP
                TaoSharedNotice.Kind.OUTDATED -> TaoGroupEvent.Kind.MESSAGE_OUTDATED
                TaoSharedNotice.Kind.EXPIRED -> TaoGroupEvent.Kind.MESSAGE_EXPIRED
            }
            TaoGroupEvent(notice.afterSequence, notice.at, kind, listOf(name(notice.authorAccountId)).takeIf { notice.kind != TaoSharedNotice.Kind.EXPIRED }.orEmpty(),
                title = notice.id)
        }
        val waiting = held.firstOrNull { it.chatId == chatId && it.isMessage }?.let {
            TaoGroupEvent(afterSequence(it.envelope.serverSequence), taoTimestampMillis(it.envelope.sentAt), TaoGroupEvent.Kind.MESSAGE_WAITING, title = chatId)
        }
        return lines + listOfNotNull(waiting)
    }

    fun toJson(): JSONObject = JSONObject().put("held", JSONArray(held.map { it.toJson() })).put("notices", JSONArray(notices.map { it.toJson() }))

    companion object {
        /** A held copy whose revision never came is dropped after a week. */
        const val KEPT_FOR_MS = 7L * 24 * 60 * 60 * 1000
        /** At most this many copies are held, the oldest dropped first. */
        const val MAX_HELD = 200
        /** At most this many lines per chat, the latest kept. */
        const val MAX_NOTICES = 100

        /** A line's place for a copy stored at `sequence`: right before it; at the end without one. */
        fun afterSequence(sequence: Long?): Long = sequence?.let { it - 1 } ?: (Long.MAX_VALUE - 1)

        fun fromJson(json: JSONObject?): TaoSharedHold {
            json ?: return TaoSharedHold()
            val held = json.optJSONArray("held") ?: JSONArray()
            val notices = json.optJSONArray("notices") ?: JSONArray()
            return TaoSharedHold((0 until held.length()).mapNotNull { held.optJSONObject(it)?.let(TaoHeldCopy::fromJson) },
                (0 until notices.length()).mapNotNull { notices.optJSONObject(it)?.let(TaoSharedNotice::fromJson) })
        }
    }
}
