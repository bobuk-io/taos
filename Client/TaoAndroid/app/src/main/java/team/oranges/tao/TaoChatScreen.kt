package team.oranges.tao

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.ImageDecoder
import android.icu.text.ListFormatter
import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.core.animate
import androidx.compose.animation.core.spring
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.content.ReceiveContentListener
import androidx.compose.foundation.content.TransferableContent
import androidx.compose.foundation.content.consume
import androidx.compose.foundation.content.contentReceiver
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.input.TextFieldDecorator
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.clearText
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Place
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.LastBaseline
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.text.BreakIterator
import java.time.LocalDate
import java.util.Date
import kotlin.math.abs
import kotlin.math.roundToInt

/** One row of a chat's timeline, oldest first: a day separator, the unread band, or a message. */
internal sealed interface TaoTimelineItem {
    val key: String

    data class Day(val day: LocalDate) : TaoTimelineItem { override val key get() = "day-$day" }
    data object Band : TaoTimelineItem { override val key get() = "band" }
    data class Message(val message: TaoMessage, val first: Boolean, val last: Boolean) : TaoTimelineItem {
        override val key get() = "m-${message.contactId}-${message.messageId}"
    }
    /** A group's system line (docs/group-chats.md §6.2): never unread, never a bubble. */
    data class System(val event: TaoGroupEvent) : TaoTimelineItem { override val key get() = event.key }
}

/**
 * The timeline of docs/client-ui.md §4.8.5: a day opens a section only when it moves forward (a
 * skewed clock never re-sorts the causal order), and bubbles group when they point the same way,
 * fall on the same day, sit at most five minutes apart, and nothing hangs below the earlier one.
 */
internal fun taoTimeline(messages: List<TaoMessage>, band: String?, replyCounts: Map<String, Int>, day: (Long) -> LocalDate = TaoTime::day,
                         events: List<TaoGroupEvent> = emptyList()): List<TaoTimelineItem> {
    val items = mutableListOf<TaoTimelineItem>()
    var currentDay: LocalDate? = null
    var previous: TaoMessage? = null
    var previousIndex = -1
    var breakBefore = true
    // A group's system lines go after the copies the broker stored before them (`after_sequence`).
    val pending = ArrayDeque(events.sortedBy { it.afterSequence })
    fun systemLinesBefore(sequence: Long?) {
        while (pending.isNotEmpty() && (sequence == null || pending.first().afterSequence < sequence)) {
            val event = pending.removeFirst()
            // A line opens its day as a message would, when the day moves on.
            val eventDay = day(event.at)
            if (currentDay == null || eventDay.isAfter(currentDay)) { items += TaoTimelineItem.Day(eventDay); currentDay = eventDay }
            items += TaoTimelineItem.System(event)
            breakBefore = true
        }
    }
    for (message in messages) {
        systemLinesBefore(message.serverSequence ?: Long.MAX_VALUE)
        val messageDay = day(message.sentAt)
        if (currentDay == null || messageDay.isAfter(currentDay)) {
            items += TaoTimelineItem.Day(messageDay)
            currentDay = messageDay
            breakBefore = true
        }
        if (message.messageId == band) {
            items += TaoTimelineItem.Band
            breakBefore = true
        }
        val joins = !breakBefore && previous != null && previous.outgoing == message.outgoing && previous.authorId == message.authorId &&
            taoTimestampMillis(message.sentAt) - taoTimestampMillis(previous.sentAt) <= GROUP_GAP_MS &&
            !taoHangsBelow(previous, replyCounts)
        if (joins) items[previousIndex] = (items[previousIndex] as TaoTimelineItem.Message).copy(last = false)
        items += TaoTimelineItem.Message(message, first = !joins, last = true)
        previousIndex = items.lastIndex
        previous = message
        breakBefore = false
    }
    systemLinesBefore(null)
    return items
}

private const val GROUP_GAP_MS = 300_000L

/** Something under a bubble (reactions, a thread link, an origin, a keyboard) ends its group. */
private fun taoHangsBelow(message: TaoMessage, replyCounts: Map<String, Int>): Boolean =
    message.reactions.isNotEmpty() || message.origin != null ||
        (replyCounts[message.messageId] ?: 0) > 0 ||
        TaoParsedMessage.parse(message.text).buttons.isNotEmpty()

