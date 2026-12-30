package team.oranges.tao

import android.view.accessibility.AccessibilityManager
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.blur
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.delay
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** How a picture lies in its place (docs/client-ui.md §4.19.2 "The stage"), as arithmetic. */
internal object TaoCallStage {
    /** Filling the place would cut away this much of the picture, 0 to 1. */
    fun cropped(picture: TaoPictureSize, width: Float, height: Float): Float {
        if (picture.width <= 0 || picture.height <= 0 || width <= 0 || height <= 0) return 0f
        val own = picture.width.toFloat() / picture.height
        val place = width / height
        return 1 - min(own, place) / max(own, place)
    }

    /** At most a third is cut; else the whole picture shows, with bars. A double tap turns that over. */
    fun fills(picture: TaoPictureSize, width: Float, height: Float, turned: Boolean): Boolean = (cropped(picture, width, height) <= 1f / 3 + 0.001f) != turned

    /** The picture's size on screen: over the place's edges when it fills it, inside them else. */
    fun size(picture: TaoPictureSize, width: Float, height: Float, fills: Boolean): Pair<Float, Float> {
        val across = width / picture.width
        val down = height / picture.height
        val scale = if (fills) max(across, down) else min(across, down)
        return picture.width * scale to picture.height * scale
    }

    /** The corner a dragged preview goes to: 0 top start, 1 top end, 2 bottom start, 3 bottom end. */
    fun corner(centerX: Float, centerY: Float, width: Float, height: Float): Int = (if (centerX > width / 2) 1 else 0) + (if (centerY > height / 2) 2 else 0)
}

/** One moving picture, in its own shape, cut to the place or whole. The view goes with it. */
@Composable
private fun TaoCallPictureView(picture: TaoCallPicture, mirrored: Boolean, modifier: Modifier = Modifier, turned: Boolean = false, always: Boolean = false) {
    val size by picture.size.collectAsState()
    BoxWithConstraints(modifier.clipToBounds(), contentAlignment = Alignment.Center) {
        val known = size
        val width = maxWidth.value
        val height = maxHeight.value
        // Before the first frame it takes the whole place: a sink has to be there for LiveKit to send anything.
        val shape = if (known == null || known.width <= 0 || known.height <= 0) width to height
            else TaoCallStage.size(known, width, height, always || TaoCallStage.fills(known, width, height, turned))
        key(picture, mirrored) {
            AndroidView(factory = { picture.createView(it, mirrored) }, onRelease = picture::releaseView, modifier = Modifier.requiredSize(shape.first.dp, shape.second.dp))
        }
    }
}

/** The picture of a side whose camera is off: its face and the words. */
@Composable
private fun TaoCallNoPicture(contact: TaoContact, name: String, avatar: Dp, words: Boolean = true) {
    Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp), modifier = Modifier.padding(24.dp)) {
        TaoAvatar(contact, avatar)
        if (words) Text(stringResource(R.string.peer_camera_off, name), color = Color.White, fontSize = 16.sp, textAlign = TextAlign.Center)
    }
}

/** Picture in picture: the other side alone. */
@Composable
internal fun TaoCallSmallPicture(session: TaoCallSession, contact: TaoContact, hidesPicture: Boolean) {
    Box(Modifier.fillMaxSize().background(Color.Black), contentAlignment = Alignment.Center) {
        val picture = session.peerPicture?.takeIf { session.peerCamera == TaoCallPeerCamera.ON && !hidesPicture }
        if (picture != null) TaoCallPictureView(picture, mirrored = false, Modifier.fillMaxSize(), always = true)
        else if (hidesPicture) TaoLogo(56.dp)
        else TaoAvatar(contact, 72.dp)
    }
}

