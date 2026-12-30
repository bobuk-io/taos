package team.oranges.tao

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Badge
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerEventTimeoutCancellationException
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onLongClick
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch

/** The device's accounts around the screens; null in a view shown by itself, which then speaks of one account. */
internal val LocalTaoAccounts = staticCompositionLocalOf<TaoAccountsHost?> { null }

/** The shown account's name while there are several (docs/client-ui.md "Accounts"); null with one. */
@Composable
internal fun taoShownAccountName(): String? {
    val host = LocalTaoAccounts.current ?: return null
    val accounts by host.state.collectAsState()
    val entry = accounts.accounts.firstOrNull { it.slot == accounts.shown }
    if (!accounts.several || entry == null) return null
    return taoAccountName(host, entry)
}

@Composable
private fun taoAccountName(host: TaoAccountsHost, entry: TaoAccountEntry): String {
    val state by host.repository(entry.slot).state.collectAsState()
    return entry.name ?: state.ownName.ifBlank { remember(entry) { host.nameOf(entry.slot) } }
}

/** What waits to be read in one account: a frozen, stopped or damaged one counts nothing (docs/client.md "Several accounts"). */
internal fun taoAccountUnread(state: TaoAppState): Int =
    if (state.accountId == null || state.frozen != null || state.offTheNetwork) 0 else state.chats.sumOf { it.unread } + (state.systemFeed?.unread ?: 0)

/** Whether an account that is not shown has something unread: the dot on the Settings tab. */
@Composable
internal fun taoOthersUnread(): Boolean {
    val host = LocalTaoAccounts.current ?: return false
    val accounts by host.state.collectAsState()
    return accounts.accounts.filter { it.slot != accounts.shown }.map { taoAccountUnread(host.repository(it.slot).state.collectAsState().value) }.any { it > 0 }
}

/** A long press where the component has none, before the component's own tap; `label` for those who do not press. */
internal fun Modifier.taoLongPress(label: String, onLongPress: () -> Unit): Modifier = this
    .semantics { onLongClick(label) { onLongPress(); true } }
    .pointerInput(onLongPress) {
        awaitEachGesture {
            awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
            try {
                withTimeout(viewConfiguration.longPressTimeoutMillis) { waitForUpOrCancellation(PointerEventPass.Initial) }
            } catch (_: PointerEventTimeoutCancellationException) {
                onLongPress()
                // The finger still down is not a tap any more.
                do {
                    val event = awaitPointerEvent(PointerEventPass.Initial)
                    event.changes.forEach { it.consume() }
                } while (event.changes.any { it.pressed })
            }
        }
    }

/** Settings' way to the switcher, under the profile. */
@Composable
internal fun TaoAccountsSettingsRow() {
    val host = LocalTaoAccounts.current ?: return
    val accounts by host.state.collectAsState()
    TaoSettingsRow(stringResource(R.string.accounts), value = accounts.accounts.size.takeIf { it > 1 }?.toString(), icon = TaoIcons.Group) { host.openSwitcher(true) }
}

/** On Send to: whose chats these are, and another account's instead. Nothing with one account. */
@Composable
internal fun TaoShareAccountRow() {
    val host = LocalTaoAccounts.current ?: return
    val name = taoShownAccountName() ?: return
    TextButton(onClick = { host.openSwitcher(true) }, modifier = Modifier.padding(horizontal = 8.dp)) {
        Text(name, color = TaoTheme.colors.accentText, maxLines = 1, overflow = TextOverflow.Ellipsis)
        TaoChevron()
    }
}

/**
 * Over a page that covers one account whole — frozen, stopped, unreadable: the way to the others
 * (docs/client.md "Several accounts", "One account leaves").
 */
@Composable
internal fun TaoOtherAccounts(content: @Composable () -> Unit) {
    val host = LocalTaoAccounts.current
    Box(Modifier.fillMaxSize()) {
        content()
        if (host != null && host.state.collectAsState().value.several)
            TextButton(onClick = { host.openSwitcher(true) }, modifier = Modifier.align(Alignment.TopEnd).statusBarsPadding().padding(8.dp)) {
                Text(stringResource(R.string.accounts), color = TaoTheme.colors.accentText)
            }
    }
}

