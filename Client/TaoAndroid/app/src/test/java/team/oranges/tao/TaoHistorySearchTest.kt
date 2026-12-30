package team.oranges.tao

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class TaoHistorySearchTest {
    private fun message(id: String, text: String, contact: String = "chat", time: Long = 1_782_730_113, sequence: Long? = null) =
        TaoMessage(id, contact, text, time, sequence, false, "received")

    @Test fun emptyQueryNeverDumpsHistory() {
        assertTrue(taoHistorySearch(listOf(message("1", "private")), " \n ").isEmpty())
    }

    @Test fun searchesUnicodeAndOptionalChatScope() {
        val rows = listOf(message("1", "КИЇВ", "saved"), message("2", "Київ", "other"))
        assertEquals(2, taoHistorySearch(rows, "київ").size)
        assertEquals(listOf("1"), taoHistorySearch(rows, " київ ", "saved").map { it.messageId })
        assertTrue(taoHistorySearch(rows, "absent").isEmpty())
    }

    @Test fun localOrderingNormalizesSecondsAndUsesCausalSequence() {
        val rows = listOf(message("old", "find", sequence = 1),
            message("new", "find", time = 1_782_730_113_123, sequence = 2),
            message("pending", "find", time = 1_782_730_114_123))
        assertEquals(listOf("pending", "new", "old"), taoHistorySearch(rows.reversed(), "find").map { it.messageId })
        assertEquals(1_782_730_113, rows[0].sentAt)
    }

    @Test fun protocolControlAndSecretEnvelopesNeverBecomeResults() {
        val control = message("control", """{"kind":"tao-silence-message-update","text":"find"}""")
        val secret = message("secret", """{"kind":"tao-silence-secret-response","text":"find"}""")
        assertEquals(listOf("visible"), taoHistorySearch(listOf(control, secret, message("visible", "find")), "find").map { it.messageId })
        assertTrue(taoHistorySearch(listOf(message("json", """{"ordinary":"find"}""")), "find").isNotEmpty())
    }

    @Test fun retainedMetadataCallbackSupportsFilenameAndTranscriptWithoutBytes() {
        val row = message("voice", "caption")
        val metadata: (TaoMessage) -> String = { "Voice.m4a\nЗустріч завтра" }
        assertEquals(listOf(row), taoHistorySearch(listOf(row), "voice.m4a", additionalMetadata = metadata))
        assertEquals(listOf(row), taoHistorySearch(listOf(row), "зустріч", additionalMetadata = metadata))
        assertTrue(taoHistorySearch(listOf(row), "voice.m4a").isEmpty())
        assertEquals("caption\nVoice.m4a\nЗустріч завтра", taoHistorySearchText(row, metadata))
    }

    @Test fun newSnapshotDropsDeletedAndEditedMatches() {
        val old = message("id", "old text")
        assertEquals(1, taoHistorySearch(listOf(old), "old").size)
        assertTrue(taoHistorySearch(listOf(old.copy(text = "replacement")), "old").isEmpty())
        assertTrue(taoHistorySearch(emptyList(), "old").isEmpty())
    }

    @Test fun typingAtSpeedSearchesOnceOffTheCallersThread() = runBlocking {
        val caller = Thread.currentThread()
        val searched = java.util.concurrent.ConcurrentLinkedQueue<Thread>()
        val queries = flow { for (text in listOf("f", "fi", "fin", "find")) { emit(TaoHistoryQuery(text, null)); delay(20) } }
        val results = taoHistoryResults(listOf(message("1", "find")), queries, { searched += Thread.currentThread(); "" }).toList()
        assertEquals(listOf(TaoHistoryQuery("find", null)), results.map { it.query })
        assertEquals(listOf("1"), results.single().messages.map { it.messageId })
        assertEquals(1, searched.size)
        assertNotEquals(caller, searched.single())
    }

    @Test fun aSearchUnderWayEndsWhenTheQueryChanges() = runBlocking {
        val rows = List(2_000) { message("$it", "find $it") }
        val looked = java.util.concurrent.atomic.AtomicInteger()
        val queries = flow { emit(TaoHistoryQuery("find", null)); delay(TAO_HISTORY_SEARCH_DEBOUNCE_MS + 150); emit(TaoHistoryQuery("", null)) }
        val results = taoHistoryResults(rows, queries, { looked.incrementAndGet(); Thread.sleep(1); "" }, Dispatchers.IO).toList()
        assertEquals(listOf(TaoHistoryResults(TaoHistoryQuery("", null), emptyList())), results)
        assertTrue("looked at ${looked.get()}", looked.get() in 1 until rows.size)
    }

    @Test fun anEmptiedQueryAnswersAtOnce() = runBlocking {
        assertEquals(listOf(TaoHistoryResults(TaoHistoryQuery(" ", null), emptyList())),
            taoHistoryResults(listOf(message("1", "find")), flowOf(TaoHistoryQuery(" ", null))).toList())
    }
}
