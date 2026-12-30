package team.oranges.tao

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.Hyphens
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.security.MessageDigest
import java.text.DateFormat
import java.util.Base64
import java.util.Date

/**
 * A key's fingerprint as the Apple clients show it (`TaoKeyFingerprint`, docs/client-ui.md §4.15):
 * the first 16 bytes of the SHA-256 of the raw key as 8 groups of 4 uppercase hex digits, four on
 * each of two lines. The key is base64url, padded or not; null when it does not decode.
 */
internal fun taoKeyFingerprint(encodedKey: String): String? {
    val standard = encodedKey.replace('-', '+').replace('_', '/')
    val key = try { Base64.getDecoder().decode(standard + "=".repeat((4 - standard.length % 4) % 4)) } catch (_: IllegalArgumentException) { return null }
    val groups = MessageDigest.getInstance("SHA-256").digest(key).take(16).joinToString("") { "%02X".format(it.toInt() and 0xFF) }.chunked(4)
    return groups.take(4).joinToString(" ") + "\n" + groups.drop(4).joinToString(" ")
}

/** The three segments of Contact Info's shared items (docs/client-ui.md §4.15). */
internal enum class TaoSharedItemsKind { MEDIA, FILES, VOICE }

/** One attachment Contact Info lists or the media viewer shows: its message and its place among the message's attachments. */
internal data class TaoSharedItem(val message: TaoMessage, val index: Int) {
    val attachment: TaoAttachment get() = message.attachments[index]
    val key: String get() = "${message.messageId}#$index"
}

/** A photo or a video, a voice note, or a file — a movie sent as a file stays a file (G-16 `sharedFiles`). */
internal fun taoSharedItemsKind(attachment: TaoAttachment): TaoSharedItemsKind = when {
    taoIsMedia(attachment) -> TaoSharedItemsKind.MEDIA
    attachment.kind == "audio" -> TaoSharedItemsKind.VOICE
    else -> TaoSharedItemsKind.FILES
}

/** A chat's shared items by segment, newest message first, roots and thread replies together (G-16); `messages` in causal order. */
internal fun taoSharedItems(messages: List<TaoMessage>): Map<TaoSharedItemsKind, List<TaoSharedItem>> =
    messages.asReversed().flatMap { message -> message.attachments.indices.map { TaoSharedItem(message, it) } }
        .groupBy { taoSharedItemsKind(it.attachment) }

/** How many items a segment shows before See All (§4.15). */
internal const val TAO_SHARED_PREVIEW_COUNT = 6

/** The line under the name (§4.15): "Bot · online", "Bot", "Person" — or "Contact" for a kind nobody knows, never a claim. */
internal enum class TaoContactInfoKind { PERSON, BOT, BOT_ONLINE, CONTACT }

internal fun taoContactInfoKind(contact: TaoContact, online: Boolean): TaoContactInfoKind = when (contact.kind) {
    "bot" -> if (online) TaoContactInfoKind.BOT_ONLINE else TaoContactInfoKind.BOT
    "person" -> TaoContactInfoKind.PERSON
    else -> TaoContactInfoKind.CONTACT
}

/** The buttons under the name (§4.15): Talk, the walkie, first. */
internal enum class TaoContactInfoAction { TALK, PIN, UNPIN, MARK_UNREAD, MARK_READ }

internal fun taoContactInfoActions(pinned: Boolean, unread: Int, talk: Boolean = true): List<TaoContactInfoAction> = listOfNotNull(
    TaoContactInfoAction.TALK.takeIf { talk },
    if (pinned) TaoContactInfoAction.UNPIN else TaoContactInfoAction.PIN,
    if (unread > 0) TaoContactInfoAction.MARK_READ else TaoContactInfoAction.MARK_UNREAD
)

/** The page's sections in order (§4.15). */
internal enum class TaoContactInfoSection { ACCOUNT_ID, SECURITY, ABOUT_BOTS, OTHER_APPS, PINNED, SHARED_ITEMS, SHARE_CONTACT, BLOCK_REPORT, REMOVE }

/**
 * The fingerprint only when the key decodes, the bot caution and the Other Apps switch for bots, the
 * pins when there are any, and Block and Report above Remove Contact… when the broker lists `blocks` or
 * `reports` (docs/client-ui.md §4.22.4) — for a person or a bot, never Saved Messages or We.
 */