/**
 * One chat, or the thread open in it. `embedded`: the chat is a tab's root (Saved Messages), so it
 * has no back arrow and Back goes where the tab bar says. A tap on the header opens Contact Info
 * (`onContactInfo`), which Saved Messages has none of.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TaoChatScreen(
    state: TaoAppState,
    repository: TaoRepository,
    embedded: Boolean = false,
    onContactInfo: (() -> Unit)? = null,
    onBack: () -> Unit
) {
    val chatId = state.openChatId ?: return
    val contact = state.contacts.firstOrNull { it.accountId == chatId }
    if (contact == null) {
        TaoContactMissing(repository, onBack)
        return
    }
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val scope = rememberCoroutineScope()
    // We (docs/client-ui.md §4.17.1): no Contact Info, Talk or pins, and read-only once out of it.
    val we = contact.kind == TaoWe.KIND
    // A group (docs/group-chats.md §6.3): Group Info for the header, authors over bubbles, its own composer rules.
    val group = state.groups[chatId]?.takeIf { contact.kind == TaoGroups.KIND }
    val shared = we || group != null
    val links = LocalTaoLinks.current
    val uris = LocalUriHandler.current
    val inThread = state.openThread != null
    val messages = if (inThread) state.threadMessages else state.openMessages
    // docs/client.md "We's signed member list": We draws who came and went, as a group draws its revisions.
    val events = if ((group != null || we) && !inThread) state.openGroupEvents else emptyList()
    val timeline = remember(messages, state.openBand, state.replyCounts, inThread, events) {
        taoTimeline(messages, if (inThread) null else state.openBand, state.replyCounts, events = events).asReversed()
    }
    val listState = rememberLazyListState()
    // The composer of this chat or of its open thread, as it was left (docs/client.md "Local State That Is Per Chat").
    val threadRootId = state.openThread?.messageId
    val composerKey = TaoComposerKey(chatId, threadRootId)
    val currentComposerKey by rememberUpdatedState(composerKey)
    var composer by remember(composerKey) { mutableStateOf(repository.composer(chatId, threadRootId)) }
    fun updateComposer(transform: (TaoComposerState) -> TaoComposerState) {
        composer = repository.updateComposer(chatId, threadRootId, transform)
    }
    // What this composer's Send is doing: the repository's, so a chat left or a phone turned finds it here again.
    val sends by repository.composerSends.collectAsState()
    val send = sends[composerKey] ?: TaoComposerSend()
    val editing = composer.editingId?.let { id -> messages.firstOrNull { it.messageId == id && it.outgoing } }
    val staged = composer.staged
    var menuFor by remember(chatId) { mutableStateOf<TaoMessage?>(null) }
    var detailsFor by remember(chatId) { mutableStateOf<TaoMessage?>(null) }
    var forwardFor by remember(chatId) { mutableStateOf<TaoMessage?>(null) }
    var deleteFor by remember(chatId) { mutableStateOf<TaoMessage?>(null) }
    // docs/client-ui.md §4.22.3: the report sheet a message's Report… opened, that message checked.
    var reportFor by remember(chatId) { mutableStateOf<TaoReportTarget?>(null) }
    val blocked = chatId in state.blocked
    // docs/client.md "Frozen accounts": the contact is switched off by the server admin.
    val frozen = chatId in state.frozenContacts
    var selectText by remember(chatId) { mutableStateOf<String?>(null) }
    var aiRequest by remember(chatId) { mutableStateOf<Pair<TaoAIAction, String>?>(null) }
    var secretFor by remember(chatId) { mutableStateOf<TaoMessage?>(null) }
    // A secret typed for a server-trusted bot, held while the person says whether the operator may read it.
    var secretToServer by remember(chatId) { mutableStateOf<Pair<TaoMessage, String>?>(null) }
    var miniAppLaunch by remember { mutableStateOf<TaoMiniAppLaunch?>(null) }
    var notice by remember { mutableStateOf<String?>(null) }
    var threadsMenu by remember(chatId) { mutableStateOf(false) }
    var highlighted by remember(chatId) { mutableStateOf<String?>(null) }
    var settingsNotice by remember { mutableStateOf<String?>(null) }
    var refreshing by remember { mutableStateOf(false) }
    // A Pin or Unpin on its way: the pins as they were asked about, until they change or five seconds pass (docs/client-ui.md §4.7.4).
    var pinPending by remember(chatId) { mutableStateOf<List<String>?>(null) }
    val pinIds = state.openPins.map { it.pinId }
    LaunchedEffect(pinPending, pinIds) {
        val asked = pinPending ?: return@LaunchedEffect
        if (pinIds == asked) delay(5_000)
        pinPending = null
    }
    // The composer's text, kept per chat and per thread. One field for the screen: a new one under a
    // focused composer would restart its input session and raise the keyboard.
    val field = remember { TextFieldState() }
    LaunchedEffect(composerKey) {
        field.setTextAndPlaceCursorAtEnd(composer.text)
        snapshotFlow { field.text.toString() }.collect { text -> updateComposer { it.copy(text = text) } }
    }
    // The repository emptied this composer of what it sent, or put a recording back into it.
    LaunchedEffect(composerKey) {
        repository.composerRevision.collect {
            composer = repository.composer(chatId, threadRootId)
            if (field.text.toString() != composer.text) field.setTextAndPlaceCursorAtEnd(composer.text)
        }
    }
    // An edit whose message is gone (its chat was cleared elsewhere) gives the field back.
    LaunchedEffect(composerKey, composer.editingId != null && editing == null) {
        if (composer.editingId != null && editing == null) { updateComposer { it.endEdit() }; field.setTextAndPlaceCursorAtEnd(composer.text) }
    }
    fun endEdit() {
        updateComposer { it.endEdit() }
        field.setTextAndPlaceCursorAtEnd(composer.text)
    }
    // Every way of attaching adds to the tray, up to TAO_MAX_ATTACHMENTS for one message: what does not
    // fit is refused, and a camera photo or anything pasted that is refused is deleted.
    fun stage(files: List<TaoPickedFile>) {
        if (files.isEmpty()) return
        var refused = emptyList<TaoPickedFile>()
        updateComposer { now -> now.stage(files).let { (next, over) -> refused = over; next } }
        refused.forEach { TaoCameraPhotos.discard(context, it) }
        if (refused.isNotEmpty()) notice = context.getString(R.string.attachments_limit)
    }
    fun stage(file: TaoPickedFile) = stage(listOf(file))
    // ✕ on one file of the tray: a camera photo or anything pasted that it removes is deleted.
    fun unstage(file: TaoPickedFile) {
        updateComposer { it.unstage(listOf(file)) }
        TaoCameraPhotos.discard(context, file)
    }
    // A full tray says so before a picker or the camera opens.
    fun hasRoom(): Boolean = (composer.room > 0).also { if (!it) notice = context.getString(R.string.attachments_limit) }
    // Another app's share picked for this chat (docs/client.md "Sharing into TaoS") lands in its own
    // composer, once: the files in the tray, the text after what the field holds. Not into an edit.
    LaunchedEffect(state.incomingShare?.target == chatId && !inThread, composerKey) {
        if (state.incomingShare?.target != chatId || inThread) return@LaunchedEffect
        val share = repository.takeShare(chatId) ?: return@LaunchedEffect
        if (composer.editingId != null) {
            share.files.forEach { TaoCameraPhotos.discard(context, it) }
            notice = context.getString(R.string.share_while_editing)
            return@LaunchedEffect
        }
        stage(share.files)
        share.text?.let { text -> field.edit { if (length > 0) append("\n"); append(text) } }
    }
    // What is pasted joins the tray in the clip's order, as far as it has room. Each file is copied out at
    // once, while the paste's read grant lasts, and joins when it is ready: `stage` refuses and deletes what
    // no longer fits by then, and one that cannot be read is said, the rest staged.
    val pasteMedia: (List<TaoPastedItem>) -> Unit = { items ->
        val plan = taoPastePlan(items, composer.room)
        if (plan.refused > 0) notice = context.getString(R.string.attachments_limit)
        val now = Date()
        if (plan.taken.isNotEmpty()) scope.launch {
            plan.taken.forEachIndexed { index, item ->
                try { stage(taoPreparePasted(context, item, index, now)) }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (error: Exception) {
                    val message = if (item.kind == TaoPastedKind.VIDEO) R.string.paste_video_failed else R.string.paste_failed
                    notice = context.getString(message, error.message ?: "")
                }
            }
        }
    }
    /** Reply in Thread, double-tap and swipe: a root of this chat, sent already, outside Saved Messages — in We too. */
    fun canThread(message: TaoMessage) = !inThread && message.threadRootId == null && message.transportMessageId != null && contact.kind != "system" &&
        (!we || state.weMember) && (group == null || group.writable)
    // docs/client.md "Replies": each message's default reply, by Settings › Quick reply and the chat's kind;
    // Reply in Thread only on a root that can start one.
    val quickReply = rememberTaoQuickReply()
    fun defaultReply(message: TaoMessage) = taoDefaultReply(contact.kind, canThread(message), quickReply)
    // Reply (a quote): any finished message of a chat that has a composer now.
    val writable = state.canWrite(contact)
    fun canQuote(message: TaoMessage) = writable && taoCanQuote(message)
    // Reply puts the reply bar up and focuses the field; an edit in progress gives its draft back first.
    fun startReply(message: TaoMessage) {
        val wasEditing = composer.isEditing
        updateComposer { it.beginReply(message) }
        if (wasEditing) field.setTextAndPlaceCursorAtEnd(composer.text)
    }
    fun cancelReply() = updateComposer { it.endReply() }
    fun canDefaultReply(message: TaoMessage) = defaultReply(message) == TaoReplyMode.THREAD || canQuote(message)
    fun replyByDefault(message: TaoMessage) {
        if (defaultReply(message) == TaoReplyMode.THREAD) scope.launch { repository.openThread(message) } else startReply(message)
    }
    // Whose name heads a quote or the reply bar: "You", the roster's name, a member's name, else the short id.
    val you = stringResource(R.string.reply_you)
    fun authorName(accountId: String) = when (accountId) {
        state.accountId -> you
        else -> state.contacts.firstOrNull { it.accountId == accountId }?.displayName ?: state.weNames[accountId] ?: taoShortAccount(accountId)
    }
    val replyWords = remember(context) { TaoReplyWords.of(context) }
    val contactWord: (String) -> String = { name -> context.getString(R.string.notif_contact, name) }
    val replying = composer.replyToId?.let { id -> messages.firstOrNull { it.messageId == id } }
    // A reply whose message is gone from this composer's timeline (deleted, the history cleared) is dropped.
    LaunchedEffect(composerKey, composer.replyToId != null && replying == null && messages.isNotEmpty()) {
        if (composer.replyToId != null && replying == null && messages.isNotEmpty()) updateComposer { it.endReply() }
    }
    val replyBar = replying?.let { quoted ->
        val author = taoMessageAuthor(quoted, state.accountId.orEmpty())
        TaoReplyBar(quoted.messageId, stringResource(R.string.reply_to_name, authorName(author)),
            taoQuoteLine(TaoQuote(taoReplySnapshot(quoted, author), quoted, deleted = false, authorAccountId = author), replyWords, contactWord))
    }
    // What a picker hands back is staged together, in its order; one file that cannot be opened is said, the rest staged.
    val pickStaged: (List<android.net.Uri>) -> Unit = { uris ->
        if (uris.isNotEmpty()) scope.launch {
            var failure: String? = null
            val files = withContext(Dispatchers.IO) {
                uris.mapNotNull { uri ->
                    try { taoPickedFile(context, uri) }
                    catch (cancelled: CancellationException) { throw cancelled }
                    catch (error: Exception) { failure = failure ?: error.message.orEmpty(); null }
                }
            }
            stage(files)
            failure?.let { notice = context.getString(R.string.file_pick_failed, it) }
        }
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments(), pickStaged)
    // Photos & Videos picks as many as the tray has room for; with room for one, the picker takes one.
    val photos = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(TAO_MAX_ATTACHMENTS), pickStaged)
    val photo = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri -> pickStaged(listOfNotNull(uri)) }
    // The file the camera app is writing into: kept across an activity restart while the camera is up.
    var capturePath by rememberSaveable { mutableStateOf<String?>(null) }
    val camera = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { saved ->
        val capture = capturePath?.let(::File) ?: return@rememberLauncherForActivityResult
        capturePath = null
        if (!saved) { capture.delete(); return@rememberLauncherForActivityResult }
        scope.launch {
            try { stage(withContext(Dispatchers.IO) { TaoCameraPhotos.prepare(context, capture) }) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) { notice = context.getString(R.string.camera_failed, error.message ?: "") }
        }
    }
    fun openCamera() {
        val (capture, uri) = TaoCameraPhotos.newCapture(context)
        capturePath = capture.path
        try { camera.launch(uri) }
        catch (_: ActivityNotFoundException) { capture.delete(); capturePath = null; notice = context.getString(R.string.camera_unavailable) }
    }
    val cameraPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) openCamera() else settingsNotice = context.getString(R.string.camera_denied)
    }
    // `+` › Record Video: the camera app records into a file of ours, staged as it is; Send prepares it.
    var videoCapturePath by rememberSaveable { mutableStateOf<String?>(null) }
    val videoCamera = rememberLauncherForActivityResult(ActivityResultContracts.CaptureVideo()) { saved ->
        val capture = videoCapturePath?.let(::File) ?: return@rememberLauncherForActivityResult
        videoCapturePath = null
        if (!saved || capture.length() == 0L) { capture.delete(); return@rememberLauncherForActivityResult }
        try { stage(TaoCameraPhotos.prepareVideo(capture)) }
        catch (error: Exception) { capture.delete(); notice = context.getString(R.string.camera_video_failed, error.message ?: "") }
    }
    fun openVideoCamera() {
        val (capture, uri) = TaoCameraPhotos.newVideoCapture(context)
        videoCapturePath = capture.path
        try { videoCamera.launch(uri) }
        catch (_: ActivityNotFoundException) { capture.delete(); videoCapturePath = null; notice = context.getString(R.string.camera_unavailable) }
    }
    val videoCameraPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) openVideoCamera() else settingsNotice = context.getString(R.string.camera_denied)
    }
    LaunchedEffect(Unit) { withContext(Dispatchers.IO) { TaoCameraPhotos.sweep(context); TaoVideos.sweep(context) } }
    // `+` › Location (docs/protocol.md "Locations"): one fix, shown on the map, and nothing goes until Send.
    var locating by remember(chatId) { mutableStateOf<Job?>(null) }
    var foundLocation by remember(chatId) { mutableStateOf<TaoLocation?>(null) }
    var locationOff by remember { mutableStateOf(false) }
    fun locate() {
        if (!taoLocationEnabled(context)) { locationOff = true; return }
        locating = scope.launch {
            try {
                val fix = taoCurrentLocation(context)
                if (fix == null) notice = context.getString(R.string.location_unavailable)
                else foundLocation = TaoLocation.fix(fix.latitude, fix.longitude, fix.accuracy.takeIf { fix.hasAccuracy() }, fix.time)
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { notice = context.getString(R.string.location_unavailable) }
            finally { locating = null }
        }
    }
    // Precise or approximate, as the person allows: either is enough, an approximate point is shared as one.
    val locationPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { granted ->
        if (granted.values.any { it }) locate() else settingsNotice = context.getString(R.string.location_denied)
    }

    // Voice notes: one player for the chat, one recording for each composer (the chat's, a thread's).
    val voicePlayer = remember { TaoVoicePlayer(context) }
    DisposableEffect(voicePlayer) { onDispose { voicePlayer.release() } }
    val recording = rememberTaoVoiceRecording("chat/$chatId/${threadRootId.orEmpty()}",
        onRecorded = { bytes ->
            // A voice note sent with the reply bar up quotes, as the text would (docs/client.md "Replies").
            val replyToId = repository.composer(chatId, threadRootId).replyToId
            if (replyToId != null) updateComposer { it.endReply() }
            repository.sendVoiceNote(chatId, threadRootId, bytes, replyToId)
        },
        onError = { notice = it })
    val microphone = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) recording.showHint(context.getString(R.string.voice_hold_to_record))
        else settingsNotice = context.getString(R.string.voice_mic_denied)
    }
    fun microphoneGranted(): Boolean {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) return true
        microphone.launch(Manifest.permission.RECORD_AUDIO)
        return false
    }

    BackHandler {
        if (inThread) scope.launch { repository.closeThread() } else onBack()
    }

    /**
     * Puts timeline row `index` with its middle `fromTop` down the viewport, as far as the list
     * scrolls — a row near the oldest end stops where the list does. A reversed list measures
     * from its bottom: a row's top edge sits at its offset plus its size.
     */
    suspend fun showRow(index: Int, fromTop: Float) {
        listState.scrollToItem(index)
        val info = listState.layoutInfo
        val row = info.visibleItemsInfo.firstOrNull { it.index == index } ?: return
        val visible = info.viewportEndOffset - info.viewportStartOffset
        val wanted = if (row.size >= visible) info.viewportEndOffset - row.size
            else info.viewportEndOffset - (visible * fromTop).toInt() - row.size / 2
        listState.scrollBy((row.offset - wanted).toFloat())
    }
    suspend fun showBand(index: Int) = showRow(index, 0.3f)
    // The capsule that floats over the top edge (§4.7.6 G-03): what is brought to that edge starts below it.
    val capsuleHeight = with(LocalDensity.current) { 40.dp.roundToPx() }
    // A long text was opened and goes on below the screen: until the person is back at the latest
    // message, the list does not follow new ones (docs/client-ui.md §4.9.2).
    var readingOpened by remember(chatId, inThread) { mutableStateOf(false) }
    LaunchedEffect(readingOpened) {
        if (!readingOpened) return@LaunchedEffect
        withFrameNanos { } // The opened row is laid out by then.
        snapshotFlow { listState.canScrollBackward }.first { !it }
        readingOpened = false
    }
    /**
     * Show More and Show Less, with the row's first line kept where it is. A reversed list holds its
     * rows by their bottom edges, so the row would grow and shrink at its top: the row above it is
     * asked to stand where it stands. Folding also brings a beginning above the screen back into view.
     */
    fun showWholeText(item: TaoTimelineItem.Message, open: Boolean) {
        val info = listState.layoutInfo
        repository.setTextOpen(item.message.messageId, open)
        val row = info.visibleItemsInfo.firstOrNull { it.key == item.key } ?: return
        val top = row.offset + row.size
        listState.requestScrollToItem(row.index + 1, -(if (open) top else minOf(top, info.viewportEndOffset - capsuleHeight)))
        readingOpened = open
    }
    // Where the chat opens (docs/client-ui.md §4.7.6 "Open position"): a message asked for wins (the
    // effect below), then where the person left it this session, then its unread band, else the
    // latest message. A thread opens at its newest reply.
    var positioned by remember(chatId, inThread) { mutableStateOf(false) }
    LaunchedEffect(chatId, inThread, timeline.isNotEmpty()) {
        if (timeline.isEmpty() || positioned || state.scrollTarget?.contactId == chatId) return@LaunchedEffect
        val saved = if (inThread) null else repository.readingPosition(chatId)
        // A saved row that is gone falls back to a first visit's position.
        val restored = saved?.key?.let { key -> timeline.indexOfFirst { it.key == key }.takeIf { it >= 0 } }
        val band = timeline.indexOf(TaoTimelineItem.Band).takeIf { it >= 0 && !inThread }
        when {
            saved != null && saved.key == null -> listState.scrollToItem(0)
            restored != null -> { listState.scrollToItem(restored, saved?.offset ?: 0); readingOpened = restored <= 2 }
            band != null -> showBand(band)
            else -> listState.scrollToItem(0)
        }
        // Only now: the latest message's follow must not take the opening scroll over.
        positioned = true
    }
    // A message asked for — a pin, a search result — is brought into view and flashes (§4.7.6 "Scroll to a message").
    val target = state.scrollTarget?.takeIf { it.contactId == chatId }
    LaunchedEffect(target, timeline) {
        val wanted = target ?: return@LaunchedEffect
        val index = timeline.indexOfFirst { it is TaoTimelineItem.Message && it.message.messageId == wanted.messageId }
        if (index < 0) return@LaunchedEffect
        showRow(index, 0.5f)
        positioned = true
        highlighted = wanted.messageId
        repository.consumeScrollTarget(wanted)
    }
    // Where the person reads, kept for this session each time they leave the list at rest, and as
    // the chat or its timeline (for a thread) goes. Near the latest message is following it.
    fun rememberReadingPosition() {
        val bottom = listState.layoutInfo.visibleItemsInfo.firstOrNull() ?: return
        repository.setReadingPosition(chatId,
            if (listState.firstVisibleItemIndex <= 2 && !readingOpened) TaoReadingPosition(null)
            else TaoReadingPosition(bottom.key as? String, listState.firstVisibleItemScrollOffset))
    }
    LaunchedEffect(chatId, inThread) {
        if (inThread) return@LaunchedEffect
        snapshotFlow { listState.isScrollInProgress }.drop(1).collect { scrolling -> if (!scrolling && positioned) rememberReadingPosition() }
    }
    DisposableEffect(chatId, inThread) { onDispose { if (!inThread && positioned) rememberReadingPosition() } }
    // A new message at the bottom stays in view while the list is at the bottom, and our own always does.
    val newest = (timeline.firstOrNull() as? TaoTimelineItem.Message)?.message
    LaunchedEffect(newest?.messageId, newest?.text?.length) {
        if (newest != null && positioned && ((listState.firstVisibleItemIndex <= 1 && !readingOpened) || (newest.outgoing && newest.status == "pending"))) {
            listState.animateScrollToItem(0)
        }
    }
    val showJump by remember { derivedStateOf { listState.firstVisibleItemIndex > 2 || (readingOpened && listState.canScrollBackward) } }
    // The jump button counts the roots that arrive while the person reads further up, and goes to an
    // unread band below them first, until it has been on screen (§4.7.6 "Jump to latest").
    var jumpBaseline by remember(chatId, inThread) { mutableStateOf<Int?>(null) }
    LaunchedEffect(showJump, chatId, inThread) { jumpBaseline = if (showJump) messages.size else null }
    val bandIndex = remember(timeline) { timeline.indexOf(TaoTimelineItem.Band) }
    var bandSeen by remember(chatId) { mutableStateOf(false) }
    LaunchedEffect(bandIndex) {
        if (bandIndex < 0) return@LaunchedEffect
        snapshotFlow { listState.layoutInfo.visibleItemsInfo.any { it.index == bandIndex } }.first { it }
        bandSeen = true
    }
    // The day being read floats over the top edge once its own capsule has scrolled away (§4.7.6 G-03).
    val sectionDays = remember(timeline) { taoSectionDays(timeline) }
    val floatingDay by remember(timeline, sectionDays, capsuleHeight) {
        derivedStateOf {
            val info = listState.layoutInfo
            taoFloatingDay(info.visibleItemsInfo.mapNotNull { item ->
                val day = sectionDays.getOrNull(item.index) ?: return@mapNotNull null
                // A reversed list measures from its bottom: the top edge is the viewport's end.
                TaoVisibleRow(day, timeline[item.index] is TaoTimelineItem.Day, info.viewportEndOffset - item.offset - item.size, info.viewportEndOffset - item.offset)
            }, capsuleHeight)
        }
    }
    val online = contact.accountId in state.onlineBots
    val status = taoChatStatus(offline = !state.online && state.status.isNotBlank(), updating = taoIsUpdating(state), typing = state.openTyping,
        waiting = chatId in state.waitingFor, bot = contact.isBot, botOnline = online)

    Scaffold(
        containerColor = colors.paper,
        topBar = {
            TopAppBar(
                expandedHeight = taoTopBarHeight(),
                colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.paper),
                navigationIcon = {
                    if (inThread || !embedded) IconButton(onClick = { if (inThread) scope.launch { repository.closeThread() } else onBack() }) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = stringResource(R.string.back))
                    }
                },
                title = {
                    // The header is one button that opens Contact Info (docs/client-ui.md §4.7.2), outside a thread.
                    val info = onContactInfo?.takeIf { !inThread && contact.kind != "system" && (!we || state.supportsChatMute) }
                    // A group's header has no status line (docs/group-chats.md §6.3).
                    Row(Modifier.then(if (info == null) Modifier else Modifier.clip(RoundedCornerShape(8.dp))
                        .clickable(onClickLabel = stringResource(R.string.contact_info_action), onClick = info)),
                        verticalAlignment = Alignment.CenterVertically) {
                        if (!inThread) TaoAvatar(contact, 36.dp, online = online)
                        Column(Modifier.padding(start = if (inThread) 0.dp else 10.dp)) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text(if (inThread) stringResource(R.string.thread_title) else contact.shownName(), fontWeight = FontWeight.SemiBold,
                                    fontSize = 17.sp, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                                if (!inThread && chatId in state.muted) TaoMutedBell(Modifier.padding(start = 6.dp))
                            }
                            // The status line (docs/client-ui.md §4.7.2): the connection, typing, waiting, the bot's presence.
                            val subtitle = if (group != null && !inThread) null else when (status.takeIf { !inThread }) {
                                null -> if (inThread) contact.shownName() else null
                                TaoChatStatus.OFFLINE, TaoChatStatus.UPDATING -> null
                                TaoChatStatus.TYPING -> stringResource(R.string.typing)
                                TaoChatStatus.WAITING -> stringResource(R.string.waiting_for_accept, contact.displayName)
                                TaoChatStatus.BOT_ONLINE -> stringResource(R.string.bot_online)
                                TaoChatStatus.BOT -> stringResource(R.string.bot_badge)
                            }
                            // docs/protocol.md "Account trust": a server-trusted bot's resting words wear 🤖 ("🤖 Bot · online").
                            val serverBot = !inThread && taoHeaderMarksServerBot(contact.serverReads, status)
                            val serverBotWords = stringResource(R.string.server_bot)
                            if (subtitle != null) Text(taoServerBotMarked(subtitle, serverBot), fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
                                color = if (status == TaoChatStatus.TYPING && !inThread) colors.accentText else colors.incomingSecondary,
                                modifier = if (serverBot) Modifier.semantics { contentDescription = "$subtitle, $serverBotWords" } else Modifier)
                            else if (!inThread) TaoConnectionLine(state)
                        }
                    }
                },
                actions = {
                    if (!inThread && state.recentThreads.isNotEmpty()) Box {
                        // The accent dot while a thread has replies nobody has seen (§4.7.2).
                        val threadsLabel = stringResource(R.string.threads)
                        val newReplies = stringResource(R.string.new_replies)
                        IconButton(onClick = { threadsMenu = true }) {
                            Box {
                                Icon(TaoIcons.Thread, contentDescription = if (state.threadNotices.isEmpty()) threadsLabel else "$threadsLabel, $newReplies")
                                if (state.threadNotices.isNotEmpty()) TaoNoticeDot(Modifier.align(Alignment.TopEnd).offset(x = 4.dp, y = (-2).dp))
                            }
                        }
                        TaoThreadsMenu(threadsMenu, state.recentThreads, state.threadNotices, onDismiss = { threadsMenu = false }) { root ->
                            threadsMenu = false
                            scope.launch { repository.openThread(root) }
                        }
                    }
                    if (!inThread) TaoCallHeaderButton(state, contact, repository)
                    // Talk (§4.7.2): the walkie, after Threads; a thread has none, nor has We or a group.
                    if (!inThread && !shared) {
                        val talk = LocalTaoWalkie.current
                        TaoTalkButton { talk(chatId) }
                    }
                }
            )
        },
        bottomBar = {
            if (we && !state.weMember) TaoWeReadOnly()
            // docs/group-chats.md §6.3: out of the group or archived, read-only; another admin's group waits for Accept Admin.
            else if (group != null && (!group.member || group.archived)) TaoGroupReadOnlyBar(archived = group.member && group.archived)
            else if (group != null && group.foreignAdmin) TaoGroupForeignAdminBar(group, onCompare = { onContactInfo?.invoke() }) {
                scope.launch { repository.acceptGroupAdmin(chatId) }
            }
            // docs/client-ui.md §4.22.4: the chat of a blocked contact has no composer, only Unblock.
            else if (blocked && !we) TaoBlockedComposerBar(contact.displayName) { scope.launch { repository.unblock(chatId) } }
            // docs/client-ui.md §4.22.7: a frozen contact's chat has no composer and nothing to press.
            else if (frozen && !we) TaoFrozenComposerBar()
            // docs/client.md "Key pinning and the safety code": no composer while the contact's offered key is held aside.
            // An account with no signed key yet (docs/client.md "Key pinning and the safety code") waits the same way.
            else if (contact.pendingKeys != null) TaoKeyChangedBar(contact.displayName, unsigned = contact.pendingKeys.unsigned, onCompare = onContactInfo) {
                scope.launch { repository.acceptPendingKeys(chatId) }
            }
            else Column {
            // docs/client.md "Key rotation": the contact reissued its keys; said over the composer until OK.
            if (contact.keysReissuedAt != null && !we && group == null) TaoKeysReissuedNote(contact.displayName) {
                scope.launch { repository.dismissKeysReissued(chatId) }
            }
            if (group != null) {
                // The `@` suggestion and the line that says the bot will read this (docs/group-chats.md §5.4, §6.3).
                val draft = field.text.toString()
                taoMentionQuery(draft)?.let { query ->
                    TaoMentionSuggestions(group.members, query) { member -> field.setTextAndPlaceCursorAtEnd(taoInsertMention(draft, member.name)) }
                }
                group.members.firstOrNull { it.isBot }?.let { bot ->
                    val root = state.openThread
                    val inBotThread = root != null && (root.authorId == bot.accountId || bot.accountId in root.addressedTo)
                    if (inBotThread || taoGroupMentions(draft, listOf(bot.accountId to bot.name)).isNotEmpty()) TaoGroupBotLine(bot.name)
                }
            }
            TaoComposer(
                field = field,
                editing = editing,
                onCancelEdit = ::endEdit,
                replying = replyBar,
                onCancelReply = ::cancelReply,
                staged = staged,
                sendingFile = send.sending,
                preparingVideo = send.preparing,
                onRemoveStaged = ::unstage,
                linkPreview = { TaoComposerLinkPreview(field.text.toString(), TaoComposerKey(chatId, threadRootId), repository.linkPreviews) },
                onCamera = {
                    when {
                        !hasRoom() -> {}
                        ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED -> openCamera()
                        else -> cameraPermission.launch(Manifest.permission.CAMERA)
                    }
                },
                onVideoCamera = {
                    when {
                        !hasRoom() -> {}
                        ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED -> openVideoCamera()
                        else -> videoCameraPermission.launch(Manifest.permission.CAMERA)
                    }
                },
                onPhotos = {
                    val room = composer.room
                    when {
                        !hasRoom() -> {}
                        room == 1 -> photo.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo))
                        else -> photos.launch(PickVisualMediaRequest.Builder().setMediaType(ActivityResultContracts.PickVisualMedia.ImageAndVideo)
                            .setMaxItems(room).build())
                    }
                },
                onFiles = { if (hasRoom()) picker.launch(arrayOf("*/*")) },
                onLocation = {
                    if (taoLocationGranted(context)) locate()
                    else locationPermission.launch(arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION))
                },
                onPasteMedia = pasteMedia,
                recording = recording,
                onMicPress = { microphoneGranted().also { if (it) { voicePlayer.stop(); recording.press() } } },
                onMicToggle = { if (recording.active || microphoneGranted()) { voicePlayer.stop(); recording.toggle() } },
                onSend = {
                    val text = field.text.toString()
                    val editTarget = editing
                    val replyToId = composer.replyToId
                    val composerKey = TaoComposerKey(chatId, threadRootId)
                    val noLinkPreview = editTarget == null && repository.linkPreviews.asksForNone(composerKey, text)
                    when {
                        // Saving the edit gives the field back the draft it interrupted, as Cancel does.
                        editTarget != null -> { endEdit(); scope.launch { repository.editMessage(editTarget, text) } }
                        // Everything staged goes with the text; the repository empties the composer once it went.
                        staged.isNotEmpty() -> scope.launch { repository.sendComposer(chatId, threadRootId, text, noLinkPreview) }
                        text.isNotBlank() -> {
                            field.clearText()
                            repository.linkPreviews.forgetRemoval(composerKey)
                            if (replyToId != null) updateComposer { it.endReply() }
                            scope.launch { repository.sendMessage(text, replyToId, noLinkPreview) }
                        }
                    }
                }
            )
            }
        }
    ) { padding ->
        CompositionLocalProvider(LocalTaoVoicePlayer provides voicePlayer) {
        BoxWithConstraints(Modifier.fillMaxSize().padding(padding)) {
            val bubbleMax = maxWidth * 0.8f
            val textSize = rememberTaoMessageTextSize()
            val viewportHeight = maxHeight
            Column(Modifier.fillMaxSize()) {
                if (!inThread) TaoLiveLocationBar(repository, chatId)
                // docs/group-chats.md §4.2: a member's key changed — over the timeline, and only their copies wait.
                group?.changedKeys?.firstOrNull()?.takeIf { group.writable }?.let { member ->
                    TaoGroupKeyBanner(member, onCompare = { onContactInfo?.invoke() }) { scope.launch { repository.acceptMemberKeys(member.accountId) } }
                }
                if (!inThread) TaoChatTopStack(
                    state, chatId, repository, pinPending = pinPending != null, viewportHeight = viewportHeight,
                    onJumpToPin = { pin -> scope.launch { repository.jumpToPin(chatId, pin) } },
                    onUnpin = { pin -> pinPending = pinIds; scope.launch { repository.unpin(chatId, pin) } },
                    onShowAllPinned = onContactInfo,
                    onBannerButton = { button ->
                        val instance = button.miniAppInstanceId
                        if (instance != null) scope.launch {
                            try { miniAppLaunch = repository.launchMiniApp(instance, button.title, botAccountId = chatId.takeUnless(::taoIsSharedChat)) }
                            catch (error: Exception) { notice = error.message ?: context.getString(R.string.mini_app_failed) }
                        } else scope.launch { repository.pressBannerButton(chatId, button) }
                    }
                )
                // Pull to refresh (docs/client-ui.md §4.7.6): one synchronization, said as "Up to date" or "N new messages".
                PullToRefreshBox(
                    isRefreshing = refreshing,
                    onRefresh = { scope.launch { refreshing = true; try { repository.refresh() } finally { refreshing = false } } },
                    modifier = Modifier.weight(1f).fillMaxWidth()
                ) {
                    LazyColumn(
                        state = listState,
                        reverseLayout = true,
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 10.dp)
                    ) {
                        items(timeline, key = { it.key }, contentType = { it::class }) { item ->
                            when (item) {
                                is TaoTimelineItem.Day -> TaoDaySeparator(item.day)
                                TaoTimelineItem.Band -> TaoUnreadBand(threadReplies = state.openBandIsThreadReply)
                                is TaoTimelineItem.System -> TaoGroupSystemLine(item.event)
                                is TaoTimelineItem.Message -> TaoMessageTextSizeScope(textSize) { TaoMessageRow(
                                    item = item,
                                    state = state,
                                    contact = contact,
                                    author = item.message.authorId?.takeIf { item.first }?.let { id -> state.weNames[id] ?: taoShortAccount(id) },
                                    authorBot = group != null && item.message.authorId != null && item.message.authorId == group.botAccountId,
                                    repository = repository,
                                    bubbleMax = bubbleMax,
                                    inThread = inThread,
                                    canThread = canThread(item.message),
                                    swipeReply = canDefaultReply(item.message),
                                    quote = state.openQuotes[item.message.messageId]?.let { quote ->
                                        TaoQuoteView(quote.authorAccountId?.let(::authorName), taoQuoteLine(quote, replyWords, contactWord), quote.notFound)
                                    },
                                    onQuote = { scope.launch { repository.showQuoted(item.message) } },
                                    onSwipeReply = { replyByDefault(item.message) },
                                    highlighted = highlighted == item.message.messageId,
                                    onLongPress = { menuFor = item.message },
                                    onWholeText = { open -> showWholeText(item, open) },
                                    onButton = { button ->
                                        val instance = button.miniAppInstanceId
                                        if (instance != null) scope.launch {
                                            val bot = if (taoIsSharedChat(contact.accountId)) item.message.authorId else contact.accountId
                                            try { miniAppLaunch = repository.launchMiniApp(instance, button.title, botAccountId = bot) }
                                            catch (error: Exception) { notice = error.message ?: context.getString(R.string.mini_app_failed) }
                                        } else scope.launch { repository.pressButton(item.message, button) }
                                    },
                                    onReaction = { emoji -> scope.launch { repository.toggleReaction(item.message, emoji) } },
                                    onSecret = { secretFor = item.message },
                                    onThread = { scope.launch { repository.openThread(item.message) } },
                                    onRetry = { scope.launch { repository.retry(item.message) } }
                                ) }
                            }
                        }
                        if (messages.isEmpty()) item(key = "empty") {
                            TaoEmptyChat(contact, loading = !state.historyLoaded, modifier = Modifier.fillParentMaxHeight())
                        }
                    }
                    TaoFloatingDay(floatingDay, Modifier.align(Alignment.TopCenter).padding(top = 6.dp))
                    // The reply pill stacks above the jump button: the top belongs to the pins and the banner.
                    Column(Modifier.align(Alignment.BottomEnd).padding(12.dp), horizontalAlignment = Alignment.End,
                        verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        val notices = state.threadNotices.values.sum()
                        if (!inThread && notices > 0) TaoThreadNoticePill(notices) { scope.launch { repository.jumpToThreadNotice() } }
                        if (showJump) TaoJumpButton(taoJumpCount(jumpBaseline, messages.size)) {
                            scope.launch {
                                val to = taoJumpTarget(bandIndex.takeIf { !inThread }, listState.firstVisibleItemIndex, bandSeen)
                                if (to > 0) { bandSeen = true; showBand(to) } else listState.animateScrollToItem(0)
                            }
                        }
                    }
                }
            }
        }
        }
    }

    menuFor?.let { message ->
        // A We one is no longer in, or a group one cannot write to, is read-only: nothing to answer, react with or edit there.
        val readOnly = (we && !state.weMember) || (group != null && !group.writable)
        val items = taoMessageMenuItems(message, canThread(message), inThread, aiGateway = state.supportsAIGateway,
            pinned = taoPinFor(message, state.openPins) != null,
            canDelete = taoCanDelete(message, contact.kind, state.supportsMessageDelete, state.weMember, groupMember = group?.member == true),
            canReply = canQuote(message), defaultReply = defaultReply(message), canWatch = { links?.canWatch(it) == true }) { TaoInlineImages.loaded(it) != null }
            .let { if (readOnly) it.copy(edit = false) else it }
            .copy(report = state.supportsReports && taoReportedAccount(message, state.accountId) != null)
        TaoMessageMenu(
            message = message,
            items = items,
            ownAccountId = state.accountId,
            we = shared,
            canReact = !readOnly,
            onDismiss = { menuFor = null },
            onReaction = { emoji -> menuFor = null; scope.launch { repository.toggleReaction(message, emoji) } }
        ) { action ->
            menuFor = null
            // What needs the file's bytes runs off the main thread; a failure is said once, in the snackbar.
            fun withFile(block: suspend () -> Unit) {
                scope.launch {
                    try { block() }
                    catch (cancelled: CancellationException) { throw cancelled }
                    catch (_: Exception) { repository.notify(context.getString(R.string.event_file_failed)) }
                }
            }
            when (action) {
                TaoMessageAction.DETAILS -> detailsFor = message
                TaoMessageAction.REPLY -> startReply(message)
                TaoMessageAction.REPLY_IN_THREAD -> scope.launch { repository.openThread(message) }
                TaoMessageAction.FORWARD -> forwardFor = message
                TaoMessageAction.COPY -> items.text?.let { taoCopy(context, "Message", it) }
                TaoMessageAction.SELECT_TEXT -> selectText = items.text
                TaoMessageAction.COPY_IMAGE -> items.copyImage?.let { image -> withFile { taoCopyImage(context, taoMenuImageFile(repository, message, image)) } }
                TaoMessageAction.COPY_VIDEO -> items.copyVideo?.let { video -> withFile { taoCopyAttachments(context, repository, message, listOf(video), "Video") } }
                TaoMessageAction.COPY_ALBUM -> withFile { taoCopyAttachments(context, repository, message, items.album, "Album") }
                TaoMessageAction.COPY_LINK -> items.link?.let { taoCopy(context, "Link", it) }
                TaoMessageAction.OPEN_LINK -> items.webLink?.let { try { links?.openOutside(it) ?: uris.openUri(it) } catch (_: IllegalArgumentException) { } }
                TaoMessageAction.WATCH_LINK -> items.webLink?.let { links?.openUri(it) }
                TaoMessageAction.COPY_TRANSCRIPT -> items.transcript?.let { taoCopy(context, "Transcript", it) }
                TaoMessageAction.COPY_CODE -> items.code?.let { taoCopy(context, "Code", it) }
                TaoMessageAction.TRANSLATE -> items.text?.let { aiRequest = TaoAIAction.TRANSLATE to it }
                TaoMessageAction.EXTRACT_TASKS -> items.text?.let { aiRequest = TaoAIAction.EXTRACT_TASKS to it }
                TaoMessageAction.EDIT -> { updateComposer { it.beginEdit(message) }; field.setTextAndPlaceCursorAtEnd(message.text) }
                TaoMessageAction.RETRY -> scope.launch { repository.retry(message) }
                TaoMessageAction.TOGGLE_PIN -> { pinPending = pinIds; scope.launch { repository.togglePin(message) } }
                TaoMessageAction.SHARE -> withFile {
                    val attachment = taoShareAttachment(message)
                    val image = items.image
                    when {
                        attachment != null -> taoShareFile(context, taoAttachmentFile(repository, message, attachment))
                        image != null -> taoShareFile(context, taoMenuImageFile(repository, message, image), items.link)
                    }
                }
                TaoMessageAction.DELETE -> deleteFor = message
                TaoMessageAction.REPORT -> taoReportedAccount(message, state.accountId)?.let { reported ->
                    val name = if (shared) state.weNames[reported] ?: taoShortAccount(reported) else contact.displayName
                    reportFor = TaoReportTarget(reported, name, chatId = chatId, message = message)
                }
                TaoMessageAction.SAVE_IMAGE -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val image = items.image
                    val video = items.video
                    if (image != null || video != null) withFile {
                        taoSaveToGallery(context, if (image != null) taoMenuImageFile(repository, message, image) else taoAttachmentFile(repository, message, checkNotNull(video)))
                        repository.notify(context.getString(R.string.event_saved_to_gallery))
                    }
                }
            }
        }
    }
    reportFor?.let { target -> TaoReportSheet(repository, target, state.supportsBlocks) { reportFor = null } }
    deleteFor?.let { message ->
        // A root takes its thread: the question says how many replies go with it.
        val replies = if (message.threadRootId == null) state.replyCounts[message.messageId] ?: 0 else 0
        TaoDeleteMessageDialog(contact.kind, contact.displayName, replies, onDismiss = { deleteFor = null }) {
            deleteFor = null
            scope.launch { repository.deleteMessage(message) }
        }
    }
    detailsFor?.let { TaoMessageDetailsDialog(it) { detailsFor = null } }
    selectText?.let { TaoSelectTextDialog(it) { selectText = null } }
    aiRequest?.let { (action, text) -> TaoAIResultSheet(action, text, repository) { aiRequest = null } }
    forwardFor?.let { message ->
        TaoForwardPicker(state, message, onDismiss = { forwardFor = null }) { target ->
            forwardFor = null
            scope.launch { repository.forwardMessage(message, target) }
        }
    }
    secretFor?.let { message ->
        TaoSecretRequestDialog(message, contact, onDismiss = { secretFor = null }) { secret ->
            secretFor = null
            // docs/protocol.md "Account trust": the operator of the server reads a secret sent to a server-trusted bot — asked first.
            if (taoSecretNeedsServerConsent(contact)) secretToServer = message to secret
            else scope.launch { repository.answerSecret(message, secret) }
        }
    }
    secretToServer?.let { (message, secret) ->
        AlertDialog(
            onDismissRequest = { secretToServer = null },
            title = { Text(stringResource(R.string.secret_server_reads_title)) },
            text = { Text(stringResource(R.string.secret_server_reads_question)) },
            confirmButton = { TextButton(onClick = { secretToServer = null; scope.launch { repository.answerSecret(message, secret) } }) {
                Text(stringResource(R.string.send))
            } },
            dismissButton = { TextButton(onClick = { secretToServer = null }) { Text(stringResource(R.string.cancel)) } }
        )
    }
    miniAppLaunch?.let { launch -> TaoMiniAppDialog(launch, repository) { miniAppLaunch = null } }
    locating?.let { job -> TaoLocatingDialog(onCancel = { job.cancel() }) }
    foundLocation?.let { location ->
        TaoLocationConfirmDialog(location, repository, onDismiss = { foundLocation = null },
            onSend = {
                foundLocation = null
                val replyToId = composer.replyToId
                if (replyToId != null) updateComposer { it.endReply() }
                scope.launch { repository.sendLocation(location, chatId, replyToId) }
            },
            // docs/client.md "Live locations": a direct chat with a person or a bot, not a thread.
            onShareLive = if (!inThread && repository.canShareLiveLocation(chatId)) ({ period ->
                foundLocation = null
                scope.launch { repository.startLiveLocation(location, period, chatId, contact?.displayName.orEmpty()) }
            }) else null)
    }
    if (locationOff) TaoLocationOffDialog { locationOff = false }
    if (!LocalTaoWalkieOpen.current) send.failure?.let { text ->
        fun dismiss() = repository.dismissSendFailure(chatId, threadRootId)
        AlertDialog(onDismissRequest = ::dismiss, confirmButton = { TextButton(onClick = ::dismiss) { Text(stringResource(R.string.ok)) } },
            text = { Text(text) })
    }
    notice?.let { text ->
        AlertDialog(onDismissRequest = { notice = null }, confirmButton = { TextButton(onClick = { notice = null }) { Text(stringResource(R.string.ok)) } },
            text = { Text(text) })
    }
    settingsNotice?.let { text ->
        AlertDialog(onDismissRequest = { settingsNotice = null }, text = { Text(text) },
            confirmButton = { TextButton(onClick = { settingsNotice = null; taoOpenAppSettings(context) }) { Text(stringResource(R.string.open_settings)) } },
            dismissButton = { TextButton(onClick = { settingsNotice = null }) { Text(stringResource(R.string.cancel)) } })
    }
    LaunchedEffect(highlighted) { if (highlighted != null) { delay(1_200); highlighted = null } }
}

