package team.oranges.tao

import android.content.Context
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CheckboxDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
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
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import java.text.DateFormat
import java.util.Date

/** The words of a system line (docs/group-chats.md §6.5), names joined as the language joins a list. */
internal fun taoGroupEventText(context: Context, event: TaoGroupEvent): String {
    val names = event.names.joinToString(", ")
    return when (event.kind) {
        TaoGroupEvent.Kind.CREATED -> context.getString(R.string.group_event_created)
        TaoGroupEvent.Kind.JOINED -> context.getString(R.string.group_event_joined, names)
        TaoGroupEvent.Kind.REMOVED -> context.getString(R.string.group_event_removed, names)
        TaoGroupEvent.Kind.LEFT -> context.getString(R.string.group_event_left, names)
        TaoGroupEvent.Kind.RENAMED -> context.getString(R.string.group_event_renamed, event.title.orEmpty())
        TaoGroupEvent.Kind.ARCHIVED -> context.getString(R.string.group_event_archived)
        TaoGroupEvent.Kind.UNARCHIVED -> context.getString(R.string.group_event_unarchived)
        TaoGroupEvent.Kind.HANDED_OVER -> context.getString(R.string.group_event_handed_over, names)
        TaoGroupEvent.Kind.FROZEN -> context.getString(R.string.group_frozen, event.names.getOrElse(0) { "" }, event.names.getOrElse(1) { "" })
        TaoGroupEvent.Kind.WE_JOINED -> context.getString(R.string.we_event_joined, names)
        TaoGroupEvent.Kind.WE_REMOVED -> context.getString(R.string.we_event_removed, names)
        TaoGroupEvent.Kind.WE_HANDED_OVER -> context.getString(R.string.we_event_handed_over, names)
        TaoGroupEvent.Kind.WE_FROZEN -> context.getString(R.string.we_frozen, event.names.getOrElse(0) { "" }, event.names.getOrElse(1) { "" })
        TaoGroupEvent.Kind.MESSAGE_WAITING -> context.getString(R.string.shared_message_waiting)
        TaoGroupEvent.Kind.MESSAGE_EXPIRED -> context.getString(R.string.shared_message_expired)
        TaoGroupEvent.Kind.MESSAGE_REMOVED_FROM_GROUP -> context.getString(R.string.shared_message_removed_from_group, names)
        TaoGroupEvent.Kind.MESSAGE_REMOVED_FROM_WE -> context.getString(R.string.shared_message_removed_from_we, names)
        TaoGroupEvent.Kind.MESSAGE_OUTDATED -> context.getString(R.string.shared_message_outdated, names)
    }
}

/** A system line: centred, a caption, never a bubble (docs/group-chats.md §6.3). */
@Composable
internal fun TaoGroupSystemLine(event: TaoGroupEvent) {
    val context = LocalContext.current
    Box(Modifier.fillMaxWidth().padding(vertical = 6.dp), contentAlignment = Alignment.Center) {
        Text(taoGroupEventText(context, event), fontSize = 12.sp, lineHeight = 16.sp, color = TaoTheme.colors.incomingSecondary, textAlign = TextAlign.Center,
            modifier = Modifier.clip(RoundedCornerShape(10.dp)).background(TaoTheme.colors.incomingBubble).padding(horizontal = 10.dp, vertical = 4.dp))
    }
}

/** Instead of the composer: "You are no longer in this group." or "This group is archived." (§6.3). */
@Composable
internal fun TaoGroupReadOnlyBar(archived: Boolean) {
    Text(stringResource(if (archived) R.string.group_archived_bar else R.string.group_not_member), fontSize = 14.sp,
        color = TaoTheme.colors.incomingSecondary, textAlign = TextAlign.Center,
        modifier = Modifier.fillMaxWidth().background(TaoTheme.colors.paper).navigationBarsPadding().padding(horizontal = 16.dp, vertical = 14.dp))
}

