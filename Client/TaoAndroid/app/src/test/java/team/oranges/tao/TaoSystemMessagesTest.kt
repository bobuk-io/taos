package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * docs/client.md "System messages": the messages as the broker sends them, the feed kept here, the
 * words by code, the local clock line, where the feed's row sorts, and the push; docs/protocol.md
 * "The device's clock": the offset.
 */
class TaoSystemMessagesTest {
    private fun line(id: Long?, code: String = "device.added", at: Long = 1_795_000_000_000 + (id ?: 0), params: Map<String, String> = emptyMap(),
                     severity: String = TaoSystemMessages.SECURITY, text: String = "English $code") =
        TaoSystemMessage(id, code, severity, params, text, at)

    /** The template's name and its argument, in place of the app's strings. */
    private val names = mapOf(
        R.string.system_device_added to "added", R.string.system_keys_rotated to "rotated", R.string.system_device_wiped_account to "wiped-account",
        R.string.system_device_wiped_admin to "wiped-admin", R.string.system_device_removed to "removed", R.string.system_devices_forgotten to "forgotten", R.string.system_device_signed_out to "signed-out", R.string.system_account_joined to "joined",
        R.string.system_admin_token_failures to "token", R.string.system_clock_skew to "clock",
        R.string.system_app_lock_off to "lock-off", R.string.system_app_lock_on to "lock-on",
        R.string.system_chat_muted to "muted", R.string.system_chat_muted_until to "muted-until", R.string.system_chat_unmuted to "unmuted"
    )
    private fun words(message: TaoSystemMessage) = taoSystemWords(message, mapOf("grp" to "Family")::get, { "at $it" }) { id, arguments -> "${names.getValue(id)}(${arguments.joinToString()})" }

    @Test fun aPageReadsAsTheBrokerSendsIt() {
        val page = TaoSystemPage.fromJson(JSONObject("""{"messages":[
            {"id":41,"code":"device.added","severity":"security","params":{"device_id":"iphone-2","label":"iPhone"},
             "text":"A new device was connected to your account: iPhone.","created_at_ms":1795000000000},
            {"id":42,"code":"admin_token.failures","severity":"security","params":{"count":12},"text":"…","created_at_ms":1795000000100},
            {"id":43,"code":"announcement","severity":"info","params":{},"text":"Maintenance at 22:00","created_at_ms":1795000000200},
            {"code":"broken"}],
            "has_more":true,"read_up_to_id":40}"""))
        assertEquals(listOf(41L, 42L, 43L), page.messages.map { it.id })
        assertTrue(page.hasMore)
        assertEquals(40L, page.readUpToId)
        assertEquals(mapOf("device_id" to "iphone-2", "label" to "iPhone"), page.messages[0].params)
        assertEquals("12", page.messages[1].params["count"])
        assertTrue(page.messages[0].security)
        assertFalse(page.messages[2].security)
        // As the store keeps it.
        page.messages.forEach { assertEquals(it, TaoSystemMessage.fromJson(it.toJson())) }
        val local = TaoSystemMessages.clockLine(600, 1_795_000_000_000)
        assertEquals(local, TaoSystemMessage.fromJson(local.toJson()))
        assertTrue(local.local)
    }

