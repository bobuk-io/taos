//
//  TaoAppLock.swift
//  TaoS (tests), TaoSiOS
//
//  docs/client.md "App lock (iOS and Android)": when the phone app locks, as Signal's screen lock
//  does — at every cold start, and when the app comes back after more than a minute away — but
//  after a successful unlock it does not ask again for the interval the broker sets
//  (`app_lock.min_interval_seconds` in `GET /v1/server-info`; an hour, and a broker can only make it
//  shorter), whether
//  it went to the background or started again meanwhile. A reboot always asks: the unlock time is
//  kept with the boot session. A quick switch to another app and back does not lock it, and there
//  is no idle timer on screen. With no account on the device there is nothing to lock. The Mac has
//  no app lock; it compiles this file only for its tests.
//

import Foundation

/// The lock's state machine, without UIKit: the iOS controller feeds it the app's transitions on
/// a clock that runs while the device sleeps (`TaoAppLockPolicy.now()`).
nonisolated struct TaoAppLockPolicy: Equatable, Sendable {
    /// Away longer than this locks on return. The one number of the rule; a background grace of a
    /// different length is a change of this line.
    static let appLockGraceSeconds: TimeInterval = 60
    /// The interval before the broker has ever named one (docs/protocol.md "App lock interval").
    static let defaultMinIntervalSeconds: TimeInterval = 3_600
    /// The longest interval a broker can set: the client's own default. `server-info` is not signed,
    /// so a broker may only shorten the interval, never stretch it; a longer one counts as
    /// the default.
    static let maxMinIntervalSeconds: TimeInterval = defaultMinIntervalSeconds

    /// Whether the content is behind the lock view.
    private(set) var isLocked: Bool
    /// Whether this device can lock the app at all: it has a passcode, and the launch is not
    /// hermetic (demo, tests, screenshots).
    private(set) var isAvailable: Bool
    /// Whether an account is on the device. Without one — the first run, after a wipe or a deleted
    /// account — there is nothing to lock, and the welcome pages are never behind the lock.
    private(set) var hasAccount: Bool
    /// When the app went to the background, on the monotonic clock; nil while it is in front.
    private(set) var awaySince: TimeInterval?
    /// After a successful unlock the app does not ask again until this much has passed; 0 asks
    /// every time the rules say.
    private(set) var minInterval: TimeInterval
    /// The last successful unlock in this boot session, on the monotonic clock; nil when there was
    /// none (or it was before a reboot).
    private(set) var lastUnlockAt: TimeInterval?
    /// docs/client.md "App lock": the server admin exempts this device (`app_lock_exempt` of its
    /// entry in `GET /v1/devices`) and the person has not locked it anyway: it never locks.
    private(set) var isExempt: Bool

    /// A cold start locks — when there is an account, and no unlock of this boot session is within
    /// the interval. `lastUnlockAt` is what `lastUnlock(from:boot:now:)` let through.
    init(isAvailable: Bool, hasAccount: Bool, minInterval: TimeInterval = defaultMinIntervalSeconds,
         lastUnlockAt: TimeInterval? = nil, now: TimeInterval = 0, isExempt: Bool = false) {
        self.isAvailable = isAvailable
        self.isExempt = isExempt
        self.hasAccount = hasAccount
        self.minInterval = Self.clampedInterval(minInterval)
        self.lastUnlockAt = lastUnlockAt
        isLocked = false
        isLocked = isAvailable && hasAccount && !isExempt && !isWithinInterval(at: now)
    }

    /// Whether the last unlock was less than `minInterval` ago: then nothing asks.
    func isWithinInterval(at now: TimeInterval) -> Bool {
        guard let lastUnlockAt, now >= lastUnlockAt else { return false }
        return now - lastUnlockAt < minInterval
    }

    /// docs/client.md "Reply and Mark as Read in a notification": whether the lock stands before an
    /// action of a notification, by the rule of a cold start. The device's own authentication for the
    /// action is not an unlock of TaoS and changes nothing here.
    func isDueForNotificationAction(at now: TimeInterval, isOnScreen: Bool) -> Bool {
        guard isAvailable, hasAccount, !isExempt, !isWithinInterval(at: now) else { return false }
        return isLocked || !isOnScreen
    }

    /// The app went to the background (iOS: its scene entered `.background`, not `.inactive`).
    mutating func didEnterBackground(at now: TimeInterval) {
        if awaySince == nil { awaySince = now }
    }

    /// The app is coming back to the front: more than `appLockGraceSeconds` away locks it, unless
    /// the last unlock is within the interval.
    mutating func willEnterForeground(at now: TimeInterval) {
        defer { awaySince = nil }
        guard isAvailable, hasAccount, !isExempt, let awaySince, now - awaySince > Self.appLockGraceSeconds,
              !isWithinInterval(at: now) else { return }
        isLocked = true
    }

    /// The lock goes without the device's authentication (no account here, no passcode): the
    /// interval does not start.
    mutating func unlock() {
        isLocked = false
    }

    /// The device's own authentication succeeded: unlocked, and the interval starts now.
    mutating func didAuthenticate(at now: TimeInterval) {
        isLocked = false
        lastUnlockAt = now
    }

    /// The broker's interval, read from `server-info`: it counts from the next lock decision on.
    mutating func setMinInterval(_ seconds: TimeInterval) {
        minInterval = Self.clampedInterval(seconds)
    }

    /// An account arrived (made or brought here: it starts unlocked, the rule applies from then on)
    /// or left (the lock goes with it, and so does the unlock time).
    mutating func setHasAccount(_ present: Bool) {
        hasAccount = present
        if !present {
            isLocked = false
            lastUnlockAt = nil
        }
    }

    /// The device gained or lost its passcode: without one the app cannot lock and runs unlocked.
    mutating func setAvailable(_ available: Bool) {
        isAvailable = available
        if !available { isLocked = false }
    }

    /// The exemption begins (the app opens at once) or ends (it locks as at a cold start, unless the
    /// last unlock is within the interval).
    mutating func setExempt(_ exempt: Bool, at now: TimeInterval) {
        guard exempt != isExempt else { return }
        isExempt = exempt
        isLocked = !exempt && isAvailable && hasAccount && !isWithinInterval(at: now)
    }

    /// The admin's flag, unless the person locks this device anyway: that switch only adds protection.
    static func isExempt(admin: Bool, lockAnyway: Bool) -> Bool {
        admin && !lockAnyway
    }

    /// This device's flag in its account's device list; nil when the list does not name this device.
    static func ownExemption(in list: TaoDevicesPayload) -> Bool? {
        list.devices.first(where: \.isThisDevice).map { $0.appLockExempt == true }
    }

    /// 0…the default; anything that is not a number is the default.
    static func clampedInterval(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return defaultMinIntervalSeconds }
        return min(max(seconds, 0), maxMinIntervalSeconds)
    }

    /// The kept unlock time, if it counts: only from this boot session (a reboot asks), and never
    /// from the future of the monotonic clock.
    static func lastUnlock(from mark: TaoAppLockUnlockMark?, boot: String?, now: TimeInterval) -> TimeInterval? {
        guard let mark, let boot, !boot.isEmpty, mark.boot == boot, mark.at >= 0, mark.at <= now else { return nil }
        return mark.at
    }

    /// One lock for several accounts (docs/client.md "App lock"): the shortest interval, and an exemption
    /// only when every account's admin gives it; one that was not read counts as not given. For a
    /// single account what was not read stays as it is (nil).
    static func merged(_ accounts: [(interval: TimeInterval?, isExempt: Bool?)]) -> (interval: TimeInterval?, isExempt: Bool?) {
        guard accounts.count > 1 else { return (accounts.first?.interval, accounts.first?.isExempt) }
        return (accounts.map { $0.interval ?? defaultMinIntervalSeconds }.min(), accounts.allSatisfy { $0.isExempt == true })
    }

    /// Seconds on `CLOCK_MONOTONIC`, which keeps counting while the device sleeps (unlike the
    /// uptime clocks), so a locked phone's night counts as time away. It starts at boot and the
    /// wall clock does not move it, so setting the clock cannot stretch the interval.
    static func now() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
    }

    /// This boot session: `kern.bootsessionuuid`, or `kern.boottime` where that is missing. nil
    /// when neither answers — then no kept unlock counts.
    static func bootSession() -> String? {
        var size = 0
        if sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 {
            var buffer = [CChar](repeating: 0, count: size)
            if sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 {
                let uuid = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if !uuid.isEmpty { return "uuid:\(uuid)" }
            }
        }
        var boottime = timeval()
        size = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &boottime, &size, nil, 0) == 0, boottime.tv_sec > 0 {
            return "boottime:\(boottime.tv_sec).\(boottime.tv_usec)"
        }
        return nil
    }
}

