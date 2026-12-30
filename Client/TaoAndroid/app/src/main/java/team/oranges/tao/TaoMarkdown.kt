package team.oranges.tao

import android.graphics.BitmapFactory
import android.os.Build
import android.util.LruCache
import android.widget.Toast
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withLink
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.net.URI
import java.text.BreakIterator
import java.util.Base64

/**
 * ``Double backticks`` mark a value to copy — a code, a command, an address, several lines
 * (docs/client-ui.md §4.9 "Copy chips"): red and monospaced, and a tap copies exactly what is
 * between them, line breaks included. One or three backticks stay ordinary code. A chip may span
 * lines and even paragraphs, so [mark] takes it out before the text is split into blocks and leaves
 * a one-line marker that [TaoMarkdown.inline] draws.
 */
internal object TaoCopyChips {
    const val START = '\uE000'
    const val END = '\uE001'
    private const val SCHEME = "taos-copy:"
    private val fence = Regex("^\\s{0,3}(```+|~~~+).*$")

    /** [source] with every chip outside fenced code replaced by its marker. */
    fun mark(source: String): String {
        val text = source.replace("\r\n", "\n")
        if (!text.contains("``")) return text
        val inFence = BooleanArray(text.length)
        var marker: String? = null
        var start = 0
        while (start <= text.length) {
            val end = text.indexOf('\n', start).let { if (it < 0) text.length else it }
            val line = text.substring(start, end)
            val opening = if (marker == null) fence.matchEntire(line)?.groupValues?.get(1) else null
            if (opening != null || marker != null) inFence.fill(true, start, end)
            if (opening != null) marker = opening
            else if (marker != null && line.trimStart().startsWith(marker)) marker = null
            start = end + 1
        }
        val out = StringBuilder()
        var index = 0
        while (index < text.length) {
            val char = text[index]
            if (inFence[index] || char != '`') {
                if (char == '\\' && !inFence[index] && index + 1 < text.length) { out.append(char).append(text[index + 1]); index += 2; continue }
                out.append(char); index++; continue
            }
            var run = 0
            while (index + run < text.length && text[index + run] == '`') run++
            val close = closing(text, inFence, run, index + run)
            val value = if (close >= 0) text.substring(index + run, close).trim() else ""
            when {
                close < 0 -> out.append("`".repeat(run))
                run == 2 && value.isNotEmpty() -> out.append(START).append(Base64.getEncoder().encodeToString(value.toByteArray())).append(END)
                else -> out.append(text, index, close + run)
            }
            index = if (close < 0) index + run else close + run
        }
        return out.toString()
    }

    /** Where a run of exactly [run] backticks closes the span whose text starts at [from], or -1: never across a fence, and only a chip across a blank line. */
    private fun closing(text: String, inFence: BooleanArray, run: Int, from: Int): Int {
        var index = from
        while (index < text.length) {
            if (inFence[index] || (run != 2 && text.startsWith("\n\n", index))) return -1
            if (text[index] != '`') { index++; continue }
            var length = 0
            while (index + length < text.length && text[index + length] == '`') length++
            if (length == run) return index
            index += length
        }
        return -1
    }

    /** The value of the marker at [index] and the index after it, or null when there is none. */
    fun read(text: String, index: Int): Pair<String, Int>? {
        if (text[index] != START) return null
        val end = text.indexOf(END, index + 1).takeIf { it > index } ?: return null
        val value = try { String(Base64.getDecoder().decode(text.substring(index + 1, end))) } catch (_: IllegalArgumentException) { return null }
        return value to end + 1
    }

    /** The link a chip's tap opens, and back: the message's [UriHandler] copies instead of opening it. */
    fun uri(value: String): String = SCHEME + Base64.getUrlEncoder().withoutPadding().encodeToString(value.toByteArray())
    fun value(uri: String): String? =
        if (!uri.startsWith(SCHEME)) null
        else try { String(Base64.getUrlDecoder().decode(uri.removePrefix(SCHEME))) } catch (_: IllegalArgumentException) { null }
}

/** A message's text as Markdown blocks (docs/client-ui.md §4.9 "Markdown"). Line breaks inside a paragraph are kept, as chats write them. */
internal sealed interface TaoMarkdownBlock {
    data class Paragraph(val text: String) : TaoMarkdownBlock
    data class Heading(val level: Int, val text: String) : TaoMarkdownBlock
    data class Quote(val blocks: List<TaoMarkdownBlock>) : TaoMarkdownBlock
    data class ListItem(val marker: String, val text: String, val depth: Int) : TaoMarkdownBlock
    data class Code(val language: String?, val code: String) : TaoMarkdownBlock
    data class Table(val header: List<String>, val rows: List<List<String>>) : TaoMarkdownBlock
    data object Rule : TaoMarkdownBlock
}

