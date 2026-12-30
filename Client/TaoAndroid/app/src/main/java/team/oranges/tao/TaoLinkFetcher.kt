package team.oranges.tao

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.ImageDecoder
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.charset.Charset
import java.util.Locale
import java.util.zip.GZIPInputStream
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import kotlin.concurrent.thread
import kotlin.coroutines.resume

/** What a server answered: where it came from after the redirects, its code, its type and its bytes. */
internal class TaoLinkResponse(val url: String, val status: Int, contentType: String?, val body: ByteArray) {
    val mimeType: String = contentType.orEmpty().substringBefore(';').trim().lowercase()
    val charset: String? = contentType?.split(';')?.drop(1)?.map(String::trim)
        ?.firstOrNull { it.startsWith("charset=", ignoreCase = true) }?.substringAfter('=')?.trim(' ', '"', '\'')
}

/** The connection of one fetch: closing it from another thread ends whatever the fetch waits for. */
internal class TaoFetchLine {
    private var held: Closeable? = null
    private var closed = false

    @Synchronized fun hold(next: Closeable) {
        if (closed) { closeQuietly(next); throw IOException("The fetch was stopped") }
        held = next
    }
    @Synchronized fun release() { held?.let(::closeQuietly); held = null }
    @Synchronized fun close() { closed = true; release() }
    private fun closeQuietly(closeable: Closeable) = try { closeable.close() } catch (_: IOException) { }
}

/**
 * The guarded HTTPS client of link previews (docs/client.md "Link previews", "The fetcher"). The
 * platform's clients resolve a name themselves, so none of them can promise which address they
 * connect to; this one resolves it, refuses it when any address is not public, and connects to an
 * address it checked, with the name in `Host` and SNI and the certificate checked against it. A
 * redirect is followed by the same rules, five at most. No cookies, no cache, no `Referer`, no
 * credentials, no proxy. `resolve` and `connect` are replaced in tests.
 */
