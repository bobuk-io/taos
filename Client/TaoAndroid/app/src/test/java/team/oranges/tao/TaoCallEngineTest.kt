package team.oranges.tao

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException

/** The call engine on a room, a broker, devices and a clock of the test's own (docs/client.md "Calls"). */
@OptIn(ExperimentalCoroutinesApi::class)
class TaoCallEngineTest {
    private fun calls(work: suspend CallLab.(TestScope) -> Unit) = runTest { CallLab(this).work(this) }

    // Placing

    @Test fun `a call rings out, is answered and talks`() = calls { test ->
        engine.call(host, "friend")
        assertEquals(TaoCallPhase.CALLING, phase)
        val start = host.requests.single().second!!
        assertTrue(start.getBoolean("video"))
        assertEquals("audio", start.getString("media"))
        val invite = TaoCallInvite.fromJson(start.getJSONObject("invite").getString("plain"), start.getString("call_id"))!!
        assertEquals("the room is encrypted with the key of the invite", invite.key, room.key)
        assertEquals("t1-voice", room.token)
        host.bump { put("state", "active").put("answered_device_id", "laptop") }
        poll()
        assertEquals(TaoCallPhase.CONNECTING, phase)
        room.join("friend:other")
        assertEquals("another device of theirs is not the one that answered", TaoCallPhase.CONNECTING, phase)
        room.join("friend:laptop")
        assertEquals(TaoCallPhase.TALKING, phase)
        assertEquals(listOf("outgoing", "use microphone", "use microphone", "connected"), platform.log)
        assertEquals(true, room.microphone)
        test.advanceTimeBy(65_000)
        engine.hangUp()
        test.runCurrent()
        assertEquals(listOf("hangup"), host.ends())
        assertEquals(TaoCallRecord(invite.callId, "audio", "answered", 65_000), host.records.single())
        assertTrue(room.isClosed)
        assertEquals("ended answered", platform.log.last())
        test.advanceTimeBy(2_001)
        assertNull(session)
    }

    @Test fun `without the microphone nothing is placed`() = calls {
        devices.isMicrophoneGranted = false
        devices.microphoneAnswer = false
        engine.call(host, "friend")
        assertNull(session)
        assertEquals(TaoCallAlert.Microphone, engine.alert.value)
        assertTrue(host.requests.isEmpty() && rooms.isEmpty())
    }

    @Test fun `nobody calls themselves, a stranger, or without an account`() = calls {
        engine.call(host, "me")
        engine.call(host, "stranger")
        host.callAccountId = null
        engine.call(host, "friend")
        assertNull(session)
        assertTrue(host.requests.isEmpty())
    }

    @Test fun `what the broker refuses is said and written into the chat`() = calls { test ->
        for ((error, problem) in listOf(
            TaoServerException(409, "", "call_already_ringing") to TaoCallProblem.AlreadyRinging("Friend"),
            TaoServerException(403, "", "blocked") to TaoCallProblem.Blocked("Friend"),
            TaoServerException(403, "", "account_frozen", accountId = "friend") to TaoCallProblem.Frozen,
            IOException("no way") to TaoCallProblem.Other("no way")
        )) {
            host.failures["calls"] = error
            engine.call(host, "friend")
            assertEquals(problem, engine.problem.value)
            assertEquals("failed", session!!.outcome)
            test.runCurrent()
            assertEquals("failed", host.records.last().outcome)
        }
    }

    @Test fun `each unanswered end is written once by the caller`() = calls { test ->
        engine.call(host, "friend"); engine.hangUp(); engine.hangUp(); test.runCurrent()
        assertEquals(listOf("cancelled"), host.ends())
        for (reason in listOf("declined", "busy", "missed")) {
            engine.call(host, "friend")
            host.bump { put("state", "ended").put("end_reason", reason) }
            poll()
            assertEquals(reason, session!!.outcome)
        }
        assertEquals("the broker's own ends are not told back to it", listOf("cancelled"), host.ends())
        assertEquals(listOf("cancelled", "declined", "busy", "missed"), host.records.map { it.outcome })
    }

