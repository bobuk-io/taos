package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * docs/client.md "Signed orders" on Android, without tao-core: what the broker's answers and the wipe push
 * carry, the holder a check runs against, what a verdict does with the check's answer, the kept flag, the
 * admin's list of unsigned orders and the bodies this device sends. The checks themselves run on the
 * shared vectors in [TaoSignedOrdersCoreTest].
 */
class TaoSignedOrdersTest {
    private val order = JSONObject("""{"account_id":"A","device_id":"phone","ordered_by":"account","signer_account_id":"A","ordered_at":5,"signature":"sig"}""")
    private val signer = JSONObject("""{"account_id":"A","signing_public_key":"K","key_chain":[]}""")

    @Test fun aWipeRefusalCarriesTheOrderAndItsSigner() {
        val error = taoServerErrorOf(403, JSONObject().put("error", "device_wiped").put("by", "admin").put("order", order).put("signer", signer).toString())
        val signal = taoWipeSignal(error)!!
        assertEquals("admin", signal.by)
        assertEquals("phone", signal.order!!.getString("device_id"))
        assertEquals("K", signal.signer!!.getString("signing_public_key"))
        // An unsigned one, from a broker before signed orders or before the admin signed.
        val bare = taoWipeSignal(taoServerErrorOf(403, """{"error":"device_wiped","by":"account"}"""))!!
        assertEquals(TaoWipeSignal("account"), bare)
        assertNull(taoWipeSignal(taoServerErrorOf(403, """{"error":"blocked"}""")))
        assertEquals("admin", taoDeviceWiped(error))
    }

    @Test fun aDeletedAccountCarriesItsStatement() {
        val statement = JSONObject("""{"account_id":"A","deleted_by":"admin","signer_account_id":"B","issued_at":5,"signature":"s"}""")
        val signal = taoDeletionSignal(taoServerErrorOf(410, JSONObject().put("error", "account deleted").put("statement", statement).put("signer", signer).toString()))!!
        assertEquals("admin", signal.statement!!.getString("deleted_by"))
        assertEquals(TaoDeletionSignal(), taoDeletionSignal(taoServerErrorOf(410, """{"error":"account deleted"}""")))
        assertNull(taoDeletionSignal(taoServerErrorOf(404, """{"error":"account not found"}""")))
    }

    @Test fun keyRotatedCarriesTheChain() {
        val error = taoServerErrorOf(401, """{"error":"key_rotated","key_generation":1,"key_chain":[{"generation":1}]}""")
        assertEquals(1, error.keyChain!!.length())
        assertNull(taoServerErrorOf(401, """{"error":"key_rotated","key_generation":1}""").keyChain)
    }

    @Test fun theWipePushCarriesTheOrderAsAString() {
        val push = TaoWipePush.from(mapOf("kind" to "wipe", "device_id" to "phone", "by" to "account",
            "order" to order.toString(), "signing_public_key" to "K"))!!
        assertEquals(TaoWipePush("phone", "account"), push.copy(order = null, signingPublicKey = null))
        val signal = push.signal()
        assertEquals("A", signal.order!!.getString("account_id"))
        // The push has room for the key only: the signer's chain is empty.
        assertEquals("A", signal.signer!!.getString("account_id"))
        assertEquals("K", signal.signer!!.getString("signing_public_key"))
        assertEquals(0, signal.signer!!.getJSONArray("key_chain").length())
        assertEquals(TaoWipeSignal("admin"), TaoWipePush.from(mapOf("kind" to "wipe", "device_id" to "phone", "order" to "not json"))!!.signal())
    }

    @Test fun theHeldChainIsTheOwnChainUpToTheGeneration() {
        val chain = JSONArray().put(JSONObject().put("generation", 1).put("signing_public_key", "K1"))
            .put(JSONObject().put("generation", 2).put("signing_public_key", "K2"))
        assertEquals("[]", TaoSignedOrders.ownHeldChain(chain.toString(), 0, "K0"))
        assertEquals(1, JSONArray(TaoSignedOrders.ownHeldChain(chain.toString(), 1, "K1")).length())
        assertEquals(2, JSONArray(TaoSignedOrders.ownHeldChain(chain.toString(), 2, "K2")).length())
        // A chain that does not pass through the key this device holds, or is too short, is not held.
        assertEquals("[]", TaoSignedOrders.ownHeldChain(chain.toString(), 1, "K9"))
        assertEquals("[]", TaoSignedOrders.ownHeldChain(chain.toString(), 3, "K3"))
        assertEquals("[]", TaoSignedOrders.ownHeldChain(null, 1, "K1"))
        val holder = JSONObject(TaoSignedOrders.holderJson("A", "phone", "K1", 1, chain.toString(), "B", null))
        assertEquals("phone", holder.getString("device_id"))
        assertEquals(1, holder.getInt("key_generation"))
        assertEquals("B", holder.getString("pinned_admin"))
        assertEquals(0, holder.getJSONArray("admin_held_chain").length())
        assertTrue(JSONObject(TaoSignedOrders.holderJson("A", "phone", "K", 0, null, null, null)).isNull("pinned_admin"))
    }

