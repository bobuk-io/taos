package team.oranges.tao

import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.ConnectException
import java.net.HttpURLConnection
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.URL
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Raw uploads, resumed downloads and idle timeouts (docs/client.md "File transfer"). */
class TaoFileTransferTest {
    private val anna = "anna-account"
    private val file = ByteArray(100) { (it * 7 + 3).toByte() }

    /** One response of the broker: its body is cut with a reset after `breakAfter` bytes, or never reached when `refused`. */
    private class Response(val status: Int, val body: ByteArray = ByteArray(0), val contentRange: String? = null, val breakAfter: Int? = null,
                           val type: String = "application/octet-stream", val refused: Boolean = false)

    /** A connection that answers with `response`, a few bytes per read as a network does. */
    private class Connection(private val response: Response) : HttpURLConnection(URL("https://broker.invalid/v1/files/x")) {
        var disconnected = false
        override fun connect() { if (response.refused) throw ConnectException("Connection refused") }
        override fun disconnect() { disconnected = true }
        override fun usingProxy() = false
        override fun getResponseCode(): Int { connect(); return response.status }
        override fun getContentType() = response.type
        override fun getHeaderField(name: String?) = if (name.equals("Content-Range", ignoreCase = true)) response.contentRange else null
        override fun getErrorStream(): InputStream = ByteArrayInputStream(response.body)
        override fun getInputStream(): InputStream = object : InputStream() {
            var position = 0
            override fun read(): Int { val one = ByteArray(1); return if (read(one, 0, 1) < 0) -1 else one[0].toInt() and 0xff }
            override fun read(bytes: ByteArray, offset: Int, length: Int): Int {
                val end = minOf(response.body.size, response.breakAfter ?: Int.MAX_VALUE)
                if (position == end && response.breakAfter != null) throw SocketException("Connection reset")
                if (position == end) return -1
                val count = minOf(length, 7, end - position)
                response.body.copyInto(bytes, offset, position, position + count)
                position += count
                return count
            }
        }
    }

    private class Download(val result: Result<ByteArray>, val ranges: List<String?>, val progress: List<Long>)

    /** A download of [file] that gets `responses`, one per request, in order. */
    private fun download(vararg responses: Response): Download {
        val connections = mutableListOf<Connection>()
        val progress = mutableListOf<Long>()
        val result = runCatching {
            runBlocking {
                taoReceiveFile(file.size, { received, total -> assertEquals(file.size.toLong(), total); progress += received }, retryDelayMs = 0) {
                    Connection(responses[connections.size]).also { connections += it }
                }
            }
        }
        assertTrue("Every request's connection is let go", connections.all { it.disconnected })
        return Download(result, connections.map { it.getRequestProperty("Range") }, progress)
    }

    @Test fun aFileGoesUpRawOnlyWhereTheBrokerTakesIt() {
        assertNull(taoFileUploadMode(emptySet(), anna))
        assertNull(taoFileUploadMode(setOf("raw-file-upload"), anna))
        assertEquals(TaoFileUploadMode.JSON, taoFileUploadMode(setOf("encrypted-files"), anna))
        assertEquals(TaoFileUploadMode.RAW, taoFileUploadMode(setOf("encrypted-files", "raw-file-upload"), anna))
        // A We file needs `we-files`, raw or not.
        assertNull(taoFileUploadMode(setOf("encrypted-files", "raw-file-upload"), TaoWe.CHAT_ID))
        assertEquals(TaoFileUploadMode.JSON, taoFileUploadMode(setOf("we-files"), TaoWe.CHAT_ID))
        assertEquals(TaoFileUploadMode.RAW, taoFileUploadMode(setOf("encrypted-files", "we-files", "raw-file-upload"), TaoWe.CHAT_ID))
    }

