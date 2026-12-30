package team.oranges.tao

import android.Manifest
import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.drawable.BitmapDrawable
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import java.io.ByteArrayOutputStream

/** docs/client.md "Notifications": a chat's notification as Android shows it — who wrote, with their faces, and what. */
@RunWith(AndroidJUnit4::class)
class TaoNotifierAndroidTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val manager = context.getSystemService(NotificationManager::class.java)
    private val notifier = TaoNotifier(TaoAccountScope.primary(context))

    private fun avatar(color: Int, width: Int = 512, height: Int = 512): TaoAttachment {
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888).apply { eraseColor(color) }
        val bytes = ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
        return TaoAttachment("image", "a.png", "image/png", TaoBlobCrypto.encode(bytes))
    }
    private val group = "grp_" + "a".repeat(22)
    private val anna = TaoContact("anna", "Anna", "", "", "person", avatar(Color.RED, height = 700))
    private val bob = TaoContact("bob", "Bob Dill", "", "", "person")
    private fun message(id: String, text: String, author: String? = null, chat: String = "anna") =
        TaoMessage(id, chat, text, 1_800_000_000_000L + id.hashCode() % 100, 1, false, "received", authorId = author)

    @Before fun setUp() {
        if (Build.VERSION.SDK_INT >= 33) InstrumentationRegistry.getInstrumentation().uiAutomation.grantRuntimePermission(context.packageName, Manifest.permission.POST_NOTIFICATIONS)
        TaoNotificationPrivacy.set(context, false)
        notifier.clearAll()
        gone()
        Thread.sleep(1_000) // Android sheds the updates of an app that posts more than five a second, which only a test does.
    }

    @After fun tearDown() { TaoNotificationPrivacy.set(context, false); notifier.clearAll() }

    /** The system posts and cancels in its own time. */
    private fun await(what: String, condition: () -> Boolean) {
        val end = System.currentTimeMillis() + 5_000
        while (!condition()) { assertTrue(what, System.currentTimeMillis() < end); Thread.sleep(50) }
    }
    private fun gone() = await("nothing is posted") { manager.activeNotifications.isEmpty() }
    /** Waits until the chat's notification says `texts`. */
    private fun shows(chat: String, vararg texts: String) = await("$chat says ${texts.toList()}") {
        posted(chat)?.let(NotificationCompat.MessagingStyle::extractMessagingStyleFromNotification)?.messages?.map { it.text.toString() } == texts.toList()
    }

    private fun posted(chat: String): Notification? = manager.activeNotifications.firstOrNull { it.tag == chat }?.notification
    private fun style(chat: String) = checkNotNull(NotificationCompat.MessagingStyle.extractMessagingStyleFromNotification(checkNotNull(posted(chat))))
    private fun large(chat: String): Bitmap = (checkNotNull(posted(chat)?.getLargeIcon()).loadDrawable(context) as BitmapDrawable).bitmap

    @Test fun aDirectChatShowsItsPersonAndTheirPicture() {
        notifier.show(TaoChatNotification(anna, listOf(message("1", "Hi"), message("2", "There?")), anna))
        shows("anna", "Hi", "There?")
        val style = style("anna")
        assertFalse(style.isGroupConversation)
        assertNull(style.conversationTitle)
        assertEquals(listOf("Anna", "Anna"), style.messages.map { it.person?.name.toString() })
        assertTrue(style.messages.all { it.person?.key == "anna" && it.person?.icon != null })
        val face = large("anna")
        assertEquals(Color.RED, face.getPixel(face.width / 2, face.height / 2))
        assertEquals("round, as in the app", 0, Color.alpha(face.getPixel(2, 2)))
        assertEquals(2, posted("anna")?.number)
    }

    /** What makes the shade show the face of a folded notification — and nothing of it on the launcher. */
    @Test fun aChatIsAConversationWhileItsNotificationIsUp() {
        if (Build.VERSION.SDK_INT < 30) return
        fun shortcuts(kind: Int) = ShortcutManagerCompat.getShortcuts(context, kind)
            .filterNot { it.id.startsWith(TaoShareTargets.PREFIX) }.map { it.shortLabel.toString() }
        notifier.show(TaoChatNotification(anna, listOf(message("1", "Hi")), anna))
        shows("anna", "Hi")
        assertEquals("anna", posted("anna")?.shortcutId)
        await("the launcher has none") { shortcuts(ShortcutManagerCompat.FLAG_MATCH_DYNAMIC).isEmpty() }
        assertEquals("the notification has its own", listOf("Anna"), shortcuts(ShortcutManagerCompat.FLAG_MATCH_CACHED))
        // The next message changes nothing of that.
        notifier.show(TaoChatNotification(anna, listOf(message("1", "Hi"), message("2", "There")), anna))
        shows("anna", "Hi", "There")
        await("the launcher has none") { shortcuts(ShortcutManagerCompat.FLAG_MATCH_DYNAMIC).isEmpty() }
        assertEquals(listOf("Anna"), shortcuts(ShortcutManagerCompat.FLAG_MATCH_CACHED))
        notifier.clear("anna")
        gone()
        await("nothing is left of it") { shortcuts(ShortcutManagerCompat.FLAG_MATCH_CACHED).isEmpty() }
    }

    @Test fun aGroupNamesEachAuthorAndIsTitledByTheGroup() {
        val trip = TaoGroups.contact(group, "Trip")
        notifier.show(TaoChatNotification(trip, listOf(message("1", "One", "anna", group), message("2", "Two", "bob", group)), bob, mapOf("anna" to anna, "bob" to bob)))
        shows(group, "One", "Two")
        val style = style(group)
        assertTrue(style.isGroupConversation)
        assertEquals("Trip", style.conversationTitle.toString())
        assertEquals(listOf("Anna" to "One", "Bob Dill" to "Two"), style.messages.map { it.person?.name.toString() to it.text.toString() })
        // The group's own face, not the author's: its gradient, and the white glyph on it.
        val face = large(group)
        assertTrue((0 until face.width).any { face.getPixel(it, face.height * 2 / 5) == Color.WHITE })
    }

    /** "Hide message text": who wrote, not what — and the lock screen's version says neither. */
    @Test fun hiddenTextStaysHiddenInEveryPartOfTheNotification() {
        TaoNotificationPrivacy.set(context, true)
        notifier.show(TaoChatNotification(anna, listOf(message("1", "Secret plan"), message("2", "Secret place")), anna))
        val hidden = context.getString(R.string.push_new_message)
        shows("anna", hidden, hidden)
        val notification = checkNotNull(posted("anna"))
        assertFalse(everything(notification).contains("Secret"))
        TaoNotificationPrivacy.set(context, false)
        notifier.show(TaoChatNotification(anna, listOf(message("1", "Secret plan")), anna))
        shows("anna", "Secret plan")
        val public = checkNotNull(posted("anna")).publicVersion
        assertEquals(Notification.VISIBILITY_PRIVATE, posted("anna")?.visibility)
        assertFalse(everything(public).run { contains("Secret") || contains("Anna") })
        assertNull(public.getLargeIcon())
    }

    private fun everything(notification: Notification): String {
        fun text(value: Any?): String = when (value) {
            is android.os.Bundle -> value.keySet().joinToString { "$it=${@Suppress("DEPRECATION") text(value.get(it))}" }
            is Array<*> -> value.joinToString(transform = ::text)
            is Iterable<*> -> value.joinToString(transform = ::text)
            else -> value.toString()
        }
        return text(notification.extras) + notification.tickerText
    }

    @Test fun aPushThatCouldNotBeReadShowsWhoSentItWhenKnown() {
        notifier.show(TaoPushMessage("anna", "m1"), "Anna", sender = anna)
        shows("anna", context.getString(R.string.push_new_message))
        assertEquals("Anna", style("anna").messages.single().person?.name.toString())
        assertEquals(Color.RED, large("anna").run { getPixel(width / 2, height / 2) })
        notifier.show(TaoPushMessage("stranger", "m2"), null)
        await("the stranger's") { posted("stranger") != null }
        assertNull(NotificationCompat.MessagingStyle.extractMessagingStyleFromNotification(checkNotNull(posted("stranger"))))
        assertEquals(context.getString(R.string.push_title), posted("stranger")?.extras?.getCharSequence(Notification.EXTRA_TITLE).toString())
        notifier.show(TaoPushMessage("anna", "m3", TaoWe.CHAT_ID), "Anna", sender = anna)
        shows(TaoWe.CHAT_ID, context.getString(R.string.push_new_message))
        assertEquals(TaoWe.NAME, style(TaoWe.CHAT_ID).conversationTitle.toString())
    }

    @Test fun whatIsDeletedOrReadElsewhereLeavesIt() {
        val run = listOf(message("1", "One"), message("2", "Two"))
        notifier.show(TaoChatNotification(anna, run, anna))
        shows("anna", "One", "Two")
        notifier.withdraw(TaoChatNotification(anna, run.drop(1), anna), setOf("another"))
        Thread.sleep(300)
        shows("anna", "One", "Two")
        notifier.withdraw(TaoChatNotification(anna, run.drop(1), anna), setOf("1"))
        shows("anna", "Two")
        notifier.narrow(TaoChatNotification(anna, emptyList(), anna))
        gone()
        // One the person dismissed stays dismissed.
        notifier.narrow(TaoChatNotification(anna, run, anna))
        Thread.sleep(300)
        assertNull(posted("anna"))
    }

    @Test fun aFaceIsTheAppsOwn() {
        fun corner(contact: TaoContact) = Color.alpha(TaoNotificationFace.of(context, contact, 100).getPixel(10, 10))
        assertEquals(0, corner(bob))
        assertEquals("a bot is a rounded square", 255, corner(bob.copy(kind = "bot")))
        // A picture that does not decode leaves the initials.
        assertNotNull(TaoNotificationFace.of(context, bob.copy(avatar = TaoAttachment("image", "a", "image/png", "AAAA")), 100))
        val wide = TaoNotificationFace.of(context, bob.copy(avatar = avatar(Color.BLUE, width = 40, height = 20)), 100)
        assertEquals(Color.BLUE, wide.getPixel(50, 1)); assertEquals(Color.BLUE, wide.getPixel(1, 50))
    }
}