internal object TaoMarkdown {
    private val heading = Regex("^(#{1,6})\\s+(.*?)\\s*#*\\s*$")
    private val listItem = Regex("^(\\s*)([-*+•]|\\d{1,9}[.)])\\s+(.*)$")
    private val rule = Regex("^\\s{0,3}([-*_])(\\s*\\1){2,}\\s*$")
    private val tableSeparator = Regex("^\\s*\\|?\\s*:?-{2,}:?\\s*(\\|\\s*:?-{2,}:?\\s*)*\\|?\\s*$")
    private val fence = Regex("^\\s{0,3}(```+|~~~+)\\s*([^`\\s]*)\\s*$")

    /** Quotes inside quotes nest the views, and any contact can send thousands of `>`: deeper ones are text, as on Windows. */
    private const val MAX_QUOTES = 6

    fun blocks(source: String, quotes: Int = 0): List<TaoMarkdownBlock> {
        val lines = TaoCopyChips.mark(source).split('\n')
        val blocks = mutableListOf<TaoMarkdownBlock>()
        val paragraph = mutableListOf<String>()
        fun flush() {
            if (paragraph.isNotEmpty()) {
                blocks += TaoMarkdownBlock.Paragraph(paragraph.joinToString("\n").trim('\n'))
                paragraph.clear()
            }
        }
        var index = 0
        while (index < lines.size) {
            val line = lines[index]
            val fenceMatch = fence.matchEntire(line)
            when {
                fenceMatch != null -> {
                    flush()
                    val marker = fenceMatch.groupValues[1]
                    val code = mutableListOf<String>()
                    index++
                    while (index < lines.size && !lines[index].trimStart().startsWith(marker)) code += lines[index++]
                    blocks += TaoMarkdownBlock.Code(fenceMatch.groupValues[2].ifEmpty { null }, code.joinToString("\n"))
                }
                line.isBlank() -> flush()
                heading.matches(line) -> {
                    flush()
                    val match = heading.matchEntire(line)!!
                    blocks += TaoMarkdownBlock.Heading(match.groupValues[1].length, match.groupValues[2])
                }
                rule.matches(line) && paragraph.isEmpty() -> blocks += TaoMarkdownBlock.Rule
                quotes < MAX_QUOTES && line.trimStart().startsWith(">") -> {
                    flush()
                    val quoted = mutableListOf<String>()
                    while (index < lines.size && lines[index].trimStart().startsWith(">")) {
                        quoted += lines[index].trimStart().removePrefix(">").removePrefix(" ")
                        index++
                    }
                    blocks += TaoMarkdownBlock.Quote(blocks(quoted.joinToString("\n"), quotes + 1))
                    continue
                }
                '|' in line && index + 1 < lines.size && tableSeparator.matches(lines[index + 1]) -> {
                    flush()
                    val header = cells(line)
                    index += 2
                    val rows = mutableListOf<List<String>>()
                    while (index < lines.size && '|' in lines[index] && lines[index].isNotBlank()) rows += cells(lines[index++])
                    blocks += TaoMarkdownBlock.Table(header, rows.map { row -> List(header.size) { row.getOrElse(it) { "" } } })
                    continue
                }
                listItem.matches(line) -> {
                    flush()
                    val match = listItem.matchEntire(line)!!
                    val depth = match.groupValues[1].replace("\t", "    ").length / 2
                    val marker = match.groupValues[2].let { if (it.first().isDigit()) it.dropLast(1) + "." else "•" }
                    val text = StringBuilder(match.groupValues[3])
                    // An indented line that starts no item of its own continues this one.
                    while (index + 1 < lines.size && lines[index + 1].startsWith("  ") && lines[index + 1].isNotBlank() &&
                        !listItem.matches(lines[index + 1])) text.append('\n').append(lines[++index].trim())
                    blocks += TaoMarkdownBlock.ListItem(marker, text.toString(), minOf(depth, 4))
                }
                else -> paragraph += line
            }
            index++
        }
        flush()
        return blocks
    }

    private fun cells(line: String): List<String> =
        line.trim().removePrefix("|").removeSuffix("|").split(Regex("(?<!\\\\)\\|")).map { it.trim().replace("\\|", "|") }

