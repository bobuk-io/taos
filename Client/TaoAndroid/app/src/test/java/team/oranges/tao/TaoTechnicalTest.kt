package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * docs/client.md "Technical accounts" on Android: the roster's and the account lookup's mark, kept
 * in the store and refreshed by every roster pull; never a contact in a list, a count, a picker or a
 * card; its chat in Chats only while it holds a message.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoTechnicalTest {
    private val me = "me-account"
    private val peer = "peer-account"
    private val apps = "apps-account"

    private fun row(id: String, technical: Any?, kind: String = "bot") = JSONObject().put("account_id", id).put("kind", kind)
        .put("encryption_public_key", "e-$id").put("signing_public_key", "s-$id").apply { technical?.let { put("technical", it) } }

    private fun engine() = TaoChatEngine(me).apply {
        load(contacts = listOf(
            TaoContact(peer, "Peer", "e-$peer", "s-$peer", "person"),
            TaoContact(apps, "Apps", "e-$apps", "s-$apps", "bot", technical = true),
            TaoContact(me, "Saved Messages", "e-me", "s-me", "system")
        ), messages = emptyList())
    }

    private var envelopes = 0
    private fun envelope(sender: String) =
        RemoteEnvelope("env-${++envelopes}", sender, "device", me, 1_800_000_000_000L + envelopes, "nonce", "cipher", "sig", null, null)

    private fun TaoChatEngine.receive(envelope: RemoteEnvelope, plaintext: String) = ingest(envelope, TaoWire.decode(plaintext), true)

    private fun message(text: String, id: String) =
        JSONObject().put("version", "v1").put("kind", TaoWire.MESSAGE).put("text", text).put("client_message_id", id).toString()

    @Test fun theRosterAndTheLookupCarryTheMark() {
        val marked = TaoServerClient.remoteContact(row(apps, true), rosterName = true)
        assertTrue(marked.technical)
        assertTrue(marked.toContact().technical)
        // Absent or false: an ordinary contact.
        assertFalse(TaoServerClient.remoteContact(row(peer, null)).technical)
        assertFalse(TaoServerClient.remoteContact(row(peer, false)).toContact().technical)
        // `GET /v1/accounts/{id}` is read the same way.
        assertTrue(TaoServerClient.remoteContact(row(apps, true)).toContact().technical)
    }

    @Test fun eachRosterPullDecidesTheMarkAgain() {
        val engine = engine()
        engine.applyRoster(listOf(TaoServerClient.remoteContact(row(apps, null)).toContact()), removed = emptySet())
        assertFalse(engine.contact(apps)!!.technical)
        engine.applyRoster(listOf(TaoServerClient.remoteContact(row(apps, true)).toContact()), removed = emptySet())
        assertTrue(engine.contact(apps)!!.technical)
        // The contact, its keys and the change to store all stay.
        assertEquals("e-$apps", engine.contact(apps)!!.encryptionPublicKey)
        assertTrue(engine.drainChanges().contacts.any { it.accountId == apps && it.technical })
    }

    @Test fun aTechnicalContactIsListedNowhere() {
        val contacts = engine().contacts
        assertEquals(listOf(peer, me), taoListedContacts(contacts).map { it.accountId })
        // New Chat, Forward, Share and Share Contact all list through the directory.
        val (people, bots) = taoDirectorySections(contacts, "")
        assertTrue((people + bots).none { it.accountId == apps })
        assertTrue(taoDirectorySections(contacts, "Apps").let { it.first + it.second }.isEmpty())
        // The contact count and the onboarding roster check: the peer only.
        assertEquals(1, taoContactCount(contacts, me))
        assertEquals(0, taoContactCount(contacts.filter { it.accountId != peer }, me))
        assertEquals(setOf(apps), taoTechnicalIds(contacts))
    }

    @Test fun aContactCardOffersNothingForATechnicalAccount() {
        val contacts = engine().contacts
        val card = TaoContactCard(apps, "Apps", "bot", "s-$apps", "e-$apps")
        assertEquals(TaoContactCardAction.NONE, taoContactCardAction(card, me, contacts))
        assertEquals(TaoContactCardAction.MESSAGE, taoContactCardAction(card.copy(accountId = peer), me, contacts))
        // One that is not in the roster cannot be known as technical: Add, as before.
        assertEquals(TaoContactCardAction.ADD, taoContactCardAction(card.copy(accountId = "stranger"), me, contacts))
    }

    @Test fun itsChatIsInChatsOnlyWhileItHoldsAMessage() {
        val engine = engine()
        assertEquals(listOf(peer), engine.chatOrder().map { it.accountId })
        // Pinned or not, an empty chat stays out.
        engine.setChatPinned(apps, true, now = 10)
        assertEquals(listOf(peer), engine.chatOrder().map { it.accountId })
        engine.receive(envelope(apps), message("Your app is ready", "a1"))
        assertEquals(listOf(apps, peer), engine.chatOrder().map { it.accountId })
        assertEquals(1, engine.unreadCount(apps))
        // Deleted down to nothing, it leaves the list again.
        engine.deleteMessages(apps, engine.messages(apps).map { it.messageId })
        assertEquals(listOf(peer), engine.chatOrder().map { it.accountId })
        // A cleared history leaves it out too, while the ordinary contact stays.
        engine.receive(envelope(apps), message("Again", "a2"))
        engine.clearHistory()
        assertEquals(listOf(peer), engine.chatOrder().map { it.accountId })
        assertTrue(taoChatListed(engine.contact(peer)!!, holdsMessages = false))
        assertFalse(taoChatListed(engine.contact(apps)!!, holdsMessages = false))
        assertTrue(taoChatListed(engine.contact(apps)!!, holdsMessages = true))
    }

    @Test fun theGroupPickerLeavesTechnicalAccountsOut() {
        val snapshot = JSONObject().put("people", org.json.JSONArray()
            .put(JSONObject().put("account_id", "anna").put("display_name", "Anna").put("circle", "member").put("technical", false))
            .put(JSONObject().put("account_id", "machine").put("display_name", "Machine").put("circle", "member").put("technical", true))
            .put(JSONObject().put("account_id", "guest").put("display_name", "Guest").put("circle", "outer")))
        assertEquals(listOf("anna", "guest"), taoGroupCandidates(snapshot).map { it.accountId })
    }

    @Test fun theStoreKeepsTheMark() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val name = "tao-technical-test.db"
        context.deleteDatabase(name)
        val sealer = TaoLocalSealer(TaoLocalSealer.randomKey())
        try {
            val contacts = engine().contacts
            TaoLocalStore(context, name, sealer).use { it.commit(TaoChatChanges(contacts = contacts)) }
            TaoLocalStore(context, name, sealer).use { store ->
                val read = store.contacts().associateBy { it.accountId }
                assertTrue(read.getValue(apps).technical)
                assertFalse(read.getValue(peer).technical)
                // The mark lost on a pull is stored as lost.
                store.commit(TaoChatChanges(contacts = listOf(read.getValue(apps).copy(technical = false))))
                assertFalse(store.contacts().first { it.accountId == apps }.technical)
            }
        } finally {
            context.deleteDatabase(name)
        }
    }
}
