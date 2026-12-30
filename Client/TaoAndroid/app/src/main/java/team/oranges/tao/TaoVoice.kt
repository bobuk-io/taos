package team.oranges.tao

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaDataSource
import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.security.MessageDigest
import java.util.UUID

/**
 * The voice-recording state machine of the Apple clients (`TaoIOSRecordingGate`, docs/client-ui.md
 * §4.10): hold the mic to record and release to send, slide away to cancel, or the accessibility
 * toggle for whoever cannot hold. A release or a cancel that arrives while the recorder is still
 * starting is kept and applied the moment it starts, so no recording ever runs unseen.
 */
internal class TaoRecordingGate {
    enum class Mode { Hold, Toggled }
    enum class PendingStop { Release, Cancel }

    sealed interface Phase {
        data object Idle : Phase
        data class Preparing(val mode: Mode, val pendingStop: PendingStop?) : Phase
        data class Recording(val startedAt: Long, val mode: Mode) : Phase
    }

    sealed interface Event {
        data object Press : Event
        data object Release : Event
        data object Cancel : Event
        data object Toggle : Event
        data class RecorderStarted(val at: Long) : Event
        data object RecorderFailed : Event
        /** Nobody can be holding any more (the app went away, the system took the touch). */
        data object HoldLost : Event
    }

    sealed interface Effect {
        data object StartRecorder : Effect
        data object StopAndSend : Effect
        /** `tooShort`: the composer says "Hold to record"; otherwise "Cancelled". */
        data class StopAndDiscard(val tooShort: Boolean) : Effect
    }

    var phase: Phase = Phase.Idle
        private set

    fun handle(event: Event, now: Long): List<Effect> {
        val current = phase
        return when {
            event == Event.Press && current == Phase.Idle -> {
                phase = Phase.Preparing(Mode.Hold, null); listOf(Effect.StartRecorder)
            }
            event == Event.Toggle && current == Phase.Idle -> {
                phase = Phase.Preparing(Mode.Toggled, null); listOf(Effect.StartRecorder)
            }
            // A toggle while starting keeps the recording and makes it a toggled one, even after the finger lifted.
            event == Event.Toggle && current is Phase.Preparing -> {
                phase = Phase.Preparing(Mode.Toggled, null); emptyList()
            }
            event == Event.Toggle && current is Phase.Recording -> {
                phase = Phase.Idle; listOf(Effect.StopAndSend)
            }
            event == Event.Release && current is Phase.Preparing -> {
                if (current.mode == Mode.Hold && current.pendingStop == null) phase = current.copy(pendingStop = PendingStop.Release)
                emptyList()
            }
            event == Event.Cancel && current is Phase.Preparing -> {
                phase = current.copy(pendingStop = PendingStop.Cancel); emptyList()
            }
            event == Event.Release && current is Phase.Recording -> when {
                current.mode != Mode.Hold -> emptyList()
                now - current.startedAt < MINIMUM_DURATION_MS -> { phase = Phase.Idle; listOf(Effect.StopAndDiscard(tooShort = true)) }
                else -> { phase = Phase.Idle; listOf(Effect.StopAndSend) }
            }
            event == Event.Cancel && current is Phase.Recording -> {
                phase = Phase.Idle; listOf(Effect.StopAndDiscard(tooShort = false))
            }
            event is Event.RecorderStarted && current is Phase.Preparing -> when (current.pendingStop) {
                PendingStop.Release -> { phase = Phase.Idle; listOf(Effect.StopAndDiscard(tooShort = true)) }
                PendingStop.Cancel -> { phase = Phase.Idle; listOf(Effect.StopAndDiscard(tooShort = false)) }
                null -> { phase = Phase.Recording(event.at, current.mode); emptyList() }
            }
            event == Event.RecorderFailed && current is Phase.Preparing -> {
                phase = Phase.Idle; emptyList()
            }
            // A hold nobody can watch any more becomes a toggled recording rather than a send.
            event == Event.HoldLost && current is Phase.Preparing -> {
                if (current.mode == Mode.Hold && current.pendingStop == null) phase = Phase.Preparing(Mode.Toggled, null)
                emptyList()
            }
            event == Event.HoldLost && current is Phase.Recording -> {
                if (current.mode == Mode.Hold) phase = current.copy(mode = Mode.Toggled)
                emptyList()
            }
            else -> emptyList()
        }
    }

    companion object {
        /** A release sooner than this after the recorder started throws the clip away: a stray tap sends nothing. */
        const val MINIMUM_DURATION_MS = 500L
    }
}

/**
 * The 30 bars a voice note draws (`TaoIOSWaveform`, docs/client-ui.md §4.9): a hash of the audio, not
 * its loudness, so the same note has the same shape on every platform without being decoded.
 */
