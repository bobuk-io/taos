package team.oranges.tao

import android.app.Activity
import android.app.Application
import android.app.NotificationManager
import android.content.Intent
import android.graphics.Bitmap
import android.os.Bundle
import android.view.WindowManager
import android.view.accessibility.AccessibilityNodeInfo
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import io.livekit.android.room.track.RemoteAudioTrack
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File
import java.net.HttpURLConnection
import java.net.URI

/**
 * The whole app in a call with a bot that talks: the Bot library's own `CallAgent` (tools/call_interop/agent_bot.py),
 * a real broker and a real livekit-server. The interruption is read by the bot's LiveKit SDK, not by Apple's or by
 * Android's: the harness looks for it in the bot's log too. Started by call_interop.py; skipped without it.
 */
class TaoCallAgentAppTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val app = ApplicationProvider.getApplicationContext<TaoApplication>()
    private val arguments = InstrumentationRegistry.getArguments()
    private val broker = arguments.getString("taoBroker").orEmpty()
    private val agentId = arguments.getString("taoAgent").orEmpty()
    private val repository get() = app.accounts.shown
    private val center get() = app.calls
    private val session get() = center.engine.sessions.value
    private val agent get() = session?.agent
    private val screens = File(app.getExternalFilesDir(null), "calls")
    private val rooms = TaoToneRooms()
    private val callbacks = object : Application.ActivityLifecycleCallbacks {
        override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = activity.window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        override fun onActivityStarted(activity: Activity) = Unit
        override fun onActivityResumed(activity: Activity) = Unit
        override fun onActivityPaused(activity: Activity) = Unit
        override fun onActivityStopped(activity: Activity) = Unit
        override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
        override fun onActivityDestroyed(activity: Activity) = Unit
    }

    @Before fun setup() {
        assumeTrue("only from call_interop.py, with a bot", broker.isNotEmpty() && agentId.isNotEmpty())
        center.rooms = rooms.also { it.start(TaoLiveKitRooms(app, center.scope) { TaoDrawnCamera() }, center.scope) }
        app.registerActivityLifecycleCallbacks(callbacks)
        screens.mkdirs()
        runBlocking {
            shell("svc power stayon true"); shell("input keyevent KEYCODE_WAKEUP"); shell("wm dismiss-keyguard")
            if (repository.state.value.serverUrl != broker || repository.state.value.accountId == null) {
                val identity = TaoIdentity.importRawJson(JSONObject().put("version", "v1")
                    .put("signing_private_key", TaoBlobCrypto.encode(TaoBlobCrypto.newKey())).put("encryption_private_key", TaoBlobCrypto.encode(TaoBlobCrypto.newKey())).toString())
                register(identity.registrationJson("Android"))
                repository.importAccount(identity.transferLink("other-device", "Other", broker, ""))
                identity.close()
            }
            // Its pages come after a transfer unless the first roster already has the bot, whichever is sooner.
            repository.finishOnboarding()
            app.startActivity(Intent(app, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            until("the app is in front") { center.isInFront && repository.state.value.supportsCalls }
            if (contact == null) assertNotNull(repository.addContact(agentId))
            until("the bot takes calls") { contact?.let(repository.state.value::canCall) == true }
        }
    }

    private val contact get() = repository.state.value.contacts.firstOrNull { it.accountId == agentId }

    @After fun teardown() {
        if (agentId.isEmpty()) return
        runBlocking { withContext(Dispatchers.Main) { center.engine.hangUp() }; until("the call screen is gone") { session == null } }
        app.unregisterActivityLifecycleCallbacks(callbacks)
    }

    private suspend fun register(body: String) = withContext(Dispatchers.IO) {
        val connection = URI.create("$broker/v1/accounts").toURL().openConnection() as HttpURLConnection
        connection.requestMethod = "POST"
        connection.doOutput = true
        connection.setRequestProperty("content-type", "application/json")
        connection.setRequestProperty("x-tao-admin-token", arguments.getString("taoAdminToken"))
        connection.outputStream.use { it.write(body.toByteArray()) }
        check(connection.responseCode < 300) { "${connection.responseCode}" }
    }

    private suspend fun shell(command: String) { instrumentation.uiAutomation.executeShellCommand(command).use { pipe ->
        android.os.ParcelFileDescriptor.AutoCloseInputStream(pipe).readBytes()
    }; delay(300) }

    private suspend fun until(what: String, seconds: Int = 25, condition: suspend () -> Boolean) {
        val deadline = System.currentTimeMillis() + seconds * 1000
        while (!condition()) {
            if (System.currentTimeMillis() > deadline) error("timed out: $what; $session agent $agent shown ${session?.shown?.map { it.tiles }} heard ${ear.level} ${ear.pitch}")
            delay(50)
        }
    }

    private suspend fun picture(name: String) {
        delay(900)
        instrumentation.uiAutomation.takeScreenshot()?.let { shot -> File(screens, "$name.png").outputStream().use { shot.compress(Bitmap.CompressFormat.PNG, 100, it) } }
    }

    private suspend fun mute(on: Boolean) = withContext(Dispatchers.Main) { center.engine.setMuted(on) }

    private val ear = TaoToneEar()
    private val heard = HashSet<RemoteAudioTrack>()
    private fun listen() = rooms.room!!.room.remoteParticipants.values.flatMap { it.trackPublications.values }.mapNotNull { it.track as? RemoteAudioTrack }
        .filter(heard::add).forEach { it.addSink(ear) }

    /** Presses what is on the screen, as a finger or TalkBack would. */
    private suspend fun press(what: String, matches: (AccessibilityNodeInfo) -> Boolean) {
        fun find(node: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
            if (node == null) return null
            if (matches(node)) return node
            for (index in 0 until node.childCount) find(node.getChild(index))?.let { return it }
            return null
        }
        until("on the screen: $what") {
            var node = find(instrumentation.uiAutomation.rootInActiveWindow)
            while (node != null && !node.isClickable) node = node.parent
            node?.performAction(AccessibilityNodeInfo.ACTION_CLICK) == true
        }
    }
    private fun says(text: String) = { node: AccessibilityNodeInfo -> node.text?.toString() == text || node.contentDescription?.toString() == text }

    @Test fun itShowsThingsIsInterruptedAndSumsTheCallUp() = runBlocking {
        withContext(Dispatchers.Main) { center.place(repository, agentId, video = true) }
        mute(true)
        until("it greets, and its first words are read") { session?.phase == TaoCallPhase.TALKING && agent?.state == TaoCallAgentState.SPEAKING && agent!!.saying != null }
        assertTrue("muted before the phone took the call, and still", session!!.isMuted)
        assertEquals("a bot has no video", TaoCallCameraState.OFF, session!!.camera)
        assertFalse(session!!.offersCamera)
        until("its voice") { listen(); ear.pitch in 505.0..545.0 && ear.level > 0.01 }
        // What is said over the greeting would be no turn.
        until("the greeting is over") { agent?.state == TaoCallAgentState.LISTENING }
        mute(false)
        // An emulator under load records and plays several times slower than it should.
        delay(3000)
        mute(true)
        until("it heard and speaks") { agent?.heard == "the weather" && agent?.state == TaoCallAgentState.SPEAKING && agent!!.saying != null }
        until("what it shows") { session!!.shown.size == 2 }
        assertFalse("the inbox came although TaoS itself is behind the call", repository.isInFront)
        val (photo, card) = session!!.shown
        assertEquals("route.png", photo.tiles.single().label)
        assertEquals(listOf("Forecast", "Tomorrow in Kyiv"), card.tiles.map { it.label })
        until("the sentence is heard") { listen(); ear.pitch in 640.0..680.0 && ear.level > 0.01 }
        picture("agent")
        assertEquals("on the call's screen it is read", 0, repository.state.value.chats.first { it.contact.accountId == agentId }.unread)
        assertTrue("and raises nothing", app.getSystemService(NotificationManager::class.java).activeNotifications.all { it.id == TaoCallNotifications.ID })

        // The bot reads the packet with LiveKit's Rust SDK. The microphone is muted: nobody spoke over it.
        val interrupt = app.getString(R.string.call_agent_interrupt)
        press("the avatar") { node -> node.actionList.any { it.label?.toString() == interrupt } }
        until("it was cut off", 5) { agent!!.wasInterrupted && agent!!.state == TaoCallAgentState.LISTENING }
        until("it is quiet", 5) { ear.reset(); delay(400); ear.level < 0.002 }
        picture("agent-interrupted")
        press("a button of the card", says("Remind me"))
        until("the button is spent, on the call's screen too") {
            repository.messagesNow(agentId, listOf(card.id)).single().buttonsUsed
        }

        // A tile's photo opens over the call, which goes on.
        press("the photo") { node -> node.actionList.any { it.label?.toString() == app.getString(R.string.image_open, "route.png") } }
        picture("agent-photo")
        press("closes it", says(app.getString(R.string.close)))
        assertEquals(TaoCallPhase.TALKING, session!!.phase)

        press("hang up", says(app.getString(R.string.call_hang_up)))
        until("it is over") { session == null }
        repository.openChat(agentId)
        until("the summary") { repository.state.value.openMessages.any { it.callSummary != null } }
        val summary = repository.state.value.openMessages.last { it.callSummary != null }
        assertEquals(listOf(photo.id, card.id), summary.callSummary!!.artifacts)
        assertTrue(summary.callSummary!!.durationMs!! > 1000)
        assertEquals(2, taoCallSummaryChips(summary.callSummary!!, repository.state.value.openMessages, "Photo").size)
        app.startActivity(Intent(app, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        picture("agent-summary")
        // The chat forgets the target as soon as it is there.
        val goesTo = async(Dispatchers.Default) { withTimeout(20_000) { repository.state.first { it.scrollTarget != null }.scrollTarget!!.messageId } }
        delay(200)
        press("a chip", says("route.png"))
        assertEquals("the chat goes to it", photo.id, goesTo.await())
        picture("agent-chip")
    }
}
