package team.oranges.tao

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.text.Collator
import java.text.Normalizer

/** "7Hq2Lm...Zk9P": the start and the end of an account id, every directory row's subtitle (the Apple clients' `shortAccount`). */
internal fun taoShortAccount(accountId: String): String =
    if (accountId.length <= 12) accountId else accountId.take(6) + "..." + accountId.takeLast(6)

/** Whether `value` holds `query`, blind to case and accents, as the Apple clients' `localizedStandardContains`. */
internal fun taoMatches(value: String, query: String): Boolean = taoFolded(value).contains(taoFolded(query))

private val CombiningMarks = Regex("\\p{Mn}+")

private fun taoFolded(value: String): String = Normalizer.normalize(value, Normalizer.Form.NFD).replace(CombiningMarks, "").lowercase()

/**
 * The directory's two sections (docs/client-ui.md §4.4): People, then Bots — a family messenger —
 * each sorted by name and filtered by name or account id. Anything that is not a bot is a person.
 */
internal fun taoDirectorySections(contacts: List<TaoContact>, query: String, name: (TaoContact) -> String = { it.displayName }): Pair<List<TaoContact>, List<TaoContact>> {
    val needle = query.trim()
    val collator = Collator.getInstance()
    // We and groups are chats, not somebody to write to or forward to (docs/client-ui.md §4.17.1, docs/group-chats.md §6.3).
    // A technical account is no contact (docs/client.md "Technical accounts"): New Chat, Forward, Share and Share Contact all list through here.
    return taoListedContacts(contacts).filter { it.kind != TaoWe.KIND && it.kind != TaoGroups.KIND && (needle.isEmpty() || taoMatches(name(it), needle) || taoMatches(it.accountId, needle)) }
        .sortedWith { left, right -> collator.compare(name(left), name(right)) }
        .partition { !it.isBot }
}

/**
 * New Chat (docs/client-ui.md §4.4): Add Contact, My Baukode and Scan Baukode over everyone this
 * account knows, People then Bots. A tap opens the chat and ⓘ its Contact Info; a long press
 * offers Message, Contact Info, Pin Chat, Talk and Remove (§4.14.4).
 */
@Composable
internal fun TaoContactsDirectory(
    state: TaoAppState,
    onDismiss: () -> Unit,
    onOpen: (String) -> Unit,
    onContactInfo: (TaoContact) -> Unit,
    onAddContact: () -> Unit,
    onMyBaukode: () -> Unit,
    onScan: () -> Unit,
    onPin: (TaoContact, Boolean) -> Unit,
    onTalk: (TaoContact) -> Unit,
    onRemove: (TaoContact) -> Unit,
    /** The server admin's New Group (docs/group-chats.md §6.4), after Add Contact and My Baukode. */
    onNewGroup: (() -> Unit)? = null
) {
    val colors = TaoTheme.colors
    val pinned = remember(state.chats) { state.chats.filter { it.pinned }.mapTo(HashSet()) { it.contact.accountId } }
    TaoContactsSheet(stringResource(R.string.new_chat), state.contacts, onDismiss, onPick = { onOpen(it.accountId) },
        onInfo = onContactInfo, frozen = state.frozenContacts,
        header = {
            item(key = "add") { TaoDirectoryAction(TaoIcons.PersonAdd, stringResource(R.string.add_contact), onAddContact) }
            item(key = "qr") { TaoDirectoryAction(TaoIcons.Baukode, stringResource(R.string.my_baukode), onMyBaukode) }
            if (onNewGroup != null) item(key = "new-group") { TaoDirectoryAction(TaoIcons.GroupAdd, stringResource(R.string.group_new), onNewGroup) }
            item(key = "scan") { TaoDirectoryAction(TaoIcons.BaukodeScan, stringResource(R.string.baukode_scan), onScan) }
            item(key = "actions-end") { HorizontalDivider(Modifier.padding(vertical = 6.dp), color = colors.separator, thickness = 0.5.dp) }
        },
        menu = { contact, close ->
            DropdownMenuItem(text = { Text(stringResource(R.string.message_contact)) }, leadingIcon = { Icon(TaoIcons.Chats, null) },
                onClick = { close(); onOpen(contact.accountId) })
            if (contact.kind != "system") {
                DropdownMenuItem(text = { Text(stringResource(R.string.contact_info)) }, leadingIcon = { Icon(Icons.Outlined.Info, null) },
                    onClick = { close(); onContactInfo(contact) })
                val isPinned = contact.accountId in pinned
                DropdownMenuItem(text = { Text(stringResource(if (isPinned) R.string.unpin_chat else R.string.pin_chat)) },
                    leadingIcon = { Icon(TaoIcons.Pin, null) }, onClick = { close(); onPin(contact, !isPinned) })
                DropdownMenuItem(text = { Text(stringResource(R.string.talk)) }, leadingIcon = { Icon(TaoIcons.Talk, null) },
                    onClick = { close(); onTalk(contact) })
                HorizontalDivider(color = colors.separator)
                DropdownMenuItem(text = { Text(stringResource(R.string.remove_contact_ellipsis), color = colors.danger) },
                    leadingIcon = { Icon(TaoIcons.Delete, null, tint = colors.danger) }, onClick = { close(); onRemove(contact) })
            }
        })
}

