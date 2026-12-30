package team.oranges.tao

import android.Manifest
import android.content.Context
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTouchInput
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.atomic.AtomicReference

/** The composer's mic with a real recorder: what a finger does, and what TalkBack does instead. */
@RunWith(AndroidJUnit4::class)
class TaoVoiceUiTest {
    @get:Rule val compose = createComposeRule()
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val sent = AtomicReference<ByteArray?>()
    private lateinit var recording: TaoVoiceRecording

    @Before
    fun setUp() {
        InstrumentationRegistry.getInstrumentation().uiAutomation.grantRuntimePermission(context.packageName, Manifest.permission.RECORD_AUDIO)
        compose.setContent {
            TaoTheme(null) {
                recording = remember { TaoVoiceRecording(context, onRecorded = { sent.set(it.copyOf()) }, onError = { }) }
                // At the end of a row, as in the composer, so a slide toward the start stays on screen.
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                    TaoMicButton(recording, onPress = { recording.press(); true }, onToggle = { recording.toggle() }, onSlide = { })
                }
            }
        }
    }

    private val mic get() = compose.onNodeWithContentDescription(context.getString(R.string.voice_record))

    private fun waitForRecorder() = compose.waitUntil(5_000) { recording.startedAt != null }

    private fun assertSentLasting(range: LongRange) {
        compose.waitUntil(5_000) { sent.get() != null }
        val bytes = sent.get()!!
        assertEquals("ftyp", String(bytes, 4, 4, Charsets.US_ASCII))
        val duration = requireNotNull(taoAudioDurationMs(bytes))
        assertTrue("duration $duration", duration in range)
    }

    @Test
    fun holdingRecordsAndReleasingSends() {
        mic.performTouchInput { down(center) }
        waitForRecorder()
        Thread.sleep(1_200)
        mic.performTouchInput { up() }
        assertSentLasting(900L..2_000L)
        compose.runOnIdle { assertEquals(TaoRecordingGate.Phase.Idle, recording.phase) }
    }

    @Test
    fun aTapIsTooShortAndSaysHoldToRecord() {
        mic.performTouchInput { down(center); up() }
        compose.waitUntil(5_000) { recording.hint != null }
        assertEquals(context.getString(R.string.voice_hold_to_record), recording.hint)
        Thread.sleep(500)
        assertNull(sent.get())
    }

    @Test
    fun slidingTowardTheStartCancels() {
        mic.performTouchInput { down(center) }
        waitForRecorder()
        // Past the 100 dp that cancel.
        mic.performTouchInput { moveBy(Offset(-(120 * density), 0f)) }
        compose.waitUntil(5_000) { recording.hint != null }
        assertEquals(context.getString(R.string.voice_cancelled), recording.hint)
        mic.performTouchInput { up() }
        Thread.sleep(500)
        assertNull(sent.get())
    }

    /** TalkBack's double tap cannot hold: it starts a toggled recording, and the next one sends it. */
    @Test
    fun theAccessibilityActionTogglesInsteadOfHolding() {
        mic.performSemanticsAction(SemanticsActions.OnClick)
        waitForRecorder()
        compose.runOnIdle { assertTrue(recording.toggled) }
        Thread.sleep(1_200)
        mic.performSemanticsAction(SemanticsActions.OnClick)
        assertSentLasting(900L..2_000L)
    }
}
