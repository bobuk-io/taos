package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.abs
import kotlin.math.roundToLong

/**
 * One line of the Server feed (docs/client.md "System messages"): what the server itself said, with
 * its `id`, or a line this client wrote itself (`id` null: never sent, synced or unread). It is
 * neither sealed nor signed — the broker says it about itself — and carries no one's words but the
 * admin's announcement.
 */
internal data class TaoSystemMessage(
    val id: Long?,
    val code: String,
    val severity: String,
    val params: Map<String, String>,
    /** English, the parameters filled in: what is shown for a `code` this client does not know. */
    val text: String,
    val createdAtMs: Long
) {
    val local: Boolean get() = id == null
    val security: Boolean get() = severity == TaoSystemMessages.SECURITY
    /** The chat a `chat.muted` or `chat.unmuted` is about: a tap on the line opens it. */
    val mutedChatId: String? get() = if (code == "chat.muted" || code == "chat.unmuted") params["chat_id"]?.takeIf(String::isNotBlank) else null
    /** Its key in the store and the feed: the server's id, or the local line's code and time. */
    val key: String get() = id?.toString() ?: "local:$code:$createdAtMs"

    fun toJson(): JSONObject = JSONObject().apply {
        put("id", id ?: JSONObject.NULL)
        put("code", code).put("severity", severity).put("text", text).put("created_at_ms", createdAtMs)
        put("params", JSONObject().apply { params.forEach { (name, value) -> put(name, value) } })
    }

    companion object {
        /** A message of `GET /v1/system-messages`, or one the store kept; null for one without a code or a time. */
        fun fromJson(json: JSONObject): TaoSystemMessage? {
            val code = json.optString("code").takeIf(String::isNotBlank) ?: return null
            val at = json.optLong("created_at_ms").takeIf { it > 0 } ?: return null
            val params = json.optJSONObject("params") ?: JSONObject()
            return TaoSystemMessage(
                id = if (json.isNull("id")) null else json.optLong("id").takeIf { it > 0 },
                code = code,
                severity = json.optString("severity").ifBlank { TaoSystemMessages.INFO },
                // Numbers (`count`) and strings alike, as words fill them in.
                params = params.keys().asSequence().filter { !params.isNull(it) }.associateWith { params.optString(it) },
                text = json.optString("text"),
                createdAtMs = at
            )
        }
    }
}

/** One `GET /v1/system-messages` answer: its messages oldest first, whether more follow, and the account's read mark. */
internal data class TaoSystemPage(val messages: List<TaoSystemMessage>, val hasMore: Boolean, val readUpToId: Long) {
    companion object {
        fun fromJson(json: JSONObject): TaoSystemPage {
            val rows = json.optJSONArray("messages") ?: JSONArray()
            val messages = (0 until rows.length()).mapNotNull { index -> rows.optJSONObject(index)?.let(TaoSystemMessage::fromJson) }
                .filter { it.id != null }
            return TaoSystemPage(messages, json.optBoolean("has_more", false), json.optLong("read_up_to_id", 0L).coerceAtLeast(0L))
        }
    }
}

/** The Server feed as the chat list and its screen show it: its title, its lines oldest first, and how many are unread. */
internal data class TaoSystemFeed(val title: String, val messages: List<TaoSystemMessage>, val unread: Int) {
    val last: TaoSystemMessage? get() = messages.lastOrNull()
}

internal object TaoSystemMessages {
    /** docs/protocol.md "System messages": the broker keeps them and says so. */
    const val CAPABILITY = "system-messages"
    /** The feed's id where a chat's would be: its notification's tag, and what a tap on it opens. */
    const val FEED_ID = "taos-system"
    const val SECURITY = "security"
    const val INFO = "info"
    /** The client's own line while the device's clock is off (docs/client.md "System messages", "The clock"). */
    const val CLOCK_SKEW = "clock.skew"
    /** A page of `GET /v1/system-messages`; the broker allows 200 at most. */
    const val PAGE = 100
    /** The server keeps an account's 200 newest; so does this device. */
    const val KEPT = 200
    /** A clock line at most once a day. */
    const val CLOCK_LINE_INTERVAL_MS = 24L * 60 * 60 * 1000
    /** Someone registered with an invitation (docs/protocol.md "The invitation's creator"). */
    const val ACCOUNT_JOINED = "account.joined"

    /**
     * Whether news in `messages` asks for a roster pull at once (docs/client.md "Registration by
     * invitation"): someone joined — with `contact_added` they are this account's contact already. A
     * pull is idempotent, so the flag is not needed to decide.
     */
    fun asksForRosterPull(messages: List<TaoSystemMessage>): Boolean = messages.any { it.code == ACCOUNT_JOINED }

    /** The newest server message's id, the cursor of the next read; 0 with none. */
    fun newestId(messages: List<TaoSystemMessage>): Long = messages.maxOfOrNull { it.id ?: 0L } ?: 0L

    /** Server messages above the read mark; local lines are never unread. */
    fun unread(messages: List<TaoSystemMessage>, readUpToId: Long): Int = messages.count { (it.id ?: 0L) > readUpToId }

