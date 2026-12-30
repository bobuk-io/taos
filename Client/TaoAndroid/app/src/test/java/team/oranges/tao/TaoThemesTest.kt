package team.oranges.tao

import androidx.compose.ui.graphics.Color
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** docs/client-ui.md §2.10: themes.json as the app reads it, and the derivation every client shares. */
class TaoThemesTest {
    /** The one source, as the build copies it into the assets (unit tests run in app/). */
    private val catalogue = TaoThemeCatalogue.parse(File("../../../docs/themes.json").readText())

    private fun variant(theme: String, id: String): TaoThemeVariant =
        catalogue.find(theme).let { t -> (t.light + t.dark).first { it.id == id } }

    private val allVariants get() = catalogue.themes.flatMap { it.light + it.dark }

    /** A theme may give the incoming bubble and the unread badge colours of their own; the others keep the card and the accent. */
    @Test fun aThemeMayColourTheIncomingBubbleAndTheBadge() {
        fun colour(rgb: Long) = androidx.compose.ui.graphics.Color(0xFF000000 or rgb)
        val bauhaus = catalogue.find("bauhaus")
        val light = taoThemeColors(bauhaus.light[0].palette, dark = false)
        assertEquals(listOf(colour(0xFFD500), colour(0xFFFFFF), colour(0xE2001A), colour(0xFFFFFF)),
            listOf(light.messageFill, light.incomingBubble, light.badgeFill, light.onBadge))
        assertEquals(colour(0x0048BA), taoThemeColors(bauhaus.dark[0].palette, dark = true).messageFill)
        val plain = taoThemeColors(catalogue.find("nord").light[0].palette, dark = false)
        assertEquals(listOf(plain.incomingBubble, plain.accentFill, plain.onAccent), listOf(plain.messageFill, plain.badgeFill, plain.onBadge))
    }

    @Test fun themesJsonHasTheHouseThemeAndNineteenOthers() {
        assertEquals("taos", catalogue.defaultId)
        assertEquals(
            listOf("taos", "wuxing", "xuanmo", "qingci", "qinglu", "bauhaus",
                "catppuccin", "dracula", "nord", "gruvbox", "solarized", "tokyo-night", "rose-pine", "one", "github",
                "everforest", "kanagawa", "ayu", "monokai", "night-owl"),
            catalogue.themes.map { it.id }
        )
        val house = catalogue.themes.first()
        assertTrue(house.house)
        assertEquals("TaoS", house.name)
        assertTrue(house.light.isEmpty() && house.dark.isEmpty())
        for (theme in catalogue.themes.drop(1)) {
            assertFalse(theme.id, theme.house)
            assertTrue(theme.id, theme.light.isNotEmpty() && theme.dark.isNotEmpty())
            assertEquals(theme.id, (theme.light + theme.dark).size, (theme.light + theme.dark).map { it.id }.toSet().size)
        }
        val catppuccin = catalogue.find("catppuccin")
        assertEquals(listOf("latte"), catppuccin.light.map { it.id })
        assertEquals(listOf("mocha", "macchiato", "frappe"), catppuccin.dark.map { it.id })
        assertEquals("Frappé", catppuccin.dark.last().name)
        assertEquals(0x1e1e2e, catppuccin.dark.first().palette.bg)
        assertEquals(0xcba6f7, catppuccin.dark.first().palette.primary)
    }

    @Test fun anUnknownThemeIsTheDefaultOne() {
        assertEquals("taos", catalogue.find("no-such-theme").id)
        assertEquals("taos", catalogue.find(null).id)
        assertEquals("nord", catalogue.find("nord").id)
    }

    @Test fun aThemeWithoutBothListsIsLeftOutAndABrokenFileIsRefused() {
        val json = """{"version":1,"default":"taos","themes":[{"id":"taos","name":"TaoS","house":true,"light":[],"dark":[]},
            {"id":"half","name":"Half","light":[],"dark":[]}]}"""
        assertEquals(listOf("taos"), TaoThemeCatalogue.parse(json).themes.map { it.id })
        assertTrue(runCatching { TaoThemeCatalogue.parse("""{"themes":[]}""") }.isFailure)
        assertTrue(runCatching { TaoThemeCatalogue.parse("""{"themes":[{"id":"x","name":"X","light":[{"id":"a","name":"A","palette":{"bg":"#fff"}}],"dark":[]}]}""") }.isFailure)
        assertEquals(listOf("taos"), TaoThemeCatalogue.HOUSE_ONLY.themes.map { it.id })
    }

    @Test fun theDarkVariantIsTheChosenOneElseTheFirst() {
        val catppuccin = catalogue.find("catppuccin")
        assertEquals("latte", catppuccin.variant(dark = false, chosenDark = "frappe")?.id)
        assertEquals("frappe", catppuccin.variant(dark = true, chosenDark = "frappe")?.id)
        assertEquals("mocha", catppuccin.variant(dark = true, chosenDark = null)?.id)
        assertEquals("mocha", catppuccin.variant(dark = true, chosenDark = "gone")?.id)
        assertNull(catalogue.find("taos").variant(dark = true))
    }

