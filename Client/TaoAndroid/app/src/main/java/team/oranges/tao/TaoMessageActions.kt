package team.oranges.tao

import android.content.Context
import android.os.Build
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import java.text.Collator
import java.util.Locale
import kotlin.math.abs

/** The quick reactions of the Apple clients, in their order (docs/client-ui.md §4.13). */
internal val TaoQuickReactions = listOf("👍", "❤️", "😂", "🎉", "🔥", "😮", "😢", "🙏")

/** One reaction chip: the emoji, how many accounts used it, who they are — "You" first — and whether I am one. */
internal data class TaoReactionSummary(val emoji: String, val count: Int, val reactorNames: List<String>, val includesMe: Boolean)

/**
 * A message's chips in the Apple clients' order (`reactionSummary`): count, then the quick set's
 * order, then the emoji itself. `name` is this device's name for an account.
 */
internal fun taoReactionSummaries(reactions: Map<String, Set<String>>, ownAccountId: String?, you: String, name: (String) -> String): List<TaoReactionSummary> {
    val collator = Collator.getInstance()
    fun rank(emoji: String) = TaoQuickReactions.indexOf(emoji).let { if (it < 0) Int.MAX_VALUE else it }
    return reactions.entries.filter { it.value.isNotEmpty() }
        .sortedWith(compareByDescending<Map.Entry<String, Set<String>>> { it.value.size }.thenBy { rank(it.key) }.thenBy { it.key })
        .map { (emoji, reactors) ->
            val mine = ownAccountId != null && ownAccountId in reactors
            val others = reactors.filter { it != ownAccountId }.map(name).sortedWith(collator)
            TaoReactionSummary(emoji, reactors.size, (if (mine) listOf(you) else emptyList()) + others, mine)
        }
}

/** A streaming message is still being written, and an empty one has nothing to copy (docs/client-ui.md G-21). */
internal fun taoCanForward(message: TaoMessage): Boolean =
    !message.streaming && (message.text.isNotEmpty() || message.attachments.isNotEmpty() || message.contactCard != null || message.location != null)

/**
 * Delete… (docs/client-ui.md §4.14.1 item 12): when the broker deletes (`message-delete`) — in a
 * direct chat and Saved Messages any message, in We only one's own while one is in it.
 */
internal fun taoCanDelete(message: TaoMessage, chatKind: String, brokerDeletes: Boolean, weMember: Boolean, groupMember: Boolean = false): Boolean =
    brokerDeletes && when (chatKind) {
        TaoWe.KIND -> message.outgoing && weMember
        // In a group only one's own, while one is in it (docs/protocol.md "Read state and deleting").
        TaoGroups.KIND -> message.outgoing && groupMember
        else -> true
    }

/** An attachment a bubble draws as a photo. */
internal fun taoIsImage(attachment: TaoAttachment): Boolean = attachment.kind == "image" && attachment.mimeType.startsWith("image/")

/** The message's one image (docs/client-ui.md §4.14 "image items rule"): its attachment, or its only inline image once loaded. */
internal sealed interface TaoMenuImage {
    data class Attachment(val attachment: TaoAttachment) : TaoMenuImage
    data class Inline(val image: TaoMarkdownImage) : TaoMenuImage
}

