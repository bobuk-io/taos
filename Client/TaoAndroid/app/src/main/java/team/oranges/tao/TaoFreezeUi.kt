package team.oranges.tao

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.text.DateFormat
import java.util.Date

/*
 * Frozen accounts on screen (docs/client-ui.md §4.22.7): the frozen notice, and a frozen contact's
 * badge and composer bar. Behaviour is docs/client.md "Frozen accounts".
 */

/** `frozen_since`'s date, in the device's medium date and short time. */
internal fun taoFrozenSince(frozenAt: Long?): String? =
    frozenAt?.takeIf { it > 0 }?.let { DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date(it)) }

/**
 * The frozen notice, full-screen, in the erased screen's layout: its glyph, `frozen_title`,
 * `frozen_body`, `frozen_since` when the date is known, and a bordered Check Again with its spinner
 * and `frozen_still`. There is no way past it but the unfreeze.
 */
@Composable
internal fun TaoFrozenScreen(notice: TaoFrozenNotice, onCheck: () -> Unit) {
    val colors = TaoTheme.colors
    Box(Modifier.fillMaxSize().background(colors.paper).safeDrawingPadding(), contentAlignment = Alignment.Center) {
        Column(
            Modifier.widthIn(max = 480.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 28.dp, vertical = 32.dp),
            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            Box(Modifier.size(88.dp).clip(RoundedCornerShape(22.dp)).background(colors.incomingSecondary.copy(alpha = 0.12f)),
                contentAlignment = Alignment.Center) {
                Icon(TaoIcons.PauseCircle, contentDescription = null, tint = colors.incomingSecondary, modifier = Modifier.size(48.dp))
            }
            Text(stringResource(R.string.frozen_title), fontSize = 24.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center,
                color = colors.incomingText, modifier = Modifier.fillMaxWidth().semantics { liveRegion = LiveRegionMode.Polite })
            Text(stringResource(R.string.frozen_body), fontSize = 16.sp, color = colors.incomingText, textAlign = TextAlign.Center,
                modifier = Modifier.fillMaxWidth())
            taoFrozenSince(notice.frozenAt)?.let { since ->
                Text(stringResource(R.string.frozen_since, since), fontSize = 14.sp, color = colors.incomingSecondary, textAlign = TextAlign.Center)
            }
            OutlinedButton(onClick = onCheck, enabled = !notice.checking, shape = RoundedCornerShape(14.dp),
                modifier = Modifier.padding(top = 8.dp).heightIn(min = 48.dp)) {
                if (notice.checking) CircularProgressIndicator(Modifier.size(20.dp), color = colors.accentText, strokeWidth = 2.dp)
                else Text(stringResource(R.string.frozen_check), color = colors.accentText)
            }
            if (notice.stillFrozen && !notice.checking) Text(stringResource(R.string.frozen_still), fontSize = 14.sp,
                color = colors.incomingSecondary, textAlign = TextAlign.Center, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
        }
    }
}

/** `frozen_contact_badge`: a small grey capsule after a frozen contact's name. */
@Composable
internal fun TaoFrozenBadge() {
    val colors = TaoTheme.colors
    Text(stringResource(R.string.frozen_contact_badge), fontSize = 11.sp, maxLines = 1, color = colors.incomingSecondary,
        modifier = Modifier.clip(RoundedCornerShape(50)).background(colors.incomingSecondary.copy(alpha = 0.15f))
            .padding(horizontal = 6.dp, vertical = 1.dp))
}

/** A frozen contact's chat has no composer: `frozen_composer`, and no button — only the admin can switch the account on. */
@Composable
internal fun TaoFrozenComposerBar() {
    val colors = TaoTheme.colors
    Row(Modifier.fillMaxWidth().background(colors.paper).padding(horizontal = 16.dp, vertical = 14.dp).navigationBarsPadding(),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.Center) {
        Icon(TaoIcons.PauseCircle, contentDescription = null, tint = colors.incomingSecondary, modifier = Modifier.size(18.dp))
        Text(stringResource(R.string.frozen_composer), fontSize = 15.sp, color = colors.incomingSecondary,
            modifier = Modifier.padding(start = 10.dp))
    }
}
