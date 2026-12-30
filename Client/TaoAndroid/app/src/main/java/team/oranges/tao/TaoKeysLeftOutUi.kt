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
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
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

/**
 * docs/client-ui.md §4.22.8, docs/client.md "Key rotation": this device was left out when the account's
 * keys were reissued elsewhere. Full-screen, in the frozen notice's layout: `keys_left_out_title`,
 * `keys_left_out_body`, then **It was me — erase this device** (erases as a remote wipe does) and **It wasn't me**, which shows `keys_left_out_not_me_body`. Nothing else is reachable.
 *
 * §4.22.13, docs/client.md "Signed orders": the same screen for an order the server gave without a signature,
 * with `GppMaybe`. An unconfirmed wipe says `order_unconfirmed_wipe_title` and `_body` with whom the server
 * names, then **Erase This Device** and **Keep**; an unconfirmed deletion says `order_unconfirmed_delete_title`
 * and `_body`, then **Remove from This Device** and **Keep**. The danger button runs after the owner check; Keep
 * hides the screen for this launch.
 */
@Composable
internal fun TaoKeysLeftOutScreen(notice: TaoKeysLeftOutNotice, onErase: () -> Unit, onNotMe: () -> Unit, onKeep: () -> Unit = {}) {
    val colors = TaoTheme.colors
    val wipe = notice.kind == TaoNoticeKind.UNCONFIRMED_WIPE
    val title = when (notice.kind) {
        TaoNoticeKind.LEFT_OUT -> R.string.keys_left_out_title
        TaoNoticeKind.UNCONFIRMED_WIPE -> R.string.order_unconfirmed_wipe_title
        TaoNoticeKind.UNCONFIRMED_DELETION -> R.string.order_unconfirmed_delete_title
    }
    val body = when (notice.kind) {
        TaoNoticeKind.LEFT_OUT -> R.string.keys_left_out_body
        TaoNoticeKind.UNCONFIRMED_WIPE -> R.string.order_unconfirmed_wipe_body
        TaoNoticeKind.UNCONFIRMED_DELETION -> R.string.order_unconfirmed_delete_body
    }
    val danger = when (notice.kind) {
        TaoNoticeKind.LEFT_OUT -> R.string.keys_left_out_erase
        TaoNoticeKind.UNCONFIRMED_WIPE -> R.string.order_unconfirmed_erase
        TaoNoticeKind.UNCONFIRMED_DELETION -> R.string.order_unconfirmed_remove
    }
    // Whom the server names: its administrator, or another device of this account.
    val named = when (notice.by) {
        TaoWipeMarker.BY_ADMIN -> R.string.order_unconfirmed_by_admin
        TaoWipeMarker.BY_ACCOUNT -> R.string.order_unconfirmed_by_account
        else -> null
    }
    Box(Modifier.fillMaxSize().background(colors.paper).safeDrawingPadding(), contentAlignment = Alignment.Center) {
        Column(
            Modifier.widthIn(max = 480.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 28.dp, vertical = 32.dp),
            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            Box(Modifier.size(88.dp).clip(RoundedCornerShape(22.dp)).background(colors.danger.copy(alpha = 0.12f)),
                contentAlignment = Alignment.Center) {
                Icon(if (notice.unconfirmed) TaoIcons.GppMaybe else TaoIcons.Key, contentDescription = null, tint = colors.danger,
                    modifier = Modifier.size(48.dp))
            }
            Text(stringResource(title), fontSize = 24.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center,
                color = colors.incomingText, modifier = Modifier.fillMaxWidth().semantics { liveRegion = LiveRegionMode.Polite })
            Text(stringResource(body), fontSize = 16.sp, color = colors.incomingText, textAlign = TextAlign.Center,
                modifier = Modifier.fillMaxWidth())
            if (wipe && named != null) Text(stringResource(named), fontSize = 15.sp, color = colors.incomingSecondary,
                textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth())
            Button(onClick = onErase, shape = RoundedCornerShape(14.dp),
                colors = ButtonDefaults.buttonColors(containerColor = colors.danger, contentColor = colors.onDanger),
                modifier = Modifier.padding(top = 8.dp).fillMaxWidth().heightIn(min = 48.dp)) {
                Text(stringResource(danger), textAlign = TextAlign.Center)
            }
            if (notice.unconfirmed) {
                OutlinedButton(onClick = onKeep, shape = RoundedCornerShape(14.dp), modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                    Text(stringResource(R.string.order_unconfirmed_keep), color = colors.accentText)
                }
            } else {
                OutlinedButton(onClick = onNotMe, shape = RoundedCornerShape(14.dp), modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                    Text(stringResource(R.string.keys_left_out_not_me), color = colors.accentText)
                }
                if (notice.notMe) Text(stringResource(R.string.keys_left_out_not_me_body), fontSize = 15.sp, color = colors.incomingText,
                    textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth().semantics { liveRegion = LiveRegionMode.Polite })
            }
        }
    }
}

/**
 * docs/client.md "Device request keys", "Another installation bound this id": full-screen, in the
 * keys-left-out notice's layout — `device_key_bound_title`, `device_key_bound_body` and **Move to a New
 * ID** (`device_key_bound_move`), which registers a new device id and starts again under it. Nothing else
 * is reachable; the button waits while a move is under way.
 */
@Composable
internal fun TaoDeviceKeyBoundScreen(notice: TaoDeviceKeyBoundNotice, onMove: () -> Unit) {
    val colors = TaoTheme.colors
    Box(Modifier.fillMaxSize().background(colors.paper).safeDrawingPadding(), contentAlignment = Alignment.Center) {
        Column(
            Modifier.widthIn(max = 480.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 28.dp, vertical = 32.dp),
            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            Box(Modifier.size(88.dp).clip(RoundedCornerShape(22.dp)).background(colors.danger.copy(alpha = 0.12f)),
                contentAlignment = Alignment.Center) {
                Icon(TaoIcons.Key, contentDescription = null, tint = colors.danger, modifier = Modifier.size(48.dp))
            }
            Text(stringResource(R.string.device_key_bound_title), fontSize = 24.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center,
                color = colors.incomingText, modifier = Modifier.fillMaxWidth().semantics { liveRegion = LiveRegionMode.Polite })
            Text(stringResource(R.string.device_key_bound_body), fontSize = 16.sp, color = colors.incomingText, textAlign = TextAlign.Center,
                modifier = Modifier.fillMaxWidth())
            Button(onClick = onMove, enabled = !notice.moving, shape = RoundedCornerShape(14.dp),
                modifier = Modifier.padding(top = 8.dp).fillMaxWidth().heightIn(min = 48.dp)) {
                Text(stringResource(R.string.device_key_bound_move), textAlign = TextAlign.Center)
            }
        }
    }
}
