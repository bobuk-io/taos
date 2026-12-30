package team.oranges.tao

import android.content.ClipboardManager
import android.content.Context
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private enum class TaoOnboardingStep { Welcome, Invite, Create, Import }

/**
 * Onboarding (docs/client-ui.md §4.1, §4.22.1). No server is built in (docs/client.md "The server's
 * address"), so the first run offers two ways: I Have an Invitation — a scanned Baukode or a pasted link,
 * which names the server, checked before anything is made — then Your Profile (photo and name, the
 * server read-only), which creates the account; or Transfer from Another Device, whose code brings the
 * account and its server, and whose own profile page follows unless its first roster brings its
 * people; then Add Your People. The page an account still has ahead of it (`TaoAppState.onboarding`)
 * outlives a restart.
 */
@Composable
internal fun TaoOnboarding(state: TaoAppState, repository: TaoRepository) {
    var step by rememberSaveable { mutableStateOf(TaoOnboardingStep.Welcome) }
    // The server an invitation link named here; none until one does.
    var server by rememberSaveable { mutableStateOf<String?>(null) }
    var name by rememberSaveable { mutableStateOf("") }
    var transfer by rememberSaveable { mutableStateOf("") }
    var avatar by remember { mutableStateOf<TaoAttachment?>(null) }
    var avatarVideo by remember { mutableStateOf<TaoAvatarVideo?>(null) }
    var change by remember { mutableStateOf<TaoAvatarChange>(TaoAvatarChange.Keep) }
    var problem by remember { mutableStateOf<String?>(null) }
    var saving by remember { mutableStateOf(false) }
    // docs/client.md "Registration by invitation": the field keeps only the code; the server is shown beside it.
    var inviteText by rememberSaveable { mutableStateOf("") }
    var inviteCode by rememberSaveable { mutableStateOf("") }
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    val scanQr = LocalTaoQrScanner.current
    val account = state.accountId
    // With an account here already (③'s Use a different account…), importing replaces it: asked first, as an
    // opened link is (docs/protocol.md "Account Transfer QR"). Without one a scanned code imports at once and a
    // pasted link asks first. The account's server comes with it, in the payload's server_url
    // (docs/client.md "The server's address").
    val import = { link: String -> scope.launch { repository.importScannedTransfer(link) } }
    val importLink = { link: String -> scope.launch { repository.importTransferLink(link) } }
    // A link or a scanned Baukode on the invitation page: a link sets the server and leaves the code in the field.
    fun takeInvite(value: String) {
        problem = null
        val link = TaoInviteLink.parseLink(value)
        when {
            link?.serverRefused == true -> { inviteText = link.code; server = null; problem = context.getString(R.string.invite_https_only) }
            link?.serverUrl != null -> { server = link.serverUrl; inviteText = link.code }
            else -> inviteText = value.trim()
        }
    }
    // An invitation link opened from outside fills the invitation page; nothing is made until Continue.
    LaunchedEffect(state.pendingInvite) {
        val invite = state.pendingInvite ?: return@LaunchedEffect
        if (account == null) {
            step = TaoOnboardingStep.Invite
            problem = null
            when {
                invite.serverRefused -> { server = null; inviteText = invite.code; problem = context.getString(R.string.invite_https_only) }
                invite.serverUrl != null -> { server = invite.serverUrl; inviteText = invite.code }
                else -> inviteText = invite.code
            }
        }
        repository.consumePendingInvite()
    }
    // An account that arrived starts on its own profile page, as itself: what this device or the
    // server knows of its name and photo, not what was typed for another one (a second import from ③).
    LaunchedEffect(account) {
        if (account == null) return@LaunchedEffect
        step = TaoOnboardingStep.Welcome
        name = state.ownName
        avatar = state.ownAvatar
        avatarVideo = state.ownAvatarVideo
        change = TaoAvatarChange.Keep
        problem = null
    }
    LaunchedEffect(state.ownName) { if (account != null && name.isBlank()) name = state.ownName }
    LaunchedEffect(state.ownAvatar, state.ownAvatarVideo) {
        if (account != null && change == TaoAvatarChange.Keep) { avatar = state.ownAvatar; avatarVideo = state.ownAvatarVideo }
    }
    Box(Modifier.fillMaxSize().background(TaoTheme.colors.paper).safeDrawingPadding().imePadding(), contentAlignment = Alignment.Center) {
        Column(
            Modifier.widthIn(max = 480.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 28.dp, vertical = 24.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            // An account beside the ones here (docs/client.md "Several accounts"): Cancel until it is made.
            val accounts = LocalTaoAccounts.current
            if (accounts != null && account == null && accounts.state.collectAsState().value.adding != null)
                TextButton(onClick = { scope.launch { accounts.cancelAdding() } }, enabled = !state.busy) { Text(stringResource(R.string.cancel), color = TaoTheme.colors.accentText) }
            when {
                account != null && state.onboarding == TaoOnboardingStage.PEOPLE -> TaoAddYourPeople(state, repository)
                // docs/client-ui.md §4.22.5: shown once; Continue removes the marker and the first run follows.
                account == null && state.wiped != null -> TaoWipedScreen(state.wiped) { repository.dismissWiped(); step = TaoOnboardingStep.Welcome }
                step == TaoOnboardingStep.Welcome && account == null -> {
                    TaoLogo()
                    Text(stringResource(R.string.onboarding_title), fontSize = 28.sp, fontWeight = FontWeight.SemiBold)
                    Text(stringResource(R.string.onboarding_subtitle), color = TaoTheme.colors.incomingSecondary, fontSize = 16.sp)
                    Text(stringResource(R.string.welcome_body), color = TaoTheme.colors.incomingSecondary, fontSize = 13.sp)
                    // The account that was here is deleted (docs/client.md "Deleting the account"): said until another one arrives.
                    state.accountGone?.let { gone ->
                        Text(stringResource(if (gone == TaoAccountGone.DELETED_HERE) R.string.account_deleted_here else R.string.account_deleted_elsewhere),
                            fontSize = 15.sp, color = TaoTheme.colors.incomingText,
                            modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(TaoTheme.colors.incomingBubble)
                                .semantics { liveRegion = LiveRegionMode.Polite }.padding(12.dp))
                    }
                    Spacer(Modifier.height(8.dp))
                    Button(onClick = { step = TaoOnboardingStep.Invite; problem = null }, modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp),
                        shape = RoundedCornerShape(14.dp), colors = ButtonDefaults.buttonColors(containerColor = TaoTheme.colors.accentFill, contentColor = TaoTheme.colors.onAccent)) {
                        Text(stringResource(R.string.welcome_invitation), fontSize = 16.sp, textAlign = TextAlign.Center)
                    }
                    TextButton(onClick = { step = TaoOnboardingStep.Import; problem = null }, modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp)) {
                        Text(stringResource(R.string.welcome_transfer), fontSize = 16.sp, textAlign = TextAlign.Center, color = TaoTheme.colors.accentText)
                    }
                }
                step == TaoOnboardingStep.Invite && account == null -> {
                    // ①a Invitation (docs/client-ui.md §4.22.1): a link or its Baukode, the server it names, Continue checks the code.
                    val input = TaoInviteInput.of(inviteText, server)
                    var checking by remember { mutableStateOf(false) }
                    Box(Modifier.align(Alignment.CenterHorizontally).size(88.dp).clip(RoundedCornerShape(22.dp))
                        .background(TaoTheme.colors.accentFill.copy(alpha = 0.12f)), contentAlignment = Alignment.Center) {
                        Icon(TaoIcons.Invitation, contentDescription = null, tint = TaoTheme.colors.accentText, modifier = Modifier.size(44.dp))
                    }
                    Text(stringResource(R.string.invite_title), fontSize = 24.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center,
                        modifier = Modifier.fillMaxWidth())
                    Text(stringResource(R.string.invite_body), color = TaoTheme.colors.incomingSecondary, textAlign = TextAlign.Center,
                        modifier = Modifier.fillMaxWidth())
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        OutlinedTextField(inviteText, { value -> takeInvite(value) }, label = { Text(stringResource(R.string.invite_field)) },
                            singleLine = true, modifier = Modifier.weight(1f), shape = RoundedCornerShape(12.dp),
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false,
                                capitalization = KeyboardCapitalization.None, imeAction = ImeAction.Done))
                        TextButton(onClick = { taoClipboardText(context)?.let(::takeInvite) }) {
                            Text(stringResource(R.string.paste), color = TaoTheme.colors.accentText)
                        }
                    }
                    OutlinedButton(onClick = {
                        problem = null
                        scanQr { value ->
                            when (val payload = value.payload()) {
                                is TaoQrPayload.Invite -> takeInvite(payload.link)
                                // A transfer code brings an account of its own: it is imported as Transfer would.
                                is TaoQrPayload.Transfer -> { transfer = payload.link; step = TaoOnboardingStep.Import; import(payload.link) }
                                else -> problem = context.getString(R.string.baukode_unsupported)
                            }
                        }
                    }, modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp), shape = RoundedCornerShape(14.dp)) {
                        Icon(TaoIcons.BaukodeScan, contentDescription = null, tint = TaoTheme.colors.accentText, modifier = Modifier.size(20.dp))
                        Spacer(Modifier.size(8.dp))
                        Text(stringResource(R.string.invite_scan), fontSize = 16.sp, color = TaoTheme.colors.accentText)
                    }
                    (input as? TaoInviteInput.Ready)?.let {
                        Text(stringResource(R.string.server_line, TaoServerAddress.displayHost(it.serverUrl)), fontSize = 13.sp,
                            color = TaoTheme.colors.incomingSecondary)
                    }
                    val footnote = problem ?: when (input) {
                        TaoInviteInput.NeedLink -> stringResource(R.string.invite_need_link)
                        TaoInviteInput.HttpsOnly -> stringResource(R.string.invite_https_only)
                        else -> null
                    }
                    footnote?.let { Text(it, fontSize = 13.sp, color = TaoTheme.colors.danger, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }) }
                    TaoPrimaryButton(stringResource(R.string.onboarding_continue), busy = checking, enabled = input is TaoInviteInput.Ready) {
                        val ready = input as? TaoInviteInput.Ready ?: return@TaoPrimaryButton
                        scope.launch {
                            checking = true
                            try {
                                // GET /v1/invites/{code} on that server, before anything is made.
                                val refused = repository.checkInvite(ready.serverUrl, ready.code)
                                if (refused != null) problem = refused
                                else { server = ready.serverUrl; inviteCode = ready.code; problem = null; step = TaoOnboardingStep.Create }
                            } finally { checking = false }
                        }
                    }
                    TextButton(onClick = { step = TaoOnboardingStep.Welcome; problem = null }) { Text(stringResource(R.string.back)) }
                }
                step == TaoOnboardingStep.Import -> {
                    TaoOnboardingDots(0)
                    Text(stringResource(R.string.welcome_transfer), fontSize = 24.sp, fontWeight = FontWeight.SemiBold)
                    Text(stringResource(R.string.onboarding_import_hint), color = TaoTheme.colors.incomingSecondary)
                    // A scanned transfer code imports at once, as on the Apple clients; any other code says why it does not.
                    OutlinedButton(onClick = {
                        problem = null
                        scanQr { value ->
                            when (val payload = value.payload()) {
                                is TaoQrPayload.Transfer -> { transfer = payload.link; import(payload.link) }
                                // An invitation is the other way in: its page takes it.
                                is TaoQrPayload.Invite -> if (account == null) { step = TaoOnboardingStep.Invite; takeInvite(payload.link) }
                                    else problem = context.getString(R.string.invite_already_have_account)
                                else -> problem = taoQrProblem(context, payload, forContact = false)
                            }
                        }
                    }, modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp),
                        shape = RoundedCornerShape(14.dp), enabled = !state.busy) {
                        Icon(TaoIcons.BaukodeScan, contentDescription = null, tint = TaoTheme.colors.accentText, modifier = Modifier.size(20.dp))
                        Spacer(Modifier.size(8.dp))
                        Text(stringResource(R.string.baukode_scan_transfer), fontSize = 16.sp, color = TaoTheme.colors.accentText)
                    }
                    problem?.let { Text(it, fontSize = 13.sp, color = TaoTheme.colors.danger) }
                    OutlinedTextField(transfer, { transfer = it }, label = { Text(stringResource(R.string.onboarding_transfer_field)) },
                        minLines = 3, maxLines = 5, modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(12.dp))
                    Text(stringResource(R.string.onboarding_transfer_warning), fontSize = 13.sp, color = TaoTheme.colors.incomingSecondary)
                    // Information only, as on iOS: the account made or brought here a moment ago is replaced.
                    if (account != null) Text(stringResource(R.string.onboarding_replaces), fontSize = 13.sp, color = TaoTheme.colors.incomingSecondary)
                    TaoPrimaryButton(stringResource(R.string.onboarding_import_action), busy = state.busy, enabled = transfer.isNotBlank()) {
                        importLink(transfer)
                    }
                    TextButton(onClick = { step = TaoOnboardingStep.Welcome; problem = null }) { Text(stringResource(R.string.back)) }
                }
                else -> {
                    // ③ Your Profile: before the account exists (after an invitation checked out), or for the one that arrived.
                    TaoOnboardingDots(1)
                    TaoProfileAvatarEditor(name, account.orEmpty(), avatar, avatarVideo,
                        onPicked = { still, video -> avatar = still; avatarVideo = video; change = TaoAvatarChange.Set(still, video); problem = null },
                        onRemove = { avatar = null; avatarVideo = null; change = TaoAvatarChange.Remove },
                        onProblem = { problem = it })
                    Text(stringResource(R.string.onboarding_profile_title), fontSize = 24.sp, fontWeight = FontWeight.SemiBold,
                        textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth())
                    val creating = account == null
                    val target = server
                    // The code field only for an account the broker refused: a bare code for the server already set.
                    val asksInvite = creating && state.inviteRefusal != null
                    val proceed = {
                        if (name.isNotBlank() && !state.busy && !saving) scope.launch {
                            saving = true
                            try {
                                if (!creating) repository.saveOnboardingProfile(name, change)
                                else if (target == null) step = TaoOnboardingStep.Invite
                                else if (inviteCode.isBlank()) problem = context.getString(R.string.invite_enter_code)
                                else {
                                    // The code is checked before it is spent on the account (GET /v1/invites/{code}).
                                    val refused = repository.checkInvite(target, inviteCode)
                                    if (refused != null) problem = refused
                                    else repository.createAccount(target, name, avatar, avatarVideo, inviteCode)
                                }
                            } finally { saving = false }
                        }
                    }
                    OutlinedTextField(name, { name = it }, label = { Text(stringResource(R.string.profile_name)) }, singleLine = true,
                        modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(12.dp),
                        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Words, imeAction = ImeAction.Done),
                        keyboardActions = KeyboardActions(onDone = { proceed() }))
                    Text(stringResource(R.string.profile_shown_note), color = TaoTheme.colors.incomingSecondary, fontSize = 13.sp,
                        textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth())
                    problem?.let { Text(it, fontSize = 13.sp, color = TaoTheme.colors.danger) }
                    // Read-only: the server the invitation named (docs/client.md "The server's address", no server field).
                    if (creating && target != null) Text(stringResource(R.string.server_line, TaoServerAddress.displayHost(target)), fontSize = 13.sp,
                        color = TaoTheme.colors.incomingSecondary, textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth())
                    if (asksInvite && target != null) TaoInviteField(inviteCode, target, onCode = { value ->
                        // A pasted link for this server gives its code; one for another server goes back to the invitation page.
                        val link = TaoInviteLink.parseLink(value)
                        when {
                            link == null -> inviteCode = value.trim()
                            link.serverUrl != null && TaoServerAddress.same(link.serverUrl, target) -> inviteCode = link.code
                            else -> { step = TaoOnboardingStep.Invite; takeInvite(value) }
                        }
                        problem = null
                        repository.clearInviteRefusal()
                    }, onDone = { proceed() })
                    TaoPrimaryButton(stringResource(R.string.onboarding_continue), busy = state.busy || saving,
                        enabled = name.isNotBlank() && (!creating || inviteCode.isNotBlank()), onClick = proceed)
                    if (creating) TextButton(onClick = { step = TaoOnboardingStep.Invite; problem = null }) { Text(stringResource(R.string.back)) }
                    else TextButton(onClick = { step = TaoOnboardingStep.Import; problem = null }) { Text(stringResource(R.string.onboarding_use_different)) }
                }
            }
            if (state.status.isNotBlank()) Text(state.status, fontSize = 13.sp, color = TaoTheme.colors.incomingSecondary)
        }
    }
}

