package team.oranges.tao

import androidx.compose.ui.graphics.Color
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TaoCopyChipsTest {
    private fun chips(text: String): List<String> {
        val marked = TaoCopyChips.mark(text)
        val found = mutableListOf<String>()
        var index = 0
        while (index < marked.length) {
            val chip = TaoCopyChips.read(marked, index)
            if (chip != null) { found += chip.first; index = chip.second } else index++
        }
        return found
    }

    @Test fun doubleBackticksMarkAValueToCopy() {
        assertEquals(listOf("123-456"), chips("Код: ``123-456``."))
        assertEquals(listOf("brew install tao", "a`b"), chips("Run ``brew install tao`` and `` a`b ``"))
    }

    @Test fun aChipKeepsItsLinesEvenAcrossAParagraph() {
        assertEquals(listOf("ул. Ленина, 1\nкв. 2"), chips("Адрес:\n``\nул. Ленина, 1\nкв. 2\n``\nготово"))
        assertEquals(listOf("first\n\nsecond"), chips("``first\n\nsecond``"))
        // The block parser sees one line where the chip was, so the paragraph stays whole.
        val blocks = TaoMarkdown.blocks("Адрес:\n``\nул. Ленина, 1\nкв. 2\n``\nготово")
        assertEquals(1, blocks.size)
        assertTrue(blocks.single() is TaoMarkdownBlock.Paragraph)
    }

    @Test fun oneOrThreeBackticksFencesAndEscapesStayAsTheyWere() {
        for (text in listOf("`a` and ```b```", "```\n``x``\n```", "\\``x``", "a `` b", "````")) {
            assertEquals(text, TaoCopyChips.mark(text))
        }
    }

    @Test fun aChipLinksToItsValueWhereItCopies() {
        val text = TaoMarkdown.inline(TaoCopyChips.mark("PIN ``4821``"), Color.Gray, Color.Blue, copyColor = Color.Red)
        assertEquals("PIN 4821", text.text)
        val link = text.getLinkAnnotations(0, text.length).single().item as androidx.compose.ui.text.LinkAnnotation.Url
        assertEquals("4821", TaoCopyChips.value(link.url))
        assertNull(TaoCopyChips.value("https://example.com"))
        // Where nothing copies, the chip is plain code.
        assertTrue(TaoMarkdown.inline(TaoCopyChips.mark("PIN ``4821``"), Color.Gray, Color.Blue).getLinkAnnotations(0, 8).isEmpty())
    }
}