@Composable
private fun TaoDaySeparator(day: LocalDate) {
    Box(Modifier.fillMaxWidth().padding(vertical = 10.dp).semantics { heading() }, contentAlignment = Alignment.Center) { TaoDayCapsule(day) }
}

/** The band where reading stopped; a run that began with a thread reply sits above its root and says so (§4.7.6). */
@Composable
private fun TaoUnreadBand(threadReplies: Boolean) {
    Box(Modifier.fillMaxWidth().padding(vertical = 8.dp).background(TaoTheme.colors.unreadBandFill).padding(vertical = 4.dp),
        contentAlignment = Alignment.Center) {
        Text(stringResource(if (threadReplies) R.string.new_thread_replies else R.string.unread_messages), fontSize = 12.sp,
            fontWeight = FontWeight.SemiBold, color = TaoTheme.colors.accentText)
    }
}

/** The accent dot of a thread with replies nobody has seen. */
@Composable
private fun TaoNoticeDot(modifier: Modifier = Modifier) {
    Box(modifier.size(8.dp).clip(CircleShape).background(TaoTheme.colors.accentFill))
}

@OptIn(ExperimentalFoundationApi::class, ExperimentalLayoutApi::class)
@Composable
private fun TaoMessageRow(
    item: TaoTimelineItem.Message,
    state: TaoAppState,
    contact: TaoContact,
    /** In We and a group, the name over the first bubble of someone's run (docs/client-ui.md §4.17.1). */
    author: String?,
    /** That author is the group's bot: the Bot badge by the name (docs/group-chats.md §6.3). */
    authorBot: Boolean = false,
    repository: TaoRepository,
    bubbleMax: Dp,
    inThread: Boolean,
    canThread: Boolean,
    /** The swipe does the chat's default reply (docs/client.md "Replies"). */
    swipeReply: Boolean,
    /** The quote this reply starts with, when it shows one. */
    quote: TaoQuoteView?,
    onQuote: () -> Unit,
    onSwipeReply: () -> Unit,
    highlighted: Boolean,
    onLongPress: () -> Unit,
    /** Show More (true) or Show Less under a long text (docs/client-ui.md §4.9.2). */
    onWholeText: (Boolean) -> Unit,
    onButton: (TaoMessageButton) -> Unit,
    onReaction: (String) -> Unit,
    onSecret: () -> Unit,
    onThread: () -> Unit,
    onRetry: () -> Unit
) {
    val message = item.message
    val colors = TaoTheme.colors
    val outgoing = message.outgoing
    // docs/client.md "Blocking and reporting": in We and groups a blocked member's message is kept, collapsed until tapped.
    var revealed by rememberSaveable(message.messageId) { mutableStateOf(false) }
    if (!revealed && TaoBlockList.collapses(message, state.accountId, state.blocked)) {
        TaoBlockedMessageRow(top = if (item.first) 8.dp else 2.dp) { revealed = true }
        return
    }
    val parsed = remember(message.text) { TaoParsedMessage.parse(message.text) }
    // A Mini App's button only from a bot.
    val buttons = remember(parsed, authorBot, contact.kind) {
        taoOfferedButtons(parsed.buttons, taoAuthorIsBot(message, contact, groupBot = message.authorId.takeIf { authorBot }))
    }
    val jumbo = remember(parsed.text, quote != null) {
        if (quote == null && message.attachments.isEmpty() && message.secretRequest == null && message.contactCard == null && message.location == null && message.callSummary == null) TaoMarkdown.jumboEmojiCount(parsed.text) else 0
    }
    val replies = if (inThread) 0 else state.replyCounts[message.messageId] ?: 0
    // A short one-line text keeps its time beside it, not on a line of its own.
    val inlineFooter = jumbo == 0 && message.attachments.isEmpty() && message.secretRequest == null && message.contactCard == null && message.location == null &&
        !message.streaming && message.callSummary == null &&
        parsed.text.isNotEmpty() && '\n' !in parsed.text && parsed.text.length <= 28 && TaoMarkdown.isPlain(parsed.text)
    // docs/client-ui.md §4.9.2: a long text starts folded; one that is written on this screen stays open when it ends.
    val columns = taoTextColumns(bubbleMax - 24.dp)
    val long = remember(parsed.text, columns, message.streaming, message.location == null) {
        !message.streaming && message.location == null && TaoLongText.folds(parsed.text, columns)
    }
    val whole = !long || repository.isTextOpen(message.messageId)
    if (message.streaming) LaunchedEffect(message.messageId) { repository.setTextOpen(message.messageId, true) }
    val foldAction = if (long) stringResource(taoTextFoldLabel(whole)) else null
    Column(
        Modifier.fillMaxWidth().padding(top = if (item.first) 8.dp else 2.dp)
            .background(if (highlighted) colors.highlightFlash else Color.Transparent),
        horizontalAlignment = if (outgoing) Alignment.End else Alignment.Start
    ) {
        if (author != null) Row(Modifier.padding(start = 12.dp, end = 12.dp, bottom = 2.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(author, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingSecondary,
                maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
            if (authorBot) { Spacer(Modifier.width(6.dp)); TaoBotBadge() }
        }
        message.forwardedFrom?.let { origin ->
            val name = when (origin.accountId) {
                state.accountId -> stringResource(R.string.you)
                else -> state.contacts.firstOrNull { it.accountId == origin.accountId }?.displayName ?: origin.displayName
            }
            Row(Modifier.padding(horizontal = 6.dp, vertical = 2.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(TaoIcons.Forward, contentDescription = null, tint = colors.incomingSecondary, modifier = Modifier.size(14.dp))
                Text(stringResource(R.string.forwarded_from, name), fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
                    color = colors.incomingSecondary, modifier = Modifier.padding(start = 4.dp))
            }
        }
        // A double tap opens the thread, as on iOS; links, media and buttons inside answer a single tap at once.
        // The swipe does the chat's default reply (docs/client.md "Replies").
        TaoSwipeToReply(enabled = swipeReply, onCommit = onSwipeReply) { swipe ->
            val interaction = swipe.combinedClickable(onClick = {}, onLongClick = onLongPress, onDoubleClick = if (canThread) onThread else null)
            if (jumbo > 0) {
                Column(interaction.padding(horizontal = 4.dp), horizontalAlignment = if (outgoing) Alignment.End else Alignment.Start) {
                    Text(parsed.text, fontSize = if (jumbo == 1) 52.sp else 42.sp)
                    TaoFooter(message, onDark = false)
                }
            } else {
                val shape = taoBubbleShape(outgoing, item.first, item.last)
                val fill = if (outgoing) colors.outgoingBubble else colors.messageFill
                Column(
                    interaction
                        .then(if (foldAction == null) Modifier else Modifier.semantics {
                            customActions = listOf(CustomAccessibilityAction(foldAction) { onWholeText(!whole); true })
                        })
                        .widthIn(max = bubbleMax)
                        // Drawn in its shape, not clipped to it: with unequal corners Compose looks a touch up in the clip's path,
                        // which misses everything some 8000 px down, and Show Less and the links at a long text's end went dead.
                        .background(fill, shape)
                        .then(if (outgoing) Modifier else Modifier.border(0.5.dp, colors.incomingStroke, shape))
                        .padding(horizontal = 12.dp, vertical = 7.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    // A reply starts with its quote, a sibling of the text: one tap shows the original (§4.8.6a).
                    quote?.let { TaoQuoteBlock(it, outgoing, onQuote) }
                    if (message.streaming && parsed.text.isEmpty() && message.attachments.isEmpty()) {
                        TaoTypingDots(if (outgoing) colors.outgoingText else colors.incomingSecondary)
                    } else {
                        // Two or more photos and videos are one album; files and voice notes follow it as they always are.
                        val album = remember(message.attachments) { taoAlbumIndices(message.attachments) }
                        if (album.isNotEmpty()) TaoAlbum(repository, message, album, bubbleMax - 24.dp, onLongPress)
                        message.attachments.forEachIndexed { index, attachment ->
                            if (index in album) return@forEachIndexed
                            when {
                                taoIsImage(attachment) -> TaoImageAttachment(repository, TaoSharedItem(message, index), bubbleMax - 24.dp, onLongPress)
                                taoIsPlayableVideo(attachment) -> TaoVideoAttachment(repository, TaoSharedItem(message, index), bubbleMax - 24.dp, onLongPress)
                                attachment.kind == "audio" -> TaoVoiceNote(repository, message, index, attachment, outgoing)
                                else -> TaoAttachmentRow(repository, message, attachment, onLongPress)
                            }
                        }
                        // A contact card, its comment below it like a caption (docs/client-ui.md §4.9).
                        message.contactCard?.let { card -> TaoContactCardView(card, state, repository, outgoing, Modifier.widthIn(min = 220.dp)) }
                        // A location's text is its fallback line for clients that cannot draw it: the card says it all.
                        message.location?.let { location ->
                            TaoLocationCard(location, repository, outgoing, minOf(bubbleMax - 24.dp, 264.dp), onLongPress,
                                // docs/client.md "Live locations": the author's own running share stops here.
                                onStopLive = if (outgoing && location.live != null) ({ repository.stopLiveLocation(message) }) else null)
                        }
                        message.callSummary?.let { TaoCallSummaryHeader(it, if (outgoing) colors.outgoingText else colors.incomingText) }
                        if (!whole) TaoFoldedText(parsed.text, columns, outgoing, fill, onLongPress, owner = message)
                        else if (parsed.text.isNotEmpty() && !inlineFooter && message.location == null) TaoMarkdownText(parsed.text, outgoing, onLongPress = onLongPress, owner = message)
                        if (long) TaoTextFoldButton(whole, outgoing, onLongPress) { onWholeText(!whole) }
                        message.callSummary?.let {
                            TaoCallSummaryChips(it, message.contactId, state.openMessages, repository, if (outgoing) colors.outgoingText else colors.incomingText,
                                if (outgoing) colors.outgoingSecondary else colors.incomingSecondary)
                        }
                        if (inlineFooter) Row {
                            TaoMarkdownText(parsed.text, outgoing, Modifier.weight(1f, fill = false).alignBy(LastBaseline))
                            Spacer(Modifier.width(8.dp))
                            TaoFooter(message, onDark = outgoing, modifier = Modifier.alignBy(LastBaseline))
                        }
                        message.secretRequest?.let { request ->
                            val answered = request.requestId in state.answeredSecrets
                            TaoKeyboardButton(
                                title = stringResource(if (answered) R.string.secret_sent else R.string.secret_enter),
                                enabled = !answered && !outgoing, icon = { Icon(TaoIcons.Key, null, Modifier.size(16.dp), tint = colors.accentText) },
                                modifier = Modifier.widthIn(min = 180.dp), onClick = onSecret
                            )
                        }
                    }
                    if (!inlineFooter) TaoFooter(message, onDark = outgoing, modifier = Modifier.align(Alignment.End))
                    val link = remember(parsed.text, message.noLinkPreview, message.streaming) { taoPreviewedLink(message, parsed.text) }
                    if (link != null) TaoLinkPreviewCard(link, repository, outgoing, bubbleMax - 24.dp, onLongPress)
                }
            }
        }
        if (buttons.isNotEmpty()) {
            // Bot buttons answer a bot; in We nobody is there to press them for (docs/client-ui.md §4.17.1).
            TaoKeyboard(buttons, used = message.buttonsUsed, readOnly = outgoing || contact.kind == TaoWe.KIND || contact.kind == TaoGroups.KIND,
                width = bubbleMax, onButton = onButton)
        }
        if (message.reactions.isNotEmpty()) {
            val you = stringResource(R.string.reaction_you)
            val summaries = remember(message.reactions, state.contacts, state.weNames, state.accountId, you) {
                taoReactionSummaries(message.reactions, state.accountId, you) { id ->
                    // In We the reactors are members, contacts or not.
                    state.contacts.firstOrNull { it.accountId == id }?.displayName ?: state.weNames[id] ?: taoShortAccount(id)
                }
            }
            FlowRow(Modifier.padding(top = 4.dp).widthIn(max = bubbleMax), horizontalArrangement = Arrangement.spacedBy(4.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp)) {
                summaries.forEach { summary -> TaoReactionChip(summary) { onReaction(summary.emoji) } }
            }
        }
        if (replies > 0) {
            // "💬 3 Replies · 14:10 ›" with the accent dot while some of them are unseen (docs/client-ui.md §4.8.10).
            val count = pluralStringResource(R.plurals.thread_replies, replies, replies)
            val time = state.lastReplyAt[message.messageId]?.let(TaoTime::clock)
            val unseen = message.messageId in state.threadNotices
            val newReplies = stringResource(R.string.new_replies)
            Row(Modifier.heightIn(min = 40.dp).clip(RoundedCornerShape(8.dp)).clickable(onClick = onThread)
                .clearAndSetSemantics { contentDescription = listOfNotNull(count, time, newReplies.takeIf { unseen }).joinToString(", ") }
                .padding(horizontal = 6.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically) {
                Icon(TaoIcons.Thread, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(16.dp))
                Text(if (time == null) count else "$count · $time", fontSize = 13.sp, fontWeight = FontWeight.SemiBold,
                    color = colors.accentText, modifier = Modifier.padding(start = 4.dp))
                Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(16.dp))
                if (unseen) TaoNoticeDot(Modifier.padding(start = 2.dp))
            }
        }
        message.origin?.let { origin ->
            val caption = when (origin.surface) {
                "browser" -> stringResource(R.string.origin_browser)
                "web" -> stringResource(R.string.origin_web)
                else -> origin.label
            }
            if (caption != null) Row(Modifier.padding(horizontal = 6.dp, vertical = 2.dp), verticalAlignment = Alignment.CenterVertically) {
                if (origin.surface == "browser" || origin.surface == "web") Icon(TaoIcons.Globe, null, Modifier.size(13.dp), tint = colors.incomingSecondary)
                Text(caption, fontSize = 12.sp, color = colors.incomingSecondary, modifier = Modifier.padding(start = 3.dp))
            }
        }
        // docs/client-ui.md §4.22.4: refused by someone who blocked this account — said on a tap, no Retry.
        if (message.status == TAO_STATUS_BLOCKED) {
            val words = stringResource(R.string.blocked_by_peer, contact.displayName)
            Row(Modifier.clip(RoundedCornerShape(8.dp)).clickable { repository.notify(words) }.padding(6.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(TaoIcons.Error, contentDescription = null, tint = colors.danger, modifier = Modifier.size(16.dp))
                Text(stringResource(R.string.delivery_failed), color = colors.danger, fontSize = 13.sp, modifier = Modifier.padding(start = 4.dp))
            }
        }
        // docs/client-ui.md §4.22.7: refused because the contact is switched off — said on a tap, no Retry.
        if (message.status == TAO_STATUS_FROZEN) {
            val words = stringResource(R.string.frozen_peer)
            Row(Modifier.clip(RoundedCornerShape(8.dp)).clickable { repository.notify(words) }.padding(6.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(TaoIcons.Error, contentDescription = null, tint = colors.danger, modifier = Modifier.size(16.dp))
                Text(stringResource(R.string.delivery_failed), color = colors.danger, fontSize = 13.sp, modifier = Modifier.padding(start = 4.dp))
            }
        }
        if (message.status == "failed") {
            Row(Modifier.clip(RoundedCornerShape(8.dp)).clickable(onClick = onRetry).padding(6.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Filled.Refresh, contentDescription = null, tint = colors.danger, modifier = Modifier.size(16.dp))
                Text(stringResource(R.string.retry_send), color = colors.danger, fontSize = 13.sp, modifier = Modifier.padding(start = 4.dp))
            }
        }
    }
}

/**
 * A reaction chip (docs/client-ui.md §4.13): a tap toggles my reaction; a long press lists who
 * reacted — "You" first — with Remove My Reaction or Add (§4.14.7).
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TaoReactionChip(summary: TaoReactionSummary, onToggle: () -> Unit) {
    val colors = TaoTheme.colors
    var showing by remember { mutableStateOf(false) }
    val names = remember(summary.reactorNames) { ListFormatter.getInstance().format(summary.reactorNames) }
    val shape = RoundedCornerShape(11.dp)
    Box {
        Row(
            Modifier.clip(shape).background(if (summary.includesMe) colors.reactionChipMineFill else colors.reactionChipFill)
                .border(if (summary.includesMe) 1.dp else 0.5.dp, if (summary.includesMe) colors.reactionChipMineStroke else colors.incomingStroke, shape)
                .combinedClickable(
                    onClickLabel = stringResource(if (summary.includesMe) R.string.reaction_action_remove else R.string.reaction_action_add),
                    onLongClickLabel = stringResource(R.string.reaction_action_who),
                    onLongClick = { showing = true }, onClick = onToggle
                )
                .padding(horizontal = 7.dp, vertical = 2.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Row(Modifier.clearAndSetSemantics { contentDescription = "${summary.emoji}, $names" }, verticalAlignment = Alignment.CenterVertically) {
                Text(summary.emoji, fontSize = 14.sp)
                if (summary.count > 1) Text(" ${summary.count}", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingText)
            }
        }
        DropdownMenu(expanded = showing, onDismissRequest = { showing = false }) {
            Text(stringResource(R.string.reactions_header, summary.emoji), fontSize = 13.sp, fontWeight = FontWeight.SemiBold,
                color = colors.incomingSecondary, modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp).semantics { heading() })
            summary.reactorNames.forEach { name -> DropdownMenuItem(text = { Text(name) }, onClick = {}, enabled = false) }
            HorizontalDivider(color = colors.separator)
            DropdownMenuItem(onClick = { showing = false; onToggle() }, text = {
                Text(if (summary.includesMe) stringResource(R.string.reaction_remove_mine) else stringResource(R.string.reaction_add, summary.emoji))
            })
        }
    }
}

/**
 * Swipe toward the leading edge for the chat's default reply (docs/client-ui.md §4.8.6, docs/client.md
 * "Replies"): a quote, or Reply in Thread in a chat with a bot. The drag is read by a box that stays
 * put — the bubble inside follows the finger up to 64 dp and uncovers the reply arrow; past 56 dp a
 * tick, and a release there replies. A drag that is not mostly sideways toward the leading edge is
 * left to the timeline's scroll; no gesture exclusion is asked for, so the system back swipe from
 * either edge stays the system's.
 */
@Composable
private fun TaoSwipeToReply(enabled: Boolean, onCommit: () -> Unit, content: @Composable (Modifier) -> Unit) {
    val rtl = LocalLayoutDirection.current == LayoutDirection.Rtl
    val haptics = LocalHapticFeedback.current
    val scope = rememberCoroutineScope()
    val commit by rememberUpdatedState(onCommit)
    var progress by remember { mutableFloatStateOf(0f) }
    val swipe = Modifier.pointerInput(enabled, rtl) {
        if (!enabled) return@pointerInput
        val max = TaoSwipeToReply.MAX_OFFSET_DP.dp.toPx()
        val threshold = TaoSwipeToReply.THRESHOLD_DP.dp.toPx()
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            var dx = 0f
            var dy = 0f
            while (true) {
                val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: return@awaitEachGesture
                if (!change.pressed || change.isConsumed) return@awaitEachGesture
                dx += change.positionChange().x
                dy += change.positionChange().y
                if (abs(dx) > viewConfiguration.touchSlop || abs(dy) > viewConfiguration.touchSlop) {
                    if (!TaoSwipeToReply.begins(dx, dy, rtl)) return@awaitEachGesture
                    change.consume()
                    break
                }
            }
            var crossed = false
            while (true) {
                val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                if (!change.pressed) break
                dx += change.positionChange().x
                change.consume()
                progress = TaoSwipeToReply.progress(dx, rtl, max)
                if ((progress >= threshold) != crossed) {
                    crossed = !crossed
                    if (crossed) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                }
            }
            val released = progress
            scope.launch { animate(released, 0f, animationSpec = spring()) { value, _ -> progress = value } }
            if (crossed) commit()
        }
    }
    Box(swipe, contentAlignment = Alignment.CenterEnd) {
        if (progress > 2f) {
            val threshold = with(LocalDensity.current) { TaoSwipeToReply.THRESHOLD_DP.dp.toPx() }
            Icon(TaoIcons.Reply, contentDescription = null, tint = TaoTheme.colors.accentText,
                modifier = Modifier.padding(end = 8.dp).size(18.dp).alpha(minOf(1f, progress / threshold)))
        }
        content(Modifier.offset { IntOffset(-progress.roundToInt(), 0) })
    }
}

private fun taoBubbleShape(outgoing: Boolean, first: Boolean, last: Boolean): RoundedCornerShape {
    val large = 18.dp
    val joined = 6.dp
    val tail = 4.dp
    val top = if (first) large else joined
    val bottom = if (last) tail else joined
    return if (outgoing) RoundedCornerShape(topStart = large, topEnd = top, bottomEnd = bottom, bottomStart = large)
    else RoundedCornerShape(topStart = top, topEnd = large, bottomEnd = large, bottomStart = bottom)
}

@Composable
private fun TaoFooter(message: TaoMessage, onDark: Boolean, modifier: Modifier = Modifier) {
    val colors = TaoTheme.colors
    val tint = if (onDark) colors.outgoingSecondary else colors.incomingSecondary
    Row(modifier, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(3.dp)) {
        if (message.edited) Text(stringResource(R.string.edited), fontSize = 11.sp, color = tint)
        Text(TaoTime.clock(message.sentAt), fontSize = 11.sp, color = tint)
        if (message.outgoing) TaoStatusIcon(message, tint, Modifier.size(15.dp))
    }
}

@Composable
private fun TaoTypingDots(color: Color) {
    val transition = rememberInfiniteTransition(label = "typing")
    Row(Modifier.padding(vertical = 6.dp, horizontal = 4.dp), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        repeat(3) { index ->
            val alpha by transition.animateFloat(0.25f, 1f, infiniteRepeatable(tween(600, delayMillis = index * 180), RepeatMode.Reverse), label = "dot$index")
            Box(Modifier.size(8.dp).alpha(alpha).clip(CircleShape).background(color))
        }
    }
}

/**
 * The bot keyboard (docs/client-ui.md §4.8.8): rows of equal-width buttons, at most three text
 * titles or six single-glyph titles a row; one press spends the whole keyboard. On our own
 * messages the buttons are a read-only preview.
 */
@Composable
private fun TaoKeyboard(buttons: List<TaoMessageButton>, used: Boolean, readOnly: Boolean, width: Dp, onButton: (TaoMessageButton) -> Unit) {
    val rows = remember(buttons) { taoKeyboardRows(buttons) }
    Column(Modifier.padding(top = 4.dp).widthIn(min = 240.dp, max = width).alpha(if (readOnly) 0.6f else if (used) 0.45f else 1f),
        verticalArrangement = Arrangement.spacedBy(4.dp)) {
        rows.forEach { row ->
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                row.forEach { button ->
                    val app = button.miniAppInstanceId != null
                    TaoKeyboardButton(button.title, enabled = !readOnly && (app || !used), modifier = Modifier.weight(1f),
                        icon = if (app) ({ Icon(TaoIcons.Apps, null, Modifier.size(15.dp), tint = TaoTheme.colors.accentText) }) else null) {
                        onButton(button)
                    }
                }
            }
        }
    }
}

internal fun taoKeyboardRows(buttons: List<TaoMessageButton>): List<List<TaoMessageButton>> {
    fun glyphs(title: String): Int {
        val iterator = BreakIterator.getCharacterInstance().apply { setText(title) }
        var count = 0
        while (iterator.next() != BreakIterator.DONE) count++
        return count
    }
    val rows = mutableListOf<MutableList<TaoMessageButton>>()
    for (button in buttons) {
        val row = rows.lastOrNull()
        val single = glyphs(button.title) == 1
        val capacity = if (single && row?.all { glyphs(it.title) == 1 } != false) 6 else 3
        if (row == null || row.size >= capacity || (!single && row.size >= 3)) rows += mutableListOf(button) else row += button
    }
    return rows
}

/** One bot button: in a message's keyboard and in a bot's banner, where the one tapped spins (`busy`) until the banner comes back. */
@Composable
internal fun TaoKeyboardButton(title: String, enabled: Boolean, modifier: Modifier = Modifier, busy: Boolean = false, icon: (@Composable () -> Unit)? = null,
                               onClick: () -> Unit) {
    val colors = TaoTheme.colors
    Row(
        modifier.heightIn(min = 38.dp).clip(RoundedCornerShape(10.dp)).background(colors.incomingBubble)
            .border(0.5.dp, colors.incomingStroke, RoundedCornerShape(10.dp))
            .clickable(enabled = enabled, onClick = onClick).padding(horizontal = 8.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.Center
    ) {
        if (busy) CircularProgressIndicator(Modifier.size(16.dp).semantics { contentDescription = title }, strokeWidth = 2.dp)
        else {
            icon?.let { it(); Spacer(Modifier.width(5.dp)) }
            Text(title, color = colors.accentText, fontWeight = FontWeight.SemiBold, fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

/**
 * An image is fetched when its bubble is drawn (visible media) and decoded small; a tap opens the
 * media viewer on it (with the system where none is installed); a long press is the message's menu.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TaoImageAttachment(repository: TaoRepository, item: TaoSharedItem, width: Dp, onLongPress: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val viewer = LocalTaoMediaViewer.current
    val message = item.message
    val attachment = item.attachment
    var image by remember(attachment) { mutableStateOf<ImageBitmap?>(null) }
    var failed by remember(attachment) { mutableStateOf(false) }
    LaunchedEffect(attachment) {
        try {
            val bytes = repository.attachmentBytes(message, attachment)
            image = try { taoDecodePreview(bytes) } finally { bytes.fill(0) }
            failed = image == null
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { failed = true }
    }
    val bitmap = image
    val shape = RoundedCornerShape(TaoMediaCorner)
    when {
        bitmap != null -> Image(bitmap, contentDescription = attachment.filename, contentScale = ContentScale.Fit,
            modifier = Modifier.widthIn(max = width).heightIn(max = 360.dp).aspectRatio(bitmap.width.toFloat() / maxOf(1, bitmap.height))
                .clip(shape).combinedClickable(onLongClick = onLongPress) {
                    if (viewer != null) viewer(TaoMediaViewerTarget.Media(item))
                    else scope.launch { try { taoOpenAttachment(context, repository, message, attachment) } catch (_: Exception) { } }
                })
        failed -> Row(Modifier.clip(shape).background(TaoTheme.colors.codeBackgroundIncoming).padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(TaoIcons.Image, null, tint = TaoTheme.colors.incomingSecondary)
            Text(stringResource(R.string.image_unavailable), modifier = Modifier.padding(start = 8.dp), color = TaoTheme.colors.incomingSecondary)
        }
        else -> Box(Modifier.width(200.dp).height(140.dp).clip(shape).background(TaoTheme.colors.codeBackgroundIncoming), contentAlignment = Alignment.Center) {
            CircularProgressIndicator(Modifier.size(24.dp), strokeWidth = 2.dp)
        }
    }
}

/**
 * The header's Threads list (docs/client-ui.md §4.7.2): the chat's threads answered last, newest
 * first — each root's preview over its reply count and the time of its newest reply.
 */
@Composable
private fun TaoThreadsMenu(expanded: Boolean, threads: List<TaoThreadActivity>, notices: Map<String, Int>, onDismiss: () -> Unit, onOpen: (TaoMessage) -> Unit) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val newReplies = stringResource(R.string.new_replies)
    DropdownMenu(expanded = expanded, onDismissRequest = onDismiss, modifier = Modifier.width(320.dp)) {
        Text(stringResource(R.string.recent_threads), fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingSecondary,
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp).semantics { heading() })
        threads.forEach { thread ->
            val title = taoThreadTitle(context, thread.root)
            val replies = pluralStringResource(R.plurals.thread_replies, thread.replyCount, thread.replyCount)
            val time = TaoTime.row(context, thread.latestReply.sentAt)
            val unseen = thread.root.messageId in notices
            DropdownMenuItem(onClick = { onOpen(thread.root) }, text = {
                Column(Modifier.padding(vertical = 6.dp).clearAndSetSemantics {
                    contentDescription = listOfNotNull(title, replies, time, newReplies.takeIf { unseen }).joinToString(", ")
                },
                    verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text(title, fontSize = 15.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(TaoIcons.Thread, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(14.dp))
                        Text("$replies · $time", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = colors.accentText, maxLines = 1,
                            modifier = Modifier.padding(start = 4.dp))
                        if (unseen) TaoNoticeDot(Modifier.padding(start = 6.dp))
                    }
                }
            })
        }
    }
}

/** A Threads-list row's words: the root's chat-row preview, with "You: " before my own. */
private fun taoThreadTitle(context: Context, root: TaoMessage): String {
    val preview = taoPreview(context, root)
    return if (root.outgoing) context.getString(R.string.you_prefix, preview) else preview
}

@Composable
private fun TaoSecretRequestDialog(message: TaoMessage, recipient: TaoContact, onDismiss: () -> Unit, onSend: (String) -> Unit) {
    val request = message.secretRequest ?: return
    var value by remember { mutableStateOf("") }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.secret_enter)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                // The app's own words, not the sender's: who gets the answer, by name and short id.
                Text(stringResource(R.string.secret_answer_goes_to, recipient.displayName.ifBlank { taoShortAccount(recipient.accountId) },
                    taoShortAccount(recipient.accountId)), fontWeight = FontWeight.SemiBold)
                Text(request.prompt)
                OutlinedTextField(value, { value = it }, singleLine = true, visualTransformation = PasswordVisualTransformation(),
                    placeholder = request.placeholder?.let { { Text(it) } }, modifier = Modifier.fillMaxWidth(),
                    keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
                Text(stringResource(R.string.secret_explanation), fontSize = 12.sp, color = TaoTheme.colors.incomingSecondary)
            }
        },
        confirmButton = { TextButton(enabled = value.isNotEmpty(), onClick = { onSend(value) }) { Text(stringResource(R.string.send)) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) } }
    )
}

/**
 * A reply's quote as its bubble draws it: whose message, and its one line (docs/client-ui.md §4.8.6a).
 * `name` is null when the quoted message is not here and its claimed author is nobody in this chat;
 * `notFound`: the quoted message is not here — the quote says "Not found in this chat".
 */
internal data class TaoQuoteView(val name: String?, val line: String, val notFound: Boolean = false)

/**
 * A blocked member's message in We or a group (docs/client.md "Blocking and reporting"): kept so its thread
 * holds, drawn as "Message from a blocked person · Show"; a tap shows it for as long as the chat is open.
 */
@Composable
private fun TaoBlockedMessageRow(top: Dp, onShow: () -> Unit) {
    val colors = TaoTheme.colors
    val words = stringResource(R.string.blocked_message_collapsed)
    val show = stringResource(R.string.blocked_message_show)
    Row(
        Modifier.fillMaxWidth().padding(start = 12.dp, end = 12.dp, top = top)
            .clickable(onClickLabel = show, onClick = onShow)
            .clearAndSetSemantics { contentDescription = words; onClick(label = show) { onShow(); true } },
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(words, fontSize = 13.sp, fontStyle = androidx.compose.ui.text.font.FontStyle.Italic, color = colors.incomingSecondary,
            maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
        Text(" · $show", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = colors.accentText)
    }
}

/** The quote's heading: its author, "Not found in this chat" after it when the original is not here, or that alone. */
internal fun taoQuoteHeading(name: String?, notFound: Boolean, notFoundWord: String): String = when {
    name == null -> notFoundWord
    notFound -> "$name · $notFoundWord"
    else -> name
}

/** The composer's reply bar: the quoted message's id, "Reply to <name>", and its line. */
internal data class TaoReplyBar(val messageId: String, val title: String, val line: String)

/**
 * The quote a reply's bubble starts with (docs/client-ui.md §4.8.6a): an accent bar, the author's name
 * over one line, on the code background; a tap shows the original. TalkBack reads "Reply to <name>:
 * <quote>" with the action "Show original".
 */
@Composable
private fun TaoQuoteBlock(quote: TaoQuoteView, outgoing: Boolean, onClick: () -> Unit) {
    val colors = TaoTheme.colors
    val bar = if (outgoing) colors.outgoingText else colors.accentText
    val heading = taoQuoteHeading(quote.name, quote.notFound, stringResource(R.string.quote_not_found))
    val description = (quote.name?.let { stringResource(R.string.reply_to_name, it) + ": " } ?: "") +
        (if (quote.notFound) stringResource(R.string.quote_not_found) + ": " else "") + quote.line
    val action = stringResource(R.string.reply_show_original)
    Row(
        Modifier.height(IntrinsicSize.Min).clip(RoundedCornerShape(6.dp))
            .background(if (outgoing) colors.codeBackgroundOutgoing else colors.codeBackgroundIncoming)
            .clickable(onClickLabel = action, onClick = onClick)
            .clearAndSetSemantics { contentDescription = description; onClick(label = action) { onClick(); true } }
    ) {
        Box(Modifier.width(3.dp).fillMaxHeight().background(bar))
        Column(Modifier.padding(horizontal = 8.dp, vertical = 4.dp)) {
            Text(heading, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = bar, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(quote.line, fontSize = 13.sp, color = if (outgoing) colors.outgoingSecondary else colors.incomingSecondary,
                maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

@Composable
private fun TaoComposer(
    field: TextFieldState,
    editing: TaoMessage?,
    onCancelEdit: () -> Unit,
    replying: TaoReplyBar?,
    onCancelReply: () -> Unit,
    staged: List<TaoPickedFile>,
    sendingFile: Boolean,
    preparingVideo: TaoVideoProgress?,
    onRemoveStaged: (TaoPickedFile) -> Unit,
    /** The strip of the draft's link (docs/client-ui.md §4.10 ⑧). */
    linkPreview: @Composable () -> Unit,
    onCamera: () -> Unit,
    onVideoCamera: () -> Unit,
    onPhotos: () -> Unit,
    onFiles: () -> Unit,
    onLocation: () -> Unit,
    onPasteMedia: (List<TaoPastedItem>) -> Unit,
    recording: TaoVoiceRecording,
    onMicPress: () -> Boolean,
    onMicToggle: () -> Unit,
    onSend: () -> Unit
) {
    val colors = TaoTheme.colors
    val draft = field.text
    val focus = remember { FocusRequester() }
    var attachMenu by remember { mutableStateOf(false) }
    var slide by remember { mutableFloatStateOf(0f) }
    // Editing starts in the field, after the text being edited; so does a reply.
    LaunchedEffect(editing?.messageId) { if (editing != null) focus.requestFocus() }
    LaunchedEffect(replying?.messageId) { if (replying != null) runCatching { focus.requestFocus() } }
    val toggled = recording.active && recording.toggled
    Surface(color = colors.paper) {
        Column(Modifier.navigationBarsPadding().imePadding().padding(horizontal = 8.dp, vertical = 6.dp)) {
            if (editing != null) TaoComposerBanner(Icons.Filled.Edit, stringResource(R.string.editing_message), TaoParsedMessage.parse(editing.text).text, onCancelEdit)
            else {
                // The reply bar (docs/client-ui.md §4.8.6a), above the files it may go with.
                if (replying != null) TaoComposerBanner(TaoIcons.Reply, replying.title, replying.line, onCancelReply,
                    closeLabel = stringResource(R.string.reply_cancel))
                if (staged.isNotEmpty()) TaoStagedTray(staged, preparingVideo, removable = !sendingFile, onRemove = onRemoveStaged)
                linkPreview()
            }
            Row(verticalAlignment = Alignment.Bottom) {
                when {
                    // A toggled recording has no finger to slide: 🗑 cancels it (docs/client-ui.md §4.10 ⑥).
                    toggled -> IconButton(onClick = recording::cancel) {
                        Icon(TaoIcons.Delete, contentDescription = stringResource(R.string.voice_cancel), tint = colors.danger)
                    }
                    // `+` is gone while editing, so an attachment cannot slip into the edit.
                    editing == null -> Box {
                        IconButton(onClick = { attachMenu = true }, enabled = !sendingFile) {
                            Icon(TaoIcons.Attach, contentDescription = stringResource(R.string.attach), tint = colors.incomingSecondary)
                        }
                        DropdownMenu(expanded = attachMenu, onDismissRequest = { attachMenu = false }) {
                            DropdownMenuItem(text = { Text(stringResource(R.string.attach_camera)) }, leadingIcon = { Icon(TaoIcons.Camera, null) },
                                onClick = { attachMenu = false; onCamera() })
                            DropdownMenuItem(text = { Text(stringResource(R.string.attach_video)) }, leadingIcon = { Icon(TaoIcons.Videocam, null) },
                                onClick = { attachMenu = false; onVideoCamera() })
                            DropdownMenuItem(text = { Text(stringResource(R.string.attach_photos)) }, leadingIcon = { Icon(TaoIcons.PhotoLibrary, null) },
                                onClick = { attachMenu = false; onPhotos() })
                            DropdownMenuItem(text = { Text(stringResource(R.string.attach_file)) }, leadingIcon = { Icon(TaoIcons.File, null) },
                                onClick = { attachMenu = false; onFiles() })
                            DropdownMenuItem(text = { Text(stringResource(R.string.attach_location)) }, leadingIcon = { Icon(Icons.Filled.Place, null) },
                                onClick = { attachMenu = false; onLocation() })
                        }
                    }
                }
                val hint = recording.hint
                when {
                    hint != null -> TaoRecordingHint(hint, Modifier.weight(1f))
                    recording.active -> TaoRecordingReadout(recording, slide, Modifier.weight(1f))
                    // While editing a paste is text only: an attachment cannot slip into the edit either.
                    else -> TaoComposerField(field,
                        placeholder = if (staged.isNotEmpty() && editing == null) stringResource(R.string.caption_placeholder)
                            // With several accounts the field says as whom (docs/client.md "Several accounts").
                            else taoShownAccountName()?.let { stringResource(R.string.composer_as, if (it.length > 18) it.take(17).trimEnd() + "…" else it) } ?: stringResource(R.string.message_placeholder),
                        onPasteMedia = if (editing == null) onPasteMedia else null,
                        modifier = Modifier.weight(1f).focusRequester(focus))
                }
                Spacer(Modifier.width(6.dp))
                // An empty composer offers the mic; anything to send turns it into Send (§4.10, never both).
                val mic = editing == null && staged.isEmpty() && draft.isBlank() && !sendingFile
                when {
                    toggled -> TaoSendButton(enabled = true, busy = false, editing = false, onClick = recording::toggle)
                    mic || recording.active -> TaoMicButton(recording, onPress = onMicPress, onToggle = onMicToggle, onSlide = { slide = it })
                    else -> TaoSendButton(enabled = !sendingFile && (draft.isNotBlank() || (staged.isNotEmpty() && editing == null)), busy = sendingFile,
                        editing = editing != null, onClick = onSend)
                }
            }
        }
    }
}

/** We for an account that is no longer in it (docs/client.md "We"): its messages stay, and nothing goes there. */
/** The composer's place while a contact's offered key is held aside: sending is paused until the person compares the code or accepts the key. */
@Composable
private fun TaoKeyChangedBar(name: String, unsigned: Boolean = false, onCompare: (() -> Unit)?, onAccept: () -> Unit) {
    Surface(color = TaoTheme.colors.paper) {
        Column(Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 16.dp, vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(stringResource(if (unsigned) R.string.key_unsigned_footnote else R.string.key_changed_bar, name), color = TaoTheme.colors.incomingText, fontSize = 14.sp)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (onCompare != null) TextButton(onClick = onCompare) { Text(stringResource(R.string.key_changed_compare)) }
                TextButton(onClick = onAccept) { Text(stringResource(if (unsigned) R.string.key_unsigned_accept else R.string.key_changed_accept)) }
            }
        }
    }
}

/** docs/client.md "Key rotation": a contact's keys were reissued along its chain — `key_reissued_footnote` and OK, over the composer. */
@Composable
private fun TaoKeysReissuedNote(name: String, onDismiss: () -> Unit) {
    Surface(color = TaoTheme.colors.paper) {
        Row(Modifier.fillMaxWidth().padding(start = 16.dp, end = 8.dp, top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(R.string.key_reissued_footnote, name), color = TaoTheme.colors.incomingSecondary, fontSize = 13.sp,
                modifier = Modifier.weight(1f))
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.key_reissued_ok)) }
        }
    }
}

@Composable
private fun TaoWeReadOnly() {
    Surface(color = TaoTheme.colors.paper) {
        Text(stringResource(R.string.we_not_member), color = TaoTheme.colors.incomingSecondary, fontSize = 14.sp, textAlign = TextAlign.Center,
            modifier = Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 16.dp, vertical = 14.dp))
    }
}

/**
 * The message field: up to six lines on the incoming-bubble tone. The photos and videos of a clip
 * pasted, or of what the keyboard inserts, are staged for the next Send (docs/client.md "Copy and
 * paste of photos and videos"); the rest of the clip goes back to the field, which pastes its text
 * as usual. With a receiver attached the field offers Paste for any clip, text or not.
 */
@OptIn(ExperimentalFoundationApi::class, ExperimentalMaterial3Api::class)
@Composable
private fun TaoComposerField(field: TextFieldState, placeholder: String, onPasteMedia: ((List<TaoPastedItem>) -> Unit)?, modifier: Modifier) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val interaction = remember { MutableInteractionSource() }
    val fieldColors = TextFieldDefaults.colors(
        focusedContainerColor = colors.incomingBubble, unfocusedContainerColor = colors.incomingBubble, disabledContainerColor = colors.incomingBubble,
        focusedIndicatorColor = Color.Transparent, unfocusedIndicatorColor = Color.Transparent, disabledIndicatorColor = Color.Transparent
    )
    val receiver = if (onPasteMedia == null) Modifier else Modifier.contentReceiver(object : ReceiveContentListener {
        override fun onReceive(transferableContent: TransferableContent): TransferableContent? {
            val description = transferableContent.clipMetadata.clipDescription
            val clipTypes = List(description.mimeTypeCount, description::getMimeType)
            val media = mutableListOf<TaoPastedItem>()
            val rest = transferableContent.consume { item -> taoPastedItem(context, item.uri, clipTypes)?.let(media::add) ?: false }
            if (media.isNotEmpty()) onPasteMedia(media)
            return rest
        }
    })
    val shape = RoundedCornerShape(22.dp)
    // A theme whose cards are the page's own colour (Bauhaus) would lose the field's edge.
    val edge = if (colors.incomingBubble == colors.paper) Modifier.border(1.dp, colors.incomingStroke, shape) else Modifier
    BasicTextField(
        state = field,
        modifier = modifier.defaultMinSize(minHeight = TextFieldDefaults.MinHeight).then(edge).then(receiver),
        textStyle = LocalTextStyle.current.copy(color = MaterialTheme.colorScheme.onSurface),
        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences),
        lineLimits = TextFieldLineLimits.MultiLine(maxHeightInLines = 6),
        interactionSource = interaction,
        cursorBrush = SolidColor(MaterialTheme.colorScheme.primary),
        decorator = TextFieldDecorator { inner ->
            TextFieldDefaults.DecorationBox(value = field.text.toString(), innerTextField = inner, enabled = true, singleLine = false,
                visualTransformation = VisualTransformation.None, interactionSource = interaction, placeholder = { Text(placeholder) },
                shape = shape, colors = fieldColors)
        }
    )
}

@Composable
private fun TaoSendButton(enabled: Boolean, busy: Boolean, editing: Boolean, onClick: () -> Unit) {
    val colors = TaoTheme.colors
    FilledIconButton(onClick = onClick, enabled = enabled, modifier = Modifier.size(48.dp),
        colors = IconButtonDefaults.filledIconButtonColors(containerColor = colors.accentFill, contentColor = colors.onAccent,
            disabledContainerColor = colors.accentFill.copy(alpha = 0.35f), disabledContentColor = colors.onAccent)) {
        if (busy) CircularProgressIndicator(Modifier.size(20.dp), color = colors.onAccent, strokeWidth = 2.dp)
        else Icon(if (editing) TaoIcons.Done else Icons.AutoMirrored.Filled.Send,
            contentDescription = stringResource(if (editing) R.string.save else R.string.send))
    }
}

/**
 * What goes with the next Send, in the order it goes. One file is drawn as it always was: a photo
 * or a video as a 64 dp thumbnail beside its kind — a video with its length, and how far its
 * preparation got once Send is pressed — anything else as its name. Several are a row that scrolls
 * sideways: 64 dp thumbnails and file chips, each with its own ✕, a video's preparation a ring over
 * its thumbnail. Nothing comes out of the tray while it is on its way (`removable` false).
 */
@Composable
private fun TaoStagedTray(staged: List<TaoPickedFile>, preparing: TaoVideoProgress?, removable: Boolean, onRemove: (TaoPickedFile) -> Unit) {
    fun progress(file: TaoPickedFile) = preparing?.takeIf { it.uri == file.uri }?.percent
    val single = staged.singleOrNull()
    if (single != null) {
        TaoStagedFile(single, progress(single), removable) { onRemove(single) }
        return
    }
    LazyRow(Modifier.fillMaxWidth().padding(bottom = 6.dp), contentPadding = PaddingValues(horizontal = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        items(staged, key = { it.uri.toString() }) { file -> TaoStagedTile(file, progress(file), removable) { onRemove(file) } }
    }
}

/** A staged photo's or video's first look, at most 256 px a side, and a video's length; nulls while they load and for any other file. */
@Composable
private fun rememberTaoStagedThumbnail(file: TaoPickedFile): Pair<ImageBitmap?, Long?> {
    val context = LocalContext.current
    val video = file.mimeType.startsWith("video/")
    val media = video || file.mimeType.startsWith("image/")
    val thumbnail by produceState<Pair<ImageBitmap?, Long?>>(null to null, file.uri) {
        if (!media) return@produceState
        value = withContext(Dispatchers.IO) {
            try {
                if (video) TaoVideos.preview(context, file.uri, 256).let { (frame, duration) -> frame?.asImageBitmap() to duration }
                else ImageDecoder.decodeBitmap(ImageDecoder.createSource(context.contentResolver, file.uri)) { decoder, info, _ ->
                    var sample = 1
                    while (maxOf(info.size.width, info.size.height) / sample > 256) sample *= 2
                    decoder.setTargetSampleSize(sample)
                }.asImageBitmap() to null
            } catch (_: Exception) { null to null }
        }
    }
    return thumbnail
}

/** The tray's one file, as a lone staged file has always been drawn. */
@Composable
private fun TaoStagedFile(staged: TaoPickedFile, preparingVideo: Int?, removable: Boolean, onRemove: () -> Unit) {
    val video = staged.mimeType.startsWith("video/")
    if (staged.recording) {
        TaoComposerBanner(TaoIcons.Mic, stringResource(R.string.preview_voice), stringResource(R.string.voice_not_sent), onRemove, closeEnabled = removable)
        return
    }
    if (!video && !staged.mimeType.startsWith("image/")) {
        TaoComposerBanner(TaoIcons.File, staged.filename, staged.mimeType, onRemove, closeEnabled = removable)
        return
    }
    val colors = TaoTheme.colors
    val (thumbnail, length) = rememberTaoStagedThumbnail(staged)
    Row(Modifier.fillMaxWidth().padding(start = 8.dp, bottom = 6.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.size(64.dp).clip(RoundedCornerShape(12.dp)).background(colors.incomingBubble), contentAlignment = Alignment.Center) {
            if (thumbnail != null) Image(thumbnail, contentDescription = staged.filename, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
            else Icon(if (video) TaoIcons.Movie else TaoIcons.Image, contentDescription = null, tint = colors.incomingSecondary)
            if (video) Icon(TaoIcons.Play, contentDescription = null, tint = Color.White,
                modifier = Modifier.size(22.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.45f)).padding(3.dp))
        }
        Column(Modifier.weight(1f).padding(horizontal = 10.dp)) {
            Text(stringResource(if (video) R.string.preview_video else R.string.preview_photo), color = colors.accentText,
                fontWeight = FontWeight.SemiBold, fontSize = 13.sp)
            val detail = when {
                preparingVideo != null -> stringResource(R.string.video_preparing, preparingVideo)
                else -> listOfNotNull(length?.let(::taoDurationText), staged.filename).joinToString(" · ")
            }
            Text(detail, color = colors.incomingSecondary, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (preparingVideo != null) LinearProgressIndicator(progress = { preparingVideo / 100f }, color = colors.accentFill,
                modifier = Modifier.fillMaxWidth().padding(top = 4.dp))
        }
        IconButton(onClick = onRemove, enabled = removable && preparingVideo == null) {
            Icon(Icons.Filled.Close, contentDescription = stringResource(R.string.remove_attachment))
        }
    }
}

/**
 * One file of a tray of several: a photo or a video as its 64 dp thumbnail — a video with the play
 * mark and its length, or the ring of its preparation — anything else as a chip with its name and
 * type. Its ✕ sits on its corner, and goes while the message is on its way.
 */
@Composable
private fun TaoStagedTile(file: TaoPickedFile, preparing: Int?, removable: Boolean, onRemove: () -> Unit) {
    val colors = TaoTheme.colors
    val video = file.mimeType.startsWith("video/")
    val shape = RoundedCornerShape(12.dp)
    Box(Modifier.height(64.dp)) {
        if (video || file.mimeType.startsWith("image/")) {
            val (thumbnail, length) = rememberTaoStagedThumbnail(file)
            Box(Modifier.size(64.dp).clip(shape).background(colors.incomingBubble), contentAlignment = Alignment.Center) {
                if (thumbnail != null) Image(thumbnail, contentDescription = file.filename, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
                else Icon(if (video) TaoIcons.Movie else TaoIcons.Image, contentDescription = file.filename, tint = colors.incomingSecondary)
                if (preparing != null) {
                    val label = stringResource(R.string.video_preparing, preparing)
                    Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.45f)).semantics { contentDescription = label },
                        contentAlignment = Alignment.Center) {
                        CircularProgressIndicator(progress = { preparing / 100f }, modifier = Modifier.size(34.dp), color = Color.White, strokeWidth = 3.dp)
                        Text("$preparing", color = Color.White, fontSize = 10.sp, fontWeight = FontWeight.SemiBold)
                    }
                } else if (video) {
                    Icon(TaoIcons.Play, contentDescription = null, tint = Color.White,
                        modifier = Modifier.size(22.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.45f)).padding(3.dp))
                    length?.let {
                        Text(taoDurationText(it), color = Color.White, fontSize = 10.sp, fontWeight = FontWeight.Medium,
                            modifier = Modifier.align(Alignment.BottomStart).padding(3.dp).clip(RoundedCornerShape(4.dp))
                                .background(Color.Black.copy(alpha = 0.5f)).padding(horizontal = 3.dp))
                    }
                }
            }
        } else {
            Row(Modifier.height(64.dp).widthIn(min = 96.dp, max = 176.dp).clip(shape).background(colors.incomingBubble)
                .padding(start = 10.dp, end = 26.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(if (file.recording) TaoIcons.Mic else TaoIcons.File, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(20.dp))
                Column(Modifier.padding(start = 8.dp)) {
                    Text(if (file.recording) stringResource(R.string.preview_voice) else file.filename, color = colors.accentText, fontWeight = FontWeight.SemiBold, fontSize = 13.sp, maxLines = 2,
                        overflow = TextOverflow.Ellipsis, lineHeight = 15.sp)
                    val type = if (file.recording) stringResource(R.string.voice_not_sent) else taoFileTypeLabel(file.filename, android.webkit.MimeTypeMap.getSingleton().getExtensionFromMimeType(file.mimeType))
                    Text(type ?: file.mimeType, color = colors.incomingSecondary, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
        }
        if (removable && preparing == null) {
            val remove = stringResource(R.string.remove_attachment)
            Box(Modifier.align(Alignment.TopEnd).size(28.dp).clip(CircleShape).clickable(onClick = onRemove)
                .semantics { contentDescription = "$remove, ${file.filename}" }, contentAlignment = Alignment.Center) {
                Icon(Icons.Filled.Close, contentDescription = null, tint = Color.White,
                    modifier = Modifier.size(20.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.55f)).padding(3.dp))
            }
        }
    }
}

@Composable
private fun TaoComposerBanner(icon: androidx.compose.ui.graphics.vector.ImageVector, title: String, detail: String, onClose: () -> Unit,
                              closeEnabled: Boolean = true, closeLabel: String? = null) {
    val colors = TaoTheme.colors
    Row(Modifier.fillMaxWidth().padding(start = 8.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(icon, null, tint = colors.accentText, modifier = Modifier.size(20.dp))
        Column(Modifier.weight(1f).padding(horizontal = 10.dp)) {
            Text(title, color = colors.accentText, fontWeight = FontWeight.SemiBold, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(detail, color = colors.incomingSecondary, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        IconButton(onClick = onClose, enabled = closeEnabled) { Icon(Icons.Filled.Close, contentDescription = closeLabel ?: stringResource(R.string.cancel)) }
    }
}
