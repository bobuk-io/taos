package team.oranges.tao

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** docs/client-ui.md §2.10: the appearance is kept on this device, a dark variant remembered per theme. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TaoAppearanceStorageTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private fun read() = TaoAppearance.read(TaoAppearance.preferences(context))

    @Test fun nothingChosenIsSystemAndTheHouseTheme() {
        val choice = read()
        assertEquals(TaoAppearanceMode.SYSTEM, choice.mode)
        assertNull(choice.themeId)
        assertTrue(choice.darkVariants.isEmpty())
    }

    @Test fun theModeAndTheThemeAreKept() {
        TaoAppearance.setMode(context, TaoAppearanceMode.DARK)
        TaoAppearance.setTheme(context, "nord")
        assertEquals(TaoAppearanceChoice(TaoAppearanceMode.DARK, "nord"), read())
        TaoAppearance.setMode(context, TaoAppearanceMode.LIGHT)
        assertEquals(TaoAppearanceMode.LIGHT, read().mode)
    }

    @Test fun aDarkVariantIsRememberedPerThemeAndChoosesItsTheme() {
        TaoAppearance.setDarkVariant(context, "catppuccin", "frappe")
        TaoAppearance.setDarkVariant(context, "tokyo-night", "moon")
        assertEquals("tokyo-night", read().themeId)
        TaoAppearance.setTheme(context, "catppuccin")
        val choice = read()
        assertEquals("catppuccin", choice.themeId)
        assertEquals("frappe", choice.darkVariant("catppuccin"))
        assertEquals("moon", choice.darkVariant("tokyo-night"))
        assertNull(choice.darkVariant("nord"))
    }

    @Test fun theKeysItWatchesAreItsOwn() {
        assertTrue(TaoAppearance.watches(TaoAppearance.KEY_MODE))
        assertTrue(TaoAppearance.watches(TaoAppearance.KEY_THEME))
        assertTrue(TaoAppearance.watches(TaoAppearance.KEY_DARK_PREFIX + "nord"))
        assertTrue(!TaoAppearance.watches(TaoMessageTextSize.KEY))
    }

    @Test fun theAppearanceIsInTheUiPreferencesTheWipeClears() {
        TaoAppearance.setTheme(context, "dracula")
        assertEquals("dracula", context.getSharedPreferences("tao-ui", Context.MODE_PRIVATE).getString(TaoAppearance.KEY_THEME, null))
    }
}
