package team.oranges.tao

import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.exponentialDecay
import androidx.compose.animation.core.tween
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.AnchoredDraggableState
import androidx.compose.foundation.gestures.DraggableAnchors
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.anchoredDraggable
import androidx.compose.foundation.gestures.animateTo
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Notifications
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

/** What a chat row offers: its long-press menu in this order (docs/client-ui.md §4.14.3), its swipes and TalkBack actions. */
internal enum class TaoChatRowAction {
    PIN, UNPIN, MARK_UNREAD, MARK_READ,
    /** Opens [muteChoices] in the menu's place (docs/client.md "Muting a chat"). */
    MUTE, UNMUTE, MUTE_HOUR, MUTE_MORNING, MUTE_FOREVER,
    CONTACT_INFO, TALK, REMOVE, LEAVE_GROUP;

    companion object {
        val muteChoices = mapOf(MUTE_HOUR to TaoMuteChoice.HOUR, MUTE_MORNING to TaoMuteChoice.MORNING, MUTE_FOREVER to TaoMuteChoice.FOREVER)
    }
}

/**
 * A chat row's actions, in the menu's order. We is no contact: it has no Contact Info, Talk or Remove.
 * A group has Group Info and, for a member that is not its admin, Leave Group… (docs/group-chats.md §6.3).
 */
internal fun taoChatRowActions(summary: TaoChatSummary, canLeaveGroup: Boolean = false,
                               /** The broker keeps muted chats (docs/client.md "Muting a chat"), and this one is muted now. */
                               canMute: Boolean = false, muted: Boolean = false): List<TaoChatRowAction> {
    val kind = summary.contact.kind
    val shared = kind == TaoWe.KIND || kind == TaoGroups.KIND
    return listOfNotNull(
        if (summary.pinned) TaoChatRowAction.UNPIN else TaoChatRowAction.PIN,
        if (summary.unread > 0) TaoChatRowAction.MARK_READ else TaoChatRowAction.MARK_UNREAD,
        (if (muted) TaoChatRowAction.UNMUTE else TaoChatRowAction.MUTE).takeIf { canMute && taoCanMute(summary.contact) },
        TaoChatRowAction.CONTACT_INFO.takeUnless { kind == TaoWe.KIND },
        TaoChatRowAction.TALK.takeUnless { shared },
        TaoChatRowAction.REMOVE.takeUnless { shared },
        TaoChatRowAction.LEAVE_GROUP.takeIf { kind == TaoGroups.KIND && canLeaveGroup }
    )
}

/** The second line of a chat row (docs/client-ui.md §4.3.1 "Preview priority"): typing, a draft, the last message, an invitation. */
internal data class TaoRowPreview(val kind: Kind, val text: String) {
    enum class Kind { TYPING, DRAFT, MESSAGE, INVITATION }
}

/** `author`: in We, the name of whoever wrote someone else's message, which the preview starts with ("Anna: hello"). */
internal fun taoRowPreview(
    summary: TaoChatSummary,
    words: TaoPreviewWords,
    voiceDuration: (TaoMessage, Int, TaoAttachment) -> Long? = { _, _, _ -> null },
    author: (String) -> String? = { null },
    /** A blocked member's message in We or a group: its words stay collapsed here too (docs/client.md "Blocking and reporting"). */
    collapsed: (TaoMessage) -> String? = { null }
): TaoRowPreview {
    val last = summary.lastMessage
    return when {
        summary.typing -> TaoRowPreview(TaoRowPreview.Kind.TYPING, words.typing)
        summary.draft != null -> TaoRowPreview(TaoRowPreview.Kind.DRAFT, summary.draft)
        last != null -> {
            val text = collapsed(last) ?: taoPreviewText(last, words) { index, audio -> voiceDuration(last, index, audio) }
            TaoRowPreview(TaoRowPreview.Kind.MESSAGE, last.authorId?.let(author)?.let { "$it: $text" } ?: text)
        }
        else -> TaoRowPreview(TaoRowPreview.Kind.INVITATION, if (summary.contact.isBot) words.botStart else words.sayHello)
    }
}

/**
 * The chat list's search (docs/client-ui.md §4.3.1, G-22): the rows whose name, account id or
 * preview hold the query, blind to case and accents, in the list's own order.
 */
