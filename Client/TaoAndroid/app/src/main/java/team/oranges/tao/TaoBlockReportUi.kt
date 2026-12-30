package team.oranges.tao

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CheckboxDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.RadioButtonDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.launch
import java.text.DateFormat
import java.util.Date

/**
 * Block %@? (docs/client.md "Blocking and reporting"): asked before every block, with Block as the
 * destructive button.
 */
@Composable
internal fun TaoBlockConfirmDialog(name: String, onBlock: () -> Unit, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.block_confirm_title, name)) },
        text = { Text(stringResource(R.string.block_confirm_body, name)) },
        confirmButton = { TextButton(onClick = onBlock) { Text(stringResource(R.string.block_button), color = TaoTheme.colors.danger) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) } }
    )
}

/** What a report is about: an account in a chat (its messages offered), or a bot's Mini App (none). */
internal data class TaoReportTarget(
    val accountId: String,
    val name: String,
    /** The chat whose messages are offered; null for a Mini App. */
    val chatId: String? = null,
    /** The message whose menu opened the sheet: already checked. */
    val message: TaoMessage? = null,
    val miniAppInstanceId: String? = null
)

/**
 * The report sheet (docs/client-ui.md §4.22.3), full screen: a reason (required), a comment, the last
 * 20 messages the account sent in this chat with a check each, and Also block — on. Send Report is
 * enabled once a reason is chosen and spins while it sends.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TaoReportSheet(repository: TaoRepository, target: TaoReportTarget, blocksSupported: Boolean, onDismiss: () -> Unit) {
    val colors = TaoTheme.colors
    val scope = rememberCoroutineScope()
    var reason by remember { mutableStateOf<TaoReportReason?>(null) }
    var comment by remember { mutableStateOf("") }
    var alsoBlock by remember { mutableStateOf(blocksSupported) }
    var sending by remember { mutableStateOf(false) }
    var candidates by remember { mutableStateOf<List<TaoMessage>>(emptyList()) }
    val checked = remember { mutableStateListOf<String>().apply { target.message?.let { add(it.messageId) } } }
    LaunchedEffect(target) {
        val chat = target.chatId ?: return@LaunchedEffect
        val offered = repository.reportCandidates(chat, target.accountId)
        // The one whose menu opened the sheet is there even when it is older than the last 20.
        candidates = target.message?.takeIf { opened -> offered.none { it.messageId == opened.messageId } }?.let { listOf(it) + offered.take(TAO_REPORT_MESSAGES - 1) } ?: offered
    }
    val context = androidx.compose.ui.platform.LocalContext.current
    val words = remember { TaoNotificationWords.of(context) }
    Dialog(onDismissRequest = { if (!sending) onDismiss() }, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Scaffold(
            containerColor = colors.paper,
            topBar = {
                TopAppBar(
                    colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.paper),
                    navigationIcon = { IconButton(onClick = onDismiss, enabled = !sending) { Icon(Icons.Filled.Close, contentDescription = stringResource(R.string.cancel)) } },
                    title = { Text(stringResource(R.string.report_title), fontWeight = FontWeight.SemiBold, fontSize = 17.sp, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    actions = {
                        TextButton(enabled = reason != null && !sending, onClick = {
                            val chosen = reason ?: return@TextButton
                            sending = true
                            scope.launch {
                                val messages = candidates.filter { it.messageId in checked }
                                val sent = try {
                                    repository.report(target.accountId, chosen, comment, messages, alsoBlock && blocksSupported, target.miniAppInstanceId)
                                } finally { sending = false }
                                if (sent) onDismiss()
                            }
                        }) {
                            if (sending) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                            else Text(stringResource(R.string.report_send), color = if (reason != null) colors.danger else colors.incomingSecondary)
                        }
                    }
                )
            }
        ) { padding ->
            Column(Modifier.fillMaxSize().padding(padding).verticalScroll(rememberScrollState()).padding(16.dp).navigationBarsPadding(),
                verticalArrangement = Arrangement.spacedBy(14.dp)) {
                TaoSettingsCard(stringResource(R.string.report_reason_header)) {
                    TaoReportReason.entries.forEach { option ->
                        Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp))
                            .selectable(selected = reason == option, role = Role.RadioButton) { reason = option },
                            verticalAlignment = Alignment.CenterVertically) {
                            RadioButton(selected = reason == option, onClick = null, colors = RadioButtonDefaults.colors(selectedColor = colors.accentFill))
                            Text(stringResource(option.title), fontSize = 16.sp, color = colors.incomingText, modifier = Modifier.padding(start = 12.dp))
                        }
                    }
                }
                OutlinedTextField(comment, { comment = it.take(TAO_REPORT_COMMENT) }, label = { Text(stringResource(R.string.report_comment)) },
                    minLines = 2, maxLines = 6, modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(12.dp))
                if (candidates.isNotEmpty()) TaoSettingsCard(stringResource(R.string.report_messages_header)) {
                    val time = remember { DateFormat.getTimeInstance(DateFormat.SHORT) }
                    candidates.forEach { message ->
                        val on = message.messageId in checked
                        Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp))
                            .toggleable(value = on, role = Role.Checkbox) { if (it) checked += message.messageId else checked -= message.messageId },
                            verticalAlignment = Alignment.CenterVertically) {
                            Checkbox(checked = on, onCheckedChange = null, colors = CheckboxDefaults.colors(checkedColor = colors.accentFill))
                            Text(time.format(Date(taoTimestampMillis(message.sentAt))), fontSize = 13.sp, color = colors.incomingSecondary,
                                modifier = Modifier.padding(start = 8.dp))
                            Text(taoNotificationText(message, words), fontSize = 15.sp, color = colors.incomingText, maxLines = 1,
                                overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(start = 8.dp).weight(1f))
                        }
                    }
                    Text(stringResource(R.string.report_messages_footer), fontSize = 13.sp, color = colors.incomingSecondary)
                }
                if (blocksSupported) TaoSettingsCard(null) {
                    Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).toggleable(value = alsoBlock, role = Role.Switch) { alsoBlock = it },
                        verticalAlignment = Alignment.CenterVertically) {
                        Text(stringResource(R.string.report_also_block, target.name), fontSize = 16.sp, color = colors.incomingText, modifier = Modifier.weight(1f))
                        Switch(checked = alsoBlock, onCheckedChange = null, colors = SwitchDefaults.colors(checkedTrackColor = colors.accentFill))
                    }
                }
            }
        }
    }
}

/**
 * The chat of a blocked contact (docs/client-ui.md §4.22.4): the composer's place holds "You blocked
 * %@." and a bordered Unblock.
 */