internal fun taoContactInfoSections(contact: TaoContact, hasFingerprint: Boolean, pins: Int, blocks: Boolean = false,
                                    reports: Boolean = false): List<TaoContactInfoSection> = buildList {
    add(TaoContactInfoSection.ACCOUNT_ID)
    if (hasFingerprint) add(TaoContactInfoSection.SECURITY)
    if (contact.isBot) { add(TaoContactInfoSection.ABOUT_BOTS); add(TaoContactInfoSection.OTHER_APPS) }
    if (pins > 0) add(TaoContactInfoSection.PINNED)
    add(TaoContactInfoSection.SHARED_ITEMS)
    add(TaoContactInfoSection.SHARE_CONTACT)
    if ((blocks || reports) && contact.kind != "system" && contact.kind != TaoWe.KIND) add(TaoContactInfoSection.BLOCK_REPORT)
    add(TaoContactInfoSection.REMOVE)
}

/** What `GET /v1/delegations` granted — except that a switch on its way keeps the position it was flipped to (iOS `refreshSelfSyncDelegations`). */
internal fun taoMergedDelegates(granted: Set<String>, shown: Set<String>, pending: Set<String>): Set<String> =
    (granted - pending) + (shown intersect pending)

/**
 * Contact Info (docs/client-ui.md §4.15): the page over the open chat that shows what the app
 * knows of its contact — the account id, the key fingerprint, the pins and everything the chat
 * shared — and the doors to Pin Chat, Mark as Unread and Remove Contact. A pin steps back to the
 * chat and jumps there; a photo opens the media viewer.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TaoContactInfoScreen(state: TaoAppState, repository: TaoRepository, contactId: String, onBack: () -> Unit, onJumpToPin: (TaoPin) -> Unit) {
    val contact = state.contacts.firstOrNull { it.accountId == contactId }
    // Removed here or on another device: the page goes, and the chat says what happened (§4.15 "States").
    LaunchedEffect(contact == null) { if (contact == null) onBack() }
    if (contact == null) return
    var seeAll by rememberSaveable(contactId) { mutableStateOf<TaoSharedItemsKind?>(null) }
    // The shared items go out with the state only while this page is on screen.
    DisposableEffect(contactId) {
        repository.showContactInfo(contactId)
        onDispose { repository.hideContactInfo(contactId) }
    }
    // Voice notes play here as they do in the chat, one at a time.
    val context = LocalContext.current
    val player = remember { TaoVoicePlayer(context) }
    DisposableEffect(player) { onDispose { player.release() } }
    CompositionLocalProvider(LocalTaoVoicePlayer provides player) {
        val kind = seeAll
        if (kind != null) TaoSharedItemsPage(state, repository, kind, onBack = { seeAll = null })
        else TaoContactInfoPage(state, repository, contact, onBack, onJumpToPin, onSeeAll = { seeAll = it })
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun TaoContactInfoPage(
    state: TaoAppState,
    repository: TaoRepository,
    contact: TaoContact,
    onBack: () -> Unit,
    onJumpToPin: (TaoPin) -> Unit,
    onSeeAll: (TaoSharedItemsKind) -> Unit
) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val scope = rememberCoroutineScope()
    val id = contact.accountId
    val fingerprint = remember(contact.encryptionPublicKey) { taoKeyFingerprint(contact.encryptionPublicKey) }
    var confirmRemove by remember { mutableStateOf(false) }
    var sharing by remember { mutableStateOf(false) }
    var confirmBlock by remember { mutableStateOf(false) }
    var reporting by remember { mutableStateOf(false) }
    val blocked = id in state.blocked
    BackHandler(onBack = onBack)
    // docs/client.md "Blocking and reporting": the list is read again whenever Contact Info opens.
    if (state.supportsBlocks) LaunchedEffect(id) { repository.refreshBlocks() }
    // docs/client.md "Frozen accounts": so is whether the contact is switched off.
    if (state.supportsAccountFreeze) LaunchedEffect(id) { repository.refreshFrozenMark(id) }
    if (contact.isBot) LaunchedEffect(id) { repository.refreshSelfSyncDelegations() }
    TaoInfoScaffold(stringResource(R.string.contact_info), onBack) {
        TaoContactInfoIdentity(contact, online = id in state.onlineBots, frozen = id in state.frozenContacts)
        val summary = state.chats.firstOrNull { it.contact.accountId == id }
        val talk = LocalTaoWalkie.current
        TaoContactInfoButtons(taoContactInfoActions(summary?.pinned == true, summary?.unread ?: 0)) { action ->
            scope.launch {
                when (action) {
                    TaoContactInfoAction.TALK -> talk(id)
                    TaoContactInfoAction.PIN -> repository.setChatPinned(id, true)
                    TaoContactInfoAction.UNPIN -> repository.setChatPinned(id, false)
                    TaoContactInfoAction.MARK_UNREAD -> repository.markChatUnread(id)
                    TaoContactInfoAction.MARK_READ -> repository.markChatRead(id)
                }
            }
        }
        TaoMuteSection(state, repository, contact)
        taoContactInfoSections(contact, fingerprint != null, state.openPins.size, state.supportsBlocks, state.supportsReports).forEach { section ->
            when (section) {
                TaoContactInfoSection.ACCOUNT_ID -> TaoInfoSection(stringResource(R.string.account_id)) {
                    TaoAccountIdRow(id) { repository.log(context.getString(R.string.activity_account_id_copied)) }
                }
                TaoContactInfoSection.SECURITY -> TaoInfoSection(stringResource(R.string.contact_info_security)) {
                    // docs/client.md "Key pinning and the safety code": the 60 digits, their Baukode, the held key and the verified mark.
                    val safetyCode = remember(contact.encryptionPublicKey, contact.signingPublicKey) { repository.safetyCode(id) }
                    if (safetyCode != null) {
                        val timeFormat = remember { DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT) }
                        contact.pendingKeys?.let { pending ->
                            // No signed key yet: the code below is of the keys the broker gave; compare it before accepting.
                            if (pending.unsigned) TaoInfoNote(stringResource(R.string.key_unsigned_footnote, contact.displayName))
                            else TaoInfoNote(stringResource(R.string.key_changed_notice, contact.displayName, timeFormat.format(Date(pending.seenAt))))
                            TextButton(onClick = { scope.launch { repository.acceptPendingKeys(id) } }) {
                                Text(stringResource(if (pending.unsigned) R.string.key_unsigned_accept else R.string.key_changed_accept))
                            }
                        }
                        Text(stringResource(R.string.safety_code), fontSize = 12.sp, color = colors.incomingSecondary)
                        SelectionContainer {
                            Text(TaoKeyPinning.formatted(safetyCode), fontFamily = FontFamily.Monospace, fontSize = 17.sp, lineHeight = 24.sp, color = colors.incomingText)
                        }
                        repository.safetyCodeLink(id)?.let { TaoCode(TaoCodeContent(it), 320.dp, stringResource(R.string.baukode_safety_label)) }
                        TaoInfoNote(stringResource(R.string.safety_code_compare, contact.displayName))
                        val verifiedAt = contact.keysVerifiedAt
                        if (verifiedAt != null) {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                Text(stringResource(R.string.safety_code_verified, timeFormat.format(Date(verifiedAt))), fontSize = 14.sp, color = colors.incomingText)
                                TextButton(onClick = { scope.launch { repository.setKeysVerified(id, false) } }) { Text(stringResource(R.string.safety_code_unmark)) }
                            }
                        } else {
                            TextButton(onClick = { scope.launch { repository.setKeysVerified(id, true) } }) { Text(stringResource(R.string.safety_code_mark_verified)) }
                        }
                    }
                    Row(verticalAlignment = Alignment.Top) {
                        Icon(TaoIcons.Key, contentDescription = null, tint = colors.incomingSecondary, modifier = Modifier.size(20.dp))
                        Column(Modifier.padding(start = 12.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(stringResource(R.string.key_fingerprint), fontSize = 12.sp, color = colors.incomingSecondary)
                            SelectionContainer {
                                Text(fingerprint.orEmpty(), fontFamily = FontFamily.Monospace, fontSize = 15.sp, lineHeight = 21.sp, color = colors.incomingText)
                            }
                        }
                    }
                    TaoInfoNote(stringResource(R.string.fingerprint_compare, contact.displayName))
                }
                TaoContactInfoSection.ABOUT_BOTS -> TaoInfoSection(stringResource(R.string.about_bots)) {
                    Row(verticalAlignment = Alignment.Top) {
                        Icon(TaoIcons.Bot, contentDescription = null, tint = colors.incomingSecondary, modifier = Modifier.size(20.dp))
                        TaoInfoNote(stringResource(R.string.about_bots_text), Modifier.padding(start = 12.dp))
                    }
                }
                TaoContactInfoSection.OTHER_APPS -> TaoInfoSection(stringResource(R.string.other_apps)) {
                    val label = stringResource(R.string.other_apps_switch)
                    Row(Modifier.fillMaxWidth().heightIn(min = 44.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text(label, fontSize = 15.sp, color = colors.incomingText, modifier = Modifier.weight(1f).padding(end = 12.dp))
                        Switch(checked = id in state.selfSyncDelegates, enabled = id !in state.selfSyncPending,
                            colors = SwitchDefaults.colors(checkedTrackColor = colors.accentFill),
                            modifier = Modifier.semantics { contentDescription = label },
                            onCheckedChange = { enabled -> scope.launch { repository.setSelfSyncDelegation(id, enabled) } })
                    }
                    TaoInfoNote(stringResource(R.string.other_apps_footnote, contact.displayName))
                }
                TaoContactInfoSection.PINNED -> TaoInfoSection(stringResource(R.string.pinned_messages_count, state.openPins.size)) {
                    TaoPinnedList(state, onJumpToPin)
                }
                TaoContactInfoSection.SHARED_ITEMS -> TaoSharedItemsPreview(state, repository, onSeeAll)
                // Share Contact… (§4.15): the forward picker, We and Saved Messages among its chats; the card goes at once.
                TaoContactInfoSection.SHARE_CONTACT -> Row(
                    Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp)).clickable { sharing = true },
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Icon(TaoIcons.PersonAdd, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(20.dp))
                    Text(stringResource(R.string.share_contact), color = colors.accentText, fontSize = 16.sp, modifier = Modifier.padding(start = 12.dp))
                }
                TaoContactInfoSection.BLOCK_REPORT -> Column {
                    if (state.supportsBlocks) {
                        if (blocked) TaoInfoActionRow(stringResource(R.string.unblock_contact, contact.displayName), TaoIcons.Block, destructive = false) {
                            scope.launch { repository.unblock(id) }
                        } else TaoInfoActionRow(stringResource(R.string.block_contact, contact.displayName), TaoIcons.Block, destructive = true) { confirmBlock = true }
                    }
                    if (state.supportsReports) TaoInfoActionRow(stringResource(R.string.report_contact, contact.displayName), TaoIcons.Report, destructive = true) {
                        reporting = true
                    }
                }
                TaoContactInfoSection.REMOVE -> Row(
                    Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp)).clickable { confirmRemove = true },
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Icon(TaoIcons.Delete, contentDescription = null, tint = colors.danger, modifier = Modifier.size(20.dp))
                    Text(stringResource(R.string.remove_contact_ellipsis), color = colors.danger, fontSize = 16.sp, modifier = Modifier.padding(start = 12.dp))
                }
            }
        }
    }
    if (sharing) TaoChatPicker(state, stringResource(R.string.share_contact_title), stringResource(R.string.preview_contact, contact.displayName),
        onDismiss = { sharing = false }) { chatId ->
        sharing = false
        scope.launch { repository.shareContact(id, chatId) }
    }
    if (confirmBlock) TaoBlockConfirmDialog(contact.displayName, onBlock = { confirmBlock = false; scope.launch { repository.block(id) } },
        onDismiss = { confirmBlock = false })
    if (reporting) TaoReportSheet(repository, TaoReportTarget(id, contact.displayName, chatId = id), state.supportsBlocks) { reporting = false }
    if (confirmRemove) AlertDialog(
        onDismissRequest = { confirmRemove = false },
        title = { Text(stringResource(R.string.remove_contact_title, contact.displayName)) },
        text = { Text(stringResource(R.string.remove_contact_explanation)) },
        confirmButton = { TextButton(onClick = { confirmRemove = false; scope.launch { repository.removeContact(id) } }) {
            Text(stringResource(R.string.remove), color = colors.danger)
        } },
        dismissButton = { TextButton(onClick = { confirmRemove = false }) { Text(stringResource(R.string.cancel)) } }
    )
}

/** Contact Info and its See All pages: a back arrow, the title, and the page scrolling under it. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TaoInfoScaffold(title: String, onBack: () -> Unit, content: @Composable ColumnScope.() -> Unit) {
    val colors = TaoTheme.colors
    Scaffold(
        containerColor = colors.paper,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.paper),
                navigationIcon = { IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = stringResource(R.string.back)) } },
                title = { Text(title, fontWeight = FontWeight.SemiBold, fontSize = 17.sp) }
            )
        }
    ) { padding ->
        Column(
            Modifier.fillMaxSize().padding(padding).verticalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 16.dp),
            verticalArrangement = Arrangement.spacedBy(28.dp),
            content = content
        )
    }
}

/** The avatar, a square as wide as the page (TaoAvatarHero), the name and what the contact is — "Bot · online" for a bot that answers now. */
@Composable
private fun TaoContactInfoIdentity(contact: TaoContact, online: Boolean, frozen: Boolean = false) {
    val colors = TaoTheme.colors
    val subtitle = stringResource(when (taoContactInfoKind(contact, online)) {
        TaoContactInfoKind.BOT_ONLINE -> R.string.bot_online
        TaoContactInfoKind.BOT -> R.string.bot_badge
        TaoContactInfoKind.PERSON -> R.string.contact_kind_person
        TaoContactInfoKind.CONTACT -> R.string.contact_kind_unknown
    })
    // docs/protocol.md "Account trust": a server-trusted bot wears 🤖 before "Bot", and says why under it.
    val frozenInfo = if (frozen) stringResource(R.string.frozen_contact_info) else null
    val spoken = (if (contact.serverReads) "${contact.displayName}, $subtitle, ${stringResource(R.string.server_bot)}" else "${contact.displayName}, $subtitle") +
        (frozenInfo?.let { ", $it" } ?: "")
    Column(Modifier.fillMaxWidth().clearAndSetSemantics { contentDescription = spoken; heading() },
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        TaoAvatarHero(contact, Modifier.padding(bottom = 8.dp))
        Text(contact.displayName, fontSize = 22.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingText, textAlign = TextAlign.Center)
        Text(taoServerBotMarked(subtitle, contact.serverReads), fontSize = 15.sp, color = colors.incomingSecondary)
        // docs/client-ui.md §4.22.7: `frozen_contact_info` under the name.
        frozenInfo?.let { Text(it, fontSize = 14.sp, lineHeight = 18.sp, color = colors.incomingSecondary, textAlign = TextAlign.Center,
            modifier = Modifier.padding(horizontal = 16.dp)) }
    }
    if (contact.serverReads) Text(stringResource(R.string.server_reads_explanation), fontSize = 13.sp, lineHeight = 17.sp, color = colors.incomingSecondary,
        textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp))
}

