package team.oranges.tao

import android.app.Activity
import android.app.ActivityManager
import android.app.Application
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.icu.text.MeasureFormat
import android.icu.util.Measure
import android.icu.util.MeasureUnit
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.provider.Settings
import android.util.Base64
import android.view.WindowManager
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_STRONG
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_WEAK
import androidx.biometric.BiometricManager.Authenticators.DEVICE_CREDENTIAL
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material3.Button
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.ProcessLifecycleOwner
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.withStateAtLeast
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.Locale

/**
 * The app lock of the process (docs/client.md "App lock (iOS and Android)"): [TaoAppLockPolicy] fed
 * with `ProcessLifecycleOwner`'s stop and start, the screen turning off and the hand-offs
 * [MainActivity] launches; `FLAG_SECURE` on every activity, so Recents shows a blank card and
 * screenshots and recordings of TaoS are refused. On for everyone, no switch, no app PIN. After a
 * successful unlock it does not ask again within the broker's interval ([TaoAppLockStorage] keeps
 * the unlock time with the boot session, so a reboot asks).
 */
internal object TaoAppLock {
    private val policy = TaoAppLockPolicy()
    private val mutableLocked = MutableStateFlow(policy.locked)
    val locked: StateFlow<Boolean> = mutableLocked.asStateFlow()
    private val mutableEngagement = MutableStateFlow(policy.engagement)
    /** Bumped each time the lock engages: the lock view asks to unlock once for each. */
    val engagement: StateFlow<Int> = mutableEngagement.asStateFlow()
    private val mutableMinInterval = MutableStateFlow(policy.minIntervalMillis / 1_000)
    /** The interval after an unlock, in seconds, as the broker last named it: Settings says it. */
    val minIntervalSeconds: StateFlow<Long> = mutableMinInterval.asStateFlow()
    private val mutableAdminExempt = MutableStateFlow(false)
    /** Whether the server admin exempts this device from the lock, as the broker last said: Settings says it. */
    val adminExempt: StateFlow<Boolean> = mutableAdminExempt.asStateFlow()
    private val mutableNotExemptedBy = MutableStateFlow(emptySet<String>())
    /** The accounts whose servers do not exempt this device while another's does: Settings names one. */
    val notExemptedBy: StateFlow<Set<String>> = mutableNotExemptedBy.asStateFlow()
    private val mutableLockAnyway = MutableStateFlow(false)
    /** The owner's "Lock TaoS anyway" on an exempt device. */
    val lockAnyway: StateFlow<Boolean> = mutableLockAnyway.asStateFlow()

    /**
     * Demo, tests and screenshots: no lock and no `FLAG_SECURE`. Instrumented tests that start [MainActivity] set it.
     * A debug build's only: in a release nothing opens the lock or lets the screen be captured, not even a monkey
     * run over adb. TaoReleaseBuildTest holds every release build to it.
     */
    @Volatile var hermetic = false
        set(value) { field = value && BuildConfig.DEBUG }

    @Volatile private var appContext: Context? = null

    /** What waits for the unlock: a `taos://` link or a notification's chat, the latest one. */
    private var pending: (suspend (TaoAccountsHost) -> Unit)? = null

