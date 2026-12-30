//
//  TaoSApp.swift
//  TaoS
//
//  Created by Grigoriy Bakunov on 04.06.2026.
//
//  The three scenes (design-spec §3.5) and the app delegate: APNs registration (M-NOTIF-01, kept),
//  the notification delegate of §3.8 with its cold-launch buffer, the app-activity forwarding of
//  G-09, and the registry of main windows a notification tap needs (M6).
//

import AppKit
import SwiftUI
import UserNotifications

@main
struct TaoSApp: App {
    @NSApplicationDelegateAdaptor(TaoAppDelegate.self) private var appDelegate
    /// Built in `init`, after the probe CLI and the hermetic URL protocol: unlike `@StateObject`,
    /// `@State` evaluates its initial value eagerly, when the `App` struct is created.
    @State private var accounts: TaoAccountsHost

    private var model: TaoClientModel { accounts.shown }

    init() {
        #if DEBUG
        TaoClientProbeCLI.runAndExitIfNeeded()
        #endif
        // Demo mode and the test host: fail every shared-session request before any view or the
        // model can start one. No-op for a standard launch.
        TaoHermeticURLProtocol.installIfHermetic()
        // docs/client.md "Account spaces": the one place that says which keys, folders and settings.
        let accounts = TaoAccountsHost(places: TaoClientLaunchEnvironment.current.isHermetic ? .hermetic() : .system())
        TaoAccountsHost.current = accounts
        accounts.start()
        #if DEBUG
        accounts.installDemoAccounts()
        #endif
        _accounts = State(initialValue: accounts)
        TaoYouTubePresenter.shared.scope = accounts.shown.scope
        // A `taos://` link tapped in a message comes here, never through the system.
        TaoAppLinkRouter.handler = { url in accounts.open(url) }
        // The Mac has no app lock (docs/client.md "App lock").
        TaoNotificationActionRouter.handler = { action, request in
            // docs/client.md "Several accounts": in the account it came for, without switching to it.
            await accounts.model(of: request)?.handleNotificationAction(action, request: request, isLocked: false)
        }
    }

    var body: some Scene {
        WindowGroup(id: TaoWindowIdentifiers.main) {
            ContentView(model: model, appDelegate: appDelegate)
                // Another account is another view: nothing of the one that was shown stays in its state.
                .id(model.scope.slot)
                .background(TaoAccountSessions(host: accounts))
                .modifier(TaoAccountsPresentations(host: accounts))
                // docs/protocol.md "Calls": the call card floats over the whole window while a call is on,
                // whichever account is shown under it.
                .overlay(alignment: .top) { TaoAccountCallCard(host: accounts) }
                .modifier(TaoMessageFontSizeReader())
                .taoAppearanceRoot()
                .environment(\.taoScope, model.scope)
                // docs/client-ui.md §4.9.1: YouTube links open the player (one main window hosts it).
                .taoYouTubePlayerHost()
                .onAppear {
                    appDelegate.attach(accounts: accounts)
                }
                .onOpenURL { url in
                    appDelegate.attach(accounts: accounts)
                    accounts.open(url)
                }
        }
        .defaultSize(width: 1100, height: 720)
        // Every custom shortcut becomes a visible menu item (design-spec §5.1.1). ⌘N stays the
        // native New Window item of this WindowGroup (M-KB-09 / M-APP-07 PRESERVE).
        .commands {
            TaoCommands(model: model)
            TaoAccountCommands(host: accounts)
        }

        Window("Thread", id: TaoWindowIdentifiers.thread) {
            // Its own monitor instance (spec §5.1.3) is attached inside `ThreadWindowView`, next to
            // the composer and the drop target it feeds (M5; M1 → M5 carried requirement).
            ThreadWindowView(model: model)
                .id(model.scope.slot)
                .modifier(TaoMessageFontSizeReader())
                .taoAppearanceRoot()
                .environment(\.taoScope, model.scope)
                // §4.21: the Thread window is a hosting surface of its own, so feedback raised while
                // it is key is visible without going back to the main window.
                .taoToastHost(model: model)
                // §3.8: whichever root appears last wins, and a detached Thread window is still a
                // door back to the main window for a notification tap.
                .taoMainWindowOpener(appDelegate: appDelegate)
        }
        .defaultSize(width: 460, height: 700)
        .restorationBehavior(.disabled)

        // An open Mini App: a window per app, resizable, its size kept (`TaoMiniAppWindow`). Not restored at
        // launch — its launch ticket is single-use and short-lived.
        WindowGroup("Mini App", id: TaoWindowIdentifiers.miniApp, for: TaoMiniAppWindowRequest.self) { $request in
            // The app belongs to the account it was opened in, whichever is shown now.
            if let request, let model = accounts.model(slot: request.slot) {
                TaoMiniAppWindow(model: model, request: request)
                    .modifier(TaoMessageFontSizeReader())
                    .taoAppearanceRoot()
                .environment(\.taoScope, model.scope)
                    .taoMainWindowOpener(appDelegate: appDelegate)
            }
        }
        .defaultSize(width: 980, height: 820)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)

