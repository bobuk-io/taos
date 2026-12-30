package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Test

/** docs/client.md "Notification text comes from the device": the table, row by row. */
class TaoNotificationTextTest {
    companion object {
        internal val words = TaoNotificationWords(photo = "Photo", video = "Video", voice = "Voice message", file = "File",
            contact = { "Contact: $it" }, location = "📍 Location", locationNamed = { "📍 $it" }, secret = "Secret received",
            newMessage = "New message")
    }

    private fun received(text: String = "", attachments: List<TaoAttachment> = emptyList(), card: TaoContactCard? = null,
                         location: TaoLocation? = null, secret: TaoSecretRequest? = null) =
        TaoMessage("c1", "peer", text, 1, 1, false, "received", attachments = attachments, contactCard = card, location = location,
            secretRequest = secret)

    @Test fun aTextIsItsVisibleTextOnOneLineAtMost180Characters() {
        assertEquals("Hello there", taoNotificationText(received("\n Hello \nthere"), words))
        assertEquals("a".repeat(177) + "...", taoNotificationText(received("a".repeat(181)), words))
        assertEquals("a".repeat(180), taoNotificationText(received("a".repeat(180)), words))
        // Markdown and a bot's buttons are not text a person reads.
        assertEquals("Pick one", taoNotificationText(received("Pick one\n:::[A|a=>a]"), words))
    }

    @Test fun withoutTextTheAttachmentCardOrPlaceSpeaks() {
        assertEquals("Photo", taoNotificationText(received(attachments = listOf(TaoAttachment("image", "p.jpg", "image/jpeg"))), words))
        assertEquals("Video", taoNotificationText(received(attachments = listOf(TaoAttachment("video", "clip.mp4", "video/mp4"))), words))
        assertEquals("Voice message", taoNotificationText(received(attachments = listOf(TaoAttachment("audio", "note.m4a", "audio/mp4"))), words))
        assertEquals("File", taoNotificationText(received(attachments = listOf(TaoAttachment("file", "a.pdf", "application/pdf"))), words))
        // The first attachment decides, as the sender's preview did.
        assertEquals("Video", taoNotificationText(received(attachments = listOf(TaoAttachment("video", "c.mp4", "video/mp4"),
            TaoAttachment("image", "p.jpg", "image/jpeg"))), words))
        val card = TaoContactCard("AEdMLa1Yg4jfrbvWb5ql3OyCPRVwISKaF20kqsuxIfO", "Wika", "bot", "s", "e")
        assertEquals("Contact: Wika", taoNotificationText(received(card = card), words))
    }

    @Test fun aLocationNamesThePlaceNeverThePoint() {
        val point = TaoLocation(50.4501, 30.5241, title = null)
        assertEquals("📍 Location", taoNotificationText(received(point.fallbackText(), location = point), words))
        assertEquals("📍 Maidan", taoNotificationText(received(point.fallbackText(), location = point.copy(title = "Maidan")), words))
        assertEquals("📍 " + "m".repeat(177) + "...", taoNotificationText(received(location = point.copy(title = "m".repeat(200))), words))
    }

    @Test fun anythingElseIsANewMessage() {
        assertEquals("New message", taoNotificationText(received(), words))
        assertEquals("PIN?", taoNotificationText(received(secret = TaoSecretRequest("r", "PIN?", null)), words))
    }
}