/** What a message's long-press menu offers (docs/client-ui.md §4.14.1), item by item; null or false hides an item. */
internal data class TaoMessageMenuItems(
    val replyInThread: Boolean,
    /** Reply (a quote, docs/client.md "Replies"): a finished message of a chat one can write to. */
    val reply: Boolean = false,
    /** Reply in Thread comes before Reply: the chat's default reply is a thread (a direct chat with a bot). */
    val threadFirst: Boolean = false,
    val forward: Boolean,
    /** Copy and Select Text: the visible text, without the `:::` buttons — a location's coordinates. */
    val text: String?,
    val image: TaoMenuImage?,
    /** Copy Link: the address of the message's only image when that is an inline http(s) one, else its text's first link. */
    val link: String?,
    val transcript: String?,
    val code: String?,
    val ai: Boolean,
    val edit: Boolean,
    /** Pin or Unpin: every message has an id to pin it by, thread replies too (§4.14.1 item 9); true when it is pinned. */
    val pinned: Boolean,
    val share: Boolean,
    val retry: Boolean,
    /** Save to Gallery's video, when the message has no image to save: its first `video` attachment. */
    val video: TaoAttachment? = null,
    /** Delete… ([taoCanDelete]), last. */
    val delete: Boolean = false,
    /** Copy Video: the message's one video the app plays; a movie sent as a file is a file. */
    val copyVideo: TaoAttachment? = null,
    /** Copy Album: its photos and videos in wire order, when they are two or more ([taoAlbumIndices]); it replaces Copy Image and Copy Video. */
    val album: List<TaoAttachment> = emptyList(),
    /** Report… (docs/client-ui.md §4.22.4): someone else's message, not in Saved, where the broker lists `reports`; before Delete. */
    val report: Boolean = false,
    /** Open in Browser: the text's first link (docs/client-ui.md §4.14 "Link items"). */
    val webLink: String? = null,
    /** Watch in TaoS: [webLink] is a video the app's player takes. */
    val watch: Boolean = false
) {
    /** Copy Image: the message's one photo, which an album does not have. Share and Save still go by [image]. */
    val copyImage: TaoMenuImage? get() = image.takeIf { album.isEmpty() }
}

/**
 * The menu of `message`. `canThread` is whether it can root a thread here. The AI actions need the
 * server's `aiGateway` capability and are the main chat's only (docs/client-ui.md §4.14), so
 * `inThread` hides them. `pinned` turns Pin into Unpin. `canDelete` offers Delete…. `inlineLoaded`
 * says which inline images have loaded, as only those can be copied, shared or saved.
 */
internal fun taoMessageMenuItems(message: TaoMessage, canThread: Boolean, inThread: Boolean, aiGateway: Boolean, pinned: Boolean = false,
                                 canDelete: Boolean = false, canReply: Boolean = false, defaultReply: TaoReplyMode = TaoReplyMode.QUOTE,
                                 canWatch: (String) -> Boolean = { false },
                                 inlineLoaded: (String) -> Boolean): TaoMessageMenuItems {
    val parsed = TaoParsedMessage.parse(message.text)
    val attachmentImage = message.attachments.firstOrNull(::taoIsImage)
    val inline = if (attachmentImage == null) TaoMarkdownImages.only(parsed.text) else null
    val image = attachmentImage?.let { TaoMenuImage.Attachment(it) } ?: inline?.takeIf { inlineLoaded(it.source) }?.let { TaoMenuImage.Inline(it) }
    // A location's text is only its fallback line, map link and all: what the bubble does not show has no items.
    val webLink = if (message.location == null) TaoLinkCandidate.firstWeb(parsed.text) else null
    val album = taoAlbumIndices(message.attachments).map { message.attachments[it] }
    return TaoMessageMenuItems(
        replyInThread = canThread,
        reply = canReply && taoCanQuote(message),
        threadFirst = defaultReply == TaoReplyMode.THREAD,
        forward = taoCanForward(message),
        text = message.location?.coordinates ?: parsed.text.ifEmpty { null },
        image = image,
        link = inline?.shareUrl ?: webLink,
        transcript = message.attachments.firstOrNull { it.kind == "audio" }?.description?.takeIf(String::isNotEmpty),
        code = TaoFencedCode.code(parsed.text),
        ai = aiGateway && !inThread && parsed.text.isNotBlank() && message.location == null,
        // A caption can be edited like any text; voice- or file-only messages have none (docs/client-ui.md §4.14.1 item 8),
        // and a location is never edited (docs/protocol.md "Locations").
        edit = message.outgoing && message.call == null && !message.streaming && message.secretRequest == null && parsed.text.isNotEmpty() && message.location == null,
        pinned = pinned,
        share = message.attachments.isNotEmpty() || image != null,
        retry = message.status == "failed",
        video = if (image == null) message.attachments.firstOrNull(::taoIsPlayableVideo) else null,
        delete = canDelete,
        copyVideo = if (album.isEmpty()) message.attachments.firstOrNull(::taoIsPlayableVideo) else null,
        album = album,
        webLink = webLink,
        watch = webLink != null && canWatch(webLink)
    )
}

