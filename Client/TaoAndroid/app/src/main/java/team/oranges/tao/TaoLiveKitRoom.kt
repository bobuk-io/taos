package team.oranges.tao

import android.content.Context
import android.view.View
import io.livekit.android.AudioOptions
import io.livekit.android.AudioType
import io.livekit.android.ConnectOptions
import io.livekit.android.LiveKit
import io.livekit.android.LiveKitOverrides
import io.livekit.android.RoomOptions
import io.livekit.android.annotations.Beta
import io.livekit.android.audio.NoAudioHandler
import io.livekit.android.e2ee.E2EEOptions
import io.livekit.android.e2ee.E2EEState
import io.livekit.android.events.DisconnectReason
import io.livekit.android.events.RoomEvent
import io.livekit.android.events.collect
import io.livekit.android.renderer.TextureViewRenderer
import io.livekit.android.room.Room
import io.livekit.android.room.participant.AudioTrackPublishOptions
import io.livekit.android.room.participant.ConnectionQuality
import io.livekit.android.room.participant.LocalParticipant
import io.livekit.android.room.participant.Participant
import io.livekit.android.room.participant.VideoTrackPublishOptions
import io.livekit.android.room.track.AudioTrack
import io.livekit.android.room.track.CameraPosition
import io.livekit.android.room.track.DataPublishReliability
import io.livekit.android.room.track.LocalAudioTrack
import io.livekit.android.room.track.LocalTrackPublication
import io.livekit.android.room.track.LocalVideoTrack
import io.livekit.android.room.track.LocalVideoTrackOptions
import io.livekit.android.room.track.RemoteTrackPublication
import io.livekit.android.room.track.Track
import io.livekit.android.room.track.VideoCodec
import io.livekit.android.room.track.VideoEncoding
import io.livekit.android.room.track.VideoPreset169
import io.livekit.android.room.track.VideoTrack
import io.livekit.android.room.track.video.CameraCapturerWithSize
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import livekit.org.webrtc.CameraVideoCapturer
import livekit.org.webrtc.RendererCommon
import livekit.org.webrtc.VideoCapturer
import livekit.org.webrtc.VideoFrame
import livekit.org.webrtc.VideoSink

/** Makes LiveKit rooms with frame encryption under the call key (docs/protocol.md "Calls"). */
internal class TaoLiveKitRooms(
    context: Context,
    /** The engine's scope: every event is handed over on its dispatcher. */
    private val scope: CoroutineScope,
    /** Stands in for the device's camera in tests; null opens the real one. */
    private val capturer: (() -> VideoCapturer)? = null
) : TaoCallRooms {
    private val app = context.applicationContext

    override suspend fun create(key: String, events: TaoCallRoomEvents): TaoCallRoom = withContext(Dispatchers.Default) {
        // Loads WebRTC; the key provider below needs it before the room exists.
        LiveKit.init(app)
        val room = LiveKit.create(
            app,
            // PBKDF2 over the UTF-8 bytes of the shared key with LiveKit's own salt: what the Apple clients' `.sharedKey` does.
            RoomOptions(adaptiveStream = true, dynacast = false, e2eeOptions = E2EEOptions(sharedKey = key)),
            // The sound's route, mode and focus are the app's (TaoCallAudio.kt), so LiveKit moves nothing.
            LiveKitOverrides(audioOptions = AudioOptions(audioOutputType = AudioType.CallAudioType(), audioHandler = NoAudioHandler()))
        )
        TaoLiveKitRoom(room, scope, events, capturer)
    }
}

/**
 * One LiveKit room. LiveKit publishes this device's tracks again by itself after a full reconnect, and says that
 * it is connected before it has: publishing or enabling a track meanwhile would make two senders of it, of which
 * only the last gets the frame encryption. So each of the two local tracks has one owner here, whose steps wait
 * until LiveKit has put the track back, and a track gives neither sound nor picture while it is not known to be
 * published ([settleGates]).
 */
