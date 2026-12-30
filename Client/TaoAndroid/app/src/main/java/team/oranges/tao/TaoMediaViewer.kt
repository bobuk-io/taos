package team.oranges.tao

import android.content.Intent
import android.os.Build
import android.text.format.Formatter
import android.webkit.MimeTypeMap
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animate
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateCentroid
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.lerp
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChanged
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.util.lerp
import androidx.core.view.WindowCompat
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlin.math.abs

/** What the media viewer opens on (docs/client-ui.md §4.20). */
internal sealed interface TaoMediaViewerTarget {
    /** A photo or a video of a chat: the viewer pages over the chat's photos and videos around it. */
    data class Media(val item: TaoSharedItem) : TaoMediaViewerTarget
    /** An inline Markdown image, alone (§4.9); `message` is the bubble it is in, null for a bot banner's. */
    data class Inline(val image: TaoMarkdownImage, val message: TaoMessage?) : TaoMediaViewerTarget
}

/** The door to the media viewer ([TaoMediaViewerHost]); null where none is installed, and a photo then opens with the system. */
internal val LocalTaoMediaViewer = staticCompositionLocalOf<((TaoMediaViewerTarget) -> Unit)?> { null }

/** Every photo and video of a chat in causal order, roots and thread replies, one page per attachment (G-24 `mediaMessages`). */
internal fun taoMediaPages(messages: List<TaoMessage>): List<TaoSharedItem> =
    messages.flatMap { message -> message.attachments.indices.filter { taoIsMedia(message.attachments[it]) }.map { TaoSharedItem(message, it) } }

/**
 * The window of the chat's photos one presentation pages over (§4.20, the macOS twin's): the
 * tapped photo with up to 10 earlier and 9 later ones, and where the tapped one sits in it. Null
 * when the photo is not among them: it then opens alone.
 */
internal fun taoMediaWindow(pages: List<TaoSharedItem>, tapped: TaoSharedItem): Pair<List<TaoSharedItem>, Int>? {
    val anchor = pages.indexOfFirst { it.key == tapped.key }.takeIf { it >= 0 } ?: return null
    val start = maxOf(0, anchor - 10)
    return pages.subList(start, minOf(pages.size, anchor + 10)) to anchor - start
}

/** "JPEG" for the Info line: the type's own extension, else the file name's; null leaves the word "Image". */
internal fun taoMediaTypeLabel(typeExtension: String?, filename: String): String? =
    (typeExtension?.takeIf(String::isNotEmpty) ?: filename.substringAfterLast('.', "").takeIf { it.isNotEmpty() && '/' !in it && ' ' !in it })?.uppercase()

/** Where a pinch around `centroid`, which was at `previous`, puts a photo zoomed `scale` → `next` times about the page's centre (`size`). */
internal fun taoPinchOffset(size: IntSize, scale: Float, offset: Offset, previous: Offset, centroid: Offset, next: Float): Offset {
    val center = Offset(size.width / 2f, size.height / 2f)
    return taoClampOffset(size, next, centroid - center - (previous - center - offset) * (next / scale))
}

/** A zoomed photo never leaves the page: its edges stop at the page's edges. */
internal fun taoClampOffset(size: IntSize, scale: Float, offset: Offset): Offset {
    val maxX = size.width * (scale - 1f) / 2f
    val maxY = size.height * (scale - 1f) / 2f
    return Offset(offset.x.coerceIn(-maxX, maxX), offset.y.coerceIn(-maxY, maxY))
}

/** Double tap (§4.20): back to 1×, or 2.5× with the tapped point in the middle of the page. */
internal fun taoDoubleTapZoom(size: IntSize, scale: Float, tap: Offset): Pair<Float, Offset> {
    if (scale > 1.01f) return 1f to Offset.Zero
    val center = Offset(size.width / 2f, size.height / 2f)
    return TAO_DOUBLE_TAP_SCALE to taoClampOffset(size, TAO_DOUBLE_TAP_SCALE, (center - tap) * TAO_DOUBLE_TAP_SCALE)
}

