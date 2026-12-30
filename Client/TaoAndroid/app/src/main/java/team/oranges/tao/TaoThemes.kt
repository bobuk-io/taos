package team.oranges.tao

import android.content.Context
import android.content.SharedPreferences
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow

// docs/client-ui.md §2.10 "Appearance and colour themes". The palettes come from docs/themes.json, which the build
// copies into the app's assets unchanged (app/build.gradle.kts, `taoThemesAsset`): that file is the one source.

/** A variant's palette (docs/client-ui.md §2.10), each colour as 0xRRGGBB. */
internal data class TaoPalette(
    val bg: Int, val card: Int, val surface: Int, val border: Int, val text: Int, val subtext: Int, val primary: Int,
    val red: Int, val green: Int, val yellow: Int, val blue: Int, val purple: Int, val pink: Int, val cyan: Int,
    /** The incoming bubble when it is not a card, and the unread badge when it is not the accent. */
    val incoming: Int? = null, val badge: Int? = null
)

internal data class TaoThemeVariant(val id: String, val name: String, val palette: TaoPalette)

/** One theme of themes.json: the house one (`house`, no palettes) or a light list and a dark list of variants. */
internal data class TaoColourTheme(
    val id: String,
    val name: String,
    val house: Boolean,
    val light: List<TaoThemeVariant>,
    val dark: List<TaoThemeVariant>
) {
    /** The variant for the mode: in dark mode the one chosen for this theme when it exists, else the first; null for the house theme. */
    fun variant(dark: Boolean, chosenDark: String? = null): TaoThemeVariant? =
        if (dark) this.dark.firstOrNull { it.id == chosenDark } ?: this.dark.firstOrNull() else light.firstOrNull()
}

internal data class TaoThemeCatalogue(val defaultId: String, val themes: List<TaoColourTheme>) {
    /** The theme of `id`, else the default one, else the first. */
    fun find(id: String?): TaoColourTheme = themes.firstOrNull { it.id == id } ?: themes.firstOrNull { it.id == defaultId } ?: themes.first()

    companion object {
        const val ASSET = "themes.json"

        /** Only the house look: what the app shows when themes.json is missing or unreadable. */
        val HOUSE_ONLY = TaoThemeCatalogue("taos", listOf(TaoColourTheme("taos", "TaoS", house = true, light = emptyList(), dark = emptyList())))

        @Volatile private var loaded: TaoThemeCatalogue? = null

        /** themes.json from the assets, read once per process; the house theme alone when it cannot be read. */
        fun load(context: Context): TaoThemeCatalogue = loaded ?: runCatching {
            parse(context.assets.open(ASSET).bufferedReader().use { it.readText() })
        }.getOrDefault(HOUSE_ONLY).also { loaded = it }

        fun parse(json: String): TaoThemeCatalogue {
            val root = JSONObject(json)
            val themes = root.getJSONArray("themes").objects().map { theme ->
                TaoColourTheme(
                    id = theme.getString("id"),
                    name = theme.getString("name"),
                    house = theme.optBoolean("house", false),
                    light = variants(theme.optJSONArray("light")),
                    dark = variants(theme.optJSONArray("dark"))
                )
            }.filter { it.house || (it.light.isNotEmpty() && it.dark.isNotEmpty()) }
            require(themes.isNotEmpty()) { "themes.json has no themes" }
            return TaoThemeCatalogue(root.optString("default", "taos"), themes)
        }

        private fun JSONArray.objects(): List<JSONObject> = (0 until length()).map { getJSONObject(it) }

        private fun variants(array: JSONArray?): List<TaoThemeVariant> = array?.objects().orEmpty().map { variant ->
            val p = variant.getJSONObject("palette")
            fun c(name: String) = TaoColourMath.parse(p.getString(name))
            fun optional(name: String) = if (p.has(name)) c(name) else null
            TaoThemeVariant(variant.getString("id"), variant.getString("name"), TaoPalette(
                bg = c("bg"), card = c("card"), surface = c("surface"), border = c("border"), text = c("text"), subtext = c("subtext"),
                primary = c("primary"), red = c("red"), green = c("green"), yellow = c("yellow"), blue = c("blue"),
                purple = c("purple"), pink = c("pink"), cyan = c("cyan"), incoming = optional("incoming"), badge = optional("badge")
            ))
        }
    }
}

/**
 * The colour arithmetic of docs/client-ui.md §2.10, step for step as every client does
 * it, so a theme looks the same everywhere: 8-bit sRGB channels, WCAG relative luminance and contrast.
 */