internal class TaoGuardedHttp(
    private val resolve: (String) -> List<InetAddress> = { InetAddress.getAllByName(it).toList() },
    private val connect: (InetAddress, String, TaoFetchLine) -> Socket = ::connectTls,
    private val language: () -> String = { Locale.getDefault().toLanguageTag() },
    private val timeoutMs: Long = 8_000
) {
    /**
     * `url`'s answer, its body at most `limit` bytes; past that it is cut (`cutsAtLimit`) or refused. Reading ends as soon as
     * the body has `until` (ASCII, any case). Null when an address, a redirect, the limit or the time refuses it.
     * A consent host (`stopAt`) is not asked: its answer is empty, only to say where the redirect led.
     */
    suspend fun get(url: String, accept: String, limit: Int, cutsAtLimit: Boolean = false, until: String? = null,
                    stopAt: Set<String> = emptySet()): TaoLinkResponse? {
        val line = TaoFetchLine()
        return withTimeoutOrNull(timeoutMs) {
            suspendCancellableCoroutine { continuation ->
                continuation.invokeOnCancellation { line.close() }
                // A thread of its own: a name lookup cannot be interrupted, and one that hangs must hold up no pool.
                thread(isDaemon = true, name = "tao-link-fetch") {
                    val response = try { follow(url, accept, limit, cutsAtLimit, until, stopAt, line) }
                        catch (_: Exception) { null }
                        finally { line.release() }
                    if (continuation.isActive) continuation.resume(response)
                }
            }
        }
    }

    private fun follow(url: String, accept: String, limit: Int, cutsAtLimit: Boolean, until: String?, stopAt: Set<String>, line: TaoFetchLine): TaoLinkResponse? {
        var target = TaoLinkTarget.of(url) ?: return null
        repeat(MAX_REDIRECTS + 1) {
            if (target.host in stopAt) return TaoLinkResponse(target.url, 200, null, ByteArray(0))
            val addresses = resolve(target.host)
            if (addresses.isEmpty() || !addresses.all(TaoPublicAddress::isPublic)) return null
            val (response, location) = ask(target, addresses, accept, limit, cutsAtLimit, until, line)
            line.release()
            if (response != null) return response
            target = TaoLinkTarget.of(taoResolveUrl(target.url, location ?: return null) ?: return null) ?: return null
        }
        return null
    }

    /** The answer, or where a redirect leads. */
    private fun ask(target: TaoLinkTarget, addresses: List<InetAddress>, accept: String, limit: Int, cutsAtLimit: Boolean, until: String?,
                    line: TaoFetchLine): Pair<TaoLinkResponse?, String?> {
        val socket = open(addresses, target.host, line)
        val request = "GET ${target.path} HTTP/1.1\r\nHost: ${target.host}\r\nUser-Agent: $USER_AGENT\r\nAccept: $accept\r\n" +
            "Accept-Language: ${language().filter { it.isLetterOrDigit() || it == '-' }.ifEmpty { "en" }}\r\nAccept-Encoding: gzip\r\nConnection: close\r\n\r\n"
        socket.getOutputStream().run { write(request.toByteArray(Charsets.US_ASCII)); flush() }
        val input = socket.getInputStream().buffered()
        val head = HeadReader(input)
        var status: Int
        var headers: Map<String, String>
        do {
            status = statusOf(head.line())
            headers = readHeaders(head)
        } while (status in 100..199)
        if (status in REDIRECTS) return null to headers["location"]
        if (status !in 200..299) return TaoLinkResponse(target.url, status, null, ByteArray(0)) to null
        val coded = body(input, headers)
        val plain = when (headers["content-encoding"]?.trim()?.lowercase()) {
            null, "", "identity" -> coded
            "gzip", "x-gzip" -> GZIPInputStream(coded)
            else -> throw IOException("Unknown encoding")
        }
        return TaoLinkResponse(target.url, status, headers["content-type"], read(plain, limit, cutsAtLimit, until)) to null
    }

    private fun open(addresses: List<InetAddress>, host: String, line: TaoFetchLine): Socket {
        var failure: IOException? = null
        for (address in addresses) {
            try { return connect(address, host, line) }
            catch (error: IOException) { failure = error; line.release() }
        }
        throw failure ?: IOException("No address")
    }

    private fun statusOf(line: String): Int {
        val parts = line.split(' ', limit = 3)
        if (!parts[0].startsWith("HTTP/1.")) throw IOException("Not HTTP")
        return parts.getOrNull(1)?.toIntOrNull()?.takeIf { it in 100..599 } ?: throw IOException("Not HTTP")
    }

    private fun readHeaders(head: HeadReader): Map<String, String> {
        val headers = HashMap<String, String>()
        while (true) {
            val line = head.line().ifEmpty { return headers }
            val colon = line.indexOf(':')
            if (colon > 0) headers.putIfAbsent(line.substring(0, colon).trim().lowercase(), line.substring(colon + 1).trim())
        }
    }

    private fun body(input: InputStream, headers: Map<String, String>): InputStream {
        val transfer = headers["transfer-encoding"]?.trim()?.lowercase()
        if (transfer != null && transfer != "identity") {
            if (transfer != "chunked") throw IOException("Unknown transfer encoding")
            return ChunkedBody(input)
        }
        val length = headers["content-length"] ?: return input
        return SizedBody(input, length.toLongOrNull()?.takeIf { it >= 0 } ?: throw IOException("Bad length"))
    }

    private fun read(input: InputStream, limit: Int, cutsAtLimit: Boolean, until: String?): ByteArray {
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(8 * 1024)
        // How much of `until` the bytes so far end with. Its first character comes only once in it, so a miss starts over there.
        var matched = 0
        while (true) {
            val count = input.read(buffer)
            if (count < 0) return out.toByteArray()
            for (index in 0 until count) {
                if (out.size() == limit) { if (cutsAtLimit) return out.toByteArray() else throw IOException("Too large") }
                out.write(buffer[index].toInt())
                if (until == null) continue
                val char = buffer[index].toInt().toChar()
                matched = if (char.equals(until[matched], ignoreCase = true)) matched + 1 else if (char == until[0]) 1 else 0
                if (matched == until.length) return out.toByteArray()
            }
        }
    }

    /** The status line and the headers, at most 64 KB of them. */
    private class HeadReader(private val input: InputStream) {
        private var left = 64 * 1024
        fun line(): String {
            val out = ByteArrayOutputStream()
            while (true) {
                val byte = input.read()
                if (byte < 0) throw EOFException()
                if (--left < 0) throw IOException("Headers too large")
                if (byte == '\n'.code) return String(out.toByteArray(), Charsets.UTF_8).removeSuffix("\r")
                out.write(byte)
            }
        }
    }

    private class SizedBody(private val input: InputStream, private var left: Long) : InputStream() {
        override fun read(): Int = ByteArray(1).let { if (read(it, 0, 1) < 0) -1 else it[0].toInt() and 0xFF }
        override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
            if (left == 0L) return -1
            val count = input.read(buffer, offset, minOf(length.toLong(), left).toInt())
            if (count < 0) throw EOFException()
            left -= count
            return count
        }
    }

    private class ChunkedBody(private val input: InputStream) : InputStream() {
        private var left = 0L
        private var started = false
        private var ended = false
        override fun read(): Int = ByteArray(1).let { if (read(it, 0, 1) < 0) -1 else it[0].toInt() and 0xFF }
        override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
            if (ended) return -1
            if (left == 0L) {
                if (started) HeadReader(input).line()
                started = true
                left = HeadReader(input).line().substringBefore(';').trim().toLongOrNull(16)?.takeIf { it >= 0 } ?: throw IOException("Bad chunk")
                if (left == 0L) { ended = true; return -1 }
            }
            val count = input.read(buffer, offset, minOf(length.toLong(), left).toInt())
            if (count < 0) throw EOFException()
            left -= count
            return count
        }
    }

    companion object {
        const val USER_AGENT = "Mozilla/5.0 (compatible; TaoS-LinkPreview)"
        const val MAX_REDIRECTS = 5
        private val REDIRECTS = setOf(301, 302, 303, 307, 308)
        private const val CONNECT_TIMEOUT_MS = 5_000

        /** TLS to `address` for `host`: the plain socket is the one held, whose close neither writes nor waits. */
        private fun connectTls(address: InetAddress, host: String, line: TaoFetchLine): Socket {
            val plain = Socket(java.net.Proxy.NO_PROXY)
            line.hold(plain)
            plain.connect(InetSocketAddress(address, 443), CONNECT_TIMEOUT_MS)
            val socket = (SSLSocketFactory.getDefault() as SSLSocketFactory).createSocket(plain, host, 443, true) as SSLSocket
            socket.sslParameters = socket.sslParameters.apply { endpointIdentificationAlgorithm = "HTTPS" }
            socket.startHandshake()
            if (!HttpsURLConnection.getDefaultHostnameVerifier().verify(host, socket.session)) throw IOException("Another name's certificate")
            return socket
        }
    }
}

