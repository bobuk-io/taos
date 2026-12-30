package team.oranges.tao

import android.content.Intent
import android.text.format.Formatter
import android.webkit.MimeTypeMap
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import java.net.URI

/**
 * One thing the walkie shows of a message (docs/client-ui.md §4.19 "Tiles"): the Apple call screen's
 * tile (`TaoCallTile`), drawn to the same spec. An
 * attachment is named by its index in the message's attachments.
 */
internal data class TaoTile(val id: String, val kind: Kind, val label: String, val detail: String? = null) {
    sealed interface Kind {
        /** A photo of the message. */
        data class Image(val attachment: Int) : Kind
        /** An inline Markdown picture from an https address. */
        data class RemoteImage(val url: String, val alt: String) : Kind
        /** Any other attachment: the voice note first, a video, a file. */
        data class File(val attachment: Int) : Kind
        data class Link(val url: String) : Kind
        /** The text, as a card: `label` is its first line, then up to three more, and its buttons. */
        data class Card(val body: List<String>, val truncated: Boolean, val buttons: List<String>) : Kind
    }
}

/** The tiles of one message on the walkie, newest message first in its list; `hidden` past the cap, as "+N more". */
internal data class TaoWalkieArtifact(val message: TaoMessage, val tiles: List<TaoTile>, val hidden: Int = 0) {
    val id: String get() = message.messageId
}

/** The Apple clients' `TaoCallTiles` and `TaoWalkieTiles` numbers. */
internal object TaoTiles {
    /** At most this many tiles a message; the rest are counted. */
    const val PER_MESSAGE = 6
    /** A card's lines under its title. */
    const val CARD_LINES = 3
    /** How many messages the walkie keeps; an older one leaves its screen (it stays in the chat). */
    const val WALKIE_MESSAGES = 8
}

/** A Mini App's button opens in the chat, never from a tile: a tile's card leaves it out. */
internal fun taoTileButtons(parsed: TaoParsedMessage): List<TaoMessageButton> = parsed.buttons.filter { it.miniAppInstanceId == null }

/**
 * The Apple `TaoCallTiles.derive` (§6.2): each photo, each other attachment (the voice note first),
 * each inline https picture, each link or bare URL, then the text left over as a card with the
 * message's buttons — at most [TaoTiles.PER_MESSAGE], the rest counted. `photo` names a photo with no file name.
 */
internal fun taoTiles(message: TaoMessage, photo: String = "Photo"): Pair<List<TaoTile>, Int> {
    val tiles = mutableListOf<TaoTile>()
    fun add(kind: TaoTile.Kind, label: String, detail: String? = null) {
        tiles += TaoTile("${message.messageId}#${tiles.size}", kind, label, detail)
    }
    val attachments = message.attachments
    attachments.forEachIndexed { index, attachment -> if (taoIsImage(attachment)) add(TaoTile.Kind.Image(index), attachment.filename.ifBlank { photo }) }
    attachments.indices.filter { !taoIsImage(attachments[it]) }.sortedBy { if (attachments[it].kind == "audio") 0 else 1 }
        .forEach { add(TaoTile.Kind.File(it), attachments[it].filename) }
    val parsed = TaoParsedMessage.parse(message.text)
    val buttons = taoTileButtons(parsed).map { it.title }
    val markdown = TaoTileMarkdown(parsed.text)
    markdown.images.forEach { add(TaoTile.Kind.RemoteImage(it.url, it.alt), it.alt.ifEmpty { taoUrlHost(it.url) ?: it.url }) }
    markdown.links.forEach { link ->
        val host = taoUrlHost(link.url) ?: link.url
        add(TaoTile.Kind.Link(link.url), link.text.ifEmpty { host }, host)
    }
    val card = markdown.card
    if (card != null) {
        add(TaoTile.Kind.Card(card.drop(1).take(TaoTiles.CARD_LINES), card.size > TaoTiles.CARD_LINES + 1, buttons), card[0])
    } else if (buttons.isNotEmpty()) {
        // Buttons with nothing else to hang on: a card titled by the first one.
        add(TaoTile.Kind.Card(emptyList(), false, buttons), buttons[0])
    }
    return tiles.take(TaoTiles.PER_MESSAGE) to (tiles.size - TaoTiles.PER_MESSAGE).coerceAtLeast(0)
}