internal fun taoSearchChats(chats: List<TaoChatSummary>, query: String, preview: (TaoChatSummary) -> String): List<TaoChatSummary> {
    val needle = query.trim()
    if (needle.isEmpty()) return chats
    return chats.filter { taoMatches(it.contact.displayName, needle) || taoMatches(it.contact.accountId, needle) || taoMatches(preview(it), needle) }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TaoChatListScreen(
    state: TaoAppState,
    repository: TaoRepository,
    onOpen: (String) -> Unit,
    onContactInfo: (String) -> Unit,
    onSearchMessages: () -> Unit,
    contentPadding: PaddingValues,
    /** docs/client.md "System messages": the Server feed's row. */
    onOpenSystemFeed: () -> Unit = {}
) {
    var adding by remember { mutableStateOf(false) }
    var directory by remember { mutableStateOf(false) }
    var sharing by remember { mutableStateOf(false) }
    var removing by remember { mutableStateOf<TaoContact?>(null) }
    // docs/group-chats.md §6.5: Leave Group… asks first; New Group is the server admin's.
    var leaving by remember { mutableStateOf<TaoContact?>(null) }
    var creatingGroup by remember { mutableStateOf(false) }
    // docs/client-ui.md §4.22.4: a request's Block asks first; its Report opens the sheet.
    var blockRequest by remember { mutableStateOf<TaoContact?>(null) }
    var reportRequest by remember { mutableStateOf<TaoReportTarget?>(null) }
    var refreshing by remember { mutableStateOf(false) }
    var quickActions by remember { mutableStateOf(false) }
    var searching by rememberSaveable { mutableStateOf(false) }
    var query by rememberSaveable { mutableStateOf("") }
    // The row whose swipe actions are uncovered: one at a time, as on iOS.
    var openRow by remember { mutableStateOf<String?>(null) }
    val listState = rememberLazyListState()
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    val scanQr = LocalTaoQrScanner.current
    val talk = LocalTaoWalkie.current
    val words = remember(context) { TaoPreviewWords.of(context) }
    val blockedWords = stringResource(R.string.blocked_message_collapsed)
    val previews = remember(state.chats, words, state.weNames, state.blocked, blockedWords) {
        state.chats.associate { summary ->
            summary.contact.accountId to taoRowPreview(summary, words,
                voiceDuration = { message, index, audio -> TaoVoiceShapes[taoVoiceKey(message, index, audio)]?.durationMs },
                author = { id -> state.weNames[id] ?: taoShortAccount(id) },
                collapsed = { message -> blockedWords.takeIf { TaoBlockList.collapses(message, state.accountId, state.blocked) } })
        }
    }
    val rows = remember(state.chats, previews, query) { taoSearchChats(state.chats, query) { previews.getValue(it.contact.accountId).text } }
    val filtering = query.isNotBlank()
    // The Server feed sorts among the chats by its last line's time; it is no contact, so a search leaves it out.
    val feed = state.systemFeed?.takeIf { !filtering }
    val feedAt = feed?.last?.let { line -> taoSystemFeedPosition(rows, line.createdAtMs) }
    fun open(contactId: String) {
        searching = false; query = ""
        onOpen(contactId)
    }
    // Contact Info opens over its chat, as on the iPhone (docs/client-ui.md §3.6).
    fun showContactInfo(contactId: String) {
        searching = false; query = ""
        onContactInfo(contactId)
    }
    fun showMyBaukode() {
        sharing = true
        scope.launch { repository.shareContactLink() }
    }
    fun scanContact() = scanQr { value ->
        when (val payload = value.payload()) {
            is TaoQrPayload.Contact -> scope.launch { repository.addScannedContact(payload.link, value.mark)?.let(::open) }
            else -> repository.notify(taoQrProblem(context, payload, forContact = true))
        }
    }
    fun perform(action: TaoChatRowAction, contact: TaoContact) {
        val id = contact.accountId
        when (action) {
            TaoChatRowAction.PIN -> scope.launch { repository.setChatPinned(id, true) }
            TaoChatRowAction.UNPIN -> scope.launch { repository.setChatPinned(id, false) }
            TaoChatRowAction.MARK_UNREAD -> scope.launch { repository.markChatUnread(id) }
            TaoChatRowAction.MARK_READ -> scope.launch { repository.markChatRead(id) }
            TaoChatRowAction.MUTE -> Unit // Its choices follow in the menu.
            TaoChatRowAction.UNMUTE -> scope.launch { repository.setMute(id, null) }
            TaoChatRowAction.MUTE_HOUR, TaoChatRowAction.MUTE_MORNING, TaoChatRowAction.MUTE_FOREVER ->
                scope.launch { repository.setMute(id, TaoChatRowAction.muteChoices.getValue(action)) }
            TaoChatRowAction.CONTACT_INFO -> showContactInfo(id)
            TaoChatRowAction.TALK -> { searching = false; query = ""; talk(id) }
            TaoChatRowAction.REMOVE -> removing = contact
            TaoChatRowAction.LEAVE_GROUP -> leaving = contact
        }
    }
    BackHandler(enabled = searching) { searching = false; query = "" }
    LaunchedEffect(listState.isScrollInProgress) { if (listState.isScrollInProgress) openRow = null }
    LaunchedEffect(searching, query) { openRow = null }
    Scaffold(
        containerColor = TaoTheme.colors.paper,
        modifier = Modifier.padding(bottom = contentPadding.calculateBottomPadding()),
        topBar = {
            TopAppBar(
                expandedHeight = taoTopBarHeight(),
                colors = TopAppBarDefaults.topAppBarColors(containerColor = TaoTheme.colors.paper),
                navigationIcon = {
                    if (searching) IconButton(onClick = { searching = false; query = "" }) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = stringResource(R.string.back))
                    }
                },
                title = {
                    if (searching) TaoChatSearchField(query, onQuery = { query = it }, onSubmit = { rows.firstOrNull()?.let { open(it.contact.accountId) } })
                    else Column {
                        Text(taoShownAccountName() ?: stringResource(R.string.tab_chats), fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        TaoConnectionLine(state)
                    }
                },
                actions = {
                    if (!searching) {
                        IconButton(onClick = { searching = true }) { Icon(Icons.Filled.Search, contentDescription = stringResource(R.string.search_chats)) }
                        IconButton(onClick = { directory = true }) { Icon(Icons.Filled.Edit, contentDescription = stringResource(R.string.new_chat)) }
                        // The Apple clients' Quick Actions; Search Messages is the history search.
                        Box {
                            IconButton(onClick = { quickActions = true }) { Icon(Icons.Filled.MoreVert, contentDescription = stringResource(R.string.quick_actions)) }
                            DropdownMenu(expanded = quickActions, onDismissRequest = { quickActions = false }) {
                                DropdownMenuItem(text = { Text(stringResource(R.string.add_contact)) }, leadingIcon = { Icon(TaoIcons.PersonAdd, null) },
                                    onClick = { quickActions = false; adding = true })
                                DropdownMenuItem(text = { Text(stringResource(R.string.my_baukode)) }, leadingIcon = { Icon(TaoIcons.Baukode, null) },
                                    onClick = { quickActions = false; showMyBaukode() })
                                HorizontalDivider(color = TaoTheme.colors.separator)
                                DropdownMenuItem(text = { Text(stringResource(R.string.history_search)) }, leadingIcon = { Icon(Icons.Filled.Search, null) },
                                    onClick = { quickActions = false; onSearchMessages() })
                            }
                        }
                    }
                }
            )
        }
    ) { padding ->
        PullToRefreshBox(
            isRefreshing = refreshing,
            onRefresh = { scope.launch { refreshing = true; try { repository.refresh() } finally { refreshing = false } } },
            modifier = Modifier.fillMaxSize().padding(padding)
        ) {
            LazyColumn(Modifier.fillMaxSize(), state = listState, contentPadding = PaddingValues(bottom = 12.dp)) {
                if (state.contactRequests.isNotEmpty() && !filtering) {
                    item(key = "requests") {
                        Text(stringResource(R.string.contact_requests), fontSize = 14.sp, fontWeight = FontWeight.SemiBold,
                            color = TaoTheme.colors.incomingSecondary,
                            modifier = Modifier.padding(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 4.dp).semantics { heading() })
                    }
                    items(state.contactRequests, key = { "request-${it.accountId}" }) { request ->
                        val requestName = request.shownName()
                        TaoContactRequestRow(request, answering = request.accountId in state.answeringRequests,
                            onAccept = { scope.launch { repository.acceptContactRequest(request.accountId)?.let(::open) } },
                            onDecline = { scope.launch { repository.declineContactRequest(request.accountId) } },
                            onBlock = if (state.supportsBlocks) ({ blockRequest = request }) else null,
                            onReport = if (state.supportsReports) ({ reportRequest = TaoReportTarget(request.accountId, requestName, chatId = request.accountId) }) else null)
                    }
                }
                val chatRow: @Composable (TaoChatSummary) -> Unit = { summary ->
                    val id = summary.contact.accountId
                    TaoChatRow(summary, previews.getValue(id), open = openRow == id,
                        onOpenChange = { opened -> if (opened) openRow = id else if (openRow == id) openRow = null },
                        onClick = { open(id) }, onAction = { perform(it, summary.contact) }, frozen = id in state.frozenContacts,
                        canLeaveGroup = state.groups[id]?.canLeave == true, canMute = state.supportsChatMute, muted = id in state.muted)
                }
                if (feed == null || feedAt == null) items(rows, key = { it.contact.accountId }) { chatRow(it) }
                else {
                    items(rows.subList(0, feedAt), key = { it.contact.accountId }) { chatRow(it) }
                    item(key = TaoSystemMessages.FEED_ID) {
                        TaoSystemFeedRow(feed, onMarkRead = { scope.launch { repository.markSystemFeedRead() } }, chatName = { taoKnownChatName(state, it) }) { openRow = null; onOpenSystemFeed() }
                    }
                    items(rows.subList(feedAt, rows.size), key = { it.contact.accountId }) { chatRow(it) }
                }
                if (rows.isEmpty() && filtering) item(key = "no-results") {
                    Text(stringResource(R.string.contacts_no_results, query.trim()), color = TaoTheme.colors.incomingSecondary, fontSize = 15.sp,
                        textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth().padding(32.dp))
                } else if (state.chats.isEmpty() && state.contactRequests.isEmpty() && state.systemFeed == null) item(key = "empty") {
                    TaoChatsEmpty(state, onAddContact = { adding = true }, onMyBaukode = ::showMyBaukode)
                }
            }
        }
    }
    if (adding) TaoAddContactDialog(onDismiss = { adding = false }, onScan = { adding = false; scanContact() }) { link ->
        adding = false
        scope.launch { repository.addContact(link)?.let(::open) }
    }
    // The directory steps aside for what its action rows open: the scanner draws under any sheet.
    if (directory) TaoContactsDirectory(state, onDismiss = { directory = false },
        onOpen = { directory = false; open(it) },
        onContactInfo = { directory = false; showContactInfo(it.accountId) },
        onAddContact = { directory = false; adding = true },
        onMyBaukode = { directory = false; showMyBaukode() },
        onScan = { directory = false; scanContact() },
        onPin = { contact, pinned -> scope.launch { repository.setChatPinned(contact.accountId, pinned) } },
        onTalk = { directory = false; searching = false; query = ""; talk(it.accountId) },
        onRemove = { removing = it },
        onNewGroup = if (state.groupsManager) ({ directory = false; creatingGroup = true }) else null)
    if (creatingGroup) TaoNewGroupSheet(state, repository, onDismiss = { creatingGroup = false }) { id ->
        creatingGroup = false
        // The admin in it: its chat opens; outside it: its Group Info, from Settings › Groups.
        if (repository.state.value.contacts.any { it.accountId == id }) open(id)
    }
    leaving?.let { group ->
        AlertDialog(
            onDismissRequest = { leaving = null },
            title = { Text(stringResource(R.string.group_leave_title, group.displayName)) },
            text = { Text(stringResource(R.string.group_leave_message)) },
            confirmButton = { TextButton(onClick = { leaving = null; scope.launch { repository.leaveGroup(group.accountId) } }) {
                Text(stringResource(R.string.group_leave_button), color = TaoTheme.colors.danger)
            } },
            dismissButton = { TextButton(onClick = { leaving = null }) { Text(stringResource(R.string.cancel)) } }
        )
    }
    if (sharing) TaoContactLinkDialog(state, repository, onDismiss = { sharing = false; repository.dismissContactLink() })
    blockRequest?.let { request ->
        TaoBlockConfirmDialog(request.shownName(), onBlock = { blockRequest = null; scope.launch { repository.block(request.accountId) } },
            onDismiss = { blockRequest = null })
    }
    reportRequest?.let { target -> TaoReportSheet(repository, target, state.supportsBlocks) { reportRequest = null } }
    removing?.let { contact ->
        AlertDialog(
            onDismissRequest = { removing = null },
            title = { Text(stringResource(R.string.remove_contact_title, contact.displayName)) },
            text = { Text(stringResource(R.string.remove_contact_explanation)) },
            confirmButton = { TextButton(onClick = { removing = null; scope.launch { repository.removeContact(contact.accountId) } }) {
                Text(stringResource(R.string.remove), color = TaoTheme.colors.danger)
            } },
            dismissButton = { TextButton(onClick = { removing = null }) { Text(stringResource(R.string.cancel)) } }
        )
    }
}

