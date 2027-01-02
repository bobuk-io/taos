package team.oranges.tao

import android.content.Context
import android.view.View
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import org.json.JSONArray
import org.json.JSONObject

internal class FakePicture(val name: String) : TaoCallPicture {
    override val size = kotlinx.coroutines.flow.MutableStateFlow<TaoPictureSize?>(null)
    override fun createView(context: Context, mirrored: Boolean): View = View(context)
    override fun releaseView(view: View) = Unit
}

/** A camera that only says whether it runs. */
internal class FakeCamera : TaoCallCameraTrack {
    override val picture = FakePicture("own")
    override var isCapturing = false
    override var isFront = true
    var starts = 0
    var failsWith: Exception? = null
    /** An opening that takes its time. */
    var opening: CompletableDeferred<Unit>? = null
    override suspend fun start() {
        if (isCapturing) return
        opening?.await()
        failsWith?.let { throw it }
        starts++
        isCapturing = true
    }
    override suspend fun stop() { isCapturing = false }
    override suspend fun switchPosition() { isFront = !isFront }
}

internal class FakeRoom(val key: String, val events: TaoCallRoomEvents, private val lab: CallLab) : TaoCallRoom {
    override var isConnected = false
    override var localIdentity: String? = null
    override val participants = ArrayList<String>()
    override var tracks: List<TaoCallTrack> = emptyList()
    override var mayPublishCamera = false
    val wishes = LinkedHashMap<String, Boolean>()
    val cameras = ArrayList<FakeCamera>()
    val sent = ArrayList<FakeCamera>()
    val packets = ArrayList<Pair<ByteArray, String>>()
    var microphone: Boolean? = null
    var token = ""
    var isClosed = false

    override suspend fun connect(url: String, token: String) {
        lab.connecting?.await()
        lab.connectFailures.removeFirstOrNull()?.let { throw it }
        this.token = token
        localIdentity = "${lab.host.callAccountId}:${lab.host.callDeviceId}"
        mayPublishCamera = token.endsWith("camera")
        lab.peersOnJoin.forEach(participants::add)
        isConnected = true
    }
    override fun setSubscribed(sid: String, subscribed: Boolean) { wishes[sid] = subscribed }
    override suspend fun setMicrophone(on: Boolean): Boolean { microphone = on; return lab.microphoneOpens }
    override suspend fun openCamera() = FakeCamera().also { it.failsWith = lab.cameraFailure; it.opening = lab.cameraOpening; cameras += it }
    override suspend fun sendCamera(camera: TaoCallCameraTrack) {
        if (!mayPublishCamera) throw TaoCallNotPermitted()
        if (camera !in sent) sent += camera as FakeCamera
    }
    override suspend fun holdCamera(camera: TaoCallCameraTrack) { sent -= camera as FakeCamera }
    override suspend fun send(packet: ByteArray, topic: String, to: String) { packets += packet to to }
    override suspend fun close() { isClosed = true; isConnected = false; cameras.forEach { it.isCapturing = false } }

    // What the server and the peer do

    fun join(identity: String) { participants += identity; events.participantJoined(identity) }
    fun leave(identity: String) { participants -= identity; tracks = tracks.filter { it.identity != identity }; events.participantLeft(identity) }
    fun publish(track: TaoCallTrack) { tracks = tracks.filter { it.sid != track.sid } + track; events.tracksChanged() }
    /** The subscribed track is here, with its picture. */
    fun arrive(sid: String): Boolean {
        val track = tracks.first { it.sid == sid }.let { if (it.source == TaoCallSource.CAMERA) it.copy(picture = FakePicture(sid)) else it }
        tracks = tracks.filter { it.sid != sid } + track
        return events.trackArrived(track)
    }
}

internal class FakeDevices : TaoCallDevices {
    override var isMicrophoneGranted = true
    override var canAsk = true
    var microphoneAnswer = true
    override suspend fun requestMicrophone(): Boolean { if (!isMicrophoneGranted) { asked += "microphone"; isMicrophoneGranted = microphoneAnswer }; return isMicrophoneGranted }
    override var hasCamera = true
    var cameraAnswer = true
    val asked = ArrayList<String>()
    override suspend fun requestCamera(): Boolean { asked += "camera"; return cameraAnswer }
}

internal class FakePlatform : TaoCallPlatform {
    val log = ArrayList<String>()
    override fun callDidStartOutgoing(session: TaoCallSession) { log += "outgoing" }
    override fun callDidReceiveIncoming(session: TaoCallSession) { log += "incoming" }
    override fun callDidConnect(session: TaoCallSession) { log += "connected" }
    override suspend fun callWillUse(session: TaoCallSession, microphone: Boolean, camera: Boolean) {
        log += "use" + (if (microphone) " microphone" else "") + (if (camera) " camera" else "")
    }
    override fun callDidEnd(session: TaoCallSession) { log += "ended ${session.outcome}" }
    override fun callVideoDidChange(session: TaoCallSession) { log += "video ${session.media} ${session.hasPicture}" }
}

/** A broker with one call, as docs/protocol.md "Calls" has it. */
internal class FakeHost(private val account: String = "me", private val video: Boolean = true) : TaoCallHost {
    override var callAccountId: String? = account
    override val callDeviceId = "phone"
    override val callsHaveVideo get() = video
    val requests = ArrayList<Pair<String, JSONObject?>>()
    var call: JSONObject? = null
    val failures = HashMap<String, Exception>()
    var cameraGranted = true
    val waits = HashMap<String, CompletableDeferred<Unit>>()
    val records = ArrayList<TaoCallRecord>()
    val notes = ArrayList<String>()
    val blocked = HashSet<String>()
    val peers = HashMap(mapOf("friend" to TaoCallPeer("friend", "Friend"), "bot" to TaoCallPeer("bot", "Bot", isBot = true), "me" to TaoCallPeer("me", "Me")))
    var tokens = 0