internal object TaoColourMath {
    const val WHITE = 0xFFFFFF
    const val BLACK = 0x000000

    fun parse(hex: String): Int {
        val digits = hex.removePrefix("#")
        require(digits.length == 6) { "not a #rrggbb colour: $hex" }
        return digits.toInt(16)
    }

    fun hex(rgb: Int): String = "#%06x".format(rgb and 0xFFFFFF)

    private fun channel(rgb: Int, shift: Int) = (rgb shr shift) and 0xFF

    /** `a` moved toward `b` by `t` (0…1), each channel rounded. */
    fun mix(a: Int, b: Int, t: Double): Int {
        fun one(shift: Int): Int {
            val x = channel(a, shift)
            val y = channel(b, shift)
            return Math.round(x + (y - x) * t).toInt().coerceIn(0, 255)
        }
        return (one(16) shl 16) or (one(8) shl 8) or one(0)
    }

    fun luminance(rgb: Int): Double {
        fun linear(shift: Int): Double {
            val s = channel(rgb, shift) / 255.0
            return if (s <= 0.03928) s / 12.92 else ((s + 0.055) / 1.055).pow(2.4)
        }
        return 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
    }

    fun contrast(a: Int, b: Int): Double {
        val x = luminance(a)
        val y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /** `color` kept when it reads at `ratio` against `bg`, else mixed toward `toward` in steps of 10 % until it does. */
    fun readable(color: Int, bg: Int, toward: Int, ratio: Double): Int {
        var out = color
        // The same accumulating steps as the web's loop (0.1, 0.2, … 0.9999…), so both round alike.
        var t = 0.1
        while (contrast(out, bg) < ratio && t <= 1) {
            out = mix(color, toward, t)
            t += 0.1
        }
        return out
    }

    /** Text and glyphs on a `fill`: whichever of the page, the text colour, white or black contrasts most (the first on a tie). */
    fun foregroundOn(fill: Int, palette: TaoPalette): Int =
        listOf(palette.bg, palette.text, WHITE, BLACK).reduce { best, c -> if (contrast(c, fill) > contrast(best, fill)) c else best }
}

/** The tokens of docs/client-ui.md §2.10 a variant derives, as 0xRRGGBB; the app's colours are made from them. */
internal data class TaoThemeTokens(
    val accentFill: Int,
    val accentText: Int,
    val onAccent: Int,
    /** The soft accent fill: the page mixed with `primary` at 14 %. */
    val softAccent: Int,
    val onSoftAccent: Int,
    val secondaryText: Int,
    val danger: Int,
    val onDanger: Int,
    val success: Int,
    val warning: Int,
    val onWarning: Int
) {
    companion object {
        fun of(p: TaoPalette): TaoThemeTokens {
            val soft = TaoColourMath.mix(p.bg, p.primary, 0.14)
            val danger = TaoColourMath.readable(p.red, p.bg, p.text, 3.5)
            val warning = TaoColourMath.readable(p.yellow, p.bg, p.text, 3.5)
            return TaoThemeTokens(
                accentFill = p.primary,
                accentText = TaoColourMath.readable(p.primary, p.bg, p.text, 3.0),
                onAccent = TaoColourMath.foregroundOn(p.primary, p),
                softAccent = soft,
                onSoftAccent = TaoColourMath.readable(p.primary, soft, p.text, 4.5),
                secondaryText = TaoColourMath.readable(p.subtext, p.bg, p.text, 4.5),
                danger = danger,
                onDanger = TaoColourMath.foregroundOn(danger, p),
                success = TaoColourMath.readable(p.green, p.bg, p.text, 3.5),
                warning = warning,
                onWarning = TaoColourMath.foregroundOn(warning, p)
            )
        }
    }
}

private fun opaque(rgb: Int) = Color(0xFF000000.toInt() or rgb)
private fun alpha(rgb: Int, a: Float) = opaque(rgb).copy(alpha = a)

/** The app's own colours for a theme variant (the house theme has its own constants in TaoTheme.kt). */
internal fun taoThemeColors(p: TaoPalette, dark: Boolean): TaoColors {
    val t = TaoThemeTokens.of(p)
    val badge = p.badge ?: t.accentFill
    return TaoColors(
        accentFill = opaque(t.accentFill),
        accentText = opaque(t.accentText),
        onAccent = opaque(t.onAccent),
        softAccent = opaque(t.softAccent),
        outgoingBubble = opaque(t.accentFill),
        outgoingText = opaque(t.onAccent),
        outgoingSecondary = alpha(t.onAccent, if (dark) 0.92f else 0.85f),
        incomingBubble = opaque(p.card),
        messageFill = opaque(p.incoming ?: p.card),
        badgeFill = opaque(badge),
        onBadge = opaque(TaoColourMath.foregroundOn(badge, p)),
        incomingStroke = alpha(p.border, 0.6f),
        incomingText = opaque(p.text),
        incomingSecondary = opaque(t.secondaryText),
        paper = opaque(p.bg),
        unreadBandFill = alpha(p.primary, if (dark) 0.12f else 0.06f),
        unreadBandHairline = alpha(t.accentText, if (dark) 0.45f else 0.35f),
        kindBadgeFill = opaque(p.surface),
        kindBadgeText = opaque(TaoColourMath.readable(p.subtext, p.surface, p.text, 4.5)),
        reactionChipFill = opaque(p.surface),
        reactionChipMineFill = opaque(t.softAccent),
        reactionChipMineStroke = opaque(t.accentText),
        codeBackgroundIncoming = alpha(p.text, 0.07f),
        codeBackgroundOutgoing = alpha(t.onAccent, 0.16f),
        danger = opaque(t.danger),
        onDanger = opaque(t.onDanger),
        success = opaque(t.success),
        warning = opaque(t.warning),
        onWarning = opaque(t.onWarning),
        separator = opaque(p.border),
        bannerBackground = alpha(p.primary, if (dark) 0.14f else 0.07f),
        bannerStroke = alpha(p.primary, if (dark) 0.30f else 0.25f),
        highlightFlash = alpha(p.primary, if (dark) 0.28f else 0.18f),
        online = opaque(t.success)
    )
}

/** Material's colour scheme for a theme variant: the page, cards and surfaces of the palette, the readable accent. */
internal fun taoThemeScheme(p: TaoPalette, dark: Boolean): ColorScheme {
    val t = TaoThemeTokens.of(p)
    val bg = opaque(p.bg)
    val text = opaque(p.text)
    val primary = opaque(t.accentText)
    val onPrimary = opaque(TaoColourMath.foregroundOn(t.accentText, p))
    val soft = opaque(t.softAccent)
    val onSoft = opaque(t.onSoftAccent)
    val secondary = opaque(t.secondaryText)
    val outline = opaque(TaoColourMath.mix(p.border, p.subtext, 0.5))
    fun container(f: Double) = opaque(TaoColourMath.mix(p.bg, p.surface, f))
    val danger = opaque(t.danger)
    val onDanger = opaque(t.onDanger)
    return if (dark) darkColorScheme(
        primary = primary, onPrimary = onPrimary, primaryContainer = soft, onPrimaryContainer = onSoft, inversePrimary = opaque(p.primary),
        secondary = secondary, onSecondary = bg, secondaryContainer = soft, onSecondaryContainer = onSoft,
        tertiary = opaque(TaoColourMath.readable(p.cyan, p.bg, p.text, 3.5)), onTertiary = bg,
        background = bg, onBackground = text, surface = bg, onSurface = text,
        surfaceVariant = opaque(p.surface), onSurfaceVariant = secondary, surfaceTint = primary,
        inverseSurface = text, inverseOnSurface = bg,
        error = danger, onError = onDanger, errorContainer = opaque(TaoColourMath.mix(p.bg, p.red, 0.2)), onErrorContainer = text,
        outline = outline, outlineVariant = opaque(p.border), scrim = Color.Black,
        surfaceBright = container(0.7), surfaceDim = bg, surfaceContainerLowest = bg, surfaceContainerLow = container(0.25),
        surfaceContainer = container(0.4), surfaceContainerHigh = container(0.6), surfaceContainerHighest = opaque(p.surface)
    ) else lightColorScheme(
        primary = primary, onPrimary = onPrimary, primaryContainer = soft, onPrimaryContainer = onSoft, inversePrimary = opaque(p.primary),
        secondary = secondary, onSecondary = bg, secondaryContainer = soft, onSecondaryContainer = onSoft,
        tertiary = opaque(TaoColourMath.readable(p.cyan, p.bg, p.text, 3.5)), onTertiary = bg,
        background = bg, onBackground = text, surface = bg, onSurface = text,
        surfaceVariant = opaque(p.surface), onSurfaceVariant = secondary, surfaceTint = primary,
        inverseSurface = text, inverseOnSurface = bg,
        error = danger, onError = onDanger, errorContainer = opaque(TaoColourMath.mix(p.bg, p.red, 0.15)), onErrorContainer = text,
        outline = outline, outlineVariant = opaque(p.border), scrim = Color.Black,
        surfaceBright = bg, surfaceDim = container(0.7), surfaceContainerLowest = bg, surfaceContainerLow = container(0.25),
        surfaceContainer = container(0.4), surfaceContainerHigh = container(0.6), surfaceContainerHighest = opaque(p.surface)
    )
}

/** Settings › Appearance › Mode: System follows the phone; Light and Dark hold the app there (docs/client-ui.md §2.10). */
internal enum class TaoAppearanceMode(val key: String, val label: Int) {
    SYSTEM("system", R.string.appearance_mode_system),
    LIGHT("light", R.string.appearance_mode_light),
    DARK("dark", R.string.appearance_mode_dark);