/**
 * The erased screen (docs/client-ui.md §4.22.5), in the Welcome page's layout: who erased this device,
 * what to do to use TaoS here again, and Continue to the first run.
 */
@Composable
private fun ColumnScope.TaoWipedScreen(wiped: TaoWipeMarker, onContinue: () -> Unit) {
    val colors = TaoTheme.colors
    Box(Modifier.align(Alignment.CenterHorizontally).size(88.dp).clip(RoundedCornerShape(22.dp)).background(colors.danger.copy(alpha = 0.12f)),
        contentAlignment = Alignment.Center) {
        Icon(TaoIcons.ShieldErased, contentDescription = null, tint = colors.danger, modifier = Modifier.size(48.dp))
    }
    Text(stringResource(R.string.wiped_title), fontSize = 24.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center,
        modifier = Modifier.fillMaxWidth().semantics { liveRegion = LiveRegionMode.Polite })
    Text(stringResource(when { wiped.byKeys -> R.string.wiped_body_keys; wiped.byAdmin -> R.string.wiped_body_admin; else -> R.string.wiped_body_account }), fontSize = 16.sp,
        color = colors.incomingText, textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth())
    Text(stringResource(R.string.wiped_next), fontSize = 15.sp, color = colors.incomingSecondary, textAlign = TextAlign.Center,
        modifier = Modifier.fillMaxWidth())
    Spacer(Modifier.height(8.dp))
    TaoPrimaryButton(stringResource(R.string.wiped_continue), busy = false, enabled = true, onClick = onContinue)
}

