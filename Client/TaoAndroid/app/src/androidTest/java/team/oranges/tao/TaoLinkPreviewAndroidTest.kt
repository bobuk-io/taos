package team.oranges.tao

import android.Manifest
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.os.Build
import android.view.View
import android.view.ViewGroup
import android.view.inspector.WindowInspector
import android.webkit.WebView
import androidx.activity.ComponentActivity
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import team.oranges.tao.core.TaoIdentity
import java.io.ByteArrayOutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.concurrent.thread

/** docs/client.md "Link previews" in the app itself: the repository against a broker on this device, the fetcher against a site on it. */
@RunWith(AndroidJUnit4::class)
class TaoLinkPreviewAndroidTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val broker = TaoFakeBroker()
    private val identity = TaoIdentity.importRawJson("""{"version":"v1","signing_private_key":"IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE","encryption_private_key":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"}""")
    private val me = identity.publicIdentity()
    private val store = TaoIdentityStore(TaoAccountScope.primary(context))
    private lateinit var repository: TaoRepository

    /** The web: `host/path` → type and body, and what was asked of it. */
    private val site = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
    private val pages = ConcurrentHashMap<String, Pair<String, ByteArray>>()
    private val asked = CopyOnWriteArrayList<String>()
    private val fetcher = TaoLinkFetcher(TaoGuardedHttp(resolve = { listOf(InetAddress.getByName("93.184.215.14")) },
        connect = { _, _, line -> Socket(site.inetAddress, site.localPort).also(line::hold) }))

    private fun picture(width: Int, height: Int, color: Int = Color.RED, format: Bitmap.CompressFormat = Bitmap.CompressFormat.PNG): ByteArray {
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888).apply { eraseColor(color) }
        return ByteArrayOutputStream().also { bitmap.compress(format, 90, it); bitmap.recycle() }.toByteArray()
    }

    private fun clean() {
        store.removeIdentity()
        store.saveAccountSettings(me.accountId, "")
        context.getDatabasePath("tao.db").parentFile!!.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
        TaoLinkPreviewCache.directoryOf(context.cacheDir).deleteRecursively()
    }

    @Before fun setUp() {
        if (Build.VERSION.SDK_INT >= 33) InstrumentationRegistry.getInstrumentation().uiAutomation.grantRuntimePermission(context.packageName, Manifest.permission.POST_NOTIFICATIONS)
        clean()
        thread(isDaemon = true) {
            while (!site.isClosed) {
                val socket = try { site.accept() } catch (_: Exception) { break }
                try {
                    val head = socket.getInputStream().bufferedReader().let { reader -> generateSequence { reader.readLine()?.takeIf(String::isNotEmpty) }.toList() }
                    val at = head.first { it.startsWith("Host: ") }.removePrefix("Host: ") + head[0].split(' ')[1]
                    asked += at
                    val (type, body) = pages[at] ?: ("" to ByteArray(0))
                    socket.getOutputStream().write("HTTP/1.1 ${if (type.isEmpty()) 404 else 200} X\r\nContent-Type: $type\r\nContent-Length: ${body.size}\r\n\r\n".toByteArray() + body)
                } catch (_: Exception) { } finally { socket.close() }
            }
        }
        pages["example.org/post"] = "text/html" to "<head><title>A fine post</title><meta property='og:image' content='/wide.png'></head>".toByteArray()
        pages["example.org/wide.png"] = "image/png" to picture(1200, 600)
        pages["www.youtube.com/oembed?format=json&url=https://www.youtube.com/watch?v=aqz-KE-bpKQ"] = "application/json" to """{"title":"Big Buck Bunny","author_name":"Blender"}""".toByteArray()
        pages["i.ytimg.com/vi/aqz-KE-bpKQ/mqdefault.jpg"] = "image/jpeg" to picture(320, 180, Color.BLUE, Bitmap.CompressFormat.JPEG)
        store.saveServerUrl(broker.url); store.saveIdentity(identity)
    }

    @After fun tearDown() {
        if (::repository.isInitialized) runBlocking { repository.setForeground(false); repository.closeChat() }
        broker.close(); site.close(); clean(); identity.close()
    }

    /** The account open on Saved Messages; `historyRead` as if an earlier launch read its history. */
    private fun open(historyRead: Boolean = true): TaoRepository {
        if (historyRead) store.saveAccountSettings(me.accountId, TaoAccountSettings.encode(emptyMap(), false, historyRead = true))
        repository = TaoRepository(TaoAccountScope.primary(context), linkFetcher = fetcher)
        runBlocking { repository.initialize(); repository.openChat(me.accountId) }
        return repository
    }
    private val sent get() = repository.state.value.openMessages
    private val outbox get() = TaoLocalStore(context, TaoStoreScope.database(context.getDatabasePath("tao.db"), broker.url, me.accountId).path).use { it.outbox() }

    @Test fun nothingIsPreviewedBeforeTheAccountsHistoryWasReadHere() = runBlocking<Unit> {
        open(historyRead = false)
        assertFalse(repository.linkPreviews.enabled)
        // A broker that cannot give the history yet leaves it so; one that can turns previews on, for later launches too.
        repository.setForeground(true)
        withTimeout(20_000) { while (broker.requests.isEmpty()) kotlinx.coroutines.delay(50) }
        assertFalse(repository.linkPreviews.enabled)
        broker.answer = { request ->
            when {
                request.path == "/v1/server-info" -> null
                request.path == "/v1/we" || request.path.startsWith("/v1/groups") -> TaoFakeBroker.Answer(404, "{}")
                request.path.startsWith("/v1/history") -> TaoFakeBroker.Answer(200, """{"items":[],"messages":[]}""")
                else -> TaoFakeBroker.Answer(200, "{}")
            }
        }
        withTimeout(40_000) { while (!repository.linkPreviews.enabled) kotlinx.coroutines.delay(50) }
        assertTrue(TaoAccountSettings.decode(store.accountSettings(me.accountId)).historyRead)
    }

    @Test fun theSendersWordGoesOutIsKeptAndIsForwarded() = runBlocking<Unit> {
        open()
        repository.sendMessage("https://example.org/post", noLinkPreview = true)
        repository.sendMessage("https://example.org/other")
        assertEquals(listOf(true, false), sent.map { it.noLinkPreview })
        assertEquals(listOf(false, null), outbox.map { JSONObject(it.payloadJson!!).opt("link_preview") })
        repository.forwardMessage(sent.first(), me.accountId)
        assertEquals(listOf(true, false, true), sent.map { it.noLinkPreview })
        repository.closeChat()
        open()
        assertEquals(listOf(true, false, true), sent.map { it.noLinkPreview })
    }

    @Test fun switchedOffPreviewsLeaveNothingAndTheOtherDevicesHearOfIt() = runBlocking<Unit> {
        open()
        val previews = repository.linkPreviews
        previews.load("https://example.org/post")
        val picture = checkNotNull(previews.get("https://example.org/post")?.image)
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }.also { BitmapFactory.decodeByteArray(picture, 0, picture.size, it) }
        assertEquals(listOf("image/jpeg", 600, 300), listOf(bounds.outMimeType, bounds.outWidth, bounds.outHeight))
        val directory = TaoLinkPreviewCache.directoryOf(context.cacheDir)
        assertEquals(1, directory.list()?.size)

        repository.setAccountSwitch(TaoAccountSettings.LINK_PREVIEWS, false)
        assertFalse(repository.state.value.linkPreviews)
        assertFalse(directory.exists())
        assertNull(previews.get("https://example.org/post"))
        asked.clear()
        previews.load("https://example.org/post")
        assertTrue(asked.isEmpty())
        assertEquals(listOf(TaoOutboxEntry.SYNC), outbox.map { it.role })
        // Kept across a launch; YouTube's switch is its own.
        repository.closeChat()
        repository = TaoRepository(TaoAccountScope.primary(context), linkFetcher = fetcher)
        repository.initialize()
        assertEquals(listOf(false, true), repository.state.value.run { listOf(linkPreviews, youtubeInApp) })
        assertFalse(repository.linkPreviews.enabled)

        repository.setAccountSwitch(TaoAccountSettings.LINK_PREVIEWS, true)
        repository.linkPreviews.load("https://example.org/post")
        assertTrue(directory.exists())
        repository.clearLocalHistory()
        assertFalse(directory.exists())
        assertNull(repository.linkPreviews.get("https://example.org/post"))
    }

    @Test fun picturesAreWrittenAgainSmallerAndTooLargeOnesRefused() = runBlocking<Unit> {
        assertEquals(listOf("image/png", 1600, 400), taoReencodePicture(picture(3200, 800, Color.TRANSPARENT), 1600, keepsAlpha = true)?.run { listOf(mimeType, width, height) })
        assertEquals("image/jpeg", taoReencodePicture(picture(20, 10, Color.TRANSPARENT), 600, keepsAlpha = false)?.mimeType)
        assertEquals(listOf(20, 10), taoReencodePicture(picture(20, 10), 600, keepsAlpha = false)?.run { listOf(width, height) })
        assertNull(taoReencodePicture(picture(8001, 1), 600, keepsAlpha = false))
        assertNotNull(taoReencodePicture(picture(8000, 1), 600, keepsAlpha = false))
        assertNull(taoReencodePicture("<svg/>".toByteArray(), 600, keepsAlpha = false))
    }

    // MARK: On screen

    private fun show() = compose.setContent { TaoTheme(null) { TaoApp(repository) } }
    private fun text(id: Int, vararg arguments: Any) = context.getString(id, *arguments)
    private fun described(label: String) = compose.onAllNodes(hasContentDescription(label)).fetchSemanticsNodes().size
    private fun awaitDescribed(label: String, count: Int = 1) = compose.waitUntil(15_000) { described(label) == count }
    private fun write(message: String) = compose.onNode(hasSetTextAction()).performTextInput(message)

    @Test fun aMessagesCardComesUnderItAndAClosedStripSendsNone() {
        open()
        val card = text(R.string.link_preview_a11y, "A fine post", "example.org")
        show()
        // The strip over the field, for this link; then the same link's card in the bubble it was sent in.
        write("Look https://example.org/post")
        compose.waitUntil(15_000) { compose.onAllNodes(hasText("A fine post")).fetchSemanticsNodes().size == 1 }
        compose.onNodeWithContentDescription(text(R.string.send)).performClick()
        awaitDescribed(card)
        assertEquals(0, described(text(R.string.link_preview_remove)))
        assertEquals("one fetch for the strip, the card and what comes after", 1, asked.count { it == "example.org/post" })

        write("Again https://example.org/post")
        awaitDescribed(text(R.string.link_preview_remove))
        compose.onNodeWithContentDescription(text(R.string.link_preview_remove)).performClick()
        awaitDescribed(text(R.string.link_preview_remove), 0)
        compose.onNodeWithContentDescription(text(R.string.send)).performClick()
        compose.waitUntil(15_000) { sent.size == 2 }
        assertEquals(listOf(false, true), sent.map { it.noLinkPreview })
        compose.waitForIdle()
        assertEquals(1, described(card))

        // The ✕ was for that message only.
        write("Third https://example.org/post")
        awaitDescribed(text(R.string.link_preview_remove))
    }

    @Test fun theSwitchTakesTheCardsAway() {
        open()
        runBlocking { repository.sendMessage("https://example.org/post") }
        show()
        val card = text(R.string.link_preview_a11y, "A fine post", "example.org")
        awaitDescribed(card)
        runBlocking { repository.setAccountSwitch(TaoAccountSettings.LINK_PREVIEWS, false) }
        awaitDescribed(card, 0)
    }

    @Test fun aRemotePictureWaitsForItsTap() {
        pages["img.example.org/a.png"] = "image/png" to picture(400, 200)
        open()
        runBlocking { repository.sendMessage("![Chart](https://img.example.org/a.png)"); repository.sendMessage("![Inside](https://192.168.1.1/a.png)") }
        show()
        val chip = text(R.string.image_show_remote, "img.example.org")
        compose.waitUntil(15_000) { compose.onAllNodes(hasText(chip)).fetchSemanticsNodes().size == 1 }
        assertTrue(asked.isEmpty())
        compose.onNodeWithText(chip).performClick()
        awaitDescribed(text(R.string.image_open, "Chart"))
        compose.onNodeWithText(text(R.string.image_show_remote, "192.168.1.1")).performClick()
        compose.waitUntil(15_000) { compose.onAllNodes(hasText(text(R.string.image_unavailable))).fetchSemanticsNodes().size == 1 }
        assertEquals(listOf("img.example.org/a.png"), asked.toList())
    }

    /** A web view without profiles shares its cookies with the Mini Apps: no player there, the video opens outside. */
    @Test fun withoutAProfileOfItsOwnThereIsNoPlayer() {
        val outside = mutableListOf<Intent>()
        val recording = object : ContextWrapper(context) { override fun startActivity(intent: Intent) { outside += intent } }
        val system = object : UriHandler { override fun openUri(uri: String) = error("not a web link: $uri") }
        val url = "https://youtu.be/aqz-KE-bpKQ"
        TaoLinkOpener(recording, system, null) { false }.run {
            assertFalse(canWatch(url)); openUri(url)
            assertNull(playing); assertEquals(listOf(url), outside.map { it.dataString })
        }
        TaoLinkOpener(recording, system, null) { true }.run { assertTrue(canWatch(url)); openUri(url); assertEquals(url, playing?.url) }
        assertEquals(1, outside.size)
    }

    @Test fun aVideoPlaysInTheAppAndItsMenuOffersIt() {
        // Without a profile of its own the video opens in YouTube, which the tests above cover.
        org.junit.Assume.assumeTrue("the web view has no profiles", taoHasYouTubePlayer())
        open()
        runBlocking { repository.sendMessage("https://youtu.be/aqz-KE-bpKQ?t=90") }
        show()
        val card = text(R.string.youtube_a11y, "Big Buck Bunny")
        awaitDescribed(card)
        compose.onNodeWithContentDescription(card).performTouchInput { longClick() }
        compose.onNodeWithText(text(R.string.link_open_browser)).performScrollTo()
        compose.onNodeWithText(text(R.string.youtube_watch)).performScrollTo().performClick()
        compose.waitUntil(15_000) { compose.onAllNodes(hasText(text(R.string.youtube_open))).fetchSemanticsNodes().size == 1 }
        assertEquals(1, compose.onAllNodes(hasText("Blender")).fetchSemanticsNodes().size)
        // A web view that wraps its content gives YouTube's frame no height: sound, and no picture.
        if (Build.VERSION.SDK_INT >= 29) InstrumentationRegistry.getInstrumentation().runOnMainSync {
            fun web(view: View): WebView? = view as? WebView ?: (view as? ViewGroup)?.let { group -> (0 until group.childCount).firstNotNullOfOrNull { web(group.getChildAt(it)) } }
            val player = checkNotNull(WindowInspector.getGlobalWindowViews().firstNotNullOfOrNull(::web))
            assertEquals(ViewGroup.LayoutParams.MATCH_PARENT, player.layoutParams.height)
        }
        compose.onNodeWithContentDescription(text(R.string.close)).performClick()
        compose.waitUntil(15_000) { compose.onAllNodes(hasText(text(R.string.youtube_open))).fetchSemanticsNodes().isEmpty() }
        // With the account's switch off the menu does not offer it.
        runBlocking { repository.setAccountSwitch(TaoAccountSettings.YOUTUBE_IN_APP, false) }
        compose.onNodeWithContentDescription(card).performTouchInput { longClick() }
        compose.onNodeWithText(text(R.string.link_open_browser)).performScrollTo()
        assertEquals(0, compose.onAllNodes(hasText(text(R.string.youtube_watch))).fetchSemanticsNodes().size)
    }
}
