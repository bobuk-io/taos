package team.oranges.tao

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.provider.Settings
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.AccountCircle
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.RadioButtonDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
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
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.app.NotificationManagerCompat
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.common.BitMatrix
import com.google.zxing.qrcode.QRCodeWriter
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.text.NumberFormat
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale

/** The pages Settings opens over its root (docs/client-ui.md §4.16.1, G-29). */
private enum class TaoSettingsPage { APPEARANCE, PROFILE, KEY_FINGERPRINT, SERVER_INFO, CONNECTION, STORAGE, DEVICES, BLOCKED, GROUPS }

/**
 * Settings (docs/client-ui.md §4.16.1): the profile and My QR Code, then Chats, Files,
 * Notifications, Account and Advanced. A row with a chevron opens its page over the root, as the
 * iPhone pushes one; Back returns.
 */
@Composable
internal fun TaoSettingsScreen(state: TaoAppState, repository: TaoRepository, contentPadding: PaddingValues) {
    var page by rememberSaveable { mutableStateOf<TaoSettingsPage?>(null) }
    // Held here, so the root is where it was left when a page closes.
    val rootScroll = rememberScrollState()
    val modifier = Modifier.padding(bottom = contentPadding.calculateBottomPadding())
    val back = { page = null }
    if (page != null) BackHandler(onBack = back)
    when (page) {
        null -> TaoSettingsRoot(state, repository, modifier, rootScroll) { page = it }
        TaoSettingsPage.APPEARANCE -> TaoAppearancePage(modifier, back)
        TaoSettingsPage.PROFILE -> TaoEditProfilePage(state, repository, modifier, back)
        TaoSettingsPage.KEY_FINGERPRINT -> TaoKeyFingerprintPage(state, modifier, back)
        TaoSettingsPage.SERVER_INFO -> TaoServerInfoPage(state, repository, modifier, back)
        TaoSettingsPage.CONNECTION -> TaoConnectionActivityPage(state, repository, modifier, back)
        TaoSettingsPage.STORAGE -> TaoStoragePage(repository, modifier, back)
        TaoSettingsPage.DEVICES -> TaoDevicesPage(repository, modifier, back, keyRotation = state.supportsKeyRotation)
        TaoSettingsPage.BLOCKED -> TaoBlockedPage(state, repository, modifier, back)
        TaoSettingsPage.GROUPS -> TaoGroupsSettingsPage(state, repository, modifier, back)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun TaoSettingsRoot(state: TaoAppState, repository: TaoRepository, modifier: Modifier, scroll: ScrollState, onPage: (TaoSettingsPage) -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val colors = TaoTheme.colors
    var files by remember { mutableStateOf(false) }
    var sharing by remember { mutableStateOf(false) }
    var choosingTextSize by remember { mutableStateOf(false) }
    var transferWarning by remember { mutableStateOf(false) }
    var transferQr by remember { mutableStateOf<TaoTransferQr?>(null) }
    var transferExpired by remember { mutableStateOf(false) }
    fun showTransferQr() {
        transferExpired = false
        scope.launch { transferQr = repository.transferQr() }
    }
    var signingOut by remember { mutableStateOf(false) }
    var confirmingDeletion by remember { mutableStateOf(false) }
    val textSize = rememberTaoMessageTextSize()
    val quickReply = rememberTaoQuickReply()
    var choosingQuickReply by remember { mutableStateOf(false) }
    // Read state, read again on the way back from the system settings the row opens.
    var notifications by remember { mutableStateOf(true) }
    var lockSecure by remember { mutableStateOf(true) }
    var lockBiometrics by remember { mutableStateOf(false) }
    LifecycleResumeEffect(Unit) {
        notifications = NotificationManagerCompat.from(context).areNotificationsEnabled()
        lockSecure = TaoAppLock.deviceSecure(context)
        lockBiometrics = TaoAppLock.hasBiometrics(context)
        onPauseOrDispose { }
    }
    Scaffold(
        containerColor = colors.paper,
        modifier = modifier,
        topBar = {
            TopAppBar(colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.paper),
                title = { Text(stringResource(R.string.tab_settings), fontWeight = FontWeight.SemiBold) })
        }
    ) { padding ->
        Column(Modifier.fillMaxSize().padding(padding).verticalScroll(scroll).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp)) {
            TaoSettingsCard(null) {
                val profileLabel = stringResource(R.string.edit_profile_row_description, taoOwnDisplayName(state))
                Row(
                    Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable { onPage(TaoSettingsPage.PROFILE) }
                        .clearAndSetSemantics { contentDescription = profileLabel }.padding(vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    TaoAvatar(taoOwnContact(state), 60.dp, playsVideo = true)
                    Column(Modifier.weight(1f).padding(start = 12.dp)) {
                        Text(taoOwnDisplayName(state), fontSize = 17.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(stringResource(R.string.edit_name_and_photo), fontSize = 14.sp, color = colors.incomingSecondary)
                    }
                    TaoChevron()
                }
                TaoAccountsSettingsRow()
                TaoSettingsRow(stringResource(R.string.my_qr_code), icon = TaoIcons.QrCode) {
                    sharing = true
                    scope.launch { repository.shareContactLink() }
                }
            }
            TaoAppearanceSection { onPage(TaoSettingsPage.APPEARANCE) }
            TaoSettingsCard(stringResource(R.string.settings_section_chats)) {
                TaoSettingsRow(stringResource(R.string.message_text_size), value = stringResource(TaoMessageTextSize.LABELS[textSize])) {
                    choosingTextSize = true
                }
                TaoMessageTextSizeScope(textSize) {
                    Text(stringResource(R.string.text_size_sample), fontSize = 16.sp, lineHeight = 21.sp, color = colors.incomingSecondary)
                }
                // docs/client.md "Replies", "Which comes first": what the swipe does, kept on this device.
                TaoSettingsRow(stringResource(R.string.reply_mode_title), value = stringResource(quickReply.label)) { choosingQuickReply = true }
                Text(stringResource(R.string.reply_mode_hint), fontSize = 13.sp, color = colors.incomingSecondary)
                // docs/client.md "Account settings": these two are the account's, on every device of it.
                TaoLinkPreviewSettings(state) { key, on -> scope.launch { repository.setAccountSwitch(key, on) } }
                // docs/group-chats.md §6.4: the server admin's list of every group of the server.
                if (state.groupsManager) TaoSettingsRow(stringResource(R.string.groups_settings), value = state.groups.size.takeIf { it > 0 }?.toString(),
                    icon = TaoIcons.Group) { onPage(TaoSettingsPage.GROUPS) }
            }
            TaoSettingsCard(stringResource(R.string.file_settings_title)) {
                Text(stringResource(R.string.files_explanation), fontSize = 14.sp, color = colors.incomingSecondary)
                TaoSettingsRow(stringResource(R.string.files_open)) { files = true }
            }
            TaoSettingsCard(stringResource(R.string.settings_section_audio)) {
                TaoSpeechSettings(repository.speech)
            }
            TaoSettingsCard(stringResource(R.string.notifications)) {
                TaoSettingsRow(stringResource(R.string.notifications),
                    value = stringResource(if (notifications) R.string.notifications_allowed else R.string.notifications_off),
                    onClickLabel = stringResource(R.string.notifications_hint)) { taoOpenNotificationSettings(context) }
                TaoHideNotificationTextSetting()
                TaoCallSettings(state)
            }
            // docs/client-ui.md §4.22.2: the app lock is a row that says what unlocks it, not a switch.
            // §4.22.6: App Lock, then Devices and Blocked when the broker lists device-wipe and blocks.
            TaoSettingsCard(stringResource(R.string.settings_privacy)) {
                TaoAppLockSetting(lockSecure, lockBiometrics)
                TaoShareTargetsSetting()
                if (state.supportsDeviceWipe) TaoSettingsRow(stringResource(R.string.devices_title), icon = TaoIcons.Devices) { onPage(TaoSettingsPage.DEVICES) }
                if (state.supportsBlocks) TaoSettingsRow(stringResource(R.string.blocked_list_title), value = state.blocked.size.takeIf { it > 0 }?.toString(),
                    icon = TaoIcons.Block) { onPage(TaoSettingsPage.BLOCKED) }
            }
            TaoSettingsCard(stringResource(R.string.settings_account)) {
                state.accountId?.let { id ->
                    TaoSettingsCopyRow(stringResource(R.string.account_id), id, taoShortAccount(id), stringResource(R.string.copy_account_id)) {
                        repository.log(context.getString(R.string.activity_account_id_copied))
                    }
                }
                TaoSettingsValueRow(stringResource(R.string.device_id), state.deviceId)
                TaoSettingsRow(stringResource(R.string.your_key_fingerprint)) { onPage(TaoSettingsPage.KEY_FINGERPRINT) }
                // With a broker that offers v2 the code carries no keys, so the keys' warning is not shown (docs/protocol.md "Account transfer v2").
                TaoSettingsRow(stringResource(R.string.settings_transfer)) { if (repository.transferV2Known()) showTransferQr() else transferWarning = true }
                if (state.supportsSignOut) TaoSettingsRow(stringResource(R.string.sign_out)) { signingOut = true }
            }
            // The account's last section (docs/client-ui.md §4.18.1).
            TaoSettingsCard(stringResource(R.string.delete_account)) {
                Text(stringResource(R.string.delete_account_footnote), fontSize = 14.sp, color = colors.incomingSecondary)
                TaoDeleteAccountRow(deleting = state.deletingAccount, enabled = state.accountId != null) { confirmingDeletion = true }
            }
            if (TaoUpdater.enabled) TaoUpdateCard()
            TaoSettingsCard(stringResource(R.string.settings_section_advanced)) {
                TaoSettingsRow(stringResource(R.string.server_info)) { onPage(TaoSettingsPage.SERVER_INFO) }
                TaoSettingsRow(stringResource(R.string.connection_activity)) { onPage(TaoSettingsPage.CONNECTION) }
                TaoSettingsRow(stringResource(R.string.storage)) { onPage(TaoSettingsPage.STORAGE) }
            }
            val version = BuildConfig.VERSION_NAME + BuildConfig.TAO_BUILD.takeIf(String::isNotBlank)?.let { " ($it)" }.orEmpty()
            Text(stringResource(R.string.about_line, version), fontSize = 12.sp, color = colors.incomingSecondary,
                textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth().padding(horizontal = 4.dp))
        }
    }
    if (files) TaoCacheSettingsDialog(repository) { files = false }
    if (choosingTextSize) TaoTextSizeDialog(textSize, onPick = { TaoMessageTextSize.set(context, it) }) { choosingTextSize = false }
    if (choosingQuickReply) TaoQuickReplyDialog(quickReply, onPick = { TaoQuickReply.set(context, it) }) { choosingQuickReply = false }
    if (transferWarning) AlertDialog(
        onDismissRequest = { transferWarning = false },
        title = { Text(stringResource(R.string.transfer_title)) },
        text = { Text(stringResource(R.string.transfer_warning)) },
        confirmButton = { TextButton(onClick = { transferWarning = false; showTransferQr() }) {
            Text(stringResource(R.string.transfer_show), color = colors.danger)
        } },
        dismissButton = { TextButton(onClick = { transferWarning = false }) { Text(stringResource(R.string.cancel)) } }
    )
    // The transfer code carries the private keys: shown to a camera, never copied or shared (docs/client-ui.md §4.18),
    // and only for the ten minutes it moves the account (docs/protocol.md "Account Transfer QR"); then it is hidden.
    transferQr?.let { shown ->
        fun hideIfExpired() {
            if (shown.expired(repository.nowMillis())) { transferQr = null; transferExpired = true }
        }
        // The wall clock decides, checked each second and on the way back: a sleeping phone does not stop it.
        LaunchedEffect(shown) {
            while (transferQr === shown) {
                hideIfExpired()
                delay(shown.remainingMillis(repository.nowMillis()).coerceIn(1, 1_000))
            }
        }
        LifecycleResumeEffect(shown) {
            hideIfExpired()
            onPauseOrDispose { }
        }
        // docs/protocol.md "Account transfer v2": the invitation, the code to compare, and Add.
        val offer = shown.offer
        if (offer != null) TaoTransferOfferDialog(offer, repository, onExpired = { transferQr = null; transferExpired = true }) { transferQr = null }
        else AlertDialog(
            onDismissRequest = { transferQr = null },
            title = { Text(stringResource(R.string.transfer_title)) },
            text = {
                Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp), modifier = Modifier.fillMaxWidth()) {
                    TaoQrCode(shown.link, 240.dp)
                    Text(stringResource(R.string.transfer_scan_hint), fontSize = 13.sp, color = colors.incomingSecondary)
                    Text(stringResource(R.string.transfer_lifetime), fontSize = 13.sp, color = colors.incomingSecondary)
                }
            },
            confirmButton = { TextButton(onClick = { transferQr = null }) { Text(stringResource(R.string.done)) } }
        )
    }
    if (transferExpired) AlertDialog(
        onDismissRequest = { transferExpired = false },
        title = { Text(stringResource(R.string.transfer_title)) },
        text = { Text(stringResource(R.string.transfer_hidden)) },
        confirmButton = { TextButton(onClick = ::showTransferQr) { Text(stringResource(R.string.transfer_show_new)) } },
        dismissButton = { TextButton(onClick = { transferExpired = false }) { Text(stringResource(R.string.done)) } }
    )
    if (signingOut) TaoSignOutDialog(repository, taoShownAccountName() ?: taoOwnDisplayName(state)) { signingOut = false }
    if (confirmingDeletion) AlertDialog(
        onDismissRequest = { confirmingDeletion = false },
        title = { Text(stringResource(R.string.delete_account_title)) },
        text = { Text(stringResource(R.string.delete_account_message)) },
        confirmButton = { TextButton(onClick = { confirmingDeletion = false; scope.launch { repository.deleteAccount() } }) {
            Text(stringResource(R.string.delete_account), color = colors.danger)
        } },
        dismissButton = { TextButton(onClick = { confirmingDeletion = false }) { Text(stringResource(R.string.cancel)) } }
    )
    if (sharing) TaoContactLinkDialog(state, repository, onDismiss = { sharing = false; repository.dismissContactLink() })
}

