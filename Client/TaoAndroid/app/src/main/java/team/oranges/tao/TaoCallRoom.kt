package team.oranges.tao

import android.content.Context
import android.view.View
import kotlinx.coroutines.flow.StateFlow

/**
 * A call's room as the engine sees it: who is there, what they published, and this device's microphone and
 * camera. LiveKit is behind it (TaoLiveKitRoom.kt); the unit tests bring their own.
 */
internal interface TaoCallRoom {
    val isConnected: Boolean
    val localIdentity: String?
    /** The identities of everyone else in the room. */
    val participants: List<String>
    /** Every track somebody else published, taken or not. */
    val tracks: List<TaoCallTrack>
    /** LiveKit's word: this device may publish a camera now. */
    val mayPublishCamera: Boolean

    /** Joins without subscribing to anything by itself. */
    suspend fun connect(url: String, token: String)

    /** Takes a track, or tells the server that it is not wanted. */
    fun setSubscribed(sid: String, subscribed: Boolean)

    /** Publishes the microphone, or mutes it. False when the device's microphone could not be published. */
    suspend fun setMicrophone(on: Boolean): Boolean

    /** A camera of this device that has not started: [TaoCallCameraTrack.start] opens it. */
    suspend fun openCamera(): TaoCallCameraTrack

    /** Sends the camera's picture, publishing it or unmuting it. Throws [TaoCallNotPermitted] when the room does not take it yet. */
    suspend fun sendCamera(camera: TaoCallCameraTrack)

    /** Mutes a camera that is sent, which the other side sees; any other is left alone. */
    suspend fun holdCamera(camera: TaoCallCameraTrack)

    suspend fun send(packet: ByteArray, topic: String, to: String)

    /** Leaves the room and frees everything that belongs to it, whatever state it is in. No event follows. */
    suspend fun close()
}

/** The room's token does not allow a camera (yet). The camera itself is fine. */
internal class TaoCallNotPermitted : Exception("the room does not take this device's camera")

/** What a room tells its engine, on the engine's dispatcher and in order. */
internal interface TaoCallRoomEvents {
    fun participantJoined(identity: String?)
    fun participantLeft(identity: String?)
    /** Tracks were published, unpublished, taken away or muted. */
    fun tracksChanged()
    /** A track arrived: true when the engine keeps it. Until then it plays nothing. */
    fun trackArrived(track: TaoCallTrack): Boolean
    /** The connection was lost, or is back. */
    fun connectionChanged(isConnected: Boolean)
    fun connectionQuality(identity: String?, isOwn: Boolean, isLost: Boolean)
    fun dataReceived(packet: ByteArray, identity: String)
    /** The room is over although this side did not leave it. `wasClosed`: the server deleted it, as the broker does when a call ends. */
    fun disconnected(message: String?, wasClosed: Boolean)
    fun encryptionFailed(state: String)
    /** The running camera was taken away (another app, or its device failed). */
    fun cameraLost(camera: TaoCallCameraTrack, message: String)
}

/** Makes the room of one call: `key` is the call key, the frame encryption's shared key. */
internal fun interface TaoCallRooms {
    suspend fun create(key: String, events: TaoCallRoomEvents): TaoCallRoom
}

internal enum class TaoCallSource { MICROPHONE, CAMERA, OTHER }

/** A track somebody in the room published. */
internal data class TaoCallTrack(
    val sid: String,
    val identity: String?,
    val source: TaoCallSource,
    val isEncrypted: Boolean,
    val isMuted: Boolean = false,
    /** Its picture, once it is subscribed and here. */
    val picture: TaoCallPicture? = null
)

/** One device camera of the call. Its steps are called one after another by its owner ([TaoCallCamera]); [stop] may come at any time. */
internal interface TaoCallCameraTrack {
    val picture: TaoCallPicture
    val isCapturing: Boolean
    val isFront: Boolean
    /** Opens the camera and waits for its first frame; throws when it does not come. */
    suspend fun start()
    suspend fun stop()
    suspend fun switchPosition()
}

/** A moving picture for the call screen. */
internal interface TaoCallPicture {
    /** Its size upright, in pixels, once a frame of it was decoded. */
    val size: StateFlow<TaoPictureSize?>
    /** A view that draws it, filling its bounds, until [releaseView]. */
    fun createView(context: Context, mirrored: Boolean): View
    fun releaseView(view: View)
}

internal data class TaoPictureSize(val width: Int, val height: Int)

/**
 * Who and what in a call's room counts (docs/client.md "Calls"): the broker mints every identity as
 * `<account_id>:<device_id>` and could put anyone in the room, so only the call's peer — its known device once
 * there is one — moves the call, and only frame-encrypted media plays.
 */
internal object TaoCallRoomPolicy {
    enum class Verdict {
        TAKE,
        /** The peer's camera before both devices said they can do video: left alone, not reported. */
        NOT_YET,
        NOT_PEER, NOT_ENCRYPTED, SOURCE, SECOND
    }

    fun isPeer(identity: String?, peerAccountId: String, peerDeviceId: String?): Boolean {
        if (identity == null || !identity.startsWith("$peerAccountId:")) return false
        val device = identity.substring(peerAccountId.length + 1)
        return device.isNotEmpty() && (peerDeviceId == null || device == peerDeviceId)
    }

    /**
     * docs/client.md "Who counts in the room": one microphone and one camera of the peer, encrypted frame by
     * frame. `held` are the sids already taken, by source.
     */
    fun verdict(track: TaoCallTrack, isFromPeer: Boolean, held: Map<TaoCallSource, String>, canVideo: Boolean): Verdict = when {
        !isFromPeer -> Verdict.NOT_PEER
        !track.isEncrypted -> Verdict.NOT_ENCRYPTED
        track.source == TaoCallSource.OTHER -> Verdict.SOURCE
        held[track.source].let { it != null && it != track.sid } -> Verdict.SECOND
        track.source == TaoCallSource.CAMERA && !canVideo -> Verdict.NOT_YET
        else -> Verdict.TAKE
    }
}
