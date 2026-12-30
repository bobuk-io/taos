package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Unread across devices (docs/protocol.md "Read State"): the rules, and the chat engine applying them. */
class TaoReadStateTest {
    private val me = "me-account"
    private val peer = "peer-account"
    private val bot = "bot-account"

    private fun message(id: String, sequence: Long?, outgoing: Boolean = false, quiet: Boolean = false, root: String? = null) =
        TaoMessage(id, peer, id, 1_800_000_000_000L, sequence, outgoing, if (outgoing) "sent" else "received", threadRootId = root, quiet = quiet)

    // MARK: The rules

    @Test fun aRowOnlyEverLowersTheCount() {
        assertEquals(1, taoAppliedUnreadCount(current = 3, above = 1, markedUnread = false))
        assertEquals(0, taoAppliedUnreadCount(current = 3, above = 0, markedUnread = false))
        // More above the position than this device counts: a row never raises.
        assertEquals(2, taoAppliedUnreadCount(current = 2, above = 5, markedUnread = false))
        assertEquals(0, taoAppliedUnreadCount(current = 0, above = 5, markedUnread = false))
    }

    @Test fun aChatMarkedUnreadKeepsOneAtLeast() {
        assertEquals(1, taoAppliedUnreadCount(current = 0, above = 0, markedUnread = true))
        assertEquals(1, taoAppliedUnreadCount(current = 3, above = 0, markedUnread = true))
        assertEquals(2, taoAppliedUnreadCount(current = 4, above = 2, markedUnread = true))
        assertEquals(3, taoAppliedUnreadCount(current = 3, above = 7, markedUnread = true))
    }

    @Test fun whatAPositionLeavesUnreadFollowsTheUsualRules() {
        val chat = listOf(
            message("read", 10), message("at", 20), message("above", 21), message("reply", 22, root = "read"),
            message("mine", 23, outgoing = true), message("quiet", 24, quiet = true), message("legacy", null), message("last", 30)
        )
        // Someone else's, not quiet, roots and replies, strictly above; without a sequence never.
        assertEquals(3, taoUnreadAbove(chat, 20))
        assertEquals(5, taoUnreadAbove(chat, 0))
        assertEquals(0, taoUnreadAbove(chat, 30))
        assertEquals(0, taoUnreadAbove(listOf(message("legacy", null)), 0))
    }

    @Test fun theReadPositionIsTheHighestSequenceHeldOwnAndRepliesToo() {
        assertEquals(40L, taoReadPosition(listOf(message("a", 10), message("mine", 40, outgoing = true), message("r", 25, root = "a"))))
        assertEquals(25L, taoReadPosition(listOf(message("a", null), message("r", 25, root = "a"))))
        assertNull(taoReadPosition(listOf(message("legacy", null))))
        assertNull(taoReadPosition(emptyList()))
    }

    @Test fun onlyAHigherPositionOrAnUnreadMarkIsReported() {
        assertTrue(taoReadReportDue(position = 12, known = null, markedUnread = false))
        assertTrue(taoReadReportDue(position = 12, known = 11, markedUnread = false))
        assertFalse(taoReadReportDue(position = 12, known = 12, markedUnread = false))
        assertFalse(taoReadReportDue(position = 9, known = 12, markedUnread = false))
        assertFalse(taoReadReportDue(position = null, known = null, markedUnread = false))
        // A chat marked unread on the broker is cleared by any read, even one that moves nothing.
        assertTrue(taoReadReportDue(position = 9, known = 12, markedUnread = true))
        assertTrue(taoReadReportDue(position = null, known = null, markedUnread = true))
    }

    @Test fun aMessageAtOrBelowThePositionWasReadElsewhere() {
        assertTrue(taoReadElsewhere(message("m", 20), 20))
        assertTrue(taoReadElsewhere(message("m", 5), 20))
        assertFalse(taoReadElsewhere(message("m", 21), 20))
        assertFalse(taoReadElsewhere(message("m", null), 20))
        assertFalse(taoReadElsewhere(message("m", 5), null))
    }

    @Test fun rowsAndReportsReadAndWriteTheProtocolsJson() {
        val state = TaoReadState.fromJson(JSONObject("""{"revision": 37, "chats": [
            {"peer_account_id": "peer", "server_sequence": 4211, "unread": false, "updated_at": 1790000000000, "updated_by_device_id": "iphone", "revision": 37},
            {"peer_account_id": "we", "server_sequence": 9, "unread": true, "revision": 12},
            {"server_sequence": 3}, {"peer_account_id": null, "server_sequence": 3}]}"""))
        assertEquals(37L, state.revision)
        assertEquals(listOf(TaoReadRow("peer", 4211, false, 37), TaoReadRow("we", 9, true, 12)), state.rows)
        assertEquals(TaoReadState(0, emptyList()), TaoReadState.fromJson(JSONObject("""{"revision": 0, "chats": []}""")))
        assertEquals(TaoReadRow("peer", 0, true, 4), TaoReadRow.fromJson(JSONObject("""{"peer_account_id": "peer", "server_sequence": null, "unread": true, "revision": 4}""")))
        assertEquals("""{"server_sequence":4211}""", TaoReadReport("peer", 4211, false).body().toString())
        assertEquals("""{"unread":true}""", TaoReadReport("peer", null, true).body().toString())
        assertEquals(setOf("server_sequence", "unread"), TaoReadReport("peer", 7, true).body().keys().asSequence().toSet())
    }

