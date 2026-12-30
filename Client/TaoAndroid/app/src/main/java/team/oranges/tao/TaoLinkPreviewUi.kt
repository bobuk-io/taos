package team.oranges.tao

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.onLongClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/*
 * The link preview card, the composer's strip, where links open and the two switches of Settings ›
 * Chats (docs/client-ui.md §4.9.1); the player itself is TaoYouTubePlayer.kt.
 */

/**
 * The link a bubble shows a card for, or null (docs/client.md "Link previews"): in a direct chat or
 * Saved Messages only, unless its sender asked for none. A stream waits until it is whole: half a
 * link is another link.
 */
internal fun taoPreviewedLink(message: TaoMessage, text: String): String? =
    if (message.noLinkPreview || message.streaming || message.location != null || taoIsSharedChat(message.contactId)) null else TaoLinkCandidate.first(text)

/** A video the player was asked for: its link, what is known of it, and where it is now. */
internal data class TaoPlayingVideo(val url: String, val link: TaoYouTubeLink, val title: String? = null, val author: String? = null, val position: Int? = link.start)

/**
 * Where links open: a YouTube one in the app's player while the account's switch is on (in every
 * chat, docs/client.md "Link previews", "The player"), any other `http(s)` one in the browser, over
 * the app in a custom tab where the browser has them.
 */
internal class TaoLinkOpener(private val context: Context, private val system: UriHandler, private val previews: TaoLinkPreviews?,
                             private val hasPlayer: () -> Boolean = ::taoHasYouTubePlayer) : UriHandler {
    var youtubeInApp: Boolean by mutableStateOf(true)
    /** The account's Link Previews switch: whether a tapped remote image is fetched here or opened in the browser. */
    var linkPreviews: Boolean by mutableStateOf(false)
    var playing: TaoPlayingVideo? by mutableStateOf(null)

    /** Whether the menu offers Watch in TaoS for `url`. */
    fun canWatch(url: String): Boolean = watchable(url) != null

    private fun watchable(url: String): TaoYouTubeLink? = if (youtubeInApp) TaoYouTubeLink.parse(url)?.takeIf { hasPlayer() } else null

    override fun openUri(uri: String) {
        val video = watchable(uri) ?: return openOutside(uri)
        val preview = previews?.get(uri)
        playing = TaoPlayingVideo(uri, video, preview?.title, preview?.author)
    }

    fun openOutside(uri: String) {
        // `mailto:` and our own `taos://` go as before: the system asks the mail app, or this one's link handling.
        if (!taoIsWebLink(uri)) return system.openUri(uri)
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(uri)).addCategory(Intent.CATEGORY_BROWSABLE)
            // What makes a browser open it as a custom tab; the YouTube app and others ignore it.
            .putExtras(Bundle().apply { putBinder("android.support.customtabs.extra.SESSION", null) })
        try { context.startActivity(intent) } catch (error: ActivityNotFoundException) { throw IllegalArgumentException("Can't open $uri.", error) }
    }

    /** A remote markdown image the person tapped, by the previews' rules; null when it was refused. */
    suspend fun image(url: String): TaoLinkPicture? = previews?.image(url)
}

/** Null outside [TaoLinkHost] (a preview, a test of one view): links go to the system then. */
internal val LocalTaoLinks = staticCompositionLocalOf<TaoLinkOpener?> { null }

private val playingSaver = listSaver<TaoPlayingVideo?, Any?>(
    save = { video -> if (video == null) emptyList() else listOf(video.url, video.title, video.author, video.position) },
    restore = { saved ->
        val url = saved.getOrNull(0) as String?
        url?.let(TaoYouTubeLink::parse)?.let { TaoPlayingVideo(url, it, saved[1] as String?, saved[2] as String?, saved[3] as Int?) }
    }
)

/** The app's root for links: every link under it opens by [TaoLinkOpener], and the player shows over it. */
@Composable
internal fun TaoLinkHost(state: TaoAppState, repository: TaoRepository, content: @Composable () -> Unit) {
    val context = LocalContext.current
    val system = LocalUriHandler.current
    val opener = remember(context, system, repository) { TaoLinkOpener(context, system, repository.linkPreviews) }
    opener.youtubeInApp = state.youtubeInApp
    opener.linkPreviews = state.linkPreviews
    // A turn of the phone makes the activity anew: the video goes on from where it was.
    var kept by rememberSaveable(stateSaver = playingSaver) { mutableStateOf(null) }
    LaunchedEffect(opener) { kept?.let { opener.playing = it } }
    CompositionLocalProvider(LocalTaoLinks provides opener, LocalUriHandler provides opener) { content() }
    opener.playing?.let { video ->
        LaunchedEffect(video) { kept = video }
        TaoYouTubePlayer(video, opener, onPosition = { kept = video.copy(position = it) }) { opener.playing = null; kept = null }
    }
}

