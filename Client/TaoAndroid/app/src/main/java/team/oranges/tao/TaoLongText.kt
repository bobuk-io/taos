package team.oranges.tao

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.text
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/**
 * Long messages start folded (docs/client-ui.md §4.9.2): which texts are long, by an estimate that is
 * known before the row is drawn, and the beginning a folded one parses. The renderer keeps a
 * paragraph's line breaks, so every line of the source counts for itself.
 */
internal object TaoLongText {
    const val MAX_ROWS = 10
    const val FOLDED_LINES = 5

    /** The rows a folded text parses at least: narrow letters and fence lines draw fewer than estimated. */
    private const val PARSED_ROWS = 20
    private const val PARSED_LENGTH = 4_000

    /** The estimated rows of `text`; counting stops once they pass `limit`. */
    fun rows(text: String, columns: Int, limit: Int = Int.MAX_VALUE): Int {
        var rows = 0
        for (line in text.lineSequence()) {
            rows += rowsOfLine(line, columns)
            if (rows > limit) break
        }
        return rows
    }

    private fun rowsOfLine(line: String, columns: Int): Int = if (line.isBlank()) 0 else (line.length + columns - 1) / columns

    fun isLong(text: String, columns: Int): Boolean = rows(text, columns, MAX_ROWS) > MAX_ROWS

    /** Whether a finished message's text starts folded: a long one without an inline image. */
    fun folds(text: String, columns: Int): Boolean = isLong(text, columns) &&
        ("![" !in text || TaoMarkdownImages.parts(text).none { it is TaoMarkdownPart.Image })

    /**
     * The part of the source a folded text parses: well past the five lines shown, and up to a blank
     * line where one comes in time, so that what is seen has its `**` and fences closed.
     */
    fun beginning(text: String, columns: Int): String {
        var head = text.take(maxOf(PARSED_LENGTH, columns * PARSED_ROWS))
        if (head.length < text.length && head.last().isHighSurrogate()) head = head.dropLast(1)
        var rows = 0
        var start = 0
        for (line in head.split('\n')) {
            if (rows >= PARSED_ROWS && line.isBlank()) return head.substring(0, start)
            rows += rowsOfLine(line, columns)
            start += line.length + 1
        }
        return head
    }

    /** The whole text as TalkBack reads it while folded: without its Markdown marks, with its links. */
    fun spoken(text: String): AnnotatedString =
        if (TaoMarkdown.isPlain(text)) AnnotatedString(text) else buildAnnotatedString { speak(this, TaoMarkdown.blocks(text)) }

    private fun speak(builder: AnnotatedString.Builder, blocks: List<TaoMarkdownBlock>) {
        fun inline(text: String) = builder.append(TaoMarkdown.inline(text, Color.Unspecified, Color.Unspecified))
        blocks.forEachIndexed { index, block ->
            if (index > 0) builder.append('\n')
            when (block) {
                is TaoMarkdownBlock.Paragraph -> inline(block.text)
                is TaoMarkdownBlock.Heading -> inline(block.text)
                is TaoMarkdownBlock.ListItem -> { builder.append("${block.marker} "); inline(block.text) }
                is TaoMarkdownBlock.Quote -> speak(builder, block.blocks)
                is TaoMarkdownBlock.Code -> builder.append(block.code)
                is TaoMarkdownBlock.Table -> (listOf(block.header) + block.rows).forEachIndexed { row, cells ->
                    if (row > 0) builder.append('\n')
                    cells.forEachIndexed { column, cell -> if (column > 0) builder.append(", "); inline(cell) }
                }
                TaoMarkdownBlock.Rule -> Unit
            }
        }
    }
}

/** The columns of a bubble whose text is at most `width` wide: half the font size is a letter, at the row's own font scale. */
@Composable
internal fun taoTextColumns(width: Dp): Int = with(LocalDensity.current) { maxOf(1, (width.toPx() / (TAO_BODY_SIZE.toPx() / 2)).toInt()) }

/** The first five lines of a long text, the last one fading into the bubble's `fill`; TalkBack reads all of it. */
@Composable
internal fun TaoFoldedText(text: String, columns: Int, outgoing: Boolean, fill: Color, onLongPress: (() -> Unit)? = null, owner: TaoMessage? = null) {
    val beginning = remember(text, columns) { TaoLongText.beginning(text, columns) }
    // Drawn as the whole text will be: a plain one keeps its blank lines, and nothing moves when it opens.
    val plain = remember(text) { TaoMarkdown.isPlain(text) }
    // Read only when something asks for the semantics: without TalkBack the rest is never parsed.
    val spoken = remember(text) { lazy(LazyThreadSafetyMode.NONE) { TaoLongText.spoken(text) } }
    val line = with(LocalDensity.current) { TAO_BODY_LINE.toPx() }
    val limit = (line * TaoLongText.FOLDED_LINES).toInt()
    Box(
        Modifier
            .clearAndSetSemantics { this.text = spoken.value }
            .drawWithContent {
                drawContent()
                if (size.height >= limit) drawRect(Brush.verticalGradient(listOf(fill.copy(alpha = 0f), fill), startY = size.height - line, endY = size.height))
            }
            .clipToBounds()
            .layout { measurable, constraints ->
                val placeable = measurable.measure(constraints.copy(minHeight = 0, maxHeight = Constraints.Infinity))
                layout(placeable.width, minOf(placeable.height, limit)) { placeable.place(0, 0) }
            }
    ) { TaoMarkdownText(beginning, outgoing, onLongPress = onLongPress, owner = owner, plain = plain) }
}

/** Show More under a folded text, Show Less under an open one, in the link colour. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun TaoTextFoldButton(open: Boolean, outgoing: Boolean, onLongPress: (() -> Unit)? = null, onClick: () -> Unit) {
    val color = if (outgoing) TaoTheme.colors.outgoingText else TaoTheme.colors.accentText
    Row(Modifier.clip(RoundedCornerShape(8.dp)).combinedClickable(role = Role.Button, onLongClick = onLongPress, onClick = onClick).heightIn(min = 32.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Text(stringResource(taoTextFoldLabel(open)), fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = color)
        Icon(if (open) Icons.Filled.KeyboardArrowUp else Icons.Filled.KeyboardArrowDown, contentDescription = null, tint = color, modifier = Modifier.size(18.dp))
    }
}

/** What the button and the bubble's accessibility action say. */
internal fun taoTextFoldLabel(open: Boolean): Int = if (open) R.string.long_text_less else R.string.long_text_more