private const val TAO_DOUBLE_TAP_SCALE = 2.5f
private const val TAO_MAX_SCALE = 5f

/** One page of the viewer: a chat's photo or video, or an inline image. */
private sealed interface TaoMediaPage {
    val key: String
    val message: TaoMessage?
    val filename: String

    data class Photo(val item: TaoSharedItem) : TaoMediaPage {
        override val key: String get() = item.key
        override val message: TaoMessage get() = item.message
        override val filename: String get() = item.attachment.filename
    }

    data class Video(val item: TaoSharedItem) : TaoMediaPage {
        override val key: String get() = item.key
        override val message: TaoMessage get() = item.message
        override val filename: String get() = item.attachment.filename
    }

    companion object {
        fun of(item: TaoSharedItem): TaoMediaPage = if (taoIsPlayableVideo(item.attachment)) Video(item) else Photo(item)
    }

    data class Inline(val image: TaoMarkdownImage, override val message: TaoMessage?) : TaoMediaPage {
        override val key: String get() = "inline:" + image.source
        override val filename: String get() = image.filename()
    }
}

/** The page's photo decoded for the screen — at most 2048 px on its longer side, enough to zoom into; null when it is no image. */
private suspend fun TaoMediaPage.decode(repository: TaoRepository): ImageBitmap? = when (this) {
    is TaoMediaPage.Photo -> repository.attachmentBytes(item.message, item.attachment).let { bytes ->
        try { taoDecodePreview(bytes, maxSide = 2048) } finally { bytes.fill(0) }
    }
    is TaoMediaPage.Inline -> taoDecodePreview(TaoInlineImages.load(image).bytes, maxSide = 2048)
    // A video page plays its file (TaoVideoPage); it has no picture of its own to decode.
    is TaoMediaPage.Video -> null
}

/** What Share…, Save and Copy Image get from the page: its bytes, a name and a type. */
private suspend fun TaoMediaPage.file(repository: TaoRepository): TaoSharedFile = when (this) {
    is TaoMediaPage.Photo -> taoAttachmentFile(repository, item.message, item.attachment)
    is TaoMediaPage.Video -> taoAttachmentFile(repository, item.message, item.attachment)
    is TaoMediaPage.Inline -> TaoInlineImages.load(image).let { TaoSharedFile(it.bytes.copyOf(), image.filename(it.mimeType), it.mimeType) }
}

/**
 * Installs the media viewer over `content` and puts the door to it in [LocalTaoMediaViewer]: one
 * viewer for the app, which a bubble's photo or video, an inline image and Contact Info's grid all
 * open.
 * Show in Chat and Reply in Thread close it and leave the rest to the chat.
 */
@Composable
internal fun TaoMediaViewerHost(
    state: TaoAppState,
    repository: TaoRepository,
    onShowInChat: (TaoMessage) -> Unit,
    onReplyInThread: (TaoMessage) -> Unit,
    content: @Composable () -> Unit
) {
    var target by remember { mutableStateOf<TaoMediaViewerTarget?>(null) }
    val open = remember { { next: TaoMediaViewerTarget -> target = next } }
    // A new account starts with nothing open.
    LaunchedEffect(state.accountId) { target = null }
    CompositionLocalProvider(LocalTaoMediaViewer provides open) {
        Box(Modifier.fillMaxSize()) {
            // What is under the viewer is not there for TalkBack while it is open.
            Box(if (target != null) Modifier.fillMaxSize().clearAndSetSemantics { } else Modifier.fillMaxSize()) { content() }
            target?.let { shown ->
                TaoMediaViewer(shown, state, repository, onClose = { target = null },
                    onShowInChat = { target = null; onShowInChat(it) }, onReplyInThread = { target = null; onReplyInThread(it) })
            }
        }
    }
}

