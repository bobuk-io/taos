package team.oranges.tao

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.Base64

/**
 * docs/client.md "Local store encryption", sealed format v1: the shared `local_store` vector
 * (`Bot/tests/envelope_vectors.json`, which Swift and C# check too) seals byte for byte here, a value
 * sealed for one purpose opens as no other, and every seal takes a new nonce.
 */
class TaoLocalStoreCryptoTest {
    private val vectors = JSONObject(File("../../../Bot/tests/envelope_vectors.json").readText()).getJSONObject("local_store")
    private val key = decode(vectors.getString("key"))
    private val sealer = TaoLocalSealer(key)

    private fun decode(value: String) = Base64.getUrlDecoder().decode(value)
    private fun encode(bytes: ByteArray) = Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)

    @Test fun theSharedVectorSealsByteForByte() {
        val cases = vectors.getJSONArray("cases")
        assertTrue(cases.length() >= 3)
        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            val purpose = case.getString("purpose")
            val plaintext = case.getString("plaintext").toByteArray(Charsets.UTF_8)
            val sealed = sealer.seal(purpose, plaintext, decode(case.getString("nonce")))
            assertEquals(purpose, case.getString("sealed"), encode(sealed))
            // The column form of the other clients is the same bytes after the magic; Android keeps those bytes as a BLOB.
            assertEquals(purpose, case.getString("column"), "TSL1." + encode(sealed.copyOfRange(4, sealed.size)))
            assertArrayEquals(plaintext, sealer.open(purpose, decode(case.getString("sealed"))))
        }
    }

    @Test fun aValueSealedForOnePurposeOpensAsNoOther() {
        val case = vectors.getJSONArray("cases").getJSONObject(1)
        val sealed = decode(case.getString("sealed"))
        assertThrows(TaoLocalStoreUnreadable::class.java) { sealer.open("db/messages.attachments_json", sealed) }
        assertThrows(TaoLocalStoreUnreadable::class.java) { sealer.openColumn("outbox", "text", sealed) }
        assertEquals(case.getString("plaintext"), sealer.openColumn("messages", "text", sealed))
    }

    @Test fun anotherKeyOrATouchedByteDoesNotOpen() {
        val sealed = sealer.sealColumn("composers", "text", "draft")
        assertThrows(TaoLocalStoreUnreadable::class.java) { TaoLocalSealer(TaoLocalSealer.randomKey()).openColumn("composers", "text", sealed) }
        for (index in sealed.indices) {
            val touched = sealed.copyOf().also { it[index] = (it[index].toInt() xor 1).toByte() }
            assertThrows("byte $index", TaoLocalStoreUnreadable::class.java) { sealer.openColumn("composers", "text", touched) }
        }
        assertThrows(TaoLocalStoreUnreadable::class.java) { sealer.open("composers/text", "TSL1".toByteArray()) }
        assertThrows(TaoLocalStoreUnreadable::class.java) { sealer.open("x", "plain text, never sealed".toByteArray()) }
    }

    @Test fun everySealTakesANewNonce() {
        val first = sealer.sealColumn("messages", "text", "same text")
        val second = sealer.sealColumn("messages", "text", "same text")
        assertFalse(first.contentEquals(second))
        assertFalse(first.copyOfRange(4, 16).contentEquals(second.copyOfRange(4, 16)))
        assertEquals("same text", sealer.openColumn("messages", "text", first))
        assertEquals("same text", sealer.openColumn("messages", "text", second))
        // The sealed format's overhead: magic, nonce and tag; nothing grows by a third.
        assertEquals("same text".length + 4 + 12 + 16, first.size)
    }

    @Test fun theKeyIs32Bytes() {
        assertThrows(IllegalArgumentException::class.java) { TaoLocalSealer(ByteArray(16)) }
        assertEquals(32, TaoLocalSealer.randomKey().size)
        assertFalse(TaoLocalSealer.randomKey().contentEquals(TaoLocalSealer.randomKey()))
    }
}