    fun dark(systemDark: Boolean): Boolean = when (this) {
        SYSTEM -> systemDark
        LIGHT -> false
        DARK -> true
    }

    companion object {
        fun of(key: String?): TaoAppearanceMode = entries.firstOrNull { it.key == key } ?: SYSTEM
    }
}

/** What Settings › Appearance holds: the mode, the theme and each theme's chosen dark variant. */
internal data class TaoAppearanceChoice(
    val mode: TaoAppearanceMode = TaoAppearanceMode.SYSTEM,
    val themeId: String? = null,
    val darkVariants: Map<String, String> = emptyMap()
) {
    fun darkVariant(themeId: String): String? = darkVariants[themeId]
}

/** The theme in use: the theme, its variant for the mode (null for the house theme) and whether the mode is dark. */
internal data class TaoActiveTheme(val theme: TaoColourTheme, val variant: TaoThemeVariant?, val dark: Boolean) {
    val colors: TaoColors get() = taoColors(variant, dark)

    companion object {
        fun resolve(catalogue: TaoThemeCatalogue, choice: TaoAppearanceChoice, systemDark: Boolean): TaoActiveTheme {
            val dark = choice.mode.dark(systemDark)
            val theme = catalogue.find(choice.themeId)
            val variant = if (theme.house) null else theme.variant(dark, choice.darkVariant(theme.id))
            return TaoActiveTheme(theme, variant, dark)
        }
    }
}

/** A variant's colours, or the house theme's when there is none. */
internal fun taoColors(variant: TaoThemeVariant?, dark: Boolean): TaoColors =
    variant?.let { taoThemeColors(it.palette, dark) } ?: taoHouseColors(dark)

/**
 * The appearance, kept on this device only (not synced, not in the protocol) in the "tao-ui" preferences with the
 * message text size. A dark variant is remembered per theme.
 */
internal object TaoAppearance {
    const val KEY_MODE = "appearanceMode"
    const val KEY_THEME = "appearanceTheme"
    const val KEY_DARK_PREFIX = "appearanceDark."

