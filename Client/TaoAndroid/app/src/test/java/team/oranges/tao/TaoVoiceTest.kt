package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import team.oranges.tao.TaoRecordingGate.Effect
import team.oranges.tao.TaoRecordingGate.Event
import team.oranges.tao.TaoRecordingGate.Mode
import team.oranges.tao.TaoRecordingGate.Phase

class TaoVoiceTest {
    private fun started(mode: Event = Event.Press, at: Long = 1_000): TaoRecordingGate = TaoRecordingGate().apply {
        assertEquals(listOf(Effect.StartRecorder), handle(mode, at))
        assertEquals(emptyList<Effect>(), handle(Event.RecorderStarted(at), at))
    }

    @Test fun holdAndReleaseSends() {
        val gate = started()
        assertEquals(listOf(Effect.StopAndSend), gate.handle(Event.Release, 3_000))
        assertEquals(Phase.Idle, gate.phase)
    }

    @Test fun releaseSoonerThanHalfASecondDiscardsAsTooShort() {
        val gate = started()
        assertEquals(listOf(Effect.StopAndDiscard(tooShort = true)), gate.handle(Event.Release, 1_499))
        assertEquals(Phase.Idle, gate.phase)
    }

    @Test fun releaseWhileTheRecorderStartsDiscardsTheMomentItStarts() {
        val gate = TaoRecordingGate()
        gate.handle(Event.Press, 0)
        assertEquals(emptyList<Effect>(), gate.handle(Event.Release, 10))
        assertEquals(listOf(Effect.StopAndDiscard(tooShort = true)), gate.handle(Event.RecorderStarted(200), 200))
        assertEquals(Phase.Idle, gate.phase)
    }

    @Test fun cancelWhileTheRecorderStartsDiscardsWithoutTheHint() {
        val gate = TaoRecordingGate()
        gate.handle(Event.Press, 0)
        gate.handle(Event.Cancel, 10)
        assertEquals(listOf(Effect.StopAndDiscard(tooShort = false)), gate.handle(Event.RecorderStarted(200), 200))
    }

    @Test fun slidingAwayCancels() {
        val gate = started()
        assertEquals(listOf(Effect.StopAndDiscard(tooShort = false)), gate.handle(Event.Cancel, 5_000))
        // The finger lifting afterwards sends nothing.
        assertEquals(emptyList<Effect>(), gate.handle(Event.Release, 5_100))
    }

    @Test fun aToggledRecordingIgnoresReleaseAndStopsOnTheNextToggle() {
        val gate = started(Event.Toggle)
        assertEquals(Phase.Recording(1_000, Mode.Toggled), gate.phase)
        assertEquals(emptyList<Effect>(), gate.handle(Event.Release, 2_000))
        assertEquals(listOf(Effect.StopAndSend), gate.handle(Event.Toggle, 1_100))
    }

    @Test fun aToggleWhileStartingKeepsTheRecordingEvenAfterTheFingerLifted() {
        val gate = TaoRecordingGate()
        gate.handle(Event.Press, 0)
        gate.handle(Event.Release, 10)
        gate.handle(Event.Toggle, 20)
        assertEquals(emptyList<Effect>(), gate.handle(Event.RecorderStarted(100), 100))
        assertEquals(Phase.Recording(100, Mode.Toggled), gate.phase)
    }

    @Test fun aLostHoldBecomesToggledAndNeverSends() {
        val gate = started()
        assertEquals(emptyList<Effect>(), gate.handle(Event.HoldLost, 2_000))
        assertEquals(Phase.Recording(1_000, Mode.Toggled), gate.phase)
        assertEquals(emptyList<Effect>(), gate.handle(Event.Release, 3_000))
        // Lost while starting: the recorder still comes up, as a toggled one.
        val starting = TaoRecordingGate()
        starting.handle(Event.Press, 0)
        starting.handle(Event.HoldLost, 5)
        starting.handle(Event.RecorderStarted(50), 50)
        assertEquals(Phase.Recording(50, Mode.Toggled), starting.phase)
    }

    @Test fun aFailedRecorderSettlesAndASecondPressIsIgnoredWhileRecording() {
        val gate = TaoRecordingGate()
        gate.handle(Event.Press, 0)
        gate.handle(Event.RecorderFailed, 5)
        assertEquals(Phase.Idle, gate.phase)
        val recording = started()
        assertEquals(emptyList<Effect>(), recording.handle(Event.Press, 1_200))
        assertEquals(Phase.Recording(1_000, Mode.Hold), recording.phase)
    }

    /** Values from the Apple clients' algorithm (`TaoIOSWaveform.bars`), computed independently. */
    @Test fun waveformMatchesTheAppleClients() {
        val abc = TaoWaveform.bars("abc".toByteArray())
        assertEquals(30, abc.size)
        listOf(0.797059f, 0.602941f, 0.314706f, 0.811765f, 0.670588f).forEachIndexed { index, expected -> assertEquals(expected, abc[index], 1e-5f) }
        assertEquals(0.25f, abc[29], 1e-5f)
        val empty = TaoWaveform.bars(ByteArray(0))
        assertEquals(0.917647f, empty[0], 1e-5f)
        assertEquals(0.491176f, empty[29], 1e-5f)
        // Past 32 bars the digest is hashed again.
        val long = TaoWaveform.bars("abc".toByteArray(), count = 40)
        listOf(0.482353f, 0.658824f, 0.444118f).forEachIndexed { index, expected -> assertEquals(expected, long[32 + index], 1e-5f) }
        assertTrue(abc.all { it in TaoWaveform.MINIMUM_BAR..1f })
    }

    @Test fun waveformHashesOnlyTheFirst64KiB() {
        val big = ByteArray(70_000) { (it % 251).toByte() }
        assertEquals(TaoWaveform.bars(big), TaoWaveform.bars(big.copyOf(65_536)))
        assertNotEquals(TaoWaveform.bars(big), TaoWaveform.bars(big.copyOf(65_535)))
    }

    @Test fun durationsAreWrittenAsTheAppleClientsWriteThem() {
        assertEquals("0:00", taoDurationText(0))
        assertEquals("0:00", taoDurationText(-5))
        assertEquals("0:01", taoDurationText(500))
        assertEquals("0:07", taoDurationText(7_400))
        assertEquals("12:30", taoDurationText(750_000))
        assertEquals("1:02:03", taoDurationText(3_723_000))
    }

    @Test fun fileStampsUseTheAppleFormat() {
        val calendar = java.util.Calendar.getInstance().apply { set(2026, 9, 24, 15, 30, 5) }
        assertEquals("20261024-153005", taoFileTimestamp(calendar.time))
    }
}