/// The last successful unlock as the device keeps it: the boot session and the monotonic time.
nonisolated struct TaoAppLockUnlockMark: Codable, Equatable, Sendable {
    var boot: String
    var at: TimeInterval
}

/// Where the lock keeps what outlives a launch: the unlock time in the Keychain
/// (`team.oranges.taos.app-lock`, `AfterFirstUnlockThisDeviceOnly` like the store key — never in a
/// backup, never on another device) and the broker's interval, the last one read, in the defaults.
nonisolated enum TaoAppLockStorage {
    static let intervalDefaultsKey = "TaoAppLockMinIntervalSeconds"
    /// The admin's exemption as last read, and the person's "Lock TaoS anyway".
    static let adminExemptDefaultsKey = "TaoAppLockAdminExempt"
    static let lockAnywayDefaultsKey = "TaoAppLockLockAnyway"

    static func readAdminExempt(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: adminExemptDefaultsKey)
    }

    static func writeAdminExempt(_ exempt: Bool, _ defaults: UserDefaults = .standard) {
        defaults.set(exempt, forKey: adminExemptDefaultsKey)
    }

    static func readLockAnyway(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: lockAnywayDefaultsKey)
    }

    static func writeLockAnyway(_ lockAnyway: Bool, _ defaults: UserDefaults = .standard) {
        defaults.set(lockAnyway, forKey: lockAnywayDefaultsKey)
    }

    /// The unlock time is the device's, not an account's: it stays where it always was.
    private static var keychainMark: TaoKeychainEntry {
        TaoKeychainEntry(service: TaoKeychainItem.appLock.service, account: TaoAccountSlot.primary)
    }

    static func readMark() -> TaoAppLockUnlockMark? {
        guard case .found(let data) = keychainMark.read() else { return nil }
        return try? JSONDecoder().decode(TaoAppLockUnlockMark.self, from: data)
    }

    static func writeMark(_ mark: TaoAppLockUnlockMark) {
        guard let data = try? JSONEncoder().encode(mark) else { return }
        keychainMark.write(data)
    }

    static func clearMark() {
        keychainMark.delete()
    }

    /// The last interval the broker named; the default before it has named one.
    static func readInterval(_ defaults: UserDefaults = .standard) -> TimeInterval {
        guard let value = defaults.object(forKey: intervalDefaultsKey) as? NSNumber else {
            return TaoAppLockPolicy.defaultMinIntervalSeconds
        }
        return TaoAppLockPolicy.clampedInterval(value.doubleValue)
    }

    static func writeInterval(_ seconds: TimeInterval, _ defaults: UserDefaults = .standard) {
        defaults.set(TaoAppLockPolicy.clampedInterval(seconds), forKey: intervalDefaultsKey)
    }

    /// The interval as Settings says it: "1 hour", "30 minutes", in the app's language.
    static func describe(_ seconds: TimeInterval, locale: Locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")) -> String {
        let formatter = DateComponentsFormatter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        formatter.calendar = calendar
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.day, .hour, .minute, .second]
        formatter.maximumUnitCount = 2
        return formatter.string(from: seconds) ?? "\(Int(seconds)) s"
    }
}
