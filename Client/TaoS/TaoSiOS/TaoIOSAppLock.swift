//
//  TaoIOSAppLock.swift
//  TaoSiOS
//
//  docs/client.md "App lock (iOS and Android)" and design-spec §4.22.2: TaoS on a phone locks itself,
//  for everyone and without a switch — at every cold start and after more than a minute away, but
//  not again within the broker's interval after a successful unlock (`TaoAppLockPolicy`; the unlock
//  time is kept in the Keychain with the boot session, so a reboot asks). The lock view lives in a
//  window of its own above every scene's content (sheets, alerts and the call screen included) and
//  unlocks with Face ID, Touch ID or the device passcode. The moment the app stops being active a shield — the same view without its title and
//  button — covers every window, so the App Switcher's picture shows no content. Behind the lock
//  everything else goes on: sync, notifications, calls, the share hand-over; links wait.
//

import LocalAuthentication
import SwiftUI
import UIKit

/// How this device unlocks: what `LAContext` offers for `.deviceOwnerAuthentication`.
enum TaoIOSUnlockMethod: Equatable {
    case faceID
    case touchID
    case opticID
    case passcode
    /// No passcode: the app cannot lock (`lock_no_passcode`).
    case none

    /// Only a device without a passcode (`LAError.passcodeNotSet`) cannot lock. Any other answer of
    /// `canEvaluatePolicy` — biometry locked out, a system that cannot answer right now — keeps the
    /// lock on: the prompt falls back to the passcode, and a failing prompt stays locked.
    static func current() -> TaoIOSUnlockMethod {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return method(forUnavailable: error)
        }
        switch context.biometryType {
        case .faceID: return .faceID
        case .touchID: return .touchID
        case .opticID: return .opticID
        default: return .passcode
        }
    }

    /// `canEvaluatePolicy` said no: `.none` only for "no passcode is set", the passcode otherwise.
    static func method(forUnavailable error: Error?) -> TaoIOSUnlockMethod {
        TaoOwnerCheck.isNoPasscode(error) ? .none : .passcode
    }

    /// The method as Settings names it (`settings_app_lock_on`).
    var name: String {
        switch self {
        case .faceID: "Face ID"
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        case .passcode, .none: String(localized: "device passcode", comment: "App lock method in Settings")
        }
    }

    var buttonTitle: String {
        switch self {
        case .faceID: String(localized: "Unlock with Face ID", comment: "The lock view's button")
        case .touchID: String(localized: "Unlock with Touch ID", comment: "The lock view's button")
        default: String(localized: "Unlock", comment: "The lock view's button")
        }
    }

    var glyph: String {
        switch self {
        case .faceID: "faceid"
        case .touchID: "touchid"
        case .opticID: "opticid"
        default: "lock.fill"
        }
    }
}

@MainActor
@Observable
final class TaoIOSAppLock {
    static let shared = TaoIOSAppLock()

    private(set) var policy: TaoAppLockPolicy
    private(set) var method: TaoIOSUnlockMethod
    /// Whether the app is the active one: anything else (Control Center, the App Switcher, a system
    /// alert, the background) raises the shield.
    private(set) var isAppActive: Bool
    /// Demo, tests and screenshots neither lock nor raise the shield.
    let isHermetic: Bool
    /// docs/client.md "App lock": the server admin exempts this device (the last value read), and
    /// the person's "Lock TaoS anyway", which puts the lock back.
    private(set) var adminExempt: Bool
    private(set) var lockAnyway: Bool

    @ObservationIgnored private var isAuthenticating = false
    /// The prompt comes up by itself once per arrival in front — a cold start or a return from the
    /// background — never again on the activation that follows its own dismissal: a cancelled
    /// prompt leaves the view with its button.
    @ObservationIgnored private var promptsOnArrival = true
    @ObservationIgnored private var waitingForUnlock: [@MainActor () -> Void] = []
    @ObservationIgnored private var windows: [ObjectIdentifier: UIWindow] = [:]
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Scenes that stopped being active (iPad: one window of several): each gets its own shield.
    @ObservationIgnored private var shieldedScenes: Set<ObjectIdentifier> = []

