package team.oranges.tao

import android.graphics.drawable.ColorDrawable
import android.view.Window
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowInsetsControllerCompat

/**
 * The paper-green palette of the Apple clients (`TaoUIColor` in TaoUI.swift): `accentFill`
 * carries white content, `accentText` is accent content on a background, and the paper is the
 * only surface tone of a conversation.
 */
@Immutable
internal data class TaoColors(
    val accentFill: Color,
    val accentText: Color,
    /** Text and glyphs on an `accentFill` (badges, the send button, prominent buttons). */
    val onAccent: Color,
    /** The soft accent fill (selection): the page mixed with the accent. */
    val softAccent: Color,
    val outgoingBubble: Color,
    val outgoingText: Color,
    val outgoingSecondary: Color,
    val incomingBubble: Color,
    /** The incoming message bubble alone (`incomingBubble` is also the composer, cards and buttons). */
    val messageFill: Color,
    /** The unread badge and its digits; most themes give it the accent. */
    val badgeFill: Color,
    val onBadge: Color,
    val incomingStroke: Color,
    val incomingText: Color,
    val incomingSecondary: Color,
    val paper: Color,
    val unreadBandFill: Color,
    val unreadBandHairline: Color,
    val kindBadgeFill: Color,
    val kindBadgeText: Color,
    val reactionChipFill: Color,
    val reactionChipMineFill: Color,
    val reactionChipMineStroke: Color,
    val codeBackgroundIncoming: Color,
    val codeBackgroundOutgoing: Color,
    val danger: Color,
    /** Text and glyphs on a `danger` fill. */
    val onDanger: Color,
    /** Success: done, saved, online. */
    val success: Color,
    /** Warnings and the iOS orange of Pin and of things being erased. */
    val warning: Color,
    /** Text and glyphs on a `warning` fill (the Pin swipe). */
    val onWarning: Color,
    val separator: Color,
    /** The bot banner card (docs/client-ui.md §4.7.5): the accent at 7 % over paper, 14 % over night. */
    val bannerBackground: Color,
    val bannerStroke: Color,
    /** The 1.2 s flash on a message jumped to. */
    val highlightFlash: Color,
    /** The presence dot of a bot that answers right now. Never a text colour. */
    val online: Color
) {
    fun codeBackground(outgoing: Boolean) = if (outgoing) codeBackgroundOutgoing else codeBackgroundIncoming

    /** What is drawn on one of the theme's fills: the accent, danger or warning; white on anything else. */
    fun contentOn(fill: Color): Color = when (fill) {
        accentFill, outgoingBubble -> onAccent
        danger -> onDanger
        warning -> onWarning
        else -> Color.White
    }
}

private val LightTaoColors = TaoColors(
    accentFill = Color(0xFF234B3A),
    accentText = Color(0xFF1F4F3C),
    onAccent = Color.White,
    softAccent = Color(0xFFDCE5DF),
    outgoingBubble = Color(0xFF1E332A),
    outgoingText = Color.White,
    outgoingSecondary = Color(0xFFC4D4CC),
    incomingBubble = Color(0xFFFFFFFF),
    messageFill = Color(0xFFFFFFFF),
    badgeFill = Color(0xFF234B3A),
    onBadge = Color.White,
    incomingStroke = Color(0x1A191B1A),
    incomingText = Color(0xFF191B1A),
    incomingSecondary = Color(0xFF5D625E),
    paper = Color(0xFFF6F4EF),
    unreadBandFill = Color(0x12234B3A),
    unreadBandHairline = Color(0x38234B3A),
    kindBadgeFill = Color(0xFFECEAE4),
    kindBadgeText = Color(0xFF4B504C),
    reactionChipFill = Color(0xFFFFFFFF),
    reactionChipMineFill = Color(0x1F234B3A),
    reactionChipMineStroke = Color(0xFF1F4F3C),
    codeBackgroundIncoming = Color(0x0E191B1A),
    codeBackgroundOutgoing = Color(0x1CFFFFFF),
    danger = Color(0xFFC23B26),
    onDanger = Color.White,
    success = Color(0xFF248A4D),
    warning = Color(0xFFC77714),
    onWarning = Color.White,
    separator = Color(0x1F191B1A),
    bannerBackground = Color(0x0F234B3A),
    bannerStroke = Color(0x33234B3A),
    highlightFlash = Color(0x29234B3A),
    online = Color(0xFF248A4D)
)

private val DarkTaoColors = TaoColors(
    accentFill = Color(0xFF2C5E49),
    accentText = Color(0xFF89C4A8),
    onAccent = Color.White,
    softAccent = Color(0xFF1E2D26),
    outgoingBubble = Color(0xFF1F3A30),
    outgoingText = Color.White,
    outgoingSecondary = Color(0xFFB5C9BF),
    incomingBubble = Color(0xFF1B1E1C),
    messageFill = Color(0xFF1B1E1C),
    badgeFill = Color(0xFF2C5E49),
    onBadge = Color.White,
    incomingStroke = Color(0x1CEEF0EC),
    incomingText = Color(0xFFEEF0EC),
    incomingSecondary = Color(0xFF98A09A),
    paper = Color(0xFF111312),
    unreadBandFill = Color(0x1F89C4A8),
    unreadBandHairline = Color(0x4789C4A8),
    kindBadgeFill = Color(0xFF262A28),
    kindBadgeText = Color(0xFFC6CEC8),
    reactionChipFill = Color(0xFF242826),
    reactionChipMineFill = Color(0x572C5E49),
    reactionChipMineStroke = Color(0xFF89C4A8),
    codeBackgroundIncoming = Color(0x12FFFFFF),
    codeBackgroundOutgoing = Color(0x1FFFFFFF),
    danger = Color(0xFFF06A57),
    onDanger = Color.White,
    success = Color(0xFF39C96E),
    warning = Color(0xFFF2A73B),
    onWarning = Color.White,
    separator = Color(0x29EEF0EC),
    bannerBackground = Color(0x1C89C4A8),
    bannerStroke = Color(0x4289C4A8),
    highlightFlash = Color(0x4D2C5E49),
    online = Color(0xFF39C96E)
)