/** 72 × 56 rounded buttons, an icon over a label that wraps its second word; larger text makes them taller, never cut. */
@Composable
internal fun TaoContactInfoButtons(actions: List<TaoContactInfoAction>, onAction: (TaoContactInfoAction) -> Unit) {
    val colors = TaoTheme.colors
    val walkie = stringResource(R.string.walkie_talkie)
    val wide = taoLargeText()
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        actions.forEach { action ->
            val (title, icon) = taoContactInfoActionLabel(action)
            Column(
                (if (wide) Modifier.weight(1f) else Modifier.width(72.dp)).heightIn(min = 56.dp).clip(RoundedCornerShape(14.dp)).background(colors.incomingBubble)
                    .clickable { onAction(action) }
                    // TalkBack names Talk by what it opens, as iOS does.
                    .then(if (action == TaoContactInfoAction.TALK) Modifier.clearAndSetSemantics { contentDescription = walkie } else Modifier)
                    .padding(horizontal = 4.dp, vertical = 4.dp),
                horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center
            ) {
                Icon(icon, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(18.dp))
                Text(title, fontSize = 11.sp, lineHeight = 12.sp, color = colors.accentText, textAlign = TextAlign.Center,
                    style = LocalTextStyle.current.copy(hyphens = Hyphens.Auto))
            }
        }
    }
}