    fun start(application: Application) {
        if (runningInTestHarness()) hermetic = true
        appContext = application
        if (!hermetic) {
            // The cold start: open when this boot session's last unlock is within the interval.
            val storage = TaoAppLockStorage(application).also { it.split() }
            val now = SystemClock.elapsedRealtime()
            val lastUnlock = taoLastUnlock(storage.mark(), taoBootSession(application), now)
            // The last exemption the broker gave holds until it says otherwise (docs/protocol.md "App lock interval").
            mutableAdminExempt.value = storage.adminExempt()
            mutableLockAnyway.value = storage.lockAnyway()
            update {
                setMinIntervalSeconds(storage.interval())
                setExempt(taoAppLockExempt(storage.adminExempt(), storage.lockAnyway()), now)
                coldStart(lastUnlock, now)
            }
        }
        ProcessLifecycleOwner.get().lifecycle.addObserver(LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_STOP -> update { wentAway(SystemClock.elapsedRealtime()) }
                Lifecycle.Event.ON_START -> cameBack()
                else -> Unit
            }
        })
        ContextCompat.registerReceiver(application, object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                if (intent.action == Intent.ACTION_SCREEN_OFF) update { screenOff(SystemClock.elapsedRealtime()) }
            }
        }, IntentFilter(Intent.ACTION_SCREEN_OFF), ContextCompat.RECEIVER_NOT_EXPORTED)
        application.registerActivityLifecycleCallbacks(object : Application.ActivityLifecycleCallbacks {
            override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {
                if (!hermetic) activity.window.setFlags(WindowManager.LayoutParams.FLAG_SECURE, WindowManager.LayoutParams.FLAG_SECURE)
            }
            override fun onActivityStarted(activity: Activity) = Unit
            override fun onActivityResumed(activity: Activity) = Unit
            override fun onActivityPaused(activity: Activity) = Unit
            override fun onActivityStopped(activity: Activity) = Unit
            override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
            override fun onActivityDestroyed(activity: Activity) = Unit
        })
    }

    /** Called by the process's start and, before anything draws, by [MainActivity.onStart]: the second call finds nothing to do. */
    fun cameBack() = update { cameBack(SystemClock.elapsedRealtime()) }
    fun handOffStarted() = update { handOffStarted() }
    fun handOffEnded() = update { handOffEnded() }

    /** BiometricPrompt succeeded: open, and the interval starts — kept with the boot session for the next processes. */
    fun authenticated() {
        val now = SystemClock.elapsedRealtime()
        update { authenticated(now) }
        val context = appContext ?: return
        if (hermetic) return
        taoBootSession(context)?.let { boot -> TaoAppLockStorage(context).saveMark(TaoAppLockUnlockMark(boot, now)) }
    }

    /** No account here (a first run, or the account left): nothing to lock, and no unlock time kept for the next one. */
    fun noAccount() {
        // The admin's exemption was that account's device's: it goes with it (before the unlock below,
        // which an ending exemption would otherwise undo).
        if (mutableAdminExempt.value) { mutableAdminExempt.value = false; applyExempt() }
        update { unlock(); forgetUnlock() }
        appContext?.let { TaoAppLockStorage(it).run { clearMark(); forgetAccounts() } }
    }

    /** `app_lock` of `server-info` of the account in `slot`, read with the capabilities: kept, and used from the next lock decision on. */
    fun setMinIntervalSeconds(slot: String, seconds: Long) {
        if (hermetic) return
        appContext?.let { TaoAppLockStorage(it).saveInterval(slot, seconds) }
        apply()
    }

    /**
     * `app_lock_exempt` of this device's entry in `GET /v1/devices` of the account in `slot`, read with
     * `server-info`: kept, and in effect at once — an exemption opens TaoS, its end locks as a cold start would.
     */
    fun setAdminExempt(slot: String, exempt: Boolean) {
        if (hermetic) return
        appContext?.let { TaoAppLockStorage(it).saveAdminExempt(slot, exempt) }
        apply()
    }

    /**
     * The device's accounts are these now (docs/client.md "Several accounts", "One lock"). One just added is not
     * exempt before its server says so; when that ends the exemption it is the owner's own act on an open app.
     */
    fun accounts(slots: Set<String>) {
        if (hermetic || slots.isEmpty()) return
        appContext?.let { TaoAppLockStorage(it).keepAccounts(slots) }
        apply(ownersAct = true)
    }

    /** One lock for all accounts: the shortest interval, and an exemption only when every account's admin gives it. */
    private fun apply(ownersAct: Boolean = false) {
        val storage = TaoAppLockStorage(appContext ?: return)
        val together = taoLockOfAll(storage.ofAccounts())
        storage.save(together)
        update { setMinIntervalSeconds(together.intervalSeconds) }
        mutableAdminExempt.value = together.exempt
        mutableNotExemptedBy.value = together.notExemptedBy
        applyExempt(ownersAct)
    }

    /** Settings' "Lock TaoS anyway" on an exempt device: the owner's own lock, which only adds protection. */
    fun setLockAnyway(on: Boolean) {
        if (hermetic) return
        mutableLockAnyway.value = on
        appContext?.let { TaoAppLockStorage(it).saveLockAnyway(on) }
        applyExempt()
    }

    private fun applyExempt(ownersAct: Boolean = false) {
        val exempt = taoAppLockExempt(mutableAdminExempt.value, mutableLockAnyway.value)
        val now = SystemClock.elapsedRealtime()
        // Turning the lock on from Settings, or adding an account, is the owner's own act on an open app: it starts counting as an
        // unlock now, so the switch does not lock the screen it is on.
        if (!exempt && policy.exempt && !policy.locked && (ownersAct || mutableAdminExempt.value)) update { authenticated(now) }
        update { setExempt(exempt, now) }
    }

    /**
     * Reply or Mark as Read in a notification was tapped (docs/client.md "Acting on a notification"): whether the
     * lock is due, so that nothing is done for whoever holds the phone. The phone's own unlock is not TaoS's.
     */
    fun dueForAction(context: Context): Boolean {
        if (hermetic || !deviceSecure(context)) return false
        val onScreen = ProcessLifecycleOwner.get().lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
        return synchronized(this) { policy.dueForAction(SystemClock.elapsedRealtime(), onScreen) }
    }

    /** Whether TaoS locks on this device at all: not without a screen lock, nor where every account's admin exempts it. */
    fun locksHere(context: Context): Boolean = !hermetic && deviceSecure(context) && synchronized(this) { !policy.exempt }

    /** [TaoAppLockPolicy.openFor] of this device; no end where nothing locks. */
    fun openFor(context: Context, onScreen: Boolean): Long =
        if (!locksHere(context)) Long.MAX_VALUE else synchronized(this) { policy.openFor(SystemClock.elapsedRealtime(), onScreen) }

    /** Runs `action` now, or after the unlock when the lock view is up. */
    @Synchronized fun whenUnlocked(lockShown: Boolean, action: suspend (TaoAccountsHost) -> Unit): (suspend (TaoAccountsHost) -> Unit)? {
        if (!lockShown) return action
        pending = action
        return null
    }

    /** Runs `action` after the unlock, before what waits for it already: a share or a chat asked for meanwhile is not forgotten. */
    @Synchronized fun alsoWhenUnlocked(action: suspend (TaoAccountsHost) -> Unit) {
        val waiting = pending
        pending = if (waiting == null) action else { accounts -> action(accounts); waiting(accounts) }
    }

    @Synchronized fun takePending(): (suspend (TaoAccountsHost) -> Unit)? = pending.also { pending = null }

    @Synchronized private fun update(block: TaoAppLockPolicy.() -> Unit) {
        policy.block()
        mutableLocked.value = policy.locked
        mutableEngagement.value = policy.engagement
        mutableMinInterval.value = policy.minIntervalMillis / 1_000
    }

    /** A PIN, pattern or password is set: without one nothing can unlock TaoS, so it runs unlocked. */
    fun deviceSecure(context: Context): Boolean = context.getSystemService(KeyguardManager::class.java)?.isDeviceSecure == true

    /** A fingerprint or a face can unlock it, besides the screen lock. */
    fun hasBiometrics(context: Context): Boolean =
        BiometricManager.from(context).canAuthenticate(BIOMETRIC_WEAK) == BiometricManager.BIOMETRIC_SUCCESS

    private fun runningInTestHarness(): Boolean =
        (Build.VERSION.SDK_INT >= 29 && ActivityManager.isRunningInUserTestHarness()) || ActivityManager.isUserAMonkey()
}

