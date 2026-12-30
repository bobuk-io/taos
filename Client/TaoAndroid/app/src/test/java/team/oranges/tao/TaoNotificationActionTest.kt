package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** docs/client.md "Acting on a notification": the actions kept until they are done, the lock's decision, and the draft. */
class TaoNotificationActionTest {
    @get:Rule val folder = TemporaryFolder()
    private val key = TaoLocalSealer(ByteArray(32) { 7 })
    private fun store(sealer: TaoLocalSealer = key) = TaoNotificationActionStore(folder.root.resolve("actions")) { sealer }
    private fun reply(id: String, at: Long, text: String = "On my way") =
        TaoNotificationAction(id, TaoNotificationAction.Kind.REPLY, "me", "anna", text, TaoMessageRef("m1", "t1"), lockDue = true, at = at)

    @Test fun actionsAreKeptSealedInOrderUntilTheyAreDone() {
        assertTrue(store().isEmpty())
        val later = reply("b", 2_000); val first = reply("c", 1_000)
        val read = TaoNotificationAction("a", TaoNotificationAction.Kind.READ, "me", "we", at = 3_000, readUpTo = 12)
        listOf(later, first, read).forEach(store()::keep)
        assertEquals("another process reads the same", listOf(first, later, read), store().all())
        folder.root.resolve("actions").listFiles()!!.forEach { assertFalse(String(it.readBytes(), Charsets.ISO_8859_1).contains("On my way")) }
        // Kept again under its own id: one action, not two.
        store().keep(read.copy(readUpTo = 15))
        assertEquals(15L, store().all().last().readUpTo)
        assertEquals(3, store().all().size)
        store().done(first)
        assertEquals(listOf("b", "a"), store().all().map { it.id })
    }

    @Test fun oneSealedUnderALostKeyIsGoneAndHoldsNothingUp() {
        store().keep(reply("a", 1))
        assertTrue(store(TaoLocalSealer(ByteArray(32) { 9 })).all().isEmpty())
        assertTrue(store().isEmpty())
    }

    @Test fun aHalfWrittenActionIsNone() {
        store().keep(reply("a", 1))
        folder.root.resolve("actions/0-b.action.new").writeText("half")
        assertEquals(listOf("a"), store().all().map { it.id })
    }

    @Test fun theReplyJoinsTheDraftOnALineOfItsOwn() {
        assertEquals("Yes", taoDraftWith("", "Yes"))
        assertEquals("Yes", taoDraftWith("  ", "Yes"))
        assertEquals("I was thinking\nYes", taoDraftWith("I was thinking ", "Yes"))
    }

    /** The table of docs/client.md "Acting on a notification". */
    @Test fun theLocksDecision() {
        val hour = 3_600_000L
        val policy = TaoAppLockPolicy()
        policy.coldStart(null, 0)
        assertTrue("never unlocked", policy.dueForAction(1, onScreen = false))
        assertTrue("on screen, but the lock is up", policy.dueForAction(1, onScreen = true))
        policy.authenticated(10)
        assertFalse("within the interval", policy.dueForAction(10 + hour - 1, onScreen = false))
        assertTrue("past it", policy.dueForAction(10 + hour, onScreen = false))
        assertFalse("on screen and open", policy.dueForAction(10 + hour, onScreen = true))
        policy.setMinIntervalSeconds(0)
        assertTrue("a broker that asks every time", policy.dueForAction(11, onScreen = false))
        policy.setExempt(true, 11)
        assertFalse("the admin exempts this phone", policy.dueForAction(10 + hour, onScreen = false))
    }

    private fun message(sequence: Long, outgoing: Boolean = false) =
        TaoMessage("m$sequence", "anna", "$sequence", sequence, sequence, outgoing, if (outgoing) "sent" else "received")

    /** Mark as Read in a notification that showed one message leaves what came after it unread, and owes the broker that far. */
    @Test fun aReadUpToOneMessageLeavesTheNextOnesUnread() {
        val engine = TaoChatEngine("me")
        engine.load(listOf(TaoContact("anna", "Anna", "", "", "person")), listOf(message(1), message(2), message(3)), mapOf("anna" to 3),
            mapOf("anna" to "m1"), emptyList(), emptyList(), emptyMap(), emptyMap(), emptyList(), emptyMap(), 0)
        assertEquals(listOf(TaoReadDrop("anna", 2)), engine.markChatReadUpTo("anna", 1))
        assertEquals(2, engine.unreadCount("anna"))
        assertEquals(listOf(TaoReadReport("anna", 1, unread = false)), engine.pendingReadReports())
        assertTrue("a second time changes nothing", engine.markChatReadUpTo("anna", 1).isEmpty())
        assertEquals(listOf(TaoReadDrop("anna", 0)), engine.markChatReadUpTo("anna", 3))
        assertEquals(listOf(TaoReadReport("anna", 3, unread = false)), engine.pendingReadReports())
        assertTrue(engine.markChatReadUpTo("nobody", 3).isEmpty())
    }

    @Test fun replyIsOfferedOnlyWhereTheAccountCanWrite() {
        val anna = TaoContact("anna", "Anna", "", "", "person")
        val state = TaoAppState("https://taos.example", accountId = "me", contacts = listOf(anna))
        assertTrue(state.canWrite(anna))
        assertFalse("blocked", state.copy(blocked = setOf("anna")).canWrite(anna))
        assertFalse("frozen", state.copy(frozenContacts = setOf("anna")).canWrite(anna))
        assertFalse("its key waits for a decision", state.canWrite(anna.copy(pendingKeys = TaoPendingKeys("k", "s", null, 1))))
        assertFalse("outside We", state.canWrite(TaoWe.contact()))
        assertTrue(state.copy(weMember = true).canWrite(TaoWe.contact()))
    }
}