        Settings {
            TaoSettingsView(model: model)
                .id(model.scope.slot)
                .taoAppearanceRoot()
                .environment(\.taoScope, model.scope)
                .taoMainWindowOpener(appDelegate: appDelegate)
        }
    }
}

/// Registers this scene's `openWindow` action with the app delegate (§3.8): a notification tapped
/// with every main window closed has to be able to open one. Last root to appear wins.
private struct TaoMainWindowOpener: ViewModifier {
    let appDelegate: TaoAppDelegate
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear {
            appDelegate.openMainWindow = { openWindow(id: TaoWindowIdentifiers.main) }
        }
    }
}

extension View {
    func taoMainWindowOpener(appDelegate: TaoAppDelegate) -> some View {
        modifier(TaoMainWindowOpener(appDelegate: appDelegate))
    }
}

@MainActor
final class TaoAppDelegate: NSObject, NSApplicationDelegate {
    weak var accounts: TaoAccountsHost?
    private var model: TaoClientModel? { accounts?.shown }

    /// §3.8: opens a main window when a notification arrives and none is on screen. Registered by
    /// every scene root from its own `@Environment(\.openWindow)`.
    var openMainWindow: (() -> Void)?

    /// The main windows that exist right now, registered through `TaoHostWindowReader` (§5.1.3) and
    /// held weakly, so a closed window drops out by itself.
    private let mainWindows = NSHashTable<NSWindow>.weakObjects()

    /// N-01 cold launch: a notification tapped before the model is attached waits here and is
    /// replayed by `attach(model:)`. Only the **last** response is kept — an older tap is stale.
    private var pendingResponse: UNNotificationRequest?
    #if DEBUG
    /// `-TaoSDemoNotification <name>`: the same buffer, for the synthetic response demo mode posts
    /// before any window exists (Appendix A).
    private var pendingDemoNotificationName: String?
    #endif

    func applicationWillFinishLaunching(_ notification: Notification) {
        #if DEBUG
        // Demo mode only: `-TaoSDemoAppearance light|dark` pins the look before any window appears.
        if let appearance = TaoClientLaunchEnvironment.current.demoOptions?.appearance {
            NSApp.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
            TaoAppearanceApplier.isPinned = true
        }
        // The synthetic response is raised here, before the model exists, which is the whole point
        // of the buffer (plan §3.2 M6 "delivers a synthetic notification response through the
        // delegate path **before** the model is attached").
        pendingDemoNotificationName = TaoClientLaunchEnvironment.current.demoOptions?.notificationContactName
        #endif
        // §2.10: Light / Dark / System before the first window appears.
        TaoAppearanceApplier.apply(TaoThemeStore.shared.settings.mode)
        // Right-clicking any link inside selectable markdown offers Copy Link Address & Open Link.
        TaoMacLinkContextMenu.install()
        // §7.0 item 5: the delegate is in place before launching finishes, so a tap that woke the
        // app is delivered rather than dropped. A hermetic launch shares its bundle id with the
        // owner's installed TaoS and never registers for anything (plan §0.3).
        guard !TaoClientLaunchEnvironment.current.isHermetic else { return }
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().setNotificationCategories(TaoNotificationCategories.all())
    }