/**
 * What the lock keeps across processes, in `SharedPreferences("tao_app_lock")`, which no backup takes
 * and a wipe clears: the last successful unlock — its boot session and `elapsedRealtime()` — sealed
 * under the store key ([TaoLocalStoreKey], Keystore-wrapped), and the broker's interval, the last one
 * read. An unlock time that does not open (a new store key, a wipe) is no unlock.
 */
internal class TaoAppLockStorage(context: Context) {
    private val context = context.applicationContext
    private val preferences = this.context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)

    fun mark(): TaoAppLockUnlockMark? {
        val sealed = preferences.getString(UNLOCK, null) ?: return null
        return runCatching {
            val plain = TaoAccountScope.primary(context).storeKey.sealer().open(PURPOSE, Base64.decode(sealed, Base64.NO_WRAP))
            TaoAppLockUnlockMark.fromJson(plain.toString(Charsets.UTF_8))
        }.getOrNull()
    }

    fun saveMark(mark: TaoAppLockUnlockMark) {
        runCatching {
            val sealed = TaoAccountScope.primary(context).storeKey.sealer().seal(PURPOSE, mark.toJson().toByteArray(Charsets.UTF_8))
            preferences.edit().putString(UNLOCK, Base64.encodeToString(sealed, Base64.NO_WRAP)).apply()
        }
    }

    fun clearMark() {
        if (preferences.contains(UNLOCK)) preferences.edit().remove(UNLOCK).apply()
    }

    /** The last interval the broker named; an hour before it has named one. */
    fun interval(): Long =
        if (preferences.contains(INTERVAL)) taoClampedLockInterval(preferences.getLong(INTERVAL, APP_LOCK_DEFAULT_MIN_INTERVAL_SECONDS))
        else APP_LOCK_DEFAULT_MIN_INTERVAL_SECONDS

    // One value for each account, and above them what they come to together, which is what a start reads
    // (and all that a build with one account knows).

    /** What the one account of a build before spaces left, as the primary account's. */
    fun split() {
        val old = preferences.contains(INTERVAL) || preferences.contains(ADMIN_EXEMPT)
        if (!old || preferences.all.keys.any { it.startsWith("$INTERVAL.") || it.startsWith("$ADMIN_EXEMPT.") }) return
        saveInterval(TaoAccountScope.PRIMARY, interval())
        saveAdminExempt(TaoAccountScope.PRIMARY, adminExempt())
    }

    fun saveInterval(slot: String, seconds: Long) {
        preferences.edit().putLong("$INTERVAL.$slot", taoClampedLockInterval(seconds)).apply()
    }

    fun saveAdminExempt(slot: String, exempt: Boolean) {
        preferences.edit().putBoolean("$ADMIN_EXEMPT.$slot", exempt).apply()
    }

    /** The accounts here are these: another's values go, and one not heard of yet is not exempt. */
    fun keepAccounts(slots: Set<String>) {
        val editor = preferences.edit()
        for (key in preferences.all.keys) for (name in listOf(INTERVAL, ADMIN_EXEMPT))
            if (key.startsWith("$name.") && key.removePrefix("$name.") !in slots) editor.remove(key)
        for (slot in slots) if (!preferences.contains("$ADMIN_EXEMPT.$slot")) editor.putBoolean("$ADMIN_EXEMPT.$slot", false)
        editor.apply()
    }

    fun forgetAccounts() {
        keepAccounts(emptySet())
        preferences.edit().remove(ADMIN_EXEMPT).apply()
    }

    fun ofAccounts(): Map<String, TaoAccountLock> {
        val all = preferences.all
        return all.keys.mapNotNull { key -> listOf(INTERVAL, ADMIN_EXEMPT).firstOrNull { key.startsWith("$it.") }?.let { key.removePrefix("$it.") } }.toSet()
            .associateWith { slot -> TaoAccountLock(all["$INTERVAL.$slot"] as? Long, all["$ADMIN_EXEMPT.$slot"] == true) }
    }

    fun save(together: TaoLockOfAll) {
        preferences.edit().putLong(INTERVAL, taoClampedLockInterval(together.intervalSeconds)).putBoolean(ADMIN_EXEMPT, together.exempt).apply()
    }

    /** The last `app_lock_exempt` the brokers gave this device (docs/protocol.md "App lock interval"); false before any. */
    fun adminExempt(): Boolean = preferences.getBoolean(ADMIN_EXEMPT, false)

    /** The owner's "Lock TaoS anyway" on an exempt device; off before any. */
    fun lockAnyway(): Boolean = preferences.getBoolean(LOCK_ANYWAY, false)

    fun saveLockAnyway(on: Boolean) {
        preferences.edit().putBoolean(LOCK_ANYWAY, on).apply()
    }

    companion object {
        const val PREFERENCES = "tao_app_lock"
        private const val UNLOCK = "unlock"
        private const val INTERVAL = "min_interval_seconds"
        private const val ADMIN_EXEMPT = "admin_exempt"
        private const val LOCK_ANYWAY = "lock_anyway"
        private const val PURPOSE = "app-lock/unlock"
    }
}