/**
 * The full-screen viewer of docs/client-ui.md §4.20 over black: pinch 1–5×, double tap 1× ↔ 2.5×,
 * swipe between the chat's photos and videos, swipe down to close; a tap shows or hides the bars.
 * The top bar says whose photo and when, with Copy Image, Copy Link, Show in Chat and Info under ⋮;
 * the bottom bar has Share…, Save to Gallery and Reply in Thread. A video plays in its page
 * (TaoVideoPage), and Share… and Save hand on the file it plays.
 */
@Composable
private fun TaoMediaViewer(
    target: TaoMediaViewerTarget,
    state: TaoAppState,
    repository: TaoRepository,
    onClose: () -> Unit,
    onShowInChat: (TaoMessage) -> Unit,
    onReplyInThread: (TaoMessage) -> Unit
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    BackHandler(onBack = onClose)
    // Light status and navigation bar icons over the black, as they were afterwards.
    val view = LocalView.current
    DisposableEffect(view) {
        val window = view.context.taoActivity()?.window
        val bars = window?.let { WindowCompat.getInsetsController(it, view) }
        val lightStatus = bars?.isAppearanceLightStatusBars
        val lightNavigation = bars?.isAppearanceLightNavigationBars
        bars?.isAppearanceLightStatusBars = false
        bars?.isAppearanceLightNavigationBars = false
        onDispose {
            lightStatus?.let { bars.isAppearanceLightStatusBars = it }
            lightNavigation?.let { bars.isAppearanceLightNavigationBars = it }
        }
    }
    // The pages are built once per presentation, like iOS's in `init`.
    val window by produceState<Pair<List<TaoMediaPage>, Int>?>(null, target) {
        value = when (target) {
            is TaoMediaViewerTarget.Media -> {
                val pages = taoMediaPages(repository.mediaMessages(target.item.message.contactId))
                taoMediaWindow(pages, target.item)?.let { (pages, index) -> pages.map(TaoMediaPage::of) to index }
                    ?: (listOf(TaoMediaPage.of(target.item)) to 0)
            }
            is TaoMediaViewerTarget.Inline -> listOf(TaoMediaPage.Inline(target.image, target.message)) to 0
        }
    }
    var chrome by remember { mutableStateOf(true) }
    var info by remember { mutableStateOf<String?>(null) }
    val decoded = remember { mutableStateMapOf<String, Boolean>() }
    // A video page's decrypted file, while it is there: what its Share… and Save hand on.
    val videoFiles = remember { mutableStateMapOf<String, java.io.File>() }
    val snackbar = remember { SnackbarHostState() }
    val failed = stringResource(R.string.event_file_failed)
    // What needs the photo's bytes runs off the main thread; a failure is said once, here.
    fun withFile(block: suspend () -> Unit) {
        scope.launch {
            try { block() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { snackbar.showSnackbar(failed) }
        }
    }
    // Touches stop here: the layer is hit everywhere, so nothing under it reacts. Nothing is consumed,
    // which would cancel the taps of the bars and the pages.
    Box(Modifier.fillMaxSize().background(Color.Black).pointerInput(Unit) {
        awaitPointerEventScope { while (true) awaitPointerEvent() }
    }) {
        val loaded = window
        if (loaded != null) {
            val (pages, start) = loaded
            val pager = rememberPagerState(initialPage = start) { pages.size }
            HorizontalPager(pager, Modifier.fillMaxSize(), beyondViewportPageCount = 1, key = { pages[it].key }) { index ->
                when (val page = pages[index]) {
                    is TaoMediaPage.Video -> TaoVideoPage(repository, page.item, active = pager.currentPage == index, chrome = chrome,
                        onFile = { file -> if (file == null) videoFiles.remove(page.key) else videoFiles[page.key] = file },
                        onTap = { chrome = !chrome }, onDismiss = onClose)
                    else -> TaoMediaPageView(page, taoMediaTitle(page, state), repository, onDecoded = { decoded[page.key] = it },
                        onTap = { chrome = !chrome }, onDismiss = onClose)
                }
            }
            val page = pages[pager.currentPage.coerceIn(0, pages.lastIndex)]
            val message = page.message
            val contact = message?.let { state.contacts.firstOrNull { contact -> contact.accountId == it.contactId } }
            val link = (page as? TaoMediaPage.Inline)?.image?.shareUrl
            val playing = videoFiles[page.key]
            val shown = decoded[page.key] == true || playing != null
            // Reply in Thread: a root of a chat with threads, sent already (the chat's own rule).
            val root = message?.takeIf { it.threadRootId == null && it.transportMessageId != null && contact != null && contact.kind != "system" }
            AnimatedVisibility(chrome, Modifier.align(Alignment.TopCenter), enter = fadeIn(), exit = fadeOut()) {
                var menu by remember { mutableStateOf(false) }
                Row(Modifier.fillMaxWidth().background(Color.Black.copy(alpha = 0.45f)).statusBarsPadding().padding(horizontal = 4.dp, vertical = 2.dp),
                    verticalAlignment = Alignment.CenterVertically) {
                    IconButton(onClick = onClose) { Icon(Icons.Filled.Close, contentDescription = stringResource(R.string.close), tint = Color.White) }
                    Text(taoMediaTitle(page, state), color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.Medium, maxLines = 1,
                        overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Center, modifier = Modifier.weight(1f))
                    Box {
                        IconButton(onClick = { menu = true }) { Icon(Icons.Filled.MoreVert, contentDescription = stringResource(R.string.more), tint = Color.White) }
                        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                            if (shown && playing == null) DropdownMenuItem(text = { Text(stringResource(R.string.copy_image)) }, leadingIcon = { Icon(TaoIcons.Image, null) },
                                onClick = { menu = false; withFile { taoCopyImage(context, page.file(repository)) } })
                            if (link != null) DropdownMenuItem(text = { Text(stringResource(R.string.copy_link)) }, leadingIcon = { Icon(TaoIcons.Link, null) },
                                onClick = { menu = false; taoCopy(context, "Link", link) })
                            if (message != null && contact != null) DropdownMenuItem(text = { Text(stringResource(R.string.show_in_chat)) },
                                leadingIcon = { Icon(TaoIcons.Chats, null) }, onClick = { menu = false; onShowInChat(message) })
                            DropdownMenuItem(text = { Text(stringResource(R.string.viewer_info)) }, leadingIcon = { Icon(Icons.Outlined.Info, null) },
                                onClick = { menu = false; info = taoMediaInfo(context, page) })
                        }
                    }
                }
            }
            AnimatedVisibility(chrome, Modifier.align(Alignment.BottomCenter), enter = fadeIn(), exit = fadeOut()) {
                Row(Modifier.fillMaxWidth().background(Color.Black.copy(alpha = 0.45f)).navigationBarsPadding().padding(horizontal = 8.dp, vertical = 4.dp),
                    horizontalArrangement = Arrangement.SpaceEvenly) {
                    TaoViewerBarButton(stringResource(R.string.viewer_share), stringResource(R.string.share_message), Icons.Filled.Share,
                        enabled = shown || link != null) {
                        if (playing != null) taoShareOpenFile(context, playing, (page as? TaoMediaPage.Video)?.item?.attachment?.mimeType.orEmpty())
                        else if (shown) withFile { taoShareFile(context, page.file(repository), link) }
                        else if (link != null) context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain")
                            .putExtra(Intent.EXTRA_TEXT, link), null))
                    }
                    if (taoCanSaveToGallery) TaoViewerBarButton(stringResource(R.string.viewer_save), stringResource(R.string.save_to_gallery), TaoIcons.Download,
                        enabled = shown) {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) withFile {
                            val video = (page as? TaoMediaPage.Video)?.item?.attachment
                            if (playing != null && video != null) taoSaveToGallery(context, video.filename.ifBlank { playing.name }, video.mimeType.ifBlank { "video/mp4" }) { out ->
                                playing.inputStream().use { it.copyTo(out) }
                            } else taoSaveToGallery(context, page.file(repository))
                            snackbar.showSnackbar(context.getString(R.string.event_saved_to_gallery))
                        }
                    }
                    TaoViewerBarButton(stringResource(R.string.viewer_reply), stringResource(R.string.reply_in_thread), TaoIcons.Reply,
                        enabled = root != null) { root?.let(onReplyInThread) }
                }
            }
        }
        SnackbarHost(snackbar, Modifier.align(Alignment.BottomCenter).navigationBarsPadding().padding(bottom = 88.dp))
    }
    info?.let { text ->
        AlertDialog(onDismissRequest = { info = null }, title = { Text(stringResource(R.string.viewer_info)) }, text = { Text(text) },
            confirmButton = { TextButton(onClick = { info = null }) { Text(stringResource(R.string.ok)) } })
    }
}

