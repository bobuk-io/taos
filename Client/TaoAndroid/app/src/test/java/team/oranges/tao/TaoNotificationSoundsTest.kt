package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/**
 * docs/protocol.md "Notification sounds" and docs/client.md "Notifications" ("Who knocks how") on
 * Android: the catalog mirrors docs/notification-sounds.json and ships every file, and a chat's
 * notification goes to the channel of its sender's sound.
 */
class TaoNotificationSoundsTest {
    /** Unit tests run in the module's folder (`app`); the catalog is at the repository's root. */
    private val catalog = JSONObject(File("../../../docs/notification-sounds.json").readText())
    private val res = File("src/main/res")

    @Test fun theCatalogIsDocsNotificationSoundsJson() {
        val sounds = catalog.getJSONArray("sounds")
        val documented = (0 until sounds.length()).map { sounds.getJSONObject(it) }
        assertEquals(documented.map { it.getString("id") }, TaoNotificationSounds.all.map { it.id })
        assertEquals(documented.map { it.getString("for") == "bot" }, TaoNotificationSounds.all.map { it.forBots })
        assertEquals(catalog.getString("bot_default"), TaoNotificationSounds.BOT_DEFAULT)
        assertEquals(catalog.getJSONObject("circles").getString("member"), TaoNotificationSounds.FAMILY)
        assertEquals(catalog.getJSONObject("circles").getString("outer"), TaoNotificationSounds.FRIENDS)
    }

    @Test fun everySoundShipsItsFileAndNoOtherSoundIsLeft() {
        for (sound in TaoNotificationSounds.all) {
            val file = File(res, "raw/${TaoNotificationSounds.fileName(sound.id)}.wav")
            assertTrue("missing ${file.path}", file.isFile && file.length() > 0)
        }
        val shipped = File(res, "raw").listFiles().orEmpty().map { it.name }.filter { it.startsWith("tao_") && it != "tao_ringback.wav" /* a call's, TaoPhoneCalls */ }.toSet()
        assertEquals(TaoNotificationSounds.all.map { TaoNotificationSounds.fileName(it.id) + ".wav" }.toSet(), shipped)
    }

    /** Each channel is named after its sound, in English, Russian and Ukrainian as the catalog names it. */
    @Test fun everySoundIsNamedAsTheCatalogNamesIt() {
        val sounds = catalog.getJSONArray("sounds")
        for ((language, suffix) in listOf("en" to "", "ru" to "-ru", "uk" to "-uk")) {
            val root = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(File(res, "values$suffix/notifications.xml")).documentElement
            val strings = (0 until root.childNodes.length).mapNotNull { root.childNodes.item(it) as? Element }
                .associate { it.getAttribute("name") to it.textContent.replace("\\'", "'") }
            for (index in 0 until sounds.length()) {
                val sound = sounds.getJSONObject(index)
                val name = "notification_sound_" + sound.getString("id").replace('-', '_')
                assertEquals("$name in values$suffix", sound.getJSONObject("name").getString(language), strings[name])
            }
        }
    }

    @Test fun aSoundHasAChannelOfItsOwn() {
        assertEquals("messages_family", TaoNotificationSounds.of("family")?.channelId)
        assertEquals("messages_high-ladder", TaoNotificationSounds.of("high-ladder")?.channelId)
        assertEquals(TaoNotificationSounds.all.size, TaoNotificationSounds.all.map { it.channelId }.toSet().size)
        assertTrue(TaoNotificationSounds.all.none { it.channelId in TaoNotificationSounds.OLD_CHANNELS })
        assertEquals("tao_high_ladder", TaoNotificationSounds.fileName("high-ladder"))
    }

    @Test fun theContactsSoundComesFirstThenThePushsThenTheDefaultByKind() {
        fun channel(contact: String?, push: String?, bot: Boolean) = TaoNotificationSounds.channelFor(contact, push, bot)
        assertEquals("messages_ladder", channel("ladder", "swing", bot = true))
        assertEquals("messages_friends", channel("friends", "family", bot = false))
        // A sender the roster does not have a sound for yet: the push's.
        assertEquals("messages_swing", channel(null, "swing", bot = true))
        assertEquals("messages_friends", channel(null, "friends", bot = false))
        // Neither: rise for a bot, family for anybody else.
        assertEquals("messages_rise", channel(null, null, bot = true))
        assertEquals("messages_family", channel(null, null, bot = false))
        // An id this app does not ship counts as none — no channel is made for it.
        assertEquals("messages_swing", channel("trumpet", "swing", bot = true))
        assertEquals("messages_rise", channel("trumpet", "", bot = true))
        assertEquals("messages_family", channel("muyu", "trumpet", bot = false))
    }

