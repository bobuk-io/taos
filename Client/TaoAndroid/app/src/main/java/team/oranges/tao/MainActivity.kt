package team.oranges.tao

import android.Manifest
import android.app.Application
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import androidx.core.content.pm.ShortcutManagerCompat
import android.content.IntentSender
import androidx.biometric.BiometricPrompt
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.fragment.app.FragmentActivity
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch

/** One host of the accounts per process: an activity recreated by a rotation keeps the same sessions and poll loops. */
class TaoApplication : Application() {
    internal val accounts: TaoAccountsHost by lazy { TaoAccountsHost(this, calls = calls) }
    /** The calls of the process, over every account of it (docs/client.md "Several accounts", "Calls"). */
    internal val calls by lazy { TaoCallCenter(this) }

    override fun onCreate() {
        super.onCreate()
        val startedAt = System.currentTimeMillis()
        TaoAppLock.start(this)
        // What an earlier process left in the caches of decrypted bytes (docs/client.md "Local store encryption").
        Thread({ TaoLocalCaches.sweepAtStart(cacheDir, startedAt) }, "tao-cache-sweep").start()
        // And this one's open files: going to the background and coming back (docs/client.md "Decrypted temporary files").
        TaoLocalCaches.start(this)
        TaoPush.start(this)
        TaoNetworkWatch.start(this) { accounts.networkReturned() }
        // docs/client.md "Acting on a notification": a reply an earlier process kept and could not hand over.
        TaoNotificationActionWorker.resume(this)
        accounts.keepShareTargets()
    }
}

/** A FragmentActivity: BiometricPrompt, which unlocks the app lock, lives in one. */
class MainActivity : FragmentActivity() {
    private val accounts: TaoAccountsHost get() = (application as TaoApplication).accounts
    private lateinit var unlockPrompt: BiometricPrompt
    private lateinit var ownerCheck: TaoActivityOwnerCheck

