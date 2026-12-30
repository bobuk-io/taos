package team.oranges.tao

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.activity.compose.BackHandler
import androidx.compose.ui.graphics.Color
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import java.time.LocalDate

/** A line's words in the device's language ([taoSystemWords]). */
@Composable
private fun taoSystemWords(message: TaoSystemMessage, chatName: (String) -> String?): String {
    val context = LocalContext.current
    val chat = message.mutedChatId?.let(chatName)
    return remember(message, context, chat) {
        taoSystemWords(message, { chat }, ::taoMuteEndText) { id, arguments -> context.getString(id, *arguments.toTypedArray()) }
    }
}

/** What this device calls the chat `id` of a system message: a contact, We or a group; null when it is not here. */
internal fun taoKnownChatName(state: TaoAppState, id: String): String? =
    state.groups[id]?.title ?: state.contacts.firstOrNull { it.accountId == id }?.displayName?.takeIf(String::isNotBlank) ?: TaoWe.NAME.takeIf { id == TaoWe.CHAT_ID }

/** The feed's own icon, drawn in code (docs/client-ui.md §4.17.0): Material `dns` in white on a circle of the secondary colour, never an avatar. */
@Composable
private fun TaoSystemFeedIcon(size: androidx.compose.ui.unit.Dp) {
    Box(Modifier.size(size).clip(CircleShape).background(TaoTheme.colors.incomingSecondary), contentAlignment = Alignment.Center) {
        Icon(TaoIcons.Server, contentDescription = null, tint = Color.White, modifier = Modifier.size(size * 0.5f))
    }
}

/**
 * The Server feed's row in Chats (docs/client-ui.md §4.17.0): the server's name, the subtitle line
 * "Server" before the preview — the last line's words — its own icon and the unread count. Its
 * long-press menu has only Mark as Read; it has no swipes.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun TaoSystemFeedRow(feed: TaoSystemFeed, onMarkRead: () -> Unit, chatName: (String) -> String? = { null }, onClick: () -> Unit) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val last = feed.last ?: return
    val unread = feed.unread > 0
    var menu by remember { mutableStateOf(false) }
    Box {
        Row(
            Modifier.fillMaxWidth().background(colors.paper).combinedClickable(onClick = onClick, onLongClick = { menu = true })
                .padding(horizontal = 16.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            TaoSystemFeedIcon(52.dp)
            Column(Modifier.weight(1f).padding(start = 12.dp), verticalArrangement = Arrangement.spacedBy(1.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(feed.title, fontWeight = if (unread) FontWeight.Bold else FontWeight.SemiBold, fontSize = 16.sp,
                        maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                    Text(TaoTime.row(context, last.createdAtMs), fontSize = 12.sp, color = if (unread) colors.accentText else colors.incomingSecondary)
                }
                Text(stringResource(R.string.system_feed_subtitle), fontSize = 13.sp, color = colors.incomingSecondary, maxLines = 1)
                Row(verticalAlignment = Alignment.Top) {
                    Text(taoSystemWords(last, chatName), fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
                        fontWeight = if (unread) FontWeight.SemiBold else FontWeight.Normal,
                        color = if (unread) colors.incomingText else colors.incomingSecondary, modifier = Modifier.weight(1f))
                    if (unread) {
                        Spacer(Modifier.width(8.dp))
                        Box(Modifier.defaultMinSize(minWidth = 22.dp, minHeight = 22.dp).clip(CircleShape).background(colors.accentFill)
                            .padding(horizontal = 6.dp), contentAlignment = Alignment.Center) {
                            Text(if (feed.unread > 99) "99+" else feed.unread.toString(), color = colors.onAccent, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                        }
                    }
                }
            }
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            DropdownMenuItem(text = { Text(stringResource(R.string.mark_as_read)) }, leadingIcon = { Icon(TaoIcons.MarkRead, null) },
                enabled = unread, onClick = { menu = false; onMarkRead() })
        }
    }
    HorizontalDivider(Modifier.padding(start = 80.dp), color = colors.separator, thickness = 0.5.dp)
}

/** What the feed's timeline is made of, oldest first: a day's separator, then its lines. */
private sealed interface TaoSystemItem {
    val key: String
    data class Day(val day: LocalDate) : TaoSystemItem { override val key get() = "day:$day" }
    data class Line(val message: TaoSystemMessage) : TaoSystemItem { override val key get() = message.key }
}