    var isLocked: Bool { policy.isLocked }
    var showsShield: Bool { !isHermetic && !isAppActive }
    /// The lock window is up: locked, or shielded.
    var coversContent: Bool { isLocked || showsShield }

    private init() {
        isHermetic = TaoIOSLaunchEnvironment.isHermetic
        let method = isHermetic ? TaoIOSUnlockMethod.none : .current()
        self.method = method
        let now = TaoAppLockPolicy.now()
        let lastUnlock = isHermetic ? nil : TaoAppLockPolicy.lastUnlock(from: TaoAppLockStorage.readMark(),
                                                                         boot: TaoAppLockPolicy.bootSession(), now: now)
        // Locked from the cold start until `setHasAccount` says there is no account to protect —
        // unless this boot session's last unlock is within the broker's interval.
        // A device the server admin exempts opens from the cold start on, as last read.
        let adminExempt = !isHermetic && TaoAppLockStorage.readAdminExempt()
        let lockAnyway = !isHermetic && TaoAppLockStorage.readLockAnyway()
        self.adminExempt = adminExempt
        self.lockAnyway = lockAnyway
        policy = TaoAppLockPolicy(isAvailable: !isHermetic && method != .none, hasAccount: true,
                                  minInterval: isHermetic ? TaoAppLockPolicy.defaultMinIntervalSeconds : TaoAppLockStorage.readInterval(),
                                  lastUnlockAt: lastUnlock, now: now,
                                  isExempt: TaoAppLockPolicy.isExempt(admin: adminExempt, lockAnyway: lockAnyway))
        isAppActive = UIApplication.shared.applicationState == .active
        guard !isHermetic else { return }
        // Not in front yet (a launch in the background — a push, a call — or one still launching):
        // away since the launch, so a first arrival long after it is measured like any return.
        if !isAppActive { policy.didEnterBackground(at: now) }
        observe(UIApplication.willResignActiveNotification) { lock in
            lock.isAppActive = false
            lock.refreshWindows()
        }
        observe(UIApplication.didEnterBackgroundNotification) { lock in
            lock.policy.didEnterBackground(at: TaoAppLockPolicy.now())
            lock.refreshWindows()
        }
        observe(UIApplication.willEnterForegroundNotification) { lock in
            // A passcode set or removed meanwhile changes whether the app can lock at all.
            lock.method = .current()
            lock.policy.setAvailable(lock.method != .none)
            lock.policy.willEnterForeground(at: TaoAppLockPolicy.now())
            lock.promptsOnArrival = true
            lock.refreshWindows()
        }
        observe(UIApplication.didBecomeActiveNotification) { lock in
            if lock.policy.awaySince != nil {
                // In front without a `willEnterForeground` since it went away (the launch's own
                // arrival): the return is decided here.
                lock.policy.willEnterForeground(at: TaoAppLockPolicy.now())
                lock.promptsOnArrival = true
            }
            lock.isAppActive = true
            lock.refreshWindows()
            lock.promptOnArrival()
        }
        // iPad: each scene is shielded on its own the moment it stops being active, so a window
        // that leaves for the App Switcher while another TaoS window stays in front is not pictured
        // with its content (the app-wide notifications above fire only when no scene is active).
        observeScene(UIScene.willDeactivateNotification) { lock, scene in
            lock.shieldedScenes.insert(ObjectIdentifier(scene))
            lock.refreshWindows()
        }
        observeScene(UIScene.didEnterBackgroundNotification) { lock, scene in
            lock.shieldedScenes.insert(ObjectIdentifier(scene))
            lock.refreshWindows()
        }
        observeScene(UIScene.didActivateNotification) { lock, scene in
            lock.shieldedScenes.remove(ObjectIdentifier(scene))
            lock.refreshWindows()
        }
        observe(UIScene.willConnectNotification) { lock in lock.refreshWindows() }
        observe(UIScene.didDisconnectNotification) { lock in lock.dropDisconnectedWindows() }
    }

