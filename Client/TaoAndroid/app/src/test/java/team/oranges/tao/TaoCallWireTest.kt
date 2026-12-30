package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.assertFalse
import org.junit.Test
import java.util.Base64

/** docs/protocol.md "Calls" and "Call data packets", as bytes and JSON. */
class TaoCallWireTest {
    private val key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
    private val callId = "0b9a6f2e-4f7c-4d1a-9a57-2f1d3c4b5a69"
    private val packet = Base64.getUrlDecoder().decode("ARAREhMUFRYXGBkaG9tn37JclpTFBf_XEUfE15JIqq0vm4GbGi2NHhP2EfYkdYtEJB6I95lZSYDC_HaYcFHnrxzEZGryXWUvJGRxWwx9cl9WXA")
    private fun hex(text: String) = text.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    @Test fun `the data packet of the protocol's vector is the same byte for byte`() {
        assertArrayEquals(hex("6d7c5f29e9d61892d294f6ffc94de0806747f2815dad1e8ecce83210b003f653"), TaoCallData.dataKey(key, callId))
        val plain = """{"seq":1,"type":"state","state":"listening","turn":0}"""
        val sealed = TaoCallData.seal(plain.toByteArray(), key, callId, "BotAccountId:bot-device", hex("101112131415161718191a1b"))
        assertArrayEquals(packet, sealed)
        assertEquals(plain, TaoCallData.open(packet, key, callId, "BotAccountId:bot-device")!!.decodeToString())
    }

    @Test fun `a packet opens for nobody else, in no other call, and once`() {
        assertNull(TaoCallData.open(packet, key, callId, "BotAccountId:other"))
        assertNull(TaoCallData.open(packet, key, "another", "BotAccountId:bot-device"))
        assertNull(TaoCallData.open(packet.copyOf().also { it[40] = (it[40] + 1).toByte() }, key, callId, "BotAccountId:bot-device"))
        assertNull(TaoCallData.open(ByteArray(5000) { 1 }, key, callId, "BotAccountId:bot-device"))
        val receiver = TaoCallDataReceiver(key, callId, "BotAccountId")
        assertEquals("listening", receiver.open(packet, "BotAccountId:bot-device")!!.state)
        assertNull("replayed", receiver.open(packet, "BotAccountId:bot-device"))
        assertNull(TaoCallDataReceiver(key, callId, "Another").open(packet, "BotAccountId:bot-device"))
    }

    @Test fun `an agent appears with hello or state, and captions follow it`() {
        fun event(type: String, state: String? = null, role: String? = null, text: String? = null, turn: Int? = null) = TaoCallDataEvent(1, type, state, turn, role, text)
        assertNull(TaoCallAgent.applying(event("caption", role = "agent", text = "hi"), null))
        val agent = TaoCallAgent.applying(event("state", "speaking", turn = 2), null)!!
        assertTrue(agent.canInterrupt)
        val saying = TaoCallAgent.applying(event("caption", role = "agent", text = " Hello "), agent)!!
        assertEquals("Hello", saying.saying)
        assertNull(TaoCallAgent.applying(event("caption", role = "user", text = "And?", turn = 3), saying)!!.saying)
        assertEquals(TaoCallAgentState.SPEAKING, TaoCallAgent.applying(event("state", "dancing"), agent)!!.state)
    }

    @Test fun `the invite is read only for its own call`() {
        val invite = TaoCallInvite("c", "video", TaoCallInvite.newKey())
        assertEquals(invite, TaoCallInvite.fromJson(invite.toJson(), "c"))
        assertEquals(43, invite.key.length)
        assertFalse(invite.key in invite.toString())
        assertNull(TaoCallInvite.fromJson(invite.toJson(), "d"))
        assertNull(TaoCallInvite.fromJson(TaoCallInvite("c", "audio", "").toJson(), "c"))
        assertNull(TaoCallInvite.fromJson("""{"version":"v1","kind":"tao-silence-message","call_id":"c","key":"k"}""", "c"))
        assertNull(TaoCallInvite.fromJson("not json", "c"))
    }

    @Test fun `one unreadable call costs only itself, and no list is not an empty one`() {
        val good = """{"call_id":"a","state":"active","caller_account_id":"x","callee_account_id":"y","caller_video":true,"revision":7,"answered_device_id":null}"""
        val calls = TaoCallObject.list(JSONObject("""{"calls":[{"state":"ringing"},$good,5]}"""))!!
        assertEquals(listOf("a"), calls.map { it.callId })
        assertEquals(TaoCallObject("a", "audio", "active", "x", "", "y", revision = 7, callerVideo = true), calls.single())
        assertNull(TaoCallObject.list(JSONObject("{}")))
    }

    @Test fun `a call line survives the trip, and a malformed one is none`() {
        val record = TaoCallRecord("c", "video", "answered", 204_000)
        assertEquals(record, TaoCallRecord.fromJson(JSONObject(record.toJson().toString())))
        assertNull(TaoCallRecord.fromJson(JSONObject("""{"call_id":"c","media":"audio"}""")))
        assertEquals("3:24", TaoCallRecord.durationText(204_999))
        assertEquals("1:02:03", TaoCallRecord.durationText(3_723_000))
        assertEquals("0:00", TaoCallRecord.durationText(-5))
    }

    @Test fun `who may be called`() {
        assertTrue(TaoCalls.offersCall(isBot = false, acceptsCalls = null))
        assertFalse(TaoCalls.offersCall(isBot = true, acceptsCalls = null))
        assertTrue(TaoCalls.offersCall(isBot = true, acceptsCalls = true))
    }

    @Test fun `the room's rule`() {
        assertTrue(TaoCallRoomPolicy.isPeer("a:d", "a", null))
        assertTrue(TaoCallRoomPolicy.isPeer("a:d", "a", "d"))
        for (identity in listOf(null, "a", "a:", "ab:d", "a:e")) assertFalse(TaoCallRoomPolicy.isPeer(identity, "a", "d"))
        fun verdict(source: TaoCallSource, encrypted: Boolean = true, peer: Boolean = true, held: Map<TaoCallSource, String> = emptyMap(), canVideo: Boolean = true) =
            TaoCallRoomPolicy.verdict(TaoCallTrack("s", "a:d", source, encrypted), peer, held, canVideo)
        assertEquals(TaoCallRoomPolicy.Verdict.TAKE, verdict(TaoCallSource.CAMERA))
        assertEquals(TaoCallRoomPolicy.Verdict.TAKE, verdict(TaoCallSource.CAMERA, held = mapOf(TaoCallSource.CAMERA to "s")))
        assertEquals(TaoCallRoomPolicy.Verdict.SECOND, verdict(TaoCallSource.CAMERA, held = mapOf(TaoCallSource.CAMERA to "t")))
        assertEquals(TaoCallRoomPolicy.Verdict.NOT_YET, verdict(TaoCallSource.CAMERA, canVideo = false))
        assertEquals(TaoCallRoomPolicy.Verdict.TAKE, verdict(TaoCallSource.MICROPHONE, canVideo = false))
        assertEquals(TaoCallRoomPolicy.Verdict.SOURCE, verdict(TaoCallSource.OTHER))
        assertEquals(TaoCallRoomPolicy.Verdict.NOT_ENCRYPTED, verdict(TaoCallSource.MICROPHONE, encrypted = false))
        assertEquals(TaoCallRoomPolicy.Verdict.NOT_PEER, verdict(TaoCallSource.MICROPHONE, peer = false))
    }
}
