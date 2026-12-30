package team.oranges.tao

import android.os.SystemClock
import android.view.HapticFeedbackConstants
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlin.math.roundToInt

/** The open chat's voice player; null outside a chat (a voice note drawn there cannot play). */
internal val LocalTaoVoicePlayer = staticCompositionLocalOf<TaoVoicePlayer?> { null }

/** Times that count up do not jitter: every digit is as wide as the others. */
private val TabularDigits = TextStyle(fontFeatureSettings = "tnum")

/** Sliding this far toward the start while holding the mic cancels the recording (docs/client-ui.md §4.10). */
private val SlideToCancel = 100.dp

/**
 * A voice note in a bubble (docs/client-ui.md §4.9): a 32 dp play button, 30 bars, the length (the
 * time played while it plays), and the transcript below — or "Voice message" without one. No
 * seeking: the bars are decoration, the button carries the row. One that did not load, or does not
 * play, says so with Try Again.
 */
@Composable
internal fun TaoVoiceNote(repository: TaoRepository, message: TaoMessage, index: Int, attachment: TaoAttachment, outgoing: Boolean) {
    val colors = TaoTheme.colors
    val player = LocalTaoVoicePlayer.current
    val key = remember(message.contactId, message.messageId, index, attachment) { taoVoiceKey(message, index, attachment) }
    var shape by remember(key) { mutableStateOf(TaoVoiceShapes[key]) }
    // The bytes did not come, or Android could not play them; each Try Again is another attempt.
    var failed by remember(key) { mutableStateOf(false) }
    var attempt by remember(key) { mutableIntStateOf(0) }
    LaunchedEffect(key, attempt) {
        if (shape != null) return@LaunchedEffect
        try {
            val bytes = repository.attachmentBytes(message, attachment)
            val loaded = try { withContext(Dispatchers.Default) { TaoVoiceShape(TaoWaveform.bars(bytes), taoAudioDurationMs(bytes)) } }
                finally { bytes.fill(0) }
            shape = loaded
            failed = false
            // Only what was really measured is kept: a note that did not load is asked for again.
            if (loaded.durationMs != null) TaoVoiceShapes[key] = loaded
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            failed = true
        }
    }
    fun play() {
        failed = false
        if (shape == null) attempt++
        player?.toggle(key, onError = { failed = true }) { repository.attachmentBytes(message, attachment) }
    }
    // Playback belongs to the row that started it: scrolling it away or leaving the chat stops it.
    if (player != null) DisposableEffect(player, key) { onDispose { player.stopIfCurrent(key) } }
    val playbackState = player?.state?.collectAsState()
    val playback by remember(key, playbackState) { derivedStateOf { playbackState?.value?.takeIf { it.key == key } } }
    val current = playback
    val total = current?.durationMs?.takeIf { it > 0 } ?: shape?.durationMs ?: 0
    val shown = if (current != null && (current.durationMs > 0 || current.positionMs > 0)) current.positionMs else total
    val played = if (current != null && total > 0) (current.positionMs.toFloat() / total).coerceIn(0f, 1f) else 0f
    val playing = current?.playing == true
    val secondary = if (outgoing) colors.outgoingSecondary else colors.incomingSecondary
    val playLabel = stringResource(if (playing) R.string.voice_pause else R.string.voice_play)
    Column(Modifier.width(240.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Box(
                Modifier.size(44.dp).clip(CircleShape)
                    .clickable(enabled = player != null, role = Role.Button) { play() }
                    .semantics { contentDescription = playLabel; if (total > 0) stateDescription = taoDurationText(total) },
                contentAlignment = Alignment.Center
            ) {
                // Theirs: a green disc with a white glyph; ours: the other way round (§4.9).
                Box(Modifier.size(32.dp).clip(CircleShape).background(if (outgoing) colors.outgoingText else colors.accentFill), contentAlignment = Alignment.Center) {
                    Icon(if (playing) TaoIcons.Pause else TaoIcons.Play, contentDescription = null,
                        tint = if (outgoing) colors.outgoingBubble else colors.onAccent, modifier = Modifier.size(18.dp))
                }
            }
            TaoWaveformBars(shape?.bars ?: remember(failed) { if (failed) List(TaoWaveform.BAR_COUNT) { TaoWaveform.MINIMUM_BAR } else emptyList() }, played, if (outgoing) colors.outgoingText else colors.accentText,
                Modifier.weight(1f).height(26.dp).padding(horizontal = 6.dp))
            // Not "0:00" for a length nobody knows.
            if (total > 0 || !failed) Text(taoDurationText(shown), fontSize = 12.sp, color = secondary, style = TabularDigits)
        }
        if (failed) Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp))
            .clickable(role = Role.Button) { if (shape == null) { failed = false; attempt++ } else play() }
            .padding(horizontal = 6.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(R.string.voice_load_failed), fontSize = 13.sp, color = if (outgoing) colors.outgoingText else colors.danger,
                modifier = Modifier.weight(1f).padding(end = 8.dp))
            Text(stringResource(R.string.try_again), fontSize = 13.sp, fontWeight = FontWeight.SemiBold,
                color = if (outgoing) colors.outgoingText else colors.accentText)
        }
        // The transcript can come later (made on this phone) and takes its place without touching playback.
        val transcript = attachment.description?.takeIf(String::isNotBlank)
        if (transcript == null) {
            Text(stringResource(R.string.preview_voice), fontSize = 14.sp, color = secondary, modifier = Modifier.padding(start = 6.dp, end = 4.dp))
        } else {
            // Four lines, then More (§4.9) — measured, since how many lines it takes depends on the text size.
            var expanded by remember(key) { mutableStateOf(false) }
            var clipped by remember(key, transcript) { mutableStateOf(false) }
            Text(transcript, fontSize = 15.sp, color = if (outgoing) colors.outgoingText else colors.incomingText,
                maxLines = if (expanded) Int.MAX_VALUE else 4, overflow = TextOverflow.Ellipsis,
                onTextLayout = { if (!expanded) clipped = it.hasVisualOverflow },
                modifier = Modifier.padding(start = 6.dp, end = 4.dp))
            if (clipped && !expanded) Box(Modifier.heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp)).clickable(role = Role.Button) { expanded = true }
                .padding(horizontal = 6.dp), contentAlignment = Alignment.CenterStart) {
                Text(stringResource(R.string.more), fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
                    color = if (outgoing) colors.outgoingSecondary else colors.accentText)
            }
        }
    }
}

