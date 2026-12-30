package team.oranges.tao

import java.time.Instant
import org.junit.Assert.assertEquals
import org.junit.Test

class TaoTimestampTest {
    @Test fun mixedHistoryUsesMillisecondsWithoutPuttingLegacyMessagesLast() {
        val old = TaoMessage("old", "chat", "old", 1_782_730_113, null, false, "received")
        val new = TaoMessage("new", "chat", "new", 1_782_730_113_123, 10, false, "received")
        val later = new.copy(messageId = "later", sentAt = 1_782_730_114_123, serverSequence = null)
        assertEquals(listOf("old", "new", "later"), taoOrderMessages(listOf(later, new, old)).map { it.messageId })
        assertEquals(1_782_730_113_000, taoTimestampMillis(old.sentAt))
        assertEquals(100_000_000_000, taoTimestampMillis(100_000_000_000))
        assertEquals("2026-06-29T10:48:33Z", Instant.ofEpochMilli(taoTimestampMillis(old.sentAt)).toString())
        assertEquals(1_782_730_113, old.sentAt) // Wire/signature value is never modified.
    }
}