/**
 * The Apple `TaoWalkieTiles.shows`: the walkie already plays a voice note and reads text aloud, so a
 * message from its chat goes on its screen only with something to look at or press — a photo, an
 * attachment that is not its voice note, an inline picture, a link, or buttons. Never our own, a
 * stream still being written, a quiet one or a location (its text is only coordinates).
 */
internal fun taoWalkieShows(message: TaoMessage, walkieContactId: String?): Boolean {
    if (message.contactId != walkieContactId || message.outgoing || message.streaming || message.quiet || message.location != null) return false
    if (message.attachments.any { it.kind != "audio" }) return true
    val parsed = TaoParsedMessage.parse(message.text)
    if (taoTileButtons(parsed).isNotEmpty()) return true
    val markdown = TaoTileMarkdown(parsed.text)
    return markdown.images.isNotEmpty() || markdown.links.isNotEmpty()
}

/** The walkie's tiles of a message that arrived while it is open, or null when it shows nothing of it. */
internal fun taoWalkieArtifact(message: TaoMessage, walkieContactId: String?, photo: String = "Photo"): TaoWalkieArtifact? {
    if (!taoWalkieShows(message, walkieContactId)) return null
    val (tiles, hidden) = taoTiles(message, photo)
    return if (tiles.isEmpty()) null else TaoWalkieArtifact(message, tiles, hidden)
}

/** `list` with `artifact` on top and at most [TaoTiles.WALKIE_MESSAGES]; a message already there is updated where it is. */
internal fun taoWalkieAdding(list: List<TaoWalkieArtifact>, artifact: TaoWalkieArtifact): List<TaoWalkieArtifact> {
    val index = list.indexOfFirst { it.id == artifact.id }
    if (index >= 0) return list.toMutableList().also { it[index] = artifact }
    return (listOf(artifact) + list).take(TaoTiles.WALKIE_MESSAGES)
}

/** An address's host — `maps.apple.com` — or null when it has none. */
internal fun taoUrlHost(url: String): String? = try {
    URI(url).let { it.host ?: it.rawAuthority }?.takeIf { it.isNotEmpty() }
} catch (_: Exception) {
    null
}

/**
 * The Apple `TaoCallMarkdown`: just enough Markdown for the tiles — inline images, links and bare
 * URLs — and the text left over as plain lines, the card (null when only links were there).
 */
internal class TaoTileMarkdown(source: String) {
    data class Picture(val alt: String, val url: String)
    data class Link(val text: String, val url: String)

    val images = mutableListOf<Picture>()
    val links = mutableListOf<Link>()
    var card: List<String>? = null
        private set

    init {
        val seen = HashSet<String>()
        for (match in IMAGE.findAll(source)) {
            val url = match.groupValues[2]
            // Only an https picture is shown; one from a plain http address is a link to it.
            if (url.startsWith("https://", ignoreCase = true)) images += Picture(match.groupValues[1], url)
            else if (seen.add(url)) links += Link(plain(match.groupValues[1]), url)
        }
        val text = IMAGE.replace(source, "")
        for (match in LINK.findAll(text)) {
            val url = match.groupValues[2]
            if (seen.add(url)) links += Link(plain(match.groupValues[1]), url)
        }
        // The card keeps a markdown link's text and drops its address.
        val withoutLinkTargets = LINK.replace(text, "$1")
        val withoutLinks = LINK.replace(text, "")
        for (match in BARE.findAll(withoutLinks)) {
            val url = match.value.trimEnd { it in TRAILING }
            if (taoUrlHost(url) != null && seen.add(url)) links += Link("", url)
        }
        // A text that is nothing but its links has no card.
        val hasWords = BARE.replace(withoutLinks, "").any { it.isLetterOrDigit() }
        val lines = withoutLinkTargets.split('\n').map(::plain).filter { it.isNotEmpty() }
        if (hasWords && lines.isNotEmpty()) card = lines
    }

