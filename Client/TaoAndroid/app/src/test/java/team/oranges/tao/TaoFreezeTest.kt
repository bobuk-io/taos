package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** docs/client.md "Frozen accounts" on Android: who a 403 names, the freeze check, the marks, the refused message, We. */
class TaoFreezeTest {
    private val peer = "PeerAccount0123456789abcdefghijklmnopqrstuvw"
    private val me = "MyAccount0123456789abcdefghijklmnopqrstuvwxy"

    @Test fun a403AccountFrozenNamesWhoIsFrozen() {
        val mine = TaoServerException(403, "", "account_frozen", accountId = me)
        val theirs = TaoServerException(403, "", "account_frozen", accountId = peer)
        assertEquals(me, taoAccountFrozen(mine))
        assertEquals(peer, taoAccountFrozen(theirs))
        assertNull(taoAccountFrozen(TaoServerException(403, "", "blocked")))
        assertNull(taoAccountFrozen(TaoServerException(409, "", "account_frozen", accountId = peer)))
        assertNull(taoAccountFrozen(IllegalStateException("offline")))
        // This account's own id is the notice; another is the contact it reached; none is taken as this account's.
        assertNull(taoFrozenContact(me, me))
        assertEquals(peer, taoFrozenContact(peer, me))
        assertNull(taoFrozenContact("", me))
        // Final for a contact: the outbox drops it rather than waiting.
        assertTrue(theirs.isPermanent)
    }

    @Test fun theFreezeCheckAnswers() {
        val frozen = TaoFreezeState.fromJson(JSONObject("""{"account_id":"$me","frozen":true,"frozen_at":1793280000000}"""))
        assertTrue(frozen.frozen)
        assertEquals(1_793_280_000_000L, frozen.frozenAt)
        val back = TaoFreezeState.fromJson(JSONObject("""{"account_id":"$me","frozen":false,"frozen_at":null}"""))
        assertFalse(back.frozen)
        assertNull(back.frozenAt)
        assertTrue(taoFrozenSince(1_793_280_000_000L)!!.isNotBlank())
        assertNull(taoFrozenSince(null))
    }

    @Test fun theRosterSaysWhoIsFrozen() {
        fun row(id: String, frozen: Boolean?) = JSONObject().put("account_id", id).put("encryption_public_key", "e").put("signing_public_key", "s")
            .apply { frozen?.let { put("frozen", it) } }
        val contacts = listOf(
            TaoServerClient.remoteContact(row(peer, true)),
            TaoServerClient.remoteContact(row("other", null)),
            TaoServerClient.remoteContact(row("third", false))
        )
        assertTrue(contacts[0].frozen)
        assertFalse(contacts[1].frozen)
        assertEquals(setOf(peer), taoFrozenContacts(contacts))
        assertEquals(emptySet<String>(), taoFrozenContacts(contacts.drop(1)))
    }

    @Test fun aRefusedMessageIsUndeliveredWithoutRetry() {
        val refused = TaoMessage("c1", peer, "Hi", 1, null, true, TAO_STATUS_FROZEN)
        assertTrue(refused.undelivered)
        assertFalse(taoMessageMenuItems(refused, canThread = false, inThread = false, aiGateway = false) { false }.retry)
    }

    @Test fun weListsAFrozenMember() {
        val we = TaoWeState.fromJson(JSONObject("""{"member":true,"members":[
            {"account_id":"$me","encryption_public_key":"e","signing_public_key":"s"},
            {"account_id":"$peer","encryption_public_key":"e","signing_public_key":"s","frozen":true}]}"""))
        assertEquals(listOf(false, true), we.members.map { it.frozen })
    }
}