/** The search field in the title's place: focused when it opens; Search opens the first match. */
@Composable
private fun TaoChatSearchField(query: String, onQuery: (String) -> Unit, onSubmit: () -> Unit) {
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { focus.requestFocus() }
    TextField(
        query, onQuery, singleLine = true, placeholder = { Text(stringResource(R.string.search)) },
        trailingIcon = { if (query.isNotEmpty()) IconButton(onClick = { onQuery("") }) { Icon(Icons.Filled.Close, contentDescription = stringResource(R.string.clear_search)) } },
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search), keyboardActions = KeyboardActions(onSearch = { onSubmit() }),
        colors = TextFieldDefaults.colors(
            focusedContainerColor = Color.Transparent, unfocusedContainerColor = Color.Transparent,
            focusedIndicatorColor = Color.Transparent, unfocusedIndicatorColor = Color.Transparent
        ),
        modifier = Modifier.fillMaxWidth().focusRequester(focus)
    )
}

/**
 * No chats (docs/client-ui.md §4.3.1 "States"): while the first sync runs, a spinner — never "No
 * Chats Yet" — then Add Contact and Show My Baukode.
 */
@Composable
private fun TaoChatsEmpty(state: TaoAppState, onAddContact: () -> Unit, onMyBaukode: () -> Unit) {
    val colors = TaoTheme.colors
    Column(Modifier.fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (taoIsUpdating(state)) {
            CircularProgressIndicator(Modifier.size(28.dp), strokeWidth = 2.dp)
            Text(stringResource(R.string.chats_loading), color = colors.incomingSecondary)
            return@Column
        }
        TaoLogo(64.dp)
        Text(stringResource(R.string.chats_empty_title), fontWeight = FontWeight.SemiBold, fontSize = 18.sp, modifier = Modifier.semantics { heading() })
        Text(stringResource(R.string.chats_empty), color = colors.incomingSecondary, textAlign = TextAlign.Center)
        Button(onClick = onAddContact) { Text(stringResource(R.string.add_contact)) }
        OutlinedButton(onClick = onMyBaukode) { Text(stringResource(R.string.show_my_baukode)) }
    }
}

