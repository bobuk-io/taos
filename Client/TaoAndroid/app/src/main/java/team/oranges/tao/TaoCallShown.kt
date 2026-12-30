package team.oranges.tao

import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch

/*
 * What a bot that talks shows (docs/client-ui.md §4.19.1 "A call with an agent"): the ring around its avatar, the
 * tiles on the call's screen, and the summary in the chat after the call.
 */

/** The agent's 2 dp ring: still while it listens, a slow pulse while it thinks, a quicker one while it speaks; still too with the phone's animations off. */
@Composable
internal fun Modifier.taoCallAgentRing(state: TaoCallAgentState, isBot: Boolean): Modifier {
    val color = TaoTheme.colors.accentFill
    val grown = if (state == TaoCallAgentState.LISTENING) 1f else androidx.compose.runtime.key(state) {
        val (period, depth) = if (state == TaoCallAgentState.THINKING) 1_200 to 0.06f else 500 to 0.1f
        val pulse by rememberInfiniteTransition(label = "agent").animateFloat(1f, 1f + depth,
            infiniteRepeatable(tween(period / 2, easing = CubicBezierEasing(0.37f, 0f, 0.63f, 1f)), RepeatMode.Reverse), label = "ring")
        pulse
    }
    return drawBehind {
        val gap = 5.dp.toPx()
        val size = Size(size.width + 2 * gap, size.height + 2 * gap)
        // The ring follows the avatar: a bot's is a rounded square.
        val corner = if (isBot) CornerRadius(size.width * 0.28f) else CornerRadius(size.width / 2)
        scale(grown) { drawRoundRect(color, Offset(-gap, -gap), size, corner, Stroke(2.dp.toPx())) }
    }
}

/** Everything the other side showed, the newest at the bottom and scrolled to. The tiles act on the messages as the chat has them now. */
@Composable
internal fun TaoCallTiles(shown: List<TaoWalkieArtifact>, repository: TaoRepository, modifier: Modifier = Modifier) {
    val state by repository.state.collectAsState()
    var messages by remember { mutableStateOf(emptyMap<String, TaoMessage>()) }
    LaunchedEffect(shown, state.chats, state.openMessages) {
        val contactId = shown.firstOrNull()?.message?.contactId ?: return@LaunchedEffect
        messages = repository.messagesNow(contactId, shown.map { it.id }).associateBy { it.messageId }
    }
    val listState = rememberLazyListState()
    val tiles = shown.sumOf { it.tiles.size + it.hidden }
    LaunchedEffect(tiles) { listState.animateScrollToItem(0) }
    val label = stringResource(R.string.call_shared_count, tiles)
    // From the bottom up, so that the newest stays whole when the lines above take more room.
    LazyColumn(modifier.semantics { contentDescription = label }, listState, contentPadding = PaddingValues(vertical = 4.dp), reverseLayout = true,
        verticalArrangement = Arrangement.spacedBy(8.dp, Alignment.Top)) {
        for (artifact in shown.asReversed()) {
            val message = messages[artifact.id] ?: artifact.message
            if (artifact.hidden > 0) item(key = "${artifact.id}+") {
                Text(stringResource(R.string.walkie_tiles_more, artifact.hidden), fontSize = 13.sp, color = TaoTheme.colors.incomingSecondary)
            }
            val newestFirst = artifact.tiles.asReversed()
            items(newestFirst.size, key = { newestFirst[it].id }) { TaoTileView(newestFirst[it], message, repository, onError = repository::notify) }
        }
    }
}

/** "📞 Call summary · 3:24" over a summary's text. */
@Composable
internal fun TaoCallSummaryHeader(summary: TaoCallSummary, color: Color) {
    val title = summary.durationMs?.let { stringResource(R.string.call_summary_time, TaoCallRecord.durationText(it)) } ?: stringResource(R.string.call_summary)
    Text("📞 $title", fontSize = 15.sp, fontWeight = FontWeight.SemiBold, color = color, maxLines = 1, overflow = TextOverflow.Ellipsis,
        modifier = Modifier.semantics { heading() })
}

/** One chip of a summary: a message this chat has, labelled like its first tile. */
internal data class TaoCallSummaryChip(val messageId: String, val label: String, val kind: TaoTile.Kind)

internal fun taoCallSummaryChips(summary: TaoCallSummary, messages: List<TaoMessage>, photo: String): List<TaoCallSummaryChip> {
    if (summary.artifacts.isEmpty()) return emptyList()
    val known = messages.associateBy { it.messageId }
    return summary.artifacts.distinct().mapNotNull { id ->
        known[id]?.let { taoTiles(it, photo).first.firstOrNull() }?.let { TaoCallSummaryChip(id, it.label, it.kind) }
    }
}

private val TaoTile.Kind.icon: ImageVector get() = when (this) {
    is TaoTile.Kind.Image, is TaoTile.Kind.RemoteImage -> TaoIcons.Image
    is TaoTile.Kind.File -> TaoIcons.File
    is TaoTile.Kind.Link -> TaoIcons.Link
    is TaoTile.Kind.Card -> TaoIcons.TextFields
}

/** "Shared during the call" and its chips; a tap shows the message in the chat. Nothing when the chat has none of them. */
@Composable
internal fun TaoCallSummaryChips(summary: TaoCallSummary, contactId: String, messages: List<TaoMessage>, repository: TaoRepository, tint: Color, secondary: Color) {
    val photo = stringResource(R.string.preview_photo)
    val chips = remember(summary, messages, photo) { taoCallSummaryChips(summary, messages, photo) }
    if (chips.isEmpty()) return
    val scope = rememberCoroutineScope()
    val label = stringResource(R.string.call_shared_count, chips.size)
    val show = stringResource(R.string.show_in_chat)
    Column(Modifier.semantics { contentDescription = label }, verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(stringResource(R.string.call_shared), fontSize = 12.sp, color = secondary)
        Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            chips.forEach { chip ->
                Box(Modifier.heightIn(min = 40.dp).clickable(onClickLabel = show, role = Role.Button) {
                    scope.launch { repository.openChatAt(contactId, TaoMessageRef(chip.messageId, null)) }
                }, contentAlignment = Alignment.Center) {
                    Row(Modifier.widthIn(max = 180.dp).clip(RoundedCornerShape(50)).background(tint.copy(alpha = 0.14f)).padding(horizontal = 10.dp, vertical = 5.dp),
                        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                        Icon(chip.kind.icon, contentDescription = null, tint = tint, modifier = Modifier.size(14.dp))
                        Text(chip.label, fontSize = 13.sp, color = tint, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                }
            }
        }
    }
}