internal class TaoLiveKitRoom(
    internal val room: Room,
    private val scope: CoroutineScope,
    private val events: TaoCallRoomEvents,
    private val capturer: (() -> VideoCapturer)?
) : TaoCallRoom {
    internal val gate = TaoCallTrackGate(room)

    // Nothing at all is heard until the peer's microphone was taken ([arrived]).
    init { room.setSpeakerMute(true) }

    private val local: LocalParticipant get() = room.localParticipant
    private var collector: Job? = null
    private val microphoneStep = Mutex()
    private val cameraStep = Mutex()
    @Volatile private var microphone: LocalAudioTrack? = null
    /** The person's word, for the sound and for the picture; the tracks follow it at once. */
    @Volatile private var microphoneWanted = false
    @Volatile private var microphonePublished = false
    @Volatile private var camera: Camera? = null
    @Volatile private var cameraWanted = false
    @Volatile private var cameraPublished = false
    @Volatile private var isClosed = false
    private val cameras = java.util.concurrent.CopyOnWriteArrayList<Camera>()

    override val isConnected: Boolean get() = room.state == Room.State.CONNECTED
    override val localIdentity: String? get() = local.identity?.value
    override val participants: List<String> get() = room.remoteParticipants.values.mapNotNull { it.identity?.value }

    override val tracks: List<TaoCallTrack> get() = room.remoteParticipants.values.flatMap { participant ->
        participant.trackPublications.values.filterIsInstance<RemoteTrackPublication>().map { describe(it, participant) }
    }

    override val mayPublishCamera: Boolean get() {
        val permissions = local.permissions ?: return false
        return permissions.canPublish && (permissions.canPublishSources.isEmpty() || Track.Source.CAMERA in permissions.canPublishSources)
    }

    override suspend fun connect(url: String, token: String) {
        listen()
        withContext(Dispatchers.IO) { room.connect(url, token, ConnectOptions(autoSubscribe = false)) }
        sealData()
    }

    /** Android's LiveKit leaves the data channel open even in an encrypted room; Apple's seals it. */
    @OptIn(Beta::class)
    private fun sealData() { room.e2eeManager?.dataChannelEncryptionEnabled = true }

    override fun setSubscribed(sid: String, subscribed: Boolean) {
        remote(sid)?.setSubscribed(subscribed)
    }

    // The microphone

    override suspend fun setMicrophone(on: Boolean): Boolean {
        // Muting does not wait for a reconnect or a publish under way.
        microphoneWanted = on
        settleGates()
        return microphoneStep.withLock {
            withContext(Dispatchers.IO) {
                val wanted = microphoneWanted
                val track = microphone
                if (track != null && microphonePublished) awaitRepublishing(track, Track.Source.MICROPHONE)
                val publication = track?.let { publicationOf(it) }
                when {
                    publication != null -> publication.muted = !wanted
                    wanted -> publishMicrophone()
                }
                settleGates()
                microphone?.let { publicationOf(it) != null } ?: !wanted
            }
        }
    }

    private suspend fun publishMicrophone() {
        if (!awaitConnected()) return
        val track = microphone ?: local.createAudioTrack(MICROPHONE_NAME).also { microphone = it }
        track.enabled = false
        val isPublished = try {
            local.publishAudioTrack(track, AudioTrackPublishOptions(name = MICROPHONE_NAME, source = Track.Source.MICROPHONE))
        } catch (error: kotlinx.coroutines.CancellationException) { throw error } catch (_: Exception) { false }
        microphonePublished = isPublished
        if (isPublished) publicationOf(track)?.muted = !microphoneWanted
    }

    // The camera

    override suspend fun openCamera(): TaoCallCameraTrack = withContext(Dispatchers.IO) {
        val options = LocalVideoTrackOptions(position = CameraPosition.FRONT, captureParams = VideoPreset169.H720.capture)
        val track = capturer?.let { local.createVideoTrack(CAMERA_NAME, it(), options) } ?: local.createVideoTrack(CAMERA_NAME, options)
        Camera(track).also(cameras::add)
    }

    override suspend fun sendCamera(camera: TaoCallCameraTrack) {
        val own = camera as Camera
        cameraWanted = true
        cameraStep.withLock {
            withContext(Dispatchers.IO) {
                if (cameraPublished) awaitRepublishing(own.track, Track.Source.CAMERA)
                val publication = publicationOf(own.track)
                if (publication != null) {
                    publication.muted = !cameraWanted
                } else if (cameraWanted) {
                    if (!awaitConnected()) return@withContext
                    if (!mayPublishCamera) throw TaoCallNotPermitted()
                    // One camera, ever: one that failed and was opened anew takes the first one's place.
                    this@TaoLiveKitRoom.camera?.takeIf { it !== own }?.let { local.unpublishTrack(it.track) }
                    this@TaoLiveKitRoom.camera = own
                    own.track.enabled = false
                    cameraPublished = local.publishVideoTrack(own.track, VideoTrackPublishOptions(
                        name = CAMERA_NAME, videoEncoding = VideoEncoding(CAMERA_BITRATE, CAMERA_FPS), simulcast = false,
                        videoCodec = VideoCodec.VP8.codecName, source = Track.Source.CAMERA))
                    check(cameraPublished) { "the camera could not be published" }
                    publicationOf(own.track)?.muted = !cameraWanted
                }
                settleGates()
            }
        }
    }

    override suspend fun holdCamera(camera: TaoCallCameraTrack) {
        val own = camera as Camera
        cameraWanted = false
        settleGates()
        cameraStep.withLock {
            withContext(Dispatchers.IO) {
                if (cameraPublished) awaitRepublishing(own.track, Track.Source.CAMERA)
                publicationOf(own.track)?.muted = true
                settleGates()
            }
        }
    }

    override suspend fun send(packet: ByteArray, topic: String, to: String) {
        local.publishData(packet, DataPublishReliability.RELIABLE, topic, listOf(Participant.Identity(to)))
    }

    private val closing = Mutex()
    private var isReleased = false

    /** Safe to call twice: the native objects go only once. */
    override suspend fun close() {
        isClosed = true
        microphoneWanted = false
        cameraWanted = false
        settleGates()
        collector?.cancel()
        withContext(NonCancellable + Dispatchers.IO) {
            closing.withLock { if (isReleased) return@withContext; isReleased = true }
            cameras.forEach { it.stop() }
            runCatching { releaseCryptors() }
            // Leaves, disposes of the published tracks, and closes the peer connections.
            runCatching { room.disconnect() }
            // A track that never was published is still this side's.
            runCatching { microphone?.dispose() }
            cameras.forEach { runCatching { it.track.dispose() } }
            runCatching { room.release() }
        }
    }

    /**
     * LiveKit forgets its frame cryptors when it disconnects, and their threads then report to a WebRTC that
     * [Room.release] has already freed, which crashes the process. So each is disposed of first: this device's
     * tracks leave the connection before their cryptors go, and the peer's are silent.
     */
    private fun releaseCryptors() {
        local.trackPublications.values.mapNotNull { it.track }.forEach { local.unpublishTrack(it) }
        val manager = room.e2eeManager ?: return
        for (participant in room.remoteParticipants.values) for (publication in participant.trackPublications.values) {
            val track = publication.track ?: continue
            track.enabled = false
            manager.removeSubscribedTrack(track, publication, participant, room)
        }
    }

    // LiveKit's own republishing

    private fun publicationOf(track: Track): LocalTrackPublication? =
        local.trackPublications.values.firstOrNull { it.track === track } as? LocalTrackPublication

    private suspend fun awaitConnected(): Boolean {
        if (isConnected) return true
        withTimeoutOrNull(CONNECTED_WAIT_MS) { while (!isConnected && !isClosed) delay(POLL_MS) }
        return isConnected && !isClosed
    }

    /**
     * After a full reconnect the published tracks are down until LiveKit has published them again, except muted
     * ones, which it leaves out. Waits until this one is back or has had its time.
     */
    private suspend fun awaitRepublishing(track: Track, source: Track.Source) {
        if (publicationOf(track) != null && isConnected) return
        val wasMuted = if (source == Track.Source.MICROPHONE) mutedAtLoss.microphone else mutedAtLoss.camera
        if (!awaitConnected()) return
        withTimeoutOrNull(if (wasMuted) MUTED_REPUBLISH_WAIT_MS else REPUBLISH_WAIT_MS) {
            while (publicationOf(track) == null && !isClosed) delay(POLL_MS)
        }
        if (publicationOf(track) == null) {
            if (source == Track.Source.MICROPHONE) microphonePublished = false else cameraPublished = false
        }
    }

    private class MutedAtLoss { @Volatile var microphone = false; @Volatile var camera = false }
    private val mutedAtLoss = MutedAtLoss()

    /** Sound and picture leave only through a published track, whose sender has its encryption, and only while the person wants them. */
    private fun settleGates() {
        microphone?.let { runCatching { it.enabled = microphoneWanted && !isClosed && publicationOf(it) != null } }
        camera?.let { runCatching { it.track.enabled = cameraWanted && !isClosed && publicationOf(it.track) != null } }
    }

    // Events

    private fun listen() {
        // Off the main thread, so that a track that came unasked is silent before the engine has even heard of it.
        collector = scope.launch(Dispatchers.Default, CoroutineStart.UNDISPATCHED) { room.events.collect { take(it) } }
    }

    private fun onEngine(work: TaoCallRoomEvents.() -> Unit) { scope.launch { if (!isClosed) events.work() } }

    private fun take(event: RoomEvent) {
        when (event) {
            is RoomEvent.ParticipantConnected -> event.participant.identity?.value.let { onEngine { participantJoined(it) } }
            is RoomEvent.ParticipantDisconnected -> event.participant.identity?.value.let { onEngine { participantLeft(it) } }
            is RoomEvent.TrackSubscribed -> arrived(event)
            is RoomEvent.TrackPublished -> if (event.participant is LocalParticipant) settleGates() else onEngine { tracksChanged() }
            is RoomEvent.TrackUnpublished -> if (event.participant is LocalParticipant) {
                (event.publication as? LocalTrackPublication)?.let {
                    if (it.source == Track.Source.CAMERA) mutedAtLoss.camera = it.muted else mutedAtLoss.microphone = it.muted
                }
                settleGates()
            } else onEngine { tracksChanged() }
            is RoomEvent.TrackUnsubscribed -> onEngine { tracksChanged() }
            is RoomEvent.TrackMuted -> if (event.participant !is LocalParticipant) onEngine { tracksChanged() }
            is RoomEvent.TrackUnmuted -> if (event.participant !is LocalParticipant) onEngine { tracksChanged() }
            is RoomEvent.Reconnecting -> onEngine { connectionChanged(false) }
            is RoomEvent.Connected -> onEngine { catchUp() }
            is RoomEvent.Reconnected -> { sealData(); onEngine { connectionChanged(true); catchUp() } }
            is RoomEvent.ConnectionQualityChanged -> {
                val isOwn = event.participant is LocalParticipant
                val identity = event.participant.identity?.value
                val isLost = event.quality == ConnectionQuality.LOST
                onEngine { connectionQuality(identity, isOwn, isLost) }
            }
            is RoomEvent.DataReceived -> if (event.topic == TaoCallData.TOPIC) {
                // LiveKit looks the sender up by a field that a packet the Apple clients sealed does not have, and then
                // names nobody. The packet itself knows: it opens under its sender's identity alone, so each is offered.
                val senders = event.participant?.identity?.value?.let(::listOf) ?: participants
                onEngine { senders.forEach { dataReceived(event.data, it) } }
            }
            is RoomEvent.Disconnected -> {
                val wasClosed = event.reason == DisconnectReason.ROOM_DELETED || event.reason == DisconnectReason.ROOM_CLOSED
                val message = event.error?.message ?: event.reason.name.lowercase().replace('_', ' ')
                onEngine { disconnected(message, wasClosed) }
            }
            is RoomEvent.TrackE2EEStateEvent -> if (event.state in FAILED_STATES) event.state.name.let { onEngine { encryptionFailed(it.lowercase()) } }
            else -> Unit
        }
    }

    /**
     * LiveKit's Android SDK keeps quiet about tracks that were published while the media connection was still coming
     * up, though it lists them: without this second look such a peer would never be heard.
     */
    private fun TaoCallRoomEvents.catchUp() {
        participants.forEach { participantJoined(it) }
        tracksChanged()
    }

    /** A track plays only once the engine has taken it. */
    private fun arrived(event: RoomEvent.TrackSubscribed) {
        val publication = event.publication as? RemoteTrackPublication ?: return
        event.track.enabled = false
        val track = describe(publication, event.participant)
        if (!track.isEncrypted) publication.setSubscribed(false)
        onEngine {
            if (!trackArrived(track) || !track.isEncrypted) return@onEngine publication.setSubscribed(false)
            when (val taken = event.track) {
                is AudioTrack -> { gate.allow(taken.rtcTrack); room.setSpeakerMute(false) }
                else -> taken.enabled = true
            }
        }
    }

    private fun remote(sid: String): RemoteTrackPublication? =
        room.remoteParticipants.values.firstNotNullOfOrNull { it.trackPublications[sid] as? RemoteTrackPublication }

    private val pictures = java.util.WeakHashMap<Track, Picture>()

    private fun describe(publication: RemoteTrackPublication, participant: Participant) = TaoCallTrack(
        sid = publication.sid,
        identity = participant.identity?.value,
        source = when {
            publication.source == Track.Source.MICROPHONE && publication.kind == Track.Kind.AUDIO -> TaoCallSource.MICROPHONE
            publication.source == Track.Source.CAMERA && publication.kind == Track.Kind.VIDEO -> TaoCallSource.CAMERA
            else -> TaoCallSource.OTHER
        },
        isEncrypted = publication.encryptionType != livekit.LivekitModels.Encryption.Type.NONE,
        isMuted = publication.muted,
        picture = (publication.track as? VideoTrack)?.takeIf { publication.subscribed }?.let { track ->
            synchronized(pictures) { pictures.getOrPut(track) { Picture(track) } }
        }
    )

    /** A track's picture: its size comes with the first decoded frame. */
    private inner class Picture(private val track: VideoTrack) : TaoCallPicture, VideoSink {
        override val size = MutableStateFlow<TaoPictureSize?>(null)

        init { runCatching { track.addRenderer(this) } }

        override fun onFrame(frame: VideoFrame) {
            val next = TaoPictureSize(frame.rotatedWidth, frame.rotatedHeight)
            if (size.value != next) size.value = next
        }

        override fun createView(context: Context, mirrored: Boolean): View = TextureViewRenderer(context).also { view ->
            room.initVideoRenderer(view)
            view.setScalingType(RendererCommon.ScalingType.SCALE_ASPECT_FILL)
            view.setMirror(mirrored)
            runCatching { track.addRenderer(view) }
        }

        override fun releaseView(view: View) {
            view as TextureViewRenderer
            runCatching { track.removeRenderer(view) }
            view.release()
        }
    }

    /** This device's camera. */
    private inner class Camera(val track: LocalVideoTrack) : TaoCallCameraTrack {
        override val picture: TaoCallPicture = Picture(track)
        @Volatile override var isCapturing = false
            private set
        override val isFront: Boolean get() = track.options.position != CameraPosition.BACK
        @Volatile private var firstFrame: CompletableDeferred<Unit>? = null

        private val cameraEvents = object : CameraVideoCapturer.CameraEventsHandler {
            override fun onCameraError(description: String?) = lost(description ?: "camera error")
            override fun onCameraDisconnected() = lost("the camera was taken by another app")
            override fun onCameraFreezed(description: String?) = lost(description ?: "the camera froze")
            override fun onCameraOpening(name: String?) = Unit
            override fun onFirstFrameAvailable() { firstFrame?.complete(Unit) }
            override fun onCameraClosed() = Unit
        }

        init { (track.capturer as? CameraCapturerWithSize)?.cameraEventsDispatchHandler?.registerHandler(cameraEvents) }

        private fun lost(message: String) {
            val waiting = firstFrame
            if (waiting != null && !waiting.isCompleted) { waiting.completeExceptionally(IllegalStateException(message)); return }
            if (isCapturing) onEngine { cameraLost(this@Camera, message) }
        }

        override suspend fun start() {
            if (isCapturing) return
            val opened = CompletableDeferred<Unit>()
            withContext(Dispatchers.IO) {
                check(!isClosed && !isReleased(track)) { "the room is closed" }
                firstFrame = opened
                isCapturing = true
                track.startCapture()
                if (track.capturer !is CameraCapturerWithSize) opened.complete(Unit)
                try {
                    withTimeoutOrNull(CAMERA_OPEN_WAIT_MS) { opened.await() } ?: error("the camera did not open")
                } catch (error: Exception) {
                    stop()
                    throw error
                }
                // Closed while it opened: the closing may have come before this capture.
                if (isClosed) stop()
            }
        }

        override suspend fun stop() = withContext(NonCancellable + Dispatchers.IO) {
            isCapturing = false
            // An opening under way has nothing to wait for any more.
            firstFrame?.completeExceptionally(IllegalStateException("the camera was closed"))
            // LiveKit disposes of a published track by itself when the server ends the room.
            if (!isReleased(track)) runCatching { track.stopCapture() }
            Unit
        }

        override suspend fun switchPosition() {
            if (!isCapturing) return
            val target = if (isFront) CameraPosition.BACK else CameraPosition.FRONT
            withContext(Dispatchers.IO) {
                track.switchCamera(position = target)
                // The options follow the first frame of the other camera.
                withTimeoutOrNull(CAMERA_OPEN_WAIT_MS) { while (isCapturing && track.options.position != target) delay(POLL_MS) }
            }
        }
    }

    private fun isReleased(track: LocalVideoTrack) = track.rtcTrack.isDisposed

    private companion object {
        const val MICROPHONE_NAME = "microphone"
        const val CAMERA_NAME = "camera"
        /** VP8, 720p, 30 frames a second, one layer: two people need no simulcast. */
        const val CAMERA_BITRATE = 1_700_000
        const val CAMERA_FPS = 30
        const val POLL_MS = 50L
        const val CONNECTED_WAIT_MS = 15_000L
        const val REPUBLISH_WAIT_MS = 10_000L
        const val MUTED_REPUBLISH_WAIT_MS = 1_000L
        const val CAMERA_OPEN_WAIT_MS = 8_000L
        val FAILED_STATES = setOf(E2EEState.DECRYPTION_FAILED, E2EEState.ENCRYPTION_FAILED, E2EEState.MISSING_KEY, E2EEState.INTERNAL_ERROR)
    }
}