    /** True when the text needs no Markdown at all: drawn as one plain run. */
    fun isPlain(text: String): Boolean = text.none { it in "*_`#>[|~-+" } && !text.contains("://") && text.lines().none { it.trimStart().firstOrNull()?.isDigit() == true }

    private const val ESCAPABLE = "\\`*_{}[]()#+-.!|~>"
    private val url = Regex("^(https?://|www\\.)[^\\s<>\"]+[^\\s<>\".,;:!?)\\]'’”]")

    /**
     * Bold, italic, strikethrough, inline code, `[links](url)`, bare URLs and copy chips ([TaoCopyChips]):
     * red [copyColor] links to copy, or plain code where nothing copies (null).
     */
    fun inline(text: String, codeBackground: Color, linkColor: Color, copyColor: Color? = null): AnnotatedString = buildAnnotatedString {
        appendInline(this, text, codeBackground, linkColor, copyColor)
    }

    private fun appendInline(builder: AnnotatedString.Builder, text: String, codeBackground: Color, linkColor: Color, copyColor: Color?) {
        val plain = StringBuilder()
        fun flush() { if (plain.isNotEmpty()) { builder.append(plain.toString()); plain.clear() } }
        val linkStyles = TextLinkStyles(SpanStyle(color = linkColor, textDecoration = TextDecoration.Underline))
        var index = 0
        while (index < text.length) {
            val char = text[index]
            if (char == '\\' && index + 1 < text.length && text[index + 1] in ESCAPABLE) {
                plain.append(text[index + 1]); index += 2; continue
            }
            val chip = if (char == TaoCopyChips.START) TaoCopyChips.read(text, index) else null
            if (chip != null) {
                flush()
                val look = SpanStyle(fontFamily = FontFamily.Monospace, background = codeBackground, fontSize = 0.92.em(), color = copyColor ?: Color.Unspecified)
                if (copyColor != null) builder.withLink(LinkAnnotation.Url(TaoCopyChips.uri(chip.first), TextLinkStyles(look))) { append(chip.first) }
                else builder.withStyle(look) { append(chip.first) }
                index = chip.second; continue
            }
            if (char == '`') {
                val run = text.drop(index).takeWhile { it == '`' }.length
                val end = text.indexOf("`".repeat(run), index + run)
                if (end > index + run - 1 && end >= 0) {
                    flush()
                    builder.withStyle(SpanStyle(fontFamily = FontFamily.Monospace, background = codeBackground, fontSize = 0.92.em())) {
                        append(text.substring(index + run, end).trim())
                    }
                    index = end + run; continue
                }
            }
            val pair = text.substring(index, minOf(index + 2, text.length))
            if (pair == "**" || pair == "__" || pair == "~~") {
                val end = text.indexOf(pair, index + 2)
                if (end > index + 2 && !text[index + 2].isWhitespace()) {
                    flush()
                    val style = if (pair == "~~") SpanStyle(textDecoration = TextDecoration.LineThrough) else SpanStyle(fontWeight = FontWeight.SemiBold)
                    builder.withStyle(style) { appendInline(this, text.substring(index + 2, end), codeBackground, linkColor, copyColor) }
                    index = end + 2; continue
                }
            }
            if ((char == '*' || char == '_') && index + 1 < text.length && !text[index + 1].isWhitespace() && text[index + 1] != char &&
                (char == '*' || index == 0 || !text[index - 1].isLetterOrDigit())) {
                var end = text.indexOf(char, index + 1)
                while (end > 0 && (text[end - 1].isWhitespace() || (char == '_' && end + 1 < text.length && text[end + 1].isLetterOrDigit()))) {
                    end = text.indexOf(char, end + 1)
                }
                if (end > index + 1) {
                    flush()
                    builder.withStyle(SpanStyle(fontStyle = FontStyle.Italic)) { appendInline(this, text.substring(index + 1, end), codeBackground, linkColor, copyColor) }
                    index = end + 1; continue
                }
            }
            if (char == '[') {
                val close = text.indexOf("](", index + 1)
                val end = if (close > index) text.indexOf(')', close + 2) else -1
                if (close > index + 1 && end > close + 2) {
                    val target = text.substring(close + 2, end).trim().removeSurrounding("<", ">").substringBefore(' ')
                    if (target.startsWith("http://") || target.startsWith("https://") || target.startsWith("mailto:") || target.startsWith("taos://")) {
                        flush()
                        builder.withLink(LinkAnnotation.Url(target, linkStyles)) {
                            appendInline(this, text.substring(index + 1, close), codeBackground, linkColor, copyColor)
                        }
                        index = end + 1; continue
                    }
                }
            }
            if ((char == 'h' || char == 'w') && (index == 0 || !text[index - 1].isLetterOrDigit())) {
                val match = url.find(text.substring(index))
                if (match != null) {
                    flush()
                    val found = match.value
                    builder.withLink(LinkAnnotation.Url(if (found.startsWith("www.")) "https://$found" else found, linkStyles)) { append(found) }
                    index += found.length; continue
                }
            }
            plain.append(char)
            index++
        }
        flush()
    }

