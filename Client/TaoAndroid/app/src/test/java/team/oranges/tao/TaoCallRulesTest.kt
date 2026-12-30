package team.oranges.tao

import android.media.AudioDeviceInfo
import kotlinx.coroutines.flow.toList
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the phone's side of a call decides without the phone: the sound's way, the pictures' place, the push, the words. */
class TaoCallRulesTest {
    private val phone = setOf(TaoCallRoute.EARPIECE, TaoCallRoute.SPEAKER)

    @Test fun `a call starts on the earpiece, and on what the person wears or plugged in before that`() {
        assertEquals(TaoCallRoute.EARPIECE, TaoCallRoutes.quiet(phone))
        assertEquals(TaoCallRoute.WIRED, TaoCallRoutes.quiet(phone + TaoCallRoute.WIRED))
        assertEquals(TaoCallRoute.BLUETOOTH, TaoCallRoutes.quiet(phone + TaoCallRoute.WIRED + TaoCallRoute.BLUETOOTH))
        assertNull("a tablet has only its speaker", TaoCallRoutes.quiet(setOf(TaoCallRoute.SPEAKER)))
    }

    @Test fun `the Speaker button goes there and back`() {
        assertEquals(TaoCallRoute.SPEAKER, TaoCallRoutes.toggled(TaoCallRoute.EARPIECE, phone))
        assertEquals(TaoCallRoute.EARPIECE, TaoCallRoutes.toggled(TaoCallRoute.SPEAKER, phone))
        assertEquals(TaoCallRoute.BLUETOOTH, TaoCallRoutes.toggled(TaoCallRoute.SPEAKER, phone + TaoCallRoute.BLUETOOTH))
        assertNull(TaoCallRoutes.toggled(TaoCallRoute.WIRED, setOf(TaoCallRoute.WIRED)))
    }

    @Test fun `a picture moves the sound from the earpiece alone`() {
        assertEquals(TaoCallRoute.SPEAKER, TaoCallRoutes.forPicture(TaoCallRoute.EARPIECE, phone))
        assertNull(TaoCallRoutes.forPicture(TaoCallRoute.BLUETOOTH, phone + TaoCallRoute.BLUETOOTH))
        assertNull(TaoCallRoutes.forPicture(TaoCallRoute.WIRED, phone + TaoCallRoute.WIRED))
        assertNull(TaoCallRoutes.forPicture(TaoCallRoute.SPEAKER, phone))
    }

    @Test fun `the phone's devices by their kind`() {
        assertEquals(TaoCallRoute.EARPIECE, taoRouteOf(AudioDeviceInfo.TYPE_BUILTIN_EARPIECE))
        assertEquals(TaoCallRoute.BLUETOOTH, taoRouteOf(AudioDeviceInfo.TYPE_BLUETOOTH_SCO))
        assertEquals(TaoCallRoute.WIRED, taoRouteOf(AudioDeviceInfo.TYPE_USB_HEADSET))
        assertNull(taoRouteOf(AudioDeviceInfo.TYPE_HDMI))
    }

    @Test fun `a picture fills the screen while at most a third is cut, and a double tap turns it over`() {
        val tall = TaoPictureSize(720, 1280)
        val wide = TaoPictureSize(1280, 720)
        assertTrue(TaoCallStage.fills(tall, 1080f, 2400f, turned = false))
        assertFalse(TaoCallStage.fills(wide, 1080f, 2400f, turned = false))
        assertFalse(TaoCallStage.fills(tall, 1080f, 2400f, turned = true))
        assertTrue(TaoCallStage.fills(wide, 1080f, 2400f, turned = true))
        val (width, height) = TaoCallStage.size(wide, 1080f, 2400f, fills = false)
        assertEquals(1080f, width, 0.5f); assertEquals(607.5f, height, 0.5f)
        val (over, full) = TaoCallStage.size(tall, 1080f, 2400f, fills = true)
        assertEquals(1350f, over, 0.5f); assertEquals(2400f, full, 0.5f)
        assertEquals("nothing to measure yet", 0f, TaoCallStage.cropped(TaoPictureSize(0, 0), 10f, 10f), 0f)
    }