/** Why a scanned code does nothing here (I-QR-03 of the Apple clients: the wrong kind is refused, with a reason). */
internal fun taoQrProblem(context: android.content.Context, payload: TaoQrPayload, forContact: Boolean): String = context.getString(when (payload) {
    is TaoQrPayload.Transfer -> R.string.baukode_transfer_not_contact
    is TaoQrPayload.Contact -> if (forContact) R.string.baukode_unsupported else R.string.baukode_contact_not_transfer
    TaoQrPayload.KeyExport -> R.string.baukode_key_export
    is TaoQrPayload.Invite -> if (forContact) R.string.invite_not_contact else R.string.invite_already_have_account
    TaoQrPayload.Unsupported -> R.string.baukode_unsupported
})

/** The first sync since launch still runs, and nothing has failed yet (docs/client-ui.md §4.21 "Updating…"). */
internal fun taoIsUpdating(state: TaoAppState): Boolean = state.status.isBlank() && (!state.online || !state.historyLoaded)

/** "Updating…" with a spinner while the first sync runs, "Offline · reason" when the server cannot be reached, nothing once up to date. */
@Composable
internal fun TaoConnectionLine(state: TaoAppState) {
    val colors = TaoTheme.colors
    when {
        !state.online && state.status.isNotBlank() -> Text(stringResource(R.string.status_offline_reason, state.status), fontSize = 12.sp,
            color = colors.incomingSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
        taoIsUpdating(state) -> Row(verticalAlignment = Alignment.CenterVertically) {
            CircularProgressIndicator(Modifier.size(10.dp), strokeWidth = 1.5.dp, color = colors.incomingSecondary)
            Text(stringResource(R.string.status_updating), fontSize = 12.sp, color = colors.incomingSecondary, maxLines = 1,
                modifier = Modifier.padding(start = 6.dp))
        }
    }
}

/**
 * One chat (docs/client-ui.md §4.3.1 "Row anatomy"): name, Bot badge, pin and time over the
 * preview and the unread badge. A long press opens its menu; a swipe toward the trailing edge
 * uncovers Unread/Read and Pin — a full one runs the first — and toward the leading edge Remove.
 * A tap on a video avatar plays it in place instead of opening the chat.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TaoChatRow(
    summary: TaoChatSummary,
    preview: TaoRowPreview,
    open: Boolean,
    onOpenChange: (Boolean) -> Unit,
    onClick: () -> Unit,
    onAction: (TaoChatRowAction) -> Unit,
    /** docs/client.md "Frozen accounts": `frozen_contact_badge` after the name, the avatar at 50 %. */
    frozen: Boolean = false,
    /** A group this account is in: its menu offers Leave Group…. */
    canLeaveGroup: Boolean = false,
    /** docs/client.md "Muting a chat": the menu offers Mute, or Unmute for a chat `muted` now, which has the crossed bell and a grey badge. */
    canMute: Boolean = false,
    muted: Boolean = false
) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val message = summary.lastMessage
    val unread = summary.unread > 0
    val actions = taoChatRowActions(summary, canLeaveGroup, canMute, muted)
    // TalkBack has no submenu: its actions name each length of a mute.
    val spoken = actions.flatMap { if (it == TaoChatRowAction.MUTE) TaoChatRowAction.muteChoices.keys else listOf(it) }
    var menu by remember { mutableStateOf(false) }
    var muteMenu by remember { mutableStateOf(false) }
    val groupInfo = stringResource(R.string.group_info)
    val labels = (actions + TaoChatRowAction.muteChoices.keys).associateWith { if (it == TaoChatRowAction.CONTACT_INFO && summary.contact.kind == TaoGroups.KIND) groupInfo else taoChatRowActionTitle(it) }
    val muteLabel = taoChatRowActionTitle(TaoChatRowAction.MUTE)
    val swipeLabels = actions.associateWith { taoChatRowSwipeTitle(it) }
    val leading = actions.filter { it == TaoChatRowAction.MARK_READ || it == TaoChatRowAction.MARK_UNREAD } +
        actions.filter { it == TaoChatRowAction.PIN || it == TaoChatRowAction.UNPIN }
    val pinned = stringResource(R.string.pinned)
    Box {
        TaoSwipeRow(
            leading = leading.map { TaoSwipeButton(swipeLabels.getValue(it), taoChatRowActionIcon(it), taoChatRowSwipeColor(it)) { onAction(it) } },
            trailing = actions.filter { it == TaoChatRowAction.REMOVE }.map { TaoSwipeButton(swipeLabels.getValue(it), TaoIcons.Delete, colors.danger) { onAction(it) } },
            open = open,
            onOpenChange = onOpenChange
        ) {
            Row(
                Modifier.fillMaxWidth().background(colors.paper)
                    .combinedClickable(onClick = { if (open) onOpenChange(false) else onClick() }, onLongClick = { menu = true })
                    .semantics { customActions = spoken.map { action ->
                        val label = labels.getValue(action)
                        CustomAccessibilityAction(if (action in TaoChatRowAction.muteChoices) "$muteLabel: $label" else label) { onAction(action); true }
                    } }
                    .padding(horizontal = 16.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                // A video avatar plays where it is tapped; a row swiped open closes on any tap, the avatar's too.
                Box(Modifier.alpha(if (frozen) 0.5f else 1f)) {
                    TaoAvatar(summary.contact, 52.dp, online = summary.online, tapToPlay = !open, onLongPress = { menu = true })
                }
                Column(Modifier.weight(1f).padding(start = 12.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Row(Modifier.weight(1f), verticalAlignment = Alignment.CenterVertically) {
                            Text(summary.contact.shownName(), fontWeight = if (unread) FontWeight.Bold else FontWeight.SemiBold, fontSize = 16.sp,
                                maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                            if (summary.contact.isBot) { Spacer(Modifier.width(6.dp)); TaoBotBadge() }
                            if (frozen) { Spacer(Modifier.width(6.dp)); TaoFrozenBadge() }
                            if (muted) TaoMutedBell(Modifier.padding(start = 6.dp))
                        }
                        if (summary.pinned) Icon(TaoIcons.Pin, contentDescription = pinned, tint = colors.incomingSecondary.copy(alpha = 0.6f),
                            modifier = Modifier.padding(start = 6.dp, end = 4.dp).size(14.dp))
                        if (message != null) Text(TaoTime.row(context, message.sentAt), fontSize = 12.sp,
                            color = if (unread) colors.accentText else colors.incomingSecondary)
                    }
                    Row(verticalAlignment = Alignment.Top) {
                        TaoRowPreviewText(preview, message, unread, Modifier.weight(1f))
                        if (unread) {
                            Spacer(Modifier.width(8.dp))
                            Box(Modifier.padding(top = 2.dp).defaultMinSize(minWidth = 22.dp, minHeight = 22.dp).clip(CircleShape)
                                .background(if (muted) colors.incomingSecondary else colors.badgeFill)
                                .padding(horizontal = 6.dp), contentAlignment = Alignment.Center) {
                                Text(if (summary.unread > 99) "99+" else summary.unread.toString(), color = if (muted) colors.paper else colors.onBadge, fontSize = 12.sp,
                                    fontWeight = FontWeight.SemiBold)
                            }
                        }
                    }
                }
            }
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false; muteMenu = false }) {
            if (muteMenu) TaoChatRowAction.muteChoices.keys.forEach { choice ->
                DropdownMenuItem(text = { Text(labels.getValue(choice)) }, onClick = { menu = false; muteMenu = false; onAction(choice) })
            } else actions.forEach { action ->
                val danger = action == TaoChatRowAction.REMOVE
                if (danger) HorizontalDivider(color = colors.separator)
                DropdownMenuItem(
                    text = { Text(labels.getValue(action), color = if (danger) colors.danger else Color.Unspecified) },
                    leadingIcon = { Icon(taoChatRowActionIcon(action), null, tint = if (danger) colors.danger else colors.incomingSecondary) },
                    trailingIcon = if (action != TaoChatRowAction.MUTE) null else ({ Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, tint = colors.incomingSecondary) }),
                    onClick = { if (action == TaoChatRowAction.MUTE) muteMenu = true else { menu = false; onAction(action) } }
                )
            }
        }
    }
    HorizontalDivider(Modifier.padding(start = 80.dp), color = colors.separator, thickness = 0.5.dp)
}