/** This boot session: `Settings.Global.BOOT_COUNT`. null when the system does not say — then no kept unlock counts. */
internal fun taoBootSession(context: Context): String? =
    runCatching { Settings.Global.getInt(context.contentResolver, Settings.Global.BOOT_COUNT) }.getOrNull()?.let { "count:$it" }

/** The interval as Settings says it: "1 hour", "30 minutes", in the app's language (at most two units). */
internal fun taoLockIntervalText(seconds: Long, locale: Locale): String {
    val units = listOf(86_400L to MeasureUnit.DAY, 3_600L to MeasureUnit.HOUR, 60L to MeasureUnit.MINUTE, 1L to MeasureUnit.SECOND)
    var rest = seconds
    val parts = mutableListOf<Measure>()
    for ((size, unit) in units) {
        val count = rest / size
        rest %= size
        if (count > 0 && parts.size < 2) parts += Measure(count, unit)
    }
    if (parts.isEmpty()) parts += Measure(0, MeasureUnit.SECOND)
    return MeasureFormat.getInstance(locale, MeasureFormat.FormatWidth.WIDE).formatMeasures(*parts.toTypedArray())
}

/**
 * What unlocks TaoS: a strong biometric or the screen lock from API 30, a weak biometric or the screen
 * lock on 28–29, where androidx.biometric cannot pair a strong one with the screen lock.
 */
internal fun taoLockAuthenticators(sdk: Int): Int = if (sdk >= 30) BIOMETRIC_STRONG or DEVICE_CREDENTIAL else BIOMETRIC_WEAK or DEVICE_CREDENTIAL

/** iOS's orange: the Settings row of a device without a passcode. */