    private fun Double.em() = androidx.compose.ui.unit.TextUnit(this.toFloat(), androidx.compose.ui.unit.TextUnitType.Em)

    /** 1…3 emoji and nothing else: shown large, without a bubble (docs/client-ui.md §4.9 "Jumbo emoji"). */
    fun jumboEmojiCount(text: String): Int {
        val trimmed = text.trim()
        if (trimmed.isEmpty() || trimmed.length > 40) return 0
        val iterator = BreakIterator.getCharacterInstance().apply { setText(trimmed) }
        var count = 0
        var start = iterator.first()
        var end = iterator.next()
        while (end != BreakIterator.DONE) {
            val cluster = trimmed.substring(start, end)
            if (cluster.isBlank()) { start = end; end = iterator.next(); continue }
            if (!isEmoji(cluster.codePointAt(0))) return 0
            if (++count > 3) return 0
            start = end
            end = iterator.next()
        }
        return count
    }

    private fun isEmoji(codePoint: Int): Boolean =
        codePoint in 0x1F000..0x1FAFF || codePoint in 0x2600..0x27BF || codePoint in 0x2B00..0x2BFF ||
            codePoint in 0x2190..0x21FF || codePoint == 0x00A9 || codePoint == 0x00AE || codePoint in 0x2300..0x23FF ||
            codePoint == 0x203C || codePoint == 0x2049 || codePoint == 0x2122 || codePoint in 0x3030..0x303D
}

/** A piece of a message's text: a Markdown run, or one inline image between runs. */
internal sealed interface TaoMarkdownPart {
    data class Text(val markdown: String) : TaoMarkdownPart
    data class Image(val image: TaoMarkdownImage) : TaoMarkdownPart
}

/**
 * One `![alt](source)` of a message (docs/client-ui.md §4.9 "Inline markdown images"). Only a
 * `data:…;base64` source draws in place; an http(s) one waits behind "Show image · <host>" and opens in
 * the browser ([show]); anything else shows as "Image unavailable".
 */
internal data class TaoMarkdownImage(val altText: String, val source: String) {
    private val isData: Boolean get() = source.startsWith("data:", ignoreCase = true)
    private val uri: URI? get() = try { URI(source) } catch (_: Exception) { null }

    /** The address Copy Link and Share… hand on: http(s) only, never a `data:` blob. */
    val shareUrl: String? get() = source.takeIf { uri?.scheme?.lowercase().let { it == "http" || it == "https" } }

    /** What TalkBack names it by: the alt text, else the file name. */
    val accessibilityName: String get() = altText.ifEmpty { filename() }

    /** The type a `data:` address declares, or the one its file extension names. */
    val mimeType: String?
        get() {
            if (isData) return source.substring(5, source.indexOf(',').takeIf { it >= 5 } ?: return null).substringBefore(';').ifEmpty { null }
            return when (uri?.path?.substringAfterLast('.', "")?.lowercase()) {
                "png" -> "image/png"
                "jpg", "jpeg" -> "image/jpeg"
                "gif" -> "image/gif"
                "webp" -> "image/webp"
                "heic" -> "image/heic"
                else -> null
            }
        }

    /** The name a shared or saved copy gets: the address's last path part, or one made from the alt text. */
    fun filename(type: String? = mimeType): String {
        if (!isData) uri?.path?.substringAfterLast('/')?.takeIf(String::isNotEmpty)?.let { return it }
        val base = altText.trim().ifEmpty { null }?.split('/', '\\', ':')?.joinToString("-") ?: "markdown-image"
        val extension = when (type?.lowercase()) {
            "image/png" -> "png"
            "image/jpeg", "image/jpg" -> "jpg"
            "image/gif" -> "gif"
            "image/webp" -> "webp"
            "image/heic" -> "heic"
            else -> "img"
        }
        return if ('.' in base) base else "$base.$extension"
    }