/** "typing…" in the accent, "Draft: " in red before the draft, "You: " after my own message's tick, else the plain line. */
@Composable
private fun TaoRowPreviewText(preview: TaoRowPreview, message: TaoMessage?, unread: Boolean, modifier: Modifier) {
    val colors = TaoTheme.colors
    val secondary = colors.incomingSecondary
    when (preview.kind) {
        TaoRowPreview.Kind.TYPING -> Text(preview.text, color = colors.accentText, fontSize = 14.sp, maxLines = 1, modifier = modifier)
        TaoRowPreview.Kind.DRAFT -> {
            val prefix = stringResource(R.string.draft_prefix)
            Text(buildAnnotatedString { withStyle(SpanStyle(color = colors.danger)) { append(prefix) }; append(preview.text) },
                color = secondary, fontSize = 14.sp, maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = modifier)
        }
        TaoRowPreview.Kind.MESSAGE -> Row(modifier, verticalAlignment = Alignment.Top) {
            val outgoing = message?.outgoing == true
            if (message != null && outgoing) TaoStatusIcon(message, secondary, Modifier.padding(top = 2.dp, end = 4.dp).size(15.dp))
            Text(if (outgoing) stringResource(R.string.you_prefix, preview.text) else preview.text, fontSize = 14.sp, maxLines = 2,
                overflow = TextOverflow.Ellipsis, fontWeight = if (unread) FontWeight.SemiBold else FontWeight.Normal,
                color = if (unread) colors.incomingText else secondary)
        }
        TaoRowPreview.Kind.INVITATION -> Text(preview.text, color = secondary, fontSize = 14.sp, maxLines = 1, modifier = modifier)
    }
}

