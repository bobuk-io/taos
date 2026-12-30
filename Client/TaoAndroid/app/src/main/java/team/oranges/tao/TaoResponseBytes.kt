package team.oranges.tao

import java.io.InputStream

internal object TaoResponseBytes {
    const val SMALL_RESPONSE_LIMIT = 64 * 1024
    fun read(stream: InputStream, limit: Int): ByteArray {
        require(limit in 0..TaoBlobCrypto.MAX_ENCRYPTED_BYTES)
        val buffer = ByteArray(limit + 1)
        var count = 0
        while (count < buffer.size) {
            val read = stream.read(buffer, count, buffer.size - count)
            if (read < 0) break
            count += read
        }
        check(count <= limit) { "Tao response exceeds $limit bytes" }
        return buffer.copyOf(count)
    }
}