/** One preview as it is shown and kept: what a link's page, or YouTube, said about it, and when. */
internal class TaoLinkPreview(
    val url: String,
    val fetchedAt: Long,
    val title: String? = null,
    val description: String? = null,
    /** A JPEG of at most 600 px. */
    val image: ByteArray? = null,
    val imageWidth: Int = 0,
    val imageHeight: Int = 0,
    val author: String? = null,
    val youtubeId: String? = null,
    val youtubeUnavailable: Boolean = false,
    /** The page is a consent wall or no page at all: the card is its domain. */
    val domainOnly: Boolean = false,
    val failed: Boolean = false
) {
    val host: String get() = TaoLinkCandidate.displayHost(url)
    val isYouTube: Boolean get() = youtubeId != null
    /** Whether there is a card to show. */
    val isShowable: Boolean get() = !failed && (youtubeUnavailable || domainOnly || title != null || image != null)
    /** A picture at least 1.5 : 1 runs the card's full width. */
    val isWideImage: Boolean get() = imageHeight > 0 && imageWidth >= 1.5 * imageHeight

    fun isFresh(now: Long): Boolean = now - fetchedAt in 0 until if (failed) FAILURE_KEPT_MS else KEPT_MS

    fun encode(): ByteArray {
        val fields = JSONObject().put("url", url).put("fetched_at", fetchedAt).put("title", title).put("description", description)
            .put("image_width", imageWidth).put("image_height", imageHeight).put("author", author).put("youtube_id", youtubeId)
            .put("youtube_unavailable", youtubeUnavailable).put("domain_only", domainOnly).put("failed", failed).toString().toByteArray()
        return ByteBuffer.allocate(4 + fields.size + (image?.size ?: 0)).putInt(fields.size).put(fields).apply { image?.let(::put) }.array()
    }

    companion object {
        const val KEPT_MS = 7 * 24 * 3_600_000L
        const val FAILURE_KEPT_MS = 3_600_000L

        fun decode(bytes: ByteArray): TaoLinkPreview {
            val buffer = ByteBuffer.wrap(bytes)
            val json = JSONObject(String(ByteArray(buffer.getInt()).also(buffer::get), Charsets.UTF_8))
            val image = ByteArray(buffer.remaining()).also(buffer::get).takeIf(ByteArray::isNotEmpty)
            fun text(key: String): String? = if (json.isNull(key)) null else json.getString(key)
            return TaoLinkPreview(json.getString("url"), json.getLong("fetched_at"), text("title"), text("description"), image,
                json.getInt("image_width"), json.getInt("image_height"), text("author"), text("youtube_id"),
                json.getBoolean("youtube_unavailable"), json.getBoolean("domain_only"), json.getBoolean("failed"))
        }
    }
}

