package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File
import java.util.Base64

/**
 * docs/protocol.md "Signed orders" with tao-core itself, on the shared vectors (`signed_orders`): which wipe
 * orders and deletion statements a device follows, `chain_extends`, `key_rotated` proven or not; and the
 * orders this device signs pass the checks of its siblings.
 */
class TaoSignedOrdersCoreTest {
    private val vectors = JSONObject(File("../../../Bot/tests/envelope_vectors.json").readText()).getJSONObject("signed_orders")

    private fun cases(name: String) = vectors.getJSONArray(name).let { array -> (0 until array.length()).map { array.getJSONObject(it) } }

    @Test fun wipeOrdersFollowTheVectors() {
        for (case in cases("wipe_orders")) {
            val verdict = TaoSignedOrders.wipeVerdict(TaoWipeSignal("admin", case.getJSONObject("order"), case.getJSONObject("signer")),
                case.getJSONObject("holder").toString())
            assertEquals(case.getString("name"), case.getBoolean("valid"), verdict is TaoOrderVerdict.Follow)
        }
    }

    @Test fun deletionStatementsFollowTheVectors() {
        for (case in cases("deletion_statements")) {
            val follows = TaoSignedOrders.deletionFollows(TaoDeletionSignal(case.getJSONObject("statement"), case.getJSONObject("signer")),
                case.getJSONObject("holder").toString())
            assertEquals(case.getString("name"), case.getBoolean("valid"), follows)
        }
    }

    @Test fun chainsAndKeyRotationsFollowTheVectors() {
        for (case in cases("chain_extends")) {
            assertEquals(case.getString("name"), case.getBoolean("extends"),
                TaoSignedOrders.chainExtends(case.getJSONArray("held").toString(), case.getJSONArray("offered").toString()))
        }
        for (case in cases("key_rotated")) {
            val holder = case.getJSONObject("holder")
            assertEquals(case.getString("name"), case.getBoolean("proven"), TaoSignedOrders.keyRotatedProven(holder.getString("account_id"),
                holder.getString("signing_public_key"), holder.getInt("key_generation"), holder.getJSONArray("held_chain").toString(),
                case.getJSONArray("key_chain")))
        }
        // No chain at all proves nothing.
        assertFalse(TaoSignedOrders.keyRotatedProven("A", "K", 0, "[]", null))
    }

    @Test fun theOrdersThisDeviceSignsPass() {
        fun seed(start: Int) = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32) { ((start + it) % 256).toByte() })
        val alice = TaoIdentity.importRawJson(JSONObject().put("version", "v1").put("signing_private_key", seed(1)).put("encryption_private_key", seed(101)).toString())
        try {
            val own = alice.publicIdentity()
            val body = JSONObject(TaoSignedOrders.wipeOrderBody(alice, own.accountId, "pixel", "account", 1_795_000_000_000L))
            val order = body.getJSONObject("order")
            assertEquals("account", order.getString("ordered_by"))
            assertEquals(own.accountId, order.getString("signer_account_id"))
            val signer = JSONObject().put("account_id", own.accountId).put("signing_public_key", own.signingPublicKey).put("key_chain", JSONArray())
            val sibling = TaoSignedOrders.holderJson(own.accountId, "pixel", own.signingPublicKey, 0, null, null, null)
            assertEquals(TaoOrderVerdict.Follow("account"), TaoSignedOrders.wipeVerdict(TaoWipeSignal("account", order, signer), sibling))
            val other = TaoSignedOrders.holderJson(own.accountId, "phone", own.signingPublicKey, 0, null, null, null)
            assertEquals(TaoOrderVerdict.Unconfirmed("account"), TaoSignedOrders.wipeVerdict(TaoWipeSignal("account", order, signer), other))
            val statement = JSONObject(TaoSignedOrders.statementBodyFor(alice, own.accountId, "account", 1_795_000_000_000L)).getJSONObject("statement")
            assertTrue(TaoSignedOrders.deletionFollows(TaoDeletionSignal(statement, signer), sibling))
        } finally {
            alice.close()
        }
    }
}