@Composable
private fun taoChatRowActionTitle(action: TaoChatRowAction): String = stringResource(when (action) {
    TaoChatRowAction.PIN -> R.string.pin_chat
    TaoChatRowAction.UNPIN -> R.string.unpin_chat
    TaoChatRowAction.MARK_UNREAD -> R.string.mark_as_unread
    TaoChatRowAction.MARK_READ -> R.string.mark_as_read
    TaoChatRowAction.MUTE -> R.string.mute
    TaoChatRowAction.UNMUTE -> R.string.unmute
    TaoChatRowAction.MUTE_HOUR -> R.string.mute_hour
    TaoChatRowAction.MUTE_MORNING -> R.string.mute_morning
    TaoChatRowAction.MUTE_FOREVER -> R.string.mute_forever
    TaoChatRowAction.CONTACT_INFO -> R.string.contact_info
    TaoChatRowAction.TALK -> R.string.talk
    TaoChatRowAction.REMOVE -> R.string.remove_contact_ellipsis
    TaoChatRowAction.LEAVE_GROUP -> R.string.group_leave_action
})

/** What the row's swipe buttons say; an action that has no button says its menu title. */
@Composable
private fun taoChatRowSwipeTitle(action: TaoChatRowAction): String = stringResource(when (action) {
    TaoChatRowAction.PIN -> R.string.pin
    TaoChatRowAction.UNPIN -> R.string.unpin
    TaoChatRowAction.MARK_UNREAD -> R.string.swipe_unread
    TaoChatRowAction.MARK_READ -> R.string.swipe_read
    TaoChatRowAction.MUTE, TaoChatRowAction.MUTE_HOUR, TaoChatRowAction.MUTE_MORNING, TaoChatRowAction.MUTE_FOREVER -> R.string.mute
    TaoChatRowAction.UNMUTE -> R.string.unmute
    TaoChatRowAction.CONTACT_INFO -> R.string.contact_info
    TaoChatRowAction.TALK -> R.string.talk
    TaoChatRowAction.REMOVE -> R.string.remove
    TaoChatRowAction.LEAVE_GROUP -> R.string.group_leave_button
})