    @Test fun `a hang-up while the broker still starts the call cancels it there`() = calls { test ->
        val slow = CompletableDeferred<Unit>().also { host.waits["calls"] = it }
        test.backgroundScope.launch { engine.call(host, "friend") }
        test.runCurrent()
        engine.hangUp()
        test.runCurrent()
        slow.complete(Unit)
        test.runCurrent()
        assertEquals("ended here", TaoCallPhase.ENDED, phase)
        assertTrue(host.ends().isNotEmpty() && host.ends().all { it == "cancelled" })
        assertTrue(rooms.isEmpty())
    }

    @Test fun `a hang-up while the room connects leaves it`() = calls { test ->
        connecting = CompletableDeferred()
        test.backgroundScope.launch { engine.call(host, "friend") }
        test.runCurrent()
        engine.hangUp()
        connecting!!.complete(Unit)
        test.runCurrent()
        assertTrue(room.isClosed)
        assertNull("the microphone never went on", room.microphone)
    }

    // Ringing

    @Test fun `an incoming call rings and is answered`() = calls { test ->
        ring()
        assertEquals(TaoCallPhase.RINGING, phase)
        assertEquals("Friend", session!!.peerName)
        assertEquals("nothing is opened while it rings", 0, rooms.size)
        peersOnJoin = listOf("friend:tablet")
        engine.answer()
        assertEquals(TaoCallPhase.TALKING, phase)
        assertEquals("secret", room.key)
        assertTrue(host.requests.first { it.first.endsWith("/answer") }.second!!.getBoolean("video"))
        engine.hangUp(); test.runCurrent()
        assertTrue("only the caller writes the line", host.records.isEmpty())
    }

    @Test fun `a declined call does not ring again`() = calls { test ->
        ring()
        engine.decline(); test.runCurrent()
        assertEquals(listOf("declined"), host.ends())
        host.call!!.put("state", "ringing")
        poll()
        assertEquals(TaoCallPhase.ENDED, phase)
        assertEquals(1, platform.log.count { it == "incoming" })
    }

    @Test fun `answered elsewhere, cancelled and missed stop the ringing`() = calls {
        ring(incoming("a"))
        host.bump { put("state", "active").put("answered_device_id", "laptop") }
        poll()
        assertEquals("answered_elsewhere", session!!.outcome)
        ring(incoming("b"))
        host.bump { put("state", "ended").put("end_reason", "cancelled") }
        poll()
        assertEquals("cancelled", session!!.outcome)
        assertTrue(host.ends().isEmpty() && host.records.isEmpty())
    }

    @Test fun `an answer another device was faster with`() = calls {
        ring()
        host.failures["answer"] = TaoServerException(409, "", "call_answered")
        engine.answer()
        assertEquals("answered_elsewhere", session!!.outcome)
        ring(incoming("b"))
        host.failures["answer"] = TaoServerException(409, "", "call_ended")
        engine.answer()
        assertEquals("missed", session!!.outcome)
        assertTrue(host.ends().isEmpty())
    }

    @Test fun `a second call is busy, and only after its invite was verified`() = calls { test ->
        talk()
        val own = session!!.id
        engine.applyOne(host, TaoCallObject.fromJson(incoming("b").apply { getJSONObject("invite").put("plain", "forged") }))
        test.runCurrent()
        assertTrue(host.ends().isEmpty())
        engine.applyOne(host, TaoCallObject.fromJson(incoming("c")))
        test.runCurrent()
        assertEquals(listOf("busy"), host.ends())
        assertEquals(own, session!!.id)
        assertEquals(TaoCallPhase.TALKING, phase)
    }