    @Test fun colourArithmeticIsWcag() {
        assertEquals(21.0, TaoColourMath.contrast(0xFFFFFF, 0x000000), 1e-9)
        assertEquals(1.0, TaoColourMath.contrast(0x365A46, 0x365A46), 1e-9)
        // §2.1 measures white on the house accent at 7.76.
        assertEquals(7.76, TaoColourMath.contrast(0xFFFFFF, 0x365A46), 0.01)
        assertEquals(0x808080, TaoColourMath.mix(0x000000, 0xFFFFFF, 0.5))
        assertEquals(0x1e1e2e, TaoColourMath.mix(0x1e1e2e, 0xcba6f7, 0.0))
        assertEquals("#cba6f7", TaoColourMath.hex(TaoColourMath.parse("#CBA6F7")))
    }

    /** Reference values for the same palettes: the clients must agree. */
    @Test fun theDerivationMatchesTheWeb() {
        data class Expected(val accentText: Int, val onAccent: Int, val soft: Int, val secondary: Int, val danger: Int, val warning: Int, val success: Int)
        val cases = mapOf(
            ("catppuccin" to "latte") to Expected(0x8839ef, 0xffffff, 0xe1d7f4, 0x696c82, 0xd20f39, 0xa4753b, 0x429037),
            ("catppuccin" to "mocha") to Expected(0xcba6f7, 0x000000, 0x36314a, 0xa6adc8, 0xf38ba8, 0xf9e2af, 0xa6e3a1),
            ("solarized" to "light") to Expected(0x268bd2, 0x000000, 0xdfe7e1, 0x5f757c, 0xdc322f, 0x998123, 0x73882f),
            ("gruvbox" to "light") to Expected(0xaf3a03, 0xffffff, 0xf0d7ac, 0x766a5f, 0x9d0006, 0xa97017, 0x79740e),
            ("github" to "light") to Expected(0x0969da, 0xffffff, 0xddeafa, 0x656d76, 0xd1242f, 0x9a6700, 0x1a7f37),
            ("ayu" to "light") to Expected(0xcb804a, 0x000000, 0xfcece1, 0x6e747a, 0xe65050, 0x98805a, 0x718a33),
            ("dracula" to "dracula") to Expected(0xbd93f9, 0x000000, 0x3d3951, 0xa3a8c8, 0xff5555, 0xf1fa8c, 0x50fa7b)
        )
        for ((key, expected) in cases) {
            val t = TaoThemeTokens.of(variant(key.first, key.second).palette)
            val name = "${key.first}/${key.second}"
            assertEquals(name, expected, Expected(t.accentText, t.onAccent, t.softAccent, t.secondaryText, t.danger, t.warning, t.success))
        }
    }

    @Test fun everyVariantReadsAsTheRulesSay() {
        for (v in allVariants) {
            val p = v.palette
            val t = TaoThemeTokens.of(p)
            assertTrue("${v.id} accentText", TaoColourMath.contrast(t.accentText, p.bg) >= 3.0)
            assertTrue("${v.id} secondary", TaoColourMath.contrast(t.secondaryText, p.bg) >= 4.5)
            for (hue in listOf(t.danger, t.success, t.warning)) assertTrue("${v.id} hue", TaoColourMath.contrast(hue, p.bg) >= 3.5)
            // The best of the page, the text, white and black on the accent fill, and on the danger fill.
            val candidates = listOf(p.bg, p.text, TaoColourMath.WHITE, TaoColourMath.BLACK)
            assertEquals(v.id, candidates.maxOf { TaoColourMath.contrast(it, p.primary) }, TaoColourMath.contrast(t.onAccent, p.primary), 1e-9)
            assertEquals(v.id, candidates.maxOf { TaoColourMath.contrast(it, t.danger) }, TaoColourMath.contrast(t.onDanger, t.danger), 1e-9)
            assertEquals(v.id, TaoColourMath.mix(p.bg, p.primary, 0.14), t.softAccent)
            // A theme's own colour is kept wherever it already reads.
            if (TaoColourMath.contrast(p.primary, p.bg) >= 3.0) assertEquals(v.id, p.primary, t.accentText)
            if (TaoColourMath.contrast(p.subtext, p.bg) >= 4.5) assertEquals(v.id, p.subtext, t.secondaryText)
            assertEquals(v.id, p.primary, t.accentFill)
        }
    }