/** "Mom · Today 14:05" (§4.20): whose photo and when; an image no message carries goes by its file name. */
@Composable
private fun taoMediaTitle(page: TaoMediaPage, state: TaoAppState): String {
    val context = LocalContext.current
    val message = page.message ?: return page.filename
    val who = if (message.outgoing) stringResource(R.string.viewer_you)
        else state.contacts.firstOrNull { it.accountId == message.contactId }?.shownName().orEmpty()
    val time = "${TaoTime.separator(context, TaoTime.day(message.sentAt))} ${TaoTime.clock(message.sentAt)}"
    return if (who.isEmpty()) time else "$who · $time"
}

/** "photo.jpg · 1.2 MB · JPEG", "clip.mp4 · 7 MB · MP4 · 0:12": the Info line (§4.20). */
private fun taoMediaInfo(context: android.content.Context, page: TaoMediaPage): String {
    val (size, mimeType) = when (page) {
        is TaoMediaPage.Photo -> page.item.attachment.sizeBytes to page.item.attachment.mimeType
        is TaoMediaPage.Video -> page.item.attachment.sizeBytes to page.item.attachment.mimeType
        is TaoMediaPage.Inline -> TaoInlineImages.loaded(page.image.source).let { it?.bytes?.size?.toLong() to (it?.mimeType ?: page.image.mimeType) }
    }
    val type = taoMediaTypeLabel(mimeType?.let { MimeTypeMap.getSingleton().getExtensionFromMimeType(it) }, page.filename)
        ?: context.getString(if (page is TaoMediaPage.Video) R.string.preview_video else R.string.viewer_type_image)
    val length = (page as? TaoMediaPage.Video)?.item?.attachment?.durationMs?.let(::taoDurationText)
    return listOfNotNull(page.filename, size?.let { Formatter.formatShortFileSize(context, it) }, type, length).joinToString(" · ")
}