    private func observeScene(_ name: Notification.Name, _ body: @escaping @MainActor (TaoIOSAppLock, UIScene) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let scene = note.object as? UIScene else { return }
                body(self, scene)
            }
        })
    }

    private func observe(_ name: Notification.Name, _ body: @escaping @MainActor (TaoIOSAppLock) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                body(self)
            }
        })
    }

    /// Called by the scene root when it appears: the first frame is covered too.
    func attach() {
        guard !isHermetic else { return }
        isAppActive = UIApplication.shared.applicationState == .active
        refreshWindows()
        promptOnArrival()
    }

    private func promptOnArrival() {
        guard promptsOnArrival, policy.isLocked, isAppActive else { return }
        promptsOnArrival = false
        authenticate()
    }

    /// Whether TaoS's own lock stands before an action of a notification (docs/client.md "Reply and
    /// Mark as Read in a notification"). A passcode set or removed since counts at once.
    func isDueForNotificationAction() -> Bool {
        guard !isHermetic else { return false }
        method = .current()
        policy.setAvailable(method != .none)
        return policy.isDueForNotificationAction(
            at: TaoAppLockPolicy.now(), isOnScreen: UIApplication.shared.applicationState != .background
        )
    }

    /// Whether an account is on the device (the model's answer, at launch and whenever it changes):
    /// with none, the app does not lock.
    func setHasAccount(_ present: Bool) {
        guard policy.hasAccount != present else { return }
        policy.setHasAccount(present)
        // An account that leaves takes the unlock time with it: the next one starts the interval
        // with its own first unlock.
        if !present, !isHermetic { TaoAppLockStorage.clearMark() }
        // So does the admin's exemption: it was that account's device's.
        if !present { setAdminExempt(false) }
        refreshWindows()
        if !present { didUnlock() }
    }

    /// `app_lock_exempt` of this device's entry in `GET /v1/devices`, read with the interval; a
    /// failed read keeps the last value.
    func setAdminExempt(_ exempt: Bool) {
        guard !isHermetic, exempt != adminExempt else { return }
        adminExempt = exempt
        TaoAppLockStorage.writeAdminExempt(exempt)
        applyExemption()
    }

    /// Settings' "Lock TaoS anyway" on an exempt device. Turning it on does not lock the screen the
    /// person is looking at: it counts as an unlock now, in memory only, and the rule applies from
    /// the next return or cold start.
    func setLockAnyway(_ on: Bool) {
        guard !isHermetic, on != lockAnyway else { return }
        lockAnyway = on
        TaoAppLockStorage.writeLockAnyway(on)
        if on, adminExempt, !policy.isLocked {
            let now = TaoAppLockPolicy.now()
            policy.setExempt(false, at: now)
            policy.didAuthenticate(at: now)
            refreshWindows()
        } else {
            applyExemption()
        }
    }

    /// The exemption that begins opens the app; one that ends locks it as a cold start would, and the
    /// prompt comes up when the app is in front.
    private func applyExemption() {
        let wasLocked = policy.isLocked
        policy.setExempt(TaoAppLockPolicy.isExempt(admin: adminExempt, lockAnyway: lockAnyway), at: TaoAppLockPolicy.now())
        if wasLocked, !policy.isLocked {
            didUnlock()
        } else if !wasLocked, policy.isLocked {
            refreshWindows()
            promptsOnArrival = true
            promptOnArrival()
        }
    }

    /// The interval after an unlock, as the broker set it (`app_lock` of `server-info`, read at
    /// startup step 1a); kept for the next launches and used from the next lock decision on.
    var minInterval: TimeInterval { policy.minInterval }

    func setMinInterval(_ seconds: TimeInterval) {
        guard !isHermetic else { return }
        policy.setMinInterval(seconds)
        TaoAppLockStorage.writeInterval(seconds)
    }

    /// Runs `action` now, or once the app is unlocked (links wait behind the lock).
    func whenUnlocked(_ action: @escaping @MainActor () -> Void) {
        if isLocked {
            waitingForUnlock.append(action)
        } else {
            action()
        }
    }

    /// The device's own authentication, at once when the lock view is in front; a cancelled or
    /// failed prompt leaves the view with its button.
    func authenticate() {
        guard policy.isLocked, isAppActive, !isAuthenticating else { return }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            // The passcode is gone: the app cannot lock any more.
            if (error as? LAError)?.code == .passcodeNotSet {
                method = .none
                policy.setAvailable(false)
                didUnlock()
            }
            return
        }
        isAuthenticating = true
        let reason = String(localized: "Unlock TaoS to see your messages.", comment: "The system prompt's reason when TaoS is locked")
        Task { @MainActor [weak self] in
            let success = (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
            guard let self else { return }
            isAuthenticating = false
            if success { didAuthenticate() }
        }
    }

    /// The interval starts: the moment is kept with the boot session, so the next launches of this
    /// boot know it and a reboot does not.
    private func didAuthenticate() {
        let now = TaoAppLockPolicy.now()
        policy.didAuthenticate(at: now)
        if let boot = TaoAppLockPolicy.bootSession() {
            TaoAppLockStorage.writeMark(TaoAppLockUnlockMark(boot: boot, at: now))
        }
        didUnlock()
    }

    private func didUnlock() {
        policy.unlock()
        refreshWindows()
        let waiting = waitingForUnlock
        waitingForUnlock = []
        for action in waiting { action() }
    }

    // MARK: The window

    private func refreshWindows() {
        guard !isHermetic else { return }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            let window = windows[ObjectIdentifier(scene)] ?? makeWindow(for: scene)
            if coversContent || shieldedScenes.contains(ObjectIdentifier(scene)) || Self.sceneNeedsShield(scene.activationState) {
                window.isHidden = false
                if isLocked, !window.isKeyWindow {
                    // Nothing behind the lock keeps the keyboard.
                    for other in scene.windows where other !== window { other.endEditing(true) }
                    window.makeKey()
                }
            } else if !window.isHidden {
                window.isHidden = true
                scene.windows.first { $0 !== window && !$0.isHidden && $0.windowLevel == .normal }?.makeKey()
            }
        }
    }

    /// A scene that is not in front (`willDeactivate`, the background) is shielded even while
    /// another scene of the app is active. `.unattached` is a scene still connecting: left to the
    /// app-wide state.
    nonisolated static func sceneNeedsShield(_ state: UIScene.ActivationState) -> Bool {
        state == .foregroundInactive || state == .background
    }

    private func makeWindow(for scene: UIWindowScene) -> UIWindow {
        let window = UIWindow(windowScene: scene)
        // Above `.alert`: sheets, alerts and the call screen are covered.
        window.windowLevel = .alert + 1
        let host = UIHostingController(rootView: TaoIOSLockView(lock: self))
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = true
        windows[ObjectIdentifier(scene)] = window
        return window
    }

    private func dropDisconnectedWindows() {
        let connected = Set(UIApplication.shared.connectedScenes.map { ObjectIdentifier($0) })
        shieldedScenes.formIntersection(connected)
        for key in windows.keys where !connected.contains(key) {
            windows[key]?.isHidden = true
            windows[key] = nil
        }
    }
}

