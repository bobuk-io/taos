//
//  TaoSiOSApp.swift
//  TaoSiOS
//
//  Created for the iPhone and iPad client.
//

import SwiftUI
import UIKit

@main
struct TaoSiOSApp: App {
    @UIApplicationDelegateAdaptor(TaoIOSAppDelegate.self) private var appDelegate
    /// Built in `init`, after the hermetic URL protocol: unlike `@StateObject`, `@State` evaluates
    /// its initial value eagerly, when the `App` struct is created.
    @State private var accounts: TaoAccountsHost

    private var model: TaoIOSModel { accounts.shown }

    init() {
        // Before any view can build a `TaoServerClient` of its own or a markdown image can start
        // loading: a hermetic launch claims `URLSession.shared` and fails every request locally.
        // The Mac has had this backstop since 0b; iOS had only call-site guards (final audit).
        TaoIOSHermeticURLProtocol.installIfHermetic(TaoIOSLaunchEnvironment.isHermetic)
        // docs/client.md "Account spaces": the one place that says which keys, folders and settings.
        let accounts = TaoAccountsHost(places: TaoIOSLaunchEnvironment.isHermetic ? .hermetic() : .system())
        TaoAccountsHost.current = accounts
        accounts.start()
        #if DEBUG
        accounts.installDemoAccounts()
        #endif
        _accounts = State(initialValue: accounts)
        TaoYouTubePresenter.shared.scope = accounts.shown.scope
        // A `taos://` link tapped in a message comes here, never through the system.
        TaoAppLinkRouter.handler = { url in accounts.open(url) }
        // An action of a notification may start the app in the background, without a scene.
        TaoNotificationActionRouter.handler = { action, request in
            let endBackgroundTime = TaoIOSBackgroundTime().begin(onExpiration: {})
            defer { endBackgroundTime?() }
            // docs/client.md "Several accounts": in the account it came for, without switching to it.
            await accounts.model(of: request)?.handleNotificationAction(
                action, request: request, isLocked: TaoIOSAppLock.shared.isDueForNotificationAction()
            )
        }
        // docs/client.md "App lock": locked from the cold start when there is an account, watching
        // the app's transitions before the first scene becomes active.
        TaoIOSAppLock.shared.setHasAccount(accounts.models.contains(where: \.hasAccountForAppLock))
    }

    var body: some Scene {
        WindowGroup {
            TaoIOSContentView(model: model)
                // Another account is another view: nothing of the one that was shown stays in its state.
                .id(model.scope.slot)
                .background(TaoAccountSessions(host: accounts))
                .modifier(TaoAccountsPresentations(host: accounts))
                // docs/protocol.md "Calls": the call screen covers the app while a call is on, whichever
                // account is shown under it; the shield below and the lock's own window cover it.
                .overlay { TaoIOSAccountCallScreen(host: accounts) }
                // §2.10: Light / Dark / System on every scene and a theme's tint.
                .taoAppearanceRoot()
                .environment(\.taoScope, model.scope)
                // docs/client-ui.md §4.9.1: YouTube links open the player.
                .taoYouTubePlayerHost()
                .overlay {
                    // The first frame, before the lock window is up, shows no content either.
                    if TaoIOSAppLock.shared.coversContent {
                        TaoIOSLockView(lock: TaoIOSAppLock.shared, isShieldOnly: true)
                            .accessibilityHidden(true)
                    }
                }
                .onChange(of: accounts.models.contains(where: \.hasAccountForAppLock)) { _, present in
                    TaoIOSAppLock.shared.setHasAccount(present)
                }
                .onAppear {
                    appDelegate.accounts = accounts
                    TaoIOSAppLock.shared.attach()
                    // G-23: every attachment an earlier run materialised for Quick Look or Share is
                    // gone at launch (spec §7.2). Idempotent, so a second window costs nothing.
                    model.purgeTemporaryAttachmentFiles()
                }
                .onOpenURL { url in
                    appDelegate.accounts = accounts
                    // `taos://` links (invitation, transfer, contact, share) wait until TaoS is unlocked.
                    TaoIOSAppLock.shared.whenUnlocked { accounts.open(url) }
                }
                #if DEBUG
                .modifier(TaoIOSDemoAppearanceModifier())
                .taoIOSDemoChrome()
                .task {
                    // `-TaoSSelfTest YES`: run the checks and exit (iOS has no test target).
                    await TaoIOSSelfTest.runIfRequested(model: model)
                    // TEMPORARY (performance investigation): `-TaoSPerfLog YES -TaoSPerfOpenChat <id>`
                    // opens one chat a beat after launch, so opening it can be timed the same way twice.
                    if TaoIOSPerf.isEnabled,
                       let contactID = UserDefaults.standard.string(forKey: "TaoSPerfOpenChat"),
                       !contactID.isEmpty {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        print("PERF opening chat \(contactID)")
                        fflush(stdout)
                        TaoIOSPerf.shared.flush()
                        let started = DispatchTime.now().uptimeNanoseconds
                        model.navigate(to: .chat(contactID: contactID, messageID: nil))
                        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                        print("PERF navigate returned in \(Int(elapsed))ms")
                        fflush(stdout)
                    }
                }
                #endif
        }
    }
}