/** Updates from the download page (README "Updates"): what the updater is doing, and a check — or the install — now. */
@Composable
private fun TaoUpdateCard() {
    val context = LocalContext.current
    val update by TaoUpdater.state.collectAsStateWithLifecycle()
    val busy = update is TaoUpdateState.Checking || update is TaoUpdateState.Downloading || update is TaoUpdateState.Installing
    val status = when (update) {
        TaoUpdateState.Idle -> null
        TaoUpdateState.Checking -> R.string.update_checking
        TaoUpdateState.Current -> R.string.update_current
        TaoUpdateState.Downloading -> R.string.update_downloading
        is TaoUpdateState.Ready -> R.string.update_ready
        is TaoUpdateState.Installing -> R.string.update_installing
        TaoUpdateState.Failed -> R.string.update_failed
    }
    TaoSettingsCard(stringResource(R.string.update_section)) {
        Text(stringResource(R.string.update_footnote), fontSize = 14.sp, color = TaoTheme.colors.incomingSecondary)
        TaoSettingsRow(stringResource(if (update is TaoUpdateState.Ready) R.string.update_install else R.string.update_check),
            value = status?.let { stringResource(it) }, chevron = false,
            onClick = if (busy) null else ({ TaoUpdater.checkNow(context) }))
    }
}