    /**
     * `incoming` added to `kept`, each line once, oldest first (by time, then id); of the server's
     * only the [KEPT] newest stay, and local lines as many.
     */
    fun merge(kept: List<TaoSystemMessage>, incoming: List<TaoSystemMessage>): List<TaoSystemMessage> {
        val byKey = LinkedHashMap<String, TaoSystemMessage>()
        (kept + incoming).forEach { byKey[it.key] = it }
        val (server, local) = byKey.values.partition { it.id != null }
        val keptServer = server.sortedBy { it.id }.takeLast(KEPT)
        return (keptServer + local.sortedBy { it.createdAtMs }.takeLast(KEPT))
            .sortedWith(compareBy<TaoSystemMessage> { it.createdAtMs }.thenBy { it.id ?: Long.MAX_VALUE })
    }

    /** Whether the clock line is due: the clock is off by [TaoClock.TELL_SECONDS] or more, and the last such line is a day old (or none). */
    fun clockLineDue(offsetSeconds: Long, messages: List<TaoSystemMessage>, now: Long): Boolean {
        if (abs(offsetSeconds) < TaoClock.TELL_SECONDS) return false
        val last = messages.filter { it.local && it.code == CLOCK_SKEW }.maxOfOrNull { it.createdAtMs } ?: return true
        return now - last >= CLOCK_LINE_INTERVAL_MS || now < last
    }

    /** The local line for a clock off by `offsetSeconds`, in whole minutes, made at `now`. */
    fun clockLine(offsetSeconds: Long, now: Long): TaoSystemMessage {
        val minutes = (abs(offsetSeconds) / 60.0).roundToLong().coerceAtLeast(1)
        return TaoSystemMessage(null, CLOCK_SKEW, SECURITY, mapOf("minutes" to minutes.toString()),
            "This device's clock is off by $minutes minutes. TaoS corrected for it; set the time in the system settings.", now)
    }
}

/**
 * The words of a line in the device's language (docs/client.md "System messages", the table): by
 * `code` and `params`; `label` falls back to `device_id`; `by` is `account` or `admin`. A `code`
 * this client does not know, or one without what its words need, shows `text`; so does
 * `announcement`. `chatName`: this device's name for a chat's id, null when it has none; `endText`:
 * a mute's end as the person reads it. `string` is `getString(id, arguments)`.
 */
internal fun taoSystemWords(message: TaoSystemMessage, chatName: (String) -> String?, endText: (Long) -> String, string: (Int, List<String>) -> String): String {
    val params = message.params
    fun param(name: String) = params[name]?.trim()?.takeIf(String::isNotEmpty)
    val device = param("label") ?: param("device_id")
    val chat = message.mutedChatId?.let { id -> chatName(id) ?: param("name") ?: id.take(6) }
    val words = when (message.code) {
        "device.added" -> device?.let { string(R.string.system_device_added, listOf(it)) }
        "keys.rotated" -> device?.let { string(R.string.system_keys_rotated, listOf(it)) }
        "device.wiped" -> device?.let {
            when (param("by")) {
                "admin" -> string(R.string.system_device_wiped_admin, listOf(it))
                "account" -> string(R.string.system_device_wiped_account, listOf(it))
                else -> null
            }
        }
        "device.signed_out" -> device?.let { string(R.string.system_device_signed_out, listOf(it)) }
        "device.removed" -> device?.let { string(R.string.system_device_removed, listOf(it)) }
        "devices.forgotten" -> param("devices")?.let { string(R.string.system_devices_forgotten, listOf(it)) }
        "device.app_lock_off" -> device?.let { string(R.string.system_app_lock_off, listOf(it)) }
        "device.app_lock_on" -> device?.let { string(R.string.system_app_lock_on, listOf(it)) }
        "account.joined" -> (param("display_name") ?: param("account_id"))?.let { string(R.string.system_account_joined, listOf(it)) }
        "admin_token.failures" -> param("count")?.let { string(R.string.system_admin_token_failures, listOf(it)) }
        TaoSystemMessages.CLOCK_SKEW -> param("minutes")?.let { string(R.string.system_clock_skew, listOf(it)) }
        // docs/client.md "Muting a chat": the server admin muted a chat of this account, or ended a mute.
        "chat.muted" -> chat?.let { name ->
            val until = param("until_ms")?.toLongOrNull()
            when {
                until != null -> string(R.string.system_chat_muted_until, listOf(name, endText(until)))
                param("forever") == "true" -> string(R.string.system_chat_muted, listOf(name))
                else -> null
            }
        }
        "chat.unmuted" -> chat?.let { string(R.string.system_chat_unmuted, listOf(it)) }
        else -> null
    }
    return words ?: message.text
}

/**
 * Where the Server feed's row goes among the chat list's `rows` (docs/client.md "System messages"):
 * after the pinned chats, by its last line's time `lastAt` like any chat — before the first row
 * whose last message is older, or that has none.
 */
internal fun taoSystemFeedPosition(rows: List<TaoChatSummary>, lastAt: Long): Int {
    val index = rows.indexOfFirst { row ->
        !row.pinned && (row.lastMessage?.let { taoTimestampMillis(it.sentAt) < lastAt } ?: true)
    }
    return if (index < 0) rows.size else index
}

/**
 * A push of `kind` `system` (docs/protocol.md "What a push carries"): only `security` messages have
 * one, with the message's id and code and no parameters; the device reads the message to word it.
 */
internal data class TaoSystemPush(val systemId: Long, val code: String?) {
    companion object {
        fun from(data: Map<String, String>): TaoSystemPush? {
            if (data["kind"] != "system") return null
            val id = data["system_id"]?.trim()?.toLongOrNull()?.takeIf { it > 0 } ?: return null
            return TaoSystemPush(id, data["code"]?.takeIf(String::isNotBlank))
        }
    }
}