/**
 * ④ Add Your People (docs/client-ui.md §4.1): a contact code scanned, or read from a photo or a file,
 * or a link or code pasted and downloaded; how many contacts are ready; then Start Messaging — Skip
 * for Now while there are none, never disabled.
 */
@Composable
private fun ColumnScope.TaoAddYourPeople(state: TaoAppState, repository: TaoRepository) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val colors = TaoTheme.colors
    val scanQr = LocalTaoQrScanner.current
    var link by rememberSaveable { mutableStateOf("") }
    var downloading by remember { mutableStateOf(false) }
    var problem by remember { mutableStateOf<String?>(null) }
    fun download(value: String, mark: UByte? = null) {
        if (value.isBlank() || downloading) return
        problem = null
        downloading = true
        scope.launch { try { if (repository.addScannedContact(value, mark) != null) link = "" } finally { downloading = false } }
    }
    fun read(value: TaoScannedCode?) {
        when (val payload = value?.payload()) {
            null -> problem = context.getString(R.string.baukode_not_in_picture)
            is TaoQrPayload.Contact -> download(payload.link, value.mark)
            else -> problem = taoQrProblem(context, payload, forContact = true)
        }
    }
    val picture: (Uri?) -> Unit = { uri ->
        if (uri != null) scope.launch {
            read(try { withContext(Dispatchers.Default) { taoCodeFromPicture(context, uri) } }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { null })
        }
    }
    val photo = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia(), picture)
    val file = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument(), picture)
    // People only: Saved Messages and We are no contacts.
    val people = taoContactCount(state.contacts, state.accountId)

    TaoOnboardingDots(2)
    Box(Modifier.align(Alignment.CenterHorizontally).size(88.dp).clip(RoundedCornerShape(22.dp)).background(colors.accentFill.copy(alpha = 0.12f)),
        contentAlignment = Alignment.Center) {
        Icon(TaoIcons.PersonAdd, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(44.dp))
    }
    Text(stringResource(R.string.onboarding_people_title), fontSize = 24.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center,
        modifier = Modifier.fillMaxWidth())
    Text(stringResource(R.string.onboarding_people_hint), color = colors.incomingSecondary, textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth())
    Button(onClick = { problem = null; scanQr { read(it) } }, modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp), shape = RoundedCornerShape(14.dp),
        colors = ButtonDefaults.buttonColors(containerColor = colors.accentFill, contentColor = colors.onAccent)) {
        Icon(TaoIcons.BaukodeScan, contentDescription = null, modifier = Modifier.size(20.dp))
        Spacer(Modifier.size(8.dp))
        Text(stringResource(R.string.onboarding_scan_baukode), fontSize = 16.sp)
    }
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        TaoOnboardingSecondary(stringResource(R.string.onboarding_photos), TaoIcons.PhotoLibrary, Modifier.weight(1f)) {
            photo.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly))
        }
        TaoOnboardingSecondary(stringResource(R.string.onboarding_files), TaoIcons.File, Modifier.weight(1f)) { file.launch(arrayOf("image/*")) }
    }
    Row(verticalAlignment = Alignment.CenterVertically) {
        OutlinedTextField(link, { link = it }, label = { Text(stringResource(R.string.onboarding_link_field)) }, singleLine = true,
            modifier = Modifier.weight(1f), shape = RoundedCornerShape(12.dp),
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false, imeAction = ImeAction.Go),
            keyboardActions = KeyboardActions(onGo = { download(link) }))
        TextButton(onClick = { taoClipboardText(context)?.let { link = it } }) { Text(stringResource(R.string.paste), color = colors.accentText) }
    }
    OutlinedButton(onClick = { download(link) }, enabled = link.isNotBlank() && !downloading, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
        shape = RoundedCornerShape(14.dp)) {
        if (downloading) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
        else Icon(TaoIcons.Download, contentDescription = null, tint = colors.accentText, modifier = Modifier.size(20.dp))
        Spacer(Modifier.size(8.dp))
        Text(stringResource(R.string.onboarding_download), color = colors.accentText)
    }
    if (people == 0) Text(stringResource(R.string.onboarding_no_bundle), fontSize = 14.sp, color = colors.incomingSecondary,
        textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth())
    else Row(Modifier.align(Alignment.CenterHorizontally), verticalAlignment = Alignment.CenterVertically) {
        Icon(Icons.Filled.CheckCircle, contentDescription = null, tint = colors.online, modifier = Modifier.size(18.dp))
        Text(pluralStringResource(R.plurals.onboarding_contacts_ready, people, people), fontSize = 14.sp, color = colors.incomingSecondary,
            modifier = Modifier.padding(start = 6.dp))
    }
    problem?.let { Text(it, fontSize = 13.sp, color = colors.danger) }
    TaoPrimaryButton(stringResource(if (people == 0) R.string.onboarding_skip else R.string.onboarding_start), busy = false, enabled = true) {
        repository.finishOnboarding()
    }
}