internal val LocalTaoColors = staticCompositionLocalOf { LightTaoColors }

/** Whether the app is drawn dark: the phone's appearance, or the one Settings › Appearance › Mode holds it at. */
internal val LocalTaoDark = staticCompositionLocalOf { false }

internal object TaoTheme {
    val colors: TaoColors
        @Composable get() = LocalTaoColors.current

    /** Use this, not `isSystemInDarkTheme()`: Light and Dark override the phone (docs/client-ui.md §2.10). */
    val dark: Boolean
        @Composable get() = LocalTaoDark.current
}

/** The house theme TaoS (docs/client-ui.md §2.1): the paper-green constants above, untouched by any colour theme. */
internal fun taoHouseColors(dark: Boolean): TaoColors = if (dark) DarkTaoColors else LightTaoColors

/** Material's colour scheme of the Sumi & Pine house theme. */
internal fun taoHouseScheme(dark: Boolean): ColorScheme {
    val colors = taoHouseColors(dark)
    return if (dark) {
        darkColorScheme(
            primary = colors.accentText,
            onPrimary = Color(0xFF0E1A15),
            primaryContainer = colors.accentFill,
            onPrimaryContainer = Color.White,
            secondary = colors.incomingSecondary,
            background = colors.paper,
            onBackground = colors.incomingText,
            surface = colors.paper,
            onSurface = colors.incomingText,
            surfaceVariant = Color(0xFF1B1E1C),
            onSurfaceVariant = colors.incomingSecondary,
            surfaceContainer = Color(0xFF171A18),
            surfaceContainerHigh = Color(0xFF1F2321),
            surfaceContainerHighest = Color(0xFF262A28),
            surfaceContainerLow = Color(0xFF141715),
            outline = Color(0xFF565D58),
            outlineVariant = Color(0xFF313633),
            error = colors.danger
        )
    } else {
        lightColorScheme(
            primary = colors.accentFill,
            onPrimary = Color.White,
            primaryContainer = Color(0xFFDCE5DF),
            onPrimaryContainer = Color(0xFF14271F),
            secondary = colors.incomingSecondary,
            background = colors.paper,
            onBackground = colors.incomingText,
            surface = colors.paper,
            onSurface = colors.incomingText,
            surfaceVariant = Color(0xFFECEAE4),
            onSurfaceVariant = colors.incomingSecondary,
            surfaceContainer = Color(0xFFF0EEE8),
            surfaceContainerHigh = Color(0xFFEBE8E2),
            surfaceContainerHighest = Color(0xFFE4E1DA),
            surfaceContainerLow = Color(0xFFF3F1EC),
            outline = Color(0xFF8A8E8A),
            outlineVariant = Color(0xFFD9D8D2),
            error = colors.danger
        )
    }
}

/**
 * The app's theme (docs/client-ui.md §2.10): the mode and the colour theme chosen in Settings › Appearance, followed
 * while they change. The house theme TaoS is the paper-green look as it always was; any other is derived from its
 * palette in themes.json (TaoThemes.kt).
 */
@Composable
internal fun TaoTheme(window: Window?, content: @Composable () -> Unit) {
    val context = LocalContext.current
    val catalogue = remember { TaoThemeCatalogue.load(context) }
    val choice = rememberTaoAppearance()
    val systemDark = isSystemInDarkTheme()
    val active = remember(catalogue, choice, systemDark) { TaoActiveTheme.resolve(catalogue, choice, systemDark) }
    val dark = active.dark
    val colors = remember(active) { active.colors }
    val scheme = remember(active) { active.variant?.let { taoThemeScheme(it.palette, dark) } ?: taoHouseScheme(dark) }
    val view = LocalView.current
    if (window != null) SideEffect {
        WindowInsetsControllerCompat(window, view).apply {
            isAppearanceLightStatusBars = !dark
            isAppearanceLightNavigationBars = !dark
        }
        // What shows before Compose draws and behind it (the keyboard's way in, a rotation): the theme's page.
        window.setBackgroundDrawable(ColorDrawable(colors.paper.toArgb()))
    }
    // Text outside a Surface takes this colour: Compose's own default is black, on a dark page too.
    CompositionLocalProvider(LocalTaoColors provides colors, LocalTaoDark provides dark, LocalContentColor provides colors.incomingText) {
        MaterialTheme(colorScheme = scheme, content = content)
    }
}

/** The text is so large that two things side by side leave neither enough room: rows put the one under the other. */
@Composable
internal fun taoLargeText(): Boolean = LocalDensity.current.fontScale >= 1.3f

/** A top bar's height for a title with a line under it: Material's own is fixed, and cuts that line off large text. */
@Composable
internal fun taoTopBarHeight(): Dp = 64.dp + 40.dp * (LocalDensity.current.fontScale - 1f).coerceIn(0f, 1f)
