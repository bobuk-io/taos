package team.oranges.tao

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SmallFloatingActionButton
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.time.LocalDate

/** One row on screen, for the floating day: the day of its section, whether it is that day's own capsule, and where it sits against the top edge (px, positive below it). */
internal data class TaoVisibleRow(val day: LocalDate, val capsule: Boolean, val top: Int, val bottom: Int)

/**
 * The day capsule that floats over the top of the timeline (docs/client-ui.md §4.7.6, G-03): the
 * day of the row under the top edge once that day's own capsule has scrolled away above it — and
 * not while the next day's capsule is within a capsule's height of the edge, about to take over.
 */
internal fun taoFloatingDay(rows: List<TaoVisibleRow>, capsuleHeight: Int): LocalDate? {
    val reading = rows.filter { it.bottom > 0 }.minByOrNull { it.top } ?: return null
    if (rows.any { it.capsule && it.day == reading.day && it.bottom > 1 }) return null
    val next = rows.filter { it.capsule && it.top >= 0 }.minByOrNull { it.top }
    return if (next != null && next.top < capsuleHeight) null else reading.day
}

/** The day of each row of a reversed (newest first) timeline: the section it sits in. */
internal fun taoSectionDays(timeline: List<TaoTimelineItem>): List<LocalDate?> {
    val days = arrayOfNulls<LocalDate>(timeline.size)
    var current: LocalDate? = null
    for (index in timeline.indices.reversed()) {
        (timeline[index] as? TaoTimelineItem.Day)?.let { current = it.day }
        days[index] = current
    }
    return days.toList()
}

/**
 * "Jump to latest" (docs/client-ui.md §4.7.6), in a reversed timeline: to the unread band when it
 * lies below the viewport and has not been on screen yet, otherwise to the latest message (0).
 */
internal fun taoJumpTarget(band: Int?, firstVisible: Int, bandSeen: Boolean): Int =
    if (band != null && band >= 0 && !bandSeen && band < firstVisible) band else 0

/** The jump button's badge: the roots that arrived since the person scrolled away from the latest one. */
internal fun taoJumpCount(baseline: Int?, count: Int): Int = if (baseline == null) 0 else maxOf(0, count - baseline)

/** The chat header's status line (docs/client-ui.md §4.7.2). */
internal enum class TaoChatStatus { OFFLINE, UPDATING, TYPING, WAITING, BOT_ONLINE, BOT }

/**
 * First match wins: the connection, "typing…", Android's own "Waiting for … to accept you", then
 * "Bot · online" or "Bot". A person with nothing to say about the connection has no status line.
 */
internal fun taoChatStatus(offline: Boolean, updating: Boolean, typing: Boolean, waiting: Boolean, bot: Boolean, botOnline: Boolean): TaoChatStatus? = when {
    offline -> TaoChatStatus.OFFLINE
    updating -> TaoChatStatus.UPDATING
    typing -> TaoChatStatus.TYPING
    waiting -> TaoChatStatus.WAITING
    bot && botOnline -> TaoChatStatus.BOT_ONLINE
    bot -> TaoChatStatus.BOT
    else -> null
}

/** docs/protocol.md "Account trust": the mark of a server-trusted bot, before the words that say it is a bot. */
internal const val TAO_SERVER_BOT_MARK = "\uD83E\uDD16"

/** "🤖 Bot · online" for a server-trusted bot, the words alone for anyone else. */
internal fun taoServerBotMarked(words: String, serverReads: Boolean): String = if (serverReads) "$TAO_SERVER_BOT_MARK $words" else words

/**
 * docs/protocol.md "Account trust": a server-trusted bot's resting words (Bot, Bot · online) wear the 🤖 mark in the
 * header; the connection, typing and waiting take the line bare while they last.
 */
internal fun taoHeaderMarksServerBot(serverReads: Boolean, status: TaoChatStatus?): Boolean =
    serverReads && (status == TaoChatStatus.BOT || status == TaoChatStatus.BOT_ONLINE)

/**
 * A day capsule: inline before each day's messages, and the copy floating over the top edge —
 * opaque and outlined there, as it lies over bubbles of its own colour.
 */
@Composable
internal fun TaoDayCapsule(day: LocalDate, modifier: Modifier = Modifier, floating: Boolean = false) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val shape = RoundedCornerShape(12.dp)
    Text(TaoTime.separator(context, day), fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingSecondary,
        modifier = modifier.clip(shape).background(if (floating) colors.incomingBubble else colors.incomingBubble.copy(alpha = 0.85f))
            .then(if (floating) Modifier.border(0.5.dp, colors.incomingStroke, shape) else Modifier)
            .padding(horizontal = 10.dp, vertical = 3.dp))
}

/** The floating copy of the day capsule: fades in and out, keeping its day while it goes; no accessibility element of its own. */
@Composable
internal fun TaoFloatingDay(day: LocalDate?, modifier: Modifier = Modifier) {
    var shown by remember { mutableStateOf(day) }
    LaunchedEffect(day) { day?.let { shown = it } }
    AnimatedVisibility(visible = day != null, enter = fadeIn(), exit = fadeOut(), modifier = modifier.clearAndSetSemantics { }) {
        (day ?: shown)?.let { TaoDayCapsule(it, floating = true) }
    }
}