    @Test fun `the preview goes to the nearest corner`() {
        assertEquals(listOf(0, 1, 2, 3), listOf(10f to 10f, 90f to 10f, 10f to 90f, 90f to 90f).map { (x, y) -> TaoCallStage.corner(x, y, 100f, 100f) })
    }

    @Test fun `a call push is read, and a late one rings nothing`() {
        val data = mapOf("kind" to "call", "call_id" to "c", "caller_account_id" to "a", "caller_display_name" to "Ann", "ring_expires_at_ms" to "1000")
        val push = TaoCallPush.from(data)!!
        assertEquals(TaoCallPush("c", "a", "Ann", 1000), push)
        assertTrue(push.isCurrent(999))
        assertFalse(push.isCurrent(1000))
        assertTrue("a broker that does not say", TaoCallPush.from(data - "ring_expires_at_ms")!!.isCurrent(Long.MAX_VALUE))
        assertNull(TaoCallPush.from(data + ("kind" to "message")))
        assertNull(TaoCallPush.from(data - "call_id"))
        assertNull(TaoCallPush.from(data + ("caller_account_id" to " ")))
        assertNull(TaoCallPush.from(data + ("caller_display_name" to ""))!!.callerName)
    }

    @Test fun `only an account in good standing calls`() {
        val state = TaoAppState("https://tao.invalid", accountId = "me")
        assertEquals("me", state.callAccountId)
        assertNull(state.copy(frozen = TaoFrozenNotice()).callAccountId)
        assertNull(TaoAppState("https://tao.invalid").callAccountId)
    }

    @Test fun `what the call says of itself`() {
        val call = TaoCallSession("c", "me", "friend", "Friend", null, isOutgoing = true, phase = TaoCallPhase.CALLING, key = "k", startedAt = 0)
        fun ended(outcome: String, outgoing: Boolean = true) = taoCallStatus(call.copy(isOutgoing = outgoing, phase = TaoCallPhase.ENDED, outcome = outcome))
        assertEquals(R.string.call_calling, taoCallStatus(call))
        val ringing = call.copy(isOutgoing = false, phase = TaoCallPhase.RINGING)
        assertEquals(R.string.call_incoming, taoCallStatus(ringing))
        assertEquals(R.string.incoming_video_call, taoCallStatus(ringing.copy(isVideoInvite = true)))
        assertEquals("taken before its invite came", R.string.call_connecting, taoCallStatus(ringing.copy(isAnswering = true)))
        assertEquals(R.string.call_encrypted, taoCallStatus(call.copy(phase = TaoCallPhase.TALKING)))
        assertEquals(R.string.call_connecting, taoCallStatus(call.copy(phase = TaoCallPhase.TALKING, isPeerAway = true)))
        assertEquals(R.string.call_declined, ended("declined"))
        assertEquals("this side declined", R.string.call_ended, ended("declined", outgoing = false))
        assertEquals(R.string.call_no_answer, ended("missed"))
        assertEquals(R.string.call_busy, ended("busy"))
        assertEquals(R.string.call_answered_elsewhere, ended("answered_elsewhere", outgoing = false))
        assertEquals(R.string.call_failed, ended("failed"))
        assertEquals(R.string.call_ended, ended("answered"))
        assertFalse("it stops ringing with the person's word", TaoCallNotifications.rings(ringing.copy(isAnswering = true)))
        assertTrue(TaoCallNotifications.rings(ringing))
    }

    /** Telecom repeats "not muted" as a call begins: a mute tapped in that moment stays. */
    @Test fun onlyAChangeOfThePhonesMuteIsAWordAboutIt() = kotlinx.coroutines.runBlocking {
        suspend fun mutes(vararg said: Boolean) = taoPhoneMutes(kotlinx.coroutines.flow.flowOf(*said.toTypedArray())).toList()
        assertEquals(emptyList<Boolean>(), mutes(false, false, false))
        assertEquals(listOf(true, false), mutes(false, false, true, true, false))
        assertEquals(listOf(true), mutes(true))
    }
}