    @Test fun theInboxCarriesTheRevisionOnlyAboveZero() {
        val envelope = { _: JSONObject -> RemoteEnvelope("m", peer, "d", me, 1, "n", "c", "s", 5, null) }
        assertEquals(37L, RemoteInbox.fromJson(JSONObject("""{"messages": [{"envelope": {}}], "read_state_revision": 37}"""), envelope).readStateRevision)
        assertEquals(1, RemoteInbox.fromJson(JSONObject("""{"messages": [{"envelope": {}}], "read_state_revision": 37}"""), envelope).items.size)
        assertNull(RemoteInbox.fromJson(JSONObject("""{"messages": []}"""), envelope).readStateRevision)
        assertNull(RemoteInbox.fromJson(JSONObject("""{"messages": [], "read_state_revision": 0}"""), envelope).readStateRevision)
    }

    // MARK: The engine

    private fun engine() = TaoChatEngine(me).apply {
        load(
            contacts = listOf(
                TaoContact(peer, "Peer", "peer-key", "peer-sign", "person"),
                TaoContact(bot, "Bot", "bot-key", "bot-sign", "bot"),
                TaoContact(me, "Saved Messages", "me-key", "me-sign", "system"),
                TaoWe.contact()
            ),
            messages = emptyList()
        )
    }

    private var envelopeCounter = 0
    private fun envelope(sender: String, sequence: Long?, recipient: String = me, chatId: String? = null) =
        RemoteEnvelope("env-${++envelopeCounter}", sender, "device", recipient, 1_800_000_000_000L + envelopeCounter, "nonce", "cipher", "sig", sequence, null, chatId)

    private fun TaoChatEngine.receive(sender: String, id: String, sequence: Long?, root: String? = null, live: Boolean = true) = ingest(
        envelope(sender, sequence),
        TaoWire.decode(JSONObject().put("version", "v1").put("kind", TaoWire.MESSAGE).put("text", id).put("client_message_id", id)
            .apply { root?.let { put("thread_root_id", it) } }.toString()),
        live
    )

    @Test fun aRowLowersTheCountAndMovesTheRunsStart() {
        val engine = engine()
        listOf("a" to 10L, "b" to 11L, "c" to 12L).forEach { (id, sequence) -> engine.receive(peer, id, sequence) }
        assertEquals(3, engine.unreadCount(peer))
        assertEquals("a", engine.firstUnreadId(peer))
        engine.drainChanges()
        val drops = engine.applyReadRows(listOf(TaoReadRow(peer, 11, false, 5)), revision = 5)
        assertEquals(listOf(TaoReadDrop(peer, 1)), drops)
        assertEquals(1, engine.unreadCount(peer))
        assertEquals("c", engine.firstUnreadId(peer))
        val changes = engine.drainChanges()
        assertEquals(TaoChatState(1, "c"), changes.chatStates.getValue(peer))
        assertEquals(mapOf(peer to TaoReadMark(11, false)), changes.readMarks)
        assertEquals(5L, changes.readStateRevision)
        assertEquals(5L, engine.readStateRevision)
    }

    @Test fun readToTheEndTheAnchorAndThreadNoticesGo() {
        val engine = engine()
        engine.receive(peer, "root", 10)
        engine.receive(peer, "reply", 11, root = "root")
        assertEquals(2, engine.unreadCount(peer))
        assertEquals(1, engine.threadNoticeCount(peer))
        engine.drainChanges()
        assertEquals(listOf(TaoReadDrop(peer, 0)), engine.applyReadRows(listOf(TaoReadRow(peer, 11, false))))
        assertEquals(0, engine.unreadCount(peer))
        assertNull(engine.firstUnreadId(peer))
        assertEquals(0, engine.threadNoticeCount(peer))
        val changes = engine.drainChanges()
        assertTrue(changes.chatStates.getValue(peer).isEmpty)
        assertEquals(mapOf(peer to emptyMap<String, TaoThreadNotice>()), changes.threadNotices)
        // Nothing left to lower: the same row again changes nothing.
        assertTrue(engine.applyReadRows(listOf(TaoReadRow(peer, 11, false))).isEmpty())
        assertTrue(engine.drainChanges().isEmpty)
    }