/** The switcher, the question whose account a link is for, and what the host has to say: over whichever account is shown. */
@Composable
internal fun TaoAccountsOverlay(host: TaoAccountsHost) {
    val accounts by host.state.collectAsState()
    val scope = rememberCoroutineScope()
    if (accounts.switcher) TaoAccountsSheet(host, accounts)
    accounts.choice?.let { choice ->
        AlertDialog(onDismissRequest = host::dismissChoice, title = { Text(stringResource(R.string.choose_account)) },
            text = {
                Column {
                    for (slot in choice.slots) accounts.accounts.firstOrNull { it.slot == slot }?.let { entry ->
                        TaoAccountRow(host, entry, shown = false) { host.dismissChoice(); scope.launch { host.openLink(choice.link, slot) } }
                    }
                }
            },
            confirmButton = {}, dismissButton = { TextButton(onClick = host::dismissChoice) { Text(stringResource(R.string.cancel)) } })
    }
}

/** docs/client-ui.md "Accounts": every account with its server and what is unread there, and Add Account. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun TaoAccountsSheet(host: TaoAccountsHost, accounts: TaoAccountsState) {
    val colors = TaoTheme.colors
    val scope = rememberCoroutineScope()
    var renaming by remember { mutableStateOf<TaoAccountEntry?>(null) }
    ModalBottomSheet(onDismissRequest = { host.openSwitcher(false) }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.paper) {
        Column(Modifier.verticalScroll(rememberScrollState()).navigationBarsPadding().padding(bottom = 16.dp)) {
            Text(stringResource(R.string.accounts), fontSize = 20.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingText,
                modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp))
            accounts.accounts.forEachIndexed { index, entry ->
                TaoAccountRow(host, entry, shown = entry.slot == accounts.shown, menu = { close ->
                    DropdownMenuItem(text = { Text(stringResource(R.string.account_local_name)) }, onClick = { close(); renaming = entry })
                    if (index > 0) DropdownMenuItem(text = { Text(stringResource(R.string.account_move_up)) }, onClick = { close(); scope.launch { host.move(entry.slot, down = false) } })
                    if (index < accounts.accounts.lastIndex) DropdownMenuItem(text = { Text(stringResource(R.string.account_move_down)) },
                        onClick = { close(); scope.launch { host.move(entry.slot, down = true) } })
                }) { scope.launch { host.show(entry.slot) } }
            }
            Row(Modifier.fillMaxWidth().clickable { scope.launch { host.openSwitcher(false); host.add() } }.heightIn(min = 56.dp).padding(horizontal = 16.dp),
                verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.size(40.dp), contentAlignment = Alignment.Center) { Icon(Icons.Filled.Add, contentDescription = null, tint = colors.accentText) }
                Text(stringResource(R.string.account_add), fontSize = 16.sp, color = colors.accentText, modifier = Modifier.padding(start = 12.dp))
            }
            Text(stringResource(R.string.accounts_footer), fontSize = 13.sp, color = colors.incomingSecondary, modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp))
        }
    }
    renaming?.let { entry ->
        var name by remember(entry) { mutableStateOf(entry.name.orEmpty()) }
        AlertDialog(onDismissRequest = { renaming = null }, title = { Text(stringResource(R.string.account_local_name)) },
            text = { OutlinedTextField(name, { name = it }, singleLine = true, placeholder = { Text(host.repository(entry.slot).state.collectAsState().value.ownName) }) },
            confirmButton = { TextButton(onClick = { renaming = null; scope.launch { host.rename(entry.slot, name) } }) { Text(stringResource(R.string.save)) } },
            dismissButton = { TextButton(onClick = { renaming = null }) { Text(stringResource(R.string.cancel)) } })
    }
}

@Composable
private fun TaoAccountRow(host: TaoAccountsHost, entry: TaoAccountEntry, shown: Boolean, menu: (@Composable (close: () -> Unit) -> Unit)? = null, onClick: () -> Unit) {
    val colors = TaoTheme.colors
    val state by host.repository(entry.slot).state.collectAsState()
    val name = taoAccountName(host, entry)
    val switchTo = stringResource(R.string.account_switch_to, name)
    Row(Modifier.fillMaxWidth().clickable(onClickLabel = switchTo, onClick = onClick).semantics { selected = shown }.heightIn(min = 56.dp).padding(start = 16.dp, end = 4.dp),
        verticalAlignment = Alignment.CenterVertically) {
        TaoAvatar(TaoContact(entry.accountId, name, "", "", "person", avatar = state.ownAvatar), 40.dp)
        Column(Modifier.weight(1f).padding(horizontal = 12.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(name, fontSize = 16.sp, color = colors.incomingText, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(if (state.accountUnreadable) stringResource(R.string.space_damaged) else TaoServerAddress.displayHost(entry.serverUrl), fontSize = 13.sp,
                color = if (state.accountUnreadable) colors.danger else colors.incomingSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        val unread = taoAccountUnread(state)
        if (unread > 0) Badge(containerColor = colors.accentFill, contentColor = colors.onAccent) { Text(if (unread > 99) "99+" else "$unread") }
        if (shown) Icon(Icons.Filled.Check, contentDescription = stringResource(R.string.account_shown), tint = colors.accentText, modifier = Modifier.padding(start = 12.dp).size(20.dp))
        if (menu != null) Box {
            var open by remember { mutableStateOf(false) }
            IconButton(onClick = { open = true }) { Icon(Icons.Filled.MoreVert, contentDescription = stringResource(R.string.more), tint = colors.incomingSecondary) }
            DropdownMenu(open, onDismissRequest = { open = false }) { menu { open = false } }
        }
    }
}

/**
 * Sign Out… (docs/client.md "Signing out"): what is lost, said harder on the account's only device; then the
 * server is told, and only then do the keys go. A server that cannot be reached leaves the choice to wait.
 */
