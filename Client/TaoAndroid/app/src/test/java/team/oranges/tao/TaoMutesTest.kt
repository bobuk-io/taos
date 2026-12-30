package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.LocalDateTime
import java.time.ZoneId
import java.util.Locale

/** docs/client.md "Muting a chat": when a mute ends, whether it is in force, and what the broker's answers become. */
class TaoMutesTest {
    private val kyiv = ZoneId.of("Europe/Kyiv")
    private fun at(text: String, zone: ZoneId = kyiv) = LocalDateTime.parse(text).atZone(zone).toInstant().toEpochMilli()

    @Test fun untilMorningIsTheNextEightOClock() {
        assertEquals(at("2026-12-23T08:00"), TaoMuteChoice.MORNING.until(at("2026-12-23T07:59"), kyiv))
        assertEquals(at("2026-12-24T08:00"), TaoMuteChoice.MORNING.until(at("2026-12-23T08:00"), kyiv))
        assertEquals(at("2026-12-24T08:00"), TaoMuteChoice.MORNING.until(at("2026-12-23T23:59"), kyiv))
    }

    /** By calendar parts, never by adding hours: the nights the clocks change are 23 and 25 hours long. */
    @Test fun theMorningAfterTheClocksChangeIsStillEight() {
        assertEquals(at("2026-03-29T08:00"), TaoMuteChoice.MORNING.until(at("2026-03-28T22:00"), kyiv))
        assertEquals(9 * 3_600_000L, at("2026-03-29T08:00") - at("2026-03-28T22:00"))
        assertEquals(at("2026-10-25T08:00"), TaoMuteChoice.MORNING.until(at("2026-10-24T22:00"), kyiv))
        assertEquals(11 * 3_600_000L, at("2026-10-25T08:00") - at("2026-10-24T22:00"))
    }

    @Test fun anHourAndForGood() {
        assertEquals(3_600_100L, TaoMuteChoice.HOUR.until(100L))
        assertNull(TaoMuteChoice.FOREVER.until(100L))
    }

    @Test fun aMuteEndsByItselfAtItsEnd() {
        val mutes = TaoMutes(true, 3, mapOf("anna" to TaoMute(1_000), "we" to TaoMute(null), "bob" to TaoMute(5_000)))
        assertTrue(mutes.silences("anna", 999))
        assertFalse(mutes.silences("anna", 1_000))
        assertTrue(mutes.silences("we", Long.MAX_VALUE))
        assertFalse("nobody muted it", mutes.silences("carol", 0))
        assertEquals(setOf("we", "bob"), mutes.inForce(1_000).keys)
        assertEquals(1_000L, mutes.nextEnd(0))
        assertEquals(5_000L, mutes.nextEnd(1_000))
        assertNull(mutes.nextEnd(5_000))
        assertFalse("a broker that keeps no mutes any more", mutes.copy(supported = false).silences("we", 0))
        assertNull(mutes.copy(supported = false).nextEnd(0))
    }

    @Test fun theBrokersListAndTheStoresCopy() {
        val group = "grp_" + "a".repeat(22)
        val answer = TaoMutes.fromJson(JSONObject("""{"revision":4,"mutes":[
            {"chat_id":"anna","until_ms":1798092000000,"forever":false,"set_by":"account","set_by_device_id":"p","set_at_ms":1},
            {"chat_id":"$group","forever":true,"set_by":"admin","set_at_ms":2},
            {"chat_id":"broken","forever":false},{"forever":true}]}"""))
        assertEquals(TaoMutes(true, 4, mapOf("anna" to TaoMute(1_798_092_000_000), group to TaoMute(null, byAdmin = true))), answer)
        assertEquals(answer, TaoMutes.fromJson(JSONObject(answer.toJson().toString())))
        assertEquals(answer.copy(supported = false), TaoMutes.fromJson(answer.copy(supported = false).toJson()))
        assertEquals(setOf(group), answer.with("anna", null).byChat.keys)
    }

    @Test fun theInboxNamesTheRevision() {
        fun revision(text: String) = RemoteInbox.fromJson(JSONObject(text)) { error("no envelopes") }.mutesRevision
        assertEquals(7L, revision("""{"messages":[],"mutes_revision":7}"""))
        assertNull(revision("""{"messages":[]}"""))
    }

    @Test fun theEndIsATimeWhenItIsNear() {
        val now = at("2026-12-23T22:00")
        fun text(end: String, zone: ZoneId = kyiv) = taoMuteEndText(at(end), now, zone, Locale.UK) { "time" }
        assertEquals("time", text("2026-12-23T23:00"))
        assertEquals("time", text("2026-12-24T08:00"))
        assertEquals("24 Dec 2026, time", text("2026-12-24T12:00"))
        assertEquals("25 Dec 2026, time", text("2026-12-25T08:00"))
        // Another zone, the same instant: it is said as the phone's own clock has it now.
        assertTrue(taoMuteEndIsNear(at("2026-12-24T08:00"), now, ZoneId.of("Europe/London")))
    }

    @Test fun onlyAChatOfPeopleBotsWeAndGroupsIsMuted() {
        fun contact(kind: String) = TaoContact("x", "X", "", "", kind)
        assertTrue(listOf("person", "bot", TaoWe.KIND, TaoGroups.KIND).all { taoCanMute(contact(it)) })
        assertFalse("Saved Messages", taoCanMute(contact("system")))
    }

    @Test fun theRowsMenuOffersMuteAfterUnread() {
        val summary = TaoChatSummary(TaoContact("anna", "Anna", "", "", "person"), null, 0, false)
        assertFalse(taoChatRowActions(summary).any { it == TaoChatRowAction.MUTE || it == TaoChatRowAction.UNMUTE })
        val offered = taoChatRowActions(summary, canMute = true)
        assertEquals(TaoChatRowAction.MUTE, offered[offered.indexOf(TaoChatRowAction.MARK_UNREAD) + 1])
        val muted = taoChatRowActions(summary, canMute = true, muted = true)
        assertEquals(TaoChatRowAction.UNMUTE, muted[muted.indexOf(TaoChatRowAction.MARK_UNREAD) + 1])
        assertFalse(TaoChatRowAction.MUTE in muted)
    }
}