    @Test fun aRawUploadIsTheCiphertextItselfAtItsRecipientsPath() {
        val ciphertext = ByteArray(1000) { (it * 31).toByte() }
        val raw = taoFileUploadRequest(anna, ciphertext, TaoFileUploadMode.RAW)
        assertEquals("/v1/files/raw/anna-account", raw.path)
        assertEquals("application/octet-stream", raw.contentType)
        assertSame("The body is the very array, not a copy of 64 MiB", ciphertext, raw.body)
        assertEquals("/v1/files/raw/we", taoFileUploadRequest(TaoWe.CHAT_ID, ciphertext, TaoFileUploadMode.RAW).path)
        assertEquals("/v1/files/raw/a%2Fb", taoFileUploadRequest("a/b", ciphertext, TaoFileUploadMode.RAW).path)

        val json = taoFileUploadRequest(anna, ciphertext, TaoFileUploadMode.JSON)
        assertEquals("/v1/files", json.path)
        assertEquals("application/json", json.contentType)
        assertArrayEquals(taoFileUploadBody(anna, ciphertext), json.body)
        assertEquals("we", JSONObject(taoFileUploadRequest(TaoWe.CHAT_ID, ciphertext, TaoFileUploadMode.JSON).body.toString(Charsets.UTF_8)).getString("chat_id"))
    }

    @Test fun aResponseCountsOnlyFromWhereTheDownloadStopped() {
        assertEquals("bytes=40-", taoResumeRange(40))
        assertEquals(0, taoFileResponseStart(0, 100, 200, null))
        // A broker that ignores the range sends the whole file: it starts over.
        assertEquals(0, taoFileResponseStart(40, 100, 200, null))
        assertEquals(40, taoFileResponseStart(40, 100, 206, "bytes 40-99/100"))
        assertEquals(40, taoFileResponseStart(40, 100, 206, " Bytes 40-99/100 "))
        for (range in listOf(null, "", "bytes 41-99/100", "bytes 0-99/100", "bytes 40-98/100", "bytes 40-99/101", "bytes 40-99/*",
                             "bytes */100", "items 40-99/100", "bytes 40-99/100, 0-9/100", "bytes -40-99/100")) {
            assertNull(range, taoFileResponseStart(40, 100, 206, range))
        }
        for (status in listOf(201, 204, 302, 404, 416, 500)) assertNull(taoFileResponseStart(40, 100, status, "bytes 40-99/100"))
    }

    @Test fun aBrokenDownloadResumesFromTheBytesItHas() {
        val download = download(Response(200, file, breakAfter = 40), Response(206, file.copyOfRange(40, 100), "bytes 40-99/100"))
        assertArrayEquals(file, download.result.getOrThrow())
        assertEquals(listOf(null, "bytes=40-"), download.ranges)
        // Progress goes on from the resumed offset; it never goes back.
        assertTrue(40L in download.progress)
        assertEquals(download.progress.sorted(), download.progress)
        assertEquals(100L, download.progress.last())
    }

    @Test fun aBodyThatEndsShortOrAConnectionThatFailsIsAskedForAgain() {
        val short = download(Response(200, file.copyOf(40)), Response(206, file.copyOfRange(40, 100), "bytes 40-99/100"))
        assertArrayEquals(file, short.result.getOrThrow())
        assertEquals(listOf(null, "bytes=40-"), short.ranges)
        // Nothing arrived, so nothing is resumed: the file is asked for whole again.
        val refused = download(Response(0, refused = true), Response(200, file))
        assertArrayEquals(file, refused.result.getOrThrow())
        assertEquals(listOf<String?>(null, null), refused.ranges)
    }

    @Test fun aBrokerThatIgnoresTheRangeStartsTheFileOver() {
        val download = download(Response(200, file, breakAfter = 40), Response(200, file))
        assertArrayEquals(file, download.result.getOrThrow())
        assertEquals(listOf(null, "bytes=40-"), download.ranges)
        assertNotEquals(download.progress.sorted(), download.progress)
        assertEquals(100L, download.progress.last())
    }