/** Rule 3 (docs/group-chats.md §4.1): instead of the composer, until the person compares the codes and accepts the admin. */
@Composable
internal fun TaoGroupForeignAdminBar(group: TaoGroupView, onCompare: () -> Unit, onAccept: () -> Unit) {
    val colors = TaoTheme.colors
    Column(Modifier.fillMaxWidth().background(colors.paper).navigationBarsPadding().padding(horizontal = 16.dp, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(stringResource(R.string.group_foreign_admin, group.adminName, group.pinnedAdminName ?: "—"), fontSize = 14.sp, lineHeight = 19.sp,
            color = colors.incomingText)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            TextButton(onClick = onCompare) { Text(stringResource(R.string.group_compare_code)) }
            TextButton(onClick = onAccept) { Text(stringResource(R.string.group_accept_admin)) }
        }
    }
}

/** Over the timeline, not instead of the composer (§6.3): a member's key changed, and their copies wait. */
@Composable
internal fun TaoGroupKeyBanner(member: TaoGroupMemberView, onCompare: () -> Unit, onAccept: () -> Unit) {
    val colors = TaoTheme.colors
    Column(Modifier.fillMaxWidth().background(colors.unreadBandFill).padding(horizontal = 16.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(stringResource(R.string.group_key_changed_bar, member.name), fontSize = 13.sp, lineHeight = 17.sp, color = colors.incomingText)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            TextButton(onClick = onCompare) { Text(stringResource(R.string.group_compare_code)) }
            TextButton(onClick = onAccept) { Text(stringResource(R.string.group_accept_key)) }
        }
    }
}

