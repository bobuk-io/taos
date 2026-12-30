package team.oranges.tao

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Shader
import android.util.Base64
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File

/**
 * The Walkie-Talkie's tiles drawn (docs/client-ui.md §4.19 "Tiles"): a photo, a file, a link and a
 * card arrive in that order and show newest on top, and the card opens with its whole text and its
 * buttons. With the instrumentation argument `walkieScreenshots true` it also leaves two screenshots
 * in the app's files directory.
 */
class TaoWalkieTilesUiTest {
    // Before the rule starts its activity: no FLAG_SECURE, so the screenshots are not blank.
    init { TaoAppLock.hermetic = true }

    @get:Rule val compose = createComposeRule()
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val screenshots = InstrumentationRegistry.getArguments().getString("walkieScreenshots") == "true"

    private fun photo(): String {
        val bitmap = Bitmap.createBitmap(640, 400, Bitmap.Config.ARGB_8888)
        Canvas(bitmap).drawRect(0f, 0f, 640f, 400f, Paint().apply {
            shader = LinearGradient(0f, 0f, 0f, 400f, 0xFF9EC9DD.toInt(), 0xFFE9DFC0.toInt(), Shader.TileMode.CLAMP)
        })
        val png = ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
        return Base64.encodeToString(png, Base64.URL_SAFE or Base64.NO_WRAP)
    }

    private fun screenshot(name: String) {
        if (!screenshots) return
        // The photo decodes off the main thread.
        Thread.sleep(1500)
        compose.waitForIdle()
        val shot = InstrumentationRegistry.getInstrumentation().uiAutomation.takeScreenshot() ?: return
        File(context.filesDir, name).outputStream().use { shot.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }

    @Test fun theTilesShowNewestOnTopAndACardOpensWithItsButtons() {
        val wika = "wika-ui"
        fun arrival(id: String, sentAt: Long, text: String = "", attachments: List<TaoAttachment> = emptyList()) =
            TaoMessage(id, wika, text, sentAt, sentAt, false, "received", attachments = attachments)
        val messages = listOf(
            arrival("photo", 1, attachments = listOf(TaoAttachment("image", "Warnemünde.png", "image/png", data = photo()))),
            arrival("pdf", 2, attachments = listOf(TaoAttachment("file", "Timetable.pdf", "application/pdf", data = "JVBERi0xLjQK"))),
            arrival("link", 3, "[Deutsche Bahn: Berlin → Rostock](https://www.bahn.de/)"),
            arrival("card", 4, "**Tomorrow in Berlin**\nSunny, 14°, a light west wind.\nNo umbrella needed.\n:::[Hourly] [Weekend]"),
            // Words alone are read aloud, never shown.
            arrival("words", 5, "See you there")
        )
        var artifacts = emptyList<TaoWalkieArtifact>()
        messages.forEach { message -> taoWalkieArtifact(message, wika)?.let { artifacts = taoWalkieAdding(artifacts, it) } }
        val repository = TaoRepository(TaoAccountScope.primary(context))
        compose.setContent {
            TaoTheme(null) {
                Box(Modifier.fillMaxSize().background(TaoTheme.colors.paper).padding(24.dp)) {
                    TaoWalkieTileList(artifacts, messages, repository, onError = {})
                }
            }
        }
        compose.waitUntil(5000) { compose.onAllNodes(androidx.compose.ui.test.hasContentDescription("Warnemünde.png")).fetchSemanticsNodes().isNotEmpty() }
        val card = compose.onNodeWithText("Tomorrow in Berlin").assertIsDisplayed().fetchSemanticsNode().boundsInRoot.top
        val link = compose.onNodeWithText("Deutsche Bahn: Berlin → Rostock").assertIsDisplayed().fetchSemanticsNode().boundsInRoot.top
        val file = compose.onNodeWithText("Timetable.pdf").assertIsDisplayed().fetchSemanticsNode().boundsInRoot.top
        compose.onNodeWithText("www.bahn.de").assertIsDisplayed()
        assertTrue("the newest is on top: card $card, link $link, file $file", card < link && link < file)
        assertTrue(compose.onAllNodes(androidx.compose.ui.test.hasText("See you there")).fetchSemanticsNodes().isEmpty())
        screenshot("walkie-tiles.png")

        compose.onNodeWithText("Tomorrow in Berlin").performClick()
        compose.waitUntil(5000) { compose.onAllNodes(androidx.compose.ui.test.hasText(context.getString(R.string.done))).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("No umbrella needed.", substring = true, useUnmergedTree = true)
        screenshot("walkie-card.png")
        compose.onNodeWithText(context.getString(R.string.done)).performClick()
    }
}