    @Test fun `a blocked caller and an unverified invite never ring, and the broker hears nothing`() = calls {
        host.blocked += "friend"
        ring(incoming("a"))
        host.blocked.clear()
        ring(incoming("b").apply { remove("invite") })
        assertNull(session)
        assertEquals(2, host.notes.size)
        assertTrue(host.requests.isEmpty() && platform.log.isEmpty())
    }

    @Test fun `ringing ends by itself where the broker cannot be heard`() = calls { test ->
        ring()
        host.failures["calls"] = IOException()
        repeat(60) { host.failures["calls"] = IOException(); test.advanceTimeBy(1_500) }
        assertTrue(session == null || session!!.outcome == "missed")
        assertEquals("ended missed", platform.log.last())
    }

    @Test fun `the engine polls by itself, and a call the broker forgot is over after a grace`() = calls { test ->
        engine.call(host, "friend")
        host.call = null
        test.advanceTimeBy(9_000)
        assertEquals("a poll may be older than the call", TaoCallPhase.CALLING, phase)
        test.advanceTimeBy(3_000)
        assertEquals("missed", session!!.outcome)
        val asked = host.paths.count { it == "GET /v1/calls" }
        assertTrue(asked in 6..8)
        test.advanceTimeBy(10_000)
        assertEquals("no more polling", asked, host.paths.count { it == "GET /v1/calls" })
    }

    @Test fun `an older copy of the call changes nothing`() = calls {
        engine.call(host, "friend")
        val old = TaoCallObject.fromJson(org.json.JSONObject(host.call.toString()).put("state", "ended").put("revision", 1))
        engine.applyOne(host, old)
        assertEquals(TaoCallPhase.CALLING, phase)
    }

    // A push

    @Test fun `a caller who cannot be checked now rings with a later list`() = calls {
        host.callerUnchecked = true
        ring()
        assertNull(session)
        assertEquals("nothing was ignored yet", emptyList<String>(), host.notes)
        host.callerUnchecked = false
        poll()
        assertEquals(TaoCallPhase.RINGING, phase)
    }

    @Test fun `a push keeps ringing while its caller cannot be checked, and is confirmed when it can`() = calls { test ->
        host.call = incoming()
        val id = host.call!!.getString("call_id")
        host.callerUnchecked = true
        assertTrue(engine.ringFromPush(host, id, "friend", null))
        test.advanceTimeBy(3_000)
        test.runCurrent()
        assertEquals(TaoCallPhase.RINGING, phase)
        assertTrue(session!!.isUnconfirmed)
        host.callerUnchecked = false
        test.advanceTimeBy(3_000)
        test.runCurrent()
        assertFalse(session!!.isUnconfirmed)
        assertEquals("secret", session!!.key)
    }

    @Test fun `a push rings at once and is confirmed by the invite`() = calls { test ->
        host.call = incoming()
        val id = host.call!!.getString("call_id")
        assertTrue(engine.ringFromPush(host, id, "friend", "Pushed name"))
        assertEquals(TaoCallPhase.RINGING, phase)
        assertEquals("the contact's own name goes first", "Friend", session!!.peerName)
        assertTrue(session!!.isUnconfirmed)
        engine.answer()
        assertTrue("answered before the invite was here", session!!.isAnswering)
        test.runCurrent()
        assertEquals("secret", session!!.key)
        assertEquals(TaoCallPhase.CONNECTING, phase)
        assertEquals(1, platform.log.count { it == "incoming" })
        assertFalse("the same push twice", engine.ringFromPush(host, id, "friend", null))
    }

    @Test fun `a push without a call behind it stops ringing in ten seconds, and one with a forged invite at once`() = calls { test ->
        assertTrue(engine.ringFromPush(host, "x", "friend", null))
        test.advanceTimeBy(9_000)
        assertEquals(TaoCallPhase.RINGING, phase)
        test.advanceTimeBy(2_001)
        assertEquals("missed", session!!.outcome)
        host.call = incoming("y").apply { getJSONObject("invite").put("plain", "{}") }
        assertTrue(engine.ringFromPush(host, "y", "friend", null))
        test.runCurrent()
        assertEquals("missed", session!!.outcome)
        host.call = incoming("z", from = "bot")
        assertTrue("the push named another caller than the call has", engine.ringFromPush(host, "z", "friend", null))
        test.runCurrent()
        assertEquals("missed", session!!.outcome)
        assertTrue(host.ends().isEmpty())
    }

