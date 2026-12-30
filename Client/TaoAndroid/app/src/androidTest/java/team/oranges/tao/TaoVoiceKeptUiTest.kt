package team.oranges.tao

import android.Manifest
import android.content.Context
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import team.oranges.tao.core.TaoIdentity
import java.util.concurrent.atomic.AtomicReference

/** A recording over a turned phone, and a voice note that does not load. */
@RunWith(AndroidJUnit4::class)
class TaoVoiceKeptUiTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val sent = AtomicReference<Pair<String, ByteArray>?>()
    private var recording: TaoVoiceRecording? = null
    private var shown by mutableStateOf(true)

    private fun show(screen: String) = compose.activityRule.scenario.onActivity { activity ->
        activity.setContent { if (shown) recording = rememberTaoVoiceRecording("chat/peer/", onRecorded = { sent.set(screen to it.copyOf()) }, onError = { }) }
    }

    @Test fun aRecordingGoesOnWhenThePhoneIsTurnedAndIsDiscardedWhenTheScreenIsLeft() {
        InstrumentationRegistry.getInstrumentation().uiAutomation.grantRuntimePermission(context.packageName, Manifest.permission.RECORD_AUDIO)
        show("first")
        compose.runOnIdle { recording!!.toggle() }
        compose.waitUntil(5_000) { recording!!.startedAt != null }
        val before = recording!!
        val started = before.startedAt
        compose.activityRule.scenario.recreate()
        show("second")
        compose.waitForIdle()
        assertSame(before, recording)
        assertEquals(started, recording!!.startedAt)
        Thread.sleep(1_000)
        compose.runOnIdle { recording!!.toggle() }
        compose.waitUntil(5_000) { sent.get() != null }
        // The screen on now gets it, whole.
        assertEquals("second", sent.get()!!.first)
        assertTrue(requireNotNull(taoAudioDurationMs(sent.get()!!.second)) >= 900)

        sent.set(null)
        compose.runOnIdle { recording!!.toggle() }
        compose.waitUntil(5_000) { recording!!.startedAt != null }
        Thread.sleep(700)
        compose.runOnIdle { shown = false }
        compose.waitForIdle()
        assertFalse(before.active)
        Thread.sleep(500)
        assertNull(sent.get())
    }

    @Test fun aVoiceNoteThatDoesNotLoadSaysSoAndTriesAgain() {
        val broker = TaoFakeBroker()
        val identity = TaoIdentity.importRawJson("""{"version":"v1","signing_private_key":"IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE","encryption_private_key":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"}""")
        val store = TaoIdentityStore(TaoAccountScope.primary(context))
        fun clean() = context.getDatabasePath("tao.db").parentFile?.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
        try {
            clean()
            store.saveServerUrl(broker.url); store.saveIdentity(identity)
            val repository = TaoRepository(TaoAccountScope.primary(context)).also { runBlocking { it.initialize() } }
            val (cipher, key) = TaoBlobCrypto.encrypt(ByteArray(500) { 3 })
            val note = TaoAttachment("audio", "voice.m4a", "audio/mp4", blob = TaoBlobDescriptor("c".repeat(32), key, TaoBlobCrypto.sha256(cipher), 500))
            val message = TaoMessage("voice-failed", identity.publicIdentity().accountId, "", 1000, 1, false, "received", attachments = listOf(note))
            compose.activityRule.scenario.onActivity { activity -> activity.setContent { TaoTheme(null) {
                CompositionLocalProvider(LocalTaoVoicePlayer provides remember { TaoVoicePlayer(context) }) { TaoVoiceNote(repository, message, 0, note, outgoing = false) }
            } } }
            val failed = hasText(context.getString(R.string.voice_load_failed))
            compose.waitUntil(20_000) { compose.onAllNodes(failed).fetchSemanticsNodes().isNotEmpty() }
            assertNull(TaoVoiceShapes[taoVoiceKey(message, 0, note)])
            val asked = broker.count("GET", "/v1/files/")
            assertTrue(asked > 0)
            compose.onNodeWithText(context.getString(R.string.try_again), useUnmergedTree = true).performClick()
            compose.waitUntil(20_000) { broker.count("GET", "/v1/files/") > asked }
            assertNotNull(compose.onNode(failed, useUnmergedTree = true))
        } finally { store.removeIdentity(); identity.close(); clean(); broker.close() }
    }
}