/** Delete Account… in the danger colour; "Deleting…" with a spinner while the server answers. */
@Composable
private fun TaoDeleteAccountRow(deleting: Boolean, enabled: Boolean, onClick: () -> Unit) {
    val colors = TaoTheme.colors
    Row(
        Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp))
            .clickable(enabled = enabled && !deleting, role = Role.Button, onClick = onClick),
        verticalAlignment = Alignment.CenterVertically
    ) {
        if (deleting) CircularProgressIndicator(Modifier.padding(end = 12.dp).size(18.dp), color = colors.danger, strokeWidth = 2.dp)
        Text(stringResource(if (deleting) R.string.delete_account_progress else R.string.delete_account_action), fontSize = 16.sp,
            color = if (enabled && !deleting) colors.danger else colors.incomingSecondary)
    }
}

/** This account as the avatar and the cards draw it: the profile name — else the short id — and photo. */
internal fun taoOwnContact(state: TaoAppState): TaoContact =
    TaoContact(state.accountId.orEmpty(), taoOwnDisplayName(state), "", "", "person", avatar = state.ownAvatar, avatarVideo = state.ownAvatarVideo)

internal fun taoOwnDisplayName(state: TaoAppState): String = state.ownName.ifBlank { taoShortAccount(state.accountId.orEmpty()) }

/** The app's page in the system notification settings: the Notifications row's tap (docs/client-ui.md §4.16.1). */
private fun taoOpenNotificationSettings(context: Context) {
    context.startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
}

internal fun taoShareContactLink(context: Context, link: String) {
    context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
        type = "text/plain"
        putExtra(Intent.EXTRA_TEXT, context.getString(R.string.contact_link_share_text, link))
    }, context.getString(R.string.contact_link_show)))
}

/** A card of rows under its title in small capitals, with an action at the title's end. */
@Composable
internal fun TaoSettingsCard(title: String?, action: (@Composable RowScope.() -> Unit)? = null, content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(TaoTheme.colors.incomingBubble).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)) {
        if (title != null) Row(verticalAlignment = Alignment.CenterVertically) {
            Text(title.uppercase(), fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = TaoTheme.colors.incomingSecondary,
                modifier = Modifier.weight(1f).semantics { heading() })
            action?.invoke(this)
        }
        content()
    }
}

@Composable
internal fun TaoChevron() {
    Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null, tint = TaoTheme.colors.incomingSecondary, modifier = Modifier.size(20.dp))
}

