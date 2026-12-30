//
//  TaoAppLockPolicyTests.swift
//  TaoSTests
//
//  docs/client.md "App lock (iOS and Android)", the rule as Signal's screen lock has it: a cold start
//  locks; more than a minute away locks on return, a quick switch does not; there is no idle timer
//  on screen; a device without an account or without a passcode, or a hermetic launch, never locks.
//  After a successful unlock nothing asks within the broker's interval — not a return, not a cold
//  start — and past it the rule above applies; a reboot always asks. The policy is the iPhone's
//  (`TaoIOSAppLock` feeds it); the Mac has no app lock and tests it here. The string catalogs carry
//  every key in Russian and Ukrainian.
//

import Foundation
import Testing
@testable import TaoS

struct TaoAppLockPolicyTests {
    private func unlocked() -> TaoAppLockPolicy {
        var policy = TaoAppLockPolicy(isAvailable: true, hasAccount: true)
        policy.unlock()
        return policy
    }

    @Test func aColdStartLocks() {
        #expect(TaoAppLockPolicy(isAvailable: true, hasAccount: true).isLocked)
        #expect(TaoAppLockPolicy.appLockGraceSeconds == 60)
    }

    @Test func fiftyNineSecondsAwayDoesNotLock() {
        var policy = unlocked()
        policy.didEnterBackground(at: 1_000)
        policy.willEnterForeground(at: 1_059)
        #expect(!policy.isLocked)
    }

    @Test func sixtyOneSecondsAwayLocks() {
        var policy = unlocked()
        policy.didEnterBackground(at: 1_000)
        policy.willEnterForeground(at: 1_061)
        #expect(policy.isLocked)
    }

    /// "More than 60 seconds": the minute itself does not lock.
    @Test func exactlyAMinuteAwayDoesNotLock() {
        var policy = unlocked()
        policy.didEnterBackground(at: 1_000)
        policy.willEnterForeground(at: 1_060)
        #expect(!policy.isLocked)
    }

    /// No idle timer: an hour on screen without a touch, Control Center pulled down (`.inactive`),
    /// none of it locks — only a return from the background is measured.
    @Test func idleOnScreenDoesNotLock() {
        var policy = unlocked()
        policy.willEnterForeground(at: 3_600)
        #expect(!policy.isLocked)
        #expect(policy.awaySince == nil)
    }

    /// Away is counted from the first time the app went to the background, and each return starts
    /// over: two short trips do not add up.
    @Test func eachReturnStartsTheMinuteOver() {
        var policy = unlocked()
        policy.didEnterBackground(at: 0)
        policy.willEnterForeground(at: 40)
        policy.didEnterBackground(at: 50)
        policy.willEnterForeground(at: 90)
        #expect(!policy.isLocked)
        policy.didEnterBackground(at: 100)
        policy.didEnterBackground(at: 150)
        policy.willEnterForeground(at: 161)
        #expect(policy.isLocked)
    }

    @Test func aDeviceWithoutAPasscodeNeverLocks() {
        var policy = TaoAppLockPolicy(isAvailable: false, hasAccount: true)
        #expect(!policy.isLocked)
        policy.didEnterBackground(at: 0)
        policy.willEnterForeground(at: 10_000)
        #expect(!policy.isLocked)
    }

    /// A passcode removed while the app is locked: it cannot lock any more and opens.
    @Test func losingThePasscodeUnlocks() {
        var policy = TaoAppLockPolicy(isAvailable: true, hasAccount: true)
        policy.setAvailable(false)
        #expect(!policy.isLocked)
        policy.setAvailable(true)
        policy.didEnterBackground(at: 0)
        policy.willEnterForeground(at: 61)
        #expect(policy.isLocked)
    }

    /// No account, no lock: a first run (or a start after a wipe or a deleted account) shows its
    /// welcome pages unlocked, however long it was away.
    @Test func aColdStartWithoutAnAccountDoesNotLock() {
        var policy = TaoAppLockPolicy(isAvailable: true, hasAccount: false)
        #expect(!policy.isLocked)
        policy.didEnterBackground(at: 0)
        policy.willEnterForeground(at: 3_600)
        #expect(!policy.isLocked)
    }

