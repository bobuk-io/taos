package team.oranges.tao

import android.content.Context
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File
import java.io.IOException

/** What a composer's Send makes of its tray, and how a file may go (docs/client.md "Attachments"). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoComposerSendTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private fun file(name: String, recording: Boolean = false) = TaoPickedFile(Uri.parse("file:///tray/$name"), name, "audio/mp4", recording)
    private fun route(contactId: String = "peer", capabilities: suspend () -> Set<String>) = runBlocking { taoFileRoute(contactId, capabilities) }

    @Test fun onlyTheBrokersAnswerSaysItHasNoEncryptedFiles() {
        assertEquals(TaoFileRoute.Upload(TaoFileUploadMode.JSON), route { setOf("encrypted-files") })
        assertEquals(TaoFileRoute.Upload(TaoFileUploadMode.RAW), route { setOf("encrypted-files", "raw-file-upload") })
        assertEquals(TaoFileRoute.Inline, route { emptySet() })
        assertEquals(TaoFileRoute.Inline, route(TaoWe.CHAT_ID) { setOf("encrypted-files") })
        assertEquals(TaoFileRoute.Inline, route { throw TaoServerException(404, "Not Found") })
    }

    @Test fun aBrokerThatDoesNotAnswerIsUnknownNotOld() {
        for (error in listOf(IOException("offline"), TaoServerException(503, "down"), TaoServerException(429, "busy"), IllegalStateException("not JSON")))
            assertEquals(TaoFileRoute.Unknown(error), route { throw error })
        try { route { throw CancellationException() }; fail("A cancelled question has no answer") } catch (_: CancellationException) { }
    }

    @Test fun everythingStagedIsOneMessageAndEachKeptRecordingItsOwn() {
        val a = file("a"); val b = file("b"); val voice = file("v1", recording = true); val later = file("v2", recording = true)
        assertEquals(listOf(TaoStagedMessage(listOf(a, b), "hi")), taoStagedMessages(listOf(a, b), "hi"))
        assertEquals(listOf(TaoStagedMessage(listOf(voice), ""), TaoStagedMessage(listOf(later), ""), TaoStagedMessage(listOf(a), "hi")),
            taoStagedMessages(listOf(voice, a, later), "hi"))
        assertEquals(listOf(TaoStagedMessage(listOf(voice), "")), taoStagedMessages(listOf(voice), "  "))
        assertEquals(listOf(TaoStagedMessage(listOf(voice), ""), TaoStagedMessage(emptyList(), "hi")), taoStagedMessages(listOf(voice), "hi"))
    }

    @Test fun whatWentLeavesTheComposerAndWhatCameSinceStays() {
        val sent = file("sent"); val added = file("added")
        val composer = TaoComposerState("caption", staged = listOf(sent, added), replyToId = "quoted")
        assertEquals(TaoComposerState("", staged = listOf(added)), composer.afterSending(listOf(sent), "caption", "quoted"))
        assertEquals("and more", composer.copy(text = "caption and more").afterSending(listOf(sent), "caption", "quoted").text)
        assertEquals("another", composer.copy(text = "another").afterSending(listOf(sent), "caption", "quoted").text)
        assertEquals("newer", composer.copy(replyToId = "newer").afterSending(listOf(sent), "caption", "quoted").replyToId)
        // A recording goes without the text, which stays for its own message.
        assertEquals("caption", composer.afterSending(listOf(sent), "", null).text)
    }

    @Test fun anEditBegunMeanwhileGetsBackAnEmptyDraft() {
        val editing = TaoComposerState("the edited message", editingId = "m1", preEditText = "caption", staged = listOf(file("sent")))
        val after = editing.afterSending(listOf(file("sent")), "caption", null)
        assertEquals("the edited message", after.text)
        assertEquals("", after.preEditText)
        assertTrue(after.staged.isEmpty())
    }

    @Test fun aKeptRecordingTakesNoPlaceInTheTrayAndBringsItsReplyBack() {
        val full = TaoComposerState("draft", staged = List(TAO_MAX_ATTACHMENTS) { file("f$it") })
        val kept = full.keepRecording(file("voice", recording = true), "quoted")
        assertEquals(TAO_MAX_ATTACHMENTS + 1, kept.staged.size)
        assertEquals("quoted", kept.replyToId)
        assertEquals("draft", kept.text)
        assertEquals("chosen since", full.copy(replyToId = "chosen since").keepRecording(file("voice", recording = true), "quoted").replyToId)
        val one = TaoComposerState().keepRecording(file("voice", recording = true), null)
        assertEquals(TAO_MAX_ATTACHMENTS, one.room)
        val (staged, refused) = one.stage(List(TAO_MAX_ATTACHMENTS) { file("f$it") })
        assertTrue(refused.isEmpty())
        assertEquals(TAO_MAX_ATTACHMENTS + 1, staged.staged.size)
    }

    @Test fun aKeptRecordingIsSealedOnDiskAndGoesWithItsFile() {
        val sealer = TaoLocalSealer(TaoLocalSealer.randomKey())
        val directory = TaoAccountScope.primary(context).keptRecordings.directory
        val recordings = TaoKeptRecordings(directory) { sealer }
        val audio = ByteArray(200_000) { (it % 251).toByte() }
        val kept = recordings.keep(audio, "voice-1.m4a", "audio/mp4")
        assertTrue(kept.recording)
        val file = File(checkNotNull(kept.uri.path))
        assertFalse(String(file.readBytes(), Charsets.ISO_8859_1).contains(String(audio.copyOf(64), Charsets.ISO_8859_1)))
        assertArrayEquals(audio, recordings.read(kept))
        TaoCameraPhotos.discard(context, kept)
        assertFalse(file.exists())
    }
}