    /** Whether an account is set up here, once the launch knows (null before): only an account has something to hide. */
    private val accountHere by lazy { accounts.hasAccount.stateIn(lifecycleScope, SharingStarted.Eagerly, null) }

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        // A wipe that could not reach the Mini Apps' WebView storage then clears it now (docs/client.md "Remote wipe").
        if (TaoWipeMarker.read(this) != null) taoEraseWebViewStorage()
        unlockPrompt = BiometricPrompt(this, ContextCompat.getMainExecutor(this), object : BiometricPrompt.AuthenticationCallback() {
            // One prompt for the activity: the device owner's check, when it asked, takes the answer first.
            override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                if (!ownerCheck.answered(true)) TaoAppLock.authenticated()
            }
            override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                ownerCheck.answered(false)
            }
        })
        // docs/client.md "Confirming the device owner": the repository asks through this activity while it lives.
        ownerCheck = TaoActivityOwnerCheck(this, unlockPrompt).also { accounts.ownerCheck = it }
        // Behind the lock too: the accounts receive while it is shown.
        lifecycleScope.launch { accounts.load() }
        // docs/client.md "Calls": the microphone's and the camera's prompts for a call placed here.
        TaoCallAsker(this, (application as TaoApplication).calls.devices)
        setContent {
            TaoTheme(window) {
                // The lock view stands in for the app (docs/client.md "App lock"); what the app keeps with
                // rememberSaveable — its tab, its scroll — waits for the unlock in the holder.
                val locked by TaoAppLock.locked.collectAsState()
                val engagement by TaoAppLock.engagement.collectAsState()
                val account by accountHere.collectAsState()
                var secure by remember { mutableStateOf(TaoAppLock.deviceSecure(this@MainActivity)) }
                LifecycleResumeEffect(Unit) {
                    secure = TaoAppLock.deviceSecure(this@MainActivity)
                    onPauseOrDispose { }
                }
                val app = rememberSaveableStateHolder()
                if (taoLockShown(locked, account == true, secure, TaoAppLock.hermetic)) TaoLockScreen(engagement, ::askToUnlock)
                else app.SaveableStateProvider("app") {
                    TaoCallFrame((application as TaoApplication).calls) { TaoAccountsApp(accounts) }
                    TaoOwnerCheckHost()
                }
            }
        }
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                combine(TaoAppLock.locked, accountHere) { locked, account -> locked to account }.collect { (locked, account) ->
                    // A first run has nothing to lock: the account it sets up starts unlocked. An account that
                    // left takes its unlock time with it.
                    if (account == false) TaoAppLock.noAccount()
                    if (account != null && !lockShown(locked, account)) TaoAppLock.takePending()?.let { action -> lifecycleScope.launch { action(accounts) } }
                }
            }
        }
        if (savedInstanceState == null) handleLink(intent)
        // Kept by WorkManager across restarts; scheduling again changes nothing.
        TaoSyncWorker.schedule(this)
        TaoUpdateWorker.schedule(this)
    }

    private fun lockShown(locked: Boolean = TaoAppLock.locked.value, account: Boolean = accountHere.value == true) =
        taoLockShown(locked, account, TaoAppLock.deviceSecure(this), TaoAppLock.hermetic)

    /** BiometricPrompt with the screen lock as its fallback (docs/client.md "App lock"); a cancel leaves the lock view as it is. */
    private fun askToUnlock() {
        // The lock came over a device owner's check still waiting: that one is a no, and this prompt's answer is the lock's.
        ownerCheck.close()
        val prompt = BiometricPrompt.PromptInfo.Builder()
            .setTitle(getString(R.string.lock_prompt_title))
            .setSubtitle(getString(R.string.lock_reason))
            .setAllowedAuthenticators(taoLockAuthenticators(Build.VERSION.SDK_INT))
            .build()
        try { unlockPrompt.authenticate(prompt) } catch (_: Exception) { }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        // With the focus TaoS can read the clipboard: a secret past its minute goes now, if it is still there.
        if (hasFocus) TaoSecretClipboard.check(this, focused = true)
    }

    override fun onDestroy() {
        // A recreated activity puts its own in first; the last one leaves nothing that can say yes.
        if (accounts.ownerCheck === ownerCheck) accounts.ownerCheck = TaoOwnerCheck.DENY
        ownerCheck.close()
        super.onDestroy()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleLink(intent)
    }

    override fun onStart() {
        // Before anything draws: back after more than a minute away, the lock view is what shows.
        TaoAppLock.cameBack()
        super.onStart()
        accounts.setForeground(true)
        TaoUpdater.inFront = true
    }

    override fun onStop() {
        accounts.setForeground(false)
        TaoUpdater.inFront = false
        TaoUpdater.leftScreen(this)
        super.onStop()
    }

    // A hand-off TaoS waits for — the camera, a photo or file picker — is not time away (docs/client.md "App lock").
    @Deprecated("Deprecated in Java")
    override fun startActivityForResult(intent: Intent, requestCode: Int, options: Bundle?) {
        TaoAppLock.handOffStarted()
        try {
            @Suppress("DEPRECATION") super.startActivityForResult(intent, requestCode, options)
        } catch (error: RuntimeException) {
            TaoAppLock.handOffEnded()
            throw error
        }
    }

    @Deprecated("Deprecated in Java")
    override fun startIntentSenderForResult(intent: IntentSender, requestCode: Int, fillInIntent: Intent?, flagsMask: Int, flagsValues: Int,
                                            extraFlags: Int, options: Bundle?) {
        TaoAppLock.handOffStarted()
        try {
            @Suppress("DEPRECATION") super.startIntentSenderForResult(intent, requestCode, fillInIntent, flagsMask, flagsValues, extraFlags, options)
        } catch (error: Exception) {
            TaoAppLock.handOffEnded()
            throw error
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        TaoAppLock.handOffEnded()
        @Suppress("DEPRECATION") super.onActivityResult(requestCode, resultCode, data)
    }

    /**
     * A notification opens its chat at its message; `taos://contact-bundle/…` — from another app or tapped
     * in a message — asks whether to add its people, and Add opens the chat; a transfer link prefills onboarding, or adds an account beside the ones here;
     * another app's Share brings what it shares, for a chat to be picked (docs/client.md "Sharing into TaoS").
     * Behind the app lock the share is still copied at once; the chat and the link wait for the unlock.
     */
    private fun handleLink(intent: Intent?) {
        intent?.let(::taoShareIntent)?.let { shared ->
            // Copied out at once: the read grant does not outlast this activity.
            // A chat picked in the share sheet itself comes by its shortcut's id (docs/client.md "Chats in the share sheet").
            val target = intent.getStringExtra(ShortcutManagerCompat.EXTRA_SHORTCUT_ID)
            lifecycleScope.launch { accounts.receiveShare(shared, target)?.let(::afterUnlock) }
            return
        }
        intent?.getStringExtra(ShortcutManagerCompat.EXTRA_SHORTCUT_ID)?.let { target ->
            intent.removeExtra(ShortcutManagerCompat.EXTRA_SHORTCUT_ID)
            afterUnlock { it.openTarget(target) }
            return
        }
        intent?.getStringExtra(TaoNotifier.EXTRA_CHAT)?.let { chat ->
            val ref = TaoMessageRef(intent.getStringExtra(TaoNotifier.EXTRA_MESSAGE), intent.getStringExtra(TaoNotifier.EXTRA_TRANSPORT_MESSAGE))
            val slot = intent.getStringExtra(TaoNotifier.EXTRA_SLOT) ?: TaoAccountScope.PRIMARY
            listOf(TaoNotifier.EXTRA_SLOT, TaoNotifier.EXTRA_CHAT, TaoNotifier.EXTRA_MESSAGE, TaoNotifier.EXTRA_TRANSPORT_MESSAGE).forEach(intent::removeExtra)
            // The notification that names no account's chat only brings TaoS up.
            if (chat != TaoNotifier.NEUTRAL) afterUnlock { accounts -> accounts.show(slot)?.let { it.initialize(); it.openFromNotification(chat, ref) } }
            return
        }
        val link = intent?.data?.takeIf { it.scheme.equals("taos", ignoreCase = true) }?.toString() ?: return
        afterUnlock { it.handleLink(link) }
    }

    private fun afterUnlock(action: suspend (TaoAccountsHost) -> Unit) {
        lifecycleScope.launch {
            accounts.load()
            accountHere.first { it != null }
            TaoAppLock.whenUnlocked(lockShown(), action)?.invoke(accounts)
        }
    }
}

