package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** docs/client-ui.md §4.9.2: the shared vectors (Client/tao-core/tests/vectors/long_text.json), and what a folded text parses and says. */
class TaoLongTextTest {
    private val vectors = JSONObject(File("../../tao-core/tests/vectors/long_text.json").readText())

    @Test fun theRowsAreTheSharedOnesWithLineBreaksKept() {
        assertEquals(vectors.getInt("max_rows"), TaoLongText.MAX_ROWS)
        assertEquals(vectors.getInt("folded_lines"), TaoLongText.FOLDED_LINES)
        val cases = vectors.getJSONArray("cases").let { list -> List(list.length(), list::getJSONObject) }
        assertTrue(cases.isNotEmpty())
        for (case in cases) {
            val text = case.getString("text")
            val columns = case.getInt("columns")
            assertEquals(case.getString("name"), case.getInt("rows"), TaoLongText.rows(text, columns))
            assertEquals(case.getString("name"), case.getBoolean("long"), TaoLongText.isLong(text, columns))
        }
        // The vectors' `rows`, not `joined`: a paragraph here keeps its line breaks.
        assertEquals(listOf(TaoMarkdownBlock.Paragraph("one\ntwo")), TaoMarkdown.blocks("one\ntwo"))
    }

    @Test fun aTextWithAnInlineImageNeverFolds() {
        val long = "line\n".repeat(12)
        assertTrue(TaoLongText.folds(long, 40))
        assertFalse(TaoLongText.folds("$long![a cat](https://example.org/cat.png)", 40))
        assertTrue(TaoLongText.folds("$long![no image", 40))
        assertFalse(TaoLongText.folds("Hi", 40))
    }

    @Test fun onlyTheBeginningIsParsed() {
        val paragraph = "**" + "word ".repeat(40).trim() + "**"
        val text = List(1_000) { paragraph }.joinToString("\n\n")
        val beginning = TaoLongText.beginning(text, 40)
        assertTrue(text.startsWith(beginning))
        assertTrue("${beginning.length}", beginning.length < 1_500)
        // Cut between paragraphs: nothing is left half marked.
        assertTrue(TaoMarkdown.blocks(beginning).all { it == TaoMarkdownBlock.Paragraph(paragraph) })
        assertTrue(TaoLongText.rows(beginning, 40) >= 2 * TaoLongText.MAX_ROWS)
        // One endless line is cut too, never inside a surrogate pair.
        val endless = TaoLongText.beginning("a" + "🌿".repeat(100_000), 40)
        assertTrue(endless.length <= 4_000)
        assertFalse(endless.last().isHighSurrogate())
        // A wide bubble gets as many rows; a text that ends sooner is whole.
        assertEquals(6_000, TaoLongText.beginning("a".repeat(50_000), 300).length)
        assertEquals("line\n".repeat(12), TaoLongText.beginning("line\n".repeat(12), 40))
    }

    @Test fun talkBackReadsTheWholeTextWithoutItsMarks() {
        assertEquals("one\n\ntwo", TaoLongText.spoken("one\n\ntwo").text)
        val spoken = TaoLongText.spoken("# Plan\n**Bold** and [a link](https://example.org)\n\n- first\n- second\n\n> quoted\n\n```\ncode\n```\n\n| a | b |\n|---|---|\n| c | d |")
        assertEquals("Plan\nBold and a link\n• first\n• second\nquoted\ncode\na, b\nc, d", spoken.text)
        assertEquals(1, spoken.getLinkAnnotations(0, spoken.length).size)
    }
}