/** A picture decoded and written again, so no byte of the original goes any further. */
internal class TaoLinkPicture(val bytes: ByteArray, val mimeType: String, val width: Int, val height: Int)

/** Previews and tapped pictures from the network, by the rules of docs/client.md "Link previews" and "Inline images". */
internal class TaoLinkFetcher(
    private val http: TaoGuardedHttp = TaoGuardedHttp(),
    private val now: () -> Long = System::currentTimeMillis,
    private val picture: suspend (ByteArray, Int, Boolean) -> TaoLinkPicture? = ::taoReencodePicture
) {
    /** `onPicture` is called once only the picture is left to come. */
    suspend fun preview(url: String, onPicture: () -> Unit = {}): TaoLinkPreview {
        TaoYouTubeLink.parse(url)?.let { return youtube(url, it, onPicture) }
        val page = http.get(url, "text/html,application/xhtml+xml", PAGE_LIMIT, cutsAtLimit = true, until = "</head>", stopAt = CONSENT_HOSTS)
        if (page == null || page.status !in 200..299) return TaoLinkPreview(url, now(), failed = true)
        if (page.mimeType != "text/html" && page.mimeType != "application/xhtml+xml") return TaoLinkPreview(url, now(), domainOnly = true)
        val fields = withContext(Dispatchers.Default) { TaoLinkPreviewHtml.parse(taoDecodePage(page), page.url) }
        val image = fields.image?.let { onPicture(); image(it, CARD_PIXELS, keepsAlpha = false) }
        return TaoLinkPreview(url, now(), fields.title, fields.description, image?.bytes, image?.width ?: 0, image?.height ?: 0)
    }

    private suspend fun youtube(url: String, video: TaoYouTubeLink, onPicture: () -> Unit): TaoLinkPreview {
        val answer = http.get("https://www.youtube.com/oembed?format=json&url=https://www.youtube.com/watch?v=${video.id}", "application/json", OEMBED_LIMIT)
        // Private or deleted, as YouTube says it; anything else that went wrong is asked again in an hour.
        if (answer?.status == 401 || answer?.status == 404) return TaoLinkPreview(url, now(), youtubeId = video.id, youtubeUnavailable = true)
        val json = answer?.takeIf { it.status in 200..299 }?.let { try { JSONObject(String(it.body, Charsets.UTF_8)) } catch (_: Exception) { null } }
            ?: return TaoLinkPreview(url, now(), youtubeId = video.id, failed = true)
        onPicture()
        val image = image("https://i.ytimg.com/vi/${video.id}/mqdefault.jpg", CARD_PIXELS, keepsAlpha = false)
        return TaoLinkPreview(url, now(), TaoLinkPreviewHtml.clean(json.opt("title") as? String, 200), null, image?.bytes, image?.width ?: 0, image?.height ?: 0,
            author = TaoLinkPreviewHtml.clean(json.opt("author_name") as? String, 100), youtubeId = video.id)
    }

    /** A remote markdown image the person tapped; null when anything refuses it. */
    suspend fun tappedImage(url: String): TaoLinkPicture? = image(url, TAPPED_PIXELS, keepsAlpha = true)

    private suspend fun image(url: String, maxPixels: Int, keepsAlpha: Boolean): TaoLinkPicture? {
        val answer = http.get(url, "image/*", IMAGE_LIMIT) ?: return null
        if (answer.status !in 200..299 || !answer.mimeType.startsWith("image/")) return null
        return picture(answer.body, maxPixels, keepsAlpha)
    }

    companion object {
        /** docs/client.md "Consent walls": the shared list, `consent_hosts`. */
        val CONSENT_HOSTS = setOf("consent.youtube.com", "consent.google.com", "consent.yahoo.com", "guce.yahoo.com", "consent.tiktok.com")
        const val PAGE_LIMIT = 512 * 1024
        const val IMAGE_LIMIT = 5 * 1024 * 1024
        private const val OEMBED_LIMIT = 64 * 1024
        const val CARD_PIXELS = 600
        const val TAPPED_PIXELS = 1600
        const val MAX_SIDE = 8000
    }
}