/** A short word under its glyph; TalkBack reads the full name of the action. */
@Composable
private fun TaoViewerBarButton(title: String, description: String, icon: ImageVector, enabled: Boolean, onClick: () -> Unit) {
    val tint = if (enabled) Color.White else Color.White.copy(alpha = 0.35f)
    Column(Modifier.widthIn(min = 72.dp).heightIn(min = 48.dp).clip(RoundedCornerShape(10.dp)).clickable(enabled = enabled, onClick = onClick)
        .clearAndSetSemantics { contentDescription = description }.padding(horizontal = 8.dp, vertical = 4.dp),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
        Icon(icon, contentDescription = null, tint = tint, modifier = Modifier.size(22.dp))
        Text(title, color = tint, fontSize = 12.sp)
    }
}

/** A page's zoom: how far in, and how far the photo moved; within the page's own bounds. */
@Stable
private class TaoZoom {
    var scale by mutableFloatStateOf(1f)
    var offset by mutableStateOf(Offset.Zero)
    var size = IntSize.Zero
    val zoomed: Boolean get() = scale > 1.01f
}

/**
 * One photo (§4.20): fitted to the page, fetched and decoded when the page comes near. A pinch
 * zooms around the fingers, a one-finger drag pans while zoomed — sideways at an edge it is the
 * pager's again — and, unzoomed, a drag down closes the viewer; any other drag pages.
 */