/** What the clipboard holds as text, trimmed; null when it holds none. */
private fun taoClipboardText(context: Context): String? =
    (context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).primaryClip?.takeIf { it.itemCount > 0 }
        ?.getItemAt(0)?.coerceToText(context)?.toString()?.trim()?.takeIf(String::isNotEmpty)

/** The three page dots (Account · Profile · People) as one element: "Step 2 of 3". */
@Composable
private fun TaoOnboardingDots(index: Int) {
    val label = stringResource(R.string.onboarding_step, index + 1)
    Row(Modifier.fillMaxWidth().clearAndSetSemantics { contentDescription = label }, horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally)) {
        repeat(3) { dot ->
            Box(Modifier.size(8.dp).clip(CircleShape).background(if (dot == index) TaoTheme.colors.accentFill else TaoTheme.colors.incomingSecondary.copy(alpha = 0.3f)))
        }
    }
}

@Composable
private fun TaoOnboardingSecondary(title: String, icon: ImageVector, modifier: Modifier, onClick: () -> Unit) {
    OutlinedButton(onClick = onClick, modifier = modifier.heightIn(min = 48.dp), shape = RoundedCornerShape(14.dp)) {
        Icon(icon, contentDescription = null, tint = TaoTheme.colors.accentText, modifier = Modifier.size(18.dp))
        Spacer(Modifier.size(6.dp))
        Text(title, color = TaoTheme.colors.accentText)
    }
}