@Composable
private fun taoContactInfoActionLabel(action: TaoContactInfoAction): Pair<String, ImageVector> = when (action) {
    TaoContactInfoAction.TALK -> stringResource(R.string.talk) to TaoIcons.Talk
    TaoContactInfoAction.PIN -> stringResource(R.string.pin_chat) to TaoIcons.Pin
    TaoContactInfoAction.UNPIN -> stringResource(R.string.unpin_chat) to TaoIcons.Pin
    TaoContactInfoAction.MARK_UNREAD -> stringResource(R.string.mark_as_unread) to TaoIcons.MarkUnread
    TaoContactInfoAction.MARK_READ -> stringResource(R.string.mark_as_read) to TaoIcons.MarkRead
}

/** A section: its title in small capitals over its rows. */
@Composable
internal fun TaoInfoSection(title: String, content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(title.uppercase(), fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = TaoTheme.colors.incomingSecondary,
            modifier = Modifier.semantics { heading() })
        content()
    }
}

@Composable
internal fun TaoInfoNote(text: String, modifier: Modifier = Modifier) {
    Text(text, fontSize = 12.sp, lineHeight = 16.sp, color = TaoTheme.colors.incomingSecondary, modifier = modifier)
}

/** The account id, short, as one copy button; the row itself says "Copied ✓" for two seconds, and `onCopied` logs it (§4.21 class E). */
@Composable
internal fun TaoAccountIdRow(accountId: String, onCopied: () -> Unit) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copied) { if (copied) { delay(2_000); copied = false } }
    val label = stringResource(R.string.copy_account_id)
    Row(
        Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp))
            .clickable { taoCopy(context, "Account ID", accountId); copied = true; onCopied() }
            .clearAndSetSemantics { contentDescription = label },
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(if (copied) stringResource(R.string.copied) else taoShortAccount(accountId), fontFamily = FontFamily.Monospace, fontSize = 12.sp,
            color = colors.incomingText, maxLines = 1, modifier = Modifier.weight(1f))
        Icon(TaoIcons.Copy, contentDescription = null, tint = colors.incomingSecondary, modifier = Modifier.size(16.dp))
    }
}