    /// The main window's root calls this on appear and on every `taos://` open (M-APP-01 PRESERVE:
    /// the model is held weakly and assigned by the first window that appears). Whatever a
    /// notification buffered while there was no model is replayed here.
    func attach(accounts: TaoAccountsHost) {
        let isNew = self.accounts !== accounts
        self.accounts = accounts
        let model = accounts.shown
        TaoMacCallWindow.shared.attach(accounts: accounts)
        model.updateDockBadge()
        // G-09: a new model starts out "active"; it learns at once whether anyone is at the Mac.
        if isNew { lastAttending = nil }
        updateAttention()
        replayPendingNotification()
    }

    private func replayPendingNotification() {
        guard let model else { return }
        if let response = pendingResponse {
            pendingResponse = nil
            openChat(of: response)
        }
        #if DEBUG
        if let name = pendingDemoNotificationName {
            pendingDemoNotificationName = nil
            model.openDemoNotificationChat(named: name)
        }
        #endif
    }

    /// The account it came for comes to the screen, then the chat. One whose account is not known only
    /// opens the app.
    private func openChat(of request: UNNotificationRequest) {
        guard let accounts, let model = accounts.model(of: request),
              let accountID = Self.senderAccountID(of: request.content) else { return }
        accounts.activate(model.scope.slot)
        model.openChat(accountID: accountID, messageTransportID: request.content.userInfo["message_id"] as? String)
    }

    // MARK: - Windows (§3.8, §5.1.7)

    func registerMainWindow(_ window: NSWindow?) {
        guard let window else { return }
        mainWindows.add(window)
        updateMainWindowKeyState()
        updateAttention()
    }

    /// Whether a registered main window is key — the third condition of the N-02 truth table.
    func updateMainWindowKeyState() {
        let isKey = mainWindows.allObjects.contains { $0.isKeyWindow }
        model?.setMainWindowKey(isKey)
    }

    /// Brings the app forward for a notification tap, opening a main window if none is visible.
    private func activateForNotification() {
        NSApp.activate()
        guard !mainWindows.allObjects.contains(where: { $0.isVisible }) else { return }
        openMainWindow?()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // readme "Updates (macOS)": a release build looks for updates; any other build stays off.
        TaoAppUpdater.shared.start()
        attentionMonitor.start()
    }

    // MARK: - App activity (G-09)

    /// Watches the lock screen, the displays, the screen saver, the main windows and the idle clock.
    private lazy var attentionMonitor = TaoMacAttentionMonitor { [weak self] in self?.updateAttention() }

    /// What the model was last told; nil until it has been told anything.
    private var lastAttending: Bool?

    /// G-09 "Someone at the Mac": the app in front is not enough — a locked screen, a sleeping
    /// display, the screen saver, a hidden or covered window or two minutes without input mean
    /// nobody is reading, and the open chat must not be marked read nor its sender told it was.
    /// A hermetic launch (the test host, a demo capture) keeps the old rule: the app in front.
    private func isAttending() -> Bool {
        guard NSApp.isActive else { return false }
        if TaoClientLaunchEnvironment.current.isHermetic { return true }
        let session = TaoMacAttention.sessionState()
        return TaoMacAttention.isAttending(TaoMacAttentionSignals(
            appIsActive: true,
            screenIsLocked: session.locked,
            sessionIsOnConsole: session.onConsole,
            displayIsAsleep: TaoMacAttention.displayIsAsleep(),
            screenSaverIsRunning: attentionMonitor.screenSaverIsRunning,
            mainWindowIsVisible: mainWindows.allObjects.contains(where: TaoMacAttention.isVisible),
            secondsSinceInput: TaoMacAttention.secondsSinceInput()
        ))
    }