@Composable
internal fun TaoLogo(size: androidx.compose.ui.unit.Dp = 56.dp) {
    Box(Modifier.size(size).clip(RoundedCornerShape(size * 0.28f)).background(TaoTheme.colors.accentFill), contentAlignment = Alignment.Center) {
        Text("道", color = TaoTheme.colors.onAccent, fontSize = (size.value * 0.5f).sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
    }
}

/** The invitation code of a server that creates accounts by invitation (docs/client.md "Registration by invitation"). */
@Composable
private fun TaoInviteField(code: String, server: String, onCode: (String) -> Unit, onDone: () -> Unit) {
    OutlinedTextField(code, onCode, label = { Text(stringResource(R.string.invite_code_field)) }, singleLine = true,
        modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(12.dp),
        supportingText = { Text(stringResource(R.string.invite_hint, TaoInviteLink.displayHost(server))) },
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Ascii, autoCorrectEnabled = false, capitalization = KeyboardCapitalization.None, imeAction = ImeAction.Done),
        keyboardActions = KeyboardActions(onDone = { onDone() }))
}

@Composable
private fun TaoPrimaryButton(title: String, busy: Boolean, enabled: Boolean, onClick: () -> Unit) {
    Button(onClick = onClick, enabled = enabled && !busy, modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp), shape = RoundedCornerShape(14.dp),
        colors = ButtonDefaults.buttonColors(containerColor = TaoTheme.colors.accentFill, contentColor = TaoTheme.colors.onAccent)) {
        if (busy) CircularProgressIndicator(Modifier.size(20.dp), color = TaoTheme.colors.onAccent, strokeWidth = 2.dp)
        else Text(title, fontSize = 16.sp)
    }
}