/** The chat's pins, newest first: each one's preview and when it was pinned; a tap goes to it. */
@Composable
private fun TaoPinnedList(state: TaoAppState, onJump: (TaoPin) -> Unit) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val hint = stringResource(R.string.pin_jump_hint)
    state.openPins.forEach { pin ->
        Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp)).clickable(onClickLabel = hint) { onJump(pin) },
            verticalAlignment = Alignment.CenterVertically) {
            Text(taoPinPreview(context, pin, state.pinnedMessages[pin.pinId]), fontSize = 15.sp, color = colors.incomingText, maxLines = 1,
                overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
            Text(TaoTime.row(context, pin.pinnedAt), fontSize = 12.sp, color = colors.incomingSecondary, modifier = Modifier.padding(start = 8.dp))
            Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null, tint = colors.incomingSecondary.copy(alpha = 0.6f),
                modifier = Modifier.size(18.dp))
        }
    }
}

/** Media | Files | Voice, the first six of the one picked, and See All when there are more. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TaoSharedItemsPreview(state: TaoAppState, repository: TaoRepository, onSeeAll: (TaoSharedItemsKind) -> Unit) {
    val colors = TaoTheme.colors
    var segment by rememberSaveable { mutableStateOf(TaoSharedItemsKind.MEDIA) }
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        val kinds = TaoSharedItemsKind.entries
        SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
            kinds.forEachIndexed { index, kind ->
                SegmentedButton(selected = segment == kind, onClick = { segment = kind }, shape = SegmentedButtonDefaults.itemShape(index, kinds.size),
                    icon = {}, colors = SegmentedButtonDefaults.colors(activeContainerColor = colors.unreadBandFill, activeContentColor = colors.accentText,
                        inactiveContainerColor = colors.paper)) {
                    Text(stringResource(taoSharedItemsTitle(kind)))
                }
            }
        }
        val items = state.sharedItems[segment].orEmpty()
        if (items.isEmpty()) Text(stringResource(taoSharedItemsEmpty(segment)), fontSize = 15.sp, color = colors.incomingSecondary)
        else {
            TaoSharedItemsContent(repository, segment, items.take(TAO_SHARED_PREVIEW_COUNT))
            if (items.size > TAO_SHARED_PREVIEW_COUNT) Row(
                Modifier.align(Alignment.End).heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp)).clickable { onSeeAll(segment) }.padding(horizontal = 4.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(stringResource(R.string.see_all), color = colors.accentText, fontSize = 15.sp)
                Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(18.dp))
            }
        }
    }
}

/** See All: one segment's whole grid or list. */
@Composable
internal fun TaoSharedItemsPage(state: TaoAppState, repository: TaoRepository, kind: TaoSharedItemsKind, onBack: () -> Unit) {
    BackHandler(onBack = onBack)
    TaoInfoScaffold(stringResource(taoSharedItemsTitle(kind)), onBack) {
        val items = state.sharedItems[kind].orEmpty()
        if (items.isEmpty()) Text(stringResource(taoSharedItemsEmpty(kind)), fontSize = 15.sp, color = TaoTheme.colors.incomingSecondary)
        else TaoSharedItemsContent(repository, kind, items)
    }
}