    @Test fun `a push of a blocked caller, or during a call, rings nothing`() = calls { test ->
        host.blocked += "friend"
        assertFalse(engine.ringFromPush(host, "a", "friend", null))
        host.blocked.clear()
        talk()
        assertFalse(engine.ringFromPush(host, "b", "friend", null))
        test.runCurrent()
        assertEquals(1, platform.log.count { it == "outgoing" })
        assertFalse("incoming" in platform.log)
    }

    // The room

    @Test fun `a stranger in the room neither moves the call nor is heard`() = calls {
        engine.call(host, "friend")
        room.join("mallory:laptop")
        room.publish(microphone("m", "mallory:laptop"))
        assertFalse(room.arrive("m"))
        assertEquals(TaoCallPhase.CALLING, phase)
        assertEquals(false, room.wishes["m"])
        room.leave("mallory:laptop")
        assertEquals(TaoCallPhase.CALLING, phase)
    }

    @Test fun `only the peer's encrypted microphone and camera are taken, one of each`() = calls {
        talk()
        room.publish(microphone("m1"))
        room.publish(microphone("m2"))
        room.publish(microphone("open", encrypted = false))
        room.publish(TaoCallTrack("screen", "friend:laptop", TaoCallSource.OTHER, true))
        room.publish(camera("c1"))
        room.publish(camera("c2"))
        assertEquals(mapOf("m1" to true, "m2" to false, "open" to false, "screen" to false, "c1" to true, "c2" to false), room.wishes)
        assertTrue(room.arrive("m1") && room.arrive("c1"))
        assertFalse(room.arrive("c2") || room.arrive("m2") || room.arrive("open") || room.arrive("screen"))
        assertEquals(4, host.notes.size)
        room.publish(camera("c2"))
        assertEquals("said once each", 4, host.notes.size)
    }

    @Test fun `the peer's microphone is off only after a grace`() = calls { test ->
        talk()
        assertNull(session!!.peerMicrophone)
        test.advanceTimeBy(3_001)
        assertEquals(TaoCallMicrophone.OFF, session!!.peerMicrophone)
        room.publish(microphone())
        assertEquals(TaoCallMicrophone.ON, session!!.peerMicrophone)
        room.publish(microphone(muted = true))
        assertEquals(TaoCallMicrophone.MUTED, session!!.peerMicrophone)
    }

    @Test fun `a peer that leaves a voice call ends it, and a video call after eight seconds`() = calls { test ->
        talk(calleeVideo = false)
        room.leave("friend:laptop")
        assertEquals("answered", session!!.outcome)
        test.runCurrent()
        talk()
        room.leave("friend:laptop")
        assertTrue(session!!.isPeerAway)
        test.advanceTimeBy(7_900)
        assertEquals(TaoCallPhase.TALKING, phase)
        test.advanceTimeBy(200)
        assertEquals(TaoCallPhase.ENDED, phase)
        assertEquals(listOf("hangup", "hangup"), host.ends())
    }

    @Test fun `a peer that comes back within the window goes on, and one that hung up ends at once`() = calls { test ->
        talk()
        room.leave("friend:laptop")
        test.advanceTimeBy(4_000)
        room.join("friend:laptop")
        assertFalse(session!!.isPeerAway)
        test.advanceTimeBy(20_000)
        assertEquals(TaoCallPhase.TALKING, phase)
        room.leave("friend:laptop")
        host.bump { put("state", "ended").put("end_reason", "hangup") }
        test.advanceTimeBy(600)
        assertEquals(TaoCallPhase.ENDED, phase)
        assertTrue("the broker said so itself", host.ends().isEmpty())
    }