    val paths get() = requests.map { it.first }
    fun ends() = requests.filter { it.first.endsWith("/end") }.map { it.second!!.getString("reason") }
    fun bump(edit: JSONObject.() -> Unit) { call!!.edit(); call!!.put("revision", call!!.getLong("revision") + 1) }

    override suspend fun callRequest(method: String, path: String, body: JSONObject?): JSONObject {
        requests += "$method ${path.replace(Regex("[0-9a-f]{8}-[0-9a-f-]+"), "ID")}" to body
        val name = path.substringAfterLast('/')
        waits[name]?.await()
        failures.remove(name)?.let { throw it }
        when {
            method == "POST" && name == "calls" -> call = JSONObject().put("call_id", body!!.getString("call_id")).put("media", body.getString("media"))
                .put("state", "ringing").put("caller_account_id", account).put("caller_device_id", callDeviceId)
                .put("callee_account_id", body.getJSONObject("invite").getString("to")).put("caller_video", true).put("revision", 1)
            name == "answer" -> bump { put("state", "active").put("answered_device_id", callDeviceId).put("callee_video", body!!.getBoolean("video")) }
            name == "video" -> bump { put("media", "video") }
            name == "end" -> { bump { put("state", "ended").put("end_reason", body!!.getString("reason")) }; return JSONObject().put("call", call) }
            else -> return JSONObject().put("calls", JSONArray(listOfNotNull(call)))
        }
        val allowed = if (call!!.getString("media") == "video") "camera" else "voice"
        return JSONObject().put("call", JSONObject(call.toString())).put("camera_granted", cameraGranted)
            .put("livekit", JSONObject().put("url", "ws://room").put("token", "t${++tokens}-$allowed"))
    }
    override fun callPeer(accountId: String) = peers[accountId]
    override suspend fun sealCallInvite(invite: TaoCallInvite, peerAccountId: String) = JSONObject().put("to", peerAccountId).put("plain", invite.toJson())
    /** The broker does not say whose key signed an invite. */
    var callerUnchecked = false
    override suspend fun openCallInvite(call: TaoCallObject) = if (callerUnchecked) throw TaoCallerUnchecked() else call.invite?.let { TaoCallInvite.fromJson(it.getString("plain"), call.callId) }
    override suspend fun recordCall(record: TaoCallRecord, peerAccountId: String) { records += record }
    override fun callIsBlocked(accountId: String) = accountId in blocked
    override fun callNote(line: String) { notes += line }
}

/** An engine with everything around it, on a clock the test moves. */
@OptIn(ExperimentalCoroutinesApi::class)
internal class CallLab(val test: TestScope, val host: FakeHost = FakeHost()) {
    val rooms = ArrayList<FakeRoom>()
    val devices = FakeDevices()
    val platform = FakePlatform()
    val connectFailures = ArrayDeque<Exception>()
    var connecting: CompletableDeferred<Unit>? = null
    var peersOnJoin: List<String> = emptyList()
    var microphoneOpens = true
    var cameraFailure: Exception? = null
    var cameraOpening: CompletableDeferred<Unit>? = null
    val engine = TaoCallEngine(test.backgroundScope, { key, events -> FakeRoom(key, events, this).also(rooms::add) }, devices, { test.currentTime })
        .also { it.platform = platform; it.callScreenChanged(true) }

    val room get() = rooms.last()
    val session get() = engine.sessions.value
    val phase get() = session?.phase
    val cameraRuns get() = rooms.any { room -> room.cameras.any { it.isCapturing } }

    fun incoming(id: String = "11111111-0000-4000-8000-000000000001", media: String = "audio", invited: String = media, callerVideo: Boolean = true, from: String = "friend") =
        JSONObject().put("call_id", id).put("media", media).put("state", "ringing").put("caller_account_id", from).put("caller_device_id", "tablet")
            .put("callee_account_id", "me").put("caller_video", callerVideo).put("revision", 1)
            .put("invite", JSONObject().put("plain", TaoCallInvite(id, invited, "secret").toJson()))

    fun ring(call: JSONObject = incoming()) { host.call = call; poll() }
    fun poll() { engine.apply(host, listOfNotNull(host.call?.let { TaoCallObject.fromJson(JSONObject(it.toString())) })); test.runCurrent() }

    /** An outgoing call that the other side took, in its room. */
    suspend fun talk(video: Boolean = false, calleeVideo: Boolean = true) {
        engine.call(host, "friend", video)
        host.bump { put("state", "active").put("answered_device_id", "laptop").put("callee_video", calleeVideo) }
        poll()
        room.join("friend:laptop")
        test.runCurrent()
    }

    fun camera(sid: String = "cam", identity: String = "friend:laptop", encrypted: Boolean = true, muted: Boolean = false) =
        TaoCallTrack(sid, identity, TaoCallSource.CAMERA, encrypted, muted)
    fun microphone(sid: String = "mic", identity: String = "friend:laptop", encrypted: Boolean = true, muted: Boolean = false) =
        TaoCallTrack(sid, identity, TaoCallSource.MICROPHONE, encrypted, muted)
}
