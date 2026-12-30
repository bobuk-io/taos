package team.oranges.tao

import android.content.Context
import android.graphics.Bitmap
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import team.oranges.tao.core.TaoIdentity
import java.io.File

/**
 * Colour themes on screen (docs/client-ui.md §2.10): a chat and Settings › Appearance in the house theme and in
 * Catppuccin Latte and Mocha, switched live through the preferences Settings writes, from a store seeded here (no
 * server). With `-e themeScreenshots true` each screen is saved in the app's files as `theme-*.png`.
 */
class TaoThemeScreensUiTest {
    init { TaoAppLock.hermetic = true }

    @get:Rule val compose = createComposeRule()
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val server = "https://127.0.0.1:9"
    private val screenshots = InstrumentationRegistry.getArguments().getString("themeScreenshots") == "true"

    private fun screenshot(name: String) {
        Thread.sleep(800)
        compose.waitForIdle()
        if (!screenshots) return
        val shot = InstrumentationRegistry.getInstrumentation().uiAutomation.takeScreenshot() ?: return
        File(context.filesDir, "theme-$name.png").outputStream().use { shot.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }

    @Test fun aChatAndAppearanceInTheHouseThemeAndCatppuccin() {
        if (android.os.Build.VERSION.SDK_INT >= 33) InstrumentationRegistry.getInstrumentation().uiAutomation
            .grantRuntimePermission(context.packageName, android.Manifest.permission.POST_NOTIFICATIONS)
        val anna = TaoIdentity.generate()
        val me = anna.publicIdentity()
        val boris = TaoIdentity.generate().publicIdentity()
        val now = System.currentTimeMillis()
        val messages = listOf(
            TaoMessage("m1", boris.accountId, "Morning! Are we still on for the walk?", now - 600_000, 1, false, "received"),
            TaoMessage("m2", boris.accountId, "Yes — **10:30** at the park gate. Bring `tea`.", now - 540_000, 2, true, "sent"),
            TaoMessage("m3", boris.accountId, "Perfect, see you there 🌿\nhttps://example.org/map", now - 470_000, 3, false, "received"))
        val identityStore = TaoIdentityStore(TaoAccountScope.primary(context))
        val preferences = TaoAppearance.preferences(context)
        fun clean() {
            context.getDatabasePath("tao.db").parentFile?.listFiles()?.filter { it.name.startsWith("tao") }?.forEach { it.delete() }
            preferences.edit().clear().commit()
        }
        fun appearance(mode: TaoAppearanceMode, theme: String, dark: String? = null) {
            preferences.edit().putString(TaoAppearance.KEY_MODE, mode.key).putString(TaoAppearance.KEY_THEME, theme).apply {
                if (dark != null) putString(TaoAppearance.KEY_DARK_PREFIX + theme, dark)
            }.commit()
            compose.waitForIdle()
        }
        try {
            clean()
            identityStore.saveServerUrl(server); identityStore.saveIdentity(anna)
            identityStore.saveProfileName(me.accountId, "Anna")
            TaoLocalStore(context, TaoStoreScope.database(context.getDatabasePath("tao.db"), server, me.accountId).path).use { store ->
                store.commit(TaoChatChanges(
                    contacts = listOf(TaoContact(me.accountId, "Saved Messages", me.encryptionPublicKey, me.signingPublicKey, "system"),
                        TaoContact(boris.accountId, "Boris", boris.encryptionPublicKey, boris.signingPublicKey, "person")),
                    messages = messages))
            }
            val repository = TaoRepository(TaoAccountScope.primary(context))
            compose.setContent { TaoTheme(null) { TaoApp(repository) } }
            compose.waitUntil(15_000) { compose.onAllNodesWithText("Boris").fetchSemanticsNodes().isNotEmpty() }
            val looks = listOf(
                Triple("taos-light", TaoAppearanceMode.LIGHT, "taos"),
                Triple("taos-dark", TaoAppearanceMode.DARK, "taos"),
                Triple("latte", TaoAppearanceMode.LIGHT, "catppuccin"),
                Triple("mocha", TaoAppearanceMode.DARK, "catppuccin"))
            for ((name, mode, theme) in looks) {
                appearance(mode, theme)
                runBlocking { repository.openChat(boris.accountId) }
                compose.waitUntil(10_000) { compose.onAllNodesWithText("Morning! Are we still on for the walk?").fetchSemanticsNodes().isNotEmpty() }
                screenshot("$name-chat")
                runBlocking { repository.closeChat() }
                compose.onAllNodesWithText(context.getString(R.string.tab_settings)).onFirst().performClick()
                compose.onAllNodesWithText(context.getString(R.string.appearance_theme)).onFirst().performClick()
                compose.waitUntil(5_000) { compose.onAllNodesWithText("Catppuccin").fetchSemanticsNodes().isNotEmpty() }
                screenshot("$name-appearance")
                // A dark variant's chip chooses it, live: Frappé in dark mode.
                if (name == "mocha") {
                    // Below the fold on a small phone: a tap lands only on what is on screen.
                    compose.onNodeWithText("Frappé").performScrollTo().performClick()
                    compose.waitForIdle()
                    assertEquals("frappe", TaoAppearance.read(preferences).darkVariant("catppuccin"))
                    screenshot("frappe-appearance")
                }
                // Back to the chats: the appearance page's back arrow, then the Chats tab.
                compose.onAllNodesWithContentDescription(context.getString(R.string.back)).onFirst().performClick()
                compose.waitForIdle()
                compose.onAllNodesWithText(context.getString(R.string.tab_chats)).onFirst().performClick()
            }
        } finally {
            clean()
        }
    }
}