/** The fenced code blocks of a message, for Copy Code: the Apple clients' line-based `TaoFencedCode`. */
internal object TaoFencedCode {
    /** Every fenced block, joined by blank lines; an unterminated fence still holds code. Null when there is none. */
    fun code(text: String): String? {
        val blocks = mutableListOf<String>()
        val current = mutableListOf<String>()
        var fence: String? = null
        for (line in text.lines()) {
            val trimmed = line.trim()
            val open = fence
            when {
                open != null && trimmed.startsWith(open) -> { blocks += current.joinToString("\n"); current.clear(); fence = null }
                open != null -> current += line
                trimmed.startsWith("```") -> fence = "```"
                trimmed.startsWith("~~~") -> fence = "~~~"
            }
        }
        if (fence != null && current.isNotEmpty()) blocks += current.joinToString("\n")
        return blocks.filter(String::isNotEmpty).joinToString("\n\n").ifEmpty { null }
    }
}

/**
 * Swipe toward the leading edge for the chat's default reply (docs/client-ui.md §4.8.6, docs/client.md
 * "Replies"): the bubble follows the finger up to 64 dp and a release past 56 dp quotes it or opens its thread.
 */
internal object TaoSwipeToReply {
    const val MAX_OFFSET_DP = 64f
    const val THRESHOLD_DP = 56f

    /** Toward the leading edge and mostly sideways, or the swipe never starts: the timeline keeps its scroll. */
    fun begins(dx: Float, dy: Float, rtl: Boolean): Boolean = (if (rtl) dx > 0 else dx < 0) && abs(dx) > 1.5f * abs(dy)

    /** How far the bubble follows a drag of `dx`: toward the leading edge only, at most `max`. */
    fun progress(dx: Float, rtl: Boolean, max: Float): Float = (if (rtl) dx else -dx).coerceIn(0f, max)
}

/** Translate and Extract Tasks (docs/client-ui.md §4.14 "AI actions"), with the Apple clients' prompts. */
internal enum class TaoAIAction {
    TRANSLATE, EXTRACT_TASKS;

    /** Translate targets the language this device speaks, named in that language. */
    fun prompt(locale: Locale = Locale.getDefault()): String = when (this) {
        TRANSLATE -> "Translate the supplied message into ${locale.getDisplayLanguage(locale).ifEmpty { "English" }}. " +
            "Preserve its meaning, tone, names, and formatting. Return only the translation."
        EXTRACT_TASKS -> "Extract actionable tasks and any dates or deadlines from the supplied text. Reply in concise Markdown as a checklist. " +
            "Do not invent tasks or dates. If there are no actionable tasks, say so."
    }

    val title: Int get() = if (this == TRANSLATE) R.string.ai_translate else R.string.ai_extract_tasks
    val icon: ImageVector get() = if (this == TRANSLATE) TaoIcons.Translate else TaoIcons.Checklist
}

/** One item of the message menu, as the chat screen carries it out. */
internal enum class TaoMessageAction {
    DETAILS, REPLY, REPLY_IN_THREAD, FORWARD, COPY, SELECT_TEXT, COPY_IMAGE, COPY_VIDEO, COPY_ALBUM, COPY_LINK, OPEN_LINK, WATCH_LINK, COPY_TRANSCRIPT, COPY_CODE,
    TRANSLATE, EXTRACT_TASKS, EDIT, RETRY, TOGGLE_PIN, SHARE, SAVE_IMAGE, REPORT, DELETE
}

/** Saving to the gallery needs no permission from Android 10 (MediaStore's own folders); Android 9 does not offer it. */
internal val taoCanSaveToGallery: Boolean get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q

/** Sending…, Sent, Read — or Not sent, which only this client knows. */
internal fun taoDeliveryLabel(context: Context, message: TaoMessage): String = context.getString(when {
    message.undelivered -> R.string.delivery_failed
    message.status == "pending" -> R.string.delivery_sending
    message.readBy.isNotEmpty() -> R.string.delivery_read
    else -> R.string.delivery_sent
})