/**
 * One segment drawn the same way on Contact Info and on See All: photos and videos in a three-column
 * grid that open the media viewer, files as file chips, voice notes as rows that play in place.
 */
@Composable
private fun TaoSharedItemsContent(repository: TaoRepository, kind: TaoSharedItemsKind, items: List<TaoSharedItem>) {
    when (kind) {
        TaoSharedItemsKind.MEDIA -> Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            val viewer = LocalTaoMediaViewer.current
            items.chunked(3).forEach { row ->
                Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    row.forEach { item ->
                        val open = { viewer?.invoke(TaoMediaViewerTarget.Media(item)); Unit }
                        if (taoIsPlayableVideo(item.attachment)) TaoSharedVideoTile(item, Modifier.weight(1f), open)
                        else TaoSharedMediaTile(repository, item, Modifier.weight(1f), open)
                    }
                    repeat(3 - row.size) { Spacer(Modifier.weight(1f)) }
                }
            }
        }
        TaoSharedItemsKind.FILES -> Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            items.forEach { TaoAttachmentRow(repository, it.message, it.attachment, outgoing = false) }
        }
        TaoSharedItemsKind.VOICE -> Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            items.forEach { TaoVoiceNote(repository, it.message, it.index, it.attachment, outgoing = false) }
        }
    }
}

