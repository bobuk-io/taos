package team.oranges.tao

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/**
 * docs/client.md "An unreadable account": the account's keys are on this device but did not open
 * (a Keystore that failed for now, a damaged entry). Never the first run — that would set a new
 * account up over the old one — but this, with Try Again; nothing is erased.
 */
@Composable
internal fun TaoAccountUnreadableScreen(status: String?, onRemove: (() -> Unit)? = null, onRetry: () -> Unit) {
    val colors = TaoTheme.colors
    Box(Modifier.fillMaxSize().background(colors.paper).safeDrawingPadding(), contentAlignment = Alignment.Center) {
        Column(
            Modifier.widthIn(max = 480.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 28.dp, vertical = 32.dp),
            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            TaoLogo(72.dp)
            Text(stringResource(R.string.account_unreadable_title), fontSize = 24.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center,
                color = colors.incomingText, modifier = Modifier.fillMaxWidth())
            Text(stringResource(R.string.account_unreadable_body), fontSize = 16.sp, color = colors.incomingText, textAlign = TextAlign.Center,
                modifier = Modifier.fillMaxWidth())
            status?.takeIf(String::isNotBlank)?.let {
                Text(it, fontSize = 13.sp, color = colors.incomingSecondary, textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth())
            }
            OutlinedButton(onClick = onRetry, shape = RoundedCornerShape(14.dp), modifier = Modifier.padding(top = 8.dp).heightIn(min = 48.dp)) {
                Text(stringResource(R.string.account_unreadable_retry), color = colors.accentText)
            }
            // Only when there are no keys here at all: nothing that could open later is ever offered for removal.
            onRemove?.let { TextButton(onClick = it) { Text(stringResource(R.string.space_remove), color = colors.danger) } }
        }
    }
}