/** A row: its title, a value at its end, and a chevron when a tap opens something. */
@Composable
internal fun TaoSettingsRow(
    title: String,
    value: String? = null,
    icon: ImageVector? = null,
    onClickLabel: String? = null,
    chevron: Boolean = true,
    onClick: (() -> Unit)? = null
) {
    val colors = TaoTheme.colors
    Row(
        Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp))
            .then(if (onClick != null) Modifier.clickable(onClickLabel = onClickLabel, onClick = onClick) else Modifier),
        verticalAlignment = Alignment.CenterVertically
    ) {
        icon?.let { Icon(it, contentDescription = null, tint = colors.accentText, modifier = Modifier.padding(end = 12.dp).size(20.dp)) }
        val under = value != null && taoLargeText()
        if (under) Column(Modifier.weight(1f)) {
            Text(title, fontSize = 16.sp, color = colors.incomingText)
            Text(value.orEmpty(), fontSize = 15.sp, color = colors.incomingSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
        } else Text(title, fontSize = 16.sp, color = colors.incomingText, modifier = Modifier.weight(1f))
        value?.takeIf { !under }?.let {
            Text(it, fontSize = 15.sp, color = colors.incomingSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis, textAlign = TextAlign.End,
                modifier = Modifier.padding(start = 12.dp).widthIn(max = 220.dp))
        }
        if (onClick != null && chevron) TaoChevron()
    }
}

/** A long value — an id, an address — under its title, selectable. */
@Composable
private fun TaoSettingsValueRow(title: String, value: String) {
    val colors = TaoTheme.colors
    Column(Modifier.fillMaxWidth().heightIn(min = 44.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(title, fontSize = 16.sp, color = colors.incomingText)
        SelectionContainer { Text(value.ifEmpty { "-" }, fontSize = 13.sp, fontFamily = FontFamily.Monospace, color = colors.incomingSecondary) }
    }
}

/**
 * A value copied by a tap on its row (`TaoIOSCopyableAccountIDRow`): the row says "Copied ✓" for two
 * seconds — no snackbar — and `onCopied` puts the confirmation in the Activity log (§4.21 class E).
 */
@Composable
private fun TaoSettingsCopyRow(title: String, value: String, shown: String, label: String, onCopied: () -> Unit) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copied) { if (copied) { delay(2_000); copied = false } }
    Row(
        Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp))
            .clickable { taoCopy(context, title, value); copied = true; onCopied() }
            .clearAndSetSemantics { contentDescription = "$label, $value" },
        verticalAlignment = Alignment.CenterVertically
    ) {
        val says = if (copied) stringResource(R.string.copied) else shown
        val font = if (copied) FontFamily.Default else FontFamily.Monospace
        if (taoLargeText()) Column(Modifier.weight(1f)) {
            Text(title, fontSize = 16.sp, color = colors.incomingText)
            Text(says, fontSize = 13.sp, fontFamily = font, color = colors.incomingSecondary, maxLines = 1)
        } else {
            Text(title, fontSize = 16.sp, color = colors.incomingText, modifier = Modifier.weight(1f))
            Text(says, fontSize = 13.sp, fontFamily = font, color = colors.incomingSecondary, maxLines = 1, modifier = Modifier.padding(horizontal = 8.dp))
        }
        if (!copied) Icon(TaoIcons.Copy, contentDescription = null, tint = colors.incomingSecondary, modifier = Modifier.size(16.dp))
    }
}

/** Message text size: System, then the sizes of the Apple clients' picker. */
/**
 * Settings › Audio (docs/client-ui.md §4.16.1): the speech language voice notes are transcribed in
 * and the iPhone's footnote, then what this phone's recognizer makes of it — with Download for a
 * language it knows but lacks — since on Android that varies from phone to phone.
 */
@Composable
private fun TaoSpeechSettings(speech: TaoSpeechTranscriber) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val scope = rememberCoroutineScope()
    var languages by remember { mutableStateOf(speech.languages) }
    var chosen by remember { mutableStateOf(speech.language()) }
    var availability by remember { mutableStateOf(speech.availability()) }
    var picking by remember { mutableStateOf(false) }
    var downloading by remember { mutableStateOf(false) }
    fun update() { languages = speech.languages; chosen = speech.language(); availability = speech.availability() }
    // Asked again whenever Settings comes back: a language may have been downloaded meanwhile.
    LifecycleResumeEffect(Unit) {
        val asking = scope.launch { speech.refreshLanguages(); update() }
        onPauseOrDispose { asking.cancel() }
    }
    val options = languages?.all.orEmpty()
    val name = Locale.forLanguageTag(chosen).displayName.ifEmpty { chosen }
    TaoSettingsRow(stringResource(R.string.speech_language), value = name, onClick = if (options.size > 1) ({ picking = true }) else null)
    Text(stringResource(R.string.speech_language_footnote), fontSize = 14.sp, color = colors.incomingSecondary)
    Text(when (availability) {
        TaoSpeechAvailability.READY -> stringResource(R.string.speech_ready)
        TaoSpeechAvailability.NOT_DOWNLOADED -> stringResource(R.string.speech_not_downloaded, name)
        TaoSpeechAvailability.DOWNLOADING -> stringResource(R.string.speech_downloading, name)
        TaoSpeechAvailability.LANGUAGE_UNAVAILABLE -> stringResource(R.string.speech_language_unavailable, name)
        TaoSpeechAvailability.TAKES_NO_RECORDINGS -> stringResource(R.string.speech_takes_no_recordings)
        TaoSpeechAvailability.NO_RECOGNIZER -> stringResource(R.string.speech_no_recognizer)
        TaoSpeechAvailability.NEEDS_ANDROID_13 -> stringResource(R.string.speech_needs_android_13)
    }, fontSize = 14.sp, color = colors.incomingSecondary)
    if (availability == TaoSpeechAvailability.NOT_DOWNLOADED) TextButton(enabled = !downloading, onClick = {
        scope.launch {
            downloading = true
            try { speech.download(chosen) } finally { downloading = false }
            update()
        }
    }) { Text(stringResource(R.string.speech_download), color = colors.accentText) }
    if (picking) TaoSpeechLanguageDialog(options, chosen, onPick = { TaoSpeechLanguage.set(context, it); update() }) { picking = false }
}