@Composable
internal fun TaoSignOutDialog(repository: TaoRepository, name: String, onDismiss: () -> Unit) {
    val scope = rememberCoroutineScope()
    val danger = TaoTheme.colors.danger
    var step by remember { mutableStateOf<TaoSignOut?>(null) }
    LaunchedEffect(repository) { step = repository.signOutQuestion() }
    fun run(action: suspend () -> TaoSignOut) {
        val before = step
        step = null
        scope.launch { action().let { next -> if (next == TaoSignOut.Cancelled) step = before else step = next } }
    }
    val now = step
    if (now == TaoSignOut.Done) { LaunchedEffect(Unit) { onDismiss() }; return }
    AlertDialog(
        onDismissRequest = { if (now != null) onDismiss() },
        title = { Text(stringResource(R.string.sign_out_title, name)) },
        text = {
            when (now) {
                is TaoSignOut.Confirm -> Text((if (now.only) stringResource(R.string.sign_out_only_device) + "\n\n" else "") + stringResource(R.string.sign_out_text))
                TaoSignOut.Offline -> Text(stringResource(R.string.sign_out_offline) + "\n\n" + stringResource(R.string.sign_out_text))
                is TaoSignOut.Refused -> Text(stringResource(R.string.sign_out_failed, now.reason))
                else -> CircularProgressIndicator(Modifier.size(24.dp), strokeWidth = 2.dp)
            }
        },
        confirmButton = {
            when (now) {
                is TaoSignOut.Confirm -> TextButton(onClick = { run { repository.signOut(only = now.only) } }) {
                    Text(stringResource(if (now.only) R.string.sign_out_lose else R.string.sign_out_button), color = danger)
                }
                TaoSignOut.Offline -> TextButton(onClick = { run { repository.signOutHere() } }) { Text(stringResource(R.string.sign_out_here), color = danger) }
                else -> Unit
            }
        },
        dismissButton = { if (now != null) TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) } }
    )
}