    @Test fun aRowNeverRaisesACountButAnUnreadMarkKeepsOne() {
        val engine = engine()
        engine.receive(peer, "a", 10)
        engine.markChatRead(peer)
        // Read here, and the row is behind: still nothing unread.
        assertTrue(engine.applyReadRows(listOf(TaoReadRow(peer, 3, false))).isEmpty())
        assertEquals(0, engine.unreadCount(peer))
        // Its position never moves back either.
        engine.applyReadRows(listOf(TaoReadRow(bot, 20, false)))
        engine.applyReadRows(listOf(TaoReadRow(bot, 15, false)))
        assertEquals(TaoReadMark(20, false), engine.readMark(bot))
        // Marked unread on another device: one at least, with no band.
        assertTrue(engine.applyReadRows(listOf(TaoReadRow(bot, 20, true))).isEmpty())
        assertEquals(1, engine.unreadCount(bot))
        assertNull(engine.firstUnreadId(bot))
        // Cleared there: the one goes.
        assertEquals(listOf(TaoReadDrop(bot, 0)), engine.applyReadRows(listOf(TaoReadRow(bot, 20, false))))
        assertEquals(0, engine.unreadCount(bot))
    }

    @Test fun messagesWithoutASequenceAreNeverCountedByARow() {
        val engine = engine()
        engine.receive(peer, "legacy", null)
        engine.receive(peer, "new", 50)
        assertEquals(2, engine.unreadCount(peer))
        // The row reads up to 40: only the message above it is still unread; the legacy one counts as read.
        assertEquals(listOf(TaoReadDrop(peer, 1)), engine.applyReadRows(listOf(TaoReadRow(peer, 40, false))))
        assertEquals("new", engine.firstUnreadId(peer))
    }

    @Test fun whatWasReadElsewhereArrivesReadAndRaisesNoNotice() {
        val engine = engine()
        engine.receive(peer, "root", 10, live = false)
        engine.applyReadRows(listOf(TaoReadRow(peer, 30, false)))
        // A slow inbox delivers what the account read on another device already.
        engine.receive(peer, "seen", 20)
        engine.receive(peer, "seen-reply", 25, root = "root")
        engine.receive(peer, "unsequenced", null)
        assertEquals(1, engine.unreadCount(peer))
        assertEquals("unsequenced", engine.firstUnreadId(peer))
        assertEquals(0, engine.threadNoticeCount(peer))
        engine.receive(peer, "fresh", 31)
        assertEquals(2, engine.unreadCount(peer))
        assertTrue(engine.isReadElsewhere(engine.message(peer, "seen")!!))
        assertFalse(engine.isReadElsewhere(engine.message(peer, "fresh")!!))
        assertFalse(engine.isReadElsewhere(engine.message(peer, "unsequenced")!!))
    }

    @Test fun readingAChatOwesTheBrokerItsHighestSequenceOnlyWhenItIsNews() {
        val engine = engine()
        engine.receive(peer, "a", 10)
        engine.receive(peer, "r", 14, root = "a")
        engine.receive(peer, "b", 12)
        assertTrue(engine.pendingReadReports().isEmpty())
        engine.markChatRead(peer)
        assertEquals(listOf(TaoReadReport(peer, 14, false)), engine.pendingReadReports())
        assertTrue(engine.readReportsDue)
        engine.readReportsDue = false
        // Sent: the broker keeps 14. Reading again owes nothing.
        val report = engine.pendingReadReports().single()
        assertTrue(engine.acknowledgeReadReport(report, TaoReadRow(peer, 14, false, 1)).isEmpty())
        assertTrue(engine.pendingReadReports().isEmpty())
        assertEquals(1L, engine.readStateRevision)
        engine.markChatRead(peer)
        assertTrue(engine.pendingReadReports().isEmpty())
        assertFalse(engine.readReportsDue)
        // Behind another device's position: nothing either.
        engine.applyReadRows(listOf(TaoReadRow(peer, 40, false)))
        engine.addOutgoing(TaoMessage("mine", peer, "Mine", 1, 20, true, "sent"))
        engine.markChatRead(peer)
        assertTrue(engine.pendingReadReports().isEmpty())
        // Marked unread there: any read clears it, and goes at the position the broker holds.
        engine.applyReadRows(listOf(TaoReadRow(peer, 40, true)))
        engine.markChatRead(peer)
        assertEquals(listOf(TaoReadReport(peer, 40, false)), engine.pendingReadReports())
        assertEquals(0, engine.unreadCount(peer))
    }