/** Over the composer while what is typed goes to the bot (§6.3): the transparency line. */
@Composable
internal fun TaoGroupBotLine(botName: String) {
    Row(Modifier.fillMaxWidth().background(TaoTheme.colors.paper).padding(horizontal = 16.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(TaoIcons.Bot, contentDescription = null, tint = TaoTheme.colors.accentText, modifier = Modifier.size(16.dp))
        Text(stringResource(R.string.group_bot_reads, botName), fontSize = 13.sp, color = TaoTheme.colors.accentText, maxLines = 2,
            modifier = Modifier.padding(start = 8.dp))
    }
}

/** The `@` suggestion (§6.3): the bot first, then the people by name, filtered by what follows the `@`. */
@Composable
internal fun TaoMentionSuggestions(candidates: List<TaoGroupMemberView>, query: String, onPick: (TaoGroupMemberView) -> Unit) {
    val shown = remember(candidates, query) {
        candidates.filter { !it.isSelf && (query.isEmpty() || it.name.startsWith(query, ignoreCase = true)) && !it.name.equals(query.trimEnd(), ignoreCase = true) }
            .sortedWith(compareByDescending<TaoGroupMemberView> { it.isBot }.thenBy { it.name.lowercase() }).take(6)
    }
    if (shown.isEmpty()) return
    Column(Modifier.fillMaxWidth().background(TaoTheme.colors.incomingBubble).padding(vertical = 4.dp)) {
        shown.forEach { member ->
            Row(Modifier.fillMaxWidth().clickable { onPick(member) }.padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                TaoAvatar(TaoContact(member.accountId, member.name, "", "", if (member.isBot) "bot" else "person"), 28.dp)
                Text(member.name, fontSize = 15.sp, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(start = 10.dp).weight(1f, fill = false))
                if (member.isBot) { Spacer(Modifier.width(6.dp)); TaoBotBadge() }
            }
        }
    }
}

/** The page's own face: the group glyph square, as Contact Info's avatar is. */
@Composable
private fun TaoGroupHero(groupId: String) {
    BoxWithConstraints(Modifier.widthIn(max = 480.dp).fillMaxWidth().aspectRatio(1f).clip(RoundedCornerShape(28.dp))) {
        TaoGroupFace(groupId, maxWidth)
    }
}

/**
 * Group Info (docs/group-chats.md §6.3, §6.4): the group's face and name, "Group · N members", Pin Chat and
 * Mark as Unread when it has a chat here, who manages it, its members — a tap opens a member's card — the
 * chat's shared items, and Leave Group…. Its admin also gets Rename…, Add Members…, Remove from Group (a
 * member's long press) and Archive / Unarchive. `chatOpen`: the group's chat is the open one, so its shared
 * items are in the state.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun TaoGroupInfoScreen(state: TaoAppState, repository: TaoRepository, groupId: String, onBack: () -> Unit,
                                chatOpen: Boolean = true, onMessage: ((String) -> Unit)? = null) {
    val group = state.groups[groupId]
    LaunchedEffect(group == null) { if (group == null) onBack() }
    if (group == null) return
    var card by rememberSaveable(groupId) { mutableStateOf<String?>(null) }
    var seeAll by rememberSaveable(groupId) { mutableStateOf<TaoSharedItemsKind?>(null) }
    if (chatOpen) DisposableEffect(groupId) {
        repository.showContactInfo(groupId)
        onDispose { repository.hideContactInfo(groupId) }
    }
    val context = LocalContext.current
    val player = remember { TaoVoicePlayer(context) }
    DisposableEffect(player) { onDispose { player.release() } }
    val member = card?.let { id -> group.members.firstOrNull { it.accountId == id } }
    CompositionLocalProvider(LocalTaoVoicePlayer provides player) {
        val kind = seeAll
        when {
            member != null -> TaoGroupMemberCard(repository, member, onBack = { card = null }, onMessage = onMessage)
            kind != null -> TaoSharedItemsPage(state, repository, kind, onBack = { seeAll = null })
            else -> TaoGroupInfoPage(state, repository, group, chatOpen, onBack, onCard = { card = it }, onSeeAll = { seeAll = it })
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TaoGroupInfoPage(state: TaoAppState, repository: TaoRepository, group: TaoGroupView, chatOpen: Boolean, onBack: () -> Unit,
                             onCard: (String) -> Unit, onSeeAll: (TaoSharedItemsKind) -> Unit) {
    val colors = TaoTheme.colors
    val scope = rememberCoroutineScope()
    val id = group.groupId
    var confirmLeave by remember { mutableStateOf(false) }
    var confirmArchive by remember { mutableStateOf(false) }
    var renaming by remember { mutableStateOf(false) }
    var adding by remember { mutableStateOf(false) }
    var removing by remember { mutableStateOf<TaoGroupMemberView?>(null) }
    BackHandler(onBack = onBack)
    TaoInfoScaffold(stringResource(R.string.group_info), onBack) {
        val subtitle = pluralStringResource(R.plurals.group_subtitle, group.people, group.people)
        Column(Modifier.fillMaxWidth().clearAndSetSemantics { contentDescription = "${group.title}, $subtitle"; heading() },
            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
            TaoGroupHero(id)
            Text(group.title, fontSize = 22.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingText, textAlign = TextAlign.Center,
                modifier = Modifier.padding(top = 8.dp))
            Text(subtitle, fontSize = 15.sp, color = colors.incomingSecondary)
        }
        if (group.manageable) TaoInfoActionRow(stringResource(R.string.group_rename_action), Icons.Filled.Edit, destructive = false) { renaming = true }
        if (group.hasChat) {
            val summary = state.chats.firstOrNull { it.contact.accountId == id }
            TaoContactInfoButtons(taoContactInfoActions(summary?.pinned == true, summary?.unread ?: 0, talk = false)) { action ->
                scope.launch {
                    when (action) {
                        TaoContactInfoAction.PIN -> repository.setChatPinned(id, true)
                        TaoContactInfoAction.UNPIN -> repository.setChatPinned(id, false)
                        TaoContactInfoAction.MARK_UNREAD -> repository.markChatUnread(id)
                        TaoContactInfoAction.MARK_READ -> repository.markChatRead(id)
                        TaoContactInfoAction.TALK -> Unit
                    }
                }
            }
            state.contacts.firstOrNull { it.accountId == id }?.let { TaoMuteSection(state, repository, it) }
        } else if (group.manageable) TaoInfoNote(stringResource(R.string.group_admin_outside))
        Text(stringResource(R.string.group_managed_by, group.adminName), fontSize = 15.sp, color = colors.incomingText,
            modifier = Modifier.clip(RoundedCornerShape(8.dp)).clickable { onCard(group.adminAccountId) }.padding(vertical = 4.dp))
        // docs/protocol.md "Handing over to a new admin": nobody changes a frozen group until its admin hands it over.
        if (group.frozen && group.serverAdminName != null) TaoInfoNote(stringResource(R.string.group_frozen, group.serverAdminName, group.adminName))
        TaoInfoSection(stringResource(R.string.group_members)) {
            if (group.manageable && !group.archived) TaoInfoActionRow(stringResource(R.string.group_add_members), TaoIcons.GroupAdd, destructive = false) { adding = true }
            group.members.forEach { member ->
                TaoGroupMemberRow(member, removable = group.manageable && !member.isSelf, onOpen = { onCard(member.accountId) }, onRemove = { removing = member })
            }
        }
        if (group.hasChat && chatOpen) TaoSharedItemsPreview(state, repository, onSeeAll)
        if (group.canLeave) TaoInfoActionRow(stringResource(R.string.group_leave_action), TaoIcons.Leave, destructive = true) { confirmLeave = true }
        if (group.manageable) {
            if (group.archived) TaoInfoActionRow(stringResource(R.string.group_unarchive_action), TaoIcons.Archive, destructive = false) {
                scope.launch { repository.setGroupArchived(id, false) }
            } else TaoInfoActionRow(stringResource(R.string.group_archive_action), TaoIcons.Archive, destructive = true) { confirmArchive = true }
        }
    }
    if (confirmLeave) AlertDialog(
        onDismissRequest = { confirmLeave = false },
        title = { Text(stringResource(R.string.group_leave_title, group.title)) },
        text = { Text(stringResource(R.string.group_leave_message)) },
        confirmButton = { TextButton(onClick = { confirmLeave = false; scope.launch { if (repository.leaveGroup(id)) onBack() } }) {
            Text(stringResource(R.string.group_leave_button), color = colors.danger)
        } },
        dismissButton = { TextButton(onClick = { confirmLeave = false }) { Text(stringResource(R.string.cancel)) } }
    )
    if (confirmArchive) AlertDialog(
        onDismissRequest = { confirmArchive = false },
        title = { Text(stringResource(R.string.group_archive_title, group.title)) },
        text = { Text(stringResource(R.string.group_archive_message)) },
        confirmButton = { TextButton(onClick = { confirmArchive = false; scope.launch { repository.setGroupArchived(id, true) } }) {
            Text(stringResource(R.string.group_archive_button), color = colors.danger)
        } },
        dismissButton = { TextButton(onClick = { confirmArchive = false }) { Text(stringResource(R.string.cancel)) } }
    )
    removing?.let { member ->
        AlertDialog(
            onDismissRequest = { removing = null },
            title = { Text(stringResource(R.string.group_remove_title, member.name, group.title)) },
            text = { Text(stringResource(R.string.group_remove_message)) },
            confirmButton = { TextButton(onClick = { removing = null; scope.launch { repository.removeGroupMember(id, member.accountId) } }) {
                Text(stringResource(R.string.group_remove_button), color = colors.danger)
            } },
            dismissButton = { TextButton(onClick = { removing = null }) { Text(stringResource(R.string.cancel)) } }
        )
    }
    if (renaming) TaoGroupRenameDialog(group.title, onDismiss = { renaming = false }) { title ->
        renaming = false
        scope.launch { repository.renameGroup(id, title) }
    }
    if (adding) TaoGroupPeopleSheet(repository, state, stringResource(R.string.group_add_members), stringResource(R.string.done), withName = false,
        current = group.members.mapTo(HashSet()) { it.accountId }, currentBot = group.botAccountId, onDismiss = { adding = false }) { _, people, bot ->
        adding = false
        scope.launch { repository.addGroupMembers(id, people, bot) }
    }
}

/** A member: avatar, name with the Bot badge, its short id — and for the bot, what it reads (§6.3). */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TaoGroupMemberRow(member: TaoGroupMemberView, removable: Boolean, onOpen: () -> Unit, onRemove: () -> Unit) {
    val colors = TaoTheme.colors
    var menu by remember { mutableStateOf(false) }
    Box {
        Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).clip(RoundedCornerShape(8.dp))
            .combinedClickable(onLongClick = if (removable) ({ menu = true }) else null, onClick = onOpen).padding(vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically) {
            TaoAvatar(TaoContact(member.accountId, member.name, "", "", if (member.isBot) "bot" else "person"), 40.dp)
            Column(Modifier.weight(1f).padding(start = 12.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(if (member.isSelf) "${member.name} (${stringResource(R.string.group_you)})" else member.name, fontSize = 16.sp, maxLines = 1,
                        overflow = TextOverflow.Ellipsis, color = colors.incomingText, modifier = Modifier.weight(1f, fill = false))
                    if (member.isBot) { Spacer(Modifier.width(6.dp)); TaoBotBadge() }
                    if (member.frozen) { Spacer(Modifier.width(6.dp)); TaoFrozenBadge() }
                    if (member.keyChanged) { Spacer(Modifier.width(6.dp)); Icon(TaoIcons.Key, contentDescription = null, tint = colors.danger, modifier = Modifier.size(14.dp)) }
                }
                Text(taoShortAccount(member.accountId), fontFamily = FontFamily.Monospace, fontSize = 12.sp, color = colors.incomingSecondary, maxLines = 1)
                if (member.isBot) Text(stringResource(R.string.group_bot_caption), fontSize = 12.sp, lineHeight = 16.sp, color = colors.incomingSecondary)
            }
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            DropdownMenuItem(text = { Text(stringResource(R.string.group_remove_member), color = colors.danger) },
                leadingIcon = { Icon(TaoIcons.PersonRemove, null, tint = colors.danger) }, onClick = { menu = false; onRemove() })
        }
    }
}