@Composable
internal fun TaoBlockedComposerBar(name: String, onUnblock: () -> Unit) {
    val colors = TaoTheme.colors
    Row(Modifier.fillMaxWidth().background(colors.paper).padding(horizontal = 16.dp, vertical = 10.dp).navigationBarsPadding(),
        verticalAlignment = Alignment.CenterVertically) {
        Icon(TaoIcons.Block, contentDescription = null, tint = colors.incomingSecondary, modifier = Modifier.size(18.dp))
        Text(stringResource(R.string.blocked_composer, name), fontSize = 15.sp, color = colors.incomingSecondary,
            modifier = Modifier.weight(1f).padding(horizontal = 10.dp))
        OutlinedButton(onClick = onUnblock, shape = RoundedCornerShape(12.dp)) {
            Text(stringResource(R.string.unblock_button), color = colors.accentText)
        }
    }
}

/** Settings › Privacy & Security › Blocked (docs/client-ui.md §4.22.4): each with Unblock, or "Nobody is blocked." */
@Composable
internal fun TaoBlockedPage(state: TaoAppState, repository: TaoRepository, modifier: androidx.compose.ui.Modifier, onBack: () -> Unit) {
    val colors = TaoTheme.colors
    val scope = rememberCoroutineScope()
    LaunchedEffect(Unit) { repository.refreshBlocks() }
    TaoSettingsPageScaffold(stringResource(R.string.blocked_list_title), modifier, onBack) {
        if (state.blocked.isEmpty()) Text(stringResource(R.string.blocked_list_empty), fontSize = 15.sp, color = colors.incomingSecondary,
            modifier = Modifier.padding(horizontal = 4.dp))
        else TaoSettingsCard(null) {
            state.blocked.forEach { id ->
                val contact = state.contacts.firstOrNull { it.accountId == id }
                Row(Modifier.fillMaxWidth().heightIn(min = 52.dp), verticalAlignment = Alignment.CenterVertically) {
                    TaoAvatar(contact ?: TaoContact(id, taoShortAccount(id), "", "", "person"), 36.dp)
                    Text(contact?.displayName ?: taoShortAccount(id), fontSize = 16.sp, color = colors.incomingText, maxLines = 1,
                        overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f).padding(horizontal = 12.dp))
                    TextButton(onClick = { scope.launch { repository.unblock(id) } }) {
                        Text(stringResource(R.string.unblock_button), color = colors.accentText)
                    }
                }
            }
        }
    }
}

/** A row of Contact Info's block and report section: an icon and its words, destructive in red. */
@Composable
internal fun TaoInfoActionRow(title: String, icon: androidx.compose.ui.graphics.vector.ImageVector, destructive: Boolean, onClick: () -> Unit) {
    val colors = TaoTheme.colors
    val tint = if (destructive) colors.danger else colors.accentText
    Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp)).clickable(onClick = onClick),
        verticalAlignment = Alignment.CenterVertically) {
        Icon(icon, contentDescription = null, tint = tint, modifier = Modifier.size(20.dp))
        Text(title, color = tint, fontSize = 16.sp, modifier = Modifier.padding(start = 12.dp))
    }
}
