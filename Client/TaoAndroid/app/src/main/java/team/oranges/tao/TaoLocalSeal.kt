package team.oranges.tao

import java.security.SecureRandom
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** A sealed value that does not open under this install's store key: the store rebuilds (docs/client.md "Local store encryption"). */
internal class TaoLocalStoreUnreadable(message: String, cause: Throwable? = null) : IllegalStateException(message, cause)

/**
 * Sealed format v1 (docs/client.md "Local store encryption"): `"TSL1"` ‖ a 12-byte random nonce ‖
 * the AES-256-GCM ciphertext ‖ the 16-byte tag, with AAD `taos-local:v1:<purpose>` — so a value
 * sealed for one purpose does not open as another. Android keeps a sealed database column as
 * these bytes, a BLOB: the text form (`TSL1.` + base64url) would grow a row by a third, and a row
 * with inline photos past SQLite's 2 MB cursor window no longer reads. Every seal takes a new nonce.
 */
internal class TaoLocalSealer(key: ByteArray) {
    private val secret: SecretKeySpec

    init {
        require(key.size == KEY_SIZE) { "The store key is $KEY_SIZE bytes." }
        secret = SecretKeySpec(key, "AES")
    }

    fun seal(purpose: String, plaintext: ByteArray, nonce: ByteArray = randomNonce()): ByteArray {
        require(nonce.size == NONCE_SIZE)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, secret, GCMParameterSpec(TAG_BITS, nonce))
        cipher.updateAAD(aad(purpose))
        return MAGIC + nonce + cipher.doFinal(plaintext)
    }

    fun open(purpose: String, sealed: ByteArray): ByteArray {
        if (sealed.size < MAGIC.size + NONCE_SIZE + TAG_BITS / 8 || !sealed.copyOfRange(0, MAGIC.size).contentEquals(MAGIC)) {
            throw TaoLocalStoreUnreadable("Not a sealed value: $purpose")
        }
        val nonce = sealed.copyOfRange(MAGIC.size, MAGIC.size + NONCE_SIZE)
        return try {
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, secret, GCMParameterSpec(TAG_BITS, nonce))
            cipher.updateAAD(aad(purpose))
            cipher.doFinal(sealed, MAGIC.size + NONCE_SIZE, sealed.size - MAGIC.size - NONCE_SIZE)
        } catch (error: AEADBadTagException) {
            throw TaoLocalStoreUnreadable("A sealed value does not open: $purpose", error)
        }
    }

    /** A database column's text, sealed for `db/<table>.<column>`: the sealed bytes themselves, kept as a BLOB. */
    fun sealColumn(table: String, column: String, text: String): ByteArray =
        seal(columnPurpose(table, column), text.toByteArray(Charsets.UTF_8))

    fun openColumn(table: String, column: String, sealed: ByteArray): String =
        String(open(columnPurpose(table, column), sealed), Charsets.UTF_8)

    companion object {
        const val KEY_SIZE = 32
        const val NONCE_SIZE = 12
        private const val TAG_BITS = 128
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        /** A file that holds one sealed value. */
        const val FILE_EXTENSION = "tsl"
        val MAGIC = "TSL1".toByteArray(Charsets.US_ASCII)
        private val random = SecureRandom()

        fun aad(purpose: String): ByteArray = "taos-local:v1:$purpose".toByteArray(Charsets.UTF_8)
        fun columnPurpose(table: String, column: String) = "db/$table.$column"
        fun randomNonce(): ByteArray = ByteArray(NONCE_SIZE).also(random::nextBytes)
        fun randomKey(): ByteArray = ByteArray(KEY_SIZE).also(random::nextBytes)
    }
}