    @Test fun aResumeFromAnotherPlaceOrARefusedOneFailsTheDownload() {
        val elsewhere = download(Response(200, file, breakAfter = 40), Response(206, file, "bytes 0-99/100"))
        assertTrue(elsewhere.result.exceptionOrNull() is IllegalStateException)
        assertEquals(2, elsewhere.ranges.size)
        val refused = download(Response(200, file, breakAfter = 40), Response(416, contentRange = "bytes */100"))
        assertEquals(416, (refused.result.exceptionOrNull() as TaoServerException).status)
        assertEquals(2, refused.ranges.size)
    }

    @Test fun aDownloadGivesUpAfterThreeRetries() {
        val download = download(Response(200, file, breakAfter = 10),
            Response(206, file.copyOfRange(10, 100), "bytes 10-99/100", breakAfter = 10),
            Response(206, file.copyOfRange(20, 100), "bytes 20-99/100", breakAfter = 10),
            Response(206, file.copyOfRange(30, 100), "bytes 30-99/100", breakAfter = 10))
        assertTrue(download.result.exceptionOrNull() is IOException)
        assertEquals(listOf(null, "bytes=10-", "bytes=20-", "bytes=30-"), download.ranges)
        assertEquals(1 + TAO_FILE_RETRIES, download.ranges.size)
    }

    @Test fun aFileLongerThanItsDescriptorOrOfAnotherTypeFailsWithoutARetry() {
        val longer = download(Response(200, file + byteArrayOf(1)))
        assertTrue(longer.result.exceptionOrNull() is IllegalStateException)
        assertEquals(1, longer.ranges.size)
        val json = download(Response(200, file, type = "application/json"))
        assertTrue(json.result.exceptionOrNull() is IllegalStateException)
        assertEquals(1, json.ranges.size)
    }

    @Test fun aResponseThatBreaksAfterItsLastByteStillDeliversTheFile() {
        val download = download(Response(200, file, breakAfter = file.size))
        assertArrayEquals(file, download.result.getOrThrow())
        assertEquals(1, download.ranges.size)
    }

    /** A connection whose body goes to `output`; `cut` opens when it is disconnected. */
    private class UploadConnection(private val output: OutputStream, private val cut: CountDownLatch) : HttpURLConnection(URL("https://broker.invalid/v1/files/raw/x")) {
        override fun connect() { }
        override fun disconnect() { cut.countDown() }
        override fun usingProxy() = false
        override fun getOutputStream() = output
    }

    @Test fun aStalledUploadIsCutAfterTheIdleTimeout() {
        val cut = CountDownLatch(1)
        val connection = UploadConnection(object : OutputStream() {
            override fun write(byte: Int) = write(byteArrayOf(byte.toByte()), 0, 1)
            override fun write(bytes: ByteArray, offset: Int, length: Int) {
                check(cut.await(10, TimeUnit.SECONDS)) { "The stalled upload was never cut" }
                throw SocketException("Socket closed")
            }
        }, cut)
        val started = System.nanoTime()
        val error = runCatching { runBlocking { taoWriteBody(connection, ByteArray(1000), idleMs = 200) } }.exceptionOrNull()
        assertTrue(error.toString(), error is SocketTimeoutException)
        assertTrue((System.nanoTime() - started) / 1_000_000 >= 200)
    }

    @Test fun aSlowUploadThatKeepsMovingTakesAsLongAsItNeeds() {
        val cut = CountDownLatch(1)
        val written = ByteArrayOutputStream()
        val connection = UploadConnection(object : OutputStream() {
            override fun write(byte: Int) = written.write(byte)
            override fun write(bytes: ByteArray, offset: Int, length: Int) { Thread.sleep(60); written.write(bytes, offset, length) }
        }, cut)
        val body = ByteArray(8 * TAO_UPLOAD_CHUNK_BYTES + 1) { it.toByte() }
        val started = System.nanoTime()
        runBlocking { taoWriteBody(connection, body, idleMs = 250) }
        // Nine writes of 60 ms: longer than the idle timeout in all, never idle that long.
        assertTrue((System.nanoTime() - started) / 1_000_000 > 250)
        assertEquals(1L, cut.count)
        assertArrayEquals(body, written.toByteArray())
    }
}
