package team.oranges.tao

import android.Manifest
import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.app.RemoteInput
import androidx.core.app.NotificationCompat
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import team.oranges.tao.core.TaoIdentity

/**
 * docs/client.md "Muting a chat" and "Acting on a notification": whole passes of the inbox against a server
 * of the account's, with the notifications Android shows for them and what their actions do.
 */
class TaoMuteAndActionsAndroidTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val manager = context.getSystemService(NotificationManager::class.java)
    private fun identity(seed: Int): TaoIdentity = TaoIdentity.importRawJson(JSONObject().put("version", "v1")
        .put("signing_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + it).toByte() }))
        .put("encryption_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + 40 + it).toByte() })).toString())
    private val own = identity(1)
    private val anna = identity(7)
    private val annaId = anna.publicIdentity().accountId
    private val me = own.publicIdentity().accountId
    private val server = TaoFakeAccountServer(own, listOf("Anna" to anna))
    private val actions = TaoNotificationActionStore(TaoAccountScope.primary(context))

    private fun clean() {
        TaoNotifier(TaoAccountScope.primary(context)).clearAll()
        actions.all().forEach(actions::done)
        TaoIdentityStore(TaoAccountScope.primary(context)).removeIdentity()
        context.getDatabasePath("tao.db").parentFile!!.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
    }

    @Before fun setUp() {
        if (Build.VERSION.SDK_INT >= 33) InstrumentationRegistry.getInstrumentation().uiAutomation.grantRuntimePermission(context.packageName, Manifest.permission.POST_NOTIFICATIONS)
        clean()
        taoQuietApplication(context)
        await("nothing is posted") { manager.activeNotifications.isEmpty() }
        TaoIdentityStore(TaoAccountScope.primary(context)).run { saveServerUrl(server.url); saveIdentity(own) }
    }

    @After fun tearDown() { server.close(); clean(); TaoAccountScope.primary(context).memory.clock.adopt(System.currentTimeMillis() / 1000); own.close(); anna.close() }

    private fun await(what: String, condition: () -> Boolean) {
        val end = System.currentTimeMillis() + 15_000
        while (!condition()) { assertTrue(what, System.currentTimeMillis() < end); Thread.sleep(50) }
    }

    private fun open() = TaoRepository(TaoAccountScope.primary(context)).also { runBlocking { it.initialize() } }
    private fun posted(id: Int = 1): Notification? = manager.activeNotifications.firstOrNull { it.tag == annaId && it.id == id }?.notification
    private fun says(vararg texts: String) = await("the notification says ${texts.toList()}") {
        posted()?.let(NotificationCompat.MessagingStyle::extractMessagingStyleFromNotification)?.messages?.map { it.text.toString() } == texts.toList()
    }
    private fun TaoRepository.unread() = state.value.chats.first { it.contact.accountId == annaId }.unread
    private fun reply(text: String, lockDue: Boolean = false, id: String = "11111111-2222-3333-4444-555555555555") =
        TaoNotificationAction(id, TaoNotificationAction.Kind.REPLY, me, annaId, text, lockDue = lockDue, at = System.currentTimeMillis())

    /** Muted on another device: the list is read before the message that came with it is announced. */
    @Test fun theFirstMessageAfterAMuteElsewhereIsSilentAndCounts() = runBlocking<Unit> {
        val repository = open()
        assertTrue(repository.syncInBackground())
        assertTrue(repository.state.value.supportsChatMute)
        server.arrives(anna, "One")
        assertTrue(repository.syncInBackground())
        says("One")

        server.mute(annaId, TaoMute(server.now + 3_600_000, byAdmin = true))
        server.arrives(anna, "Two")
        assertTrue(repository.syncInBackground())
        assertEquals(2, repository.unread())
        assertTrue(repository.state.value.muted.getValue(annaId).byAdmin)
        Thread.sleep(500)
        says("One") // What was up stays; nothing is added.

        // The mute ends: nothing is said of what came meanwhile, and the next one knocks.
        server.mute(annaId, null)
        server.arrives(anna, "Three")
        assertTrue(repository.syncInBackground())
        assertTrue(repository.state.value.muted.isEmpty())
        says("One", "Two", "Three")
    }

    /** The end is the server's time: a phone ten minutes behind it ends the mute with the server, not ten minutes late. */
    @Test fun aMuteEndsByTheServersClock() = runBlocking<Unit> {
        server.clockAheadSeconds = 600
        val repository = open()
        assertTrue(repository.syncInBackground())
        server.mute(annaId, TaoMute(System.currentTimeMillis() + 300_000))
        server.arrives(anna, "Over there it has ended")
        assertTrue(repository.syncInBackground())
        assertTrue(repository.state.value.muted.isEmpty())
        says("Over there it has ended")
    }

    @Test fun aMuteIsKeptAcrossALaunchAndTakenBackWhenTheServerRefuses() = runBlocking<Unit> {
        val repository = open()
        assertTrue(repository.syncInBackground())
        repository.setMute(annaId, TaoMuteChoice.FOREVER)
        assertEquals("""{"forever":true}""", String(server.requests("PUT", "/v1/chats/$annaId/mute").single().body))
        assertEquals(mapOf(annaId to TaoMute(null)), repository.state.value.muted)
        val again = open()
        assertEquals("before any network", mapOf(annaId to TaoMute(null)), again.state.value.muted)
        server.instead = { if (it.path.endsWith("/mute")) TaoFakeBroker.Answer(503, "{}") else null }
        again.setMute(annaId, null)
        assertEquals(mapOf(annaId to TaoMute(null)), again.state.value.muted)
        server.instead = { null }
        again.setMute(annaId, null)
        assertTrue(again.state.value.muted.isEmpty())
    }

    @Test fun aServerWithoutMutesIsNeverAskedAndShowsNoActions() = runBlocking<Unit> {
        server.capabilities = listOf("read-state")
        val repository = open()
        server.arrives(anna, "Hi")
        assertTrue(repository.syncInBackground())
        says("Hi")
        assertNull(posted()!!.actions)
        repository.setMute(annaId, TaoMuteChoice.HOUR)
        assertTrue(server.broker.requests.none { it.path.contains("mute") })
        assertFalse(repository.state.value.supportsChatMute)
    }

    /** Kept, done, kept again — as when the process died before it could forget it: the person's words go once. */
    @Test fun aReplyDoneTwiceGoesOnce() = runBlocking<Unit> {
        val first = open()
        server.arrives(anna, "Coming?")
        assertTrue(first.syncInBackground())
        says("Coming?")
        val action = reply("On my way")
        actions.keep(action)
        assertTrue(open().performNotificationActions())
        assertEquals(1, server.sent().size)
        assertTrue(actions.isEmpty())
        actions.keep(action)
        val later = open()
        assertTrue(later.performNotificationActions())
        assertTrue(later.syncInBackground())
        assertEquals(1, server.sent().size)
        await("the notification goes") { posted() == null }
        assertEquals(0, later.unread())
        assertNull(posted(TaoNotifier.ReplyNotice.NOT_SENT.id))
    }

    /** Queued by a process that died before the server took it: the next one sends that very message. */
    @Test fun aReplyQueuedWithoutANetworkGoesOnceLater() = runBlocking<Unit> {
        val first = open()
        server.arrives(anna, "Coming?")
        assertTrue(first.syncInBackground())
        server.instead = { TaoFakeBroker.Answer(503, "{}") }
        actions.keep(reply("On my way"))
        assertTrue(first.performNotificationActions())
        await("it says the reply has not gone") { posted(TaoNotifier.ReplyNotice.NOT_SENT.id) != null }
        server.instead = { null }
        assertTrue(server.sent().isEmpty())
        // That process is gone: two at once would each send, and one would still take the reply for waiting.
        first.shutDown()
        actions.keep(reply("On my way"))
        assertTrue(open().performNotificationActions())
        assertEquals(1, server.sent().size)
        await("nor does it say so any more") { posted(TaoNotifier.ReplyNotice.NOT_SENT.id) == null }
    }

    @Test fun behindTheLockAReplyWaitsInTheDraftAndNothingIsRead() = runBlocking<Unit> {
        val repository = open()
        server.arrives(anna, "Coming?")
        assertTrue(repository.syncInBackground())
        repository.updateComposer(annaId, null) { it.copy(text = "Well,") }
        actions.keep(reply("yes", lockDue = true))
        actions.keep(TaoNotificationAction("read", TaoNotificationAction.Kind.READ, me, annaId, lockDue = true, at = System.currentTimeMillis()))
        assertTrue(repository.performNotificationActions())
        assertEquals("Well,\nyes", repository.composer(annaId).text)
        assertEquals("kept, sealed", "Well,\nyes", open().composer(annaId).text)
        assertTrue(server.sent().isEmpty())
        assertTrue(server.requests("PUT", "/v1/chats/$annaId/read").isEmpty())
        assertEquals(1, repository.unread())
        await("it asks for the unlock") { posted(TaoNotifier.ReplyNotice.UNLOCK.id) != null }
        says("Coming?")
    }

    /** The inbox is asked first, and what came after the one message the person saw stays unread. */
    @Test fun markAsReadGoesNoFurtherThanTheMessageShown() = runBlocking<Unit> {
        val first = open()
        val shown = server.arrives(anna, "One")
        assertTrue(first.syncInBackground())
        says("One")
        server.arrives(anna, "Two")
        actions.keep(TaoNotificationAction("read", TaoNotificationAction.Kind.READ, me, annaId, only = TaoMessageRef(shown, null), at = System.currentTimeMillis()))
        val later = open()
        assertTrue(later.performNotificationActions())
        assertEquals(1, later.unread())
        assertEquals(101L, JSONObject(String(server.requests("PUT", "/v1/chats/$annaId/read").last().body)).getLong("server_sequence"))
        says("Two")
    }

    /** The broker could not be told: the action stays, and the next try tells it the same place. */
    @Test fun aReadIsOwedUntilTheServerKnows() = runBlocking<Unit> {
        val repository = open()
        server.arrives(anna, "One")
        assertTrue(repository.syncInBackground())
        actions.keep(TaoNotificationAction("read", TaoNotificationAction.Kind.READ, me, annaId, at = System.currentTimeMillis()))
        server.instead = { TaoFakeBroker.Answer(503, "{}") }
        assertFalse(repository.performNotificationActions())
        assertEquals(0, repository.unread())
        assertEquals(101L, actions.all().single().readUpTo)
        server.instead = { null }
        assertTrue(open().performNotificationActions())
        assertEquals(101L, JSONObject(String(server.requests("PUT", "/v1/chats/$annaId/read").last().body)).getLong("server_sequence"))
        assertTrue(actions.isEmpty())
    }

    @Test fun nothingIsDoneInAnotherAccountsName() = runBlocking<Unit> {
        val repository = open()
        assertTrue(repository.syncInBackground())
        actions.keep(reply("Hi").copy(accountId = "someone-else"))
        assertTrue(repository.performNotificationActions())
        assertTrue(actions.isEmpty())
        assertTrue(server.sent().isEmpty())
    }

    /** The job may be done before the receiver is: nothing is posted once it has the action, or what it took away would come back. */
    @Test fun theNotificationIsPutBackBeforeTheReplyIsHandedOver() = runBlocking<Unit> {
        val repository = open()
        server.arrives(anna, "Coming?")
        assertTrue(repository.syncInBackground())
        says("Coming?")
        fun postedAt() = manager.activeNotifications.single { it.tag == annaId }.postTime
        val before = postedAt()
        var handedOver = false
        TaoNotificationActionReceiver().handle(context, reply("On my way"), TaoAccountScope.PRIMARY) {
            assertTrue("the system's spinner is over", postedAt() > before)
            assertEquals("kept", listOf("On my way"), actions.all().map { it.text })
            runBlocking { assertTrue(repository.performNotificationActions()) }
            handedOver = true
        }
        assertTrue(handedOver)
        assertEquals(1, server.sent().size)
        Thread.sleep(500)
        assertNull(posted())
        assertTrue(actions.isEmpty())
    }

    /** The whole way: the system's reply to the posted notification, the receiver, the job, the message. */
    @Test fun aReplyTypedInTheNotificationIsSentByTheSystemsJob() = runBlocking<Unit> {
        val repository = (context as TaoApplication).accounts.shown
        repository.initialize()
        if (repository.state.value.serverUrl != server.url) repository.importAccount(own.transferLink("other-device", "Other", server.url, ""))
        assertEquals(me, repository.state.value.accountId)
        server.arrives(anna, "Coming?")
        assertTrue(repository.syncInBackground())
        says("Coming?")
        val (reply, read) = posted()!!.actions.toList()
        assertEquals(Notification.Action.SEMANTIC_ACTION_REPLY, reply.semanticAction)
        assertEquals(Notification.Action.SEMANTIC_ACTION_MARK_AS_READ, read.semanticAction)
        if (Build.VERSION.SDK_INT >= 31) {
            assertTrue(reply.isAuthenticationRequired && read.isAuthenticationRequired)
            assertTrue(!reply.actionIntent.isImmutable && read.actionIntent.isImmutable)
        }
        assertEquals(listOf(TaoNotificationAction.REPLY_KEY), reply.remoteInputs.map { it.resultKey })
        val typed = Intent().also { RemoteInput.addResultsToIntent(reply.remoteInputs, it, Bundle().apply { putCharSequence(TaoNotificationAction.REPLY_KEY, " On my way ") }) }
        reply.actionIntent.send(context, 0, typed)
        await("the reply is sent") { server.sent().size == 1 }
        await("the notification goes") { posted() == null }
        assertNotNull(repository.state.value.chats.first { it.contact.accountId == annaId }.lastMessage?.takeIf { it.outgoing && it.text == "On my way" })
        await("nothing is left to do") { actions.isEmpty() }
    }
}