    /**
     * How the bubble draws it: a `data:` image in place; a remote one never on its own — a
     * placeholder naming its host, which waits for a tap; anything else as unavailable.
     */
    val show: TaoInlineImageShow
        get() {
            if (isData) return TaoInlineImageShow.Inline
            val url = shareUrl ?: return TaoInlineImageShow.Unavailable
            val host = uri?.host?.takeIf(String::isNotEmpty) ?: return TaoInlineImageShow.Unavailable
            return TaoInlineImageShow.Placeholder(host, url)
        }

    /** The bytes of a `data:…;base64,…` source; null for anything else. */
    fun dataBytes(): ByteArray? {
        val comma = source.indexOf(',')
        if (!isData || comma < 0 || ";base64" !in source.substring(0, comma).lowercase()) return null
        return try { Base64.getMimeDecoder().decode(source.substring(comma + 1)) } catch (_: IllegalArgumentException) { null }
    }
}

/** The Apple clients' `TaoIOSMarkdownImageParser`: escapes, nested parentheses, `<…>` destinations and titles. */
internal object TaoMarkdownImages {
    /** `source` cut into Markdown runs and images, in order. */
    fun parts(source: String): List<TaoMarkdownPart> {
        val parts = mutableListOf<TaoMarkdownPart>()
        var searchStart = 0
        var textStart = 0
        while (true) {
            val marker = source.indexOf("![", searchStart)
            if (marker < 0) break
            searchStart = marker + 2
            if (isEscaped(source, marker)) continue
            val altEnd = closingBracket(source, marker + 2) ?: continue
            val openParen = altEnd + 1
            if (openParen >= source.length || source[openParen] != '(') continue
            val closeParen = closingParen(source, openParen + 1) ?: continue
            val imageSource = imageSource(source.substring(openParen + 1, closeParen)) ?: continue
            if (marker > textStart) parts += TaoMarkdownPart.Text(source.substring(textStart, marker))
            parts += TaoMarkdownPart.Image(TaoMarkdownImage(source.substring(marker + 2, altEnd), imageSource))
            textStart = closeParen + 1
            searchStart = textStart
        }
        if (textStart < source.length) parts += TaoMarkdownPart.Text(source.substring(textStart))
        return parts.ifEmpty { listOf(TaoMarkdownPart.Text(source)) }
    }

    /** The text's image when it has exactly one: the bubble menu's image items act on it (docs/client-ui.md §4.14). */
    fun only(text: String): TaoMarkdownImage? =
        if ("![" !in text) null else parts(text).filterIsInstance<TaoMarkdownPart.Image>().singleOrNull()?.image

    private fun closingBracket(source: String, from: Int): Int? =
        (from until source.length).firstOrNull { source[it] == ']' && !isEscaped(source, it) }

    private fun closingParen(source: String, from: Int): Int? {
        var index = from
        var depth = 0
        while (index < source.length) {
            when (source[index]) {
                '\\' -> { if (index + 1 >= source.length) return null; index += 2; continue }
                '(' -> depth++
                ')' -> if (depth == 0) return index else depth--
            }
            index++
        }
        return null
    }

    private fun imageSource(destination: String): String? {
        val trimmed = destination.trim()
        if (trimmed.isEmpty()) return null
        if (trimmed.startsWith("<")) trimmed.indexOf('>').takeIf { it > 0 }?.let { return trimmed.substring(1, it).ifEmpty { null } }
        return trimmed.split(Regex("\\s+")).first()
    }

    private fun isEscaped(source: String, index: Int): Boolean {
        var slashes = 0
        while (index - slashes > 0 && source[index - slashes - 1] == '\\') slashes++
        return slashes % 2 == 1
    }
}

/** What a bubble draws for an inline image ([TaoMarkdownImage.show]). */
internal sealed interface TaoInlineImageShow {
    /** A `data:` image: its bytes are in the message, drawn in place. */
    data object Inline : TaoInlineImageShow
    /** A remote image: "Show image · <host>"; nothing is fetched before a tap. */
    data class Placeholder(val host: String, val url: String) : TaoInlineImageShow
    /** An address that is neither: "Image unavailable". */
    data object Unavailable : TaoInlineImageShow
}

/** An inline image's bytes and the type they decode as. */
internal class TaoLoadedImage(val bytes: ByteArray, val mimeType: String)

/**
 * Inline images decoded from their `data:` bytes and kept in memory for the menu's Copy Image, Share…
 * and Save, which only offer an image that has loaded. A remote one is here only once the person
 * tapped "Show image · <host>" and the link previews' fetcher brought it, re-encoded, for the
 * rest of the run; nothing here ever goes to the network.
 */