/**
 * The lock view (docs/client-ui.md §4.22.2): the ensō, "TaoS is locked" and Unlock, over the whole
 * app — the app itself is not composed behind it, so no sheet or dialog shows through. It asks at
 * once when it appears in front, once per engagement; a cancelled prompt leaves it with its button.
 */
@Composable
internal fun TaoLockScreen(engagement: Int, onUnlock: () -> Unit) {
    val colors = TaoTheme.colors
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val unlock by rememberUpdatedState(onUnlock)
    LaunchedEffect(engagement) { lifecycle.withStateAtLeast(Lifecycle.State.RESUMED) { unlock() } }
    Column(Modifier.fillMaxSize().background(colors.paper).systemBarsPadding().padding(32.dp),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
        TaoEnso(96.dp, colors.accentText, 1f)
        Spacer(Modifier.height(20.dp))
        Text(stringResource(R.string.lock_title), fontSize = 22.sp, fontWeight = FontWeight.SemiBold, color = colors.incomingText,
            textAlign = TextAlign.Center, modifier = Modifier.semantics { heading() })
        Spacer(Modifier.height(32.dp))
        Button(onClick = onUnlock, shape = RoundedCornerShape(14.dp), colors = ButtonDefaults.buttonColors(containerColor = colors.accentFill, contentColor = colors.onAccent)) {
            Icon(Icons.Filled.Lock, contentDescription = null, modifier = Modifier.size(18.dp))
            Spacer(Modifier.size(8.dp))
            Text(stringResource(R.string.lock_unlock), fontSize = 16.sp)
        }
    }
}

/**
 * Settings › Privacy & Security's App Lock (docs/client-ui.md §4.22.2): a row, not a switch — on, with
 * what unlocks it, or why it cannot lock — and the footer that says when it locks, with the broker's
 * interval after an unlock.
 */
@Composable
internal fun TaoAppLockSetting(deviceSecure: Boolean, biometrics: Boolean) {
    val colors = TaoTheme.colors
    val interval by TaoAppLock.minIntervalSeconds.collectAsState()
    val adminExempt by TaoAppLock.adminExempt.collectAsState()
    val lockAnyway by TaoAppLock.lockAnyway.collectAsState()
    val locale = LocalConfiguration.current.locales[0] ?: Locale.getDefault()
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(stringResource(R.string.settings_app_lock), fontSize = 16.sp, color = colors.incomingText)
        // docs/client.md "App lock": a device the server admin exempts says so, and its owner may lock it anyway.
        if (deviceSecure && taoAppLockExempt(adminExempt, lockAnyway)) Text(stringResource(R.string.settings_app_lock_admin_off),
            fontSize = 15.sp, color = colors.incomingSecondary)
        else if (deviceSecure) Text(stringResource(R.string.settings_app_lock_on,
            stringResource(if (biometrics) R.string.lock_method_biometrics else R.string.lock_method_passcode)), fontSize = 15.sp, color = colors.incomingSecondary)
        else Text(stringResource(R.string.lock_no_passcode), fontSize = 15.sp, color = TaoTheme.colors.warning)
    }
    if (deviceSecure && adminExempt) {
        Row(Modifier.fillMaxWidth().toggleable(value = lockAnyway, role = Role.Switch, onValueChange = TaoAppLock::setLockAnyway),
            verticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(R.string.settings_app_lock_anyway), fontSize = 16.sp, color = colors.incomingText, modifier = Modifier.weight(1f))
            Switch(checked = lockAnyway, onCheckedChange = null, colors = SwitchDefaults.colors(checkedTrackColor = colors.accentFill))
        }
        Text(stringResource(R.string.settings_app_lock_admin_off_note), fontSize = 14.sp, color = colors.incomingSecondary)
    }
    // One lock for all accounts: one server's exemption does not open the others' chats (docs/client.md "Several accounts").
    val inTheWay by TaoAppLock.notExemptedBy.collectAsState()
    val accounts = LocalTaoAccounts.current?.state?.collectAsState()?.value?.accounts.orEmpty()
    if (deviceSecure && !adminExempt) accounts.firstOrNull { it.slot in inTheWay }?.let {
        Text(stringResource(R.string.lock_not_exempt_by, TaoServerAddress.displayHost(it.serverUrl)), fontSize = 14.sp, color = colors.incomingSecondary)
    }
    val footer = if (interval > 0) stringResource(R.string.settings_app_lock_footer_interval, taoLockIntervalText(interval, locale))
        else stringResource(R.string.settings_app_lock_footer)
    Text(footer, fontSize = 14.sp, color = colors.incomingSecondary)
}