    @Test fun onlyTheCatalogsIdsAreKept() {
        assertEquals("rise", TaoNotificationSounds.parse("rise"))
        assertEquals("e-g-e", TaoNotificationSounds.parse(" e-g-e "))
        assertNull(TaoNotificationSounds.parse("trumpet"))
        assertNull(TaoNotificationSounds.parse(""))
        assertNull(TaoNotificationSounds.parse(null))
    }

    /** docs/protocol.md "A message, FCM": the sender's sound rides along. */
    @Test fun aPushCarriesItsSendersSound() {
        val sender = "4f8RQxXyZabcdefghijkLMNOPqrstuvwxyz0123456"
        assertEquals("woodpecker", TaoPushMessage.from(mapOf("sender_account_id" to sender, "notification_sound" to "woodpecker"))?.notificationSound)
        assertNull(TaoPushMessage.from(mapOf("sender_account_id" to sender, "notification_sound" to "trumpet"))?.notificationSound)
        assertNull(TaoPushMessage.from(mapOf("sender_account_id" to sender))?.notificationSound)
    }

    /** `GET /v1/accounts/{id}` and every roster contact carry it. */
    @Test fun aRosterContactCarriesItsSound() {
        fun account(sound: Any?) = JSONObject().put("account_id", "b".repeat(40)).put("display_name", "Bot")
            .put("encryption_public_key", "enc").put("signing_public_key", "sign").put("kind", "bot")
            .apply { if (sound != null) put("notification_sound", sound) }
        assertEquals("ladder", TaoServerClient.remoteContact(account("ladder")).toContact().notificationSound)
        assertNull(TaoServerClient.remoteContact(account(null)).notificationSound)
        assertNull(TaoServerClient.remoteContact(account(JSONObject.NULL)).notificationSound)
        assertNull(TaoServerClient.remoteContact(account("trumpet")).notificationSound)
    }

    /** A roster refresh takes the broker's sound; a write that names none keeps the one known. */
    @Test fun theEngineKeepsTheSoundTheBrokerSaid() {
        val engine = TaoChatEngine("me").apply {
            load(contacts = listOf(TaoContact("bot", "Bot", "bot-key", "bot-sign", "bot")), messages = emptyList())
        }
        engine.applyRoster(listOf(TaoContact("bot", "Bot", "bot-key", "bot-sign", "bot", notificationSound = "swing")), emptySet())
        assertEquals("swing", engine.contact("bot")?.notificationSound)
        engine.upsertContact(TaoContact("bot", "Bot", "bot-key", "bot-sign", "bot"))
        assertEquals("swing", engine.contact("bot")?.notificationSound)
        engine.applyRoster(listOf(TaoContact("bot", "Bot", "bot-key", "bot-sign", "bot", notificationSound = "run")), emptySet())
        assertEquals("run", engine.contact("bot")?.notificationSound)
    }

    /** In We and groups the newest message's author knocks; in a direct chat, the contact. */
    @Test fun aSharedChatKnocksWithItsNewestAuthor() {
        val bot = TaoContact("bot", "Bot", "bot-key", "bot-sign", "bot", notificationSound = "swing")
        val anna = TaoContact("anna", "Anna", "anna-key", "anna-sign", "person", notificationSound = "friends")
        val engine = TaoChatEngine("me").apply { load(contacts = listOf(bot, anna, TaoWe.contact()), messages = emptyList()) }
        fun from(author: String?) = TaoMessage("m-$author", TaoWe.CHAT_ID, "Hi", 1_790_000_000_000, 1, false, "received", authorId = author)
        assertEquals(anna, engine.notificationSender(TaoWe.contact(), listOf(from("bot"), from("anna"))))
        assertNull(engine.notificationSender(TaoWe.contact(), listOf(from("stranger"))))
        assertEquals(bot, engine.notificationSender(bot, listOf(from(null))))
    }
}
