package team.oranges.tao

import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_STRONG
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_WEAK
import androidx.biometric.BiometricManager.Authenticators.DEVICE_CREDENTIAL
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * docs/client.md "App lock (iOS and Android)", the Signal-style rule: a cold start locks, 59 s away
 * does not, 61 s does, and nothing on screen ever does; a hand-off TaoS waits for is not away. After a
 * successful unlock nothing asks within the broker's interval — not a return, not a cold start — and
 * past it the rule above applies; a reboot always asks.
 */
class TaoAppLockPolicyTest {
    private val second = 1_000L

    private fun unlockedPolicy() = TaoAppLockPolicy().apply { unlock() }

    @Test fun theGraceIsOneMinute() {
        assertEquals(60L, APP_LOCK_GRACE_SECONDS)
    }

    @Test fun aColdStartLocks() {
        val policy = TaoAppLockPolicy()
        assertTrue(policy.locked)
        assertEquals(1, policy.engagement)
        policy.unlock()
        assertFalse(policy.locked)
    }

    @Test fun fiftyNineSecondsAwayDoesNotLock() {
        val policy = unlockedPolicy()
        policy.wentAway(1_000 * second)
        policy.cameBack(1_059 * second)
        assertFalse(policy.locked)
        assertEquals(1, policy.engagement)
    }

    @Test fun exactlyAMinuteAwayDoesNotLock() {
        val policy = unlockedPolicy()
        policy.wentAway(5 * second)
        policy.cameBack(65 * second)
        assertFalse(policy.locked)
    }

    @Test fun sixtyOneSecondsAwayLocks() {
        val policy = unlockedPolicy()
        policy.wentAway(5 * second)
        policy.cameBack(66 * second)
        assertTrue(policy.locked)
        assertEquals(2, policy.engagement)
    }

    @Test fun idleOnScreenNeverLocks() {
        val policy = unlockedPolicy()
        // In front for an hour without a touch: no event, no lock; coming back without having gone is nothing.
        policy.cameBack(3_600 * second)
        assertFalse(policy.locked)
        // Short trips away add nothing up.
        repeat(10) { trip -> policy.wentAway(trip * 100 * second); policy.cameBack(trip * 100 * second + 50 * second) }
        assertFalse(policy.locked)
    }

    @Test fun aQuickSwitchAfterALongOneStillCountsFromTheFirstStop() {
        val policy = unlockedPolicy()
        policy.wentAway(0)
        policy.screenOff(30 * second) // away already: the earlier moment stands
        policy.cameBack(70 * second)
        assertTrue(policy.locked)
    }

    @Test fun aHandOffIsNotAway() {
        val policy = unlockedPolicy()
        policy.handOffStarted()
        policy.wentAway(0)
        policy.cameBack(300 * second)
        policy.handOffEnded()
        assertFalse(policy.locked)
        // Once it is back, leaving is away again.
        policy.wentAway(400 * second)
        policy.cameBack(500 * second)
        assertTrue(policy.locked)
    }

    @Test fun thePhoneLockingDuringAHandOffIsAway() {
        val policy = unlockedPolicy()
        policy.handOffStarted()
        policy.wentAway(0)
        policy.screenOff(10 * second)
        policy.cameBack(200 * second)
        policy.handOffEnded()
        assertTrue(policy.locked)
    }

    @Test fun aLockedAppAwayAgainAsksAgain() {
        val policy = TaoAppLockPolicy()
        policy.wentAway(0)
        policy.cameBack(30 * second)
        assertEquals(1, policy.engagement) // the prompt it cancelled is not asked again after a quick switch
        policy.wentAway(40 * second)
        policy.cameBack(200 * second)
        assertTrue(policy.locked)
        assertEquals(2, policy.engagement)
    }

    @Test fun anUnmatchedHandOffEndChangesNothing() {
        val policy = unlockedPolicy()
        policy.handOffEnded()
        policy.wentAway(0)
        policy.cameBack(61 * second)
        assertTrue(policy.locked)
    }

