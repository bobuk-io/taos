package team.oranges.tao

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.mapLatest
import kotlin.coroutines.coroutineContext

/** What the search dialog looks for, and in which chat (null: in all). */
internal data class TaoHistoryQuery(val text: String, val contactId: String?)

/** The messages found, and the query they were found for. */
internal data class TaoHistoryResults(val query: TaoHistoryQuery, val messages: List<TaoMessage>)

/** How long a query rests before it is looked for: a word typed at speed is one search. */
internal const val TAO_HISTORY_SEARCH_DEBOUNCE_MS = 200L

/**
 * The results for `queries` as they change, off the main thread: each waits for a pause in the typing,
 * and the next one cancels it, resting or half searched. `newestFirst` is [taoHistoryOrder]'s, ordered
 * once for all of them.
 */
@OptIn(ExperimentalCoroutinesApi::class)
internal fun taoHistoryResults(newestFirst: List<TaoMessage>, queries: Flow<TaoHistoryQuery>, additionalMetadata: (TaoMessage) -> String = { "" },
                               dispatcher: CoroutineDispatcher = Dispatchers.Default): Flow<TaoHistoryResults> = queries.mapLatest { query ->
    if (query.text.isBlank()) return@mapLatest TaoHistoryResults(query, emptyList())
    delay(TAO_HISTORY_SEARCH_DEBOUNCE_MS)
    val context = coroutineContext
    TaoHistoryResults(query, taoHistoryFilter(newestFirst, query.text, query.contactId, additionalMetadata) { context.ensureActive() })
}.flowOn(dispatcher)

internal fun taoHistoryOrder(messages: List<TaoMessage>): List<TaoMessage> = taoOrderMessages(messages).asReversed()

/** Search only retained decrypted metadata. This helper never opens attachments or uses the network. */
internal fun taoHistorySearch(
    messages: List<TaoMessage>, query: String, contactId: String? = null,
    additionalMetadata: (TaoMessage) -> String = { "" }
): List<TaoMessage> {
    return taoHistoryFilter(taoHistoryOrder(messages), query, contactId, additionalMetadata)
}

/** `checkpoint` runs for every message: a search nobody waits for any more ends there. */
private fun taoHistoryFilter(newestFirst: List<TaoMessage>, query: String, contactId: String?, additionalMetadata: (TaoMessage) -> String,
                             checkpoint: () -> Unit = { }): List<TaoMessage> {
    val needle = query.trim()
    if (needle.isEmpty()) return emptyList()
    return newestFirst.filter {
        checkpoint()
        (contactId == null || it.contactId == contactId) &&
            !taoIsSearchControlEnvelope(it.text) && taoHistorySearchText(it, additionalMetadata).contains(needle, ignoreCase = true)
    }
}

/** The callback may return already-retained filenames/captions/transcripts, never load file bytes. */
internal fun taoHistorySearchText(message: TaoMessage, additionalMetadata: (TaoMessage) -> String): String =
    listOf(message.text, additionalMetadata(message)).filter { it.isNotEmpty() }.joinToString("\n")

// Legacy Android caches can still contain control JSON; do not surface protocol/secret envelopes.
private val taoSearchControlKind = Regex("\\\"kind\\\"\\s*:\\s*\\\"tao-silence-[^\\\"]+\\\"")
internal fun taoIsSearchControlEnvelope(text: String): Boolean =
    text.trimStart().startsWith("{") && taoSearchControlKind.containsMatchIn(text)
