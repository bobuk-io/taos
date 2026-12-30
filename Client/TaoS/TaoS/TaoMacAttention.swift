//
//  TaoMacAttention.swift
//  TaoS
//
//  Whether the person is at the Mac (docs/client-ui.md G-09 "Someone at the Mac"). A frontmost app
//  is not enough: AppKit keeps TaoS active behind a locked screen, a sleeping display, a screen
//  saver and a Mac nobody has touched for an hour, and the open chat then marked every arrival read
//  and sent the sender a read receipt nobody had earned.
//

import AppKit
import CoreGraphics

/// What the Mac says about the person in front of it, read at one moment.
struct TaoMacAttentionSignals: Equatable {
    var appIsActive: Bool
    var screenIsLocked: Bool
    var sessionIsOnConsole: Bool
    var displayIsAsleep: Bool
    var screenSaverIsRunning: Bool
    /// A main window is on screen: not miniaturized and not wholly covered.
    var mainWindowIsVisible: Bool
    /// Since the last keyboard, mouse or trackpad input anywhere in the session.
    var secondsSinceInput: TimeInterval
}

enum TaoMacAttention {
    /// No input for this long and nobody is reading: a person reading a long chat touches nothing
    /// for a while, a person who walked away leaves it untouched far longer. Coming back is one
    /// touch, and the open chat is marked read then.
    static let idleLimit: TimeInterval = 120

    /// How often the idle clock is looked at; the other signals arrive as notifications.
    static let pollInterval: TimeInterval = 5

    static func isAttending(_ signals: TaoMacAttentionSignals) -> Bool {
        signals.appIsActive
            && !signals.screenIsLocked
            && signals.sessionIsOnConsole
            && !signals.displayIsAsleep
            && !signals.screenSaverIsRunning
            && signals.mainWindowIsVisible
            && signals.secondsSinceInput < idleLimit
    }

    /// The session's lock and console state (`CGSessionCopyCurrentDictionary`); an unreadable
    /// dictionary reads as unlocked and on console, the state before this check existed.
    static func sessionState() -> (locked: Bool, onConsole: Bool) {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return (false, true) }
        let locked = (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
        let onConsole = (session[kCGSessionOnConsoleKey as String] as? Bool) ?? true
        return (locked, onConsole)
    }

    static func displayIsAsleep() -> Bool {
        CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }

    static func secondsSinceInput() -> TimeInterval {
        // kCGAnyInputEventType: every kind of input event.
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    static func isVisible(_ window: NSWindow) -> Bool {
        window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }
}

/// Watches the signals and calls `onChange` with the new answer whenever one of them may have
/// changed it (and every `pollInterval` for the idle clock). The caller compares; this only asks.
@MainActor
final class TaoMacAttentionMonitor {
    private let onChange: () -> Void
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var timer: Timer?
    private(set) var screenSaverIsRunning = false

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    func start() {
        guard timer == nil else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification,
            NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
        ] {
            observe(workspace, name)
        }
        let local = NotificationCenter.default
        for name in [
            NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
        ] {
            observe(local, name)
        }
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked"))
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked"))
        observe(distributed, Notification.Name("com.apple.screensaver.didstart")) { [weak self] in
            self?.screenSaverIsRunning = true
        }
        observe(distributed, Notification.Name("com.apple.screensaver.didstop")) { [weak self] in
            self?.screenSaverIsRunning = false
        }
        let timer = Timer(timeInterval: TaoMacAttention.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.onChange() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, before: (() -> Void)? = nil) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                before?()
                self?.onChange()
            }
        }
        observers.append((center, token))
    }
}