/** Whether an account is on this device for the app lock: one that is open, or one whose keys are here but did not open. */
internal fun taoHasAccount(state: TaoAppState): Boolean = state.accountId != null || state.accountUnreadable

/**
 * The app over all accounts (docs/client.md "Several accounts"): the shown one's [TaoApp], made anew for each, so
 * that nothing on a screen is ever another account's; and over it the switcher.
 */
@Composable
internal fun TaoAccountsApp(host: TaoAccountsHost) {
    val accounts by host.state.collectAsState()
    val scope = rememberCoroutineScope()
    val snackbar = remember { SnackbarHostState() }
    LaunchedEffect(host) { host.load() }
    LaunchedEffect(host) { host.notices.collect { snackbar.showSnackbar(it) } }
    CompositionLocalProvider(LocalTaoAccounts provides host) {
        Box(Modifier.fillMaxSize().background(TaoTheme.colors.paper)) {
            when {
                // Not an empty device: the list of accounts is here and does not open now.
                accounts.failure != null -> TaoAccountUnreadableScreen(accounts.failure) { scope.launch { host.load() } }
                accounts.ready -> key(accounts.shown) {
                    TaoApp(remember(accounts.opened) { host.shown }, onRemoveDamaged = { scope.launch { host.removeDamaged(accounts.shown) } })
                }
            }
            TaoAccountsOverlay(host)
            SnackbarHost(snackbar, Modifier.align(Alignment.BottomCenter).navigationBarsPadding().padding(bottom = 88.dp))
        }
    }
}

/** The phone's destinations (docs/client-ui.md §3.1): Chats · Saved · Apps · Settings. */
private enum class TaoTab { Chats, Saved, Apps, Settings }

