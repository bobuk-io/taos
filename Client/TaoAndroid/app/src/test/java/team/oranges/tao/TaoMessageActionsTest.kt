package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Locale

/** The pure rules behind the message menu, forwarding, reactions, inline images and the directory. */
class TaoMessageActionsTest {
    private fun message(text: String, outgoing: Boolean = true, attachments: List<TaoAttachment> = emptyList(), streaming: Boolean = false,
                        status: String = "sent") =
        TaoMessage("m", "peer", text, 1_800_000_000_000L, 1, outgoing, status, attachments = attachments, streaming = streaming)

    private val photo = TaoAttachment("image", "p.jpg", "image/jpeg", "AAAA")
    private val voice = TaoAttachment("audio", "v.m4a", "audio/mp4", "AAAA", description = "Buy milk")
    private val pdf = TaoAttachment("file", "Tickets.pdf", "application/pdf", "AAAA")

    @Test fun aForwardNamesItsFirstAuthorOnTheWireAndInTheSelfSyncCopy() {
        val origin = TaoForwardOrigin("mom-account", "Mom")
        val payload = TaoWire.messagePayload("Dinner at 7", "c-1", forwardedFrom = origin)
        assertEquals("mom-account", payload.getJSONObject("forwarded_from").getString("account_id"))
        assertEquals("Mom", payload.getJSONObject("forwarded_from").getString("display_name"))
        assertFalse(payload.has("thread_root_id"))
        assertEquals(origin, (TaoWire.decode(payload.toString()) as TaoPayload.Message).forwardedFrom)
        val copy = TaoWire.selfSyncCopy(payload, "dad-account", 12)
        assertEquals(origin, (TaoWire.decode(copy.toString()) as TaoPayload.Message).forwardedFrom)
    }

    @Test fun onlyAFinishedMessageWithSomethingInItIsForwarded() {
        assertTrue(taoCanForward(message("hi")))
        assertTrue(taoCanForward(message("", attachments = listOf(voice))))
        assertFalse(taoCanForward(message("")))
        assertFalse(taoCanForward(message("half an answer", streaming = true)))
    }

    @Test fun chipsSortByCountThenTheQuickSetAndNameYouFirst() {
        val names = mapOf("mom" to "Mom", "dad" to "Dad")
        val summaries = taoReactionSummaries(
            mapOf("🙏" to setOf("mom"), "🔥" to setOf("dad"), "🦄" to setOf("dad"), "👍" to setOf("me", "mom", "dad"), "😮" to emptySet()),
            ownAccountId = "me", you = "You"
        ) { names[it] ?: taoShortAccount(it) }
        assertEquals(listOf("👍", "🔥", "🙏", "🦄"), summaries.map { it.emoji })
        assertEquals(listOf("You", "Dad", "Mom"), summaries[0].reactorNames)
        assertTrue(summaries[0].includesMe)
        assertEquals(3, summaries[0].count)
        assertFalse(summaries[1].includesMe)
        assertEquals(listOf("👍", "❤️", "😂", "🎉", "🔥", "😮", "😢", "🙏"), TaoQuickReactions)
    }

    @Test fun aCaptionIsEditableButAVoiceOrFileAloneIsNot() {
        fun items(message: TaoMessage) = taoMessageMenuItems(message, canThread = true, inThread = false, aiGateway = true) { false }
        assertTrue(items(message("Look at this", attachments = listOf(photo))).edit)
        assertFalse(items(message("", attachments = listOf(voice))).edit)
        assertFalse(items(message("still typing", streaming = true)).edit)
        assertFalse(items(message("theirs", outgoing = false)).edit)
        assertFalse(items(message(":::[Yes|yes]")).edit) // buttons only: nothing visible to edit
    }

    @Test fun theAIActionsNeedTheGatewayTheMainChatAndText() {
        fun ai(message: TaoMessage, inThread: Boolean = false, aiGateway: Boolean = true) =
            taoMessageMenuItems(message, canThread = !inThread, inThread = inThread, aiGateway = aiGateway) { false }.ai
        assertTrue(ai(message("Hello")))
        assertFalse(ai(message("Hello"), aiGateway = false))
        assertFalse(ai(message("Hello"), inThread = true))
        assertFalse(ai(message("", attachments = listOf(pdf))))
        assertFalse(ai(message("   ")))
    }