    /// The account made or brought here starts unlocked; from then on the rule applies.
    @Test func aNewAccountStartsUnlockedThenTheRuleApplies() {
        var policy = TaoAppLockPolicy(isAvailable: true, hasAccount: false)
        policy.setHasAccount(true)
        #expect(!policy.isLocked)
        policy.didEnterBackground(at: 0)
        policy.willEnterForeground(at: 61)
        #expect(policy.isLocked)
    }

    /// An account that leaves (deleted, wiped) takes the lock with it.
    @Test func anAccountLeavingUnlocks() {
        var policy = TaoAppLockPolicy(isAvailable: true, hasAccount: true)
        #expect(policy.isLocked)
        policy.setHasAccount(false)
        #expect(!policy.isLocked)
    }

    /// The clock keeps counting while the device sleeps and only goes forward.
    @Test func theClockIsMonotonic() {
        let first = TaoAppLockPolicy.now()
        let second = TaoAppLockPolicy.now()
        #expect(first > 0)
        #expect(second >= first)
    }

    // MARK: The interval after an unlock (docs/client.md "App lock", `app_lock` of server-info)

    private func authenticated(at moment: TimeInterval, interval: TimeInterval = 3_600) -> TaoAppLockPolicy {
        var policy = TaoAppLockPolicy(isAvailable: true, hasAccount: true, minInterval: interval)
        policy.didAuthenticate(at: moment)
        return policy
    }

    /// An hour until the broker has said otherwise; the broker can only shorten it: a day from `server-info` is still an hour. Never below 0.
    @Test func theIntervalIsAnHourByDefaultAndTheBrokerCanOnlyShortenIt() {
        #expect(TaoAppLockPolicy.defaultMinIntervalSeconds == 3_600)
        #expect(TaoAppLockPolicy.maxMinIntervalSeconds == 3_600)
        #expect(TaoAppLockPolicy(isAvailable: true, hasAccount: true).minInterval == 3_600)
        #expect(TaoAppLockPolicy.clampedInterval(-5) == 0)
        #expect(TaoAppLockPolicy.clampedInterval(86_400) == 3_600)
        #expect(TaoAppLockPolicy.clampedInterval(10_000_000) == 3_600)
        #expect(TaoAppLockPolicy.clampedInterval(.nan) == 3_600)
        #expect(TaoAppLockPolicy.clampedInterval(.infinity) == 3_600)
        #expect(TaoAppLockPolicy.clampedInterval(900) == 900)
        #expect(TaoAppLockPolicy(isAvailable: true, hasAccount: true, minInterval: 86_400).minInterval == 3_600)
        var policy = TaoAppLockPolicy(isAvailable: true, hasAccount: true)
        policy.setMinInterval(86_400)
        #expect(policy.minInterval == 3_600)
    }

