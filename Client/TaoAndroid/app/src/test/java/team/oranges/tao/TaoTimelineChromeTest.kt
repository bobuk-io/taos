package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.LocalDate

/** What floats over and under a chat's timeline (docs/client-ui.md §4.7.2, §4.7.6): the day, the jump button, the status line. */
class TaoTimelineChromeTest {
    private val monday = LocalDate.of(2026, 10, 19)
    private val tuesday = monday.plusDays(1)
    private val capsule = 40

    @Test fun theDayFloatsOnlyOnceItsOwnCapsuleHasScrolledAway() {
        // Monday's capsule still shows under the top edge, partly: nothing floats.
        assertNull(taoFloatingDay(listOf(TaoVisibleRow(monday, true, -10, 30), TaoVisibleRow(monday, false, 30, 200)), capsule))
        // It has gone above the edge: Monday floats over the message being read.
        assertEquals(monday, taoFloatingDay(listOf(TaoVisibleRow(monday, false, -50, 150), TaoVisibleRow(monday, false, 150, 300)), capsule))
        // Tuesday's capsule comes within a capsule's height of the edge: Monday gives way to it.
        assertNull(taoFloatingDay(listOf(TaoVisibleRow(monday, false, -100, 20), TaoVisibleRow(tuesday, true, 20, 60)), capsule))
        assertEquals(monday, taoFloatingDay(listOf(TaoVisibleRow(monday, false, -100, 120), TaoVisibleRow(tuesday, true, 120, 160)), capsule))
        assertNull(taoFloatingDay(emptyList(), capsule))
    }

    @Test fun eachRowBelongsToTheSectionAboveIt() {
        val message = { id: String -> TaoTimelineItem.Message(TaoMessage(id, "peer", id, 1, null, false, "received"), first = true, last = true) }
        // Reversed, newest first: Tuesday's messages, its capsule, the band, Monday's.
        val timeline = listOf(message("t2"), message("t1"), TaoTimelineItem.Day(tuesday), message("m2"), TaoTimelineItem.Band, message("m1"), TaoTimelineItem.Day(monday))
        assertEquals(listOf(tuesday, tuesday, tuesday, monday, monday, monday, monday), taoSectionDays(timeline))
    }

    @Test fun jumpingGoesToAnUnseenBandBelowFirstThenToTheLatest() {
        // Reading far up (row 40 at the bottom edge), the band below at row 12 never shown: the band.
        assertEquals(12, taoJumpTarget(band = 12, firstVisible = 40, bandSeen = false))
        // Once it has been on screen, or with none, or above the reader: the latest message.
        assertEquals(0, taoJumpTarget(band = 12, firstVisible = 40, bandSeen = true))
        assertEquals(0, taoJumpTarget(band = null, firstVisible = 40, bandSeen = false))
        assertEquals(0, taoJumpTarget(band = -1, firstVisible = 40, bandSeen = false))
        assertEquals(0, taoJumpTarget(band = 60, firstVisible = 40, bandSeen = false))
    }

    @Test fun theJumpBadgeCountsWhatArrivedSinceTheReaderLeftTheBottom() {
        assertEquals(0, taoJumpCount(null, 30))
        assertEquals(0, taoJumpCount(30, 30))
        assertEquals(3, taoJumpCount(30, 33))
        assertEquals(0, taoJumpCount(30, 28))
    }

    @Test fun theStatusLineTakesTheFirstThatApplies() {
        fun status(offline: Boolean = false, updating: Boolean = false, typing: Boolean = false, waiting: Boolean = false, bot: Boolean = false, botOnline: Boolean = false) =
            taoChatStatus(offline, updating, typing, waiting, bot, botOnline)
        assertEquals(TaoChatStatus.OFFLINE, status(offline = true, typing = true, bot = true, botOnline = true))
        assertEquals(TaoChatStatus.UPDATING, status(updating = true, typing = true))
        assertEquals(TaoChatStatus.TYPING, status(typing = true, bot = true, botOnline = true))
        assertEquals(TaoChatStatus.WAITING, status(waiting = true))
        assertEquals(TaoChatStatus.BOT_ONLINE, status(bot = true, botOnline = true))
        assertEquals(TaoChatStatus.BOT, status(bot = true))
        // A person has no presence: nothing to say.
        assertNull(status(botOnline = true))
    }

    @Test fun aServerTrustedBotsRestingWordsWearTheRobot() {
        // docs/protocol.md "Account trust": 🤖 before Bot / Bot · online, never on the connection, typing or waiting.
        listOf(TaoChatStatus.BOT, TaoChatStatus.BOT_ONLINE).forEach { assertTrue("$it", taoHeaderMarksServerBot(serverReads = true, status = it)) }
        listOf(TaoChatStatus.OFFLINE, TaoChatStatus.UPDATING, TaoChatStatus.TYPING, TaoChatStatus.WAITING, null).forEach {
            assertFalse("$it", taoHeaderMarksServerBot(serverReads = true, status = it))
        }
        // An e2e contact never has it.
        (TaoChatStatus.entries + listOf<TaoChatStatus?>(null)).forEach { assertFalse("$it", taoHeaderMarksServerBot(serverReads = false, status = it)) }
        assertEquals("\uD83E\uDD16 Bot · online", taoServerBotMarked("Bot · online", serverReads = true))
        assertEquals("Bot", taoServerBotMarked("Bot", serverReads = false))
    }
}