    @Test fun theMenuOffersWhatTheMessageHolds() {
        val voiceNote = taoMessageMenuItems(message("", attachments = listOf(voice)), canThread = true, inThread = false, aiGateway = true) { false }
        assertEquals("Buy milk", voiceNote.transcript)
        assertNull(voiceNote.text)
        assertTrue(voiceNote.share)
        assertNull(voiceNote.image)
        val code = taoMessageMenuItems(message("Run:\n```sh\nmake\n```\nthen\n~~~\ntest\n~~~"), canThread = false, inThread = false, aiGateway = true) { false }
        assertEquals("make\n\ntest", code.code)
        assertFalse(code.replyInThread)
        assertFalse(code.share)
        val failed = taoMessageMenuItems(message("x", status = "failed"), canThread = false, inThread = false, aiGateway = true) { false }
        assertTrue(failed.retry)
        // Pin, or Unpin for a pinned one — in a thread too (§4.14.1 item 9).
        assertFalse(failed.pinned)
        assertTrue(taoMessageMenuItems(message("x"), canThread = false, inThread = true, aiGateway = true, pinned = true) { false }.pinned)
    }

    @Test fun aTextWithALinkOffersItAndAVideoThePlayer() {
        fun items(text: String, canWatch: Boolean = true) = taoMessageMenuItems(message(text), canThread = true, inThread = false, aiGateway = false,
            canWatch = { canWatch && TaoYouTubeLink.parse(it) != null }) { false }
        items("See http://example.org/a, https://youtu.be/aqz-KE-bpKQ").run {
            assertEquals("http://example.org/a", link); assertEquals("http://example.org/a", webLink); assertFalse(watch)
        }
        assertTrue(items("https://youtu.be/aqz-KE-bpKQ").watch)
        assertFalse(items("https://youtu.be/aqz-KE-bpKQ", canWatch = false).watch)
        // The only image's address stays Copy Link's; an image is no link to open.
        items("![a](https://img.example.org/a.png) https://example.org/b").run {
            assertEquals("https://img.example.org/a.png", link); assertEquals("https://example.org/b", webLink)
        }
        items("Nothing").run { assertNull(link); assertNull(webLink) }
        // A location's fallback line has a map link the bubble does not show.
        val place = message("https://maps.example.org/?q=1,2").copy(location = TaoLocation(1.0, 2.0, null, 1L, null, null))
        assertNull(taoMessageMenuItems(place, canThread = true, inThread = false, aiGateway = false) { false }.webLink)
    }

    @Test fun theImageItemsActOnTheAttachmentOrTheOnlyLoadedInlineImage() {
        val attached = taoMessageMenuItems(message("![chart](https://example.com/c.png)", attachments = listOf(photo)), true, false, true) { true }
        assertEquals(TaoMenuImage.Attachment(photo), attached.image)
        assertNull(attached.link) // the attachment is the message's image, not the inline one
        val inline = message("Weather\n![radar](https://example.com/radar.png)")
        val loading = taoMessageMenuItems(inline, true, false, true) { false }
        assertNull(loading.image)
        assertEquals("https://example.com/radar.png", loading.link)
        assertFalse(loading.share)
        val loaded = taoMessageMenuItems(inline, true, false, true) { it == "https://example.com/radar.png" }
        assertEquals(TaoMenuImage.Inline(TaoMarkdownImage("radar", "https://example.com/radar.png")), loaded.image)
        assertTrue(loaded.share)
        val two = taoMessageMenuItems(message("![a](https://x/a.png) ![b](https://x/b.png)"), true, false, true) { true }
        assertNull(two.image)
        assertNull(two.link)
    }

