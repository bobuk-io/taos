package team.oranges.tao

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle

/**
 * The offering side of a v2 transfer (docs/protocol.md "Account transfer v2", docs/client-ui.md §4.22.15): the
 * invitation as a Baukode with Copy Link while nobody has joined; then "Add “<label>”?" with the code this device
 * computed, Add and Cancel; then the payload goes. Closing it, or leaving the screen, cancels the rendezvous.
 */
@Composable
internal fun TaoTransferOfferDialog(offer: TaoTransferOfferV2, repository: TaoRepository, onExpired: () -> Unit, onClose: () -> Unit) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val phase by offer.phase.collectAsStateWithLifecycle()
    LaunchedEffect(offer) { offer.run() }
    DisposableEffect(offer) { onDispose { repository.closeTransferOffer(offer) } }
    LaunchedEffect(phase) {
        when (val ended = phase) {
            is TaoTransferOfferV2.Phase.Delivered -> { repository.transferOfferEnded(ended); onClose() }
            is TaoTransferOfferV2.Phase.Ended -> {
                repository.transferOfferEnded(ended)
                if (ended.failure == TaoTransferV2Failure.EXPIRED) onExpired() else onClose()
            }
            else -> Unit
        }
    }
    when (val current = phase) {
        is TaoTransferOfferV2.Phase.Asking -> AlertDialog(
            onDismissRequest = {},
            title = { Text(stringResource(R.string.transfer_v2_add_title, current.label)) },
            text = { Text(stringResource(R.string.transfer_v2_add_body, taoTransferCodeShown(current.code))) },
            confirmButton = { TextButton(onClick = { repository.addTransferDevice(offer) }) { Text(stringResource(R.string.transfer_v2_add)) } },
            dismissButton = { TextButton(onClick = onClose) { Text(stringResource(R.string.cancel)) } }
        )
        is TaoTransferOfferV2.Phase.Sending -> AlertDialog(
            onDismissRequest = {},
            title = { Text(stringResource(R.string.transfer_title)) },
            text = {
                Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp), modifier = Modifier.fillMaxWidth()) {
                    CircularProgressIndicator()
                    Text(stringResource(R.string.transfer_v2_sending), fontSize = 13.sp, color = colors.incomingSecondary)
                }
            },
            confirmButton = { TextButton(onClick = onClose) { Text(stringResource(R.string.cancel)) } }
        )
        else -> AlertDialog(
            modifier = taoCodeDialogModifier, properties = taoCodeDialogProperties,
            onDismissRequest = onClose,
            title = { Text(stringResource(R.string.transfer_title)) },
            text = {
                Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp),
                    modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState())) {
                    TaoCode(TaoCodeContent(offer.link), 320.dp, stringResource(R.string.transfer_title))
                    Text(stringResource(R.string.transfer_v2_scan_hint), fontSize = 13.sp, color = colors.incomingSecondary)
                    Text(stringResource(R.string.transfer_lifetime), fontSize = 13.sp, color = colors.incomingSecondary)
                    Text(stringResource(R.string.transfer_v2_waiting), fontSize = 13.sp, color = colors.incomingSecondary)
                }
            },
            // The link holds no keys: a device with no camera may paste it (it is still a secret for ten minutes).
            dismissButton = { TextButton(onClick = {
                TaoSecretClipboard.copy(context, context.getString(R.string.transfer_title), offer.link)
                repository.log(context.getString(R.string.transfer_v2_link_copied))
            }) { Text(stringResource(R.string.transfer_v2_copy_link)) } },
            confirmButton = { TextButton(onClick = onClose) { Text(stringResource(R.string.cancel)) } }
        )
    }
}

/**
 * The joining side (docs/client-ui.md §4.22.15): the code to compare while the other device decides, and
 * Cancel. Shown from the app's root, onboarding included.
 */
@Composable
internal fun TaoTransferWaitingDialog(waiting: TaoTransferV2Waiting, onCancel: () -> Unit) {
    val colors = TaoTheme.colors
    val shown = taoTransferCodeShown(waiting.code)
    AlertDialog(
        onDismissRequest = {},
        title = { Text(stringResource(R.string.transfer_v2_code_title, shown)) },
        text = {
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp), modifier = Modifier.fillMaxWidth()) {
                Text(shown, fontSize = 34.sp, fontWeight = FontWeight.SemiBold, fontFamily = FontFamily.Monospace,
                    modifier = Modifier.semantics { contentDescription = waiting.code.toCharArray().joinToString(" ") })
                Text(stringResource(R.string.transfer_v2_code_body), fontSize = 15.sp)
                Text(waiting.serverHost, fontSize = 13.sp, color = colors.incomingSecondary)
                CircularProgressIndicator()
            }
        },
        confirmButton = { TextButton(onClick = onCancel) { Text(stringResource(R.string.cancel)) } }
    )
}