/** The recognizer's languages by name, as the iPhone's picker lists them: "English (United States) (en-US)". */
@Composable
private fun TaoSpeechLanguageDialog(options: List<String>, value: String, onPick: (String) -> Unit, onDismiss: () -> Unit) {
    val colors = TaoTheme.colors
    val named = remember(options) { options.map { it to taoSpeechLanguageName(it) }.sortedBy { it.second.lowercase() } }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.speech_language)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                named.forEach { (tag, label) ->
                    val selected = taoSpeechKey(tag) == taoSpeechKey(value)
                    Row(
                        Modifier.fillMaxWidth().heightIn(min = 44.dp).selectable(selected = selected, role = Role.RadioButton) { onPick(tag) },
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        RadioButton(selected = selected, onClick = null, colors = RadioButtonDefaults.colors(selectedColor = colors.accentFill))
                        Text(label, fontSize = 16.sp, modifier = Modifier.padding(start = 12.dp))
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.done)) } }
    )
}

/** Settings › Quick reply: Auto, In a thread, In the chat, under what the choice decides. */
@Composable
private fun TaoQuickReplyDialog(value: TaoQuickReply, onPick: (TaoQuickReply) -> Unit, onDismiss: () -> Unit) {
    val colors = TaoTheme.colors
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.reply_mode_title)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()).selectableGroup()) {
                Text(stringResource(R.string.reply_mode_hint), fontSize = 14.sp, color = colors.incomingSecondary,
                    modifier = Modifier.padding(bottom = 8.dp))
                TaoQuickReply.entries.forEach { mode ->
                    Row(
                        Modifier.fillMaxWidth().heightIn(min = 44.dp).selectable(selected = mode == value, role = Role.RadioButton) { onPick(mode) },
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        RadioButton(selected = mode == value, onClick = null, colors = RadioButtonDefaults.colors(selectedColor = colors.accentFill))
                        Text(stringResource(mode.label), fontSize = 16.sp, modifier = Modifier.padding(start = 12.dp))
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.done)) } }
    )
}

@Composable
private fun TaoTextSizeDialog(value: Int, onPick: (Int) -> Unit, onDismiss: () -> Unit) {
    val colors = TaoTheme.colors
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.message_text_size)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                TaoMessageTextSize.LABELS.forEachIndexed { index, label ->
                    Row(
                        Modifier.fillMaxWidth().heightIn(min = 44.dp).selectable(selected = index == value, role = Role.RadioButton) { onPick(index) },
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        RadioButton(selected = index == value, onClick = null, colors = RadioButtonDefaults.colors(selectedColor = colors.accentFill))
                        Text(stringResource(label), fontSize = 16.sp, modifier = Modifier.padding(start = 12.dp))
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.done)) } }
    )
}

/** A page Settings opens: a back arrow, its title, actions, and the page scrolling under them. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TaoSettingsPageScaffold(
    title: String,
    modifier: Modifier,
    onBack: () -> Unit,
    actions: @Composable RowScope.() -> Unit = {},
    content: @Composable ColumnScope.() -> Unit
) {
    val colors = TaoTheme.colors
    Scaffold(
        containerColor = colors.paper,
        modifier = modifier,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.paper),
                navigationIcon = { IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = stringResource(R.string.back)) } },
                title = { Text(title, fontWeight = FontWeight.SemiBold, fontSize = 17.sp) },
                actions = actions
            )
        }
    ) { padding ->
        Column(Modifier.fillMaxSize().padding(padding).verticalScroll(rememberScrollState()).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp), content = content)
    }
}

// MARK: Edit Profile

/**
 * Edit Profile (docs/client-ui.md §4.16.1, G-14): the photo and the name; Save publishes both — the
 * profile `PUT`, then the IAM to people — and closes the page, which a refusal keeps open.
 */
@Composable
private fun TaoEditProfilePage(state: TaoAppState, repository: TaoRepository, modifier: Modifier, onBack: () -> Unit) {
    val scope = rememberCoroutineScope()
    var name by rememberSaveable { mutableStateOf(state.ownName) }
    var avatar by remember { mutableStateOf(state.ownAvatar) }
    var avatarVideo by remember { mutableStateOf(state.ownAvatarVideo) }
    var change by remember { mutableStateOf<TaoAvatarChange>(TaoAvatarChange.Keep) }
    var saving by remember { mutableStateOf(false) }
    // The name the server knows can arrive after the page opened: it fills an empty field.
    LaunchedEffect(state.ownName) { if (name.isBlank()) name = state.ownName }
    val save = {
        if (name.isNotBlank() && !saving) {
            saving = true
            scope.launch {
                val saved = repository.updateProfile(name, change)
                saving = false
                if (saved) onBack()
            }
        }
    }
    TaoSettingsPageScaffold(stringResource(R.string.edit_profile), modifier, onBack, actions = {
        if (saving) CircularProgressIndicator(Modifier.padding(end = 16.dp).size(20.dp), strokeWidth = 2.dp)
        else TextButton(onClick = save, enabled = name.isNotBlank()) { Text(stringResource(R.string.save)) }
    }) {
        TaoProfileAvatarEditor(name, state.accountId.orEmpty(), avatar, avatarVideo,
            onPicked = { still, video -> avatar = still; avatarVideo = video; change = TaoAvatarChange.Set(still, video) },
            onRemove = { avatar = null; avatarVideo = null; change = TaoAvatarChange.Remove },
            onProblem = repository::notify)
        OutlinedTextField(name, { name = it }, label = { Text(stringResource(R.string.profile_name)) }, singleLine = true,
            modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(12.dp),
            keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Words, imeAction = ImeAction.Done),
            keyboardActions = KeyboardActions(onDone = { save() }))
        Text(stringResource(R.string.profile_shown_note), fontSize = 13.sp, color = TaoTheme.colors.incomingSecondary)
    }
}