    @Test fun theMenuCopiesWhatTheMessageHolds() {
        val video = TaoAttachment("video", "clip.mp4", "video/mp4")
        val movieFile = TaoAttachment("file", "c.mov", "video/quicktime")
        fun items(vararg attachments: TaoAttachment) = taoMessageMenuItems(message("", attachments = attachments.toList()), true, false, true) { false }

        // Nothing to copy: no photo or video, or a movie sent as a file.
        for (none in listOf(items(), items(pdf), items(voice), items(movieFile), items(pdf, movieFile))) {
            assertNull(none.copyImage)
            assertNull(none.copyVideo)
            assertTrue(none.album.isEmpty())
        }
        // One photo.
        for (one in listOf(items(photo), items(photo, pdf), items(voice, photo), items(photo, movieFile))) {
            assertEquals(TaoMenuImage.Attachment(photo), one.copyImage)
            assertNull(one.copyVideo)
            assertTrue(one.album.isEmpty())
        }
        // One video.
        for (one in listOf(items(video), items(video, pdf), items(voice, video), items(movieFile, video))) {
            assertNull(one.copyImage)
            assertEquals(video, one.copyVideo)
            assertTrue(one.album.isEmpty())
        }
        // Two or more, in wire order, whatever lies between them: the album replaces both.
        val other = photo.copy(filename = "q.jpg")
        for ((album, media) in listOf(
            items(photo, other) to listOf(photo, other),
            items(video, photo) to listOf(video, photo),
            items(video, video) to listOf(video, video),
            items(other, pdf, video, voice, photo) to listOf(other, video, photo)
        )) {
            assertNull(album.copyImage)
            assertNull(album.copyVideo)
            assertEquals(media, album.album)
        }
    }

    @Test fun anAlbumStillSharesAndSavesItsImage() {
        val video = TaoAttachment("video", "clip.mp4", "video/mp4")
        val album = taoMessageMenuItems(message("", attachments = listOf(video, photo)), true, false, true) { false }
        assertEquals(TaoMenuImage.Attachment(photo), album.image)
        assertTrue(album.share)
    }

    @Test fun aVideoBesideALoadedInlineImageOffersBothCopies() {
        val video = TaoAttachment("video", "clip.mp4", "video/mp4")
        val items = taoMessageMenuItems(message("![radar](https://example.com/radar.png)", attachments = listOf(video)), true, false, true) { true }
        assertTrue(items.copyImage is TaoMenuImage.Inline)
        assertEquals(video, items.copyVideo)
        assertTrue(items.album.isEmpty())
    }

    @Test fun aVideoIsSavedToTheGalleryWhenThereIsNoImage() {
        val video = TaoAttachment("video", "clip.mp4", "video/mp4")
        val alone = taoMessageMenuItems(message("", attachments = listOf(video)), true, false, true) { false }
        assertEquals(video, alone.video)
        assertNull(alone.image)
        assertTrue(alone.share)
        // A photo beside it is the message's image: that is what Save saves.
        assertNull(taoMessageMenuItems(message("", attachments = listOf(video, photo)), true, false, true) { false }.video)
        // A movie sent as a file is a file.
        assertNull(taoMessageMenuItems(message("", attachments = listOf(TaoAttachment("file", "c.mov", "video/quicktime"))), true, false, true) { false }.video)
        assertEquals(video, taoShareAttachment(message("", attachments = listOf(photo, video))))
    }

    @Test fun anUnterminatedFenceStillHoldsCode() {
        assertEquals("let x = 1", TaoFencedCode.code("```\nlet x = 1"))
        assertNull(TaoFencedCode.code("no code here"))
        assertNull(TaoFencedCode.code("```\n```"))
    }

    @Test fun inlineImagesFollowTheAppleParser() {
        val parts = TaoMarkdownImages.parts("Before ![chart](https://e.com/a_(1).png \"Title\") after \\![not](x.png)")
        assertEquals(3, parts.size)
        assertEquals(TaoMarkdownPart.Text("Before "), parts[0])
        assertEquals(TaoMarkdownImage("chart", "https://e.com/a_(1).png"), (parts[1] as TaoMarkdownPart.Image).image)
        assertEquals(TaoMarkdownPart.Text(" after \\![not](x.png)"), parts[2])
        assertEquals("https://e.com/a b.png", TaoMarkdownImages.only("![](<https://e.com/a b.png>)")?.source)
        assertEquals(listOf(TaoMarkdownPart.Text("![broken](")), TaoMarkdownImages.parts("![broken]("))
        assertEquals(listOf(TaoMarkdownPart.Text("")), TaoMarkdownImages.parts(""))
    }

