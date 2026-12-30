package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** One part of a file that went in parts (docs/protocol.md "Big files in parts"): an ordinary encrypted file; `sizeBytes` counts its ciphertext. */
internal data class TaoBlobPart(val fileId: String, val sha256: String, val sizeBytes: Long) {
    val isValid: Boolean get() = fileId.matches(FILE_ID) && sha256.matches(SHA256) && sizeBytes in 28L..TaoBlobCrypto.MAX_ENCRYPTED_BYTES.toLong()
    fun toJson(): JSONObject = JSONObject().put("file_id", fileId).put("sha256", sha256).put("size_bytes", sizeBytes)
    companion object {
        internal val FILE_ID = Regex("[0-9a-f]{32}")
        internal val SHA256 = Regex("[0-9a-f]{64}")
    }
}

/**
 * The `blob` of an attachment. A file whose ciphertext fits one upload is one encrypted file; a bigger
 * one has `parts`, each an encrypted file under this one key with its own nonce, and then `fileId` and
 * `sha256` repeat the first part's — for a client from before parts, and as the file's name in local
 * bookkeeping. `sizeBytes` is the whole plaintext either way (docs/protocol.md "Big files in parts").
 */
internal data class TaoBlobDescriptor(val fileId: String, val keyB64: String, val sha256: String, val sizeBytes: Long,
                                      val parts: List<TaoBlobPart>? = null) {
    fun validate() {
        require(fileId.matches(TaoBlobPart.FILE_ID)) { "Invalid file id" }
        require(sha256.matches(TaoBlobPart.SHA256)) { "Invalid encrypted digest" }
        require(keyB64.matches(Regex("[A-Za-z0-9_-]{43}")) && TaoBlobCrypto.decode(keyB64).size == 32) { "Invalid file key" }
        if (parts == null) {
            require(sizeBytes in 0..TaoBlobCrypto.PART_PLAINTEXT_BYTES.toLong()) { "Invalid file size" }
            return
        }
        // The sender names the count: at most MAX_PARTS (docs/protocol.md "Big files in parts").
        require(parts.size in 1..TaoBlobCrypto.MAX_PARTS) { "Invalid file parts" }
        require(parts.all { it.isValid } && parts.map { it.fileId }.toSet().size == parts.size) { "Invalid file parts" }
        require(parts[0].fileId == fileId && parts[0].sha256 == sha256) { "Invalid file parts" }
        require(sizeBytes >= 0 && parts.sumOf { it.sizeBytes - 28 } == sizeBytes) { "Invalid file size" }
    }

    /** Every encrypted file this descriptor stands for: its parts in order, or its one file. */
    val fileIds: List<String> get() = parts?.map { it.fileId } ?: listOf(fileId)

    /** All its ciphertext on the broker, parts together. */
    val ciphertextBytes: Long get() = parts?.sumOf { it.sizeBytes } ?: (sizeBytes + 28)

    /** Each part as the one-file descriptor it is (the file's key, the part's id, digest and plaintext length); a file not in parts is its own only part. */
    fun partDescriptors(): List<TaoBlobDescriptor> =
        parts?.map { TaoBlobDescriptor(it.fileId, keyB64, it.sha256, it.sizeBytes - 28) } ?: listOf(this)

    fun toJson(): JSONObject = JSONObject().put("file_id", fileId).put("key_b64", keyB64).put("sha256", sha256).put("size_bytes", sizeBytes)
        .apply { parts?.let { put("parts", JSONArray().apply { it.forEach { part -> put(part.toJson()) } }) } }

    companion object {
        /** A `blob` as it comes: with `parts`, they decide — the first one's id and digest whatever the top says. */
        fun fromJson(json: JSONObject): TaoBlobDescriptor {
            val array = json.optJSONArray("parts")
                ?: return TaoBlobDescriptor(json.getString("file_id"), json.getString("key_b64"), json.getString("sha256"), json.getLong("size_bytes"))
            // Refused before a list of the sender's length is built.
            require(array.length() <= TaoBlobCrypto.MAX_PARTS) { "Invalid file parts" }
            val parts = (0 until array.length()).map { index ->
                array.getJSONObject(index).let { TaoBlobPart(it.getString("file_id"), it.getString("sha256"), it.getLong("size_bytes")) }
            }
            require(parts.isNotEmpty()) { "Invalid file parts" }
            return TaoBlobDescriptor(parts[0].fileId, json.getString("key_b64"), parts[0].sha256, json.getLong("size_bytes"), parts)
        }
    }
}

