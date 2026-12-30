package team.oranges.tao

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Notifications
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch

/** The crossed bell after a muted chat's name, in its row and its header (docs/client-ui.md §4.22.18). */
@Composable
internal fun TaoMutedBell(modifier: Modifier = Modifier) {
    Icon(TaoIcons.NotificationsOff, contentDescription = stringResource(R.string.muted_label), tint = TaoTheme.colors.incomingSecondary,
        modifier = modifier.size(14.dp))
}

/** The state on the right of the Notifications row: On, until when, or Muted. */
@Composable
internal fun taoMuteStateText(mute: TaoMute?): String = when {
    mute == null -> stringResource(R.string.notifications_on)
    mute.untilMs == null -> stringResource(R.string.muted_forever)
    else -> stringResource(R.string.mute_until, taoMuteEndText(mute.untilMs))
}

/**
 * **Notifications** in Contact Info, We's page and Group Info (docs/client-ui.md §4.22.18): the chat's
 * state, which opens the three lengths of a mute and Unmute. Under it, who set it when it was the server
 * admin, and that the server knows. Nothing where the broker keeps no mutes, nor for Saved Messages.
 */
@Composable
internal fun TaoMuteSection(state: TaoAppState, repository: TaoRepository, contact: TaoContact) {
    if (!state.supportsChatMute || !taoCanMute(contact)) return
    val scope = rememberCoroutineScope()
    TaoMuteSection(state.muted[contact.accountId]) { choice -> scope.launch { repository.setMute(contact.accountId, choice) } }
}

/** `onChoose` gets null for Unmute. */
@Composable
internal fun TaoMuteSection(mute: TaoMute?, onChoose: (TaoMuteChoice?) -> Unit) {
    val colors = TaoTheme.colors
    var menu by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Box {
            Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp)).clickable(role = Role.DropdownList) { menu = true },
                verticalAlignment = Alignment.CenterVertically) {
                Icon(if (mute == null) Icons.Filled.Notifications else TaoIcons.NotificationsOff, contentDescription = null, tint = colors.incomingSecondary,
                    modifier = Modifier.size(20.dp))
                Text(stringResource(R.string.notifications), fontSize = 16.sp, color = colors.incomingText, modifier = Modifier.padding(start = 12.dp, end = 12.dp).weight(1f))
                Text(taoMuteStateText(mute), fontSize = 15.sp, color = colors.incomingSecondary)
            }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                @Composable fun item(title: Int, choice: TaoMuteChoice?) =
                    DropdownMenuItem(text = { Text(stringResource(title)) }, onClick = { menu = false; onChoose(choice) })
                item(R.string.mute_hour, TaoMuteChoice.HOUR)
                item(R.string.mute_morning, TaoMuteChoice.MORNING)
                item(R.string.mute_forever, TaoMuteChoice.FOREVER)
                if (mute != null) item(R.string.unmute, null)
            }
        }
        if (mute?.byAdmin == true) TaoInfoNote(stringResource(R.string.muted_by_admin))
        TaoInfoNote(stringResource(R.string.mute_footer))
    }
}

/** We's page (docs/client-ui.md §4.22.18): We is no contact, so all it has is the chat's Notifications. */
@Composable
internal fun TaoWeInfoScreen(state: TaoAppState, repository: TaoRepository, onBack: () -> Unit) {
    val contact = state.contacts.firstOrNull { it.accountId == TaoWe.CHAT_ID } ?: return
    androidx.activity.compose.BackHandler(onBack = onBack)
    TaoInfoScaffold(TaoWe.NAME, onBack) {
        Column(Modifier.fillMaxWidth().semantics { heading() }, horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
            TaoAvatar(contact, 96.dp)
            Text(TaoWe.NAME, fontSize = 22.sp, fontWeight = FontWeight.SemiBold, color = TaoTheme.colors.incomingText)
        }
        TaoMuteSection(state, repository, contact)
    }
}
