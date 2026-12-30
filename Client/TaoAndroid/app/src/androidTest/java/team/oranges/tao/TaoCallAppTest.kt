package team.oranges.tao

import android.app.Activity
import android.app.Application
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.graphics.Bitmap
import android.media.AudioManager
import android.os.Bundle
import android.view.WindowManager
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import io.livekit.android.room.ReconnectType
import io.livekit.android.room.Room
import io.livekit.android.room.track.RemoteAudioTrack
import io.livekit.android.room.track.Track
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File
import java.net.HttpURLConnection
import java.net.URI

/**
 * The whole app in calls with the Apple clients' own engine: its repository, engine, notification, service and call
 * screen, on a real broker and a real livekit-server. Only the microphone's sound and the camera's picture are made
 * up. Started by tools/call_interop/call_interop.py; skipped without it.
 */
class TaoCallAppTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val app = ApplicationProvider.getApplicationContext<TaoApplication>()
    private val arguments = InstrumentationRegistry.getArguments()
    private val broker = arguments.getString("taoBroker").orEmpty()
    private val repository get() = app.accounts.shown
    private val center get() = app.calls
    private val session get() = center.engine.sessions.value
    private lateinit var apple: JSONObject
    private val screens = File(app.getExternalFilesDir(null), "calls")

    @Volatile private var callScreen: Activity? = null
    private val callbacks = object : Application.ActivityLifecycleCallbacks {
        override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = activity.window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        override fun onActivityStarted(activity: Activity) { if (activity is TaoCallActivity) callScreen = activity }
        override fun onActivityResumed(activity: Activity) = Unit
        override fun onActivityPaused(activity: Activity) = Unit
        override fun onActivityStopped(activity: Activity) = Unit
        override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
        override fun onActivityDestroyed(activity: Activity) = Unit
    }

    @Before fun setup() {
        assumeTrue("only from call_interop.py", arguments.getString("taoControl") != null)
        center.rooms = rooms.also { it.start(TaoLiveKitRooms(app, center.scope) { camera }, center.scope) }
        app.registerActivityLifecycleCallbacks(callbacks)
        screens.mkdirs()
        runBlocking {
            // A dark screen or the swipe lock stops the app, and a stopped app neither polls nor holds the live socket.
            shell("svc power stayon true"); shell("locksettings set-disabled true"); shell("input keyevent KEYCODE_WAKEUP"); shell("wm dismiss-keyguard")
            repeat(5) {
                // Android 9 keeps a lock screen that a PIN left behind until the screen has been off once.
                if (!app.getSystemService(android.app.KeyguardManager::class.java).isKeyguardLocked) return@repeat
                shell("input keyevent KEYCODE_SLEEP"); delay(1500); shell("input keyevent KEYCODE_WAKEUP"); delay(1000); shell("wm dismiss-keyguard"); delay(500)
            }
            apple = apple("state")
            if (repository.state.value.serverUrl != broker || repository.state.value.accountId == null) {
                val identity = TaoIdentity.importRawJson(JSONObject().put("version", "v1")
                    .put("signing_private_key", TaoBlobCrypto.encode(TaoBlobCrypto.newKey())).put("encryption_private_key", TaoBlobCrypto.encode(TaoBlobCrypto.newKey())).toString())
                http("$broker/v1/accounts", identity.registrationJson("Android"), mapOf("x-tao-admin-token" to arguments.getString("taoAdminToken")!!))
                repository.importAccount(identity.transferLink("other-device", "Other", broker, ""))
                identity.close()
            }
            launchApp()
            until("the app is in front") { center.isInFront }
            val own = repository.state.value.accountId!!
            val keys = repository.state.value.contacts.first { it.accountId == own }
            until("the broker says it has calls") { repository.state.value.run { supportsCalls && supportsCallVideo } }
            apple("meet", "account_id" to own, "encryption_public_key" to keys.encryptionPublicKey, "signing_public_key" to keys.signingPublicKey)
            if (repository.state.value.contacts.none { it.accountId == apple.getString("account_id") }) assertNotNull(repository.addContact(apple.getString("account_id")))
            until("Apple is a contact") { contact != null && repository.state.value.canVideoCall(contact!!) }
        }
    }

    private val contact get() = repository.state.value.contacts.firstOrNull { it.accountId == apple.getString("account_id") }

    @After fun teardown() = runBlocking {
        if (arguments.getString("taoControl") == null) return@runBlocking
        withContext(Dispatchers.Main) { center.engine.hangUp() }
        apple("hangup"); apple("old", "on" to false)
        until("the call screen is gone") { session == null }
        app.unregisterActivityLifecycleCallbacks(callbacks)
    }

    // Tools

    private suspend fun http(url: String, body: String, headers: Map<String, String> = emptyMap()): String = withContext(Dispatchers.IO) {
        val connection = URI.create(url).toURL().openConnection() as HttpURLConnection
        connection.requestMethod = "POST"
        connection.doOutput = true
        connection.setRequestProperty("content-type", "application/json")
        headers.forEach(connection::setRequestProperty)
        connection.outputStream.use { it.write(body.toByteArray()) }
        val status = connection.responseCode
        val answer = (if (status < 400) connection.inputStream else connection.errorStream)?.use { it.readBytes().decodeToString() }.orEmpty()
        check(status < 300) { "$url: $status $answer" }
        answer
    }

    private suspend fun apple(command: String, vararg values: Pair<String, Any>): JSONObject =
        JSONObject(http(arguments.getString("taoControl")!!, JSONObject(mapOf("do" to command) + values).toString()))

    private suspend fun until(what: String, seconds: Int = 20, condition: suspend () -> Boolean) {
        val deadline = System.currentTimeMillis() + seconds * 1000
        while (!condition()) {
            if (System.currentTimeMillis() > deadline) error("timed out: $what; here $session camera ${session?.camera} peer ${session?.peerCamera} heard ${ear.level} ${ear.pitch} of ${heard.size} tracks ${room?.tracks}; apple ${apple("state")}")
            delay(50)
        }
    }

    private fun launchApp() = app.startActivity(Intent(app, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    private suspend fun picture(name: String) {
        delay(900)
        instrumentation.uiAutomation.takeScreenshot()?.let { shot -> File(screens, "$name.png").outputStream().use { shot.compress(Bitmap.CompressFormat.PNG, 100, it) } }
    }

    private val notification: Notification? get() = app.getSystemService(NotificationManager::class.java).activeNotifications.firstOrNull { it.id == TaoCallNotifications.ID }?.notification
    private val audio get() = app.getSystemService(AudioManager::class.java)
    private suspend fun <T> onMain(work: suspend () -> T): T = withContext(Dispatchers.Main) { work() }

    private val heard = HashSet<RemoteAudioTrack>()
    private val ear = TaoToneEar()
    private fun listen() = room!!.room.remoteParticipants.values.flatMap { it.trackPublications.values }.mapNotNull { it.track as? RemoteAudioTrack }
        .filter(heard::add).forEach { it.addSink(ear) }

    private suspend fun bothHear() {
        until("the call talks") { session?.phase == TaoCallPhase.TALKING && session?.peerMicrophone == TaoCallMicrophone.ON }
        ear.reset()
        until("Apple's 440 Hz here") { listen(); ear.pitch in 420.0..460.0 && ear.level > 0.02 }
        until("880 Hz at Apple") { apple("state").let { it.getDouble("pitch") in 850.0..910.0 && it.getDouble("level") > 0.005 } }
    }

    /** Nothing of the call is left on this phone. */
    private suspend fun everythingIsReleased() {
        until("the call is over") { session?.phase.let { it == null || it == TaoCallPhase.ENDED } }
        until("the service and its notification are gone", 5) { center.phone.service == null && notification == null }
        until("the camera is closed", 3) { !camera.isRunning }
        until("the sound is given back", 5) { audio.mode == AudioManager.MODE_NORMAL }
        until("the screen is gone", 6) { session == null }
    }

    private suspend fun lines(): List<String> { repository.openChat(apple.getString("account_id")); return repository.state.value.openMessages.filter { it.call != null }.map { it.text } }

    private val opened = camera.opens.get()

    // Tests

    @Test fun aVoiceCallFromAppleRingsIsTakenBecomesVideoAndEnds() = runBlocking {
        val before = lines().size
        apple("call")
        until("it rings") { session?.phase == TaoCallPhase.RINGING }
        until("its notification rings") { notification?.channelId == TaoCallNotifications.RINGING }
        notification!!.let {
            assertTrue("it rings on", it.flags and Notification.FLAG_INSISTENT != 0)
            assertNotNull(it.fullScreenIntent)
            assertEquals("the lock screen's version names nobody", app.getString(R.string.call_incoming), it.publicVersion.extras.getString(Notification.EXTRA_TITLE))
        }
        picture("ringing")
        // Answer in the notification.
        @Suppress("DEPRECATION")
        (notification!!.extras.getParcelable<PendingIntent>("android.answerIntent"))!!.send()
        bothHear()
        until("the running call's notification") { notification?.channelId == TaoCallNotifications.ONGOING }
        assertEquals("a voice call opens no camera", 0, camera.opens.get() - opened)
        assertEquals(TaoCallCameraState.OFF, session!!.camera)
        picture("voice")

        // Apple turns its camera on; this side's stays off until its own button.
        apple("camera", "on" to true)
        until("its picture") { session?.peerPicture?.size?.value != null }
        assertEquals(TaoCallVideoNotice.PEER_STARTED, session!!.videoNotice)
        assertEquals(0, camera.opens.get() - opened)
        picture("peer-video")
        onMain { center.engine.setCameraOn(true) }
        until("this side's picture at Apple") { apple("state").let { it.getString("peer_camera") == "on" && it.getInt("frames") > 20 } }
        assertTrue(camera.isRunning)
        assertEquals(TaoCalls.VIDEO, session!!.media)
        picture("both-video")
        bothHear()

        // Out of the app: picture in picture, and the camera goes on; behind the app's lock it does not.
        instrumentation.uiAutomation.performGlobalAction(android.accessibilityservice.AccessibilityService.GLOBAL_ACTION_HOME)
        delay(2500)
        picture("picture-in-picture")
        assertTrue("in picture in picture the camera goes on", camera.isRunning)
        if (android.os.Build.VERSION.SDK_INT >= 31) {
            // As it is outside of tests: the small window too must be blank in a screenshot.
            onMain { callScreen!!.window.addFlags(WindowManager.LayoutParams.FLAG_SECURE) }
            picture("picture-in-picture-secure")
            onMain { callScreen!!.window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE) }
        }
        onMain { center.engine.pauseCamera(true, TaoCallCameraPause.APP_LOCK) }
        until("the held camera is closed", 3) { !camera.isRunning }
        until("Apple sees it held") { apple("state").getString("peer_camera") == "off" }
        onMain { center.engine.pauseCamera(false, TaoCallCameraPause.APP_LOCK) }
        until("it comes back") { camera.isRunning && apple("state").getString("peer_camera") == "on" }

        onMain { center.engine.setCameraOn(false) }
        until("the camera is closed", 2) { !camera.isRunning }
        apple("hangup")
        everythingIsReleased()
        assertEquals("the caller writes the line", before, lines().size)
        val record = apple("state").getJSONArray("records").let { it.getJSONObject(it.length() - 1) }
        assertEquals("answered" to "video", record.getString("outcome") to record.getString("media"))
    }

    @Test fun aVideoCallToAppleSurvivesANewConnectionAndEndsFromTheNotification() = runBlocking {
        val before = lines().size
        onMain { center.place(repository, contact!!.accountId, video = true) }
        until("the own preview runs while it rings out") { session?.phase == TaoCallPhase.CALLING && session?.ownPicture?.size?.value != null }
        until("Apple rings") { apple("state").getString("phase") == "ringing" }
        assertTrue(apple("state").getBoolean("video_invite"))
        picture("calling-video")
        apple("answer", "camera" to true)
        bothHear()
        until("both pictures") { session?.peerPicture?.size?.value != null && apple("state").getString("peer_camera") == "on" }
        val opens = camera.opens.get()
        room!!.room.setReconnectionType(ReconnectType.FORCE_FULL_RECONNECT)
        room!!.room.sendSimulateScenario(Room.SimulateScenario.NODE_FAILURE)
        delay(6000)
        val seen = apple("state").getInt("frames")
        until("Apple sees this side again") { apple("state").getInt("frames") > seen + 10 }
        val senders = room!!.room.localParticipant.trackPublications.values.map { it.source to it.encryptionType.name }.sortedBy { it.first }
        assertEquals(listOf(Track.Source.CAMERA to "GCM", Track.Source.MICROPHONE to "GCM"), senders)
        bothHear()
        assertTrue("the camera did not open more than once more", camera.opens.get() <= opens + 1)
        @Suppress("DEPRECATION")
        (notification!!.extras.getParcelable<PendingIntent>("android.hangUpIntent"))!!.send()
        everythingIsReleased()
        until("Apple's call is over") { apple("state").getString("phase").let { it == "ended" || it == "none" } }
        until("the line") { lines().size == before + 1 }
    }

    @Test fun declinedCallsAndAnAppWithoutVideo() = runBlocking {
        val before = lines().size
        onMain { center.place(repository, contact!!.accountId, video = false) }
        until("Apple rings") { apple("state").getString("phase") == "ringing" }
        picture("calling")
        apple("decline")
        until("it says so") { session?.phase == TaoCallPhase.ENDED }
        assertEquals("declined", session!!.outcome)
        everythingIsReleased()
        until("the line") { lines().size == before + 1 }
        assertEquals("📞 Call declined", lines().last())
        picture("chat")

        // An app from before video answers without `video`: a voice call, and no camera button.
        until("Apple is free") { apple("state").getString("phase") == "none" }
        apple("old", "on" to true)
        onMain { center.place(repository, contact!!.accountId, video = false) }
        until("Apple rings again") { apple("state").getString("phase") == "ringing" }
        apple("answer")
        bothHear()
        assertFalse(session!!.canVideo)
        assertFalse(session!!.offersCamera)
        onMain { center.engine.setCameraOn(true) }
        delay(500)
        assertEquals(0, camera.opens.get() - opened)
        onMain { center.engine.hangUp() }
        everythingIsReleased()

        // This side declines.
        until("Apple is free again") { apple("state").getString("phase") == "none" }
        apple("call")
        until("it rings here") { session?.phase == TaoCallPhase.RINGING && notification != null }
        @Suppress("DEPRECATION")
        (notification!!.extras.getParcelable<PendingIntent>("android.declineIntent"))!!.send()
        until("Apple is told") { apple("state").getString("phase").let { it == "ended" || it == "none" } }
        everythingIsReleased()
    }

    private suspend fun shell(command: String) { instrumentation.uiAutomation.executeShellCommand(command).use { pipe ->
        android.os.ParcelFileDescriptor.AutoCloseInputStream(pipe).readBytes()
    }; delay(300) }

    /** A phone with a PIN, whose lock screen hides what notifications say. Both are this test's own, and go with it. */
    @Test fun aLockedPhoneRingsForAPushNamesNobodyAndShowsNoPicture() = runBlocking {
        instrumentation.uiAutomation.performGlobalAction(android.accessibilityservice.AccessibilityService.GLOBAL_ACTION_HOME)
        val push: suspend () -> Unit = {
            val state = apple("state")
            val said = TaoCallPush(state.getString("call_id"), state.getString("account_id"), "Apple", System.currentTimeMillis() + 40_000)
            center.scope.launch { center.push(repository, said) }
        }
        try {
            shell("locksettings set-pin 1111")
            shell("settings put secure lock_screen_allow_private_notifications 0")
            shell("input keyevent KEYCODE_SLEEP")
            delay(1500)
            assertTrue(app.getSystemService(android.app.KeyguardManager::class.java).isDeviceLocked)
            assertTrue("the app lock stands", center.isLocked)
            apple("call", "video" to true)
            until("Apple calls") { apple("state").getString("phase") == "calling" }
            push()
            until("the push rings") { session?.phase == TaoCallPhase.RINGING && notification?.channelId == TaoCallNotifications.RINGING }
            until("the screen is woken by the call") { app.getSystemService(android.os.PowerManager::class.java).isInteractive }
            until("the invite came after the push") { session?.isUnconfirmed == false }
            picture("locked-ringing")
            val opened = camera.opens.get()
            onMain { center.engine.answer() }
            bothHear()
            assertEquals("a video call taken with Answer opens no camera", opened, camera.opens.get())
            onMain { center.engine.setCameraOn(true) }
            delay(1500)
            assertFalse("no camera behind the lock", camera.isRunning)
            picture("locked-talking")
            apple("hangup")
            everythingIsReleased()

            // A push that Google kept back rings nothing.
            until("Apple is free") { apple("state").getString("phase") == "none" }
            center.push(repository, TaoCallPush("0b9a6f2e-4f7c-4d1a-9a57-2f1d3c4b5a69", apple.getString("account_id"), "Apple", System.currentTimeMillis() - 5_000))
            assertNull(session)
            assertNull(notification)
        } finally {
            shell("locksettings clear --old 1111")
            shell("settings delete secure lock_screen_allow_private_notifications")
            shell("input keyevent KEYCODE_WAKEUP")
            shell("wm dismiss-keyguard")
        }
    }

    @Test fun theAppLockHoldsTheCameraAndAnotherAccountEndsTheCall() = runBlocking {
        onMain { center.place(repository, contact!!.accountId, video = true) }
        until("Apple rings") { apple("state").getString("phase") == "ringing" }
        apple("answer", "camera" to true)
        bothHear()
        until("both pictures") { camera.isRunning && apple("state").getString("peer_camera") == "on" }
        try {
            shell("locksettings set-pin 1111")
            shell("input keyevent KEYCODE_SLEEP")
            until("the camera is held", 5) { !camera.isRunning }
            until("Apple sees it") { apple("state").getString("peer_camera") == "off" }
            until("the sound goes on") { ear.reset(); delay(500); listen(); ear.level > 0.02 }
            shell("input keyevent KEYCODE_WAKEUP")
            delay(1000)
            assertFalse("awake, and still locked", camera.isRunning)
            picture("locked-video")
        } finally {
            shell("locksettings clear --old 1111")
            shell("input keyevent KEYCODE_WAKEUP")
            shell("wm dismiss-keyguard")
        }
        // Another account comes in this one's place: the call was the old one's.
        val identity = TaoIdentity.importRawJson(JSONObject().put("version", "v1")
            .put("signing_private_key", TaoBlobCrypto.encode(TaoBlobCrypto.newKey())).put("encryption_private_key", TaoBlobCrypto.encode(TaoBlobCrypto.newKey())).toString())
        http("$broker/v1/accounts", identity.registrationJson("Another"), mapOf("x-tao-admin-token" to arguments.getString("taoAdminToken")!!))
        repository.importAccount(identity.transferLink("other-device", "Other", broker, ""))
        identity.close()
        everythingIsReleased()
        until("Apple hears that it is over", 40) { apple("state").getString("phase").let { it == "ended" || it == "none" } }
    }

    /** `calls=1`: the socket alone tells of a call and of its end. */
    @Test fun theLiveSocketTellsOfCalls() = runBlocking {
        val told = java.util.concurrent.CopyOnWriteArrayList<TaoCallObject>()
        val live = TaoCallLive(center.scope, repository::callSocket) { told += it }
        onMain { live.setWanted(true) }
        delay(1500)
        apple("call")
        until("the socket says that it rings") { told.any { it.isRinging && it.invite != null } }
        apple("hangup")
        until("and that it ended") { told.any { it.isEnded } }
        onMain { live.setWanted(false) }
        val count = told.size
        until("nobody rings") { session == null && apple("state").getString("phase") == "none" }
        apple("call")
        until("it rings by the app's own ways") { session?.phase == TaoCallPhase.RINGING }
        assertEquals("a closed socket says nothing", count, told.size)
        apple("hangup")
        everythingIsReleased()
        assertNull(session)
    }

    private companion object {
        val camera = TaoDrawnCamera()
        val rooms = TaoToneRooms()
        val room: TaoLiveKitRoom? get() = rooms.room
    }
}
