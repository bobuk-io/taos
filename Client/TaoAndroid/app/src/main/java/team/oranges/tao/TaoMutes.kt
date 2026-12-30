package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import java.time.Instant
import java.time.LocalTime
import java.time.ZoneId
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale

/** The broker keeps which chats an account muted, and says so (docs/protocol.md "Muted chats"). */
internal const val TAO_CHAT_MUTE = "chat-mute"
/** The broker takes `push_tag` and `accepts` with a push token (docs/protocol.md "Push tags and extra pushes"). */
internal const val TAO_PUSH_TAGS = "push-tags"
/** The extra pushes this app understands: a message in a muted chat, as a silent wake-up, and a ringing call ([TaoCallPush]). */
internal const val TAO_PUSH_ACCEPTS = "muted call"

/** One muted chat (docs/protocol.md "Muted chats"): until `untilMs`, an absolute time, or for good; `byAdmin`: the server admin set it. */
internal data class TaoMute(val untilMs: Long?, val byAdmin: Boolean = false) {
    val forever: Boolean get() = untilMs == null

    /** Whether it silences the chat at `now`, the broker's time ([TaoClock]): it ends by itself, and nothing says so. */
    fun inForce(now: Long): Boolean = untilMs == null || untilMs > now

    fun toJson(chatId: String): JSONObject = JSONObject().put("chat_id", chatId).put("forever", forever)
        .put("set_by", if (byAdmin) ADMIN else "account").apply { untilMs?.let { put("until_ms", it) } }

    companion object {
        private const val ADMIN = "admin"

        /** A mute of `GET /v1/mutes` with its chat; null for one with neither an end nor `forever`. */
        fun fromJson(json: JSONObject): Pair<String, TaoMute>? {
            val chat = json.optString("chat_id").takeIf { it.isNotEmpty() && !json.isNull("chat_id") } ?: return null
            val until = if (json.optBoolean("forever")) null else (json.optLong("until_ms").takeIf { it > 0 } ?: return null)
            return chat to TaoMute(until, json.optString("set_by") == ADMIN)
        }
    }
}

/** `PUT` or `DELETE /v1/chats/{chat_id}/mute`: the account's revision now, and the chat's mute, null once it has none. */
internal data class TaoMuteAnswer(val revision: Long, val mute: TaoMute?)

/**
 * The account's muted chats as the broker last gave them (docs/client.md "Muting a chat"), kept in the
 * store. `supported`: that broker lists `chat-mute`; a list kept from one that no longer does silences nothing.
 */
internal data class TaoMutes(val supported: Boolean = false, val revision: Long = 0, val byChat: Map<String, TaoMute> = emptyMap()) {
    /** The mutes in force at `now`, the broker's time. */
    fun inForce(now: Long): Map<String, TaoMute> = if (supported) byChat.filterValues { it.inForce(now) } else emptyMap()

    fun silences(chatId: String, now: Long): Boolean = supported && byChat[chatId]?.inForce(now) == true

    /** When the next mute ends by itself after `now`, for the timer that takes its bell away. */
    fun nextEnd(now: Long): Long? = inForce(now).values.mapNotNull { it.untilMs }.minOrNull()

    fun with(chatId: String, mute: TaoMute?): TaoMutes = copy(byChat = if (mute == null) byChat - chatId else byChat + (chatId to mute))

    fun toJson(): JSONObject = JSONObject().put("supported", supported).put("revision", revision)
        .put("mutes", JSONArray(byChat.map { (chat, mute) -> mute.toJson(chat) }))

    companion object {
        /** The store's copy, and the answer of `GET /v1/mutes`, which says nothing of `supported`: the broker that gives one does. */
        fun fromJson(json: JSONObject): TaoMutes {
            val rows = json.optJSONArray("mutes") ?: JSONArray()
            return TaoMutes(json.optBoolean("supported", true), json.optLong("revision"),
                (0 until rows.length()).mapNotNull { rows.optJSONObject(it)?.let(TaoMute::fromJson) }.toMap())
        }
    }
}

/** What Mute offers (docs/client.md "Muting a chat"). */
internal enum class TaoMuteChoice {
    HOUR, MORNING, FOREVER;

    /** The end of a mute chosen at `now`, the broker's time, in the phone's own zone; null for good. */
    fun until(now: Long, zone: ZoneId = ZoneId.systemDefault()): Long? = when (this) {
        HOUR -> now + 3_600_000L
        MORNING -> taoNextMorning(now, zone)
        FOREVER -> null
    }
}

/** The next 08:00 of `zone`'s calendar after `now`: by calendar parts, so a night when the clocks change still ends at 08:00. */
internal fun taoNextMorning(now: Long, zone: ZoneId): Long {
    val here = Instant.ofEpochMilli(now).atZone(zone)
    val today = ZonedDateTime.of(here.toLocalDate(), MORNING, zone)
    return (if (today.toInstant().toEpochMilli() > now) today else ZonedDateTime.of(here.toLocalDate().plusDays(1), MORNING, zone))
        .toInstant().toEpochMilli()
}

private val MORNING: LocalTime = LocalTime.of(8, 0)

/** A mute can be set on a contact's, a bot's, We's and a group's chat: not on Saved Messages or the Server feed. */
internal fun taoCanMute(contact: TaoContact): Boolean =
    contact.isBot || contact.kind == "person" || contact.kind == TaoWe.KIND || contact.kind == TaoGroups.KIND

/** Whether `mute_until` says a time alone: an end today, or tomorrow before noon. */
internal fun taoMuteEndIsNear(untilMs: Long, now: Long, zone: ZoneId): Boolean {
    val end = Instant.ofEpochMilli(untilMs).atZone(zone)
    val today = Instant.ofEpochMilli(now).atZone(zone).toLocalDate()
    return end.toLocalDate() == today || (end.toLocalDate() == today.plusDays(1) && end.hour < 12)
}

/** The end of a mute as the person reads it, in the phone's own zone as it is now: the time when it is near, else the date with it. */
internal fun taoMuteEndText(untilMs: Long, now: Long = System.currentTimeMillis(), zone: ZoneId = ZoneId.systemDefault(),
                            locale: Locale = Locale.getDefault(), clock: (Long) -> String = TaoTime::clock): String {
    if (taoMuteEndIsNear(untilMs, now, zone)) return clock(untilMs)
    val date = DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(locale).format(Instant.ofEpochMilli(untilMs).atZone(zone))
    return "$date, ${clock(untilMs)}"
}
