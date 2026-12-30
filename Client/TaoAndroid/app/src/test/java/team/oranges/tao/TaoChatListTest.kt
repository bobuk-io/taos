package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The chat list's pure rules (docs/client-ui.md §4.3.1): row previews, search, row actions, and per-chat composers. */
class TaoChatListTest {
    private val words = TaoPreviewWords(
        photo = "Photo", video = "Video", voice = "Voice message", file = { "File · $it" },
        typing = "typing…", message = "Message", sayHello = "Say hello 👋", botStart = "Bot · tap to start"
    )
    private val peer = TaoContact("peer-account", "Zoë", "k", "s", "person")
    private val bot = TaoContact("bot-account", "Weather", "k", "s", "bot")

    private fun message(text: String, vararg attachments: TaoAttachment, outgoing: Boolean = false, streaming: Boolean = false) =
        TaoMessage("m", peer.accountId, text, 1, null, outgoing, if (outgoing) "sent" else "received", attachments = attachments.toList(), streaming = streaming)

    private fun preview(message: TaoMessage, duration: Long? = null) = taoPreviewText(message, words) { _, _ -> duration }

    @Test fun aPreviewNamesWhatIsAttachedWithItsCaption() {
        assertEquals("Photo", preview(message("", TaoAttachment("image", "a.jpg", "image/jpeg"))))
        assertEquals("Photo · Beach day", preview(message("Beach  day", TaoAttachment("image", "a.jpg", "image/jpeg"))))
        assertEquals("File · Tickets.pdf", preview(message("", TaoAttachment("file", "Tickets.pdf", "application/pdf"))))
        assertEquals("Video", preview(message("", TaoAttachment("video", "clip.mp4", "video/mp4"))))
        assertEquals("Video · Look", preview(message("Look", TaoAttachment("file", "clip.mov", "video/quicktime"))))
        assertEquals("Voice message", preview(message("", TaoAttachment("audio", "voice.m4a", "audio/mp4"))))
        assertEquals("Voice message 0:07", preview(message("", TaoAttachment("audio", "voice.m4a", "audio/mp4")), duration = 6_600))
    }

    @Test fun aPreviewIsPlainTextOrSaysWhyItIsEmpty() {
        assertEquals("Berlin today", preview(message("## Berlin today")))
        assertEquals("#hashtag", preview(message("#hashtag")))
        assertEquals("Ready?", preview(message("Ready?\n:::[Yes|Yes=>yes]")))
        assertEquals("Message", preview(message(":::[Go]")))
        assertEquals("typing…", preview(message("", streaming = true)))
        assertEquals("Message", preview(message("")))
    }

    @Test fun aRowPreviewIsTypingThenDraftThenMessageThenInvitation() {
        val last = message("Hi")
        fun row(summary: TaoChatSummary) = taoRowPreview(summary, words)
        assertEquals(TaoRowPreview(TaoRowPreview.Kind.TYPING, "typing…"), row(TaoChatSummary(peer, last, 0, typing = true, draft = "draft")))
        assertEquals(TaoRowPreview(TaoRowPreview.Kind.DRAFT, "Happy birthday"), row(TaoChatSummary(peer, last, 0, false, draft = "Happy birthday")))
        assertEquals(TaoRowPreview(TaoRowPreview.Kind.MESSAGE, "Hi"), row(TaoChatSummary(peer, last, 0, false)))
        assertEquals(TaoRowPreview(TaoRowPreview.Kind.INVITATION, "Say hello 👋"), row(TaoChatSummary(peer, null, 0, false)))
        assertEquals(TaoRowPreview(TaoRowPreview.Kind.INVITATION, "Bot · tap to start"), row(TaoChatSummary(bot, null, 0, false)))
    }

    @Test fun searchMatchesNameAccountIdOrPreviewBlindToCaseAndAccents() {
        val chats = listOf(TaoChatSummary(bot, message("Rain after 18:00"), 0, false), TaoChatSummary(peer, null, 0, false))
        val previews = mapOf(bot.accountId to "Rain after 18:00", peer.accountId to "Say hello 👋")
        fun search(query: String) = taoSearchChats(chats, query) { previews.getValue(it.contact.accountId) }.map { it.contact.accountId }
        assertEquals(listOf(peer.accountId), search(" zoe "))
        assertEquals(listOf(bot.accountId), search("BOT-ACC"))
        assertEquals(listOf(bot.accountId), search("rain"))
        assertEquals(listOf(bot.accountId, peer.accountId), search(""))
        assertTrue(search("snow").isEmpty())
    }

    @Test fun aRowOffersPinUnreadContactInfoTalkAndRemoveInTheMenusOrder() {
        assertEquals(listOf(TaoChatRowAction.PIN, TaoChatRowAction.MARK_UNREAD, TaoChatRowAction.CONTACT_INFO, TaoChatRowAction.TALK, TaoChatRowAction.REMOVE),
            taoChatRowActions(TaoChatSummary(peer, null, 0, false)))
        assertEquals(listOf(TaoChatRowAction.UNPIN, TaoChatRowAction.MARK_READ, TaoChatRowAction.CONTACT_INFO, TaoChatRowAction.TALK, TaoChatRowAction.REMOVE),
            taoChatRowActions(TaoChatSummary(peer, null, 3, false, pinned = true)))
    }

    @Test fun anEditBorrowsTheFieldAndGivesTheDraftBack() {
        val draft = TaoComposerState(text = "Half a thought")
        val editing = draft.beginEdit(message("Sent text", outgoing = true))
        assertEquals("Sent text", editing.text)
        assertEquals("m", editing.editingId)
        assertNull(editing.draft) // an edit is not an unsent message
        // A second edit keeps the draft the first one interrupted.
        val again = editing.copy(text = "Sent text, changed").beginEdit(message("Other", outgoing = true).copy(messageId = "n"))
        assertEquals("Half a thought", again.preEditText)
        val back = again.endEdit()
        assertEquals(TaoComposerState(text = "Half a thought"), back)
        assertEquals("Half a thought", back.draft)
        assertTrue(TaoComposerState().beginEdit(message("x", outgoing = true)).endEdit().isEmpty)
        assertNull(TaoComposerState(text = "   ").draft)
    }
}