/**
 * Avatar 96 with Add Photo or Video — Choose once there is one — and Remove Photo (docs/client-ui.md
 * §4.1 ③, §4.16.1). The system photo picker; a photo is checked and made the avatar by
 * [TaoProfileAvatar], a video becomes a still and a video avatar (TaoVideos.avatar), which the
 * avatar here plays; a refusal says why through `onProblem`.
 */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class) // Transformer's ExportException.
@Composable
internal fun TaoProfileAvatarEditor(
    name: String,
    accountId: String,
    avatar: TaoAttachment?,
    avatarVideo: TaoAvatarVideo?,
    onPicked: (TaoAttachment, TaoAvatarVideo?) -> Unit,
    onRemove: () -> Unit,
    onProblem: (String) -> Unit
) {
    val context = LocalContext.current
    val files = LocalTaoAvatarVideos.current
    val scope = rememberCoroutineScope()
    val colors = TaoTheme.colors
    var preparing by remember { mutableStateOf(false) }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri ->
        if (uri != null) scope.launch {
            preparing = true
            try {
                if (context.contentResolver.getType(uri)?.startsWith("video/") == true) {
                    val (still, video) = TaoVideos.avatar(context, uri, checkNotNull(files))
                    onPicked(still, video)
                } else onPicked(withContext(Dispatchers.IO) { TaoProfileAvatar.fromUri(context, uri) }, null)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                val reason = when ((error as? TaoAvatarException)?.problem) {
                    TaoAvatarProblem.TOO_LARGE -> context.getString(R.string.avatar_too_large)
                    TaoAvatarProblem.UNSUPPORTED -> context.getString(R.string.avatar_unsupported)
                    TaoAvatarProblem.VIDEO -> context.getString(R.string.avatar_video_unusable)
                    // Transformer's own failures: the video is as unusable, in other words.
                    null -> if (error is androidx.media3.transformer.ExportException) context.getString(R.string.avatar_video_unusable) else error.message.orEmpty()
                }
                onProblem(context.getString(R.string.event_profile_failed, reason))
            } finally {
                preparing = false
            }
        }
    }
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Box(Modifier.size(96.dp), contentAlignment = Alignment.Center) {
            // Before a name is typed there are no initials to show: "this is you" is a person, not two letters of an id.
            if (avatar == null && name.isBlank()) Icon(Icons.Filled.AccountCircle, contentDescription = null, tint = colors.incomingSecondary, modifier = Modifier.size(96.dp))
            else TaoAvatar(TaoContact(accountId, name, "", "", "person", avatar = avatar, avatarVideo = avatarVideo), 96.dp, playsVideo = true)
            if (preparing) CircularProgressIndicator(Modifier.size(32.dp), strokeWidth = 3.dp, color = colors.accentFill)
        }
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            TextButton(onClick = { picker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo)) }, enabled = !preparing) {
                Text(stringResource(if (avatar == null) R.string.add_photo_or_video else R.string.choose_photo_or_video), color = colors.accentText)
            }
            if (avatar != null) TextButton(onClick = onRemove, enabled = !preparing) { Text(stringResource(R.string.remove_photo), color = colors.accentText) }
        }
    }
}

// MARK: Account pages

/** My own fingerprint, large and selectable (docs/client-ui.md §4.16.1): what Contact Info shows for me on the other side. */
@Composable
private fun TaoKeyFingerprintPage(state: TaoAppState, modifier: Modifier, onBack: () -> Unit) {
    val colors = TaoTheme.colors
    val key = state.contacts.firstOrNull { it.accountId == state.accountId }?.encryptionPublicKey
    val fingerprint = remember(key) { key?.let(::taoKeyFingerprint) }
    TaoSettingsPageScaffold(stringResource(R.string.your_key_fingerprint), modifier, onBack) {
        TaoSettingsCard(null) {
            if (fingerprint != null) SelectionContainer {
                Text(fingerprint, fontFamily = FontFamily.Monospace, fontSize = 20.sp, lineHeight = 28.sp, color = colors.incomingText,
                    textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth().padding(vertical = 16.dp))
            } else Text(stringResource(R.string.no_key_yet), color = colors.incomingSecondary)
        }
        Text(stringResource(R.string.your_fingerprint_note), fontSize = 13.sp, color = colors.incomingSecondary)
    }
}

// MARK: Advanced

/** The Push row's words, the same in Server Info and Connection & Activity. */
@Composable
private fun taoPushStatusText(state: TaoAppState): String = stringResource(when (taoPushStatus(TaoPush.configured, state.supportsFcmPush, state.pushRegistered)) {
    TaoPushStatus.OFF_IN_BUILD -> R.string.push_off_in_build
    TaoPushStatus.NOT_OFFERED -> R.string.push_not_offered
    TaoPushStatus.NOT_REGISTERED -> R.string.push_not_registered
    TaoPushStatus.READY -> R.string.push_ready
})

/** The counts of Server Info's two sections, in the order iOS lists them. */
private val ServerAccountStats = listOf(
    "account_count" to R.string.stat_accounts, "device_count" to R.string.stat_devices, "active_device_count" to R.string.stat_active_devices,
    "online_account_count" to R.string.stat_online_accounts, "online_device_count" to R.string.stat_online_devices,
    "push_token_count" to R.string.stat_push_tokens
)
private val ServerBrokerStats = listOf(
    "subscription_count" to R.string.stat_subscriptions, "requested_subscription_count" to R.string.stat_requested,
    "accepted_subscription_count" to R.string.stat_accepted, "revoked_subscription_count" to R.string.stat_revoked,
    "message_count" to R.string.stat_messages, "pending_delivery_count" to R.string.stat_pending, "contact_bundle_count" to R.string.stat_bundles
)

