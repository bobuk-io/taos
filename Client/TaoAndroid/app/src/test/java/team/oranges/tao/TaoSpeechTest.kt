package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Locale
import kotlin.math.abs

/** Voice-note transcription (docs/client-ui.md §4.9, §4.16.1): what the phone can do, the language, the audio it is handed. */
class TaoSpeechTest {
    private val languages = TaoSpeechLanguages(installed = listOf("en-US"), pending = listOf("de-DE"), supported = listOf("ru-RU", "en-US", "uk_UA"))

    private fun availability(sdk: Int = 34, onDevice: Boolean = true, takes: Boolean = true, known: TaoSpeechLanguages? = languages, language: String = "en-US") =
        taoSpeechAvailability(sdk, onDevice, takes, known, language)

    @Test fun aPhoneWithoutARecognizerThatTakesRecordingsTranscribesNothing() {
        assertEquals(TaoSpeechAvailability.NEEDS_ANDROID_13, availability(sdk = 32))
        assertEquals(TaoSpeechAvailability.NO_RECOGNIZER, availability(onDevice = false))
        assertEquals(TaoSpeechAvailability.TAKES_NO_RECORDINGS, availability(takes = false))
    }

    @Test fun theLanguageDecidesTheRest() {
        assertEquals(TaoSpeechAvailability.READY, availability(language = "en_us"))
        assertEquals(TaoSpeechAvailability.DOWNLOADING, availability(language = "de-DE"))
        assertEquals(TaoSpeechAvailability.NOT_DOWNLOADED, availability(language = "ru-RU"))
        assertEquals(TaoSpeechAvailability.NOT_DOWNLOADED, availability(language = "uk-UA"))
        assertEquals(TaoSpeechAvailability.LANGUAGE_UNAVAILABLE, availability(language = "fr-FR"))
    }

    @Test fun aRecognizerThatWillNotSayIsSimplyTried() {
        assertEquals(TaoSpeechAvailability.READY, availability(known = null, language = "fr-FR"))
        assertEquals(TaoSpeechAvailability.READY, availability(known = TaoSpeechLanguages(emptyList(), emptyList(), emptyList()), language = "fr-FR"))
    }

    @Test fun thePickerListsEachLanguageOnceTheDownloadedFirst() {
        assertEquals(listOf("en-US", "de-DE", "ru-RU", "uk_UA"), languages.all)
    }

    @Test fun theLanguageResolvesAsOnIos() {
        val available = listOf("ru-RU", "en-GB", "en-US", "de-DE")
        assertEquals("en-GB", taoResolvedSpeechLanguage("en_gb", available))
        assertEquals("ru-RU", taoResolvedSpeechLanguage("ru", available))
        assertEquals("de-DE", taoResolvedSpeechLanguage("de-AT", available))
        assertEquals("en-US", taoResolvedSpeechLanguage("ja-JP", available))
        assertEquals("de-DE", taoResolvedSpeechLanguage("ja-JP", listOf("ru-RU", "de-DE")))
        assertEquals("pt-BR", taoResolvedSpeechLanguage("pt_BR", emptyList()))
    }

    @Test fun aLanguageIsNamedAsTheIphonesPickerNamesIt() {
        assertEquals("English (United States) (en-US)", taoSpeechLanguageName("en-US", Locale.ENGLISH))
    }

    @Test fun theSegmentsMakeOneTranscript() {
        assertEquals("Hello. The second part.", taoJoinedTranscript(listOf(" Hello. ", "", "The second part.")))
        assertEquals("", taoJoinedTranscript(emptyList()))
    }

    private fun resample(channels: Int, rate: Int, vararg buffers: ShortArray): List<Short> {
        val resampler = TaoSpeechResampler(channels, rate)
        val out = mutableListOf<Short>()
        buffers.forEach { resampler.push(it, it.size) { sample -> out += sample } }
        return out
    }

    @Test fun sixteenKilohertzMonoGoesThroughUntouched() {
        val samples = shortArrayOf(0, 100, -100, 32767, -32768)
        assertEquals(samples.toList(), resample(1, 16_000, samples))
    }

    @Test fun stereoIsMixedDownAndAHigherRateAveraged() {
        // 48 kHz stereo, left 300 and right 100: a third as many samples, each the middle of the two.
        val frames = 4_800
        val stereo = ShortArray(frames * 2) { if (it % 2 == 0) 300 else 100 }
        val out = resample(2, 48_000, stereo)
        assertEquals(frames / 3, out.size)
        assertTrue(out.all { it == 200.toShort() })
    }

    @Test fun theCountFollowsTheRateAcrossBuffers() {
        val second = ShortArray(44_100) { (it % 50).toShort() }
        val whole = resample(1, 44_100, second)
        assertTrue("${whole.size}", abs(whole.size - 16_000) <= 1)
        // Cut into decoder-sized buffers, the same samples come out.
        val pieces = second.toList().chunked(1_024).map { it.toShortArray() }.toTypedArray()
        assertEquals(whole, resample(1, 44_100, *pieces))
    }

    @Test fun aLowerRateRepeatsItsSamples() {
        assertEquals(listOf<Short>(1, 1, 2, 2, 3, 3), resample(1, 8_000, shortArrayOf(1, 2, 3)))
    }
}