/** The played part solid, the rest at 35 %. */
@Composable
private fun TaoWaveformBars(bars: List<Float>, played: Float, color: Color, modifier: Modifier) {
    Canvas(modifier) {
        if (bars.isEmpty()) return@Canvas
        val gap = 2.dp.toPx()
        val width = ((size.width - gap * (bars.size - 1)) / bars.size).coerceAtLeast(1.5.dp.toPx())
        bars.forEachIndexed { index, value ->
            val height = maxOf(2.dp.toPx(), size.height * value)
            val solid = index < played * bars.size
            drawRoundRect(
                color = if (solid) color else color.copy(alpha = color.alpha * 0.35f),
                topLeft = Offset(index * (width + gap), (size.height - height) / 2),
                size = Size(width, height),
                cornerRadius = CornerRadius(width / 2, width / 2)
            )
        }
    }
}

/**
 * The mic of the composer: hold to record, release to send, slide toward the start to cancel
 * (docs/client-ui.md §4.10 ⑤). TalkBack's double tap — and anything else that cannot hold —
 * toggles instead (⑥). `onPress` answers false when it had to ask for the microphone first.
 */
@Composable
internal fun TaoMicButton(recording: TaoVoiceRecording, onPress: () -> Boolean, onToggle: () -> Unit, onSlide: (Float) -> Unit) {
    val colors = TaoTheme.colors
    val view = LocalView.current
    val press by rememberUpdatedState(onPress)
    val slide by rememberUpdatedState(onSlide)
    val toggle by rememberUpdatedState(onToggle)
    val cancelDistance = with(LocalDensity.current) { SlideToCancel.toPx() }
    val rtl = LocalLayoutDirection.current == LayoutDirection.Rtl
    // The held mic grows, as on the Apple clients (§2.8), and turns red while it records; the growth
    // stays inside the composer's 8 dp margin.
    val scale by animateFloatAsState(if (recording.active) 1.2f else 1f, label = "mic")
    LaunchedEffect(recording.startedAt) { if (recording.startedAt != null) view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS) }
    val description = stringResource(R.string.voice_record)
    val actionLabel = stringResource(if (recording.active) R.string.voice_send else R.string.voice_record)
    Box(
        Modifier.size(48.dp).graphicsLayer { scaleX = scale; scaleY = scale }.clip(CircleShape)
            .background(if (recording.active) colors.danger else colors.accentFill)
            .semantics {
                contentDescription = description
                role = Role.Button
                onClick(label = actionLabel) { toggle(); true }
            }
            .pointerInput(recording, rtl) {
                awaitEachGesture {
                    val down = awaitFirstDown()
                    down.consume()
                    if (!press()) {
                        // The microphone prompt is up: this touch records nothing.
                        while (true) {
                            val event = awaitPointerEvent()
                            event.changes.forEach { it.consume() }
                            if (event.changes.none { it.pressed }) break
                        }
                        return@awaitEachGesture
                    }
                    var ended = false
                    try {
                        while (true) {
                            val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                            change.consume()
                            if (!change.pressed) { recording.release(); ended = true; break }
                            val moved = (if (rtl) change.position.x - down.position.x else down.position.x - change.position.x).coerceAtLeast(0f)
                            slide(moved)
                            if (moved >= cancelDistance) {
                                recording.cancel()
                                ended = true
                                view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                                while (true) {
                                    val rest = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                                    rest.consume()
                                    if (!rest.pressed) break
                                }
                                break
                            }
                        }
                    } finally {
                        slide(0f)
                        // The system took the touch away: the recording goes on as a toggled one.
                        if (!ended) recording.holdLost()
                    }
                }
            },
        contentAlignment = Alignment.Center
    ) {
        Icon(TaoIcons.Mic, contentDescription = null, tint = if (recording.active) colors.onDanger else colors.onAccent)
    }
}