@Composable
internal fun TaoCallVideoScreen(session: TaoCallSession, contact: TaoContact, center: TaoCallCenter, onLeave: () -> Unit) {
    val context = LocalContext.current
    val reads = remember { context.getSystemService(AccessibilityManager::class.java)?.isTouchExplorationEnabled == true }
    var swapped by remember(session.id) { mutableStateOf(false) }
    var turned by remember(session.id) { mutableStateOf(false) }
    var touched by remember { mutableIntStateOf(0) }
    var controls by remember { mutableStateOf(true) }
    // They fade while the call talks and a picture moves, never under a screen reader.
    val fades = !reads && session.phase == TaoCallPhase.TALKING && !session.isPeerAway && session.hasPicture
    LaunchedEffect(touched, fades) {
        controls = true
        if (!fades) return@LaunchedEffect
        delay(4_000)
        controls = false
    }

    val own = session.ownPicture?.takeIf { session.camera != TaoCallCameraState.OFF }
    val peer = session.peerPicture?.takeIf { session.peerCamera == TaoCallPeerCamera.ON }
    // While the call rings out the person sees themselves.
    val ownIsBig = session.phase == TaoCallPhase.CALLING || swapped && own != null
    BoxWithConstraints(Modifier.fillMaxSize().background(Color.Black).pointerInput(Unit) {
        detectTapGestures(onTap = { if (controls && fades) controls = false else touched++ }, onDoubleTap = { turned = !turned })
    }, contentAlignment = Alignment.Center) {
        if (ownIsBig) {
            if (own != null && !session.isCameraPaused) TaoCallPictureView(own, session.isFrontCamera, Modifier.fillMaxSize(), turned)
        } else if (peer != null) {
            TaoCallPictureView(peer, mirrored = false, Modifier.fillMaxSize().then(if (session.isPeerPicturePaused) Modifier.blur(24.dp) else Modifier), turned)
        } else TaoCallNoPicture(contact, session.peerName, 120.dp)
        if (session.isPeerPicturePaused) Text(stringResource(R.string.video_paused), color = Color.White, fontSize = 16.sp, textAlign = TextAlign.Center,
            modifier = Modifier.padding(32.dp).clip(RoundedCornerShape(12.dp)).background(Color.Black.copy(alpha = 0.55f)).padding(16.dp)
                .semantics { liveRegion = LiveRegionMode.Polite })

        // The small picture: the own one, or the other side's when they are swapped. Never while it rings out.
        if (session.phase != TaoCallPhase.CALLING && (own != null || swapped && peer != null)) {
            val small = if (ownIsBig) peer else own
            TaoCallPreview(Modifier.systemBarsPadding(), clearTop = if (controls) 72.dp else 0.dp, clearBottom = if (controls) 120.dp else 0.dp, onTap = { swapped = !swapped; touched++ }) {
                when {
                    small == null -> TaoCallNoPicture(contact, session.peerName, 48.dp, words = false)
                    ownIsBig || !session.isCameraPaused -> TaoCallPictureView(small, mirrored = !ownIsBig && session.isFrontCamera, Modifier.fillMaxSize(), always = true)
                }
            }
        }

        AnimatedVisibility(controls, enter = fadeIn(), exit = fadeOut()) {
            Box(Modifier.fillMaxSize().systemBarsPadding()) {
                IconButton(onClick = onLeave, modifier = Modifier.align(Alignment.TopStart).padding(8.dp).size(48.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.35f))) {
                    Icon(Icons.Filled.KeyboardArrowDown, contentDescription = stringResource(R.string.back), tint = Color.White, modifier = Modifier.size(28.dp))
                }
                Row(Modifier.align(Alignment.TopCenter).padding(top = 12.dp, start = 64.dp, end = 64.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.45f))
                    .padding(horizontal = 16.dp, vertical = 10.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(center.title(session), color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                    Text(rememberTaoCallTime(session) ?: stringResource(taoCallStatus(session)), color = Color.White, fontSize = 15.sp, maxLines = 1)
                }
                Column(Modifier.align(Alignment.BottomCenter).fillMaxWidth().padding(16.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Box(Modifier.clip(RoundedCornerShape(12.dp)).background(Color.Black.copy(alpha = 0.45f)).padding(horizontal = 12.dp)) { TaoCallNotices(session, onDark = true) }
                    Box(Modifier.clip(CircleShape).background(Color.Black.copy(alpha = 0.45f)).padding(12.dp)) {
                        TaoCallControls(session, center, size = if (this@BoxWithConstraints.maxWidth < 380.dp) 46.dp else 56.dp, onDark = true)
                    }
                }
            }
        }
        session.videoNotice?.let { notice ->
            Text(taoCallVideoNoticeText(notice, session.peerName), color = Color.White, fontSize = 14.sp, textAlign = TextAlign.Center, modifier = Modifier.align(Alignment.TopCenter).systemBarsPadding()
                .padding(top = 72.dp, start = 24.dp, end = 24.dp).clip(RoundedCornerShape(12.dp)).background(Color.Black.copy(alpha = 0.55f)).padding(horizontal = 12.dp, vertical = 8.dp)
                .semantics { liveRegion = LiveRegionMode.Polite })
        }
    }
}

@Composable
internal fun taoCallVideoNoticeText(notice: TaoCallVideoNotice, name: String): String = when (notice) {
    TaoCallVideoNotice.PEER_STARTED -> stringResource(R.string.peer_started_video, name)
    TaoCallVideoNotice.PEER_UNSUPPORTED -> stringResource(R.string.video_peer_unsupported, name)
    TaoCallVideoNotice.FAILED -> stringResource(R.string.video_failed)
}

/** The small picture in a corner, 96 × 128: dragged to any corner, and a tap swaps it with the big one. */
@Composable
private fun TaoCallPreview(modifier: Modifier, clearTop: Dp, clearBottom: Dp, onTap: () -> Unit, content: @Composable () -> Unit) {
    val density = LocalDensity.current
    var corner by remember { mutableIntStateOf(1) }
    var drag by remember { mutableStateOf(Offset.Zero) }
    val swap = stringResource(R.string.call_swap_pictures)
    BoxWithConstraints(modifier.fillMaxSize()) {
        val width = with(density) { maxWidth.toPx() }
        val height = with(density) { maxHeight.toPx() }
        val own = with(density) { Offset(96.dp.toPx(), 128.dp.toPx()) }
        val edge = with(density) { 16.dp.toPx() }
        val top = edge + with(density) { clearTop.toPx() }
        val bottom = edge + with(density) { clearBottom.toPx() }
        val home = Offset(if (corner % 2 == 1) width - own.x - edge else edge, if (corner >= 2) height - own.y - bottom else top)
        Box(Modifier.offset { IntOffset((home.x + drag.x).roundToInt(), (home.y + drag.y).roundToInt()) }.size(96.dp, 128.dp)
            .clip(RoundedCornerShape(12.dp)).background(Color.DarkGray)
            .pointerInput(corner, width, height, home) {
                detectDragGestures(onDragEnd = {
                    corner = TaoCallStage.corner(home.x + drag.x + own.x / 2, home.y + drag.y + own.y / 2, width, height)
                    drag = Offset.Zero
                }, onDragCancel = { drag = Offset.Zero }) { change, by -> change.consume(); drag += by }
            }
            .clickable(onClickLabel = swap, role = Role.Button, onClick = onTap).semantics { contentDescription = swap }, contentAlignment = Alignment.Center) { content() }
    }
}