/**
 * A member's card (docs/group-chats.md §4.2, §6.3): its name and account id, the safety code with it and
 * its Baukode, Mark as Verified, the changed key with Accept New Key, and Message when it is a contact. Inside
 * Group Info: the open chat stays the group.
 */
@Composable
private fun TaoGroupMemberCard(repository: TaoRepository, member: TaoGroupMemberView, onBack: () -> Unit, onMessage: ((String) -> Unit)?) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val scope = rememberCoroutineScope()
    BackHandler(onBack = onBack)
    var code by remember(member.accountId, member.keyChanged) { mutableStateOf<String?>(null) }
    var link by remember(member.accountId, member.keyChanged) { mutableStateOf<String?>(null) }
    LaunchedEffect(member.accountId, member.keyChanged) {
        code = repository.memberSafetyCode(member.accountId)
        link = repository.memberSafetyCodeLink(member.accountId)
    }
    TaoInfoScaffold(member.name, onBack) {
        Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
            TaoAvatar(TaoContact(member.accountId, member.name, "", "", if (member.isBot) "bot" else "person"), 96.dp)
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(member.name, fontSize = 22.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingText)
                if (member.isBot) { Spacer(Modifier.width(8.dp)); TaoBotBadge() }
            }
        }
        if (member.isContact && !member.isSelf && onMessage != null) TaoInfoActionRow(stringResource(R.string.group_message_member), TaoIcons.Chats, destructive = false) {
            onMessage(member.accountId)
        }
        TaoInfoSection(stringResource(R.string.account_id)) {
            TaoAccountIdRow(member.accountId) { repository.log(context.getString(R.string.activity_account_id_copied)) }
        }
        if (!member.isSelf) TaoInfoSection(stringResource(R.string.contact_info_security)) {
            if (member.keyChanged) {
                TaoInfoNote(stringResource(R.string.group_key_changed_bar, member.name))
                TextButton(onClick = { scope.launch { repository.acceptMemberKeys(member.accountId) } }) { Text(stringResource(R.string.group_accept_key)) }
            }
            val digits = code
            if (digits != null) {
                Text(stringResource(R.string.safety_code), fontSize = 12.sp, color = colors.incomingSecondary)
                SelectionContainer {
                    Text(TaoKeyPinning.formatted(digits), fontFamily = FontFamily.Monospace, fontSize = 17.sp, lineHeight = 24.sp, color = colors.incomingText)
                }
                link?.let { TaoCode(TaoCodeContent(it), 320.dp, stringResource(R.string.baukode_safety_label)) }
                TaoInfoNote(stringResource(R.string.safety_code_compare, member.name))
                if (member.verified) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(stringResource(R.string.safety_code_verified, DateFormat.getDateInstance(DateFormat.SHORT).format(Date(member.verifiedAt ?: 0L))), fontSize = 14.sp,
                            color = colors.incomingText)
                        TextButton(onClick = { scope.launch { repository.setMemberVerified(member.accountId, false) } }) { Text(stringResource(R.string.safety_code_unmark)) }
                    }
                } else TextButton(onClick = { scope.launch { repository.setMemberVerified(member.accountId, true) } }) {
                    Text(stringResource(R.string.safety_code_mark_verified))
                }
            }
        }
    }
}