internal object TaoWaveform {
    const val MINIMUM_BAR = 0.25f
    const val BAR_COUNT = 30
    private const val HASHED_PREFIX = 65_536

    fun bars(seed: ByteArray, count: Int = BAR_COUNT): List<Float> {
        if (count <= 0) return emptyList()
        val sha = MessageDigest.getInstance("SHA-256")
        sha.update(seed, 0, minOf(seed.size, HASHED_PREFIX))
        var digest = sha.digest()
        var index = 0
        return List(count) {
            if (index >= digest.size) { digest = sha.digest(digest); index = 0 }
            MINIMUM_BAR + (digest[index++].toInt() and 0xFF) / 255f * (1 - MINIMUM_BAR)
        }
    }
}

/** "0:07", "12:30", "1:02:03" — rounded to the second, as the Apple clients write durations. */
internal fun taoDurationText(milliseconds: Long): String {
    val total = ((milliseconds.coerceAtLeast(0) + 500) / 1000).toInt()
    val hours = total / 3600
    val minutes = total % 3600 / 60
    val seconds = total % 60
    return if (hours > 0) "%d:%02d:%02d".format(hours, minutes, seconds) else "%d:%02d".format(minutes, seconds)
}

/** Bytes in memory as a media source, so decrypted audio never lands in a file. */
internal class TaoBytesSource(private val bytes: ByteArray) : MediaDataSource() {
    override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
        if (position >= bytes.size) return -1
        val count = minOf(size.toLong(), bytes.size - position).toInt()
        System.arraycopy(bytes, position.toInt(), buffer, offset, count)
        return count
    }

    override fun getSize(): Long = bytes.size.toLong()
    override fun close() {}
}

/** The length of an audio file, or null when Android cannot read it. */
internal fun taoAudioDurationMs(bytes: ByteArray): Long? = try {
    val retriever = MediaMetadataRetriever()
    try {
        retriever.setDataSource(TaoBytesSource(bytes))
        retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()?.takeIf { it > 0 }
    } finally { retriever.release() }
} catch (_: Exception) {
    null
}

/** What a voice note row draws before it plays: its bars and its length. */
internal data class TaoVoiceShape(val bars: List<Float>, val durationMs: Long?)

/** Measured once per note per process: scrolling a chat back and forth decodes nothing twice. */
internal object TaoVoiceShapes {
    private val cache = object : LinkedHashMap<String, TaoVoiceShape>(64, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, TaoVoiceShape>) = size > 256
    }

    @Synchronized operator fun get(key: String): TaoVoiceShape? = cache[key]
    @Synchronized operator fun set(key: String, shape: TaoVoiceShape) { cache[key] = shape }
}

internal fun taoVoiceKey(message: TaoMessage, index: Int, attachment: TaoAttachment): String =
    "${message.contactId}/${message.messageId}/$index/${attachment.blob?.sha256 ?: attachment.filename}"

/**
 * One voice note being recorded: AAC in an MPEG-4 file, mono, 44.1 kHz — what the Apple clients
 * record (`audio/mp4`, `.m4a`) and play. Blocking calls; one recording at a time.
 */
internal class TaoVoiceRecorder(context: Context) {
    private val appContext = context.applicationContext
    private val audioManager = appContext.getSystemService(AudioManager::class.java)
    // Other apps' sound pauses while we record, as it does for a call.
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE)
        .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
        .build()
    private var recorder: MediaRecorder? = null
    private var file: File? = null

    /** Starts into a private cache file; throws when the microphone cannot be opened. */
    fun start() {
        check(recorder == null) { "Already recording" }
        val directory = File(appContext.cacheDir, "voice").apply { mkdirs() }
        // Whatever is there was left by a process that died mid-recording.
        directory.listFiles()?.forEach { it.delete() }
        val target = File(directory, UUID.randomUUID().toString() + ".m4a")
        val media = if (Build.VERSION.SDK_INT >= 31) MediaRecorder(appContext) else @Suppress("DEPRECATION") MediaRecorder()
        try {
            media.setAudioSource(MediaRecorder.AudioSource.MIC)
            media.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            media.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            media.setAudioSamplingRate(44_100)
            media.setAudioChannels(1)
            media.setAudioEncodingBitRate(64_000)
            media.setOutputFile(target.absolutePath)
            media.prepare()
            audioManager.requestAudioFocus(focus)
            media.start()
        } catch (error: Exception) {
            media.release()
            target.delete()
            audioManager.abandonAudioFocusRequest(focus)
            throw error
        }
        recorder = media
        file = target
    }

    /** Stops and returns what was recorded, or null when nothing usable was. The file is gone either way. */
    fun finish(): ByteArray? {
        val media = recorder ?: return null
        val target = file
        recorder = null
        file = null
        // `stop` throws when no audio arrived at all (stopped right after starting).
        val stopped = try { media.stop(); true } catch (_: RuntimeException) { false } finally { media.release() }
        audioManager.abandonAudioFocusRequest(focus)
        return try {
            if (stopped && target != null && target.length() > 0) target.readBytes() else null
        } finally { target?.delete() }
    }
}

