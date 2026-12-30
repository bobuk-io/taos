package team.oranges.tao

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter

@Composable
internal fun TaoHistorySearchDialog(
    state: TaoAppState,
    repository: TaoRepository,
    onDismiss: () -> Unit,
    additionalMetadata: (TaoMessage) -> String = { "" },
    onOpen: (TaoMessage) -> Unit
) {
    var query by remember(state.accountId) { mutableStateOf("") }
    var contactId by remember(state.accountId) { mutableStateOf(state.openChatId) }
    var scopeMenu by remember { mutableStateOf(false) }
    var messages by remember(state.accountId) { mutableStateOf(emptyList<TaoMessage>()) }
    var error by remember(state.accountId) { mutableStateOf(false) }
    LaunchedEffect(state.accountId, state.historyLoaded) {
        try {
            messages = repository.localHistorySearchMessages().let { all -> withContext(Dispatchers.Default) { taoHistoryOrder(all) } }
            error = false
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            messages = emptyList()
            error = true
        }
    }
    // Found off the main thread; until then the list keeps what the query before it found.
    val metadata by rememberUpdatedState(additionalMetadata)
    var found by remember(state.accountId) { mutableStateOf<TaoHistoryResults?>(null) }
    LaunchedEffect(messages) {
        found = null
        taoHistoryResults(messages, snapshotFlow { TaoHistoryQuery(query, contactId) }, { metadata(it) }).collect { found = it }
    }
    val results = found?.messages.orEmpty()
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.history_search)) },
        confirmButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.history_search_done)) } },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(value = query, onValueChange = { query = it }, singleLine = true,
                    label = { Text(stringResource(R.string.history_search)) })
                Box {
                    TextButton(onClick = { scopeMenu = true }) {
                        Text(state.contacts.firstOrNull { it.accountId == contactId }?.shownName()
                            ?: stringResource(R.string.history_search_all))
                    }
                    DropdownMenu(expanded = scopeMenu, onDismissRequest = { scopeMenu = false }) {
                        DropdownMenuItem(text = { Text(stringResource(R.string.history_search_all)) },
                            onClick = { contactId = null; scopeMenu = false })
                        // A technical contact is a scope only while its chat is in Chats (docs/client.md "Technical accounts").
                        val chatting = state.chats.mapTo(HashSet()) { it.contact.accountId }
                        state.contacts.filter { !it.technical || it.accountId in chatting }.forEach { contact ->
                            DropdownMenuItem(text = { Text(contact.shownName()) },
                                onClick = { contactId = contact.accountId; scopeMenu = false })
                        }
                    }
                }
                Text(stringResource(R.string.history_search_local), style = MaterialTheme.typography.bodySmall)
                if (error) Text(stringResource(R.string.history_search_error))
                else if (query.isNotBlank() && results.isEmpty() && found?.query == TaoHistoryQuery(query, contactId)) Text(stringResource(R.string.history_search_empty))
                LazyColumn(Modifier.heightIn(max = 360.dp)) {
                    items(results, key = { "${it.contactId}/${it.messageId}" }) { message ->
                        Column(Modifier.fillMaxWidth().clickable { onOpen(message) }.padding(vertical = 8.dp)) {
                            Text(state.contacts.firstOrNull { it.accountId == message.contactId }?.shownName() ?: message.contactId,
                                style = MaterialTheme.typography.titleSmall)
                            Text(taoHistorySearchText(message, additionalMetadata), maxLines = 3)
                            Text(DateTimeFormatter.ofLocalizedDateTime(java.time.format.FormatStyle.SHORT)
                                    .withZone(ZoneId.systemDefault()).format(Instant.ofEpochMilli(taoTimestampMillis(message.sentAt))), style = MaterialTheme.typography.labelSmall)
                        }
                    }
                }
            }
        }
    )
}