    @Test fun theLockViewNeedsAnAccountAPasscodeAndARealLaunch() {
        assertTrue(taoLockShown(locked = true, hasAccount = true, deviceSecure = true, hermetic = false))
        assertFalse(taoLockShown(locked = false, hasAccount = true, deviceSecure = true, hermetic = false))
        assertFalse(taoLockShown(locked = true, hasAccount = false, deviceSecure = true, hermetic = false))
        assertFalse(taoLockShown(locked = true, hasAccount = true, deviceSecure = false, hermetic = false))
        assertFalse(taoLockShown(locked = true, hasAccount = true, deviceSecure = true, hermetic = true))
    }

    // The interval after an unlock (docs/client.md "App lock", `app_lock` of server-info).

    private fun authenticatedAt(moment: Long, intervalSeconds: Long = 3_600) =
        TaoAppLockPolicy(minIntervalSeconds = intervalSeconds).apply { authenticated(moment) }

    @Test fun theIntervalIsAnHourByDefaultAndABrokerOnlyShortensIt() {
        assertEquals(3_600L, APP_LOCK_DEFAULT_MIN_INTERVAL_SECONDS)
        assertEquals(3_600_000L, TaoAppLockPolicy().minIntervalMillis)
        assertEquals(0L, taoClampedLockInterval(-5))
        assertEquals(3_600L, taoClampedLockInterval(10_000_000))
        // A broker's day is the client's hour.
        assertEquals(3_600L, taoClampedLockInterval(86_400))
        assertEquals(3_600_000L, TaoAppLockPolicy(minIntervalSeconds = 86_400).minIntervalMillis)
        assertEquals(3_600L, taoAppLockInterval(org.json.JSONObject().put("app_lock", org.json.JSONObject().put("min_interval_seconds", 86_400))))
        assertEquals(900L, taoClampedLockInterval(900))
    }

    @Test fun withinTheIntervalAReturnDoesNotAsk() {
        val policy = authenticatedAt(1_000 * second)
        policy.wentAway(1_010 * second)
        policy.cameBack(4_010 * second)
        assertFalse(policy.locked)
        assertEquals(1, policy.engagement)
    }

    @Test fun pastTheIntervalTheMinuteRuleApplies() {
        val policy = authenticatedAt(1_000 * second)
        policy.wentAway(4_700 * second)
        policy.cameBack(4_759 * second)
        assertFalse("a quick switch past the interval", policy.locked)
        policy.wentAway(4_800 * second)
        policy.cameBack(4_861 * second)
        assertTrue("61 s away past the interval", policy.locked)
        assertEquals(2, policy.engagement)
    }

    @Test fun awayAcrossTheEndOfTheIntervalAsks() {
        val policy = authenticatedAt(0)
        policy.wentAway(3_500 * second)
        policy.cameBack(3_700 * second)
        assertTrue(policy.locked)
    }

    @Test fun theIntervalCountsFromTheUnlock() {
        val policy = authenticatedAt(0)
        policy.wentAway(3_000 * second)
        policy.cameBack(3_500 * second)
        assertFalse(policy.locked)
        policy.wentAway(3_590 * second)
        policy.cameBack(3_700 * second)
        assertTrue(policy.locked)
    }

    @Test fun aColdStartWithinTheIntervalDoesNotAsk() {
        val mark = TaoAppLockUnlockMark("count:7", 1_000 * second)
        val within = TaoAppLockPolicy().apply { coldStart(taoLastUnlock(mark, "count:7", 2_000 * second), 2_000 * second) }
        assertFalse(within.locked)
        val past = TaoAppLockPolicy().apply { coldStart(taoLastUnlock(mark, "count:7", 4_600 * second), 4_600 * second) }
        assertTrue(past.locked)
        // Exactly an hour later the interval is over.
        assertFalse(TaoAppLockPolicy().apply { coldStart(1_000 * second, 4_600 * second - 1) }.locked)
        assertTrue(TaoAppLockPolicy().apply { coldStart(1_000 * second, 4_600 * second) }.locked)
    }

