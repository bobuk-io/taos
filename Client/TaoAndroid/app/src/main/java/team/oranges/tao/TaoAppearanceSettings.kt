package team.oranges.tao

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** The theme in use as Settings › Appearance's Theme row says it: its name, and the dark variant's in dark mode. */
@Composable
private fun taoThemeLabel(active: TaoActiveTheme): String {
    val variant = active.variant
    return if (variant == null || !active.dark || active.theme.dark.size < 2) active.theme.name else "${active.theme.name} · ${variant.name}"
}

@Composable
private fun rememberTaoActiveTheme(choice: TaoAppearanceChoice): Pair<TaoThemeCatalogue, TaoActiveTheme> {
    val context = LocalContext.current
    val catalogue = remember { TaoThemeCatalogue.load(context) }
    // TaoTheme.dark already holds the mode's outcome: resolved as "System" with it, the mode is not applied twice.
    return catalogue to TaoActiveTheme.resolve(catalogue, choice.copy(mode = TaoAppearanceMode.SYSTEM), systemDark = TaoTheme.dark)
}

/** Settings › Appearance on the root (docs/client-ui.md §2.10): the mode, and the Theme row that opens the picker. */
@Composable
internal fun TaoAppearanceSection(onOpen: () -> Unit) {
    val choice = rememberTaoAppearance()
    val (_, active) = rememberTaoActiveTheme(choice)
    TaoSettingsCard(stringResource(R.string.settings_appearance)) {
        TaoAppearanceModePicker(choice.mode)
        TaoSettingsRow(stringResource(R.string.appearance_theme), value = taoThemeLabel(active), onClick = onOpen)
    }
}

/** Light / Dark / System, applied at once. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TaoAppearanceModePicker(mode: TaoAppearanceMode) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    // In the order the Apple clients show them: Light, Dark, then System.
    val modes = listOf(TaoAppearanceMode.LIGHT, TaoAppearanceMode.DARK, TaoAppearanceMode.SYSTEM)
    val label = stringResource(R.string.appearance_mode)
    SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth().semantics { contentDescription = label }) {
        modes.forEachIndexed { index, option ->
            SegmentedButton(
                selected = option == mode,
                onClick = { TaoAppearance.setMode(context, option) },
                shape = SegmentedButtonDefaults.itemShape(index, modes.size),
                colors = SegmentedButtonDefaults.colors(
                    activeContainerColor = colors.softAccent, activeContentColor = colors.incomingText, activeBorderColor = colors.separator,
                    inactiveContainerColor = Color.Transparent, inactiveContentColor = colors.incomingText, inactiveBorderColor = colors.separator
                )
            ) { Text(stringResource(option.label), maxLines = 1) }
        }
    }
}

/**
 * The Appearance page: the mode, then the theme picker — a grid of cards, each drawn in its theme's own colours for
 * the current mode, the chosen one marked, and chips under a theme with several dark variants.
 */
@Composable
internal fun TaoAppearancePage(modifier: Modifier, onBack: () -> Unit) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val choice = rememberTaoAppearance()
    val (catalogue, active) = rememberTaoActiveTheme(choice)
    TaoSettingsPageScaffold(stringResource(R.string.settings_appearance), modifier, onBack) {
        TaoSettingsCard(stringResource(R.string.appearance_mode)) {
            TaoAppearanceModePicker(choice.mode)
        }
        TaoSettingsCard(stringResource(R.string.appearance_theme)) {
            BoxWithConstraints(Modifier.fillMaxWidth()) {
                val gap = 10.dp
                val columns = ((maxWidth + gap) / (128.dp + gap)).toInt().coerceIn(2, 5)
                Column(Modifier.selectableGroup(), verticalArrangement = Arrangement.spacedBy(14.dp)) {
                    catalogue.themes.chunked(columns).forEach { row ->
                        Row(horizontalArrangement = Arrangement.spacedBy(gap)) {
                            row.forEach { theme ->
                                TaoThemeCard(theme, active.dark, chosen = theme.id == active.theme.id, darkVariant = choice.darkVariant(theme.id),
                                    onPick = { TaoAppearance.setTheme(context, theme.id) },
                                    onPickDark = { TaoAppearance.setDarkVariant(context, theme.id, it) },
                                    modifier = Modifier.weight(1f))
                            }
                            repeat(columns - row.size) { Spacer(Modifier.weight(1f)) }
                        }
                    }
                }
            }
            Text(stringResource(R.string.appearance_footnote), fontSize = 13.sp, color = colors.incomingSecondary)
        }
    }
}