    @Test fun `a room that is gone fails the call, and one the server closed ends it`() = calls { test ->
        talk()
        room.events.disconnected("server left", false)
        assertEquals(TaoCallProblem.Other("server left"), engine.problem.value)
        test.runCurrent()
        assertEquals(listOf("failed"), host.ends())
        assertEquals("a talk is an answered call however it ended", "answered", host.records.single().outcome)
        talk()
        room.events.disconnected(null, true)
        test.runCurrent()
        assertEquals("hangup", host.ends().last())
    }

    /** Everything of the call is let go of, and nothing is known of its end yet. */
    private fun CallLab.isReleasedWithoutAWord() {
        assertEquals(TaoCallPhase.ENDED, phase)
        assertNull(session!!.outcome)
        assertFalse("the camera", cameraRuns)
        assertTrue("the room, and the microphone with it", rooms.all { it.isClosed })
        assertTrue("the service", platform.log.last().startsWith("ended"))
        assertTrue(host.records.isEmpty() && host.ends().isEmpty())
    }

    @Test fun `a room that closes before the end is heard of ends as the broker says`() {
        for (reason in listOf("declined", "busy", "missed", "cancelled", "failed")) calls { test ->
            engine.call(host, "friend", true)
            test.runCurrent()
            assertTrue(cameraRuns)
            host.bump { put("state", "ended").put("end_reason", reason) }
            host.waits["calls"] = CompletableDeferred()
            room.events.disconnected("room deleted", true)
            test.runCurrent()
            isReleasedWithoutAWord()
            host.waits.getValue("calls").complete(Unit)
            test.runCurrent()
            assertEquals(reason to reason, session!!.outcome to host.records.single().outcome)
            assertEquals(if (reason == "failed") TaoCallProblem.Other("room deleted") else null, engine.problem.value)
            assertTrue("the broker said so itself", host.ends().isEmpty())
        }
    }

    @Test fun `a broker that never answers holds up nothing and leaves a failed call`() = calls { test ->
        engine.call(host, "friend", true)
        test.runCurrent()
        host.waits["calls"] = CompletableDeferred()
        room.events.disconnected("room deleted", true)
        test.runCurrent()
        isReleasedWithoutAWord()
        test.advanceTimeBy(TaoCalls.OUTCOME_WAIT_MS - 1)
        assertTrue(host.records.isEmpty())
        test.advanceTimeBy(2)
        assertEquals("failed", host.records.single().outcome)
        assertEquals(listOf("failed"), host.ends())
        host.waits.getValue("calls").complete(Unit)
        test.runCurrent()
        assertEquals("its late word changes nothing", 1, host.records.size)
    }

    @Test fun `a failed join lets go at once too, and the broker says why`() = calls { test ->
        connectFailures += IOException("no route")
        // The callee was busy: its answer deleted the room before this side was in it.
        connecting = CompletableDeferred()
        test.backgroundScope.launch { engine.call(host, "friend", true) }
        test.runCurrent()
        host.bump { put("state", "ended").put("end_reason", "busy") }
        host.waits["calls"] = CompletableDeferred()
        connecting!!.complete(Unit)
        test.runCurrent()
        isReleasedWithoutAWord()
        host.waits.getValue("calls").complete(Unit)
        test.runCurrent()
        assertEquals("busy", host.records.single().outcome)
    }

    @Test fun `an account that left meanwhile writes and sends nothing`() = calls { test ->
        for (next in listOf(null, "another")) {
            host.callAccountId = "me"
            engine.call(host, "friend", true)
            test.runCurrent()
            host.waits["calls"] = CompletableDeferred()
            room.events.disconnected("room deleted", true)
            test.runCurrent()
            isReleasedWithoutAWord()
            host.callAccountId = next
            host.waits.remove("calls")!!.complete(Unit)
            test.advanceTimeBy(5_000)
            assertTrue(host.records.isEmpty() && host.ends().isEmpty())
        }
    }

