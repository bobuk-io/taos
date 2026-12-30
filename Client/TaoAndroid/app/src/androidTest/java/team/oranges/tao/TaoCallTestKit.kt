package team.oranges.tao

import io.livekit.android.audio.AudioBufferCallback
import io.livekit.android.room.track.video.VideoFrameCapturer
import io.livekit.android.room.track.LocalAudioTrack
import io.livekit.android.room.track.Track
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import livekit.org.webrtc.AudioTrackSink
import livekit.org.webrtc.JavaI420Buffer
import livekit.org.webrtc.VideoFrame
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import kotlin.math.PI
import kotlin.math.sin
import kotlin.math.sqrt

/** A camera that is not there: a moving grey picture while it captures. */
internal class TaoDrawnCamera(private val width: Int = 640, private val height: Int = 360) : VideoFrameCapturer() {
    @Volatile var isRunning = false
        private set
    val opens = AtomicInteger()

    override fun startCapture(width: Int, height: Int, framerate: Int) {
        super.startCapture(width, height, framerate)
        if (isRunning) return
        isRunning = true
        opens.incrementAndGet()
        thread(isDaemon = true) {
            var step = 0
            while (isRunning) { push(step++); Thread.sleep(50) }
        }
    }

    override fun stopCapture() { isRunning = false; super.stopCapture() }

    private fun push(step: Int) {
        val buffer = JavaI420Buffer.allocate(width, height)
        val y = buffer.dataY
        for (row in 0 until height) for (column in 0 until width) y.put(row * buffer.strideY + column, ((row + column + step * 4) and 0xff).toByte())
        for (chroma in listOf(buffer.dataU, buffer.dataV)) for (index in 0 until chroma.capacity()) chroma.put(index, 128.toByte())
        val frame = VideoFrame(buffer, 0, System.nanoTime())
        pushVideoFrame(frame)
        frame.release()
    }
}

/** Writes a tone over whatever the microphone recorded, so nothing of the room around the test is sent. */
internal class TaoToneMicrophone(private val frequency: Double = 880.0) : AudioBufferCallback {
    private var phase = 0.0
    override fun onBuffer(buffer: ByteBuffer, audioFormat: Int, channelCount: Int, sampleRate: Int, bytesRead: Int, captureTimeNs: Long): Long {
        val samples = buffer.duplicate().order(ByteOrder.nativeOrder())
        samples.position(0)
        repeat(bytesRead / 2 / channelCount) {
            val value = (sin(phase) * 12_000).toInt().toShort()
            repeat(channelCount) { samples.putShort(value) }
            phase = (phase + 2 * PI * frequency / sampleRate) % (2 * PI)
        }
        return captureTimeNs
    }
}

/** What is heard of the other side: how loud, and at which pitch. */
internal class TaoToneEar : AudioTrackSink {
    private var samples = FloatArray(0)
    private var rate = 48_000

    @Synchronized override fun onData(audioData: ByteBuffer, bitsPerSample: Int, sampleRate: Int, numberOfChannels: Int, numberOfFrames: Int, absoluteCaptureTimestampMs: Long) {
        rate = sampleRate
        val words = audioData.duplicate().order(ByteOrder.nativeOrder()).asShortBuffer()
        val next = FloatArray(numberOfFrames) { words.get(it * numberOfChannels) / 32768f }
        samples = (samples + next).let { if (it.size > rate) it.copyOfRange(it.size - rate, it.size) else it }
    }

    @Synchronized fun reset() { samples = FloatArray(0) }
    @get:Synchronized val level: Double get() = if (samples.isEmpty()) 0.0 else sqrt(samples.sumOf { it.toDouble() * it } / samples.size)
    @get:Synchronized val pitch: Double get() =
        if (samples.size < 1000) 0.0 else (1 until samples.size).count { samples[it - 1] < 0 && samples[it] >= 0 } * rate.toDouble() / samples.size
}

/** The app's own rooms; whatever the emulator's microphone records is replaced by a tone. */
internal class TaoToneRooms : TaoCallRooms {
    private lateinit var real: TaoCallRooms
    private lateinit var scope: CoroutineScope
    @Volatile var room: TaoLiveKitRoom? = null
        private set

    fun start(real: TaoCallRooms, scope: CoroutineScope) { this.real = real; this.scope = scope }

    override suspend fun create(key: String, events: TaoCallRoomEvents): TaoCallRoom {
        val made = real.create(key, events) as TaoLiveKitRoom
        room = made
        scope.launch {
            var sung: Any? = null
            while (room === made) {
                val track = made.room.localParticipant.getTrackPublication(Track.Source.MICROPHONE)?.track as? LocalAudioTrack
                if (track != null && track !== sung) { sung = track; track.setAudioBufferCallback(TaoToneMicrophone()) }
                delay(20)
            }
        }
        return made
    }
}