/** The pulsing dot, the running time and, while a finger holds the mic, "‹ Slide to cancel" sliding with it. */
@Composable
internal fun TaoRecordingReadout(recording: TaoVoiceRecording, slide: Float, modifier: Modifier = Modifier) {
    val colors = TaoTheme.colors
    var now by remember { mutableLongStateOf(SystemClock.elapsedRealtime()) }
    LaunchedEffect(Unit) { while (true) { now = SystemClock.elapsedRealtime(); delay(250) } }
    val started = recording.startedAt
    val elapsed = if (started == null) 0 else (now - started).coerceAtLeast(0) / 1000 * 1000
    val cancelDistance = with(LocalDensity.current) { SlideToCancel.toPx() }
    val shape = RoundedCornerShape(22.dp)
    Row(
        modifier.fillMaxWidth().heightIn(min = 48.dp).clip(shape).background(colors.danger.copy(alpha = 0.12f))
            .border(1.dp, colors.danger.copy(alpha = 0.35f), shape).padding(horizontal = 16.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        TaoRecordingDot()
        Spacer(Modifier.width(10.dp))
        Text(taoDurationText(elapsed), fontSize = 16.sp, color = colors.incomingText, style = TabularDigits)
        Spacer(Modifier.weight(1f))
        if (!recording.toggled) {
            val progress = (slide / cancelDistance).coerceIn(0f, 1f)
            Text(stringResource(R.string.voice_slide_to_cancel), fontSize = 13.sp, color = colors.incomingSecondary, maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                // Offset first: an alpha layer would clip the text at the place it slid away from.
                modifier = Modifier.offset { IntOffset(-(slide * 0.5f).roundToInt(), 0) }.alpha(1 - 0.75f * progress))
        }
    }
}

/** What the bar says for a moment after a discard. */
@Composable
internal fun TaoRecordingHint(text: String, modifier: Modifier = Modifier) {
    val colors = TaoTheme.colors
    Box(modifier.fillMaxWidth().heightIn(min = 48.dp).clip(RoundedCornerShape(22.dp)).background(colors.incomingBubble).padding(horizontal = 16.dp),
        contentAlignment = Alignment.CenterStart) {
        Text(text, fontSize = 15.sp, color = colors.incomingSecondary, fontWeight = FontWeight.Medium)
    }
}

@Composable
private fun TaoRecordingDot() {
    val transition = rememberInfiniteTransition(label = "recording")
    val alpha by transition.animateFloat(1f, 0.3f, infiniteRepeatable(tween(700), RepeatMode.Reverse), label = "dot")
    Box(Modifier.size(10.dp).alpha(alpha).clip(CircleShape).background(TaoTheme.colors.danger))
}
