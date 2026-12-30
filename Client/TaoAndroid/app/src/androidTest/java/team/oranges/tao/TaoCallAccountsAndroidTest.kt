package team.oranges.tao

import android.Manifest
import android.app.Notification
import android.app.NotificationManager
import android.os.Build
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import team.oranges.tao.core.TaoIdentity

/** docs/client.md "Several accounts", "Calls": two whole accounts and the process's one call, with a room that is not there. */
class TaoCallAccountsAndroidTest {
    private val app = ApplicationProvider.getApplicationContext<TaoApplication>()
    private val manager = app.getSystemService(NotificationManager::class.java)
    private val primary = TaoAccountScope.primary(app)
    private val second = TaoAccountScope.of(app, "abcdefgh12345678")
    private fun identity(seed: Int): TaoIdentity = TaoIdentity.importRawJson(JSONObject().put("version", "v1")
        .put("signing_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + it).toByte() }))
        .put("encryption_private_key", TaoBlobCrypto.encode(ByteArray(32) { (seed + 40 + it).toByte() })).toString()).withRequestKey()
    private val anna = identity(7)
    private val annaId = anna.publicIdentity().accountId
    private val one = identity(1)
    private val two = identity(60)
    private val a = TaoFakeAccountServer(one, listOf("Anna" to anna))
    private val b = TaoFakeAccountServer(two, listOf("Anna" to anna))
    private val center get() = app.calls
    private val session get() = center.engine.sessions.value
    private var host: TaoAccountsHost? = null
    private lateinit var before: TaoCallRooms
    private val rooms = java.util.concurrent.CopyOnWriteArrayList<Room>()

    /** Everybody is in it at once, and nothing sounds. */
    private inner class Room(private val events: TaoCallRoomEvents) : TaoCallRoom {
        @Volatile var isClosed = false
        override val isConnected get() = !isClosed
        override val localIdentity = "me:phone"
        override val participants = listOf("$annaId:peer-device")
        override val tracks = emptyList<TaoCallTrack>()
        override val mayPublishCamera = false
        override suspend fun connect(url: String, token: String) { events.participantJoined(participants.single()) }
        override fun setSubscribed(sid: String, subscribed: Boolean) = Unit
        override suspend fun setMicrophone(on: Boolean) = true
        override suspend fun openCamera(): TaoCallCameraTrack = error("no camera")
        override suspend fun sendCamera(camera: TaoCallCameraTrack) = Unit
        override suspend fun holdCamera(camera: TaoCallCameraTrack) = Unit
        override suspend fun send(packet: ByteArray, topic: String, to: String) = Unit
        override suspend fun close() { isClosed = true }
    }

    /** The calls of one account at its server. */
    private inner class Calls(private val server: TaoFakeAccountServer, private val account: TaoIdentity) {
        @Volatile var call: JSONObject? = null
        fun ends() = server.requests("POST", "/v1/calls/").filter { it.path.endsWith("/end") }.map { JSONObject(String(it.body)).getString("reason") }

        init {
            server.capabilities = server.capabilities + listOf(TaoCalls.CAPABILITY, TaoCalls.VIDEO_CAPABILITY)
            server.instead = { request ->
                when {
                    request.path == "/v1/calls" && request.method == "GET" -> json(JSONObject().put("calls", JSONArray(listOfNotNull(call))))
                    request.path.startsWith("/v1/inbox/") && request.method == "GET" -> json(JSONObject().put("messages", JSONArray()).put("calls", JSONArray(listOfNotNull(call))))
                    request.path.startsWith("/v1/calls/") && request.path.endsWith("/answer") -> {
                        call!!.put("state", "active").put("answered_device_id", request.headers["x-tao-device-id"]).put("revision", 2)
                        json(JSONObject().put("call", call).put("livekit", JSONObject().put("url", "ws://nowhere").put("token", "t")))
                    }
                    request.path.startsWith("/v1/calls/") && request.path.endsWith("/end") -> {
                        call!!.put("state", "ended").put("end_reason", JSONObject(String(request.body)).getString("reason")).put("revision", 3)
                        json(JSONObject().put("call", call))
                    }
                    else -> null
                }
            }
        }

        private fun json(body: JSONObject) = TaoFakeBroker.Answer(200, body.toString())

        /** Anna calls this account; returns what its push says. */
        fun ring(): TaoCallPush {
            val id = UUID.randomUUID().toString()
            val me = account.publicIdentity()
            val sealed = anna.createMessageEnvelopeAt("peer-device", me.accountId, me.encryptionPublicKey, TaoCallInvite(id, TaoCalls.AUDIO, TaoCallInvite.newKey()).toJson(), null, null, server.now)
            call = JSONObject().put("call_id", id).put("media", "audio").put("state", "ringing").put("caller_account_id", annaId).put("caller_device_id", "peer-device")
                .put("callee_account_id", me.accountId).put("revision", 1).put("invite", JSONObject().put("version", sealed.version).put("message_id", sealed.messageId)
                    .put("sender_account_id", sealed.senderAccountId).put("sender_device_id", sealed.senderDeviceId).put("recipient_account_id", sealed.recipientAccountId)
                    .put("sent_at", sealed.sentAt).put("nonce", sealed.nonce).put("ciphertext", sealed.ciphertext).put("envelope_signature", sealed.envelopeSignature))
            return TaoCallPush(id, annaId, "Anna", server.now + 45_000)
        }
    }

    private val callsOfOne = Calls(a, one)
    private val callsOfTwo = Calls(b, two)

    private fun clean() {
        TaoAccountRegistry.of(app).erase()
        TaoAppLock.accounts(emptySet())
        for (space in listOf(second, primary)) { taoEraseSpace(space); space.memory.clock.forget() }
        app.getDatabasePath("tao.db").parentFile!!.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
        manager.cancelAll()
    }

    @Before fun setUp() {
        InstrumentationRegistry.getInstrumentation().uiAutomation.run {
            if (Build.VERSION.SDK_INT >= 33) grantRuntimePermission(app.packageName, Manifest.permission.POST_NOTIFICATIONS)
            grantRuntimePermission(app.packageName, Manifest.permission.RECORD_AUDIO)
        }
        clean()
        taoQuietApplication(app)
        before = center.rooms
        center.rooms = TaoCallRooms { _, events -> Room(events).also(rooms::add) }
        for ((space, own, url) in listOf(Triple(primary, one, a.url), Triple(second, two, b.url))) TaoIdentityStore(space).run { saveServerUrl(url); saveIdentity(own); deviceId() }
        TaoAccountRegistry.of(app).update { list ->
            list.opened("primary", a.url, one.publicIdentity().accountId, TaoIdentityStore(primary).deviceId())
                .opened(second.slot, b.url, two.publicIdentity().accountId, TaoIdentityStore(second).deviceId())
        }
        host = TaoAccountsHost(app, calls = center).also { host ->
            host.ownerCheck = TaoOwnerCheck { true }
            runBlocking { assertTrue(host.load()); assertTrue(host.syncInBackground()) }
            await("both can call") { host.state.value.accounts.map { host.repository(it.slot).state.value }.let { all -> all.size == 2 && all.all { it.callAccountId != null && it.supportsCalls && it.contacts.any { contact -> contact.accountId == annaId } } } }
        }
    }

    @After fun tearDown() {
        runBlocking { withContext(Dispatchers.Main) { center.engine.hangUp(); center.engine.dismissEnded() } }
        host?.stop()
        Thread.sleep(300)
        center.rooms = before
        a.close(); b.close(); clean(); anna.close(); one.close(); two.close()
    }

    private fun await(what: String, seconds: Int = 15, condition: () -> Boolean) {
        val end = System.currentTimeMillis() + seconds * 1000
        while (!condition()) { assertTrue("$what; $session", System.currentTimeMillis() < end); Thread.sleep(50) }
    }

    private fun tag(space: TaoAccountScope) = TaoAccountRegistry.of(app).read()[space.slot]!!.pushTag
    private fun posted() = manager.activeNotifications.firstOrNull { it.id == TaoCallNotifications.ID }?.notification?.extras

    /** Anna talks with the second account, which is not the one on screen. */
    private suspend fun talkWithTheSecond() {
        val host = host!!
        center.push(host, callsOfTwo.ring(), tag(second))
        await("it rings") { session?.phase == TaoCallPhase.RINGING && session?.isUnconfirmed == false }
        withContext(Dispatchers.Main) { center.engine.answer() }
        await("they talk") { session?.phase == TaoCallPhase.TALKING }
    }

    @Test fun aPushRingsInTheAccountItsTagNames() = runBlocking<Unit> {
        val host = host!!
        val push = callsOfTwo.ring()
        center.push(host, push, "a-tag-nobody-has")
        assertNull("a tag of an account that left", session)
        center.push(host, push, tag(second))
        await("it rings, and its invite opened") { session?.phase == TaoCallPhase.RINGING && session?.isUnconfirmed == false }
        assertEquals(two.publicIdentity().accountId, session!!.accountId)
        assertEquals("primary", host.state.value.shown)
        val name = "Anna · ${host.nameOf(second.slot)}"
        assertEquals(name, center.title(session!!))
        await("the notification names the account") { posted()?.getCharSequence(Notification.EXTRA_TITLE)?.toString() == name }
        assertTrue("the other server was asked nothing about it", a.requests("POST", "/v1/calls").isEmpty())
        withContext(Dispatchers.Main) { center.engine.decline() }
        await("declined by its own account") { callsOfTwo.ends() == listOf("declined") }
        assertTrue(callsOfOne.ends().isEmpty())
    }

    /** Both know Anna and the push has no tag: whichever server lists the call. */
    @Test fun aPushWithoutATagRingsWhereTheCallIs() = runBlocking<Unit> {
        center.push(host!!, callsOfTwo.ring(), null)
        await("it rings") { session?.phase == TaoCallPhase.RINGING && session?.isUnconfirmed == false }
        assertEquals(two.publicIdentity().accountId, session!!.accountId)
    }

    @Test fun theOtherAccountsCallerHearsBusyAndSwitchingEndsNothing() = runBlocking<Unit> {
        val host = host!!
        talkWithTheSecond()
        center.push(host, callsOfOne.ring(), tag(primary))
        await("busy, told by the account that was called") { callsOfOne.ends() == listOf("busy") }
        host.show(second.slot); host.show("primary")
        host.setForeground(true); Thread.sleep(2_500); host.setForeground(false)
        assertEquals(TaoCallPhase.TALKING, session?.phase)
        assertTrue(callsOfTwo.ends().isEmpty())
    }

    @Test fun onlyItsOwnAccountsLeavingEndsACall() = runBlocking<Unit> {
        val host = host!!
        talkWithTheSecond()
        assertTrue("an update waits for the call", TaoUpdater.inCall)
        host.repository("primary").signOutHere()
        await("the first one left") { host.state.value.accounts.map { it.slot } == listOf(second.slot) }
        Thread.sleep(500)
        assertEquals(TaoCallPhase.TALKING, session?.phase)
        assertEquals("one account needs no name", "Anna", center.title(session!!))
        assertTrue(rooms.none { it.isClosed })
        host.repository(second.slot).signOutHere()
        await("its call ends") { session.let { it == null || it.phase == TaoCallPhase.ENDED } && rooms.all { it.isClosed } }
        await("the last account left") { host.state.value.accounts.isEmpty() }
        assertFalse(TaoUpdater.inCall)
        await("its notification goes") { posted() == null }
        assertTrue("no word of it is written after the account is gone", b.sent().isEmpty())
    }

    @Test fun aFreezeEndsTheCallOfThatAccountAlone() = runBlocking<Unit> {
        val host = host!!
        talkWithTheSecond()
        fun freeze(server: TaoFakeAccountServer) { val calls = server.instead
            server.instead = { if (it.path.startsWith("/v1/inbox/")) TaoFakeBroker.Answer(403, """{"error":"account_frozen","code":"account_frozen"}""") else calls(it) } }
        freeze(a)
        host.syncInBackground()
        await("the first is frozen") { host.repository("primary").state.value.frozen != null }
        Thread.sleep(500)
        assertEquals(TaoCallPhase.TALKING, session?.phase)
        freeze(b)
        host.syncInBackground()
        await("its call ends") { session.let { it == null || it.phase == TaoCallPhase.ENDED } && rooms.all { it.isClosed } }
    }
}