    /// A broker's day does not stretch a cold start's interval: an unlock 2 hours ago asks again.
    @Test func aBrokersDayDoesNotKeepAColdStartOpen() {
        #expect(TaoAppLockPolicy(isAvailable: true, hasAccount: true, minInterval: 86_400,
                                 lastUnlockAt: 1_000, now: 1_000 + 7_200).isLocked)
        #expect(!TaoAppLockPolicy(isAvailable: true, hasAccount: true, minInterval: 86_400,
                                  lastUnlockAt: 1_000, now: 1_000 + 3_000).isLocked)
    }

    /// Within the interval a return asks nothing, however long it was away.
    @Test func withinTheIntervalAReturnDoesNotAsk() {
        var policy = authenticated(at: 1_000)
        policy.didEnterBackground(at: 1_010)
        policy.willEnterForeground(at: 1_010 + 3_000)
        #expect(!policy.isLocked)
    }

    /// Past the interval, the old rule: more than a minute away asks, a quick switch does not.
    @Test func pastTheIntervalTheMinuteRuleApplies() {
        var policy = authenticated(at: 1_000)
        policy.didEnterBackground(at: 4_700)
        policy.willEnterForeground(at: 4_759)
        #expect(!policy.isLocked, "a quick switch past the interval")
        policy.didEnterBackground(at: 4_800)
        policy.willEnterForeground(at: 4_861)
        #expect(policy.isLocked, "61 s away past the interval")
    }

    /// Away that began inside the interval and ends past it is measured as any other.
    @Test func awayAcrossTheEndOfTheIntervalAsks() {
        var policy = authenticated(at: 0)
        policy.didEnterBackground(at: 3_500)
        policy.willEnterForeground(at: 3_700)
        #expect(policy.isLocked)
    }

    /// The interval counts from the unlock, not from the last return: being in front does not
    /// stretch it.
    @Test func theIntervalCountsFromTheUnlock() {
        var policy = authenticated(at: 0)
        policy.didEnterBackground(at: 3_000)
        policy.willEnterForeground(at: 3_500)
        #expect(!policy.isLocked)
        policy.didEnterBackground(at: 3_590)
        policy.willEnterForeground(at: 3_700)
        #expect(policy.isLocked)
    }

    /// A cold start within the interval of this boot session's unlock does not ask; past it, it does.
    @Test func aColdStartWithinTheIntervalDoesNotAsk() {
        let mark = TaoAppLockUnlockMark(boot: "uuid:A", at: 1_000)
        let within = TaoAppLockPolicy.lastUnlock(from: mark, boot: "uuid:A", now: 2_000)
        #expect(within == 1_000)
        #expect(!TaoAppLockPolicy(isAvailable: true, hasAccount: true, lastUnlockAt: within, now: 2_000).isLocked)
        let past = TaoAppLockPolicy.lastUnlock(from: mark, boot: "uuid:A", now: 4_600)
        #expect(TaoAppLockPolicy(isAvailable: true, hasAccount: true, lastUnlockAt: past, now: 4_600).isLocked)
        // Exactly an hour later the interval is over.
        #expect(TaoAppLockPolicy(isAvailable: true, hasAccount: true, lastUnlockAt: 1_000, now: 4_600).isLocked)
        #expect(!TaoAppLockPolicy(isAvailable: true, hasAccount: true, lastUnlockAt: 1_000, now: 4_599).isLocked)
    }

    /// A cold start within the interval, then a long time away: past it, the return asks.
    @Test func aColdStartWithinTheIntervalLaterAsksOnAReturn() {
        var policy = TaoAppLockPolicy(isAvailable: true, hasAccount: true, lastUnlockAt: 1_000, now: 1_500)
        #expect(!policy.isLocked)
        policy.didEnterBackground(at: 1_600)
        policy.willEnterForeground(at: 5_000)
        #expect(policy.isLocked)
    }

    /// A reboot always asks: an unlock time of another boot session, from the monotonic clock's
    /// future, or with no boot session known does not count.
    @Test func aRebootAsks() {
        let mark = TaoAppLockUnlockMark(boot: "uuid:A", at: 1_000)
        #expect(TaoAppLockPolicy.lastUnlock(from: mark, boot: "uuid:B", now: 1_200) == nil)
        #expect(TaoAppLockPolicy.lastUnlock(from: mark, boot: "uuid:A", now: 900) == nil)
        #expect(TaoAppLockPolicy.lastUnlock(from: mark, boot: nil, now: 1_200) == nil)
        #expect(TaoAppLockPolicy.lastUnlock(from: nil, boot: "uuid:A", now: 1_200) == nil)
        let rebooted = TaoAppLockPolicy.lastUnlock(from: mark, boot: "uuid:B", now: 1_200)
        #expect(TaoAppLockPolicy(isAvailable: true, hasAccount: true, lastUnlockAt: rebooted, now: 1_200).isLocked)
    }

    /// The monotonic clock can be ahead of the kept time only within its boot session; a value
    /// ahead of "now" (a clock that started over) never stretches the interval.
    @Test func anUnlockFromTheFutureDoesNotCount() {
        let policy = TaoAppLockPolicy(isAvailable: true, hasAccount: true, lastUnlockAt: 5_000, now: 100)
        #expect(policy.isLocked)
        #expect(!policy.isWithinInterval(at: 100))
    }

    /// 0 is the old behaviour: every return after a minute and every cold start asks.
    @Test func aZeroIntervalAsksEveryTime() {
        var policy = authenticated(at: 1_000, interval: 0)
        policy.didEnterBackground(at: 1_010)
        policy.willEnterForeground(at: 1_071)
        #expect(policy.isLocked)
        #expect(TaoAppLockPolicy(isAvailable: true, hasAccount: true, minInterval: 0, lastUnlockAt: 1_000, now: 1_001).isLocked)
    }

    /// A new interval from the broker counts from the next decision, against the same unlock.
    @Test func aNewIntervalTakesEffectAtTheNextDecision() {
        var policy = authenticated(at: 0)
        policy.setMinInterval(600)
        policy.didEnterBackground(at: 700)
        policy.willEnterForeground(at: 800)
        #expect(policy.isLocked)
        policy.didAuthenticate(at: 800)
        policy.setMinInterval(1_800)
        policy.didEnterBackground(at: 900)
        policy.willEnterForeground(at: 2_500)
        #expect(!policy.isLocked)
    }

    /// Unlocking without the device's authentication (no account, no passcode) starts no interval,
    /// and an account that leaves takes the unlock time with it.
    @Test func onlyTheDevicesAuthenticationStartsTheInterval() {
        var policy = TaoAppLockPolicy(isAvailable: true, hasAccount: true)
        policy.unlock()
        #expect(policy.lastUnlockAt == nil)
        policy.didAuthenticate(at: 10)
        #expect(policy.lastUnlockAt == 10)
        policy.setHasAccount(false)
        #expect(policy.lastUnlockAt == nil)
        policy.setHasAccount(true)
        policy.didEnterBackground(at: 20)
        policy.willEnterForeground(at: 100)
        #expect(policy.isLocked)
    }

    /// The kept unlock time round-trips as JSON, and the boot session answers on this machine.
    @Test func theUnlockMarkAndTheBootSession() throws {
        let mark = TaoAppLockUnlockMark(boot: "uuid:A", at: 12.5)
        let decoded = try JSONDecoder().decode(TaoAppLockUnlockMark.self, from: JSONEncoder().encode(mark))
        #expect(decoded == mark)
        let boot = try #require(TaoAppLockPolicy.bootSession())
        #expect(!boot.isEmpty)
        #expect(TaoAppLockPolicy.bootSession() == boot)
    }

    /// The last interval read is kept; before any, an hour. A longer one kept by an older build
    /// reads back as the hour.
    @Test func theIntervalIsKeptInTheDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "TaoAppLockPolicyTests-\(UUID().uuidString)"))
        #expect(TaoAppLockStorage.readInterval(defaults) == 3_600)
        defaults.set(86_400.0, forKey: TaoAppLockStorage.intervalDefaultsKey)
        #expect(TaoAppLockStorage.readInterval(defaults) == 3_600)
        TaoAppLockStorage.writeInterval(900, defaults)
        #expect(TaoAppLockStorage.readInterval(defaults) == 900)
        TaoAppLockStorage.writeInterval(0, defaults)
        #expect(TaoAppLockStorage.readInterval(defaults) == 0)
    }

    // MARK: A device the server admin exempts (docs/client.md "App lock", `app_lock_exempt`)

    /// An exempt device never locks: not at a cold start, not on a return, whatever the interval.
    @Test func anExemptDeviceNeverLocks() {
        var policy = TaoAppLockPolicy(isAvailable: true, hasAccount: true, minInterval: 0, isExempt: true)
        #expect(!policy.isLocked)
        policy.didEnterBackground(at: 1_000)
        policy.willEnterForeground(at: 90_000)
        #expect(!policy.isLocked)
        #expect(!TaoAppLockPolicy(isAvailable: true, hasAccount: true, isExempt: true).isLocked)
    }

    /// Becoming exempt opens a locked app; the exemption ending locks as a cold start does — unless
    /// the last unlock is within the interval.
    @Test func theExemptionOpensAndItsEndLocksAsAColdStart() {
        var policy = TaoAppLockPolicy(isAvailable: true, hasAccount: true)
        #expect(policy.isLocked)
        policy.setExempt(true, at: 10)
        #expect(!policy.isLocked)
        policy.setExempt(false, at: 20)
        #expect(policy.isLocked)

        var recent = authenticated(at: 1_000)
        recent.setExempt(true, at: 1_100)
        recent.setExempt(false, at: 1_200)
        #expect(!recent.isLocked)
        // Saying the same again changes nothing.
        recent.setExempt(false, at: 99_000)
        #expect(!recent.isLocked)
        // Without a passcode or an account it never locks, exempt or not.
        var noPasscode = TaoAppLockPolicy(isAvailable: false, hasAccount: true, isExempt: true)
        noPasscode.setExempt(false, at: 5)
        #expect(!noPasscode.isLocked)
    }

    /// The person may lock the device anyway: the local switch only adds protection.
    @Test func lockingAnywayOverridesTheExemption() {
        #expect(TaoAppLockPolicy.isExempt(admin: true, lockAnyway: false))
        #expect(!TaoAppLockPolicy.isExempt(admin: true, lockAnyway: true))
        #expect(!TaoAppLockPolicy.isExempt(admin: false, lockAnyway: false))
        #expect(!TaoAppLockPolicy.isExempt(admin: false, lockAnyway: true))
    }

    /// The device's own entry of `GET /v1/devices` says it; an entry without the field is not exempt,
    /// a list without this device says nothing.
    @Test func theOwnEntryOfTheDeviceListCarriesTheExemption() throws {
        func list(_ json: String) throws -> TaoDevicesPayload { try JSONDecoder().decode(TaoDevicesPayload.self, from: Data(json.utf8)) }
        let exempt = try list(#"{"devices":[{"device_id":"a","this_device":false,"app_lock_exempt":false},{"device_id":"b","this_device":true,"app_lock_exempt":true}],"wiped":[]}"#)
        #expect(TaoAppLockPolicy.ownExemption(in: exempt) == true)
        let older = try list(#"{"devices":[{"device_id":"b","this_device":true}],"wiped":[]}"#)
        #expect(TaoAppLockPolicy.ownExemption(in: older) == false)
        let elsewhere = try list(#"{"devices":[{"device_id":"a","this_device":false,"app_lock_exempt":true}],"wiped":[]}"#)
        #expect(TaoAppLockPolicy.ownExemption(in: elsewhere) == nil)
    }

    /// The last flag read and the person's switch are kept; before any, neither is on.
    @Test func theExemptionAndTheSwitchAreKeptInTheDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "TaoAppLockPolicyTests-\(UUID().uuidString)"))
        #expect(!TaoAppLockStorage.readAdminExempt(defaults))
        #expect(!TaoAppLockStorage.readLockAnyway(defaults))
        TaoAppLockStorage.writeAdminExempt(true, defaults)
        TaoAppLockStorage.writeLockAnyway(true, defaults)
        #expect(TaoAppLockStorage.readAdminExempt(defaults))
        #expect(TaoAppLockStorage.readLockAnyway(defaults))
    }

    /// Settings says the interval in words.
    @Test func theIntervalInWords() {
        #expect(TaoAppLockStorage.describe(3_600, locale: Locale(identifier: "en")) == "1 hour")
        #expect(TaoAppLockStorage.describe(1_800, locale: Locale(identifier: "en")) == "30 minutes")
        #expect(TaoAppLockStorage.describe(3_600, locale: Locale(identifier: "ru")) == "1 час")
    }
}

