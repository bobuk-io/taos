package team.oranges.tao

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecordingConfiguration
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaRecorder
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.speech.ModelDownloadListener
import android.speech.RecognitionListener
import android.speech.RecognitionSupport
import android.speech.RecognitionSupportCallback
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.system.StructPollfd
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.nio.ByteOrder
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.coroutineContext
import kotlin.coroutines.resume
import kotlin.math.roundToInt

/**
 * What transcribing voice notes on this phone comes to, for the speech language chosen in Settings ›
 * Audio (docs/client-ui.md §4.16.1). Only the phone's on-device recognizer is asked — a voice note
 * never goes to a speech service on the network — and it takes a recording from Android 13 on.
 */
internal enum class TaoSpeechAvailability {
    READY,
    /** The recognizer knows the language but has not downloaded it. */
    NOT_DOWNLOADED,
    DOWNLOADING,
    /** The recognizer has no model for the language. */
    LANGUAGE_UNAVAILABLE,
    /** It listened to the microphone instead of the recording it was handed, so it is not asked again. */
    TAKES_NO_RECORDINGS,
    /** The phone has no on-device recognizer. */
    NO_RECOGNIZER,
    NEEDS_ANDROID_13
}

/** The on-device recognizer's languages (`SpeechRecognizer.checkRecognitionSupport`), as BCP 47 tags. */
internal data class TaoSpeechLanguages(val installed: List<String>, val pending: List<String>, val supported: List<String>) {
    /** Every language the picker offers, the downloaded ones first. */
    val all: List<String> get() = (installed + pending + supported).distinctBy(::taoSpeechKey)
}

/** `languages` null or empty: the recognizer would not say, so a note is simply tried. */
internal fun taoSpeechAvailability(
    sdk: Int,
    onDevice: Boolean,
    takesRecordings: Boolean,
    languages: TaoSpeechLanguages?,
    language: String
): TaoSpeechAvailability {
    fun List<String>.has() = any { taoSpeechKey(it) == taoSpeechKey(language) }
    return when {
        sdk < 33 -> TaoSpeechAvailability.NEEDS_ANDROID_13
        !onDevice -> TaoSpeechAvailability.NO_RECOGNIZER
        !takesRecordings -> TaoSpeechAvailability.TAKES_NO_RECORDINGS
        languages == null || languages.all.isEmpty() || languages.installed.has() -> TaoSpeechAvailability.READY
        languages.pending.has() -> TaoSpeechAvailability.DOWNLOADING
        languages.supported.has() -> TaoSpeechAvailability.NOT_DOWNLOADED
        else -> TaoSpeechAvailability.LANGUAGE_UNAVAILABLE
    }
}

/** One language tag however it is written: `en_US` and `en-us` are `en-US`. */
internal fun taoSpeechKey(tag: String) = tag.replace('_', '-').lowercase(Locale.ROOT)

/**
 * The language a note is transcribed in (iOS `resolvedLocaleIdentifier`): the one asked for when the
 * recognizer has it, else one of the same language, else US English, else the first it has.
 */
internal fun taoResolvedSpeechLanguage(wanted: String, available: List<String>): String {
    val canonical = wanted.replace('_', '-')
    if (available.isEmpty()) return canonical
    val sorted = available.sortedBy(::taoSpeechKey)
    sorted.firstOrNull { taoSpeechKey(it) == taoSpeechKey(canonical) }?.let { return it }
    val language = Locale.forLanguageTag(canonical).language
    sorted.firstOrNull { Locale.forLanguageTag(it).language == language }?.let { return it }
    return sorted.firstOrNull { taoSpeechKey(it) == "en-us" } ?: sorted.first()
}

/** "English (United States) (en-US)", as the iPhone's picker names a language. */
internal fun taoSpeechLanguageName(tag: String, display: Locale = Locale.getDefault()): String =
    "${Locale.forLanguageTag(tag).getDisplayName(display).ifEmpty { tag }} ($tag)"

/** One transcript of the recognizer's segments, in order. */
internal fun taoJoinedTranscript(segments: List<String>): String = segments.map(String::trim).filter(String::isNotEmpty).joinToString(" ")

internal const val TAO_SPEECH_RATE = 16_000