/**
 * The message menu (docs/client-ui.md §4.14.1, in its order): the quick reactions, then Message
 * Details, Reply and Reply in Thread (the chat's default first), Forward…, the copies, the AI actions, Edit, Pin / Unpin, Share… /
 * Save, and Delete… last.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TaoMessageMenu(
    message: TaoMessage,
    items: TaoMessageMenuItems,
    ownAccountId: String?,
    /** We's menu (docs/client-ui.md §4.17.1): a direct chat's, but no Pin. */
    we: Boolean = false,
    /** The quick reactions: not in a We one is no longer in. */
    canReact: Boolean = true,
    onDismiss: () -> Unit,
    onReaction: (String) -> Unit,
    onAction: (TaoMessageAction) -> Unit
) {
    val colors = TaoTheme.colors
    ModalBottomSheet(onDismissRequest = onDismiss, containerColor = colors.paper) {
        Column(Modifier.navigationBarsPadding().verticalScroll(rememberScrollState()).padding(bottom = 12.dp)) {
            val itemColors = ListItemDefaults.colors(containerColor = colors.paper)
            @Composable fun item(title: String, icon: ImageVector, action: TaoMessageAction, tint: Color = Color.Unspecified) = ListItem(colors = itemColors,
                headlineContent = { Text(title, color = tint) }, leadingContent = { Icon(icon, null, tint = if (tint == Color.Unspecified) LocalContentColor.current else tint) },
                modifier = Modifier.clickable { onAction(action) })
            if (canReact) Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp), horizontalArrangement = Arrangement.SpaceBetween) {
                TaoQuickReactions.forEach { emoji ->
                    val mine = ownAccountId != null && ownAccountId in message.reactions[emoji].orEmpty()
                    Box(Modifier.size(42.dp).clip(CircleShape).background(if (mine) colors.reactionChipMineFill else Color.Transparent)
                        .clickable { onReaction(emoji) }, contentAlignment = Alignment.Center) { Text(emoji, fontSize = 24.sp) }
                }
            }
            item(stringResource(R.string.message_details), Icons.Outlined.Info, TaoMessageAction.DETAILS)
            // The two replies, the chat's default first (docs/client.md "Replies", "Which comes first").
            if (items.threadFirst && items.replyInThread) item(stringResource(R.string.reply_in_thread), TaoIcons.Thread, TaoMessageAction.REPLY_IN_THREAD)
            if (items.reply) item(stringResource(R.string.reply), TaoIcons.Reply, TaoMessageAction.REPLY)
            if (!items.threadFirst && items.replyInThread) item(stringResource(R.string.reply_in_thread), TaoIcons.Thread, TaoMessageAction.REPLY_IN_THREAD)
            if (items.forward) item(stringResource(R.string.forward), TaoIcons.Forward, TaoMessageAction.FORWARD)
            if (items.text != null) {
                item(stringResource(R.string.copy), TaoIcons.Copy, TaoMessageAction.COPY)
                item(stringResource(R.string.select_text), TaoIcons.TextFields, TaoMessageAction.SELECT_TEXT)
            }
            if (items.copyImage != null) item(stringResource(R.string.copy_image), TaoIcons.Image, TaoMessageAction.COPY_IMAGE)
            if (items.copyVideo != null) item(stringResource(R.string.copy_video), TaoIcons.Videocam, TaoMessageAction.COPY_VIDEO)
            if (items.album.isNotEmpty()) item(stringResource(R.string.copy_album), TaoIcons.PhotoLibrary, TaoMessageAction.COPY_ALBUM)
            if (items.link != null) item(stringResource(R.string.copy_link), TaoIcons.Link, TaoMessageAction.COPY_LINK)
            if (items.webLink != null) item(stringResource(R.string.link_open_browser), TaoIcons.Globe, TaoMessageAction.OPEN_LINK)
            if (items.watch) item(stringResource(R.string.youtube_watch), TaoIcons.Play, TaoMessageAction.WATCH_LINK)
            if (items.transcript != null) item(stringResource(R.string.copy_transcript), TaoIcons.Copy, TaoMessageAction.COPY_TRANSCRIPT)
            if (items.code != null) item(stringResource(R.string.copy_code), TaoIcons.Code, TaoMessageAction.COPY_CODE)
            if (items.ai) {
                HorizontalDivider(color = colors.separator)
                item(stringResource(TaoAIAction.TRANSLATE.title), TaoAIAction.TRANSLATE.icon, TaoMessageAction.TRANSLATE)
                item(stringResource(TaoAIAction.EXTRACT_TASKS.title), TaoAIAction.EXTRACT_TASKS.icon, TaoMessageAction.EXTRACT_TASKS)
            }
            if (items.edit) item(stringResource(R.string.edit), Icons.Filled.Edit, TaoMessageAction.EDIT)
            if (items.retry) item(stringResource(R.string.retry_send), Icons.Filled.Refresh, TaoMessageAction.RETRY)
            if (!we) {
                HorizontalDivider(color = colors.separator)
                item(stringResource(if (items.pinned) R.string.unpin else R.string.pin), TaoIcons.Pin, TaoMessageAction.TOGGLE_PIN)
            }
            if (items.share) {
                HorizontalDivider(color = colors.separator)
                item(stringResource(R.string.share_message), Icons.Filled.Share, TaoMessageAction.SHARE)
                if ((items.image != null || items.video != null) && taoCanSaveToGallery) item(stringResource(R.string.save_to_gallery), TaoIcons.Download, TaoMessageAction.SAVE_IMAGE)
            }
            if (items.report || items.delete) {
                HorizontalDivider(color = colors.separator)
                if (items.report) item(stringResource(R.string.report_message), TaoIcons.Report, TaoMessageAction.REPORT, tint = colors.danger)
                if (items.delete) item(stringResource(R.string.delete_message), TaoIcons.Delete, TaoMessageAction.DELETE, tint = colors.danger)
            }
        }
    }
}

