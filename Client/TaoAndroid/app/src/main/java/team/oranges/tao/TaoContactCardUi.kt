package team.oranges.tao

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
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
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch

/**
 * What a contact card offers (docs/client-ui.md §4.9): Message for an account in the roster, Add for one that is not, nothing for one's own
 * — and nothing for a known technical account, which is never suggested as a contact (docs/client.md "Technical accounts").
 */
internal enum class TaoContactCardAction { MESSAGE, ADD, SELF, NONE }

internal fun taoContactCardAction(card: TaoContactCard, ownAccountId: String?, contacts: List<TaoContact>): TaoContactCardAction = when {
    card.accountId == ownAccountId -> TaoContactCardAction.SELF
    contacts.any { it.accountId == card.accountId && it.technical } -> TaoContactCardAction.NONE
    contacts.any { it.accountId == card.accountId && (it.kind == "person" || it.kind == "bot") } -> TaoContactCardAction.MESSAGE
    else -> TaoContactCardAction.ADD
}

/** The line under a card's name: "Bot", "Person", or "Contact" when its sender did not say — never a claim. */
internal fun taoContactCardKind(card: TaoContactCard): TaoContactInfoKind = when (card.kind) {
    "bot" -> TaoContactInfoKind.BOT
    "person" -> TaoContactInfoKind.PERSON
    else -> TaoContactInfoKind.CONTACT
}

/**
 * A contact card inside its bubble (docs/client-ui.md §4.9): the account's 40 dp avatar — its
 * public picture once loaded, the initials until then — its name and kind, and one full-width
 * button: Message, Add, or for one's own account "This is you".
 */
@Composable
internal fun TaoContactCardView(card: TaoContactCard, state: TaoAppState, repository: TaoRepository, outgoing: Boolean, modifier: Modifier = Modifier) {
    val colors = TaoTheme.colors
    val scope = rememberCoroutineScope()
    val action = taoContactCardAction(card, state.accountId, state.contacts)
    val known = state.contacts.firstOrNull { it.accountId == card.accountId }
    val name = card.displayName.ifBlank { known?.displayName ?: taoShortAccount(card.accountId) }
    var avatar by remember(card.accountId) { mutableStateOf(if (action == TaoContactCardAction.SELF) state.ownAvatar else known?.avatar) }
    LaunchedEffect(card.accountId) { if (avatar == null) avatar = repository.cardAvatar(card.accountId) }
    var adding by remember(card.accountId) { mutableStateOf(false) }
    val kind = stringResource(when (taoContactCardKind(card)) {
        TaoContactInfoKind.BOT, TaoContactInfoKind.BOT_ONLINE -> R.string.bot_badge
        TaoContactInfoKind.PERSON -> R.string.contact_kind_person
        TaoContactInfoKind.CONTACT -> R.string.contact_kind_unknown
    })
    val text = if (outgoing) colors.outgoingText else colors.incomingText
    val secondary = if (outgoing) colors.outgoingSecondary else colors.incomingSecondary
    val label = stringResource(R.string.contact_card, name)
    Column(modifier, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(Modifier.clearAndSetSemantics { contentDescription = "$label, $kind" }, verticalAlignment = Alignment.CenterVertically) {
            TaoAvatar(TaoContact(card.accountId, name, card.encryptionPublicKey, card.signingPublicKey, card.kind ?: "person", avatar = avatar), 40.dp)
            Column(Modifier.padding(start = 10.dp)) {
                Text(name, fontSize = 16.sp, fontWeight = FontWeight.SemiBold, color = text, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(kind, fontSize = 13.sp, color = secondary)
            }
        }
        if (action == TaoContactCardAction.SELF) Text(stringResource(R.string.contact_card_you), fontSize = 13.sp, color = secondary)
        else if (action != TaoContactCardAction.NONE) OutlinedButton(
            onClick = {
                if (action == TaoContactCardAction.MESSAGE) scope.launch { repository.openChat(card.accountId) }
                else scope.launch { adding = true; try { repository.addFromCard(card) } finally { adding = false } }
            },
            enabled = !adding,
            border = BorderStroke(1.dp, if (outgoing) colors.outgoingSecondary else colors.incomingStroke),
            colors = ButtonDefaults.outlinedButtonColors(contentColor = if (outgoing) colors.outgoingText else colors.accentText),
            modifier = Modifier.fillMaxWidth()
        ) {
            if (adding) CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = secondary)
            else Text(stringResource(if (action == TaoContactCardAction.MESSAGE) R.string.message_contact else R.string.add), fontWeight = FontWeight.SemiBold)
        }
    }
}