    @Test fun `a new call is not touched by the word about the last one`() = calls { test ->
        engine.call(host, "friend", false)
        test.runCurrent()
        host.waits["calls"] = CompletableDeferred()
        room.events.disconnected("room deleted", true)
        test.runCurrent()
        host.waits.remove("calls")
        engine.call(host, "friend", false)
        test.advanceTimeBy(TaoCalls.OUTCOME_WAIT_MS + 1)
        assertEquals(TaoCallPhase.CALLING, phase)
        assertNull(engine.problem.value)
        assertEquals("failed", host.records.single().outcome)
    }

    // Several accounts on the device

    @Test fun `while one account has a call another one's caller hears busy, from the account that was called`() = calls { test ->
        talk()
        val work = FakeHost("work")
        work.call = incoming("22222222-0000-4000-8000-000000000002").put("callee_account_id", "work")
        engine.apply(work, listOf(TaoCallObject.fromJson(work.call!!)))
        test.runCurrent()
        assertEquals(listOf("busy"), work.ends())
        assertEquals(TaoCallPhase.TALKING, phase)
        assertEquals("me", session!!.accountId)
        assertTrue(host.ends().isEmpty())
        // A push of the other account says it too, and rings nothing.
        work.call = incoming("33333333-0000-4000-8000-000000000003").put("callee_account_id", "work")
        assertFalse(engine.ringFromPush(work, "33333333-0000-4000-8000-000000000003", "friend", null))
        test.runCurrent()
        assertEquals(listOf("busy", "busy"), work.ends())
        // And it places none.
        engine.call(work, "friend", false)
        assertEquals("me", session!!.accountId)
    }

    @Test fun `a call between two accounts of one device is busy, not stuck`() = calls { test ->
        host.peers["work"] = TaoCallPeer("work", "Work")
        val work = FakeHost("work").also { it.peers["me"] = TaoCallPeer("me", "Me") }
        engine.call(host, "work", false)
        test.runCurrent()
        val listed = JSONObject(host.call.toString()).put("invite", JSONObject().put("plain", TaoCallInvite(session!!.id, "audio", "secret").toJson()))
        work.call = listed
        engine.apply(work, listOf(TaoCallObject.fromJson(JSONObject(listed.toString()))))
        test.runCurrent()
        assertEquals(listOf("busy"), work.ends())
        host.bump { put("state", "ended").put("end_reason", "busy") }
        poll()
        assertEquals("busy", session!!.outcome)
    }

    @Test fun `only its own account ends a call`() = calls { test ->
        talk(video = true)
        val work = FakeHost("work")
        // The other one is polled, freezes, and leaves.
        engine.apply(work, emptyList())
        test.advanceTimeBy(TaoCalls.MISSING_GRACE_MS + 1_000)
        engine.apply(work, emptyList())
        work.callAccountId = null
        engine.accountDidChange()
        engine.endForAccount(work)
        test.runCurrent()
        assertEquals(TaoCallPhase.TALKING, phase)
        assertTrue(cameraRuns)
        host.callAccountId = null
        engine.accountDidChange()
        test.runCurrent()
        assertEquals(TaoCallPhase.ENDED, phase)
        assertFalse(cameraRuns)
        assertTrue(rooms.all { it.isClosed })
    }

    @Test fun `mute, hold and a listening answer`() = calls { test ->
        talk()
        engine.setMuted(true); test.runCurrent()
        assertEquals(false, room.microphone)
        engine.setMuted(false); engine.setOnHold(true); test.runCurrent()
        assertEquals("the phone rings with another call", false, room.microphone)
        engine.setOnHold(false); test.runCurrent()
        assertEquals(true, room.microphone)
        engine.hangUp(); test.runCurrent()

        devices.isMicrophoneGranted = false
        devices.canAsk = false
        ring()
        engine.answer()
        assertTrue(session!!.isMicrophoneUnavailable)
        assertTrue("no prompt over the lock screen", devices.asked.isEmpty())
        assertNull(room.microphone)
        devices.canAsk = true
        engine.retryMicrophone()
        assertFalse(session!!.isMicrophoneUnavailable)
        assertEquals(true, room.microphone)
    }

