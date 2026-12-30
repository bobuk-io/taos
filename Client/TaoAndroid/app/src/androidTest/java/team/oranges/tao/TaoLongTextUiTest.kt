package team.oranges.tao

import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasScrollToIndexAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToIndex
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.sp
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File

/**
 * Long messages on the chat screen (docs/client-ui.md §4.9.2): folded, opened and folded again where the person reads, from a
 * store seeded here (no server). With `-e longTextScreenshots true` the looks are saved in the app's files as `long-*.png`.
 */
class TaoLongTextUiTest {
    init { TaoAppLock.hermetic = true }

    @get:Rule val compose = createComposeRule()
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val server = "https://127.0.0.1:9"
    private val screenshots = InstrumentationRegistry.getArguments().getString("longTextScreenshots") == "true"
    private val identity = TaoIdentity.generate()
    private val me = identity.publicIdentity()
    private val boris = TaoIdentity.generate().publicIdentity()
    private val contact = TaoContact(boris.accountId, "Boris", boris.encryptionPublicKey, boris.signingPublicKey, "person")
    private lateinit var repository: TaoRepository
    private var state by mutableStateOf(TaoAppState(""))
    private var shown by mutableStateOf(true)

    private val more = context.getString(R.string.long_text_more)
    private val less = context.getString(R.string.long_text_less)
    private val first = "First words"
    private val end = "The last words"
    private val now = System.currentTimeMillis()
    private fun message(index: Int, text: String, outgoing: Boolean = false, streaming: Boolean = false) =
        TaoMessage("m$index", contact.accountId, text, now - 3_600_000 + index * 1_000L, index.toLong(), outgoing, if (outgoing) "sent" else "received", streaming = streaming)
    private fun short(range: IntRange) = range.map { message(it, "Short message $it") }
    /** Longer than any screen, with Markdown in it; its end is far enough down for a tap to miss a clipped bubble's children. */
    private val long = "**$first**\n\n" + (1..300).joinToString("\n\n") { "Paragraph $it of a long message" } + "\n\n$end"