/// §4.22.2: the ensō, `lock_title` and one prominent button on `chatBackground`; the shield is the
/// same view without the title and the button.
struct TaoIOSLockView: View {
    let lock: TaoIOSAppLock
    /// The scene root's own cover for the first frame, before the lock window is up: never a button.
    var isShieldOnly = false

    var body: some View {
        ZStack {
            TaoUIColor.chatBackground.ignoresSafeArea()
            VStack(spacing: TaoUIMetrics.space[6]) {
                TaoIOSEnsoMark(size: 96)
                    .foregroundStyle(.secondary)
                if !isShieldOnly && lock.isLocked && lock.isAppActive {
                    Text(String(localized: "TaoS is locked", comment: "The lock view's title"))
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                    Button {
                        lock.authenticate()
                    } label: {
                        Label(lock.method.buttonTitle, systemImage: lock.method.glyph)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
            .padding(TaoUIMetrics.space[6])
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }
}

/// §4.22.6: Settings › Privacy & Security — the App Lock row (a row, not a switch) and its footer.
struct TaoIOSPrivacySettingsSection: View {
    let lock = TaoIOSAppLock.shared
    var showsDevices = false
    var showsBlocked = false
    var blockedCount = 0

    var body: some View {
        Section {
            if lock.method == .none {
                VStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
                    Text(String(localized: "App Lock", comment: "Settings row"))
                    Text(String(localized: "App lock is off: this device has no passcode. Set one in the system settings and TaoS will lock itself.",
                                comment: "Settings, App Lock on a device without a passcode"))
                        .font(.footnote)
                        .foregroundStyle(TaoUIColor.warning)
                }
                .accessibilityElement(children: .combine)
            } else if lock.adminExempt {
                // docs/client.md "App lock": the server admin turned it off here; the person may
                // still lock this device for themselves.
                VStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
                    LabeledContent(String(localized: "App Lock", comment: "Settings row")) {
                        Text(lock.lockAnyway
                             ? String(format: String(localized: "On — %@", comment: "Settings, the App Lock row's value; %@ is the method"), lock.method.name)
                             : String(localized: "Off", comment: "Settings, the App Lock row's value on a device the server admin exempts"))
                    }
                    Text(String(localized: "Turned off by the server admin", comment: "Settings, App Lock on a device the server admin exempts"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                Toggle(String(localized: "Lock TaoS anyway", comment: "Settings, the switch that locks a device the server admin exempts"),
                       isOn: Binding(get: { lock.lockAnyway }, set: { lock.setLockAnyway($0) }))
            } else {
                LabeledContent(String(localized: "App Lock", comment: "Settings row")) {
                    Text(String(format: String(localized: "On — %@", comment: "Settings, the App Lock row's value; %@ is the method"), lock.method.name))
                }
            }
            if showsDevices {
                NavigationLink(value: TaoIOSSettingsDestination.devices) {
                    Label(TaoSecurityStrings.devicesTitle, systemImage: "laptopcomputer.and.iphone")
                }
            }
            if showsBlocked {
                NavigationLink(value: TaoIOSSettingsDestination.blocked) {
                    LabeledContent {
                        Text(blockedCount, format: .number)
                    } label: {
                        Label(TaoSecurityStrings.blockedTitle, systemImage: "hand.raised")
                    }
                }
            }
        } header: {
            Text(String(localized: "Privacy & Security", comment: "Settings section"))
        } footer: {
            if lock.method != .none, lock.adminExempt, !lock.lockAnyway {
                Text(String(localized: "The server admin turned off the app lock on this device. You can still turn it on for yourself.",
                            comment: "Settings, App Lock footer on a device the server admin exempts"))
            } else {
                VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
                    if let kept = TaoAccountsHost.current?.serversKeepingLock, !kept.isEmpty {
                        Text(TaoAccountsText.lockKept(kept))
                    }
                    Text(Self.footer(interval: lock.minInterval))
                }
            }
        }
    }

    /// `settings_app_lock_footer_interval` with the broker's interval, or the plain rule when it is 0.
    static func footer(interval: TimeInterval) -> String {
        guard interval > 0 else {
            return String(localized: "TaoS locks when you have been away from it for more than a minute, and every time it starts.",
                          comment: "Settings, App Lock footer")
        }
        return String(format: String(localized: "Once you unlock TaoS, it doesn't ask again for the interval the server sets (%@), even after it restarts. Then it locks every time it starts and when you have been away from it for more than a minute. Restarting the phone always locks it.",
                                     comment: "Settings, App Lock footer; %@ is the interval, e.g. 1 hour"),
                      TaoAppLockStorage.describe(interval))
    }
}