    @Test fun theWordsComeFromTheCodeAndTheParameters() {
        assertEquals("added(iPhone)", words(line(1, "device.added", params = mapOf("device_id" to "iphone-2", "label" to "iPhone"))))
        // `label` falls back to `device_id`.
        assertEquals("added(iphone-2)", words(line(1, "device.added", params = mapOf("device_id" to "iphone-2"))))
        assertEquals("added(iphone-2)", words(line(1, "device.added", params = mapOf("device_id" to "iphone-2", "label" to " "))))
        assertEquals("rotated(Mac)", words(line(2, "keys.rotated", params = mapOf("device_id" to "mac", "label" to "Mac"))))
        assertEquals("wiped-account(Pixel)", words(line(3, "device.wiped", params = mapOf("device_id" to "p", "label" to "Pixel", "by" to "account"))))
        assertEquals("wiped-admin(Pixel)", words(line(3, "device.wiped", params = mapOf("device_id" to "p", "label" to "Pixel", "by" to "admin"))))
        assertEquals("removed(Pixel)", words(line(4, "device.removed", params = mapOf("device_id" to "p", "label" to "Pixel", "by" to "admin"))))
        assertEquals("signed-out(Pixel)", words(line(4, "device.signed_out", params = mapOf("device_id" to "p", "label" to "Pixel"))))
        assertEquals("signed-out(p)", words(line(4, "device.signed_out", params = mapOf("device_id" to "p"))))
        assertEquals("forgotten(iPhone ×3, Mac)", words(line(4, "devices.forgotten", params = mapOf("count" to "4", "devices" to "iPhone ×3, Mac"))))
        assertEquals("lock-off(Kid's phone)", words(line(4, "device.app_lock_off", params = mapOf("device_id" to "k", "label" to "Kid's phone", "by" to "admin"))))
        assertEquals("lock-on(k)", words(line(4, "device.app_lock_on", params = mapOf("device_id" to "k", "by" to "admin"))))
        assertEquals("joined(Anna)", words(line(5, "account.joined", params = mapOf("account_id" to "abc", "display_name" to "Anna"))))
        assertEquals("token(12)", words(line(6, "admin_token.failures", params = mapOf("count" to "12"))))
        assertEquals("clock(7)", words(TaoSystemMessages.clockLine(7 * 60 + 10, 1)))
        // docs/client.md "Muting a chat": the chat by this device's name, else the message's, else the start of its id.
        assertEquals("muted-until(Family, at 1798092000000)", words(line(7, "chat.muted", params = mapOf("chat_id" to "grp", "name" to "Theirs", "until_ms" to "1798092000000"))))
        assertEquals("muted(Anna)", words(line(7, "chat.muted", params = mapOf("chat_id" to "abcdefgh", "name" to "Anna", "forever" to "true"))))
        assertEquals("unmuted(abcdef)", words(line(7, "chat.unmuted", params = mapOf("chat_id" to "abcdefgh"))))
        assertEquals("English chat.muted", words(line(7, "chat.muted", params = mapOf("chat_id" to "abcdefgh"))))
        assertEquals("abcdefgh", line(7, "chat.unmuted", params = mapOf("chat_id" to "abcdefgh")).mutedChatId)
        assertNull(line(7, "announcement", params = mapOf("chat_id" to "abcdefgh")).mutedChatId)
        // `announcement` is the admin's words; a code this client does not know, or one without what its words need, is `text`.
        assertEquals("Maintenance", words(line(7, "announcement", params = emptyMap(), text = "Maintenance")))
        assertEquals("Something new", words(line(8, "storage.full", text = "Something new")))
        assertEquals("English device.added", words(line(9, "device.added")))
        assertEquals("English device.wiped", words(line(10, "device.wiped", params = mapOf("label" to "Pixel", "by" to "robot"))))
    }

    @Test fun theFeedKeepsEachLineOnceOldestFirstAndTheServersNewest200() {
        val local = TaoSystemMessages.clockLine(600, 1_795_000_000_005)
        val merged = TaoSystemMessages.merge(listOf(line(3), line(1), local), listOf(line(2), line(3, text = "again")))
        assertEquals(listOf(1L, 2L, 3L, null), merged.map { it.id })
        assertEquals("again", merged.first { it.id == 3L }.text)
        assertEquals(3L, TaoSystemMessages.newestId(merged))
        assertEquals(0L, TaoSystemMessages.newestId(listOf(local)))
        val many = TaoSystemMessages.merge(emptyList(), (1L..250L).map { line(it) })
        assertEquals(TaoSystemMessages.KEPT, many.size)
        assertEquals(51L, many.first().id)
        // Unread: the server's above the read mark; a local line never is.
        assertEquals(1, TaoSystemMessages.unread(merged, 2))
        assertEquals(0, TaoSystemMessages.unread(merged, 3))
        assertEquals(3, TaoSystemMessages.unread(merged, 0))
    }

