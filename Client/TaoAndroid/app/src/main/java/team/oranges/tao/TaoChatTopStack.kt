package team.oranges.tao

import android.content.Context
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.List
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay

/** The pins as the bar shows them (docs/client-ui.md §4.7.4): newest `pinnedAt` first. */
internal fun taoPinnedOrder(pins: List<TaoPin>): List<TaoPin> = pins.sortedByDescending { it.pinnedAt }

/** The pin that names `message`: the message menu offers Unpin for it, Pin otherwise. */
internal fun taoPinFor(message: TaoMessage, pins: List<TaoPin>): TaoPin? = pins.firstOrNull { it.ref.matches(message) }

/** A pin in words (iOS `pinPreview`): the message's chat-row preview when it is here, else its id, else "Pinned message". */
internal fun taoPinPreview(context: Context, pin: TaoPin, message: TaoMessage?): String = message?.let { taoPreview(context, it) }
    ?: pin.ref.clientMessageId ?: pin.ref.transportMessageId ?: context.getString(R.string.pinned_message)

/** A tap on the bar jumps to the pin it shows and moves on to the next older one, wrapping around. */
internal fun taoNextPinIndex(index: Int, count: Int): Int = if (count <= 0) 0 else (index.coerceIn(0, count - 1) + 1) % count

/** The bar's segmented indicator: at most four segments; with more pins the highlighted one is the pin's proportional place. */
internal object TaoPinnedBarIndicator {
    const val MAX_SEGMENTS = 4

    fun segments(count: Int): Int = count.coerceIn(0, MAX_SEGMENTS)

    fun highlighted(index: Int, count: Int): Int {
        val total = segments(count)
        if (total == 0) return 0
        val clamped = index.coerceIn(0, count - 1)
        return if (count <= MAX_SEGMENTS) minOf(clamped, total - 1) else minOf(total - 1, clamped * MAX_SEGMENTS / count)
    }
}

/** How the bot banner shows (docs/client-ui.md §4.7.3). */
internal enum class TaoBannerForm { HIDDEN, COLLAPSED, EXPANDED }

/** The top stack: whether the pinned bar shows, whether it carries the banner toggle, and the banner's form. */
internal data class TaoTopStack(val pinnedBar: Boolean, val bannerToggle: Boolean, val banner: TaoBannerForm)

/**
 * The top stack's one quiet row (docs/client-ui.md §4.7.3): pins with the banner toggle when both
 * exist, or the banner's one-line summary alone. A banner the person expanded shows in full under
 * the pins — unless the keyboard is up, which folds it back to its line (and away, under pins)
 * until the keyboard goes.
 */
internal fun taoTopStack(hasPins: Boolean, pinPending: Boolean, hasBanner: Boolean, expanded: Boolean, keyboardUp: Boolean): TaoTopStack {
    val bar = hasPins || pinPending
    val open = expanded && !keyboardUp
    val banner = when {
        !hasBanner || (bar && !open) -> TaoBannerForm.HIDDEN
        open -> TaoBannerForm.EXPANDED
        else -> TaoBannerForm.COLLAPSED
    }
    return TaoTopStack(bar, bar && hasBanner, banner)
}

/** Which bots' banners the person expanded (the Apple clients' `taos.bannerExpanded`): view state, kept across launches; a new bot starts collapsed. */
internal class TaoBannerPreferences(context: Context) {
    private val preferences = context.getSharedPreferences("tao-ui", Context.MODE_PRIVATE)

    fun isExpanded(contactId: String): Boolean = contactId in preferences.getStringSet(EXPANDED, emptySet()).orEmpty()

    fun setExpanded(contactId: String, expanded: Boolean) {
        val ids = preferences.getStringSet(EXPANDED, emptySet()).orEmpty().toMutableSet()
        if (expanded) ids += contactId else ids -= contactId
        preferences.edit().putStringSet(EXPANDED, ids).apply()
    }

    private companion object {
        const val EXPANDED = "bannerExpanded"
    }
}