/**
 * Forward to (docs/client-ui.md §4.4.1): the directory without its action rows, under a line of
 * what is being forwarded. A tap sends the copy at once; the chat on screen stays where it is.
 */
@Composable
internal fun TaoForwardPicker(state: TaoAppState, message: TaoMessage, onDismiss: () -> Unit, onPick: (String) -> Unit) {
    val context = LocalContext.current
    TaoChatPicker(state, stringResource(R.string.forward_to), taoPreview(context, message), onDismiss, onPick)
}

/**
 * The forward picker's chats (§4.4.1) under `title` and a line of what goes: every contact, Saved
 * Messages, and We above them while this account is in it (§4.17.1). Share Contact… picks here too.
 */
@Composable
internal fun TaoChatPicker(state: TaoAppState, title: String, preview: String, onDismiss: () -> Unit, onPick: (String) -> Unit) {
    TaoContactsSheet(title, state.contacts, onDismiss, onPick = { onPick(it.accountId) },
        header = {
            // Another account's chats, when there are several (docs/client.md "Several accounts").
            item(key = "account") { TaoShareAccountRow() }
            item(key = "preview") {
                Text(preview, fontSize = 14.sp, maxLines = 2,
                    overflow = TextOverflow.Ellipsis, color = TaoTheme.colors.incomingSecondary,
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp))
            }
            // We is a chat to send to, not somebody in the directory.
            if (state.weMember) item(key = "we") {
                Row(Modifier.fillMaxWidth().clickable { onPick(TaoWe.CHAT_ID) }.padding(horizontal = 16.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically) {
                    TaoAvatar(TaoWe.contact(), 40.dp)
                    Text(TaoWe.NAME, fontSize = 16.sp, maxLines = 1, modifier = Modifier.padding(start = 12.dp))
                }
            }
            // The groups this account may write to (docs/group-chats.md §6.3): a section of their own.
            val groups = state.groups.values.filter { it.writable && it.hasChat }.sortedBy { it.title.lowercase() }
            if (groups.isNotEmpty()) {
                item(key = "groups") { TaoDirectoryHeading(stringResource(R.string.groups_section)) }
                items(groups, key = { "group-${it.groupId}" }) { group ->
                    Row(Modifier.fillMaxWidth().clickable { onPick(group.groupId) }.padding(horizontal = 16.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        TaoAvatar(TaoGroups.contact(group.groupId, group.title), 40.dp)
                        Text(group.title, fontSize = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(start = 12.dp))
                    }
                }
            }
        })
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun TaoContactsSheet(
    title: String,
    contacts: List<TaoContact>,
    onDismiss: () -> Unit,
    onPick: (TaoContact) -> Unit,
    header: LazyListScope.() -> Unit,
    onInfo: ((TaoContact) -> Unit)? = null,
    menu: (@Composable ColumnScope.(TaoContact, () -> Unit) -> Unit)? = null,
    /** docs/client.md "Frozen accounts": the contacts marked switched off. */
    frozen: Set<String> = emptySet()
) {
    val colors = TaoTheme.colors
    val savedName = stringResource(R.string.saved_messages)
    var query by rememberSaveable { mutableStateOf("") }
    val name: (TaoContact) -> String = { if (it.kind == "system") savedName else it.displayName }
    val (people, bots) = remember(contacts, query, savedName) { taoDirectorySections(contacts, query, name) }
    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true), containerColor = colors.paper) {
        Column(Modifier.fillMaxSize()) {
            Box(Modifier.fillMaxWidth().padding(horizontal = 4.dp)) {
                TextButton(onClick = onDismiss, modifier = Modifier.align(Alignment.CenterStart)) { Text(stringResource(R.string.cancel)) }
                Text(title, fontWeight = FontWeight.SemiBold, fontSize = 17.sp, modifier = Modifier.align(Alignment.Center).semantics { heading() })
            }
            OutlinedTextField(query, { query = it }, singleLine = true, shape = RoundedCornerShape(12.dp),
                placeholder = { Text(stringResource(R.string.search_contacts)) }, leadingIcon = { Icon(Icons.Filled.Search, null) },
                modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp))
            LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(top = 4.dp, bottom = 24.dp)) {
                header()
                if (people.isNotEmpty()) {
                    item(key = "people") { TaoDirectoryHeading(stringResource(R.string.directory_people)) }
                    items(people, key = { "person-${it.accountId}" }) { TaoDirectoryRow(it, name(it), { onPick(it) }, onInfo, menu, it.accountId in frozen) }
                }
                if (bots.isNotEmpty()) {
                    item(key = "bots") { TaoDirectoryHeading(stringResource(R.string.directory_bots)) }
                    items(bots, key = { "bot-${it.accountId}" }) { TaoDirectoryRow(it, name(it), { onPick(it) }, onInfo, menu, it.accountId in frozen) }
                }
                if (people.isEmpty() && bots.isEmpty()) item(key = "empty") {
                    Column(Modifier.fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        if (query.isBlank()) {
                            Text(stringResource(R.string.contacts_empty_title), fontWeight = FontWeight.SemiBold, fontSize = 16.sp)
                            Text(stringResource(R.string.contacts_empty), color = colors.incomingSecondary, fontSize = 14.sp, textAlign = TextAlign.Center)
                        } else {
                            Text(stringResource(R.string.contacts_no_results, query.trim()), color = colors.incomingSecondary, fontSize = 14.sp, textAlign = TextAlign.Center)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun TaoDirectoryAction(icon: androidx.compose.ui.graphics.vector.ImageVector, title: String, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().clickable(onClick = onClick).padding(horizontal = 16.dp, vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(icon, null, tint = TaoTheme.colors.accentText, modifier = Modifier.size(22.dp))
        Text(title, color = TaoTheme.colors.accentText, fontSize = 16.sp, modifier = Modifier.padding(start = 16.dp))
    }
}

@Composable
private fun TaoDirectoryHeading(title: String) {
    Text(title, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = TaoTheme.colors.incomingSecondary,
        modifier = Modifier.padding(start = 16.dp, end = 16.dp, top = 12.dp, bottom = 4.dp).semantics { heading() })
}

/**
 * Avatar, name with the Bot badge, the short account id, and ⓘ for Contact Info where it has one. A
 * tap on a video avatar plays it in place instead of picking the row.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TaoDirectoryRow(contact: TaoContact, name: String, onPick: () -> Unit, onInfo: ((TaoContact) -> Unit)?,
                            menu: (@Composable ColumnScope.(TaoContact, () -> Unit) -> Unit)?, frozen: Boolean = false) {
    var menuOpen by remember { mutableStateOf(false) }
    Box {
        Row(Modifier.fillMaxWidth().combinedClickable(onLongClick = menu?.let { { menuOpen = true } }, onClick = onPick)
            .padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.alpha(if (frozen) 0.5f else 1f)) {
                TaoAvatar(contact, 40.dp, tapToPlay = true, onLongPress = menu?.let { { menuOpen = true } })
            }
            Column(Modifier.weight(1f).padding(start = 12.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(name, fontSize = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                    if (contact.isBot) { Spacer(Modifier.width(6.dp)); TaoBotBadge() }
                    if (frozen) { Spacer(Modifier.width(6.dp)); TaoFrozenBadge() }
                }
                Text(taoShortAccount(contact.accountId), fontFamily = FontFamily.Monospace, fontSize = 12.sp, maxLines = 1,
                    color = TaoTheme.colors.incomingSecondary)
            }
            if (onInfo != null && contact.kind != "system") IconButton(onClick = { onInfo(contact) }) {
                Icon(Icons.Outlined.Info, contentDescription = stringResource(R.string.contact_info), tint = TaoTheme.colors.accentText)
            }
        }
        if (menu != null) DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) { menu(contact) { menuOpen = false } }
    }
}