    @Test fun aMessageSeenAsItArrivesIsReported() {
        val engine = engine().apply { activeChatId = peer; isForeground = true }
        engine.receive(peer, "a", 10)
        assertEquals(0, engine.unreadCount(peer))
        assertEquals(listOf(TaoReadReport(peer, 10, false)), engine.pendingReadReports())
        engine.receive(peer, "b", 11)
        assertEquals(listOf(TaoReadReport(peer, 11, false)), engine.pendingReadReports())
        // In the background it is unread, and owes nothing more.
        engine.isForeground = false
        engine.receive(peer, "c", 12)
        assertEquals(1, engine.unreadCount(peer))
        assertEquals(listOf(TaoReadReport(peer, 11, false)), engine.pendingReadReports())
        engine.isForeground = true
        engine.noteVisibleChatRead()
        assertEquals(listOf(TaoReadReport(peer, 12, false)), engine.pendingReadReports())
    }

    @Test fun savedMessagesIsNeverReportedAndWeIsByItsChatId() {
        val engine = engine()
        engine.ingest(envelope(me, 7), TaoWire.decode(JSONObject().put("version", "v1").put("kind", TaoWire.MESSAGE).put("text", "note")
            .put("client_message_id", "note").toString()), live = true)
        engine.markChatRead(me)
        engine.markChatUnread(me)
        assertTrue(engine.pendingReadReports().isEmpty())
        engine.ingest(envelope("member", 9, chatId = TaoWe.CHAT_ID), TaoWire.decode(JSONObject().put("version", "v1").put("kind", TaoWire.MESSAGE)
            .put("text", "hi all").put("client_message_id", "w1").put("chat", TaoWe.CHAT_ID).toString()), live = true)
        assertEquals(1, engine.unreadCount(TaoWe.CHAT_ID))
        assertEquals(listOf(TaoReadDrop(TaoWe.CHAT_ID, 0)), engine.applyReadRows(listOf(TaoReadRow(TaoWe.CHAT_ID, 9, false))))
        engine.receive(peer, "p", 3)
        engine.markChatRead(TaoWe.CHAT_ID)
        engine.markChatRead(peer)
        assertEquals(listOf(TaoReadReport(peer, 3, false)), engine.pendingReadReports())
    }

    @Test fun markAsUnreadIsReportedWithAReadStillOwed() {
        val engine = engine()
        engine.receive(peer, "a", 10)
        engine.markChatRead(peer)
        engine.markChatUnread(peer)
        assertEquals(1, engine.unreadCount(peer))
        assertEquals(listOf(TaoReadReport(peer, 10, true)), engine.pendingReadReports())
        // Before it went, a stale row that is not marked unread does not undo the mark made here.
        assertTrue(engine.applyReadRows(listOf(TaoReadRow(peer, 10, false))).isEmpty())
        assertEquals(1, engine.unreadCount(peer))
        // Opened again: the read replaces the mark, and a stale row marked unread does not bring it back.
        engine.markChatRead(peer)
        assertEquals(listOf(TaoReadReport(peer, 10, false)), engine.pendingReadReports())
        engine.applyReadRows(listOf(TaoReadRow(peer, 10, true)))
        assertEquals(0, engine.unreadCount(peer))
    }

    @Test fun anAcknowledgementKeepsANewerReadOwed() {
        val engine = engine()
        engine.receive(peer, "a", 10)
        engine.markChatRead(peer)
        val sent = engine.pendingReadReports().single()
        engine.receive(peer, "b", 11)
        engine.markChatRead(peer)
        engine.acknowledgeReadReport(sent, TaoReadRow(peer, 10, false, 3))
        assertEquals(listOf(TaoReadReport(peer, 11, false)), engine.pendingReadReports())
        // Not the next revision after the one applied: it stays for the fetch to apply.
        assertEquals(0L, engine.readStateRevision)
        // Refused for good: owed no longer.
        engine.acknowledgeReadReport(engine.pendingReadReports().single(), null)
        assertTrue(engine.pendingReadReports().isEmpty())
    }

    @Test fun theReadStateIsKeptAcrossALoad() {
        val engine = engine()
        engine.applyReadRows(listOf(TaoReadRow(peer, 30, true), TaoReadRow("stranger", 4, false)), revision = 9)
        val changes = engine.drainChanges()
        assertEquals(mapOf(peer to TaoReadMark(30, true), "stranger" to TaoReadMark(4, false)), changes.readMarks)
        val reloaded = TaoChatEngine(me).apply {
            load(engine.contacts, emptyList(), readMarks = changes.readMarks, readStateRevision = changes.readStateRevision!!)
        }
        assertEquals(9L, reloaded.readStateRevision)
        assertEquals(TaoReadMark(30, true), reloaded.readMark(peer))
        // What was read on another device before this launch still arrives read.
        reloaded.receive(peer, "old", 25)
        assertEquals(0, reloaded.unreadCount(peer))
        assertTrue(reloaded.drainChanges().readMarks.isEmpty())
    }
}
