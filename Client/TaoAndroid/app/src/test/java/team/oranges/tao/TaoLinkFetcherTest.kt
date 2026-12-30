package team.oranges.tao

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.ByteArrayOutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CopyOnWriteArrayList
import java.util.zip.GZIPOutputStream
import kotlin.concurrent.thread

/**
 * docs/client.md "Link previews", "The fetcher": the guarded client against a server on this
 * machine. The names resolve to what each test says, and the connection — to the address that was
 * checked — is led to that server, plain, where the app opens TLS.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoLinkFetcherTest {
    private val server = ServerSocket(0, 50, InetAddress.getLoopbackAddress())
    /** `host/path` → the raw answer. */
    private val answers = HashMap<String, ByteArray>()
    private val requests = CopyOnWriteArrayList<String>()
    private val names = HashMap<String, List<String>>()
    private val resolved = CopyOnWriteArrayList<String>()
    private val connected = CopyOnWriteArrayList<String>()

    init {
        thread(isDaemon = true) {
            while (!server.isClosed) {
                val socket = try { server.accept() } catch (_: Exception) { break }
                thread(isDaemon = true) {
                    try {
                        val reader = socket.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                        val head = generateSequence { reader.readLine()?.takeIf(String::isNotEmpty) }.toList()
                        requests += head.joinToString("\n")
                        val host = head.first { it.startsWith("Host: ") }.removePrefix("Host: ")
                        val answer = answers[host + head[0].split(' ')[1]]
                        // No answer written for it: the server hangs, as some do.
                        if (answer != null) { socket.getOutputStream().write(answer); socket.close() }
                    } catch (_: Exception) { }
                }
            }
        }
    }

    @After fun stop() = server.close()

    private fun http(timeoutMs: Long = 8_000) = TaoGuardedHttp(
        resolve = { name -> resolved += name; (names[name] ?: listOf("93.184.215.14")).map(InetAddress::getByName) },
        connect = { address, host, line ->
            connected += "$host ${address.hostAddress}"
            Socket(server.inetAddress, server.localPort).also(line::hold)
        },
        language = { "uk" }, timeoutMs = timeoutMs
    )

    private fun answer(at: String, body: ByteArray, vararg headers: String, status: String = "200 OK") {
        answers[at] = ("HTTP/1.1 $status\r\n" + headers.joinToString("") { "$it\r\n" } + "\r\n").toByteArray() + body
    }
    private fun html(at: String, body: String) = answer(at, body.toByteArray(), "Content-Type: text/html; charset=utf-8")
    private fun redirect(at: String, to: String) = answer(at, ByteArray(0), "Location: $to", status = "302 Found")
    private fun page(url: String, limit: Int = TaoLinkFetcher.PAGE_LIMIT) = runBlocking { http().get(url, "text/html", limit, cutsAtLimit = true, until = "</head>") }
    private fun file(url: String, limit: Int = 100) = runBlocking { http().get(url, "image/*", limit) }

    @Test fun aRequestSaysNothingAboutThePerson() {
        html("example.org/a?b=1", "<head><title>T</title></head>")
        assertEquals("<head><title>T</title></head>", page("https://example.org/a?b=1#part")?.body?.decodeToString())
        assertEquals(listOf("GET /a?b=1 HTTP/1.1", "Host: example.org", "User-Agent: Mozilla/5.0 (compatible; TaoS-LinkPreview)", "Accept: text/html",
            "Accept-Language: uk", "Accept-Encoding: gzip", "Connection: close"), requests.single().lines())
        assertEquals(listOf("example.org 93.184.215.14"), connected.toList())
    }

    @Test fun aNameWithAnyLocalAddressIsNotAsked() {
        for (address in listOf("127.0.0.1", "192.168.1.1", "10.0.0.7", "169.254.169.254", "::1", "fd00::1", "::ffff:10.0.0.1")) {
            names["rebound.example.org"] = listOf("93.184.215.14", address)
            assertNull(address, page("https://rebound.example.org/"))
        }
        names["empty.example.org"] = emptyList()
        assertNull(page("https://empty.example.org/"))
        assertTrue(connected.isEmpty())
        // The rules of the link itself, before any lookup.
        resolved.clear()
        listOf("https://192.168.1.1/", "https://localhost/", "https://router/", "https://nas.local/", "http://example.org/", "https://example.org:8443/", "https://u:p@example.org/")
            .forEach { assertNull(it, page(it)) }
        assertTrue(resolved.isEmpty())
    }

    @Test fun aNameIsResolvedOnceForEachConnection() {
        // A name that would answer another address the second time is never asked a second time.
        var asked = 0
        html("example.org/", "<head></head>")
        val http = TaoGuardedHttp(resolve = { listOf(InetAddress.getByName(if (asked++ == 0) "93.184.215.14" else "127.0.0.1")) },
            connect = { address, _, line -> connected += address.hostAddress!!; Socket(server.inetAddress, server.localPort).also(line::hold) })
        assertNotNull(runBlocking { http.get("https://example.org/", "text/html", 100) })
        assertEquals(1, asked)
        assertEquals(listOf("93.184.215.14"), connected.toList())
    }

    @Test fun everyRedirectIsCheckedLikeTheLink() {
        redirect("short.example.org/x", "/y"); redirect("short.example.org/y", "https://long.example.org/page")
        html("long.example.org/page", "<head><title>Long</title></head>")
        assertEquals("https://long.example.org/page", page("https://short.example.org/x")?.url)
        assertEquals(listOf("short.example.org", "short.example.org", "long.example.org"), resolved.toList())

        names["inside.example.org"] = listOf("10.0.0.1")
        for (target in listOf("http://long.example.org/page", "https://10.0.0.1/", "https://inside.example.org/", "https://long.example.org:8443/", "https://user@long.example.org/", "file:///etc/hosts")) {
            requests.clear()
            redirect("short.example.org/bad", target)
            assertNull(target, page("https://short.example.org/bad"))
            assertEquals(target, 1, requests.size)
        }
        answer("short.example.org/nowhere", ByteArray(0), status = "302 Found")
        assertNull(page("https://short.example.org/nowhere"))
    }

    @Test fun fiveRedirectsAndNoMore() {
        for (step in 0 until 6) redirect("hop.example.org/$step", "/${step + 1}")
        html("hop.example.org/6", "<head></head>")
        assertNotNull(page("https://hop.example.org/1"))
        requests.clear()
        assertNull(page("https://hop.example.org/0"))
        assertEquals(6, requests.size)
    }

    @Test fun aPageIsReadToItsHeadOrTheLimitAndAFileOverItIsRefused() {
        html("example.org/", "<html><HEAD><title>T</title><</HeAd><body>" + "x".repeat(100_000))
        assertEquals("<html><HEAD><title>T</title><</HeAd>", page("https://example.org/")?.body?.decodeToString())
        html("example.org/long", "y".repeat(5_000))
        assertEquals(1_000, page("https://example.org/long", limit = 1_000)?.body?.size)
        answer("example.org/exact", ByteArray(100), "Content-Type: image/png"); answer("example.org/over", ByteArray(101), "Content-Type: image/png")
        assertEquals(100, file("https://example.org/exact")?.body?.size)
        assertNull(file("https://example.org/over"))
        // A small answer that opens into a large one is judged by what it opens into.
        val bomb = ByteArrayOutputStream().also { out -> GZIPOutputStream(out).use { it.write(ByteArray(1_000_000)) } }.toByteArray()
        answer("example.org/bomb", bomb, "Content-Encoding: gzip", "Content-Length: ${bomb.size}")
        assertNull(file("https://example.org/bomb", limit = 10_000))
        assertEquals(10_000, page("https://example.org/bomb", limit = 10_000)?.body?.size)
        answer("example.org/headers", ByteArray(0), "X-Long: " + "z".repeat(70_000))
        assertNull(file("https://example.org/headers"))
    }

    @Test fun bodiesComeWholeOrNotAtAll() {
        answer("example.org/chunked", "4\r\nabcd\r\n3;x=y\r\nefg\r\n0\r\n\r\n".toByteArray(), "Transfer-Encoding: chunked")
        assertEquals("abcdefg", file("https://example.org/chunked")?.body?.decodeToString())
        answer("example.org/sized", "abcdefg-and-more".toByteArray(), "Content-Length: 7")
        assertEquals("abcdefg", file("https://example.org/sized")?.body?.decodeToString())
        answer("example.org/torn", "abc".toByteArray(), "Content-Length: 7")
        assertNull(file("https://example.org/torn"))
        answer("example.org/tornchunk", "9\r\nabc".toByteArray(), "Transfer-Encoding: chunked")
        assertNull(file("https://example.org/tornchunk"))
        answer("example.org/br", "abc".toByteArray(), "Content-Encoding: br")
        assertNull(file("https://example.org/br"))
        answers["example.org/hints"] = "HTTP/1.1 103 Early Hints\r\nLink: </a.css>\r\n\r\nHTTP/1.1 200 OK\r\n\r\nafter".toByteArray()
        assertEquals("after", file("https://example.org/hints")?.body?.decodeToString())
        answers["example.org/junk"] = "SSH-2.0-OpenSSH\r\n".toByteArray()
        assertNull(file("https://example.org/junk"))
        answer("example.org/gone", "nothing".toByteArray(), status = "404 Not Found")
        assertEquals(404, file("https://example.org/gone")?.status)
        assertEquals(0, file("https://example.org/gone")?.body?.size)
    }

    @Test fun aServerThatHangsIsLeftInTime() = runBlocking {
        assertNull(withTimeout(5_000) { http(timeoutMs = 300).get("https://example.org/hangs", "text/html", 100) })
        // And at once when nobody waits any more.
        val waiting = async { http().get("https://example.org/hangs", "text/html", 100) }
        while (requests.size < 2) kotlinx.coroutines.delay(10)
        withTimeout(2_000) { waiting.cancelAndJoin() }
    }

    @Test fun aLookupThatHangsIsLeftInTime() = runBlocking {
        val http = TaoGuardedHttp(resolve = { Thread.sleep(4_000); emptyList() }, connect = { _, _, _ -> error("never") }, timeoutMs = 200)
        assertNull(withTimeout(2_000) { http.get("https://example.org/", "text/html", 100) })
    }

    private var pictureAsked: Triple<Int, Int, Boolean>? = null
    private val fetcher = TaoLinkFetcher(http(), now = { 42L }) { bytes, side, alpha ->
        pictureAsked = Triple(bytes.size, side, alpha)
        TaoLinkPicture(byteArrayOf(9), "image/jpeg", 600, 300)
    }
    private fun preview(url: String) = runBlocking { fetcher.preview(url) }

    @Test fun aPagesPreview() {
        html("www.example.org/post", "<head><meta property='og:title' content='A &amp; B'><meta property='og:site_name' content='Not me'><meta property='og:image' content='/i.png'></head>")
        answer("www.example.org/i.png", ByteArray(20), "Content-Type: image/png")
        var coming = 0
        val preview = runBlocking { fetcher.preview("https://www.example.org/post") { coming++ } }
        assertEquals(listOf("A & B", "example.org", 600, 300, 42L), listOf(preview.title, preview.host, preview.imageWidth, preview.imageHeight, preview.fetchedAt))
        assertArrayEquals(byteArrayOf(9), preview.image)
        assertEquals(1, coming)
        assertEquals(Triple(20, 600, false), pictureAsked)
        // What calls itself a picture and is a page is none, and the card stays.
        answer("www.example.org/i.png", ByteArray(20), "Content-Type: text/html")
        assertNull(preview("https://www.example.org/post").image)
        assertEquals("A & B", preview("https://www.example.org/post").title)
    }

    @Test fun aPagesOwnCharset() {
        answer("example.org/cp", "<head><title>Привет</title></head>".toByteArray(charset("windows-1251")), "Content-Type: text/html; charset=\"windows-1251\"")
        assertEquals("Привет", preview("https://example.org/cp").title)
        answer("example.org/meta", "<head><meta http-equiv='Content-Type' content='text/html; charset=koi8-r'><title>Привет</title></head>".toByteArray(charset("koi8-r")), "Content-Type: text/html")
        assertEquals("Привет", preview("https://example.org/meta").title)
        answer("example.org/none", "<head><meta charset=utf-16><title>Привіт</title></head>".toByteArray(), "Content-Type: text/html; charset=nonsense")
        assertEquals("Привіт", preview("https://example.org/none").title)
    }

    @Test fun aWallAndAFileAreTheirDomainAndAnErrorIsNoCard() {
        redirect("example.org/walled", "https://consent.google.com/m?continue=x")
        assertTrue(preview("https://example.org/walled").run { domainOnly && isShowable && host == "example.org" })
        assertFalse("the wall itself is not asked", "consent.google.com" in resolved)
        answer("example.org/doc.pdf", ByteArray(10), "Content-Type: application/pdf")
        assertTrue(preview("https://example.org/doc.pdf").domainOnly)
        answer("example.org/500", ByteArray(0), status = "500 Oops")
        assertTrue(preview("https://example.org/500").run { failed && !isShowable })
    }

    @Test fun aVideoAsksYouTubeAndNotItsPage() {
        val oembed = "www.youtube.com/oembed?format=json&url=https://www.youtube.com/watch?v=aqz-KE-bpKQ"
        answer(oembed, "{\"title\":\"Big Buck Bunny\",\"author_name\":\"Blender\"}".toByteArray(), "Content-Type: application/json")
        answer("i.ytimg.com/vi/aqz-KE-bpKQ/mqdefault.jpg", ByteArray(5), "Content-Type: image/jpeg")
        val video = preview("https://youtu.be/aqz-KE-bpKQ?t=90")
        assertEquals(listOf("Big Buck Bunny", "Blender", "aqz-KE-bpKQ", false), listOf(video.title, video.author, video.youtubeId, video.youtubeUnavailable))
        assertNotNull(video.image)
        assertEquals(listOf("www.youtube.com", "i.ytimg.com"), resolved.toList())
        for (status in listOf("401 Unauthorized", "404 Not Found")) {
            answer(oembed, ByteArray(0), status = status)
            assertTrue(status, preview("https://youtu.be/aqz-KE-bpKQ").run { youtubeUnavailable && isShowable && image == null })
        }
        // YouTube out of reach says nothing of the video: asked again in an hour, not "unavailable" for a week.
        answer(oembed, ByteArray(0), status = "503 Busy")
        assertTrue(preview("https://youtu.be/aqz-KE-bpKQ").run { failed && !youtubeUnavailable && !isShowable })
    }

    @Test fun aTappedPictureGoesByTheSameRules() = runBlocking {
        answer("img.example.org/a.png", ByteArray(30), "Content-Type: image/png")
        assertNotNull(fetcher.tappedImage("https://img.example.org/a.png"))
        assertEquals(Triple(30, 1600, true), pictureAsked)
        assertNull(fetcher.tappedImage("http://img.example.org/a.png"))
        assertNull(fetcher.tappedImage("https://192.168.1.1/a.png"))
        html("img.example.org/page", "<head></head>")
        assertNull(fetcher.tappedImage("https://img.example.org/page"))
    }

    // MARK: The cache and the fetches under way

    private val directory = java.nio.file.Files.createTempDirectory("previews").toFile()
    private val key = TaoLocalSealer(TaoLocalSealer.randomKey())
    private fun cache(maxBytes: Long = TaoLinkPreviewCache.MAX_BYTES, now: () -> Long = System::currentTimeMillis) = TaoLinkPreviewCache(directory, { key }, maxBytes, now)

    @Test fun theCacheIsSealedAndForgetsTheLeastRecentlyUsed() {
        var now = 1_000_000_000_000L
        val cache = cache(maxBytes = 2_500) { now }
        fun put(name: String) { now += 10_000; cache.write(TaoLinkPreview("https://example.org/$name", now, "Secret $name", image = ByteArray(700))) }
        put("a"); put("b")
        assertTrue(directory.listFiles()!!.none { file -> file.readBytes().toString(Charsets.ISO_8859_1).let { "Secret" in it || "example" in it } || "example" in file.name })
        now += 10_000
        assertEquals("Secret a", cache.read("https://example.org/a")?.title)
        put("c")
        assertNull("b was used least recently", cache.read("https://example.org/b"))
        assertNotNull(cache.read("https://example.org/a")); assertNotNull(cache.read("https://example.org/c"))
        // One sealed under another key is as good as gone.
        assertNull(TaoLinkPreviewCache(directory, { TaoLocalSealer(TaoLocalSealer.randomKey()) }).read("https://example.org/a"))
        assertEquals(1, directory.listFiles()!!.size)
        cache.clear()
        assertFalse(directory.exists())
    }

    @Test fun previewsAreMadeOnceAndThenReadFromTheCache() = runBlocking {
        var fetches = 0
        fun previews() = TaoLinkPreviews(cache(), now = { 1_000L }) { url, _ -> fetches++; TaoLinkPreview(url, 1_000L, "T") }
        val first = previews()
        first.load("https://example.org/a")
        assertEquals("nothing is fetched while previews are off", 0, fetches)
        first.enable(true)
        first.load("https://example.org/a"); first.load("https://example.org/a")
        assertEquals("T", first.get("https://example.org/a")?.title)
        previews().also { it.enable(true); it.load("https://example.org/a"); assertNotNull(it.get("https://example.org/a")) }
        assertEquals(1, fetches)
    }

    @Test fun threeAtATimeAndTheLastToLeaveStopsAFetch() = runBlocking {
        val gate = CompletableDeferred<Unit>()
        val started = CopyOnWriteArrayList<String>()
        val ended = CopyOnWriteArrayList<String>()
        val previews = TaoLinkPreviews(cache()) { url, onPicture ->
            started += url
            try { if (url.endsWith("picture")) onPicture(); gate.await(); TaoLinkPreview(url, System.currentTimeMillis(), "T") } finally { ended += url }
        }
        previews.enable(true)
        fun link(name: String) = "https://example.org/$name"
        val bubbles = listOf("1", "2", "picture").associateWith { launch { previews.load(link(it)) } }
        withTimeout(5_000) { while (started.size < 3) kotlinx.coroutines.delay(5) }
        val fourth = launch { previews.load(link("4")) }
        val again = launch { previews.load(link("1")) }
        kotlinx.coroutines.delay(100)
        assertEquals(3, started.size)
        // Two bubbles show the first link: one leaving changes nothing, both leaving stop it and let the fourth in.
        bubbles.getValue("1").cancelAndJoin()
        kotlinx.coroutines.delay(50)
        assertTrue(ended.isEmpty())
        again.cancelAndJoin()
        withTimeout(5_000) { while (link("4") !in started) kotlinx.coroutines.delay(5) }
        assertEquals(listOf(link("1")), ended.toList())
        // One whose picture is already coming goes on without its bubble.
        bubbles.getValue("picture").cancelAndJoin()
        gate.complete(Unit)
        withTimeout(5_000) { while (previews.get("https://example.org/picture") == null) kotlinx.coroutines.delay(5) }
        assertNull(previews.get(link("1")))
        fourth.join()
    }

    @Test fun whatAFetchBringsAfterAClearIsDropped() = runBlocking {
        val gate = CompletableDeferred<Unit>()
        val started = CompletableDeferred<Unit>()
        val previews = TaoLinkPreviews(cache(), fetchImage = { started.complete(Unit); gate.await(); TaoLinkPicture(byteArrayOf(1), "image/png", 1, 1) }) { url, _ -> TaoLinkPreview(url, System.currentTimeMillis(), "T") }
        previews.enable(true)
        previews.load("https://example.org/a")
        assertTrue(directory.listFiles()!!.isNotEmpty())
        val image = async { previews.image("https://example.org/i.png") }
        started.await()
        previews.clear()
        gate.complete(Unit)
        assertNull(image.await())
        assertNull(TaoInlineImages.loaded("https://example.org/i.png"))
        assertNull(previews.get("https://example.org/a"))
        assertFalse(directory.exists())
        // And a picture that came stays only until the next clear.
        assertNotNull(previews.image("https://example.org/i.png"))
        assertNotNull(TaoInlineImages.loaded("https://example.org/i.png"))
        previews.clear()
        assertNull(TaoInlineImages.loaded("https://example.org/i.png"))
    }

    @Test fun aClosedStripIsForItsLinkInItsComposer() {
        val previews = TaoLinkPreviews(cache()) { url, _ -> TaoLinkPreview(url, 0) }
        val composer = TaoComposerKey("peer")
        previews.remove(composer, "https://example.org/a")
        assertTrue(previews.asksForNone(composer, "See https://example.org/a now"))
        assertFalse(previews.asksForNone(composer, "See https://example.org/b first, https://example.org/a then"))
        assertFalse(previews.asksForNone(composer, "No link"))
        assertFalse(previews.asksForNone(TaoComposerKey("peer", "root"), "https://example.org/a"))
        previews.forgetRemoval(composer)
        assertFalse(previews.asksForNone(composer, "https://example.org/a"))
    }
}
