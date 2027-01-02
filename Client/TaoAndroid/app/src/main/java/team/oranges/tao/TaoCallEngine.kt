package team.oranges.tao

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

/**
 * Voice and video calls (docs/protocol.md "Calls", docs/client.md "Calls" and "Video calls"): one call at a time,
 * for all accounts of this device. Rings, answers, talks and hangs up, and has the call written into the chat.
 * It behaves as the Apple clients' `TaoCallEngine` does.
 *
 * Everything here runs on `scope`'s one thread. A camera starts only from [call] with video, [answer] with the
 * camera and [setCameraOn], each of them a tap of the person: nothing the broker, the room or the peer says leads
 * there.
 */
internal class TaoCallEngine(
    private val scope: CoroutineScope,
    private val rooms: TaoCallRooms,
    private val devices: TaoCallDevices,
    /** Milliseconds that only go forward. */
    private val clock: () -> Long = { android.os.SystemClock.elapsedRealtime() },
    private val peerReturnWindowMs: Long = TaoCalls.PEER_RETURN_WINDOW_MS
) {
    var platform: TaoCallPlatform? = null

    private val current = MutableStateFlow<TaoCallSession?>(null)
    /** The call on screen; an ended one stays for [TaoCalls.ENDED_LINGER_MS]. */
    val sessions: StateFlow<TaoCallSession?> = current.asStateFlow()
    private var session: TaoCallSession?
        get() = current.value
        set(value) { current.value = value }

    private val problems = MutableStateFlow<TaoCallProblem?>(null)
    /** The last thing that went wrong, for the status line. */
    val problem: StateFlow<TaoCallProblem?> = problems.asStateFlow()
    private val alerts = MutableStateFlow<TaoCallAlert?>(null)
    val alert: StateFlow<TaoCallAlert?> = alerts.asStateFlow()
    fun dismissAlert() { alerts.value = null }

    val isBusy: Boolean get() = session.let { it != null && it.phase != TaoCallPhase.ENDED }
    private fun isLive(callId: String) = session.let { it != null && it.id == callId && it.isLive }
    private fun isOn(callId: String) = session.let { it != null && it.id == callId && it.phase != TaoCallPhase.ENDED }
    private fun change(callId: String, edit: TaoCallSession.() -> TaoCallSession) {
        session?.takeIf { it.id == callId }?.let { session = it.edit() }
    }

    /** The account the call belongs to. */
    @Volatile private var host: TaoCallHost? = null
    private var room: TaoCallRoom? = null
    private var observer: Observer? = null
    private val opening = Mutex()
    /** This side publishes its microphone; without its access it only listens. */
    private var isRecording = false
    private var watching: Job? = null
    private var lingering: Job? = null
    private var peerMicrophone: Job? = null
    private var confirming: Job? = null
    private var data: TaoCallDataReceiver? = null
    private var dataSequence = 0L
    /** The room identity the agent's packets came from: where `interrupt` goes. */
    private var agentIdentity: String? = null
    /** Incoming calls that already rang here, or were refused: the broker lists a call for a minute after it ends, and every poll lists it again. */
    private val seen = LinkedHashSet<String>()
    /** The answer the person gave to a call a push announced, before its invite was here. */
    private var early: Boolean? = null

    private val video = VideoState()

    private class VideoState {
        var camera: TaoCallCamera? = null
        /** The person has the camera on, held or not. */
        var isWanted = false
        /** The token or LiveKit's permission lets this device publish its camera. */
        var isGranted = false
        var isAsking = false
        var didAskAgain = false
        val pauses = HashSet<TaoCallCameraPause>()
        /** The peer's taken tracks, by source. */
        val held = HashMap<TaoCallSource, String>()
        val refused = HashSet<String>()
        /** What the room was told about each track. */
        val told = HashMap<String, Boolean>()
        var hadPeerPicture = false
        var didSayUnsupported = false
        var isRefreshing = false
        /** Whose connection is lost: true for this side's. */
        val lost = HashSet<Boolean>()
        @Volatile var screens = 0
        var shown = TaoCalls.AUDIO to false
        var away: Job? = null
        var losing: Job? = null
        var noticing: Job? = null
        var screening: Job? = null

        fun reset() {
            listOf(away, losing, noticing, screening).forEach { it?.cancel() }
            away = null; losing = null; noticing = null; screening = null
            camera = null
            isWanted = false; isGranted = false; isAsking = false; didAskAgain = false
            // The background and the lock outlive a call; a missing screen and a hold do not.
            pauses -= setOf(TaoCallCameraPause.NO_SCREEN, TaoCallCameraPause.ON_HOLD)
            newRoom()
            refused.clear()
            hadPeerPicture = false; didSayUnsupported = false
            lost.clear()
        }

        fun newRoom() { held.clear(); told.clear() }
    }

    // Placing a call

    /**
     * Calls a contact: seals the invite, starts the call at the broker and waits in the room. `video`: the person
     * tapped Video call; the camera starts at once, as their own preview.
     */
    suspend fun call(host: TaoCallHost, accountId: String, video: Boolean = false) {
        val account = host.callAccountId ?: return
        val peer = host.callPeer(accountId) ?: return
        if (isBusy || peer.accountId == account) return
        // Nobody would hear this side: say so, and place nothing.
        if (!devices.requestMicrophone()) { alerts.value = TaoCallAlert.Microphone; return }
        val isVideo = video && host.callsHaveVideo && !peer.isBot
        // A device without a camera places a video call too: it watches.
        if (isVideo && devices.hasCamera && !devices.requestCamera()) { alerts.value = TaoCallAlert.CameraPlacing(accountId, account); return }
        if (isBusy || host.callAccountId != account) return
        val invite = TaoCallInvite(java.util.UUID.randomUUID().toString(), if (isVideo) TaoCalls.VIDEO else TaoCalls.AUDIO, TaoCallInvite.newKey())
        clearEnded()
        problems.value = null
        this.host = host
        val placed = TaoCallSession(id = invite.callId, accountId = account, peerAccountId = peer.accountId, peerName = peer.name, peerDeviceId = null,
            isOutgoing = true, phase = TaoCallPhase.CALLING, key = invite.key, startedAt = clock(), isVideoInvite = isVideo, media = invite.media)
        session = placed
        platform?.callDidStartOutgoing(placed)
        if (isVideo && devices.hasCamera) beginCamera(invite.callId)
        watch()
        try {
            val envelope = host.sealCallInvite(invite, peer.accountId)
            if (!isOn(invite.callId)) return
            val join = TaoCallJoin.fromJson(host.callRequest("POST", "/v1/calls", taoCallStartBody(invite, envelope)))
            if (!isOn(invite.callId)) {
                // Hung up while the broker was still starting it.
                tellBroker(host, invite.callId, "cancelled")
                return
            }
            change(invite.callId) { copy(serverRevision = maxOf(serverRevision, join.call.revision)) }
            adoptVideo(join.call, grantsCamera = true)
            joinRoom(join, recording = true)
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            val code = (error as? TaoServerException)?.code
            fail(invite.callId, when {
                code == "call_already_ringing" -> TaoCallProblem.AlreadyRinging(peer.name)
                code == "blocked" -> TaoCallProblem.Blocked(peer.name)
                taoAccountFrozen(error) != null -> TaoCallProblem.Frozen
                else -> other(error)
            })
        }
    }

    // Answering

    /** `withCamera`: the person tapped Answer with video. Any other answer, the notification's included, leaves the camera off. */
    suspend fun answer(withCamera: Boolean = false) {
        val ringing = session?.takeIf { !it.isOutgoing && it.phase == TaoCallPhase.RINGING } ?: return
        val host = host ?: return
        if (ringing.isUnconfirmed) {
            // A push rang and the invite is on its way: taken as soon as it is here.
            early = withCamera
            change(ringing.id) { copy(isAnswering = true) }
            return
        }
        // Without the microphone the call is still taken, listening only, and the screen says why.
        val recording = devices.isMicrophoneGranted || (devices.canAsk && devices.requestMicrophone())
        var startsCamera = withCamera && ringing.isVideoInvite && devices.hasCamera
        if (startsCamera && !devices.requestCamera()) {
            startsCamera = false
            alerts.value = TaoCallAlert.CameraInCall
        }
        if (session?.id != ringing.id || session?.phase != TaoCallPhase.RINGING) return
        change(ringing.id) { copy(isAnswering = false, isMicrophoneUnavailable = !recording, phase = TaoCallPhase.CONNECTING, wasAnswered = true) }
        platform?.callDidConnect(session!!)
        try {
            val join = TaoCallJoin.fromJson(host.callRequest("POST", "/v1/calls/${ringing.id}/answer", JSONObject().put("video", true)))
            if (!isOn(ringing.id)) return
            change(ringing.id) { copy(serverRevision = maxOf(serverRevision, join.call.revision)) }
            adoptVideo(join.call, grantsCamera = true)
            if (startsCamera && session?.canVideo == true) beginCamera(ringing.id)
            joinRoom(join, recording)
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            when ((error as? TaoServerException)?.code) {
                "call_answered" -> finish(ringing.id, "answered_elsewhere", null)
                "call_ended" -> finish(ringing.id, "missed", null)
                else -> fail(ringing.id, other(error))
            }
        }
    }

    fun decline() {
        val ringing = session?.takeIf { it.phase == TaoCallPhase.RINGING } ?: return
        finish(ringing.id, "declined", "declined")
    }

    /** Ends the call from this side, whatever its phase. */
    fun hangUp() {
        val now = session?.takeIf { it.phase != TaoCallPhase.ENDED } ?: return
        val reason = when (now.phase) {
            TaoCallPhase.CALLING -> "cancelled"
            TaoCallPhase.RINGING -> "declined"
            else -> "hangup"
        }
        finish(now.id, reason, reason)
    }

    fun setMuted(muted: Boolean) {
        val now = session?.takeIf { it.phase != TaoCallPhase.ENDED } ?: return
        change(now.id) { copy(isMuted = muted) }
        settleMicrophone()
    }

    /** The phone gave the sound to another call, or gave it back: neither the microphone nor the camera goes on meanwhile. */
    fun setOnHold(held: Boolean) {
        pauseCamera(held, TaoCallCameraPause.ON_HOLD)
        settleMicrophone()
    }

    private val microphoneIsWanted: Boolean get() = session?.isMuted == false && TaoCallCameraPause.ON_HOLD !in video.pauses

    private fun settleMicrophone() {
        val room = room?.takeIf { isRecording && it.isConnected } ?: return
        val wanted = microphoneIsWanted
        scope.launch { runCatchingCall { room.setMicrophone(wanted) } }
    }

    /** Tries the microphone again after its access was off: the app came to the front (the person may have turned it on in the settings, or a locked phone can ask now). */
    suspend fun retryMicrophone() {
        val now = session?.takeIf { it.isMicrophoneUnavailable && (it.phase == TaoCallPhase.CONNECTING || it.phase == TaoCallPhase.TALKING) } ?: return
        val room = room?.takeIf { it.isConnected } ?: return
        if (!devices.canAsk || !devices.requestMicrophone() || !isOn(now.id) || this.room !== room) return
        startMicrophone(now.id, room)
    }

    private suspend fun startMicrophone(callId: String, room: TaoCallRoom) {
        val before = session?.takeIf { it.id == callId } ?: return
        isRecording = true
        platform?.callWillUse(before, microphone = true, camera = video.isWanted)
        if (!isOn(callId) || this.room !== room) return
        // Granted, yet nothing was published: the device would not open.
        val isPublished = room.setMicrophone(microphoneIsWanted)
        if (this.room === room) change(callId) { copy(isMicrophoneUnavailable = !isPublished) }
        settleMicrophone()
    }

    /** Takes away the view of a call that has ended. */
    fun dismissEnded() { clearEnded() }

    // A call with an agent

    /** A sealed packet on topic `tao.call`: taken only from the call's peer, once per `seq`, and only while the call is on. */
    private fun receiveData(callId: String, packet: ByteArray, identity: String) {
        val now = session?.takeIf { it.id == callId && it.phase != TaoCallPhase.ENDED } ?: return
        val receiver = data?.takeIf { it.callId == callId } ?: TaoCallDataReceiver(now.key, callId, now.peerAccountId).also { data = it }
        val agent = receiver.open(packet, identity)?.let { TaoCallAgent.applying(it, now.agent) } ?: return
        agentIdentity = identity
        change(callId) { copy(agent = agent) }
    }

    /** The person cut the agent off while it thought or spoke: `interrupt` for its current turn. */
    fun interrupt() {
        val now = session?.takeIf { it.phase == TaoCallPhase.TALKING } ?: return
        val agent = now.agent?.takeIf { it.canInterrupt } ?: return
        val room = room ?: return
        val own = room.localIdentity ?: return
        val peer = agentIdentity ?: return
        val packet = TaoCallData.seal(TaoCallDataEvent.interrupt(++dataSequence, agent.turn), now.key, now.id, own)
        scope.launch { runCatchingCall { room.send(packet, TaoCallData.TOPIC, peer) } }
    }

    /**
     * Whether a message is for the call's screen (docs/protocol.md "Messages in a call"): it names the current call,
     * comes from its peer to its account, and the call was answered — nobody has picked up before that.
     */
    fun takesMessage(host: TaoCallHost, message: TaoMessage): Boolean = current.value.let {
        it != null && host === this.host && it.id == message.inCallId && it.peerAccountId == message.contactId && !message.outgoing &&
            (it.phase == TaoCallPhase.CONNECTING || it.phase == TaoCallPhase.TALKING)
    }

    /** Shows it as tiles; one that is there already is updated where it is. */
    fun showMessage(host: TaoCallHost, artifact: TaoWalkieArtifact) {
        if (!takesMessage(host, artifact.message) || artifact.tiles.isEmpty()) return
        change(artifact.message.inCallId!!) {
            copy(shown = if (shown.any { it.id == artifact.id }) shown.map { if (it.id == artifact.id) artifact else it } else shown + artifact)
        }
    }

    /** A call screen is on show. */
    val isOnScreen: Boolean get() = video.screens > 0

    // What the broker says

    /** The account's calls, as an inbox poll, the live socket's full list or `GET /v1/calls` has them. */
    fun apply(host: TaoCallHost, calls: List<TaoCallObject>) {
        if (host.callAccountId == null) return
        calls.forEach { applyOne(host, it) }
        val now = session ?: return
        if (host !== this.host || now.phase == TaoCallPhase.ENDED || calls.any { it.callId == now.id }) return
        // Gone from the broker: it restarted, or forgot a call that ended long ago.
        if (clock() - now.startedAt > TaoCalls.MISSING_GRACE_MS) finish(now.id, if (now.wasAnswered) "hangup" else "missed", null)
    }

    /** One call the live socket carries: it updates the current call or rings, but a call it does not name is not over for that. */
    fun applyOne(host: TaoCallHost, call: TaoCallObject) {
        val now = session
        // The other side of a call between two accounts of this device is told `busy` like any other caller.
        if (now != null && now.id == call.callId && now.accountId == host.callAccountId) {
            if (host === this.host) update(now, call, host)
        } else if (call.calleeAccountId == host.callAccountId && call.isRinging && call.callId !in seen) ring(host, call)
    }

    /** An incoming call this device learnt about: rings unless it is busy or the call is not for it. */
    private fun ring(host: TaoCallHost, call: TaoCallObject) {
        note(call.callId)
        // A blocked account's call never rings, and the broker is told nothing (no busy, no decline) about it.
        if (host.callIsBlocked(call.callerAccountId)) {
            host.callNote("Ignored a call from ${taoShortAccount(call.callerAccountId)}, who is blocked.")
            return
        }
        scope.launch {
            val invite = try { openInvite(host, call) } catch (_: TaoCallerUnchecked) {
                seen -= call.callId
                return@launch
            } ?: return@launch
            if (host.callAccountId != call.calleeAccountId) return@launch
            beginRinging(host, call, invite)
        }
    }

    /** Null for an invite that is not its caller's; [TaoCallerUnchecked] is for the callers here, who try again. */
    private suspend fun openInvite(host: TaoCallHost, call: TaoCallObject): TaoCallInvite? =
        try { host.openCallInvite(call) } catch (error: CancellationException) { throw error } catch (error: TaoCallerUnchecked) { throw error }
        catch (_: Exception) { null }
            ?: run { host.callNote("A call whose invite could not be verified was ignored."); null }

    private fun beginRinging(host: TaoCallHost, call: TaoCallObject, invite: TaoCallInvite) {
        if (isBusy) {
            tellBroker(host, call.callId, "busy")
            return
        }
        start(host, TaoCallSession(id = call.callId, accountId = call.calleeAccountId, peerAccountId = call.callerAccountId,
            peerName = host.callPeer(call.callerAccountId)?.name ?: taoShortAccount(call.callerAccountId),
            peerDeviceId = call.callerDeviceId.takeIf(String::isNotEmpty), isOutgoing = false, phase = TaoCallPhase.RINGING, key = invite.key,
            startedAt = clock(), serverRevision = call.revision,
            // The sealed word of the caller decides what rings, not the broker's (docs/protocol.md "Video").
            isVideoInvite = invite.media == TaoCalls.VIDEO, media = call.media.takeIf { it == TaoCalls.VIDEO } ?: TaoCalls.AUDIO,
            callerVideo = call.callerVideo))
        watch()
    }

    private fun start(host: TaoCallHost, ringing: TaoCallSession) {
        clearEnded()
        problems.value = null
        this.host = host
        session = ringing
        platform?.callDidReceiveIncoming(ringing)
    }

    /**
     * A push announced a call (docs/protocol.md "Push tags and extra pushes"): it rings at once, since Android lets
     * the app ring only in answer to the push, and the invite is read right after. Without a ringing call or an
     * invite that opens within [TaoCalls.PUSH_CONFIRM_MS] the ringing ends. False: this push rings nothing.
     */
    fun ringFromPush(host: TaoCallHost, callId: String, callerAccountId: String, callerName: String?): Boolean {
        val account = host.callAccountId ?: return false
        if (callId in seen || session?.let { it.id == callId && it.accountId == account } == true) return false
        if (host.callIsBlocked(callerAccountId)) { note(callId); return false }
        if (isBusy) {
            // The list says `busy` to it, once its invite is verified.
            scope.launch { refresh(host) }
            return false
        }
        note(callId)
        start(host, TaoCallSession(id = callId, accountId = account, peerAccountId = callerAccountId,
            peerName = host.callPeer(callerAccountId)?.name ?: callerName?.takeIf(String::isNotBlank) ?: taoShortAccount(callerAccountId),
            peerDeviceId = null, isOutgoing = false, phase = TaoCallPhase.RINGING, key = "", startedAt = clock()))
        confirming?.cancel()
        confirming = scope.launch {
            val deadline = clock() + TaoCalls.PUSH_CONFIRM_MS
            while (clock() < deadline && session?.id == callId && session?.isUnconfirmed == true) {
                refresh(host)
                if (session?.id != callId || session?.isUnconfirmed != true) break
                delay(PUSH_RETRY_MS)
            }
            if (session?.id == callId && session?.isUnconfirmed == true) finish(callId, "missed", null)
        }
        return true
    }

    /** The invite of a call a push announced is here. */
    private suspend fun confirm(host: TaoCallHost, call: TaoCallObject) {
        val waiting = session?.takeIf { it.id == call.callId && it.isUnconfirmed } ?: return
        // Not checked yet: `ringFromPush` reads the list again until its time is over.
        val invite = try { if (call.callerAccountId == waiting.peerAccountId) openInvite(host, call) else null } catch (_: TaoCallerUnchecked) { return }
        if (session?.id != call.callId || session?.isUnconfirmed != true || session?.phase != TaoCallPhase.RINGING) return
        if (invite == null) { finish(call.callId, "missed", null); return }
        change(call.callId) { copy(key = invite.key, peerDeviceId = call.callerDeviceId.takeIf(String::isNotEmpty), serverRevision = call.revision,
            isVideoInvite = invite.media == TaoCalls.VIDEO, media = call.media.takeIf { it == TaoCalls.VIDEO } ?: TaoCalls.AUDIO, callerVideo = call.callerVideo) }
        watch()
        val answer = early
        early = null
        if (answer != null) scope.launch { answer(answer) }
    }

    private fun note(callId: String) {
        seen += callId
        if (seen.size > SEEN_LIMIT) seen.remove(seen.first())
    }

    private fun update(before: TaoCallSession, call: TaoCallObject, host: TaoCallHost) {
        if (before.phase == TaoCallPhase.ENDED) return
        if (before.isUnconfirmed) {
            // Nothing of this call is trusted before its invite, except that it is over.
            when {
                call.isRinging -> scope.launch { confirm(host, call) }
                call.isActive -> finish(before.id, "answered_elsewhere", null)
                else -> finish(before.id, call.endReason ?: "missed", null)
            }
            return
        }
        if (call.revision <= before.serverRevision) return
        change(before.id) { copy(serverRevision = call.revision) }
        adoptVideo(call)
        if (call.isEnded) {
            val reason = call.endReason ?: "hangup"
            finish(before.id, if (before.wasAnswered && reason != "failed") "hangup" else reason, null)
        } else if (call.isActive) {
            change(before.id) { copy(wasAnswered = true) }
            // The callee's answering device is the one whose tracks this side takes from now on.
            if (before.isOutgoing && !call.answeredDeviceId.isNullOrEmpty()) change(before.id) { copy(peerDeviceId = call.answeredDeviceId) }
            if (!before.isOutgoing && call.answeredDeviceId != host.callDeviceId) {
                finish(before.id, "answered_elsewhere", null)
                return
            }
            if (before.phase == TaoCallPhase.CALLING) {
                change(before.id) { copy(phase = TaoCallPhase.CONNECTING) }
                platform?.callDidConnect(session!!)
            }
            videoAnswerIsKnown(before.id)
        }
    }

    /** Reads the account's calls until the current one ends. */
    private fun watch() {
        watching?.cancel()
        watching = scope.launch {
            while (true) {
                delay(TaoCalls.WATCH_INTERVAL_MS)
                if (!isBusy) return@launch
                accountDidChange()
                val now = session ?: return@launch
                // The broker ends a call nobody answers after a minute; without a network nobody says so here.
                if (now.phase == TaoCallPhase.RINGING && clock() - now.startedAt > TaoCalls.RING_LIMIT_MS) finish(now.id, "missed", null)
                host?.takeIf { isBusy }?.let { refresh(it) }
            }
        }
    }

    /** One read of the account's calls. */
    private suspend fun refresh(host: TaoCallHost) {
        if (host.callAccountId == null) return
        val listed = runCatchingCall { TaoCallObject.list(host.callRequest("GET", "/v1/calls")) } ?: return
        apply(host, listed)
    }

    /** The account this call belongs to left the device, was frozen or was wiped: the call is over here, the camera first. Nothing is left to sign a request with, and no line is written. */
    fun accountDidChange() {
        val now = session?.takeIf { it.phase != TaoCallPhase.ENDED } ?: return
        if (host?.callAccountId != now.accountId) endForAccount(host)
    }

    /** `host`'s account cannot call any more. The broker ends its calls itself. */
    fun endForAccount(host: TaoCallHost?) {
        val now = session?.takeIf { it.phase != TaoCallPhase.ENDED && host === this.host } ?: return
        finish(now.id, "hangup", null, writesRecord = false)
    }

    // The room

    /** The call's room, made when it is first needed: the preview of a call that rings out runs before anyone joins. */
    private suspend fun openRoom(callId: String): TaoCallRoom = opening.withLock {
        val now = session?.takeIf { it.id == callId && it.phase != TaoCallPhase.ENDED } ?: throw TaoCallCamera.Stopped()
        room?.let { return it }
        val watcher = Observer(callId)
        val made = rooms.create(now.key, watcher)
        if (!isOn(callId)) {
            withContext(NonCancellable) { made.close() }
            throw TaoCallCamera.Stopped()
        }
        observer = watcher
        room = made
        video.newRoom()
        made
    }

    private suspend fun joinRoom(join: TaoCallJoin, recording: Boolean) {
        val callId = join.call.callId
        val room = openRoom(callId)
        isRecording = recording
        platform?.callWillUse(session!!, microphone = recording, camera = video.isWanted)
        room.connect(join.url, join.token)
        if (!isOn(callId) || this.room !== room) return
        // The other side may have been in the room first: then no event says that it joined.
        room.participants.forEach { participantJoined(callId, it) }
        settleCamera()
        if (recording) startMicrophone(callId, room)
    }

    /** What the room says; one that was left before a rejoin still reports its own end, and is not heard. */
    private inner class Observer(private val callId: String) : TaoCallRoomEvents {
        private val isCurrent: Boolean get() = observer === this
        override fun participantJoined(identity: String?) { if (isCurrent) participantJoined(callId, identity) }
        override fun participantLeft(identity: String?) { if (isCurrent) participantLeft(callId, identity) }
        override fun tracksChanged() { if (isCurrent) tracksChanged(callId) }
        override fun trackArrived(track: TaoCallTrack): Boolean = isCurrent && trackArrived(callId, track)
        override fun connectionChanged(isConnected: Boolean) { if (isCurrent) roomConnectionChanged(callId, isConnected) }
        override fun connectionQuality(identity: String?, isOwn: Boolean, isLost: Boolean) {
            if (isCurrent && (isOwn || isPeer(identity))) connectionLost(callId, isOwn, isLost)
        }
        override fun dataReceived(packet: ByteArray, identity: String) { if (isCurrent) receiveData(callId, packet, identity) }
        override fun disconnected(message: String?, wasClosed: Boolean) { if (isCurrent) roomDisconnected(callId, message, wasClosed) }
        override fun encryptionFailed(state: String) { if (isCurrent && isOn(callId)) problems.value = TaoCallProblem.Encryption(state) }
        override fun cameraLost(camera: TaoCallCameraTrack, message: String) {
            val own = video.camera ?: return
            // A camera that is held anyway comes back with the hold's end.
            if (isCurrent && own.track === camera && video.pauses.isEmpty()) cameraFailed(callId, own, IllegalStateException(message))
        }
    }

    private fun isPeer(identity: String?): Boolean =
        session?.let { TaoCallRoomPolicy.isPeer(identity, it.peerAccountId, it.peerDeviceId) } ?: false

    private val peerIsHere: Boolean get() = room?.participants?.any(::isPeer) ?: false

    /** Someone joined the call's room: only the call's peer counts. */
    private fun participantJoined(callId: String, identity: String?) {
        if (!isOn(callId)) return
        if (!isPeer(identity)) {
            host?.callNote("Someone who is not this call's peer (${identity ?: "no identity"}) is in its room; ignored.")
            return
        }
        peerJoined(callId)
    }

    /** A track arrived: kept only when the room's rule takes it. Subscribing is already by that rule; this is the second look, at what really came. */
    private fun trackArrived(callId: String, track: TaoCallTrack): Boolean {
        if (!isOn(callId)) return false
        if (judge(track) != TaoCallRoomPolicy.Verdict.TAKE) {
            video.told[track.sid] = false
            return false
        }
        peerJoined(callId)
        peerMicrophoneChanged(callId)
        peerCameraChanged(callId)
        return true
    }

    /** The other side is in the room: the call is on, whether or not its microphone works. */
    private fun peerJoined(callId: String) {
        val before = session?.takeIf { it.id == callId && it.phase != TaoCallPhase.ENDED } ?: return
        peerIsBack()
        if (before.phase == TaoCallPhase.CONNECTING || before.phase == TaoCallPhase.CALLING) {
            change(callId) { copy(phase = TaoCallPhase.TALKING, wasAnswered = true, talkingSince = clock()) }
            if (before.phase == TaoCallPhase.CALLING) platform?.callDidConnect(session!!)
        }
        reviewTracks()
        settleCamera()
        peerMicrophoneChanged(callId)
        // "Off" only after a grace: an ordinary track is published a moment after the join.
        peerMicrophone?.cancel()
        peerMicrophone = scope.launch {
            delay(TaoCalls.PEER_MICROPHONE_GRACE_MS)
            peerMicrophoneState()?.let { state -> change(callId) { copy(peerMicrophone = state) } }
        }
    }

    private fun peerMicrophoneChanged(callId: String) {
        val state = peerMicrophoneState() ?: return
        // A join without a track yet is not "off" before the grace is over.
        change(callId) { if (state == TaoCallMicrophone.OFF && peerMicrophone == null) this else copy(peerMicrophone = state) }
    }

    /** Only the peer's frame-encrypted sound counts as a microphone. */
    private fun peerMicrophoneState(): TaoCallMicrophone? {
        val room = room?.takeIf { peerIsHere } ?: return null
        val track = room.tracks.firstOrNull { it.source == TaoCallSource.MICROPHONE && it.isEncrypted && isPeer(it.identity) }
        return if (track == null) TaoCallMicrophone.OFF else if (track.isMuted) TaoCallMicrophone.MUTED else TaoCallMicrophone.ON
    }

    /** Someone left: the call ends when it is the peer. In a call that can have video the peer may only be joining again, for its camera: it gets a moment. */
    private fun participantLeft(callId: String, identity: String?) {
        val now = session?.takeIf { it.id == callId && it.phase == TaoCallPhase.TALKING } ?: return
        if (!isPeer(identity)) return
        if (now.canVideo) waitForPeer(callId) else finish(callId, "hangup", "hangup")
    }

    /** `wasClosed`: the server deleted the room, which the broker does when the call has ended. */
    private fun roomDisconnected(callId: String, message: String?, wasClosed: Boolean) {
        val now = session?.takeIf { it.id == callId && it.phase != TaoCallPhase.ENDED } ?: return
        val problem = message?.let { TaoCallProblem.Other(it) }
        if (wasClosed && now.wasAnswered) finish(callId, "hangup", "hangup") else fail(callId, problem)
    }

    private fun roomConnectionChanged(callId: String, isConnected: Boolean) {
        if (!isLive(callId)) return
        connectionLost(callId, isOwn = true, isLost = !isConnected)
        if (!isConnected) return
        // A quick reconnect subscribes to every track this side has no word about.
        video.told.clear()
        tracksChanged(callId)
        settleMicrophone()
        settleCamera()
    }

    // Ending

    private fun other(error: Exception) = TaoCallProblem.Other(error.message ?: error.javaClass.simpleName)

    private fun fail(callId: String, problem: TaoCallProblem?) {
        val now = session?.takeIf { it.id == callId && it.phase != TaoCallPhase.ENDED } ?: return
        val host = host
        // The broker has the call (a revision) and nobody answered: a decline, a busy callee or the end of the ringing
        // deletes the room, and this side may see that, or fail to join, before it hears why.
        if (host != null && now.isOutgoing && !now.wasAnswered && now.serverRevision > 0) {
            finish(callId, null, null, writesRecord = false)
            learnOutcome(now, problem, host)
            return
        }
        problems.value = problem
        finish(callId, "failed", "failed")
    }

    /**
     * Why a call that is over here ended, from the broker. Everything of the call is released already: only its line
     * and the words on the ended screen wait, and no longer than [TaoCalls.OUTCOME_WAIT_MS].
     */
    private fun learnOutcome(call: TaoCallSession, problem: TaoCallProblem?, host: TaoCallHost) {
        val answer = CompletableDeferred<TaoCallObject?>()
        // On its own: a request that hangs does not notice that it was cancelled, and nobody waits for it.
        val asking = scope.launch {
            answer.complete(runCatchingCall { TaoCallObject.list(host.callRequest("GET", "/v1/calls")) }?.firstOrNull { it.callId == call.id })
        }
        scope.launch {
            val reason = withTimeoutOrNull(TaoCalls.OUTCOME_WAIT_MS) { answer.await() }?.takeIf { it.isEnded }?.endReason
            asking.cancel()
            // The account may have left meanwhile: nothing is written or sent for it.
            if (host.callAccountId != call.accountId) return@launch
            if (reason == null) tellBroker(host, call.id, "failed")
            val outcome = reason ?: "failed"
            if (session?.id == call.id) {
                change(call.id) { copy(outcome = outcome) }
                if (outcome == "failed") problems.value = problem
            }
            runCatchingCall { host.recordCall(TaoCallRecord(call.id, call.media, recordOutcome(outcome)), call.peerAccountId) }
        }
    }

    /**
     * The one way a call ends here: leaves the room, tells the broker when this side ended it, writes the call into
     * the chat when this side placed it, and lingers on screen a moment. The camera goes first, before anything that
     * waits for a network. Without an `outcome` it is not known yet ([learnOutcome]).
     */
    private fun finish(callId: String, outcome: String?, tells: String?, writesRecord: Boolean = true) {
        val before = session?.takeIf { it.id == callId && it.phase != TaoCallPhase.ENDED } ?: return
        val host = host
        val camera = video.camera
        val left = room
        val talked = before.talkingSince?.let { clock() - it }
        val ended = before.withoutVideo().copy(phase = TaoCallPhase.ENDED, outcome = if (talked != null) "answered" else outcome)
        room = null
        observer = null
        isRecording = false
        listOf(watching, peerMicrophone, confirming).forEach { it?.cancel() }
        watching = null; peerMicrophone = null; confirming = null
        data = null
        dataSequence = 0
        agentIdentity = null
        early = null
        video.reset()
        if (alerts.value == TaoCallAlert.CameraInCall) alerts.value = null
        session = ended
        scope.launch(NonCancellable) {
            runCatching { camera?.stop() }
            runCatching { left?.close() }
            runCatching { camera?.finish() }
        }
        if (host != null && tells != null) tellBroker(host, callId, tells)
        platform?.callDidEnd(ended)
        if (host != null && writesRecord && outcome != null && ended.isOutgoing && outcome != "answered_elsewhere") {
            val record = TaoCallRecord(callId, ended.media, if (talked != null) "answered" else recordOutcome(outcome), talked)
            scope.launch { runCatchingCall { host.recordCall(record, ended.peerAccountId) } }
        }
        this.host = null
        lingering?.cancel()
        lingering = scope.launch {
            delay(TaoCalls.ENDED_LINGER_MS)
            if (session?.id == callId && session?.phase == TaoCallPhase.ENDED) session = null
        }
    }

    /** The protocol's outcomes are the broker's end reasons; a hang-up of a call that still rang out reads as `cancelled`. */
    private fun recordOutcome(outcome: String) = when (outcome) {
        "declined", "busy", "cancelled", "missed" -> outcome
        "hangup" -> "cancelled"
        else -> "failed"
    }

    private fun tellBroker(host: TaoCallHost, callId: String, reason: String) {
        scope.launch { runCatchingCall { host.callRequest("POST", "/v1/calls/$callId/end", JSONObject().put("reason", reason)) } }
    }

    private fun clearEnded() {
        lingering?.cancel()
        lingering = null
        if (session?.phase == TaoCallPhase.ENDED) session = null
    }

    private suspend fun <T> runCatchingCall(work: suspend () -> T): T? =
        try { work() } catch (error: CancellationException) { throw error } catch (_: Exception) { null }

    // The person's camera

    /** The call screen's camera button. */
    val offersCamera: Boolean get() = session?.offersCamera == true && devices.hasCamera

    /** The camera button. The first time in a voice call it asks the broker for the permission to publish, which makes the call a video call. */
    suspend fun setCameraOn(on: Boolean) {
        val before = session?.takeIf { it.isLive } ?: return
        if (!on) { turnCameraOff(); return }
        if (!before.offersCamera || video.isWanted || !devices.hasCamera) return
        if (!devices.requestCamera()) { alerts.value = TaoCallAlert.CameraInCall; return }
        val now = session?.takeIf { it.id == before.id && it.offersCamera && !video.isWanted } ?: return
        video.didAskAgain = false
        if (!video.isGranted && now.phase != TaoCallPhase.CALLING) {
            video.isWanted = true
            change(now.id) { copy(camera = TaoCallCameraState.STARTING) }
            noteVideoChange()
            if (!askForVideo(now.id)) {
                if (session?.id == now.id) turnCameraOff()
                return
            }
            // Turned off again while the broker answered.
            if (!isLive(now.id) || !video.isWanted) return
        }
        beginCamera(now.id)
    }

    suspend fun switchCamera() {
        val now = session?.takeIf { it.camera == TaoCallCameraState.ON } ?: return
        val camera = video.camera ?: return
        try {
            camera.switchPosition()
            change(now.id) { copy(isFrontCamera = camera.isFront) }
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            cameraFailed(now.id, camera, error)
        }
    }

    /** Holds the camera or lets it go on; it comes back only when the person had it on. */
    fun pauseCamera(paused: Boolean, reason: TaoCallCameraPause) {
        if (!(if (paused) video.pauses.add(reason) else video.pauses.remove(reason))) return
        session?.takeIf { it.isLive }?.let { now -> change(now.id) { copy(isCameraPaused = video.isWanted && video.pauses.isNotEmpty()) } }
        settleCamera()
    }

    /** A call screen came or went. With none for a moment the camera is held: a screen that failed never leaves a camera on behind it. */
    fun callScreenChanged(isShown: Boolean) {
        video.screens = maxOf(0, video.screens + if (isShown) 1 else -1)
        video.screening?.cancel()
        video.screening = null
        if (video.screens > 0) { pauseCamera(false, TaoCallCameraPause.NO_SCREEN); return }
        holdWithoutScreen()
    }

    private fun holdWithoutScreen() {
        if (session?.isLive != true) return
        video.screening?.cancel()
        video.screening = scope.launch {
            delay(NO_SCREEN_GRACE_MS)
            if (video.screens == 0) pauseCamera(true, TaoCallCameraPause.NO_SCREEN)
        }
    }

    /** Opens the camera for a call the person has just asked it for. */
    private fun beginCamera(callId: String) {
        if (!isLive(callId)) return
        video.isWanted = true
        change(callId) { copy(camera = TaoCallCameraState.STARTING, isCameraPaused = video.pauses.isNotEmpty()) }
        if (video.camera == null) video.camera = TaoCallCamera { openRoom(callId) }
        noteVideoChange()
        settleCamera()
        // The screen may never come up.
        if (video.screens == 0) holdWithoutScreen()
    }

    private fun turnCameraOff() {
        video.isWanted = false
        session?.let { now -> change(now.id) { copy(camera = TaoCallCameraState.OFF, isCameraPaused = false, ownPicture = null) } }
        noteVideoChange()
        settleCamera()
    }

    /** Brings the camera to what the call wants now: capturing or held, and sent once the other side is in the room and can show it. */
    private fun settleCamera() {
        val now = session?.takeIf { it.isLive } ?: return
        val camera = video.camera ?: return
        val capturing = video.isWanted && video.pauses.isEmpty()
        val sends = capturing && video.isGranted && now.canVideo && peerIsHere && room?.isConnected == true
        scope.launch {
            try {
                if (capturing) platform?.callWillUse(now, microphone = isRecording, camera = true)
                camera.apply(capturing, sends)
                cameraSettled(now.id, camera)
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                cameraFailed(now.id, camera, error)
            }
        }
    }

    private fun cameraSettled(callId: String, camera: TaoCallCamera) {
        if (!isLive(callId) || video.camera !== camera || !video.isWanted) return
        change(callId) { copy(camera = TaoCallCameraState.ON, isFrontCamera = camera.isFront, ownPicture = camera.track?.picture) }
        noteVideoChange()
    }

    private fun cameraFailed(callId: String, camera: TaoCallCamera, error: Exception) {
        if (!isLive(callId) || video.camera !== camera || camera.isStopped) return
        if (error is TaoCallNotPermitted && !video.didAskAgain) {
            // A reconnect came back with a token without the camera: asking again is allowed.
            video.didAskAgain = true
            video.isGranted = false
            scope.launch { if (askForVideo(callId)) settleCamera() else giveUpOnCamera(callId) }
            return
        }
        // Held or turned off while it opened: it is closed, which is what was asked for.
        if (!video.isWanted || video.pauses.isNotEmpty()) return
        host?.callNote("The camera could not start: ${error.message ?: error.javaClass.simpleName}")
        giveUpOnCamera(callId)
        say(TaoCallVideoNotice.FAILED)
    }

    private fun giveUpOnCamera(callId: String) {
        if (session?.id != callId) return
        turnCameraOff()
        releaseCamera()
    }

    private fun releaseCamera() {
        val camera = video.camera ?: return
        video.camera = null
        scope.launch(NonCancellable) {
            runCatching { camera.stop() }
            runCatching { camera.finish() }
        }
    }

    // What the broker says about video

    /** Reads the video fields of a call object. `grantsCamera`: it came with a token for this device, which allows the camera in a video call. */
    private fun adoptVideo(call: TaoCallObject, grantsCamera: Boolean = false) {
        val before = session?.takeIf { it.id == call.callId } ?: return
        val now = before.copy(callerVideo = before.callerVideo || call.callerVideo, calleeVideo = before.calleeVideo || call.calleeVideo,
            media = if (call.media == TaoCalls.VIDEO) TaoCalls.VIDEO else before.media)
        if (grantsCamera && now.media == TaoCalls.VIDEO && (if (now.isOutgoing) now.callerVideo else now.calleeVideo)) video.isGranted = true
        session = now
        noteVideoChange()
        if (now.canVideo && !before.canVideo) {
            reviewTracks()
            settleCamera()
        }
    }

    /** The callee answered: a video call to an app without video goes on with voice. */
    private fun videoAnswerIsKnown(callId: String) {
        val now = session?.takeIf { it.id == callId && it.isOutgoing && it.isVideoInvite && it.isLive && !it.canVideo } ?: return
        if (video.didSayUnsupported) return
        video.didSayUnsupported = true
        turnCameraOff()
        releaseCamera()
        if (now.id == callId) say(TaoCallVideoNotice.PEER_UNSUPPORTED)
    }

    /** `POST /v1/calls/{id}/video`, and the camera permission that follows it: LiveKit's word in the room, or joining the room again with the answer's token. */
    private suspend fun askForVideo(callId: String): Boolean {
        val host = host ?: return false
        if (video.isAsking) return false
        video.isAsking = true
        var hasLeftRoom = false
        try {
            suspend fun ask() = TaoCallJoin.fromJson(host.callRequest("POST", "/v1/calls/$callId/video", JSONObject()))
            val answer = ask()
            if (!isLive(callId)) return false
            change(callId) { copy(serverRevision = maxOf(serverRevision, answer.call.revision)) }
            adoptVideo(answer.call)
            if (answer.cameraGranted && cameraPermissionCame(callId)) {
                video.isGranted = true
                return true
            }
            if (!isLive(callId)) return false
            hasLeftRoom = true
            try {
                rejoin(callId, answer)
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                // The token lives a minute, and the way to the room may have failed for a moment: once more.
                if (!isLive(callId)) return false
                val again = ask()
                if (!isLive(callId)) return false
                rejoin(callId, again)
            }
            if (!isLive(callId)) return false
            video.isGranted = true
            settleCamera()
            return true
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            if (!isLive(callId)) return false
            // Out of the room for good: there is no call without one.
            if (hasLeftRoom) fail(callId, other(error)) else videoRefused(callId, error)
            return false
        } finally {
            if (session?.id == callId) video.isAsking = false
        }
    }

    private fun videoRefused(callId: String, error: Exception) {
        when ((error as? TaoServerException)?.code) {
            "call_answered" -> finish(callId, "answered_elsewhere", null)
            "call_ended" -> finish(callId, "hangup", null)
            "video_unsupported" -> say(TaoCallVideoNotice.PEER_UNSUPPORTED)
            else -> {
                host?.callNote("The call could not become a video call: ${error.message ?: error.javaClass.simpleName}")
                say(TaoCallVideoNotice.FAILED)
            }
        }
    }

    private suspend fun cameraPermissionCame(callId: String): Boolean {
        val deadline = clock() + TaoCalls.CAMERA_PERMISSION_WAIT_MS
        while (clock() < deadline && isLive(callId)) {
            if (room?.mayPublishCamera == true) return true
            delay(PERMISSION_POLL_MS)
        }
        return isLive(callId) && room?.mayPublishCamera == true
    }

    /** Leaves the room and joins it again. The camera, when one runs, starts anew in the new room. */
    private suspend fun rejoin(callId: String, join: TaoCallJoin) {
        val before = session?.takeIf { it.id == callId } ?: return
        val camera = video.camera
        video.camera = null
        change(callId) { copy(ownPicture = null) }
        val left = room
        room = null
        observer = null
        video.newRoom()
        withContext(NonCancellable) {
            runCatching { camera?.stop() }
            runCatching { left?.close() }
            runCatching { camera?.finish() }
        }
        if (!isLive(callId)) return
        joinRoom(join, recording = isRecording && !before.isMicrophoneUnavailable)
        if (isLive(callId) && video.isWanted && video.camera == null) beginCamera(callId)
    }

    // The peer's tracks

    /** One track by the room's rule; a refused one is noted once. */
    private fun judge(track: TaoCallTrack): TaoCallRoomPolicy.Verdict {
        val verdict = TaoCallRoomPolicy.verdict(track, isPeer(track.identity), video.held, session?.canVideo ?: false)
        if (verdict == TaoCallRoomPolicy.Verdict.TAKE) { video.held[track.source] = track.sid; return verdict }
        if (verdict == TaoCallRoomPolicy.Verdict.NOT_YET || !video.refused.add(track.sid)) return verdict
        host?.callNote(when (verdict) {
            TaoCallRoomPolicy.Verdict.NOT_PEER -> "A track from ${track.identity ?: "no identity"}, who is not this call's peer, was not played."
            TaoCallRoomPolicy.Verdict.NOT_ENCRYPTED -> "The peer's ${if (track.source == TaoCallSource.CAMERA) "video" else "audio"} arrived not encrypted and was not played."
            TaoCallRoomPolicy.Verdict.SOURCE -> "The peer published something that is neither its microphone nor its camera; it was not played."
            else -> "The peer published a second ${if (track.source == TaoCallSource.CAMERA) "camera" else "microphone"}; it was not played."
        })
        return verdict
    }

    /** Subscribes to what the rule takes and to nothing else. The refusal is said to LiveKit too: a quick reconnect subscribes to every track this side has no word about. */
    private fun reviewTracks() {
        val room = room?.takeIf { session?.isLive == true } ?: return
        val published = room.tracks.sortedBy { it.sid }
        val present = published.filter { isPeer(it.identity) }.mapTo(HashSet()) { it.sid }
        video.held.values.retainAll(present)
        for (track in published) {
            val isTaken = judge(track) == TaoCallRoomPolicy.Verdict.TAKE
            if (video.told.put(track.sid, isTaken) != isTaken) room.setSubscribed(track.sid, isTaken)
        }
    }

    private fun tracksChanged(callId: String) {
        if (!isOn(callId)) return
        reviewTracks()
        peerMicrophoneChanged(callId)
        peerCameraChanged(callId)
    }

    /** The peer's camera was subscribed, muted or taken away. */
    private fun peerCameraChanged(callId: String) {
        // A peer that is away for a moment keeps its place on the screen.
        val before = session?.takeIf { it.id == callId && it.isLive && !it.isPeerAway } ?: return
        val track = video.held[TaoCallSource.CAMERA]?.let { sid -> room?.tracks?.firstOrNull { it.sid == sid && isPeer(it.identity) } }
        val state = when {
            track == null -> TaoCallPeerCamera.NONE
            track.isMuted -> TaoCallPeerCamera.OFF
            track.picture != null -> TaoCallPeerCamera.ON
            // Published and not here yet: what shows stays.
            before.peerCamera == TaoCallPeerCamera.ON -> TaoCallPeerCamera.OFF
            else -> before.peerCamera
        }
        change(callId) { copy(peerCamera = state, peerPicture = track?.picture.takeIf { state == TaoCallPeerCamera.ON }) }
        if (state == before.peerCamera) return
        if (state == TaoCallPeerCamera.ON && !video.hadPeerPicture) {
            video.hadPeerPicture = true
            if (!before.isVideoInvite && before.camera == TaoCallCameraState.OFF) say(TaoCallVideoNotice.PEER_STARTED)
        }
        noteVideoChange()
    }

    // The connection

    /** The peer is in the room: it is back, if it was away. A video call's caller asks the broker at once whether the other side can do video, rather than at the next poll. */
    private fun peerIsBack() {
        video.away?.cancel()
        video.away = null
        val now = session ?: return
        if (now.isPeerAway) change(now.id) { copy(isPeerAway = false) }
        val host = host ?: return
        if (!now.isOutgoing || !now.isVideoInvite || now.canVideo || video.didSayUnsupported || video.isRefreshing) return
        video.isRefreshing = true
        scope.launch {
            try { refresh(host) } finally { video.isRefreshing = false }
        }
    }

    /** The peer left the room of a call that can have video: it gets a moment to join again; the broker is asked meanwhile, since a peer that hung up leaves in the same way. */
    private fun waitForPeer(callId: String) {
        val now = session?.takeIf { it.id == callId && !it.isPeerAway } ?: return
        change(callId) { copy(isPeerAway = true, peerPicture = null,
            peerCamera = if (now.peerCamera == TaoCallPeerCamera.ON) TaoCallPeerCamera.OFF else now.peerCamera) }
        noteVideoChange()
        val deadline = clock() + peerReturnWindowMs
        video.away?.cancel()
        video.away = scope.launch {
            // The reading does not hold up the end of the wait.
            val asking = launch {
                while (true) {
                    host?.let { refresh(it) }
                    delay(PEER_RETURN_POLL_MS)
                }
            }
            delay(deadline - clock())
            asking.cancel()
            if (session?.id == callId && session?.isPeerAway == true) finish(callId, "hangup", "hangup")
        }
    }

    /** After [TaoCalls.PICTURE_LOST_GRACE_MS] without a connection on either side the picture is paused on screen. */
    private fun connectionLost(callId: String, isOwn: Boolean, isLost: Boolean) {
        if (!isLive(callId)) return
        if (isLost) video.lost += isOwn else video.lost -= isOwn
        if (video.lost.isEmpty()) {
            video.losing?.cancel()
            video.losing = null
            change(callId) { copy(isPeerPicturePaused = false) }
            return
        }
        if (video.losing != null) return
        video.losing = scope.launch {
            delay(TaoCalls.PICTURE_LOST_GRACE_MS)
            if (isLive(callId)) change(callId) { copy(isPeerPicturePaused = true) }
        }
    }

    // Words and the platform

    private fun say(notice: TaoCallVideoNotice) {
        val now = session?.takeIf { it.isLive } ?: return
        change(now.id) { copy(videoNotice = notice) }
        video.noticing?.cancel()
        video.noticing = scope.launch {
            delay(TaoCalls.VIDEO_NOTICE_MS)
            change(now.id) { if (videoNotice == notice) copy(videoNotice = null) else this }
        }
    }

    private fun noteVideoChange() {
        val now = session?.takeIf { it.phase != TaoCallPhase.ENDED } ?: return
        val shown = now.media to now.hasPicture
        if (shown == video.shown) return
        video.shown = shown
        platform?.callVideoDidChange(now)
    }

    private companion object {
        const val NO_SCREEN_GRACE_MS = 700L
        const val PERMISSION_POLL_MS = 50L
        const val PEER_RETURN_POLL_MS = 500L
        const val PUSH_RETRY_MS = 1_000L
        const val SEEN_LIMIT = 200
    }
}