/** Server Info (docs/client-ui.md §4.17): the address and push, then what `GET /v1/server-info` says; Refresh asks again. */
@Composable
private fun TaoServerInfoPage(state: TaoAppState, repository: TaoRepository, modifier: Modifier, onBack: () -> Unit) {
    val scope = rememberCoroutineScope()
    val colors = TaoTheme.colors
    var info by remember { mutableStateOf<TaoServerInfo?>(null) }
    var error by remember { mutableStateOf("") }
    var loading by remember { mutableStateOf(false) }
    suspend fun load() {
        if (loading) return
        loading = true
        error = ""
        try { info = repository.serverInfo() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) { info = null; error = failure.message ?: failure.toString() }
        finally { loading = false }
    }
    LaunchedEffect(state.serverUrl) { load() }
    val numbers = remember { NumberFormat.getIntegerInstance() }
    TaoSettingsPageScaffold(stringResource(R.string.server_info), modifier, onBack, actions = {
        IconButton(onClick = { scope.launch { load() } }, enabled = !loading) { Icon(Icons.Filled.Refresh, contentDescription = stringResource(R.string.refresh)) }
    }) {
        TaoSettingsCard(stringResource(R.string.connection)) {
            TaoSettingsValueRow(stringResource(R.string.server_url), state.serverUrl)
            TaoSettingsRow(stringResource(R.string.push_notifications), value = taoPushStatusText(state))
            if (loading) Row(verticalAlignment = Alignment.CenterVertically) {
                CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
                Text(stringResource(R.string.loading), color = colors.incomingSecondary, modifier = Modifier.padding(start = 8.dp))
            } else if (error.isNotEmpty()) Text(error, fontSize = 13.sp, color = colors.incomingSecondary)
        }
        info?.let { server ->
            TaoSettingsCard(stringResource(R.string.version)) {
                TaoSettingsRow(stringResource(R.string.server_name), value = server.name)
                TaoSettingsRow(stringResource(R.string.version), value = server.version)
                TaoSettingsRow(stringResource(R.string.server_protocol), value = server.protocolVersion)
                TaoSettingsRow(stringResource(R.string.server_time), value = DateTimeFormatter.ofLocalizedDateTime(FormatStyle.MEDIUM, FormatStyle.MEDIUM)
                    .withZone(ZoneId.systemDefault()).format(Instant.ofEpochMilli(server.serverTime)))
            }
            listOf(R.string.server_accounts_devices to ServerAccountStats, R.string.server_broker to ServerBrokerStats).forEach { (title, stats) ->
                TaoSettingsCard(stringResource(title)) {
                    stats.forEach { (key, label) ->
                        if (server.statsUnavailable) TaoSettingsRow(stringResource(label), value = "—")
                        else server.stats[key]?.let { TaoSettingsRow(stringResource(label), value = numbers.format(it)) }
                    }
                }
            }
        }
    }
}

/**
 * Connection & Activity (docs/client-ui.md §4.21): the latest status first, then the connection, the
 * first sync's phase, push, the address, the device and the version; then the Activity log, newest
 * first, with Copy All.
 */
@Composable
private fun TaoConnectionActivityPage(state: TaoAppState, repository: TaoRepository, modifier: Modifier, onBack: () -> Unit) {
    val context = LocalContext.current
    val colors = TaoTheme.colors
    val entries by repository.activity.entries.collectAsStateWithLifecycle()
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copied) { if (copied) { delay(2_000); copied = false } }
    val clock = remember { DateTimeFormatter.ofLocalizedTime(FormatStyle.MEDIUM).withZone(ZoneId.systemDefault()) }
    val time = { at: Long -> clock.format(Instant.ofEpochMilli(at)) }
    TaoSettingsPageScaffold(stringResource(R.string.connection_activity), modifier, onBack) {
        TaoSettingsCard(stringResource(R.string.status_section)) {
            SelectionContainer { Text(state.status.ifBlank { stringResource(R.string.ready_placeholder) }, fontSize = 15.sp, color = colors.incomingText) }
            TaoSettingsRow(stringResource(R.string.connection), value = stringResource(when (TaoConnectionState.resolve(state.online, state.syncPhase)) {
                TaoConnectionState.CONNECTED -> R.string.connection_connected
                TaoConnectionState.UPDATING -> R.string.status_updating
                TaoConnectionState.OFFLINE -> R.string.status_offline
            }))
            TaoSettingsRow(stringResource(R.string.sync), value = stringResource(when (state.syncPhase) {
                TaoSyncPhase.STARTING -> R.string.activity_starting
                TaoSyncPhase.CONTACTS -> R.string.activity_syncing_contacts
                TaoSyncPhase.HISTORY -> R.string.activity_syncing_history
                TaoSyncPhase.READY -> R.string.phase_ready
            }))
            TaoSettingsRow(stringResource(R.string.push), value = taoPushStatusText(state))
            TaoSettingsValueRow(stringResource(R.string.server_url), state.serverUrl)
            TaoSettingsValueRow(stringResource(R.string.device_id), state.deviceId)
            TaoSettingsRow(stringResource(R.string.version), value = "${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})")
        }
        TaoSettingsCard(stringResource(R.string.activity_section), action = {
            TextButton(onClick = { taoCopy(context, "Activity", taoActivityText(entries, time)); copied = true }, enabled = entries.isNotEmpty()) {
                Text(stringResource(if (copied) R.string.copied else R.string.copy_all), fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
            }
        }) {
            if (entries.isEmpty()) Text(stringResource(R.string.no_activity), color = colors.incomingSecondary)
            else SelectionContainer {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    entries.forEach { entry ->
                        Column {
                            Text(entry.text, fontSize = 14.sp, color = colors.incomingText)
                            Text(time(entry.at), fontSize = 11.sp, color = colors.incomingSecondary)
                        }
                    }
                }
            }
        }
    }
}

/**
 * Storage (docs/client-ui.md §4.16.1): Clear Local History… with how many messages this device
 * keeps, after a confirmation that names what goes and what stays.
 */
