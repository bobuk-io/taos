package team.oranges.tao

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * The one owner of this device's camera in one room, from the tap that starts it to its release. Its steps run
 * one after another; [stop] does not wait for them, and [finish] closes the camera once more after the last of
 * them, so that a step that was under way cannot leave it running.
 */
internal class TaoCallCamera(private val room: suspend () -> TaoCallRoom) {
    class Stopped : Exception("the camera was released")

    private val step = Mutex()
    @Volatile var track: TaoCallCameraTrack? = null
        private set
    @Volatile var isStopped = false
        private set
    /** What the last [apply] asked for: a step under way does not send a picture that is no longer wanted. */
    @Volatile private var capturing = false

    val isFront: Boolean get() = track?.isFront ?: true

    /** Starts or holds the capture, and sends the picture when `sends`. Held, a picture that is sent is muted, which the other side sees. */
    suspend fun apply(capturing: Boolean, sends: Boolean) {
        this.capturing = capturing
        if (!capturing) track?.takeIf { it.isCapturing && !step.isLocked }?.stop()
        step.withLock {
            checkStopped()
            try {
                if (!capturing) {
                    val held = track ?: return
                    held.stop()
                    room().holdCamera(held)
                    return
                }
                val opened = track ?: room().openCamera().also { track = it }
                checkStopped()
                opened.start()
                checkStopped()
                if (sends && this.capturing) room().sendCamera(opened)
            } catch (error: TaoCallNotPermitted) {
                // The camera itself is fine; the room does not take it yet.
                throw error
            } catch (error: Exception) {
                track?.stop()
                throw error
            } finally {
                // Stopped meanwhile: `stop` may have come before this step opened it.
                if (isStopped) track?.stop()
            }
        }
    }

    suspend fun switchPosition() = step.withLock {
        checkStopped()
        track?.takeIf { it.isCapturing }?.switchPosition()
        if (isStopped) track?.stop()
    }

    /** Releases the camera now, whatever else is under way. */
    suspend fun stop() {
        isStopped = true
        capturing = false
        track?.stop()
    }

    /** After [stop] and the end of the room: waits for the step under way and closes what it opened. */
    suspend fun finish() {
        isStopped = true
        step.withLock {
            track?.stop()
            track = null
        }
    }

    private fun checkStopped() { if (isStopped) throw Stopped() }
}
