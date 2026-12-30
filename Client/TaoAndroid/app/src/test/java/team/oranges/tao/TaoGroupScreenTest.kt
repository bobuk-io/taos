package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.time.LocalDate
import java.time.ZoneOffset

/** Groups on screen, without the native core (docs/group-chats.md §6.3): system lines, the `@` suggestion, the row menu. */
class TaoGroupScreenTest {
    private val group = "grp_" + "a".repeat(22)
    private fun day(ms: Long): LocalDate = java.time.Instant.ofEpochMilli(ms).atZone(ZoneOffset.UTC).toLocalDate()

    @Test fun systemLinesStandAfterTheCopiesStoredBeforeThemAndOpenTheirDay() {
        val dayOne = 1_794_000_000_000L
        val dayTwo = dayOne + 86_400_000L
        val messages = listOf(
            TaoMessage("m1", group, "first", dayOne + 1_000, 10, false, "received", authorId = "boris"),
            TaoMessage("m2", group, "second", dayTwo, 30, true, "sent"),
            TaoMessage("m3", group, "pending", dayTwo + 1_000, null, true, "pending"))
        val events = listOf(
            TaoGroupEvent(0, dayOne, TaoGroupEvent.Kind.CREATED),
            TaoGroupEvent(20, dayOne + 2_000, TaoGroupEvent.Kind.LEFT, listOf("Boris")),
            TaoGroupEvent(40, dayTwo + 2_000, TaoGroupEvent.Kind.RENAMED, title = "Home"))
        val items = taoTimeline(messages, null, emptyMap(), day = ::day, events = events)
        assertEquals(listOf("day", "created", "m1", "left", "day", "m2", "renamed", "m3"), items.map {
            when (it) {
                is TaoTimelineItem.Day -> "day"
                is TaoTimelineItem.System -> it.event.kind.name.lowercase()
                is TaoTimelineItem.Message -> it.message.messageId
                TaoTimelineItem.Band -> "band"
            }
        })
        // A line breaks a run of bubbles: the message after it starts its own.
        assertEquals(true, (items.first { it is TaoTimelineItem.Message && it.message.messageId == "m2" } as TaoTimelineItem.Message).first)
    }

    @Test fun theMentionSuggestionFollowsTheAtAndAddressesByItsToken() {
        assertEquals("", taoMentionQuery("@"))
        assertEquals("Wi", taoMentionQuery("hello @Wi"))
        assertNull(taoMentionQuery("mail@example"))
        assertNull(taoMentionQuery("no mention"))
        assertEquals("hello @Wika ", taoInsertMention("hello @Wi", "Wika"))
        val members = listOf("wika" to "Wika", "anna" to "Anna Smith", "ann" to "Ann")
        assertEquals(listOf("wika"), taoGroupMentions("@Wika what's the weather?", members))
        assertEquals(listOf("anna"), taoGroupMentions("ask @Anna Smith, please", members))
        // "@Annabel" is nobody's token; the bot named in passing without its @ is not addressed.
        assertEquals(emptyList<String>(), taoGroupMentions("@Annabel and Wika", members))
    }

    @Test fun aGroupRowHasGroupInfoAndLeaveButNoTalkOrRemove() {
        val summary = TaoChatSummary(TaoGroups.contact(group, "Family"), null, 0, false)
        assertEquals(listOf(TaoChatRowAction.PIN, TaoChatRowAction.MARK_UNREAD, TaoChatRowAction.CONTACT_INFO, TaoChatRowAction.LEAVE_GROUP),
            taoChatRowActions(summary, canLeaveGroup = true))
        assertEquals(listOf(TaoChatRowAction.PIN, TaoChatRowAction.MARK_UNREAD, TaoChatRowAction.CONTACT_INFO), taoChatRowActions(summary))
    }

    @Test fun groupFilesAndDeletesNameTheGroup() {
        assertEquals(TaoFileUploadMode.RAW, taoFileUploadMode(setOf("groups", "raw-file-upload"), group))
        assertNull(taoFileUploadMode(setOf("encrypted-files", "we-files"), group))
        assertEquals("{\"chat_id\":\"$group\",\"ciphertext\":\"AQI\"}", String(taoFileUploadBody(group, byteArrayOf(1, 2))))
        val request = taoDeleteRequest(group, listOf(TaoMessage("c1", group, "x", 1, 1, true, "sent", transportMessageId = "t1"),
            TaoMessage("c2", group, "y", 1, 2, false, "received", transportMessageId = "t2", authorId = "boris")))
        assertEquals(group, request.getString("chat_id"))
        assertEquals("[\"t1\"]", request.getJSONArray("message_ids").toString())
    }

    @Test fun theInboxNamesTheGroupsRevision() {
        val inbox = RemoteInbox.fromJson(org.json.JSONObject().put("messages", org.json.JSONArray()).put("groups_revision", 7)) { error("none") }
        assertEquals(7L, inbox.groupsRevision)
        assertNull(RemoteInbox.fromJson(org.json.JSONObject().put("messages", org.json.JSONArray())) { error("none") }.groupsRevision)
    }
}