/** The count on the jump button and the reply pill. */
@Composable
private fun TaoCountBadge(count: Int, modifier: Modifier = Modifier) {
    Box(modifier.defaultMinSize(minWidth = 18.dp, minHeight = 18.dp).clip(CircleShape).background(TaoTheme.colors.accentFill)
        .padding(horizontal = 5.dp), contentAlignment = Alignment.Center) {
        Text(if (count > 99) "99+" else "$count", color = TaoTheme.colors.onAccent, fontSize = 11.sp, fontWeight = FontWeight.SemiBold)
    }
}

/** Jump to latest (docs/client-ui.md §4.7.6) with the count of what arrived below while the person read further up. */
@Composable
internal fun TaoJumpButton(count: Int, onClick: () -> Unit) {
    val label = if (count > 0) pluralStringResource(R.plurals.jump_to_latest_new, count, count) else stringResource(R.string.jump_to_latest)
    Box {
        SmallFloatingActionButton(onClick = onClick, containerColor = TaoTheme.colors.incomingBubble, contentColor = TaoTheme.colors.accentText,
            modifier = Modifier.semantics { contentDescription = label }) {
            Icon(Icons.Filled.KeyboardArrowDown, contentDescription = null)
        }
        if (count > 0) TaoCountBadge(count, Modifier.align(Alignment.TopEnd).offset(x = 4.dp, y = (-2).dp).clearAndSetSemantics { })
    }
}

/**
 * "New Replies in a Thread" (docs/client-ui.md §4.7.6): replies that came into threads of the
 * chat on screen count no unread and move nothing the timeline follows, so this pill says so;
 * a tap opens the thread whose newest reply is latest.
 */
@Composable
internal fun TaoThreadNoticePill(count: Int, onClick: () -> Unit) {
    val colors = TaoTheme.colors
    val description = pluralStringResource(R.plurals.new_thread_replies_description, count, count)
    val shape = RoundedCornerShape(50)
    Row(Modifier.clip(shape).background(colors.incomingBubble).border(0.5.dp, colors.incomingStroke, shape).clickable(onClick = onClick)
        .clearAndSetSemantics { contentDescription = description }.padding(horizontal = 12.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        Icon(TaoIcons.Thread, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(16.dp))
        Text(stringResource(R.string.new_thread_replies), fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = colors.accentText)
        TaoCountBadge(count)
    }
}

/**
 * A chat with no messages (docs/client-ui.md §4.7.7): "Loading messages…" while the history is on
 * its way, then the invitation — and for a bot the honest note about who reads what is sent.
 */
@Composable
internal fun TaoEmptyChat(contact: TaoContact, loading: Boolean, modifier: Modifier = Modifier) {
    val colors = TaoTheme.colors
    Column(modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = 64.dp), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterVertically)) {
        if (loading) {
            CircularProgressIndicator(Modifier.size(28.dp), strokeWidth = 2.5.dp)
            Text(stringResource(R.string.chat_loading), color = colors.incomingSecondary, fontSize = 15.sp, textAlign = TextAlign.Center)
            return@Column
        }
        TaoAvatar(contact, 72.dp)
        Text(contact.shownName(), fontFamily = FontFamily.Serif, fontSize = 22.sp, color = colors.incomingText, textAlign = TextAlign.Center)
        val invitation = when {
            contact.kind == "system" -> stringResource(R.string.saved_empty)
            contact.kind == TaoWe.KIND -> stringResource(R.string.we_empty)
            contact.kind == TaoGroups.KIND -> stringResource(R.string.group_empty)
            contact.isBot -> stringResource(R.string.chat_empty_bot)
            else -> stringResource(R.string.preview_say_hello)
        }
        Text(invitation, color = colors.incomingSecondary, fontSize = 15.sp, textAlign = TextAlign.Center)
        if (contact.isBot) Text(stringResource(R.string.chat_empty_bot_note, contact.displayName), color = colors.incomingSecondary,
            fontSize = 13.sp, textAlign = TextAlign.Center, modifier = Modifier.widthIn(max = 360.dp))
    }
}

/**
 * The chat of a contact removed on another device while it was open (docs/client-ui.md §4.7.7,
 * copy kept verbatim): no composer, no menu — only the way back. Its thread closes with it.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TaoContactMissing(repository: TaoRepository, onBack: () -> Unit) {
    val colors = TaoTheme.colors
    BackHandler(onBack = onBack)
    LaunchedEffect(Unit) { repository.closeThread() }
    Scaffold(
        containerColor = colors.paper,
        topBar = {
            TopAppBar(colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.paper), title = {}, navigationIcon = {
                IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = stringResource(R.string.back)) }
            })
        }
    ) { padding ->
        Column(Modifier.fillMaxSize().padding(padding).padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterVertically)) {
            Icon(TaoIcons.PersonOff, contentDescription = null, tint = colors.incomingSecondary, modifier = Modifier.size(56.dp))
            Text(stringResource(R.string.contact_missing_title), fontSize = 20.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingText,
                modifier = Modifier.semantics { heading() })
            Text(stringResource(R.string.contact_missing_explanation), color = colors.incomingSecondary, fontSize = 15.sp, textAlign = TextAlign.Center)
            Button(onClick = onBack, colors = ButtonDefaults.buttonColors(containerColor = colors.accentFill, contentColor = colors.onAccent)) { Text(stringResource(R.string.back_to_chats)) }
        }
    }
}