    @Test fun `muted while it connects is never heard`() = calls { test ->
        connecting = CompletableDeferred()
        test.backgroundScope.launch { engine.call(host, "friend") }
        test.runCurrent()
        engine.setMuted(true)
        connecting!!.complete(Unit)
        test.runCurrent()
        assertEquals(false, room.microphone)
    }

    // The account

    @Test fun `an account that leaves or is frozen takes its call along, without a line`() = calls { test ->
        talk(video = true)
        test.runCurrent()
        assertTrue(cameraRuns)
        host.callAccountId = null
        test.advanceTimeBy(1_501)
        assertEquals(TaoCallPhase.ENDED, phase)
        assertFalse(cameraRuns)
        assertTrue(room.isClosed && host.records.isEmpty() && host.ends().isEmpty())
    }

    @Test fun `another account's end and list leave the call alone`() = calls { test ->
        talk()
        val other = FakeHost("other")
        engine.endForAccount(other)
        test.advanceTimeBy(20_000)
        engine.apply(other, emptyList())
        assertEquals(TaoCallPhase.TALKING, phase)
        engine.endForAccount(host)
        assertEquals(TaoCallPhase.ENDED, phase)
    }

    // An agent

    @Test fun `an agent's packets show it, and the interrupt goes to it`() = calls { test ->
        talk()
        fun packet(json: String, from: String = "friend:laptop") = TaoCallData.seal(json.toByteArray(), session!!.key, session!!.id, from)
        room.events.dataReceived(packet("""{"seq":1,"type":"state","state":"speaking","turn":4}"""), "mallory:x")
        assertNull(session!!.agent)
        room.events.dataReceived(packet("""{"seq":1,"type":"state","state":"speaking","turn":4}"""), "friend:laptop")
        assertEquals(TaoCallAgentState.SPEAKING, session!!.agent!!.state)
        engine.interrupt(); test.runCurrent()
        val (sealed, to) = room.packets.single()
        assertEquals("friend:laptop", to)
        val sent = TaoCallDataEvent.fromJson(TaoCallData.open(sealed, session!!.key, session!!.id, "me:phone")!!)!!
        assertEquals("interrupt" to 4, sent.type to sent.turn)
        assertNotNull(sent)
    }

    @Test fun `what the peer shows goes to the screen of an answered call only`() = calls {
        fun shown(id: String, call: String?, from: String = "friend", text: String = "[Map](https://example.com/map)") =
            TaoMessage(id, from, text, 1L, null, false, "received", inCallId = call).let { TaoWalkieArtifact(it, taoTiles(it).first) }
        engine.call(host, "friend")
        val callId = session!!.id
        engine.showMessage(host, shown("m0", callId))
        assertTrue("it still rings out", session!!.shown.isEmpty())
        host.bump { put("state", "active").put("answered_device_id", "laptop") }
        poll()
        engine.showMessage(host, shown("m1", callId))
        engine.showMessage(host, shown("m2", "another"))
        engine.showMessage(host, shown("m3", callId, from = "mallory"))
        engine.showMessage(host, shown("m4", null))
        engine.showMessage(FakeHost("other"), shown("m5", callId))
        engine.showMessage(host, shown("m6", callId, text = ""))
        engine.showMessage(host, shown("m7", callId))
        engine.showMessage(host, shown("m1", callId, text = "[Other](https://example.com/other)"))
        assertEquals("the newest last, and an edited one in its place", listOf("m1" to "Other", "m7" to "Map"), session!!.shown.map { it.id to it.tiles.single().label })
        engine.hangUp()
        assertFalse(engine.takesMessage(host, shown("m8", callId).message))
    }
}