    @Test fun aVerdictFollowsOnlyACheckedOrder() {
        val passes = TaoOrderCheck { _, _, _ -> null }
        val fails = TaoOrderCheck { _, _, _ -> "the order's signature does not verify" }
        val signed = TaoWipeSignal("admin", order, signer)
        // The marker's `by` is the order's own, whatever the broker said beside it.
        assertEquals(TaoOrderVerdict.Follow("account"), TaoSignedOrders.wipeVerdict(signed, "{}", passes))
        assertEquals(TaoOrderVerdict.Unconfirmed("admin"), TaoSignedOrders.wipeVerdict(signed, "{}", fails))
        var asked = false
        assertEquals(TaoOrderVerdict.Unconfirmed("account"),
            TaoSignedOrders.wipeVerdict(TaoWipeSignal("account"), "{}") { _, _, _ -> asked = true; null })
        assertFalse(asked)
        assertTrue(TaoSignedOrders.deletionFollows(TaoDeletionSignal(JSONObject(), signer), "{}", passes))
        assertFalse(TaoSignedOrders.deletionFollows(TaoDeletionSignal(JSONObject(), signer), "{}", fails))
        assertFalse(TaoSignedOrders.deletionFollows(TaoDeletionSignal(), "{}", passes))
    }

    @Test fun theUnconfirmedFlagKeepsItsKind() {
        val wipe = TaoKeysLeftOutNotice(7L, kind = TaoNoticeKind.UNCONFIRMED_WIPE, by = "admin")
        assertEquals(wipe, TaoKeysLeftOutNotice.decode(wipe.encode()))
        val deletion = TaoKeysLeftOutNotice(8L, kind = TaoNoticeKind.UNCONFIRMED_DELETION)
        assertEquals(deletion, TaoKeysLeftOutNotice.decode(deletion.encode()))
        // Keep and "It wasn't me" live for this launch only.
        assertEquals(wipe, TaoKeysLeftOutNotice.decode(wipe.copy(kept = true, notMe = true).encode()))
        assertNull(TaoKeysLeftOutNotice.decode("not json"))
        assertTrue(wipe.unconfirmed)
        assertFalse(TaoKeysLeftOutNotice(1L).unconfirmed)
        assertTrue(TaoKeysLeftOutNotice(1L).covers)
        assertFalse(wipe.copy(kept = true).covers)
    }

    @Test fun theAdminsUnsignedOrders() {
        val list = TaoUnsignedOrders.fromJson(JSONObject("""
            {"unsigned":[{"account_id":"P","display_name":"Petya","device_id":"pp","label":"Petya's Pixel","ordered_at":11},
                         {"account_id":"","device_id":"x","ordered_at":1}],
             "unsigned_deletions":[{"account_id":"Q","display_name":null,"deleted_at":12}]}
        """.trimIndent()))
        assertEquals(listOf(TaoUnsignedWipe("P", "Petya", "pp", "Petya's Pixel", 11)), list.wipes)
        assertEquals(listOf(TaoUnsignedDeletion("Q", null, 12)), list.deletions)
        assertEquals("wipe:P/pp/11", list.wipes[0].key)
        assertEquals(TaoUnsignedOrders(emptyList(), emptyList()), TaoUnsignedOrders.fromJson(JSONObject("{}")))
    }

    @Test fun theBodiesThisDeviceSends() {
        assertEquals("phone", JSONObject(TaoSignedOrders.orderBody(order.toString())).getJSONObject("order").getString("device_id"))
        assertEquals("A", JSONObject(TaoSignedOrders.statementBody("""{"account_id":"A"}""")).getJSONObject("statement").getString("account_id"))
    }
}