    companion object {
        // `![alt](http(s)://…)`, `[text](http(s)://…)` with an optional title, and a bare http(s) URL.
        private val IMAGE = Regex("""!\[([^\]]*)\]\(\s*<?(https?://[^\s)>]+)>?(?:\s+"[^"]*")?\s*\)""")
        private val LINK = Regex("""\[([^\]]+)\]\(\s*<?(https?://[^\s)>]+)>?(?:\s+"[^"]*")?\s*\)""")
        private val BARE = Regex("""https?://[^\s<>()\[\]"]+""")
        private const val TRAILING = ".,;:!?'”’»"

        /** One line without its Markdown marks: headings, emphasis, inline code, quotes. */
        fun plain(line: String): String {
            var text = line.trim()
            text = text.trimStart('#')
            if (text.startsWith(">")) text = text.substring(1)
            if (text.startsWith("```")) return ""
            for (mark in listOf("**", "__", "`", "~~")) text = text.replace(mark, "")
            return text.trim()
        }
    }
}

/**
 * What arrived while the walkie is open (docs/client-ui.md §4.19 "Tiles"): the tiles, the newest
 * message on top and each message's tiles in its own order; a new one scrolls the list back up to
 * it. `messages` is the open chat as it is now, so a tile acts on the message the chat has.
 */
