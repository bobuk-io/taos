package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.LocalDate

/** The pure parts of the chat screens: timeline grouping, keyboard rows, links, Markdown. */
class TaoChatUiTest {
    private val day = LocalDate.of(2026, 10, 23)
    private fun at(minute: Long, days: Long = 0) = 1_800_000_000_000L + days * 86_400_000L + minute * 60_000L
    private fun message(id: String, minute: Long, outgoing: Boolean = false, days: Long = 0, reactions: Map<String, Set<String>> = emptyMap()) =
        TaoMessage(id, "peer", id, at(minute, days), null, outgoing, if (outgoing) "sent" else "received", reactions = reactions)
    private val dayOf = { millis: Long -> day.plusDays((millis - 1_800_000_000_000L) / 86_400_000L) }

    @Test fun bubblesGroupByDirectionTimeAndWhatHangsBelow() {
        val items = taoTimeline(listOf(
            message("a", 0), message("b", 2), message("c", 9), // c is 7 minutes after b
            message("d", 10, outgoing = true), message("e", 11, outgoing = true, reactions = mapOf("👍" to setOf("peer"))),
            message("f", 12, outgoing = true)
        ), band = null, replyCounts = emptyMap(), day = dayOf)
        val rows = items.filterIsInstance<TaoTimelineItem.Message>().associate { it.message.messageId to (it.first to it.last) }
        assertEquals(true to false, rows["a"])
        assertEquals(false to true, rows["b"])
        assertEquals(true to true, rows["c"])
        assertEquals(true to false, rows["d"])
        assertEquals(false to true, rows["e"]) // its reactions end the group
        assertEquals(true to true, rows["f"])
        assertEquals(1, items.count { it is TaoTimelineItem.Day })
    }

    @Test fun aThreadLinkEndsTheGroupOfItsRoot() {
        val items = taoTimeline(listOf(message("a", 0), message("b", 1), message("c", 2)), band = null,
            replyCounts = mapOf("b" to 2), day = dayOf)
        val rows = items.filterIsInstance<TaoTimelineItem.Message>().associate { it.message.messageId to (it.first to it.last) }
        assertEquals(true to false, rows["a"])
        assertEquals(false to true, rows["b"])
        assertEquals(true to true, rows["c"])
    }

    @Test fun aDayOpensOnlyWhenItMovesForwardAndTheBandBreaksAGroup() {
        val items = taoTimeline(listOf(message("a", 0), message("b", 1), message("c", 2, days = 1)), band = "b", replyCounts = emptyMap(), day = dayOf)
        assertEquals(listOf("day-$day", "m-peer-a", "band", "m-peer-b", "day-${day.plusDays(1)}", "m-peer-c"), items.map { it.key })
        assertTrue((items[3] as TaoTimelineItem.Message).first)
    }

    @Test fun keyboardRowsHoldThreeTitlesOrSixGlyphs() {
        val dice = listOf("⚀", "⚁", "⚂", "⚃", "⚄", "⚅").map { TaoMessageButton(it, it, it) }
        assertEquals(listOf(6), taoKeyboardRows(dice).map { it.size })
        val words = (1..5).map { TaoMessageButton("Option $it", "x", "x") }
        assertEquals(listOf(3, 2), taoKeyboardRows(words).map { it.size })
    }

    @Test fun contactLinksInEveryShape() {
        assertEquals("AbCd", taoContactBundleCode("taos://contact-bundle/AbCd"))
        assertEquals("AbCd", taoContactBundleCode(" https://chat.example.org/v1/contact-bundles/AbCd "))
        assertEquals("AbCd", taoContactBundleCode("https://example.com/join?code=AbCd"))
        assertEquals("AbCd", taoContactBundleCode("/v1/contact-bundles/AbCd"))
        assertEquals("AbCd", taoContactBundleCode("AbCd"))
    }

    @Test
    fun `quotes nest only so deep, whatever a message holds`() {
        var depth = 0
        var blocks = TaoMarkdown.blocks(">".repeat(5000) + " deep")
        while (true) {
            blocks = (blocks.singleOrNull() as? TaoMarkdownBlock.Quote ?: break).blocks
            depth++
        }
        assertEquals(6, depth)
        assertTrue((blocks.single() as TaoMarkdownBlock.Paragraph).text.endsWith("deep"))
    }

    @Test fun markdownBlocksKeepChatLineBreaks() {
        val blocks = TaoMarkdown.blocks("# Title\nfirst line\nsecond line\n\n- one\n- two\n  more\n\n> quoted\n\n```kotlin\nval x = 1\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |")
        assertEquals(TaoMarkdownBlock.Heading(1, "Title"), blocks[0])
        assertEquals(TaoMarkdownBlock.Paragraph("first line\nsecond line"), blocks[1])
        assertEquals(TaoMarkdownBlock.ListItem("•", "one", 0), blocks[2])
        assertEquals(TaoMarkdownBlock.ListItem("•", "two\nmore", 0), blocks[3])
        assertEquals(TaoMarkdownBlock.Quote(listOf(TaoMarkdownBlock.Paragraph("quoted"))), blocks[4])
        assertEquals(TaoMarkdownBlock.Code("kotlin", "val x = 1"), blocks[5])
        assertEquals(TaoMarkdownBlock.Table(listOf("a", "b"), listOf(listOf("1", "2"))), blocks[6])
    }

    @Test fun inlineMarkdownStylesAndLinks() {
        val text = TaoMarkdown.inline("**bold** _it_ `code` [site](https://example.com) see https://tao.example/x.", androidx.compose.ui.graphics.Color.Gray, androidx.compose.ui.graphics.Color.Blue)
        assertEquals("bold it code site see https://tao.example/x.", text.text)
        assertEquals(listOf("https://example.com", "https://tao.example/x"),
            text.getLinkAnnotations(0, text.length).map { (it.item as androidx.compose.ui.text.LinkAnnotation.Url).url })
        assertEquals("snake_case_name stays", TaoMarkdown.inline("snake_case_name stays", androidx.compose.ui.graphics.Color.Gray, androidx.compose.ui.graphics.Color.Blue).text)
    }

    @Test fun onlyAFewEmojiAreJumbo() {
        assertEquals(1, TaoMarkdown.jumboEmojiCount("👍"))
        assertEquals(3, TaoMarkdown.jumboEmojiCount("🎉 🎉🎉"))
        assertEquals(1, TaoMarkdown.jumboEmojiCount("👨‍👩‍👧"))
        assertEquals(0, TaoMarkdown.jumboEmojiCount("👍👍👍👍"))
        assertEquals(0, TaoMarkdown.jumboEmojiCount("ok 👍"))
    }

    @Test fun avatarsMatchTheAppleClients() {
        // TaoUIAvatarPalette.index: ×31 + scalar, wrapping, modulo six.
        assertEquals(0, taoAvatarGradientIndex("abc"))
        assertEquals("JD", taoInitials("john doe", "XYZ"))
        assertEquals("XY", taoInitials("  ", "xyz"))
    }
}
