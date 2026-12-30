package team.oranges.tao

import android.net.Uri
import android.view.ViewGroup
import androidx.compose.animation.core.animate
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.File

/** The dark tile a video without a poster is drawn on, in both appearances. */
private val TaoVideoTile = Color(0xFF1C1C1E)

/**
 * A video's aspect ratio in a bubble (docs/protocol.md "Video attachments"): its displayed size,
 * else its poster's, else 16:9 — kept between 2:5 and 5:2, so no bubble is a sliver.
 */
internal fun taoVideoAspect(width: Int?, height: Int?, posterWidth: Int? = null, posterHeight: Int? = null): Float {
    val ratio = when {
        width != null && height != null && width > 0 && height > 0 -> width.toFloat() / height
        posterWidth != null && posterHeight != null && posterWidth > 0 && posterHeight > 0 -> posterWidth.toFloat() / posterHeight
        else -> 16f / 9f
    }
    return ratio.coerceIn(0.4f, 2.5f)
}

/** A video's poster, decoded off the main thread from the bytes inside the message; null while it decodes or when there is none. */
@Composable
private fun rememberTaoPoster(attachment: TaoAttachment, maxSide: Int): ImageBitmap? {
    val poster by produceState<ImageBitmap?>(null, attachment.poster?.data, maxSide) {
        value = attachment.poster?.let { poster ->
            try { taoDecodePreview(TaoBlobCrypto.decode(poster.data), maxSide) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { null }
        }
    }
    return poster
}

/** The play mark over a poster: a white triangle in a dark circle of `size`. */
@Composable
private fun TaoPlayMark(size: Dp, modifier: Modifier = Modifier) {
    Box(modifier.size(size).clip(CircleShape).background(Color.Black.copy(alpha = 0.45f)), contentAlignment = Alignment.Center) {
        Icon(TaoIcons.Play, contentDescription = null, tint = Color.White, modifier = Modifier.size(size * 0.58f))
    }
}

/** A video's length in a dark capsule, bottom left of its poster. */
@Composable
private fun BoxScope.TaoVideoLength(durationMs: Long?, small: Boolean = false) {
    durationMs?.let {
        Text(taoDurationText(it), color = Color.White, fontSize = if (small) 11.sp else 12.sp, fontWeight = FontWeight.Medium,
            modifier = Modifier.align(Alignment.BottomStart).padding(if (small) 4.dp else 6.dp).clip(RoundedCornerShape(6.dp))
                .background(Color.Black.copy(alpha = 0.5f)).padding(horizontal = 5.dp, vertical = 1.dp))
    }
}

/** What TalkBack says of a video: "Play video, 0:12". */
@Composable
private fun taoVideoLabel(attachment: TaoAttachment): String =
    attachment.durationMs?.let { stringResource(R.string.video_play, taoDurationText(it)) } ?: stringResource(R.string.video_play_untimed)

/**
 * A video in a bubble (docs/protocol.md "Video attachments"): its poster at the video's own aspect
 * — a dark 16:9 tile without one — with the play mark and its length. Its file downloads as soon as
 * the bubble is drawn (docs/client.md "Attachments"), the play mark turning into the download's ring
 * meanwhile, so a tap plays it at once in the media viewer (with the system where none is
 * installed), joining the download if it still runs. A failed fetch leaves the play mark, and
 * playing tries again. A long press is the message's menu.
 */
@Composable
internal fun TaoVideoAttachment(repository: TaoRepository, item: TaoSharedItem, width: Dp, onLongPress: () -> Unit) {
    val attachment = item.attachment
    val poster = rememberTaoPoster(attachment, maxSide = 640)
    TaoVideoPoster(repository, item, poster, markSize = 48.dp, small = false, onLongPress = onLongPress,
        modifier = Modifier.widthIn(max = width).heightIn(max = 360.dp)
            .aspectRatio(taoVideoAspect(attachment.width, attachment.height, poster?.width, poster?.height))
            .clip(RoundedCornerShape(12.dp)))
}

/**
 * A video as one tile of a message's album (TaoAlbum): its poster cropped to `modifier`'s square,
 * the play mark and its length, and the same download as [TaoVideoAttachment] once it is drawn.
 * `small`: a tile of a row of three, whose mark and length are smaller.
 */
@Composable
internal fun TaoVideoAlbumTile(repository: TaoRepository, item: TaoSharedItem, small: Boolean, modifier: Modifier, onLongPress: () -> Unit) {
    val poster = rememberTaoPoster(item.attachment, maxSide = 640)
    TaoVideoPoster(repository, item, poster, markSize = if (small) 34.dp else 42.dp, small = small, onLongPress = onLongPress, modifier = modifier)
}

/**
 * What a bubble draws of a video, whatever its frame: the poster, the play mark — the download's
 * ring while its file comes — and the length; a tap plays it in the media viewer (with the system
 * where none is installed), a long press is the message's menu.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TaoVideoPoster(repository: TaoRepository, item: TaoSharedItem, poster: ImageBitmap?, markSize: Dp, small: Boolean,
                           onLongPress: () -> Unit, modifier: Modifier) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val viewer = LocalTaoMediaViewer.current
    val attachment = item.attachment
    val label = taoVideoLabel(attachment)
    var download by remember(item.key) { mutableStateOf<Float?>(null) }
    LaunchedEffect(item.key) {
        if (attachment.blob == null || repository.isAttachmentCached(attachment)) return@LaunchedEffect
        download = 0f
        try { repository.prefetchAttachment(attachment) { done, total -> download = if (total > 0) done.toFloat() / total else 0f } }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { }
        finally { download = null }
    }
    Box(
        modifier.background(TaoVideoTile)
            .combinedClickable(onClickLabel = label, onLongClick = onLongPress) {
                if (viewer != null) viewer(TaoMediaViewerTarget.Media(item))
                else scope.launch { try { taoOpenAttachment(context, repository, item.message, attachment) } catch (_: Exception) { } }
            }
            .semantics { contentDescription = label },
        contentAlignment = Alignment.Center
    ) {
        poster?.let { Image(it, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize()) }
        val loading = download
        if (loading == null) TaoPlayMark(markSize)
        else Box(Modifier.size(markSize).clip(CircleShape).background(Color.Black.copy(alpha = 0.45f)), contentAlignment = Alignment.Center) {
            val ring = markSize * 0.7f
            if (loading > 0f) CircularProgressIndicator(progress = { loading }, modifier = Modifier.size(ring), color = Color.White, strokeWidth = 3.dp)
            else CircularProgressIndicator(Modifier.size(ring), color = Color.White, strokeWidth = 3.dp)
        }
        TaoVideoLength(attachment.durationMs, small = small)
    }
}

/** A video in Contact Info's grid: its poster, square, with a small play mark and its length; never downloaded for it. */
@Composable
internal fun TaoSharedVideoTile(item: TaoSharedItem, modifier: Modifier, onOpen: () -> Unit) {
    val attachment = item.attachment
    val poster = rememberTaoPoster(attachment, maxSide = 384)
    val label = taoVideoLabel(attachment)
    Box(modifier.aspectRatio(1f).clip(RoundedCornerShape(8.dp)).background(TaoVideoTile).clickable(onClick = onOpen)
        .semantics { contentDescription = label }, contentAlignment = Alignment.Center) {
        poster?.let { Image(it, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize()) }
        TaoPlayMark(28.dp)
        TaoVideoLength(attachment.durationMs, small = true)
    }
}

/**
 * One video of the media viewer (docs/protocol.md "Video attachments"): its poster while its file
 * is fetched and decrypted — with how far that got — then the video with sound, fitted to the page.
 * It loads and plays only while it is the page on screen, and pauses when the app leaves the front.
 * A tap shows or hides the bars and the controls (play, pause, the position); a drag down closes
 * the viewer. `onFile` hears the decrypted file, for Share… and Save, and null when it is gone.
 */
@androidx.annotation.OptIn(UnstableApi::class)
@Composable
internal fun TaoVideoPage(
    repository: TaoRepository,
    item: TaoSharedItem,
    active: Boolean,
    chrome: Boolean,
    onFile: (File?) -> Unit,
    onTap: () -> Unit,
    onDismiss: () -> Unit
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val attachment = item.attachment
    val poster = rememberTaoPoster(attachment, maxSide = 1280)
    val currentOnFile by rememberUpdatedState(onFile)
    var file by remember(item.key) { mutableStateOf<File?>(null) }
    var progress by remember(item.key) { mutableStateOf<Float?>(null) }
    var failed by remember(item.key) { mutableStateOf(false) }
    LaunchedEffect(item.key, active) {
        if (!active || file != null || failed) return@LaunchedEffect
        progress = 0f
        try {
            file = taoAttachmentPlayFile(repository, context, item.message, attachment) { done, total ->
                progress = if (total > 0) done.toFloat() / total else null
            }.also(TaoLocalCaches::hold)
            currentOnFile(file)
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { failed = true }
        finally { progress = null }
    }
    // The plaintext lives only while its page does.
    DisposableEffect(item.key) {
        onDispose {
            file?.let(TaoLocalCaches::release)
            currentOnFile(null)
        }
    }
    val player = remember(file) {
        file?.let { ready ->
            ExoPlayer.Builder(context).build().apply {
                setAudioAttributes(AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_MOVIE).build(), true)
                setHandleAudioBecomingNoisy(true)
                setMediaItem(MediaItem.fromUri(Uri.fromFile(ready)))
                prepare()
                playWhenReady = true
            }
        }
    }
    var playing by remember(player) { mutableStateOf(false) }
    var unplayable by remember(player) { mutableStateOf(false) }
    var position by remember(player) { mutableLongStateOf(0L) }
    var duration by remember(player) { mutableLongStateOf(attachment.durationMs ?: 0L) }
    var seeking by remember(player) { mutableStateOf<Float?>(null) }
    DisposableEffect(player) {
        val listener = object : Player.Listener {
            override fun onIsPlayingChanged(isPlaying: Boolean) { playing = isPlaying }
            override fun onPlaybackStateChanged(state: Int) {
                player?.duration?.takeIf { it != C.TIME_UNSET && it > 0 }?.let { duration = it }
                player?.currentPosition?.let { position = it }
            }
            override fun onPlayerError(error: PlaybackException) { unplayable = true }
        }
        player?.addListener(listener)
        onDispose { player?.removeListener(listener); player?.release() }
    }
    LaunchedEffect(player, active) { if (!active) player?.pause() }
    LifecycleResumeEffect(player) { onPauseOrDispose { player?.pause() } }
    LaunchedEffect(player, playing) {
        val shown = player ?: return@LaunchedEffect
        do {
            position = shown.currentPosition
            delay(200)
        } while (playing)
    }
    var drop by remember(item.key) { mutableFloatStateOf(0f) }
    Box(Modifier.fillMaxSize()) {
        Box(Modifier.fillMaxSize().graphicsLayer { translationY = drop }, contentAlignment = Alignment.Center) {
            poster?.let { Image(it, contentDescription = null, contentScale = ContentScale.Fit, modifier = Modifier.fillMaxSize()) }
            if (player != null && !unplayable) AndroidView(
                factory = { viewContext ->
                    PlayerView(viewContext).apply {
                        layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
                        useController = false
                        resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
                        // The poster shows through until the first frame is drawn.
                        setShutterBackgroundColor(android.graphics.Color.TRANSPARENT)
                        this.player = player
                    }
                },
                update = { view -> view.keepScreenOn = playing },
                onRelease = { view -> view.player = null },
                modifier = Modifier.fillMaxSize()
            )
        }
        // Touches over the picture: a tap is the bars', a drag down closes; sideways ones are the pager's.
        Box(Modifier.fillMaxSize()
            .pointerInput(item.key) { detectTapGestures(onTap = { onTap() }) }
            .pointerInput(item.key) {
                val closeDistance = 90.dp.toPx()
                detectVerticalDragGestures(
                    onDragEnd = {
                        if (drop > closeDistance) onDismiss()
                        else { val from = drop; scope.launch { animate(from, 0f) { value, _ -> drop = value } } }
                    },
                    onDragCancel = { drop = 0f },
                    onVerticalDrag = { change, amount -> drop = (drop + amount).coerceAtLeast(0f); change.consume() }
                )
            })
        val loading = progress
        when {
            failed || unplayable -> Column(Modifier.align(Alignment.Center).clip(RoundedCornerShape(14.dp)).background(Color.Black.copy(alpha = 0.6f))
                .padding(16.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Icon(TaoIcons.Movie, contentDescription = null, tint = Color.White.copy(alpha = 0.7f), modifier = Modifier.size(40.dp))
                Text(stringResource(R.string.video_unavailable), color = Color.White, fontSize = 16.sp)
                if (unplayable) TextButton(onClick = {
                    scope.launch { try { taoOpenAttachment(context, repository, item.message, attachment) } catch (_: Exception) { } }
                }) { Text(stringResource(R.string.video_open_elsewhere), color = Color.White) }
            }
            player == null -> Column(Modifier.align(Alignment.Center), horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp)) {
                if (loading != null && loading > 0f) CircularProgressIndicator(progress = { loading }, modifier = Modifier.size(44.dp), color = Color.White, strokeWidth = 3.dp)
                else CircularProgressIndicator(Modifier.size(44.dp), color = Color.White, strokeWidth = 3.dp)
                if (loading != null) Text(stringResource(R.string.video_loading, (loading * 100).toInt()), color = Color.White.copy(alpha = 0.85f), fontSize = 14.sp)
            }
            chrome -> {
                val label = stringResource(if (playing) R.string.video_pause else R.string.video_resume)
                Box(Modifier.align(Alignment.Center).size(64.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.45f))
                    .clickable(onClickLabel = label) {
                        if (playing) player.pause()
                        else { if (player.playbackState == Player.STATE_ENDED) player.seekTo(0); player.play() }
                    }.semantics { contentDescription = label }, contentAlignment = Alignment.Center) {
                    Icon(if (playing) TaoIcons.Pause else TaoIcons.Play, contentDescription = null, tint = Color.White, modifier = Modifier.size(36.dp))
                }
                val positionLabel = stringResource(R.string.video_position)
                // Above the viewer's bottom bar, which the controls come and go with.
                Row(Modifier.align(Alignment.BottomCenter).fillMaxWidth().navigationBarsPadding().padding(start = 16.dp, end = 16.dp, bottom = 72.dp),
                    verticalAlignment = Alignment.CenterVertically) {
                    val shownPosition = seeking?.toLong() ?: position
                    Text(taoDurationText(shownPosition), color = Color.White, fontSize = 12.sp)
                    Slider(value = shownPosition.coerceIn(0L, maxOf(duration, 1L)).toFloat(), valueRange = 0f..maxOf(duration, 1L).toFloat(),
                        onValueChange = { seeking = it }, onValueChangeFinished = { seeking?.let { player.seekTo(it.toLong()); position = it.toLong() }; seeking = null },
                        colors = SliderDefaults.colors(thumbColor = Color.White, activeTrackColor = Color.White, inactiveTrackColor = Color.White.copy(alpha = 0.35f)),
                        modifier = Modifier.weight(1f).padding(horizontal = 10.dp).semantics { contentDescription = positionLabel })
                    Text(taoDurationText(duration), color = Color.White, fontSize = 12.sp)
                }
            }
        }
    }
}