private fun taoChatRowActionIcon(action: TaoChatRowAction): ImageVector = when (action) {
    TaoChatRowAction.PIN, TaoChatRowAction.UNPIN -> TaoIcons.Pin
    TaoChatRowAction.MARK_UNREAD -> TaoIcons.MarkUnread
    TaoChatRowAction.MARK_READ -> TaoIcons.MarkRead
    TaoChatRowAction.MUTE, TaoChatRowAction.MUTE_HOUR, TaoChatRowAction.MUTE_MORNING, TaoChatRowAction.MUTE_FOREVER -> TaoIcons.NotificationsOff
    TaoChatRowAction.UNMUTE -> Icons.Filled.Notifications
    TaoChatRowAction.CONTACT_INFO -> Icons.Outlined.Info
    TaoChatRowAction.TALK -> TaoIcons.Talk
    TaoChatRowAction.REMOVE -> TaoIcons.Delete
    TaoChatRowAction.LEAVE_GROUP -> TaoIcons.Leave
}

/** The iOS swipe tints: accent for Unread/Read, orange for Pin. */
@Composable
private fun taoChatRowSwipeColor(action: TaoChatRowAction): Color = when (action) {
    TaoChatRowAction.PIN, TaoChatRowAction.UNPIN -> TaoTheme.colors.warning
    TaoChatRowAction.REMOVE, TaoChatRowAction.LEAVE_GROUP -> TaoTheme.colors.danger
    else -> TaoTheme.colors.accentFill
}

private class TaoSwipeButton(val title: String, val icon: ImageVector, val color: Color, val onClick: () -> Unit)

private enum class TaoSwipe { Closed, Leading, LeadingFull, Trailing }