@Composable
internal fun TaoWalkieTileList(artifacts: List<TaoWalkieArtifact>, messages: List<TaoMessage>, repository: TaoRepository,
                               onError: (String) -> Unit, modifier: Modifier = Modifier) {
    val listState = rememberLazyListState()
    val newest = artifacts.firstOrNull()?.id
    LaunchedEffect(newest) { if (newest != null) listState.animateScrollToItem(0) }
    val count = artifacts.sumOf { it.tiles.size + it.hidden }
    val label = stringResource(R.string.walkie_shared, count)
    LazyColumn(modifier.semantics { contentDescription = label }, state = listState,
        verticalArrangement = Arrangement.spacedBy(16.dp)) {
        items(artifacts.size, key = { artifacts[it].id }) { index ->
            val artifact = artifacts[index]
            val message = messages.firstOrNull { it.messageId == artifact.id } ?: artifact.message
            Column(Modifier.animateItem(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                artifact.tiles.forEach { tile -> TaoTileView(tile, message, repository, onError) }
                if (artifact.hidden > 0) Text(stringResource(R.string.walkie_tiles_more, artifact.hidden), fontSize = 13.sp,
                    color = TaoTheme.colors.incomingSecondary)
            }
        }
    }
}

/**
 * One tile, to the iPhone's spec: a photo full width at 16:10, at most 200 dp; a file or a link as a
 * 56 dp row (a 40 dp symbol tile, the name, the size or the host); an inline picture from an address
 * as such a row too, never fetched; a card with its bold title, three lines, "…" and its
 * buttons. A tap opens it as the chat does — the media viewer for photos and videos, the system for a
 * file, a link or a picture's address, a dialog with the whole text for a card; a long press
 * has Copy, Copy Link and Share….
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun TaoTileView(tile: TaoTile, message: TaoMessage, repository: TaoRepository, onError: (String) -> Unit) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val scope = rememberCoroutineScope()
    val viewer = LocalTaoMediaViewer.current
    val uris = LocalUriHandler.current
    var menu by remember { mutableStateOf(false) }
    var card by remember { mutableStateOf(false) }
    val openFailed = { failure: Exception -> onError(context.getString(R.string.file_open_failed, failure.message ?: "")) }
    fun attachment(index: Int): TaoAttachment? = message.attachments.getOrNull(index)
    fun launch(block: suspend () -> Unit) {
        scope.launch {
            try { block() } catch (cancelled: CancellationException) { throw cancelled } catch (failure: Exception) { openFailed(failure) }
        }
    }
    fun open() {
        when (val kind = tile.kind) {
            is TaoTile.Kind.Image -> attachment(kind.attachment)?.let { photo ->
                if (viewer != null) viewer(TaoMediaViewerTarget.Media(TaoSharedItem(message, kind.attachment)))
                else launch { taoOpenAttachment(context, repository, message, photo) }
            }
            // Never fetched: the address opens in the browser, as a link's does.
            is TaoTile.Kind.RemoteImage -> try { uris.openUri(kind.url) } catch (failure: Exception) { openFailed(failure) }
            is TaoTile.Kind.File -> attachment(kind.attachment)?.let { file ->
                if (taoIsPlayableVideo(file) && viewer != null) viewer(TaoMediaViewerTarget.Media(TaoSharedItem(message, kind.attachment)))
                else launch { taoOpenAttachment(context, repository, message, file) }
            }
            is TaoTile.Kind.Link -> try { uris.openUri(kind.url) } catch (failure: Exception) { openFailed(failure) }
            is TaoTile.Kind.Card -> card = true
        }
    }
    val openLabel = stringResource(R.string.image_open, tile.label)
    Box {
        Box(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp))
            .combinedClickable(onClickLabel = openLabel, onLongClick = { menu = true }, onClick = { open() })) {
            when (val kind = tile.kind) {
                is TaoTile.Kind.Image -> TaoTilePicture(tile.id, tile.label) {
                    val photo = attachment(kind.attachment) ?: return@TaoTilePicture null
                    val bytes = repository.attachmentBytes(message, photo)
                    try { taoDecodePreview(bytes, maxSide = 1024) } finally { bytes.fill(0) }
                }
                // A picture from an address is a row naming it, never fetched to be drawn.
                is TaoTile.Kind.RemoteImage -> TaoTileRow(TaoIcons.Image, tile.label, taoUrlHost(kind.url))
                is TaoTile.Kind.File -> {
                    val file = attachment(kind.attachment)
                    val icon = when {
                        file == null -> TaoIcons.File
                        file.kind == "audio" -> TaoIcons.Waveform
                        taoIsVideo(file) -> TaoIcons.Movie
                        else -> TaoIcons.File
                    }
                    TaoTileRow(icon, tile.label.ifBlank { stringResource(R.string.preview_file) }, file?.let { taoTileFileDetail(context, it) })
                }
                is TaoTile.Kind.Link -> TaoTileRow(TaoIcons.Link, tile.label, tile.detail)
                is TaoTile.Kind.Card -> TaoTileCard(tile.label, kind, message, repository)
            }
        }
        val actions: List<Pair<Int, () -> Unit>> = when (val kind = tile.kind) {
            is TaoTile.Kind.Image -> attachment(kind.attachment)?.let { photo ->
                listOf(R.string.copy to { launch { taoCopyImage(context, taoAttachmentFile(repository, message, photo)) } },
                    R.string.share_message to { launch { taoShareFile(context, taoAttachmentFile(repository, message, photo)) } })
            }.orEmpty()
            is TaoTile.Kind.File -> attachment(kind.attachment)?.let { file ->
                listOf(R.string.share_message to { launch { taoShareFile(context, taoAttachmentFile(repository, message, file)) } })
            }.orEmpty()
            is TaoTile.Kind.RemoteImage -> listOf(R.string.copy_link to { taoCopy(context, "Link", kind.url) },
                R.string.share_message to { taoShareLink(context, kind.url) })
            is TaoTile.Kind.Link -> listOf(R.string.copy_link to { taoCopy(context, "Link", kind.url) },
                R.string.share_message to { taoShareLink(context, kind.url) })
            is TaoTile.Kind.Card -> listOf(R.string.copy to { taoCopy(context, "Text", TaoParsedMessage.parse(message.text).text) })
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            actions.forEach { (title, action) ->
                DropdownMenuItem(text = { Text(stringResource(title)) }, onClick = { menu = false; action() })
            }
        }
    }
    if (card) TaoTileCardDialog(message, repository, onDismiss = { card = false })
}

/** "PDF · 1.2 MB", as a file chip says it; a voice note's length. */
private fun taoTileFileDetail(context: android.content.Context, file: TaoAttachment): String? {
    if (file.kind == "audio") return file.durationMs?.let(::taoDurationText)
    val type = taoFileTypeLabel(file.filename, MimeTypeMap.getSingleton().getExtensionFromMimeType(file.mimeType))
    val size = file.sizeBytes?.let { Formatter.formatShortFileSize(context, it) }
    return listOfNotNull(type, size).joinToString(" · ").ifEmpty { null }
}

private fun taoShareLink(context: android.content.Context, url: String) {
    context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, url), null))
}

