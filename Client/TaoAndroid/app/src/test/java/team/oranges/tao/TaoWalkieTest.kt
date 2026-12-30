package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Locale

/** The Walkie-Talkie's rules (docs/client-ui.md §4.12, §4.19): what it plays or reads out, and in which voice. */
class TaoWalkieTest {
    private val mom = "mom-account"
    private val note = TaoAttachment("audio", "voice.m4a", "audio/mp4", data = "AAAA")

    private fun arrival(text: String = "", attachments: List<TaoAttachment> = emptyList(), contactId: String = mom) =
        TaoMessage("m1", contactId, text, 1, 1, false, "received", attachments = attachments)

    @Test fun aVoiceNoteFromTheContactPlaysAndTextIsReadOut() {
        assertEquals(TaoWalkieResponse.Play(1, note),
            taoWalkieResponse(arrival(attachments = listOf(TaoAttachment("image", "a.png", "image/png"), note)), mom, playingVoiceNote = false))
        assertEquals(TaoWalkieResponse.Speak("On my way"), taoWalkieResponse(arrival("  On my way "), mom, playingVoiceNote = false))
    }

    @Test fun aKeyboardIsNeverReadOut() {
        assertEquals(TaoWalkieResponse.Speak("Pick one"),
            taoWalkieResponse(arrival("Pick one\n:::[Yes] [No=>no]"), mom, playingVoiceNote = false))
        assertEquals(TaoWalkieResponse.None, taoWalkieResponse(arrival(":::[Yes] [No]"), mom, playingVoiceNote = false))
    }

    @Test fun itStaysSilentForOtherChatsOurOwnStreamingAndQuietMessages() {
        val text = arrival("Hello")
        assertEquals(TaoWalkieResponse.None, taoWalkieResponse(text, null, playingVoiceNote = false))
        assertEquals(TaoWalkieResponse.None, taoWalkieResponse(text.copy(contactId = "dad"), mom, playingVoiceNote = false))
        assertEquals(TaoWalkieResponse.None, taoWalkieResponse(text.copy(outgoing = true), mom, playingVoiceNote = false))
        assertEquals(TaoWalkieResponse.None, taoWalkieResponse(text.copy(streaming = true), mom, playingVoiceNote = false))
        assertEquals(TaoWalkieResponse.None, taoWalkieResponse(text.copy(quiet = true), mom, playingVoiceNote = false))
        assertEquals(TaoWalkieResponse.None, taoWalkieResponse(arrival("   "), mom, playingVoiceNote = false))
    }

    @Test fun aNotePlayingKeepsTheFloorFromTextButNotFromANewerNote() {
        assertEquals(TaoWalkieResponse.None, taoWalkieResponse(arrival("Same words"), mom, playingVoiceNote = true))
        assertEquals(TaoWalkieResponse.Play(0, note), taoWalkieResponse(arrival(attachments = listOf(note)), mom, playingVoiceNote = true))
    }

    @Test fun theLanguageIsTheLikeliestGuessWhenItIsLikelyEnough() {
        assertEquals("ru", taoSpokenLanguage(listOf("uk" to 0.3f, "ru" to 0.65f)))
        assertNull(taoSpokenLanguage(listOf("ga" to 0.2f, "en" to 0.3f)))
        assertNull(taoSpokenLanguage(emptyList()))
    }

    private val voices = listOf(
        TaoVoiceChoice("en-us-a", "en-US", local = true, quality = 300),
        TaoVoiceChoice("en-gb-a", "en-GB", local = true, quality = 300),
        TaoVoiceChoice("ru-ru-low", "ru-RU", local = true, quality = 200),
        TaoVoiceChoice("ru-ru-high", "ru-RU", local = true, quality = 400),
        TaoVoiceChoice("ru-ru-network", "ru-RU", local = false, quality = 500),
        TaoVoiceChoice("uk-ua-network", "uk-UA", local = false, quality = 500)
    )

    @Test fun aReplyIsReadInTheVoiceOfItsOwnLanguage() {
        // A Russian answer on an English phone: the best Russian voice the phone has, never a network one.
        assertEquals("ru-ru-high", taoWalkieVoice("ru", voices, Locale.US)?.name)
        // English on a British phone: the phone's own region first.
        assertEquals("en-gb-a", taoWalkieVoice("en", voices, Locale.UK)?.name)
        assertEquals("en-us-a", taoWalkieVoice("en", voices, Locale.US)?.name)
    }

    @Test fun withoutAVoiceForTheTextThePhonesLanguageReads() {
        // Ukrainian only over the network: the phone's language instead.
        assertEquals("en-gb-a", taoWalkieVoice("uk", voices, Locale.UK)?.name)
        assertEquals("ru-ru-high", taoWalkieVoice(null, voices, Locale.forLanguageTag("ru-RU"))?.name)
        assertNull(taoWalkieVoice("fr", voices, Locale.FRANCE))
    }

    @Test fun longTextIsCutBetweenWordsIntoPiecesTheEngineTakes() {
        assertEquals(listOf("Short reply"), taoSpeechChunks(" Short reply ", 4000))
        val pieces = taoSpeechChunks("one two three four five", 9)
        assertEquals(listOf("one two", "three", "four five"), pieces)
        assertTrue(pieces.all { it.length <= 9 })
        assertEquals(listOf("abcd", "efgh", "ij"), taoSpeechChunks("abcdefghij", 4))
        assertTrue(taoSpeechChunks("   ", 10).isEmpty())
    }
}