/** A preview's picture, decoded off the main thread; null until it is and for one that is no picture. */
@Composable
private fun rememberPreviewPicture(preview: TaoLinkPreview?): ImageBitmap? {
    val picture by produceState<ImageBitmap?>(null, preview) {
        value = preview?.image?.let { bytes -> withContext(Dispatchers.Default) { taoDecodePreview(bytes) } }
    }
    return picture
}

/**
 * The card under a message's text and footer (docs/client-ui.md §4.9.1); nothing until the preview
 * is here and has something to show. It is made only while this is on screen.
 */
@Composable
internal fun TaoLinkPreviewCard(url: String, repository: TaoRepository, outgoing: Boolean, maxWidth: Dp, onLongPress: () -> Unit) {
    val previews = repository.linkPreviews
    LaunchedEffect(url, previews.enabled) { previews.load(url) }
    if (!previews.enabled) return
    val preview = previews.get(url)?.takeIf(TaoLinkPreview::isShowable) ?: return
    TaoLinkPreviewCardContent(preview, outgoing, minOf(maxWidth, 320.dp), onLongPress)
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun TaoLinkPreviewCardContent(preview: TaoLinkPreview, outgoing: Boolean, width: Dp, onLongPress: () -> Unit) {
    val links = LocalTaoLinks.current
    val uris = LocalUriHandler.current
    fun outside() { try { links?.openOutside(preview.url) ?: uris.openUri(preview.url) } catch (_: Exception) { } }
    fun play() { try { uris.openUri(preview.url) } catch (_: Exception) { } }
    val picture = rememberPreviewPicture(preview)
    val textColor = if (outgoing) TaoTheme.colors.outgoingText else TaoTheme.colors.incomingText
    val sized = if (preview.title == null && preview.image == null) Modifier.widthIn(min = 216.dp, max = width) else Modifier.width(width)
    val domain = if (!preview.isYouTube) preview.host else preview.author?.let { "YouTube · $it" } ?: "YouTube"
    val spoken = when {
        preview.isYouTube -> stringResource(R.string.youtube_a11y, if (preview.youtubeUnavailable) stringResource(R.string.youtube_unavailable) else preview.title ?: domain)
        preview.title != null -> stringResource(R.string.link_preview_a11y, preview.title, preview.host)
        else -> preview.host
    }
    val tap = if (preview.isYouTube && !preview.youtubeUnavailable) ::play else ::outside
    Row(
        sized.height(IntrinsicSize.Min)
            .combinedClickable(onLongClick = onLongPress, onClick = ::outside)
            // One element for TalkBack, whose tap is what the card is for: the video plays, the page opens.
            .clearAndSetSemantics {
                contentDescription = spoken
                role = Role.Button
                onClick { tap(); true }
                onLongClick { onLongPress(); true }
            },
        horizontalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Box(Modifier.width(3.dp).fillMaxHeight().clip(RoundedCornerShape(1.5.dp))
            .background(if (outgoing) Color.White.copy(alpha = 0.6f) else TaoTheme.colors.accentText))
        Column(Modifier.weight(1f, fill = preview.title != null || preview.image != null), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            if (preview.isYouTube) {
                if (!preview.youtubeUnavailable) TaoYouTubePoster(picture, TaoYouTubeLink.parse(preview.url)?.startLabel,
                    Modifier.combinedClickable(onLongClick = onLongPress, onClick = ::play))
            } else if (preview.isWideImage && picture != null) {
                Image(picture, contentDescription = null, contentScale = ContentScale.Crop,
                    modifier = Modifier.fillMaxWidth().heightIn(max = 180.dp).aspectRatio(picture.width.toFloat() / picture.height, matchHeightConstraintsFirst = false)
                        .clip(RoundedCornerShape(8.dp)))
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Column(Modifier.weight(1f, fill = preview.title != null || preview.image != null), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    // The link's own host, never what the page calls itself (docs/client.md "What is shown").
                    Text(domain, fontSize = 12.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis,
                        color = if (outgoing) TaoTheme.colors.outgoingText else TaoTheme.colors.accentText)
                    val title = if (preview.youtubeUnavailable) stringResource(R.string.youtube_unavailable) else preview.title
                    if (title != null) Text(title, fontSize = 15.sp, lineHeight = 19.sp, fontWeight = FontWeight.SemiBold, color = textColor,
                        maxLines = 2, overflow = TextOverflow.Ellipsis)
                    preview.description?.let {
                        Text(it, fontSize = 13.sp, lineHeight = 17.sp, color = textColor.copy(alpha = 0.75f), maxLines = 3, overflow = TextOverflow.Ellipsis)
                    }
                }
                if (!preview.isYouTube && !preview.isWideImage && picture != null) Image(picture, contentDescription = null, contentScale = ContentScale.Crop,
                    modifier = Modifier.size(56.dp).clip(RoundedCornerShape(8.dp)))
            }
        }
    }
}

/** The video's still, 16:9, with ▶ in its middle and the link's start time in its corner. */
@Composable
private fun TaoYouTubePoster(picture: ImageBitmap?, start: String?, modifier: Modifier) {
    val overlay = Color.Black.copy(alpha = 0.55f)
    Box(Modifier.fillMaxWidth().aspectRatio(16f / 9f).clip(RoundedCornerShape(8.dp)).background(Color(0xFF1F1F1F)).then(modifier), contentAlignment = Alignment.Center) {
        if (picture != null) Image(picture, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
        Box(Modifier.size(46.dp).clip(CircleShape).background(overlay), contentAlignment = Alignment.Center) {
            Icon(TaoIcons.Play, contentDescription = null, tint = Color.White, modifier = Modifier.size(28.dp))
        }
        if (start != null) Text(start, color = Color.White, fontSize = 11.sp, fontWeight = FontWeight.SemiBold,
            modifier = Modifier.align(Alignment.BottomStart).padding(6.dp).clip(CircleShape).background(overlay).padding(horizontal = 6.dp, vertical = 2.dp))
    }
}

/**
 * Above the field (docs/client-ui.md §4.10 ⑧): the draft's first link, half a second after it stands
 * still, with ✕ for "this message without a preview". Nothing in groups, We or with previews off.
 */
@Composable
internal fun TaoComposerLinkPreview(draft: String, composer: TaoComposerKey, previews: TaoLinkPreviews) {
    val url = remember(draft) { TaoLinkCandidate.first(draft) }
    if (url == null || !previews.enabled || taoIsSharedChat(composer.contactId) || previews.isRemoved(composer, url)) return
    var settled by remember(url) { mutableStateOf(previews.get(url) != null) }
    LaunchedEffect(url) {
        if (!settled) delay(500)
        settled = true
        previews.load(url)
    }
    if (settled) TaoComposerLinkPreviewStrip(url, previews.get(url)) { previews.remove(composer, url) }
}

@Composable
internal fun TaoComposerLinkPreviewStrip(url: String, preview: TaoLinkPreview?, onRemove: () -> Unit) {
    val colors = TaoTheme.colors
    val picture = rememberPreviewPicture(preview)
    Row(Modifier.fillMaxWidth().padding(start = 8.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.size(36.dp).clip(RoundedCornerShape(6.dp)), contentAlignment = Alignment.Center) {
            if (picture != null) Image(picture, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
            else Icon(TaoIcons.Link, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(20.dp))
        }
        Column(Modifier.weight(1f).padding(horizontal = 10.dp)) {
            Text(TaoLinkCandidate.displayHost(url), color = colors.accentText, fontWeight = FontWeight.SemiBold, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            when {
                preview == null -> CircularProgressIndicator(Modifier.padding(top = 2.dp).size(12.dp), strokeWidth = 1.5.dp, color = colors.incomingSecondary)
                preview.title != null -> Text(preview.title, color = colors.incomingSecondary, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        IconButton(onClick = onRemove) { Icon(Icons.Filled.Close, contentDescription = stringResource(R.string.link_preview_remove)) }
    }
}

/** Settings › Chats: the account's two switches, each with what it does (docs/client-ui.md §4.16.1). */
@Composable
internal fun TaoLinkPreviewSettings(state: TaoAppState, onChange: (key: String, on: Boolean) -> Unit) {
    val enabled = state.accountId != null
    TaoAccountSwitch(R.string.settings_link_previews, R.string.settings_link_previews_footer, state.linkPreviews, enabled) { onChange(TaoAccountSettings.LINK_PREVIEWS, it) }
    TaoAccountSwitch(R.string.settings_youtube_in_app, R.string.settings_youtube_in_app_footer, state.youtubeInApp, enabled) { onChange(TaoAccountSettings.YOUTUBE_IN_APP, it) }
}

@Composable
private fun TaoAccountSwitch(title: Int, footer: Int, checked: Boolean, enabled: Boolean, onChange: (Boolean) -> Unit) {
    val colors = TaoTheme.colors
    Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).toggleable(value = checked, enabled = enabled, role = Role.Switch, onValueChange = onChange),
        verticalAlignment = Alignment.CenterVertically) {
        Text(stringResource(title), fontSize = 16.sp, color = colors.incomingText, modifier = Modifier.weight(1f))
        Switch(checked = checked, enabled = enabled, onCheckedChange = null, colors = SwitchDefaults.colors(checkedTrackColor = colors.accentFill))
    }
    Text(stringResource(footer), fontSize = 13.sp, color = colors.incomingSecondary)
}
