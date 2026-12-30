package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import io.livekit.android.annotations.Beta
import io.livekit.android.room.ReconnectType
import io.livekit.android.room.Room
import io.livekit.android.room.track.LocalAudioTrack
import io.livekit.android.room.track.LocalVideoTrack
import io.livekit.android.room.track.RemoteAudioTrack
import io.livekit.android.room.track.RemoteVideoTrack
import io.livekit.android.room.track.Track
import io.livekit.android.room.track.video.VideoSinkVisibility
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import livekit.org.webrtc.VideoSink
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.net.HttpURLConnection
import java.net.URI
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/**
 * The room of a call against the Apple clients' own engine, a real livekit-server and a real broker. Started by
 * tools/call_interop/call_interop.py, which gives it their addresses; skipped without them.
 */
class TaoCallInteropTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val arguments = InstrumentationRegistry.getArguments()
    private val broker = arguments.getString("taoBroker").orEmpty()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private lateinit var identity: TaoIdentity
    private lateinit var client: TaoServerClient
    private lateinit var apple: JSONObject
    private var room: TaoLiveKitRoom? = null
    private val camera = TaoDrawnCamera()

    @Before fun setup() {
        assumeTrue("only from call_interop.py", arguments.getString("taoControl") != null)
        io.livekit.android.LiveKit.loggingLevel = io.livekit.android.util.LoggingLevel.INFO
        runBlocking {
            identity = TaoIdentity.importRawJson(JSONObject().put("version", "v1")
                .put("signing_private_key", TaoBlobCrypto.encode(TaoBlobCrypto.newKey()))
                .put("encryption_private_key", TaoBlobCrypto.encode(TaoBlobCrypto.newKey())).toString())
            http("$broker/v1/accounts", identity.registrationJson("Android"), mapOf("x-tao-admin-token" to arguments.getString("taoAdminToken")!!))
            client = TaoServerClient(broker, identity, DEVICE)
            client.registerDevice("android")
            val me = identity.publicIdentity()
            apple = apple("meet", "account_id" to me.accountId, "encryption_public_key" to me.encryptionPublicKey, "signing_public_key" to me.signingPublicKey)
            assertEquals("", apple.getString("failure"))
            client.requestSubscription(apple.getString("account_id"))
        }
    }

    @After fun teardown() = runBlocking {
        room?.close()
        if (arguments.getString("taoControl") != null) { apple("hangup"); apple("old", "on" to false) }
        scope.cancel()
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

    private suspend fun until(what: String, seconds: Int = 15, condition: suspend () -> Boolean) {
        val deadline = System.currentTimeMillis() + seconds * 1000
        while (!condition()) {
            if (System.currentTimeMillis() > deadline) error("timed out: $what; apple ${apple("state")}; here ${describe()}")
            delay(50)
        }
    }

    private fun describe(): String = room?.let { own ->
        "connected ${own.isConnected} others ${own.participants} tracks ${own.tracks.map { "${it.source} encrypted ${it.isEncrypted} muted ${it.isMuted} here ${it.picture?.size?.value}" }} heard ${ear.level} ${ear.pitch} frames ${frames.get()} failures $failures"
    } ?: "no room"

    /** Takes what the rule takes, as the engine does. */
    private inner class Taker(private val peer: String) : TaoCallRoomEvents {
        override fun participantJoined(identity: String?) = tracksChanged()
        override fun participantLeft(identity: String?) = Unit
        override fun tracksChanged() {
            val own = room ?: return
            own.tracks.forEach { own.setSubscribed(it.sid, TaoCallRoomPolicy.verdict(it, it.identity!!.startsWith("$peer:"), emptyMap(), true) == TaoCallRoomPolicy.Verdict.TAKE) }
        }
        override fun trackArrived(track: TaoCallTrack): Boolean = track.isEncrypted
        override fun connectionChanged(isConnected: Boolean) { if (isConnected) tracksChanged() else losses.incrementAndGet() }
        override fun connectionQuality(identity: String?, isOwn: Boolean, isLost: Boolean) = Unit
        override fun dataReceived(packet: ByteArray, identity: String) { packets += identity to packet }
        override fun disconnected(message: String?, wasClosed: Boolean) { ended += "$message $wasClosed" }
        override fun encryptionFailed(state: String) { failures += state }
        override fun cameraLost(camera: TaoCallCameraTrack, message: String) { failures += message }
    }

    private val packets = CopyOnWriteArrayList<Pair<String, ByteArray>>()
    private val failures = CopyOnWriteArrayList<String>()
    private val ended = CopyOnWriteArrayList<String>()
    private val ear = TaoToneEar()
    private val frames = AtomicInteger()
    private val losses = AtomicInteger()

    private suspend fun open(key: String): TaoLiveKitRoom =
        (TaoLiveKitRooms(context, scope) { camera }.create(key, Taker(apple.getString("account_id"))) as TaoLiveKitRoom).also { room = it }

    private suspend fun place(media: String): Pair<TaoCallInvite, TaoCallJoin> {
        val invite = TaoCallInvite(java.util.UUID.randomUUID().toString(), media, TaoCallInvite.newKey())
        val sealed = identity.createMessageEnvelope(DEVICE, apple.getString("account_id"), apple.getString("encryption_public_key"), invite.toJson(), null, null)
        val envelope = JSONObject().put("version", sealed.version).put("message_id", sealed.messageId).put("sender_account_id", sealed.senderAccountId)
            .put("sender_device_id", sealed.senderDeviceId).put("recipient_account_id", sealed.recipientAccountId).put("sent_at", sealed.sentAt)
            .put("nonce", sealed.nonce).put("ciphertext", sealed.ciphertext).put("envelope_signature", sealed.envelopeSignature)
        return invite to TaoCallJoin.fromJson(client.callRequest("POST", "/v1/calls", taoCallStartBody(invite, envelope)))
    }

    /** What the emulator's microphone would record is replaced by a tone before anything leaves. */
    private fun TaoLiveKitRoom.sing() = (room.localParticipant.getTrackPublication(Track.Source.MICROPHONE)!!.track as LocalAudioTrack).setAudioBufferCallback(TaoToneMicrophone())

    private suspend fun TaoLiveKitRoom.join(join: TaoCallJoin) {
        connect(join.url, join.token)
        // Whoever was there first joined before any event.
        Taker(apple.getString("account_id")).tracksChanged()
    }

    /** The server drops this side, and LiveKit joins anew: new connections, the tracks published again. */
    private fun TaoLiveKitRoom.loseTheServer() {
        room.setReconnectionType(ReconnectType.FORCE_FULL_RECONNECT)
        room.sendSimulateScenario(Room.SimulateScenario.NODE_FAILURE)
    }

    /** What a view on screen says to LiveKit: without one it stops the picture. */
    private object OnScreen : VideoSinkVisibility() {
        override fun isVisible() = true
        override fun size() = Track.Dimensions(1280, 720)
        override fun close() = Unit
    }

    private fun TaoLiveKitRoom.watch() {
        room.remoteParticipants.values.flatMap { it.trackPublications.values }.forEach { publication ->
            (publication.track as? RemoteVideoTrack)?.addRenderer(VideoSink { frames.incrementAndGet() }, OnScreen)
        }
    }

    private fun TaoLiveKitRoom.listen() {
        room.remoteParticipants.values.flatMap { it.trackPublications.values }.forEach { publication ->
            (publication.track as? RemoteAudioTrack)?.addSink(ear)
        }
    }

    // Tests

    @OptIn(Beta::class)
    @Test fun anEncryptedCallWithTheAppleEngineCarriesSoundPictureAndPacketsBothWays() = runBlocking {
        val (invite, join) = place(TaoCalls.VIDEO)
        val own = open(invite.key)
        val drawn = own.openCamera()
        drawn.start()
        until("the preview runs before any room") { drawn.picture.size.value != null }
        own.join(join)
        assertTrue(own.setMicrophone(true))
        own.sing()
        until("Apple rings") { apple("state").getString("phase") == "ringing" }
        assertTrue(apple("state").getBoolean("video_invite"))
        apple("answer", "camera" to true)
        until("the peer's two tracks") { own.tracks.count { it.isEncrypted } == 2 }
        own.sendCamera(drawn)

        // Decoded here.
        until("its picture is here") { own.tracks.any { it.picture != null } }
        own.watch()
        val shown = own.tracks.first { it.picture != null }.picture!!
        until("it moves") { frames.get() > 20 }
        // The Mac draws 16:9; how large it arrives follows the bandwidth.
        assertEquals(16.0 / 9, shown.size.value!!.let { it.width.toDouble() / it.height }, 0.02)
        own.listen()
        until("its tone is heard: 440 Hz") { ear.pitch in 420.0..460.0 && ear.level > 0.05 }

        // Decoded there.
        until("Apple hears 880 Hz") { apple("state").let { it.getDouble("pitch") in 850.0..910.0 && it.getDouble("level") > 0.005 } }
        until("Apple sees the drawing") { apple("state").let { it.getString("peer_camera") == "on" && it.getInt("frames") > 20 } }
        assertEquals(16.0 / 9, apple("state").getString("picture").split("x").let { it[0].toDouble() / it[1].toDouble() }, 0.02)
        assertEquals("talking", apple("state").getString("phase"))

        // `tao.call` both ways: sealed by each side, opened by the other.
        apple("packet", "text" to """{"seq":1,"type":"state","state":"thinking","turn":3}""")
        until("a packet from Apple") { packets.isNotEmpty() }
        val (sender, packet) = packets.single()
        assertEquals(TaoCallDataEvent(1, "state", "thinking", 3), TaoCallDataReceiver(invite.key, invite.callId, apple.getString("account_id")).open(packet, sender))
        val interrupt = TaoCallData.seal(TaoCallDataEvent.interrupt(1, 3), invite.key, invite.callId, own.localIdentity!!)
        own.send(interrupt, TaoCallData.TOPIC, sender)
        until("a packet at Apple") { apple("state").getJSONArray("packets").length() == 1 }
        assertEquals("interrupt", JSONObject(apple("state").getJSONArray("packets").getString(0)).getString("type"))
        assertEquals("the data channel is sealed too", "gcm", apple("state").getJSONArray("packet_seals").getString(0))

        // Mute and hold reach the other side.
        own.setMicrophone(false)
        own.holdCamera(drawn)
        drawn.stop()
        until("Apple sees both held") { apple("state").let { it.getString("peer_microphone") == "muted" && it.getString("peer_camera") == "off" } }
        assertFalse(camera.isRunning)
        assertEquals(emptyList<String>(), failures)
        apple("hangup")
        client.callRequest("POST", "/v1/calls/${invite.callId}/end", JSONObject().put("reason", "hangup"))
        until("the closed room says so") { ended.isNotEmpty() }
    }

    @Test fun withAnotherKeyNothingIsDecodedOnEitherSide() = runBlocking {
        val (_, join) = place(TaoCalls.VIDEO)
        val own = open(TaoCallInvite.newKey())
        val drawn = own.openCamera()
        drawn.start()
        own.join(join)
        assertTrue(own.setMicrophone(true))
        own.sing()
        until("Apple rings") { apple("state").getString("phase") == "ringing" }
        val before = apple("state").getInt("frames")
        apple("answer", "camera" to true)
        until("the tracks are here") { own.tracks.count { it.isEncrypted } == 2 && own.tracks.any { it.picture != null } }
        own.sendCamera(drawn)
        own.watch()
        own.listen()
        delay(6000)
        assertEquals("a frame was decoded without the key", 0, frames.get())
        assertTrue("sound came through without the key: ${ear.level}", ear.level < 0.005)
        val state = apple("state")
        assertEquals("Apple decoded a frame", before, state.getInt("frames"))
        assertTrue("Apple heard ${state.getDouble("level")}", state.getDouble("level") < 0.005)
    }

    /** LiveKit looks for the publication of an unannounced track for three seconds, and leaves it playing meanwhile. */
    @Test fun soundTheServerNeverAnnouncedStaysSilent() = runBlocking {
        for (gated in listOf(false, true)) {
            val (invite, join) = place(TaoCalls.AUDIO)
            val own = open(invite.key)
            val tracks = CopyOnWriteArrayList<livekit.org.webrtc.AudioTrack>()
            TaoUnannounced.rename(own.room, gated, tracks)
            own.join(join)
            assertTrue(own.setMicrophone(true))
            own.sing()
            until("Apple rings") { apple("state").getString("phase") == "ringing" }
            apple("answer", "camera" to false)
            until("the track is here") { tracks.isNotEmpty() }
            // All the time LiveKit looks for it, and after.
            repeat(80) {
                assertEquals("gated $gated", !gated, tracks.single().enabled())
                delay(50)
            }
            assertEquals(if (gated) 1 else 0, own.gate.seen)
            apple("hangup")
            own.close()
            until("Apple is free") { apple("state").getString("phase") !in listOf("ringing", "connecting", "talking") }
            delay(3000)
        }
    }

    /** A room closes in the middle of its media, again and again, and the process outlives it. */
    @Test fun closingWhileMediaFlowsNeverTakesTheAppDown() = runBlocking {
        val (invite, join) = place(TaoCalls.VIDEO)
        until("Apple rings") { apple("state").getString("phase") == "ringing" }
        apple("answer", "camera" to true)
        repeat(12) { round ->
            // Every other round with a key that opens nothing, whose failures are reported all the time.
            val own = open(if (round % 2 == 0) invite.key else TaoCallInvite.newKey())
            val drawn = own.openCamera()
            drawn.start()
            own.join(join)
            own.setMicrophone(true)
            own.sing()
            own.sendCamera(drawn)
            until("round $round: the tracks are here") { own.tracks.any { it.picture != null } }
            own.watch()
            delay(700)
            own.close()
            assertFalse(camera.isRunning)
        }
        delay(1000)
    }

    /** The trap the Apple clients found: LiveKit republishes by itself after a full reconnect, and a second sender would be unencrypted. */
    @Test fun afterAReconnectThereIsOneEncryptedSenderOfEach() = runBlocking {
        val (invite, join) = place(TaoCalls.VIDEO)
        val own = open(invite.key)
        val drawn = own.openCamera()
        drawn.start()
        own.join(join)
        own.setMicrophone(true)
        own.sing()
        until("Apple rings") { apple("state").getString("phase") == "ringing" }
        apple("answer", "camera" to true)
        until("the peer is here") { own.tracks.size == 2 }
        own.sendCamera(drawn)
        until("Apple sees it") { apple("state").getInt("frames") > 5 }

        fun senders() = own.room.localParticipant.trackPublications.values.map { it.source to it.encryptionType.name }.sortedBy { it.first }
        val both = listOf(Track.Source.CAMERA to "GCM", Track.Source.MICROPHONE to "GCM")
        for (round in 0 until 3) {
            losses.set(0)
            own.loseTheServer()
            until("the connection is lost") { losses.get() > 0 }
            // The engine settles both again as soon as LiveKit says that it is connected.
            own.setMicrophone(true)
            own.sendCamera(drawn)
            until("both are back") { own.isConnected && senders() == both }
            delay(2500)
            assertEquals("round $round", both, senders())
            assertEquals("round $round: Apple counts", 2, apple("state").let { own.participants.size + 1 })
            val seen = apple("state").getInt("frames")
            until("Apple sees it again") { apple("state").let { it.getInt("frames") > seen + 10 && it.getDouble("pitch") in 850.0..910.0 } }
        }
        // Muted while it is away: LiveKit must not bring the sound back.
        losses.set(0)
        own.loseTheServer()
        until("the connection is lost") { losses.get() > 0 }
        own.setMicrophone(false)
        own.holdCamera(drawn)
        drawn.stop()
        until("it is connected") { own.isConnected }
        delay(4000)
        val track = own.room.localParticipant.trackPublications.values
        assertTrue(track.all { it.muted })
        assertFalse(camera.isRunning)
        until("Apple hears nothing") { apple("state").let { it.getString("peer_microphone") != "on" && it.getString("peer_camera") != "on" } }
        // And back on.
        drawn.start()
        own.sendCamera(drawn)
        own.setMicrophone(true)
        val seen = apple("state").getInt("frames")
        until("Apple sees it once more") { apple("state").getInt("frames") > seen + 10 }
        assertEquals(both, senders())
        assertTrue((own.room.localParticipant.getTrackPublication(Track.Source.CAMERA)!!.track as LocalVideoTrack) !== null)
    }

    private companion object { const val DEVICE = "android-device" }
}
