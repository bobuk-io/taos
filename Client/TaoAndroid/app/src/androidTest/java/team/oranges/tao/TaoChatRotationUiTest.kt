package team.oranges.tao

import android.Manifest
import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.ParcelFileDescriptor
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.SemanticsNodeInteraction
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performSemanticsAction
import androidx.lifecycle.Lifecycle
import androidx.test.core.app.ActivityScenario
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import team.oranges.tao.core.TaoIdentity
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * The app's own chat screen on a phone that is really turned: the system makes the activity again, as it does
 * MainActivity, over the one repository of the process — in the middle of a recording, and of an upload.
 */
@RunWith(AndroidJUnit4::class)
class TaoChatRotationUiTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val automation = InstrumentationRegistry.getInstrumentation().uiAutomation
    private val broker = TaoFakeBroker()
    private val identity = TaoIdentity.importRawJson("""{"version":"v1","signing_private_key":"IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE","encryption_private_key":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"}""")
    private val me = identity.publicIdentity()
    private val store = TaoIdentityStore(TaoAccountScope.primary(context))
    private lateinit var repository: TaoRepository
    private lateinit var scenario: ActivityScenario<ComponentActivity>
    private var made = 0

    /** What MainActivity does in its `onCreate`, for each activity the system makes. */
    private val content = object : Application.ActivityLifecycleCallbacks {
        override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {
            if (activity::class != ComponentActivity::class) return
            made += 1
            (activity as ComponentActivity).setContent { TaoTheme(null) { TaoApp(repository) } }
        }
        override fun onActivityStarted(activity: Activity) = Unit
        override fun onActivityResumed(activity: Activity) = Unit
        override fun onActivityPaused(activity: Activity) = Unit
        override fun onActivityStopped(activity: Activity) = Unit
        override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
        override fun onActivityDestroyed(activity: Activity) = Unit
    }

    private fun clean() {
        store.removeIdentity()
        context.getDatabasePath("tao.db").parentFile!!.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
        TaoAccountScope.primary(context).keptRecordings.directory.deleteRecursively()
        File(context.cacheDir, "camera").listFiles()?.forEach { it.delete() }
    }

    @Before fun setUp() {
        automation.grantRuntimePermission(context.packageName, Manifest.permission.RECORD_AUDIO)
        if (Build.VERSION.SDK_INT >= 33) automation.grantRuntimePermission(context.packageName, Manifest.permission.POST_NOTIFICATIONS)
        clean()
        store.saveServerUrl(broker.url); store.saveIdentity(identity)
        repository = TaoRepository(TaoAccountScope.primary(context))
        runBlocking { repository.initialize(); repository.openChat(me.accountId) }
        (context as Application).registerActivityLifecycleCallbacks(content)
    }

    private fun show() { scenario = ActivityScenario.launch(ComponentActivity::class.java) }

    @After fun tearDown() {
        runBlocking { repository.closeChat() }
        rotate("lock 0") // While the app is still on screen: the home screen does not turn.
        scenario.close()
        (context as Application).unregisterActivityLifecycleCallbacks(content)
        rotate("free")
        broker.close(); clean(); identity.close()
    }

    /** The window manager's own command: like a person turning the phone, it makes the activity again. */
    private fun rotate(to: String) {
        if (Build.VERSION.SDK_INT >= 30) return shell("wm user-rotation $to")
        // Before Android 11 the window manager has no such command: the settings behind it.
        if (to != "free") shell("settings put system user_rotation ${to.last()}")
        shell("settings put system accelerometer_rotation ${if (to == "free") 1 else 0}")
    }

    private fun shell(command: String) { ParcelFileDescriptor.AutoCloseInputStream(automation.executeShellCommand(command)).use { it.readBytes() } }

    private fun orientation(): Int { var value = 0; scenario.onActivity { value = it.resources.configuration.orientation }; return value }

    private fun turn() {
        val before = orientation()
        val activities = made
        rotate(if (before == Configuration.ORIENTATION_PORTRAIT) "lock 1" else "lock 0")
        compose.waitUntil(15_000) { made > activities && scenario.state == Lifecycle.State.RESUMED }
        compose.waitForIdle()
        assertNotEquals(before, orientation())
    }

    private fun button(name: Int): SemanticsNodeInteraction {
        compose.waitUntil(15_000) { compose.onAllNodes(hasContentDescription(context.getString(name))).fetchSemanticsNodes().size == 1 }
        return compose.onNodeWithContentDescription(context.getString(name))
    }

    private val sent get() = repository.state.value.openMessages

    @Test fun aRecordingSurvivesTheTurnAndIsSentOnceWhole() {
        show()
        button(R.string.voice_record).performSemanticsAction(SemanticsActions.OnClick)
        button(R.string.voice_cancel)
        // A microphone may open seconds late (the emulator's codec service restarts), and Send does nothing before it: the time runs only with it.
        compose.waitUntil(20_000) { compose.onAllNodes(hasText(taoDurationText(1_000))).fetchSemanticsNodes().isNotEmpty() }
        turn()
        // Still recording, with its 🗑 and Send, not an empty composer.
        button(R.string.voice_cancel)
        Thread.sleep(700)
        assertTrue(sent.isEmpty())
        button(R.string.send).performClick()
        compose.waitUntil(20_000) { sent.isNotEmpty() }
        val note = sent.single().attachments.single()
        assertEquals("audio", note.kind)
        val upload = broker.requests.single { it.path.startsWith("/v1/files/raw/") }
        // Both sides of the turn are in it.
        assertTrue(requireNotNull(taoAudioDurationMs(TaoBlobCrypto.decrypt(note.blob!!, upload.body))) >= 1_300)
        button(R.string.voice_record)
        assertTrue(repository.composer(me.accountId, null).isEmpty)
        assertEquals(1, sent.size)
    }

    @Test fun anUploadSurvivesTheTurnAndGoesOnce() {
        val held = CountDownLatch(1); val release = CountDownLatch(1)
        broker.beforeUpload = { held.countDown(); release.await(30, TimeUnit.SECONDS) }
        val file = File(File(context.cacheDir, "camera").apply { mkdirs() }, "photo.jpg").apply { writeBytes(ByteArray(20_000) { it.toByte() }) }
        repository.updateComposer(me.accountId, null) { it.copy(staged = listOf(TaoPickedFile(Uri.fromFile(file), "photo.jpg", "image/jpeg"))) }
        show()
        try {
            button(R.string.send).performClick()
            assertTrue(held.await(20, TimeUnit.SECONDS))
            turn()
            // The new screen knows it is on its way: + is off, the file is in the tray and cannot be sent again.
            button(R.string.attach).assertIsNotEnabled()
            assertEquals(1, repository.composer(me.accountId, null).staged.size)
            assertTrue(sent.isEmpty())
        } finally { release.countDown() }
        compose.waitUntil(20_000) { sent.isNotEmpty() }
        assertNotNull(sent.single().attachments.single().blob)
        assertEquals(1, broker.count("POST", "/v1/files/raw/"))
        button(R.string.voice_record) // The composer is empty again.
        assertTrue(repository.composer(me.accountId, null).isEmpty)
    }
}