    /** A process started in the background within the interval and opened long after: past it, that is a return that asks. */
    @Test fun aColdStartWithinTheIntervalIsAwayUntilAnActivityStarts() {
        val opened = TaoAppLockPolicy().apply { coldStart(1_000 * second, 1_500 * second) }
        opened.cameBack(1_501 * second)
        assertFalse(opened.locked)
        val pushed = TaoAppLockPolicy().apply { coldStart(1_000 * second, 1_500 * second) }
        pushed.cameBack(5_000 * second)
        assertTrue(pushed.locked)
        assertEquals(2, pushed.engagement)
    }

    @Test fun aRebootAsks() {
        val mark = TaoAppLockUnlockMark("count:7", 1_000 * second)
        assertEquals(null, taoLastUnlock(mark, "count:8", 1_200 * second))
        assertEquals(null, taoLastUnlock(mark, "count:7", 900 * second))
        assertEquals(null, taoLastUnlock(mark, null, 1_200 * second))
        assertEquals(null, taoLastUnlock(null, "count:7", 1_200 * second))
        assertEquals(1_000 * second, taoLastUnlock(mark, "count:7", 1_200 * second))
        assertTrue(TaoAppLockPolicy().apply { coldStart(taoLastUnlock(mark, "count:8", 1_200 * second), 1_200 * second) }.locked)
    }

    @Test fun anUnlockFromTheFutureDoesNotCount() {
        val policy = TaoAppLockPolicy().apply { coldStart(5_000 * second, 100 * second) }
        assertTrue(policy.locked)
        assertFalse(policy.withinInterval(100 * second))
    }

    @Test fun aZeroIntervalAsksEveryTime() {
        val policy = authenticatedAt(1_000 * second, intervalSeconds = 0)
        policy.wentAway(1_010 * second)
        policy.cameBack(1_071 * second)
        assertTrue(policy.locked)
        assertTrue(TaoAppLockPolicy(minIntervalSeconds = 0).apply { coldStart(1_000 * second, 1_001 * second) }.locked)
    }

    @Test fun aNewIntervalTakesEffectAtTheNextDecision() {
        val policy = authenticatedAt(0)
        policy.setMinIntervalSeconds(600)
        policy.wentAway(700 * second)
        policy.cameBack(800 * second)
        assertTrue(policy.locked)
        policy.authenticated(800 * second)
        policy.setMinIntervalSeconds(3_600)
        policy.wentAway(900 * second)
        policy.cameBack(4_000 * second)
        assertFalse(policy.locked)
        // A broker asking for longer than the client's own hour gets the hour.
        policy.setMinIntervalSeconds(7_200)
        policy.wentAway(4_100 * second)
        policy.cameBack(4_500 * second)
        assertTrue(policy.locked)
    }

    @Test fun onlyTheDevicesAuthenticationStartsTheInterval() {
        val policy = TaoAppLockPolicy()
        policy.unlock()
        assertEquals(null, policy.lastUnlockAt)
        policy.authenticated(10 * second)
        assertEquals(10 * second, policy.lastUnlockAt)
        policy.forgetUnlock()
        policy.wentAway(20 * second)
        policy.cameBack(100 * second)
        assertTrue(policy.locked)
    }

    @Test fun theUnlockMarkRoundTrips() {
        val mark = TaoAppLockUnlockMark("count:7", 123_456)
        assertEquals(mark, TaoAppLockUnlockMark.fromJson(mark.toJson()))
        assertEquals(null, TaoAppLockUnlockMark.fromJson("{}"))
        assertEquals(null, TaoAppLockUnlockMark.fromJson("not json"))
    }

