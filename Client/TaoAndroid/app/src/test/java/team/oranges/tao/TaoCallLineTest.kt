package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** A finished call in the chat (docs/protocol.md "The call in the chat"), and how the app hears of calls. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = android.app.Application::class)
class TaoCallLineTest {
    private val strings = javax.xml.parsers.DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(java.io.File("src/main/res/values/calls.xml"))
        .getElementsByTagName("string").let { nodes -> (0 until nodes.length).associate { nodes.item(it).attributes.getNamedItem("name").nodeValue to nodes.item(it).textContent } }
    private fun word(id: Int): String = strings.getValue(R.string::class.java.fields.first { it.getInt(null) == id }.name)
    private fun line(media: String, outcome: String, outgoing: Boolean, duration: Long? = null) =
        TaoCallRecord("c1", media, outcome, duration).line(outgoing) { id, arguments -> String.format(word(id), *arguments) }

    @Test fun eachSideReadsTheCallFromItsOwnPointOfView() {
        assertEquals("📞 Outgoing call · 3:24", line("audio", "answered", true, 204_000))
        assertEquals("📞 Incoming call · 1:02:03", line("audio", "answered", false, 3_723_000))
        assertEquals(listOf("📞 No answer", "📞 Cancelled call", "📞 Call declined", "📞 Busy", "📞 Call failed"),
            listOf("missed", "cancelled", "declined", "busy", "failed").map { line("audio", it, true) })
        assertEquals(listOf("📞 Missed call", "📞 Missed call", "📞 Declined call", "📞 Missed call", "📞 Call failed"),
            listOf("missed", "cancelled", "declined", "busy", "failed").map { line("audio", it, false) })
        assertEquals("📹 Video call · 0:05", line("video", "answered", true, 5_000))
        assertEquals(listOf("📹 No answer", "📹 Video call failed"), listOf("missed", "failed").map { line("video", it, true) })
        assertEquals(listOf("📹 Missed video call", "📹 Declined video call"), listOf("cancelled", "declined").map { line("video", it, false) })
    }

    @Test fun theMessageCarriesAFallbackForClientsWithoutCalls() {
        val record = TaoCallRecord("c1", "audio", "answered", 204_000)
        val payload = TaoWire.messagePayload(record.fallbackText, "m1", call = record)
        assertEquals("📞 Call · 3:24", payload.getString("text"))
        assertEquals(record.toJson().toString(), payload.getJSONObject("call").toString())
        assertEquals("📹 Missed video call", TaoCallRecord("c1", "video", "cancelled").fallbackText)
        assertFalse(TaoWire.messagePayload("hi", "m2").has("call"))
    }

    private val me = "me-account"
    private fun engine() = TaoChatEngine(me).apply {
        callLine = { record, outgoing -> "${record.outcome} $outgoing" }
        load(listOf(TaoContact("peer", "Peer", "k", "s", "person"), TaoContact(me, "Saved Messages", "k", "s", "system")), emptyList())
    }
    private fun envelope(id: String, sender: String) = RemoteEnvelope(id, sender, "device", me, 1_800_000_000_000L, "n", "c", "s", 1, null)
    private fun payload(sync: String? = null) = TaoWire.decode(TaoWire.messagePayload("📞 Missed call", "m1", syncRecipientAccountId = sync, call = TaoCallRecord("c1", "audio", "missed")).toString())

    @Test fun aReceivedCallIsALineOfTheChatFromThisSide() {
        val engine = engine()
        engine.ingest(envelope("e1", "peer"), payload(), true)
        assertEquals("missed false", engine.messages("peer").single().run { assertEquals("c1", call?.callId); text })
        // This account's other device placed the call: its copy is an outgoing line.
        val other = engine()
        other.ingest(envelope("e2", me), payload(sync = "peer"), true)
        assertEquals("missed true" to true, other.messages("peer").single().run { text to outgoing })
        // Saved Messages has no calls: the words stay what they are.
        val saved = engine()
        saved.ingest(envelope("e3", me), payload(sync = me), true)
        assertEquals("📞 Missed call" to null, saved.messages(me).single().run { text to call })
    }

    @Test fun aBrokenCallCostsTheLineNotTheMessage() {
        val engine = engine()
        val json = JSONObject().put("version", "v1").put("kind", TaoWire.MESSAGE).put("text", "📞 Missed call").put("client_message_id", "m1").put("call", JSONObject().put("media", 7))
        engine.ingest(envelope("e1", "peer"), TaoWire.decode(json.toString()), true)
        assertEquals("📞 Missed call" to null, engine.messages("peer").single().run { text to call })
    }

    private val call = JSONObject().put("call_id", "c1").put("media", "audio").put("state", "ringing").put("caller_account_id", "peer").put("callee_account_id", me)

    @Test fun anInboxPollListsTheCalls() {
        val inbox = RemoteInbox.fromJson(JSONObject().put("messages", JSONArray()).put("calls", JSONArray(listOf(call, JSONObject().put("call_id", "broken"))))) { error("no envelope") }
        assertEquals(listOf("c1"), inbox.calls.map { it.callId })
        assertTrue(RemoteInbox.fromJson(JSONObject().put("messages", JSONArray())) { error("no envelope") }.calls.isEmpty())
    }