/**
 * The Server feed (docs/client-ui.md §4.17.0): the header has the icon and the server's name over
 * "Server", and nothing to tap. The timeline has no bubbles — full-width lines with their time on
 * the right, under date separators like a chat, the newest at the bottom. No composer: the bottom
 * is the safe area only.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TaoSystemFeedScreen(
    feed: TaoSystemFeed?, chatName: (String) -> String? = { null },
    /** A line about a chat's mute opens that chat, when it is here. */
    onOpenChat: (String) -> Unit = {}, onBack: () -> Unit
) {
    val colors = TaoTheme.colors
    BackHandler(onBack = onBack)
    Scaffold(
        containerColor = colors.paper,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.paper),
                navigationIcon = { IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = stringResource(R.string.back)) } },
                title = {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        TaoSystemFeedIcon(36.dp)
                        Column(Modifier.padding(start = 10.dp)) {
                            Text(feed?.title.orEmpty(), fontWeight = FontWeight.SemiBold, fontSize = 17.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(stringResource(R.string.system_feed_subtitle), fontSize = 12.sp, color = colors.incomingSecondary)
                        }
                    }
                }
            )
        }
    ) { padding ->
        val items = remember(feed?.messages) {
            buildList<TaoSystemItem> {
                var day: LocalDate? = null
                for (message in feed?.messages.orEmpty()) {
                    val of = TaoTime.day(message.createdAtMs)
                    if (of != day) { add(TaoSystemItem.Day(of)); day = of }
                    add(TaoSystemItem.Line(message))
                }
            }.asReversed()
        }
        // Newest at the bottom, where the feed opens.
        LazyColumn(Modifier.fillMaxSize().padding(padding).navigationBarsPadding(), reverseLayout = true,
            contentPadding = PaddingValues(vertical = 12.dp)) {
            items(items, key = { it.key }) { item ->
                when (item) {
                    is TaoSystemItem.Day -> Box(Modifier.fillMaxWidth().padding(vertical = 10.dp).semantics { heading() }, contentAlignment = Alignment.Center) {
                        TaoDayCapsule(item.day)
                    }
                    is TaoSystemItem.Line -> TaoSystemLine(item.message, chatName, onOpenChat)
                }
            }
        }
    }
}

/**
 * One line: the body text full width with its time in the caption colour on the right. A
 * `security` one has `gpp_maybe` in the warning colour before its text on a faint warning tint; the
 * clock's local line has `schedule`; `info` lines have no symbol. A long press offers Copy only.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TaoSystemLine(message: TaoSystemMessage, chatName: (String) -> String?, onOpenChat: (String) -> Unit) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val words = taoSystemWords(message, chatName)
    val chat = message.mutedChatId?.takeIf { chatName(it) != null }
    var menu by remember { mutableStateOf(false) }
    val symbol = when {
        message.local -> TaoIcons.Clock
        message.security -> TaoIcons.GppMaybe
        else -> null
    }
    Box(Modifier.fillMaxWidth()) {
        Row(
            Modifier.fillMaxWidth().background(if (message.security) colors.warning.copy(alpha = 0.08f) else Color.Transparent)
                .combinedClickable(onClick = { chat?.let(onOpenChat) }, onLongClick = { menu = true })
                .padding(horizontal = 16.dp, vertical = 8.dp),
            verticalAlignment = Alignment.Top
        ) {
            symbol?.let {
                Icon(it, contentDescription = null, tint = if (message.security) colors.warning else colors.incomingSecondary,
                    modifier = Modifier.padding(top = 2.dp, end = 8.dp).size(18.dp))
            }
            Text(words, fontSize = 16.sp, color = colors.incomingText, modifier = Modifier.weight(1f))
            Text(TaoTime.clock(message.createdAtMs), fontSize = 12.sp, color = colors.incomingSecondary, modifier = Modifier.padding(start = 12.dp, top = 3.dp))
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            DropdownMenuItem(text = { Text(stringResource(R.string.copy)) }, leadingIcon = { Icon(TaoIcons.Copy, null) },
                onClick = { menu = false; taoCopy(context, "TaoS", words) })
        }
    }
}