/**
 * The question before Delete… (docs/client-ui.md §4.14.8): for whom it goes — always both sides,
 * there is no "delete for me" — and, for a thread's root, that its `replies` go with it. `chatKind`
 * and `chatName` are the chat's: a contact's, Saved Messages (`system`) or We.
 */
@Composable
internal fun TaoDeleteMessageDialog(chatKind: String, chatName: String, replies: Int, onDismiss: () -> Unit, onDelete: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(if (replies > 0) R.string.delete_thread_title else R.string.delete_message_title)) },
        text = { Text(when {
            replies > 0 && chatKind == "system" -> pluralStringResource(R.plurals.delete_thread_saved, replies, replies)
            replies > 0 && chatKind == TaoWe.KIND -> pluralStringResource(R.plurals.delete_thread_we, replies, replies)
            replies > 0 && chatKind == TaoGroups.KIND -> pluralStringResource(R.plurals.delete_thread_group, replies, replies, chatName)
            replies > 0 -> pluralStringResource(R.plurals.delete_thread_direct, replies, replies, chatName)
            chatKind == "system" -> stringResource(R.string.delete_message_saved)
            chatKind == TaoWe.KIND -> stringResource(R.string.delete_message_we)
            chatKind == TaoGroups.KIND -> stringResource(R.string.delete_message_group, chatName)
            else -> stringResource(R.string.delete_message_direct, chatName)
        }) },
        confirmButton = { TextButton(onClick = onDelete) { Text(stringResource(R.string.delete), color = TaoTheme.colors.danger) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) } }
    )
}

/** Message Details: the full date and time, and for my own message how far it got. */
@Composable
internal fun TaoMessageDetailsDialog(message: TaoMessage, onDismiss: () -> Unit) {
    val context = LocalContext.current
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.message_details)) },
        text = { Text(TaoTime.full(message.sentAt) + if (message.outgoing) "\n" + taoDeliveryLabel(context, message) else "") },
        confirmButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.done)) } }
    )
}