@Composable
private fun TaoStoragePage(repository: TaoRepository, modifier: Modifier, onBack: () -> Unit) {
    val scope = rememberCoroutineScope()
    val colors = TaoTheme.colors
    var count by remember { mutableStateOf<Int?>(null) }
    var confirming by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) { count = repository.localMessageCount() }
    // "this phone" or "this tablet", as iOS names its device model.
    val tablet = LocalConfiguration.current.smallestScreenWidthDp >= 600
    val enabled = (count ?: 0) > 0
    TaoSettingsPageScaffold(stringResource(R.string.storage), modifier, onBack) {
        TaoSettingsCard(null) {
            Row(
                Modifier.fillMaxWidth().heightIn(min = 44.dp).clip(RoundedCornerShape(8.dp)).clickable(enabled = enabled) { confirming = true },
                verticalAlignment = Alignment.CenterVertically
            ) {
                val tint = if (enabled) colors.danger else colors.incomingSecondary
                Icon(TaoIcons.Delete, contentDescription = null, tint = tint, modifier = Modifier.size(20.dp))
                Text(stringResource(R.string.clear_local_history_ellipsis), color = tint, fontSize = 16.sp, modifier = Modifier.padding(start = 12.dp))
            }
        }
        count?.let {
            Text(pluralStringResource(if (tablet) R.plurals.storage_cached_tablet else R.plurals.storage_cached_phone, it, NumberFormat.getIntegerInstance().format(it)),
                fontSize = 13.sp, color = colors.incomingSecondary)
        }
    }
    if (confirming) AlertDialog(
        onDismissRequest = { confirming = false },
        title = { Text(stringResource(R.string.clear_local_history_title)) },
        text = { Text(stringResource(if (tablet) R.string.clear_history_message_tablet else R.string.clear_history_message_phone)) },
        confirmButton = { TextButton(onClick = {
            confirming = false
            scope.launch { repository.clearLocalHistory(); count = repository.localMessageCount() }
        }) { Text(stringResource(R.string.clear_local_history), color = colors.danger) } },
        dismissButton = { TextButton(onClick = { confirming = false }) { Text(stringResource(R.string.cancel)) } }
    )
}

// MARK: My QR Code

/**
 * My QR Code (docs/client-ui.md §4.6): this account's card — avatar, name, short id — with its
 * contact code, and Share Link, Share QR (the picture, for Photos, a chat or a printout) and Copy
 * Link, which says "Copied ✓" on itself. Settings and New Chat open it.
 */
@Composable
internal fun TaoContactLinkDialog(state: TaoAppState, repository: TaoRepository, onDismiss: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val colors = TaoTheme.colors
    val link = state.contactLink
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copied) { if (copied) { delay(2_000); copied = false } }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.my_qr_code)) },
        text = {
            Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()), horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp)) {
                TaoAvatar(taoOwnContact(state), 64.dp)
                Text(state.ownName.ifBlank { stringResource(R.string.unnamed_account) }, fontSize = 18.sp, fontWeight = FontWeight.SemiBold,
                    color = colors.incomingText, textAlign = TextAlign.Center)
                Text(taoShortAccount(state.accountId.orEmpty()), fontSize = 12.sp, fontFamily = FontFamily.Monospace, color = colors.incomingSecondary)
                if (link == null) CircularProgressIndicator(Modifier.padding(vertical = 24.dp))
                else {
                    TaoQrCode(link, 220.dp)
                    Text(stringResource(R.string.my_qr_hint), fontSize = 13.sp, color = colors.incomingSecondary, textAlign = TextAlign.Center)
                    Column(Modifier.fillMaxWidth()) {
                        TaoSettingsRow(stringResource(R.string.share_link), icon = Icons.Filled.Share, chevron = false) { taoShareContactLink(context, link) }
                        TaoSettingsRow(stringResource(R.string.share_qr), icon = TaoIcons.QrCode, chevron = false) {
                            scope.launch {
                                val png = withContext(Dispatchers.Default) { taoQrPng(link) }
                                taoShareFile(context, TaoSharedFile(png, "tao-contact-qr.png", "image/png"))
                            }
                        }
                        TaoSettingsRow(stringResource(if (copied) R.string.copied else R.string.copy_link), icon = if (copied) TaoIcons.Done else TaoIcons.Copy,
                            chevron = false) {
                            taoCopy(context, "Contact link", link)
                            copied = true
                            repository.log(context.getString(R.string.activity_contact_link_copied))
                        }
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.done)) } }
    )
}

private fun taoQrMatrix(content: String): BitMatrix = QRCodeWriter().encode(content, BarcodeFormat.QR_CODE, 0, 0, mapOf(EncodeHintType.MARGIN to 2))

/** A QR code on white, with its quiet zone, in both appearances. */
@Composable
internal fun TaoQrCode(content: String, size: Dp) {
    val matrix = remember(content) { taoQrMatrix(content) }
    Canvas(Modifier.size(size).clip(RoundedCornerShape(12.dp)).background(Color.White)) {
        val cell = this.size.width / matrix.width
        for (y in 0 until matrix.height) for (x in 0 until matrix.width) {
            if (matrix[x, y]) drawRect(Color.Black, topLeft = Offset(x * cell, y * cell), size = Size(cell + 0.5f, cell + 0.5f))
        }
    }
}

/** The code as a PNG picture, black on white with its quiet zone, `modulePx` pixels a module: what Share QR hands on. */
internal fun taoQrPng(content: String, modulePx: Int = 16): ByteArray {
    val matrix = taoQrMatrix(content)
    val pixels = IntArray(matrix.width * modulePx * matrix.height * modulePx)
    val width = matrix.width * modulePx
    for (y in 0 until matrix.height * modulePx) for (x in 0 until width) {
        pixels[y * width + x] = if (matrix[x / modulePx, y / modulePx]) android.graphics.Color.BLACK else android.graphics.Color.WHITE
    }
    val bitmap = Bitmap.createBitmap(pixels, width, matrix.height * modulePx, Bitmap.Config.ARGB_8888)
    return try {
        ByteArrayOutputStream().use { out -> check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)); out.toByteArray() }
    } finally { bitmap.recycle() }
}