/**
 * Mono 16 kHz from interleaved 16-bit PCM of any channel count and rate, one decoded buffer at a
 * time: each sample out is the mean of the frames since the one before (a lower rate repeats the
 * last), which keeps what lies above 8 kHz from folding back into speech.
 */
internal class TaoSpeechResampler(private val channels: Int, rate: Int) {
    private val step = rate.toDouble() / TAO_SPEECH_RATE
    private var frames = 0L
    private var boundary = step
    private var sum = 0.0
    private var count = 0
    private var last = 0.0

    fun push(samples: ShortArray, size: Int, emit: (Short) -> Unit) {
        val width = channels.coerceAtLeast(1)
        var index = 0
        while (index + width <= size) {
            var mono = 0.0
            for (channel in 0 until width) mono += samples[index + channel]
            index += width
            sum += mono / width
            count++
            frames++
            while (frames >= boundary) {
                val value = if (count > 0) sum / count else last
                emit(value.roundToInt().coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort())
                last = value
                sum = 0.0
                count = 0
                boundary += step
            }
        }
    }
}

/** The recognizer failed with this `SpeechRecognizer` error. */
internal class TaoSpeechException(val code: Int) : IOException("speech recognizer error $code")

/**
 * Settings › Audio's speech language, per device: the tag the person picked, or none to follow the
 * phone's language.
 */
internal object TaoSpeechLanguage {
    const val KEY = "speechLanguage"
    /** Set to the build in which the recognizer listened to the microphone ([TaoSpeechAvailability.TAKES_NO_RECORDINGS]). */
    const val NO_RECORDINGS_KEY = "speechTakesNoRecordings"

    fun preferences(context: Context): SharedPreferences = context.getSharedPreferences("tao-ui", Context.MODE_PRIVATE)

    fun chosen(context: Context): String? = preferences(context).getString(KEY, null)

    fun set(context: Context, tag: String) {
        preferences(context).edit().putString(KEY, tag).apply()
    }
}

/**
 * Voice notes to text on the phone (iOS `TaoIOSSpeechAudioTranscriber`): the note is decoded to
 * 16 kHz mono PCM in memory and handed through a pipe to the on-device recognizer
 * (`RecognizerIntent.EXTRA_AUDIO_SOURCE` in a segmented session, so it runs to the end of the note).
 * The recognizer checks the microphone permission even then; without it, or before Android 13, or
 * with no on-device recognizer, nothing is transcribed and nothing is asked. One note at a time.
 */
internal class TaoSpeechTranscriber(context: Context) {
    private val appContext = context.applicationContext
    private val audioManager = appContext.getSystemService(AudioManager::class.java)
    private val mutex = Mutex()
    /** The recognizer's languages as last asked, for the picker and the language a note goes in. */
    @Volatile var languages: TaoSpeechLanguages? = null
        private set

    val onDevice: Boolean get() = Build.VERSION.SDK_INT >= 31 && SpeechRecognizer.isOnDeviceRecognitionAvailable(appContext)

    /** False once the recognizer was caught listening to the microphone; asked again after a system update. */
    val takesRecordings: Boolean
        get() = TaoSpeechLanguage.preferences(appContext).getString(TaoSpeechLanguage.NO_RECORDINGS_KEY, null) != Build.FINGERPRINT

    /** The language notes are transcribed in: the one picked in Settings, else the phone's, as the recognizer has it. */
    fun language(): String =
        taoResolvedSpeechLanguage(TaoSpeechLanguage.chosen(appContext) ?: Locale.getDefault().toLanguageTag(), languages?.all.orEmpty())

    fun availability(): TaoSpeechAvailability = taoSpeechAvailability(Build.VERSION.SDK_INT, onDevice, takesRecordings, languages, language())