    private fun clean() { context.getDatabasePath("tao.db").parentFile?.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() } }

    @Before fun setUp() {
        if (android.os.Build.VERSION.SDK_INT >= 33) InstrumentationRegistry.getInstrumentation().uiAutomation
            .grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
        clean()
        val store = TaoIdentityStore(TaoAccountScope.primary(context))
        store.saveServerUrl(server); store.saveIdentity(identity)
        store.saveProfileName(me.accountId, "Anna")
    }

    @After fun tearDown() {
        TaoAppearance.preferences(context).edit().clear().commit()
        clean()
    }

    private fun seed(messages: List<TaoMessage>) {
        TaoLocalStore(context, TaoStoreScope.database(context.getDatabasePath("tao.db"), server, me.accountId).path).use { store ->
            store.commit(TaoChatChanges(contacts = listOf(TaoContact(me.accountId, "Saved Messages", me.encryptionPublicKey, me.signingPublicKey, "system"), contact),
                messages = messages))
        }
        repository = TaoRepository(TaoAccountScope.primary(context))
        runBlocking { repository.initialize() }
    }

    /** The chat screen over a state of this test's own. */
    private fun show(messages: List<TaoMessage>) {
        seed(messages)
        state = TaoAppState(server, accountId = me.accountId, ready = true, contacts = listOf(contact), openChatId = contact.accountId,
            openMessages = messages, historyLoaded = true, online = true)
        compose.setContent { TaoTheme(null) { if (shown) TaoChatScreen(state, repository) { } } }
        compose.waitForIdle()
    }

    private fun button(label: String) = compose.onNode(hasText(label) and hasClickAction())
    private fun count(matcher: SemanticsMatcher) = compose.onAllNodes(matcher, useUnmergedTree = true).fetchSemanticsNodes().size
    /** The text of the folded message: one node, which says all of it. */
    private val folded = hasText(first, substring = true) and hasText(end, substring = true)
    private val opened = hasText(end) and !hasText(first, substring = true)
    private fun top(matcher: SemanticsMatcher) = compose.onNode(matcher, useUnmergedTree = true).fetchSemanticsNode().positionInRoot.y
    private val fiveLines get() = with(compose.density) { 21.sp.toPx() * 5 }
    private fun list() = compose.onNode(hasScrollToIndexAction())

    @Test fun aLongMessageShowsFiveLinesAndOpensWithItsFirstLineInPlace() {
        // More than any screen holds: a chat shorter than the screen stands at its bottom and can only grow upward.
        show(short(1..80) + message(81, long))
        // Five lines are drawn, and a screen reader has the whole text.
        assertEquals(fiveLines, compose.onNode(folded, useUnmergedTree = true).fetchSemanticsNode().size.height.toFloat(), 1f)
        assertEquals(0, count(hasText(less)))
        val before = top(folded)
        button(more).performClick()
        compose.waitForIdle()
        assertEquals(0, count(folded))
        assertEquals("the first line stays", before, top(hasText(first)), 1.5f)
        // It stopped following the chat's end: a new message does not take the text away.
        state = state.copy(openMessages = state.openMessages + message(82, "And one more"))
        compose.waitForIdle()
        assertEquals("a new message moves nothing", before, top(hasText(first)), 1.5f)
        // Folded from its end, its beginning comes back into view.
        list().performScrollToIndex(0)
        compose.waitForIdle()
        assertEquals(1, count(opened))
        button(less).performClick()
        compose.waitForIdle()
        assertTrue("the beginning is on screen: ${top(folded)}", top(folded) > 0)
        assertEquals(fiveLines, compose.onNode(folded, useUnmergedTree = true).fetchSemanticsNode().size.height.toFloat(), 1f)
        button(more).assertExists()
    }

    @Test fun whatIsOpenStaysOpenOffScreenAndOutOfTheChat() {
        show(listOf(message(0, long)) + short(1..40))
        list().performScrollToIndex(40)
        button(more).performClick()
        compose.waitForIdle()
        list().performScrollToIndex(0)
        compose.waitForIdle()
        assertEquals("the row is gone", 0, count(hasText(less)))
        list().performScrollToIndex(40)
        compose.waitForIdle()
        button(less).assertExists()
        shown = false
        compose.waitForIdle()
        shown = true
        compose.waitForIdle()
        list().performScrollToIndex(40)
        compose.waitForIdle()
        button(less).assertExists()
        // An edit keeps it.
        state = state.copy(openMessages = state.openMessages.map { if (it.messageId == "m0") it.copy(text = "$long!", edited = true) else it })
        compose.waitForIdle()
        button(less).assertExists()
    }

    @Test fun aStreamedMessageIsNeverFoldedAndStaysOpenWhenItEnds() {
        show(short(1..3) + message(4, long, streaming = true))
        assertEquals(0, count(hasText(more)) + count(hasText(less)))
        assertEquals(1, count(opened))
        state = state.copy(openMessages = state.openMessages.map { it.copy(streaming = false) })
        compose.waitForIdle()
        assertEquals(0, count(folded))
        assertEquals(1, count(opened))
        button(less).assertExists()
    }

    @Test fun shortTextsAndTextsWithAnImageHaveNoButton() {
        show(listOf(message(1, "Hi"), message(2, long + "\n\n![cat](https://example.org/cat.png)")))
        assertEquals(0, count(hasText(more)) + count(hasText(less)))
    }

    @Test fun aLongPressOpensTheMenuAndCopyTakesTheWholeText() {
        show(short(1..3) + message(4, long))
        compose.onNode(folded, useUnmergedTree = true).performTouchInput { longClick() }
        compose.waitForIdle()
        compose.onNode(hasText(context.getString(R.string.copy)) and hasClickAction()).performClick()
        compose.waitForIdle()
        val clip = compose.runOnUiThread { context.getSystemService(ClipboardManager::class.java).primaryClip }
        assertEquals(long, clip?.getItemAt(0)?.text?.toString())
        assertEquals("still folded", 1, count(folded))
    }

    @Test fun theBubbleHasTheActionForAScreenReader() {
        show(short(1..3) + message(4, long))
        fun act(label: String) {
            val bubble = compose.onNode(SemanticsMatcher("action $label") { node ->
                node.config.getOrNull(SemanticsActions.CustomActions)?.any { it.label == label } == true && node.config.getOrNull(SemanticsProperties.Text) != null
            }).fetchSemanticsNode()
            compose.runOnUiThread { bubble.config[SemanticsActions.CustomActions].single { it.label == label }.action() }
            compose.waitForIdle()
        }
        act(more)
        assertFalse(count(folded) > 0)
        act(less)
        assertEquals(1, count(folded))
    }

    @Test fun aJumpOpensItsMessage() {
        seed(listOf(message(0, long)) + short(1..40))
        compose.setContent { TaoTheme(null) { TaoApp(repository) } }
        compose.waitUntil(15_000) { compose.onAllNodes(hasText("Boris")).fetchSemanticsNodes().isNotEmpty() }
        runBlocking { repository.openChatAt(contact.accountId, TaoMessageRef("m0", null)) }
        compose.waitUntil(10_000) { count(hasText(first)) == 1 }
        compose.waitForIdle()
        assertEquals(0, count(folded))
        assertTrue("its first line is on screen: ${top(hasText(first))}", top(hasText(first)) > 0)
    }

    @Test fun theLooksInLightAndDark() {
        if (!screenshots) return
        val mine = "Notes for the trip:\n\n" + (1..12).joinToString("\n") { "- item $it of my **list**, see https://example.org/$it" }
        show(short(1..2) + message(3, long.replace("Paragraph 1 of", "`Paragraph 1` of [this](https://example.org)")) + message(4, mine, outgoing = true) + message(5, "word ".repeat(120).trim()))
        for (mode in listOf(TaoAppearanceMode.LIGHT, TaoAppearanceMode.DARK)) {
            TaoAppearance.preferences(context).edit().putString(TaoAppearance.KEY_MODE, mode.key).commit()
            list().performScrollToIndex(0)
            screenshot("${mode.key}-folded")
            repository.setTextOpen("m4", true); repository.setTextOpen("m5", true)
            screenshot("${mode.key}-open")
            repository.setTextOpen("m4", false); repository.setTextOpen("m5", false)
        }
    }

    private fun screenshot(name: String) {
        compose.waitForIdle()
        Thread.sleep(800)
        val shot = InstrumentationRegistry.getInstrumentation().uiAutomation.takeScreenshot() ?: return
        File(context.filesDir, "long-$name.png").outputStream().use { shot.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }
}