/** Rename… (§6.4): the title, 1–120 characters once trimmed, as the shared code checks it. */
@Composable
private fun TaoGroupRenameDialog(current: String, onDismiss: () -> Unit, onSave: (String) -> Unit) {
    var title by rememberSaveable { mutableStateOf(current) }
    val valid = taoGroupTitleValid(title) && title.trim() != current
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.group_rename_title)) },
        text = { OutlinedTextField(title, { title = it }, singleLine = true, label = { Text(stringResource(R.string.group_name_field)) }) },
        confirmButton = { TextButton(onClick = { onSave(title.trim()) }, enabled = valid) { Text(stringResource(R.string.save)) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) } }
    )
}

/** A title the broker takes: 1–120 characters once trimmed, no control character (the shared code's `is_valid_group_title`, shape only). */
internal fun taoGroupTitleValid(title: String): Boolean {
    val trimmed = title.trim()
    return trimmed.isNotEmpty() && trimmed.codePointCount(0, trimmed.length) <= 120 && trimmed.none { Character.getType(it) == Character.CONTROL.toInt() }
}

/** Whom New Group and Add Members… offer, in order: the admin first ("You"), then the server's people by name, then its guests. */
internal fun taoGroupSections(candidates: List<TaoGroupCandidate>, own: String, query: String): Pair<List<TaoGroupCandidate>, List<TaoGroupCandidate>> {
    val needle = query.trim()
    val matching = candidates.filter { needle.isEmpty() || taoMatches(it.displayName, needle) || taoMatches(it.accountId, needle) }
        .sortedWith(compareByDescending<TaoGroupCandidate> { it.accountId == own }.thenBy { it.displayName.lowercase() })
    return matching.partition { !it.outer }
}