    /** Whether a note is worth trying now: the recognizer can take one and may, with the microphone permission it checks. */
    fun canTranscribe(): Boolean = Build.VERSION.SDK_INT >= 33 && onDevice && takesRecordings &&
        ContextCompat.checkSelfPermission(appContext, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED &&
        availability() == TaoSpeechAvailability.READY

    /** Asks the recognizer for its languages again; null when it cannot say. */
    suspend fun refreshLanguages(): TaoSpeechLanguages? {
        if (Build.VERSION.SDK_INT < 33 || !onDevice) return null
        return withContext(Dispatchers.Main) { askLanguages() }.also { languages = it }
    }

    /** Asks the recognizer to download `language` (Settings' Download); the languages are asked again afterwards. */
    suspend fun download(language: String) {
        if (Build.VERSION.SDK_INT < 33 || !onDevice) return
        withContext(Dispatchers.Main) { triggerDownload(language) }
        refreshLanguages()
    }

    /** The transcript of a voice note, or null when there was nothing to recognise in it. Throws on a recognizer failure. */
    suspend fun transcribe(audio: ByteArray): String? = mutex.withLock {
        if (!canTranscribe() || Build.VERSION.SDK_INT < 33) return null
        val pcm = withContext(Dispatchers.Default) { decode(audio) } ?: return null
        if (pcm.isEmpty()) return null
        val language = language()
        withTimeoutOrNull(pcm.size / BYTES_PER_MS / FEED_SPEED + RECOGNITION_SLACK_MS) { recognize(pcm, language) }
            ?.takeIf(String::isNotBlank)
    }

    /** The note as little-endian 16 kHz mono PCM bytes; null when Android cannot decode it or it is too long. */
    private fun decode(audio: ByteArray): ByteArray? {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(TaoBytesSource(audio))
            val track = (0 until extractor.trackCount).firstOrNull {
                extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
            } ?: return null
            val format = extractor.getTrackFormat(track)
            extractor.selectTrack(track)
            val codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
            try {
                codec.configure(format, null, null, 0)
                codec.start()
                val out = ByteArrayOutputStream()
                val emit: (Short) -> Unit = { sample -> out.write(sample.toInt() and 0xFF); out.write(sample.toInt() shr 8 and 0xFF) }
                var resampler = TaoSpeechResampler(format.getInteger(MediaFormat.KEY_CHANNEL_COUNT), format.getInteger(MediaFormat.KEY_SAMPLE_RATE))
                var floats = false
                var samples = ShortArray(0)
                val info = MediaCodec.BufferInfo()
                var inputDone = false
                while (true) {
                    if (!inputDone) {
                        val input = codec.dequeueInputBuffer(CODEC_TIMEOUT_US)
                        if (input >= 0) {
                            val size = extractor.readSampleData(codec.getInputBuffer(input)!!, 0)
                            if (size < 0) {
                                codec.queueInputBuffer(input, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                inputDone = true
                            } else {
                                codec.queueInputBuffer(input, 0, size, extractor.sampleTime, 0)
                                extractor.advance()
                            }
                        }
                    }
                    val output = codec.dequeueOutputBuffer(info, CODEC_TIMEOUT_US)
                    if (output == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        val decoded = codec.outputFormat
                        resampler = TaoSpeechResampler(decoded.getInteger(MediaFormat.KEY_CHANNEL_COUNT), decoded.getInteger(MediaFormat.KEY_SAMPLE_RATE))
                        floats = decoded.containsKey(MediaFormat.KEY_PCM_ENCODING) &&
                            decoded.getInteger(MediaFormat.KEY_PCM_ENCODING) == AudioFormat.ENCODING_PCM_FLOAT
                    } else if (output >= 0) {
                        val buffer = codec.getOutputBuffer(output)!!.order(ByteOrder.nativeOrder())
                        buffer.position(info.offset)
                        buffer.limit(info.offset + info.size)
                        val count = if (floats) info.size / 4 else info.size / 2
                        if (samples.size < count) samples = ShortArray(count)
                        if (floats) buffer.asFloatBuffer().let { values ->
                            for (i in 0 until count) samples[i] = (values.get(i).coerceIn(-1f, 1f) * Short.MAX_VALUE).roundToInt().toShort()
                        } else buffer.asShortBuffer().get(samples, 0, count)
                        resampler.push(samples, count, emit)
                        codec.releaseOutputBuffer(output, false)
                        if (out.size() > MAX_PCM_BYTES) return null
                        if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
                    }
                }
                // A second of silence after the last word: the recognizer cuts what the end of the pipe interrupts.
                out.write(ByteArray(TAO_SPEECH_RATE * 2))
                return out.toByteArray()
            } finally {
                try { codec.stop() } catch (_: IllegalStateException) { }
                codec.release()
            }
        } catch (_: Exception) {
            return null
        } finally {
            extractor.release()
        }
    }

    private fun intent(language: String) = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
        .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
        .putExtra(RecognizerIntent.EXTRA_LANGUAGE, language)

    @RequiresApi(33)
    private suspend fun recognize(pcm: ByteArray, language: String): String = coroutineScope {
        val (source, sink) = ParcelFileDescriptor.createPipe()
        val recognizer = withContext(Dispatchers.Main) { SpeechRecognizer.createOnDeviceSpeechRecognizer(appContext) }
        val listened = AtomicBoolean(false)
        var watch: AudioManager.AudioRecordingCallback? = null
        try {
            // The end of the pipe is the end of the note, and of the session.
            val writer = launch(Dispatchers.IO) {
                try { feed(sink, pcm) } catch (_: ErrnoException) { } catch (_: IOException) { } finally { sink.close() }
            }
            val transcript = withContext(Dispatchers.Main) {
                suspendCancellableCoroutine { continuation ->
                    val segments = mutableListOf<String>()
                    fun finish(result: Result<String>) { if (continuation.isActive) continuation.resumeWith(result) }
                    fun best(results: Bundle?) = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()
                    // A recognizer that ignores the recording opens the microphone instead: a capture other
                    // than our own recorder's that starts meanwhile ends the session, and it is not asked again.
                    val before = audioManager.activeRecordingConfigurations.mapTo(HashSet()) { it.clientAudioSessionId }
                    watch = object : AudioManager.AudioRecordingCallback() {
                        override fun onRecordingConfigChanged(configs: List<AudioRecordingConfiguration>) {
                            if (configs.none { it.clientAudioSessionId !in before && it.clientAudioSource != MediaRecorder.AudioSource.MIC }) return
                            listened.set(true)
                            recognizer.cancel()
                            finish(Result.failure(TaoSpeechException(SpeechRecognizer.ERROR_AUDIO)))
                        }
                    }.also { audioManager.registerAudioRecordingCallback(it, Handler(Looper.getMainLooper())) }
                    recognizer.setRecognitionListener(object : RecognitionListener {
                        override fun onSegmentResults(segmentResults: Bundle) { best(segmentResults)?.let(segments::add) }
                        override fun onEndOfSegmentedSession() = finish(Result.success(taoJoinedTranscript(segments)))
                        override fun onResults(results: Bundle?) {
                            best(results)?.let(segments::add)
                            finish(Result.success(taoJoinedTranscript(segments)))
                        }
                        override fun onError(error: Int) = finish(
                            if (error == SpeechRecognizer.ERROR_NO_MATCH || error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT) {
                                Result.success(taoJoinedTranscript(segments))
                            } else Result.failure(TaoSpeechException(error))
                        )
                        override fun onReadyForSpeech(params: Bundle?) {}
                        override fun onBeginningOfSpeech() {}
                        override fun onRmsChanged(rmsdB: Float) {}
                        override fun onBufferReceived(buffer: ByteArray?) {}
                        override fun onEndOfSpeech() {}
                        override fun onPartialResults(partialResults: Bundle?) {}
                        override fun onEvent(eventType: Int, params: Bundle?) {}
                    })
                    recognizer.startListening(intent(language)
                        .putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE, source)
                        .putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_CHANNEL_COUNT, 1)
                        .putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_ENCODING, AudioFormat.ENCODING_PCM_16BIT)
                        .putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_SAMPLING_RATE, TAO_SPEECH_RATE)
                        .putExtra(RecognizerIntent.EXTRA_SEGMENTED_SESSION, RecognizerIntent.EXTRA_AUDIO_SOURCE)
                        .putExtra(RecognizerIntent.EXTRA_ENABLE_FORMATTING, RecognizerIntent.FORMATTING_OPTIMIZE_QUALITY)
                        .putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true))
                }
            }
            writer.cancel()
            transcript
        } finally {
            withContext(NonCancellable + Dispatchers.Main) {
                watch?.let(audioManager::unregisterAudioRecordingCallback)
                recognizer.destroy()
            }
            source.close()
            sink.close()
            if (listened.get()) TaoSpeechLanguage.preferences(appContext).edit().putString(TaoSpeechLanguage.NO_RECORDINGS_KEY, Build.FINGERPRINT).apply()
        }
    }

    /**
     * Writes the PCM into the pipe a page at a time, only when there is room for it: a write never
     * blocks, so a recognizer that stops reading cannot hold the session (or a thread) hostage. At
     * most [FEED_SPEED] times as fast as it plays: poured in at once, the on-device recognizer
     * misses the start of the words after a pause.
     */
    private suspend fun feed(sink: ParcelFileDescriptor, pcm: ByteArray) {
        val ready = StructPollfd().apply { fd = sink.fileDescriptor; events = OsConstants.POLLOUT.toShort() }
        var offset = 0
        while (offset < pcm.size) {
            coroutineContext.ensureActive()
            if (Os.poll(arrayOf(ready), POLL_MS) == 0) continue
            if (ready.revents.toInt() and (OsConstants.POLLERR or OsConstants.POLLHUP) != 0) return
            val written = Os.write(sink.fileDescriptor, pcm, offset, minOf(PIPE_CHUNK, pcm.size - offset))
            offset += written
            delay(written / (BYTES_PER_MS * FEED_SPEED))
        }
    }

    @RequiresApi(33)
    private suspend fun askLanguages(): TaoSpeechLanguages? {
        val recognizer = SpeechRecognizer.createOnDeviceSpeechRecognizer(appContext)
        return try {
            withTimeoutOrNull(LANGUAGES_TIMEOUT_MS) {
                suspendCancellableCoroutine { continuation ->
                    recognizer.checkRecognitionSupport(intent(language()), appContext.mainExecutor, object : RecognitionSupportCallback {
                        override fun onSupportResult(support: RecognitionSupport) {
                            if (continuation.isActive) continuation.resume(TaoSpeechLanguages(
                                support.installedOnDeviceLanguages, support.pendingOnDeviceLanguages, support.supportedOnDeviceLanguages))
                        }
                        override fun onError(error: Int) { if (continuation.isActive) continuation.resume(null) }
                    })
                }
            }
        } finally {
            recognizer.destroy()
        }
    }

    @RequiresApi(33)
    private suspend fun triggerDownload(language: String) {
        val recognizer = SpeechRecognizer.createOnDeviceSpeechRecognizer(appContext)
        try {
            if (Build.VERSION.SDK_INT >= 34) withTimeoutOrNull(DOWNLOAD_WAIT_MS) {
                suspendCancellableCoroutine { continuation ->
                    fun done() { if (continuation.isActive) continuation.resume(Unit) }
                    recognizer.triggerModelDownload(intent(language), appContext.mainExecutor, object : ModelDownloadListener {
                        override fun onProgress(completedPercent: Int) {}
                        override fun onSuccess() = done()
                        override fun onScheduled() = done()
                        override fun onError(error: Int) = done()
                    })
                }
            } else {
                recognizer.triggerModelDownload(intent(language))
                // The request is sent once the recognizer has connected to its service.
                delay(DOWNLOAD_HANDOFF_MS)
            }
        } finally {
            recognizer.destroy()
        }
    }

    private companion object {
        const val CODEC_TIMEOUT_US = 10_000L
        /** What a pipe that reports room takes without blocking (`PIPE_BUF`). */
        const val PIPE_CHUNK = 4_096
        const val POLL_MS = 250
        /** 16 kHz, 16-bit mono. */
        const val BYTES_PER_MS = TAO_SPEECH_RATE * 2 / 1000L
        const val FEED_SPEED = 16
        /** Ten minutes of 16 kHz mono: a longer note goes without a transcript. */
        const val MAX_PCM_BYTES = 10 * 60 * TAO_SPEECH_RATE * 2
        const val RECOGNITION_SLACK_MS = 20_000L
        const val LANGUAGES_TIMEOUT_MS = 5_000L
        const val DOWNLOAD_WAIT_MS = 10_000L
        const val DOWNLOAD_HANDOFF_MS = 2_000L
    }
}