private val metaCharset = Regex("<meta[^>]+charset\\s*=\\s*[\"']?([A-Za-z0-9._:-]+)", RegexOption.IGNORE_CASE)

/** A page's text: by the `charset` of its `Content-Type`, else of its `<meta>`, else UTF-8. */
internal fun taoDecodePage(page: TaoLinkResponse): String {
    fun charset(name: String?): Charset? = try { name?.let(Charset::forName) } catch (_: IllegalArgumentException) { null }
    val declared = charset(page.charset) ?: charset(metaCharset.find(String(page.body, Charsets.ISO_8859_1))?.groupValues?.get(1))
        // A tag that could be read as ASCII is not in UTF-16, whatever it says.
        ?.takeUnless { it.name().startsWith("UTF-16") || it.name().startsWith("UTF-32") }
    return String(page.body, declared ?: Charsets.UTF_8)
}

/**
 * `bytes` decoded straight to at most `maxPixels` on its longer side, upright, and written again: a
 * JPEG, or a PNG when `keepsAlpha` and it has transparency. Null for what is no picture or is over 8000 px on a side.
 */
internal suspend fun taoReencodePicture(bytes: ByteArray, maxPixels: Int, keepsAlpha: Boolean): TaoLinkPicture? = withContext(Dispatchers.Default) {
    try {
        val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(bytes))) { decoder, info, _ ->
            val width = info.size.width
            val height = info.size.height
            if (maxOf(width, height) > TaoLinkFetcher.MAX_SIDE) throw IOException("Too many pixels")
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            val scale = maxPixels.toDouble() / maxOf(width, height)
            if (scale < 1) decoder.setTargetSize(maxOf(1, (width * scale).toInt()), maxOf(1, (height * scale).toInt()))
        }
        try {
            val png = keepsAlpha && bitmap.hasAlpha()
            val drawn = if (png || !bitmap.hasAlpha()) bitmap else Bitmap.createBitmap(bitmap.width, bitmap.height, Bitmap.Config.ARGB_8888).also {
                android.graphics.Canvas(it).apply { drawColor(Color.WHITE); drawBitmap(bitmap, 0f, 0f, null) }
            }
            val out = ByteArrayOutputStream()
            drawn.compress(if (png) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG, 80, out)
            TaoLinkPicture(out.toByteArray(), if (png) "image/png" else "image/jpeg", drawn.width, drawn.height).also { if (drawn !== bitmap) drawn.recycle() }
        } finally { bitmap.recycle() }
    } catch (_: Exception) { null } catch (_: OutOfMemoryError) { null }
}
