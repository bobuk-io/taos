package team.oranges.tao

import org.json.JSONObject

/** docs/client.md "App lock (iOS and Android)": more than this away locks TaoS. The one number of the rule. */
internal const val APP_LOCK_GRACE_SECONDS = 60L

/** The interval after an unlock before the broker has ever named one (docs/protocol.md "App lock interval"): an hour. */
internal const val APP_LOCK_DEFAULT_MIN_INTERVAL_SECONDS = 3_600L

/**
 * 0…the client's own default: a broker may only shorten the interval, never stretch it (the
 * `server-info` that names it is not signed). A longer one counts as the default.
 */
internal fun taoClampedLockInterval(seconds: Long): Long = seconds.coerceIn(0L, APP_LOCK_DEFAULT_MIN_INTERVAL_SECONDS)

/**
 * When TaoS on a phone locks (docs/client.md "App lock (iOS and Android)"), as Signal's screen lock
 * does: at every cold start, and when it comes back after more than [APP_LOCK_GRACE_SECONDS] away —
 * but not within the broker's interval after a successful unlock, whether it went away or started
 * again meanwhile. Away starts when the app's last activity stops or the screen turns off; a hand-off
 * TaoS starts and waits for (the camera, a photo or file picker) is not away, unless the phone locks
 * meanwhile. There is no idle timer while TaoS is on screen. Times are `SystemClock.elapsedRealtime()`,
 * which runs while the device sleeps and starts at boot; the wall clock does not move it. Pure:
 * [TaoAppLock] feeds it the process's events.
 */
internal class TaoAppLockPolicy(
    private val graceMillis: Long = APP_LOCK_GRACE_SECONDS * 1_000,
    minIntervalSeconds: Long = APP_LOCK_DEFAULT_MIN_INTERVAL_SECONDS,
) {
    /** After a successful unlock nothing asks until this much has passed; 0 asks every time the rules say. */
    var minIntervalMillis = taoClampedLockInterval(minIntervalSeconds) * 1_000
        private set

    /** The last successful unlock of this boot session; null when there was none (or it was before a reboot). */
    var lastUnlockAt: Long? = null
        private set

    /** A cold start locks. */
    var locked = true
        private set

    /** Counts the times the lock engaged, the cold start being the first: the lock view asks to unlock once per engagement. */
    var engagement = 1
        private set

    /**
     * The server admin exempts this device and its owner did not turn the lock on anyway
     * ([taoAppLockExempt]; docs/protocol.md "App lock interval"): nothing engages the lock.
     */
    var exempt = false
        private set

    private var awaySince: Long? = null
    private var handOffs = 0

    /** Whether the last unlock was less than the interval ago: then nothing asks. */
    fun withinInterval(now: Long): Boolean {
        val unlockedAt = lastUnlockAt ?: return false
        return now >= unlockedAt && now - unlockedAt < minIntervalMillis
    }

    /**
     * Whether an action on a notification meets a lock that is due (docs/client.md "Acting on a notification"):
     * as a cold start would ask, unless TaoS is on screen and open.
     */
    fun dueForAction(now: Long, onScreen: Boolean): Boolean = !exempt && !withinInterval(now) && !(onScreen && !locked)

    /**
     * For how long from now what the lock hides may still be seen outside TaoS (docs/client.md "Chats in the share
     * sheet"): 0 once the lock is due, [Long.MAX_VALUE] while nothing says when it will be.
     */
    fun openFor(now: Long, onScreen: Boolean): Long = when {
        !dueForAction(now, onScreen) && (exempt || onScreen && !locked) -> Long.MAX_VALUE
        !withinInterval(now) -> 0L
        else -> checkNotNull(lastUnlockAt) + minIntervalMillis - now
    }

    /**
     * The process started: an unlock of this boot session ([taoLastUnlock]) within the interval opens
     * it, anything else locks. Until an activity is in front it is away, so a process a push started
     * in the background and opened much later is measured like any return.
     */
    fun coldStart(lastUnlockAt: Long?, now: Long) {
        this.lastUnlockAt = lastUnlockAt
        locked = !exempt && !withinInterval(now)
        awaySince = now
    }

    /** The app's last activity stopped (`ProcessLifecycleOwner` `ON_STOP`). */
    fun wentAway(now: Long) {
        if (handOffs == 0) markAway(now)
    }

    /** The screen turned off: the phone is locking, hand-off or not. */
    fun screenOff(now: Long) = markAway(now)

    /** In front again: away for more than the grace locks it — again, if it was still locked — unless within the interval. */
    fun cameBack(now: Long) {
        val since = awaySince ?: return
        awaySince = null
        if (!exempt && now - since > graceMillis && !withinInterval(now)) {
            locked = true
            engagement += 1
        }
    }

    /** An activity launched for a result: TaoS waits for it to come back. */
    fun handOffStarted() {
        handOffs += 1
    }

    fun handOffEnded() {
        if (handOffs > 0) handOffs -= 1
    }

    /** No account here, so nothing to lock: open, and no unlock time is kept for the next one. */
    fun unlock() {
        locked = false
    }

    /** The device's authentication succeeded: open, and the interval starts now. */
    fun authenticated(now: Long) {
        locked = false
        lastUnlockAt = now
    }

    /** The account left: its unlock time goes with it. */
    fun forgetUnlock() {
        lastUnlockAt = null
    }

    /** The broker's interval (`app_lock` of `server-info`): it counts from the next lock decision on. */
    fun setMinIntervalSeconds(seconds: Long) {
        minIntervalMillis = taoClampedLockInterval(seconds) * 1_000
    }

    /**
     * The exemption began or ended. Beginning opens at once; ending locks as a cold start would (unless the
     * last unlock is within the interval), so a phone the admin locks again does not stay open.
     */
    fun setExempt(value: Boolean, now: Long) {
        if (exempt == value) return
        exempt = value
        if (value) {
            locked = false
        } else if (!locked && !withinInterval(now)) {
            locked = true
            engagement += 1
        }
    }

    private fun markAway(now: Long) {
        if (awaySince == null) awaySince = now
    }
}

