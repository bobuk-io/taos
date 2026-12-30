package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import team.oranges.tao.core.CoreException
import team.oranges.tao.core.TaoIdentity
import team.oranges.tao.core.readTransferPayloadAt
import java.io.File
import java.util.Base64

/**
 * docs/protocol.md "Account Transfer QR" on Android, with tao-core itself: a reissued account's id
 * is believed only through its key chain, from the key the id names to the keys the payload carries. The
 * shared `key_rotation` vectors are the victim; an attacker's own keys under its id are refused.
 */
class TaoTransferCoreTest {
    private val rotation = JSONObject(File("../../../Bot/tests/envelope_vectors.json").readText()).getJSONObject("key_rotation")
    private val victim = rotation.getString("account_id")
    private val now = 1_790_000_000L

    private fun seed(start: Int) = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32) { ((start + it) % 256).toByte() })

    private fun payload(signing: String, encryption: String, generation: Int, chain: JSONArray?): String {
        val account = JSONObject().put("version", "v1").put("signing_private_key", signing).put("encryption_private_key", encryption)
        if (generation > 0) account.put("account_id", victim).put("key_generation", generation)
        val transfer = JSONObject().put("version", "v1").put("kind", "tao-account-transfer").put("created_at", now)
            .put("device_id", "d").put("label", "L").put("account_id", victim).put("server_url", "https://evil.example.net")
            .put("account", account)
        chain?.let { transfer.put("key_chain", it) }
        return "taos://transfer-account?payload=" + Base64.getUrlEncoder().withoutPadding().encodeToString(transfer.toString().toByteArray())
    }

    private fun refused(link: String): String {
        try {
            readTransferPayloadAt(link, now.toULong())
        } catch (error: CoreException.Operation) {
            return error.v1
        }
        fail("a transfer with someone else's keys under ${victim.take(6)} was read")
        error("unreachable")
    }

    private fun keys(name: String) = rotation.getJSONObject("keys").getJSONObject(name)
    private val firstRecord get() = JSONArray().put(rotation.getJSONArray("key_chain").getJSONObject(0))

    @Test fun anAttackersKeysUnderTheVictimsIdAreRefused() {
        val (signing, encryption) = seed(7) to seed(107)
        // No chain: from an older TaoS, said as the missing server is.
        val noChain = refused(payload(signing, encryption, 1, null))
        assertTrue(noChain, noChain.startsWith(TAO_CORE_TRANSFER_NO_KEY_CHAIN))
        assertTrue(taoTransferNoServer(CoreException.Operation(noChain)))
        // The victim's own chain does not end at the attacker's keys.
        assertEquals("invalid transfer payload", refused(payload(signing, encryption, 1, firstRecord)))
        // A generation the chain does not have, even with the right keys.
        val gen1 = keys("gen1")
        refused(payload(gen1.getString("signing_private_key"), gen1.getString("encryption_private_key"), 2, firstRecord))
    }

    @Test fun theChainThatHoldsMovesTheAccountAndSaysItsKey() {
        val gen1 = keys("gen1")
        val link = payload(gen1.getString("signing_private_key"), gen1.getString("encryption_private_key"), 1, firstRecord)
        val info = readTransferPayloadAt(link, now.toULong())
        assertEquals(victim, info.accountId)
        assertEquals(gen1.getString("signing_public_key"), info.signingPublicKey)
        val moved = TaoIdentity.importTransferQrAt(link, now.toULong())
        assertEquals(victim, moved.publicIdentity().accountId)
        assertEquals(1u, moved.keyGeneration())
        // And the moved account's own link carries the chain again; without it there is no link.
        val again = moved.transferLinkAt("d2", "L2", "https://chat.example.org", firstRecord.toString(), now.toULong())
        assertEquals(victim, readTransferPayloadAt(again, now.toULong()).accountId)
        try {
            moved.transferLinkAt("d2", "L2", "https://chat.example.org", "", now.toULong())
            fail("a reissued account's link was made without its chain")
        } catch (_: CoreException.Operation) {
        }
    }
}
