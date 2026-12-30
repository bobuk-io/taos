package team.oranges.tao

import org.junit.Assert.*
import org.junit.Test

class TaoBlobCryptoTest {
    @Test fun cryptoKitCombinedAes256Vector() {
        val bytes = "000000000000000000000000cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919".chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        val descriptor = TaoBlobDescriptor("0".repeat(32), TaoBlobCrypto.encode(ByteArray(32)), TaoBlobCrypto.sha256(bytes), 16)
        assertArrayEquals(ByteArray(16), TaoBlobCrypto.decrypt(descriptor, bytes))
    }
    @Test fun roundTripAndFreshKeys() {
        val plain = "private attachment".toByteArray()
        val (encrypted, key) = TaoBlobCrypto.encrypt(plain)
        val blob = TaoBlobDescriptor("a".repeat(32), key, TaoBlobCrypto.sha256(encrypted), plain.size.toLong())
        assertArrayEquals(plain, TaoBlobCrypto.decrypt(blob, encrypted))
        assertNotEquals(key, TaoBlobCrypto.encrypt(plain).second)
        assertEquals(plain.size + 28, encrypted.size)
        assertThrows(IllegalArgumentException::class.java) { TaoBlobCrypto.decrypt(blob, encrypted.clone().also { it[13] = (it[13].toInt() xor 1).toByte() }) }
        assertThrows(IllegalArgumentException::class.java) { TaoBlobCrypto.decrypt(blob.copy(sizeBytes = plain.size.toLong() + 1), encrypted) }
        assertThrows(Exception::class.java) { TaoBlobCrypto.decrypt(blob.copy(keyB64 = TaoBlobCrypto.encode(ByteArray(32))), encrypted) }
        val tampered = encrypted.clone().also { it[it.lastIndex] = (it.last().toInt() xor 1).toByte() }
        assertThrows(Exception::class.java) { TaoBlobCrypto.decrypt(blob.copy(sha256 = TaoBlobCrypto.sha256(tampered)), tampered) }
    }
    @Test fun invalidDescriptorsNeverReachPathsOrAllocations() {
        val valid = TaoBlobDescriptor("a".repeat(32), TaoBlobCrypto.encode(ByteArray(32)), "b".repeat(64), 1)
        assertThrows(IllegalArgumentException::class.java) { valid.copy(fileId = "../bad").validate() }
        assertThrows(IllegalArgumentException::class.java) { valid.copy(sizeBytes = Long.MAX_VALUE).validate() }
        assertThrows(IllegalArgumentException::class.java) { valid.copy(keyB64 = "bad").validate() }
        val (emptyCipher, emptyKey) = TaoBlobCrypto.encrypt(ByteArray(0))
        assertEquals(28, emptyCipher.size)
        assertArrayEquals(ByteArray(0), TaoBlobCrypto.decrypt(valid.copy(keyB64 = emptyKey, sha256 = TaoBlobCrypto.sha256(emptyCipher), sizeBytes = 0), emptyCipher))
    }
}
