package team.oranges.tao

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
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
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/** The corner radius of media in a bubble: a lone photo's or video's, and an album's outer corners. */
internal val TaoMediaCorner = 12.dp

/** The gap between an album's tiles, across and down. */
private val TaoAlbumGap = 2.dp

/**
 * How an album of `count` tiles splits into rows, top to bottom (the same rule on every client):
 * ceil(count / 3) rows of two or three tiles, the rows of two first and the rows of three last, so
 * no row holds one — 4 is [2, 2], 5 is [2, 3], 7 is [2, 2, 3], 10 is [2, 2, 3, 3]. A single tile
 * is not an album: it is one row of one.
 */
internal fun taoAlbumRows(count: Int): List<Int> {
    if (count <= 0) return emptyList()
    if (count == 1) return listOf(1)
    val rows = (count + 2) / 3
    val threes = count - 2 * rows
    return List(rows - threes) { 2 } + List(threes) { 3 }
}

/**
 * The attachments of a message its album draws, by index in wire order: its photos and the videos
 * it can play. Files and voice notes are listed below the album as they always are. Fewer than two
 * make no album: a lone photo or video keeps its own bubble view.
 */
internal fun taoAlbumIndices(attachments: List<TaoAttachment>): List<Int> =
    attachments.indices.filter { taoIsMedia(attachments[it]) }.takeIf { it.size >= 2 }.orEmpty()

/**
 * A message's photos and videos as one album: rows of [taoAlbumRows], the
 * tiles of a row sharing `width` equally, square, cropped to fill, [TaoAlbumGap] apart, the
 * grid's outer corners rounded like a lone photo's. Each tile loads as a lone one would; a tap
 * opens the media viewer on it, which pages through the chat's photos and videos — this
 * message's among them; a long press is the message's menu.
 */
@Composable
internal fun TaoAlbum(repository: TaoRepository, message: TaoMessage, indices: List<Int>, width: Dp, onLongPress: () -> Unit) {
    val rows = remember(indices.size) { taoAlbumRows(indices.size) }
    Column(Modifier.width(width).clip(RoundedCornerShape(TaoMediaCorner)), verticalArrangement = Arrangement.spacedBy(TaoAlbumGap)) {
        var start = 0
        for (count in rows) {
            val row = indices.subList(start, start + count)
            start += count
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(TaoAlbumGap)) {
                for (index in row) {
                    val item = TaoSharedItem(message, index)
                    val tile = Modifier.weight(1f).aspectRatio(1f)
                    if (taoIsPlayableVideo(item.attachment)) TaoVideoAlbumTile(repository, item, small = count >= 3, modifier = tile, onLongPress = onLongPress)
                    else TaoAlbumPhotoTile(repository, item, tile, onLongPress)
                }
            }
        }
    }
}

/** One photo of an album: fetched when its bubble is drawn, decoded small and cropped to its square. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TaoAlbumPhotoTile(repository: TaoRepository, item: TaoSharedItem, modifier: Modifier, onLongPress: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val viewer = LocalTaoMediaViewer.current
    val colors = TaoTheme.colors
    val message = item.message
    val attachment = item.attachment
    var image by remember(attachment) { mutableStateOf<ImageBitmap?>(null) }
    var failed by remember(attachment) { mutableStateOf(false) }
    LaunchedEffect(attachment) {
        try {
            val bytes = repository.attachmentBytes(message, attachment)
            image = try { taoDecodePreview(bytes, maxSide = 1024) } finally { bytes.fill(0) }
            failed = image == null
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { failed = true }
    }
    val name = stringResource(R.string.image_open, attachment.filename)
    Box(
        modifier.background(colors.codeBackgroundIncoming)
            .combinedClickable(onLongClick = onLongPress) {
                if (viewer != null) viewer(TaoMediaViewerTarget.Media(item))
                else scope.launch { try { taoOpenAttachment(context, repository, message, attachment) } catch (_: Exception) { } }
            }
            .semantics { contentDescription = name },
        contentAlignment = Alignment.Center
    ) {
        val bitmap = image
        when {
            bitmap != null -> Image(bitmap, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
            failed -> Icon(TaoIcons.Image, contentDescription = null, tint = colors.incomingSecondary)
            else -> CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
        }
    }
}
