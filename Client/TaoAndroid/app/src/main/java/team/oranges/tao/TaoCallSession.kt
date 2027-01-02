package team.oranges.tao

import org.json.JSONObject

/*
 * One call as this device sees it, and what the engine needs from the rest of the app: the account it is made
 * with (TaoCallHost), the microphone, the camera and their permissions (TaoCallDevices), and the phone's own
 * surface for calls (TaoCallPlatform).
 */

internal enum class TaoCallPhase {
    /** This side is calling and the other one rings. */
    CALLING,
    /** The other side is calling and this one rings. */
    RINGING,
    /** Answered; the sound is on its way. */
    CONNECTING,
    TALKING,
    ENDED
}

/** The other side's microphone as the room shows it. */
internal enum class TaoCallMicrophone {
    ON,
    /** It muted itself. */
    MUTED,
    /** In the room with no microphone track: its access is off, or its device failed. */
    OFF
}

/** This device's own camera in the call. */
internal enum class TaoCallCameraState { OFF, STARTING, ON }

/** The other side's camera as the room shows it. */
internal enum class TaoCallPeerCamera {
    /** It never turned one on, or took it back. */
    NONE,
    /** Turned off for now: its avatar shows. */
    OFF,
    ON
}

/** A line over the pictures for a few seconds. */
internal enum class TaoCallVideoNotice { PEER_STARTED, PEER_UNSUPPORTED, FAILED }

/** Why the camera is held although the person has it on. */
internal enum class TaoCallCameraPause {
    BACKGROUND,
    APP_LOCK,
    /** No call screen is on show: a camera nobody sees the controls of does not run. */
    NO_SCREEN,
    /** The phone gave the sound to another call. */
    ON_HOLD
}

/** What went wrong, for the status line; the words are the screen's. */
internal sealed interface TaoCallProblem {
    /** One ringing call per pair. */
    data class AlreadyRinging(val name: String) : TaoCallProblem
    data class Blocked(val name: String) : TaoCallProblem
    data object Frozen : TaoCallProblem
    data class Encryption(val state: String) : TaoCallProblem
    data class Other(val message: String) : TaoCallProblem
}

/** What stands in the way of a tap, until the person has read it. */
internal sealed interface TaoCallAlert {
    /** Nothing was placed: nobody would hear this side. */
    data object Microphone : TaoCallAlert
    /** Nothing was placed: the alert offers a voice call instead. */
    data class CameraPlacing(val accountId: String, /** The account of this device that calls. */ val from: String) : TaoCallAlert
    data object CameraInCall : TaoCallAlert
}

internal data class TaoCallSession(
    val id: String,
    /** The account of this device the call belongs to. */
    val accountId: String,
    val peerAccountId: String,
    val peerName: String,
    /** The peer's device in the room, once known: the caller's of an incoming call, the answering one of an outgoing call. Until then any device of the peer's account counts. */
    val peerDeviceId: String?,
    val isOutgoing: Boolean,
    val phase: TaoCallPhase,
    /** The call key; empty while a call that a push announced waits for its invite. */
    val key: String,
    /** By the engine's clock. */
    val startedAt: Long,
    /** When the two sides started to hear each other, by the engine's clock. */
    val talkingSince: Long? = null,
    val isMuted: Boolean = false,
    /** The person took a call a push announced, whose invite is still on its way. */
    val isAnswering: Boolean = false,
    /** How it ended: an `end_reason`, `answered_elsewhere`, or `answered` for a finished talk. */
    val outcome: String? = null,
    val serverRevision: Long = 0,
    val wasAnswered: Boolean = false,
    /** This device cannot record (the access is off, or could not be asked for on a locked phone): the call goes on, but the other side does not hear this one. */
    val isMicrophoneUnavailable: Boolean = false,
    /** Null until the room has said. */
    val peerMicrophone: TaoCallMicrophone? = null,
    /** The other side is a bot that talks; null for a person, always. */
    val agent: TaoCallAgent? = null,
    /** The invite said `video`: what rings, and what the words say. Never a reason to start a camera. */
    val isVideoInvite: Boolean = false,
    /** The call object's `media`: `audio` becomes `video` with the first camera, and stays so. */
    val media: String = TaoCalls.AUDIO,
    /** Which sides said that they can show and send video. */
    val callerVideo: Boolean = false,
    val calleeVideo: Boolean = false,
    val camera: TaoCallCameraState = TaoCallCameraState.OFF,
    /** The camera is on, and held for a moment: the app is in the background or locked. */
    val isCameraPaused: Boolean = false,
    val isFrontCamera: Boolean = true,
    val peerCamera: TaoCallPeerCamera = TaoCallPeerCamera.NONE,
    /** The other side left the room of a video call and may come back ([TaoCalls.PEER_RETURN_WINDOW_MS]). */
    val isPeerAway: Boolean = false,
    /** The connection is lost for more than a moment: the last picture is blurred. */
    val isPeerPicturePaused: Boolean = false,
    val videoNotice: TaoCallVideoNotice? = null,
    /** The pictures the call screen draws. */
    val peerPicture: TaoCallPicture? = null,
    val ownPicture: TaoCallPicture? = null,
    /** What the other side showed during the call (docs/protocol.md "Messages in a call"), the newest last. */
    val shown: List<TaoWalkieArtifact> = emptyList()
) {
    /** Either side may turn its camera on. */
    val canVideo: Boolean get() = callerVideo && calleeVideo
    val isLive: Boolean get() = phase == TaoCallPhase.CALLING || phase == TaoCallPhase.CONNECTING || phase == TaoCallPhase.TALKING
    /** Announced by a push; its invite has not been read and verified yet. */
    val isUnconfirmed: Boolean get() = key.isEmpty()

    /** A camera button: in a call where both can do video, and in a video call this side placed, before the other side's answer is known. */
    val offersCamera: Boolean get() = isLive && (canVideo || camera != TaoCallCameraState.OFF || (phase == TaoCallPhase.CALLING && isVideoInvite))
    val hasPicture: Boolean get() = camera != TaoCallCameraState.OFF || peerCamera == TaoCallPeerCamera.ON
    /** The call screen shows pictures instead of the big avatar. */
    val showsVideo: Boolean get() = isLive && (camera != TaoCallCameraState.OFF || peerCamera != TaoCallPeerCamera.NONE)

    fun withoutVideo() = copy(camera = TaoCallCameraState.OFF, isCameraPaused = false, peerCamera = TaoCallPeerCamera.NONE, isPeerAway = false,
        isPeerPicturePaused = false, videoNotice = null, peerPicture = null, ownPicture = null)

    /** Without the key and the pictures. */
    override fun toString() = "TaoCallSession($id, ${if (isOutgoing) "outgoing" else "incoming"}, $phase, $media, outcome=$outcome)"
}

