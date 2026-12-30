package team.oranges.tao

import androidx.annotation.RawRes
import androidx.annotation.StringRes

/**
 * TaoS's notification sounds (docs/protocol.md "Notification sounds"): the catalog of
 * `docs/notification-sounds.json`, mirrored here — each sound's id, whether it is a person's or a
 * bot's, its name (strings `notification_sound_*`) and its file, `res/raw/tao_<id with "-" as "_">.wav`.
 * Each sound has a notification channel of its own, `messages_<id>` (docs/client.md "Notifications").
 */
internal object TaoNotificationSounds {
    data class Sound(val id: String, val forBots: Boolean, @StringRes val name: Int, @RawRes val file: Int) {
        val channelId: String get() = CHANNEL_PREFIX + id
    }

    /** A person of the server, a `member` (circles of docs/protocol.md "Account circles"). */
    const val FAMILY = "family"
    /** An `outer` account. */
    const val FRIENDS = "friends"
    /** A bot that chose no sound. */
    const val BOT_DEFAULT = "rise"

    const val CHANNEL_PREFIX = "messages_"

    /** The channels from before a sound per sender: the system sound's, then the one wooden fish's. */
    val OLD_CHANNELS = listOf("messages", "messages_muyu")

    val all: List<Sound> = listOf(
        Sound("family", false, R.string.notification_sound_family, R.raw.tao_family),
        Sound("friends", false, R.string.notification_sound_friends, R.raw.tao_friends),
        Sound("rise", true, R.string.notification_sound_rise, R.raw.tao_rise),
        Sound("ladder", true, R.string.notification_sound_ladder, R.raw.tao_ladder),
        Sound("high-ladder", true, R.string.notification_sound_high_ladder, R.raw.tao_high_ladder),
        Sound("repeat-step", true, R.string.notification_sound_repeat_step, R.raw.tao_repeat_step),
        Sound("question", true, R.string.notification_sound_question, R.raw.tao_question),
        Sound("swing", true, R.string.notification_sound_swing, R.raw.tao_swing),
        Sound("long-short", true, R.string.notification_sound_long_short, R.raw.tao_long_short),
        Sound("short-long", true, R.string.notification_sound_short_long, R.raw.tao_short_long),
        Sound("low-fish", true, R.string.notification_sound_low_fish, R.raw.tao_low_fish),
        Sound("run", true, R.string.notification_sound_run, R.raw.tao_run),
        Sound("down-to-d", true, R.string.notification_sound_down_to_d, R.raw.tao_down_to_d),
        Sound("fifth-up", true, R.string.notification_sound_fifth_up, R.raw.tao_fifth_up),
        Sound("woodpecker", true, R.string.notification_sound_woodpecker, R.raw.tao_woodpecker),
        Sound("grace-up", true, R.string.notification_sound_grace_up, R.raw.tao_grace_up),
        Sound("two-tones", true, R.string.notification_sound_two_tones, R.raw.tao_two_tones),
        Sound("e-g-e", true, R.string.notification_sound_e_g_e, R.raw.tao_e_g_e)
    )

    private val byId = all.associateBy { it.id }

    /** The catalog's sound [id], or null for one this app does not ship (a newer broker's, a typo). */
    fun of(id: String?): Sound? = id?.let(byId::get)

    /** The `res/raw` name of a sound's file. */
    fun fileName(id: String): String = "tao_" + id.replace('-', '_')

    /**
     * The sound a chat's notification knocks with: the sender's as the roster or `GET /v1/accounts` said
     * ([contactSound]), else as the push said ([pushSound]), else `rise` for a bot and `family` for
     * anybody else. A sound not in the catalog counts as none.
     */
    fun choose(contactSound: String?, pushSound: String?, isBot: Boolean): Sound =
        of(contactSound) ?: of(pushSound) ?: byId.getValue(if (isBot) BOT_DEFAULT else FAMILY)

    /** The channel id of [choose]. */
    fun channelFor(contactSound: String?, pushSound: String?, isBot: Boolean): String = choose(contactSound, pushSound, isBot).channelId

    /**
     * What came in a roster contact, an account or a push: kept as sent when it is one of the catalog's
     * ids, else dropped (null) — an unknown id falls back as if none was sent.
     */
    fun parse(value: String?): String? = value?.trim()?.takeIf { byId.containsKey(it) }
}