    /// Tells the model when the answer changes: coming back reads the open chat exactly as
    /// bringing the app forward does; going away is the app going away. `activation` passes an
    /// activation on even when nothing changed — the app came forward, and that refreshes.
    private func updateAttention(activation: Bool = false) {
        let attending = isAttending()
        defer { lastAttending = attending }
        guard let accounts else { return }
        for model in accounts.running {
            if attending {
                if activation || lastAttending != true { model.applicationDidBecomeActive() }
            } else if lastAttending != false {
                model.applicationDidResignActive()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        updateMainWindowKeyState()
        updateAttention(activation: true)
    }

    func applicationDidResignActive(_ notification: Notification) {
        model?.setMainWindowKey(false)
        updateAttention()
    }

    func applicationWillTerminate(_ notification: Notification) {
        for model in accounts?.running ?? [] { model.flushSnapshot() }
    }

    // MARK: - APNs (M-NOTIF-01, unchanged)

    func application(
        _ application: NSApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        // One token for the app, with each account's own tag on its own server.
        for model in accounts?.models ?? [] { model.didRegisterForRemoteNotifications(deviceToken: deviceToken) }
    }

    func application(
        _ application: NSApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        for model in accounts?.models ?? [] { model.didFailToRegisterForRemoteNotifications(error: error) }
    }
}

// MARK: - Notification delegate (N-01…N-03, §3.8)

extension TaoAppDelegate: UNUserNotificationCenterDelegate {
    /// N-02: the banner of the chat that is already in front is suppressed; every other one is shown.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let accountID = Self.senderAccountID(of: notification.request.content)
        let author = notification.request.content.userInfo["sender_account_id"] as? String
        return await MainActor.run {
            // docs/client.md "Account spaces": a push for an account that left shows nothing.
            if TaoAccountsHost.isGone(notification.request.content.userInfo) { return [] }
            guard let accountID, let model = accounts?.model(of: notification.request) else { return [.banner, .list, .sound] }
            // docs/client.md "Frozen accounts": nothing shows for a frozen account.
            if model.frozenNotice != nil { return [] }
            // docs/client.md "Blocking and reporting": nothing shows for someone this account blocked.
            if let author, model.isBlocked(author) { return [] }
            // docs/client.md "Muted chats": the push may have left the broker just before the mute.
            if model.isSilenced(TaoNotificationSubject(userInfo: notification.request.content.userInfo)) { return [] }
            return model.presentationOptions(forSender: accountID)
        }
    }

    /// N-01: a tap opens that sender's chat and, when the payload names a message, scrolls to it.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content
        if let action = TaoNotificationAction(response) {
            guard await !TaoAccountsHost.isGone(content.userInfo) else { return }
            await TaoNotificationActionRouter.handler?(action, response.notification.request)
            return
        }
        guard TaoNotificationAction.isTap(response.actionIdentifier) else { return }
        let request = response.notification.request
        await MainActor.run {
            activateForNotification()
            guard !TaoAccountsHost.isGone(content.userInfo) else { return }
            guard accounts != nil else {
                // Cold launch: the accounts are attached by the first window's `onAppear`, which replays.
                pendingResponse = request
                return
            }
            openChat(of: request)
        }
    }

    /// The push payload's sender key (`sender_account_id`), kept verbatim from the server's alerts —
    /// or We's id for a message of We, the server's shared chat, which is the chat to open.
    private nonisolated static func senderAccountID(of content: UNNotificationContent) -> String? {
        // docs/client.md "System messages": a system message opens the Server feed.
        if content.userInfo["kind"] as? String == TaoSystemMessageText.kind {
            return TaoSystemFeed.chatID
        }
        if content.userInfo["chat_id"] as? String == TaoWe.chatID {
            return TaoWe.chatID
        }
        // docs/group-chats.md §6.2: a group's push opens the group.
        if let chat = content.userInfo["chat_id"] as? String, TaoGroups.isGroupID(chat) {
            return chat
        }
        if let value = content.userInfo["sender_account_id"] as? String, !value.isEmpty {
            return value
        }
        // The alerts group by chat, so the thread id is the fallback when the payload is older.
        let threadIdentifier = content.threadIdentifier
        guard threadIdentifier.hasPrefix("taos-") else { return nil }
        return String(threadIdentifier.dropFirst("taos-".count)).nilIfEmpty
    }
}