/** Select Text (docs/client-ui.md §4.14.1 item 3): the whole message, selectable, with Copy — the second door for long messages. */
@Composable
internal fun TaoSelectTextDialog(text: String, onDismiss: () -> Unit) {
    val context = LocalContext.current
    var copied by remember { mutableStateOf(false) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.select_text)) },
        text = {
            SelectionContainer(Modifier.heightIn(max = 480.dp).verticalScroll(rememberScrollState())) {
                Text(text, fontSize = 16.sp, lineHeight = 22.sp, color = TaoTheme.colors.incomingText)
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.done)) } },
        dismissButton = {
            TextButton(onClick = { taoCopy(context, "Message", text); copied = true }) {
                Text(stringResource(if (copied) R.string.copied else R.string.copy))
            }
        }
    )
}

/**
 * Translate / Extract Tasks (docs/client-ui.md §4.14): the text and the warning first — nothing
 * leaves until Send to AI — then the answer, selectable, with Copy Result. A broker without the
 * route answers 404, which shows as the error.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TaoAIResultSheet(action: TaoAIAction, text: String, repository: TaoRepository, onDismiss: () -> Unit) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val scope = rememberCoroutineScope()
    var sending by remember { mutableStateOf(false) }
    var result by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true), containerColor = colors.paper) {
        Column(Modifier.navigationBarsPadding().padding(horizontal = 20.dp).padding(bottom = 16.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(action.icon, null, tint = colors.accentText)
                Text(stringResource(action.title), fontWeight = FontWeight.SemiBold, fontSize = 18.sp, modifier = Modifier.padding(start = 10.dp))
            }
            val answer = result
            if (answer != null) {
                SelectionContainer(Modifier.heightIn(max = 420.dp).verticalScroll(rememberScrollState()).semantics { contentDescription = context.getString(R.string.ai_result) }) {
                    Text(answer, fontSize = 16.sp, lineHeight = 22.sp, color = colors.incomingText)
                }
            } else {
                SelectionContainer { Text(text, fontSize = 16.sp, maxLines = 6, overflow = TextOverflow.Ellipsis, color = colors.incomingText) }
                Row(verticalAlignment = Alignment.Top) {
                    Icon(TaoIcons.LockOpen, null, tint = colors.incomingSecondary, modifier = Modifier.size(16.dp))
                    Text(stringResource(R.string.ai_warning), fontSize = 13.sp, color = colors.incomingSecondary, modifier = Modifier.padding(start = 6.dp))
                }
            }
            if (sending) Row(verticalAlignment = Alignment.CenterVertically) {
                CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                Text(stringResource(R.string.ai_waiting), color = colors.incomingSecondary, modifier = Modifier.padding(start = 10.dp))
            }
            error?.let { SelectionContainer { Text(it, fontSize = 13.sp, color = colors.danger) } }
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                if (answer != null) {
                    OutlinedButton(onClick = { taoCopy(context, "AI result", answer) }) { Text(stringResource(R.string.ai_copy_result)) }
                    Spacer(Modifier.weight(1f))
                    Button(onClick = onDismiss, colors = ButtonDefaults.buttonColors(containerColor = colors.accentFill, contentColor = colors.onAccent)) { Text(stringResource(R.string.done)) }
                } else {
                    TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) }
                    Spacer(Modifier.weight(1f))
                    Button(enabled = !sending, colors = ButtonDefaults.buttonColors(containerColor = colors.accentFill, contentColor = colors.onAccent), onClick = {
                        sending = true; error = null
                        scope.launch {
                            try { result = repository.completeAI(action, text) }
                            catch (cancelled: CancellationException) { throw cancelled }
                            catch (failure: Exception) { error = failure.message ?: failure.toString() }
                            finally { sending = false }
                        }
                    }) {
                        if (!sending) { Icon(TaoIcons.ArrowOutward, null, Modifier.size(18.dp)); Spacer(Modifier.width(6.dp)) }
                        Text(stringResource(if (sending) R.string.ai_sending else R.string.ai_send))
                    }
                }
            }
        }
    }
}