internal data class TaoCallPeer(val accountId: String, val name: String,
                                /** A bot has no camera and sees none (docs/client.md "Video calls"). */
                                val isBot: Boolean = false)

/** The caller's key could not be had now: the invite is neither good nor bad yet, and is read again with the next list. */
internal class TaoCallerUnchecked : Exception()

/** The account a call is made with. Several may share one engine: a call never outlives its own. */
internal interface TaoCallHost {
    /** Null while there is no account, or it cannot call (frozen, off the network). */
    val callAccountId: String?
    val callDeviceId: String
    /** `GET /v1/server-info` lists `calls-video`. */
    val callsHaveVideo: Boolean
    suspend fun callRequest(method: String, path: String, body: JSONObject? = null): JSONObject
    /** The contact behind an account id, if this account has it. */
    fun callPeer(accountId: String): TaoCallPeer?
    /** The invite sealed for `peerAccountId`, as an ordinary message envelope. */
    suspend fun sealCallInvite(invite: TaoCallInvite, peerAccountId: String): JSONObject
    /**
     * The call's invite, out of a verified envelope of its caller for this account; null for anything else. Throws
     * [TaoCallerUnchecked] when the broker could not say whose key signed it.
     */
    suspend fun openCallInvite(call: TaoCallObject): TaoCallInvite?
    /** The caller writes a finished call into the chat: the message, its self-sync copy, and the line in its own timeline. */
    suspend fun recordCall(record: TaoCallRecord, peerAccountId: String)
    /** This account blocked `accountId`: its calls never ring. */
    fun callIsBlocked(accountId: String): Boolean
    /** A line for the Activity log. */
    fun callNote(line: String)
}

/** What a chat's messages have to do with the call that is on. */
internal interface TaoCallMessages {
    /** Null for a message that is not for the current call; else whether the call's screen is in front of the person. Any thread. */
    fun judge(message: TaoMessage): Boolean?
    fun show(message: TaoMessage)
}

/** The microphone and the camera, and their permissions. */
internal interface TaoCallDevices {
    val isMicrophoneGranted: Boolean
    /** Whether the permission prompts can be shown now: not without a screen of the app, and not over the lock screen. */
    val canAsk: Boolean
    /** Whether this app may record, asking first when it can. */
    suspend fun requestMicrophone(): Boolean
    /** Looks only: it neither opens one nor asks for the permission. */
    val hasCamera: Boolean
    suspend fun requestCamera(): Boolean
}

/** The phone's surface for calls: Telecom, the notification, the services that keep the devices, the sound's route. */
internal interface TaoCallPlatform {
    fun callDidStartOutgoing(session: TaoCallSession)
    fun callDidReceiveIncoming(session: TaoCallSession)
    /** The other side answered an outgoing call, or this side an incoming one. */
    fun callDidConnect(session: TaoCallSession)
    /** Before the engine opens the microphone or the camera: Android lets go of either in the background without its service. */
    suspend fun callWillUse(session: TaoCallSession, microphone: Boolean, camera: Boolean)
    fun callDidEnd(session: TaoCallSession)
    /** The call became a video call, or a picture came or went: the sound's route, the screen that stays awake, picture in picture. */
    fun callVideoDidChange(session: TaoCallSession)
}