    @Test fun theClockLineWhileFiveMinutesOffAtMostOnceADay() {
        val now = 1_795_000_000_000
        assertFalse(TaoSystemMessages.clockLineDue(299, emptyList(), now))
        assertTrue(TaoSystemMessages.clockLineDue(300, emptyList(), now))
        assertTrue(TaoSystemMessages.clockLineDue(-300, emptyList(), now))
        val said = listOf(TaoSystemMessages.clockLine(600, now))
        assertFalse(TaoSystemMessages.clockLineDue(600, said, now + 1_000))
        assertFalse(TaoSystemMessages.clockLineDue(600, said, now + TaoSystemMessages.CLOCK_LINE_INTERVAL_MS - 1))
        assertTrue(TaoSystemMessages.clockLineDue(600, said, now + TaoSystemMessages.CLOCK_LINE_INTERVAL_MS))
        // A server message with the same code is not the client's line.
        assertTrue(TaoSystemMessages.clockLineDue(600, listOf(line(1, TaoSystemMessages.CLOCK_SKEW, at = now)), now + 1))
        assertEquals("10", TaoSystemMessages.clockLine(-600, now).params["minutes"])
        assertEquals("5", TaoSystemMessages.clockLine(300, now).params["minutes"])
    }

    @Test fun theOffsetIsServerTimeLessNowAndUnder30SecondsIsZero() {
        assertEquals(0L, taoClockOffset(1_000_029, 1_000_000))
        assertEquals(0L, taoClockOffset(999_971, 1_000_000))
        assertEquals(30L, taoClockOffset(1_000_030, 1_000_000))
        assertEquals(-3_600L, taoClockOffset(996_400, 1_000_000))
        val now = System.currentTimeMillis() / 1000
        val clock = TaoClock()
        assertEquals(900L, clock.adopt(now + 900, now))
        assertEquals(900L, clock.offsetSeconds)
        assertTrue(kotlin.math.abs(clock.nowSeconds() - (System.currentTimeMillis() / 1000 + 900)) <= 1)
        assertEquals(0L, clock.adopt(now + 10, now))
        assertEquals(0L, clock.offsetSeconds)
    }

    @Test fun theFeedSortsAmongTheChatsByItsLastLineAfterThePinned() {
        fun chat(id: String, at: Long?, pinned: Boolean = false) = TaoChatSummary(
            TaoContact(id, id, "", "", "person"),
            at?.let { TaoMessage("m-$id", id, "hi", it, null, false, "delivered") }, 0, false, pinned)
        val t = 1_795_000_000_000
        val rows = listOf(chat("pinned", t + 100, pinned = true), chat("new", t + 500), chat("old", t + 200), chat("quiet", null))
        assertEquals(1, taoSystemFeedPosition(rows, t + 600))
        assertEquals(2, taoSystemFeedPosition(rows, t + 300))
        assertEquals(3, taoSystemFeedPosition(rows, t + 150))
        assertEquals(1, taoSystemFeedPosition(listOf(chat("pinned", t + 100, pinned = true)), t + 50))
        assertEquals(0, taoSystemFeedPosition(emptyList(), t + 50))
    }

    @Test fun aSystemPushNamesItsMessage() {
        assertEquals(TaoSystemPush(41, "device.added"), TaoSystemPush.from(mapOf("kind" to "system", "system_id" to "41", "code" to "device.added")))
        assertEquals(TaoSystemPush(41, null), TaoSystemPush.from(mapOf("kind" to "system", "system_id" to "41")))
        assertNull(TaoSystemPush.from(mapOf("kind" to "system", "system_id" to "x")))
        assertNull(TaoSystemPush.from(mapOf("kind" to "message", "system_id" to "41")))
        // Not a message push either.
        assertNull(TaoPushMessage.from(mapOf("kind" to "system", "system_id" to "41", "sender_account_id" to "a")))
    }

    @Test fun theInboxNamesTheSystemRevision() {
        val inbox = RemoteInbox.fromJson(JSONObject("""{"messages":[],"system_revision":41}""")) { error("no envelopes") }
        assertEquals(41L, inbox.systemRevision)
        assertNull(RemoteInbox.fromJson(JSONObject("""{"messages":[]}""")) { error("no envelopes") }.systemRevision)
    }
}