/**
 * The chat composer's recording (docs/client-ui.md §4.10): the gate's effects run here and only here.
 * Main thread; the recorder itself works on its own serial thread so starting it never blocks a frame.
 */
@OptIn(ExperimentalCoroutinesApi::class)
internal class TaoVoiceRecording(
    context: Context,
    onRecorded: suspend (ByteArray) -> Unit = { it.fill(0) },
    onError: (String) -> Unit = { }
) {
    /** What the screen on now does with a recording and with a failure: a recording outlives the screen it began on ([rememberTaoVoiceRecording]). */
    var onRecorded: suspend (ByteArray) -> Unit = onRecorded
    var onError: (String) -> Unit = onError

    private val appContext = context.applicationContext
    private val gate = TaoRecordingGate()
    private val recorder = TaoVoiceRecorder(appContext)
    private val recorderThread = Dispatchers.IO.limitedParallelism(1)
    private val scope: CoroutineScope = MainScope()
    private var hintJob: Job? = null

    var phase by mutableStateOf<TaoRecordingGate.Phase>(TaoRecordingGate.Phase.Idle)
        private set

    /** "Hold to record" after a tap too short to send, "Cancelled" after a cancel; shown for 1.4 s. */
    var hint by mutableStateOf<String?>(null)
        private set

    /** A finished recording is on its way: being uploaded, queued or kept. */
    var delivering by mutableStateOf(false)
        private set

    val active: Boolean get() = phase != TaoRecordingGate.Phase.Idle
    val toggled: Boolean get() = when (val current = phase) {
        is TaoRecordingGate.Phase.Preparing -> current.mode == TaoRecordingGate.Mode.Toggled
        is TaoRecordingGate.Phase.Recording -> current.mode == TaoRecordingGate.Mode.Toggled
        TaoRecordingGate.Phase.Idle -> false
    }
    /** `SystemClock.elapsedRealtime()` when the recorder really started; null while it starts. */
    val startedAt: Long? get() = (phase as? TaoRecordingGate.Phase.Recording)?.startedAt

    fun press() = apply(TaoRecordingGate.Event.Press)
    fun release() = apply(TaoRecordingGate.Event.Release)
    fun cancel() = apply(TaoRecordingGate.Event.Cancel)
    fun toggle() = apply(TaoRecordingGate.Event.Toggle)
    fun holdLost() = apply(TaoRecordingGate.Event.HoldLost)

    fun showHint(text: String) {
        hintJob?.cancel()
        hint = text
        hintJob = scope.launch { delay(HINT_MS); hint = null }
    }

    /** The chat went away: a recording in progress is thrown away, never sent behind the person's back. */
    fun dispose() {
        if (active) gate.handle(TaoRecordingGate.Event.Cancel, SystemClock.elapsedRealtime())
        phase = gate.phase
        hintJob?.cancel()
        scope.launch {
            withContext(recorderThread) { recorder.finish() }?.fill(0)
            scope.cancel()
        }
    }

    private fun apply(event: TaoRecordingGate.Event) {
        val effects = gate.handle(event, SystemClock.elapsedRealtime())
        phase = gate.phase
        for (effect in effects) when (effect) {
            TaoRecordingGate.Effect.StartRecorder -> start()
            TaoRecordingGate.Effect.StopAndSend -> finish(send = true)
            is TaoRecordingGate.Effect.StopAndDiscard -> {
                finish(send = false)
                showHint(appContext.getString(if (effect.tooShort) R.string.voice_hold_to_record else R.string.voice_cancelled))
            }
        }
    }

    private fun start() {
        hintJob?.cancel()
        hint = null
        scope.launch {
            val started = try {
                withContext(recorderThread) { recorder.start() }
                true
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                onError(appContext.getString(R.string.voice_failed, error.message ?: error.javaClass.simpleName))
                false
            }
            apply(if (started) TaoRecordingGate.Event.RecorderStarted(SystemClock.elapsedRealtime()) else TaoRecordingGate.Event.RecorderFailed)
        }
    }

    private fun finish(send: Boolean) {
        scope.launch {
            val bytes = withContext(recorderThread) { recorder.finish() }
            when {
                !send -> bytes?.fill(0)
                bytes == null -> onError(appContext.getString(R.string.voice_failed, appContext.getString(R.string.voice_nothing_recorded)))
                // Leaving the chat right after a release still sends what was released.
                else -> try {
                    delivering = true
                    withContext(NonCancellable) { onRecorded(bytes) }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    onError(appContext.getString(R.string.voice_failed, error.message ?: error.javaClass.simpleName))
                } finally {
                    delivering = false
                    bytes.fill(0)
                }
            }
        }
    }

    companion object {
        const val HINT_MS = 1_400L
    }
}