/**
 * The bars above a chat's timeline (docs/client-ui.md §4.7.3): the pinned bar, then the bot
 * banner; nothing at all when the chat has neither. `pinPending`: a Pin or Unpin is on its way,
 * so the bar shows (a placeholder for the first pin) with a spinner. Show All Pinned Messages is
 * Contact Info's list (`onShowAllPinned`); a chat without one (Saved Messages) lists them in place.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun TaoChatTopStack(
    state: TaoAppState,
    contactId: String,
    repository: TaoRepository,
    pinPending: Boolean,
    viewportHeight: Dp,
    onJumpToPin: (TaoPin) -> Unit,
    onUnpin: (TaoPin) -> Unit,
    onShowAllPinned: (() -> Unit)?,
    onBannerButton: (TaoMessageButton) -> Unit
) {
    val context = LocalContext.current
    val preferences = remember(context) { TaoBannerPreferences(context) }
    var expanded by remember(contactId) { mutableStateOf(preferences.isExpanded(contactId)) }
    fun setExpanded(value: Boolean) { expanded = value; preferences.setExpanded(contactId, value) }
    val banner = state.openBanner
    val stack = taoTopStack(state.openPins.isNotEmpty(), pinPending, banner != null, expanded, WindowInsets.isImeVisible)
    if (!stack.pinnedBar && stack.banner == TaoBannerForm.HIDDEN) return
    Column(Modifier.fillMaxWidth().background(TaoTheme.colors.paper).padding(horizontal = 12.dp, vertical = 4.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (stack.pinnedBar) TaoPinnedBar(state, contactId, repository, pinPending, onJumpToPin, onUnpin, onShowAllPinned,
            bannerToggle = if (stack.bannerToggle) ({ setExpanded(!expanded) }) else null,
            bannerExpanded = stack.banner == TaoBannerForm.EXPANDED)
        if (banner != null && stack.banner != TaoBannerForm.HIDDEN) {
            TaoBotBanner(banner, collapsed = stack.banner == TaoBannerForm.COLLAPSED, maxHeight = viewportHeight * 0.3f,
                onCollapsedChange = { setExpanded(!it) }, onButton = onBannerButton)
        }
    }
}

/**
 * The pinned-message bar (docs/client-ui.md §4.7.4): which pin shows, its preview and photo; a tap
 * jumps to it and moves on to the next older pin. The list button (more than one pin) lists them
 * all; a long press offers Unpin and Show All Pinned Messages.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TaoPinnedBar(
    state: TaoAppState,
    contactId: String,
    repository: TaoRepository,
    pending: Boolean,
    onJump: (TaoPin) -> Unit,
    onUnpin: (TaoPin) -> Unit,
    onShowAll: (() -> Unit)?,
    bannerToggle: (() -> Unit)?,
    bannerExpanded: Boolean
) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val pins = state.openPins
    var picked by remember(contactId) { mutableIntStateOf(0) }
    // A pin that went away while it showed: the bar starts over at the newest.
    val index = if (picked < pins.size) picked else 0
    val current = pins.getOrNull(index)
    var menu by remember { mutableStateOf(false) }
    var list by remember { mutableStateOf(false) }
    fun preview(pin: TaoPin): String = taoPinPreview(context, pin, state.pinnedMessages[pin.pinId])
    val label = if (pins.size > 1) stringResource(R.string.pinned_count, index + 1, pins.size) else stringResource(R.string.pinned_bar)
    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically) {
        val segments = TaoPinnedBarIndicator.segments(pins.size)
        if (segments > 0) Column(Modifier.width(3.dp).height(26.dp), verticalArrangement = Arrangement.spacedBy(1.dp)) {
            val highlighted = TaoPinnedBarIndicator.highlighted(index, pins.size)
            repeat(segments) { segment ->
                Box(Modifier.weight(1f).fillMaxWidth().clip(RoundedCornerShape(2.dp))
                    .background(if (segment == highlighted) colors.accentFill else colors.accentFill.copy(alpha = 0.3f)))
            }
        }
        Box(Modifier.weight(1f)) {
            val hint = stringResource(R.string.pin_jump_hint)
            Row(
                Modifier.fillMaxWidth().heightIn(min = 48.dp)
                    .combinedClickable(enabled = current != null, onClickLabel = hint, onLongClick = { menu = true }) {
                        current?.let(onJump)
                        picked = taoNextPinIndex(index, pins.size)
                    }
                    .padding(start = 10.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Icon(TaoIcons.Pin, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(15.dp))
                Column(Modifier.weight(1f).padding(horizontal = 10.dp).clearAndSetSemantics {
                    contentDescription = if (current == null) label else "$label, ${preview(current)}"
                }) {
                    Text(label, fontSize = 11.sp, fontWeight = FontWeight.SemiBold, color = colors.accentText)
                    if (current != null) Text(preview(current), fontSize = 15.sp, color = colors.incomingText, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                current?.let { state.pinnedMessages[it.pinId] }?.let { message -> TaoPinThumbnail(repository, message) }
            }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                if (current != null) DropdownMenuItem(text = { Text(stringResource(R.string.unpin)) }, leadingIcon = { Icon(TaoIcons.Pin, null) },
                    onClick = { menu = false; onUnpin(current) })
                DropdownMenuItem(text = { Text(stringResource(R.string.show_all_pinned)) }, leadingIcon = { Icon(Icons.AutoMirrored.Filled.List, null) },
                    onClick = { menu = false; if (onShowAll != null) onShowAll() else list = true })
            }
        }
        Box {
            when {
                pending -> Box(Modifier.size(48.dp), contentAlignment = Alignment.Center) {
                    val updating = stringResource(R.string.pins_updating)
                    CircularProgressIndicator(Modifier.size(18.dp).clearAndSetSemantics { contentDescription = updating }, strokeWidth = 2.dp)
                }
                pins.size > 1 -> IconButton(onClick = { list = true }) {
                    Icon(Icons.AutoMirrored.Filled.List, contentDescription = stringResource(R.string.show_all_pinned), tint = colors.accentText)
                }
            }
            // Every pin, newest first: its preview and when it was pinned.
            DropdownMenu(expanded = list, onDismissRequest = { list = false }) {
                pins.forEachIndexed { position, pin ->
                    DropdownMenuItem(onClick = { list = false; picked = position; onJump(pin) }, text = {
                        Text("${preview(pin)} · ${TaoTime.row(context, pin.pinnedAt)}", maxLines = 2, overflow = TextOverflow.Ellipsis)
                    })
                }
            }
        }
        if (bannerToggle != null) IconButton(onClick = bannerToggle) {
            Icon(TaoIcons.Chats, contentDescription = stringResource(if (bannerExpanded) R.string.banner_collapse else R.string.banner_expand),
                tint = colors.accentText, modifier = Modifier.size(20.dp))
        }
    }
}

/** A pinned photo's 32 dp thumbnail — or a video's poster, never its file — decoded small: the bar redraws with the chat. */
@Composable
private fun TaoPinThumbnail(repository: TaoRepository, message: TaoMessage) {
    val attachment = message.attachments.firstOrNull(::taoIsImage)
        ?: message.attachments.firstOrNull { taoIsPlayableVideo(it) && it.poster != null } ?: return
    var image by remember(attachment) { mutableStateOf<ImageBitmap?>(null) }
    LaunchedEffect(attachment) {
        image = try {
            val poster = attachment.poster?.takeIf { taoIsPlayableVideo(attachment) }
            val bytes = if (poster != null) TaoBlobCrypto.decode(poster.data) else repository.attachmentBytes(message, attachment)
            try { taoDecodePreview(bytes, maxSide = 128) } finally { bytes.fill(0) }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { null }
    }
    image?.let { Image(it, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.size(32.dp).clip(RoundedCornerShape(6.dp))) }
}

/**
 * The bot's banner (docs/client-ui.md §4.7.5): content, not a bubble — no reactions, thread or
 * edit. Collapsed it is one line, its first, and a chevron; expanded, its Markdown up to 30 % of
 * the chat (scrolling inside beyond that) with its buttons, which are never disabled: the one
 * tapped spins and swallows taps until the banner comes back changed or five seconds pass.
 */
@Composable
private fun TaoBotBanner(banner: TaoBanner, collapsed: Boolean, maxHeight: Dp, onCollapsedChange: (Boolean) -> Unit, onButton: (TaoMessageButton) -> Unit) {
    val colors = TaoTheme.colors
    val parsed = remember(banner.text) { TaoParsedMessage.parse(banner.text) }
    val shape = RoundedCornerShape(16.dp)
    if (collapsed) {
        val firstLine = (parsed.text.ifEmpty { banner.text }).lineSequence().firstOrNull().orEmpty()
        val expand = stringResource(R.string.banner_expand)
        Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(shape).clickable(onClickLabel = expand) { onCollapsedChange(false) }
            .padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(TaoMarkdown.inline(firstLine, colors.codeBackgroundIncoming, colors.accentText), fontSize = 15.sp, color = colors.incomingText,
                maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
            Icon(Icons.Filled.KeyboardArrowDown, contentDescription = expand, tint = colors.accentText, modifier = Modifier.size(20.dp))
        }
        return
    }
    var pending by remember { mutableStateOf<Int?>(null) }
    // The re-fetch after the reply came back: the spinner has done its job.
    LaunchedEffect(banner) { pending = null }
    LaunchedEffect(pending) { if (pending != null) { delay(5_000); pending = null } }
    Column(Modifier.fillMaxWidth().clip(shape).background(colors.paper).background(colors.bannerBackground).border(1.dp, colors.bannerStroke, shape)
        .padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(verticalAlignment = Alignment.Top) {
            Box(Modifier.weight(1f).heightIn(max = maxOf(44.dp, maxHeight)).verticalScroll(rememberScrollState())) {
                if (parsed.text.isNotEmpty()) TaoMarkdownText(parsed.text, outgoing = false)
            }
            IconButton(onClick = { onCollapsedChange(true) }, modifier = Modifier.size(36.dp)) {
                Icon(Icons.Filled.KeyboardArrowUp, contentDescription = stringResource(R.string.banner_collapse), tint = colors.accentText)
            }
        }
        if (parsed.buttons.isNotEmpty()) Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            var offset = 0
            taoKeyboardRows(parsed.buttons).forEach { row ->
                val first = offset
                offset += row.size
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    row.forEachIndexed { column, button ->
                        val position = first + column
                        val app = button.miniAppInstanceId != null
                        TaoKeyboardButton(button.title, enabled = true, modifier = Modifier.weight(1f), busy = pending == position,
                            icon = if (app) ({ Icon(TaoIcons.Apps, null, Modifier.size(15.dp), tint = colors.accentText) }) else null) {
                            if (pending == null) {
                                if (!app) pending = position
                                onButton(button)
                            }
                        }
                    }
                }
            }
        }
    }
}
