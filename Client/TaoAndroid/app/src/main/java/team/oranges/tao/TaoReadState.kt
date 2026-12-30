package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject

/**
 * One chat's row of the broker's read state (docs/protocol.md "Read State"): the account read it up
 * to `serverSequence`, and `unread` is the chat list's Mark as Unread. `chatId` is the contact's
 * account id, or `we` for We — the ids the chats here go by too.
 */
internal data class TaoReadRow(val chatId: String, val serverSequence: Long, val unread: Boolean, val revision: Long = 0) {
    companion object {
        /** A row as `GET /v1/read-state` lists it, or as `PUT …/read` answers; null when it names no chat. */
        fun fromJson(json: JSONObject): TaoReadRow? {
            val chatId = json.optString("peer_account_id").takeIf { it.isNotEmpty() && !json.isNull("peer_account_id") } ?: return null
            val sequence = if (json.isNull("server_sequence")) 0L else json.optLong("server_sequence").coerceAtLeast(0L)
            return TaoReadRow(chatId, sequence, json.optBoolean("unread"), json.optLong("revision"))
        }
    }
}

/** `GET /v1/read-state`: the account's revision and every row it has. */
internal data class TaoReadState(val revision: Long, val rows: List<TaoReadRow>) {
    companion object {
        fun fromJson(json: JSONObject): TaoReadState {
            val chats = json.optJSONArray("chats") ?: JSONArray()
            return TaoReadState(json.optLong("revision"), (0 until chats.length()).mapNotNull { chats.optJSONObject(it)?.let(TaoReadRow::fromJson) })
        }
    }
}

/**
 * What this device last heard of one chat's row: how far the account has read it, and whether it
 * is marked unread. Kept across launches, so the read position silences what arrives later.
 */
internal data class TaoReadMark(val serverSequence: Long, val unread: Boolean)

/**
 * A read this device still owes the broker: a position (`PUT …/read {"server_sequence": n}`), the
 * Mark as Unread (`{"unread": true}`), or both at once.
 */
internal data class TaoReadReport(val chatId: String, val serverSequence: Long?, val unread: Boolean) {
    fun body(): JSONObject = JSONObject().apply {
        serverSequence?.let { put("server_sequence", it) }
        if (unread) put("unread", true)
    }
}

/**
 * How far a chat has been read once this device has read all of it: the highest broker sequence
 * among its messages — roots and thread replies, the account's own too. Null when none has one.
 */
internal fun taoReadPosition(messages: List<TaoMessage>): Long? = messages.mapNotNull { it.serverSequence }.maxOrNull()

/**
 * How many of a chat's messages a read position leaves unread, by the usual rules: someone else's,
 * not `quiet`, roots and thread replies alike — and above the position. A message without a sequence
 * (an old one, or one still on its way) is never counted: a row cannot tell where it stands.
 */
internal fun taoUnreadAbove(messages: List<TaoMessage>, position: Long): Int =
    messages.count { message -> !message.outgoing && !message.quiet && message.serverSequence.let { it != null && it > position } }

/**
 * The unread count a row leaves a chat with: it only ever drops — to what the row leaves unread —
 * never rises, except that a chat marked unread keeps one at least.
 */
internal fun taoAppliedUnreadCount(current: Int, above: Int, markedUnread: Boolean): Int {
    val lowered = minOf(current, maxOf(above, 0))
    return if (markedUnread) maxOf(lowered, 1) else lowered
}

/**
 * Whether reading a chat up to `position` is news for the broker: past what it holds or is about to
 * get (`known`), or the chat is marked unread there, which any read clears.
 */
internal fun taoReadReportDue(position: Long?, known: Long?, markedUnread: Boolean): Boolean =
    markedUnread || (position != null && (known == null || position > known))

/**
 * A live message the account read on another device before it reached this one: its sequence is
 * at or below the chat's read position. It counts no unread and raises no notice here.
 */
internal fun taoReadElsewhere(message: TaoMessage, position: Long?): Boolean =
    position != null && message.serverSequence.let { it != null && it <= position }