@MainActor
final class TaoIOSAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Assigned by the scene root on appear / on an incoming URL. Until then a tapped notification
    /// has nowhere to go, which is what `pendingResponse` below is for (spec §3.8 "Cold launch").
    weak var accounts: TaoAccountsHost? {
        didSet { replayPendingResponseIfPossible() }
    }

    /// The response of a cold launch: the delegate is called before SwiftUI has built the scene, so
    /// the tap is held here and replayed the moment the model is attached (N-01).
    private var pendingResponse: UNNotificationRequest?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // A hermetic launch (DEBUG demo mode, an XCTest host) never becomes the notification
        // delegate: it must not receive, present or clear the owner's notifications (plan §0.3).
        guard !TaoIOSLaunchEnvironment.isHermetic else { return true }
        UNUserNotificationCenter.current().delegate = self
        // A message notification's stand-in when the system hides previews and its actions
        // (docs/client.md "Notifications"); the extension puts every message in one of these.
        UNUserNotificationCenter.current().setNotificationCategories(TaoNotificationCategories.all())
        // docs/protocol.md "Calls": CallKit and PushKit before any VoIP push can arrive.
        TaoIOSCallCenter.shared.start()
        return true
    }

    // MARK: UNUserNotificationCenterDelegate (N-01, N-02)

    /// N-02: a banner for the chat that is already on screen is not shown at all.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        // docs/client.md "Account spaces": a push for an account that left shows nothing.
        if TaoAccountsHost.isGone(notification.request.content.userInfo) { return [] }
        guard let model = accounts?.model(of: notification.request),
              let accountID = Self.senderAccountID(notification.request.content.userInfo) else {
            return [.banner, .list, .sound]
        }
        // docs/client.md "Frozen accounts": nothing shows for a frozen account.
        if model.frozenNotice != nil { return [] }
        // docs/client.md "Blocking and reporting": nothing shows for someone this account blocked.
        if let author = Self.stringValue(notification.request.content.userInfo["sender_account_id"]),
           model.isBlocked(author) {
            return []
        }
        // Put back by a refused Mark as Read: listed again, silently.
        if TaoActionNotices.isRestored(notification.request.content.userInfo) { return [.list] }
        // docs/client.md "Muted chats": the push may have left the broker just before the mute.
        if model.isSilenced(TaoNotificationSubject(userInfo: notification.request.content.userInfo)) { return [] }
        return model.presentationOptions(forSender: accountID)
    }

    /// N-01: a tap opens the chat (or the thread) the notification came from.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        if let action = TaoNotificationAction(response) {
            guard !TaoAccountsHost.isGone(userInfo) else { return }
            await TaoNotificationActionRouter.handler?(action, response.notification.request)
            return
        }
        guard TaoNotificationAction.isTap(response.actionIdentifier) else { return }
        guard !TaoAccountsHost.isGone(userInfo) else { return }
        guard accounts != nil else {
            pendingResponse = response.notification.request
            return
        }
        openChat(of: response.notification.request)
    }

    private func replayPendingResponseIfPossible() {
        guard accounts != nil, let pending = pendingResponse else { return }
        pendingResponse = nil
        openChat(of: pending)
    }

    /// The account it came for comes to the screen, then the chat. One whose account is not known only
    /// opens the app.
    private func openChat(of request: UNNotificationRequest) {
        guard let accounts, let model = accounts.model(of: request),
              let accountID = Self.senderAccountID(request.content.userInfo) else { return }
        let transportID = Self.stringValue(request.content.userInfo["message_id"])
        TaoIOSAppLock.shared.whenUnlocked { [weak model] in
            guard let model else { return }
            accounts.activate(model.scope.slot)
            model.handleNotificationResponse(senderAccountID: accountID, messageTransportID: transportID)
        }
    }

    /// The two keys the broker puts in every message push (`Server/src/apns.rs`) — and We's id for a
    /// message of We, the server's shared chat (`chat_id`), which is the chat to open.
    private static func senderAccountID(_ userInfo: [AnyHashable: Any]) -> String? {
        // docs/client.md "System messages": a system push opens the Server feed.
        if stringValue(userInfo["kind"]) == TaoSystemMessageText.kind {
            return TaoSystemFeed.chatID
        }
        if stringValue(userInfo["chat_id"]) == TaoWe.chatID {
            return TaoWe.chatID
        }
        // docs/group-chats.md §6.2: a group's push opens the group.
        if let chat = stringValue(userInfo["chat_id"]), TaoGroups.isGroupID(chat) {
            return chat
        }
        return stringValue(userInfo["sender_account_id"])
    }

    private static func stringValue(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        // One token for the app, with each account's own tag on its own server.
        for model in accounts?.models ?? [] { model.didRegisterForRemoteNotifications(deviceToken: deviceToken) }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        for model in accounts?.models ?? [] { model.didFailToRegisterForRemoteNotifications(error: error) }
    }

    #if DEBUG
    /// DEBUG only, and only `-TaoSDemoOrientation` ever narrows this: without the flag the answer is
    /// exactly what Info.plist declares, so a normal launch rotates as it always has. The flag needs
    /// it because the system rotates straight back when the app still supports the other orientations.
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        TaoIOSDemoDirector.supportedOrientations(for: window?.traitCollection.userInterfaceIdiom ?? UIDevice.current.userInterfaceIdiom)
    }
    #endif
}

#if DEBUG
/// DEBUG demo mode only (`-TaoSDemoMode YES -TaoSDemoAppearance light|dark`): forces the appearance
/// on the root view and on the window itself, so sheets and system chrome follow. Any other launch,
/// demo mode without the argument included, gets the content back untouched.
private struct TaoIOSDemoAppearanceModifier: ViewModifier {
    private let colorScheme: ColorScheme? = TaoIOSDemoLaunchOptions.current?.appearance.map { appearance in
        appearance == .dark ? .dark : .light
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if let colorScheme {
            content
                .preferredColorScheme(colorScheme)
                .onAppear {
                    let style: UIUserInterfaceStyle = colorScheme == .dark ? .dark : .light
                    for case let windowScene as UIWindowScene in UIApplication.shared.connectedScenes {
                        for window in windowScene.windows {
                            window.overrideUserInterfaceStyle = style
                        }
                    }
                }
        } else {
            content
        }
    }
}
#endif
