package team.oranges.tao

import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL

class TaoResponseTransportTest {
    private class CountedStream(private val length: Int) : InputStream() {
        var count = 0
        override fun read(): Int { if (count == length) return -1; count++; return 'x'.code }
        override fun read(bytes: ByteArray, offset: Int, size: Int): Int {
            if (count == length) return -1
            val n = minOf(size, length - count)
            java.util.Arrays.fill(bytes, offset, offset + n, 'x'.code.toByte()); count += n; return n
        }
    }
    private class Connection(private val status: Int, val source: CountedStream, private val type: String) : HttpURLConnection(URL("https://broker.invalid")) {
        override fun connect() { }
        override fun disconnect() { }
        override fun usingProxy() = false
        override fun getResponseCode() = status
        override fun getContentType() = type
        override fun getHeaderField(name: String?) = if (name.equals("Transfer-Encoding", true)) "chunked" else null
        override fun getInputStream(): InputStream = source
        override fun getErrorStream(): InputStream = source
        override fun getOutputStream() = ByteArrayOutputStream()
    }
    @Test fun signedFileRequestsBoundActualChunkedReceiptErrorsAndRefusedRedirectStreams() = runBlocking {
        val identity = TaoIdentity.importRawJson("""{"version":"v1","signing_private_key":"IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE","encryption_private_key":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"}""")
        val blob = TaoBlobDescriptor("a".repeat(32), TaoBlobCrypto.encode(ByteArray(32)), "b".repeat(64), 0)
        try {
            for (status in listOf(200, 500, 302, 307, 308)) {
                val stream = CountedStream(256 * 1024)
                val connection = Connection(status, stream, "application/json")
                var calls = 0
                val client = TaoServerClient("https://broker.invalid", identity, "bounded-test", openConnection = { calls++; connection })
                try { client.uploadFile(identity.publicIdentity().accountId, ByteArray(0)); fail("Expected oversized receipt/error") }
                catch (_: IllegalStateException) {
                    assertEquals(65537, stream.count); assertEquals(1, calls); assertFalse(connection.instanceFollowRedirects)
                }
            }
            for (status in listOf(404, 302, 308)) {
                val stream = CountedStream(256 * 1024)
                val client = TaoServerClient("https://broker.invalid", identity, "bounded-test", openConnection = { Connection(status, stream, "application/json") })
                try { client.fetchFile(blob); fail("Expected oversized GET error") }
                catch (_: IllegalStateException) { assertEquals(65537, stream.count) }
            }
            val binary = CountedStream(80 * 1024)
            val client = TaoServerClient("https://broker.invalid", identity, "bounded-test", openConnection = { Connection(200, binary, "application/octet-stream") })
            assertEquals(80 * 1024, client.fetchFile(blob.copy(sizeBytes = 80L * 1024 - 28)).size)
            assertEquals(80 * 1024, binary.count) // Binary success must not inherit the 64KiB receipt cap.
            val oversized = CountedStream(256 * 1024)
            val bad = TaoServerClient("https://broker.invalid", identity, "bounded-test", openConnection = { Connection(200, oversized, "application/octet-stream") })
            try { bad.fetchFile(blob); fail("Expected descriptor-length overflow") }
            catch (_: IllegalStateException) { assertEquals(29, oversized.count) }
        } finally { identity.close() }
    }
}