/**
 * A file in parts joined in memory as its parts arrive. The room grows with the bytes that came, never
 * with the size a descriptor claims: a sender's `size_bytes` alone allocates nothing. A buffer
 * that is outgrown is wiped.
 */
internal class TaoPartsJoiner(private val total: Long) {
    init { require(total in 0..(Int.MAX_VALUE - 8).toLong()) { "File too large to open in memory" } }
    private var buffer = ByteArray(0)
    var size = 0
        private set

    fun append(part: ByteArray) {
        val needed = size.toLong() + part.size
        check(needed <= total) { "File plaintext size mismatch" }
        if (needed > buffer.size) {
            val grown = buffer.copyOf(minOf(total, maxOf(needed, buffer.size * 2L)).toInt())
            buffer.fill(0)
            buffer = grown
        }
        part.copyInto(buffer, size)
        size = needed.toInt()
    }

    /** The whole file, once every byte of it is here. */
    fun result(): ByteArray {
        check(size.toLong() == total) { "File plaintext size mismatch" }
        if (buffer.size == size) return buffer
        return buffer.copyOf(size).also { buffer.fill(0) }
    }

    /** Wipes what came, for a join that failed. */
    fun discard() { buffer.fill(0); size = 0 }
}

/** CryptoKit combined format: nonce12 + ciphertext + tag16. Keys stay in E2E payloads. */
internal object TaoBlobCrypto {
    const val MAX_ENCRYPTED_BYTES = 64 * 1024 * 1024
    /** The plaintext of one encrypted file at most, and of every part of a bigger one but the last. */
    const val PART_PLAINTEXT_BYTES = MAX_ENCRYPTED_BYTES - 28
    /**
     * The most parts a file may have (docs/protocol.md "Big files in parts"): deleting a message lists at
     * most 500 file ids, and a reader never takes a count a sender picked without a bound.
     */
    const val MAX_PARTS = 500
    /** The largest file there is: [MAX_PARTS] full parts, about 31.25 GiB. */
    const val MAX_FILE_BYTES = MAX_PARTS.toLong() * PART_PLAINTEXT_BYTES
    fun encode(bytes: ByteArray): String = Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
    fun decode(value: String): ByteArray = Base64.getUrlDecoder().decode(value)
    /** What [decode] would return, counted without decoding. */
    fun decodedSize(value: String): Long = value.trimEnd('=').length * 3L / 4
    fun sha256(bytes: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
    fun encrypt(plaintext: ByteArray): Pair<ByteArray, String> {
        require(plaintext.size in 0..PART_PLAINTEXT_BYTES)
        val key = newKey()
        try { return seal(plaintext, 0, plaintext.size, key) to encode(key) } finally { key.fill(0) }
    }
    fun newKey(): ByteArray = ByteArray(32).also(SecureRandom()::nextBytes)
    /** `length` bytes of `plaintext` from `offset` as one encrypted file under `key` with a fresh nonce: a whole small file, or one part of a big one. */
    fun seal(plaintext: ByteArray, offset: Int, length: Int, key: ByteArray): ByteArray {
        require(length in 0..PART_PLAINTEXT_BYTES && offset >= 0 && offset + length <= plaintext.size)
        val nonce = ByteArray(12).also(SecureRandom()::nextBytes)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce))
        // Sealed straight after the nonce: a large file is not copied once more to join them.
        val combined = nonce.copyOf(12 + length + 16)
        check(cipher.doFinal(plaintext, offset, length, combined, 12) == length + 16)
        return combined
    }
    /** Opens one encrypted file — a whole one, or one of [TaoBlobDescriptor.partDescriptors]. */
    fun decrypt(blob: TaoBlobDescriptor, combined: ByteArray): ByteArray {
        blob.validate()
        require(blob.parts == null) { "A file in parts is opened part by part" }
        require(combined.size.toLong() == blob.sizeBytes + 28 && combined.size <= MAX_ENCRYPTED_BYTES) { "Encrypted file size mismatch" }
        require(sha256(combined) == blob.sha256) { "Encrypted file digest mismatch" }
        val key = decode(blob.keyB64)
        try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, combined.copyOfRange(0, 12)))
            return cipher.doFinal(combined, 12, combined.size - 12).also { require(it.size.toLong() == blob.sizeBytes) }
        } finally { key.fill(0) }
    }
}