internal object TaoInlineImages {
    private val cache = object : LruCache<String, TaoLoadedImage>(24 * 1024 * 1024) {
        override fun sizeOf(key: String, value: TaoLoadedImage) = value.bytes.size
    }

    fun loaded(source: String): TaoLoadedImage? = cache.get(source)

    /** A remote image the person tapped, as it was written again. */
    fun keep(source: String, picture: TaoLinkPicture) { cache.put(source, TaoLoadedImage(picture.bytes, picture.mimeType)) }

    /** Clear Local History, link previews turned off, the account gone. */
    fun forgetRemote() = cache.snapshot().keys.filterNot { it.startsWith("data:", ignoreCase = true) }.forEach { cache.remove(it) }

    suspend fun load(image: TaoMarkdownImage): TaoLoadedImage = cache.get(image.source) ?: withContext(Dispatchers.IO) {
        val bytes = checkNotNull(image.dataBytes()) { "Only an image written into the message is loaded from it" }
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        check(bounds.outWidth > 0 && bounds.outHeight > 0) { "Not an image" }
        TaoLoadedImage(bytes, bounds.outMimeType ?: image.mimeType ?: "image/png").also { cache.put(image.source, it) }
    }
}

/**
 * A message text, as Markdown when it has any; links open with the system, inline images load in
 * place. Not selectable in place: a long press is the message's menu (Copy and Select Text live
 * there), as on iOS — `onLongPress` lets an image open it too. `owner`, the message the text is
 * of, is what an image's viewer names and goes back to. `plain`, drawn as one run, is the whole
 * text's when `text` is only its beginning.
 */
@Composable
internal fun TaoMarkdownText(text: String, outgoing: Boolean, modifier: Modifier = Modifier, onLongPress: (() -> Unit)? = null, owner: TaoMessage? = null,
                             plain: Boolean = remember(text) { TaoMarkdown.isPlain(text) }) {
    val parts = remember(text, plain) { if (plain) listOf(TaoMarkdownPart.Text(text)) else TaoMarkdownImages.parts(text) }
    val only = parts.singleOrNull() as? TaoMarkdownPart.Text
    if (only != null) {
        val blocks = remember(text, plain) { if (plain) listOf(TaoMarkdownBlock.Paragraph(text)) else TaoMarkdown.blocks(text) }
        TaoMarkdownBlocks(blocks, outgoing, modifier)
        return
    }
    Column(modifier, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        parts.forEach { part ->
            when (part) {
                is TaoMarkdownPart.Text -> if (part.markdown.isNotBlank()) {
                    TaoMarkdownBlocks(remember(part.markdown) { TaoMarkdown.blocks(part.markdown.trim('\n')) }, outgoing)
                }
                is TaoMarkdownPart.Image -> TaoMarkdownImageView(part.image, onLongPress, owner)
            }
        }
    }
}

