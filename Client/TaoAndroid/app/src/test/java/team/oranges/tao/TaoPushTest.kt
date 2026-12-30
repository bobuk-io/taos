package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TaoPushTest {
    private val sender = "4f8RQxXyZabcdefghijkLMNOPqrstuvwxyz0123456"

    /** docs/protocol.md "What a push carries": no text — a preview an older broker still sent is not read. */
    @Test fun aMessagePushNamesItsSenderAndMessageAndNoText() {
        assertEquals(TaoPushMessage(sender, "m1"),
            TaoPushMessage.from(mapOf("kind" to "message", "sender_account_id" to sender, "message_id" to "m1", "preview" to " See you at 6 ")))
        assertEquals(TaoPushMessage(sender, "m1", "we"),
            TaoPushMessage.from(mapOf("kind" to "message", "sender_account_id" to sender, "message_id" to "m1", "chat_id" to "we")))
        // A push without kind is a message.
        assertEquals(TaoPushMessage(sender, "m1"), TaoPushMessage.from(mapOf("sender_account_id" to sender, "message_id" to "m1")))
    }

    @Test fun otherPushesAreIgnored() {
        assertNull(TaoPushMessage.from(emptyMap()))
        assertNull(TaoPushMessage.from(mapOf("kind" to "wipe", "sender_account_id" to sender)))
        assertNull(TaoPushMessage.from(mapOf("kind" to "receipt", "sender_account_id" to sender)))
        assertNull(TaoPushMessage.from(mapOf("kind" to "message", "sender_account_id" to "")))
        assertNull(TaoPushMessage.from(mapOf("kind" to "message", "message_id" to "m1")))
    }

    @Test fun theTokenGoesOnlyToABrokerThatSendsFcm() {
        val wanted = TaoPushRegistration("https://taos.example", "account", "device", "token")
        assertFalse(taoPushRegistrationDue(advertised = false, wanted, last = null, confirm = true))
        assertTrue(taoPushRegistrationDue(advertised = true, wanted, last = null, confirm = false))
    }

    @Test fun theTokenGoesAgainWhenAnythingInItChanged() {
        val last = TaoPushRegistration("https://taos.example", "account", "device", "token")
        assertFalse(taoPushRegistrationDue(true, last.copy(), last, confirm = false))
        for (wanted in listOf(last.copy(token = "new"), last.copy(accountId = "other"), last.copy(deviceId = "reinstalled"),
            last.copy(serverUrl = "https://other.example"), last.copy(accepts = "muted"), last.copy(pushTag = "tag"))) {
            assertTrue(wanted.toString(), taoPushRegistrationDue(true, wanted, last, confirm = false))
        }
    }

    /** What a build before `accepts` kept has four fields: it reads as nothing registered, so the token goes again. */
    @Test fun aRegistrationIsKeptWithWhatItAccepts() {
        val kept = TaoPushRegistration("https://taos.example", "account", "device", "token", "muted", "tag")
        assertEquals(kept, TaoPushRegistration.decode(kept.encode()))
        assertEquals(kept.copy(accepts = "", pushTag = ""), TaoPushRegistration.decode(kept.copy(accepts = "", pushTag = "").encode()))
        assertNull(TaoPushRegistration.decode("https://taos.example\naccount\ndevice\ntoken"))
        assertNull(TaoPushRegistration.decode(null))
    }

    /** docs/protocol.md "What a push carries": a muted chat's push names the chat, and that it is muted. */
    @Test fun aMutedPushIsAWakeUpOnly() {
        val push = TaoPushMessage.from(mapOf("kind" to "message", "sender_account_id" to sender, "message_id" to "m1", "muted" to "true"))!!
        assertTrue(push.muted)
        assertEquals(sender, push.chat)
        assertFalse(TaoPushMessage.from(mapOf("sender_account_id" to sender))!!.muted)
        assertEquals("we", TaoPushMessage(sender, chatId = "we").chat)
        assertEquals("grp_" + "a".repeat(22), TaoPushMessage(sender, chatId = "grp_" + "a".repeat(22)).chat)
        assertEquals("not a chat id this app knows", sender, TaoPushMessage(sender, chatId = "elsewhere").chat)
    }

    @Test fun anUnchangedTokenIsConfirmedOnceASession() {
        val last = TaoPushRegistration("https://taos.example", "account", "device", "token")
        assertTrue(taoPushRegistrationDue(true, last, last, confirm = true))
    }

    @Test fun aBuildWithoutAFirebaseAppHasNoPush() {
        val app = TaoFirebaseApp("tao-example", "1:123:android:abc", "AIzaExample-not-a-real-key", "123")
        assertTrue(app.configured)
        assertFalse(TaoFirebaseApp("", "", "", "").configured)
        assertFalse(app.copy(apiKey = "").configured)
        assertFalse(app.copy(senderId = " ").configured)
    }

    @Test fun aNotificationOpensAtTheFirstUnreadMessageAThreadReplyAmongThem() {
        fun message(id: String, outgoing: Boolean = false, root: String? = null, quiet: Boolean = false) =
            TaoMessage(id, sender, id, 1, null, outgoing, if (outgoing) "sent" else "received", threadRootId = root, quiet = quiet)
        val chat = listOf(message("old"), message("mine", outgoing = true), message("root"), message("reply", root = "root"), message("note", quiet = true))
        // The reply counts as unread like any message: the run ends with it, so the tap opens its thread.
        assertEquals(listOf("reply"), taoNotificationRun(chat, 1).map { it.messageId })
        assertEquals(listOf("root", "reply"), taoNotificationRun(chat, 2).map { it.messageId })
        assertEquals(listOf("old", "root", "reply"), taoNotificationRun(chat, 9).map { it.messageId })
    }
}