/**
 * New Group and Add Members… (docs/group-chats.md §6.4): a full-screen dialog — the name (New Group only),
 * a search, People with "You" first and checked, Guests (the `outer` circle) marked, the group bot as a
 * switch when the server offers one, a footer "N selected", and Create / Done, which needs a name and one
 * person. Who is in the group already is checked and cannot be unchecked here.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TaoGroupPeopleSheet(
    repository: TaoRepository,
    state: TaoAppState,
    title: String,
    confirm: String,
    withName: Boolean,
    current: Set<String> = emptySet(),
    currentBot: String? = null,
    /** Whom to offer: the server admin's people (`GET /v1/server-admin`); a screenshot passes its own. */
    loadCandidates: suspend () -> List<TaoGroupCandidate> = repository::groupCandidates,
    onDismiss: () -> Unit,
    onConfirm: (String, Set<String>, String?) -> Unit
) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val own = state.accountId.orEmpty()
    var candidates by remember { mutableStateOf<List<TaoGroupCandidate>?>(null) }
    var failure by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(Unit) {
        try { candidates = loadCandidates() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (error: Exception) { failure = context.getString(R.string.group_people_failed, error.message ?: "") }
    }
    var name by rememberSaveable { mutableStateOf("") }
    var query by rememberSaveable { mutableStateOf("") }
    var picked by rememberSaveable { mutableStateOf(if (withName) setOf(own) else emptySet()) }
    var withBot by rememberSaveable { mutableStateOf(false) }
    val bot = state.groupBot?.takeIf { currentBot == null }
    val people = picked.count { it !in current }
    val ready = (if (withName) taoGroupTitleValid(name) && picked.isNotEmpty() else people > 0 || withBot) && candidates != null
    // The sheet's window has a context of its own: it takes the screen's, so it speaks the screen's language.
    val screenContext = LocalContext.current
    val screenConfiguration = LocalConfiguration.current
    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true), containerColor = colors.paper,
        dragHandle = null) {
        CompositionLocalProvider(LocalContext provides screenContext, LocalConfiguration provides screenConfiguration,
            LocalContentColor provides colors.incomingText) {
        Column(Modifier.fillMaxSize().statusBarsPadding().imePadding()) {
            Box(Modifier.fillMaxWidth().padding(horizontal = 4.dp, vertical = 4.dp)) {
                TextButton(onClick = onDismiss, modifier = Modifier.align(Alignment.CenterStart)) { Text(stringResource(R.string.cancel)) }
                Text(title, fontWeight = FontWeight.SemiBold, fontSize = 17.sp, modifier = Modifier.align(Alignment.Center).semantics { heading() })
                TextButton(onClick = { onConfirm(name.trim(), picked - current, if (withBot) bot?.accountId else null) }, enabled = ready,
                    modifier = Modifier.align(Alignment.CenterEnd)) { Text(confirm, fontWeight = FontWeight.SemiBold) }
            }
            if (withName) OutlinedTextField(name, { name = it }, singleLine = true, label = { Text(stringResource(R.string.group_name_field)) },
                modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp))
            OutlinedTextField(query, { query = it }, singleLine = true, shape = RoundedCornerShape(12.dp),
                placeholder = { Text(stringResource(R.string.search)) }, leadingIcon = { Icon(Icons.Filled.Search, null) },
                modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp))
            val loaded = candidates
            Box(Modifier.weight(1f).fillMaxWidth()) {
                when {
                    failure != null -> Text(failure.orEmpty(), color = colors.incomingSecondary, modifier = Modifier.align(Alignment.Center).padding(24.dp))
                    loaded == null -> CircularProgressIndicator(Modifier.align(Alignment.Center))
                    else -> {
                        val (members, guests) = taoGroupSections(loaded, own, query)
                        LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = 16.dp)) {
                            fun section(heading: Int, rows: List<TaoGroupCandidate>) {
                                if (rows.isEmpty()) return
                                item(key = "h-$heading") { TaoGroupSheetHeading(stringResource(heading)) }
                                items(rows, key = { it.accountId }) { candidate ->
                                    val locked = candidate.accountId in current
                                    TaoGroupCandidateRow(candidate, own, checked = locked || candidate.accountId in picked, enabled = !locked) {
                                        picked = if (candidate.accountId in picked) picked - candidate.accountId else picked + candidate.accountId
                                    }
                                }
                            }
                            section(R.string.group_section_people, members)
                            section(R.string.group_section_guests, guests)
                            if (bot != null) {
                                item(key = "h-bot") { TaoGroupSheetHeading(stringResource(R.string.group_section_bot)) }
                                item(key = "bot") {
                                    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                                        TaoAvatar(TaoContact(bot.accountId, bot.displayName, "", "", "bot"), 40.dp)
                                        Column(Modifier.weight(1f).padding(horizontal = 12.dp)) {
                                            Row(verticalAlignment = Alignment.CenterVertically) { Text(bot.displayName, fontSize = 16.sp); Spacer(Modifier.width(6.dp)); TaoBotBadge() }
                                            Text(stringResource(R.string.group_bot_caption), fontSize = 12.sp, lineHeight = 16.sp, color = colors.incomingSecondary)
                                        }
                                        Switch(checked = withBot, onCheckedChange = { withBot = it }, colors = SwitchDefaults.colors(checkedTrackColor = colors.accentFill))
                                    }
                                }
                            }
                        }
                    }
                }
            }
            HorizontalDivider(color = colors.separator)
            Text(stringResource(R.string.group_selected, (if (withName) picked.size else people) + if (withBot) 1 else 0), fontSize = 13.sp,
                color = colors.incomingSecondary, modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp), textAlign = TextAlign.Center)
        }
        }
    }
}