@Composable
private fun TaoMediaPageView(page: TaoMediaPage, title: String, repository: TaoRepository, onDecoded: (Boolean) -> Unit, onTap: () -> Unit, onDismiss: () -> Unit) {
    val scope = rememberCoroutineScope()
    var image by remember(page.key) { mutableStateOf<ImageBitmap?>(null) }
    var failed by remember(page.key) { mutableStateOf(false) }
    LaunchedEffect(page.key) {
        image = try { page.decode(repository) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { null }
        failed = image == null
        onDecoded(image != null)
    }
    val zoom = remember(page.key) { TaoZoom() }
    var drop by remember(page.key) { mutableFloatStateOf(0f) }
    Box(
        Modifier.fillMaxSize().onSizeChanged { zoom.size = it }
            .pointerInput(page.key) {
                detectTapGestures(onTap = { onTap() }, onDoubleTap = { tap ->
                    val (scale, offset) = taoDoubleTapZoom(zoom.size, zoom.scale, tap)
                    val fromScale = zoom.scale
                    val fromOffset = zoom.offset
                    scope.launch {
                        animate(0f, 1f, animationSpec = tween(220)) { value, _ ->
                            zoom.scale = lerp(fromScale, scale, value)
                            zoom.offset = lerp(fromOffset, offset, value)
                        }
                    }
                })
            }
            .pointerInput(page.key) {
                val closeDistance = 90.dp.toPx()
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false)
                    var travel = Offset.Zero
                    var closing = false
                    var paging = false
                    while (true) {
                        val event = awaitPointerEvent()
                        val fingers = event.changes.count { it.pressed }
                        if (fingers == 0) break
                        if (fingers > 1 || zoom.zoomed) {
                            val previous = event.calculateCentroid(useCurrent = false)
                            val centroid = event.calculateCentroid(useCurrent = true)
                            if (previous == Offset.Unspecified || centroid == Offset.Unspecified) continue
                            val before = zoom.offset
                            val next = (zoom.scale * event.calculateZoom()).coerceIn(1f, TAO_MAX_SCALE)
                            zoom.offset = taoPinchOffset(zoom.size, zoom.scale, zoom.offset, previous, centroid, next)
                            zoom.scale = next
                            // A one-finger pan that can move the photo no further sideways is left to the pager.
                            val pan = centroid - previous
                            val atEdge = fingers == 1 && zoom.offset.x == before.x && abs(pan.x) > abs(pan.y)
                            if (!atEdge) event.changes.forEach { if (it.positionChanged()) it.consume() }
                            continue
                        }
                        if (paging) continue
                        travel += event.calculatePan()
                        if (!closing) {
                            if (travel.getDistance() < viewConfiguration.touchSlop) continue
                            if (travel.y > abs(travel.x)) closing = true else { paging = true; continue }
                        }
                        drop = travel.y.coerceAtLeast(0f)
                        event.changes.forEach { it.consume() }
                    }
                    if (closing) {
                        if (drop > closeDistance) onDismiss()
                        else { val from = drop; scope.launch { animate(from, 0f) { value, _ -> drop = value } } }
                    }
                }
            },
        contentAlignment = Alignment.Center
    ) {
        val bitmap = image
        when {
            bitmap != null -> Image(bitmap, contentDescription = "$title, ${page.filename}", contentScale = ContentScale.Fit,
                modifier = Modifier.fillMaxSize().graphicsLayer {
                    scaleX = zoom.scale; scaleY = zoom.scale
                    translationX = zoom.offset.x; translationY = zoom.offset.y + drop
                })
            failed -> Column(Modifier.semantics(mergeDescendants = true) {}, horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Icon(TaoIcons.Image, contentDescription = null, tint = Color.White.copy(alpha = 0.7f), modifier = Modifier.size(44.dp))
                Text(stringResource(R.string.image_unavailable), color = Color.White.copy(alpha = 0.85f), fontSize = 17.sp)
            }
            else -> CircularProgressIndicator(Modifier.size(28.dp), color = Color.White, strokeWidth = 2.dp)
        }
    }
}