/** One theme's card: a small chat in its colours (the page, a bubble pair, a text line, the accent) and its name. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun TaoThemeCard(
    theme: TaoColourTheme,
    dark: Boolean,
    chosen: Boolean,
    darkVariant: String?,
    onPick: () -> Unit,
    onPickDark: (String) -> Unit,
    modifier: Modifier = Modifier
) {
    val app = TaoTheme.colors
    val variant = if (theme.house) null else theme.variant(dark, darkVariant)
    val preview = remember(variant, dark) { taoColors(variant, dark) }
    val shape = RoundedCornerShape(12.dp)
    Column(modifier, verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Column(
            Modifier.fillMaxWidth().clip(shape).selectable(selected = chosen, role = Role.RadioButton, onClick = onPick),
            verticalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            Box(
                Modifier.fillMaxWidth().aspectRatio(1.25f).clip(shape).background(preview.paper)
                    .border(if (chosen) 2.dp else 1.dp, if (chosen) app.accentText else app.separator, shape)
            ) {
                Column(Modifier.padding(horizontal = 8.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(5.dp)) {
                    TaoPreviewBubble(preview.incomingBubble, preview.incomingText, Modifier.fillMaxWidth(0.72f),
                        stroke = preview.incomingStroke)
                    Row(Modifier.fillMaxWidth()) {
                        Spacer(Modifier.weight(1f))
                        TaoPreviewBubble(preview.outgoingBubble, preview.outgoingText, Modifier.fillMaxWidth(0.62f))
                    }
                    TaoPreviewLine(preview.incomingText, 0.86f)
                    TaoPreviewLine(preview.incomingSecondary, 0.56f)
                    Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
                        Box(Modifier.size(12.dp).clip(CircleShape).background(preview.accentText))
                        for (hue in listOf(preview.danger, preview.warning, preview.success)) Box(Modifier.size(7.dp).clip(CircleShape).background(hue))
                    }
                }
                if (chosen) Box(
                    Modifier.align(Alignment.TopEnd).padding(5.dp).size(18.dp).clip(CircleShape).background(app.accentFill),
                    contentAlignment = Alignment.Center
                ) { Icon(Icons.Filled.Check, contentDescription = null, tint = app.onAccent, modifier = Modifier.size(13.dp)) }
            }
            Text(theme.name, fontSize = 13.sp, color = app.incomingText, fontWeight = if (chosen) FontWeight.SemiBold else FontWeight.Normal,
                maxLines = 1, overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth())
        }
        if (theme.dark.size > 1) {
            val remembered = darkVariant?.takeIf { id -> theme.dark.any { it.id == id } } ?: theme.dark.first().id
            FlowRow(Modifier.fillMaxWidth().selectableGroup(), horizontalArrangement = Arrangement.spacedBy(4.dp, Alignment.CenterHorizontally),
                verticalArrangement = Arrangement.spacedBy(4.dp)) {
                theme.dark.forEach { option ->
                    val selected = option.id == remembered
                    val description = stringResource(R.string.appearance_dark_variant_description, option.name, theme.name)
                    Box(
                        Modifier.heightIn(min = 28.dp).clip(RoundedCornerShape(50))
                            .background(if (selected) app.softAccent else Color.Transparent)
                            .border(1.dp, if (selected) app.accentText else app.separator, RoundedCornerShape(50))
                            .selectable(selected = selected, role = Role.RadioButton) { onPickDark(option.id) }
                            .semantics { contentDescription = description }
                            .padding(horizontal = 8.dp, vertical = 4.dp),
                        contentAlignment = Alignment.Center
                    ) { Text(option.name, fontSize = 11.sp, color = app.incomingText, maxLines = 1) }
                }
            }
        }
    }
}

@Composable
private fun TaoPreviewBubble(fill: Color, text: Color, modifier: Modifier, stroke: Color = Color.Transparent) {
    val shape = RoundedCornerShape(8.dp)
    Box(modifier.height(16.dp).clip(shape).background(fill).border(0.5.dp, stroke, shape).padding(horizontal = 6.dp),
        contentAlignment = Alignment.CenterStart) {
        Box(Modifier.fillMaxWidth(0.7f).height(3.dp).clip(RoundedCornerShape(2.dp)).background(text))
    }
}

@Composable
private fun TaoPreviewLine(color: Color, fraction: Float) {
    Box(Modifier.fillMaxWidth(fraction).height(4.dp).clip(RoundedCornerShape(2.dp)).background(color))
}