    @Test fun anInlineImageKnowsItsNameTypeAndBytes() {
        val remote = TaoMarkdownImage("Radar", "https://example.com/maps/radar%20now.png?t=1")
        assertEquals("https://example.com/maps/radar%20now.png?t=1", remote.shareUrl)
        assertEquals("radar now.png", remote.filename())
        assertEquals("image/png", remote.mimeType)
        assertNull(remote.dataBytes())
        val inline = TaoMarkdownImage("Chart: today", "data:image/png;base64,iVBO\nRw==")
        assertNull(inline.shareUrl)
        assertEquals("image/png", inline.mimeType)
        assertEquals("Chart- today.png", inline.filename())
        assertEquals(listOf(0x89, 0x50, 0x4E, 0x47), inline.dataBytes()!!.map { it.toInt() and 0xFF })
        assertEquals("markdown-image.img", TaoMarkdownImage("", "data:;base64,AAAA").filename())
        assertNull(TaoMarkdownImage("", "file:///etc/passwd").shareUrl)
    }

    @Test fun theSwipeStartsOnlyTowardTheLeadingEdgeAndMostlySideways() {
        assertTrue(TaoSwipeToReply.begins(dx = -20f, dy = 5f, rtl = false))
        assertFalse(TaoSwipeToReply.begins(dx = 20f, dy = 5f, rtl = false))
        assertFalse(TaoSwipeToReply.begins(dx = -20f, dy = 15f, rtl = false))
        assertTrue(TaoSwipeToReply.begins(dx = 20f, dy = 5f, rtl = true))
        assertEquals(30f, TaoSwipeToReply.progress(-30f, rtl = false, max = 64f))
        assertEquals(64f, TaoSwipeToReply.progress(-90f, rtl = false, max = 64f))
        assertEquals(0f, TaoSwipeToReply.progress(30f, rtl = false, max = 64f))
    }

    @Test fun theAIRequestCarriesThePromptAndTheText() {
        val body = taoAIRequestBody(TaoAIAction.TRANSLATE.prompt(Locale.forLanguageTag("ru")), "Hello")
        assertEquals("openai/gpt-4o-mini", body.getString("model"))
        assertEquals("Hello", body.getString("text"))
        assertTrue(body.getString("prompt").startsWith("Translate the supplied message into русский."))
        assertTrue(TaoAIAction.EXTRACT_TASKS.prompt().contains("Do not invent tasks or dates."))
    }

    @Test fun theDirectoryListsPeopleThenBotsByNameAndFindsByIdOrName() {
        fun contact(id: String, name: String, kind: String = "person") = TaoContact(id, name, "", "", kind)
        val contacts = listOf(contact("b1", "Weather", "bot"), contact("p2", "mom"), contact("p1", "Dad"), contact("s", "Saved Messages", "system"),
            contact("p3", "Ёлка"))
        val (people, bots) = taoDirectorySections(contacts, "")
        assertEquals(listOf("Dad", "mom", "Saved Messages", "Ёлка"), people.map { it.displayName })
        assertEquals(listOf("Weather"), bots.map { it.displayName })
        assertEquals(listOf("p3"), taoDirectorySections(contacts, "елк").first.map { it.accountId })
        assertEquals(listOf("b1"), taoDirectorySections(contacts, " B1 ").second.map { it.accountId })
        assertEquals("7Hq2Lm...Zk9Pq1", taoShortAccount("7Hq2Lm0000000000Zk9Pq1"))
        assertEquals("short", taoShortAccount("short"))
    }

    @Test fun theFileChipNamesTheTypeAndKnowsTheSize() {
        assertEquals("PDF", taoFileTypeLabel("Tickets.pdf", null))
        assertEquals("MP4", taoFileTypeLabel("clip", "mp4"))
        assertNull(taoFileTypeLabel("README", null))
        val inline = TaoAttachment("file", "a.bin", "application/octet-stream", TaoBlobCrypto.encode(ByteArray(1000)))
        assertEquals(1000L, inline.sizeBytes)
        assertEquals(1000L, inline.compacted().sizeBytes)
        assertTrue(inline.compacted().isStoredInline)
        assertFalse(inline.compacted().toJson().has("stored_size"))
        assertTrue(taoIsVideo(TaoAttachment("file", "clip.mov", "video/quicktime")))
    }
}