/**
 * A row that slides aside to uncover its actions. Past the leading buttons it settles open; a
 * swipe across the row runs the first leading action (the full swipe of iOS). A tapped button
 * runs and closes. `open` closes the row from outside, when another one opens.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TaoSwipeRow(
    leading: List<TaoSwipeButton>,
    trailing: List<TaoSwipeButton>,
    open: Boolean,
    onOpenChange: (Boolean) -> Unit,
    content: @Composable () -> Unit
) {
    val density = LocalDensity.current
    val rtl = LocalLayoutDirection.current == LayoutDirection.Rtl
    val scope = rememberCoroutineScope()
    val button = with(density) { 76.dp.toPx() }
    val state = remember(density) {
        AnchoredDraggableState(TaoSwipe.Closed, positionalThreshold = { distance -> distance * 0.5f },
            velocityThreshold = { with(density) { 400.dp.toPx() } }, snapAnimationSpec = tween(), decayAnimationSpec = exponentialDecay())
    }
    var width by remember { mutableIntStateOf(0) }
    LaunchedEffect(width, leading.size, trailing.size) {
        state.updateAnchors(DraggableAnchors {
            TaoSwipe.Closed at 0f
            if (leading.isNotEmpty()) {
                TaoSwipe.Leading at button * leading.size
                if (width > button * (leading.size + 1)) TaoSwipe.LeadingFull at width.toFloat()
            }
            if (trailing.isNotEmpty()) TaoSwipe.Trailing at -button * trailing.size
        })
    }
    LaunchedEffect(state.settledValue) {
        when (state.settledValue) {
            TaoSwipe.LeadingFull -> { leading.first().onClick(); state.animateTo(TaoSwipe.Closed) }
            TaoSwipe.Closed -> onOpenChange(false)
            else -> onOpenChange(true)
        }
    }
    LaunchedEffect(open) { if (!open && state.settledValue != TaoSwipe.Closed) state.animateTo(TaoSwipe.Closed) }
    val offset = if (state.offset.isNaN()) 0f else state.offset
    Box(Modifier.fillMaxWidth().onSizeChanged { width = it.width }) {
        Row(Modifier.matchParentSize()) {
            if (offset > 0f) Row(Modifier.fillMaxHeight().width(with(density) { offset.toDp() })) {
                leading.forEachIndexed { index, action ->
                    // The first button takes the room a longer swipe uncovers.
                    TaoSwipeButtonView(action, if (index == 0) Modifier.weight(1f) else Modifier.width(76.dp)) {
                        action.onClick(); scope.launch { state.animateTo(TaoSwipe.Closed) }
                    }
                }
            }
            Spacer(Modifier.weight(1f))
            if (offset < 0f) Row(Modifier.fillMaxHeight().width(with(density) { (-offset).toDp() })) {
                trailing.forEach { action ->
                    TaoSwipeButtonView(action, Modifier.weight(1f)) { action.onClick(); scope.launch { state.animateTo(TaoSwipe.Closed) } }
                }
            }
        }
        Box(Modifier.offset { IntOffset(offset.roundToInt(), 0) }.anchoredDraggable(state, reverseDirection = rtl, orientation = Orientation.Horizontal)) {
            content()
        }
    }
}

@Composable
private fun TaoSwipeButtonView(action: TaoSwipeButton, modifier: Modifier, onClick: () -> Unit) {
    Column(
        modifier.fillMaxHeight().background(action.color).clickable(onClick = onClick).clearAndSetSemantics { },
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center
    ) {
        val content = TaoTheme.colors.contentOn(action.color)
        Icon(action.icon, contentDescription = null, tint = content, modifier = Modifier.size(22.dp))
        Text(action.title, color = content, fontSize = 12.sp, fontWeight = FontWeight.SemiBold, maxLines = 1,
            modifier = Modifier.padding(top = 4.dp, start = 4.dp, end = 4.dp))
    }
}

/**
 * Someone who asked to add this account (docs/client-ui.md §4.3.1, §4.22.4): Block (when the broker
 * lists `blocks`), Decline or Accept; a long press offers Report (with `reports`). TalkBack reads the
 * row as "<name> wants to add you", with the answers as its actions.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TaoContactRequestRow(request: TaoContact, answering: Boolean, onAccept: () -> Unit, onDecline: () -> Unit,
                                 onBlock: (() -> Unit)? = null, onReport: (() -> Unit)? = null) {
    val colors = TaoTheme.colors
    val name = request.shownName()
    val description = stringResource(R.string.contact_request_description, name)
    val accept = stringResource(R.string.contact_request_accept)
    val decline = stringResource(R.string.contact_request_decline)
    val block = stringResource(R.string.block_button)
    val report = stringResource(R.string.report_contact, name)
    val padding = PaddingValues(horizontal = 14.dp, vertical = 8.dp)
    var menu by remember { mutableStateOf(false) }
    Row(
        Modifier.fillMaxWidth().combinedClickable(enabled = onReport != null, onLongClick = { menu = true }, onClick = {})
            .padding(horizontal = 16.dp, vertical = 8.dp).semantics(mergeDescendants = true) {
            contentDescription = description
            if (!answering) customActions = listOfNotNull(
                CustomAccessibilityAction(accept) { onAccept(); true },
                CustomAccessibilityAction(decline) { onDecline(); true },
                onBlock?.let { CustomAccessibilityAction(block) { it(); true } },
                onReport?.let { CustomAccessibilityAction(report) { it(); true } }
            )
        },
        verticalAlignment = Alignment.CenterVertically
    ) {
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            onReport?.let { DropdownMenuItem(text = { Text(report) }, leadingIcon = { Icon(TaoIcons.Report, contentDescription = null) },
                onClick = { menu = false; it() }) }
        }
        TaoAvatar(request, 52.dp)
        Column(Modifier.weight(1f).padding(start = 12.dp).clearAndSetSemantics { }, verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(name, fontWeight = FontWeight.SemiBold, fontSize = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(stringResource(R.string.contact_request_subtitle), color = colors.incomingSecondary, fontSize = 14.sp, maxLines = 1,
                overflow = TextOverflow.Ellipsis)
        }
        onBlock?.let {
            TextButton(onClick = it, enabled = !answering, contentPadding = PaddingValues(horizontal = 8.dp, vertical = 8.dp)) {
                Text(block, color = colors.danger)
            }
        }
        OutlinedButton(onClick = onDecline, enabled = !answering, contentPadding = padding, modifier = Modifier.padding(start = 4.dp)) {
            Text(decline)
        }
        Button(onClick = onAccept, enabled = !answering, contentPadding = padding, modifier = Modifier.padding(start = 8.dp)) {
            // While the answer is on its way a spinner takes the word's place, and the button keeps its width.
            Box(contentAlignment = Alignment.Center) {
                Text(accept, color = if (answering) Color.Transparent else Color.Unspecified)
                if (answering) CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
            }
        }
    }
    HorizontalDivider(Modifier.padding(start = 80.dp), color = colors.separator, thickness = 0.5.dp)
}

/** Clock while pending, one tick once accepted, two once the other side read it, ! when refused. */
@Composable
internal fun TaoStatusIcon(message: TaoMessage, tint: Color, modifier: Modifier = Modifier) {
    val (icon, color) = when {
        message.undelivered -> TaoIcons.Error to TaoTheme.colors.danger
        message.status == "pending" -> TaoIcons.Clock to tint
        message.readBy.isNotEmpty() -> TaoIcons.DoneAll to tint
        else -> TaoIcons.Done to tint
    }
    Icon(icon, contentDescription = null, tint = color, modifier = modifier)
}

@Composable
internal fun TaoAddContactDialog(onDismiss: () -> Unit, onScan: () -> Unit, onAdd: (String) -> Unit) {
    var value by remember { mutableStateOf("") }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.add_contact)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(stringResource(R.string.add_contact_explanation), color = TaoTheme.colors.incomingSecondary, fontSize = 14.sp)
                OutlinedTextField(value, { value = it }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                    label = { Text(stringResource(R.string.add_contact_field)) }, shape = RoundedCornerShape(12.dp))
                OutlinedButton(onClick = onScan, modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(12.dp)) {
                    Icon(TaoIcons.BaukodeScan, contentDescription = null, tint = TaoTheme.colors.accentText, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text(stringResource(R.string.baukode_scan), color = TaoTheme.colors.accentText)
                }
            }
        },
        confirmButton = { TextButton(enabled = value.isNotBlank(), onClick = { onAdd(value.trim()) }) { Text(stringResource(R.string.add)) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) } }
    )
}
