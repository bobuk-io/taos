package team.oranges.tao

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The chats in the system's share sheet (docs/client.md "Chats in the share sheet"). */
class TaoShareTargetsTest {
    private var made = 0
    private fun next() = "share-${++made}"
    private fun contact(id: String, kind: String = "person", technical: Boolean = false, pending: Boolean = false) =
        TaoContact(id, id.uppercase(), "e", "s", kind, technical = technical, pendingKeys = if (pending) TaoPendingKeys("s2", "e2", null, 1) else null)
    private fun chat(contact: TaoContact, outgoing: Boolean = true, at: Long = 1_000) =
        TaoChatSummary(contact, TaoMessage("m-${contact.accountId}", contact.accountId, "hi", at, 1, outgoing, "sent"), 0, typing = false)
    private val state = TaoAppState(serverUrl = "https://t.example", accountId = "me", contacts = emptyList(), chats = listOf(chat(contact("anna")), chat(contact("boris"), outgoing = false),
        chat(contact("robot", technical = true)), chat(contact("me", "system")), chat(contact("moved", pending = true))))

    @Test fun aChatKeepsItsIdWhileItIsThereAndGetsANewOneAfter() {
        val first = taoShareTargets(emptyList(), mapOf("anna" to 1L, "boris" to 2L), { false }, ::next)
        assertEquals(listOf("boris", "anna"), first.map { it.chatId })
        val written = taoShareTargets(first, mapOf("anna" to 3L), { false }, ::next)
        assertEquals(listOf("anna", "boris"), written.map { it.chatId })
        assertEquals(first.associate { it.chatId to it.id }, written.associate { it.chatId to it.id })
        // An older look at the chat does not move it back.
        assertEquals(3L, taoShareTargets(written, mapOf("anna" to 1L), { false }, ::next).first().at)

        val without = taoShareTargets(written, emptyMap(), { it == "anna" }, ::next)
        assertEquals(listOf("boris"), without.map { it.chatId })
        val back = taoShareTargets(without, mapOf("anna" to 4L), { false }, ::next)
        assertFalse(back.first().id == first.first { it.chatId == "anna" }.id)
    }

    @Test fun onlySoManyAreRemembered() {
        val many = taoShareTargets(emptyList(), (1..50).associate { "c$it" to it.toLong() }, { false }, ::next)
        assertEquals(TaoShareTargets.KEPT, many.size)
        assertEquals("c50", many.first().chatId)
    }

    @Test fun onlyChatsThePersonWroteInAndCanWriteInNow() {
        assertEquals(setOf("anna"), state.writtenChats().keys)
        val called = state.chats.first().let { it.copy(lastMessage = it.lastMessage!!.copy(call = TaoCallRecord("c", TaoCalls.AUDIO, "missed", null))) }
        assertTrue("a call is no writing", state.copy(chats = listOf(called)).writtenChats().isEmpty())
        assertNotNull(state.shareContact("boris"))
        for (chat in listOf("me", "robot", "moved", "nobody")) assertNull(chat, state.shareContact(chat))
        assertNull(state.copy(blocked = setOf("anna")).shareContact("anna"))
        assertNull(state.copy(frozenContacts = setOf("anna")).shareContact("anna"))
        assertNull(state.copy(accountId = null).shareContact("anna"))
    }

    @Test fun theyLastAsLongAsTheUnlockDoes() {
        val lock = TaoAppLockPolicy().apply { setMinIntervalSeconds(300) }
        lock.coldStart(null, 0)
        assertEquals(0L, lock.openFor(1_000, onScreen = true))
        lock.authenticated(10_000)
        assertEquals(Long.MAX_VALUE, lock.openFor(900_000, onScreen = true))
        assertEquals(200_000L, lock.openFor(110_000, onScreen = false))
        assertEquals(0L, lock.openFor(310_000, onScreen = false))
        lock.setExempt(true, 400_000)
        assertEquals(Long.MAX_VALUE, lock.openFor(900_000, onScreen = false))
    }
}