    @Test fun theLiveSocketsFramesOtherThanCallsAreLeftAlone() {
        assertEquals("c1", taoCallOfFrame(JSONObject().put("type", "call").put("call", call).toString())?.callId)
        for (other in listOf("""{"message_id":"e1","ciphertext":"x"}""", """{"type":"wipe"}""", """{"type":"account_frozen"}""", """{"type":"call"}""", """{"type":"call","call":{"state":"ringing"}}""", "nonsense")) {
            assertNull(other, taoCallOfFrame(other))
        }
    }

    @Test fun aCallIsOfferedToPeopleAndToBotsThatTakeIt() {
        val person = TaoContact("peer", "Peer", "k", "s", "person")
        val bot = TaoContact("bot", "Bot", "k", "s", "bot")
        val state = TaoAppState("https://tao", accountId = me, supportsCalls = true, supportsCallVideo = true)
        assertTrue(state.canCall(person) && state.canVideoCall(person))
        assertFalse(state.canCall(bot))
        val callable = state.copy(callableBots = setOf("bot"))
        assertTrue(callable.canCall(bot))
        assertFalse("a bot has no video", callable.canVideoCall(bot))
        assertFalse(state.copy(supportsCallVideo = false).canVideoCall(person))
        for (without in listOf(state.copy(supportsCalls = false), state.copy(blocked = setOf("peer")), state.copy(frozenContacts = setOf("peer")))) assertFalse(without.canCall(person))
        assertFalse(state.canCall(TaoContact(me, "Saved Messages", "k", "s", "system")))
        assertFalse(state.canCall(TaoWe.contact()))
        assertFalse("a key held aside", state.canCall(person.copy(pendingKeys = TaoPendingKeys("s2", "k2", null, 1))))
    }

    // What a bot shows during a call, and its summary

    private fun message(id: String, text: String, extra: JSONObject.() -> Unit): TaoPayload =
        TaoWire.decode(TaoWire.messagePayload(text, id).apply(extra).toString())
    private fun inCall(callId: Any?) = JSONObject().put("call_id", callId)

    @Test fun aMessageInACallIsReadOnItsScreenAndUnreadWithoutIt() {
        var seen = false
        val engine = engine().apply { isSeenInCall = { seen && it.inCallId == "c1" } }
        engine.ingest(envelope("e1", "peer"), message("m1", "one") { put("in_call", inCall("c1")) }, true)
        assertEquals("c1" to 1, engine.messages("peer").single().inCallId to engine.unreadCount("peer"))
        seen = true
        engine.ingest(envelope("e2", "peer"), message("m2", "two") { put("in_call", inCall("c1")) }, true)
        engine.ingest(envelope("e3", "peer"), message("m3", "three") { }, true)
        assertEquals("the one on the call's screen is read", 2, engine.unreadCount("peer"))
        engine.ingest(envelope("e4", "peer"), message("m4", "old") { put("in_call", inCall("c1")) }, false)
        assertEquals("history is never shown in a call", null, engine.messages("peer").first { it.messageId == "m4" }.inCallId)
    }

    @Test fun inCallNeverCountsBesideACallOrASummary() {
        fun read(extra: JSONObject.() -> Unit) = (message("m", "x", extra) as TaoPayload.Message)
        assertEquals(null, read { put("in_call", inCall("c1")).put("call", 7) }.inCallId)
        assertEquals(null, read { put("in_call", inCall("c1")).put("call_summary", inCall("c1")) }.inCallId)
        assertEquals("a summary that is none", "c1", read { put("in_call", inCall("c1")).put("call_summary", "x") }.inCallId)
        for (broken in listOf(inCall(5), inCall(""), "c1")) assertEquals(null, read { put("in_call", broken) }.inCallId)
    }

    @Test fun aSummaryIsKeptAndLeadsToWhatTheChatHas() {
        val engine = engine()
        val summary = JSONObject("""{"call_id":"c1","duration_ms":204000,"artifacts":["m2","gone","","m1",4]}""")
        engine.ingest(envelope("e1", "peer"), message("m1", "[Map](https://example.com/map)") { }, true)
        engine.ingest(envelope("e2", "peer"), message("m2", "**Route**\nleft") { }, true)
        engine.ingest(envelope("e3", "peer"), message("m3", "What we covered") { put("call_summary", summary) }, true)
        val kept = engine.messages("peer").last()
        assertEquals("What we covered" to TaoCallSummary("c1", 204_000, listOf("m2", "gone", "m1")), kept.text to kept.callSummary)
        assertEquals(kept.callSummary, TaoCallSummary.fromJson(kept.callSummary!!.toJson()))
        assertEquals(listOf("m2" to "Route", "m1" to "Map"), taoCallSummaryChips(kept.callSummary!!, engine.messages("peer"), "Photo").map { it.messageId to it.label })
        assertEquals("one that is malformed costs only itself", null, (message("m", "x") { put("call_summary", 3) } as TaoPayload.Message).callSummary)
        assertEquals(50, TaoCallSummary.fromJson(JSONObject().put("artifacts", JSONArray(List(70) { "m$it" })))!!.artifacts.size)
        // Kept by a version that did not know summaries: history brings it.
        val older = engine()
        older.ingest(envelope("e3", "peer"), message("m3", "What we covered") { }, true)
        older.ingest(envelope("e3", "peer"), message("m3", "What we covered") { put("call_summary", summary) }, false)
        assertEquals("c1", older.messages("peer").single().callSummary?.callId)
    }
}