@Composable
internal fun TaoApp(repository: TaoRepository, onRemoveDamaged: () -> Unit = {}) {
    val state by repository.state.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    var tab by rememberSaveable { mutableStateOf(TaoTab.Chats) }
    var searching by remember { mutableStateOf(false) }
    val snackbar = remember { SnackbarHostState() }
    LaunchedEffect(repository) { repository.initialize() }
    LaunchedEffect(repository) { repository.events.collect { snackbar.showSnackbar(it) } }
    // Asked once an account exists: notifications are how messages that arrive while away show up.
    val notificationPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { }
    LaunchedEffect(state.accountId) {
        if (state.accountId != null && Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    // Without an account there is no tab to return to: the next one starts at its chats.
    LaunchedEffect(state.ready, state.accountId) { if (state.ready && state.accountId == null) tab = TaoTab.Chats }

    // Saved Messages is the Saved tab's own chat: open while the tab is, and again after another chat
    // opened over it (a notification, a search result) is closed.
    val own = state.accountId
    val savedShown = tab == TaoTab.Saved && own != null && state.openChatId == own
    LaunchedEffect(tab, own, state.openChatId == null) {
        if (tab == TaoTab.Saved && own != null && state.openChatId == null) repository.openChat(own)
    }
    fun select(next: TaoTab) {
        if (tab == TaoTab.Saved && next != TaoTab.Saved && savedShown) scope.launch { repository.closeChat() }
        tab = next
    }

    // Contact Info (docs/client-ui.md §4.15) is a page over its open chat, as on the iPhone: the
    // header, a chat row's menu and New Chat's ⓘ open it; another chat, or none, takes it away.
    var infoFor by rememberSaveable { mutableStateOf<String?>(null) }
    LaunchedEffect(state.openChatId) { if (infoFor != state.openChatId) infoFor = null }
    fun showContactInfo(contactId: String) {
        scope.launch {
            if (repository.state.value.openChatId != contactId) repository.openChat(contactId)
            infoFor = contactId
        }
    }

    // Tap-to-play in small avatars: one at a time, for the whole app.
    val avatarTaps = remember(repository) { TaoAvatarTaps(repository::fetchAvatarVideo) }
    CompositionLocalProvider(LocalTaoAvatarTaps provides avatarTaps, LocalTaoAvatarVideos provides repository.avatarVideos) {
    TaoLinkHost(state, repository) {
    TaoQrScannerHost {
    TaoMediaViewerHost(state, repository,
        onShowInChat = { message -> infoFor = null; scope.launch { repository.openChatAt(message.contactId, TaoMessageRef.of(message)) } },
        onReplyInThread = { message ->
            infoFor = null
            scope.launch {
                if (repository.state.value.openChatId != message.contactId) repository.openChat(message.contactId)
                repository.openThread(message)
            }
        }) {
    TaoLocationViewerHost(state, repository) {
    TaoWalkieHost(state, repository) {
    Box(Modifier.fillMaxSize().background(TaoTheme.colors.paper)) {
        val info = infoFor
        when {
            !state.ready -> Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
                TaoLogo(72.dp)
                // A store kept before version 16 is sealed during this launch; after a second the logo says so.
                if (state.sealingStore) {
                    var slow by remember { mutableStateOf(false) }
                    LaunchedEffect(Unit) { delay(1_000); slow = true }
                    if (slow) Text(stringResource(R.string.local_store_migrating), color = TaoTheme.colors.incomingSecondary,
                        modifier = Modifier.padding(top = 16.dp))
                }
            }
            // docs/client.md "Key rotation": a device left out of a rotation asks before anything else; the app lock comes first.
            // "Signed orders": an order nobody signed asks on the same screen, until Keep hides it for this launch.
            state.accountId != null && state.keysLeftOut?.covers == true -> {
                val notice = state.keysLeftOut ?: TaoKeysLeftOutNotice(0L)
                TaoOtherAccounts { TaoKeysLeftOutScreen(notice,
                    onErase = { if (notice.unconfirmed) scope.launch { repository.followUnconfirmedOrder() } else repository.eraseLeftOutDevice() },
                    onNotMe = { repository.keysLeftOutNotMe() }, onKeep = { repository.keepUnconfirmedOrder() }) }
            }
            // docs/client.md "Device request keys": a device whose id another installation took asks the same way.
            state.accountId != null && state.deviceKeyBound != null -> TaoOtherAccounts {
                TaoDeviceKeyBoundScreen(state.deviceKeyBound ?: TaoDeviceKeyBoundNotice(0L)) { repository.moveToNewDeviceId() }
            }
            // docs/client.md "Frozen accounts": the frozen notice covers this account whole; the app lock comes first.
            state.accountId != null && state.frozen != null -> TaoOtherAccounts { TaoFrozenScreen(state.frozen ?: TaoFrozenNotice()) { repository.checkFreezeAgain() } }
            // Keys here that did not open: an error with Try Again, never the first run (docs/client.md "An unreadable account").
            state.accountId == null && state.accountUnreadable -> TaoOtherAccounts {
                TaoAccountUnreadableScreen(state.status, onRemoveDamaged.takeIf { state.accountDamaged }) { scope.launch { repository.initialize() } }
            }
            state.accountId == null || state.onboarding != null -> TaoOnboarding(state, repository)
            // A group's info is Group Info (docs/group-chats.md §6.3); its member card's Message opens that contact's chat.
            info != null && info == state.openChatId && TaoGroups.isGroupId(info) -> TaoGroupInfoScreen(state, repository, info, onBack = { infoFor = null },
                onMessage = { contactId -> infoFor = null; scope.launch { repository.openChat(contactId) } })
            info == TaoWe.CHAT_ID && info == state.openChatId -> TaoWeInfoScreen(state, repository, onBack = { infoFor = null })
            info != null && info == state.openChatId -> TaoContactInfoScreen(state, repository, info, onBack = { infoFor = null },
                onJumpToPin = { pin -> infoFor = null; scope.launch { repository.jumpToPin(info, pin) } })
            // docs/client.md "System messages": the Server feed, read-only, over the chats.
            state.systemFeedOpen -> TaoSystemFeedScreen(state.systemFeed, chatName = { id -> taoKnownChatName(state, id) },
                onOpenChat = { id -> scope.launch { repository.openChat(id) } }, onBack = repository::closeSystemFeed)
            state.openChatId != null && !savedShown -> TaoChatScreen(state, repository, onContactInfo = { infoFor = state.openChatId },
                onBack = { scope.launch { repository.closeChat() } })
            else -> Scaffold(
                containerColor = TaoTheme.colors.paper,
                // Each tab's own bar takes the status bar; this one only lends the space of the navigation bar.
                contentWindowInsets = WindowInsets(0, 0, 0, 0),
                bottomBar = {
                    NavigationBar(containerColor = TaoTheme.colors.paper) {
                        val itemColors = NavigationBarItemDefaults.colors(
                            selectedIconColor = TaoTheme.colors.accentText, selectedTextColor = TaoTheme.colors.accentText,
                            indicatorColor = TaoTheme.colors.unreadBandFill
                        )
                        // The Server feed's unread count with the chats' (docs/client.md "System messages").
                        val unread = state.chats.sumOf { it.unread } + (state.systemFeed?.unread ?: 0)
                        NavigationBarItem(selected = tab == TaoTab.Chats, onClick = { select(TaoTab.Chats) }, colors = itemColors,
                            label = { Text(stringResource(R.string.tab_chats), maxLines = 1, overflow = TextOverflow.Ellipsis) },
                            icon = {
                                BadgedBox(badge = { if (unread > 0) Badge(containerColor = TaoTheme.colors.accentFill, contentColor = TaoTheme.colors.onAccent) { Text(if (unread > 99) "99+" else "$unread") } }) {
                                    Icon(TaoIcons.Chats, null)
                                }
                            })
                        NavigationBarItem(selected = tab == TaoTab.Saved, onClick = { select(TaoTab.Saved) }, colors = itemColors,
                            label = { Text(stringResource(R.string.tab_saved), maxLines = 1, overflow = TextOverflow.Ellipsis) }, icon = { Icon(TaoIcons.Bookmark, null) })
                        if (taoShowsAppsTab(state)) NavigationBarItem(selected = tab == TaoTab.Apps, onClick = { select(TaoTab.Apps) },
                            colors = itemColors, label = { Text(stringResource(R.string.mini_apps), maxLines = 1, overflow = TextOverflow.Ellipsis) }, icon = { Icon(TaoIcons.Apps, null) })
                        // docs/client-ui.md "Accounts": a long press opens the switcher, a dot says that another account has something unread.
                        val accounts = LocalTaoAccounts.current
                        val others = taoOthersUnread()
                        NavigationBarItem(selected = tab == TaoTab.Settings, onClick = { select(TaoTab.Settings) }, colors = itemColors,
                            modifier = if (accounts == null) Modifier else Modifier.taoLongPress(stringResource(R.string.accounts)) { accounts.openSwitcher(true) },
                            label = { Text(stringResource(R.string.tab_settings), maxLines = 1, overflow = TextOverflow.Ellipsis) },
                            icon = { BadgedBox(badge = { if (others) Badge(containerColor = TaoTheme.colors.accentFill) }) { Icon(Icons.Filled.Settings, null) } })
                    }
                }
            ) { padding ->
                Box(Modifier.fillMaxSize().consumeWindowInsets(padding)) {
                    when (if (tab == TaoTab.Apps && !taoShowsAppsTab(state)) TaoTab.Chats else tab) {
                        TaoTab.Chats -> TaoChatListScreen(state, repository, onOpen = { id -> scope.launch { repository.openChat(id) } },
                            onContactInfo = ::showContactInfo, onSearchMessages = { searching = true }, contentPadding = padding,
                            onOpenSystemFeed = { scope.launch { repository.openSystemFeed() } })
                        TaoTab.Saved -> if (savedShown) Box(Modifier.padding(bottom = padding.calculateBottomPadding())) {
                            TaoChatScreen(state, repository, embedded = true, onBack = { select(TaoTab.Chats) })
                        }
                        TaoTab.Apps -> Column(Modifier.fillMaxSize().padding(padding)) {
                            TaoMiniAppLaunchpadContent(repository, onDismiss = null, modifier = Modifier.padding(top = 24.dp))
                        }
                        TaoTab.Settings -> TaoSettingsScreen(state, repository, contentPadding = padding)
                    }
                }
            }
        }
        SnackbarHost(snackbar, Modifier.align(Alignment.BottomCenter).navigationBarsPadding().padding(bottom = 88.dp))
    }
    }
    }
    }
    }
    }
    }

    state.incomingSecret?.let { secret ->
        AlertDialog(
            onDismissRequest = repository::dismissSecret,
            title = { Text(stringResource(R.string.secret_from, secret.senderName)) },
            text = { Text(secret.text) },
            // Marked sensitive, and off the clipboard after a minute (docs/client.md "Secrets on the clipboard").
            confirmButton = { TextButton(onClick = { TaoSecretClipboard.copy(context, "Secret", secret.text); repository.dismissSecret() }) { Text(stringResource(R.string.copy)) } },
            dismissButton = { TextButton(onClick = repository::dismissSecret) { Text(stringResource(R.string.close)) } }
        )
    }
    // docs/client.md "We's signed member list": the server admin says yes before this device signs people into We,
    // each named with a short id, since a name is the broker's word.
    state.weSigning?.let { question ->
        AlertDialog(
            onDismissRequest = repository::declineWeSigning,
            title = { Text(stringResource(R.string.we_sign_title)) },
            text = {
                Text(stringResource(R.string.we_sign_message, question.addedNames()) +
                    if (question.removed.isEmpty()) "" else "\n" + stringResource(R.string.we_sign_removed,
                        question.removed.joinToString(", ") { state.weNames[it] ?: taoShortAccount(it) }))
            },
            confirmButton = { TextButton(onClick = repository::confirmWeSigning) { Text(stringResource(R.string.we_sign_confirm)) } },
            dismissButton = { TextButton(onClick = repository::declineWeSigning) { Text(stringResource(R.string.we_sign_not_now)) } }
        )
    }
    // docs/protocol.md "Handing over to a new admin": an earlier server admin says yes before this device hands its groups and We
    // over to the new one, named with a short id, since a name is the broker's word. It waits while We's signing question is up.
    state.handOver?.takeIf { state.weSigning == null }?.let { question ->
        AlertDialog(
            onDismissRequest = repository::declineHandOver,
            title = { Text(stringResource(R.string.hand_over_title)) },
            text = { Text(stringResource(R.string.hand_over_message, question.adminLine(), question.chats())) },
            confirmButton = { TextButton(onClick = repository::confirmHandOver) { Text(stringResource(R.string.hand_over_confirm)) } },
            dismissButton = { TextButton(onClick = repository::declineHandOver) { Text(stringResource(R.string.we_sign_not_now)) } }
        )
    }
    // docs/client-ui.md §4.22.14: the server admin signs its own orders, one dialog per order, each named with a
    // short id beside the broker's name and label.
    state.orderQuestion?.let { question ->
        AlertDialog(
            onDismissRequest = repository::declineOrderQuestion,
            title = { Text(stringResource(if (question is TaoOrderQuestion.Wipe) R.string.order_sign_wipe_title else R.string.order_sign_delete_title)) },
            text = {
                Text(when (question) {
                    is TaoOrderQuestion.Wipe -> stringResource(R.string.order_sign_wipe_body, question.order.label ?: question.order.deviceId,
                        question.order.displayName ?: taoShortAccount(question.order.accountId), taoShortAccount(question.order.accountId))
                    is TaoOrderQuestion.Deletion -> stringResource(R.string.order_sign_delete_body,
                        question.deletion.displayName ?: taoShortAccount(question.deletion.accountId), taoShortAccount(question.deletion.accountId))
                })
            },
            confirmButton = { TextButton(onClick = { scope.launch { repository.signOrderQuestion() } }) {
                Text(stringResource(R.string.order_sign_button), color = TaoTheme.colors.danger)
            } },
            dismissButton = { TextButton(onClick = repository::declineOrderQuestion) { Text(stringResource(R.string.order_sign_later)) } }
        )
    }
    // docs/protocol.md "Account transfer v2": the code this device joined with, until the other device adds it.
    state.transferV2Waiting?.let { waiting -> TaoTransferWaitingDialog(waiting, onCancel = repository::cancelTransferV2) }
    // A transfer link or QR that would change the account, its keys or its server here — or a link opened with
    // no account here — asks first, naming the account and the server's host (docs/protocol.md "Account Transfer QR").
    state.pendingAccountReplacement?.let { question ->
        AlertDialog(
            onDismissRequest = repository::dismissAccountReplacement,
            title = { Text(question.title(context)) },
            text = { Text(question.message(context)) },
            confirmButton = { TextButton(onClick = { scope.launch { repository.confirmAccountReplacement(question.link) } }) {
                if (question.isReplacement) Text(stringResource(R.string.replace_account_confirm), color = TaoTheme.colors.danger)
                else Text(stringResource(R.string.transfer_continue))
            } },
            dismissButton = { TextButton(onClick = repository::dismissAccountReplacement) { Text(stringResource(R.string.cancel)) } }
        )
    }
    // A contact link opened from outside, or tapped in a message, adds nobody before this question's Add,
    // which names each person with a short id, since a name is the bundle's word.
    state.pendingContactBundle?.let { question ->
        AlertDialog(
            onDismissRequest = repository::dismissContactBundle,
            title = { Text(stringResource(R.string.contact_bundle_question_title)) },
            text = { Text(stringResource(R.string.contact_bundle_question_message, question.names())) },
            confirmButton = { TextButton(onClick = {
                scope.launch {
                    repository.confirmContactBundle()?.let { chatId ->
                        infoFor = null
                        searching = false
                        if (tab == TaoTab.Saved) tab = TaoTab.Chats
                        repository.openChat(chatId)
                    }
                }
            }) { Text(stringResource(R.string.add)) } },
            dismissButton = { TextButton(onClick = repository::dismissContactBundle) { Text(stringResource(R.string.cancel)) } }
        )
    }
    // Another app's Share (docs/client.md "Sharing into TaoS"): the chat it goes to is picked here, once
    // there is an account; the chat then opens with it in its composer.
    val share = state.incomingShare
    if (share != null && share.target == null && state.accountId != null && state.onboarding == null) {
        TaoChatPicker(state, stringResource(R.string.share_to), taoSharePreview(context, share), onDismiss = repository::cancelShare) { chatId ->
            infoFor = null
            searching = false
            if (tab == TaoTab.Saved && chatId != own) tab = TaoTab.Chats
            scope.launch { repository.shareTo(chatId) }
        }
    }
    if (searching && state.accountId != null) {
        TaoHistorySearchDialog(state, repository, onDismiss = { searching = false },
            additionalMetadata = { message -> message.attachments.joinToString("\n") { it.filename + " " + (it.description ?: "") } }) { message ->
            searching = false
            // A hit opens its chat at it — in its thread for a reply — and flashes it (docs/client-ui.md §3.8).
            scope.launch { repository.openChatAt(message.contactId, TaoMessageRef.of(message)) }
        }
    }
}
