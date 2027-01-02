package team.oranges.tao

import android.text.format.DateUtils
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import java.text.DateFormat
import java.util.Date

/** An order waiting for its device, in orange (docs/client-ui.md §4.22.5). */

/** What a failed request says: the broker's `error` code, else the message. */
internal fun taoFailureText(error: Exception): String = (error as? TaoServerException)?.code ?: error.message ?: error.toString()

/** The paragraph a confirmation gains when a reissue would leave [devices] without the account's keys; else empty. */
@Composable
private fun taoLeftBehindText(devices: List<TaoDevice>?): String =
    if (devices.isNullOrEmpty()) "" else "\n\n" + stringResource(R.string.keys_left_behind, devices.joinToString(", ") { it.label })

/**
 * Settings › Privacy & Security › Devices (docs/client-ui.md §4.22.5, docs/client.md "Remote wipe"):
 * this device, the account's others — when each was last active, or that its erasure waits for it —
 * each with Erase…, and the ones erased in the last 30 days. Refreshed on open and by the top bar.
 */
@Composable
internal fun TaoDevicesPage(repository: TaoRepository, modifier: Modifier, onBack: () -> Unit, keyRotation: Boolean = false) {
    val scope = rememberCoroutineScope()
    val colors = TaoTheme.colors
    var list by remember { mutableStateOf<TaoDeviceList?>(null) }
    var loading by remember { mutableStateOf(false) }
    var problem by remember { mutableStateOf<String?>(null) }
    var confirming by remember { mutableStateOf<TaoDevice?>(null) }
    var confirmingReissue by remember { mutableStateOf(false) }
    fun load() {
        if (loading) return
        loading = true
        scope.launch {
            try { list = repository.devices(); problem = null }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) { problem = taoFailureText(error) }
            finally { loading = false }
        }
    }
    LaunchedEffect(Unit) { load() }
    TaoSettingsPageScaffold(stringResource(R.string.devices_title), modifier, onBack, actions = {
        IconButton(onClick = ::load, enabled = !loading) {
            if (loading) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
            else Icon(Icons.Filled.Refresh, contentDescription = stringResource(R.string.refresh))
        }
    }) {
        val shown = list
        shown?.thisDevice?.let { device ->
            TaoSettingsCard(stringResource(R.string.devices_this)) {
                TaoSettingsRow(device.label, value = stringResource(R.string.devices_this), icon = TaoIcons.Devices)
            }
        }
        if (shown != null && shown.others.isNotEmpty()) TaoSettingsCard(stringResource(R.string.devices_others)) {
            shown.others.forEach { device ->
                Row(Modifier.fillMaxWidth().heightIn(min = 52.dp), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text(device.label, fontSize = 16.sp, color = colors.incomingText, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        when {
                            device.erasing -> Text(stringResource(R.string.devices_erasing), fontSize = 13.sp, color = TaoTheme.colors.warning)
                            device.lastSeenAt != null -> Text(stringResource(R.string.devices_last_seen,
                                DateUtils.getRelativeTimeSpanString(device.lastSeenAt, System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS).toString()),
                                fontSize = 13.sp, color = colors.incomingSecondary)
                        }
                    }
                    if (!device.erasing) TextButton(onClick = { confirming = device }) {
                        Text(stringResource(R.string.devices_erase), color = colors.danger)
                    }
                }
            }
        }
        if (shown != null && shown.erased.isNotEmpty()) TaoSettingsCard(stringResource(R.string.devices_erased_header)) {
            shown.erased.forEach { device ->
                TaoSettingsRow(device.label, value = device.erasedAt?.let {
                    stringResource(R.string.devices_erased, DateFormat.getDateInstance(DateFormat.MEDIUM).format(Date(it)))
                })
            }
        }
        if (keyRotation) TaoSettingsCard(null) {
            // docs/client.md "Key rotation": Reissue Keys… under the list.
            TextButton(onClick = { confirmingReissue = true }, modifier = Modifier.fillMaxWidth()) {
                Text(stringResource(R.string.keys_reissue), color = colors.danger)
            }
        }
        problem?.let { Text(it, fontSize = 13.sp, color = colors.danger) }
        Text(stringResource(R.string.devices_footer), fontSize = 13.sp, color = colors.incomingSecondary, modifier = Modifier.padding(horizontal = 4.dp))
        if (keyRotation) Text(stringResource(R.string.keys_reissue_footer), fontSize = 13.sp, color = colors.incomingSecondary,
            modifier = Modifier.padding(horizontal = 4.dp))
    }
    if (confirmingReissue) {
        val recipients = (listOf(stringResource(R.string.devices_this)) + (list?.keyRecipients?.map { it.label } ?: emptyList())).joinToString(", ")
        AlertDialog(
            onDismissRequest = { confirmingReissue = false },
            title = { Text(stringResource(R.string.keys_reissue_confirm_title)) },
            text = { Text(stringResource(R.string.keys_reissue_confirm_body, recipients) + taoLeftBehindText(list?.leftBehind())) },
            confirmButton = { TextButton(onClick = {
                confirmingReissue = false
                scope.launch {
                    try { repository.reissueKeys() }
                    catch (cancelled: CancellationException) { throw cancelled }
                    catch (error: Exception) { problem = repository.keysReissueFailed(taoFailureText(error)) }
                    load()
                }
            }) { Text(stringResource(R.string.keys_reissue_button), color = colors.danger) } },
            dismissButton = { TextButton(onClick = { confirmingReissue = false }) { Text(stringResource(R.string.cancel)) } }
        )
    }
    confirming?.let { device ->
        AlertDialog(
            onDismissRequest = { confirming = null },
            title = { Text(stringResource(R.string.devices_erase_confirm_title, device.label)) },
            text = { Text(stringResource(R.string.devices_erase_confirm_body) + "\n\n" + stringResource(R.string.erase_one_account_note) +
                // docs/client.md "Key rotation": erasing reissues the keys at once.
                taoLeftBehindText(if (keyRotation) list?.leftBehind(erasing = device) else null)) },
            confirmButton = { TextButton(onClick = {
                confirming = null
                scope.launch {
                    try { repository.eraseDevice(device.deviceId) }
                    catch (cancelled: CancellationException) { throw cancelled }
                    catch (error: Exception) { repository.notify(taoFailureText(error)) }
                    load()
                }
            }) { Text(stringResource(R.string.devices_erase_button), color = colors.danger) } },
            dismissButton = { TextButton(onClick = { confirming = null }) { Text(stringResource(R.string.cancel)) } }
        )
    }
}