    fun preferences(context: Context): SharedPreferences = context.getSharedPreferences("tao-ui", Context.MODE_PRIVATE)

    fun read(preferences: SharedPreferences): TaoAppearanceChoice = TaoAppearanceChoice(
        mode = TaoAppearanceMode.of(preferences.getString(KEY_MODE, null)),
        themeId = preferences.getString(KEY_THEME, null),
        darkVariants = preferences.all.mapNotNull { (key, value) ->
            if (key.startsWith(KEY_DARK_PREFIX) && value is String) key.removePrefix(KEY_DARK_PREFIX) to value else null
        }.toMap()
    )

    fun setMode(context: Context, mode: TaoAppearanceMode) {
        preferences(context).edit().putString(KEY_MODE, mode.key).apply()
    }

    fun setTheme(context: Context, themeId: String) {
        preferences(context).edit().putString(KEY_THEME, themeId).apply()
    }

    /** A dark variant's chip: it is remembered for its theme, and the theme is chosen with it. */
    fun setDarkVariant(context: Context, themeId: String, variantId: String) {
        preferences(context).edit().putString(KEY_THEME, themeId).putString(KEY_DARK_PREFIX + themeId, variantId).apply()
    }

    fun watches(key: String?): Boolean = key == null || key == KEY_MODE || key == KEY_THEME || key.startsWith(KEY_DARK_PREFIX)
}

/** The appearance chosen in Settings, followed while it changes (so a choice applies at once, no restart). */
@Composable
internal fun rememberTaoAppearance(): TaoAppearanceChoice {
    val preferences = TaoAppearance.preferences(LocalContext.current)
    var value by remember { mutableStateOf(TaoAppearance.read(preferences)) }
    DisposableEffect(preferences) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { changed, key ->
            if (TaoAppearance.watches(key)) value = TaoAppearance.read(changed)
        }
        preferences.registerOnSharedPreferenceChangeListener(listener)
        onDispose { preferences.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    return value
}