/** A picture tile: 16:10, the full width up to 200 dp tall, cropped to fill; a placeholder until it loads or when it cannot. */
@Composable
private fun TaoTilePicture(key: String, name: String, load: suspend () -> ImageBitmap?) {
    val colors = TaoTheme.colors
    var image by remember(key) { mutableStateOf<ImageBitmap?>(null) }
    LaunchedEffect(key) {
        image = try { load() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { null }
    }
    Box(Modifier.fillMaxWidth().heightIn(max = 200.dp).aspectRatio(16f / 10f).clip(RoundedCornerShape(12.dp))
        .background(colors.incomingSecondary.copy(alpha = 0.12f)), contentAlignment = Alignment.Center) {
        val bitmap = image
        if (bitmap != null) Image(bitmap, contentDescription = name, contentScale = ContentScale.Crop, modifier = Modifier.matchParentSize())
        else Icon(TaoIcons.Image, contentDescription = name, tint = colors.incomingSecondary, modifier = Modifier.size(28.dp))
    }
}

/** A file or a link: a 40 dp symbol tile, the name and the second line, at least 56 dp tall. */
@Composable
private fun TaoTileRow(icon: androidx.compose.ui.graphics.vector.ImageVector, name: String, detail: String?) {
    val colors = TaoTheme.colors
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Box(Modifier.size(40.dp).clip(RoundedCornerShape(10.dp)).background(colors.incomingSecondary.copy(alpha = 0.14f)),
            contentAlignment = Alignment.Center) {
            Icon(icon, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(20.dp))
        }
        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(name, fontSize = 16.sp, color = colors.incomingText, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (!detail.isNullOrEmpty()) Text(detail, fontSize = 12.sp, color = colors.incomingSecondary, maxLines = 1,
                overflow = TextOverflow.Ellipsis)
        }
    }
}

/** A card: its title in bold, three lines, "…" when there is more, and the message's buttons, which answer as in the chat. */
@Composable
private fun TaoTileCard(title: String, card: TaoTile.Kind.Card, message: TaoMessage, repository: TaoRepository) {
    val colors = TaoTheme.colors
    Column(Modifier.fillMaxWidth().background(colors.incomingSecondary.copy(alpha = 0.12f), RoundedCornerShape(12.dp)).padding(12.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(title, fontSize = 16.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingText, maxLines = 1, overflow = TextOverflow.Ellipsis)
        card.body.forEach { Text(it, fontSize = 15.sp, color = colors.incomingText, maxLines = 1, overflow = TextOverflow.Ellipsis) }
        if (card.truncated) Text("…", fontSize = 15.sp, color = colors.incomingSecondary)
        if (card.buttons.isNotEmpty()) TaoTileButtons(message, repository, Modifier.horizontalScroll(rememberScrollState()))
    }
}

/** The message's buttons, small and outlined; one press spends them, as in the chat (docs/client-ui.md §4.8.8). */
@Composable
private fun TaoTileButtons(message: TaoMessage, repository: TaoRepository, modifier: Modifier = Modifier, onPressed: () -> Unit = {}) {
    val scope = rememberCoroutineScope()
    val buttons = remember(message.text) { taoTileButtons(TaoParsedMessage.parse(message.text)) }
    Row(modifier.padding(top = 4.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        buttons.forEach { button ->
            OutlinedButton(onClick = { scope.launch { repository.pressButton(message, button) }; onPressed() }, enabled = !message.buttonsUsed,
                modifier = Modifier.heightIn(min = 36.dp)) {
                Text(button.title, fontSize = 14.sp, maxLines = 1)
            }
        }
    }
}

/** A card's whole text and its buttons, over the walkie. */
@Composable
private fun TaoTileCardDialog(message: TaoMessage, repository: TaoRepository, onDismiss: () -> Unit) {
    val text = remember(message.text) { TaoParsedMessage.parse(message.text).text }
    AlertDialog(onDismissRequest = onDismiss,
        confirmButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.done)) } },
        text = {
            Column(Modifier.widthIn(max = 560.dp).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                TaoMarkdownText(text, outgoing = false, owner = message)
                if (taoTileButtons(TaoParsedMessage.parse(message.text)).isNotEmpty()) {
                    TaoTileButtons(message, repository, Modifier.horizontalScroll(rememberScrollState()), onPressed = onDismiss)
                }
            }
        })
}