struct TaoStringCatalogTests {
    /// Every key of the Apple catalogs has a Russian and a Ukrainian translation.
    @Test func everyStringHasRussianAndUkrainian() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for path in ["TaoS/Localizable.xcstrings", "TaoSiOSShare/Localizable.xcstrings", "TaoSiOS/InfoPlist.xcstrings",
                     "TaoSiOSNotificationService/Localizable.xcstrings"] {
            let data = try Data(contentsOf: sources.appendingPathComponent(path))
            let catalog = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let strings = try #require(catalog["strings"] as? [String: [String: Any]])
            for (key, entry) in strings {
                let localizations = entry["localizations"] as? [String: Any] ?? [:]
                #expect(localizations["ru"] != nil && localizations["uk"] != nil, "\(path): \"\(key)\" lacks ru or uk")
            }
        }
    }

    /// The security block's strings (docs/client.md "Strings") are in the catalog both apps ship.
    @Test func theAppLockAndLocalStoreStringsAreThere() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: sources.appendingPathComponent("TaoS/Localizable.xcstrings"))
        let catalog = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(catalog["strings"] as? [String: Any])
        for key in [
            "TaoS is locked", "Unlock with Face ID", "Unlock with Touch ID", "Unlock",
            "Unlock TaoS to see your messages.",
            "App lock is off: this device has no passcode. Set one in the system settings and TaoS will lock itself.",
            "Privacy & Security", "App Lock", "On — %@", "device passcode",
            "TaoS locks when you have been away from it for more than a minute, and every time it starts.",
            "Once you unlock TaoS, it doesn't ask again for the interval the server sets (%@), even after it restarts. Then it locks every time it starts and when you have been away from it for more than a minute. Restarting the phone always locks it.",
            "Local data couldn't be opened and was loaded again from the server.", "Encrypting local data…",
            // The rest of the block and "The server's address".
            "push.title", "push.new_message", "push.wipe", "Photo", "Video", "Voice message", "File", "Contact: %@",
            "📍 Location", "Secret received", "Missed call", "A call between you and %@ is already ringing.",
            "This device was erased", "Devices", "Erase…", "Erase “%@”?", "Block %@", "Unblock %@", "Block %@?",
            "You blocked %@.", "Not delivered: %@ has blocked you.", "Blocked", "Nobody is blocked.", "Report %@…",
            "Report…", "Report This App…", "Report to the Server's Administrator", "Send Report",
            "I Have an Invitation", "Transfer from Another Device", "Invitation link", "Server moved to %@.",
            "This transfer code is from an older TaoS. Update TaoS on the other device and show a new code.",
            // "Frozen accounts".
            "Your account was switched off by the server's administrator", "Switched off %@", "Check Again",
            "Your messages and files are kept, but you can't send or receive anything. TaoS checks from time to time and opens again as soon as the administrator switches the account back on.",
            "The account is still switched off.", "Switched off", "This account is switched off.",
            "The server's administrator switched this account off. Nothing you send reaches it.",
            "Not delivered: this account is switched off.",
            // "Confirming the device's owner" and "Hide message text in notifications".
            "Confirm it's you to continue.", "show the account transfer code", "erase another device",
            "reissue the account's keys", "delete the account", "Show Anyway", "Continue Anyway",
            "This device has no passcode",
            "Anyone holding this device can do this. Set a passcode in the system settings to protect your account.",
            "Hide message text in notifications", "Notifications show who wrote, but not what.",
        ] {
            #expect(strings[key] != nil, "missing \"\(key)\"")
        }
    }

    /// The APNs keys are localized by the system from the app's own catalog, so both carry an English
    /// value; the notification extension has its own catalog for the words it writes.
    @Test func thePushKeysAndTheExtensionsWordsAreThere() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for (path, keys) in [
            ("TaoS/Localizable.xcstrings", ["push.title", "push.new_message", "push.wipe"]),
            ("TaoSiOSNotificationService/Localizable.xcstrings",
             ["push.title", "push.new_message", "TaoS was erased on this device.", "Photo", "Voice message", "Contact: %@"]),
        ] {
            let data = try Data(contentsOf: sources.appendingPathComponent(path))
            let catalog = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let strings = try #require(catalog["strings"] as? [String: [String: Any]])
            for key in keys {
                let localizations = strings[key]?["localizations"] as? [String: Any] ?? [:]
                #expect(localizations["ru"] != nil, "\(path): \(key)")
                if key.hasPrefix("push.") { #expect(localizations["en"] != nil, "\(path): \(key) needs its English value") }
            }
        }
    }
}
