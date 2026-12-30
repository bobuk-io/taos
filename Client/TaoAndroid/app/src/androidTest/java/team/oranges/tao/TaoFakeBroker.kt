package team.oranges.tao

import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.InputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.concurrent.thread

/**
 * A broker on this device for the repository's tests: it takes encrypted files and answers what a test
 * told it to. Until then a route answers 503, as a broker that is there but cannot help now.
 */
internal class TaoFakeBroker : AutoCloseable {
    class Request(val method: String, val path: String, val body: ByteArray, val headers: Map<String, String> = emptyMap())
    class Answer(val status: Int, val body: String)

    private val socket = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
    val url = "http://127.0.0.1:${socket.localPort}"
    val requests = CopyOnWriteArrayList<Request>()
    @Volatile var capabilities: List<String>? = listOf("encrypted-files", "raw-file-upload")
    /** What a test answers itself; null leaves it to the rest. */
    @Volatile var answer: (Request) -> Answer? = { null }
    /** Runs before an uploaded file is taken: a test holds one here. */
    @Volatile var beforeUpload: () -> Unit = { }

    init { thread(isDaemon = true) { while (!socket.isClosed) { val client = try { socket.accept() } catch (_: Exception) { break }; thread(isDaemon = true) { serve(client) } } } }

    fun count(method: String, path: String) = requests.count { it.method == method && it.path.startsWith(path) }

    private fun respond(request: Request): Answer = answer(request) ?: when {
        request.path == "/v1/server-info" -> capabilities?.let { Answer(200, JSONObject().put("capabilities", JSONArray(it)).toString()) } ?: Answer(503, "{}")
        request.path.startsWith("/v1/files/raw/") -> {
            beforeUpload()
            Answer(200, JSONObject().put("file_id", "f".repeat(32)).put("size_bytes", request.body.size).put("sha256", TaoBlobCrypto.sha256(request.body)).toString())
        }
        else -> Answer(503, "{}")
    }

    private fun serve(client: Socket) = client.use {
        try {
            val input = BufferedInputStream(client.getInputStream())
            val (method, path) = line(input).split(" ")
            var length = 0
            var chunked = false
            val headers = HashMap<String, String>()
            while (true) {
                val header = line(input)
                if (header.isEmpty()) break
                val value = header.substringAfter(':').trim()
                headers[header.substringBefore(':').lowercase()] = value
                if (header.startsWith("content-length:", ignoreCase = true)) length = value.toInt()
                if (header.startsWith("transfer-encoding:", ignoreCase = true)) chunked = value.equals("chunked", ignoreCase = true)
            }
            val body = if (chunked) chunks(input) else exactly(input, length)
            val request = Request(method, path, body, headers).also(requests::add)
            val answer = respond(request)
            val bytes = answer.body.toByteArray()
            client.getOutputStream().apply {
                write("HTTP/1.1 ${answer.status} X\r\nContent-Type: application/json\r\nContent-Length: ${bytes.size}\r\nConnection: close\r\n\r\n".toByteArray())
                write(bytes); flush()
            }
        } catch (_: Exception) { }
    }

    private fun line(input: InputStream) = buildString { while (true) { val c = input.read(); if (c < 0 || c == '\n'.code) break; if (c != '\r'.code) append(c.toChar()) } }
    private fun exactly(input: InputStream, length: Int) = ByteArray(length).also { var at = 0; while (at < length) { val n = input.read(it, at, length - at); check(n > 0); at += n } }
    private fun chunks(input: InputStream): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        while (true) { val size = line(input).trim().toInt(16); out.write(exactly(input, size)); line(input); if (size == 0) return out.toByteArray() }
    }

    override fun close() = socket.close()
}