    @Test fun aThemesColoursComeFromItsPalette() {
        val mocha = variant("catppuccin", "mocha").palette
        val colors = taoThemeColors(mocha, dark = true)
        assertEquals(Color(0xFF1E1E2E), colors.paper)
        assertEquals(Color(0xFF181825), colors.incomingBubble)
        assertEquals(Color(0xFFCDD6F4), colors.incomingText)
        assertEquals(Color(0xFFCBA6F7), colors.outgoingBubble)
        assertEquals(Color(0xFFCBA6F7), colors.accentFill)
        assertEquals(Color.Black, colors.outgoingText)
        assertEquals(Color.Black, colors.onAccent)
        assertEquals(Color(0xFFF38BA8), colors.danger)
        assertEquals(Color(0xFF36314A), colors.softAccent)
        assertEquals(colors.onAccent, colors.contentOn(colors.accentFill))
        assertEquals(colors.onDanger, colors.contentOn(colors.danger))
        val scheme = taoThemeScheme(mocha, dark = true)
        assertEquals(Color(0xFF1E1E2E), scheme.background)
        assertEquals(Color(0xFFCBA6F7), scheme.primary)
        assertEquals(Color(0xFFCDD6F4), scheme.onSurface)
        assertEquals(Color(0xFF313244), scheme.surfaceContainerHighest)
    }

    @Test fun theHouseThemeSetsNothing() {
        val light = taoHouseColors(dark = false)
        val dark = taoHouseColors(dark = true)
        // docs/client-ui.md §2.1, Sumi & Pine house theme.
        assertEquals(Color(0xFF234B3A), light.accentFill)
        assertEquals(Color(0xFF1F4F3C), light.accentText)
        assertEquals(Color(0xFF1E332A), light.outgoingBubble)
        assertEquals(Color(0xFFF6F4EF), light.paper)
        assertEquals(Color(0xFFFFFFFF), light.incomingBubble)
        assertEquals(Color(0xFF191B1A), light.incomingText)
        assertEquals(Color(0xFF5D625E), light.incomingSecondary)
        assertEquals(Color.White, light.outgoingText)
        assertEquals(Color(0xFFC23B26), light.danger)
        assertEquals(Color(0xFF2C5E49), dark.accentFill)
        assertEquals(Color(0xFF89C4A8), dark.accentText)
        assertEquals(Color(0xFF1F3A30), dark.outgoingBubble)
        assertEquals(Color(0xFF111312), dark.paper)
        assertEquals(Color(0xFF1B1E1C), dark.incomingBubble)
        assertEquals(Color(0xFFF06A57), dark.danger)
        for (colors in listOf(light, dark)) {
            assertEquals(Color.White, colors.onAccent)
            assertEquals(Color.White, colors.onDanger)
            assertEquals(Color.White, colors.contentOn(colors.warning))
        }
        assertEquals(Color(0xFFC77714), light.warning)
        assertEquals(Color(0xFFF2A73B), dark.warning)
        val lightScheme = taoHouseScheme(dark = false)
        assertEquals(Color(0xFF234B3A), lightScheme.primary)
        assertEquals(Color.White, lightScheme.onPrimary)
        assertEquals(Color(0xFFDCE5DF), lightScheme.primaryContainer)
        assertEquals(Color(0xFFF6F4EF), lightScheme.background)
        assertEquals(Color(0xFFF0EEE8), lightScheme.surfaceContainer)
        assertEquals(Color(0xFF8A8E8A), lightScheme.outline)
        val darkScheme = taoHouseScheme(dark = true)
        assertEquals(Color(0xFF89C4A8), darkScheme.primary)
        assertEquals(Color(0xFF0E1A15), darkScheme.onPrimary)
        assertEquals(Color(0xFF2C5E49), darkScheme.primaryContainer)
        assertEquals(Color(0xFF111312), darkScheme.surface)
        assertEquals(Color(0xFF262A28), darkScheme.surfaceContainerHighest)
        // Chosen — or chosen with a dark variant remembered for another theme — the house theme is these constants.
        for (systemDark in listOf(false, true)) {
            val active = TaoActiveTheme.resolve(catalogue, TaoAppearanceChoice(themeId = "taos", darkVariants = mapOf("catppuccin" to "frappe")), systemDark)
            assertNull(active.variant)
            assertSame(taoHouseColors(systemDark), active.colors)
        }
        assertSame(light, TaoActiveTheme.resolve(catalogue, TaoAppearanceChoice(), systemDark = false).colors)
    }

    @Test fun theModeOverridesThePhone() {
        val choice = TaoAppearanceChoice(themeId = "catppuccin", darkVariants = mapOf("catppuccin" to "macchiato"))
        assertEquals("latte", TaoActiveTheme.resolve(catalogue, choice, systemDark = false).variant?.id)
        assertEquals("macchiato", TaoActiveTheme.resolve(catalogue, choice, systemDark = true).variant?.id)
        val light = TaoActiveTheme.resolve(catalogue, choice.copy(mode = TaoAppearanceMode.LIGHT), systemDark = true)
        assertFalse(light.dark)
        assertEquals("latte", light.variant?.id)
        val dark = TaoActiveTheme.resolve(catalogue, choice.copy(mode = TaoAppearanceMode.DARK), systemDark = false)
        assertTrue(dark.dark)
        assertEquals("macchiato", dark.variant?.id)
        assertEquals(TaoAppearanceMode.SYSTEM, TaoAppearanceMode.of(null))
        assertEquals(TaoAppearanceMode.SYSTEM, TaoAppearanceMode.of("sepia"))
        assertEquals(TaoAppearanceMode.DARK, TaoAppearanceMode.of("dark"))
    }
}