@Composable
private fun TaoGroupSheetHeading(title: String) {
    Text(title, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = TaoTheme.colors.incomingSecondary,
        modifier = Modifier.padding(start = 16.dp, end = 16.dp, top = 12.dp, bottom = 4.dp).semantics { heading() })
}

@Composable
private fun TaoGroupCandidateRow(candidate: TaoGroupCandidate, own: String, checked: Boolean, enabled: Boolean, onToggle: () -> Unit) {
    val colors = TaoTheme.colors
    Row(Modifier.fillMaxWidth().clickable(enabled = enabled, onClick = onToggle).padding(horizontal = 16.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically) {
        TaoAvatar(TaoContact(candidate.accountId, candidate.displayName, "", "", "person"), 40.dp)
        Column(Modifier.weight(1f).padding(horizontal = 12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(if (candidate.accountId == own) stringResource(R.string.group_you) else candidate.displayName, fontSize = 16.sp, maxLines = 1,
                    overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                if (candidate.outer) {
                    Spacer(Modifier.width(6.dp))
                    Text(stringResource(R.string.group_guest), color = colors.kindBadgeText, fontSize = 11.sp, fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.clip(RoundedCornerShape(4.dp)).background(colors.kindBadgeFill).padding(horizontal = 5.dp, vertical = 1.dp))
                }
            }
            Text(taoShortAccount(candidate.accountId), fontFamily = FontFamily.Monospace, fontSize = 12.sp, color = colors.incomingSecondary)
        }
        Checkbox(checked = checked, onCheckedChange = { onToggle() }, enabled = enabled,
            colors = CheckboxDefaults.colors(checkedColor = colors.accentFill))
    }
}

/**
 * Settings › Groups (docs/group-chats.md §6.4): every group of the server — those the admin is not in and
 * the archived ones too — with its number of members; a tap opens its Group Info in the admin's mode.
 */
@Composable
internal fun TaoGroupsSettingsPage(state: TaoAppState, repository: TaoRepository, modifier: Modifier, onBack: () -> Unit) {
    var open by rememberSaveable { mutableStateOf<String?>(null) }
    var creating by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val colors = TaoTheme.colors
    open?.let { id ->
        TaoGroupInfoScreen(state, repository, id, onBack = { open = null }, chatOpen = false)
        return
    }
    BackHandler(onBack = onBack)
    TaoSettingsPageScaffold(stringResource(R.string.groups_settings), modifier, onBack) {
        TaoSettingsCard(null) {
            TaoSettingsRow(stringResource(R.string.group_new), icon = TaoIcons.GroupAdd) { creating = true }
        }
        val groups = state.groups.values.sortedWith(compareBy<TaoGroupView> { it.archived }.thenBy { it.title.lowercase() })
        if (groups.isEmpty()) Text(stringResource(R.string.groups_empty), fontSize = 15.sp, color = colors.incomingSecondary, modifier = Modifier.padding(horizontal = 4.dp))
        else TaoSettingsCard(null) {
            groups.forEach { group ->
                Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).clip(RoundedCornerShape(8.dp)).clickable { open = group.groupId },
                    verticalAlignment = Alignment.CenterVertically) {
                    TaoAvatar(TaoGroups.contact(group.groupId, group.title), 36.dp)
                    Column(Modifier.weight(1f).padding(horizontal = 12.dp)) {
                        Text(group.title, fontSize = 16.sp, color = colors.incomingText, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        val count = pluralStringResource(R.plurals.group_member_count, group.people, group.people)
                        val tag = when {
                            group.frozen -> stringResource(R.string.group_waiting_for_hand_over)
                            group.archived -> stringResource(R.string.group_archived_tag)
                            else -> null
                        }
                        Text(if (tag != null) "$count · $tag" else count, fontSize = 13.sp, color = colors.incomingSecondary)
                    }
                    TaoChevron()
                }
            }
        }
    }
    if (creating) TaoNewGroupSheet(state, repository, onDismiss = { creating = false }) { id -> creating = false; open = id }
}

/** New Group (§6.4): made, then its chat opens (when the admin is in it) or its Group Info. */
@Composable
internal fun TaoNewGroupSheet(state: TaoAppState, repository: TaoRepository, onDismiss: () -> Unit, onCreated: (String) -> Unit) {
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    TaoGroupPeopleSheet(repository, state, stringResource(R.string.group_new), stringResource(R.string.group_create), withName = true,
        onDismiss = onDismiss) { title, people, bot ->
        if (busy) return@TaoGroupPeopleSheet
        busy = true
        scope.launch {
            val id = repository.createGroup(title, people, bot)
            busy = false
            if (id != null) onCreated(id)
        }
    }
}