/**
 * An inline image (docs/client-ui.md §4.9): a `data:` one is a 200 × 140 skeleton while it decodes,
 * "Image unavailable" when it cannot, the bubble's width once it has, and a tap opens it in the media
 * viewer as a single item, or with the system where no viewer is installed. A remote one waits behind
 * "Show image · <host>": a tap fetches it by the link previews' rules while the account's Link
 * Previews are on, and opens the address in the browser otherwise.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TaoMarkdownImageView(image: TaoMarkdownImage, onLongPress: (() -> Unit)?, owner: TaoMessage?) {
    val context = LocalContext.current
    val viewer = LocalTaoMediaViewer.current
    val colors = TaoTheme.colors
    val scope = rememberCoroutineScope()
    val uris = LocalUriHandler.current
    val show = remember(image) { image.show }
    var bitmap by remember(image) { mutableStateOf<ImageBitmap?>(null) }
    var failed by remember(image) { mutableStateOf(show == TaoInlineImageShow.Unavailable) }
    // Only a `data:` image is decoded; a remote one is never fetched while the bubble is drawn.
    val links = LocalTaoLinks.current
    var fetching by remember(image) { mutableStateOf(false) }
    if (show == TaoInlineImageShow.Inline || remember(image) { TaoInlineImages.loaded(image.source) } != null) LaunchedEffect(image) {
        try { bitmap = taoDecodePreview(TaoInlineImages.load(image).bytes); failed = bitmap == null }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { failed = true }
    }
    if (fetching) LaunchedEffect(image) {
        bitmap = links?.image(image.source)?.let { taoDecodePreview(it.bytes) }
        failed = bitmap == null
        fetching = false
    }
    val shape = RoundedCornerShape(12.dp)
    val loaded = bitmap
    when {
        show is TaoInlineImageShow.Placeholder && loaded == null && !failed && !fetching -> Row(
            Modifier.clip(shape).background(colors.codeBackgroundIncoming)
                .combinedClickable(onLongClick = onLongPress) {
                    if (links?.linkPreviews == true) fetching = true
                    else try { uris.openUri(show.url) } catch (_: Exception) { }
                }
                .padding(horizontal = 10.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Icon(TaoIcons.Image, null, tint = colors.incomingSecondary, modifier = Modifier.size(16.dp))
            Text(stringResource(R.string.image_show_remote, show.host), fontSize = 12.sp, color = colors.incomingSecondary,
                modifier = Modifier.padding(start = 6.dp))
        }
        loaded != null -> {
            val name = stringResource(R.string.image_open, image.accessibilityName)
            Image(loaded, contentDescription = name, contentScale = ContentScale.Fit,
                modifier = Modifier.heightIn(max = 360.dp).aspectRatio(loaded.width.toFloat() / maxOf(1, loaded.height)).clip(shape)
                    .combinedClickable(onLongClick = onLongPress) {
                        if (viewer != null) viewer(TaoMediaViewerTarget.Inline(image, owner))
                        else scope.launch {
                            try {
                                val file = TaoInlineImages.load(image)
                                taoOpenFile(context, file.bytes.copyOf(), image.filename(file.mimeType), file.mimeType)
                            } catch (cancelled: CancellationException) { throw cancelled }
                            catch (_: Exception) { }
                        }
                    })
        }
        failed -> Row(Modifier.clip(shape).background(colors.codeBackgroundIncoming).padding(horizontal = 10.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Icon(TaoIcons.Image, null, tint = colors.incomingSecondary, modifier = Modifier.size(16.dp))
            Text(stringResource(R.string.image_unavailable), fontSize = 12.sp, color = colors.incomingSecondary, modifier = Modifier.padding(start = 6.dp))
        }
        else -> Box(Modifier.width(200.dp).height(140.dp).clip(shape).background(colors.codeBackgroundIncoming), contentAlignment = Alignment.Center) {
            CircularProgressIndicator(Modifier.size(24.dp), strokeWidth = 2.dp)
        }
    }
}

/** A message's body text; §4.9.2's estimate and its five lines are measured in these. */
internal val TAO_BODY_SIZE = 16.sp
internal val TAO_BODY_LINE = 21.sp

@Composable
internal fun TaoMarkdownBlocks(blocks: List<TaoMarkdownBlock>, outgoing: Boolean, modifier: Modifier = Modifier) {
    val colors = TaoTheme.colors
    val textColor = if (outgoing) colors.outgoingText else colors.incomingText
    val codeBackground = colors.codeBackground(outgoing)
    val linkColor = if (outgoing) colors.outgoingText else colors.accentText
    // Copy chips: the theme's red, a lighter one on the green of my bubble.
    val copyColor = if (outgoing) Color(0xFFFFB4AB) else colors.danger
    CompositionLocalProvider(LocalUriHandler provides rememberTaoCopyHandler()) {
        Column(modifier) {
            blocks.forEachIndexed { index, block ->
                // Items of one list sit close together; everything else breathes.
                val gap = when {
                    index == 0 -> 0.dp
                    block is TaoMarkdownBlock.ListItem && blocks[index - 1] is TaoMarkdownBlock.ListItem -> 2.dp
                    else -> 6.dp
                }
                Box(Modifier.padding(top = gap)) { TaoMarkdownBlockView(block, textColor, codeBackground, linkColor, copyColor, outgoing) }
            }
        }
    }
}

/** Opens links as before, except a copy chip's, which goes to the clipboard (Android 13 and later confirm a copy themselves). */
@Composable
private fun rememberTaoCopyHandler(): UriHandler {
    val context = LocalContext.current
    val clipboard = LocalClipboardManager.current
    val system = LocalUriHandler.current
    return remember(context, clipboard, system) {
        object : UriHandler {
            override fun openUri(uri: String) {
                val value = TaoCopyChips.value(uri) ?: return system.openUri(uri)
                clipboard.setText(AnnotatedString(value))
                if (Build.VERSION.SDK_INT < 33) Toast.makeText(context, R.string.copied, Toast.LENGTH_SHORT).show()
            }
        }
    }
}