    @Test fun theIntervalComesFromServerInfo() {
        assertEquals(3_600L, taoAppLockInterval(JSONObject().put("app_lock", JSONObject().put("min_interval_seconds", 3_600))))
        assertEquals(0L, taoAppLockInterval(JSONObject().put("app_lock", JSONObject().put("min_interval_seconds", 0))))
        assertEquals(3_600L, taoAppLockInterval(JSONObject().put("app_lock", JSONObject().put("min_interval_seconds", 999_999))))
        assertEquals(null, taoAppLockInterval(JSONObject()))
        assertEquals(null, taoAppLockInterval(JSONObject().put("app_lock", JSONObject())))
        assertEquals(null, taoAppLockInterval(JSONObject().put("app_lock", JSONObject().put("min_interval_seconds", "soon"))))
    }

    // MARK: Devices the server admin exempts (docs/protocol.md "App lock interval", schema 40)

    @Test fun anExemptDeviceNeverLocks() {
        val policy = TaoAppLockPolicy()
        policy.setExempt(true, 0)
        assertFalse(policy.locked)
        policy.coldStart(null, 10 * second)
        assertFalse(policy.locked)
        policy.wentAway(20 * second)
        policy.cameBack(20_000 * second)
        assertFalse(policy.locked)
        policy.screenOff(30_000 * second)
        policy.cameBack(90_000 * second)
        assertFalse(policy.locked)
    }

    @Test fun becomingExemptUnlocksAtOnce() {
        val policy = TaoAppLockPolicy()
        assertTrue(policy.locked)
        policy.setExempt(true, 5 * second)
        assertFalse(policy.locked)
    }

    @Test fun leavingTheExemptionLocksAsAColdStartWould() {
        val policy = TaoAppLockPolicy()
        policy.setExempt(true, 0)
        val engagement = policy.engagement
        policy.setExempt(false, 100 * second)
        assertTrue(policy.locked)
        assertEquals(engagement + 1, policy.engagement)
        // Unless the last unlock is within the interval.
        val recent = TaoAppLockPolicy()
        recent.authenticated(10 * second)
        recent.setExempt(true, 20 * second)
        recent.setExempt(false, 30 * second)
        assertFalse(recent.locked)
        // Saying the same again changes nothing.
        recent.setExempt(false, 40 * second)
        assertFalse(recent.locked)
    }

    @Test fun lockingAnywayOutranksTheAdmin() {
        assertTrue(taoAppLockExempt(adminExempt = true, lockAnyway = false))
        assertFalse(taoAppLockExempt(adminExempt = true, lockAnyway = true))
        assertFalse(taoAppLockExempt(adminExempt = false, lockAnyway = false))
        assertFalse(taoAppLockExempt(adminExempt = false, lockAnyway = true))
    }

    @Test fun theOwnFlagComesFromTheDeviceList() {
        fun list(vararg devices: JSONObject) = JSONObject().put("devices", org.json.JSONArray(devices.toList()))
        fun device(id: String, self: Boolean, exempt: Boolean?) = JSONObject().put("device_id", id).put("this_device", self)
            .also { if (exempt != null) it.put("app_lock_exempt", exempt) }
        assertEquals(true, taoOwnAppLockExempt(list(device("mac", false, false), device("phone", true, true))))
        assertEquals(false, taoOwnAppLockExempt(list(device("mac", false, true), device("phone", true, false))))
        // A broker from before the field: not exempt.
        assertEquals(false, taoOwnAppLockExempt(list(device("phone", true, null))))
        // No entry for this device: nothing known.
        assertEquals(null, taoOwnAppLockExempt(list(device("mac", false, true))))
        assertEquals(null, taoOwnAppLockExempt(JSONObject()))
    }

    @Test fun strongBiometricsFromApi30WeakBefore() {
        assertEquals(BIOMETRIC_STRONG or DEVICE_CREDENTIAL, taoLockAuthenticators(30))
        assertEquals(BIOMETRIC_STRONG or DEVICE_CREDENTIAL, taoLockAuthenticators(35))
        assertEquals(BIOMETRIC_WEAK or DEVICE_CREDENTIAL, taoLockAuthenticators(29))
        assertEquals(BIOMETRIC_WEAK or DEVICE_CREDENTIAL, taoLockAuthenticators(28))
    }
}