internal data class TaoVoicePlayback(val key: String, val positionMs: Long, val durationMs: Long, val playing: Boolean)

/**
 * The one voice note that plays (docs/client-ui.md §4.12): starting another stops it, and the row
 * that started it stops it when it goes away. Decrypted bytes stay in memory. Main thread.
 */
internal class TaoVoicePlayer(context: Context) {
    private val audioManager = context.applicationContext.getSystemService(AudioManager::class.java)
    private val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
    // Another app taking the sound (a call, a video) pauses the note.
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT).setAudioAttributes(attributes)
        .setOnAudioFocusChangeListener({ change -> if (change < 0) pause() }, Handler(Looper.getMainLooper()))
        .build()
    private val scope = MainScope()
    private val mutableState = MutableStateFlow<TaoVoicePlayback?>(null)
    val state: StateFlow<TaoVoicePlayback?> = mutableState.asStateFlow()
    private var player: MediaPlayer? = null
    private var prepared = false
    private var bytes: ByteArray? = null
    private var loading: Job? = null
    private var ticker: Job? = null

    /**
     * Plays the note named `key`, or pauses or resumes it; `load` fetches its bytes the first time.
     * `onError` hears of bytes that did not come or that Android cannot play; the note is stopped then.
     */
    fun toggle(key: String, onError: (Exception) -> Unit = { }, load: suspend () -> ByteArray) {
        if (mutableState.value?.key == key) {
            val media = player?.takeIf { prepared } ?: return // still loading
            if (media.isPlaying) pause() else resume()
            return
        }
        stop()
        mutableState.value = TaoVoicePlayback(key, 0, 0, playing = true)
        loading = scope.launch {
            val data = try { load() } catch (cancelled: CancellationException) { throw cancelled } catch (error: Exception) {
                if (mutableState.value?.key == key) { stop(); onError(error) }
                return@launch
            }
            if (mutableState.value?.key != key) data.fill(0) else prepare(data, onError)
        }
    }

    fun stopIfCurrent(key: String) {
        if (mutableState.value?.key == key) stop()
    }

    fun stop() {
        loading?.cancel()
        ticker?.cancel()
        player?.let { media ->
            media.setOnCompletionListener(null)
            media.release()
            audioManager.abandonAudioFocusRequest(focus)
        }
        player = null
        prepared = false
        bytes?.fill(0)
        bytes = null
        mutableState.value = null
    }

    fun release() {
        stop()
        scope.cancel()
    }

    private fun prepare(data: ByteArray, onError: (Exception) -> Unit) {
        val media = MediaPlayer()
        player = media
        bytes = data
        try {
            media.setAudioAttributes(attributes)
            media.setDataSource(TaoBytesSource(data))
            media.setOnCompletionListener { if (player === media) stop() }
            media.setOnErrorListener { _, what, extra -> if (player === media) { stop(); onError(IllegalStateException("MediaPlayer $what/$extra")) }; true }
            media.setOnPreparedListener { if (player === media) { prepared = true; resume() } }
            media.prepareAsync()
        } catch (error: Exception) {
            stop()
            onError(error)
        }
    }

    private fun resume() {
        val media = player ?: return
        if (audioManager.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
            publish(playing = false)
            return
        }
        try { media.start() } catch (_: IllegalStateException) { stop(); return }
        ticker?.cancel()
        ticker = scope.launch {
            while (isActive) { publish(playing = true); delay(100) }
        }
    }

    private fun pause() {
        val media = player ?: return
        ticker?.cancel()
        try { if (media.isPlaying) media.pause() } catch (_: IllegalStateException) { }
        publish(playing = false)
        audioManager.abandonAudioFocusRequest(focus)
    }

    private fun publish(playing: Boolean) {
        val media = player ?: return
        val current = mutableState.value ?: return
        try {
            mutableState.value = current.copy(positionMs = media.currentPosition.toLong(),
                durationMs = media.duration.toLong().coerceAtLeast(0), playing = playing)
        } catch (_: IllegalStateException) { }
    }
}