/** What one account's server says of the lock: its interval, null until heard, and whether its admin exempts this device. */
internal data class TaoAccountLock(val intervalSeconds: Long?, val exempt: Boolean)

/** The one lock of a device with these accounts; [notExemptedBy]: the accounts in the way of an exemption another one gives. */
internal data class TaoLockOfAll(val intervalSeconds: Long, val exempt: Boolean, val notExemptedBy: Set<String>)

/**
 * docs/client.md "Several accounts", "One lock": the shortest interval, and exempt only when every account's
 * admin says so — the admin of one server must not open another server's chats.
 */
internal fun taoLockOfAll(accounts: Map<String, TaoAccountLock>): TaoLockOfAll {
    val not = accounts.filterValues { !it.exempt }.keys
    return TaoLockOfAll(accounts.values.minOfOrNull { it.intervalSeconds ?: APP_LOCK_DEFAULT_MIN_INTERVAL_SECONDS } ?: APP_LOCK_DEFAULT_MIN_INTERVAL_SECONDS,
        exempt = accounts.isNotEmpty() && not.isEmpty(), notExemptedBy = if (not.size == accounts.size) emptySet() else not)
}

/** The last successful unlock as the device keeps it: the boot session and `elapsedRealtime()`. */
internal data class TaoAppLockUnlockMark(val boot: String, val at: Long) {
    fun toJson(): String = JSONObject().put("boot", boot).put("at", at).toString()

    companion object {
        fun fromJson(text: String): TaoAppLockUnlockMark? = runCatching {
            val json = JSONObject(text)
            TaoAppLockUnlockMark(json.getString("boot"), json.getLong("at"))
        }.getOrNull()
    }
}

/** The kept unlock time, if it counts: only from this boot session (a reboot asks), never from the clock's future. */
internal fun taoLastUnlock(mark: TaoAppLockUnlockMark?, boot: String?, now: Long): Long? =
    mark?.takeIf { boot != null && boot.isNotEmpty() && it.boot == boot && it.at in 0..now }?.at

/** `app_lock.min_interval_seconds` of `GET /v1/server-info`; null from a broker that does not say (an older one). */
internal fun taoAppLockInterval(serverInfo: JSONObject): Long? {
    val value = serverInfo.optJSONObject("app_lock")?.opt("min_interval_seconds") as? Number ?: return null
    return taoClampedLockInterval(value.toLong())
}

/** The broker lets the server admin exempt devices from the lock (docs/protocol.md "App lock interval"). */
internal const val TAO_APP_LOCK_EXEMPT = "app-lock-exempt"

/** The system messages that say the admin changed a device's exemption: this device reads its own again. */
internal val TAO_APP_LOCK_MESSAGE_CODES = setOf("device.app_lock_off", "device.app_lock_on")

/**
 * Whether this device does not lock (docs/client.md "App lock"): the server admin exempts it, and its
 * owner did not turn "Lock TaoS anyway" on — a local choice that only adds protection.
 */
internal fun taoAppLockExempt(adminExempt: Boolean, lockAnyway: Boolean): Boolean = adminExempt && !lockAnyway

/**
 * `app_lock_exempt` of this device's own entry (`this_device`) in `GET /v1/devices`; false from a broker
 * without the field, null when the list has no entry for this device.
 */
internal fun taoOwnAppLockExempt(devices: JSONObject): Boolean? {
    val list = devices.optJSONArray("devices") ?: return null
    for (index in 0 until list.length()) {
        val device = list.optJSONObject(index) ?: continue
        if (device.optBoolean("this_device", false)) return device.optBoolean("app_lock_exempt", false)
    }
    return null
}

/**
 * Whether the lock view stands in for the app: locked, with an account here (a first run has nothing
 * to hide), on a device that can authenticate its owner (one without a passcode runs unlocked), and
 * not a hermetic launch.
 */
internal fun taoLockShown(locked: Boolean, hasAccount: Boolean, deviceSecure: Boolean, hermetic: Boolean): Boolean =
    locked && hasAccount && deviceSecure && !hermetic