@Composable
private fun TaoMarkdownBlockView(block: TaoMarkdownBlock, textColor: Color, codeBackground: Color, linkColor: Color, copyColor: Color, outgoing: Boolean) {
    val body = TAO_BODY_SIZE
    when (block) {
        is TaoMarkdownBlock.Paragraph -> Text(
            remember(block.text, codeBackground, linkColor, copyColor) { TaoMarkdown.inline(block.text, codeBackground, linkColor, copyColor) },
            color = textColor, fontSize = body, lineHeight = TAO_BODY_LINE
        )
        is TaoMarkdownBlock.Heading -> Text(
            remember(block.text, codeBackground, linkColor, copyColor) { TaoMarkdown.inline(block.text, codeBackground, linkColor, copyColor) },
            color = textColor, fontWeight = FontWeight.SemiBold,
            fontSize = when (block.level) { 1 -> 20.sp; 2 -> 18.sp; else -> 16.sp }, lineHeight = 24.sp
        )
        is TaoMarkdownBlock.ListItem -> Row(Modifier.padding(start = (block.depth * 14).dp)) {
            Text(block.marker, color = textColor, fontSize = body, modifier = Modifier.width(if (block.marker == "•") 16.dp else 24.dp))
            Text(remember(block.text, codeBackground, linkColor, copyColor) { TaoMarkdown.inline(block.text, codeBackground, linkColor, copyColor) },
                color = textColor, fontSize = body, lineHeight = TAO_BODY_LINE)
        }
        is TaoMarkdownBlock.Quote -> Row(Modifier.height(IntrinsicSize.Min)) {
            Box(Modifier.width(3.dp).fillMaxHeight().clip(RoundedCornerShape(2.dp))
                .background((if (outgoing) TaoTheme.colors.outgoingText else TaoTheme.colors.accentText).copy(alpha = 0.6f)))
            Column(Modifier.padding(start = 8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                block.blocks.forEach { TaoMarkdownBlockView(it, textColor.copy(alpha = 0.85f), codeBackground, linkColor, copyColor, outgoing) }
            }
        }
        is TaoMarkdownBlock.Code -> Box(Modifier.clip(RoundedCornerShape(8.dp)).background(codeBackground)) {
            Text(block.code, color = textColor, fontFamily = FontFamily.Monospace, fontSize = 14.sp, lineHeight = 19.sp, softWrap = false,
                modifier = Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 10.dp, vertical = 8.dp))
        }
        is TaoMarkdownBlock.Table -> Box(Modifier.horizontalScroll(rememberScrollState())) {
            TaoMarkdownTable(block, textColor, codeBackground, linkColor, copyColor)
        }
        TaoMarkdownBlock.Rule -> HorizontalDivider(color = textColor.copy(alpha = 0.25f))
    }
}

/** Columns as wide as their widest cell (up to 240 dp), the header row on the code background. */
@Composable
private fun TaoMarkdownTable(table: TaoMarkdownBlock.Table, textColor: Color, codeBackground: Color, linkColor: Color, copyColor: Color) {
    val rows = listOf(table.header) + table.rows
    val columns = table.header.size
    Layout(content = {
        rows.forEachIndexed { rowIndex, row ->
            row.forEach { cell ->
                Text(TaoMarkdown.inline(cell, codeBackground, linkColor, copyColor), color = textColor, fontSize = 14.sp,
                    fontWeight = if (rowIndex == 0) FontWeight.SemiBold else FontWeight.Normal,
                    modifier = Modifier.background(if (rowIndex == 0) codeBackground else Color.Transparent).padding(horizontal = 8.dp, vertical = 5.dp))
            }
        }
    }) { measurables, _ ->
        val maxCell = 240.dp.roundToPx()
        val loose = Constraints(maxWidth = maxCell)
        val widths = IntArray(columns)
        measurables.forEachIndexed { index, measurable ->
            widths[index % columns] = maxOf(widths[index % columns], minOf(maxCell, measurable.maxIntrinsicWidth(Constraints.Infinity)))
        }
        val placeables = measurables.mapIndexed { index, measurable ->
            val width = widths[index % columns]
            measurable.measure(loose.copy(minWidth = width, maxWidth = width))
        }
        val heights = (0 until rows.size).map { row -> (0 until columns).maxOf { placeables[row * columns + it].height } }
        layout(widths.sum(), heights.sum()) {
            var y = 0
            for (row in rows.indices) {
                var x = 0
                for (column in 0 until columns) {
                    placeables[row * columns + column].place(x, y)
                    x += widths[column]
                }
                y += heights[row]
            }
        }
    }
}
