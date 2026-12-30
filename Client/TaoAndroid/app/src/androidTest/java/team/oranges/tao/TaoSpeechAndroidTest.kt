package team.oranges.tao

import android.Manifest
import android.content.Context
import android.os.Bundle
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.util.Locale

/**
 * Transcription against the device's own on-device recognizer, where it has one that knows the
 * device's language — skipped where it has not: speech made by the device's text-to-speech, handed
 * over as a recording, comes back as its words.
 */
@RunWith(AndroidJUnit4::class)
class TaoSpeechAndroidTest {
    private val context: Context = ApplicationProvider.getApplicationContext()

    @Test fun aSpokenNoteComesBackAsItsWords() = runBlocking {
        InstrumentationRegistry.getInstrumentation().uiAutomation.grantRuntimePermission(context.packageName, Manifest.permission.RECORD_AUDIO)
        val transcriber = TaoSpeechTranscriber(context)
        transcriber.refreshLanguages()
        assumeTrue("no on-device recognizer for ${transcriber.language()}", transcriber.canTranscribe())
        val speech = synthesize("Hello, this is a voice note from the walkie talkie.")
        assumeTrue("no text-to-speech voice", speech != null)
        val transcript = try { transcriber.transcribe(speech!!) } catch (error: TaoSpeechException) {
            // Android 13's recognizer does not name its languages before it is asked for one it has not.
            assumeTrue("the recognizer has no ${transcriber.language()}", error.code != SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE &&
                error.code != SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED)
            throw error
        }.orEmpty().lowercase(Locale.ROOT)
        assertTrue(transcript, "hello" in transcript && "voice" in transcript)
    }

    /** `text` spoken by the device's text-to-speech in US English, as a WAV file's bytes; null when it cannot. */
    private suspend fun synthesize(text: String): ByteArray? {
        val file = File(context.cacheDir, "speech-test.wav").apply { delete() }
        val ready = CompletableDeferred<Boolean>()
        val done = CompletableDeferred<Boolean>()
        val engine = withContext(Dispatchers.Main) { TextToSpeech(context) { ready.complete(it == TextToSpeech.SUCCESS) } }
        try {
            if (withTimeoutOrNull(20_000) { ready.await() } != true) return null
            if (engine.setLanguage(Locale.US) < TextToSpeech.LANG_AVAILABLE) return null
            engine.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                override fun onStart(utteranceId: String?) {}
                override fun onDone(utteranceId: String?) { done.complete(true) }
                @Deprecated("Deprecated in Java")
                override fun onError(utteranceId: String?) { done.complete(false) }
            })
            if (engine.synthesizeToFile(text, Bundle(), file, "test") != TextToSpeech.SUCCESS) return null
            if (withTimeoutOrNull(20_000) { done.await() } != true) return null
            return file.readBytes()
        } finally {
            engine.shutdown()
            file.delete()
        }
    }
}