/** One square photo of the grid, decoded small. */
@Composable
private fun TaoSharedMediaTile(repository: TaoRepository, item: TaoSharedItem, modifier: Modifier, onOpen: () -> Unit) {
    val colors = TaoTheme.colors
    var image by remember(item.key, item.attachment) { mutableStateOf<ImageBitmap?>(null) }
    LaunchedEffect(item.key, item.attachment) {
        image = try {
            val bytes = repository.attachmentBytes(item.message, item.attachment)
            try { taoDecodePreview(bytes, maxSide = 384) } finally { bytes.fill(0) }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { null }
    }
    val name = stringResource(R.string.image_open, item.attachment.filename)
    Box(modifier.aspectRatio(1f).clip(RoundedCornerShape(8.dp)).background(colors.codeBackgroundIncoming)
        .clickable(onClick = onOpen).semantics { contentDescription = name }, contentAlignment = Alignment.Center) {
        val bitmap = image
        if (bitmap != null) Image(bitmap, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
        else Icon(TaoIcons.Image, contentDescription = null, tint = colors.incomingSecondary)
    }
}

private fun taoSharedItemsTitle(kind: TaoSharedItemsKind): Int = when (kind) {
    TaoSharedItemsKind.MEDIA -> R.string.shared_media
    TaoSharedItemsKind.FILES -> R.string.shared_files
    TaoSharedItemsKind.VOICE -> R.string.shared_voice
}

private fun taoSharedItemsEmpty(kind: TaoSharedItemsKind): Int = when (kind) {
    TaoSharedItemsKind.MEDIA -> R.string.shared_media_empty
    TaoSharedItemsKind.FILES -> R.string.shared_files_empty
    TaoSharedItemsKind.VOICE -> R.string.shared_voice_empty
}
