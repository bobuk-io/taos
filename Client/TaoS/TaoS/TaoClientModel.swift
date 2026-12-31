//
//  TaoClientModel.swift
//  TaoS
//
//  The macOS client model, data types, wire payloads, and snapshot persistence.
//  Split out of ContentView.swift; views live in the other files.
//

import Accessibility
import AppKit
import AVFoundation
import Combine
import CoreAudio
import CoreImage.CIFilterBuiltins
import CryptoKit
import PhotosUI
import Speech
import SwiftUI
import Textual
import UniformTypeIdentifiers
import UserNotifications

/// How this process was launched. Decided once, before the model can touch the Keychain, the
/// snapshot file, audio hardware, or the network.
///
/// A *hermetic* launch (the unit-test host, or DEBUG demo mode) never reads or writes the Keychain
/// or `client-state.json`, never registers, syncs, or polls, never asks for notification,
/// microphone, or speech permission, and every request helper throws before a socket is opened.
nonisolated enum TaoClientLaunchEnvironment: Sendable {
    /// A normal launch: real identity, persistence, and network. None of the guards apply.
    case standard
    /// The app is hosting the unit-test bundle (an `XCTest…` variable is set), or a UI test or
    /// script asked for a hermetic launch with `-TaoSTestHost YES` or `TAOS_HERMETIC=1`.
    /// Hermetic, and the model stays empty.
    case testHost
    /// A demo-mode marker was present, but demo mode did not start. Causes: a Release build (demo
    /// mode is compiled out), a misspelled flag (`--TaoSDemoMode`, `-TaoSDemo`), `-TaoSDemoMode NO`,
    /// or a `TaoSDemo…` environment variable passed where a launch argument belongs. The launch
    /// fails closed instead of quietly running against the real identity: it is hermetic and
    /// empty, and the reason goes to stderr and the status line.
    case demoUnavailable(reason: String)
    #if DEBUG
    /// `-TaoSDemoMode YES` (DEBUG builds only). Hermetic, plus in-memory sample data.
    case demo(TaoDemoOptions)
    #endif

    static let current = detect()

    /// A server URL that no URL loading system handles, so even view code that builds its own
    /// `TaoServerClient` from `serverURL` (Settings > Server) fails locally without a DNS lookup.
    static let offlineServerURL = "taos-offline://demo.invalid"

    var isHermetic: Bool {
        if case .standard = self {
            return false
        }
        return true
    }

    /// Used in status lines, e.g. "Voice recording is disabled in demo mode."
    var hermeticName: String {
        switch self {
        case .standard:
            return "this build"
        case .testHost:
            return "the test host"
        case .demoUnavailable:
            return "this hermetic launch"
        #if DEBUG
        case .demo:
            return "demo mode"
        #endif
        }
    }

    /// The first value of `deviceLabel`. `ProcessInfo.hostName` can block on a DNS lookup and would
    /// put the real host name into screenshots, so a hermetic launch never asks for it.
    var initialDeviceLabel: String {
        switch self {
        case .standard:
            return ProcessInfo.processInfo.hostName
        case .testHost:
            return "TaoS Test Host"
        case .demoUnavailable:
            return "TaoS Hermetic Launch"
        #if DEBUG
        case .demo:
            return TaoDemoSeed.ownDeviceLabel
        #endif
        }
    }

    #if DEBUG
    var demoOptions: TaoDemoOptions? {
        if case .demo(let options) = self {
            return options
        }
        return nil
    }
    #endif

    private static func detect(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = Array(CommandLine.arguments.dropFirst()),
        defaults: UserDefaults = .standard
    ) -> TaoClientLaunchEnvironment {
        // The test host wins so unit tests never get seed data, even with a stray demo default.
        if isXCTestHost(environment)
            || hermeticLaunchRequested(environment: environment, arguments: arguments, defaults: defaults) {
            return .testHost
        }
        #if DEBUG
        if let options = TaoDemoOptions.fromLaunchArguments(defaults) {
            return .demo(options)
        }
        #endif
        if let marker = demoRequestMarker(environment: environment, arguments: arguments, defaults: defaults) {
            #if DEBUG
            let reason = "Demo mode did not start (\(marker)); launch with -TaoSDemoMode YES. "
                + "Running hermetic with no data: no Keychain, no saved state, no network."
            #else
            let reason = "Demo mode is not available in this build (\(marker)). "
                + "Running hermetic with no data: no Keychain, no saved state, no network."
            #endif
            fputs("TaoS: \(reason)\n", stderr)
            return .demoUnavailable(reason: reason)
        }
        return .standard
    }

    /// XCTest hands the host app its configuration through several variables, and newer launch
    /// flows set some of them without the others, so any `XCTest…` variable (or the injected test
    /// bundle loader) marks the unit-test host. Outside XCTest none of them is set.
    private static func isXCTestHost(_ environment: [String: String]) -> Bool {
        if environment.keys.contains(where: { $0.hasPrefix("XCTest") }) {
            return true
        }
        return ["DYLD_INSERT_LIBRARIES", "__XPC_DYLD_INSERT_LIBRARIES"].contains { key in
            environment[key]?.contains("libXCTestBundleInject") == true
        }
    }

    /// `XCUIApplication` does not give the app it launches the XCTest variables, so UI tests (and
    /// scripts) opt in explicitly with `-TaoSTestHost YES` or `TAOS_HERMETIC=1`. Any spelling or
    /// value counts, so a typo or a `NO` fails closed.
    private static func hermeticLaunchRequested(
        environment: [String: String],
        arguments: [String],
        defaults: UserDefaults
    ) -> Bool {
        let markers: Set<String> = ["taostesthost", "taoshermetic"]
        return arguments.contains { isFlag($0) && markers.contains(normalizedMarker($0)) }
            || environment.keys.contains { markers.contains(normalizedMarker($0)) }
            || argumentDomainValue(forKey: "TaoSTestHost", defaults: defaults) != nil
    }

    /// Anything that looks like an attempt to start demo mode. Checked only after demo mode itself
    /// failed to start, so it never changes a launch that carries no such marker.
    private static func demoRequestMarker(
        environment: [String: String],
        arguments: [String],
        defaults: UserDefaults
    ) -> String? {
        // A **flag**, so every misspelling `.demoUnavailable` exists to catch still matches
        // (`-TaoSDemo`, `--TaoSDemoMode`, `-TaoSDemoRoute` without the mode flag, `--TaoS_Demo-Mode`).
        if let argument = arguments.first(where: { isFlag($0) && normalizedMarker($0).hasPrefix("taosdemo") }) {
            return "launch argument \(argument)"
        }
        // Environment **names** are matched exactly, against the demo flags that exist: an unrelated
        // variable of the owner's that happens to start with the same letters is not a demo request.
        if let key = environment.keys.sorted().first(where: { demoFlagNames.contains(normalizedMarker($0)) }) {
            return "environment variable \(key)"
        }
        if argumentDomainValue(forKey: "TaoSDemoMode", defaults: defaults) != nil {
            return "TaoSDemoMode default"
        }
        return nil
    }

    /// Every `-TaoSDemo…` flag `TaoDemoOptions` reads, normalised. Kept here rather than next to the
    /// parser because the parser is `#if DEBUG` and this check runs in Release too.
    private static let demoFlagNames: Set<String> = [
        "taosdemo", "taosdemoappearance", "taosdemochat", "taosdemocomposer", "taosdemodrop",
        "taosdemoerror", "taosdemoinspector", "taosdemolegacychrome", "taosdemomode",
        "taosdemonotification", "taosdemoorientation", "taosdemoroute", "taosdemoscenario",
        "taosdemoscreen", "taosdemostage", "taosdemostress", "taosdemowindowsize",
    ]

    /// A launch **argument**, not the value of one. Matching used to run over every argv token, so
    /// `--server taos-hermetic.example.com` (a value) made a shipped launch hermetic and empty.
    private static func isFlag(_ token: String) -> Bool {
        token.hasPrefix("-")
    }

    /// Only the volatile **argument** domain, which is where `-Key value` lands.
    /// `defaults.object(forKey:)` also searches the persistent and global domains, so a stale
    /// preference on the machine could otherwise brick every launch of the shipped app.
    private static func argumentDomainValue(forKey key: String, defaults: UserDefaults) -> Any? {
        defaults.volatileDomain(forName: UserDefaults.argumentDomain)[key]
    }

    /// `--TaoS_Demo-Mode`, `—TaoSDemoMode` and `TAOS_DEMO_MODE` all become `taosdemomode`.
    private static func normalizedMarker(_ token: String) -> String {
        String(token.drop { !$0.isLetter && !$0.isNumber })
            .lowercased()
            .filter { $0 != "_" && $0 != "-" }
    }
}

/// Process-wide network backstop for hermetic launches. The model's request helpers already throw,
/// but view code can build its own `TaoServerClient` (Settings > Server), and markdown images load
/// through `URLSession.shared`. Once registered, this protocol claims every request made through
/// the shared session (and `Data(contentsOf:)`) and fails it before a DNS lookup or a socket.
/// `data:` and `file:` URLs never leave the machine, so the system still handles them.
/// Sessions with their own configuration ignore registered protocols. The one such session in the
/// app, Textual's image loader, gets an offline loader from the views instead.
nonisolated final class TaoHermeticURLProtocol: URLProtocol {
    private static let registration: Void = {
        URLProtocol.registerClass(TaoHermeticURLProtocol.self)
        TaoAPISession.register(TaoHermeticURLProtocol.self)
    }()

    /// Idempotent. Does nothing for a standard launch.
    static func installIfHermetic(_ launchEnvironment: TaoClientLaunchEnvironment = .current) {
        guard launchEnvironment.isHermetic else { return }
        _ = registration
    }

    override class func canInit(with request: URLRequest) -> Bool {
        let scheme = request.url?.scheme?.lowercased()
        return scheme != "data" && scheme != "file"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let message = "Network is disabled in \(TaoClientLaunchEnvironment.current.hermeticName)."
        client?.urlProtocol(
            self,
            didFailWithError: URLError(.notConnectedToInternet, userInfo: [NSLocalizedDescriptionKey: message])
        )
    }

    override func stopLoading() {}
}

#if DEBUG
/// Options for DEBUG demo mode, read from launch arguments (spec §11, plan Appendix A):
///
///     -TaoSDemoMode YES                     required; everything else is optional
///     -TaoSDemoScenario family|bots|empty|offline|onboarding        default family
///     -TaoSDemoRoute chat:Mom               alias -TaoSDemoScreen; legacy -TaoSDemoChat Mom
///     -TaoSDemoComposer idle|typing|staged|editing|recording|toggled
///     -TaoSDemoError "Pin failed: ..."      an error message the UI reports
///     -TaoSDemoInspector info|thread
///     -TaoSDemoStage hover|reactionPopover|selectText|dropTarget|sendItems
///     -TaoSDemoNotification Mom             a synthetic notification response for that chat
///     -TaoSDemoStress YES                   the Assistant streams a delta every 300 ms for 60 s
///     -TaoSDemoAppearance light|dark        force the app appearance
///     -TaoSDemoWindowSize 1280x800          main-window content size
///
/// Every flag is parsed and kept even when the step that consumes it has not landed yet;
/// `TaoDemoDirector` reports the unconsumed and the misspelled ones on stderr, so a screenshot
/// script fails loudly instead of capturing the wrong screen.
///
/// `-Key value` arguments live in UserDefaults' volatile argument domain, so reading them never
/// persists anything.
nonisolated struct TaoDemoOptions: Sendable {
    enum Scenario: String, Sendable, CaseIterable {
        /// Family and bot chats covering every message state.
        case family
        /// The family chats, but the Assistant's newest message is an empty stream (typing bubble).
        case bots
        /// An account with no contacts.
        case empty
        /// The family chats while the connection is down and reconnecting.
        case offline
        /// No account yet (iOS shows Welcome; macOS has no onboarding and behaves as `empty`).
        case onboarding
    }

    enum Appearance: String, Sendable, CaseIterable {
        case light
        case dark
    }

    enum Composer: String, Sendable, CaseIterable {
        case idle
        case typing
        case staged
        case editing
        case recording
        case toggled
    }

    enum Inspector: String, Sendable, CaseIterable {
        case info
        case thread
    }

    enum Stage: String, Sendable, CaseIterable {
        case hover
        case reactionPopover
        case selectText
        case dropTarget
        case sendItems
        /// M3 fix round: parks the open chat on its markdown **table** message, which otherwise sits
        /// above the viewport in a chat that opens at the latest message — the §4.9 table styling had
        /// no shot that actually showed it.
        case table
        /// M6: the sidebar's startup-sync placeholder (§4.3.2 "States"). An empty roster plus a sync
        /// that has not finished is the only state that draws the six skeleton rows, and no scenario
        /// produced it — M1 could only review the code (M1 reviewer's note).
        case skeleton
        /// The header's Threads popover (§4.7.2) held open on the open chat.
        case threads
        /// docs/client-ui.md §4.19.1: the call card mid-call with the first person of the cast, and
        /// the same card ringing.
        case call
        case callIncoming
        /// A video call (docs/client-ui.md §4.19.2) with drawn pictures: `TaoCallVideoDemoStage`.
        case callVideo
        case callVideoCalling
        case callVideoIncoming
        case callVideoOff
        case callVideoPaused
        /// The call card mid-call on a Mac whose microphone access is off (§4.19.1).
        case callNoMicrophone
        /// A call with the Assistant as a talking agent —
        /// speaking, its captions, and four things it showed (a photo, a PDF, a link, a card).
        case callAgent
        /// docs/client.md "Muted chats": the first two people's chats are muted, one by the server
        /// admin for good, one until morning.
        case muted
        /// The same call over: the Assistant's chat with what it showed and its summary card.
        case callSummary
        /// docs/group-chats.md §6.3: Group Info opens on the card of its first member who is not a
        /// contact (the demo's Aunt Olga): the safety code with its QR. A screenshot cannot click a row.
        case memberCard
        /// docs/client-ui.md §4.10.1: the open chat's focus editor (⌘E) on a sample draft, in the
        /// settings the `-taos.focusEditor.*` launch arguments give.
        case focusEditor
        /// Settings › Appearance scrolled to its end, where the Focus Editor section is.
        case focusEditorSettings
        /// Settings › Appearance scrolled to the custom colours' rows (§2.10 "Custom colours"; turn
        /// them on with `-taos.appearance.custom`).
        case customColours
        /// The same with "Use another theme…" open.
        case customColoursPicker
    }

    /// A `-TaoSDemoRoute` value. Every route of Appendix A parses today; which ones the director can
    /// actually apply is a separate question (`TaoDemoDirector.supportedRoutes`).
    enum Route: Equatable, Sendable {
        case chats
        case contacts
        case newChat
        /// `newgroup` — the admin's New Group sheet (docs/group-chats.md §6.4).
        case newGroup
        case addContact
        case myQR
        /// `settings` or `settings:<tab or destination>`.
        case settings(String?)
        case search(String)
        case chat(String)
        case thread(String)
        case info(String)
        case viewer(String)
        case walkie(String)
        case onboarding(String)
        /// `window:thread` — the detached Thread window.
        case threadWindow
        /// `gallery` or `gallery:<section>` — the whole design-system page, or one section of it at
        /// natural scale (a phone screen cannot show the whole page and stay readable).
        case gallery(String?)

        /// How the route was spelled on the command line, for the director's report.
        var label: String {
            switch self {
            case .chats: return "chats"
            case .contacts: return "contacts"
            case .newChat: return "newchat"
            case .newGroup: return "newgroup"
            case .addContact: return "addcontact"
            case .myQR: return "myqr"
            case .settings(let destination): return destination.map { "settings:\($0)" } ?? "settings"
            case .search(let query): return "search:\(query)"
            case .chat(let name): return "chat:\(name)"
            case .thread(let name): return "thread:\(name)"
            case .info(let name): return "info:\(name)"
            case .viewer(let name): return "viewer:\(name)"
            case .walkie(let name): return "walkie:\(name)"
            case .onboarding(let page): return "onboarding:\(page)"
            case .threadWindow: return "window:thread"
            case .gallery(let section): return section.map { "gallery:\($0)" } ?? "gallery"
            }
        }

        /// The chat a route opens, if it names one.
        var contactName: String? {
            switch self {
            case .chat(let name), .thread(let name), .info(let name), .viewer(let name), .walkie(let name):
                return name
            default:
                return nil
            }
        }
    }

    struct WindowSize: Equatable, Sendable {
        var width: Double
        var height: Double
    }

    var scenario: Scenario = .family
    var route: Route?
    var composer: Composer?
    var errorMessage: String?
    var inspector: Inspector?
    var stage: Stage?
    /// `-TaoSDemoNotification <contact name>`: a synthetic notification response (M6).
    var notificationContactName: String?
    var isStress = false
    var appearance: Appearance?
    var windowSize: WindowSize?
    /// Every `-TaoSDemo…` value exactly as given, keyed by the flag name without the prefix
    /// ("Scenario", "Route", "Composer", …). The director reports the values it could not parse and
    /// the ones no step consumes yet.
    var rawValues: [String: String] = [:]

    /// The chat `-TaoSDemoChat`/`chat:` names, resolved against the seeded cast by the director.
    var initialChatName: String? {
        route?.contactName
    }

    /// The three spellings of the route flag, in precedence order: `-TaoSDemoRoute` wins over the
    /// alias `-TaoSDemoScreen`, which wins over the prototype's `-TaoSDemoChat`.
    static let routeFlags = ["Route", "Screen", "Chat"]

    /// Every flag name this parser reads into `rawValues`, keyed without the `-TaoSDemo` prefix.
    static let parsedFlags: [String] = ["Scenario"] + routeFlags + [
        "Composer", "Error", "Inspector", "Stage", "Notification", "Stress", "Appearance", "WindowSize",
    ]

    /// Everything a `-TaoSDemo…` launch argument may legitimately be called on macOS, including the
    /// flags read elsewhere: `Mode` by `TaoClientLaunchEnvironment`, `LegacyChrome` by TaoUI (0c).
    /// The director warns about any other spelling, so a typo cannot silently shoot the wrong screen.
    static let knownFlags: Set<String> = Set(parsedFlags + ["Mode", "LegacyChrome"])

    /// Demo flags that belong to the *other* platform: named rather than rejected, so a shared shot
    /// script that passes one gets a precise line instead of "is not a demo flag".
    static let otherPlatformFlags: Set<String> = ["Orientation"]

    static func fromLaunchArguments(_ defaults: UserDefaults = .standard) -> TaoDemoOptions? {
        fromValues(isDemoMode: defaults.bool(forKey: "TaoSDemoMode")) { defaults.string(forKey: "TaoSDemo" + $0) }
    }

    /// The parser proper, one closure away from `UserDefaults`: the tests pin the grammar through
    /// this seam, so no test run has to create a defaults suite (which would leave a plist behind in
    /// the owner's `~/Library/Preferences`).
    static func fromValues(isDemoMode: Bool, value rawValue: (String) -> String?) -> TaoDemoOptions? {
        guard isDemoMode else { return nil }
        var options = TaoDemoOptions()

        func value(_ key: String) -> String? {
            guard let text = rawValue(key)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty else {
                return nil
            }
            options.rawValues[key] = text
            return text
        }

        if let text = value("Scenario") {
            options.scenario = Scenario(rawValue: text.lowercased()) ?? .family
        }
        // `-TaoSDemoScreen` is the orchestrator's name for the same flag; `-TaoSDemoChat Mom` is the
        // prototype's flag and means `chat:Mom`. All three are read even when an earlier one wins, so
        // each lands in `rawValues` and the director can name the value it dropped.
        let routeText = value("Route")
        let screenText = value("Screen")
        let chatName = value("Chat")
        if let text = routeText ?? screenText {
            options.route = parseRoute(text)
        } else if let chat = chatName {
            options.route = .chat(chat)
        }
        if let text = value("Composer") {
            options.composer = Composer(rawValue: text.lowercased())
        }
        options.errorMessage = value("Error")
        if let text = value("Inspector") {
            options.inspector = Inspector(rawValue: text.lowercased())
        }
        if let text = value("Stage") {
            options.stage = Stage.allCases.first { $0.rawValue.lowercased() == text.lowercased() }
        }
        options.notificationContactName = value("Notification")
        if let text = value("Stress") {
            options.isStress = (text as NSString).boolValue
        }
        if let text = value("Appearance") {
            options.appearance = Appearance(rawValue: text.lowercased())
        }
        if let text = value("WindowSize") {
            options.windowSize = parseWindowSize(text)
        }
        return options
    }

    /// `chat:Mom`, `settings:audio`, `window:thread`, `chats` … Unknown spellings return nil, and
    /// the director names them on stderr.
    static func parseRoute(_ source: String) -> Route? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let head: String
        let argument: String?
        if let colon = trimmed.firstIndex(of: ":") {
            head = String(trimmed[..<colon])
            argument = String(trimmed[trimmed.index(after: colon)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty
        } else {
            head = trimmed
            argument = nil
        }

        switch (head.lowercased(), argument) {
        case ("chats", _): return .chats
        case ("contacts", _): return .contacts
        case ("newchat", _): return .newChat
        case ("newgroup", _): return .newGroup
        case ("addcontact", _): return .addContact
        case ("myqr", _): return .myQR
        case ("gallery", let section): return .gallery(section)
        case ("settings", let destination): return .settings(destination)
        case ("window", .some(let target)) where target.lowercased() == "thread": return .threadWindow
        case ("search", .some(let query)): return .search(query)
        case ("chat", .some(let name)): return .chat(name)
        case ("thread", .some(let name)): return .thread(name)
        case ("info", .some(let name)): return .info(name)
        case ("viewer", .some(let name)): return .viewer(name)
        case ("walkie", .some(let name)): return .walkie(name)
        case ("onboarding", .some(let page)): return .onboarding(page)
        default: return nil
        }
    }

    /// `1280x800` (also `1280X800` and `1280 x 800`).
    static func parseWindowSize(_ source: String) -> WindowSize? {
        let parts = source.lowercased().split(separator: "x", maxSplits: 1)
        guard parts.count == 2,
              let width = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let height = Double(parts[1].trimmingCharacters(in: .whitespaces)),
              width >= 320, height >= 240 else {
            return nil
        }
        return WindowSize(width: width, height: height)
    }
}
#endif

/// Collects the file URLs of one drop (design-spec §5.1.6). `NSItemProvider.loadItem` answers each
/// provider separately and out of order, so the dropped order is kept by index and the completion
/// runs once, when the last provider has answered. Main-actor only, like everything that touches it.
@MainActor
final class TaoDroppedURLCollector {
    private var slots: [URL?]
    private var remaining: Int

    init(expected: Int) {
        slots = Array(repeating: nil, count: expected)
        remaining = expected
    }

    /// Returns the URLs in dropped order once every provider has answered, and nil before that.
    func record(_ url: URL?, at index: Int) -> [URL]? {
        guard remaining > 0, index < slots.count else { return nil }
        slots[index] = url
        remaining -= 1
        guard remaining == 0 else { return nil }
        return slots.compactMap { $0 }
    }
}

@MainActor
@Observable
final class TaoClientModel: TaoMiniAppHost {
    var miniApps: [TaoMiniAppSummary] = []
    /// The space of this model's account (docs/client.md "Account spaces").
    let scope: TaoAppScope
    let fileVault: TaoFileVaultController
    var supportsMiniApps = false
    var supportsMiniAppLaunchpad = false
    var supportsMiniAppIcons = false
    var supportsMiniAppOrder = false
    @ObservationIgnored let miniAppRefreshState = TaoMiniAppRefreshState()
    func validateMiniAppNetwork() throws { try requireNetworkAccess() }
    func miniAppBotName(_ accountID: String) -> String {
        contacts.first { $0.accountID == accountID }?.displayName ?? accountID
    }
    func miniAppBotAvatar(_ accountID: String) -> Data? {
        contacts.first { $0.accountID == accountID }?.avatar?.data
    }

    /// Session-only view state. Scroll ticks must never invalidate the observable model.
    @ObservationIgnored var readingPositions: [String: TaoUIReadingPosition] = [:]
    var displayName = "Alice"
    /// No built-in server (docs/client.md "The server's address"): empty until an invitation or a
    /// transfer brings one, then followed when the broker's `public_url` changes.
    var serverURL = ""
    var deviceID = UUID().uuidString
    var deviceLabel = TaoClientLaunchEnvironment.current.initialDeviceLabel
    var transferQRPayload = ""
    /// When the transfer QR on screen was made (docs/protocol.md "Account Transfer QR"): it moves the
    /// account for ten minutes and is hidden then; Export Account QR makes a new one. Nil while none.
    private(set) var transferQRCreatedAt: Date?
    @ObservationIgnored private var transferQRExpiryTask: Task<Void, Never>?
    /// docs/protocol.md "Account transfer v2": both sides of a transfer through the broker.
    @ObservationIgnored lazy var transferV2: TaoTransferV2Flow = {
        let flow = TaoTransferV2Flow(scope: scope)
        flow.host = self
        return flow
    }()
    /// A transfer link or QR that would replace the account on this Mac, waiting for Replace or Cancel
    /// (docs/protocol.md "Account Transfer QR", "Confirmation").
    var pendingAccountReplacement: TaoAccountReplacementRequest?
    /// One pending coalesced snapshot write, and the once-per-launch sweep of the store (G-37).
    @ObservationIgnored private var snapshotSaveTask: Task<Void, Never>?
    @ObservationIgnored private var needsImportedProfileHydration = false
    @ObservationIgnored private(set) var snapshotOwnershipError: String?
    /// The launch found the store key missing or wrong and threw the sealed data away
    /// (docs/client.md "When a key is missing or wrong").
    @ObservationIgnored private var didRebuildLocalStore = false
    @ObservationIgnored private var pendingOfflineSnapshotIDs: Set<String> = []
    #if DEBUG
    @ObservationIgnored private var debugModelRequest: (@MainActor (String, String, Data) async throws -> Data)?
    /// The outbox runs in the test host too, against `debugModelRequest`, instead of completing there.
    @ObservationIgnored var debugDeliversOutbox = false
    #endif
    /// The roster pull an `account.joined` system message started (`pullRosterForSystemMessages`).
    @ObservationIgnored private(set) var systemRosterPull: Task<Void, Never>?
    @ObservationIgnored private var didPurgeAttachmentStore = false
    /// A contact link opened from outside or tapped in a message, waiting for Add or Cancel.
    var pendingContactBundle: TaoContactBundleQuestion?
    /// A safety code that came by link or picture: the main window opens this contact's Contact
    /// Info at the code, then clears it.
    var safetyCodeRequest: String?
    /// The message waiting for a chat in the forward picker (§4.14.2, G-21).
    var forwardRequest: TaoForwardRequest?
    /// A live `tao-silence-secret-response`: surfaced once as an alert (Copy / Close), then gone —
    /// it is never a message and never reaches the snapshot.
    var incomingSecret: TaoIncomingSecret?
    /// The secret request whose "Enter secret" button was tapped; non-nil presents the input sheet.
    var secretAnswerRequest: TaoSecretAnswerRequest?
    /// Request ids this device has answered. Persisted in UserDefaults, not the snapshot: like the
    /// unread bands, "I already answered" is per-device UI state.
    private(set) var answeredSecretRequestIDs: Set<String> = []
    /// Answers on their way: a second Send of the same request starts nothing.
    @ObservationIgnored private var secretAnswersInFlight: Set<String> = []
    var contactShareBundle: ContactBundleResponsePayload?
    private(set) var isCreatingContactShare = false
    private(set) var contactShareError: String?
    var profileAvatar: TaoImageAttachment?
    /// The own video avatar (docs/protocol.md "Video avatars"): its file is in `TaoAvatarVideoCache`
    /// and its still is `profileAvatar`. Nil for a photo or no avatar at all.
    private(set) var profileAvatarVideo: TaoAvatarVideoReference?
    /// True while a picked movie is being made into an avatar; Settings shows a spinner meanwhile.
    private(set) var isPreparingProfileAvatarVideo = false
    /// What the broker holds, as far as this launch has heard: the digest of its still
    /// (`taoRosterAvatarSource`) and of its video. Learned once per launch, then from every answer.
    @ObservationIgnored private var publishedAvatarSource: String?
    @ObservationIgnored private var publishedAvatarVideo: TaoAvatarVideoReference?
    @ObservationIgnored private var didLearnPublishedProfile = false
    /// docs/client.md "Default contacts": when the server roster is pulled next. The server adds its bots
    /// to it, so it is pulled again once a day even in an app that is never relaunched.
    @ObservationIgnored private var rosterPullDueAt: Date?
    /// See `TaoClientSnapshot.profileAvatarUnpublished`.
    @ObservationIgnored private var isProfileAvatarUnpublished = false
    /// Moves whenever an avatar video lands on disk, so a large avatar still showing the still
    /// re-reads `TaoAvatarVideoCache` (docs/client.md "video avatar").
    private(set) var avatarVideoRevision = 0
    @ObservationIgnored private var avatarVideoRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var needsAnotherAvatarVideoRefresh = false
    /// Outgoing videos being converted, one per composer (docs/protocol.md "Video attachments").
    private(set) var videoPreparations: [TaoComposerTarget: TaoVideoPreparation] = [:]
    /// What the ✕ of each of those rows stops: the conversion's own task.
    @ObservationIgnored private var videoPreparationCancels: [TaoComposerTarget: () -> Void] = [:]
    /// Movies waiting for this composer's conversion to finish, in the order they came (§4.10 ③).
    private(set) var queuedVideos: [TaoComposerTarget: [TaoQueuedVideo]] = [:]
    @ObservationIgnored private var didRemoveProfileAvatarLocally = false
    var isChoosingProfileAvatar = false
    var isChoosingQRImportImage = false
    var contacts: [TaoContact] = []
    var selectedContactID: String?
    var rosterSearchText = ""
    var rosterSearchFocusRequest = 0
    var rosterListFocusRequest = 0
    var composerFocusRequest = 0
    /// Settings › Quick reply (docs/client.md "Replies"): kept on this device, like the theme. Read
    /// from `UserDefaults` by a real launch's `init`; a hermetic one (tests, demos) starts on Auto and
    /// never writes it.
    var replyMode: TaoReplies.Mode = .auto {
        didSet {
            if replyMode != oldValue, !launchEnvironment.isHermetic { replyMode.save(to: .standard) }
        }
    }
    var threadComposerFocusRequest = 0
    /// G-05: one composer state per chat, one per thread root. The globals `draftMessage`,
    /// `editingMessageID` and `selected{Image,Audio,File}Attachment` are gone (spec §7.2 G-05).
    private(set) var composerStates: [String: TaoComposerState] = [:]
    private(set) var threadComposerStates: [UUID: TaoThreadComposerState] = [:]
    var isChoosingImage = false
    var isChoosingAudio = false
    var isRecordingAudio = false
    /// G-26: set once when the recorder actually starts, nil at stop. The recording bar's timer
    /// counts from here (`Text(timerInterval:)`), so it never lies about how long the clip is.
    private(set) var recordingStartedAt: Date?
    /// G-26: the accessibility / menu toggle state (the Cancel · timer · Send bar of §4.10 ⑥).
    private(set) var isToggledRecording = false
    /// G-26: true from the moment a hold begins — including while the recorder is still preparing,
    /// so the bar appears at once instead of after the microphone permission round-trip.
    private(set) var isRecordingActive = false
    /// G-26: the one-line hint the bar flashes after a discard ("Hold to record" / "Cancelled").
    private(set) var recordingHint: String?
    /// Which chat's composer that hint belongs to — the chat the discarded recording was aimed at.
    /// The recording **bar** is global by design (§4.7.6 accepts it); the hint is not, so a discard
    /// in one chat no longer paints "Cancelled" over another chat's text field during its 1.4 s
    /// (M5 fix round 1). **Added** to the spec §7.2 G-26 list.
    private(set) var recordingHintContactID: String?
    /// True while a ⌘R hold is running, so the bar can say "Release R to send · Esc to cancel"
    /// instead of the mic's own wording (§4.10). **Added** to the spec §7.2 G-26 list: the two hints
    /// differ and only the caller knows which door was used.
    private(set) var isKeyboardRecording = false
    var audioInputDevices: [TaoAudioDevice] = []
    var audioOutputDevices: [TaoAudioDevice] = []
    var selectedAudioInputDeviceID = "" {
        // docs/client.md "Calls": a call records from the same microphone as a voice message.
        didSet { calls.preferredInputDeviceID = selectedAudioInputDeviceID }
    }
    var selectedAudioOutputDeviceID = "" {
        // G-25: the one player keeps the kept macOS routing (M-AUD-01 PRESERVE, Settings > Audio),
        // and a call plays on the same speaker.
        didSet {
            playback.outputDeviceID = selectedAudioOutputDeviceID.nilIfEmpty
            calls.preferredOutputDeviceID = selectedAudioOutputDeviceID
        }
    }
    var speechRecognitionLocaleOptions = TaoSpeechAudioTranscriber.supportedLocaleOptions()
    var speechRecognitionLocaleIdentifier = TaoSpeechAudioTranscriber.defaultLocaleIdentifier()
    var messagesByContact: [String: [TaoChatMessage]] = [:] {
        didSet {
            messageListCacheByContact.removeAll(keepingCapacity: true)
            timelineLayoutByContact.removeAll(keepingCapacity: true)
            recentThreadsByContact.removeAll(keepingCapacity: true)
        }
    }
    /// docs/protocol.md "Read State": how far the account has read each chat, as far as this Mac
    /// knows, and the reads it still has to report. Memory only: every launch fetches it again.
    @ObservationIgnored var readState = TaoReadStateTracker()
    @ObservationIgnored var supportsReadState = false
    @ObservationIgnored lazy var actionNotices = isHermeticLaunch ? TaoActionNotices.silent : .system
    @ObservationIgnored var latestInboxReadStateRevision: Int?
    @ObservationIgnored var readStateFlushTask: Task<Void, Never>?
    var unreadCountsByContact: [String: Int] = [:] {
        // G-09: the Dock badge is the total, and it is written only when the number moves
        // (design-spec §5.1.7, §7.2 G-09). Every writer of the counts goes through here, so no call
        // site has to remember the badge.
        didSet { updateDockBadge() }
    }
    var pinsByContact: [String: [TaoPinnedMessage]] = [:]
    var bannersByContact: [String: TaoChatBanner] = [:]
    /// Replies that arrived in a thread of a chat whose unread was suppressed (the chat is on
    /// screen, G-09) are otherwise invisible: the timeline follows only root messages. One notice
    /// per thread — contact id → the root's `threadIdentifier` → count and newest reply — feeds the
    /// floating banner over the timeline and the badge on the thread link (§4.7.6, §4.11).
    private(set) var threadReplyNoticesByContact: [String: [String: TaoThreadReplyNotice]] = [:]
    var scrollTargetMessageID: UUID?
    var selectedThreadRootMessageID: UUID?
    var detachedThreadRootMessageID: UUID?
    var isAddingContact = false
    var isSharingContact = false
    var isResolvingContact = false
    var contactDraftName = ""
    var contactDraftAccountID = ""
    var contactBundleDraft = ""
    /// UX-04 / §4.5.1: the Add Contact sheet shows a failure **inline in red** under the field that
    /// caused it, as well as in the toast and the Activity log. One per path: the link/QR half and
    /// the "Add a Bot by Account ID" disclosure fail for different reasons.
    private(set) var contactBundleError: String?
    private(set) var contactDraftError: String?
    /// docs/client.md "Contact Requests": the people who asked to add this account and have no
    /// answer yet, each as the contact accepting would add. In memory only — never in the snapshot —
    /// and rebuilt by `refreshContactRequests()`.
    var contactRequests: [TaoContactRequest] = []
    @ObservationIgnored var isRefreshingContactRequests = false
    /// Moves on every answer and account switch, so a refresh that was in flight meanwhile cannot
    /// put back a request that was just answered or belongs to another account.
    @ObservationIgnored var contactRequestsGeneration = 0
    @ObservationIgnored var lastContactRequestsRefresh = Date.distantPast
    // Every status line is also an Activity-log entry (G-17, design-spec §4.21). `activity` is a
    // separate ObservableObject, so this never fires the model's own objectWillChange.
    var status = "" {
        didSet {
            statusKind = .other
            activity.append(status)
        }
    }
    /// What the status line is about; a plain `status = …` is `.other` (`setStatus`).
    private(set) var statusKind = TaoStatusKind.other
    var pushNotificationStatus = "" {
        didSet { activity.append("Push: " + pushNotificationStatus) }
    }
    var isClientOnline = false
    var clientReconnectAttempt = 0
    var clientReconnectDelaySeconds: Int?
    private var onlineContactAccountIDs: Set<String> = []
    /// The bots this account lets post its own side of their chat (docs/protocol.md "Delegated
    /// Self-Sync"), as `GET /v1/delegations` last reported them — the Contact Info switch (§4.15).
    var selfSyncDelegateIDs: Set<String> = []
    /// Bots whose switch is waiting for its `PUT` / `DELETE`; the switch is disabled meanwhile.
    var pendingSelfSyncDelegateIDs: Set<String> = []
    var account: TaoAccount? {
        // A call never outlives its account: a wipe, a deletion or another account ends it, camera first.
        didSet { calls.accountDidChange() }
    }
    /// docs/client.md "Deleting the account": why this Mac holds no account. Persisted
    /// (`left_account`), so neither this session nor a relaunch creates one silently (M-APP-03)
    /// until Create New Account or an import; nil while there is an account.
    var leftAccount: TaoLeftAccount?
    /// docs/client.md "Remote wipe": this Mac was erased; the window shows the erased screen until
    /// Continue. Kept in `UserDefaults` (the wipe marker).
    var wipeMarker: TaoWipe.Marker?
    var isSpaceDamaged = false
    /// docs/client.md "Frozen accounts": the server admin switched this account off, and the main
    /// window shows the frozen notice until a check says it is back. The flag kept with the account
    /// (`TaoFreeze.Flag`) brings it back at a relaunch before any network answer.
    var frozenNotice: TaoFrozenNotice?
    /// docs/client.md "Key rotation", client-ui.md §4.22.8: another device reissued the keys and
    /// left this Mac out. Everything stops and the window asks; the flag (`TaoKeysLeftOut.Flag`)
    /// brings the question back at a relaunch.
    var keysLeftOutNotice: TaoKeysLeftOutNotice?
    /// docs/client.md "Device request keys": another installation bound this device's id first;
    /// everything stops and the window offers a new id.
    var deviceKeyBoundNotice: TaoDeviceKeyBoundNotice?
    /// Contacts the roster, an account lookup or a `403 account_frozen` said are switched off; the
    /// next roster read decides again. Cached for the session, like the block list.
    var frozenContactIDs: Set<String> = []
    /// The 5-minute check while the notice is up.
    @ObservationIgnored var freezeWatchTask: Task<Void, Never>?
    /// Grows with every freeze, so an inbox loop started before it ends even when the account is back
    /// before the loop looks again.
    @ObservationIgnored var freezeEpoch = 0
    /// What the broker lists in `GET /v1/server-info` (startup step 1a): Devices, Block and Report
    /// show only when it lists `device-wipe`, `blocks` and `reports`.
    var serverCapabilities: Set<String> = []
    /// docs/client.md "Key rotation": the one package fetch in flight, and when `key_rotation_due` last
    /// made this Mac reissue the keys.
    @ObservationIgnored var keyPackageTask: Task<Void, Error>?
    @ObservationIgnored var lastDueReissue: Date?
    /// docs/client.md "Signed orders": when `key_rotated_unproven` was last said, and the daily
    /// re-check while an unconfirmed order stands.
    @ObservationIgnored var lastUnprovenKeyRotation: Date?
    @ObservationIgnored var orderWatchTask: Task<Void, Never>?
    /// client-ui.md §4.22.14: the server admin's question about one unsigned order (an alert on the
    /// window root), the ones after it, and what was asked in this launch.
    var pendingOrderSigning: TaoOrderSigningRequest?
    @ObservationIgnored var unsignedOrderQueue: [TaoOrderSigningRequest] = []
    @ObservationIgnored var askedOrderSignings: Set<String> = []
    @ObservationIgnored var lastUnsignedOrdersRevision: Int?
    /// docs/client.md "Signed orders": the server admin pinned with the groups.
    var pinnedServerAdminAccountID: String? { groupsState.serverAdminAccountID?.nilIfEmpty }
    /// The account's block list (`GET /v1/blocks`), cached for the session.
    var blockedAccountIDs: Set<String> = []
    /// Settings › Account › Devices: the last `GET /v1/devices`.
    var devicesList: TaoDevicesPayload?
    /// Purges the decrypted temporary files when TaoS quits.
    @ObservationIgnored private var temporaryFilesQuitObserver: NSObjectProtocol?
    /// docs/client.md "Confirming the device's owner": asked right before the transfer QR, Erase,
    /// Reissue Keys and Delete Account. A hermetic launch never puts up a system prompt.
    let ownerCheck = TaoClientLaunchEnvironment.current.isHermetic ? TaoOwnerCheck.hermetic() : TaoOwnerCheck()
    /// The report sheet's subject while it is up (client-ui.md §4.22.3).
    var reportTarget: TaoReportTarget?
    /// The `public_url`s checked this launch (docs/client.md "The server's address").
    @ObservationIgnored var publicURLChecks: Set<String> = []
    /// docs/client.md "Registration by invitation": the code this account registers with, kept (in
    /// the snapshot) until the broker has the account. A device's invitation, so it outlives an
    /// account made again before it was used.
    private(set) var pendingInviteCode: String?
    /// The broker refused to register this account (`403 invite_required` / `invite_invalid`),
    /// as learned this session; it belongs to that account only.
    private var inviteRefusalNote: TaoAccountInviteRefusal?
    /// The Invitation sheet (design-spec §4.2): opened by the first refusal and by a `taos://invite`
    /// link, and from No Chat Selected while the refusal stands.
    var isInviteSheetPresented = false
    /// What a `taos://invite` link brought for the sheet to show; the sheet takes it.
    var inviteLinkDraft: TaoInviteLink?

    /// Why the broker would not register this Mac's account, while it would not.
    var inviteRefusal: TaoInviteRefusal? {
        guard let note = inviteRefusalNote, note.accountID == account?.accountID else { return nil }
        return note.refusal
    }
    /// We, the server's shared chat (docs/client.md "We"): whether this account is in it and who is,
    /// as the broker last said. nil until it has said, and on a broker without We.
    var weState: TaoWeState?
    /// docs/client.md "We's signed member list": the admin's question before its client signs people
    /// into We (an alert on the window root).
    var pendingWeSigning: TaoWeSigningRequest?
    @ObservationIgnored var declinedWeSigning: String?
    /// docs/protocol.md "Handing over to a new admin": this account, an earlier server admin, is asked
    /// before it hands its groups and We over; Not Now puts it off until the app starts again or what
    /// waits changes.
    var pendingHandOver: TaoHandOverRequest?
    @ObservationIgnored var declinedHandOver: String?
    @ObservationIgnored var isSigningWe = false
    /// The members a pending We message already has a copy for, by message: a retry seals copies only
    /// for the rest. Not persisted — after a relaunch a retry seals for everybody again, and every
    /// device shows the message once (`client_message_id`).
    @ObservationIgnored var weAcceptedRecipients: [UUID: Set<String>] = [:]
    /// When the member list was last read again for an author it did not name.
    @ObservationIgnored var lastWeRefreshForUnknownAuthor: Date = .distantPast
    /// The broker lists `we-files`: a We attachment is uploaded once for every member.
    @ObservationIgnored private var supportsWeFiles = false
    /// Groups (docs/client.md "Groups"): what this Mac checked of its groups, persisted.
    var groupsState = TaoGroupsState()
    /// docs/group-chats.md §4.2: the pins of accounts that are not contacts (group and We members).
    var accountPins = TaoAccountPinStore()
    /// The copies of sent group messages that wait for a member's held key, by message id.
    @ObservationIgnored var groupHeldCopies: [String: [String]] = [:]
    /// The broker lists `groups`.
    var supportsGroups = false
    @ObservationIgnored var isSyncingGroups = false
    @ObservationIgnored var isIssuingGroupCleanup = false
    @ObservationIgnored var lastGroupsRefreshForUnknown: Date = .distantPast
    /// The group whose Group Info the admin opened outside its chat (Settings › Groups).
    var groupInfoID: String?
    /// The group the Leave Group… confirmation asks about.
    var leaveGroupRequestID: String?
    /// The New Group sheet is up.
    var isPresentingNewGroup = false
    /// docs/client.md "Deleting Messages": the broker lists `message-delete`, so Delete… is offered.
    var supportsMessageDelete = false
    /// docs/protocol.md "Calls": the broker lists `calls`, so the chat header offers a call.
    var supportsCalls = false
    /// The one call this Mac is in, ringing or talking (`TaoCallEngine`).
    let calls = TaoCallEngine()
    /// Every message deleted here or by a tombstone, per chat (`TaoDeletedMessageIDs`, keyed by
    /// `deletionMemoryChat`): a later copy of one, and a reaction, edit or stream chunk for it, is
    /// dropped. Persisted (`deleted_message_ids`).
    @ObservationIgnored private(set) var deletedMessageIDs = TaoDeletedMessageIDs()
    /// `TaoReplies.snapshotText` by message text, for the quotes (`quotedReference`).
    @ObservationIgnored private var replySnapshotTextMemo: [String: String?] = [:]
    /// Deletions whose tombstones or broker call have not been accepted yet; the outbox retries them
    /// until they are. Persisted (`pending_deletions`).
    @ObservationIgnored private var pendingDeletions: [TaoPendingDeletion] = []
    /// The self-sync copies still owed (`TaoOwedSelfSyncCopy`). Persisted (`owed_self_sync_copies`).
    @ObservationIgnored var owedSelfSyncCopies: [TaoOwedSelfSyncCopy] = []
    @ObservationIgnored var owedSelfSyncCopyIDsInFlight: Set<String> = []
    @ObservationIgnored private var isDeliveringDeletions = false
    /// The message waiting for the Delete confirmation (§4.14.8), presented from the window root.
    var deleteRequest: TaoDeleteRequest?
    /// The bubble under the pointer, the one ⌫ deletes (§4.14.8): the Mac timeline has no selection
    /// of its own, and the hover bar already marks this bubble as the one being acted on.
    @ObservationIgnored var hoveredMessageID: UUID?
    /// Contact cards whose Add is waiting for the broker (§4.9).
    private(set) var addingContactCardIDs: Set<String> = []
    /// The public avatars of accounts shown on contact cards, by account id (§4.9). Memory only.
    @ObservationIgnored private var contactCardAvatars: [String: Data] = [:]
    /// Delete Account is waiting for the server (design-spec §4.18.1).
    var isDeletingAccount = false
    @ObservationIgnored private var profileBroadcastTask: Task<Void, Never>?
    @ObservationIgnored private var voiceRecorder: TaoAudioCaptureRecorder?
    /// G-26: the pure state machine (`TaoPresentationLogic.swift`) the model only executes the
    /// effects of. Every press, release, cancel, toggle, recorder callback and resign-active goes
    /// through it, which is what makes the race fix and the too-short discard testable.
    @ObservationIgnored private var recordingGate = TaoRecordingGate()
    /// Captured when a recording **begins** (spec §4.10, UX-39: it used to be read at release, so a
    /// chat switch mid-hold sent the note to the wrong person).
    @ObservationIgnored private var recordingTargetContactID: String?
    @ObservationIgnored private var recordingHintTask: Task<Void, Never>?
    /// G-05: the debounced `drafts_by_contact` write. One task at a time, never one per keystroke.
    @ObservationIgnored private var draftPersistenceTask: Task<Void, Never>?
    /// What `drafts_by_contact` holds on disk (fix round 2). Every `saveSnapshot()` records it, and
    /// `persistDrafts()` writes nothing when the drafts have not moved since — otherwise ↑/↓ through
    /// the chat list (§5.1.2) would re-encode the whole snapshot once per row.
    @ObservationIgnored private var lastPersistedDrafts: [String: String] = [:]
    @ObservationIgnored private var sentIAMAccountIDs: Set<String> = []
    @ObservationIgnored var pendingMessageIDsInFlight: Set<UUID> = []
    @ObservationIgnored private var pendingPushDeviceToken: String?
    @ObservationIgnored private var uploadedPushDeviceToken: TaoTokenUpload<PushTokenRegistrationRequest>?
    @ObservationIgnored private var didRequestRemoteNotifications = false
    @ObservationIgnored var didLoadHistory = false
    @ObservationIgnored let historyLoad = TaoHistoryLoadState()
    /// The lanes of what goes out (docs/client.md "Inbox And Outgoing Messages"); `init` makes this
    /// model its host.
    @ObservationIgnored let outbox = TaoOutbox()
    /// Whether saves reach the disk (docs/client.md "Local Snapshots").
    @ObservationIgnored private var snapshotFailures = TaoSnapshotFailureStreak()
    @ObservationIgnored private var didLoadCachedMessages = false
    @ObservationIgnored private var pendingSnapshotMessageData: Data?
    @ObservationIgnored var startupSyncTask: Task<Void, Never>?
    @ObservationIgnored var isReplayingHistory = false
    /// The copy of the chats a launch's history replay writes, published once when it is done
    /// (`loadHistoryIfNeeded`); nil otherwise. The replay's writers reach it through `editMessages`.
    @ObservationIgnored var replayedMessagesByContact: [String: [TaoChatMessage]]?
    @ObservationIgnored private var nextMessageSortSequence = 0
    @ObservationIgnored private var messageListCacheByContact: [String: TaoMessageListCache] = [:]
    /// The timeline's day sections and group positions, cached next to the message list and thrown
    /// away with it. `TaoUIGrouping` is O(n) over the chat's roots and the layout covers **all** of
    /// them (the timeline's render window slices it, `TaoUIRenderWindow`), so building the layout
    /// inside `TaoTimeline.body` re-grouped the whole history on every model publish — i.e. on every
    /// composer keystroke and every streaming delta (final audit).
    @ObservationIgnored private var timelineLayoutByContact: [String: (anchor: UUID?, layout: TaoTimelineLayout)] = [:]
    /// The header's Threads list (§4.7.2), built on first use and thrown away with the message list.
    /// Kept out of `TaoMessageListCache`, which the sidebar builds for **every** chat on every publish:
    /// only a chat whose header is on screen pays for its threads.
    @ObservationIgnored private var recentThreadsByContact: [String: [TaoThreadActivity<TaoChatMessage>]] = [:]
    private let launchEnvironment = TaoClientLaunchEnvironment.current
    /// The inbox poll currently in flight, so two callers never fetch the same pending rows.
    @ObservationIgnored var inboxPollTask: Task<Int, any Error>?

    init(scope: TaoAppScope) {
        self.scope = scope
        fileVault = TaoFileVaultController(scope: scope)
        outbox.host = self
        if launchEnvironment.isHermetic {
            // Before anything below runs: no Keychain read, no snapshot file, and no audio-device
            // enumeration (it saves the snapshot and would expose the real device names).
            configureHermeticLaunch()
            return
        }
        loadSnapshot()
        replyMode = TaoReplies.Mode.load(from: .standard)
        calls.host = self
        calls.platform = TaoMacCallRinger.shared
        calls.preferredInputDeviceID = selectedAudioInputDeviceID
        calls.preferredOutputDeviceID = selectedAudioOutputDeviceID
        calls.useCamera(deviceID: TaoMacCallSettings.camera(isHermetic: false))
        answeredSecretRequestIDs = Set(
            scope.defaults.stringArray(forKey: Self.answeredSecretRequestIDsDefaultsKey) ?? []
        )
        speechRecognitionLocaleIdentifier = TaoSpeechAudioTranscriber.resolvedLocaleIdentifier(
            speechRecognitionLocaleIdentifier
        )
        refreshAudioDevices()
        // G-23: last run's Quick Look / Share / Open With temp files are not app state (§4.20).
        purgeTemporaryAttachmentFiles()
    }

    private func configureHermeticLaunch() {
        // Normally installed by `TaoSApp.init`. Repeated here for any other host of the model.
        TaoHermeticURLProtocol.installIfHermetic(launchEnvironment)
        // A demo launch writes Quick Look temp files into the demo process's temp directory; they are
        // purged here exactly as in a real launch, and they are not app state (plan §3.2 M4).
        purgeTemporaryAttachmentFiles()
        serverURL = TaoClientLaunchEnvironment.offlineServerURL
        didLoadHistory = true
        didLoadCachedMessages = true
        didRequestRemoteNotifications = true
        // Deleting is local only here, and the demo shows the menu item it would have.
        supportsMessageDelete = true
        if case .demoUnavailable(let reason) = launchEnvironment {
            status = reason
        }
        #if DEBUG
        if let options = launchEnvironment.demoOptions {
            seedDemoData(options)
        }
        #endif
    }

    /// True for demo mode and the test host. Lets views that reach the network without the model
    /// (Settings > Server builds its own `TaoServerClient`) stay offline too.
    var isHermeticLaunch: Bool {
        launchEnvironment.isHermetic
    }

    /// DEBUG demo mode only — never true in a real launch. The toast host reads it so a demo toast
    /// stays on screen long enough to be photographed (iOS took this decision in I1; unified at S1).
    var isDemoLaunch: Bool {
        #if DEBUG
        return launchEnvironment.demoOptions != nil
        #else
        return false
        #endif
    }

    /// Non-nil in a hermetic launch: the message a view shows instead of fetching anything.
    var networkDisabledMessage: String? {
        launchEnvironment.isHermetic ? "Network is disabled in \(launchEnvironment.hermeticName)." : nil
    }

    /// Backstop for hermetic launches: whichever path reaches a request helper, nothing leaves the
    /// machine. `.server(...)` is what every caller already handles as a failed request.
    private func requireNetworkAccess() throws {
        guard !launchEnvironment.isHermetic else {
            throw TaoClientError.server("network is disabled in \(launchEnvironment.hermeticName)")
        }
        // Development trap (plan §0.3): the guard above uses this model's environment, the assert the
        // process-wide one, so a model built with the wrong environment inside a hermetic process
        // (a test, a demo launch) is loud in Debug instead of quietly reaching the network.
        assert(!TaoClientLaunchEnvironment.current.isHermetic, "hermetic launch reached the network")
        // docs/client.md "Frozen accounts": nothing goes out while this account is frozen; the
        // freeze check (`checkFreeze`) is the one request it still signs.
        if frozenNotice != nil { throw TaoClientError.accountFrozen(account?.accountID ?? "") }
        // docs/client.md "Key rotation": a device left out of a rotation sends nothing until the
        // person answers.
        if keysLeftOutNotice != nil { throw TaoClientError.keysLeftOut }
        if deviceKeyBoundNotice != nil { throw TaoClientError.deviceKeyBound }
    }

    func persistSettings() {
        saveSnapshot()
    }

    func clearLocalHistory() {
        scope.linkPreviews.clearCache()
        readingPositions.removeAll()
        // G-25: the one player replaces the list of auto-play players (kept semantics).
        playback.stop()
        pendingMessageIDsInFlight.removeAll()
        messagesByContact.removeAll()
        unreadCountsByContact.removeAll()
        readState.reset()
        scope.mutes.clearList()
        // G-07: anchors and bands point at messages that no longer exist.
        firstUnreadMessageIDByContact.removeAll()
        firstUnreadIsThreadReplyByContact.removeAll()
        unreadSeparatorIsThreadReplyByContact.removeAll()
        if !unreadSeparators.isEmpty {
            unreadSeparators.removeAll()
        }
        if !threadReplyNoticesByContact.isEmpty {
            threadReplyNoticesByContact.removeAll()
        }
        selectedThreadRootMessageID = nil
        detachedThreadRootMessageID = nil
        scrollTargetMessageID = nil
        pendingSnapshotMessageData = nil
        didLoadCachedMessages = true
        didLoadHistory = true
        historyLoad.stop()
        nextMessageSortSequence = 0
        saveSnapshot()
        // G-17 class C (§4.21): Settings › Advanced › Storage is a user path, so it confirms itself.
        report(String(localized: "Local history cleared. Server history remains.", comment: "Toast"), kind: .success)
    }

    var currentContactShareBundle: ContactBundleResponsePayload? {
        guard let account,
              let contactShareBundle,
              contactShareBundle.issuerAccountID == account.accountID,
              contactShareBundle.contacts.contains(where: { $0.accountID == account.accountID }) else {
            return nil
        }
        return contactShareBundle
    }

    var canAddContactDraft: Bool {
        !isResolvingContact && !contactDraftAccountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canAddContactBundleDraft: Bool {
        !isResolvingContact && !contactBundleDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var localHistoryMessageCount: Int {
        messagesByContact.values.reduce(0) { $0 + $1.count }
    }

    var hasLocalHistory: Bool {
        localHistoryMessageCount > 0 || pendingSnapshotMessageData != nil
    }

    func focusComposer() {
        guard activeChatContact != nil else { return }
        composerFocusRequest += 1
    }

    @discardableResult
    func focusThreadComposer() -> Bool {
        guard selectedThreadRootMessageID != nil else { return false }
        threadComposerFocusRequest += 1
        return true
    }

    func focusRosterSearch() {
        rosterSearchFocusRequest += 1
    }

    func focusRoster() {
        rosterListFocusRequest += 1
    }

    func commitRosterSelection(contactID: String? = nil) {
        if let contactID {
            selectedContactID = contactID
        }
        guard activeChatContact != nil else { return }
        if let selectedContactID {
            markChatRead(selectedContactID)
        }
        rosterSearchText = ""
        saveSnapshot()
        focusComposer()
    }

    func startClientSession() async {
        // Hermetic launches never register, sync, poll, or ask for push permission. Demo mode set
        // its connection state when it seeded the model.
        guard !launchEnvironment.isHermetic else { return }
        // No account, no session: the first run waits for an invitation or a transfer
        // (docs/client.md "The server's address"; M-APP-03 is retired).
        guard account != nil else { return }
        // docs/client.md "Blocking and reporting": the kept list, before anything incoming is read.
        restoreKeptBlockList()
        prepareMutes()
        // docs/client.md "Frozen accounts": a remembered freeze runs only its check until it is over.
        if frozenNotice != nil {
            startFreezeWatch()
            return
        }
        // docs/client.md "Key rotation": left out of a rotation, nothing starts until the person answers.
        if keysLeftOutNotice != nil || deviceKeyBoundNotice != nil { return }
        if let cacheScope = fileCacheScope { try? scope.files.maintain(scope: cacheScope) }
        startupSyncTask?.cancel()
        startupSyncTask = Task { [weak self] in
            await self?.runStartupSync()
        }

        await startInboxPolling()
    }

    private func runStartupSync() async {
        guard account != nil else { return }
        setStatus(TaoStatusText.starting, .startup)
        setSyncPhase(.starting)
        await Task.yield()

        do {
            try await ensureServerReady()
            // Step 1a: the broker's capabilities, and its public_url followed when it changed.
            await readServerInfoAndFollowPublicURL()
            markClientOnline()
            setStatus(TaoStatusText.syncingContacts, .startup)
            setSyncPhase(.syncingContacts)
            // Pull before push: the pull carries the removal tombstones that the push must honour,
            // and says which contacts are on the broker already.
            let pull = await syncRosterFromServer()
            // Step 4a: the block list.
            await refreshBlocks()
            await pushLocalRosterToServer(after: pull)
            // docs/client.md "Contact Requests": the first refresh, once the roster is here to tell
            // a request from a contact.
            await refreshContactRequests()
            await refreshWe()
            // docs/group-chats.md §6.2: the groups before the history, which would otherwise meet
            // chat ids it does not know; a broker that cannot be read stops the sync here.
            try await loadGroups()
            setStatus(TaoStatusText.syncingHistory, .startup)
            setSyncPhase(.syncingHistory)
            await loadHistoryIfNeeded()
            setStatus(TaoStatusText.preparingNotifications, .startup)
            setSyncPhase(.preparingNotifications)
            await requestRemoteNotificationsIfNeeded()
            retryPendingMessages()
            if statusKind == .startup {
                status = String(localized: "Ready.", comment: "Status line")
            }
            setSyncPhase(.ready)
        } catch {
            status = String(localized: "Startup sync failed: \(error.localizedDescription)", comment: "Status line; the last argument is the reason")
            noteStartupSyncFailed()
            // The sync is over either way: the connection UI now shows Offline / Reconnecting
            // (design-spec §4.21), not a permanent "Updating…".
            setSyncPhase(.ready)
            markClientOffline()
            await hydrateCachedMessagesIfNeeded()
        }
    }

    func hydrateCachedMessagesIfNeeded() async {
        guard !didLoadCachedMessages,
              messagesByContact.isEmpty,
              let data = pendingSnapshotMessageData else {
            pendingSnapshotMessageData = nil
            return
        }
        didLoadCachedMessages = true
        _ = restoreCachedMessages(from: data, reportStatus: true)
        pendingSnapshotMessageData = nil
        await Task.yield()
    }

    @discardableResult
    private func restoreCachedMessages(from data: Data, reportStatus: Bool) -> Bool {
        guard let snapshot = try? JSONDecoder().decode(TaoClientSnapshotMessages.self, from: data),
              let snapshotMessages = snapshot.messages,
              !snapshotMessages.isEmpty else {
            return false
        }
        let shouldPersistPresentationCache = snapshotMessages.contains { snapshotMessage in
            snapshotMessage.presentationCache?.sourceText != snapshotMessage.text
        }

        do {
            let messages = try Self.recentSnapshotMessages(
                snapshotMessages.map { try TaoChatMessage(snapshot: $0, files: scope.attachments) }, savedAccountID: account?.accountID, pinnedFileIDs: snapshotPinnedFileIDs
            ).filter { !isDeleted($0) }
            observeSortSequences(in: messages)
            messagesByContact = Dictionary(grouping: messages, by: \.contactID)
            if shouldPersistPresentationCache {
                saveSnapshot()
            }
            if reportStatus {
                status = String(localized: "Loaded local cache.", comment: "Status line")
            }
            return true
        } catch {
            if reportStatus {
                status = String(localized: "Local cache load failed: \(error.localizedDescription)", comment: "Status line; the last argument is the reason")
            }
            return false
        }
    }

    static let rosterRefreshInterval: TimeInterval = 24 * 60 * 60

    /// The daily roster pull of docs/client.md "Default contacts", from the poll loop. A pull that fails
    /// is tried again in five minutes.
    private func refreshRosterIfDue() async {
        let now = Date()
        if let due = rosterPullDueAt, now < due { return }
        rosterPullDueAt = now.addingTimeInterval(5 * 60)
        _ = await syncRosterFromServer()
    }

    /// Pulls the canonical server roster and applies it to the local cache in both directions:
    /// contacts the server knows are added, contacts the server reports as removed are dropped.
    ///
    /// Returns what the pull taught the follow-up upload (nil when it failed): the account ids the
    /// server has tombstoned, so the upload does not resurrect a contact that was deliberately deleted
    /// on another device, and the ones it listed, which are not local-only.
    @discardableResult
    private func syncRosterFromServer() async -> TaoRosterPull? {
        guard let owner = account?.accountID else { return nil }
        let server = serverURL
        do {
            let response: RosterResponsePayload = try await signedRequest(
                method: "GET",
                path: "/v1/roster",
                body: Data()
            )
            guard account?.accountID == owner, serverURL == server else { return nil }
            rosterPullDueAt = Date().addingTimeInterval(Self.rosterRefreshInterval)
            let pull = TaoRosterPull(response)
            for accountID in pull.removed where contacts.contains(where: { $0.id == accountID }) {
                _ = purgeContactLocally(accountID)
            }
            for rosterContact in response.contacts {
                upsertContact(Self.contact(
                    from: rosterContact,
                    existing: contacts.first { $0.id == rosterContact.accountID }
                ))
            }
            applyRosterFrozenMarks(response.contacts)
            saveSnapshot()
            // The roster is the full list, so this is when unreferenced avatar videos may go.
            scheduleAvatarVideoRefresh()
            return pull
        } catch {
            status = String(localized: "Roster sync failed: \(error.localizedDescription)", comment: "Status line; the last argument is the reason")
            return nil
        }
    }

    func ensureSavedMessagesContact() {
        guard let account else { return }
        let saved = TaoContact(accountID: account.accountID, displayName: String(localized: "Saved Messages"),
            encryptionPublicKey: account.encryptionPublicKey, avatar: nil, kind: .person)
        guard let index = contacts.firstIndex(where: { $0.accountID == account.accountID }) else {
            contacts.insert(saved, at: 0)
            return
        }
        // Every inbox poll comes here, and a write redraws whatever reads the contacts — each row of the
        // open chat included — even when it changes nothing.
        if contacts[index] != saved { contacts[index] = saved }
    }

    func openSavedMessages() {
        ensureSavedMessagesContact()
        if let id = account?.accountID { commitRosterSelection(contactID: id) }
    }

    /// Startup step 5: uploads local-only contacts so an old snapshot converges with the server
    /// roster. Nothing goes without a pull: the pull says which contacts are tombstoned (re-uploading
    /// one would undo a removal made elsewhere) and which are on the broker already (re-uploading one
    /// would make this Mac's name for it — a stand-in like "Contact 3fA9xQ...7LmP2z" included — the
    /// account's override for good). A stand-in is never sent as a name, and a listed contact whose
    /// override is one is sent once without it (`TaoRosterPull`).
    private func pushLocalRosterToServer(after pull: TaoRosterPull?) async {
        guard let pull, let own = account?.accountID else { return }
        let local = contacts.filter { $0.accountID != own && !$0.isSharedChat }
        for push in pull.pushes(for: local.map { ($0.accountID, $0.displayName) }) {
            guard let contact = local.first(where: { $0.accountID == push.accountID }) else { continue }
            // A Mac `.person` is a guess (a contact met through a message or a bundle), so it is sent
            // as "don't know". Sending it as an explicit "person" wrote the guess over the server's
            // `bot` whenever the contact existed only on this Mac — for every device, for good. A
            // listed contact keeps the kind the broker has.
            _ = try? await upsertRosterEntry(
                contact,
                displayNameOverride: push.displayNameOverride,
                assertsKind: contact.kind == .bot && !pull.listed.contains(contact.accountID)
            )
        }
    }

    /// `existing` is the contact as this Mac has it: when the roster sends the avatar it was made
    /// from, that avatar is kept as it is. Decoding a picture of up to 4 MiB and shrinking it again
    /// for every contact was most of what a launch's roster sync cost.
    private static func contact(from payload: RosterContactPayload, existing: TaoContact?) -> TaoContact {
        let avatarSource = payload.avatar.map(taoRosterAvatarSource)
        let avatar: TaoImageAttachment?
        if let avatarSource, let existing, existing.avatar != nil, existing.avatarSource == avatarSource {
            avatar = existing.avatar
        } else {
            avatar = payload.avatar.flatMap { try? TaoImageAttachment(payload: $0) }?.avatarSized()
        }
        return TaoContact(
            accountID: payload.accountID,
            displayName: payload.shownDisplayName(keeping: existing?.displayName),
            encryptionPublicKey: payload.encryptionPublicKey,
            avatar: avatar,
            kind: payload.kind == "bot" ? .bot : .person,
            avatarSource: avatarSource,
            avatarVideo: payload.avatarVideo,
            signingPublicKey: payload.signingPublicKey,
            keyBundle: payload.keyBundle,
            trust: payload.accountTrust,
            acceptsCalls: payload.acceptsCalls == true,
            technical: payload.technical == true,
            notificationSound: payload.notificationSound
        )
    }

    private func ingestHistoryEnvelope(
        _ envelope: MessageEnvelopePayload,
        ownAccountID: String,
        sortSequence: Int?
    ) {
        guard let account, let plaintext = try? account.decrypt(envelope: envelope) else { return }
        let opened = TaoOpenedEnvelope(plaintext)
        guard !opened.isFileGrant else { return }
        ingestHistoryEnvelope(envelope, opened: opened, ownAccountID: ownAccountID, sortSequence: sortSequence)
    }

    /// The same, for an envelope already opened (`TaoHistoryDecryption`, the launch replay). Its probe
    /// names the payload type, so each decoder below reads the plaintext once.
    func ingestHistoryEnvelope(
        _ envelope: MessageEnvelopePayload,
        opened: TaoOpenedEnvelope,
        ownAccountID: String,
        sortSequence: Int?
    ) {
        let plaintext = opened.plaintext
        let wasReplaying = isReplayingHistory
        isReplayingHistory = true
        defer { isReplayingHistory = wasReplaying }
        // A delegate's copy aimed anywhere but its own chat is dropped (docs/protocol.md
        // "Delegated Self-Sync"); a valid one is an ordinary self-sync copy from here on.
        guard TaoDelegatedSelfSync.accepts(envelope, plaintext: plaintext, ownAccountID: ownAccountID,
                                           delegates: scope.settings.selfSyncDelegates) else { return }
        if opened.probe.v1Kind == TaoMessageDeletion.kind {
            applyTombstone(envelope, plaintext: plaintext, ownAccountID: ownAccountID)
            return
        }
        switch TaoChatRoute.of(envelopeChatID: envelope.chatID, payloadChat: opened.probe.chat) {
        case .drop:
            return
        case .we:
            ingestWeCopy(envelope, plaintext: plaintext, probe: opened.probe, ownAccountID: ownAccountID,
                         fromHistory: true, legacyServerSequence: sortSequence)
            return
        case .group(let groupID):
            // docs/group-chats.md §6.2: the groups were read before the history; one still unknown
            // is skipped (and read again).
            ingestGroupCopy(envelope, plaintext: plaintext, probe: opened.probe, groupID: groupID,
                            ownAccountID: ownAccountID, fromHistory: true, legacyServerSequence: sortSequence)
            return
        case .direct:
            break
        }
        if noteLinkPreviewEnvelope(envelope, plaintext: plaintext, probe: opened.probe, ownAccountID: ownAccountID) { return }
        let isSelfSync = envelope.senderAccountID == ownAccountID && envelope.recipientAccountID == ownAccountID
        let actorAccountID = isSelfSync ? ownAccountID : envelope.senderAccountID

        if let (update, updateContactID) = Self.decodeMessageUpdate(
            plaintext,
            senderAccountID: envelope.senderAccountID,
            isSelf: isSelfSync,
            probe: opened.probe
        ) {
            // A secret response is shown once, live, and is never re-shown from history.
            if case .secretResponse = update { return }
            if let updateContactID {
                guard contacts.contains(where: { $0.accountID == updateContactID }),
                      !isUpdateForDeletedMessage(update, chat: updateContactID) else { return }
                applyMessageUpdate(update, contactID: updateContactID, actorAccountID: actorAccountID,
                    position: taoStreamPosition(envelope: envelope, probe: opened.probe,
                        isSelfSync: isSelfSync, legacyServerSequence: sortSequence),
                    stamp: TaoUpdateStamp(envelope, plaintext: plaintext))
            }
            return
        }

        guard let messageContent = try? Self.decodeMessagePlaintext(
                  plaintext, decodesIAMAvatar: false, probe: opened.probe
              ),
              messageContent.iam == nil, !messageContent.isSkipped else { return }
        let contactAccountID = isSelfSync
            ? messageContent.syncRecipientAccountID ?? envelope.senderAccountID
            : envelope.senderAccountID
        guard let contact = contacts.first(where: { $0.accountID == contactAccountID }),
              !deletedMessageIDs.containsAny(
                  [messageContent.clientMessageID, envelope.messageID, messageContent.threadRootMessageID],
                  chat: contact.id
              )
        else { return }

        let timestamp = taoSentAtDate(envelope.sentAt)
        appendOrRetimestampHistoryMessage(
            TaoChatMessage(
                contactID: contact.id,
                text: messageContent.text(isOutgoing: isSelfSync),
                image: messageContent.image,
                audio: messageContent.audio,
                file: messageContent.file,
                extraImages: messageContent.extraImages,
                extraFiles: messageContent.extraFiles,
                isOutgoing: isSelfSync,
                timestamp: timestamp,
                sortSequence: taoEffectiveMessageSortSequence(
                    isSelfSync: isSelfSync && contact.accountID != ownAccountID,
                    syncServerSequence: messageContent.syncServerSequence,
                    envelopeServerSequence: envelope.serverSequence,
                    legacyServerSequence: sortSequence
                ),
                transportMessageID: envelope.messageID,
                threadRootMessageID: messageContent.threadRootMessageID,
                clientMessageID: messageContent.clientMessageID,
                isStreaming: false,
                isQuiet: !isSelfSync && honoursQuiet(messageContent.quiet, for: contact),
                forwardedFrom: messageContent.forwardedFrom,
                replyTo: acceptedReply(messageContent.replyTo, chat: contact.id, threadRootID: messageContent.threadRootMessageID),
                origin: messageContent.origin,
                secretRequest: messageContent.secretRequest,
                contactCard: messageContent.contactCard,
                location: messageContent.location,
                callSummary: messageContent.callFields.summary
            )
        )
    }

    /// `quiet` (docs/protocol.md) is honoured only in a chat with a roster **bot** — the one sender
    /// that copies in what the person already read elsewhere. A person's message is never silenced
    /// by a flag their client set.
    private func honoursQuiet(_ requested: Bool, for contact: TaoContact) -> Bool {
        requested && contact.kind == .bot
    }

    func didRegisterForRemoteNotifications(deviceToken: Data) {
        // A hermetic launch never asks for APNs registration. Drop a stray callback so its token is
        // never stored or uploaded.
        guard !launchEnvironment.isHermetic else { return }
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        pendingPushDeviceToken = token
        pushNotificationStatus = String(localized: "APNs token received.", comment: "Push row of Connection & Activity")
        Task { [weak self] in
            await self?.uploadPushTokenIfPossible()
        }
    }

    func didFailToRegisterForRemoteNotifications(error: Error) {
        guard !launchEnvironment.isHermetic else { return }
        pushNotificationStatus = String(localized: "APNs registration failed: \(error.localizedDescription)", comment: "Push row of Connection & Activity")
    }

    private func requestRemoteNotificationsIfNeeded() async {
        guard !launchEnvironment.isHermetic else { return }
        guard !didRequestRemoteNotifications else { return }
        didRequestRemoteNotifications = true

        do {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .denied {
                NSApplication.shared.registerForRemoteNotifications()
                pushNotificationStatus = String(localized: "Push alerts disabled; APNs token registration requested.", comment: "Push row of Connection & Activity")
                return
            }

            if settings.authorizationStatus == .notDetermined {
                let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
                guard granted else {
                    NSApplication.shared.registerForRemoteNotifications()
                    pushNotificationStatus = String(localized: "Push alerts not authorized; APNs token registration requested.", comment: "Push row of Connection & Activity")
                    return
                }
            }

            NSApplication.shared.registerForRemoteNotifications()
            pushNotificationStatus = String(localized: "Registering with APNs...", comment: "Push row of Connection & Activity")
        } catch {
            NSApplication.shared.registerForRemoteNotifications()
            pushNotificationStatus = String(localized: "Push alert request failed; APNs token registration requested.", comment: "Push row of Connection & Activity")
        }
    }

    /// The registration as it should be now: another tag, or a broker that began to take tags, sends it again.
    private func pushTokenRegistration(_ token: String) -> PushTokenRegistrationRequest {
        PushTokenRegistrationRequest(
            platform: "apns",
            environment: Self.apnsEnvironment,
            token: token,
            bundleID: Bundle.main.bundleIdentifier ?? "TaoS",
            pushTag: pushTag
        )
    }

    private func uploadPushTokenIfPossible() async {
        guard !launchEnvironment.isHermetic else { return }
        guard let token = pendingPushDeviceToken, account != nil else { return }
        guard uploadedPushDeviceToken != tokenUpload(pushTokenRegistration(token)) else { return }

        do {
            try await ensureServerReady()
            let payload = pushTokenRegistration(token)
            let upload = tokenUpload(payload)
            let _: PushTokenResponsePayload = try await signedJSON(
                method: "POST",
                path: "/v1/devices/\(deviceID)/push-token",
                payload: payload
            )
            uploadedPushDeviceToken = upload
            notePushTagTaken(payload.pushTag != nil)
            pushNotificationStatus = String(localized: "Push notifications ready.", comment: "Push row of Connection & Activity")
        } catch {
            pushNotificationStatus = String(localized: "Push token upload failed: \(error.localizedDescription)", comment: "Push row of Connection & Activity")
        }
    }

    /// docs/client.md "Several accounts", Receiving: the account on screen every 1.5 s, another every 5 s,
    /// cut short when it comes to the front.
    private func pauseBetweenPolls() async {
        let deadline = ContinuousClock.now + .seconds(5)
        try? await Task.sleep(for: .milliseconds(1500))
        while !isAccountShown, ContinuousClock.now < deadline, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(500)) }
    }

    func startInboxPolling() async {
        guard !launchEnvironment.isHermetic else { return }
        var reconnectDelay = 1.0
        var wasOnline = true
        // docs/client.md "Frozen accounts": a freeze stops the loop; the resume starts a new one.
        let epoch = freezeEpoch
        while !Task.isCancelled, frozenNotice == nil, keysLeftOutNotice == nil, deviceKeyBoundNotice == nil, freezeEpoch == epoch {
            let isOnline = await pollInbox(retries: 1, reportNoMessages: false)
            // G-10: one sweep per poll cycle, so a stream that died without a `done` stops typing.
            sweepStaleTyping()
            if isOnline {
                reconnectDelay = 1.0
                await refreshBotPresence()
                // docs/client.md "Contact Requests": at once when the connection is back, otherwise
                // every 5 minutes while the app is active.
                await refreshContactRequestsAfterStartup(onlyWhenDue: wasOnline)
                await refreshRosterIfDue()
                // docs/client.md "History Hydration" and "Inbox And Outgoing Messages": neither is
                // waited for, so a long upload or history never holds up receiving.
                retryHistoryIfDue(connectionReturned: !wasOnline)
                if wasOnline { retryPendingMessages() } else { outbox.retryNow() }
                await pauseBetweenPolls()
            } else {
                scheduleClientReconnect(delay: reconnectDelay)
                await waitForReconnect(delay: reconnectDelay)
                reconnectDelay = Self.nextReconnectDelay(reconnectDelay)
            }
            wasOnline = isOnline
        }
    }

    /// The identity an invitation makes, once its code checked out (docs/client.md "Registration by
    /// invitation"): a new account is never made any other way — no server, no account.
    private func createAccount() {
        guard snapshotOwnershipError == nil else { return }
        account = TaoAccount.generate()
        leftAccount = nil
        status = String(localized: "Local account ready.", comment: "Status line")
        saveSnapshot()
    }

    func beginSharingContact() {
        isSharingContact = true
    }

    func prepareContactShare(force: Bool = false) async {
        guard let account else {
            contactShareError = TaoClientError.missingAccount.localizedDescription
            return
        }
        if !force, currentContactShareBundle != nil {
            return
        }

        isCreatingContactShare = true
        contactShareError = nil
        defer { isCreatingContactShare = false }

        do {
            try await ensureServerReady()
            let request = ContactBundleCreateRequestPayload(
                title: displayName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                accountIDs: [account.accountID],
                expiresAt: nil
            )
            contactShareBundle = try await signedJSON(
                method: "POST",
                path: "/v1/contact-bundles",
                payload: request
            )
            status = String(localized: "Contact link ready.", comment: "Status line")
        } catch {
            contactShareError = error.localizedDescription
            status = String(localized: "Could not create contact link: \(error.localizedDescription)", comment: "Status line; the last argument is the reason")
        }
    }

    func copyContactShareLink() {
        guard let payload = currentContactShareBundle?.qrPayload else { return }
        copy(payload)
        status = String(localized: "Contact link copied.", comment: "Status line")
    }

    func beginAddingContact() {
        contactDraftName = ""
        contactDraftAccountID = ""
        contactBundleDraft = ""
        clearContactErrors()
        isAddingContact = true
    }

    /// Both inline footers of §4.5.1 go blank: the sheet opens clean, and every attempt starts by
    /// clearing the last one so a stale red line never sits under a field that has since changed.
    func clearContactErrors() {
        setContactBundleError(nil)
        setContactDraftError(nil)
    }

    /// Spec §7.1 rule 3: a new `@Published` is assigned only when it differs — two identical
    /// failures in a row must not republish the model while the sheet's fields have focus.
    private func setContactBundleError(_ message: String?) {
        guard contactBundleError != message else { return }
        contactBundleError = message
    }

    private func setContactDraftError(_ message: String?) {
        guard contactDraftError != message else { return }
        contactDraftError = message
    }

    func addContactFromDraft() async {
        let accountID = contactDraftAccountID.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = contactDraftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !accountID.isEmpty else { return }

        clearContactErrors()
        isResolvingContact = true
        defer { isResolvingContact = false }

        do {
            try await ensureServerReady()
            let publicAccount: AccountPublicPayload = try await signedRequest(
                method: "GET",
                path: "/v1/accounts/\(accountID)",
                body: Data()
            )
            noteFrozenMark(publicAccount)

            let contact = TaoContact(
                accountID: accountID,
                displayName: name.isEmpty ? publicAccount.displayName ?? "Bot \(shortAccount(accountID))" : name,
                encryptionPublicKey: publicAccount.encryptionPublicKey,
                avatar: publicAccount.avatar.flatMap { try? TaoImageAttachment(payload: $0) }?.avatarSized(),
                kind: .bot,
                avatarVideo: publicAccount.avatarVideo,
                signingPublicKey: publicAccount.signingPublicKey,
                keyBundle: publicAccount.keyBundle,
                trust: publicAccount.accountTrust,
                acceptsCalls: publicAccount.acceptsCalls == true,
                technical: publicAccount.technical == true,
                notificationSound: publicAccount.notificationSound
            )
            upsertContact(contact)
            _ = try? await upsertRosterEntry(contact, displayNameOverride: name.nilIfEmpty)
            selectedContactID = contact.id
            isAddingContact = false
            report(String(localized: "\(contact.displayName) added.", comment: "Toast; the argument is the contact\'s name"), kind: .success)
            saveSnapshot()
        } catch {
            // UX-04: the sheet shows this inline in red as well (`contactDraftError`).
            setContactDraftError(error.localizedDescription)
            report(String(localized: "Could not add contact: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    func addContactBundleFromDraft() async {
        let value = contactBundleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }

        clearContactErrors()
        isResolvingContact = true
        defer { isResolvingContact = false }

        // docs/client.md "Contact Requests": the field also takes a bare account id, which adds that
        // one person the way accepting their request does.
        let accountID = TaoQRCodePayload.accountID(from: value)
        do {
            if let accountID {
                try await importPerson(accountID: accountID)
            } else {
                let code = try TaoQRCodePayload.contactBundleCode(from: value)
                try await importContactBundle(code: code)
            }
            contactBundleDraft = ""
            isAddingContact = false
        } catch {
            setContactBundleError(error.localizedDescription)
            report(
                accountID == nil
                    ? String(localized: "Could not add bundle: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason")
                    : String(localized: "Could not add contact: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"),
                kind: .error
            )
        }
    }

    func addContactBundleFromQRPhoto(_ item: PhotosPickerItem) async {
        clearContactErrors()
        isResolvingContact = true
        defer { isResolvingContact = false }

        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw TaoClientError.invalidImage
            }
            try await importContactBundle(from: TaoCodeReader.read(imageData: data))
        } catch {
            setContactBundleError(error.localizedDescription)
            report(String(localized: "Code photo read failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    func addContactBundleFromQRImage(from url: URL) async {
        clearContactErrors()
        isResolvingContact = true
        defer { isResolvingContact = false }

        do {
            try await importContactBundle(from: TaoCodeReader.read(imageAt: url))
        } catch {
            setContactBundleError(error.localizedDescription)
            report(String(localized: "Code file read failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    private func importContactBundle(from scanned: TaoScannedCode) async throws {
        switch try scanned.payload() {
        case .contactBundle(let code):
            if let mark = scanned.serverMark, let host = accountsHost {
                switch host.owner(ofContactMark: mark, readBy: self) {
                case .reader:
                    break
                case .nobody:
                    throw TaoScanError.otherServer
                case .others:
                    isAddingContact = false
                    // The question comes up once the sheet is gone.
                    try? await Task.sleep(for: .milliseconds(500))
                    host.openContactCode(code, mark: mark)
                    return
                }
            }
            try await importContactBundle(code: code)
            contactBundleDraft = ""
            isAddingContact = false
        case .accountTransfer:
            // **Changed** (spec §4.5.1 / §4.18): the tab is called Account now, not QR.
            report(String(localized: "This code contains account keys. Import it from Settings > Account.", comment: "Toast"), kind: .error)
        case .transferInvitation:
            report(String(localized: "This is a transfer code. Use it in Settings › Account.", comment: "transfer_v2_wrong_place: a transfer code read where a contact was expected"), kind: .error)
        case .keyExport:
            report(
                String(localized: "This is an old passphrase-protected key export. Use a transfer code instead.", comment: "Toast"),
                kind: .error
            )
        case .safetyCode(let accountA, let accountB, _):
            // A code read from a picture is not the camera: it opens the code to compare.
            contactBundleDraft = ""
            isAddingContact = false
            openSafetyCodeLink(accountA: accountA, accountB: accountB)
        }
    }

    func handleIncomingURL(_ url: URL) {
        Task { [weak self] in
            await self?.handleTaoURL(url)
        }
    }

    private func handleTaoURL(_ url: URL) async {
        guard !launchEnvironment.isHermetic else {
            // Contact bundles need the server and transfer links would swap in a real identity.
            status = "TaoS links are disabled in \(launchEnvironment.hermeticName)."
            return
        }
        guard url.scheme?.lowercased() == "taos" else {
            report(String(localized: "Unsupported link: \(url.absoluteString)", comment: "Error toast; the last argument is the reason"), kind: .error)
            return
        }
        if let invite = TaoInviteLink.parseLink(url.absoluteString) {
            openInviteLink(invite)
            return
        }

        do {
            switch try TaoQRCodePayload.parse(url.absoluteString) {
            case .accountTransfer(let payload):
                requestTransferImport(payload, origin: .link)
            case .transferInvitation(let link):
                startTransferJoin(link, viaLink: true, place: .main)
            case .contactBundle(let code):
                // As on the iPhone: a contact link needs an account to add anybody to.
                guard account != nil else {
                    report(String(localized: "Set up your TaoS identity before adding contacts.", comment: "Toast"), kind: .error)
                    return
                }
                // A link says who it would add and waits for Add.
                let bundle = try await fetchContactBundle(code: code)
                presentContactBundleQuestion(code: code, bundle: bundle)
            case .keyExport:
                report(
                    String(localized: "This is an old passphrase-protected key export. Use a transfer code instead.", comment: "Toast"),
                    kind: .error
                )
            case .safetyCode(let accountA, let accountB, _):
                // A link never marks a code verified; it opens the code to compare.
                openSafetyCodeLink(accountA: accountA, accountB: accountB)
            }
        } catch {
            report(String(localized: "Could not import TaoS link: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    /// The question a contact link asks, or — when it adds nobody — the answer at once.
    func presentContactBundleQuestion(code: String, bundle: ContactBundleResponsePayload) {
        guard let question = TaoContactBundleQuestion(code: code, bundle: bundle, ownAccountID: account?.accountID) else {
            report(String(localized: "No new contacts in this link.", comment: "Result of importing a bundle that adds nobody"), kind: .info)
            return
        }
        pendingContactBundle = question
    }

    /// The question's Add: exactly the people it showed. The alert hands its own question back, so
    /// the order in which it clears its binding does not matter.
    func confirmContactBundle(_ presented: TaoContactBundleQuestion? = nil) {
        guard let question = presented ?? pendingContactBundle else { return }
        pendingContactBundle = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                try await importContactBundle(question.bundle, code: question.code)
            } catch {
                report(String(localized: "Could not import TaoS link: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
            }
        }
    }

    /// The question's Cancel: nothing is written.
    func cancelContactBundle() {
        pendingContactBundle = nil
    }

    /// docs/client.md "Key pinning and the safety code": the main window opens Contact Info at the
    /// code (`safetyCodeRequest`).
    func showSafetyCode(for contactID: String) {
        safetyCodeRequest = contactID
    }

    private func fetchContactBundle(code: String) async throws -> ContactBundleResponsePayload {
        guard let segment = taoPathSegment(code) else { throw TaoClientError.invalidURL }
        status = String(localized: "Opening contact bundle...", comment: "Status line")
        return try await request(
            method: "GET",
            path: "/v1/contact-bundles/\(segment)",
            body: Data(),
            headers: [:]
        )
    }

    private func importContactBundle(code: String) async throws {
        try await importContactBundle(fetchContactBundle(code: code), code: code)
    }

    private func importContactBundle(_ bundle: ContactBundleResponsePayload, code: String) async throws {
        try await ensureServerReady()

        var importedCount = 0
        for bundleContact in bundle.contacts {
            guard bundleContact.accountID != account?.accountID else { continue }
            let contact = TaoContact(
                accountID: bundleContact.accountID,
                displayName: bundleContact.displayName ?? "Contact \(shortAccount(bundleContact.accountID))",
                encryptionPublicKey: bundleContact.encryptionPublicKey,
                avatar: bundleContact.avatar.flatMap { try? TaoImageAttachment(payload: $0) }?.avatarSized(),
                // The bundle carries no kind, so this is a local default, not knowledge.
                kind: .person,
                avatarVideo: bundleContact.avatarVideo,
                signingPublicKey: bundleContact.signingPublicKey,
                keyBundle: bundleContact.keyBundle
            )
            upsertContact(contact)
            // G-13, as in `contactForIncoming`: a guess is never pushed. This used to send "person"
            // outright, which overwrote a stored `bot` — importing a bundle that listed a bot the
            // account already had demoted it on every device.
            _ = try? await upsertRosterEntry(contact, displayNameOverride: nil, assertsKind: false)
            // docs/client.md "Contact Requests", "One QR is enough": the bundle's code makes its
            // issuer's acceptance automatic, and the IAM that follows lets their client discover us.
            if (try? await requestSubscriptionForSend(contact: contact, bundleCode: code)) == "accepted" {
                try? await sendIAMIfNeeded(to: contact)
            }
            importedCount += 1
        }

        // One roster pull teaches the imported contacts what the server knows (a server-trusted bot
        // comes back as a bot); without it they showed as people until the next launch. iOS has
        // always done this.
        if importedCount > 0 {
            await syncRosterFromServer()
        }

        if let firstContact = bundle.contacts.first,
           let selected = contacts.first(where: { $0.accountID == firstContact.accountID }) {
            selectedContactID = selected.id
        }
        report(
            String(localized: "Imported \(importedCount) contacts.", comment: "Toast after contacts were imported from a contact link or QR"),
            kind: .success
        )
        saveSnapshot()
    }

    private static func contactBundleCode(fromDraft value: String) throws -> String {
        try TaoQRCodePayload.contactBundleCode(from: value)
    }

    /// Add Contact's link field holding a bare account id: that one person, added the way accepting
    /// their request adds them, and their chat opened. One's own id adds nobody.
    private func importPerson(accountID: String) async throws {
        guard accountID != account?.accountID else {
            report(String(localized: "No new contacts in this link.", comment: "Toast"), kind: .info)
            return
        }
        let contact = try await contactForPerson(accountID: accountID)
        try await addPerson(contact)
        report(String(localized: "\(contact.displayName) added.", comment: "Toast; the argument is the contact\'s name"), kind: .success)
        commitRosterSelection(contactID: contact.id)
    }

    // MARK: - Contact requests (docs/client.md "Contact Requests", spec §4.3.2)

    /// The contact a request or a pasted account id stands for: the roster's own when it is there,
    /// else one made from the account's public profile — as a `.person` that is only a local
    /// default, never pushed (G-13, see `addPerson`).
    func contactForPerson(accountID: String) async throws -> TaoContact {
        if let contact = contacts.first(where: { $0.accountID == accountID }) { return contact }
        let publicAccount: AccountPublicPayload = try await signedRequest(
            method: "GET",
            path: "/v1/accounts/\(accountID)",
            body: Data()
        )
        noteFrozenMark(publicAccount)
        return TaoContact(
            accountID: accountID,
            displayName: publicAccount.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? "Contact \(shortAccount(accountID))",
            encryptionPublicKey: publicAccount.encryptionPublicKey,
            avatar: publicAccount.avatar.flatMap { try? TaoImageAttachment(payload: $0) }?.avatarSized(),
            kind: .person,
            avatarVideo: publicAccount.avatarVideo,
            signingPublicKey: publicAccount.signingPublicKey,
            keyBundle: publicAccount.keyBundle,
            trust: publicAccount.accountTrust,
            acceptsCalls: publicAccount.acceptsCalls == true,
            technical: publicAccount.technical == true,
            notificationSound: publicAccount.notificationSound
        )
    }

    /// Removes a contact locally and tombstones it on the server so sibling devices drop it too.
    ///
    /// The local purge is optimistic so the sidebar reacts immediately. If the server rejects the
    /// removal the contact is restored, because the server roster stays canonical and would
    /// otherwise resurrect it at the next startup sync anyway.
    func removeContact(_ contact: TaoContact) {
        guard contact.accountID != account?.accountID, !contact.isSharedChat else { return }
        let restore = purgeContactLocally(contact.id)
        saveSnapshot()
        guard !launchEnvironment.isHermetic else {
            // No server roster to tombstone; a failed DELETE would otherwise restore the contact.
            report(String(localized: "Removed \(contact.displayName).", comment: "Toast; the argument is the contact\'s name"), kind: .success)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await removeRosterEntry(contact)
                // Catalogue class C (§4.21): the user asked for this, so it toasts as well as
                // writing `status` (G-17).
                report(String(localized: "Removed \(contact.displayName).", comment: "Toast; the argument is the contact\'s name"), kind: .success)
            } catch {
                restore()
                saveSnapshot()
                report(
                    String(localized: "Removing \(contact.displayName) failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"),
                    kind: .error
                )
            }
        }
    }

    /// Drops every local trace of one contact and returns a closure that puts it all back.
    private func purgeContactLocally(_ contactID: String) -> () -> Void {
        let index = contacts.firstIndex { $0.id == contactID }
        let contact = index.map { contacts[$0] }
        let messages = messagesByContact[contactID]
        let unread = unreadCountsByContact[contactID]
        let pins = pinsByContact[contactID]
        let banner = bannersByContact[contactID]
        let wasSelected = selectedContactID == contactID
        let hadSentIAM = sentIAMAccountIDs.contains(contactID)
        let pinnedChatIndex = pinnedChatIDs.firstIndex(of: contactID)
        let unreadAnchor = firstUnreadMessageIDByContact[contactID]
        let unreadAnchorIsThreadReply = firstUnreadIsThreadReplyByContact[contactID]
        // The visible band is a separate pair of maps from the anchor — `clearUnreadSeparator`
        // below wipes both — so a restore that puts back only the anchor loses the "Unread
        // Messages" band of a removal the server then refused (final audit).
        let unreadBand = unreadSeparators[contactID]
        let unreadBandIsThreadReply = unreadSeparatorIsThreadReplyByContact[contactID]
        let replyNotices = threadReplyNoticesByContact[contactID]
        // G-05: the chat's draft, edit and staged attachments go with it — and come back if the
        // server refuses the removal. Its threads' composers go too, keyed by their root ids.
        let composerState = composerStates[contactID]
        let threadRootIDs = Set((messages ?? []).map(\.id))
        let threadComposers = threadComposerStates.filter { threadRootIDs.contains($0.key) }

        contacts.removeAll { $0.id == contactID }
        messagesByContact[contactID] = nil
        unreadCountsByContact[contactID] = nil
        pinsByContact[contactID] = nil
        bannersByContact[contactID] = nil
        sentIAMAccountIDs.remove(contactID)
        clearTyping(contactID)
        // G-07: the removed chat's band and anchor go with it (and come back with the restore).
        firstUnreadMessageIDByContact[contactID] = nil
        firstUnreadIsThreadReplyByContact[contactID] = nil
        clearUnreadSeparator(for: contactID)
        threadReplyNoticesByContact[contactID] = nil
        if composerState != nil {
            composerStates[contactID] = nil
        }
        for rootID in threadComposers.keys {
            threadComposerStates[rootID] = nil
        }
        if pinnedChatIndex != nil {
            pinnedChatIDs.removeAll { $0 == contactID }
        }
        if wasSelected {
            detachedThreadRootMessageID = nil
            selectedThreadRootMessageID = nil
            // G-29 (**Changed**): no `contacts.first` fallback — the detail shows "No Chat Selected".
            selectedContactID = nil
        }

        return { [weak self] in
            guard let self, let contact else { return }
            if !contacts.contains(where: { $0.id == contactID }) {
                contacts.insert(contact, at: min(index ?? contacts.count, contacts.count))
            }
            messagesByContact[contactID] = messages
            unreadCountsByContact[contactID] = unread
            pinsByContact[contactID] = pins
            bannersByContact[contactID] = banner
            firstUnreadMessageIDByContact[contactID] = unreadAnchor
            firstUnreadIsThreadReplyByContact[contactID] = unreadAnchorIsThreadReply
            unreadSeparators[contactID] = unreadBand
            unreadSeparatorIsThreadReplyByContact[contactID] = unreadBandIsThreadReply
            threadReplyNoticesByContact[contactID] = replyNotices
            composerStates[contactID] = composerState
            for (rootID, state) in threadComposers {
                threadComposerStates[rootID] = state
            }
            if hadSentIAM {
                sentIAMAccountIDs.insert(contactID)
            }
            if let pinnedChatIndex, !pinnedChatIDs.contains(contactID) {
                pinnedChatIDs.insert(contactID, at: min(pinnedChatIndex, pinnedChatIDs.count))
            }
            if wasSelected {
                selectedContactID = contactID
            }
        }
    }

    func messages(for contactID: String) -> [TaoChatMessage] {
        messageListCache(for: contactID).rootMessages
    }

    func pins(for contactID: String) -> [TaoPinnedMessage] {
        pinsByContact[contactID, default: []]
    }

    func banner(for contactID: String) -> TaoChatBanner? {
        bannersByContact[contactID]
    }

    func syncChatMetadata(for contact: TaoContact) async {
        // Without a server both fetches fail, and their catch paths clear the pins and the banner.
        // We has neither: it is not a peer account (docs/client.md "We").
        guard !launchEnvironment.isHermetic, !contact.isSharedChat else { return }
        await syncPins(for: contact)
        await syncBanner(for: contact)
    }

    private func syncPins(for contact: TaoContact) async {
        do {
            let response: PinnedMessagesResponsePayload = try await signedRequest(
                method: "GET",
                path: "/v1/chats/\(contact.accountID)/pins",
                body: Data()
            )
            setPins(response.pins.map { pin in
                TaoPinnedMessage(
                    pinID: pin.pinID,
                    clientMessageID: pin.messageRef.clientMessageID,
                    transportMessageID: pin.messageRef.transportMessageID,
                    pinnedAt: taoSentAtDate(pin.pinnedAt)
                )
            }, for: contact.id)
        } catch {
            setPins([], for: contact.id)
        }
    }

    private func syncBanner(for contact: TaoContact) async {
        guard contact.kind == .bot, let account else {
            setBanner(nil, for: contact.id)
            return
        }
        do {
            let response: ChatBannerResponsePayload = try await signedRequest(
                method: "GET",
                path: "/v1/chats/\(contact.accountID)/banner",
                body: Data()
            )
            guard let banner = response.banner else {
                setBanner(nil, for: contact.id)
                return
            }
            // docs/client.md "Message authenticity": a banner is the bot's, or it is nothing.
            let signer = TaoEnvelopeVerification.signerAccountID(banner.envelope)
            guard verifyIncoming(banner.envelope, signingPublicKey: await signingKey(for: signer), fromHistory: true) == .take else {
                setBanner(nil, for: contact.id)
                return
            }
            let plaintext = try account.decrypt(envelope: banner.envelope)
            guard !taoIsFileGrant(plaintext) else { return }
            let decoded = try Self.decodeMessagePlaintext(plaintext)
            guard !decoded.isSkipped else {
                setBanner(nil, for: contact.id)
                return
            }
            setBanner(TaoChatBanner(
                text: decoded.text,
                messageID: banner.envelope.messageID,
                updatedAt: taoSentAtDate(banner.updatedAt)
            ), for: contact.id)
        } catch {
            setBanner(nil, for: contact.id)
        }
    }

    /// Opening a chat refetches its pins and banner, and the answer is almost always what is already
    /// shown. Every bubble reads `pinsByContact` (`pin(for:)`), so an unchanged write re-ran the
    /// whole timeline's layout once more per chat switch (§7.1 rule 3: assign only when different).
    private func setPins(_ pins: [TaoPinnedMessage], for contactID: String) {
        guard pinsByContact[contactID] != pins else { return }
        pinsByContact[contactID] = pins
    }

    private func setBanner(_ banner: TaoChatBanner?, for contactID: String) {
        guard bannersByContact[contactID] != banner else { return }
        bannersByContact[contactID] = banner
    }

    func pin(for message: TaoChatMessage) -> TaoPinnedMessage? {
        pinsByContact[message.contactID, default: []].first { pin in
            messageMatches(pin: pin, message: message)
        }
    }

    func togglePin(messageID: UUID) {
        guard let message = message(withID: messageID), !TaoSharedChat.isShared(message.contactID),
              let contact = contacts.first(where: { $0.id == message.contactID }) else { return }
        Task { [weak self] in
            await self?.togglePin(message: message, contact: contact)
        }
    }

    private func togglePin(message: TaoChatMessage, contact: TaoContact) async {
        guard !launchEnvironment.isHermetic else {
            toggleLocalPin(for: message, contactID: contact.id)
            return
        }
        do {
            try await ensureServerReady()
            if let existing = pin(for: message) {
                let _: PinnedMessagePayload = try await signedRequest(
                    method: "DELETE",
                    path: "/v1/chats/\(contact.accountID)/pins/\(existing.pinID)",
                    body: Data()
                )
                report(String(localized: "Unpinned.", comment: "Toast"), kind: .success, contactID: contact.id)
            } else {
                let request = PinMessageRequestPayload(
                    messageRef: ChatMessageRefPayload(
                        clientMessageID: message.clientMessageID,
                        transportMessageID: message.transportMessageID
                    )
                )
                let _: PinnedMessagePayload = try await signedJSON(
                    method: "POST",
                    path: "/v1/chats/\(contact.accountID)/pins",
                    payload: request
                )
                report(String(localized: "Pinned.", comment: "Toast"), kind: .success, contactID: contact.id)
            }
            await syncPins(for: contact)
        } catch {
            report(
                String(localized: "Pin failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"),
                kind: .error,
                contactID: contact.id
            )
        }
    }

    /// Hermetic launches keep pins in memory only (there is no server pin list to sync from).
    private func toggleLocalPin(for message: TaoChatMessage, contactID: String) {
        var pins = pinsByContact[contactID, default: []]
        if let existing = pin(for: message) {
            pins.removeAll { $0.pinID == existing.pinID }
            report(String(localized: "Unpinned.", comment: "Toast"), kind: .success, contactID: contactID)
        } else {
            pins.append(
                TaoPinnedMessage(
                    pinID: "local-pin-\(UUID().uuidString)",
                    clientMessageID: message.clientMessageID,
                    transportMessageID: message.transportMessageID,
                    pinnedAt: Date()
                )
            )
            report(String(localized: "Pinned.", comment: "Toast"), kind: .success, contactID: contactID)
        }
        pinsByContact[contactID] = pins
    }

    func jumpToPin(_ pin: TaoPinnedMessage, contactID: String) {
        guard let contact = contacts.first(where: { $0.id == contactID }) else { return }
        if let message = message(matching: pin, contactID: contactID) {
            revealMessage(message, contactID: contactID)
            return
        }
        guard let transportMessageID = pin.transportMessageID else {
            report(
                String(localized: "Pinned message is not loaded.", comment: "Toast"),
                kind: .error,
                contactID: contactID
            )
            return
        }
        Task { [weak self] in
            await self?.loadHistoryAroundPinnedMessage(
                transportMessageID,
                pin: pin,
                contact: contact
            )
        }
    }

    private func loadHistoryAroundPinnedMessage(
        _ transportMessageID: String,
        pin: TaoPinnedMessage,
        contact: TaoContact
    ) async {
        if let error = await loadHistoryAround(transportMessageID: transportMessageID) {
            report(
                String(localized: "Pinned message failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"),
                kind: .error,
                contactID: contact.id
            )
            return
        }
        if let message = message(matching: pin, contactID: contact.id) {
            revealMessage(message, contactID: contact.id)
        } else {
            report(
                String(localized: "Pinned message is not available.", comment: "Toast"),
                kind: .error,
                contactID: contact.id
            )
        }
    }

    /// Fetches and replays the history around one transport id — the "around" window a pin jump
    /// (§4.7.4) and a notification tap (§3.8, G-28) both need. Returns the error it failed with, so
    /// each caller words its own failure: a pin toasts, a notification tap has already opened the
    /// chat and stays quiet.
    private func loadHistoryAround(transportMessageID: String) async -> (any Error)? {
        guard account != nil else { return TaoClientError.missingAccount }
        do {
            let response: HistoryAroundResponsePayload = try await signedRequest(
                method: "GET",
                path: "/v1/history/\(deviceID)/around/\(transportMessageID)",
                body: Data(),
                query: "?limit=120"
            )
            let signingKeys = await self.signingKeys(for: response.messages)
            guard let currentAccount = self.account else { return TaoClientError.missingAccount }
            isReplayingHistory = true
            defer { isReplayingHistory = false }
            for item in taoHistoryReplayOrder(
                taoHistoryReplayItems(
                    messages: response.messages,
                    serverSequences: response.serverSequences
                ),
                fallbackOrder: .oldestFirst
            ) {
                let outcome = TaoEnvelopeVerification.check(
                    item.envelope, signingPublicKey: signingKeys[TaoEnvelopeVerification.signerAccountID(item.envelope)], chains: scope.keyChains,
                    fromHistory: true
                )
                guard noteVerification(of: item.envelope, outcome: outcome) == .take else { continue }
                ingestHistoryEnvelope(
                    item.envelope,
                    ownAccountID: currentAccount.accountID,
                    sortSequence: item.serverSequence
                )
            }
            saveSnapshot()
            return nil
        } catch {
            return error
        }
    }

    /// Puts one message on screen. A **thread reply** opens its thread first and the thread view then
    /// consumes the target, where the pre-redesign code scrolled the main timeline to a message it
    /// never shows and nothing happened (UX-16, design-spec §4.7.4). Shared by the pinned bar and by
    /// the notification route of §3.8.
    private func revealMessage(_ message: TaoChatMessage, contactID: String) {
        if let rootID = message.threadRootMessageID,
           let root = messagesByContact[contactID, default: []].first(where: { $0.threadIdentifier == rootID }) {
            openThread(for: root)
        }
        scrollTargetMessageID = message.id
    }

    private func message(matching pin: TaoPinnedMessage, contactID: String) -> TaoChatMessage? {
        messagesByContact[contactID, default: []].first { message in
            messageMatches(pin: pin, message: message)
        }
    }

    private func messageMatches(pin: TaoPinnedMessage, message: TaoChatMessage) -> Bool {
        if let clientMessageID = pin.clientMessageID,
           message.clientMessageID == clientMessageID {
            return true
        }
        if let transportMessageID = pin.transportMessageID,
           message.transportMessageID == transportMessageID {
            return true
        }
        return false
    }

    func pinPreview(_ pin: TaoPinnedMessage, contactID: String) -> String {
        if let message = message(matching: pin, contactID: contactID) {
            return message.previewText
        }
        return pin.clientMessageID ?? pin.transportMessageID ?? String(localized: "Pinned message")
    }

    func selectedThreadRootMessage(for contactID: String) -> TaoChatMessage? {
        guard let selectedThreadRootMessageID else { return nil }
        return messagesByContact[contactID, default: []].first { $0.id == selectedThreadRootMessageID }
    }

    var detachedThreadRootMessage: TaoChatMessage? {
        guard let detachedThreadRootMessageID else { return nil }
        for messages in messagesByContact.values {
            if let message = messages.first(where: { $0.id == detachedThreadRootMessageID }) {
                return message
            }
        }
        return nil
    }

    func threadMessages(for root: TaoChatMessage) -> [TaoChatMessage] {
        guard let rootID = root.threadIdentifier else { return [] }
        return messageListCache(for: root.contactID).threadMessagesByRootID[rootID] ?? []
    }

    func threadSummary(for message: TaoChatMessage) -> String? {
        message.threadSummary
    }

    /// The chat header's Threads list (spec §4.7.2): the chat's threads by their newest reply,
    /// newest first, at most `TaoUIThreadsList.limit`.
    func recentThreads(for contactID: String) -> [TaoThreadActivity<TaoChatMessage>] {
        // The list cache subscribes the caller to the messages even when the threads are cached.
        let ordered = messageListCache(for: contactID).allMessages
        if let cached = recentThreadsByContact[contactID] {
            return cached
        }
        let threads = taoRecentThreads(
            ordered,
            limit: TaoUIThreadsList.limit,
            threadRoot: \.threadRootMessageID,
            threadIdentifier: \.threadIdentifier
        )
        recentThreadsByContact[contactID] = threads
        return threads
    }

    /// A thread picked from the Threads list or the reply banner: it opens, and the timeline scrolls
    /// to its root with the flash highlight (`consumeScrollTarget`), the panel landing on the newest
    /// replies on its own.
    func jumpToThread(_ root: TaoChatMessage) {
        guard root.canStartThread else { return }
        openThread(for: root)
        scrollTargetMessageID = root.id
    }

    func openThread(for message: TaoChatMessage) {
        guard message.canStartThread else { return }
        // Opening the thread reads it: its reply notice is gone whichever branch runs below.
        clearThreadReplyNotice(for: message)
        let nextThreadRootID = message.id
        guard selectedThreadRootMessageID != nextThreadRootID else {
            _ = focusThreadComposer()
            return
        }

        if selectedThreadRootMessageID != nil {
            selectedThreadRootMessageID = nil
            DispatchQueue.main.async { [weak self] in
                self?.selectedThreadRootMessageID = nextThreadRootID
                _ = self?.focusThreadComposer()
            }
        } else {
            selectedThreadRootMessageID = nextThreadRootID
            _ = focusThreadComposer()
        }
    }

    func closeThread() {
        selectedThreadRootMessageID = nil
    }

    func openDetachedThread(for message: TaoChatMessage) {
        guard message.canStartThread else { return }
        clearThreadReplyNotice(for: message)
        detachedThreadRootMessageID = message.id
    }

    func closeDetachedThreadWindow() {
        detachedThreadRootMessageID = nil
    }

    func lastMessage(for contactID: String) -> String? {
        messageListCache(for: contactID).lastMessagePreview
    }

    /// The grouped timeline of one chat (spec §4.7.6), memoised — see `timelineLayoutByContact`.
    /// The band anchor is `@Published` state of its own, so it is part of the key rather than part
    /// of the invalidation.
    func timelineLayout(for contactID: String) -> TaoTimelineLayout {
        // The caches are `@ObservationIgnored`; a hit must still subscribe the caller to the source.
        access(keyPath: \.messagesByContact)
        let anchor = unreadSeparatorMessageID(for: contactID)
        if let cached = timelineLayoutByContact[contactID], cached.anchor == anchor {
            return cached.layout
        }
        let layout = TaoTimelineLayout(messages: messages(for: contactID), bandAnchor: anchor)
        timelineLayoutByContact[contactID] = (anchor: anchor, layout: layout)
        return layout
    }

    private func messageListCache(for contactID: String) -> TaoMessageListCache {
        access(keyPath: \.messagesByContact)
        if let cache = messageListCacheByContact[contactID] {
            return cache
        }

        let cache = TaoMessageListCache(messages: messagesByContact[contactID, default: []])
        messageListCacheByContact[contactID] = cache
        return cache
    }

    func unreadCount(for contactID: String) -> Int {
        unreadCountsByContact[contactID, default: 0]
    }

    func markChatRead(_ contactID: String) {
        // docs/protocol.md "Read State": the account's other devices learn that this chat was read.
        reportChatRead(contactID)
        // N-03 / §3.8: reading a chat takes its delivered banners out of Notification Centre, even
        // when the badge was already zero — a banner can arrive while the chat is open and read.
        clearDeliveredNotifications(for: contactID)
        // The thread-reply notices go even when the count is already zero: they are exactly the
        // replies the zero count never mentioned (§4.7.6).
        if threadReplyNoticesByContact[contactID] != nil {
            threadReplyNoticesByContact[contactID] = nil
        }
        guard unreadCountsByContact[contactID, default: 0] > 0 else { return }
        // G-07: reading the chat turns its first-unread anchor into the band the timeline draws, and
        // only this chat's — no other chat's anchor or band is touched.
        if let anchor = firstUnreadMessageIDByContact.removeValue(forKey: contactID) {
            let isThreadReply = firstUnreadIsThreadReplyByContact.removeValue(forKey: contactID) ?? false
            unreadSeparatorIsThreadReplyByContact[contactID] = isThreadReply
            if unreadSeparators[contactID] != anchor {
                unreadSeparators[contactID] = anchor
            }
        }
        unreadCountsByContact[contactID] = nil
        saveSnapshot()
    }

    private func incrementUnreadIfNeeded(for message: TaoChatMessage) {
        // A quiet bot message was already read elsewhere (docs/protocol.md `quiet`).
        guard !message.isOutgoing, !message.isQuiet else { return }
        // Shown on the call screen while the app is in front: read, like a message in the open chat.
        if isAppActive, calls.showsArtifact(clientMessageID: message.clientMessageID) {
            reportChatRead(message.contactID, including: message)
            return
        }
        // G-09 (M-LIST-08 **Changed**): the chat on screen stops suppressing the count while the app
        // is in the background — nobody is reading it there, and the Dock badge has to say so. On
        // activation `applicationDidBecomeActive()` marks it read again (design-spec §7.2 G-09).
        guard !(isAppActive && activeChatContact?.id == message.contactID) else {
            // Shown in the chat on screen, so read — on the account's other devices too.
            reportChatRead(message.contactID, including: message)
            return
        }
        let wasRead = unreadCountsByContact[message.contactID, default: 0] == 0
        unreadCountsByContact[message.contactID, default: 0] += 1
        // G-07: the anchor is the message the count went 0 → 1 on, and nothing later moves it.
        if wasRead {
            noteFirstUnread(message)
        }
    }

    func isContactOnline(_ contact: TaoContact) -> Bool {
        contact.kind == .bot && onlineContactAccountIDs.contains(contact.accountID)
    }

    func refreshBotPresence() async {
        // Failed presence requests would mark every bot offline; keep what the launch seeded.
        guard !launchEnvironment.isHermetic else { return }
        guard account != nil else { return }
        let bots = contacts.filter { $0.kind == .bot }
        guard !bots.isEmpty else {
            if !onlineContactAccountIDs.isEmpty { onlineContactAccountIDs = [] }
            return
        }

        var online: Set<String> = []
        for bot in bots {
            do {
                let presence: PresenceResponsePayload = try await signedRequest(
                    method: "GET",
                    path: "/v1/presence/\(bot.accountID)",
                    body: Data()
                )
                if presence.online {
                    online.insert(bot.accountID)
                }
            } catch {
                online.remove(bot.accountID)
            }
        }
        guard online != onlineContactAccountIDs else { return }
        onlineContactAccountIDs = online
    }

    /// `+` › "Photo or Video…" for one chat (§4.10). The panel and the movie → file routing
    /// are the kept ones (M-COMP-06 PRESERVE); what changed is where the result lands.
    /// `+` › "Photo or Video…" for one chat (§4.10). The panel takes several at once; each lands in
    /// the tray (docs/protocol.md "Several attachments"), a movie once it is converted.
    func choosePhotoVideoAttachment(for contactID: String) {
        guard !refuseWhileEditing(contactID: contactID) else { return }
        let urls = pickPhotoVideoURLs()
        guard !urls.isEmpty else { return }
        stagePicked(urls, photosOnly: true, into: .chat(contactID))
        focusComposerIfActive(contactID)
    }

    func chooseFileAttachment(for contactID: String) {
        guard !refuseWhileEditing(contactID: contactID) else { return }
        let urls = pickFileURLs()
        guard !urls.isEmpty else { return }
        stagePicked(urls, photosOnly: false, into: .chat(contactID))
        focusComposerIfActive(contactID)
    }

    /// `+` › "Photo or Video…" in a thread composer: the same panel and the same movie rule (§4.11).
    func choosePhotoVideoAttachment(forThreadRoot rootID: UUID) {
        guard !refuseWhileEditing(threadRoot: rootID) else { return }
        stagePicked(pickPhotoVideoURLs(), photosOnly: true, into: .thread(rootID))
    }

    /// `+` › "File…" in a thread composer (§4.11).
    func chooseFileAttachment(forThreadRoot rootID: UUID) {
        guard !refuseWhileEditing(threadRoot: rootID) else { return }
        stagePicked(pickFileURLs(), photosOnly: false, into: .thread(rootID))
    }

    /// What the panels picked, into the tray in order: "Photo or Video…" reads an image as a photo
    /// (and a movie as a video), "File…" reads anything that is not a movie as a file (M-COMP-06).
    private func stagePicked(_ urls: [URL], photosOnly: Bool, into target: TaoComposerTarget) {
        for url in urls {
            guard trayRoom(for: target) > 0 else {
                reportTrayFull(target)
                return
            }
            if TaoVideoTranscoder.isMovie(url) {
                // A movie is converted first (docs/protocol.md "Video attachments"), staged when ready.
                stageVideo(from: url, into: target)
            } else if photosOnly {
                guard let picked = loadPickedPhotoVideo(from: url) else { continue }
                stageInTray(picked, into: target)
            } else {
                guard let file = loadPickedFile(from: url) else { continue }
                stageInTray((nil, file), into: target)
            }
        }
    }

    private func pickPhotoVideoURLs() -> [URL] {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.image, .movie]
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }

    private func pickFileURLs() -> [URL] {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }

    // MARK: The tray (§4.10 ③)

    /// How many more things this composer's tray takes: the limit, less what is staged and the movies
    /// still converting or waiting to (`TaoAttachmentLimit.perMessage`).
    func trayRoom(for target: TaoComposerTarget) -> Int {
        let staged: Int
        switch target {
        case .chat(let contactID): staged = composer(for: contactID).staged.count
        case .thread(let rootID): staged = threadComposer(for: rootID).staged.count
        }
        let converting = (videoPreparations[target] == nil ? 0 : 1) + (queuedVideos[target]?.count ?? 0)
        return TaoAttachmentLimit.perMessage - staged - converting
    }

    private func reportTrayFull(_ target: TaoComposerTarget) {
        report(
            String(
                localized: "A message can carry up to \(TaoAttachmentLimit.perMessage) attachments.",
                comment: "Toast when the composer tray is full"
            ),
            kind: .error,
            contactID: contactID(of: target)
        )
    }

    /// Adds a photo and/or a file to the tray; refused with the toast when it is full.
    @discardableResult
    private func stageInTray(
        _ attachment: (image: TaoImageAttachment?, file: TaoFileAttachment?),
        into target: TaoComposerTarget
    ) -> Bool {
        let items = [attachment.image.map(TaoStagedAttachment.image), attachment.file.map(TaoStagedAttachment.file)]
            .compactMap { $0 }
        guard !items.isEmpty else { return true }
        guard trayRoom(for: target) >= items.count else {
            reportTrayFull(target)
            return false
        }
        switch target {
        case .chat(let contactID): mutateComposer(contactID) { $0.staged += items }
        case .thread(let rootID): mutateThreadComposer(rootID) { $0.staged += items }
        }
        return true
    }

    private func loadPickedPhotoVideo(from url: URL) -> (image: TaoImageAttachment?, file: TaoFileAttachment?)? {
        do {
            return try loadPhotoVideoAttachment(from: url)
        } catch {
            // G-17 class A: the user picked this file, so the failure answers them (§4.21).
            // Unscoped — the panel is shared by the chat and the thread composers.
            report(String(localized: "Attachment failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
            return nil
        }
    }

    private func loadPickedFile(from url: URL) -> TaoFileAttachment? {
        do {
            return try loadFileAttachment(from: url)
        } catch {
            report(String(localized: "File attach failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
            return nil
        }
    }

    /// Stages an image (or a movie, which becomes a file) that is already on disk. Unreachable from
    /// the UI today, exactly as before — it is the URL door the attach panel does not use.
    func attachImage(from url: URL, for contactID: String) {
        guard trayRoom(for: .chat(contactID)) > 0 else {
            reportTrayFull(.chat(contactID))
            return
        }
        if TaoVideoTranscoder.isMovie(url) {
            stageVideo(from: url, into: .chat(contactID))
            return
        }
        do {
            stageInTray(try loadPhotoVideoAttachment(from: url), into: .chat(contactID))
        } catch {
            report(String(localized: "Image attach failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error, contactID: contactID)
        }
    }

    private func loadAnyAttachment(from url: URL) throws -> (image: TaoImageAttachment?, file: TaoFileAttachment?) {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer {
            if isScoped {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: url)
        let documentType = Self.documentType(for: url)
        let mimeType = Self.mimeType(for: url, fallback: "application/octet-stream")
        if NSImage(data: data) != nil {
            return (
                TaoImageAttachment(
                    filename: url.lastPathComponent.isEmpty ? "image" : url.lastPathComponent,
                    mimeType: mimeType,
                    data: data
                ),
                nil
            )
        }

        return (
            nil,
            TaoFileAttachment(
                kind: Self.fileAttachmentKind(mimeType: mimeType, documentType: documentType),
                filename: url.lastPathComponent.isEmpty ? "file" : url.lastPathComponent,
                mimeType: mimeType,
                documentType: documentType,
                data: data
            )
        )
    }

    private func loadPhotoVideoAttachment(from url: URL) throws -> (image: TaoImageAttachment?, file: TaoFileAttachment?) {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer {
            if isScoped {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: url)
        let documentType = Self.documentType(for: url)
        let mimeType = Self.mimeType(for: url, fallback: "application/octet-stream")
        if NSImage(data: data) != nil {
            status = String(localized: "Image attached.", comment: "Status line")
            return (
                TaoImageAttachment(
                    filename: url.lastPathComponent.isEmpty ? "image" : url.lastPathComponent,
                    mimeType: mimeType,
                    data: data
                ),
                nil
            )
        }

        status = String(localized: "Video attached.", comment: "Status line")
        return (
            nil,
            TaoFileAttachment(
                kind: "video",
                filename: url.lastPathComponent.isEmpty ? "video" : url.lastPathComponent,
                mimeType: mimeType,
                documentType: documentType,
                data: data
            )
        )
    }

    private func loadFileAttachment(from url: URL) throws -> TaoFileAttachment {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer {
            if isScoped {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: url)
        status = String(localized: "File attached.", comment: "Status line")
        let documentType = Self.documentType(for: url)
        let mimeType = Self.mimeType(for: url, fallback: "application/octet-stream")
        return TaoFileAttachment(
            kind: Self.fileAttachmentKind(mimeType: mimeType, documentType: documentType),
            filename: url.lastPathComponent.isEmpty ? "file" : url.lastPathComponent,
            mimeType: mimeType,
            documentType: documentType,
            data: data
        )
    }

    /// Stages an audio file for one chat. Like `attachImage(from:for:)` this is the URL door nothing
    /// in the UI opens today (M-COMP-07 PRESERVE records the staged-audio row as unreachable); the
    /// slot still counts toward `canSendDraft(for:)`.
    func attachAudio(from url: URL, for contactID: String) {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer {
            if isScoped {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let data = try Data(contentsOf: url)
            _ = try AVAudioPlayer(data: data)

            mutateComposer(contactID) { state in
                state.stagedAudio = TaoAudioAttachment(
                    filename: url.lastPathComponent.isEmpty ? "audio" : url.lastPathComponent,
                    mimeType: Self.mimeType(for: url, fallback: "audio"),
                    data: data
                )
            }
            status = String(localized: "Audio attached.", comment: "Status line")
            Task { await transcribeStagedAudioIfNeeded(for: contactID) }
        } catch {
            report(String(localized: "Audio attach failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error, contactID: contactID)
        }
    }

    func refreshAudioDevices() {
        // Hermetic launches keep their placeholder device list instead of the real hardware names.
        guard !launchEnvironment.isHermetic else { return }
        audioInputDevices = Self.availableAudioInputDevices()
        audioOutputDevices = Self.availableAudioOutputDevices()

        if !selectedAudioInputDeviceID.isEmpty,
           !audioInputDevices.contains(where: { $0.id == selectedAudioInputDeviceID }) {
            selectedAudioInputDeviceID = ""
        }
        if !selectedAudioOutputDeviceID.isEmpty,
           !audioOutputDevices.contains(where: { $0.id == selectedAudioOutputDeviceID }) {
            selectedAudioOutputDeviceID = ""
        }
        saveSnapshot()
    }

    // MARK: - G-26 recording (timer, cancel, race fix, accessibility toggle)

    /// Press-down on the mic, or ⌘R (design-spec §4.10). The target chat is captured **here**, not at
    /// release (UX-39), and with no chat selected nothing starts at all (G-29).
    ///
    /// `fromKeyboard` only decides which hint the recording bar shows.
    func beginHoldRecording(fromKeyboard: Bool = false) {
        guard let contact = activeChatContact, canWrite(to: contact.id) else { return }
        if !isRecordingActive, isKeyboardRecording != fromKeyboard {
            isKeyboardRecording = fromKeyboard
        }
        applyRecording(recordingGate.handle(.press, now: Date()), target: contact.id)
    }

    /// Release of the mic or of R: stop and send, unless the clip is shorter than
    /// `TaoRecordingGate.minimumDuration` — then it is discarded and the bar says "Hold to record".
    func endHoldRecording() async {
        applyRecording(recordingGate.handle(.release, now: Date()))
    }

    /// Dragging off the mic, or Esc during a ⌘R hold: stop and throw the clip away (§4.10).
    func cancelHoldRecording() {
        applyRecording(recordingGate.handle(.cancel, now: Date()))
    }

    /// The accessibility default action of the mic button and Chat › Record Voice Message: start in
    /// the toggled state (⑥ Cancel · timer · Send) or stop and send.
    func toggleHoldRecording() async {
        let target = activeChatContact?.id
        if !isRecordingActive {
            guard let target, canWrite(to: target) else { return }
            if isKeyboardRecording { isKeyboardRecording = false }
        }
        applyRecording(recordingGate.handle(.toggle, now: Date()), target: target)
    }

    /// `NSApplication.didResignActiveNotification` during a hold (§5.1.3 "lost keyUp"): the hold
    /// becomes a toggled recording rather than running on invisibly or sending by surprise.
    func switchToToggledRecording() {
        applyRecording(recordingGate.handle(.appResignedActive, now: Date()))
    }

    /// Runs the gate's effects and republishes what the composer reads. The **only** place the
    /// recorder is started, stopped or discarded.
    private func applyRecording(_ effects: [TaoRecordingGate.Effect], target: String? = nil) {
        for effect in effects {
            switch effect {
            case .startRecorder:
                // Fix round 2: the previous take's hint ("Cancelled" / "Hold to record") outlives the
                // press that starts the next one, and the composer gives the hint priority over the
                // bar — so without this the new recording's dot and timer stay hidden behind a
                // message about the take before it.
                clearRecordingHint()
                recordingTargetContactID = target ?? activeChatContact?.id
                Task { await startVoiceRecording() }
            case .stopAndSend:
                let contactID = recordingTargetContactID
                Task { await stopVoiceRecording(send: true, to: contactID) }
            case .stopAndDiscard(let tooShort):
                Task { await stopVoiceRecording(send: false, to: nil) }
                if !tooShort {
                    // The gate names the too-short hint itself; a deliberate cancel gets this one.
                    showRecordingHint(Self.cancelledRecordingHint)
                }
            case .showHint(let hint):
                showRecordingHint(hint)
            }
        }
        syncRecordingState()
    }

    /// Spec §7.1 rule 3: each `@Published` is assigned only when it differs.
    private func syncRecordingState() {
        let startedAt: Date?
        let toggled: Bool
        let active: Bool
        switch recordingGate.phase {
        case .idle:
            startedAt = nil
            toggled = false
            active = false
        case .preparing(let mode, _):
            startedAt = nil
            toggled = mode == .toggled
            active = true
        case .recording(let at, let mode):
            startedAt = at
            toggled = mode == .toggled
            active = true
        }
        if recordingStartedAt != startedAt { recordingStartedAt = startedAt }
        if isToggledRecording != toggled { isToggledRecording = toggled }
        if isRecordingActive != active { isRecordingActive = active }
        if !active {
            recordingTargetContactID = nil
            if isKeyboardRecording { isKeyboardRecording = false }
        }
    }

    /// Shows the hint in **one** chat's composer: the chat the recording was aimed at (captured at
    /// press, UX-39), or the open one when the gate speaks before a target exists.
    private func showRecordingHint(_ hint: String) {
        let contactID = recordingTargetContactID ?? activeChatContact?.id
        recordingHintTask?.cancel()
        if recordingHint != hint { recordingHint = hint }
        if recordingHintContactID != contactID { recordingHintContactID = contactID }
        recordingHintTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.recordingHintDuration * 1_000_000_000))
            guard !Task.isCancelled, let self, recordingHint != nil else { return }
            recordingHint = nil
            if recordingHintContactID != nil { recordingHintContactID = nil }
        }
    }

    /// Takes the hint down now — a new recording replaces it (fix round 2).
    private func clearRecordingHint() {
        recordingHintTask?.cancel()
        recordingHintTask = nil
        if recordingHint != nil { recordingHint = nil }
        if recordingHintContactID != nil { recordingHintContactID = nil }
    }

    /// How long the bar keeps a discard hint up before the composer comes back.
    static let recordingHintDuration: TimeInterval = 1.4

    static var cancelledRecordingHint: String {
        String(localized: "Cancelled", comment: "Recording bar hint after a cancelled recording")
    }

    /// Raster types the broker accepts for a profile avatar, plus movies, which become a video
    /// avatar and its still. Offering anything wider in the picker would let a file be selected
    /// locally and then rejected when the profile is published.
    static let profileAvatarContentTypes: [UTType] = [.png, .jpeg, .gif, .webP, .heic, .heif, .movie]

    /// Mirrors `normalize_avatar` in the broker (Server/src/store/sqlite.rs).
    static let supportedProfileAvatarMIMETypes: Set<String> = [
        "image/png", "image/jpeg", "image/gif", "image/webp", "image/heic", "image/heif",
    ]

    func attachProfileAvatar(from url: URL) {
        if TaoVideoTranscoder.isMovie(url) {
            attachProfileAvatarVideo(from: url)
            return
        }
        let isScoped = url.startAccessingSecurityScopedResource()
        defer {
            if isScoped {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let data = try Data(contentsOf: url)
            guard data.count <= Self.maxProfileAvatarBytes else {
                throw TaoClientError.imageTooLarge(Self.maxProfileAvatarBytes)
            }
            guard NSImage(data: data) != nil else {
                throw TaoClientError.invalidImage
            }
            // Fail here rather than at publish time: the broker only stores these raster types.
            let mimeType = Self.imageMIMEType(for: url).lowercased()
            guard Self.supportedProfileAvatarMIMETypes.contains(mimeType) else {
                throw TaoClientError.invalidImage
            }

            guard let published = TaoImageAttachment(filename: "avatar", mimeType: mimeType, data: data)
                .publishedProfileAvatar() else {
                throw TaoClientError.invalidImage
            }
            profileAvatar = published
            // A photo replaces a video avatar; the profile `PUT` with the new still drops the video
            // on the broker as well.
            profileAvatarVideo = nil
            didRemoveProfileAvatarLocally = false
            isProfileAvatarUnpublished = true
            report(String(localized: "Avatar selected.", comment: "Toast"), kind: .success)
            saveSnapshot()
            scheduleProfileBroadcast()
        } catch {
            report(String(localized: "Avatar failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    /// A movie as the avatar (docs/protocol.md "Video avatars"): a square, silent loop of the first
    /// ten seconds at most, and its first frame as the usual 512 px still. The next profile
    /// broadcast publishes them in that order — the still with the profile `PUT`, then the video.
    private func attachProfileAvatarVideo(from url: URL) {
        guard !isPreparingProfileAvatarVideo else { return }
        isPreparingProfileAvatarVideo = true
        Task { @MainActor [weak self, scope] in
            let isScoped = url.startAccessingSecurityScopedResource()
            defer {
                if isScoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            do {
                let made = try await TaoAvatarVideoMaker.make(from: url)
                guard let still = TaoImageAttachment(filename: "avatar", mimeType: "image/jpeg", data: made.still)
                    .publishedProfileAvatar() else { throw TaoClientError.invalidImage }
                let reference = try scope.avatarVideos.store(made.video)
                guard let self else { return }
                self.isPreparingProfileAvatarVideo = false
                self.profileAvatar = still
                self.profileAvatarVideo = reference
                self.didRemoveProfileAvatarLocally = false
                self.isProfileAvatarUnpublished = true
                self.avatarVideoRevision &+= 1
                self.report(String(localized: "Avatar selected.", comment: "Toast"), kind: .success)
                self.saveSnapshot()
                self.scheduleProfileBroadcast()
            } catch {
                self?.isPreparingProfileAvatarVideo = false
                self?.report(String(localized: "Avatar failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
            }
        }
    }

    func clearProfileAvatar() {
        profileAvatar = nil
        profileAvatarVideo = nil
        didRemoveProfileAvatarLocally = true
        isProfileAvatarUnpublished = true
        report(String(localized: "Avatar removed.", comment: "Toast"), kind: .success)
        saveSnapshot()
        scheduleProfileBroadcast()
    }

    func scheduleProfileBroadcast() {
        profileBroadcastTask?.cancel()
        profileBroadcastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            await self?.broadcastProfileToRoster()
        }
    }

    func broadcastProfileToRoster() async {
        guard !launchEnvironment.isHermetic else {
            report(String(localized: "Profile saved.", comment: "Toast"), kind: .success)
            return
        }
        let people = contacts.filter { $0.kind == .person && $0.accountID != account?.accountID && !$0.isSharedChat }

        do {
            try await ensureServerReady()
            guard !people.isEmpty else {
                report(String(localized: "Profile saved.", comment: "Toast"), kind: .success)
                return
            }
            for contact in people {
                try await requestSubscriptionForSend(contact: contact)
                try await sendIAM(to: contact)
                sentIAMAccountIDs.insert(contact.accountID)
            }
            report(String(localized: "Profile shared.", comment: "Toast"), kind: .success)
            saveSnapshot()
        } catch {
            report(String(localized: "Profile share failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    // MARK: - G-05 composer state (per chat / per thread root)

    func composer(for contactID: String) -> TaoComposerState {
        composerStates[contactID] ?? TaoComposerState()
    }

    /// Spec §7.1 rule 3: publish only on a real change, and never keep an empty entry — so
    /// `composerStates` is exactly the set of chats holding something.
    private func setComposer(_ state: TaoComposerState, for contactID: String) {
        let next: TaoComposerState? = state.isEmpty ? nil : state
        guard composerStates[contactID] != next else { return }
        composerStates[contactID] = next
    }

    private func mutateComposer(_ contactID: String, _ mutate: (inout TaoComposerState) -> Void) {
        var state = composer(for: contactID)
        mutate(&state)
        setComposer(state, for: contactID)
    }

    /// The text binding of the composer (§7.2 G-05 "Binding"). A write of the same string is a no-op,
    /// which is what keeps the NSTextView from being rewritten on every keystroke round-trip.
    func setDraftText(_ text: String, for contactID: String) {
        guard composer(for: contactID).text != text else { return }
        mutateComposer(contactID) { $0.text = text }
        scheduleDraftPersistence()
    }

    /// Writes `drafts_by_contact` now: the chat was switched away from, or the app resigned active.
    /// Both callers fire constantly (every ↑/↓ in the chat list, every resign-active), so the write
    /// itself is conditional — see `persistDrafts()`.
    func flushDraft(for contactID: String) {
        _ = contactID
        draftPersistenceTask?.cancel()
        draftPersistenceTask = nil
        persistDrafts()
    }

    /// Edit mode needs text; otherwise text **or** any staged attachment will do (M-COMP-05).
    func canSendDraft(for contactID: String) -> Bool {
        let state = composer(for: contactID)
        guard !state.isEditing else { return !state.trimmedText.isEmpty }
        // A video still being converted goes with this message, so the message waits for it.
        guard videoPreparation(for: contactID) == nil else { return false }
        return !state.trimmedText.isEmpty || state.hasStagedAttachment
    }

    func sendOrSubmitDraft(for contactID: String) {
        if composer(for: contactID).isEditing {
            submitEdit(for: contactID)
        } else {
            sendDraftMessage(for: contactID)
        }
    }

    func sendDraftMessage(for contactID: String) {
        guard let contact = contacts.first(where: { $0.id == contactID }) else { return }
        guard videoPreparation(for: contactID) == nil else { return }
        var state = composer(for: contactID)
        let text = state.trimmedText
        // The whole tray goes as one message, the text its caption (docs/protocol.md "Several
        // attachments").
        let images = state.staged.images
        let files = state.staged.files
        let audio = state.stagedAudio
        guard !text.isEmpty || !images.isEmpty || audio != nil || !files.isEmpty else { return }

        let replyTo = state.replyTo
        state.text = ""
        state.staged = []
        state.stagedAudio = nil
        state.replyTo = nil
        setComposer(state, for: contactID)
        // G-07: one of the two callers of `clearUnreadSeparator` — answering ends the band (§7.2).
        clearUnreadSeparator(for: contactID)
        noPreviewNextOutgoing = scope.linkPreviews.takeDraftRemoval(text: text, chat: contactID)
        appendOutgoing(
            text: text, image: images.first, audio: audio, file: files.first,
            extraImages: Array(images.dropFirst()), extraFiles: Array(files.dropFirst()), replyTo: replyTo, to: contact
        )
    }

    func sendPlainMessage(_ text: String, to contact: TaoContact) -> String? {
        appendOutgoing(text: text, image: nil, audio: nil, file: nil, to: contact)
    }

    func appendToDraft(_ text: String, for contactID: String) {
        mutateComposer(contactID) { state in
            // What the person would come back to: an edit under way keeps its own text.
            if state.isEditing {
                state.preEditText = TaoReplyDraft.joined(state.preEditText, text)
            } else {
                state.text = TaoReplyDraft.joined(state.text, text)
            }
        }
        flushDraft(for: contactID)
    }

    /// The optimistic pending message plus its background delivery — the kept pipeline (M-COMP-08
    /// PRESERVE), factored out so "Send N items" can use it once per file.
    @discardableResult
    private func appendOutgoing(
        text: String,
        image: TaoImageAttachment?,
        audio: TaoAudioAttachment?,
        file: TaoFileAttachment?,
        extraImages: [TaoImageAttachment] = [],
        extraFiles: [TaoFileAttachment] = [],
        forwardedFrom: TaoForwardOrigin? = nil,
        contactCard: TaoContactCard? = nil,
        location: TaoLocation? = nil,
        replyTo: TaoReplyReference? = nil,
        to contact: TaoContact
    ) -> String? {
        // docs/client.md "Key pinning and the safety code": nothing is sealed to a key held aside.
        guard !isSendingPausedByKeyChange(contact.id) else {
            report(TaoClientError.contactKeyChanged(contact.displayName).localizedDescription, kind: .error, contactID: contact.id)
            return nil
        }
        let localMessage = TaoChatMessage(
            contactID: contact.id,
            text: text,
            image: image,
            audio: audio,
            file: file,
            extraImages: extraImages,
            extraFiles: extraFiles,
            isOutgoing: true,
            deliveryState: .pending,
            outboundText: text,
            clientMessageID: UUID().uuidString,
            forwardedFrom: forwardedFrom,
            replyTo: replyTo,
            contactCard: contactCard,
            location: location
        )
        if noPreviewNextOutgoing {
            noPreviewNextOutgoing = false
            scope.settings.noteNoPreview(localMessage.clientMessageID)
        }
        appendMessage(localMessage)
        setStatus(TaoStatusText.sending, .sending)
        saveSnapshot()

        Task { [weak self, localMessage] in
            await self?.deliverPendingMessage(messageID: localMessage.id)
        }
        return localMessage.clientMessageID
    }

    // MARK: Forwarding (G-21)

    /// A copy is an ordinary outgoing message, so it needs no new transport: only the attribution
    /// travels with it (`forwarded_from`, docs/protocol.md). One message goes to one chat (§4.14.2).
    func beginForward(_ message: TaoChatMessage) {
        guard canForward(message) else { return }
        forwardRequest = TaoForwardRequest(message: message)
    }

    /// Contact Info's **Share Contact…** (§4.15): the forward picker, We and Saved Messages among the
    /// targets, sends that chat a contact card.
    func beginSharingContactCard(_ contact: TaoContact) {
        guard !contact.isSharedChat, contact.accountID != account?.accountID else { return }
        forwardRequest = TaoForwardRequest(sharedContact: contact)
    }

    /// The chats the forward picker offers besides the directory's people and bots: We, while this
    /// account may write to it (design-spec §4.17.1).
    var forwardTargetChats: [TaoContact] {
        contacts.filter { $0.isSharedChat && canWrite(to: $0.id) }
    }

    func cancelForward() {
        forwardRequest = nil
    }

    func forwardMessage(_ message: TaoChatMessage, to contactID: String) {
        forwardRequest = nil
        guard canForward(message),
              let contact = contacts.first(where: { $0.id == contactID }),
              canWrite(to: contact.id) else { return }

        appendOutgoing(
            text: message.text,
            image: message.image,
            audio: message.audio,
            file: message.file,
            extraImages: message.extraImages,
            extraFiles: message.extraFiles,
            forwardedFrom: forwardOrigin(of: message),
            contactCard: message.contactCard,
            // A live location goes on as its current point (docs/protocol.md "Live locations").
            location: message.location?.forwarded,
            to: contact
        )
        // G-17 class A (§4.21): the user asked for this, and the copy lands in another chat than the
        // one they are looking at, so the toast is the only thing that answers them.
        report(String(localized: "Forwarded to \(contact.displayName).", comment: "Toast"), kind: .success)
    }

    /// The name a forwarded copy shows. This device's own label for the account wins over the one
    /// the forwarder sent, so a contact reads the same everywhere; an unknown account keeps the
    /// forwarder's label, which is all the receiver has.
    func forwardedName(for origin: TaoForwardOrigin) -> String {
        if let account, origin.accountID == account.accountID {
            return String(localized: "you", comment: "Forwarded-from name of the reader's own message")
        }
        if let known = contacts.first(where: { $0.accountID == origin.accountID }) {
            return known.displayName
        }
        return origin.displayName
    }

    /// A streaming row is still being written, and an empty one has nothing to copy.
    func canForward(_ message: TaoChatMessage) -> Bool {
        !message.isStreaming
            && (!message.text.isEmpty
                || message.image != nil
                || message.audio != nil
                || message.file != nil
                || message.contactCard != nil
                || message.location != nil)
    }

    /// Who the copy names. A copy of a copy keeps the **first** author rather than the last
    /// forwarder, and the name is this device's own label for them — the receiver may know the
    /// account under a different one, and §4.8.11 prefers its own roster name when it does.
    private func forwardOrigin(of message: TaoChatMessage) -> TaoForwardOrigin? {
        if let origin = message.forwardedFrom {
            return origin
        }
        if message.isOutgoing {
            guard let account else { return nil }
            return TaoForwardOrigin(accountID: account.accountID, displayName: displayName)
        }
        // In We the chat is not the author: the copy names the member who wrote it.
        if let author = message.authorAccountID {
            return TaoForwardOrigin(accountID: author, displayName: weAuthorName(author))
        }
        guard let source = contacts.first(where: { $0.id == message.contactID }) else { return nil }
        return TaoForwardOrigin(accountID: source.accountID, displayName: source.displayName)
    }

    // MARK: Replies (docs/client.md "Replies", client-ui.md §4.8.6a)

    /// What the swipe, the Mac's double-click and hover-bar button and the first reply item of the
    /// menu do here, by Settings › Quick reply (`replyMode`): on Auto, Reply in a chat with a
    /// person, Saved Messages, We and a group, Reply in Thread in a direct chat with a bot. Only
    /// Reply inside a thread and on a message that cannot start one.
    func defaultReply(in contactID: String, inThread: Bool = false, canStartThread: Bool = true) -> TaoReplies.DefaultReply {
        let contact = contacts.first { $0.id == contactID }
        let isDirectBotChat = contact.map { $0.kind == .bot && !$0.isSharedChat } ?? false
        return TaoReplies.defaultReply(mode: replyMode, isDirectBotChat: isDirectBotChat, inThread: inThread,
                                       canStartThread: canStartThread)
    }

    /// The default reply for this message: Reply in Thread only on a root that can start one
    /// (docs/client.md "Replies"). `threadRoot` is the thread view's root when it is shown there.
    func defaultReply(for message: TaoChatMessage, threadRoot: TaoChatMessage? = nil) -> TaoReplies.DefaultReply {
        defaultReply(in: message.contactID, inThread: threadRoot != nil || message.threadRootMessageID != nil,
                     canStartThread: message.canStartThread)
    }

    /// A message can be quoted when it has an id to name, an author this Mac knows, and the chat
    /// takes messages from this account. A streaming answer is not finished yet.
    func canReply(to message: TaoChatMessage) -> Bool {
        !message.isStreaming && message.secretRequest == nil && message.targetMessageID != nil
            && authorAccountID(of: message) != nil && canWrite(to: message.contactID)
    }

    /// Who wrote a message: this account for an outgoing one, the author in We and a group, the
    /// contact in a direct chat.
    private func authorAccountID(of message: TaoChatMessage) -> String? {
        if message.isOutgoing { return account?.accountID }
        if let author = message.authorAccountID { return author }
        return contacts.first { $0.id == message.contactID }?.accountID
    }

    /// The snapshot a reply to `message` carries (docs/client.md "Replies", "The snapshot").
    func replyReference(for message: TaoChatMessage) -> TaoReplyReference? {
        guard let id = message.targetMessageID, let author = authorAccountID(of: message) else { return nil }
        return TaoReplies.reference(
            messageID: id, authorAccountID: author, text: message.text,
            hasImage: message.image != nil, hasAudio: message.audio != nil,
            firstFileIsVideo: message.file.map(\.isVideo),
            hasLocation: message.location != nil, hasContact: message.contactCard != nil
        )
    }

    /// **Reply**: the reply bar over the composer the answer is written in — the chat's, or the
    /// thread's when the message is in one (`threadRoot` is the thread panel's root, for its root
    /// message) — and the field gets focus. An edit in that composer gives way (§4.8.6a).
    func startReply(to message: TaoChatMessage, threadRoot: TaoChatMessage? = nil) {
        guard canReply(to: message), let reference = replyReference(for: message) else { return }
        let root = threadRoot ?? message.threadRootMessageID.flatMap { rootID in
            messagesByContact[message.contactID, default: []].first { $0.threadIdentifier == rootID }
        }
        if let root {
            cancelThreadEdit(for: root.id)
            mutateThreadComposer(root.id) { $0.replyTo = reference }
            if threadRoot == nil, selectedThreadRootMessageID != root.id, detachedThreadRootMessageID != root.id {
                openThread(for: root)
            }
            threadComposerFocusRequest += 1
            return
        }
        cancelEdit(for: message.contactID)
        mutateComposer(message.contactID) { $0.replyTo = reference }
        focusComposerIfActive(message.contactID)
    }

    /// The default reply of `message` (the swipe, the hover bar).
    func performDefaultReply(to message: TaoChatMessage, threadRoot: TaoChatMessage? = nil) {
        switch defaultReply(for: message, threadRoot: threadRoot) {
        case .quote:
            startReply(to: message, threadRoot: threadRoot)
        case .thread:
            openThread(for: message)
        }
    }

    /// The chat composer's reply target, taken by a message sent around the text field (a voice note).
    private func takeComposerReply(_ contactID: String) -> TaoReplyReference? {
        let reply = composer(for: contactID).replyTo
        if reply != nil { mutateComposer(contactID) { $0.replyTo = nil } }
        return reply
    }

    /// ✕ or Esc on the chat composer's reply bar.
    func cancelReply(for contactID: String) {
        guard composer(for: contactID).replyTo != nil else { return }
        mutateComposer(contactID) { $0.replyTo = nil }
    }

    /// ✕ or Esc on a thread composer's reply bar.
    func cancelThreadReply(for rootID: UUID) {
        guard threadComposer(for: rootID).replyTo != nil else { return }
        mutateThreadComposer(rootID) { $0.replyTo = nil }
    }

    /// The reply bar's "Reply to <name>" and line, from the snapshot taken when the reply began.
    func replyBar(for reference: TaoReplyReference, in contactID: String) -> (name: String, line: String) {
        let quoted = quotedMessage(reference.messageID, in: contactID)
        let live = quoted.flatMap(replyReference(for:))
        return (replyAuthorName(reference.authorAccountID, in: contactID),
                TaoReplies.quoteLine(reference: reference, isDeleted: false, live: live))
    }

    /// The quote a reply's bubble shows (§4.8.6a), or nil when it is no reply — or one whose
    /// `reply_to` names a message of another thread, which shows as a plain message.
    func replyQuote(for message: TaoChatMessage) -> TaoReplyQuote? {
        guard let reference = message.replyTo else { return nil }
        let quoted = quotedMessage(reference.messageID, in: message.contactID)
        if let quoted, !TaoReplies.accepts(
            replyThreadRootID: message.threadRootMessageID,
            quoted: .thisChat(threadRootID: quoted.threadRootMessageID, threadIdentifier: quoted.threadIdentifier)
        ) {
            return nil
        }
        let isDeleted = quoted == nil && isKnownDeleted(reference.messageID, in: message.contactID)
        let live = quoted.flatMap { quotedReference($0) }
        let thumbnail = quoted?.image.flatMap { $0.data.isEmpty ? nil : $0.data }
        // docs/client.md "Replies", "Whose words": the author of the message held here, never the
        // snapshot's; an unheld quote names only a current participant, and says it is unheld.
        let author = TaoReplies.quotedAuthor(
            heldAuthor: quoted.flatMap { authorAccountID(of: $0) }, isHeld: quoted != nil,
            snapshotAuthor: reference.authorAccountID, ownAccountID: account?.accountID,
            isParticipant: { isCurrentParticipant($0, in: message.contactID) }
        )
        let name = author.map { replyAuthorName($0, in: message.contactID) }
        let isNotHeld = quoted == nil && !isDeleted
        return TaoReplyQuote(
            authorName: isNotHeld ? TaoReplies.unheldHeader(name) : name ?? "",
            line: TaoReplies.quoteLine(reference: reference, isDeleted: isDeleted, live: live),
            isDeleted: isDeleted,
            thumbnailKey: thumbnail == nil ? nil : quoted?.id.uuidString,
            thumbnailData: thumbnail,
            isNotHeld: isNotHeld
        )
    }

    /// A tap on the quote: the quoted message on screen with the flash highlight, its thread opened
    /// when it is a reply there; a toast when this Mac does not hold it.
    func jumpToQuoted(_ message: TaoChatMessage) {
        guard let reference = message.replyTo else { return }
        guard let quoted = quotedMessage(reference.messageID, in: message.contactID) else {
            report(TaoReplies.notFound, kind: .info, contactID: message.contactID)
            return
        }
        revealMessage(quoted, contactID: message.contactID)
    }

    /// The name over a quote: "You" for one's own, the roster name in a direct chat, the name We
    /// and the groups give the author otherwise.
    private func replyAuthorName(_ accountID: String, in contactID: String) -> String {
        if accountID == account?.accountID { return TaoReplies.you }
        if let known = contacts.first(where: { $0.accountID == accountID && !$0.isSharedChat }) {
            return known.displayName
        }
        return weAuthorName(accountID)
    }

    /// The quoted message as this Mac holds it in that chat, by client or transport id.
    private func quotedMessage(_ id: String, in contactID: String) -> TaoChatMessage? {
        messageListCache(for: contactID).message(withTargetID: id)
    }

    /// `replyReference(for:)` of a quoted message, memoised by its text: the quote line strips
    /// Markdown with regular expressions, and a bubble's body runs on every publish.
    private func quotedReference(_ message: TaoChatMessage) -> TaoReplyReference? {
        guard let id = message.targetMessageID, let author = authorAccountID(of: message) else { return nil }
        let text: String?
        if message.location != nil {
            text = nil
        } else if let memo = replySnapshotTextMemo[message.text] {
            text = memo
        } else {
            let computed = TaoReplies.snapshotText(message.text)
            if replySnapshotTextMemo.count > 512 { replySnapshotTextMemo.removeAll() }
            replySnapshotTextMemo[message.text] = .some(computed)
            text = computed
        }
        return TaoReplyReference(
            messageID: id, authorAccountID: author, text: text,
            media: TaoReplies.media(
                hasImage: message.image != nil, hasAudio: message.audio != nil,
                firstFileIsVideo: message.file.map(\.isVideo),
                hasLocation: message.location != nil, hasContact: message.contactCard != nil
            )
        )
    }

    /// Whether this Mac knows the message `id` of that chat was deleted (`TaoMessageDeletion`).
    private func isKnownDeleted(_ id: String, in contactID: String) -> Bool {
        deletedIDs(in: contactID).contains(id)
    }

    /// A received `reply_to`, kept only when it may stand (docs/protocol.md "replies"): one naming a
    /// message this Mac holds in another chat, or one outside the reply's thread, is dropped.
    private func acceptedReply(_ reply: TaoReplyReference?, chat: String, threadRootID: String?) -> TaoReplyReference? {
        guard let reply = reply?.validated else { return nil }
        let chats = replayedMessagesByContact ?? messagesByContact
        func matches(_ message: TaoChatMessage) -> Bool {
            message.clientMessageID == reply.messageID || message.transportMessageID == reply.messageID
        }
        let place: TaoReplies.QuotedPlace
        if let quoted = chats[chat]?.first(where: matches) {
            place = .thisChat(threadRootID: quoted.threadRootMessageID, threadIdentifier: quoted.threadIdentifier)
        } else if chats.contains(where: { $0.key != chat && $0.value.contains(where: matches) }) {
            place = .otherChat
        } else {
            place = .unknown
        }
        return TaoReplies.accepts(replyThreadRootID: threadRootID, quoted: place) ? reply : nil
    }

    /// The reply target of the composer a draft in `groupID` is written in: the chat's, or the
    /// thread's whose root is `threadRootID`.
    func composerReply(_ contactID: String, threadRootID: String?) -> TaoReplyReference? {
        guard let threadRootID else { return composer(for: contactID).replyTo }
        guard let root = messagesByContact[contactID, default: []].first(where: { $0.threadIdentifier == threadRootID }) else {
            return nil
        }
        return threadComposer(for: root.id).replyTo
    }

    /// The chat row's "Draft: …" rung (§4.3.1): the trimmed text, and nothing at all while this chat
    /// is in edit mode — an edit is not an unsent message.
    func draft(for contactID: String) -> String? {
        let state = composer(for: contactID)
        guard !state.isEditing else { return nil }
        return state.trimmedText.nilIfEmpty
    }

    /// The ✕ on one tray item (§4.10 ③).
    func removeStagedAttachment(_ id: UUID, for contactID: String) {
        mutateComposer(contactID) { $0.staged.removeAll { $0.id == id } }
    }

    func clearStagedAudio(for contactID: String) {
        mutateComposer(contactID) { $0.stagedAudio = nil }
    }

    // MARK: Thread composers (keyed by root local id)

    func threadComposer(for rootID: UUID) -> TaoThreadComposerState {
        threadComposerStates[rootID] ?? TaoThreadComposerState()
    }

    private func setThreadComposer(_ state: TaoThreadComposerState, for rootID: UUID) {
        let next: TaoThreadComposerState? = state.isEmpty ? nil : state
        guard threadComposerStates[rootID] != next else { return }
        threadComposerStates[rootID] = next
    }

    private func mutateThreadComposer(_ rootID: UUID, _ mutate: (inout TaoThreadComposerState) -> Void) {
        var state = threadComposer(for: rootID)
        mutate(&state)
        setThreadComposer(state, for: rootID)
    }

    func setThreadDraftText(_ text: String, for rootID: UUID) {
        guard threadComposer(for: rootID).text != text else { return }
        mutateThreadComposer(rootID) { $0.text = text }
    }

    /// The thread's own send button (**added** to the §7.2 G-05 list, the twin of
    /// `canSendDraft(for:)`; the view needs the same question about a thread).
    func canSendThreadDraft(for rootID: UUID) -> Bool {
        let state = threadComposer(for: rootID)
        guard !state.isEditing else { return !state.trimmedText.isEmpty }
        guard videoPreparation(forThreadRoot: rootID) == nil else { return false }
        return !state.trimmedText.isEmpty || state.hasStagedAttachment
    }

    func cancelThreadEdit(for rootID: UUID) {
        var state = threadComposer(for: rootID)
        guard state.isEditing else { return }
        state.editingMessageID = nil
        state.editingOriginalText = nil
        state.text = state.preEditText ?? ""
        state.preEditText = nil
        setThreadComposer(state, for: rootID)
    }

    /// Return / ✓ in a thread: submit the reply edit, or send the reply (§4.11).
    func submitThreadComposer(for root: TaoChatMessage) {
        var state = threadComposer(for: root.id)
        if let messageID = state.editingMessageID {
            let text = state.trimmedText
            state.editingMessageID = nil
            state.editingOriginalText = nil
            state.text = state.preEditText ?? ""
            state.preEditText = nil
            setThreadComposer(state, for: root.id)
            // Kept: a whitespace-only submit cancels instead of sending an empty message.
            guard !text.isEmpty else { return }
            submitEdit(messageID: messageID, text: text)
            return
        }

        let text = state.trimmedText
        let images = state.staged.images
        let files = state.staged.files
        guard !text.isEmpty || !images.isEmpty || !files.isEmpty, videoPreparation(forThreadRoot: root.id) == nil else { return }
        let replyTo = state.replyTo
        state.text = ""
        state.staged = []
        state.replyTo = nil
        setThreadComposer(state, for: root.id)
        sendThreadReply(text, root: root, images: images, files: files, replyTo: replyTo)
    }

    func removeThreadStagedAttachment(_ id: UUID, for rootID: UUID) {
        mutateThreadComposer(rootID) { $0.staged.removeAll { $0.id == id } }
    }

    // MARK: Draft persistence (debounced, never per keystroke)

    /// At most one write every `draftPersistenceInterval` while the user types: `saveSnapshot()`
    /// re-encodes every message, so a write per keystroke would be a re-encode per keystroke
    /// (spec §7.2 G-05 "Persistence").
    static let draftPersistenceInterval: TimeInterval = 2

    /// How many times drafts have actually been written. A plain counter, not `@Published`: the
    /// debounce test reads it and nothing re-renders because of it.
    @ObservationIgnored private(set) var draftPersistenceWrites = 0

    private func scheduleDraftPersistence() {
        guard draftPersistenceTask == nil else { return }
        draftPersistenceTask = Task { [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(TaoClientModel.draftPersistenceInterval * 1_000_000_000)
            )
            guard !Task.isCancelled else { return }
            self?.draftPersistenceTask = nil
            self?.persistDrafts()
        }
    }

    /// Writes only when the drafts differ from what the file already holds (fix round 2). The two
    /// `flushDraft` callers are a chat switch and resign-active, and a chat switch is one arrow key
    /// in the sidebar (§5.1.2): without this guard every ↑/↓ re-encodes every cached message and
    /// rewrites `client-state.json` (megabytes on a real roster) with nothing new to say.
    private func persistDrafts() {
        guard persistedDrafts != lastPersistedDrafts || snapshotFailures.isFailing else { return }
        draftPersistenceWrites += 1
        saveSnapshot()  // records `lastPersistedDrafts` itself, so a failed write is retried
    }

    /// What `drafts_by_contact` holds: the text the user would see coming back to this chat. While a
    /// chat is editing a message, that is the draft the edit interrupted, never the edit itself.
    private static func persistedDraft(_ state: TaoComposerState) -> String? {
        let text = state.isEditing ? (state.preEditText ?? "") : state.text
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    fileprivate var persistedDrafts: [String: String] {
        composerStates.compactMapValues(Self.persistedDraft)
    }

    // MARK: Editing (M-REACT-03, §4.10 ④)

    /// Edit is offered on it: a message of mine that has text, in a chat I can still write to.
    func canEdit(_ message: TaoChatMessage) -> Bool {
        message.isOutgoing
            && message.targetMessageID != nil
            && !message.isStreaming
            && !message.parsedMessage.text.isEmpty
            && canWrite(to: message.contactID)
    }

    /// ↑ in an empty composer: edits my newest message of that chat, or my newest reply of that
    /// thread. False when the composer holds anything (text, an edit, a quote, attachments) or there
    /// is nothing to edit; the key then keeps its usual meaning.
    func editLastMessage(from target: TaoComposerTarget) -> Bool {
        let shown: [TaoChatMessage]
        switch target {
        case .chat(let contactID):
            guard composer(for: contactID).isEmpty, videoPreparation(for: contactID) == nil else { return false }
            shown = messages(for: contactID)
        case .thread(let rootID):
            guard threadComposer(for: rootID).isEmpty, videoPreparation(forThreadRoot: rootID) == nil,
                  let root = message(localID: rootID) else { return false }
            shown = threadMessages(for: root)
        }
        guard let mine = shown.last(where: canEdit) else { return false }
        beginEdit(messageID: mine.id)
        return true
    }

    /// Routes by message: a root edits in its chat's composer, a thread reply in **that thread's**
    /// composer, so a reply edit never touches the main draft (Appendix A #7, UX-22).
    func beginEdit(messageID: UUID) {
        guard let located = locateMessage(messageID), canWrite(to: located.contactID),
              let message = messagesByContact[located.contactID]?[located.index],
              message.isOutgoing else { return }
        // The one line the edit accessory shows (§4.10 ④), resolved here rather than in `body`.
        let accessoryText = TaoPreviewText.plain(message.parsedMessage.text)

        if let rootTransportID = message.threadRootMessageID,
           let root = messagesByContact[located.contactID]?
               .first(where: { $0.threadIdentifier == rootTransportID }) {
            mutateThreadComposer(root.id) { state in
                if !state.isEditing {
                    state.preEditText = state.text
                }
                // §4.8.6a: Edit replaces the reply bar.
                state.replyTo = nil
                state.editingMessageID = messageID
                state.editingOriginalText = accessoryText
                state.text = message.text
            }
            threadComposerFocusRequest += 1
            return
        }

        mutateComposer(located.contactID) { state in
            if !state.isEditing {
                state.preEditText = state.text
            }
            // §4.8.6a: Edit replaces the reply bar.
            state.replyTo = nil
            state.editingMessageID = messageID
            state.editingOriginalText = accessoryText
            state.text = message.text
        }
        // §4.10: `beginEdit` gives the field focus (UX-34/36).
        focusComposerIfActive(located.contactID)
    }

    /// Esc or ⊗: the edit goes away and the draft it interrupted comes back (**new**, §4.10).
    /// Staged attachments are untouched — they were only hidden.
    func cancelEdit(for contactID: String) {
        var state = composer(for: contactID)
        guard state.isEditing else { return }
        state.editingMessageID = nil
        state.editingOriginalText = nil
        state.text = state.preEditText ?? ""
        state.preEditText = nil
        setComposer(state, for: contactID)
    }

    /// Return / ✓ while editing. The pre-edit draft comes back here too: `beginEdit` borrowed the
    /// field, and giving it back on submit as well as on cancel is the only reading under which the
    /// saved draft is never lost. `submitEdit` still never ships the staged attachments (kept).
    func submitEdit(for contactID: String) {
        var state = composer(for: contactID)
        guard let messageID = state.editingMessageID else { return }
        let text = state.trimmedText
        state.editingMessageID = nil
        state.editingOriginalText = nil
        state.text = state.preEditText ?? ""
        state.preEditText = nil
        setComposer(state, for: contactID)
        // Kept: an empty submit silently cancels.
        guard !text.isEmpty else { return }
        submitEdit(messageID: messageID, text: text)
    }

    /// THE primitive (spec §7.2 G-05): validation, `isEdited`, the edit + self-sync send and the
    /// "Edited." / "Edit failed: …" catalogue lines, with no composer involved at all.
    func submitEdit(messageID: UUID, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let located = locateMessage(messageID) else { return }
        guard let contact = contacts.first(where: { $0.id == located.contactID }) else { return }
        var list = messagesByContact[located.contactID] ?? []
        guard located.index < list.count else { return }
        var message = list[located.index]
        guard let target = message.targetMessageID else { return }

        message.text = trimmed
        message.outboundText = trimmed
        message.isEdited = true
        // Keyed by the time the payload carries, so an older edit delivered again loses.
        let at = scope.clock.sentAtNow()
        var order = message.updateOrder ?? TaoMessageUpdateOrder()
        _ = order.admitsEdit(TaoUpdateKey(at: at, id: ""))
        message.updateOrder = order
        list[located.index] = message
        messagesByContact[located.contactID] = list
        saveSnapshot()

        Task { [weak self] in
            await self?.sendEdit(target: target, text: trimmed, at: at, to: contact)
        }
    }

    /// Every staging door refuses while that composer is editing, with the kept string (§4.10).
    @discardableResult
    private func refuseWhileEditing(contactID: String) -> Bool {
        guard composer(for: contactID).isEditing else { return false }
        report(String(localized: "Finish editing before sending attachments.", comment: "Toast"), kind: .error, contactID: contactID)
        return true
    }

    @discardableResult
    private func refuseWhileEditing(threadRoot rootID: UUID) -> Bool {
        guard threadComposer(for: rootID).isEditing else { return false }
        report(
            String(localized: "Finish editing before sending attachments.", comment: "Toast"),
            kind: .error,
            contactID: threadRootContactID(rootID)
        )
        return true
    }

    /// §5.1.6: a drop is refused **at the drop**, not at Send. Both drop paths ask here first, so a
    /// drop of several files while the composer is editing reports once and never opens the sheet
    /// (fix round 2: only the one-file path used to refuse, through `stageAttachment`).
    @discardableResult
    func refuseDropWhileEditing(contactID: String) -> Bool {
        refuseWhileEditing(contactID: contactID)
    }

    @discardableResult
    func refuseDropWhileEditing(threadRoot rootID: UUID) -> Bool {
        refuseWhileEditing(threadRoot: rootID)
    }

    /// Whether that composer is editing — the drop highlight is suppressed while it is (§5.1.6: the
    /// dashed inset must not advertise a drop that is going to be refused).
    func isComposerEditing(for contactID: String) -> Bool {
        composer(for: contactID).isEditing
    }

    func isThreadComposerEditing(for rootID: UUID) -> Bool {
        threadComposer(for: rootID).isEditing
    }

    private func threadRootContactID(_ rootID: UUID) -> String? {
        message(withID: rootID)?.contactID
    }

    /// Focus requests are edge-triggered counters; only the chat the user is looking at gets one.
    private func focusComposerIfActive(_ contactID: String) {
        guard selectedContactID == contactID else { return }
        composerFocusRequest += 1
    }

    // MARK: - G-27 staging (paste, drop) — nothing is sent behind the user's back any more

    /// ⌘V or Edit › Paste in a composer (docs/client.md "Copy and paste of photos and videos").
    /// Returns true when the paste was media, which then joins the tray and consumes the key; false
    /// leaves it to the text view, so text — spreadsheet cells included (UX-29) — pastes as text.
    @discardableResult
    func stageClipboardMedia(from pasteboard: NSPasteboard = .general, into target: TaoComposerTarget) -> Bool {
        let media = TaoPastedMedia.read(from: pasteboard)
        if case .nothing = media { return false }
        // Kept (M-KB-02 PRESERVE): while editing the paste is refused but the key is still swallowed.
        switch target {
        case .chat(let contactID):
            guard canWrite(to: contactID), !refuseWhileEditing(contactID: contactID) else { return true }
        case .thread(let rootID):
            guard !refuseWhileEditing(threadRoot: rootID) else { return true }
        }
        switch media {
        case .nothing:
            break
        case .files(let urls):
            stageDroppedFiles(urls, into: target)
        case .images(let images):
            let stamp = Self.attachmentTimestamp()
            for (index, image) in images.enumerated() {
                let suffix = index == 0 ? "" : "-\(index + 1)"
                let attachment = TaoImageAttachment(
                    filename: "pasted-image-\(stamp)\(suffix).\(image.type.preferredFilenameExtension ?? "png")",
                    mimeType: image.type.preferredMIMEType ?? "image/png",
                    data: image.data
                )
                guard stageInTray((attachment, nil), into: target) else { break }
            }
        case .videos(let videos):
            let stamp = Self.attachmentTimestamp()
            for (index, video) in videos.enumerated() {
                guard trayRoom(for: target) > 0 else {
                    reportTrayFull(target)
                    break
                }
                do {
                    let suffix = index == 0 ? "" : "-\(index + 1)"
                    let name = "pasted-video-\(stamp)\(suffix).\(video.type.preferredFilenameExtension ?? "mov")"
                    let directory = try Self.pastedCopyDirectory()
                    let url = directory.appendingPathComponent(name)
                    try video.data.write(to: url)
                    stageVideo(from: url, into: target) { try? FileManager.default.removeItem(at: directory) }
                } catch {
                    report(String(localized: "Attachment failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error, contactID: contactID(of: target))
                }
            }
        case .promised(let receivers):
            stagePromisedFiles(receivers, into: target)
        }
        return true
    }

    /// Asks the app that promised these files to write them, and stages each as it arrives.
    private func stagePromisedFiles(_ receivers: [NSFilePromiseReceiver], into target: TaoComposerTarget) {
        let directory: URL
        do {
            directory = try Self.pastedCopyDirectory()
        } catch {
            report(String(localized: "Attachment failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error, contactID: contactID(of: target))
            return
        }
        for receiver in receivers {
            receiver.receivePromisedFiles(atDestination: directory, options: [:], operationQueue: .main) { url, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let error {
                        self.report(String(localized: "Attachment failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error,
                                    contactID: self.contactID(of: target))
                        return
                    }
                    self.stageDroppedFiles([url], into: target)
                }
            }
        }
    }

    /// A folder of its own for bytes a paste had no file for, under the temporary directory.
    private static func pastedCopyDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TaoSPasted", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Dropped files (§5.1.6, **Changed**): every one of them goes into the tray, in the order dropped
    /// — a movie once it is converted — up to `TaoAttachmentLimit.perMessage`; the rest are refused
    /// with one toast. Refused while editing (the kept toast).
    func stageDroppedFiles(_ urls: [URL], into target: TaoComposerTarget) {
        switch target {
        case .chat(let contactID):
            guard canWrite(to: contactID), !refuseWhileEditing(contactID: contactID) else { return }
        case .thread(let rootID):
            guard !refuseWhileEditing(threadRoot: rootID) else { return }
        }
        for url in urls {
            guard trayRoom(for: target) > 0 else {
                reportTrayFull(target)
                return
            }
            if TaoVideoTranscoder.isMovie(url) {
                stageVideo(from: url, into: target)
                continue
            }
            do {
                // The kept movie → kind "video" rule and the kept 4 MiB / 64 MiB limits (M-ATT-06).
                stageInTray(try loadAnyAttachment(from: url), into: target)
            } catch {
                report(String(localized: "Attachment failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error, contactID: contactID(of: target))
            }
        }
    }

    /// One dropped file, into a chat's tray.
    func stageAttachment(from url: URL, for contactID: String) {
        stageDroppedFiles([url], into: .chat(contactID))
    }

    func stageAttachment(from url: URL, forThreadRoot rootID: UUID) {
        stageDroppedFiles([url], into: .thread(rootID))
    }

    /// Turns the item providers of an `.onDrop` into file URLs (the kept loader), then hands them to
    /// `stage`. Everything the drop paths share lives here, including the kept "Drop failed: …".
    func loadDroppedFileURLs(
        from providers: [NSItemProvider],
        contactID: String?,
        completion: @escaping ([URL]) -> Void
    ) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !fileProviders.isEmpty else { return false }

        // The providers answer one by one, out of order and off the main actor; the collector keeps
        // the dropped order and fires once, when the last one has answered.
        let collector = TaoDroppedURLCollector(expected: fileProviders.count)
        for (index, provider) in fileProviders.enumerated() {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                Task { @MainActor [weak self] in
                    var url: URL?
                    if let error {
                        self?.report(String(localized: "Drop failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error, contactID: contactID)
                    } else if let loaded = Self.fileURL(from: item) {
                        url = loaded
                    } else {
                        self?.report(String(localized: "Drop failed: unsupported file payload.", comment: "Toast"), kind: .error, contactID: contactID)
                    }
                    guard let urls = collector.record(url, at: index), !urls.isEmpty else { return }
                    completion(urls)
                }
            }
        }
        return true
    }

    // MARK: Video messages (docs/protocol.md "Video attachments")

    func videoPreparation(for contactID: String) -> TaoVideoPreparation? {
        videoPreparations[.chat(contactID)]
    }

    func videoPreparation(forThreadRoot rootID: UUID) -> TaoVideoPreparation? {
        videoPreparations[.thread(rootID)]
    }

    /// The ✕ on the composer's "Preparing video…" row: that movie is dropped, and the next one
    /// waiting for this composer starts.
    func cancelVideoPreparation(_ target: TaoComposerTarget) {
        videoPreparationCancels[target]?()
        finishVideoPreparation(target)
        startNextQueuedVideo(target)
    }

    /// A picked, dropped or pasted movie is converted first and lands in that composer's tray when
    /// ready; meanwhile the composer shows the progress and cannot send. Movies convert one at a
    /// time: a second one waits its turn (`queuedVideos`) rather than replacing the first. `cleanup`
    /// removes the copy the movie came in, once the conversion has read it.
    private func stageVideo(from url: URL, into target: TaoComposerTarget, cleanup: (@Sendable () -> Void)? = nil) {
        guard videoPreparations[target] == nil else {
            queuedVideos[target, default: []].append(TaoQueuedVideo(url: url, cleanup: cleanup))
            return
        }
        let preparation = TaoVideoPreparation(id: UUID(), filename: url.lastPathComponent, progress: 0)
        videoPreparations[target] = preparation
        let progress: @Sendable (Double) -> Void = { fraction in
            Task { @MainActor [weak self] in
                self?.updateVideoPreparation(target, id: preparation.id, progress: fraction)
            }
        }
        let task = Task { [weak self] in
            defer { cleanup?() }
            do {
                let file = try await Self.preparedVideoAttachment(from: url, progress: progress)
                guard let self, self.videoPreparations[target]?.id == preparation.id else { return }
                self.finishVideoPreparation(target)
                // Its place was kept while it converted, so the tray has room for it.
                switch target {
                case .chat(let contactID): self.mutateComposer(contactID) { $0.staged.append(.file(file)) }
                case .thread(let rootID): self.mutateThreadComposer(rootID) { $0.staged.append(.file(file)) }
                }
                self.status = String(localized: "Video attached.", comment: "Status line")
                self.startNextQueuedVideo(target)
            } catch {
                guard let self, self.videoPreparations[target]?.id == preparation.id else { return }
                self.finishVideoPreparation(target)
                self.startNextQueuedVideo(target)
                guard !taoMiniAppIsCancellation(error) else { return }
                self.report(String(localized: "Video attach failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error,
                            contactID: self.contactID(of: target))
            }
        }
        videoPreparationCancels[target] = { task.cancel() }
    }

    private func startNextQueuedVideo(_ target: TaoComposerTarget) {
        guard videoPreparations[target] == nil, var queue = queuedVideos[target], !queue.isEmpty else { return }
        let next = queue.removeFirst()
        queuedVideos[target] = queue.isEmpty ? nil : queue
        stageVideo(from: next.url, into: target, cleanup: next.cleanup)
    }

    private func finishVideoPreparation(_ target: TaoComposerTarget) {
        videoPreparations[target] = nil
        videoPreparationCancels[target] = nil
    }

    /// Whole percents only: the composer redraws on every change.
    private func updateVideoPreparation(_ target: TaoComposerTarget, id: UUID, progress: Double) {
        guard var preparation = videoPreparations[target], preparation.id == id else { return }
        let rounded = (min(1, max(0, progress)) * 100).rounded() / 100
        guard rounded != preparation.progress else { return }
        preparation.progress = rounded
        videoPreparations[target] = preparation
    }

    private func contactID(of target: TaoComposerTarget) -> String? {
        switch target {
        case .chat(let contactID): contactID
        case .thread(let rootID): message(withID: rootID)?.contactID
        }
    }

    /// The attachment a movie becomes: an MP4 with its poster, length and displayed size.
    private static func preparedVideoAttachment(
        from url: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> TaoFileAttachment {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer {
            if isScoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let prepared = try await TaoVideoTranscoder.prepare(url, progress: progress)
        return TaoFileAttachment(
            kind: "video",
            filename: prepared.filename,
            mimeType: TaoVideoTranscoder.mimeType,
            documentType: TaoVideoTranscoder.documentType,
            data: prepared.data,
            video: prepared.details
        )
    }

    private func preparePendingFile(messageID: UUID, recipient: String) async throws {
        guard let message = message(withID: messageID), let account,
              message.file != nil || message.image != nil || message.audio != nil else { return }
        let server = serverURL
        let client = TaoServerClient(serverURL: server, scope: scope)
        let cacheScope = TaoRemoteFileCache.scope(server: server, account: account.accountID)
        // A We file needs `we-files`; without it the bytes stay inline in every copy.
        let capability = recipient == TaoWe.chatID ? TaoWe.filesCapability
            : TaoGroups.isGroupID(recipient) ? TaoGroups.capability : "encrypted-files"
        let capabilities = try await client.serverInfo().capabilities ?? []
        guard capabilities.contains(capability) else { return }
        // The ciphertext as the body itself where the broker takes it (docs/client.md "File transfer").
        let raw = capabilities.contains(TaoRemoteFileTransport.rawUploadCapability)
        func reference(for data: Data, blob: TaoEncryptedFileReference?) async throws -> TaoEncryptedFileReference {
            if let blob, blob.uploadRecipient == recipient, blob.cacheScope == cacheScope { return blob }
            // Through the lifecycle guard, as every signed request goes: keys reissued, or an account
            // frozen, wiped or deleted, while the bytes go up. The account is read again for each try,
            // so the one after a rotation signs with the new keys.
            let result = try await leavingIfDeleted {
                guard let current = self.account, current.accountID == account.accountID, serverURL == server else {
                    throw CancellationError()
                }
                if let blob {
                    return try await client.reuploadCachedEncryptedFile(blob, recipient: recipient, account: current, deviceID: deviceID, raw: raw)
                }
                return try await client.uploadEncryptedFile(data, recipient: recipient, account: current, deviceID: deviceID, raw: raw)
            }
            guard self.account?.accountID == account.accountID, serverURL == server else { throw CancellationError() }
            return result
        }
        if var file = message.file {
            file.blob = try await reference(for: file.data, blob: file.blob); file.data = Data()
            updateMessage(messageID: messageID) { $0.file = file }
        }
        if var image = message.image {
            image.blob = try await reference(for: image.data, blob: image.blob); image.data = Data()
            updateMessage(messageID: messageID) { $0.image = image }
        }
        // Each further photo and file is a file of its own on the broker, uploaded in turn.
        for (index, extra) in message.extraFiles.enumerated() {
            var file = extra
            file.blob = try await reference(for: file.data, blob: file.blob); file.data = Data()
            updateMessage(messageID: messageID) { if $0.extraFiles.indices.contains(index) { $0.extraFiles[index] = file } }
        }
        for (index, extra) in message.extraImages.enumerated() {
            var image = extra
            image.blob = try await reference(for: image.data, blob: image.blob); image.data = Data()
            updateMessage(messageID: messageID) { if $0.extraImages.indices.contains(index) { $0.extraImages[index] = image } }
        }
        if var audio = message.audio {
            audio.blob = try await reference(for: audio.data, blob: audio.blob); audio.data = Data()
            updateMessage(messageID: messageID) { $0.audio = audio }
        }
        saveSnapshot()
    }

    func remoteFileBytes(_ file: TaoFileAttachment) async throws -> Data {
        guard let blob = file.blob else { return file.data }
        return try await bytesForRemoteAttachment(blob)
    }

    /// A hermetic launch has no server, so a send succeeds locally and the timeline behaves as it
    /// would online. The demo's offline scenario keeps it pending, as a real offline client would.
    ///
    /// The transport id says which hermetic launch made it: `demo-…` in demo mode (spec §7.4),
    /// `local-…` in the test host and in any other hermetic launch.
    private func completePendingMessageLocally(_ message: TaoChatMessage) {
        var prefix = "local-"
        #if DEBUG
        if let options = launchEnvironment.demoOptions {
            if options.scenario == .offline {
                status = "Send failed, will retry: the connection is offline."
                return
            }
            prefix = "demo-"
        }
        #endif
        markMessageSent(
            messageID: message.id,
            transportMessageID: prefix + UUID().uuidString,
            serverSequence: nil
        )
        status = String(localized: "Sent.", comment: "Status line")
        #if DEBUG
        if message.threadRootMessageID == nil {
            scheduleDemoBotReplyIfNeeded(contactID: message.contactID)
        }
        #endif
    }

    func sendButtonReply(_ button: TaoMessageButton, contactID: String, sourceMessageID: UUID) {
        guard let contact = contacts.first(where: { $0.id == contactID }) else { return }
        let displayText = button.chatText.trimmingCharacters(in: .whitespacesAndNewlines)
        let sendText = button.messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !displayText.isEmpty, !sendText.isEmpty else { return }
        guard disableButtonsIfNeeded(messageID: sourceMessageID) else { return }

        let buttonReply = TaoButtonReplyPayload(
            title: button.title,
            chatText: displayText,
            messageText: sendText
        )
        let localMessage = TaoChatMessage(
            contactID: contact.id,
            text: displayText,
            image: nil,
            audio: nil,
            isOutgoing: true,
            deliveryState: .pending,
            outboundText: sendText,
            outboundButton: buttonReply,
            threadRootMessageID: message(withID: sourceMessageID)?.threadRootMessageID,
            clientMessageID: UUID().uuidString
        )

        appendMessage(localMessage)
        setStatus(TaoStatusText.sending, .sending)
        saveSnapshot()

        Task { [weak self, localMessage] in
            await self?.deliverPendingMessage(messageID: localMessage.id)
        }
    }

    func sendBannerButtonReply(_ button: TaoMessageButton, contactID: String) {
        guard let contact = contacts.first(where: { $0.id == contactID }) else { return }
        let sendText = button.messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sendText.isEmpty else { return }
        let buttonReply = TaoButtonReplyPayload(
            title: button.title,
            chatText: button.chatText,
            messageText: sendText
        )

        Task { [weak self] in
            await self?.sendHiddenButtonReply(buttonReply, sendText: sendText, to: contact)
        }
    }

    private func sendHiddenButtonReply(
        _ button: TaoButtonReplyPayload,
        sendText: String,
        to contact: TaoContact
    ) async {
        guard !launchEnvironment.isHermetic else {
            status = String(localized: "Sent.", comment: "Status line")
            return
        }
        do {
            try await ensureServerReady()
            try await requestSubscriptionForSend(contact: contact)
            let plaintext = try Self.messagePlaintext(
                text: sendText,
                button: button,
                clientMessageID: UUID().uuidString
            )
            _ = try await sendMessage(plaintext, to: contact, pushBehavior: "suppress")
            status = String(localized: "Sent.", comment: "Status line")
            await syncBanner(for: contact)
        } catch {
            report(
                String(localized: "Button failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"),
                kind: .error,
                contactID: contact.id
            )
        }
    }

    // MARK: Secret requests

    private static let answeredSecretRequestIDsDefaultsKey = "answered_secret_request_ids"

    func isSecretRequestAnswered(_ requestID: String) -> Bool {
        answeredSecretRequestIDs.contains(requestID)
    }

    /// The bubble's "Enter secret" button: opens the SecureField sheet for this request. An
    /// answered request stays disabled ("Sent") instead.
    func beginSecretAnswer(for message: TaoChatMessage) {
        guard let request = message.secretRequest,
              !message.isOutgoing,
              !isSecretRequestAnswered(request.requestID) else { return }
        secretAnswerRequest = TaoSecretAnswerRequest(
            requestID: request.requestID,
            prompt: request.prompt,
            placeholder: request.placeholder,
            contactID: message.contactID
        )
    }

    /// docs/protocol.md "Account trust": a secret answered to a server-trusted bot is read by the
    /// server's operator, so the input sheet asks before it sends.
    func secretAnswerIsReadByServer(contactID: String) -> Bool {
        contacts.first { $0.id == contactID }?.isServerTrusted == true
    }

    /// Sends a `tao-silence-secret-response`. Like `sendHiddenButtonReply` there is no local bubble;
    /// like a read receipt there is no self-sync copy. The push preview is deliberately neutral —
    /// the secret itself must never reach APNs. To a server-trusted bot it goes only once the person
    /// agreed to the server reading it (`serverReadsConfirmed`, the sheet's question).
    func sendSecretResponse(requestID: String, text: String, to contactID: String, serverReadsConfirmed: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let contact = contacts.first(where: { $0.id == contactID }) else { return }
        guard serverReadsConfirmed || !contact.isServerTrusted else {
            status = String(localized: "Not sent: the server reads \(contact.displayName)'s chat, and that was not agreed to.", comment: "Status line")
            return
        }
        // One answer per request: not again once answered, nor while one is on its way.
        guard !isSecretRequestAnswered(requestID), secretAnswersInFlight.insert(requestID).inserted else { return }
        secretAnswerRequest = nil
        Task { [weak self] in
            await self?.deliverSecretResponse(requestID: requestID, text: trimmed, to: contact)
        }
    }

    private func deliverSecretResponse(requestID: String, text: String, to contact: TaoContact) async {
        defer { secretAnswersInFlight.remove(requestID) }
        guard !launchEnvironment.isHermetic else {
            markSecretRequestAnswered(requestID)
            status = String(localized: "Sent.", comment: "Status line")
            return
        }
        do {
            try await ensureServerReady()
            try await requestSubscriptionForSend(contact: contact)
            let plaintext = try Self.secretResponsePlaintext(requestID: requestID, text: text)
            // Not a message, yet announced: the push says only that the answer came.
            _ = try await sendMessage(plaintext, to: contact, pushBehavior: "notify")
            // Answered only once the broker took it: a failed send leaves the button to try again.
            markSecretRequestAnswered(requestID)
            status = String(localized: "Sent.", comment: "Status line")
        } catch {
            report(
                String(localized: "Secret failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"),
                kind: .error,
                contactID: contact.id
            )
        }
    }

    private func markSecretRequestAnswered(_ requestID: String) {
        guard answeredSecretRequestIDs.insert(requestID).inserted else { return }
        // A hermetic launch leaves no trace on disk, so it keeps the set in memory only.
        guard !launchEnvironment.isHermetic else { return }
        scope.defaults.set(
            answeredSecretRequestIDs.sorted(),
            forKey: Self.answeredSecretRequestIDsDefaultsKey
        )
    }

    func sendThreadReply(
        _ text: String,
        root: TaoChatMessage,
        images: [TaoImageAttachment] = [],
        files: [TaoFileAttachment] = [],
        replyTo: TaoReplyReference? = nil
    ) {
        guard let rootID = root.threadIdentifier else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !images.isEmpty || !files.isEmpty else { return }

        let localMessage = TaoChatMessage(
            contactID: root.contactID,
            text: trimmed,
            image: images.first,
            audio: nil,
            file: files.first,
            extraImages: Array(images.dropFirst()),
            extraFiles: Array(files.dropFirst()),
            isOutgoing: true,
            deliveryState: .pending,
            outboundText: trimmed,
            threadRootMessageID: rootID,
            clientMessageID: UUID().uuidString,
            replyTo: replyTo
        )

        appendMessage(localMessage)
        setStatus(TaoStatusText.sending, .sending)
        saveSnapshot()

        Task { [weak self, localMessage] in
            await self?.deliverPendingMessage(messageID: localMessage.id)
        }
    }

    func message(withID messageID: UUID) -> TaoChatMessage? {
        for messages in messagesByContact.values {
            if let message = messages.first(where: { $0.id == messageID }) {
                return message
            }
        }
        return nil
    }

    func updateMessage(messageID: UUID, mutate: (inout TaoChatMessage) -> Void) {
        for contactID in messagesByContact.keys {
            guard var messages = messagesByContact[contactID],
                  let index = messages.firstIndex(where: { $0.id == messageID }) else {
                continue
            }
            mutate(&messages[index])
            messagesByContact[contactID] = messages
            return
        }
    }

    private func disableButtonsIfNeeded(messageID: UUID) -> Bool {
        for contactID in messagesByContact.keys {
            guard var messages = messagesByContact[contactID],
                  let index = messages.firstIndex(where: { $0.id == messageID }) else {
                continue
            }
            guard !messages[index].areButtonsDisabled else { return false }
            messages[index].areButtonsDisabled = true
            messagesByContact[contactID] = messages
            saveSnapshot()
            return true
        }
        return false
    }

    func markMessageSent(
        messageID: UUID,
        transportMessageID: String,
        serverSequence: Int?
    ) {
        updateMessage(messageID: messageID) { message in
            message.deliveryState = .sent
            message.outboundText = nil
            message.outboundButton = nil
            message.transportMessageID = transportMessageID
            if let serverSequence {
                message.sortSequence = serverSequence
                nextMessageSortSequence = max(nextMessageSortSequence, serverSequence)
            }
        }
        saveSnapshot()
    }

    /// The note goes to the chat that was active when recording **started** (§4.10, UX-39 — it used
    /// to be whatever chat was selected at release).
    func sendVoiceMessage(_ attachment: TaoAudioAttachment, to contactID: String) async {
        guard let contact = contacts.first(where: { $0.id == contactID }), canWrite(to: contact.id) else { return }

        // The logical id every other outgoing kind already had. Without it a reaction, an edit or a
        // thread reply names the voice note by its transport id — which is different on every copy
        // (the peer's and each sibling device's self-sync copy), so they missed it everywhere but on
        // the device that received that exact envelope. iOS has always minted one here.
        let localMessage = TaoChatMessage(
            contactID: contact.id,
            text: "",
            image: nil,
            audio: attachment,
            isOutgoing: true,
            deliveryState: .pending,
            outboundText: "",
            clientMessageID: UUID().uuidString,
            // A voice note recorded under the reply bar answers that message (docs/client.md "Replies").
            replyTo: takeComposerReply(contactID)
        )
        appendMessage(localMessage)
        setStatus(TaoStatusText.sending, .sending)
        saveSnapshot()

        await deliverPendingMessage(messageID: localMessage.id)
    }

    @discardableResult
    func pollInbox(retries: Int = 1, reportNoMessages: Bool = true) async -> Bool {
        defer { fileVault.kick(host: self) }
        // A failed poll would flip the connection indicator offline; there is no inbox to poll.
        guard !launchEnvironment.isHermetic else { return true }
        guard account != nil else { return true }

        for attempt in 0..<max(1, retries) {
            do {
                let received = try await pollInboxOnceSingleFlight()
                markClientOnline()
                // docs/protocol.md "Read State": after the messages, so a row counts them too.
                await syncReadState()
                if received > 0 || attempt == retries - 1 {
                    if received > 0 || reportNoMessages {
                        status = TaoStatusText.received(received)
                    }
                    return true
                }
            } catch {
                status = String(localized: "Inbox failed: \(error.localizedDescription)", comment: "Status line; the last argument is the reason")
                markClientOffline()
                return false
            }

            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    private func markClientOnline() {
        // Only publish on an actual change — the inbox poll loop calls this every cycle, and a plain
        // `isClientOnline = true` fires @Published's objectWillChange on every assignment (not
        // equality-gated), needlessly re-rendering the whole UI once per poll. The reconnect fields
        // only need resetting on the offline→online transition, which is exactly when this passes.
        guard !isClientOnline else { return }
        isClientOnline = true
        clientReconnectAttempt = 0
        clientReconnectDelaySeconds = nil
    }

    func markClientOffline() {
        isClientOnline = false
        clientReconnectDelaySeconds = nil
    }

    private func scheduleClientReconnect(delay: TimeInterval) {
        isClientOnline = false
        clientReconnectAttempt += 1
        clientReconnectDelaySeconds = max(1, Int(ceil(delay)))
    }

    private func waitForReconnect(delay: TimeInterval) async {
        let totalSeconds = max(1, Int(ceil(delay)))
        for remaining in stride(from: totalSeconds, through: 1, by: -1) {
            clientReconnectDelaySeconds = remaining
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
        }
    }

    private func startVoiceRecording() async {
        guard !isRecordingAudio else { return }
        guard !launchEnvironment.isHermetic else {
            // Recording would prompt for microphone access, which persists beyond this launch.
            applyRecording(recordingGate.handle(.recorderFailed, now: Date()))
            status = "Voice recording is disabled in \(launchEnvironment.hermeticName)."
            return
        }

        do {
            guard await requestMicrophoneAccess() else {
                applyRecording(recordingGate.handle(.recorderFailed, now: Date()))
                // §4.10: the one error with a door to the Privacy pane.
                report(String(localized: "Microphone access denied.", comment: "Toast"), kind: .error, action: .openPrivacySettings)
                return
            }

            let recorder = try TaoAudioCaptureRecorder(inputDeviceID: selectedAudioInputDeviceID.nilIfEmpty)
            try recorder.start()
            voiceRecorder = recorder
            isRecordingAudio = true
            status = String(localized: "Recording...", comment: "Status line")
            // G-26 race fix: a release or a cancel that arrived while the recorder was preparing is
            // applied here, the moment it is real.
            applyRecording(recordingGate.handle(.recorderStarted(Date()), now: Date()))
        } catch {
            isRecordingAudio = false
            voiceRecorder = nil
            applyRecording(recordingGate.handle(.recorderFailed, now: Date()))
            report(
                TaoStatusText.recordingFailed(Self.recordingErrorMessage(error)),
                kind: .error,
                action: .openPrivacySettings
            )
        }
    }

    /// Stops the recorder. `to` is the chat captured when the recording **began** (nil discards).
    private func stopVoiceRecording(send: Bool, to contactID: String?) async {
        guard let recorder = voiceRecorder else { return }
        voiceRecorder = nil
        isRecordingAudio = false

        do {
            let url = try await recorder.stop()
            defer { try? FileManager.default.removeItem(at: url) }
            guard send, let contactID else { return }
            let data = try Data(contentsOf: url)
            _ = try AVAudioPlayer(data: data)
            let attachment = TaoAudioAttachment(
                filename: "voice-\(Self.voiceTimestamp()).m4a",
                mimeType: "audio/mp4",
                data: data
            )
            await sendVoiceMessage(attachment, to: contactID)
        } catch {
            report(
                TaoStatusText.recordingFailed(Self.recordingErrorMessage(error)),
                kind: .error,
                contactID: contactID,
                action: .openPrivacySettings
            )
        }
    }

    private static func recordingErrorMessage(_ error: Error) -> String {
        let nsError = error as NSError
        var parts = ["\(nsError.domain) \(nsError.code): \(nsError.localizedDescription)"]
        if let reason = nsError.localizedFailureReason, !reason.isEmpty {
            parts.append(reason)
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            parts.append("Underlying \(underlying.domain) \(underlying.code): \(underlying.localizedDescription)")
        }
        return parts.joined(separator: " ")
    }

    func registerAccountOnServer() async {
        guard let account else { return }

        do {
            var registration = try account.registration(displayName: displayName)
            registration.inviteCode = pendingInviteCode
            let _: AccountResponsePayload = try await unsignedJSON(
                method: "POST",
                path: "/v1/accounts",
                payload: registration
            )
            noteAccountRegistered()
            report(String(localized: "Account registered.", comment: "Toast"), kind: .success)
        } catch TaoClientError.server(let message) where message.contains("account already exists") {
            noteAccountRegistered()
            report(String(localized: "Account already registered.", comment: "Toast"), kind: .success)
        } catch TaoClientError.accountDeleted(let proof) {
            // docs/client.md "Signed orders": leave only on a signed statement, else stop and ask.
            followDeletion(of: account.accountID, proof: proof)
        } catch TaoClientError.invite(let refusal) {
            guard await !accountIsOnServer() else {
                noteAccountRegistered()
                report(String(localized: "Account already registered.", comment: "Toast"), kind: .success)
                return
            }
            noteInviteRefusal(refusal, for: account.accountID)
            report(String(localized: "Registration failed: \(refusal.message)", comment: "Error toast; the last argument is the reason"), kind: .error)
        } catch {
            report(String(localized: "Registration failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    func registerDeviceOnServer() async {
        guard account != nil else { return }

        do {
            try await registerThisDevice()
            report(String(localized: "Device registered.", comment: "Toast"), kind: .success)
        } catch {
            report(String(localized: "Device registration failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    func rotateDeviceID() {
        deviceID = UUID().uuidString
        // Only Settings › Account rotates the device id, so this is always a user path (§4.21 C).
        report(String(localized: "Device ID rotated.", comment: "Toast"), kind: .success)
        saveSnapshot()
    }

    /// Settings › Account › Export Account QR. The QR carries the account's private keys, so the
    /// device's owner confirms first, every time (docs/client.md "Confirming the device's owner").
    func createTransferQR() async {
        guard await ownerCheck.confirm(.showTransferQR) else { return }
        guard !launchEnvironment.isHermetic else {
            #if DEBUG
            // Never render a private-key QR in screenshots, even for a throwaway identity — but the
            // white card and the a11y label of §4.18 still need a shot. Demo
            // mode therefore draws a payload that is **not** an account export at all (M6).
            if isDemoLaunch {
                transferQRPayload = TaoDemoSeed.transferQRPlaceholder
                scheduleTransferQRExpiry(madeAt: Date())
                report("Account export code ready.", kind: .success)
                return
            }
            #endif
            status = "Account export is disabled in \(launchEnvironment.hermeticName)."
            return
        }
        guard account != nil else { return }
        // docs/protocol.md "Account transfer v2": a broker that lists `transfer-v2` gets an invitation
        // with no keys in it, and never the v1 QR.
        if await exportsTransferV2() {
            clearTransferQR()
            await transferV2.startOffer()
            return
        }
        transferV2.cancelOffer()
        guard let account else { return }
        // docs/protocol.md "Account Transfer QR": a reissued account's QR carries its key chain, which
        // may first have to come from the broker.
        guard account.keyGeneration > 0 else { return makeTransferQR(account, keyChain: []) }
        Task { [weak self] in
            guard let self else { return }
            let chain = await ownKeyChainForTransfer()
            guard let current = self.account, current.accountID == account.accountID else { return }
            makeTransferQR(current, keyChain: chain)
        }
    }

    private func makeTransferQR(_ account: TaoAccount, keyChain: [TaoKeyRotationRecord]) {
        do {
            // One instant for the payload's created_at and the hiding, so the QR goes before it expires;
            // the corrected clock (docs/protocol.md "The device's clock"), which the importer checks against.
            let now = scope.clock.now()
            transferQRPayload = try account.transferQRPayload(
                deviceID: deviceID,
                label: deviceLabel,
                serverURL: serverURL,
                keyChain: keyChain,
                now: now
            )
            scheduleTransferQRExpiry(madeAt: now)
            report(String(localized: "Account export code ready.", comment: "Toast"), kind: .success)
        } catch {
            report(String(localized: "Account export code failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    /// docs/protocol.md "Account Transfer QR": the QR shown moves the account for ten minutes after
    /// it was made, so it is hidden then — by this timer, which counts a sleeping Mac's time too.
    private func scheduleTransferQRExpiry(madeAt: Date) {
        transferQRCreatedAt = madeAt
        transferQRExpiryTask?.cancel()
        transferQRExpiryTask = Task { [weak self, scope] in
            let left = TaoAccountTransfer.lifetime - scope.clock.now().timeIntervalSince(madeAt)
            if left > 0 { try? await Task.sleep(for: .seconds(left), clock: .continuous) }
            guard !Task.isCancelled else { return }
            self?.hideExpiredTransferQR()
        }
    }

    /// Hides the transfer QR once its ten minutes are up: the timer's end, and Settings on appear in
    /// case the timer has not run yet. True when it hid one.
    @discardableResult
    func hideExpiredTransferQR(now: Date? = nil) -> Bool {
        let now = now ?? scope.clock.now()
        guard !transferQRPayload.isEmpty, let made = transferQRCreatedAt,
              now.timeIntervalSince(made) >= TaoAccountTransfer.lifetime else { return false }
        clearTransferQR()
        return true
    }

    private func clearTransferQR() {
        transferQRExpiryTask?.cancel()
        transferQRExpiryTask = nil
        transferQRPayload = ""
        transferQRCreatedAt = nil
    }

    func copyAccountID() {
        guard let accountID = account?.accountID else { return }
        copy(accountID)
        status = String(localized: "Account ID copied.", comment: "Status line")
    }

    func saveContactShareQRImage() {
        guard let bundle = currentContactShareBundle else { return }
        saveCodeImage(TaoCodePicture(contact: bundle, server: serverURL), filename: "taos-contact.png")
    }

    private func saveCodeImage(_ picture: TaoCodePicture?, filename: String) {
        guard let image = picture?.image, let png = TaoBaukodeGeometry.png(image) else {
            report(String(localized: "Baukode image export failed.", comment: "Toast"), kind: .error)
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = filename
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try png.write(to: url, options: .atomic)
                Task { @MainActor in self?.report(String(localized: "Baukode image saved.", comment: "Toast"), kind: .success) }
            } catch {
                Task { @MainActor in
                    self?.report(String(localized: "Baukode image save failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
                }
            }
        }
    }

    func readQRImportImage(from url: URL) async {
        do {
            try await handleImportedCode(TaoCodeReader.read(imageAt: url))
        } catch {
            report(String(localized: "Code image read failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    func readQRImportPhoto(_ item: PhotosPickerItem) async {
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw TaoClientError.invalidImage
            }
            try await handleImportedCode(TaoCodeReader.read(imageData: data))
        } catch {
            report(String(localized: "Code photo read failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    private func handleImportedCode(_ scanned: TaoScannedCode) throws {
        switch try scanned.payload() {
        case .accountTransfer(let payload):
            requestTransferImport(payload, origin: .settings)
        case .transferInvitation(let link):
            // A QR picture picked on the import page counts as the scanner, as a v1 QR does.
            startTransferJoin(link, viaLink: false, place: .settings)
        case .keyExport:
            report(
                String(localized: "This is an old passphrase-protected key export. Use a transfer code instead.", comment: "Toast"),
                kind: .error
            )
        case .contactBundle(let code):
            contactBundleDraft = code
            // §4.21 class D: an info toast in the Settings window that asked for the import (M-SET-10).
            report(String(localized: "Contact bundle loaded. Add the bundle from Contacts.", comment: "Toast"), kind: .info)
        case .safetyCode(let accountA, let accountB, _):
            // A QR picture is not the camera: it opens the code to compare.
            openSafetyCodeLink(accountA: accountA, accountB: accountB)
        }
    }

    /// docs/protocol.md "Account Transfer QR": every transfer link and QR comes through here. One that
    /// is broken or past its ten minutes is said at once; one that would change the account, its keys or
    /// its server on this Mac — or a link opened with no account here — waits for the answer
    /// (`confirmAccountReplacement`) in the window it came from; otherwise — a QR read in Settings on a
    /// Mac with no account, or this same account, keys and server — it is imported at once.
    /// `viaLink` defaults to the origin's (an opened link); a link pasted in Settings asks there as a link.
    private func requestTransferImport(_ payload: String, origin: TaoAccountReplacementRequest.Origin, viaLink: Bool? = nil) {
        guard !launchEnvironment.isHermetic else {
            status = "Account import is disabled in \(launchEnvironment.hermeticName)."
            return
        }
        let incoming: TaoTransferredAccount
        do {
            incoming = try TaoAccount.importTransferPayload(payload, now: scope.clock.now())
        } catch {
            report(String(localized: "Transfer failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
            return
        }
        guard let confirmation = TaoAccountTransfer.confirmation(
            current: account, currentServer: serverURL, incoming: incoming, viaLink: viaLink ?? (origin == .link)
        ) else {
            importTransferPayload(payload)
            return
        }
        // docs/client.md "Several accounts": another account never replaces this one, it joins it.
        if confirmation == .anotherAccount, let accountsHost {
            accountsHost.addTransfer(payload) { $0.takeTransfer(payload, viaLink: viaLink ?? (origin == .link)) }
            return
        }
        pendingAccountReplacement = TaoAccountReplacementRequest(
            payload: payload,
            question: TaoAccountTransfer.Question(
                confirmation: confirmation,
                currentAccountName: account.map {
                    displayName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? shortAccount($0.accountID)
                },
                incomingAccountID: incoming.account.accountID,
                serverURL: incoming.serverURL,
                currentServerURL: serverURL
            ),
            origin: origin
        )
    }

    /// A transfer another account of this Mac was handed; the main window asks.
    func takeTransfer(_ payload: String, viaLink: Bool) { requestTransferImport(payload, origin: .link, viaLink: viaLink) }

    /// docs/protocol.md "Account transfer v2": the new device's side — join, show the code, wait for
    /// the payload, which then comes through `requestTransferImport`.
    func startTransferJoin(_ link: TaoTransferV2.Link, viaLink: Bool, place: TaoTransferV2Place) {
        guard !launchEnvironment.isHermetic else {
            status = "Account import is disabled in \(launchEnvironment.hermeticName)."
            return
        }
        transferV2.startJoin(link, viaLink: viaLink, place: place)
    }

    /// Settings › Account › Use an Existing Account's link field: a `taos://link-device` or
    /// `taos://transfer-account` link pasted by hand, asked about as a link is.
    func useTransferLink(_ text: String) {
        switch try? TaoQRCodePayload.parse(text) {
        case .transferInvitation(let link):
            startTransferJoin(link, viaLink: true, place: .settings)
        case .accountTransfer(let payload):
            requestTransferImport(payload, origin: .settings, viaLink: true)
        default:
            report(TaoTransferV2Error.notTransferCode.localizedDescription, kind: .error)
        }
    }

    /// The question's Replace: the account here gives way to the transferred one. The payload's ten
    /// minutes are checked again, since the question may have waited.
    func confirmAccountReplacement() {
        guard let request = pendingAccountReplacement else { return }
        pendingAccountReplacement = nil
        importTransferPayload(request.payload)
    }

    /// The question's Cancel: nothing changes.
    func cancelAccountReplacement() {
        pendingAccountReplacement = nil
    }

    /// The v2 payload, opened: the main window asks for a link opened there, Settings for its own.
    func transferV2Import(_ payload: String, viaLink: Bool, place: TaoTransferV2Place) {
        requestTransferImport(payload, origin: place == .main ? .link : .settings, viaLink: viaLink)
    }

    /// The v2 transfer's Copy Link: the invitation holds no keys, so it may be pasted on a Mac.
    func copyTransferLink() {
        let link = transferV2.offerLink
        guard !link.isEmpty else { return }
        copy(link)
        report(String(localized: "Transfer link copied.", comment: "transfer_v2_link_copied"), kind: .success)
    }

    private func importTransferPayload(_ payload: String) {
        guard !launchEnvironment.isHermetic else {
            status = "Account import is disabled in \(launchEnvironment.hermeticName)."
            return
        }
        do {
            let transferred = try TaoAccount.importTransferPayload(payload, now: scope.clock.now())
            let imported = transferred.account
            try switchSavedHistory(to: imported, server: transferred.serverURL)
            // docs/client.md "The server's address": the account comes with its server.
            serverURL = transferred.serverURL
            leftAccount = nil
            TaoWipe.clearMarker(scope.sharedDefaults)
            wipeMarker = nil
            needsImportedProfileHydration = true
            deviceID = UUID().uuidString
            clearTransferQR()
            finishAccountTransfer()
            saveSnapshot()
            Task { [weak self] in
                await self?.refreshRosterAfterAccountTransfer()
            }
        } catch {
            report(String(localized: "Transfer failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    private func switchSavedHistory(to identity: TaoAccount, server newServer: String? = nil, partitions: TaoSavedHistoryPartitions? = nil, persist: Bool = true) throws {
        let partitions = partitions ?? scope.partitions
        if let snapshotOwnershipError { throw TaoClientError.server(snapshotOwnershipError) }
        let previous = account
        // The same account moved from another server: its local state follows the address, as when
        // the broker's public_url changes.
        if previous?.accountID == identity.accountID, let newServer, !serverURL.isEmpty, !TaoServerAddress.same(newServer, serverURL) {
            TaoServerMove.moveLocalState(from: serverURL, to: newServer, accountID: identity.accountID, deviceID: deviceID,
                                         vaultIDs: fileVault.configuration.map { [$0.accountID] } ?? [],
                                         appSupport: scope.layout.root, store: scope.store)
        }
        guard previous?.accountID != identity.accountID else { account = identity; return }
        if previous == nil, contacts.isEmpty, messagesByContact.isEmpty, pendingSnapshotMessageData == nil {
            account = identity; displayName = ""; profileAvatar = nil; didRemoveProfileAvatarLocally = false
            profileAvatarVideo = nil; isProfileAvatarUnpublished = false; didLearnPublishedProfile = false
            needsImportedProfileHydration = true
            return
        }
        if let data = pendingSnapshotMessageData { _ = restoreCachedMessages(from: data, reportStatus: false) }
        let owner = previous?.accountID ?? "unclaimed"
        let data = try TaoSavedHistoryPartitions.assigningOwner(JSON.data(snapshotForPersistence(includeAllHistory: previous == nil)), accountID: owner)
        try partitions.save(["snapshot": data], scope: TaoRemoteFileCache.scope(server: serverURL, account: owner))
        let restored = try partitions.load(scope: TaoRemoteFileCache.scope(server: newServer ?? serverURL, account: identity.accountID))?["snapshot"]
        // Importing a new identity must never re-label the previous person's retained plaintext.
        snapshotSaveTask?.cancel(); startupSyncTask?.cancel(); inboxPollTask?.cancel(); stopMessagingWork(); profileBroadcastTask?.cancel()
        draftPersistenceTask?.cancel()
        account = identity
        contacts = []; messagesByContact = [:]; selectedContactID = nil; selectedThreadRootMessageID = nil
        weState = nil; weAcceptedRecipients = [:]
        groupsState = TaoGroupsState(); accountPins = TaoAccountPinStore(); groupHeldCopies = [:]; groupInfoID = nil
        deletedMessageIDs = TaoDeletedMessageIDs(); pendingDeletions = []; owedSelfSyncCopies = []; deleteRequest = nil
        composerStates = [:]; threadComposerStates = [:]; unreadCountsByContact = [:]; pinnedChatIDs = []
        readState.reset()
        scope.mutes.reset()
        threadReplyNoticesByContact = [:]; firstUnreadMessageIDByContact = [:]; firstUnreadIsThreadReplyByContact = [:]
        unreadSeparators = [:]; unreadSeparatorIsThreadReplyByContact = [:]; sentIAMAccountIDs = []
        lastPersistedDrafts = [:]; pendingSnapshotMessageData = nil; didLoadCachedMessages = true; didLoadHistory = false
        displayName = ""; profileAvatar = nil; didRemoveProfileAvatarLocally = false
        profileAvatarVideo = nil; isProfileAvatarUnpublished = false; didLearnPublishedProfile = false
        nextMessageSortSequence = 0; pendingMessageIDsInFlight = []
        fileVault.reset()
        miniApps = []; supportsMiniApps = false; supportsMiniAppLaunchpad = false; supportsMiniAppIcons = false; supportsMiniAppOrder = false
        contactRequests = []; contactRequestsGeneration += 1
        if let restored {
            if persist { try scope.store.write(restored, to: snapshotFile.sealed, purpose: snapshotFile.purpose) }
            loadSnapshot(dataOverride: restored, identityOverride: identity, partitions: partitions)
        }
        needsImportedProfileHydration = true
        ensureSavedMessagesContact()
        if persist { persistSnapshot(synchronously: true) }
    }

    private func finishAccountTransfer() {
        guard !listedContacts.isEmpty else {
            report(String(localized: "Account transferred.", comment: "Toast"), kind: .success)
            return
        }
        dismissContactImportForExistingRoster()
        report(String(localized: "Account transferred. Roster ready.", comment: "Toast"), kind: .success)
    }

    private func dismissContactImportForExistingRoster() {
        // docs/client.md "Technical accounts": a technical contact does not make the roster ready.
        guard !listedContacts.isEmpty else { return }
        isAddingContact = false
        contactBundleDraft = ""
        if let selectedContactID, contacts.contains(where: { $0.id == selectedContactID }) {
            return
        }
        selectedContactID = listedContacts.first?.id
    }

    private func refreshRosterAfterAccountTransfer() async {
        do {
            try await ensureServerReady()
            await syncRosterFromServer()
            // The transferred account's own first refresh (docs/client.md "Contact Requests").
            await refreshContactRequests()
            await loadHistoryIfNeeded()
            retryPendingMessages()
            guard !listedContacts.isEmpty else { return }
            dismissContactImportForExistingRoster()
            report(String(localized: "Account transferred. Roster ready.", comment: "Toast"), kind: .success)
            saveSnapshot()
        } catch {
            noteStartupSyncFailed()
            report(
                String(localized: "Account transferred. Roster sync failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"),
                kind: .error
            )
        }
    }

    // MARK: Deleting the account (docs/client.md "Deleting the account", design-spec §4.18.1)

    /// The one way out of an account the server deleted: here by Delete Account, or elsewhere — a
    /// 410 on any request. The keys leave the Keychain and everything kept for the account goes
    /// (the list of `switchSavedHistory`, its archive and its file cache); the server URL, the
    /// device id and label and the audio settings stay. An answer about an account this Mac no
    /// longer holds changes nothing.
    func leaveDeletedAccount(_ accountID: String, reason: TaoLeftAccount) {
        guard account?.accountID == accountID else { return }
        // A 410 met while Delete Account runs is its own echo; Delete Account lands with its notice.
        if reason == .deletedElsewhere, isDeletingAccount { return }
        let cacheScope = TaoRemoteFileCache.scope(server: serverURL, account: accountID)
        snapshotSaveTask?.cancel(); snapshotSaveTask = nil
        startupSyncTask?.cancel(); inboxPollTask?.cancel(); stopMessagingWork(); profileBroadcastTask?.cancel()
        draftPersistenceTask?.cancel()
        playback.stop()
        clearFrozenState()
        scope.keyChains.forgetAll()
        account = nil
        leftAccount = reason
        contacts = []; messagesByContact = [:]; selectedContactID = nil; selectedThreadRootMessageID = nil
        weState = nil; weAcceptedRecipients = [:]
        groupsState = TaoGroupsState(); accountPins = TaoAccountPinStore(); groupHeldCopies = [:]; groupInfoID = nil
        deletedMessageIDs = TaoDeletedMessageIDs(); pendingDeletions = []; owedSelfSyncCopies = []; deleteRequest = nil
        addingContactCardIDs = []; contactCardAvatars = [:]
        detachedThreadRootMessageID = nil; scrollTargetMessageID = nil
        composerStates = [:]; threadComposerStates = [:]; unreadCountsByContact = [:]; pinnedChatIDs = []
        readState.reset()
        scope.mutes.reset()
        threadReplyNoticesByContact = [:]; firstUnreadMessageIDByContact = [:]; firstUnreadIsThreadReplyByContact = [:]
        unreadSeparators = [:]; unreadSeparatorIsThreadReplyByContact = [:]; sentIAMAccountIDs = []
        lastPersistedDrafts = [:]; pendingSnapshotMessageData = nil; didLoadCachedMessages = true; didLoadHistory = false
        displayName = ""; profileAvatar = nil; didRemoveProfileAvatarLocally = false
        profileAvatarVideo = nil; isProfileAvatarUnpublished = false; didLearnPublishedProfile = false
        avatarVideoRefreshTask?.cancel(); avatarVideoRefreshTask = nil
        nextMessageSortSequence = 0; pendingMessageIDsInFlight = []
        pinsByContact = [:]; bannersByContact = [:]
        fileVault.reset()
        miniApps = []; supportsMiniApps = false; supportsMiniAppLaunchpad = false; supportsMiniAppIcons = false; supportsMiniAppOrder = false
        contactRequests = []; contactRequestsGeneration += 1
        clearTransferQR(); contactShareBundle = nil; isAddingContact = false; isSharingContact = false
        pendingAccountReplacement = nil
        forwardRequest = nil; incomingSecret = nil; secretAnswerRequest = nil
        onlineContactAccountIDs = []; selfSyncDelegateIDs = []; pendingSelfSyncDelegateIDs = []
        needsImportedProfileHydration = false; uploadedPushDeviceToken = nil
        // The next save sweeps the attachment files nothing references any more (G-37).
        didPurgeAttachmentStore = false
        if !launchEnvironment.isHermetic, !scope.isRetired {
            scope.forgetAccount()
            scope.files.remove(scope: cacheScope)
            scope.partitions.remove(scope: cacheScope)
            // No contact and no profile refers to an avatar video any more, however new the file.
            scope.avatarVideos.prune(keeping: [], now: .distantFuture)
        }
        persistSnapshot(synchronously: true)
        switch reason {
        case .deleted:
            report(String(localized: "Account deleted.", comment: "Toast"), kind: .success)
        case .deletedElsewhere, .signedOut:
            status = reason.notice
        }
    }

    /// What belongs to this Mac rather than to an account (docs/client.md "Deleting the account").
    private func restoreDeviceState(from snapshot: TaoClientStartupSnapshot) {
        displayName = ""
        serverURL = snapshot.serverURL
        deviceID = snapshot.deviceID
        deviceLabel = snapshot.deviceLabel
        selectedAudioInputDeviceID = snapshot.selectedAudioInputDeviceID ?? ""
        selectedAudioOutputDeviceID = snapshot.selectedAudioOutputDeviceID ?? ""
        speechRecognitionLocaleIdentifier = snapshot.speechRecognitionLocaleIdentifier
            ?? TaoSpeechAudioTranscriber.defaultLocaleIdentifier()
    }

    func ensureServerReady() async throws {
        guard account != nil else { throw TaoClientError.missingAccount }
        try await registerAccountIfNeeded()
        try await registerDeviceIfNeeded()
        await registerDeviceKeyIfNeeded()
        try await updateAccountProfileOnServer()
    }

    private func registerAccountIfNeeded() async throws {
        guard let account else { return }

        do {
            var registration = try account.registration(displayName: displayName)
            // docs/client.md "Registration by invitation": a code goes along until the broker has the
            // account; `409` answers before any invitation rule, so it is never spent on a known one.
            registration.inviteCode = pendingInviteCode
            let _: AccountResponsePayload = try await unsignedJSON(
                method: "POST",
                path: "/v1/accounts",
                payload: registration
            )
            noteAccountRegistered()
        } catch TaoClientError.server(let message) where message.contains("account already exists") {
            noteAccountRegistered()
            return
        } catch TaoClientError.accountDeleted(let proof) {
            // Never register again an account the server deleted (docs/client.md "Deleting the account"),
            // and leave it only on a signed statement ("Signed orders").
            followDeletion(of: account.accountID, proof: proof)
            throw TaoClientError.accountDeleted(proof)
        } catch TaoClientError.invite(let refusal) {
            // A broker that put its invitation rule before `409` would refuse an account it has.
            guard await !accountIsOnServer() else {
                noteAccountRegistered()
                return
            }
            noteInviteRefusal(refusal, for: account.accountID)
            throw TaoClientError.invite(refusal)
        }
    }

    // MARK: Registration by invitation (docs/client.md "Registration by invitation")

    /// The broker has the account: the code went with it (or was not needed), and nothing stands.
    private func noteAccountRegistered() {
        guard pendingInviteCode != nil || inviteRefusalNote != nil else { return }
        pendingInviteCode = nil
        inviteRefusalNote = nil
        saveSnapshot()
    }

    private func noteInviteRefusal(_ refusal: TaoInviteRefusal, for accountID: String) {
        let note = TaoAccountInviteRefusal(accountID: accountID, refusal: refusal)
        let isNews = inviteRefusalNote != note
        inviteRefusalNote = note
        // A code the broker called invalid will not turn good; the next try asks for another.
        if refusal == .invalid, pendingInviteCode != nil {
            pendingInviteCode = nil
            saveSnapshot()
        }
        // Once per refusal: a sync that fails again does not reopen a sheet the person closed.
        if isNews {
            isInviteSheetPresented = true
        }
    }

    /// Whether an invitation for another server may move this Mac's account there: only one the
    /// broker refused, or one without a conversation yet. Contacts alone are no conversation: the
    /// broker makes the invitation's creator a contact at registration (`TaoInviteMoveGuard`).
    var accountCanMoveForInvite: Bool {
        account == nil || inviteRefusal != nil
            || !TaoInviteMoveGuard.hasConversations(
                messageCounts: messagesByContact.values.map(\.count),
                groupCount: groupsState.groups.count,
                unhydratedHistory: !didLoadCachedMessages && pendingSnapshotMessageData != nil
            )
    }

    /// `taos://invite?server=…&code=…`: the Invitation sheet opens with it; nothing registers before Join.
    func openInviteLink(_ link: TaoInviteLink) {
        guard accountCanMoveForInvite else {
            // docs/client.md "Several accounts": an invitation is one more account.
            if let accountsHost { return accountsHost.addAccount { $0.openInviteLink(link) } }
            report(
                String(localized: "This Mac already has an account. An invitation is for creating a new one.", comment: "A taos://invite link opened where an account with chats lives"),
                kind: .error
            )
            return
        }
        inviteLinkDraft = link
        isInviteSheetPresented = true
    }

    /// The Invitation sheet's Join: the code is checked with `GET /v1/invites/{code}`, the server set
    /// from the link, and the account registers with it at once. Returns why not, or nil.
    func acceptInvite(code: String, linkServer: String?) async -> String? {
        guard !launchEnvironment.isHermetic else { return "Invitations are disabled in \(launchEnvironment.hermeticName)." }
        // Keys that cannot be read now are not "no account": none is made over them.
        if account == nil, let snapshotOwnershipError { return snapshotOwnershipError }
        let owner = account?.accountID
        let typed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            // A bare code is for the server of an account here; without one it names no server.
            let accepted = try await TaoInviteLink.check(
                typed,
                linkServer: linkServer,
                currentServer: owner == nil ? "" : serverURL,
                canChangeServer: accountCanMoveForInvite
            ) { server, code in
                try await TaoServerClient(serverURL: server, scope: scope).lookUpInvite(code: code)
            }
            guard account?.accountID == owner else { throw CancellationError() }
            if !TaoInviteLink.sameServer(accepted.serverURL, serverURL) {
                serverURL = accepted.serverURL
            }
            pendingInviteCode = accepted.code
            inviteRefusalNote = nil
            inviteLinkDraft = nil
            isInviteSheetPresented = false
            if account == nil {
                // The keys are made only now, with the code in place for their first registration.
                createAccount()
                TaoWipe.clearMarker(scope.sharedDefaults)
                wipeMarker = nil
            }
            saveSnapshot()
            startupSyncTask?.cancel()
            startupSyncTask = Task { [weak self] in
                await self?.runStartupSync()
            }
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func registerDeviceIfNeeded() async throws {
        // docs/client.md "Device request keys": with its certificate v2 when the broker binds keys.
        try await registerThisDevice()
    }

    var deviceRegistrationLabel: String { deviceLabel }

    private func updateAccountProfileOnServer() async throws {
        let hydrates = needsImportedProfileHydration || displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hydrates || !didLearnPublishedProfile {
            guard let owner = account?.accountID else { throw TaoClientError.missingAccount }
            let server = serverURL
            let profile: AccountPublicPayload = try await signedRequest(method: "GET", path: "/v1/accounts/\(owner)", body: Data())
            guard account?.accountID == owner, serverURL == server else { throw CancellationError() }
            guard profile.accountID == owner else { throw TaoClientError.invalidResponse }
            notePublishedProfile(profile)
            if profile.keyBundle == nil {
                await publishKeyBundleIfNeeded()
            }
            if hydrates {
                displayName = profile.displayName ?? ""
                profileAvatar = profile.avatar.flatMap { try? TaoImageAttachment(payload: $0) }?.avatarSized()
                profileAvatarVideo = profileAvatar == nil ? nil : profile.avatarVideo?.validated
                // The hydrated still *is* the broker's, even when shrinking re-encoded it: sending it
                // back would only replace the avatar with itself and drop its video.
                publishedAvatarSource = profileAvatar.map { taoRosterAvatarSource($0.accountAvatarPayload) }
                didRemoveProfileAvatarLocally = false
                needsImportedProfileHydration = false
                scheduleAvatarVideoRefresh()
            } else if !isProfileAvatarUnpublished, let serverAvatar = profile.avatar,
                      profileAvatar.map({ taoRosterAvatarSource($0.accountAvatarPayload) }) != publishedAvatarSource {
                // Another device of this account changed the avatar since this Mac last published
                // one: take it, video and all, instead of putting the old one back.
                profileAvatar = (try? TaoImageAttachment(payload: serverAvatar))?.avatarSized()
                profileAvatarVideo = profileAvatar == nil ? nil : profile.avatarVideo?.validated
                publishedAvatarSource = profileAvatar.map { taoRosterAvatarSource($0.accountAvatarPayload) }
                saveSnapshot()
                scheduleAvatarVideoRefresh()
            }
        }
        let clearsAvatar = profileAvatar == nil && (didRemoveProfileAvatarLocally || isProfileAvatarUnpublished)
        // docs/protocol.md "Video avatars": a profile PUT whose `avatar` differs from the stored one
        // drops the video, so the still goes out only when it is not the one the broker holds.
        let avatarPayload = profileAvatar?.accountAvatarPayload
        let sendsAvatar = avatarPayload.map { taoRosterAvatarSource($0) != publishedAvatarSource } ?? false
        let request = AccountProfileUpdatePayload(
            displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
            avatar: sendsAvatar ? avatarPayload : nil,
            clearAvatar: clearsAvatar
        )
        let profile: AccountPublicPayload = try await signedJSON(
            method: "PUT",
            path: "/v1/accounts/me/profile",
            payload: request
        )
        if clearsAvatar {
            didRemoveProfileAvatarLocally = false
        }
        notePublishedProfile(profile)
        if isProfileAvatarUnpublished {
            isProfileAvatarUnpublished = false
            saveSnapshot()
        }
        try await publishProfileAvatarVideoIfNeeded()
    }

    /// What the broker answered for this account: its still and its video, by digest.
    private func notePublishedProfile(_ profile: AccountPublicPayload) {
        publishedAvatarSource = profile.avatar.map(taoRosterAvatarSource)
        publishedAvatarVideo = profile.avatarVideo?.validated
        didLearnPublishedProfile = true
    }

    /// The video avatar as the IAM may name it: only once the broker holds it, since the receiver
    /// fetches it from there.
    private var publishedProfileAvatarVideo: TaoAvatarVideoReference? {
        guard let profileAvatarVideo, profileAvatarVideo == publishedAvatarVideo else { return nil }
        return profileAvatarVideo
    }

    /// The second half of publishing a video avatar (docs/protocol.md "Video avatars"): once the
    /// broker holds the still it belongs to, the video goes up with `PUT /v1/accounts/me/avatar-video`.
    /// A broker without `avatar-video` keeps the still alone, and so does this Mac then. A video the
    /// broker has for our still but this Mac did not make (another device's) is adopted.
    private func publishProfileAvatarVideoIfNeeded() async throws {
        guard let stillPayload = profileAvatar?.accountAvatarPayload,
              taoRosterAvatarSource(stillPayload) == publishedAvatarSource else { return }
        guard let video = profileAvatarVideo else {
            if let published = publishedAvatarVideo {
                profileAvatarVideo = published
                saveSnapshot()
                scheduleAvatarVideoRefresh()
            }
            return
        }
        guard publishedAvatarVideo != video else { return }
        let server = serverURL
        let capabilities = try await TaoServerClient(serverURL: server, scope: scope).serverInfo().capabilities ?? []
        guard serverURL == server else { throw CancellationError() }
        guard capabilities.contains(taoAvatarVideoCapability),
              let data = scope.avatarVideos.data(for: video) else {
            profileAvatarVideo = nil
            status = String(localized: "This server keeps a video avatar's first frame only.", comment: "Status line")
            saveSnapshot()
            return
        }
        let profile: AccountPublicPayload = try await signedJSON(
            method: "PUT",
            path: "/v1/accounts/me/avatar-video",
            payload: TaoAvatarVideoUploadPayload(data: data.base64URLString())
        )
        guard serverURL == server else { throw CancellationError() }
        notePublishedProfile(profile)
    }

    // MARK: Video avatars (docs/protocol.md "Video avatars")

    /// A contact's video avatar file, for the large avatar of Contact Info only; nil until fetched.
    func avatarVideoURL(for contact: TaoContact) -> URL? {
        _ = avatarVideoRevision
        return contact.avatarVideo.flatMap { scope.avatarVideos.cachedFileURL(for: $0) }
    }

    /// The own video avatar's file, for Settings › General.
    var profileAvatarVideoURL: URL? {
        _ = avatarVideoRevision
        return profileAvatarVideo.flatMap { scope.avatarVideos.cachedFileURL(for: $0) }
    }

    /// Fetches the advertised videos this Mac has no file for, one at a time, then drops the files
    /// nothing refers to any more. One run at a time; a call during a run asks for one more pass.
    private func scheduleAvatarVideoRefresh() {
        guard !launchEnvironment.isHermetic, account != nil else { return }
        guard avatarVideoRefreshTask == nil else {
            needsAnotherAvatarVideoRefresh = true
            return
        }
        avatarVideoRefreshTask = Task { [weak self] in
            await self?.refreshAvatarVideos()
            self?.avatarVideoRefreshTask = nil
        }
    }

    private func refreshAvatarVideos() async {
        var failed: Set<String> = []
        repeat {
            needsAnotherAvatarVideoRefresh = false
            let server = serverURL
            var wanted = contacts.compactMap { contact in contact.avatarVideo.map { (contact.accountID, $0) } }
            if let owner = account?.accountID, let video = profileAvatarVideo { wanted.append((owner, video)) }
            for (accountID, reference) in wanted
            where !failed.contains(reference.sha256) && scope.avatarVideos.cachedFileURL(for: reference) == nil {
                do {
                    _ = try await scope.avatarVideos.download(reference, accountID: accountID, serverURL: server)
                    guard serverURL == server else { return }
                    avatarVideoRevision &+= 1
                } catch {
                    failed.insert(reference.sha256)
                    status = String(localized: "Avatar video download failed: \(error.localizedDescription)", comment: "Status line; the last argument is the reason")
                }
            }
            var referenced = Set(contacts.compactMap { $0.avatarVideo?.sha256 })
            if let video = profileAvatarVideo { referenced.insert(video.sha256) }
            scope.avatarVideos.prune(keeping: referenced)
        } while needsAnotherAvatarVideoRefresh
    }

    /// `POST /v1/subscriptions/request`; with `bundleCode` the broker accepts at once when the contact
    /// issued that bundle (docs/protocol.md "Contact Bundle Invites"). Returns the state the broker
    /// answered with; nil for one's own account, which needs no subscription.
    @discardableResult
    func requestSubscriptionForSend(contact: TaoContact, bundleCode: String? = nil) async throws -> String? {
        guard contact.accountID != account?.accountID else { return nil }
        let request = SubscriptionRequestPayload(targetAccountID: contact.accountID, bundleCode: bundleCode)
        let response: SubscriptionResponsePayload = try await signedJSON(
            method: "POST",
            path: "/v1/subscriptions/request",
            payload: request
        )
        return response.state
    }

    /// `assertsKind: false` sends **null** instead of this contact's kind, which is what the server's
    /// `COALESCE` needs to keep the kind it has stored (and to record its own server-trusted bots as
    /// bots). Used wherever the local kind is only an assumption: `contactForIncoming`,
    /// `importContactBundle`, and the startup push for every contact that is not known to be a bot.
    /// Returns the entry the server now holds, whose `kind` is knowledge where ours was a guess.
    @discardableResult
    private func upsertRosterEntry(
        _ contact: TaoContact,
        displayNameOverride: String?,
        assertsKind: Bool = true
    ) async throws -> RosterContactPayload {
        let request = RosterEntryUpsertPayload(
            displayName: displayNameOverride?.nilIfEmpty,
            kind: assertsKind ? (contact.kind == .bot ? "bot" : "person") : nil
        )
        return try await signedJSON(
            method: "PUT",
            path: "/v1/roster/\(contact.accountID)",
            payload: request
        )
    }

    private func removeRosterEntry(_ contact: TaoContact) async throws {
        let _: RosterDeleteResponsePayload = try await signedRequest(
            method: "DELETE",
            path: "/v1/roster/\(contact.accountID)",
            body: Data()
        )
    }

    private func sendIAMIfNeeded(to contact: TaoContact) async throws {
        guard contact.accountID != account?.accountID, contact.kind == .person, !contact.isSharedChat,
              !sentIAMAccountIDs.contains(contact.accountID) else { return }
        let owner = account?.accountID
        try await sendIAM(to: contact)
        // Switched meanwhile: the set is another account's.
        guard account?.accountID == owner else { return }
        sentIAMAccountIDs.insert(contact.accountID)
        saveSnapshot()
    }

    private func sendIAM(to contact: TaoContact) async throws {
        let plaintext = try Self.iamPlaintext(displayName: displayName, avatar: profileAvatar,
                                              avatarVideo: publishedProfileAvatarVideo)
        _ = try await sendMessage(plaintext, to: contact)
    }

    // MARK: Link previews and account settings (docs/client.md "Link previews", "Account settings")

    /// The next outgoing message goes with `"link_preview": false` (the composer strip's ✕).
    @ObservationIgnored private var noPreviewNextOutgoing = false

    // MARK: Reactions, edits, read receipts

    func toggleReaction(messageID: UUID, emoji: String) {
        guard let account, let located = locateMessage(messageID),
              canWrite(to: located.contactID) else { return }
        guard let contact = contacts.first(where: { $0.id == located.contactID }) else { return }
        // docs/client.md "Blocking and reporting": no reaction goes to a blocked account.
        guard contact.isSharedChat || !isBlocked(contact.accountID) else { return }
        var list = messagesByContact[located.contactID] ?? []
        guard located.index < list.count else { return }
        var message = list[located.index]
        guard let target = message.targetMessageID else { return }

        let me = account.accountID
        var reactors = message.reactions[emoji] ?? []
        let add = !reactors.contains(me)
        if add { reactors.insert(me) } else { reactors.remove(me) }
        if reactors.isEmpty { message.reactions[emoji] = nil } else { message.reactions[emoji] = reactors }
        // The local mark, keyed by the time the payload carries: the copy that comes back
        // is not older, an older one delivered again is.
        let at = scope.clock.sentAtNow()
        var order = message.updateOrder ?? TaoMessageUpdateOrder()
        _ = order.admitsReaction(reactor: me, emoji: emoji, added: add, key: TaoUpdateKey(at: at, id: ""))
        message.updateOrder = order
        list[located.index] = message
        messagesByContact[located.contactID] = list
        saveSnapshot()

        Task { [weak self] in
            await self?.sendReaction(target: target, emoji: emoji, add: add, at: at, to: contact)
        }
    }

    private func sendReaction(target: String, emoji: String, add: Bool, at: Int, to contact: TaoContact) async {
        // Hermetic: the optimistic local toggle is the whole reaction.
        guard !launchEnvironment.isHermetic else { return }
        if contact.isWe {
            guard let plaintext = try? reactionPlaintext(target: target, emoji: emoji, add: add, at: at, chat: TaoWe.chatID) else { return }
            await sendWeUpdate(plaintext, failure: String(localized: "Reaction failed", comment: "Error toast in a shared chat; the reason follows after a colon"))
            return
        }
        if contact.isGroup {
            guard let plaintext = try? reactionPlaintext(target: target, emoji: emoji, add: add, at: at, chat: contact.id) else { return }
            await sendGroupUpdate(plaintext, groupID: contact.id, kind: TaoGroups.reactionKind, targetID: target, failure: String(localized: "Reaction failed", comment: "Error toast in a shared chat; the reason follows after a colon"))
            return
        }
        do {
            _ = try await sendMessage(reactionPlaintext(target: target, emoji: emoji, add: add, at: at), to: contact)
            if contact.accountID != account?.accountID {
                _ = try? await sendSelfSyncMessage(
                    reactionPlaintext(target: target, emoji: emoji, add: add, at: at, syncRecipientAccountID: contact.accountID)
                )
            }
        } catch {
            // G-17 class A (the user tapped a chip or a palette emoji): the kept catalogue string
            // becomes an error toast scoped to this chat (§4.21). The reaction itself stays
            // optimistic with no rollback (M-REACT-01 PRESERVE).
            report(String(localized: "Reaction failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error, contactID: contact.id)
        }
    }

    private func sendEdit(target: String, text: String, at: Int, to contact: TaoContact) async {
        // Hermetic: the optimistic local edit is the whole edit.
        guard !launchEnvironment.isHermetic else {
            report(String(localized: "Edited.", comment: "Toast"), kind: .success, contactID: contact.id)
            return
        }
        if contact.isWe {
            guard let plaintext = try? editPlaintext(target: target, text: text, at: at, chat: TaoWe.chatID) else { return }
            await sendWeUpdate(plaintext, failure: String(localized: "Edit failed", comment: "Error toast in a shared chat; the reason follows after a colon"))
            return
        }
        if contact.isGroup {
            guard let plaintext = try? editPlaintext(target: target, text: text, at: at, chat: contact.id) else { return }
            await sendGroupUpdate(plaintext, groupID: contact.id, kind: TaoGroups.editKind, targetID: target, failure: String(localized: "Edit failed", comment: "Error toast in a shared chat; the reason follows after a colon"))
            return
        }
        do {
            _ = try await sendMessage(editPlaintext(target: target, text: text, at: at), to: contact)
            if contact.accountID != account?.accountID {
                _ = try? await sendSelfSyncMessage(
                    editPlaintext(target: target, text: text, at: at, syncRecipientAccountID: contact.accountID)
                )
            }
            // G-17 class C: the user asked for this edit, so it confirms itself (§4.21).
            report(String(localized: "Edited.", comment: "Toast"), kind: .success, contactID: contact.id)
        } catch {
            report(String(localized: "Edit failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error, contactID: contact.id)
        }
    }

    /// **Stop Sharing** on the card of this account's own live location, which a phone runs: a
    /// `stopped` to the peer and to the account's other devices — the sharing phone ends it when it
    /// reads its copy (docs/client.md "Live locations"). The Mac starts no live location itself.
    func stopLiveLocation(_ message: TaoChatMessage) {
        guard message.isOutgoing, let target = message.clientMessageID, let location = message.location,
              location.isLive(), let account,
              let contact = contacts.first(where: { $0.id == message.contactID }), !contact.isSharedChat else { return }
        let seq = (location.live?.seq ?? 0) + 1
        let stop = TaoLocationUpdatePayload(targetClientMessageID: target, seq: seq, state: TaoLocationUpdatePayload.stopped)
        let ownAccountID = account.accountID
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.sendMessage(
                    TaoLiveLocationRules.stopPlaintext(target: target, seq: seq, location: nil),
                    to: contact,
                    pushBehavior: "suppress"
                )
                // The card ends once the peer has the stop; a failed one leaves Stop to press again.
                self.applyMessageUpdate(.location(stop), contactID: contact.id, actorAccountID: ownAccountID)
                self.saveSnapshot()
                _ = try? await self.sendSelfSyncMessage(
                    TaoLiveLocationRules.stopPlaintext(target: target, seq: seq, location: nil, syncRecipientAccountID: contact.accountID)
                )
            } catch {
                self.report(String(localized: "Couldn't stop sharing your location. Check the connection and try again.",
                                   comment: "Toast when a live location's stop did not go"),
                            kind: .error, contactID: contact.id)
            }
        }
    }

    /// `stamp` is what a received update carries for its order (docs/protocol.md "Reactions, Edits,
    /// Read Receipts, and Streaming"): with it, an edit or a reaction older than the one the
    /// message shows, a repeated or late stream delta, and anything after `done` change nothing.
    /// Without one (local and demo updates) the update applies as it comes.
    private func applyMessageUpdate(_ update: TaoMessageUpdate, contactID: String, actorAccountID: String,
                                    position: TaoStreamPosition? = nil, stamp: TaoUpdateStamp? = nil) {
        switch update {
        case let .reaction(target, emoji, add):
            mutateMessage(contactID: contactID, target: target) { message in
                if let stamp {
                    var order = message.updateOrder ?? TaoMessageUpdateOrder()
                    guard order.admitsReaction(reactor: actorAccountID, emoji: emoji, added: add, key: stamp.key) else { return }
                    message.updateOrder = order
                }
                var reactors = message.reactions[emoji] ?? []
                if add { reactors.insert(actorAccountID) } else { reactors.remove(actorAccountID) }
                if reactors.isEmpty { message.reactions[emoji] = nil } else { message.reactions[emoji] = reactors }
            }
        case let .edit(target, text):
            mutateMessage(contactID: contactID, target: target, authoredBy: actorAccountID) { message in
                // A location is not edited (docs/protocol.md "Locations"): it has no text to change.
                guard message.location == nil else { return }
                if let stamp {
                    var order = message.updateOrder ?? TaoMessageUpdateOrder()
                    guard order.admitsEdit(stamp.key) else { return }
                    message.updateOrder = order
                }
                message.text = text
                message.isEdited = true
            }
        case let .read(ids):
            markRead(contactID: contactID, clientMessageIDs: ids, reader: actorAccountID)
        case let .location(payload):
            // Only the live message's author moves or stops it (`authoredBy`), only in seq order.
            mutateMessage(contactID: contactID, target: payload.targetClientMessageID, authoredBy: actorAccountID) { message in
                guard let location = message.location,
                      let moved = TaoLiveLocationRules.applying(payload, to: location) else { return }
                message.location = moved
            }
        case let .streamDelta(target, delta):
            var finished = false
            mutateMessage(
                contactID: contactID,
                target: target,
                authoredBy: actorAccountID,
                streamPosition: position,
                createIfMissing: {
                    TaoChatMessage(contactID: contactID, text: "", isOutgoing: false,
                        timestamp: position?.timestamp ?? Date(), sortSequence: position?.sortSequence,
                        streamPosition: position, clientMessageID: target, isStreaming: true)
                }
            ) { message in
                if let stamp {
                    var order = message.updateOrder ?? TaoMessageUpdateOrder()
                    guard let admitted = order.admitDelta(delta, seq: stamp.seq, messageID: stamp.messageID) else {
                        message.updateOrder = order
                        return
                    }
                    message.updateOrder = order
                    message.text += admitted
                } else {
                    message.text += delta
                }
                message.isStreaming = message.updateOrder?.streamDone != true
                finished = !message.isStreaming
            }
            // History reconstruction must not announce a new typing session, nor a finished stream.
            if !isReplayingHistory && !finished { markTyping(contactID) }
        case let .streamDone(target, text):
            var isQuiet = false
            var applied = true
            mutateMessage(
                contactID: contactID,
                target: target,
                authoredBy: actorAccountID,
                streamPosition: position,
                createIfMissing: {
                    TaoChatMessage(contactID: contactID, text: text ?? "", isOutgoing: false,
                        timestamp: position?.timestamp ?? Date(), sortSequence: position?.sortSequence,
                        streamPosition: position, clientMessageID: target, isStreaming: false)
                }
            ) { message in
                if stamp != nil {
                    var order = message.updateOrder ?? TaoMessageUpdateOrder()
                    applied = order.admitDone()
                    message.updateOrder = order
                    guard applied else { return }
                }
                if let text { message.text = text }
                message.isStreaming = false
                isQuiet = message.isQuiet
            }
            clearTyping(contactID)
            // §6.1: a finished stream in the open chat says "<bot> replied"; its deltas never speak.
            // A quiet stream's `done` inherits its anchor's silence (docs/protocol.md `quiet`).
            if applied && !isQuiet && !isReplayingHistory {
                announceStreamEndIfNeeded(contactID: contactID)
            }
        case let .secretResponse(requestID, text):
            // Reached only from the live inbox: `ingestHistoryEnvelope` drops secret responses
            // before calling here, so a replay never re-shows the alert. Shown only when it answers
            // a request of this account's in this chat (docs/client.md "Secret requests").
            let ownRequests = (messagesByContact[contactID] ?? []).lazy
                .filter(\.isOutgoing).compactMap(\.secretRequest?.requestID)
            guard TaoSecretAnswers.isSolicited(requestID: requestID, ownRequestIDs: ownRequests) else {
                status = "Dropped a secret answer from \(displayName(ofAccount: contactID)) to no request of this account."
                return
            }
            incomingSecret = TaoIncomingSecret(
                text: text,
                senderName: contacts.first(where: { $0.id == contactID })?.displayName ?? contactID
            )
        }
    }

    /// `authoredBy` is the account that sent the update, for the kinds that rewrite a message's text
    /// (an edit, a stream). Those may only touch a message that account wrote, and may only create
    /// one in the peer's name when the peer sent them. Until this check, any update naming a
    /// message's id rewrote it — so a peer's client could change the text of **our** messages on our
    /// screen, and a stream "done" replaced it outright. Reactions pass nil: anyone in the chat may
    /// react to any message.
    private func mutateMessage(
        contactID: String,
        target: String,
        authoredBy actorAccountID: String? = nil,
        streamPosition: TaoStreamPosition? = nil,
        createIfMissing: (() -> TaoChatMessage)? = nil,
        _ transform: (inout TaoChatMessage) -> Void
    ) {
        var created: TaoChatMessage?
        let changed = editMessages(of: contactID) { list in
            if let index = list.firstIndex(where: { $0.clientMessageID == target || $0.transportMessageID == target }) {
                if let actorAccountID, !isAuthor(actorAccountID, of: list[index]) { return false }
                if let streamPosition, list[index].transportMessageID == nil {
                    let earliest = list[index].streamPosition?.earliest(streamPosition) ?? streamPosition
                    list[index].timestamp = earliest.timestamp
                    list[index].sortSequence = earliest.sortSequence
                    list[index].streamPosition = earliest
                }
                transform(&list[index])
                return true
            }
            guard let createIfMissing else { return false }
            var message = messageWithSortSequence(createIfMissing())
            if let actorAccountID, !isAuthor(actorAccountID, of: message) { return false }
            transform(&message)
            list.append(message)
            created = message
            return true
        }
        guard changed, !isReplayingHistory else { return }
        if let created {
            // G-07: a stream that starts in a chat the user is not looking at is unread, exactly
            // like a delivered message — until now only iOS counted these (spec §7.2 G-07).
            incrementUnreadIfNeeded(for: created)
        }
        saveSnapshot()
    }

    /// Runs `edit` on one chat's messages and stores the result where they are being written: the
    /// live chats, published only when `edit` reports a change — or, while a launch replays its
    /// history, the replay's copy, edited in place (taken out of the dictionary first, so the array
    /// is not copied once per envelope).
    private func editMessages(of contactID: String, _ edit: (inout [TaoChatMessage]) -> Bool) -> Bool {
        if replayedMessagesByContact != nil {
            // No second reference to the taken array may survive the edit, or its first write copies
            // it after all.
            let existed = replayedMessagesByContact?[contactID] != nil
            var list = replayedMessagesByContact?.removeValue(forKey: contactID) ?? []
            let changed = edit(&list)
            if existed || changed {
                replayedMessagesByContact?[contactID] = list
            }
            return changed
        }
        var list = messagesByContact[contactID] ?? []
        guard edit(&list) else { return false }
        messagesByContact[contactID] = list
        return true
    }

    /// Who wrote a message: we did if it is outgoing, the chat's peer if it is not — in We the author
    /// the copy named. A self-sync update from a sibling device carries our own account as the actor,
    /// which is what lets an edit made on the phone reach the Mac.
    private func isAuthor(_ accountID: String, of message: TaoChatMessage) -> Bool {
        if message.isOutgoing {
            return account.map { $0.accountID == accountID } ?? false
        }
        return accountID == (message.authorAccountID ?? message.contactID)
    }

    private func markRead(contactID: String, clientMessageIDs: [String], reader: String) {
        let targets = Set(clientMessageIDs)
        let changed = editMessages(of: contactID) { list in
            var changed = false
            for index in list.indices where list[index].isOutgoing {
                guard let identifier = list[index].clientMessageID ?? list[index].transportMessageID,
                      targets.contains(identifier) else { continue }
                if list[index].readBy.insert(reader).inserted { changed = true }
            }
            return changed
        }
        if changed, !isReplayingHistory {
            saveSnapshot()
        }
    }

    private func locateMessage(_ messageID: UUID) -> (contactID: String, index: Int)? {
        for (contactID, list) in messagesByContact {
            if let index = list.firstIndex(where: { $0.id == messageID }) {
                return (contactID, index)
            }
        }
        return nil
    }

    // MARK: - Message authenticity (docs/client.md)

    /// Signing keys fetched from the broker for accounts outside the roster, by account id.
    @ObservationIgnored var fetchedSigningKeys: [String: String] = [:]
    /// Signers whose envelope failed the signature check this launch; each is toasted once.
    @ObservationIgnored var reportedUnverifiedSigners: Set<String> = []

    func processDirectInboxMessage(
        envelope: MessageEnvelopePayload,
        plaintext: Data,
        probe: TaoPlaintextProbe,
        isSelfSync: Bool,
        actorAccountID: String,
        ownAccountID: String,
        session: TaoSavedClientSession
    ) async throws -> (received: Bool, readReceipt: (contactID: String, clientMessageID: String)?) {
        // Reactions, edits, read receipts, and stream deltas update an existing message.
        if let (update, updateContactID) = Self.decodeMessageUpdate(
            plaintext,
            senderAccountID: envelope.senderAccountID,
            isSelf: isSelfSync,
            probe: probe
        ) {
            if let updateContactID, !isUpdateForDeletedMessage(update, chat: updateContactID) {
                _ = try? await contactForIncoming(accountID: updateContactID)
                try validateSavedClientSession(session)
                applyMessageUpdate(update, contactID: updateContactID, actorAccountID: actorAccountID,
                    position: taoStreamPosition(envelope: envelope, plaintext: plaintext, isSelfSync: isSelfSync),
                    stamp: TaoUpdateStamp(envelope, plaintext: plaintext))
            }
            return (true, nil)
        }

        // A payload this client cannot decode (an IAM whose avatar is not an image, say) is acked
        // and dropped too, for the same reason as one that does not open.
        guard let messageContent = try? Self.decodeMessagePlaintext(plaintext, probe: probe) else {
            status = "Dropped a message from \(envelope.senderAccountID) that could not be decoded."
            return (false, nil)
        }
        if messageContent.isSkipped {
            return (false, nil)
        }
        let contactAccountID = isSelfSync
            ? messageContent.syncRecipientAccountID ?? envelope.senderAccountID
            : envelope.senderAccountID
        // Deleted in that chat (docs/client.md "Deleting Messages"): a late copy stays gone, and so
        // does a reply to a deleted root.
        if deletedMessageIDs.containsAny(
            [messageContent.clientMessageID, envelope.messageID, messageContent.threadRootMessageID],
            chat: contactAccountID
        ) {
            return (false, nil)
        }
        let contact = try await contactForIncoming(accountID: contactAccountID)
        try validateSavedClientSession(session)

        if let iam = messageContent.iam {
            if !isSelfSync {
                applyIAM(iam, to: contact)
                try? await sendIAMIfNeeded(to: contact)
            }
            return (false, nil)
        }

        let message = TaoChatMessage(
            contactID: contact.id,
            text: messageContent.text(isOutgoing: isSelfSync),
            image: messageContent.image,
            audio: messageContent.audio,
            file: messageContent.file,
            extraImages: messageContent.extraImages,
            extraFiles: messageContent.extraFiles,
            isOutgoing: isSelfSync,
            timestamp: taoSentAtDate(envelope.sentAt),
            sortSequence: taoEffectiveMessageSortSequence(
                isSelfSync: isSelfSync && contact.accountID != ownAccountID,
                syncServerSequence: messageContent.syncServerSequence,
                envelopeServerSequence: envelope.serverSequence
            ),
            transportMessageID: envelope.messageID,
            threadRootMessageID: messageContent.threadRootMessageID,
            clientMessageID: messageContent.clientMessageID,
            isStreaming: messageContent.isStreaming,
            isQuiet: !isSelfSync && honoursQuiet(messageContent.quiet, for: contact),
            forwardedFrom: messageContent.forwardedFrom,
            replyTo: acceptedReply(messageContent.replyTo, chat: contact.id, threadRootID: messageContent.threadRootMessageID),
            origin: messageContent.origin,
            secretRequest: messageContent.secretRequest,
            contactCard: messageContent.contactCard,
            location: messageContent.location,
            callSummary: messageContent.callFields.summary
        )
        // docs/protocol.md "Messages in a call": the peer of the current call showed this on the
        // call screen; it is in the chat too. Handed over first, so it arrives read.
        if !isSelfSync,
           calls.acceptsArtifact(callID: messageContent.callFields.inCallID, from: envelope.senderAccountID),
           let artifact = callArtifact(for: message) {
            calls.addArtifact(artifact)
        }
        var isNewMessage = true
        if isSelfSync {
            appendOrRetimestampHistoryMessage(message)
        } else {
            isNewMessage = appendMessage(message)
        }
        // M-AUD-05: only a genuine arrival plays. A quiet note was already heard elsewhere: it is only transcribed.
        if !isSelfSync, isNewMessage, let audio = message.audio {
            // Nor in a muted chat, which makes no sound (docs/client.md "Muted chats").
            if !message.isQuiet, !isChatMuted(contact.id) {
                playIncomingAudio(audio, contactID: contact.id, messageID: message.id)
            }
            if audio.description?.nilIfEmpty == nil {
                transcribeIncomingAudio(audio, messageID: message.id)
            }
        }
        let receipt: (String, String)? = isSelfSync ? nil : messageContent.clientMessageID.map { (contact.id, $0) }
        return (true, receipt)
    }

    private func applyIAM(_ iam: TaoIAMMessage, to contact: TaoContact) {
        var updated = contact
        let trimmedName = iam.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            updated.displayName = trimmedName
        }
        // docs/protocol.md "IAM": an IAM without an avatar keeps the contact's rather than clearing
        // it (the iOS rule). A new still is a new avatar, so its video comes with it or not at all.
        if let avatar = iam.avatar {
            updated.avatar = avatar
            updated.avatarVideo = iam.avatarVideo
        }
        upsertContact(updated)
    }

    private func contactForIncoming(accountID: String) async throws -> TaoContact {
        guard let session = savedClientSession else { throw TaoClientError.missingAccount }
        try validateSavedClientSession(session)
        if let contact = contacts.first(where: { $0.accountID == accountID }) {
            return contact
        }
        // An id off the wire that is not an account id is an account the broker does not hold.
        guard TaoAccountPath.isWireAccountID(accountID) else { throw TaoClientError.server(TaoAccountPath.notFound) }

        let publicAccount: AccountPublicPayload = try await signedRequest(
            method: "GET",
            path: "/v1/accounts/\(accountID)",
            body: Data()
        )
        noteFrozenMark(publicAccount)
        try validateSavedClientSession(session)
        let contact = TaoContact(
            accountID: accountID,
            displayName: publicAccount.displayName ?? "Contact \(shortAccount(accountID))",
            encryptionPublicKey: publicAccount.encryptionPublicKey,
            avatar: publicAccount.avatar.flatMap { try? TaoImageAttachment(payload: $0) }?.avatarSized(),
            // The account payload carries no kind, so this is a **local** default, not knowledge.
            kind: .person,
            avatarVideo: publicAccount.avatarVideo,
            signingPublicKey: publicAccount.signingPublicKey,
            keyBundle: publicAccount.keyBundle,
            trust: publicAccount.accountTrust,
            acceptsCalls: publicAccount.acceptsCalls == true,
            technical: publicAccount.technical == true,
            notificationSound: publicAccount.notificationSound
        )
        upsertContact(contact)
        // G-13: and therefore it is never pushed to the roster. Sending the guess would overwrite a
        // stored `bot` (the server preserves the kind only for a null), which silently demoted a bot
        // discovered through an incoming message — and on iOS then hid its chat banner (final audit).
        // The server answers with the kind it holds (its own bots are bots), which replaces the
        // guess at once instead of at the next roster pull.
        let entry: RosterContactPayload
        do { entry = try await upsertRosterEntry(contact, displayNameOverride: nil, assertsKind: false) }
        catch {
            try validateSavedClientSession(session)
            if taoMiniAppIsCancellation(error) { throw error }
            return contact
        }
        try validateSavedClientSession(session)
        guard entry.kind == "bot" else { return contact }
        var known = contact
        known.kind = .bot
        upsertContact(known)
        return known
    }

    /// `false` when this envelope is already in the chat, so a caller can tell an arrival from a
    /// re-delivery: the auto-play below must not restart a note the last poll already played.
    @discardableResult
    func appendMessage(_ message: TaoChatMessage) -> Bool {
        guard !isDuplicateMessage(message) else {
            adoptAuthoritativeSortSequence(from: message)
            return false
        }
        let orderedMessage = messageWithSortSequence(message)
        messagesByContact[orderedMessage.contactID, default: []].append(orderedMessage)
        incrementUnreadIfNeeded(for: orderedMessage)
        noteThreadReplyNotice(for: orderedMessage)
        announceIncomingIfNeeded(orderedMessage)
        saveSnapshot()
        return true
    }

    private func appendOrRetimestampHistoryMessage(_ message: TaoChatMessage) {
        let historyMessage = messageWithSortSequence(message)
        let changed = editMessages(of: historyMessage.contactID) { list in
            guard let index = list.firstIndex(where: { existing in
                if let transportMessageID = historyMessage.transportMessageID,
                   existing.transportMessageID == transportMessageID {
                    return true
                }
                if let clientMessageID = historyMessage.clientMessageID,
                   existing.clientMessageID == clientMessageID {
                    return true
                }
                return false
            }) else {
                list.append(historyMessage)
                return true
            }
            // Never downgrade what we already know. A legacy self-sync copy carries no causal
            // sequence, while the local copy of a message sent from this device already holds the
            // authoritative outbound sequence from its send response. Overwriting that with nil
            // dropped the message to timestamp ordering a second after launch, which is what put
            // bot replies above the message that triggered them.
            let mergedSortSequence = taoMergedSortSequence(
                existing: list[index].sortSequence,
                incoming: historyMessage.sortSequence
            )
            let recoveredAnchor = list[index].transportMessageID == nil && historyMessage.transportMessageID != nil
            guard list[index].timestamp != historyMessage.timestamp
                || list[index].sortSequence != mergedSortSequence || recoveredAnchor else { return false }
            list[index].timestamp = historyMessage.timestamp
            list[index].sortSequence = mergedSortSequence
            if recoveredAnchor {
                list[index].transportMessageID = historyMessage.transportMessageID
                list[index].streamPosition = nil
            }
            return true
        }
        if changed, !isReplayingHistory {
            saveSnapshot()
        }
    }

    private func messageWithSortSequence(_ message: TaoChatMessage) -> TaoChatMessage {
        if let sortSequence = message.sortSequence {
            nextMessageSortSequence = max(nextMessageSortSequence, sortSequence)
        }
        // Missing broker sequence stays missing. Timestamp slotting handles it; assigning a
        // local max+1 promoted replayed history into a new causal arrival.
        return message
    }

    private func observeSortSequences(in messages: [TaoChatMessage]) {
        let maxSortSequence = messages.compactMap(\.sortSequence).max() ?? 0
        nextMessageSortSequence = max(nextMessageSortSequence, maxSortSequence)
    }

    /// Adopts the broker's causal sequence for a message that is already cached.
    ///
    /// A message first seen live, or restored from a snapshot written before its sequence was
    /// known, may be holding a locally-generated placeholder. History replay carries the
    /// authoritative sequence, and without adopting it the timeline ends up mixing two unrelated
    /// numbering spaces — placeholders counting from 1 against real broker sequences in the
    /// thousands — which orders every reconciled message after every stale one.
    private func adoptAuthoritativeSortSequence(from message: TaoChatMessage) {
        guard let sortSequence = message.sortSequence else { return }
        var list = messagesByContact[message.contactID, default: []]
        guard let index = list.firstIndex(where: { existing in
            if let transportMessageID = message.transportMessageID,
               existing.transportMessageID == transportMessageID {
                return true
            }
            if let clientMessageID = message.clientMessageID,
               existing.clientMessageID == clientMessageID {
                return true
            }
            return false
        }) else { return }
        let recoveredAnchor = list[index].transportMessageID == nil && message.transportMessageID != nil
        guard list[index].sortSequence != sortSequence || recoveredAnchor else { return }
        list[index].sortSequence = sortSequence
        if recoveredAnchor {
            list[index].timestamp = message.timestamp
            list[index].transportMessageID = message.transportMessageID
            list[index].streamPosition = nil
        }
        messagesByContact[message.contactID] = list
        nextMessageSortSequence = max(nextMessageSortSequence, sortSequence)
        if !isReplayingHistory {
            saveSnapshot()
        }
    }

    private func isDuplicateMessage(_ message: TaoChatMessage) -> Bool {
        let all = messagesByContact.values.flatMap { $0 }
        if let transportMessageID = message.transportMessageID,
           all.contains(where: { $0.transportMessageID == transportMessageID }) {
            return true
        }
        if let clientMessageID = message.clientMessageID,
           all.contains(where: { $0.clientMessageID == clientMessageID }) {
            return true
        }
        return false
    }

    /// M-AUD-05 PRESERVE: every incoming voice message plays on arrival, in whatever chat is open,
    /// through the Settings speaker. **Routed through the one player** (G-25, §4.12), so a manual
    /// play stops it and two arrivals never overlap.
    ///
    /// It used to play with no indicator and no stop control, which was fine for a note that arrives
    /// while the app is up and unbearable for the ones the launch poll brings in: the app opened and
    /// read out yesterday's voice message with nothing to click. The arrival now has three controls
    /// (§4.12 "Stop"): the bar above the timeline, Esc, and — because the note's own `messageID`
    /// goes to the player — the pause button on its bubble.
    private func playIncomingAudio(_ audio: TaoAudioAttachment, contactID: String, messageID: UUID) {
        // Remote audio is a lazy attachment, not a reason to download a background arrival.
        guard audio.blob == nil else { return }
        playback.outputDeviceID = selectedAudioOutputDeviceID.nilIfEmpty
        // The kept diagnostic (spec §7.1 rule 6): every `status` line the pre-redesign client wrote
        // is still written, word for word.
        if let error = playback.playAutomatically(data: audio.data, contactID: contactID, messageID: messageID) {
            status = String(localized: "Incoming audio playback failed: \(error.localizedDescription)", comment: "Status line; the last argument is the reason")
        }
    }

    /// The Stop bar's button and the Esc key (§4.12 "Stop"): silences the arrival that is playing.
    /// A note a bubble started keeps going — it has its own pause button.
    func stopIncomingAudio() {
        playback.stopAutoPlay()
    }

    private func updateMessageAudio(messageID: UUID, audio: TaoAudioAttachment) {
        for contactID in messagesByContact.keys {
            guard let index = messagesByContact[contactID]?.firstIndex(where: { $0.id == messageID }) else {
                continue
            }
            messagesByContact[contactID]?[index].audio = audio
            saveSnapshot()
            return
        }
    }

    private func transcribeStagedAudioIfNeeded(for contactID: String) async {
        guard let audio = composer(for: contactID).stagedAudio,
              audio.description?.nilIfEmpty == nil else { return }
        let described = await audioWithDescriptionIfNeeded(audio)
        guard composer(for: contactID).stagedAudio?.data == audio.data else { return }
        mutateComposer(contactID) { $0.stagedAudio = described }
    }

    private func transcribeIncomingAudio(_ audio: TaoAudioAttachment, messageID: UUID) {
        Task { [weak self] in
            guard let self else { return }
            guard let described = await audioWithDescriptionIfNeeded(audio) else { return }
            guard described.description?.nilIfEmpty != nil else { return }
            updateMessageAudio(messageID: messageID, audio: described)
        }
    }

    private func audioWithDescriptionIfNeeded(_ audio: TaoAudioAttachment?) async -> TaoAudioAttachment? {
        guard var audio else { return nil }
        guard audio.blob == nil, audio.description?.nilIfEmpty == nil else { return audio }
        // Transcription would prompt for speech-recognition access.
        guard !launchEnvironment.isHermetic else { return audio }

        do {
            let transcript = try await TaoSpeechAudioTranscriber.transcribe(
                data: audio.data,
                filename: audio.filename,
                localeIdentifier: speechRecognitionLocaleIdentifier
            )
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else { return audio }
            audio.description = transcript
            return audio
        } catch {
            status = String(localized: "Audio transcription failed: \(error.localizedDescription)", comment: "Status line; the last argument is the reason")
            return audio
        }
    }

    /// The one write of a contact. Its keys go through the pin (docs/client.md "Key pinning and the
    /// safety code"): a contact's first keys are kept, the same keys pass, a rotation the account
    /// signed is taken, other keys are held aside with a notice, and keys that are not the account's
    /// are refused. False when nothing was stored: a new contact whose keys are not its own.
    @discardableResult
    private func upsertContact(_ offered: TaoContact) -> Bool {
        var contact = offered
        let existing = contacts.first { $0.id == offered.id }
        // docs/protocol.md "Account trust": only the roster and the account lookup know it; a source
        // that does not say keeps what was known.
        if contact.trust == nil { contact.trust = existing?.trust }
        if contact.acceptsCalls == nil { contact.acceptsCalls = existing?.acceptsCalls }
        if contact.technical == nil { contact.technical = existing?.technical }
        if contact.notificationSound == nil { contact.notificationSound = existing?.notificationSound }
        let pinned = TaoContactPin.resolve(contact, existing: existing, bundleRequired: requiresKeyBundle, chains: scope.keyChains)
        if let reason = pinned.refusal {
            status = "Keys offered for \(contact.displayName) (\(shortAccount(contact.accountID))) are not the account's: \(reason). Nothing stored."
            return existing != nil
        }
        guard let resolved = pinned.contact else { return false }
        contact = resolved
        announcePinNotice(pinned.notice, name: contact.displayName, contactID: contact.id)
        if let index = contacts.firstIndex(where: { $0.id == contact.id }) {
            contacts[index] = contact
        } else {
            contacts.append(contact)
            // §3.8: a notification tapped before its sender was in the roster is waiting for exactly
            // this moment (the discovery of M-CONT-06 is usually one poll cycle behind the banner).
            retryPendingNotificationRouteIfPossible()
        }
        if let video = contact.avatarVideo, scope.avatarVideos.cachedFileURL(for: video) == nil {
            scheduleAvatarVideoRefresh()
        }
        saveSnapshot()
        return true
    }

    /// The members of We whose keys are their own: each untrusted member is noted once.
    @ObservationIgnored var reportedUntrustedWeMembers: Set<String> = []

    var serverClient: TaoServerClient {
        TaoServerClient(serverURL: serverURL, scope: scope)
    }

    private func unsignedJSON<T: Decodable, U: Encodable>(
        method: String,
        path: String,
        payload: U
    ) async throws -> T {
        #if DEBUG
        if let response: T = try await debugFixtureResponse(method: method, path: path, body: JSON.data(payload)) { return response }
        #endif
        try requireNetworkAccess()
        return try await serverClient.unsignedJSON(method: method, path: path, payload: payload)
    }

    func signedJSON<T: Decodable, U: Encodable>(
        method: String,
        path: String,
        payload: U
    ) async throws -> T {
        try await leavingIfDeleted {
            #if DEBUG
            if let response: T = try await debugFixtureResponse(method: method, path: path, body: JSON.data(payload)) { return response }
            #endif
            try requireNetworkAccess()
            guard let account else { throw TaoClientError.missingAccount }
            // docs/client.md "Retired keys": a send is signed with the keys held now, a retry too.
            if TaoOutboxResign.carriesCopies(path) || TaoOutboxResign.carriesEnvelope(path) {
                return try await serverClient.signedRequest(
                    method: method, path: path,
                    body: TaoOutboxResign.body(try JSON.data(payload), path: path, account: account),
                    account: account, deviceID: deviceID
                )
            }
            return try await serverClient.signedJSON(
                method: method,
                path: path,
                payload: payload,
                account: account,
                deviceID: deviceID
            )
        }
    }

    func signedRequest<T: Decodable>(
        method: String,
        path: String,
        body: Data,
        query: String = ""
    ) async throws -> T {
        try await leavingIfDeleted {
            #if DEBUG
            if let response: T = try await debugFixtureResponse(method: method, path: path, body: body) { return response }
            #endif
            try requireNetworkAccess()
            guard let account else { throw TaoClientError.missingAccount }
            return try await serverClient.signedRequest(
                method: method,
                path: path,
                // docs/client.md "Retired keys": a send is signed with the keys held now, a retry too.
                body: TaoOutboxResign.body(body, path: path, account: account),
                account: account,
                deviceID: deviceID,
                query: query
            )
        }
    }

    private func request<T: Decodable>(
        method: String,
        path: String,
        body: Data,
        headers: [String: String]
    ) async throws -> T {
        try requireNetworkAccess()
        return try await serverClient.request(method: method, path: path, body: body, headers: headers)
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func loadSnapshot(dataOverride: Data? = nil, identityOverride: TaoAccount? = nil, partitions: TaoSavedHistoryPartitions? = nil) {
        let partitions = partitions ?? scope.partitions
        // Only explicit, isolated fixture bytes may bypass the hermetic filesystem/Keychain guard.
        guard dataOverride != nil || !launchEnvironment.isHermetic else { return }
        if dataOverride == nil, identityOverride == nil {
            guard bootLocalStore() else { return }
        }
        account = identityOverride ?? loadKeychainIdentity()
        // docs/client.md "Frozen accounts": the remembered freeze shows before any network answer.
        if dataOverride == nil, let flag = TaoFreeze.readFlag(for: account?.accountID, scope.sharedDefaults) {
            frozenNotice = TaoFrozenNotice(frozenAt: flag.frozenAt)
        }
        // docs/client.md "Key rotation": so does an unanswered "keys reissued elsewhere".
        if dataOverride == nil { restoreKeysLeftOut() }

        let url = snapshotFile.sealed
        guard dataOverride != nil || FileManager.default.fileExists(atPath: url.path) else {
            if account != nil { restoreDeviceFromPushContext() }
            adoptLegacyServerIfNeeded()
            return
        }
        defer { adoptLegacyServerIfNeeded() }

        do {
            var data = try dataOverride ?? readSnapshotFile()
            var snapshot = try JSONDecoder().decode(TaoClientStartupSnapshot.self, from: data)
            if account == nil, let left = snapshot.leftAccount {
                // docs/client.md "Deleting the account": the account is gone. Only what belongs to
                // the device comes back, and no account until the user makes or imports one. An
                // identity in the Keychain wins over a stale flag.
                restoreDeviceState(from: snapshot)
                leftAccount = left
                return
            }
            if account == nil, snapshot.account == nil, TaoSavedHistoryPartitions.owner(in: data) == nil {
                try partitions.save(["snapshot": data], scope: TaoRemoteFileCache.scope(server: snapshot.serverURL, account: "unclaimed"))
                serverURL = snapshot.serverURL
                return
            }
            if let owner = TaoSavedHistoryPartitions.owner(in: data), owner != account?.accountID {
                try partitions.save(["snapshot": data], scope: TaoRemoteFileCache.scope(server: snapshot.serverURL, account: owner))
                guard let account else { serverURL = snapshot.serverURL; return }
                let cacheScope = TaoRemoteFileCache.scope(server: snapshot.serverURL, account: account.accountID)
                guard let restored = try partitions.load(scope: cacheScope)?["snapshot"] else {
                    serverURL = snapshot.serverURL
                    return
                }
                data = restored
                snapshot = try JSONDecoder().decode(TaoClientStartupSnapshot.self, from: data)
                guard TaoSavedHistoryPartitions.owner(in: data) == account.accountID else { return }
            }
            pendingSnapshotMessageData = data
            displayName = snapshot.displayName
            serverURL = snapshot.serverURL
            deviceID = snapshot.deviceID
            deviceLabel = snapshot.deviceLabel
            selectedAudioInputDeviceID = snapshot.selectedAudioInputDeviceID ?? ""
            selectedAudioOutputDeviceID = snapshot.selectedAudioOutputDeviceID ?? ""
            speechRecognitionLocaleIdentifier = snapshot.speechRecognitionLocaleIdentifier
                ?? TaoSpeechAudioTranscriber.defaultLocaleIdentifier()
            selectedContactID = snapshot.selectedContactID
            // One-time migration: older builds stored the identity in the settings file — move it into
            // the Keychain so it's held securely from now on.
            var migratedLegacyIdentity = false
            if account == nil, let rawAccount = snapshot.account {
                let migrated = try TaoAccount.importRaw(rawAccount)
                account = migrated
                saveKeychainIdentity(migrated)
                migratedLegacyIdentity = true
            }
            // A photo published before the own avatar went out at display scale is shrunk once.
            profileAvatar = try snapshot.profileAvatar.map(TaoImageAttachment.init(payload:))?.avatarSized()
            profileAvatarVideo = profileAvatar == nil ? nil : snapshot.profileAvatarVideo?.validated
            isProfileAvatarUnpublished = snapshot.profileAvatarUnpublished ?? false
            contacts = try snapshot.contacts.map(TaoContact.init(snapshot:))
            weState = snapshot.weState
            groupsState = snapshot.groupsState ?? TaoGroupsState()
            accountPins = snapshot.accountPins ?? TaoAccountPinStore()
            groupHeldCopies = snapshot.groupHeldCopies ?? [:]
            deletedMessageIDs = snapshot.deletedMessageIDs ?? TaoDeletedMessageIDs()
            pendingDeletions = snapshot.pendingDeletions ?? []
            owedSelfSyncCopies = snapshot.owedSelfSyncCopies ?? []
            pendingInviteCode = snapshot.pendingInviteCode
            unreadCountsByContact = Self.sanitizedUnreadCounts(snapshot.unreadCountsByContact ?? [:])
            pinnedChatIDs = Self.sanitizedPinnedChatIDs(snapshot.pinnedChatIDs ?? [], contacts: contacts)
            firstUnreadMessageIDByContact = Self.decodedFirstUnread(snapshot.firstUnreadByContact ?? [:])
            firstUnreadIsThreadReplyByContact = Self.decodedFirstUnreadThreadFlags(
                snapshot.firstUnreadThreadByContact,
                anchors: firstUnreadMessageIDByContact
            )
            sentIAMAccountIDs = Set(snapshot.sentIAMAccountIDs)
            // G-05: only chats that are still in the roster get their draft back. The file's own rows
            // seed `lastPersistedDrafts`, so a draft that was dropped here (its contact is gone) is
            // still a difference and the next flush cleans the file — while an untouched roster
            // flushes nothing.
            composerStates = Self.decodedDrafts(snapshot.draftsByContact, contacts: contacts)
            lastPersistedDrafts = snapshot.draftsByContact ?? [:]
            if restoreCachedMessages(from: data, reportStatus: false) {
                didLoadCachedMessages = true
                pendingSnapshotMessageData = nil
            }
            // Restored after the messages: a notice whose contact or root is gone is dropped
            // rather than pointed at a row that is absent.
            threadReplyNoticesByContact = Self.sanitizedThreadReplyNotices(
                snapshot.threadReplyNoticesByContact ?? [:],
                contacts: contacts,
                messagesByContact: messagesByContact
            )
            status = String(localized: "Settings restored.", comment: "Status line")
            if migratedLegacyIdentity {
                saveSnapshot()  // re-persist now (account: nil) so the migrated plaintext key never lingers
            }
        } catch {
            let message = String(localized: "Settings restore failed: \(error.localizedDescription)", comment: "Status line; the last argument is the reason")
            snapshotOwnershipError = message; status = message
        }
    }

    /// G-37: every persistence path funnels through here, and there are dozens — opening a chat marks
    /// it read, captures its band and acks receipts. Each one used to serialise the **whole**
    /// `client-state.json` (20 MB on a real roster: avatars, photos, voice notes) on the main actor.
    /// They coalesce into one write per burst now; `flushSnapshot()` is the deadline for quitting.
    func saveSnapshot() {
        if let snapshotOwnershipError { status = snapshotOwnershipError; return }
        guard !launchEnvironment.isHermetic else {
            lastPersistedDrafts = persistedDrafts
            return
        }
        guard !scope.isRetired else { return }
        if let account {
            saveKeychainIdentity(account)
        }
        snapshotSaveTask?.cancel()
        snapshotSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.snapshotSaveDebounceNanoseconds)
            guard !Task.isCancelled else { return }
            self?.persistSnapshot()
        }
    }

    /// Writes a pending save now — the app is quitting or going inactive, and a coalesced write left
    /// on a task would go with the process.
    func flushSnapshot() {
        guard !launchEnvironment.isHermetic, snapshotSaveTask != nil || snapshotFailures.isFailing else { return }
        snapshotSaveTask?.cancel()
        snapshotSaveTask = nil
        persistSnapshot(synchronously: true)
    }

    private var snapshotPinnedFileIDs: Set<String> {
        guard !launchEnvironment.isHermetic, let cacheScope = fileCacheScope else { return pendingOfflineSnapshotIDs }
        return scope.files.pinnedIDs(scope: cacheScope).union(pendingOfflineSnapshotIDs)
    }

    func persistOfflinePinMetadata(_ reference: TaoEncryptedFileReference) throws {
        if let snapshotOwnershipError { throw TaoClientError.server(snapshotOwnershipError) }
        guard !launchEnvironment.isHermetic, let account else { return }
        pendingOfflineSnapshotIDs.insert(reference.fileID)
        defer { pendingOfflineSnapshotIDs.remove(reference.fileID) }
        saveSnapshot(); flushSnapshot()
        let data = try readSnapshotFile()
        guard TaoSavedHistoryPartitions.owner(in: data) == account.accountID,
              try TaoOfflinePinMetadata.preserves(reference, in: data) else { throw TaoClientError.invalidFile }
    }

    func offlinePinWasRemoved() { saveSnapshot() }

    private func snapshotForPersistence(includeAllHistory: Bool = false) -> TaoClientSnapshot {
        let messages = includeAllHistory ? messagesByContact.values.flatMap { $0 }
            : Self.recentSnapshotMessages(messagesByContact.values.flatMap { $0 }, savedAccountID: account?.accountID, pinnedFileIDs: snapshotPinnedFileIDs)
        let drafts = persistedDrafts
        var snapshot = TaoClientSnapshot(
            displayName: displayName, serverURL: serverURL, deviceID: deviceID, deviceLabel: deviceLabel,
            selectedAudioInputDeviceID: selectedAudioInputDeviceID.nilIfEmpty,
            selectedAudioOutputDeviceID: selectedAudioOutputDeviceID.nilIfEmpty,
            speechRecognitionLocaleIdentifier: speechRecognitionLocaleIdentifier,
            account: nil, profileAvatar: profileAvatarSnapshotPayload(),
            contacts: contacts.map(TaoContactSnapshot.init(contact:)), selectedContactID: selectedContactID,
            unreadCountsByContact: Self.sanitizedUnreadCounts(unreadCountsByContact), pinnedChatIDs: pinnedChatIDs,
            firstUnreadByContact: Self.encodedFirstUnread(firstUnreadMessageIDByContact),
            firstUnreadThreadByContact: Self.encodedFirstUnreadThreadFlags(firstUnreadIsThreadReplyByContact),
            draftsByContact: drafts.isEmpty ? nil : drafts,
            threadReplyNoticesByContact: threadReplyNoticesByContact.isEmpty ? nil : threadReplyNoticesByContact,
            sentIAMAccountIDs: Array(sentIAMAccountIDs).sorted(),
            messages: messages.map { TaoChatMessageSnapshot(message: $0, files: scope.attachments) },
            profileAvatarVideo: profileAvatarVideo,
            profileAvatarUnpublished: isProfileAvatarUnpublished ? true : nil
        )
        snapshot.weState = weState
        snapshot.groupsState = groupsState.isBlank ? nil : groupsState
        snapshot.accountPins = accountPins.pins.isEmpty ? nil : accountPins
        snapshot.groupHeldCopies = groupHeldCopies.isEmpty ? nil : groupHeldCopies
        snapshot.deletedMessageIDs = deletedMessageIDs.isEmpty ? nil : deletedMessageIDs
        snapshot.pendingDeletions = pendingDeletions.isEmpty ? nil : pendingDeletions
        snapshot.owedSelfSyncCopies = owedSelfSyncCopies.isEmpty ? nil : owedSelfSyncCopies
        snapshot.pendingInviteCode = pendingInviteCode
        return snapshot
    }

    func persistSnapshot(synchronously: Bool = false) {
        if let snapshotOwnershipError { status = snapshotOwnershipError; return }
        snapshotSaveTask = nil
        defer { purgeUnreferencedAttachmentsOnce() }
        guard !launchEnvironment.isHermetic else {
            lastPersistedDrafts = persistedDrafts
            return
        }
        assert(!TaoClientLaunchEnvironment.current.isHermetic, "hermetic launch reached client-state.json")
        let file = snapshotFile
        do {
            let drafts = persistedDrafts
            var snapshot = snapshotForPersistence()
            snapshot.leftAccount = leftAccount
            let owner = account?.accountID
            let url = file.sealed
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            TaoSnapshotWriter.write(sealedFile: url, purpose: file.purpose, store: scope.store, synchronously: synchronously) {
                try TaoSavedHistoryPartitions.assigningOwner(JSON.data(snapshot), accountID: owner)
            } didWrite: { [weak self] _ in
                Task { @MainActor [self] in self?.noteSnapshotSaved(file.purpose) }
            } onFailure: { [weak self] error in
                Task { @MainActor [self] in self?.noteSnapshotSaveFailed(file.purpose, error) }
            }
            // The file now holds exactly these drafts, whichever path asked for the write (G-05).
            lastPersistedDrafts = drafts
            if let owner {
                recordSpace(owner: owner)
            }
        } catch {
            noteSnapshotSaveFailed(file.purpose, error)
        }
    }

    func noteSnapshotSaved(_ file: String) {
        snapshotFailures.succeeded(file)
    }

    /// docs/client.md "Local Snapshots": a toast when saves begin to fail, then silence until one has
    /// succeeded. The next save tries again, and so does the flush on the way out, whether or not
    /// anything changed since.
    func noteSnapshotSaveFailed(_ file: String, _ error: any Error) {
        // Without an account (an erased device has no store key either) there is nothing to lose.
        guard account != nil, snapshotFailures.failed(file) else { return }
        report(String(localized: "Settings save failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error, displayText: TaoSnapshotFailureStreak.message)
    }

    /// The own avatar travels in the snapshot as base64, and every save re-encoded it on the main
    /// actor. It changes only when the user edits the profile, so the encoding is kept.
    @ObservationIgnored private var profileAvatarPayloadMemo: (source: TaoImageAttachment, payload: TaoMessageAttachmentPayload)?

    private func profileAvatarSnapshotPayload() -> TaoMessageAttachmentPayload? {
        guard let profileAvatar else {
            profileAvatarPayloadMemo = nil
            return nil
        }
        if let memo = profileAvatarPayloadMemo, memo.source == profileAvatar {
            return memo.payload
        }
        let payload = profileAvatar.payload(kind: "image")
        profileAvatarPayloadMemo = (profileAvatar, payload)
        return payload
    }

    /// A message ages out of the snapshot window and its bytes would stay on disk for ever, so the
    /// store is swept once per launch — after a save, when what the file references is settled.
    private func purgeUnreferencedAttachmentsOnce() {
        guard !didPurgeAttachmentStore, !launchEnvironment.isHermetic, !scope.partitions.hasArchives else { return }
        didPurgeAttachmentStore = true
        var referenced: Set<String> = []
        for message in messagesByContact.values.joined() {
            for image in message.images { referenced.insert(image.storageID) }
            if let audio = message.audio { referenced.insert(audio.storageID) }
            for file in message.files { referenced.insert(file.storageID) }
        }
        for contact in contacts {
            if let avatar = contact.avatar { referenced.insert(avatar.storageID) }
        }
        if let avatar = profileAvatar { referenced.insert(avatar.storageID) }
        let files = scope.attachments
        Task.detached(priority: .background) {
            files.purge(keeping: referenced)
        }
    }

    /// The model's only Keychain read. `TaoIdentityStore` is shared with iOS and cannot see the
    /// launch environment, so the hermetic guard lives here as well as in `loadSnapshot`.
    private func loadKeychainIdentity() -> TaoAccount? {
        guard !launchEnvironment.isHermetic else { return nil }
        assert(!TaoClientLaunchEnvironment.current.isHermetic, "hermetic launch reached the Keychain")
        return scope.identity.load()
    }

    /// The model's only Keychain write. A hermetic launch must never replace the real identity item.
    private func saveKeychainIdentity(_ identity: TaoAccount) {
        guard !launchEnvironment.isHermetic else { return }
        assert(!TaoClientLaunchEnvironment.current.isHermetic, "hermetic launch reached the Keychain")
        scope.identity.save(identity)
    }

    /// `client-state.tsl`, sealed under the store key (docs/client.md "Local store encryption"); the
    /// `client-state.json` of earlier builds is converted by `bootLocalStore()`.
    private var snapshotFile: TaoLocalStoreLayout.StateFile { scope.layout.stateFiles[0] }

    private func readSnapshotFile() throws -> Data {
        guard let data = try scope.store.read(snapshotFile.sealed, purpose: snapshotFile.purpose) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return data
    }

    /// docs/client.md "Local store encryption", the launch: the missing-key table, the store key,
    /// the conversion of `client-state.json`, the archives and the journals, the backup exclusion;
    /// attachments convert in the background. False when the Keychain cannot answer: nothing is
    /// read and nothing is written this launch.
    private func bootLocalStore() -> Bool {
        let identity = scope.identity.lookup()
        if case .damaged = identity {
            // The account's keys are there but do not read: an error, never "no account" — nothing
            // is erased, converted or written, and no new account is made over them.
            holdLocalStore(String(localized: "The account's keys in the Keychain can't be read. Nothing was changed; TaoS saves nothing until they can."))
            return false
        }
        if case .missing = identity, let marker = TaoWipe.readMarker(scope.sharedDefaults) { wipeMarker = marker }
        switch scope.boot(identity, stateOwner: { TaoSavedHistoryPartitions.owner(in: $0) }) {
        case .ready, .erased:
            break
        case .rebuilt:
            didRebuildLocalStore = true
        case .damaged:
            isSpaceDamaged = true
            holdLocalStore(TaoDamagedSpace.title)
            return false
        case .unavailable:
            holdLocalStore(String(localized: "Local data is locked: the Keychain cannot be read now. Nothing is saved until TaoS is opened again."))
            return false
        }
        scope.attachments.convertInBackground { [weak self] in
            self?.status = String(localized: "Encrypting local data…")
        }
        return true
    }

    /// Nothing is read, made or written until the reason is gone.
    private func holdLocalStore(_ message: String) {
        snapshotOwnershipError = message
        status = message
    }

    /// docs/client.md "The server's address", "Existing installs": an account with no stored address
    /// (an identity that outlived its snapshot and push context) takes the one-time literal; an
    /// address that was stored is kept, and an install without an account stores nothing.
    private func adoptLegacyServerIfNeeded() {
        guard account != nil, serverURL.isEmpty, !launchEnvironment.isHermetic,
              let former = TaoServerAddress.legacyDefault else { return }
        serverURL = former
    }

    /// Row two of "When a key is missing or wrong": the sealed state is gone, the account is not.
    /// The server and the device come back from the push context, so this stays the same device;
    /// the roster and the history come back from the server as after Clear Local History.
    private func restoreDeviceFromPushContext() {
        guard let account, let context = scope.pushContext.load(), context.accountID == account.accountID else { return }
        serverURL = context.serverURL
        deviceID = context.deviceID
        if didRebuildLocalStore {
            status = String(localized: "Local data couldn't be opened and was loaded again from the server.")
        }
    }

    private static let maxSnapshotMessages = 500
    /// Long enough that one user action writes once, short enough that a crash loses little (G-37).
    private static let snapshotSaveDebounceNanoseconds: UInt64 = 800_000_000
    /// Mirrors `PROFILE_AVATAR_MAX_BYTES` in the broker. Message attachments have no size limit.
    private static let maxProfileAvatarBytes = 4 * 1024 * 1024

    private static func recentSnapshotMessages(_ messages: [TaoChatMessage], savedAccountID: String? = nil, pinnedFileIDs: Set<String> = []) -> [TaoChatMessage] {
        let ordered = taoOrderedByCausalSequence(messages, sequence: \.sortSequence,
            timestamp: \.timestamp, identifier: { $0.id.uuidString })
        let recent = Set(ordered.filter { $0.contactID != savedAccountID }.suffix(maxSnapshotMessages).map(\.id))
        let offline = ordered.filter { message in
            Self.blobFileIDs(of: message).contains { pinnedFileIDs.contains($0) }
        }
        let offlineRows = Set(offline.map(\.id))
        var roots: [String: Set<String>] = [:]
        for row in offline {
            if let root = row.threadRootMessageID { roots[row.contactID, default: []].insert(root) }
        }
        return ordered.filter { row in
            row.contactID == savedAccountID || recent.contains(row.id) || offlineRows.contains(row.id)
                || row.threadIdentifier.map { roots[row.contactID]?.contains($0) == true } == true
        }
    }

    private static func sanitizedUnreadCounts(_ counts: [String: Int]) -> [String: Int] {
        counts.filter { !$0.key.isEmpty && $0.value > 0 }
    }

    /// G-07: the anchors as they go into the snapshot (UUID strings), and back. Anything that is not
    /// a UUID is dropped rather than guessed at.
    private static func encodedFirstUnread(_ anchors: [String: UUID]) -> [String: String] {
        anchors.reduce(into: [:]) { result, entry in
            guard !entry.key.isEmpty else { return }
            result[entry.key] = entry.value.uuidString
        }
    }

    private static func decodedFirstUnread(_ anchors: [String: String]) -> [String: UUID] {
        anchors.reduce(into: [:]) { result, entry in
            guard !entry.key.isEmpty, let id = UUID(uuidString: entry.value) else { return }
            result[entry.key] = id
        }
    }

    /// G-07: the band wording, stored as the list of chats whose anchor was a thread reply. A chat
    /// without an anchor cannot have a band, so its flag is dropped rather than kept around.
    private static func encodedFirstUnreadThreadFlags(_ flags: [String: Bool]) -> [String] {
        flags.filter { !$0.key.isEmpty && $0.value }.keys.sorted()
    }

    private static func decodedFirstUnreadThreadFlags(
        _ ids: [String]?,
        anchors: [String: UUID]
    ) -> [String: Bool] {
        guard let ids else { return [:] }
        return ids.reduce(into: [:]) { result, id in
            guard anchors[id] != nil else { return }
            result[id] = true
        }
    }

    /// The restored reply notices, dropped for contacts the roster no longer has, for roots the
    /// local history no longer holds, and for empty or non-positive counts — a notice that cannot
    /// point at a row is dropped rather than guessed at (the G-07 anchor rule).
    private static func sanitizedThreadReplyNotices(
        _ notices: [String: [String: TaoThreadReplyNotice]],
        contacts: [TaoContact],
        messagesByContact: [String: [TaoChatMessage]]
    ) -> [String: [String: TaoThreadReplyNotice]] {
        let known = Set(contacts.map(\.id))
        return notices.reduce(into: [:]) { result, entry in
            guard known.contains(entry.key) else { return }
            let roots = Set(
                messagesByContact[entry.key, default: []]
                    .filter { $0.threadRootMessageID == nil }
                    .compactMap(\.threadIdentifier)
            )
            let kept = entry.value.filter { !$0.key.isEmpty && $0.value.count > 0 && roots.contains($0.key) }
            if !kept.isEmpty {
                result[entry.key] = kept
            }
        }
    }

    /// G-04: a restored pin list keeps its order but drops duplicates and ids the roster no longer
    /// has, so a pin cannot resurrect a removed contact in the sidebar order.
    private static func sanitizedPinnedChatIDs(_ ids: [String], contacts: [TaoContact]) -> [String] {
        let known = Set(contacts.map(\.id))
        var seen = Set<String>()
        return ids.filter { known.contains($0) && seen.insert($0).inserted }
    }

    /// G-05: the restored drafts, dropped for contacts the roster no longer has and for empty text —
    /// so a relaunch never shows a "Draft:" rung for a chat that is gone or a draft that is blank.
    private static func decodedDrafts(
        _ drafts: [String: String]?,
        contacts: [TaoContact]
    ) -> [String: TaoComposerState] {
        guard let drafts else { return [:] }
        let known = Set(contacts.map(\.id))
        return drafts.reduce(into: [String: TaoComposerState]()) { result, entry in
            guard known.contains(entry.key),
                  !entry.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return
            }
            result[entry.key] = TaoComposerState(text: entry.value)
        }
    }

    private static var apnsEnvironment: String {
        #if DEBUG
        return "development"
        #else
        return "production"
        #endif
    }

    private static func voiceTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    private static func attachmentTimestamp() -> String {
        voiceTimestamp()
    }

    private static func fileURL(from item: Any?) -> URL? {
        if let url = item as? URL {
            return url
        }
        if let url = item as? NSURL {
            return url as URL
        }
        if let data = item as? Data {
            return URL(dataRepresentation: data, relativeTo: nil)
        }
        if let string = item as? String {
            return URL(string: string)
        }
        return nil
    }

    private static func pngData(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else {
            return nil
        }
        return bitmap.representation(using: .png, properties: [:])
    }

    private func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private static func availableAudioInputDevices() -> [TaoAudioDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        )
        .devices
        .map { TaoAudioDevice(id: $0.uniqueID, name: $0.localizedName) }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func availableAudioOutputDevices() -> [TaoAudioDevice] {
        audioDeviceIDs(scope: kAudioDevicePropertyScopeOutput)
            .compactMap { deviceID -> TaoAudioDevice? in
                guard let uid = audioDeviceStringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID),
                      let name = audioDeviceStringProperty(deviceID, selector: kAudioObjectPropertyName) else {
                    return nil
                }
                return TaoAudioDevice(id: uid, name: name)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func audioDeviceIDs(scope: AudioObjectPropertyScope) -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = Array(repeating: AudioDeviceID(), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &devices
        ) == noErr else {
            return []
        }

        return devices.filter { audioDeviceHasStreams($0, scope: scope) }
    }

    private static func audioDeviceHasStreams(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return false
        }

        let rawPointer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPointer.deallocate() }
        let audioBufferList = rawPointer.bindMemory(to: AudioBufferList.self, capacity: 1)
        var mutableSize = size
        guard AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &mutableSize,
            audioBufferList
        ) == noErr else {
            return false
        }
        return UnsafeMutableAudioBufferListPointer(audioBufferList).contains { $0.mNumberChannels > 0 }
    }

    private static func audioDeviceStringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else {
            return nil
        }
        return value as String
    }

    private static func imageMIMEType(for url: URL) -> String {
        mimeType(for: url, fallback: "image")
    }

    private static func contentType(for url: URL, fallback: UTType = .data) -> UTType {
        if let values = try? url.resourceValues(forKeys: [.contentTypeKey]),
           let contentType = values.contentType {
            return contentType
        }
        if let fileExtension = url.pathExtension.nilIfEmpty,
           let contentType = UTType(filenameExtension: fileExtension) {
            return contentType
        }
        return fallback
    }

    private static func mimeType(for url: URL, fallback: String) -> String {
        contentType(for: url).preferredMIMEType ?? fallback
    }

    private static func documentType(for url: URL) -> String {
        contentType(for: url).identifier
    }

    private static func fileAttachmentKind(mimeType: String, documentType: String?) -> String {
        if mimeType.hasPrefix("video/") || documentType.flatMap({ UTType($0) })?.conforms(to: .movie) == true {
            return "video"
        }
        return "file"
    }

    private static func messagePlaintext(
        text: String,
        image: TaoImageAttachment? = nil,
        audio: TaoAudioAttachment? = nil,
        file: TaoFileAttachment? = nil,
        extraImages: [TaoImageAttachment] = [],
        extraFiles: [TaoFileAttachment] = [],
        button: TaoButtonReplyPayload? = nil,
        threadRootMessageID: String? = nil,
        syncRecipientAccountID: String? = nil,
        clientMessageID: String? = nil,
        streaming: Bool = false,
        syncServerSequence: Int? = nil,
        forwardedFrom: TaoForwardOrigin? = nil,
        chat: String? = nil,
        contactCard: TaoContactCard? = nil,
        location: TaoLocation? = nil,
        replyTo: TaoReplyReference? = nil
    ) throws -> Data {
        guard chat != nil
            || replyTo != nil
            || contactCard != nil
            || location != nil
            || image != nil
            || audio != nil
            || file != nil
            || button != nil
            || threadRootMessageID != nil
            || syncRecipientAccountID != nil
            || clientMessageID != nil
            || streaming
            || syncServerSequence != nil
            || forwardedFrom != nil else {
            return Data(text.utf8)
        }

        var attachments: [TaoMessageAttachmentPayload] = []
        // The photos, then the voice note, then the files (docs/protocol.md "Several attachments").
        for image in (image.map { [$0] } ?? []) + extraImages {
            attachments.append(
                TaoMessageAttachmentPayload(
                    kind: "image",
                    filename: image.filename,
                    mimeType: image.mimeType,
                    data: image.blob == nil ? image.data.base64URLString() : "",
                    description: nil, blob: image.blob
                )
            )
        }
        if let audio {
            attachments.append(
                TaoMessageAttachmentPayload(
                    kind: "audio",
                    filename: audio.filename,
                    mimeType: audio.mimeType,
                    data: audio.blob == nil ? audio.data.base64URLString() : "",
                    description: audio.description?.nilIfEmpty, blob: audio.blob
                )
            )
        }
        for file in (file.map { [$0] } ?? []) + extraFiles {
            attachments.append(file.payload)
        }

        var payload = TaoMessagePayload(
            version: "v1",
            kind: "tao-silence-message",
            // A location's text is its fallback line, written in this app's language at each send.
            text: location?.fallbackText ?? text,
            attachments: attachments,
            button: button,
            threadRootMessageID: threadRootMessageID,
            syncRecipientAccountID: syncRecipientAccountID,
            clientMessageID: clientMessageID,
            streaming: streaming ? true : nil,
            syncServerSequence: syncServerSequence,
            forwardedFrom: forwardedFrom
        )
        payload.chat = chat
        payload.contact = contactCard
        payload.location = location
        payload.replyTo = replyTo?.validated
        return try JSON.data(payload)
    }

    private static func selfSyncPlaintext(_ plaintext: Data, serverSequence: Int?) throws -> Data {
        guard let serverSequence,
              var payload = try? JSONDecoder().decode(TaoMessagePayload.self, from: plaintext),
              payload.version == "v1",
              payload.kind == "tao-silence-message" else {
            return plaintext
        }
        payload.syncServerSequence = serverSequence
        return try JSON.data(payload)
    }

    private static func iamPlaintext(
        displayName: String,
        avatar: TaoImageAttachment?,
        avatarVideo: TaoAvatarVideoReference? = nil
    ) throws -> Data {
        let avatarPayload = avatar.map {
            TaoMessageAttachmentPayload(
                kind: "image",
                filename: $0.filename,
                mimeType: $0.mimeType,
                data: $0.data.base64URLString(),
                description: nil
            )
        }
        let payload = TaoIAMPayload(
            version: "v1",
            kind: "tao-silence-iam",
            displayName: displayName,
            avatar: avatarPayload,
            avatarVideo: avatarPayload == nil ? nil : avatarVideo
        )
        return try JSON.data(payload)
    }

    /// `decodesIAMAvatar` is false for the history replay, which drops an IAM unread: its avatar is not
    /// decoded and shrunk only to be thrown away. The probe (`TaoPlaintextProbe`, read here when the
    /// caller has none) names the one payload type the plaintext can be, so only that one is decoded:
    /// each of them requires its own `version` and `kind` anyway.
    private static func decodeMessagePlaintext(
        _ plaintext: Data,
        decodesIAMAvatar: Bool = true,
        probe: TaoPlaintextProbe? = nil
    ) throws -> TaoDecodedMessage {
        let kind = (probe ?? TaoPlaintextProbe(plaintext)).v1Kind
        if kind == "tao-silence-iam",
           let iamPayload = try? JSONDecoder().decode(TaoIAMPayload.self, from: plaintext),
           iamPayload.version == "v1",
           iamPayload.kind == "tao-silence-iam" {
            let avatar = decodesIAMAvatar
                ? try iamPayload.avatar.map(TaoImageAttachment.init(payload:))?.avatarSized()
                : nil
            return TaoDecodedMessage(
                text: "",
                image: nil,
                audio: nil,
                file: nil,
                iam: TaoIAMMessage(displayName: iamPayload.displayName, avatar: avatar,
                                   avatarVideo: iamPayload.avatarVideo?.validated),
                threadRootMessageID: nil,
                syncRecipientAccountID: nil
            )
        }

        if kind == "tao-silence-secret-request",
           let requestPayload = try? JSONDecoder().decode(TaoSecretRequestPayload.self, from: plaintext),
           requestPayload.version == "v1",
           requestPayload.kind == "tao-silence-secret-request" {
            return TaoDecodedMessage(
                text: requestPayload.prompt,
                image: nil,
                audio: nil,
                file: nil,
                iam: nil,
                threadRootMessageID: nil,
                syncRecipientAccountID: nil,
                clientMessageID: requestPayload.clientMessageID,
                secretRequest: TaoSecretRequestInfo(
                    requestID: requestPayload.requestID,
                    prompt: requestPayload.prompt,
                    placeholder: requestPayload.placeholder
                )
            )
        }

        guard kind == "tao-silence-message",
              let payload = try? JSONDecoder().decode(TaoMessagePayload.self, from: plaintext),
              payload.version == "v1",
              payload.kind == "tao-silence-message" else {
            // docs/protocol.md "Payload kinds a client does not know": a v1 object of any other kind
            // (live location, for one) is skipped — acknowledged, never shown as its JSON, never
            // counted. Plaintext that is no such object still shows as text.
            if kind != nil {
                return TaoDecodedMessage(text: "", image: nil, audio: nil, file: nil, iam: nil,
                                         threadRootMessageID: nil, syncRecipientAccountID: nil, isSkipped: true)
            }
            return TaoDecodedMessage(
                text: String(decoding: plaintext, as: UTF8.self),
                image: nil,
                audio: nil,
                file: nil,
                iam: nil,
                threadRootMessageID: nil,
                syncRecipientAccountID: nil
            )
        }

        let attachments = payload.attachments ?? []
        // Every photo and file is kept (docs/protocol.md "Several attachments"); a message has one
        // voice note at most, so a second one is not.
        let images = try attachments
            .filter { $0.kind == "image" }
            .map(TaoImageAttachment.init(payload:))
        let audio = try attachments
            .first { $0.kind == "audio" }
            .map(TaoAudioAttachment.init(payload:))
        let files = try attachments
            .filter { $0.kind != "image" && $0.kind != "audio" }
            .map(TaoFileAttachment.init(payload:))
        // A location's text is only the fallback line for clients that cannot draw it
        // (docs/protocol.md "Locations"): the card stands in for it, so it is not kept.
        let location = payload.location.flatMap { $0.isValid ? $0 : nil }
        return TaoDecodedMessage(
            text: location != nil ? "" : payload.shownText,
            image: images.first,
            audio: audio,
            file: files.first,
            extraImages: Array(images.dropFirst()),
            extraFiles: Array(files.dropFirst()),
            iam: nil,
            threadRootMessageID: payload.threadRootMessageID,
            syncRecipientAccountID: payload.syncRecipientAccountID,
            clientMessageID: payload.clientMessageID,
            isStreaming: payload.streaming ?? false,
            syncServerSequence: payload.syncServerSequence,
            forwardedFrom: payload.forwardedFrom,
            replyTo: payload.replyTo?.validated,
            quiet: payload.quiet ?? false,
            origin: payload.origin,
            contactCard: payload.contact.flatMap { $0.isValid ? $0 : nil },
            location: location,
            callRecord: TaoCallRecord.from(plaintext: plaintext),
            callFields: TaoCallMessageFields.from(plaintext: plaintext)
        )
    }

    // Decodes a reaction/edit/read/stream control payload, plus the chat this update belongs to
    // (the sync recipient for our own self-sync copies, otherwise the sender).
    private static func decodeMessageUpdate(
        _ plaintext: Data,
        senderAccountID: String,
        isSelf: Bool,
        probe: TaoPlaintextProbe? = nil
    ) -> (update: TaoMessageUpdate, contactID: String?)? {
        guard let kind = (probe ?? TaoPlaintextProbe(plaintext)).v1Kind else {
            return nil
        }
        switch kind {
        case "tao-silence-reaction":
            guard let p = try? JSONDecoder().decode(TaoReactionPayload.self, from: plaintext) else { return nil }
            let contact = isSelf ? p.syncRecipientAccountID : senderAccountID
            return (.reaction(target: p.targetClientMessageID, emoji: p.emoji, add: p.action != "remove"), contact)
        case "tao-silence-edit":
            guard let p = try? JSONDecoder().decode(TaoEditPayload.self, from: plaintext) else { return nil }
            let contact = isSelf ? p.syncRecipientAccountID : senderAccountID
            return (.edit(target: p.targetClientMessageID, text: p.text), contact)
        case "tao-silence-read":
            guard let p = try? JSONDecoder().decode(TaoReadPayload.self, from: plaintext) else { return nil }
            // Read receipts always refer to the sender's view of our messages.
            return (.read(ids: p.clientMessageIDs), isSelf ? nil : senderAccountID)
        case "tao-silence-stream":
            guard let p = try? JSONDecoder().decode(TaoStreamPayload.self, from: plaintext) else { return nil }
            let contact = isSelf ? p.syncRecipientAccountID : senderAccountID
            if p.state == "done" {
                return (.streamDone(target: p.targetClientMessageID, text: p.text), contact)
            }
            return (.streamDelta(target: p.targetClientMessageID, delta: p.delta ?? ""), contact)
        case "tao-silence-secret-response":
            guard let p = try? JSONDecoder().decode(TaoSecretResponsePayload.self, from: plaintext) else { return nil }
            // Answers are never self-synced; a stray self copy has no chat to land in.
            return (.secretResponse(requestID: p.requestID, text: p.text), isSelf ? nil : senderAccountID)
        case TaoLiveLocationRules.kind:
            guard let p = TaoLocationUpdatePayload.decode(plaintext) else { return nil }
            return (.location(p), isSelf ? p.syncRecipientAccountID : senderAccountID)
        default:
            return nil
        }
    }

    // MARK: - Redesign G-01 / G-34 (chat list: order by activity, every contact listed)

    /// The causal last message of a chat, thread replies included — the same message the roster
    /// preview has always been built from (design-spec §7.2 G-01).
    func lastChatMessage(for contactID: String) -> TaoChatMessage? {
        messageListCache(for: contactID).lastMessage
    }

    /// When that chat last moved. `nil` for a contact with no messages at all, which is what puts it
    /// into the third block of the order below.
    func lastActivityDate(for contactID: String) -> Date? {
        lastChatMessage(for: contactID)?.timestamp
    }

    /// The sidebar's order (§4.3.2): chat-pinned contacts most recently pinned first, then contacts
    /// with messages by last activity (newest first), then contacts without messages by name.
    ///
    /// Computed on read and **never published**: `contacts` itself stays in insertion order, because
    /// `purgeContactLocally` restores a removed contact by index.
    ///
    /// docs/client.md "Technical accounts": a technical contact's chat is listed only while it holds
    /// a message; with none it is no row at all.
    var chatListContacts: [TaoContact] {
        let byID = Dictionary(contacts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var activity: [String: Date] = [:]
        var names: [String: String] = [:]
        var ids: [String] = []
        for contact in contacts {
            // A contact with no messages gets no entry at all, which is what puts it in the
            // name-ordered third block of `TaoChatListOrder`.
            let date = lastActivityDate(for: contact.id)
            if contact.isTechnical, date == nil { continue }
            if let date {
                activity[contact.id] = date
            }
            names[contact.id] = contact.displayName
            ids.append(contact.id)
        }
        let order = TaoChatListOrder.order(
            ids: ids,
            pinnedNewestFirst: pinnedChatIDs,
            lastActivity: activity,
            names: names
        )
        return order.compactMap { byID[$0] }
    }

    /// docs/client.md "Technical accounts": the contacts that may be listed as contacts — in the
    /// directory, every picker, a count or the onboarding check. A technical contact is kept (keys,
    /// subscription, Mini Apps, its chat while it holds messages) but never listed.
    var listedContacts: [TaoContact] {
        contacts.filter { !$0.isTechnical }
    }

    /// Whether this account id is a contact the roster marks technical.
    func isTechnicalContact(_ accountID: String) -> Bool {
        contacts.contains { $0.accountID == accountID && !$0.isSharedChat && $0.isTechnical }
    }

    /// The New Chat sheet — the contacts directory of §4.4. A model flag like `isAddingContact`, so
    /// the File menu, the sidebar toolbar and the demo director open the same sheet, and so it hangs
    /// off the window root and works with no chat selected (M-APP-02 PRESERVE).
    var isPresentingNewChat = false

    func beginNewChat() {
        guard !isPresentingNewChat else { return }
        isPresentingNewChat = true
    }

    // MARK: - Redesign G-04 (chat pins, local)

    /// Most recently pinned **first** (design-spec §7.2 G-04). Local only: it is persisted in the
    /// snapshot but never synced, and no request is made.
    private(set) var pinnedChatIDs: [String] = []

    func isChatPinned(_ contactID: String) -> Bool {
        pinnedChatIDs.contains(contactID)
    }

    func setChatPinned(_ contactID: String, _ pinned: Bool) {
        var updated = pinnedChatIDs
        updated.removeAll { $0 == contactID }
        if pinned {
            updated.insert(contactID, at: 0)
        }
        guard updated != pinnedChatIDs else { return }
        pinnedChatIDs = updated
        saveSnapshot()
    }

    // MARK: - Redesign G-08 (mark as unread, local)

    /// Shows the badge again without inventing a message and without an unread separator: the count
    /// becomes `max(1, current)` (design-spec §7.2 G-08). Local only, like `markChatRead`.
    func markChatUnread(_ contactID: String) {
        // docs/protocol.md "Read State": unread on the account's other devices too.
        readState.noteMarkedUnread(contactID)
        scheduleReadStateFlush()
        let current = unreadCountsByContact[contactID, default: 0]
        let updated = max(1, current)
        guard unreadCountsByContact[contactID] != updated else { return }
        unreadCountsByContact[contactID] = updated
        saveSnapshot()
    }

    // MARK: - Read state across devices (docs/protocol.md "Read State")

    // MARK: - Redesign G-07 (unread separator + jump to first unread)

    /// Where reading stopped in each chat (design-spec §7.2 G-07): the local id of the message whose
    /// arrival took the chat's unread count from 0 to 1. A thread reply records its **root**, because
    /// the root is the row the timeline can show. Persisted as `first_unread_by_contact`.
    @ObservationIgnored var firstUnreadMessageIDByContact: [String: UUID] = [:]

    /// Whether that anchor was made by a **thread reply** — the one fact the band's wording needs and
    /// the anchor id cannot carry ("New Replies in a Thread", §4.7.6). Persisted next to the anchors
    /// as `first_unread_thread_by_contact`, so the wording survives a relaunch that still has the
    /// unread count.
    @ObservationIgnored var firstUnreadIsThreadReplyByContact: [String: Bool] = [:]

    /// The bands the timeline draws right now, one per chat. Memory only: a band is a reading aid for
    /// this session, and a relaunch opens the chat at the latest message.
    private(set) var unreadSeparators: [String: UUID] = [:]

    /// The wording of each visible band, moved out of the anchors by `markChatRead`.
    @ObservationIgnored private var unreadSeparatorIsThreadReplyByContact: [String: Bool] = [:]

    func unreadSeparatorMessageID(for contactID: String) -> UUID? {
        unreadSeparators[contactID]
    }

    /// Called from exactly two places (spec §7.2 G-07): `sendDraftMessage` for that chat (M5), and
    /// the detail's `.task(id:)` for the chat the user just left. Keyed per chat, so leaving one chat
    /// can never clear another's band.
    func clearUnreadSeparator(for contactID: String) {
        unreadSeparatorIsThreadReplyByContact[contactID] = nil
        guard unreadSeparators[contactID] != nil else { return }
        unreadSeparators[contactID] = nil
    }

    /// The anchor for a chat that has none yet. Chats marked unread by hand (G-08) never reach here,
    /// which is why they show a badge and no band.
    private func noteFirstUnread(_ message: TaoChatMessage) {
        guard firstUnreadMessageIDByContact[message.contactID] == nil else { return }
        guard let anchor = unreadAnchorID(for: message) else { return }
        firstUnreadMessageIDByContact[message.contactID] = anchor
        // Recorded here and nowhere else: whether the unread run began with a **reply** is a fact
        // about the message that arrived, not about the root it is anchored to (a root that was
        // unread before anyone replied to it still reads "Unread Messages").
        firstUnreadIsThreadReplyByContact[message.contactID] = message.threadRootMessageID != nil
    }

    /// A root anchors itself; a thread reply anchors its root ("New Replies in a Thread", §4.7.6). A
    /// reply whose root is not in the local history anchors nothing rather than a row that is absent.
    func unreadAnchorID(for message: TaoChatMessage) -> UUID? {
        guard let rootID = message.threadRootMessageID else { return message.id }
        return messagesByContact[message.contactID, default: []]
            .first { $0.threadIdentifier == rootID }?
            .id
    }

    /// True when the unread run this band marks began with a **thread reply** — the band then reads
    /// "New Replies in a Thread" (§4.7.6). Read from the record `noteFirstUnread` made, never guessed
    /// from the anchor's current replies.
    func unreadSeparatorIsThreadReply(for contactID: String) -> Bool {
        guard unreadSeparators[contactID] != nil else { return false }
        return unreadSeparatorIsThreadReplyByContact[contactID] ?? false
    }

    // MARK: - Thread reply notices (§4.7.6 banner)

    /// A reply into a thread of the **open** chat counts no unread (G-09 suppresses the chat on
    /// screen) and moves no root the timeline follows, so without a notice it is invisible. One
    /// notice per thread records what arrived; the banner over the timeline and the badge on the
    /// thread link are drawn from it.
    private func noteThreadReplyNotice(for message: TaoChatMessage) {
        guard !message.isOutgoing, !message.isQuiet, let rootID = message.threadRootMessageID else { return }
        let messages = messagesByContact[message.contactID, default: []]
        // A reply whose root is not in the local history notices nothing, like the G-07 anchor.
        guard let root = messages.first(where: { $0.threadIdentifier == rootID }) else { return }
        // The thread on screen is being read exactly like the chat itself (the `isAppActive` rule
        // of `incrementUnreadIfNeeded`): a reply into it needs no notice.
        if isAppActive,
           selectedThreadRootMessageID == root.id || detachedThreadRootMessageID == root.id {
            return
        }
        var notices = threadReplyNoticesByContact[message.contactID, default: [:]]
        let updated = TaoThreadReplyNotice(
            count: (notices[rootID]?.count ?? 0) + 1,
            latestReplyID: message.id
        )
        guard notices[rootID] != updated else { return }
        notices[rootID] = updated
        threadReplyNoticesByContact[message.contactID] = notices
    }

    /// Opening a thread reads it, so its notice is gone — from the panel and the detached window
    /// alike.
    private func clearThreadReplyNotice(for root: TaoChatMessage) {
        guard let rootID = root.threadIdentifier,
              var notices = threadReplyNoticesByContact[root.contactID],
              notices[rootID] != nil else { return }
        notices[rootID] = nil
        threadReplyNoticesByContact[root.contactID] = notices.isEmpty ? nil : notices
    }

    /// The banner's tap: the freshest notice wins, its thread opens and the timeline scrolls to the
    /// root with the flash highlight (`consumeScrollTarget`), the panel landing on the newest
    /// replies on its own.
    func jumpToThreadNotice(contactID: String) {
        guard let notices = threadReplyNoticesByContact[contactID], !notices.isEmpty else { return }
        let messages = messagesByContact[contactID, default: []]
        // The freshest notice is the one whose latest reply is newest. A reply that no longer
        // resolves (history trimmed) ranks its notice last rather than blocking the jump.
        let freshest = notices.keys.max { first, second in
            let firstDate = messages.first { $0.id == notices[first]?.latestReplyID }?.timestamp ?? .distantPast
            let secondDate = messages.first { $0.id == notices[second]?.latestReplyID }?.timestamp ?? .distantPast
            return firstDate < secondDate
        }
        guard let rootID = freshest,
              let root = messages.first(where: { $0.threadIdentifier == rootID }) else { return }
        var remaining = notices
        remaining[rootID] = nil
        threadReplyNoticesByContact[contactID] = remaining.isEmpty ? nil : remaining
        jumpToThread(root)
    }

    /// The number the banner's badge shows: every thread's outstanding replies of this chat.
    func threadReplyNoticeCount(for contactID: String) -> Int {
        threadReplyNoticesByContact[contactID, default: [:]].values.reduce(0) { $0 + $1.count }
    }

    /// The accent badge on a thread link (§4.11): this root has replies nobody has seen.
    func hasThreadReplyNotice(for root: TaoChatMessage) -> Bool {
        guard let rootID = root.threadIdentifier else { return false }
        return threadReplyNoticesByContact[root.contactID]?[rootID] != nil
    }

    /// Chat › Jump to Latest / Jump to First Unread (§5.1.1). The timeline owns the scroll position,
    /// so the menu raises a request the open timeline consumes, exactly like the focus requests.
    var timelineJumpToLatestRequest = 0
    var timelineJumpToUnreadRequest = 0

    func requestJumpToLatest() {
        guard activeChatContact != nil else { return }
        timelineJumpToLatestRequest += 1
    }

    func requestJumpToFirstUnread() {
        guard let contactID = activeChatContact?.id, unreadSeparators[contactID] != nil else { return }
        timelineJumpToUnreadRequest += 1
    }

    // MARK: - Redesign G-36 (who reacted)

    /// The chips of one message in display order (design-spec §7.2 G-36, §4.13): count descending,
    /// then the quick-set order, then the emoji itself. Built once per row by the view that draws the
    /// chips, their tooltip, their VoiceOver label and their who-reacted menu.
    func reactionSummary(for message: TaoChatMessage) -> [TaoReactionSummary] {
        guard !message.reactions.isEmpty else { return [] }
        let counts = message.reactions.mapValues(\.count)
        let me = account?.accountID
        return TaoReactionOrder.sorted(counts, quickSet: TaoReactionEmoji.choices).compactMap { emoji in
            guard let reactors = message.reactions[emoji], !reactors.isEmpty else { return nil }
            let includesMe = me.map(reactors.contains) ?? false
            var names: [String] = []
            if includesMe {
                names.append(String(localized: "You", comment: "The user, in the list of who reacted"))
            }
            // In We a reactor is named as We names its authors (design-spec §4.17.1).
            let name: (String) -> String = TaoSharedChat.isShared(message.contactID) ? weAuthorName : reactorName(accountID:)
            names.append(
                contentsOf: reactors
                    .filter { $0 != me }
                    .map(name)
                    .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            )
            return TaoReactionSummary(
                emoji: emoji,
                count: reactors.count,
                reactorNames: names,
                includesMe: includesMe
            )
        }
    }

    /// A contact's display name, or the shortened account id for somebody who is not in the roster
    /// (a bot reaction from an account the user removed, a sibling device of a former contact).
    private func reactorName(accountID: String) -> String {
        contacts.first { $0.accountID == accountID || $0.id == accountID }?.displayName
            ?? shortAccount(accountID)
    }

    // MARK: - Redesign G-10 (bot typing in the list and the header)

    /// Contacts whose stream is currently running (design-spec §7.2 G-10). Memory only, and assigned
    /// only when it changes, so a poll cycle that carries no delta republishes nothing.
    private(set) var typingContactIDs: Set<String> = []
    @ObservationIgnored private var lastStreamActivityByContact: [String: Date] = [:]

    /// How long a stream may go without a delta before it is swept away.
    static let typingStaleAfter: TimeInterval = 60

    func isTyping(_ contactID: String) -> Bool {
        typingContactIDs.contains(contactID)
    }

    /// A stream anchor or delta arrived for this chat.
    fileprivate func markTyping(_ contactID: String, now: Date = Date()) {
        lastStreamActivityByContact[contactID] = now
        guard !typingContactIDs.contains(contactID) else { return }
        typingContactIDs.insert(contactID)
    }

    /// The stream finished (`done`), or the chat is gone.
    fileprivate func clearTyping(_ contactID: String) {
        lastStreamActivityByContact[contactID] = nil
        guard typingContactIDs.contains(contactID) else { return }
        typingContactIDs.remove(contactID)
    }

    /// Runs once per poll cycle: a stream that dies without a `done` stops claiming to type.
    func sweepStaleTyping(now: Date = Date()) {
        let stale = lastStreamActivityByContact
            .filter { now.timeIntervalSince($0.value) >= Self.typingStaleAfter }
            .map(\.key)
        guard !stale.isEmpty else { return }
        for contactID in stale {
            lastStreamActivityByContact[contactID] = nil
        }
        let updated = typingContactIDs.subtracting(stale)
        guard updated != typingContactIDs else { return }
        typingContactIDs = updated
    }

    // MARK: - Redesign G-17 (in-context errors, sync phase, activity log)

    /// How far the startup sync has got (design-spec §7.2 G-17), set beside the phase strings.
    private(set) var syncPhase: TaoSyncPhase = .starting

    /// The toast that is currently up, if any. Only `report(…)` sets it.
    private(set) var feedback: TaoFeedback?

    /// The last 100 status lines. A separate object on purpose (spec §7.1 rule 4).
    let activity = TaoActivityLog()

    /// The one auto-dismiss timer of the toast that is up (see `scheduleFeedbackDismissal`).
    @ObservationIgnored private var feedbackDismissTask: Task<Void, Never>?

    // MARK: - Redesign G-25 (one player at a time)

    /// The app's only audio player (design-spec §4.12). A separate object, like `activity`, because
    /// it publishes the elapsed time ten times a second (spec §7.1 rule 4).
    let playback = TaoAudioPlaybackController()

    /// Writes the status line and says what it is about, so that nobody has to read it back.
    func setStatus(_ text: String, _ kind: TaoStatusKind) {
        status = text
        statusKind = kind
    }

    fileprivate func setSyncPhase(_ phase: TaoSyncPhase) {
        guard syncPhase != phase else { return }
        syncPhase = phase
    }

    /// The one door for user-visible feedback (design-spec §4.21): it writes `status` — so the
    /// diagnostics and the Activity log are unchanged — **and** publishes a toast.
    ///
    /// Only paths the user started call this. Background loops (polling, startup sync, roster sync,
    /// retries, transcription, cache load/save, APNs) keep writing `status` alone, which is why
    /// "Inbox failed: …" can never toast once per poll cycle.
    func report(
        _ message: String,
        kind: TaoFeedback.Kind,
        contactID: String? = nil,
        displayText: String? = nil,
        action: TaoFeedback.Action? = nil
    ) {
        status = message
        let now = Date()
        // Coalescing (spec §4.21 "Identical messages within 60 s are coalesced"), scoped to the toast
        // that is still **on screen**: a repeat does not restart its timer or flash a second capsule,
        // but once the toast is gone (auto-dismissed after 2.5 s / 6 s, or clicked away) the same
        // message raises a fresh one. A user action always confirms itself — two refreshes half a
        // minute apart both answer — which a literal 60 s window would silently swallow. Unified with
        // iOS at S1 (requests-ios.md, I1 → S1 item 5); `TaoFeedback.coalescingWindow` is the ceiling.
        if let current = feedback,
           current.message == message,
           now.timeIntervalSince(current.date) < TaoFeedback.coalescingWindow {
            return
        }
        let item = TaoFeedback(
            kind: kind,
            message: message,
            displayText: displayText,
            contactID: contactID,
            action: action,
            date: now
        )
        feedback = item
        announce(item)
        scheduleFeedbackDismissal(item)
    }

    /// Dismisses one toast by id, so a stale timer cannot dismiss its successor.
    func dismissFeedback(_ id: UUID) {
        guard feedback?.id == id else { return }
        feedbackDismissTask?.cancel()
        feedbackDismissTask = nil
        feedback = nil
    }

    /// The auto-dismiss timer lives in the **model**, not in the toast view: the main window, the
    /// Thread window and the Settings window each host the same `feedback`, and a per-host `.task`
    /// gave one toast three timers and three VoiceOver announcements (S1 → M6 note in
    /// `requests-mac.md`; iOS has owned the timer in its model since I1).
    private func scheduleFeedbackDismissal(_ item: TaoFeedback) {
        feedbackDismissTask?.cancel()
        feedbackDismissTask = nil
        #if DEBUG
        // A demo launch exists to be photographed: a toast that disappears 2.5 s in is a toast the
        // shot never catches. Only DEBUG demo mode keeps it up; a click still dismisses it.
        if isDemoLaunch { return }
        #endif
        // While VoiceOver runs an error stays until it is dismissed (spec §4.21).
        if item.kind == .error, NSWorkspace.shared.isVoiceOverEnabled { return }
        feedbackDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(item.autoDismissDelay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.dismissFeedback(item.id)
        }
    }

    /// VoiceOver hears every toast, once per toast (spec §4.21). macOS plays no haptic.
    private func announce(_ item: TaoFeedback) {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        AccessibilityNotification.Announcement(item.text).post()
    }

    // MARK: - §6.1 polite announcements

    /// The last spoken announcement of either kind: §6.1 allows one per 3 s, so a burst of arriving
    /// messages does not talk over the chat the reader is in.
    @ObservationIgnored private var lastMessageAnnouncement = Date.distantPast
    private static let messageAnnouncementInterval: TimeInterval = 3

    /// "Mom: See you at 7" for a message that arrives in the chat that is open (§6.1). It lives in
    /// the model, not in the timeline, because the timeline's body re-runs on every poll and a view
    /// that speaks from `body` speaks whenever anything at all republishes (M3 → M6 note). Streaming
    /// deltas are silent; the end of a stream speaks below.
    private func announceIncomingIfNeeded(_ message: TaoChatMessage) {
        guard !message.isOutgoing, !message.isStreaming, !message.isQuiet, isAppActive else { return }
        guard let contact = activeChatContact, contact.id == message.contactID else { return }
        let speaker = message.authorAccountID.map(weAuthorName) ?? contact.displayName
        announce(
            String(
                localized: "\(speaker): \(message.previewText)",
                comment: "VoiceOver announcement of a message that arrived in the open chat"
            )
        )
    }

    /// "Weather replied" when a bot's streamed answer finishes in the open chat (§6.1).
    private func announceStreamEndIfNeeded(contactID: String) {
        guard isAppActive, let contact = activeChatContact, contact.id == contactID else { return }
        announce(
            String(
                localized: "\(contact.displayName) replied",
                comment: "VoiceOver announcement when a bot's streamed answer finishes"
            )
        )
    }

    /// The throttle both announcements share.
    private func announce(_ text: String) {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        let now = Date()
        guard now.timeIntervalSince(lastMessageAnnouncement) >= Self.messageAnnouncementInterval else { return }
        lastMessageAnnouncement = now
        AccessibilityNotification.Announcement(text).post()
    }

    // MARK: - Redesign G-09 (total unread, Dock badge, app activity)

    /// The Dock badge and the "read it when I come back" rule (design-spec §5.1.7, §7.2 G-09). The
    /// app delegate feeds it; nothing else writes it. True only while someone is at the Mac: the app
    /// in front, and no locked screen, sleeping display, screen saver, hidden window or two idle
    /// minutes (`TaoMacAttention`, docs/client-ui.md G-09 "Someone at the Mac").
    private(set) var isAppActive = true
    /// Whether the interface shows this account rather than another one of this Mac.
    private(set) var isAccountShown = true

    /// docs/client.md "Several accounts": the interface shows this account, or another. Leaving the
    /// screen is for the account what the app going away is for the only one.
    func setAccountShown(_ isShown: Bool, isAppInFront: Bool? = nil) {
        guard isShown != isAccountShown else { return }
        isAccountShown = isShown
        if isShown {
            guard isAppInFront ?? (launchEnvironment.isHermetic || NSApp?.isActive == true) else { return }
            applicationDidBecomeActive()
        } else {
            playback.stop()
            applicationDidResignActive()
        }
    }

    var accountName: String {
        displayName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? account.map { shortAccount($0.accountID) } ?? "TaoS"
    }

    var sessionTaskID: String { "\(scope.slot)-\(account?.accountID ?? "none")-\(deviceID)" }

    func open(_ url: URL) { handleIncomingURL(url) }

    /// The sum of every chat's unread count — the Dock badge, and the number N-03 asks for.
    var totalUnreadCount: Int {
        unreadCountsByContact.values.reduce(0, +) + systemFeedUnreadCount
    }

    /// What the Dock shows for a total: nothing at zero (§7.2 G-09). Pure, so the test can pin it
    /// without a Dock tile.
    nonisolated static func dockBadgeLabel(for total: Int) -> String? {
        total > 0 ? total.formatted() : nil
    }

    /// The badge is a side effect of the counts, gated so an unchanged poll cycle never repaints it.
    @ObservationIgnored private var lastPublishedBadgeCount = -1

    func publishTotalUnread(force: Bool) {
        if force { lastPublishedBadgeCount = -1 }
        updateDockBadge()
    }

    func updateDockBadge() {
        // The Dock shows the sum of every account's; a number another account published since makes
        // this one's memory of its own useless, so the tile itself is asked.
        let total = accountsHost?.totalUnread ?? totalUnreadCount
        guard total != lastPublishedBadgeCount || !launchEnvironment.isHermetic && accountsHost?.hasSeveral == true else { return }
        // A hermetic launch (the test host, a demo capture) shares the Dock with the owner's own
        // TaoS; it computes the label and stops there (plan §0.3).
        guard !launchEnvironment.isHermetic else {
            lastPublishedBadgeCount = total
            return
        }
        // The model is built in `App.init`, before `NSApplication` exists; the count is left
        // unpublished and `applicationDidBecomeActive` applies it once the Dock tile is there.
        guard let app = NSApp else { return }
        lastPublishedBadgeCount = total
        app.dockTile.badgeLabel = Self.dockBadgeLabel(for: total)
    }

    /// The app came forward, or someone came back to it: the chat on screen is being read again
    /// (§7.2 G-09), and its banners go.
    func applicationDidBecomeActive() {
        updateDockBadge()
        // An account that is not on screen receives, but nobody reads it.
        guard isAccountShown else { return }
        if !isAppActive { isAppActive = true }
        // docs/client.md "Frozen accounts": the foreground asks whether the account is back.
        if frozenNotice != nil {
            Task { [weak self] in await self?.checkFreeze() }
            return
        }
        if keysLeftOutNotice != nil || deviceKeyBoundNotice != nil { return }
        // docs/client.md "Contact Requests": coming back to the foreground refreshes them.
        Task { [weak self] in await self?.refreshContactRequestsAfterStartup() }
        // docs/client.md "We": so does the admin's list, which may have changed meanwhile.
        if account != nil {
            Task { [weak self] in await self?.refreshWe() }
        }
        guard let contact = activeChatContact else { return }
        // `markChatRead` captures this chat's first-unread anchor as its band (G-07) and clears the
        // delivered notifications of the thread, so the two halves of N-03 stay in one place.
        markChatRead(contact.id)
    }

    /// The app went away, or the person at it did: whatever is half-typed in the selected chat
    /// reaches disk now (G-05).
    func applicationDidResignActive() {
        // G-37: the coalesced snapshot write must not wait for a quit that may never come back.
        flushSnapshot()
        if isAppActive { isAppActive = false }
        guard let contactID = selectedContactID else { return }
        flushDraft(for: contactID)
    }

    // MARK: - Redesign G-14 (own profile)

    /// Settings › General commits the display name on Return or focus loss — **one** write and
    /// **one** broadcast, where the pre-redesign field persisted and re-broadcast on every keystroke
    /// behind an 800 ms debounce (UX-63, spec §7.2 G-14). A commit that changes nothing does nothing.
    func commitProfile(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != displayName else { return }
        displayName = trimmed
        persistSettings()
        // A pending avatar broadcast would send the same profile a moment later; this one covers it.
        profileBroadcastTask?.cancel()
        profileBroadcastTask = Task { [weak self] in
            await self?.broadcastProfileToRoster()
        }
    }

    // MARK: - Redesign G-28 / N-01…N-03 (notification routing)

    /// A notification for a sender the roster does not know yet. It is retried whenever the roster
    /// changes, for ten seconds (design-spec §3.8): the message that raised the banner is usually
    /// one poll cycle away from discovering its own contact (M-CONT-06).
    private struct TaoPendingNotificationRoute {
        var accountID: String
        var transportID: String?
        var deadline: Date
    }

    @ObservationIgnored private var pendingNotificationRoute: TaoPendingNotificationRoute?

    /// Whether a registered main window is key right now, fed by the app delegate's window registry
    /// (§3.8). A banner is only suppressed when the chat it belongs to is actually in front.
    private(set) var isMainWindowKey = true

    func setMainWindowKey(_ isKey: Bool) {
        isMainWindowKey = isKey
    }

    /// N-01: a notification was tapped. Selects that chat exactly as a click in the sidebar does and,
    /// when the notification names a message, scrolls to it — fetching the history around it first if
    /// it is not loaded, the same window `jumpToPin` uses (§3.8, §7.2 G-28).
    func openChat(accountID: String, messageTransportID: String?) {
        // docs/client.md "System messages": a system push opens the Server feed.
        if accountID == TaoSystemFeed.chatID {
            pendingNotificationRoute = nil
            selectedContactID = TaoSystemFeed.chatID
            return
        }
        guard let contact = contacts.first(where: { $0.accountID == accountID }) else {
            pendingNotificationRoute = TaoPendingNotificationRoute(
                accountID: accountID,
                transportID: messageTransportID,
                deadline: Date().addingTimeInterval(10)
            )
            report(String(localized: "Message from a new contact is still syncing.", comment: "Toast"), kind: .info)
            return
        }
        pendingNotificationRoute = nil
        selectedContactID = contact.id
        commitRosterSelection(contactID: contact.id)

        guard let messageTransportID else { return }
        if let message = message(transportID: messageTransportID, contactID: contact.id) {
            revealMessage(message, contactID: contact.id)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            // The chat is already open, which is the half the tap asked for; a failed "around" fetch
            // has no string in the §4.21 catalogue and stays in `status` through the request itself.
            guard await loadHistoryAround(transportMessageID: messageTransportID) == nil,
                  let message = message(transportID: messageTransportID, contactID: contact.id) else {
                return
            }
            revealMessage(message, contactID: contact.id)
        }
    }

    /// Called whenever the roster gains a contact: the banner that arrived before its sender existed
    /// gets its chat (§3.8). Nothing happens after ten seconds.
    private func retryPendingNotificationRouteIfPossible() {
        guard let route = pendingNotificationRoute else { return }
        guard route.deadline > Date() else {
            pendingNotificationRoute = nil
            return
        }
        guard contacts.contains(where: { $0.accountID == route.accountID }) else { return }
        pendingNotificationRoute = nil
        openChat(accountID: route.accountID, messageTransportID: route.transportID)
    }

    /// N-02: the banner of the chat the user is already looking at is suppressed; everything else is
    /// shown (§3.8). "Looking at" means the app is active, a registered main window is key, and that
    /// window's selection is this sender.
    func presentationOptions(forSender accountID: String) -> UNNotificationPresentationOptions {
        guard isAppActive,
              isMainWindowKey,
              let contact = activeChatContact,
              contact.accountID == accountID else {
            return [.banner, .list, .sound]
        }
        return []
    }

    /// N-03: reading a chat takes its delivered banners out of Notification Centre, this account's only.
    /// The centre is reached through a closure so the tests can watch it without a notification centre
    /// at all.
    @ObservationIgnored lazy var deliveredNotificationRemover: @MainActor (String) -> Void = { [scope] chatID in
        // The notification centre belongs to the real app; a hermetic launch shares its bundle id
        // with the owner's installed TaoS and never touches it (plan §0.3). The guard lives in the
        // default closure, not in `clearDeliveredNotifications`, so a test can replace the closure
        // and still watch that reading a chat asks for the withdrawal.
        guard !TaoClientLaunchEnvironment.current.isHermetic else { return }
        let notifications = TaoSpaceNotifications(scope)
        Task { await notifications.removeDelivered(chatID: chatID) }
    }

    func clearDeliveredNotifications(for contactID: String) {
        deliveredNotificationRemover(contactID)
    }

    /// A deleted message's banner leaves Notification Centre too (docs/protocol.md "Deleting
    /// Messages"): the push payload names it by its transport id (`message_id`). Reached through a
    /// closure for the same reason as `deliveredNotificationRemover`.
    @ObservationIgnored lazy var deliveredMessageNotificationRemover: @MainActor (Set<String>) -> Void = { [scope] transportIDs in
        guard !TaoClientLaunchEnvironment.current.isHermetic else { return }
        let notifications = TaoSpaceNotifications(scope)
        Task { await notifications.removeDelivered(messageIDs: transportIDs) }
    }

    /// The message a push payload's `message_id` names — roots and thread replies alike, because
    /// `messagesByContact` holds both. A transport id is what the server sends; a local copy of a
    /// message this device sent is found by its client id too.
    private func message(transportID: String, contactID: String) -> TaoChatMessage? {
        messagesByContact[contactID, default: []].first {
            $0.transportMessageID == transportID || $0.clientMessageID == transportID
        }
    }

    /// What Settings › General says under NOTIFICATIONS (§4.16.2). `nil` until it has been read once.
    private(set) var notificationAuthorization: UNAuthorizationStatus?

    func refreshNotificationAuthorization() async {
        // Hermetic launches never ask the notification centre anything (plan §0.3). Demo mode shows
        // the allowed state, which is what the screenshot of §4.16.2 is meant to illustrate.
        guard !launchEnvironment.isHermetic else {
            if isDemoLaunch, notificationAuthorization != .authorized {
                notificationAuthorization = .authorized
            }
            return
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        if notificationAuthorization != settings.authorizationStatus {
            notificationAuthorization = settings.authorizationStatus
        }
    }

    /// The one word Settings shows for the authorization state (§4.16.2).
    var notificationAuthorizationText: String {
        switch notificationAuthorization {
        case .authorized:
            return String(localized: "Allowed", comment: "Notification authorization in Settings")
        case .denied:
            return String(localized: "Not Allowed", comment: "Notification authorization in Settings")
        case .provisional:
            return String(localized: "Delivered Quietly", comment: "Notification authorization in Settings")
        case .notDetermined:
            return String(localized: "Not Requested Yet", comment: "Notification authorization in Settings")
        case .ephemeral, .some, .none:
            return String(localized: "Unknown", comment: "Notification authorization in Settings")
        }
    }

    // MARK: - Redesign G-29 (explicit no-chat)

    /// The chat the UI is actually showing — `selectedContactID` resolved **without** the
    /// `contacts.first` fallback of `selectedContact` (design-spec §7.2 G-29). Sending, unread
    /// suppression, ⌘R, ⌘V, drop and paste all read this, so nothing can act on a chat the user
    /// cannot see.
    var activeChatContact: TaoContact? {
        guard let selectedContactID else { return nil }
        return contacts.first { $0.id == selectedContactID }
    }

    /// The message with this local id, wherever it lives. The composer's edit accessory shows the
    /// original text of the message it is editing (§4.10 ④), and the thread composer needs its root.
    func message(localID: UUID) -> TaoChatMessage? {
        message(withID: localID)
    }

    // MARK: - Redesign G-16 (Contact Info data)

    /// Every photo this chat has exchanged, **newest first**, roots and thread replies together
    /// (design-spec §7.2 G-16). Read off the message-list cache, so a body that asks for it does not
    /// sort anything (plan §5.2 item 10).
    func sharedMedia(for contactID: String) -> [TaoChatMessage] {
        sharedItems(for: contactID) { !$0.albumItems.isEmpty }
    }

    /// Files — anything that is not a photo, a video message or a voice note.
    func sharedFiles(for contactID: String) -> [TaoChatMessage] {
        sharedItems(for: contactID) { !$0.documentFiles.isEmpty }
    }

    func voiceNotes(for contactID: String) -> [TaoChatMessage] {
        sharedItems(for: contactID) { $0.audio != nil }
    }

    private func sharedItems(
        for contactID: String,
        where predicate: (TaoChatMessage) -> Bool
    ) -> [TaoChatMessage] {
        messageListCache(for: contactID).allMessages.reversed().filter(predicate)
    }

    /// The contact's key fingerprint (design-spec §4.15): 8 groups of 4 hex characters on two lines.
    /// `nil` when the stored key is not decodable — Contact Info then hides the security section
    /// rather than showing a fingerprint nobody can compare.
    func keyFingerprint(for contactID: String) -> String? {
        guard let contact = contacts.first(where: { $0.id == contactID }) else { return nil }
        guard let keyData = try? Data(base64URL: contact.encryptionPublicKey) else { return nil }
        return TaoKeyFingerprint.format(keyData)
    }

    /// My own fingerprint, formatted the same way, for Settings › Account (M6) and for comparing.
    var ownKeyFingerprint: String? {
        guard let account, let keyData = try? Data(base64URL: account.encryptionPublicKey) else {
            return nil
        }
        return TaoKeyFingerprint.format(keyData)
    }

    /// The loaded message a pin points at, if the history around it is in memory. The pinned bar
    /// needs it for the preview thumbnail and for Unpin; `nil` means "not loaded here yet", which is
    /// what `jumpToPin` then fetches (§4.7.4).
    func pinnedMessage(_ pin: TaoPinnedMessage, contactID: String) -> TaoChatMessage? {
        message(matching: pin, contactID: contactID)
    }

    /// Contact Info's copy row (§4.15). Catalogue class E (§4.21): the row confirms with "Copied ✓"
    /// and the string reaches the Activity log — there is no toast, so this is not a `report(…)`.
    func copyAccountID(for contact: TaoContact) {
        copy(contact.accountID)
        status = String(localized: "Account ID copied.", comment: "Status line")
    }

    // MARK: - Redesign G-23 (open / preview / share / save) and G-24 (media viewer)

    /// The image-bearing messages of a chat in causal order, roots **and** thread replies (spec §7.2
    /// G-24). Quick Look pages through this list on the Mac; iOS uses it for the viewer's swipes.
    func mediaMessages(for contactID: String) -> [TaoChatMessage] {
        messageListCache(for: contactID).allMessages.filter { $0.image != nil }
    }

    /// Everything Quick Look can show from this chat, in causal order: photos, files and videos,
    /// roots and thread replies (spec §4.20 macOS).
    private func previewableMessages(for contactID: String) -> [TaoChatMessage] {
        messageListCache(for: contactID).allMessages.filter { $0.image != nil || $0.file != nil }
    }

    /// The temp file a Share, Quick Look or Open With needs, written **once per content hash** off
    /// the main actor (spec §7.2 G-23). Never called while a view or a menu is built.
    func temporaryFileURL(for file: TaoFileAttachment) async throws -> URL {
        if let blob = file.blob {
            return try await TaoAttachmentFileStore.shared.url(key: blob.fileID, filename: file.filename, expectedSize: blob.sizeBytes) { destination in
                try await self.writeRemoteAttachment(blob, to: destination)
            }
        }
        return try await TaoAttachmentFileStore.shared.url(for: file.data, filename: file.filename)
    }

    func temporaryFileURL(for image: TaoImageAttachment) async throws -> URL {
        let bytes: Data
        if let blob = image.blob { bytes = try await bytesForRemoteAttachment(blob) } else { bytes = image.data }
        return try await TaoAttachmentFileStore.shared.url(for: bytes, filename: image.filename)
    }

    func temporaryFileURL(for audio: TaoAudioAttachment) async throws -> URL {
        let bytes: Data
        if let blob = audio.blob { bytes = try await bytesForRemoteAttachment(blob) } else { bytes = audio.data }
        return try await TaoAttachmentFileStore.shared.url(for: bytes, filename: audio.filename)
    }

    /// The Quick Look window around one attachment: the clicked item plus up to **10 earlier and 9
    /// later** media/file messages of the chat, so the panel's arrow keys walk the conversation
    /// without materialising all of it (spec §4.20). One detached task writes them all; `selected` is
    /// guaranteed to be one of `urls`.
    func quickLookItems(
        around messageID: UUID,
        contactID: String
    ) async throws -> (urls: [URL], selected: URL) {
        let candidates = previewableMessages(for: contactID)
        guard let position = candidates.firstIndex(where: { $0.id == messageID }) else {
            throw TaoClientError.invalidFile
        }
        if let file = candidates[position].file, file.blob != nil {
            let selected = try await temporaryFileURL(for: file)
            return ([selected], selected)
        }
        if let image = candidates[position].image, image.blob != nil {
            let selected = try await temporaryFileURL(for: image)
            return ([selected], selected)
        }
        let lower = max(candidates.startIndex, position - Self.quickLookItemsBefore)
        let upper = min(candidates.endIndex, position + Self.quickLookItemsAfter + 1)
        let window = candidates[lower..<upper].compactMap { message -> (UUID, Data, String)? in
            if let image = message.image, image.blob == nil { return (message.id, image.data, image.filename) }
            if let file = message.file, file.blob == nil { return (message.id, file.data, file.filename) }
            return nil
        }
        let selectedIndex = window.firstIndex { $0.0 == messageID } ?? 0
        let urls = try await TaoAttachmentFileStore.shared.urls(for: window.map { ($0.1, $0.2) })
        guard urls.indices.contains(selectedIndex) else { throw TaoClientError.invalidFile }
        return (urls, urls[selectedIndex])
    }

    /// Spec §4.20: "the clicked item plus up to 10 earlier and 9 later".
    private static let quickLookItemsBefore = 10
    private static let quickLookItemsAfter = 9

    /// Called at launch: last run's preview files are temporary, not app state (§7.2 G-23). From
    /// then on this run's decrypted copies also go when the last Quick Look panel or player closes,
    /// and when TaoS quits (docs/client.md "Local store encryption"); a file handed to another app
    /// (Open With, a share service, the pasteboard) stays until the next launch.
    func purgeTemporaryAttachmentFiles() {
        TaoAttachmentFileStore.shared.purge()
        TaoVideoPlaybackFiles.purge()
        TaoTemporaryFileViewers.purge = {
            TaoAttachmentFileStore.shared.purgeDecrypted()
            TaoTemporaryFiles.remove(TaoVideoPlaybackFiles.directory, keeping: TaoTemporaryFileHandOver.paths())
        }
        guard !launchEnvironment.isHermetic, temporaryFilesQuitObserver == nil else { return }
        temporaryFilesQuitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { TaoTemporaryFileViewers.purge() }
        }
    }

    /// Context-menu item 11 "Open With Default App" (§4.14.2).
    func openAttachment(_ file: TaoFileAttachment) async {
        await openTemporaryFile { try await self.temporaryFileURL(for: file) }
    }

    func openAttachment(_ image: TaoImageAttachment) async {
        await openTemporaryFile { try await self.temporaryFileURL(for: image) }
    }

    private func openTemporaryFile(_ makeURL: () async throws -> URL) async {
        do {
            let url = try await makeURL()
            // Another app reads it from here on: it stays until the next launch.
            TaoTemporaryFileHandOver.keep([url])
            Self.applyQuarantineAttribute(to: url)
            if Self.opensInDefaultApp(url) {
                NSWorkspace.shared.open(url)
            } else {
                // docs/client.md "Files": anything but a picture, a recording, a film, a PDF or
                // plain text is shown in Finder, not handed to whatever app claims it (a page, an SVG,
                // a profile, an archive, a script).
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        } catch {
            report(Self.couldNotOpenTheFile, kind: .error)
        }
    }

    static let executableOrLauncherExtensions: Set<String> = [
        "app", "action", "applescript", "bash", "bundle", "command", "csh", "dmg", "dylib",
        "fileloc", "fish", "img", "inetloc", "iso", "jar", "jnlp", "kext", "ksh", "mpkg",
        "osascript", "pkg", "plugin", "prefpane", "qlgenerator", "scpt", "scptd", "sh",
        "sparsebundle", "sparseimage", "tcsh", "terminal", "tool", "url", "webloc", "workflow", "zsh"
    ]

    static func isExecutableOrLauncherFile(_ url: URL) -> Bool {
        executableOrLauncherExtensions.contains(url.pathExtension.lowercased())
    }

    /// Open's allow-list (docs/client.md "Files"): images, audio, video, PDF and plain text
    /// open in their default app; SVG, web pages, source code, scripts and every other type do not.
    static func opensInDefaultApp(_ url: URL) -> Bool {
        guard !isExecutableOrLauncherFile(url), let type = UTType(filenameExtension: url.pathExtension.lowercased()) else {
            return false
        }
        let refused: [UTType] = [.svg, .html, .sourceCode, .script, .executable, .xml]
        guard !refused.contains(where: { type.conforms(to: $0) }) else { return false }
        let allowed: [UTType] = [.image, .audio, .movie, .audiovisualContent, .pdf, .plainText]
        return allowed.contains { type.conforms(to: $0) }
    }

    /// Marks downloaded attachment temp files with macOS Gatekeeper quarantine before opening.
    private static func applyQuarantineAttribute(to url: URL) {
        let timestamp = String(format: "%08x", UInt32(Date().timeIntervalSince1970))
        let value = "0081;\(timestamp);TaoS;\(UUID().uuidString)"
        let data = Data(value.utf8)
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return }
            data.withUnsafeBytes { bytes in
                _ = setxattr(path, "com.apple.quarantine", bytes.baseAddress, bytes.count, 0, 0)
            }
        }
    }

    /// The one failure string of G-23 (spec §7.2): a user-initiated path, so it toasts.
    fileprivate static var couldNotOpenTheFile: String {
        String(localized: "Couldn't open the file.", comment: "Error when an attachment cannot be opened")
    }

    /// Context-menu item 12 "Save…" (§4.14.2). `NSSavePanel` needs the read-write entitlement of
    /// spec §7.0 item 4, which M4 turns on. Remote blobs stream directly to the chosen URL without
    /// buffering the full decrypted file in RAM.
    func saveAttachment(_ file: TaoFileAttachment) {
        if let blob = file.blob {
            let panel = NSSavePanel()
            if let contentType = file.contentType {
                panel.allowedContentTypes = [contentType]
            }
            panel.nameFieldStringValue = TaoAttachmentFileStore.sanitized(file.filename)
            panel.begin { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor in
                    guard let self else { return }
                    do {
                        try await self.writeRemoteAttachment(blob, to: url)
                        self.report(
                            String(localized: "Saved \(url.lastPathComponent).", comment: "Toast after saving an attachment"),
                            kind: .success
                        )
                    } catch {
                        self.report(
                            String(
                                localized: "Saving \(url.lastPathComponent) failed: \(error.localizedDescription)",
                                comment: "Toast when saving an attachment fails"
                            ),
                            kind: .error
                        )
                    }
                }
            }
            return
        }
        saveAttachmentData(file.data, filename: file.filename, contentType: file.contentType)
    }

    func saveImage(_ image: TaoImageAttachment) {
        Task { @MainActor in
            do {
                let bytes: Data
                if let blob = image.blob { bytes = try await bytesForRemoteAttachment(blob) } else { bytes = image.data }
                saveAttachmentData(bytes, filename: image.filename, contentType: UTType(mimeType: image.mimeType))
            } catch { report(Self.couldNotOpenTheFile, kind: .error) }
        }
    }

    func saveAudio(_ audio: TaoAudioAttachment) {
        Task { @MainActor in
            do {
                let bytes: Data
                if let blob = audio.blob { bytes = try await bytesForRemoteAttachment(blob) } else { bytes = audio.data }
                saveAttachmentData(bytes, filename: audio.filename, contentType: UTType(mimeType: audio.mimeType))
            } catch { report(Self.couldNotOpenTheFile, kind: .error) }
        }
    }

    private func saveAttachmentData(_ data: Data, filename: String, contentType: UTType?) {
        let panel = NSSavePanel()
        if let contentType {
            panel.allowedContentTypes = [contentType]
        }
        panel.nameFieldStringValue = TaoAttachmentFileStore.sanitized(filename)
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    try data.write(to: url, options: .atomic)
                    self?.report(
                        String(localized: "Saved \(url.lastPathComponent).", comment: "Toast after saving an attachment"),
                        kind: .success
                    )
                } catch {
                    self?.report(
                        String(
                            localized: "Saving \(url.lastPathComponent) failed: \(error.localizedDescription)",
                            comment: "Toast when saving an attachment fails"
                        ),
                        kind: .error
                    )
                }
            }
        }
    }

    /// G-25: play or pause one voice note through the app's single player, on the Settings speaker.
    /// The views never touch `AVAudioPlayer` themselves (plan §3.2 M4 code check).
    func toggleVoicePlayback(_ audio: TaoAudioAttachment, messageID: UUID, contactID: String) {
        if let blob = audio.blob {
            Task { @MainActor in
                do {
                    let bytes = try await bytesForRemoteAttachment(blob)
                    toggleVoicePlayback(audio.resolved(with: bytes), messageID: messageID, contactID: contactID)
                } catch { report(Self.couldNotOpenTheFile, kind: .error, contactID: contactID) }
            }
            return
        }
        playback.outputDeviceID = selectedAudioOutputDeviceID.nilIfEmpty
        playback.toggle(messageID: messageID, contactID: contactID, data: audio.data)
    }
}

/// Writes attachment bytes into the sandbox container's temp directory so Quick Look, Share and
/// "Open With Default App" have a real file to work with (spec §4.20, §7.2 G-23).
///
/// `…/TaoSAttachments/<sha256-prefix>/<sanitized filename>`: the hash prefix is the directory, so two
/// files with the same name never collide and the same bytes are written **once**. Writing happens in
/// a detached task — never on the main actor, and never while a view or menu is built.
nonisolated final class TaoAttachmentFileStore: @unchecked Sendable {
    static let shared = TaoAttachmentFileStore()

    /// The folder name of spec §7.2 G-23.
    static let directoryName = "TaoSAttachments"
    /// How much of the SHA-256 names the directory (16 hex characters is already collision-free at
    /// family scale and keeps the path short).
    static let hashPrefixLength = 16

    private let lock = NSLock()
    private var known: [String: URL] = [:]
    private var didPurge = false
    private let folder: URL?

    /// `folder` instead of the shared one: a test whose files no other test's viewer takes away.
    init(folder: URL? = nil) { self.folder = folder }

    /// `…/TaoSAttachments/<scope>/`, where the scope is the bundle id — plus `.hermetic` for a demo
    /// or test launch. Both of those are **unsandboxed** (`CODE_SIGNING_ALLOWED=NO`), so
    /// `temporaryDirectory` is the shared per-user `$TMPDIR`, and a hermetic launch's `purge()` used
    /// to delete the files the owner's own build had staged for Quick Look, Share and Open With
    /// (final audit). The bundle id alone is not enough: the XCTest host **is** the app bundle id,
    /// so only the hermetic suffix separates a test run from the owner's running app.
    var root: URL {
        if let folder { return folder }
        var scope = Bundle.main.bundleIdentifier ?? "TaoS"
        if TaoClientLaunchEnvironment.current.isHermetic {
            scope += ".hermetic"
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent(Self.directoryName, isDirectory: true)
            .appendingPathComponent(scope, isDirectory: true)
    }

    /// One file. Cached by content hash: a second call for the same bytes does not rewrite anything.
    func url(for data: Data, filename: String) async throws -> URL {
        try await urls(for: [(data, filename)])[0]
    }

    /// Streams a remote blob to a cached temporary path keyed by `key`, avoiding full-file RAM buffering.
    func url(key: String, filename: String, expectedSize: Int, write: (URL) async throws -> Void) async throws -> URL {
        let safeName = Self.sanitized(filename)
        let prefix = String(SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined().prefix(Self.hashPrefixLength))
        let cacheKey = "\(prefix)/\(safeName)"
        let existing: URL? = lock.withLock { known[cacheKey] }
        if let existing, (try? existing.resourceValues(forKeys: [.fileSizeKey]))?.fileSize == expectedSize {
            return existing
        }
        let destination = root
            .appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent(safeName)
        if (try? destination.resourceValues(forKeys: [.fileSizeKey]))?.fileSize != expectedSize {
            try await write(destination)
        }
        lock.withLock { known[cacheKey] = destination }
        return destination
    }

    /// A whole Quick Look window in **one** detached task (spec §4.20).
    func urls(for items: [(data: Data, filename: String)]) async throws -> [URL] {
        guard !items.isEmpty else { return [] }
        let store = self
        return try await Task.detached(priority: .userInitiated) {
            try items.map { try store.write($0.data, filename: $0.filename) }
        }.value
    }

    /// This run's decrypted copies, when the last viewer closes and at quit — except the files
    /// handed to another app or the pasteboard (`TaoTemporaryFileHandOver`).
    func purgeDecrypted() {
        lock.withLock { known.removeAll() }
        TaoTemporaryFiles.remove(root, keeping: TaoTemporaryFileHandOver.paths())
    }

    /// Removes everything written by earlier runs. Called **once per process**, at launch (§7.2
    /// G-23) — the model's `init` calls it, and a process that builds more than one model (the unit
    /// tests do) must not delete files the first one is still handing out.
    ///
    /// The directory is renamed out of the way synchronously — an O(1) rename, so launch does not
    /// wait on a recursive delete — and the tree is thrown away in the background. Deleting in the
    /// background *without* the rename raced with the first write of the new run.
    func purge() {
        lock.lock()
        let alreadyPurged = didPurge
        didPurge = true
        known.removeAll()
        lock.unlock()
        guard !alreadyPurged else { return }

        let root = self.root
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        // Beside `TaoSAttachments`, not inside this bundle's own subdirectory of it.
        let trash = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.directoryName)-purge-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.moveItem(at: root, to: trash)) != nil else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: trash)
        }
    }

    /// A filename that is safe as a single path component: no separators, no colon, no leading dot,
    /// and never empty (spec §7.2 G-23 "sanitized filename").
    static func sanitized(_ filename: String) -> String {
        let component = filename.split(separator: "/").last.map(String.init) ?? filename
        var cleaned = String(component.unicodeScalars.map { scalar -> Character in
            if scalar == "/" || scalar == "\\" || scalar == ":" || scalar.properties.isDefaultIgnorableCodePoint {
                return "-"
            }
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return "-"
            }
            return Character(scalar)
        })
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count > 120 {
            cleaned = String(cleaned.prefix(120))
        }
        return cleaned.isEmpty ? "attachment" : cleaned
    }

    private func write(_ data: Data, filename: String) throws -> URL {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let folder = String(digest.prefix(Self.hashPrefixLength))
        let name = Self.sanitized(filename)
        let key = "\(folder)/\(name)"

        lock.lock()
        let cached = known[key]
        lock.unlock()
        if let cached, FileManager.default.fileExists(atPath: cached.path) {
            return cached
        }

        let directory = root.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try data.write(to: url, options: .atomic)
        }
        lock.lock()
        known[key] = url
        lock.unlock()
        return url
    }
}

/// One row of the sidebar's Requests section (docs/client.md "Contact Requests", spec §4.3.2): the
/// contact accepting would add — the account's profile name, else "Contact <short id>", and its
/// avatar — and whether an answer is in flight.
struct TaoContactRequest: Identifiable, Equatable {
    var contact: TaoContact
    var isAnswering = false

    var id: String { contact.accountID }
}

/// docs/protocol.md "Account Transfer QR" ("Confirmation"): a transfer that would change the account,
/// its keys or its server on this Mac — or a link opened with no account here — held until the person
/// answers. Its question (`TaoAccountTransfer.Question`) names the account and the server's host.
struct TaoAccountReplacementRequest: Identifiable, Equatable {
    /// Where the question is asked: the main window for an opened link, Settings for a read QR.
    enum Origin: Equatable {
        case link
        case settings
    }

    let id = UUID()
    /// The transfer payload, imported only on Replace / Continue.
    let payload: String
    let question: TaoAccountTransfer.Question
    let origin: Origin

    var title: String { question.title }
    var message: String { question.message }
}

struct TaoContact: Identifiable, Hashable {
    var accountID: String
    var displayName: String
    var encryptionPublicKey: String
    var avatar: TaoImageAttachment? {
        // Any other avatar (an IAM's, a bundle's) is not the one `avatarSource` describes.
        didSet { avatarSource = nil }
    }
    var kind: TaoContactKind
    /// The digest of the avatar the roster sent (`taoRosterAvatarSource`), when `avatar` was made
    /// from it: a roster sync that sends the same picture again reuses `avatar` as it is.
    var avatarSource: String?
    /// The contact's video avatar as the broker advertises it (docs/protocol.md "Video avatars");
    /// the file itself sits in `TaoAvatarVideoCache` once fetched.
    var avatarVideo: TaoAvatarVideoReference?
    /// The account's signing key as the roster, a bundle or its public profile gave it: what the
    /// signature of an envelope from this contact is checked under (docs/client.md "Message
    /// authenticity"). Optional: a snapshot written before it has none, and the next roster sync
    /// records it.
    var signingPublicKey: String?
    /// docs/client.md "Key pinning and the safety code": the key bundle last verified for the pinned
    /// keys; nil for an account that has none yet.
    var keyBundle: TaoKeyBundlePayload?
    /// Keys the broker offered that differ from the pinned ones, held aside until the person compares
    /// the safety code or accepts them. Sending is paused while this is set.
    var pendingKeys: TaoKeyPinning.Pending?
    /// When the person compared the safety code and marked the contact verified; local to this Mac,
    /// dropped with a new key.
    var keysVerifiedAt: Date?
    /// docs/client.md "Key rotation": when the contact last reissued its keys along its chain; the
    /// chat shows a note until the person dismisses it or compares the code again.
    var keysReissuedAt: Date?
    /// docs/protocol.md "Account trust", as the roster or `GET /v1/accounts/{id}` last said it. Nil
    /// until one of them did (a bundle, an IAM or a card says nothing about it, so `upsertContact`
    /// keeps what was known), and nil reads as `e2e`.
    var trust: TaoAccountTrust?
    /// docs/protocol.md `accepts_calls`, as the roster or `GET /v1/accounts/{id}` last said it: a bot
    /// gets the call button only when it is true. Nil until one of them did, and nil reads as false.
    var acceptsCalls: Bool?
    /// docs/client.md "Technical accounts": one of the server's own accounts, as the roster or
    /// `GET /v1/accounts/{id}` last said it. Every roster pull sets it again, so an account that
    /// loses the mark is an ordinary contact; nil until one of them did, and nil reads as false.
    /// Read it through `isTechnical`.
    var technical: Bool?
    /// docs/protocol.md "Notification sounds": the sound this contact knocks with, as the roster or
    /// `GET /v1/accounts/{id}` last said it. Nil until one of them did; read it through
    /// `notificationSoundID`. The Mac's notifications sound as the broker's push says, so this is
    /// kept for parity with the other clients.
    var notificationSound: String?

    var id: String { accountID }

    fileprivate init(
        accountID: String,
        displayName: String,
        encryptionPublicKey: String,
        avatar: TaoImageAttachment?,
        kind: TaoContactKind,
        avatarSource: String? = nil,
        avatarVideo: TaoAvatarVideoReference? = nil,
        signingPublicKey: String? = nil,
        keyBundle: TaoKeyBundlePayload? = nil,
        trust: TaoAccountTrust? = nil,
        acceptsCalls: Bool? = nil,
        technical: Bool? = nil,
        notificationSound: String? = nil
    ) {
        self.accountID = accountID
        self.displayName = displayName
        self.encryptionPublicKey = encryptionPublicKey
        self.avatar = avatar
        self.kind = kind
        self.avatarSource = avatar == nil ? nil : avatarSource
        self.avatarVideo = avatar == nil ? nil : avatarVideo?.validated
        self.signingPublicKey = signingPublicKey?.nilIfEmpty
        self.keyBundle = keyBundle
        self.trust = trust
        self.acceptsCalls = acceptsCalls
        self.technical = technical
        self.notificationSound = notificationSound
    }

    @MainActor
    fileprivate init(snapshot: TaoContactSnapshot) throws {
        self.accountID = snapshot.accountID
        self.displayName = snapshot.displayName
        self.encryptionPublicKey = snapshot.encryptionPublicKey
        self.signingPublicKey = snapshot.signingPublicKey?.nilIfEmpty
        self.keyBundle = snapshot.keyBundle
        self.pendingKeys = snapshot.pendingKeys
        self.keysVerifiedAt = snapshot.keysVerifiedAt
        self.keysReissuedAt = snapshot.keysReissuedAt
        // A snapshot from before `trust` has none, which reads as e2e until the next roster sync.
        self.trust = snapshot.trust
        self.acceptsCalls = snapshot.acceptsCalls
        self.technical = snapshot.technical
        self.notificationSound = snapshot.notificationSound
        self.avatar = try snapshot.avatar.map(TaoImageAttachment.init(payload:))
        self.kind = snapshot.kind == "person" ? .person : .bot
        self.avatarSource = avatar == nil ? nil : snapshot.avatarSource
        self.avatarVideo = avatar == nil ? nil : snapshot.avatarVideo?.validated
    }
}

extension TaoContact {
    /// G-13 (macOS part): the one question every row, header and directory section asks.
    var isBot: Bool {
        kind == .bot
    }

    /// The catalog sound this contact's messages knock with (docs/protocol.md "Notification sounds").
    var notificationSoundID: String {
        TaoNotificationSound.id(for: notificationSound, isBot: isBot)
    }

    /// docs/protocol.md "Account trust": one of the broker's server-trusted bots — the server's
    /// operator reads what is sent to it. Contact Info and the chat header say so, and a secret
    /// answer to it asks first.
    var isServerTrusted: Bool {
        trust == .server
    }

    /// docs/client.md "Technical accounts": the server's own machinery, never listed as a contact
    /// (Contacts, the pickers, counts, the onboarding check, card suggestions); its chat shows in
    /// the chat list only while it holds a message. Its keys, subscription and Mini Apps stay.
    var isTechnical: Bool {
        technical == true
    }

    /// The conversation of We, the server's shared chat (docs/client.md "We"). It sits in `contacts`
    /// as Saved Messages does — while the account is in We or keeps We messages — but it is no
    /// account: no roster entry, IAM, presence, pins, Contact Info or directory row.
    static var we: TaoContact {
        TaoContact(
            accountID: TaoWe.chatID,
            displayName: TaoWe.displayName,
            encryptionPublicKey: "",
            avatar: nil,
            kind: .person
        )
    }

    var isWe: Bool {
        accountID == TaoWe.chatID
    }

    /// G-32: the initials of a contact without a photo, with the short account id as the fallback —
    /// the iOS rule, now on the Mac too (`TaoUIInitials`, design-spec §2.2).
    var initials: String {
        TaoUIInitials.make(displayName: displayName, fallback: shortAccount(accountID))
    }
}

enum TaoContactKind: Hashable {
    case bot
    case person

    var systemImage: String {
        switch self {
        case .bot:
            "cpu"
        case .person:
            "person.crop.circle"
        }
    }
}

struct TaoAudioDevice: Identifiable, Hashable {
    var id: String
    var name: String
}

private nonisolated final class TaoAudioCaptureRecorder: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioFileOutput()
    private let url: URL
    private var finishContinuation: CheckedContinuation<URL, Error>?

    init(inputDeviceID: String?) throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("taos-voice-\(UUID().uuidString)")
            .appendingPathExtension("m4a")
        super.init()

        let device = try Self.captureDevice(id: inputDeviceID)
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw TaoClientError.invalidAudio
        }
        session.addInput(input)
        session.addOutput(output)
    }

    func start() throws {
        session.startRunning()
        output.startRecording(to: url, outputFileType: .m4a, recordingDelegate: self)
    }

    func stop() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            finishContinuation = continuation
            if output.isRecording {
                output.stopRecording()
            } else {
                self.session.stopRunning()
                finishContinuation = nil
                continuation.resume(returning: url)
            }
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        session.stopRunning()
        guard let finishContinuation else { return }
        self.finishContinuation = nil
        if let error, !Self.recordingFinishedSuccessfully(error: error, url: outputFileURL) {
            finishContinuation.resume(throwing: error)
        } else {
            finishContinuation.resume(returning: outputFileURL)
        }
    }

    private static func recordingFinishedSuccessfully(error: Error, url: URL) -> Bool {
        let nsError = error as NSError
        if let finished = nsError.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool, finished {
            return true
        }

        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else {
            return false
        }
        return size.intValue > 0
    }

    private static func captureDevice(id: String?) throws -> AVCaptureDevice {
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        ).devices

        if let id, let device = devices.first(where: { $0.uniqueID == id }) {
            return device
        }
        if let device = AVCaptureDevice.default(for: .audio) {
            return device
        }
        throw TaoClientError.invalidAudio
    }
}

/// One thread's outstanding replies (§4.7.6): how many arrived while nobody was reading the
/// thread, and the local id of the newest one — the banner's freshness order and the link badge
/// read from this. Persisted inside `thread_reply_notices_by_contact` (Optional, §7.1 rule 2).
struct TaoThreadReplyNotice: Codable, Equatable {
    var count: Int
    var latestReplyID: UUID

    enum CodingKeys: String, CodingKey {
        case count
        case latestReplyID = "latest_reply_id"
    }
}

struct TaoChatMessage: Identifiable, Hashable {
    var id = UUID()
    var contactID: String
    var text: String
    var image: TaoImageAttachment?
    var audio: TaoAudioAttachment?
    var file: TaoFileAttachment? = nil
    /// The photos and files past the first of each kind: one message carries up to
    /// `TaoAttachmentLimit.perMessage` attachments (docs/protocol.md "Several attachments").
    /// `image` and `file` stay the first of their kind, so every one-attachment path is unchanged;
    /// the album, the uploads, the snapshot and forwarding read these too.
    var extraImages: [TaoImageAttachment] = []
    var extraFiles: [TaoFileAttachment] = []
    var isOutgoing: Bool
    var timestamp = Date()
    var sortSequence: Int?
    var streamPosition: TaoStreamPosition? = nil
    var deliveryState: TaoMessageDeliveryState = .sent
    var outboundText: String?
    var outboundButton: TaoButtonReplyPayload?
    var areButtonsDisabled = false
    var transportMessageID: String?
    var threadRootMessageID: String?
    var hasThreadReplies = false
    // Stable author-generated id used to target reactions, edits, read receipts, and stream deltas.
    var clientMessageID: String?
    // emoji -> set of reactor account ids.
    var reactions: [String: Set<String>] = [:]
    var isEdited = false
    // account ids that have reported reading this (outgoing) message.
    var readBy: Set<String> = []
    var isStreaming = false
    /// A bot's `quiet` message (docs/protocol.md): something the person already saw elsewhere. It is
    /// shown as usual but counts no unread, raises no notice or announcement and never auto-plays.
    /// Set only when the peer is a roster bot. Transient like `isStreaming`: everything it silences
    /// happens on arrival.
    var isQuiet = false
    /// Set when this row is a forwarded copy: who wrote it first (§4.8.11).
    var forwardedFrom: TaoForwardOrigin?
    /// The message this one quotes (`reply_to`, docs/client.md "Replies"): the quote block at the top
    /// of the bubble. Persisted; an edit keeps it, a forward drops it.
    var replyTo: TaoReplyReference? = nil
    /// Where the message was written when that was not this messenger (§4.8.12): the caption under
    /// the bubble. Persisted.
    var origin: TaoMessageOrigin?
    /// A bot's `tao-silence-secret-request` becomes a bubble whose `text` is the prompt, plus a
    /// "Enter secret" button; the answer leaves as a `tao-silence-secret-response`, which never
    /// becomes a message at all.
    var secretRequest: TaoSecretRequestInfo?
    /// Who wrote an incoming message of We, the server's shared chat (`TaoWe`): there the chat is not
    /// the author. nil everywhere else. Persisted.
    var authorAccountID: String? = nil
    /// A shared account (docs/protocol.md "Contact Cards"): the bubble shows it with Message / Add
    /// (§4.9). Persisted.
    var contactCard: TaoContactCard? = nil
    /// A shared point (docs/protocol.md "Locations"): the bubble shows it as a map card. A location
    /// has no caption, so its `text` is empty; the fallback line is written again from this whenever
    /// it is sent. Persisted.
    var location: TaoLocation? = nil
    /// A bot's summary of a call it answered (docs/protocol.md "The call summary"): the bubble shows
    /// it as a card with the call's length and chips for what was shown. Persisted.
    var callSummary: TaoCallSummary? = nil
    /// docs/group-chats.md §5.4: whom a group message was addressed to (`addressed_to`): what the
    /// bot's thread and its history package are told by.
    var addressedTo: [String] = []
    /// What this message remembers of its edits, reactions and stream, so a replayed or older
    /// update changes nothing (docs/protocol.md). Persisted; nil until one arrives.
    var updateOrder: TaoMessageUpdateOrder? = nil
    fileprivate var presentationCache: TaoMessagePresentationCache?
    var threadReplyCount = 0

    var threadIdentifier: String? {
        // Must match targetMessageID and the thread_root_id senders/bots set (the stable client id,
        // falling back to the transport id). Using transportMessageID alone meant a reply rooted at a
        // message's client id never linked to it — the root showed no reply count and the reply, hidden
        // from the main timeline, was invisible.
        clientMessageID ?? transportMessageID
    }

    var canStartThread: Bool {
        threadRootMessageID == nil && threadIdentifier != nil
    }

    /// Every photo of the message, the first one included.
    var images: [TaoImageAttachment] {
        (image.map { [$0] } ?? []) + extraImages
    }

    /// Every file of the message — videos and documents — the first one included.
    var files: [TaoFileAttachment] {
        (file.map { [$0] } ?? []) + extraFiles
    }

    /// The photos and videos the bubble draws as one album (docs/client-ui.md §4.9 "Album"): the
    /// photos first, then the videos.
    var albumItems: [TaoAlbumItem] {
        images.map(TaoAlbumItem.image) + files.filter(\.isVideoMessage).map(TaoAlbumItem.video)
    }

    /// The files drawn as chips under the album: everything that is not a video message.
    var documentFiles: [TaoFileAttachment] {
        files.filter { !$0.isVideoMessage }
    }

    // The id reactions/edits/receipts reference: the stable client id, or the transport id otherwise.
    var targetMessageID: String? {
        clientMessageID ?? transportMessageID
    }

    var isRead: Bool {
        !readBy.isEmpty
    }

    /// The one-line description of a message used by the pinned bar, the bubble's VoiceOver sentence
    /// and the chat rotors. Unified with iOS at S1: the same words on both platforms (§4.3.1 / §4.9
    /// vocabulary — "Photo", "Voice message", "File" — where the Mac used to say "Image" / "Audio",
    /// and no raw "## " from a markdown answer). The "You: " prefix is **not** added here: every
    /// caller that wants it (the chat row) adds it, and the bubble sentence already opens with
    /// "Outgoing message".
    var previewText: String {
        if let location {
            return location.previewText
        }
        let visibleText = TaoPreviewText.plain(parsedMessage.text)
        if !visibleText.isEmpty {
            return visibleText
        }
        if image != nil {
            return String(localized: "Photo", comment: "Preview of an image message with no text")
        }
        if audio != nil {
            return String(localized: "Voice message", comment: "Preview of a voice message with no text")
        }
        if let file {
            return file.isVideo
                ? String(localized: "Video", comment: "Preview of a video message with no text")
                : String(localized: "File", comment: "Preview of a file message with no text")
        }
        if let contactCard {
            return String(localized: "Contact: \(contactCard.name)", comment: "Preview of a contact card with no text")
        }
        if isStreaming {
            return String(localized: "typing…", comment: "Preview of an answer that is still streaming")
        }
        return String(localized: "Message", comment: "Preview of a message with no text and no attachment")
    }

    /// Read many times per body pass (the bubble, its menu, its VoiceOver sentence), so the parse is
    /// memoised per text: a chat of long bot answers used to re-parse every visible message on every
    /// publish (G-37).
    var parsedMessage: TaoParsedMessage {
        if let presentationCache,
           presentationCache.sourceText == text {
            return presentationCache.parsedMessage
        }
        return TaoParsedMessageMemo.parsed(text)
    }

    /// The chat-row preview (design-spec §4.3.1, **Changed**: the labels are now the iOS wording,
    /// unified across the two platforms, and there is no account-id fallback any more).
    ///
    /// Text wins when there is any; an attachment without a caption reads by kind, with the caption
    /// appended after " · "; an empty streaming reply reads "typing…" (it used to return nil, which
    /// showed the account id); anything else visible-less reads "Message". The pending state is no
    /// longer spelled "Sending..." here — the row draws the clock glyph of `TaoDeliveryGlyph`.
    var rosterPreviewText: String? {
        let visibleText = TaoPreviewText.plain(parsedMessage.text)
        if let label = attachmentPreviewLabel {
            return visibleText.isEmpty ? label : "\(label) · \(visibleText)"
        }
        if !visibleText.isEmpty {
            return visibleText
        }
        if isStreaming {
            return String(localized: "typing…", comment: "Chat row preview of a bot that is streaming a reply")
        }
        return String(localized: "Message", comment: "Chat row preview of a message with no text and no attachment")
    }

    /// "Photo" / "Voice message 0:07" / "Video" / "File · Tickets.pdf" — the unified attachment
    /// wording of §4.3.1, with the voice length appended since M4 (G-25).
    private var attachmentPreviewLabel: String? {
        if image != nil {
            return String(localized: "Photo", comment: "Chat row preview of an image message")
        }
        if let audio {
            guard let length = audio.durationDescription else {
                return String(localized: "Voice message", comment: "Chat row preview of a voice message")
            }
            return String(
                localized: "Voice message \(length)",
                comment: "Chat row preview of a voice message, with its length"
            )
        }
        if let file {
            if file.isVideo {
                return String(localized: "Video", comment: "Chat row preview of a video message")
            }
            return String(
                localized: "File · \(file.filename)",
                comment: "Chat row preview of a file message, with its filename"
            )
        }
        if let contactCard {
            return String(
                localized: "Contact: \(contactCard.name)",
                comment: "Chat row preview of a contact card, with the contact's name"
            )
        }
        if let location {
            return location.previewText
        }
        return nil
    }

    var threadSummary: String? {
        guard threadReplyCount > 0 else { return nil }
        return TaoUIThreadsList.replySummary(threadReplyCount)
    }

}

private struct TaoMessageListCache {
    var rootMessages: [TaoChatMessage]
    var threadMessagesByRootID: [String: [TaoChatMessage]]
    var lastMessagePreview: String?
    /// The causal last message, thread replies included (G-01): the chat row renders it and the
    /// chat-list order sorts by its timestamp.
    var lastMessage: TaoChatMessage?
    /// Every message of the chat in causal order, thread replies included — the list Contact Info's
    /// shared items are filtered from (G-16), so no view ever sorts messages in its body.
    var allMessages: [TaoChatMessage]
    /// `allMessages` by client and transport id: what a quote finds its message by.
    private var indexByTargetID: [String: Int] = [:]

    func message(withTargetID id: String) -> TaoChatMessage? {
        indexByTargetID[id].map { allMessages[$0] }
    }

    @MainActor
    init(messages: [TaoChatMessage]) {
        let sortedMessages = taoOrderedByCausalSequence(
            messages,
            sequence: \.sortSequence,
            timestamp: \.timestamp,
            identifier: { $0.id.uuidString }
        )
        var replyCountsByRootID: [String: Int] = [:]
        var threadMessagesByRootID: [String: [TaoChatMessage]] = [:]
        for message in sortedMessages {
            guard let rootID = message.threadRootMessageID else { continue }
            replyCountsByRootID[rootID, default: 0] += 1
            threadMessagesByRootID[rootID, default: []].append(message)
        }

        self.rootMessages = sortedMessages.compactMap { message in
            guard message.threadRootMessageID == nil else { return nil }
            let replyCount = message.threadIdentifier.flatMap { replyCountsByRootID[$0] } ?? 0
            guard message.hasThreadReplies != (replyCount > 0) || message.threadReplyCount != replyCount else {
                return message
            }
            var updated = message
            updated.hasThreadReplies = replyCount > 0
            updated.threadReplyCount = replyCount
            return updated
        }
        self.threadMessagesByRootID = threadMessagesByRootID
        self.lastMessagePreview = sortedMessages.last?.rosterPreviewText
        self.lastMessage = sortedMessages.last
        self.allMessages = sortedMessages
        for (index, message) in sortedMessages.enumerated() {
            if let id = message.transportMessageID { indexByTargetID[id] = index }
            if let id = message.clientMessageID { indexByTargetID[id] = index }
        }
    }
}

private nonisolated struct TaoMessagePresentationCache: Codable, Hashable {
    var sourceText: String
    var visibleText: String
    var buttons: [TaoButtonReplyPayload]

    enum CodingKeys: String, CodingKey {
        case sourceText = "source_text"
        case visibleText = "visible_text"
        case buttons
    }

    @MainActor
    init(message: TaoChatMessage) {
        let parsed = TaoParsedMessage.parse(message.text)
        self.sourceText = message.text
        self.visibleText = parsed.text
        self.buttons = parsed.buttons.map(\.payload)
    }

    var parsedMessage: TaoParsedMessage {
        TaoParsedMessage(
            text: visibleText,
            buttons: buttons.map(TaoMessageButton.init(payload:))
        )
    }
}

/// One markdown parse per distinct message text, shared by every reader of it (G-37). The twin of
/// `TaoIOSParsedMessageMemo`: keyed by the text's hash with the text kept beside it, so a collision
/// cannot show the wrong message.
nonisolated enum TaoParsedMessageMemo {
    private final class Entry {
        let text: String
        let parsed: TaoParsedMessage

        init(text: String, parsed: TaoParsedMessage) {
            self.text = text
            self.parsed = parsed
        }
    }

    private static let cache: NSCache<NSNumber, Entry> = {
        let cache = NSCache<NSNumber, Entry>()
        cache.countLimit = 600  // more than the 500 messages a snapshot keeps
        return cache
    }()

    static func parsed(_ text: String) -> TaoParsedMessage {
        let key = NSNumber(value: text.hashValue)
        if let entry = cache.object(forKey: key), entry.text == text {
            return entry.parsed
        }
        let parsed = TaoParsedMessage.parse(text)
        cache.setObject(Entry(text: text, parsed: parsed), forKey: key)
        return parsed
    }
}

nonisolated struct TaoParsedMessage {
    var text: String
    var buttons: [TaoMessageButton]

    static func parse(_ source: String) -> TaoParsedMessage {
        var remaining = source
        var visibleParts: [String] = []
        var buttons: [TaoMessageButton] = []

        while let marker = remaining.range(of: ":::") {
            visibleParts.append(String(remaining[..<marker.lowerBound]))
            var tail = String(remaining[marker.upperBound...])
            let parsed = parseButtonRun(from: tail)
            if parsed.buttons.isEmpty {
                visibleParts.append(":::")
                remaining = tail
                continue
            }

            buttons.append(contentsOf: parsed.buttons)
            tail.removeFirst(parsed.consumed)
            remaining = tail
        }

        visibleParts.append(remaining)
        let text = visibleParts
            .joined()
            .replacingOccurrences(of: "\n\n\n", with: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return TaoParsedMessage(text: text, buttons: buttons)
    }

    private static func parseButtonRun(from source: String) -> (buttons: [TaoMessageButton], consumed: Int) {
        var index = source.startIndex
        var buttons: [TaoMessageButton] = []

        while index < source.endIndex {
            while index < source.endIndex, source[index].isWhitespace {
                index = source.index(after: index)
            }
            guard index < source.endIndex, source[index] == "[" else { break }

            let contentStart = source.index(after: index)
            guard let close = source[contentStart...].firstIndex(of: "]") else { break }
            if let button = parseButtonSpec(String(source[contentStart..<close])) {
                buttons.append(button)
            }
            index = source.index(after: close)
        }

        return (buttons, source.distance(from: source.startIndex, to: index))
    }

    private static func parseButtonSpec(_ source: String) -> TaoMessageButton? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let labelAndRest = splitOnce(trimmed, separator: "|")
        let titleSource = labelAndRest.left
        let textSource = labelAndRest.right

        let titleSplit = splitOnce(titleSource, separator: "=>")
        let title = titleSplit.left.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        if let textSource {
            let textSplit = splitOnce(textSource, separator: "=>")
            let chatText = textSplit.left.trimmingCharacters(in: .whitespacesAndNewlines)
            let messageText = (textSplit.right ?? chatText).trimmingCharacters(in: .whitespacesAndNewlines)
            return TaoMessageButton(title: title, chatText: chatText, messageText: messageText)
        }

        let messageText = (titleSplit.right ?? title).trimmingCharacters(in: .whitespacesAndNewlines)
        return TaoMessageButton(title: title, chatText: title, messageText: messageText)
    }

    private static func splitOnce(_ source: String, separator: String) -> (left: String, right: String?) {
        guard let range = source.range(of: separator) else {
            return (source, nil)
        }
        return (String(source[..<range.lowerBound]), String(source[range.upperBound...]))
    }
}

struct TaoImageAttachment: Hashable {
    var filename: String
    var mimeType: String
    var data: Data
    var blob: TaoEncryptedFileReference? = nil

    /// The largest avatar the Mac draws is the 96 pt Contact Info one, so 512 px covers every display
    /// with headroom (G-37).
    private nonisolated static let avatarMaxPixel = 512

    /// A copy of a **received avatar** at display scale. The broker accepts avatars up to 4 MiB and a
    /// real contact uses that: kept whole it sat in every `client-state.json` write and was decoded at
    /// full resolution for a 40 pt circle. Message attachments are never touched — Quick Look, Save…
    /// and the viewer show those at full size.
    nonisolated func avatarSized() -> TaoImageAttachment {
        // A JPEG that already fits is what an earlier call made: shrinking it again only re-encodes
        // it, a little worse each time. The iOS twin has the same check.
        guard !Self.isJPEG(data, fittingIn: Self.avatarMaxPixel),
              let shrunk = Self.downsampledJPEG(data, maxPixel: Self.avatarMaxPixel),
              shrunk.count < data.count else {
            return self
        }
        var copy = self
        copy.data = shrunk
        copy.mimeType = "image/jpeg"
        return copy
    }

    /// Our **own** avatar as the profile and the IAM carry it (docs/client.md "Profile Publishing"):
    /// always re-encoded to an upright JPEG of at most 512 px, even when the picked file is small,
    /// so neither the 4 MiB the server allows nor the camera's metadata reaches every person.
    nonisolated func publishedProfileAvatar() -> TaoImageAttachment? {
        guard let jpeg = Self.downsampledJPEG(data, maxPixel: Self.avatarMaxPixel) else { return nil }
        return TaoImageAttachment(filename: "avatar.jpg", mimeType: "image/jpeg", data: jpeg)
    }

    /// Reads the header only; nothing is decoded.
    private nonisolated static func isJPEG(_ data: Data, fittingIn maxPixel: Int) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return false
        }
        return max(width, height) <= maxPixel
    }

    private nonisolated static func downsampledJPEG(_ data: Data, maxPixel: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixel,
              ] as CFDictionary) else {
            return nil
        }
        return NSBitmapImageRep(cgImage: thumbnail)
            .representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }

    /// The file in `TaoAttachmentStore` these bytes live in (G-37). Assigned once per attachment and
    /// carried by every copy, so a forwarded message stores its payload once. It is snapshot-only:
    /// `TaoMessageAttachmentPayload` is the **wire** type as well as the old snapshot row, and a new
    /// key in it would change the protocol (§7.1 rule 1).
    private(set) var storageID = UUID().uuidString

    /// `storageID` names the file the bytes sit in, not their content, so it stays out of equality: a
    /// roster sync that re-reads the same avatar must not look like a change.
    static func ==(lhs: TaoImageAttachment, rhs: TaoImageAttachment) -> Bool {
        lhs.filename == rhs.filename && lhs.mimeType == rhs.mimeType && lhs.data == rhs.data && lhs.blob == rhs.blob
    }

    /// Equal values agree on the byte count, so hashing it keeps the hash cheap for a large payload.
    func hash(into hasher: inout Hasher) {
        hasher.combine(filename)
        hasher.combine(mimeType)
        hasher.combine(data.count)
    }

    /// Restores the reference a snapshot row carried, so a load → save cycle reuses its file.
    mutating func adoptStorageID(_ id: String?) {
        if let id { storageID = id }
    }

    init(filename: String, mimeType: String, data: Data) {
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
    }

    fileprivate init(payload: TaoMessageAttachmentPayload) throws {
        guard payload.kind == "image" else {
            throw TaoClientError.invalidImage
        }
        if let blob = payload.blob {
            try blob.validate()
            self.filename = payload.filename.nilIfEmpty ?? "image"
            self.mimeType = payload.mimeType.nilIfEmpty ?? "image"
            self.data = Data(); self.blob = blob
            return
        }
        let data = try Data(base64URL: payload.data)
        guard NSImage(data: data) != nil else {
            throw TaoClientError.invalidImage
        }

        self.filename = payload.filename.nilIfEmpty ?? "image"
        self.mimeType = payload.mimeType.nilIfEmpty ?? "image"
        self.data = data
    }

    fileprivate init(payload: AccountAvatarPayload) throws {
        guard payload.kind == "image" else {
            throw TaoClientError.invalidImage
        }

        let data = try Data(base64URL: payload.data)
        guard NSImage(data: data) != nil else {
            throw TaoClientError.invalidImage
        }

        self.filename = payload.filename.nilIfEmpty ?? "image"
        self.mimeType = payload.mimeType.nilIfEmpty ?? "image"
        self.data = data
    }

    var image: NSImage? {
        NSImage(data: data)
    }

    fileprivate func payload(kind: String) -> TaoMessageAttachmentPayload {
        TaoMessageAttachmentPayload(
            kind: kind,
            filename: filename,
            mimeType: mimeType,
            data: blob == nil ? data.base64URLString() : "",
            description: nil, blob: blob
        )
    }

    fileprivate var accountAvatarPayload: AccountAvatarPayload {
        AccountAvatarPayload(
            kind: "image",
            filename: filename,
            mimeType: mimeType,
            data: data.base64URLString()
        )
    }

    var sizeDescription: String {
        ByteCountFormatter.string(fromByteCount: Int64(blob?.sizeBytes ?? data.count), countStyle: .file)
    }
}

struct TaoAudioAttachment: Hashable {
    var filename: String
    var mimeType: String
    var data: Data
    var blob: TaoEncryptedFileReference? = nil
    var description: String?
    /// How long the note runs (design-spec §7.2 G-25). Measured once where the attachment is created
    /// or ingested — the decode path already builds an `AVAudioPlayer` to validate the bytes, so
    /// reading `.duration` there costs nothing.
    ///
    /// **Deviation** from spec §7.2's "Optional Codable": `TaoMessageAttachmentPayload` is the *wire*
    /// payload as well as the snapshot row, and a new key in it would change the protocol, which
    /// spec §7.1 rule 1 and plan §5.2 item 4 forbid. Nothing is lost: every path that builds an
    /// attachment measures it, so the value is back after a restart without a stored field, and
    /// `TaoAudioDuration.cached` covers anything that still arrives without one (the spec's
    /// "non-persisted dictionary").
    var duration: TimeInterval?

    /// The file in `TaoAttachmentStore` these bytes live in (G-37), snapshot-only for the reason the
    /// `duration` note above gives: the wire payload type must not gain keys.
    private(set) var storageID = UUID().uuidString

    /// `storageID` names the file, not the content, so it stays out of equality.
    static func ==(lhs: TaoAudioAttachment, rhs: TaoAudioAttachment) -> Bool {
        lhs.filename == rhs.filename
            && lhs.mimeType == rhs.mimeType
            && lhs.data == rhs.data
            && lhs.description == rhs.description
            && lhs.duration == rhs.duration
            && lhs.blob == rhs.blob
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(filename)
        hasher.combine(mimeType)
        hasher.combine(description)
        hasher.combine(duration)
        hasher.combine(data.count)
    }

    mutating func adoptStorageID(_ id: String?) {
        if let id { storageID = id }
    }

    init(
        filename: String,
        mimeType: String,
        data: Data,
        description: String? = nil,
        duration: TimeInterval? = nil
    ) {
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
        self.description = description
        self.duration = duration ?? TaoAudioDuration.measure(data)
    }

    fileprivate init(payload: TaoMessageAttachmentPayload) throws {
        guard payload.kind == "audio" else {
            throw TaoClientError.invalidAudio
        }
        if let blob = payload.blob {
            try blob.validate()
            self.filename = payload.filename.nilIfEmpty ?? "audio"
            self.mimeType = payload.mimeType.nilIfEmpty ?? "audio"
            self.data = Data(); self.blob = blob
            self.description = payload.description?.nilIfEmpty; self.duration = nil
            return
        }
        let data = try Data(base64URL: payload.data)
        let player = try AVAudioPlayer(data: data)

        self.filename = payload.filename.nilIfEmpty ?? "audio"
        self.mimeType = payload.mimeType.nilIfEmpty ?? "audio"
        self.data = data
        self.description = payload.description?.nilIfEmpty
        self.duration = player.duration > 0 ? player.duration : nil
    }

    fileprivate func payload(kind: String) -> TaoMessageAttachmentPayload {
        TaoMessageAttachmentPayload(
            kind: kind,
            filename: filename,
            mimeType: mimeType,
            data: blob == nil ? data.base64URLString() : "",
            description: description?.nilIfEmpty, blob: blob
        )
    }

    var sizeDescription: String {
        ByteCountFormatter.string(fromByteCount: Int64(blob?.sizeBytes ?? data.count), countStyle: .file)
    }

    /// "0:07" for the voice row, the chat-row preview and the VoiceOver value (§4.9, §4.3.1).
    var durationDescription: String? {
        duration.map(TaoUIDate.duration)
    }
}

/// Measures a voice note once and remembers the answer (design-spec §7.2 G-25 "computed lazily on
/// first display and kept in a non-persisted dictionary"), so two copies of the same note share one
/// measurement and nothing is written to disk.
///
/// The memo is keyed by **content**, not by `Data.hashValue`: Foundation's hash combines the count
/// with a bounded prefix of the bytes, so two different notes of the same length can share a hash.
/// The hash therefore only picks the bucket and the entry keeps the payload it was measured from.
/// `cached` runs off the render path (see below), so comparing the payload costs nothing that
/// matters.
///
/// `measure` builds an `AVAudioPlayer`, which is why views never call it from a `body`: the voice row
/// asks for it from a `.task` (plan §5.2 item 10).
nonisolated enum TaoAudioDuration {
    /// Same bound as `TaoWaveformCache`: the memo starts over rather than growing without end.
    private static let capacity = 128

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [Int: [(payload: Data, duration: TimeInterval)]] = [:]

    /// The measured length, or nil when the bytes are not playable audio.
    static func measure(_ data: Data) -> TimeInterval? {
        guard !data.isEmpty else { return nil }
        guard let player = try? AVAudioPlayer(data: data), player.duration > 0 else { return nil }
        return player.duration
    }

    /// The measured length, measuring at most once per distinct payload.
    static func cached(_ data: Data) -> TimeInterval? {
        let bucket = data.hashValue
        lock.lock()
        let known = cache[bucket]?.first(where: { $0.payload == data })?.duration
        lock.unlock()
        if let known { return known }
        guard let measured = measure(data) else { return nil }
        lock.lock()
        if cache.count >= capacity {
            cache.removeAll(keepingCapacity: true)
        }
        cache[bucket, default: []].append((payload: data, duration: measured))
        lock.unlock()
        return measured
    }

    #if DEBUG
    /// Tests start from an empty memo so one test cannot see another's entries.
    static func removeAllForTesting() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }
    #endif
}

struct TaoFileAttachment: Hashable {
    var kind: String
    var filename: String
    var mimeType: String
    var documentType: String? = nil
    var data: Data
    var blob: TaoEncryptedFileReference? = nil
    /// A `video` attachment's poster, length and displayed size (docs/protocol.md "Video
    /// attachments"); nil for a file, and for a video from a client that sends none.
    var video: TaoVideoDetails? = nil

    /// The file in `TaoAttachmentStore` these bytes live in (G-37). Assigned once per attachment and
    /// carried by every copy, so a forwarded message stores its payload once. It is snapshot-only:
    /// `TaoMessageAttachmentPayload` is the **wire** type as well as the old snapshot row, and a new
    /// key in it would change the protocol (§7.1 rule 1).
    private(set) var storageID = UUID().uuidString

    static func ==(lhs: TaoFileAttachment, rhs: TaoFileAttachment) -> Bool {
        lhs.kind == rhs.kind
            && lhs.blob == rhs.blob
            && lhs.filename == rhs.filename
            && lhs.mimeType == rhs.mimeType
            && lhs.documentType == rhs.documentType
            && lhs.video == rhs.video
            && lhs.data == rhs.data
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(blob)
        hasher.combine(filename)
        hasher.combine(mimeType)
        hasher.combine(documentType)
        hasher.combine(video?.durationMS)
        hasher.combine(data.count)
    }

    mutating func adoptStorageID(_ id: String?) {
        if let id { storageID = id }
    }

    init(
        kind: String = "file",
        filename: String,
        mimeType: String,
        documentType: String? = nil,
        data: Data,
        video: TaoVideoDetails? = nil
    ) {
        self.kind = kind
        self.filename = filename
        self.mimeType = mimeType
        self.documentType = documentType
        self.data = data
        self.video = video
    }

    fileprivate init(payload: TaoMessageAttachmentPayload) throws {
        guard payload.kind != "image", payload.kind != "audio" else {
            throw TaoClientError.invalidFile
        }

        self.kind = payload.kind.nilIfEmpty ?? "file"
        self.filename = payload.filename.nilIfEmpty ?? "file"
        self.mimeType = payload.mimeType.nilIfEmpty ?? "application/octet-stream"
        self.documentType = payload.documentType?.nilIfEmpty
        self.blob = payload.blob
        try blob?.validate()
        self.data = payload.blob == nil ? try Data(base64URL: payload.data) : Data()
        if kind == "video" {
            self.video = TaoVideoDetails(poster: payload.poster, durationMS: payload.durationMS,
                                         width: payload.width, height: payload.height)
        }
    }

    fileprivate var payload: TaoMessageAttachmentPayload {
        TaoMessageAttachmentPayload(
            kind: kind,
            filename: filename,
            mimeType: mimeType,
            documentType: documentType,
            data: blob == nil ? data.base64URLString() : "",
            description: nil, blob: blob,
            poster: video?.posterPayload,
            durationMS: video?.durationMS,
            width: video?.width,
            height: video?.height
        )
    }

    /// A video message drawn as its poster and played in the app (docs/protocol.md "Video
    /// attachments"); every other file, a movie sent as a plain file included, stays a chip.
    var isVideoMessage: Bool {
        kind == "video"
    }

    var videoSource: TaoVideoSource {
        TaoVideoSource(filename: filename, data: data, blob: blob, details: video)
    }

    var sizeDescription: String {
        ByteCountFormatter.string(fromByteCount: Int64(blob?.sizeBytes ?? data.count), countStyle: .file)
    }

    /// The kept rule: kind "video", a `video/*` MIME type, or a document type conforming to `.movie`.
    var isVideo: Bool {
        kind == "video"
            || mimeType.hasPrefix("video/")
            || documentType.flatMap({ UTType($0) })?.conforms(to: .movie) == true
    }

    var systemImageName: String {
        isVideo ? "film" : "doc"
    }

    /// The `UTType` of the file, from its document type, then its MIME type, then its extension —
    /// the same order `temporaryFileURL` uses to name the temp file (§7.2 G-23).
    var contentType: UTType? {
        if let documentType, let type = UTType(documentType) {
            return type
        }
        if let type = UTType(mimeType: mimeType) {
            return type
        }
        let fileExtension = URL(fileURLWithPath: filename).pathExtension
        return fileExtension.isEmpty ? nil : UTType(filenameExtension: fileExtension)
    }

    /// "PDF" / "MOV" — the short kind word of the file chip's "PDF · 1.2 MB" (spec §4.9). The
    /// extension is what people recognise; `localizedDescription` ("PDF document") is the fallback
    /// for a type with no extension at all.
    var typeDescription: String {
        let fileExtension = URL(fileURLWithPath: filename).pathExtension
        if !fileExtension.isEmpty {
            return fileExtension.uppercased()
        }
        if let preferred = contentType?.preferredFilenameExtension {
            return preferred.uppercased()
        }
        if let described = contentType?.localizedDescription {
            return described
        }
        return isVideo
            ? String(localized: "Video", comment: "File chip kind of a video with no extension")
            : String(localized: "File", comment: "File chip kind of a file with no extension")
    }

    /// "PDF · 1.2 MB" (spec §4.9).
    var chipSubtitle: String {
        "\(typeDescription) · \(sizeDescription)"
    }
}

private struct TaoDecodedMessage {
    var text: String
    var image: TaoImageAttachment?
    var audio: TaoAudioAttachment?
    var file: TaoFileAttachment?
    /// The photos and files past the first of each kind (docs/protocol.md "Several attachments").
    var extraImages: [TaoImageAttachment] = []
    var extraFiles: [TaoFileAttachment] = []
    var iam: TaoIAMMessage?
    var threadRootMessageID: String?
    var syncRecipientAccountID: String?
    var clientMessageID: String?
    var isStreaming = false
    var syncServerSequence: Int?
    var forwardedFrom: TaoForwardOrigin?
    /// `reply_to`, when it names both ids (`TaoReplyReference.validated`).
    var replyTo: TaoReplyReference?
    var secretRequest: TaoSecretRequestInfo?
    /// What the sender asked for; `honoursQuiet(_:for:)` decides whether this chat obeys it.
    var quiet = false
    var origin: TaoMessageOrigin?
    var contactCard: TaoContactCard?
    /// Only a location whose coordinates are both there and in range (`TaoLocation.isValid`).
    var location: TaoLocation? = nil
    /// A call line (docs/protocol.md "The call in the chat"): its text is written from this side of
    /// the call where the direction is known (`text(isOutgoing:)`).
    var callRecord: TaoCallRecord? = nil
    /// `in_call` and `call_summary` (docs/protocol.md "Messages in a call", "The call summary").
    var callFields = TaoCallMessageFields()
    /// A v1 payload of a kind this client does not handle: acknowledged and dropped, never shown.
    var isSkipped = false

    func text(isOutgoing: Bool) -> String {
        callRecord?.label(isOutgoing: isOutgoing) ?? text
    }
}

// A decrypted control payload that updates an existing message rather than creating one.
private enum TaoMessageUpdate {
    case reaction(target: String, emoji: String, add: Bool)
    case edit(target: String, text: String)
    case read(ids: [String])
    case streamDelta(target: String, delta: String)
    case streamDone(target: String, text: String?)
    /// An answer to a secret request: updates nothing, surfaces once as an alert, and is dropped
    /// outright on history replay.
    case secretResponse(requestID: String, text: String)
    /// A live location's move or stop (docs/protocol.md "Live locations").
    case location(TaoLocationUpdatePayload)
}

private struct TaoIAMMessage {
    var displayName: String
    var avatar: TaoImageAttachment?
    var avatarVideo: TaoAvatarVideoReference? = nil
}

private nonisolated struct TaoMessagePayload: Codable {
    var version: String
    var kind: String
    var text: String
    // Optional like on iOS: a bot's text-only message may leave it out, and a missing key used to
    // fail the whole decode and show the payload as raw JSON.
    var attachments: [TaoMessageAttachmentPayload]?
    var button: TaoButtonReplyPayload?
    var threadRootMessageID: String?
    var syncRecipientAccountID: String?
    var clientMessageID: String?
    var streaming: Bool?
    var syncServerSequence: Int?
    var forwardedFrom: TaoForwardOrigin?
    var quiet: Bool?
    var origin: TaoMessageOrigin?
    var miniAppAction: TaoMiniAppActionPayload? = nil
    /// The message this one quotes (docs/protocol.md "replies"). Its decoder never throws, so a
    /// broken one costs only the quote.
    var replyTo: TaoReplyReference? = nil
    /// "we" in a message of We, the server's shared chat (`TaoWe`).
    var chat: String? = nil
    /// A contact card (docs/protocol.md "Contact Cards").
    var contact: TaoContactCard? = nil
    /// A shared point (docs/protocol.md "Locations").
    var location: TaoLocation? = nil

    /// What the chat shows (docs/protocol.md "Messages", `button`): a message sent by pressing a
    /// bot's button shows its `chat_text` on every device and in history, as it does on the device
    /// that pressed it; `text` is what the bot reads. Without a `chat_text` the text shows, with a
    /// Mini App action's button under it.
    var shownText: String {
        if let chatText = button?.chatText.trimmingCharacters(in: .whitespacesAndNewlines), !chatText.isEmpty {
            return chatText
        }
        return text + taoMiniAppButtonMarkup(miniAppAction)
    }

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case text
        case attachments
        case button
        case chat
        case contact
        case location
        case threadRootMessageID = "thread_root_id"
        case syncRecipientAccountID = "sync_recipient_account_id"
        case clientMessageID = "client_message_id"
        case streaming
        case syncServerSequence = "sync_server_sequence"
        case forwardedFrom = "forwarded_from"
        case quiet
        case origin
        case miniAppAction = "mini_app_action"
        case replyTo = "reply_to"
    }
}

private nonisolated struct TaoMessageAttachmentPayload: Codable {
    var kind: String
    var filename: String
    var mimeType: String
    var documentType: String? = nil
    var data: String
    var description: String?
    var blob: TaoEncryptedFileReference? = nil
    /// The optional fields of a `video` attachment (docs/protocol.md "Video attachments").
    var poster: TaoVideoPosterPayload? = nil
    var durationMS: Int? = nil
    var width: Int? = nil
    var height: Int? = nil

    enum CodingKeys: String, CodingKey {
        case kind
        case filename
        case mimeType = "mime_type"
        case documentType = "document_type"
        case data, blob
        case description
        case poster
        case durationMS = "duration_ms"
        case width
        case height
    }
}

/// How `client-state.json` stores an attachment (G-37): the same keys the wire payload uses — so a
/// file written before this step still decodes — plus `storage_id`, and `data` only as the fallback
/// for when there is no store to write to.
///
/// It exists because `TaoMessageAttachmentPayload` is the **wire** type: a new key there would change
/// the protocol (§7.1 rule 1), which is the same reason the audio duration is not persisted.
private nonisolated struct TaoStoredAttachment: Codable {
    var kind: String
    var filename: String
    var mimeType: String
    var documentType: String?
    var description: String?
    var storageID: String?
    var data: String?
    var blob: TaoEncryptedFileReference?
    /// A video's poster, length and size, under the wire's own keys. Optional, so a file written
    /// before video messages still decodes (spec §7.1 rule 2).
    var poster: TaoVideoPosterPayload?
    var durationMS: Int?
    var width: Int?
    var height: Int?

    enum CodingKeys: String, CodingKey {
        case kind
        case filename
        case mimeType = "mime_type"
        case documentType = "document_type"
        case description
        case storageID = "storage_id"
        case data, blob
        case poster
        case durationMS = "duration_ms"
        case width
        case height
    }

    /// Writes the bytes to the store and keeps the reference; falls back to the old inline shape when
    /// the store is unavailable (no Application Support, or a hermetic launch), so nothing is lost.
    ///
    /// Takes the raw bytes: this runs for every cached attachment on every snapshot save (on the main
    /// actor), and going through the base64 wire payload encoded and decoded each one in full —
    /// megabytes per save, ~1 s of a chat switch on a real roster.
    init(
        kind: String,
        filename: String,
        mimeType: String,
        documentType: String? = nil,
        description: String? = nil,
        bytes: Data,
        storageID: String,
        blob: TaoEncryptedFileReference? = nil,
        video: TaoVideoDetails? = nil,
        in files: TaoAttachmentStore
    ) {
        self.blob = blob
        self.kind = kind
        self.filename = filename
        self.mimeType = mimeType
        self.documentType = documentType
        self.description = description
        self.poster = video?.posterPayload
        self.durationMS = video?.durationMS
        self.width = video?.width
        self.height = video?.height
        if blob != nil {
            self.storageID = nil
            self.data = ""
        } else if files.save(bytes, id: storageID) {
            self.storageID = storageID
            self.data = nil
        } else {
            self.storageID = nil
            self.data = bytes.base64URLString()
        }
    }

    /// The wire-shaped payload the model's initialisers already know how to read.
    func payload(in files: TaoAttachmentStore) -> TaoMessageAttachmentPayload? {
        let encoded: String
        if let storageID, let bytes = files.load(storageID) {
            encoded = bytes.base64URLString()
        } else if let data {
            encoded = data
        } else {
            return nil
        }
        return TaoMessageAttachmentPayload(
            kind: kind,
            filename: filename,
            mimeType: mimeType,
            documentType: documentType,
            data: encoded,
            description: description, blob: blob,
            poster: poster, durationMS: durationMS, width: width, height: height
        )
    }
}

private nonisolated struct TaoIAMPayload: Codable {
    var version: String
    var kind: String
    var displayName: String
    var avatar: TaoMessageAttachmentPayload?
    /// A hint that the sender's profile has a video avatar; the bytes come from the broker.
    var avatarVideo: TaoAvatarVideoReference? = nil

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case displayName = "display_name"
        case avatar
        case avatarVideo = "avatar_video"
    }
}

private nonisolated struct TaoClientSnapshot: Codable {
    var displayName: String
    var serverURL: String
    var deviceID: String
    var deviceLabel: String
    var selectedAudioInputDeviceID: String?
    var selectedAudioOutputDeviceID: String?
    var speechRecognitionLocaleIdentifier: String?
    var account: RawKeyExport?
    var profileAvatar: TaoMessageAttachmentPayload?
    var contacts: [TaoContactSnapshot]
    var selectedContactID: String?
    var unreadCountsByContact: [String: Int]?
    /// G-04, Optional per the Codable rule (spec §7.1 rule 2): a pre-redesign file has no such key.
    var pinnedChatIDs: [String]?
    /// G-07: the first-unread anchors, as UUID strings, next to the unread counts. Optional for the
    /// same reason; `unreadSeparators` (the visible band) is memory only.
    var firstUnreadByContact: [String: String]?
    /// G-07: the chats whose anchor was made by a thread reply, so the band still reads "New Replies
    /// in a Thread" after a relaunch. Optional, like every added key (spec §7.1 rule 2).
    var firstUnreadThreadByContact: [String]?
    /// G-05: the unsent text per chat, keyed by contact id. Optional like every added key (spec §7.1
    /// rule 2); edit state, staged attachments and thread composers are memory only.
    var draftsByContact: [String: String]?
    /// The per-thread reply notices behind the timeline banner (§4.7.6), contact id → root
    /// threadIdentifier → notice. Optional, like every added key (spec §7.1 rule 2).
    var threadReplyNoticesByContact: [String: [String: TaoThreadReplyNotice]]?
    var sentIAMAccountIDs: [String]
    var messages: [TaoChatMessageSnapshot]?
    /// The own video avatar (docs/protocol.md "Video avatars"); its bytes are in
    /// `TaoAvatarVideoCache`. Optional, like every added key (spec §7.1 rule 2).
    var profileAvatarVideo: TaoAvatarVideoReference?
    /// True while the avatar chosen on this Mac has not reached the broker yet. Without it a launch
    /// could not tell its own unsent change from another device's newer avatar.
    var profileAvatarUnpublished: Bool?
    /// docs/client.md "Deleting the account": why the Mac holds no account. Optional, like every
    /// added key (spec §7.1 rule 2).
    var leftAccount: TaoLeftAccount? = nil
    /// We, the server's shared chat: whether the account is in it and who is (`TaoWeState`).
    /// Optional, like every added key (spec §7.1 rule 2).
    var weState: TaoWeState? = nil
    /// docs/client.md "Groups": the checked groups; absent before groups and on a Mac without any.
    var groupsState: TaoGroupsState? = nil
    /// docs/group-chats.md §4.2: the shared pin store.
    var accountPins: TaoAccountPinStore? = nil
    var groupHeldCopies: [String: [String]]? = nil
    /// docs/client.md "Deleting Messages": the deleted ids per chat and the deletions still in the
    /// outbox. Optional, like every added key (spec §7.1 rule 2).
    var deletedMessageIDs: TaoDeletedMessageIDs? = nil
    var pendingDeletions: [TaoPendingDeletion]? = nil
    /// The self-sync copies owed when the app last saved. Optional, like every added key.
    var owedSelfSyncCopies: [TaoOwedSelfSyncCopy]? = nil
    /// docs/client.md "Registration by invitation": the code the account registers with, until the
    /// broker has it. Optional, like every added key (spec §7.1 rule 2).
    var pendingInviteCode: String? = nil

    enum CodingKeys: String, CodingKey {
        case displayName = "display_name"
        case serverURL = "server_url"
        case deviceID = "device_id"
        case deviceLabel = "device_label"
        case selectedAudioInputDeviceID = "selected_audio_input_device_id"
        case selectedAudioOutputDeviceID = "selected_audio_output_device_id"
        case speechRecognitionLocaleIdentifier = "speech_recognition_locale_identifier"
        case account
        case profileAvatar = "profile_avatar"
        case contacts
        case selectedContactID = "selected_contact_id"
        case unreadCountsByContact = "unread_counts_by_contact"
        case pinnedChatIDs = "pinned_chat_ids"
        case firstUnreadByContact = "first_unread_by_contact"
        case firstUnreadThreadByContact = "first_unread_thread_by_contact"
        case draftsByContact = "drafts_by_contact"
        case threadReplyNoticesByContact = "thread_reply_notices_by_contact"
        case sentIAMAccountIDs = "sent_iam_account_ids"
        case messages
        case profileAvatarVideo = "profile_avatar_video"
        case profileAvatarUnpublished = "profile_avatar_unpublished"
        case leftAccount = "left_account"
        case weState = "we_state"
        case groupsState = "groups_state"
        case accountPins = "account_pins"
        case groupHeldCopies = "group_held_copies"
        case deletedMessageIDs = "deleted_message_ids"
        case pendingDeletions = "pending_deletions"
        case owedSelfSyncCopies = "owed_self_sync_copies"
        case pendingInviteCode = "pending_invite_code"
    }
}

private nonisolated struct TaoClientStartupSnapshot: Codable {
    var displayName: String
    var serverURL: String
    var deviceID: String
    var deviceLabel: String
    var selectedAudioInputDeviceID: String?
    var selectedAudioOutputDeviceID: String?
    var speechRecognitionLocaleIdentifier: String?
    var account: RawKeyExport?
    var profileAvatar: TaoMessageAttachmentPayload?
    var contacts: [TaoContactSnapshot]
    var selectedContactID: String?
    var unreadCountsByContact: [String: Int]?
    /// G-04, Optional per the Codable rule (spec §7.1 rule 2).
    var pinnedChatIDs: [String]?
    /// G-07 anchors; see `TaoClientSnapshot`.
    var firstUnreadByContact: [String: String]?
    /// G-07 band wording; see `TaoClientSnapshot`.
    var firstUnreadThreadByContact: [String]?
    /// G-05 drafts; see `TaoClientSnapshot`.
    var draftsByContact: [String: String]?
    /// The thread-reply notices; see `TaoClientSnapshot`.
    var threadReplyNoticesByContact: [String: [String: TaoThreadReplyNotice]]?
    var sentIAMAccountIDs: [String]
    /// The own video avatar and the unpublished marker; see `TaoClientSnapshot`.
    var profileAvatarVideo: TaoAvatarVideoReference?
    var profileAvatarUnpublished: Bool?
    /// Why the Mac holds no account; see `TaoClientSnapshot`.
    var leftAccount: TaoLeftAccount?
    /// We's members as the broker last said; see `TaoClientSnapshot`.
    var weState: TaoWeState?
    var groupsState: TaoGroupsState?
    var accountPins: TaoAccountPinStore?
    var groupHeldCopies: [String: [String]]?
    /// The deletion memory and outbox; see `TaoClientSnapshot`.
    var deletedMessageIDs: TaoDeletedMessageIDs?
    var pendingDeletions: [TaoPendingDeletion]?
    var owedSelfSyncCopies: [TaoOwedSelfSyncCopy]?
    /// The invitation code still to register with; see `TaoClientSnapshot`.
    var pendingInviteCode: String?

    enum CodingKeys: String, CodingKey {
        case displayName = "display_name"
        case serverURL = "server_url"
        case deviceID = "device_id"
        case deviceLabel = "device_label"
        case selectedAudioInputDeviceID = "selected_audio_input_device_id"
        case selectedAudioOutputDeviceID = "selected_audio_output_device_id"
        case speechRecognitionLocaleIdentifier = "speech_recognition_locale_identifier"
        case account
        case profileAvatar = "profile_avatar"
        case contacts
        case selectedContactID = "selected_contact_id"
        case unreadCountsByContact = "unread_counts_by_contact"
        case pinnedChatIDs = "pinned_chat_ids"
        case firstUnreadByContact = "first_unread_by_contact"
        case firstUnreadThreadByContact = "first_unread_thread_by_contact"
        case draftsByContact = "drafts_by_contact"
        case threadReplyNoticesByContact = "thread_reply_notices_by_contact"
        case sentIAMAccountIDs = "sent_iam_account_ids"
        case profileAvatarVideo = "profile_avatar_video"
        case profileAvatarUnpublished = "profile_avatar_unpublished"
        case leftAccount = "left_account"
        case weState = "we_state"
        case groupsState = "groups_state"
        case accountPins = "account_pins"
        case groupHeldCopies = "group_held_copies"
        case deletedMessageIDs = "deleted_message_ids"
        case pendingDeletions = "pending_deletions"
        case owedSelfSyncCopies = "owed_self_sync_copies"
        case pendingInviteCode = "pending_invite_code"
    }
}

private nonisolated struct TaoClientSnapshotMessages: Codable {
    var messages: [TaoChatMessageSnapshot]?

    enum CodingKeys: String, CodingKey {
        case messages
    }
}

private nonisolated struct TaoChatMessageSnapshot: Codable {
    var id: UUID
    var contactID: String
    var text: String
    var image: TaoStoredAttachment?
    var audio: TaoStoredAttachment?
    var file: TaoStoredAttachment?
    /// `TaoChatMessage.extraImages` / `.extraFiles`, Optional like every added key (spec §7.1 rule 2).
    var extraImages: [TaoStoredAttachment]?
    var extraFiles: [TaoStoredAttachment]?
    var isOutgoing: Bool
    var timestamp: Date
    var sortSequence: Int?
    var streamPosition: TaoStreamPosition?
    var deliveryState: TaoMessageDeliveryState?
    var outboundText: String?
    var outboundButton: TaoButtonReplyPayload?
    var areButtonsDisabled: Bool?
    var transportMessageID: String?
    var threadRootMessageID: String?
    var clientMessageID: String?
    var reactions: [String: [String]]?
    var isEdited: Bool?
    var readBy: [String]?
    var forwardedFrom: TaoForwardOrigin?
    /// `TaoChatMessage.replyTo`, Optional like every added key (spec §7.1 rule 2).
    var replyTo: TaoReplyReference?
    var origin: TaoMessageOrigin?
    var secretRequest: TaoSecretRequestInfo?
    /// We's author of an incoming message (`TaoChatMessage.authorAccountID`). Optional, like every
    /// added key (spec §7.1 rule 2).
    var authorAccountID: String?
    /// `TaoChatMessage.contactCard`, Optional like every added key (spec §7.1 rule 2).
    var contactCard: TaoContactCard?
    /// `TaoChatMessage.location`, Optional for the same reason.
    var location: TaoLocation?
    /// `TaoChatMessage.callSummary`, Optional for the same reason.
    var callSummary: TaoCallSummary?
    /// `TaoChatMessage.addressedTo`; absent when empty.
    var addressedTo: [String]?
    /// `TaoChatMessage.updateOrder`, Optional for the same reason.
    var updateOrder: TaoMessageUpdateOrder?
    var presentationCache: TaoMessagePresentationCache?

    enum CodingKeys: String, CodingKey {
        case id
        case contactID = "contact_id"
        case text
        case image
        case audio
        case file
        case extraImages = "extra_images"
        case extraFiles = "extra_files"
        case isOutgoing = "is_outgoing"
        case timestamp
        case sortSequence = "sort_sequence"
        case streamPosition = "stream_position"
        case deliveryState = "delivery_state"
        case outboundText = "outbound_text"
        case outboundButton = "outbound_button"
        case areButtonsDisabled = "are_buttons_disabled"
        case transportMessageID = "transport_message_id"
        case threadRootMessageID = "thread_root_message_id"
        case clientMessageID = "client_message_id"
        case reactions
        case isEdited = "is_edited"
        case readBy = "read_by"
        case forwardedFrom = "forwarded_from"
        case replyTo = "reply_to"
        case origin
        case secretRequest = "secret_request"
        case authorAccountID = "author_account_id"
        case contactCard = "contact_card"
        case location
        case callSummary = "call_summary"
        case addressedTo = "addressed_to"
        case updateOrder = "update_order"
        case presentationCache = "presentation_cache"
    }

    @MainActor
    init(message: TaoChatMessage, files: TaoAttachmentStore) {
        self.id = message.id
        self.contactID = message.contactID
        self.text = message.text
        self.image = message.image.map { Self.stored(image: $0, in: files) }
        self.extraImages = message.extraImages.isEmpty ? nil : message.extraImages.map { Self.stored(image: $0, in: files) }
        self.audio = message.audio.map {
            TaoStoredAttachment(
                kind: "audio", filename: $0.filename, mimeType: $0.mimeType,
                description: $0.description?.nilIfEmpty, bytes: $0.data, storageID: $0.storageID, blob: $0.blob, in: files
            )
        }
        self.file = message.file.map { Self.stored(file: $0, in: files) }
        self.extraFiles = message.extraFiles.isEmpty ? nil : message.extraFiles.map { Self.stored(file: $0, in: files) }
        self.isOutgoing = message.isOutgoing
        self.timestamp = message.timestamp
        self.sortSequence = message.sortSequence
        self.streamPosition = message.streamPosition
        self.deliveryState = message.deliveryState
        self.outboundText = message.outboundText
        self.outboundButton = message.outboundButton
        self.areButtonsDisabled = message.areButtonsDisabled
        self.transportMessageID = message.transportMessageID
        self.threadRootMessageID = message.threadRootMessageID
        self.clientMessageID = message.clientMessageID
        self.reactions = message.reactions.isEmpty
            ? nil
            : message.reactions.mapValues { Array($0).sorted() }
        self.isEdited = message.isEdited ? true : nil
        self.readBy = message.readBy.isEmpty ? nil : Array(message.readBy).sorted()
        self.forwardedFrom = message.forwardedFrom
        self.replyTo = message.replyTo
        self.origin = message.origin
        self.secretRequest = message.secretRequest
        self.authorAccountID = message.authorAccountID
        self.contactCard = message.contactCard
        self.location = message.location
        self.callSummary = message.callSummary
        self.addressedTo = message.addressedTo.isEmpty ? nil : message.addressedTo
        self.updateOrder = message.updateOrder
        // G-37: a cache that is already warm is worth persisting, but building one here parsed the
        // markdown of every message on every save. The renderer memoises its own parse.
        if let presentationCache = message.presentationCache,
           presentationCache.sourceText == message.text {
            self.presentationCache = presentationCache
        } else {
            self.presentationCache = nil
        }
    }
}

extension TaoChatMessageSnapshot {
    @MainActor
    fileprivate static func stored(image: TaoImageAttachment, in files: TaoAttachmentStore) -> TaoStoredAttachment {
        TaoStoredAttachment(
            kind: "image", filename: image.filename, mimeType: image.mimeType,
            bytes: image.data, storageID: image.storageID, blob: image.blob, in: files
        )
    }

    @MainActor
    fileprivate static func stored(file: TaoFileAttachment, in files: TaoAttachmentStore) -> TaoStoredAttachment {
        TaoStoredAttachment(
            kind: file.kind, filename: file.filename, mimeType: file.mimeType,
            documentType: file.documentType, bytes: file.data, storageID: file.storageID, blob: file.blob,
            video: file.video, in: files
        )
    }
}

extension TaoChatMessage {
    @MainActor
    fileprivate init(snapshot: TaoChatMessageSnapshot, files: TaoAttachmentStore) throws {
        self.id = snapshot.id
        self.contactID = snapshot.contactID
        self.text = snapshot.text
        self.image = try snapshot.image?.payload(in: files).map(TaoImageAttachment.init(payload:))
        self.image?.adoptStorageID(snapshot.image?.storageID)
        self.audio = try snapshot.audio?.payload(in: files).map(TaoAudioAttachment.init(payload:))
        self.audio?.adoptStorageID(snapshot.audio?.storageID)
        self.file = try snapshot.file?.payload(in: files).map(TaoFileAttachment.init(payload:))
        self.file?.adoptStorageID(snapshot.file?.storageID)
        self.extraImages = try (snapshot.extraImages ?? []).compactMap { stored in
            var image = try stored.payload(in: files).map(TaoImageAttachment.init(payload:))
            image?.adoptStorageID(stored.storageID)
            return image
        }
        self.extraFiles = try (snapshot.extraFiles ?? []).compactMap { stored in
            var file = try stored.payload(in: files).map(TaoFileAttachment.init(payload:))
            file?.adoptStorageID(stored.storageID)
            return file
        }
        self.isOutgoing = snapshot.isOutgoing
        self.timestamp = snapshot.timestamp
        self.sortSequence = snapshot.sortSequence
        self.streamPosition = snapshot.streamPosition
        self.deliveryState = snapshot.deliveryState ?? .sent
        self.outboundText = snapshot.outboundText
        self.outboundButton = snapshot.outboundButton
        self.areButtonsDisabled = snapshot.areButtonsDisabled ?? false
        self.transportMessageID = snapshot.transportMessageID
        self.threadRootMessageID = snapshot.threadRootMessageID
        self.clientMessageID = snapshot.clientMessageID
        self.reactions = (snapshot.reactions ?? [:]).mapValues { Set($0) }
        self.isEdited = snapshot.isEdited ?? false
        self.readBy = Set(snapshot.readBy ?? [])
        self.forwardedFrom = snapshot.forwardedFrom
        self.replyTo = snapshot.replyTo?.validated
        self.origin = snapshot.origin
        self.secretRequest = snapshot.secretRequest
        self.authorAccountID = snapshot.authorAccountID
        self.contactCard = snapshot.contactCard
        self.location = snapshot.location
        self.callSummary = snapshot.callSummary
        self.addressedTo = snapshot.addressedTo ?? []
        self.updateOrder = snapshot.updateOrder
        self.isStreaming = false
        if let presentationCache = snapshot.presentationCache,
           presentationCache.sourceText == snapshot.text {
            self.presentationCache = presentationCache
        } else {
            self.presentationCache = TaoMessagePresentationCache(message: self)
        }
    }
}

private nonisolated struct TaoContactSnapshot: Codable {
    var accountID: String
    var displayName: String
    var encryptionPublicKey: String
    var avatar: TaoMessageAttachmentPayload?
    var kind: String
    /// `TaoContact.avatarSource`. Optional: a snapshot written before it simply has none, and the next
    /// roster sync shrinks that avatar once more and records it.
    var avatarSource: String?
    /// `TaoContact.avatarVideo`, Optional like every added key (spec §7.1 rule 2).
    var avatarVideo: TaoAvatarVideoReference?
    /// `TaoContact.signingPublicKey`, Optional like every added key.
    var signingPublicKey: String?
    /// `TaoContact.keyBundle`, `pendingKeys`, `keysVerifiedAt` (docs/client.md "Key pinning and the
    /// safety code"), Optional like every added key.
    var keyBundle: TaoKeyBundlePayload?
    var pendingKeys: TaoKeyPinning.Pending?
    var keysVerifiedAt: Date?
    /// `TaoContact.keysReissuedAt` (docs/client.md "Key rotation"), Optional like every added key.
    var keysReissuedAt: Date?
    /// `TaoContact.trust` (docs/protocol.md "Account trust"), Optional like every added key.
    var trust: TaoAccountTrust?
    /// `TaoContact.acceptsCalls` (docs/protocol.md `accepts_calls`), Optional like every added key.
    var acceptsCalls: Bool?
    /// `TaoContact.technical` (docs/client.md "Technical accounts"), Optional like every added key.
    var technical: Bool?
    /// `TaoContact.notificationSound` (docs/protocol.md "Notification sounds"), Optional like every added key.
    var notificationSound: String?

    @MainActor
    init(contact: TaoContact) {
        self.accountID = contact.accountID
        self.displayName = contact.displayName
        self.encryptionPublicKey = contact.encryptionPublicKey
        self.avatar = contact.avatar?.payload(kind: "image")
        self.kind = contact.kind == .person ? "person" : "bot"
        self.avatarSource = contact.avatarSource
        self.avatarVideo = contact.avatarVideo
        self.signingPublicKey = contact.signingPublicKey
        self.keyBundle = contact.keyBundle
        self.pendingKeys = contact.pendingKeys
        self.keysVerifiedAt = contact.keysVerifiedAt
        self.keysReissuedAt = contact.keysReissuedAt
        self.trust = contact.trust
        self.acceptsCalls = contact.acceptsCalls
        self.technical = contact.technical
        self.notificationSound = contact.notificationSound
    }

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case displayName = "display_name"
        case encryptionPublicKey = "encryption_public_key"
        case avatar
        case kind
        case avatarSource = "avatar_source"
        case avatarVideo = "avatar_video"
        case signingPublicKey = "signing_public_key"
        case keyBundle = "key_bundle"
        case pendingKeys = "pending_keys"
        case keysVerifiedAt = "keys_verified_at"
        case keysReissuedAt = "keys_reissued_at"
        case trust
        case acceptsCalls = "accepts_calls"
        case technical
        case notificationSound = "notification_sound"
    }
}

// `--probe-bot`: a developer's tool that reads the owner's local account and talks to the broker
// with it. Debug builds only — a release build ignores the argument.
#if DEBUG
nonisolated struct TaoClientProbeCLI {
    static func runAndExitIfNeeded() {
        guard CommandLine.arguments.contains("--probe-bot") else { return }
        // The probe reads client-state.json and talks to the server. A hermetic launch (for example
        // the test host, which is marked by environment variables, not arguments) does neither.
        let launchEnvironment = TaoClientLaunchEnvironment.current
        guard !launchEnvironment.isHermetic else {
            fputs("TAOS_PROBE_ERROR=The probe is disabled in \(launchEnvironment.hermeticName).\n", stderr)
            exit(2)
        }

        let exitCodeBox = LockedExitCode()
        let semaphore = DispatchSemaphore(value: 0)

        do {
            let options = try TaoClientProbeOptions(arguments: Array(CommandLine.arguments.dropFirst()))
            Task.detached(priority: .userInitiated) {
                do {
                    let result = try await TaoClientProbe(options: options).run()
                    print("TAOS_PROBE_ACCOUNT_ID=\(result.clientAccountID)")
                    print("TAOS_PROBE_DEVICE_ID=\(result.probeDeviceID)")
                    print("TAOS_PROBE_BOT_ID=\(result.botAccountID)")
                    print("TAOS_PROBE_BOT_NAME=\(result.botName)")
                    print("TAOS_PROBE_BOT_ONLINE=\(result.botOnline)")
                    print("TAOS_PROBE_BOT_ONLINE_DEVICES=\(result.botOnlineDeviceIDs.joined(separator: ","))")
                    print("TAOS_PROBE_SENT=true")
                    print("TAOS_PROBE_DELIVERED_DEVICES=\(result.deliveredDeviceIDs.joined(separator: ","))")
                    print("TAOS_PROBE_REPLY=\(result.reply)")
                    print(String(format: "TAOS_PROBE_SECONDS=%.3f", result.elapsedSeconds))
                    exitCodeBox.set(0)
                } catch {
                    fputs("TAOS_PROBE_ERROR=\(Self.errorDescription(error))\n", stderr)
                    exitCodeBox.set(1)
                }
                semaphore.signal()
            }

            let waitTimeout = DispatchTime.now() + options.timeout + 5
            if semaphore.wait(timeout: waitTimeout) == .timedOut {
                fputs("TAOS_PROBE_ERROR=Probe timed out.\n", stderr)
                exit(1)
            }
            exit(exitCodeBox.value)
        } catch {
            fputs("TAOS_PROBE_ERROR=\(errorDescription(error))\n", stderr)
            exit(2)
        }
    }

    private nonisolated static func errorDescription(_ error: Error) -> String {
        let nsError = error as NSError
        var parts = ["\(nsError.domain) \(nsError.code): \(nsError.localizedDescription)"]
        if let failingURL = nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL {
            parts.append("url=\(failingURL.absoluteString)")
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            parts.append("underlying=\(underlying.domain) \(underlying.code): \(underlying.localizedDescription)")
        }
        return parts.joined(separator: " ")
    }
}

private nonisolated final class LockedExitCode: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: Int32 = 1

    var value: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return storedValue
    }

    func set(_ value: Int32) {
        lock.lock()
        storedValue = value
        lock.unlock()
    }
}

private nonisolated struct TaoClientProbeOptions: Sendable {
    var botAccountID: String
    var message: String
    var timeout: TimeInterval
    var serverURL: String?
    var useClientDevice: Bool

    init(arguments: [String]) throws {
        var botAccountID: String?
        var message = "swift client probe \(UUID().uuidString)"
        var timeout: TimeInterval = 10
        var serverURL: String?
        var useClientDevice = false
        var index = 0

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--probe-bot":
                botAccountID = try Self.value(after: argument, in: arguments, at: &index)
            case "--message":
                message = try Self.value(after: argument, in: arguments, at: &index)
            case "--timeout":
                let rawValue = try Self.value(after: argument, in: arguments, at: &index)
                guard let parsed = TimeInterval(rawValue), parsed > 0 else {
                    throw TaoProbeError.invalidArgument("--timeout must be a positive number.")
                }
                timeout = parsed
            case "--server-url":
                serverURL = try Self.value(after: argument, in: arguments, at: &index)
            case "--use-client-device":
                useClientDevice = true
            case "--help", "-h":
                throw TaoProbeError.help
            default:
                throw TaoProbeError.invalidArgument("Unknown argument: \(argument)")
            }
            index += 1
        }

        guard let botAccountID, !botAccountID.isEmpty else {
            throw TaoProbeError.invalidArgument("Missing --probe-bot ACCOUNT_ID.")
        }
        self.botAccountID = botAccountID
        self.message = message
        self.timeout = timeout
        self.serverURL = serverURL
        self.useClientDevice = useClientDevice
    }

    private static func value(after flag: String, in arguments: [String], at index: inout Int) throws -> String {
        let valueIndex = index + 1
        guard valueIndex < arguments.count else {
            throw TaoProbeError.invalidArgument("Missing value for \(flag).")
        }
        index = valueIndex
        return arguments[valueIndex]
    }
}

private nonisolated struct TaoClientProbeResult {
    var clientAccountID: String
    var probeDeviceID: String
    var botAccountID: String
    var botName: String
    var botOnline: Bool
    var botOnlineDeviceIDs: [String]
    var deliveredDeviceIDs: [String]
    var reply: String
    var elapsedSeconds: TimeInterval
}

private nonisolated struct TaoClientProbe {
    var options: TaoClientProbeOptions

    func run() async throws -> TaoClientProbeResult {
        printStage("load-snapshot")
        let snapshot = try loadSnapshot()
        guard let rawAccount = snapshot.account else {
            throw TaoProbeError.missingSnapshotAccount
        }

        let account = try TaoAccount.importRaw(rawAccount)
        let serverURL = normalizedServerURL(options.serverURL ?? snapshot.serverURL)
        let probeDeviceID = options.useClientDevice ? snapshot.deviceID : "taos-probe-\(UUID().uuidString)"
        printStage("resolve-contact")
        let contact = try await resolveContact(
            accountID: options.botAccountID,
            snapshot: snapshot,
            account: account,
            deviceID: probeDeviceID,
            serverURL: serverURL
        )

        let startedAt = Date()
        printStage("register-account")
        try await registerAccountIfNeeded(account: account, snapshot: snapshot, serverURL: serverURL)
        printStage("register-device")
        try await registerDeviceIfNeeded(account: account, deviceID: probeDeviceID, serverURL: serverURL)
        printStage("update-profile")
        try await updateAccountProfile(
            account: account,
            snapshot: snapshot,
            deviceID: probeDeviceID,
            serverURL: serverURL
        )
        printStage("presence")
        let presence = try await signedRequest(
            method: "GET",
            path: "/v1/presence/\(contact.accountID)",
            body: Data(),
            account: account,
            deviceID: probeDeviceID,
            serverURL: serverURL
        ) as PresenceResponsePayload
        printStage("subscribe")
        try await requestSubscription(account: account, deviceID: probeDeviceID, contact: contact, serverURL: serverURL)
        printStage("send")
        let sendResponse = try await send(
            Data(options.message.utf8),
            account: account,
            deviceID: probeDeviceID,
            contact: contact,
            serverURL: serverURL
        )
        printStage("wait-reply")
        let reply = try await waitForReply(
            from: contact.accountID,
            account: account,
            deviceID: probeDeviceID,
            serverURL: serverURL,
            deadline: Date().addingTimeInterval(options.timeout)
        )

        return TaoClientProbeResult(
            clientAccountID: account.accountID,
            probeDeviceID: probeDeviceID,
            botAccountID: contact.accountID,
            botName: contact.displayName,
            botOnline: presence.online,
            botOnlineDeviceIDs: presence.onlineDeviceIDs,
            deliveredDeviceIDs: sendResponse.deliveredDeviceIDs,
            reply: reply,
            elapsedSeconds: Date().timeIntervalSince(startedAt)
        )
    }

    private func printStage(_ stage: String) {
        print("TAOS_PROBE_STAGE=\(stage)")
        fflush(stdout)
    }

    /// The probe reads the installed app's own space.
    private var scope: TaoAppScope { Self.systemScope }
    private static let systemScope = TaoAppScope(places: .system())

    private func loadSnapshot() throws -> TaoClientSnapshot {
        printStage("snapshot-url")
        let url = Self.snapshotURL
        print("TAOS_PROBE_SNAPSHOT_PATH=\(url.path)")
        fflush(stdout)
        printStage("snapshot-exists")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw TaoProbeError.missingSnapshot(url.path)
        }
        printStage("snapshot-read")
        let state = TaoLocalStoreLayout.mac().stateFiles[0]
        guard let data = try scope.store.read(url, purpose: state.purpose) else {
            throw TaoProbeError.missingSnapshot(url.path)
        }
        print("TAOS_PROBE_SNAPSHOT_BYTES=\(data.count)")
        fflush(stdout)
        printStage("snapshot-decode")
        return try JSONDecoder().decode(TaoClientSnapshot.self, from: data)
    }

    private func resolveContact(
        accountID: String,
        snapshot: TaoClientSnapshot,
        account: TaoAccount,
        deviceID: String,
        serverURL: String
    ) async throws -> TaoProbeContact {
        if let snapshotContact = snapshot.contacts.first(where: { $0.accountID == accountID }) {
            return TaoProbeContact(
                accountID: snapshotContact.accountID,
                displayName: snapshotContact.displayName,
                encryptionPublicKey: snapshotContact.encryptionPublicKey
            )
        }

        let publicAccount = try await signedRequest(
            method: "GET",
            path: "/v1/accounts/\(accountID)",
            body: Data(),
            account: account,
            deviceID: deviceID,
            serverURL: serverURL
        ) as AccountPublicPayload
        return TaoProbeContact(
            accountID: publicAccount.accountID,
            displayName: publicAccount.displayName ?? "Bot \(shortAccount(publicAccount.accountID))",
            encryptionPublicKey: publicAccount.encryptionPublicKey
        )
    }

    private func registerAccountIfNeeded(account: TaoAccount, snapshot: TaoClientSnapshot, serverURL: String) async throws {
        do {
            printStage("register-account-payload")
            let registration = try account.registration(displayName: snapshot.displayName)
            let body = try JSON.data(registration)
            printStage("register-account-request")
            let _: AccountResponsePayload = try await request(
                method: "POST",
                path: "/v1/accounts",
                body: body,
                headers: [:],
                serverURL: serverURL
            )
        } catch TaoClientError.server(let message) where message.contains("account already exists") {
            return
        }
    }

    private func registerDeviceIfNeeded(account: TaoAccount, deviceID: String, serverURL: String) async throws {
        let payload = DeviceRegistrationRequest(deviceID: deviceID, label: "Terminal Probe")
        do {
            let _: DeviceResponsePayload = try await signedJSON(
                method: "POST",
                path: "/v1/devices",
                payload: payload,
                account: account,
                deviceID: deviceID,
                serverURL: serverURL
            )
        } catch TaoClientError.server(let message) where message.contains("device already exists") {
            return
        }
    }

    private func updateAccountProfile(
        account: TaoAccount,
        snapshot: TaoClientSnapshot,
        deviceID: String,
        serverURL: String
    ) async throws {
        let avatar = snapshot.profileAvatar.map {
            AccountAvatarPayload(
                kind: $0.kind,
                filename: $0.filename,
                mimeType: $0.mimeType,
                data: $0.data
            )
        }
        let payload = AccountProfileUpdatePayload(
            displayName: snapshot.displayName.trimmingCharacters(in: .whitespacesAndNewlines),
            avatar: avatar,
            clearAvatar: avatar == nil
        )
        let _: AccountPublicPayload = try await signedJSON(
            method: "PUT",
            path: "/v1/accounts/me/profile",
            payload: payload,
            account: account,
            deviceID: deviceID,
            serverURL: serverURL
        )
    }

    private func requestSubscription(
        account: TaoAccount,
        deviceID: String,
        contact: TaoProbeContact,
        serverURL: String
    ) async throws {
        let payload = SubscriptionRequestPayload(targetAccountID: contact.accountID)
        let _: SubscriptionResponsePayload = try await signedJSON(
            method: "POST",
            path: "/v1/subscriptions/request",
            payload: payload,
            account: account,
            deviceID: deviceID,
            serverURL: serverURL
        )
    }

    private func send(
        _ plaintext: Data,
        account: TaoAccount,
        deviceID: String,
        contact: TaoProbeContact,
        serverURL: String
    ) async throws -> SendMessageResponsePayload {
        let envelope = try account.messageEnvelope(
            senderDeviceID: deviceID,
            recipientAccountID: contact.accountID,
            recipientEncryptionPublicKey: contact.encryptionPublicKey,
            plaintext: plaintext, clock: scope.clock
        )
        var lastError: Error?
        for _ in 0..<10 {
            do {
                return try await signedRequest(
                    method: "POST",
                    path: "/v1/messages",
                    body: try JSON.data(envelope),
                    account: account,
                    deviceID: deviceID,
                    serverURL: serverURL
                )
            } catch TaoClientError.server(let message) where message.contains("accepted subscription required") {
                lastError = TaoClientError.server(message)
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        throw lastError ?? TaoClientError.server("message was not accepted")
    }

    private func waitForReply(
        from botAccountID: String,
        account: TaoAccount,
        deviceID: String,
        serverURL: String,
        deadline: Date
    ) async throws -> String {
        while Date() < deadline {
            let inbox = try await signedRequest(
                method: "GET",
                path: "/v1/inbox/\(deviceID)",
                body: Data(),
                account: account,
                deviceID: deviceID,
                serverURL: serverURL
            ) as InboxResponsePayload

            var acked: [String] = []
            var reply: String?
            for item in inbox.messages {
                guard item.envelope.senderAccountID == botAccountID else { continue }
                let decoded = try decodePlaintext(try account.decrypt(envelope: item.envelope))
                acked.append(item.envelope.messageID)
                if let text = decoded, !text.isEmpty {
                    reply = text
                    break
                }
            }

            if !acked.isEmpty {
                let payload = AckRequestPayload(messageIDs: acked)
                let _: AckResponsePayload = try await signedJSON(
                    method: "POST",
                    path: "/v1/inbox/\(deviceID)/ack",
                    payload: payload,
                    account: account,
                    deviceID: deviceID,
                    serverURL: serverURL
                )
            }

            if let reply {
                return reply
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        throw TaoProbeError.noReply
    }

    private func decodePlaintext(_ plaintext: Data) throws -> String? {
        guard !taoIsFileGrant(plaintext) else { return nil }
        if let iamPayload = try? JSONDecoder().decode(TaoIAMPayload.self, from: plaintext),
           iamPayload.version == "v1",
           iamPayload.kind == "tao-silence-iam" {
            return nil
        }

        if let payload = try? JSONDecoder().decode(TaoMessagePayload.self, from: plaintext),
           payload.version == "v1",
           payload.kind == "tao-silence-message" {
            return payload.text
        }

        return String(decoding: plaintext, as: UTF8.self)
    }

    private func signedJSON<T: Decodable, U: Encodable>(
        method: String,
        path: String,
        payload: U,
        account: TaoAccount,
        deviceID: String,
        serverURL: String
    ) async throws -> T {
        try await signedRequest(
            method: method,
            path: path,
            body: try JSON.data(payload),
            account: account,
            deviceID: deviceID,
            serverURL: serverURL
        )
    }

    private func signedRequest<T: Decodable>(
        method: String,
        path: String,
        body: Data,
        account: TaoAccount,
        deviceID: String,
        serverURL: String
    ) async throws -> T {
        try await request(
            method: method,
            path: path,
            body: body,
            headers: account.signedHeaders(method: method, path: path, body: body, deviceID: deviceID, url: URL(string: serverURL + path), clock: scope.clock),
            serverURL: serverURL
        )
    }

    private func request<T: Decodable>(
        method: String,
        path: String,
        body: Data,
        headers: [String: String],
        serverURL: String
    ) async throws -> T {
        guard let url = URL(string: serverURL + path) else {
            throw TaoClientError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if !body.isEmpty {
            request.httpBody = body
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TaoClientError.invalidResponse
        }
        guard 200..<300 ~= http.statusCode else {
            throw TaoClientError.server(String(decoding: data, as: UTF8.self))
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func normalizedServerURL(_ value: String) -> String {
        value.hasSuffix("/") ? String(value.dropLast()) : value
    }

    private static var snapshotURL: URL { TaoLocalStoreLayout.mac().stateFiles[0].sealed }
}

private nonisolated struct TaoProbeContact {
    var accountID: String
    var displayName: String
    var encryptionPublicKey: String
}

private nonisolated enum TaoProbeError: LocalizedError {
    case help
    case invalidArgument(String)
    case missingSnapshot(String)
    case missingSnapshotAccount
    case noReply

    var errorDescription: String? {
        switch self {
        case .help:
            """
            Usage: TaoS --probe-bot ACCOUNT_ID [--message TEXT] [--timeout SECONDS] [--server-url URL] [--use-client-device]
            """
        case .invalidArgument(let message):
            message
        case .missingSnapshot(let path):
            "Client snapshot not found at \(path). Open TaoS once before running the probe."
        case .missingSnapshotAccount:
            "Client snapshot does not contain a local account. Open TaoS and create/import an account first."
        case .noReply:
            "No bot reply arrived before the timeout."
        }
    }
}
#endif

enum QRCodeRenderer {
    static func image(from text: String) -> NSImage? {
        guard !text.isEmpty else { return nil }

        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"

        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else {
            return nil
        }

        let representation = NSCIImageRep(ciImage: output)
        let image = NSImage(size: representation.size)
        image.addRepresentation(representation)
        return image
    }
}

// MARK: - We, the server's shared chat (docs/client.md "We")


/// docs/protocol.md "Account transfer v2" (`TaoTransferV2Flow`).
extension TaoClientModel: TaoTransferV2Host {}

// MARK: - Calls (docs/protocol.md "Calls")

extension TaoClientModel: TaoSharedCallModel {
    /// Show in Chat: the chat with the message, scrolled to it and highlighted, as a reply jump does.
    func showMessage(_ messageID: UUID, contactID: String) {
        guard let message = messagesByContact[contactID, default: []].first(where: { $0.id == messageID }) else { return }
        if selectedContactID != contactID {
            selectedContactID = contactID
            commitRosterSelection(contactID: contactID)
        }
        revealMessage(message, contactID: contactID)
    }
}

extension TaoClientModel {
    /// A copy of We or of a group (`chatID`): an author's message, this account's own from another
    /// of its devices, a reaction or an edit (docs/protocol.md "Message features in We", "Group
    /// payloads"). False for what a shared chat does not show, which is dropped.
    @discardableResult
    func ingestSharedCopy(
        _ envelope: MessageEnvelopePayload,
        chatID: String,
        plaintext: Data,
        probe: TaoPlaintextProbe,
        ownAccountID: String,
        fromHistory: Bool,
        legacyServerSequence: Int? = nil
    ) -> Bool {
        let isOwn = envelope.senderAccountID == ownAccountID
        switch probe.v1Kind {
        case "tao-silence-reaction", "tao-silence-edit":
            // Anyone's reaction on any message; an edit only from the message's author, which
            // `applyMessageUpdate` checks (`isAuthor`). The chat is the routed one whatever the payload names.
            guard let (update, _) = Self.decodeMessageUpdate(
                plaintext, senderAccountID: envelope.senderAccountID, isSelf: false, probe: probe
            ) else { return false }
            switch update {
            case .reaction, .edit:
                applyMessageUpdate(update, contactID: chatID, actorAccountID: envelope.senderAccountID,
                                   stamp: TaoUpdateStamp(envelope, plaintext: plaintext))
                return true
            default:
                return false
            }
        case "tao-silence-message":
            break
        default:
            return false
        }
        guard let content = try? Self.decodeMessagePlaintext(plaintext, decodesIAMAvatar: false, probe: probe),
              content.iam == nil, content.secretRequest == nil, !content.isSkipped,
              !content.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || content.image != nil || content.audio != nil || content.file != nil
                || content.contactCard != nil || content.location != nil else {
            return false
        }
        // Its author deleted it (`applyTombstone`): a slow copy or a replay of it stays gone. A root
        // that comes late still takes the replies already here with it.
        let ids = [content.clientMessageID, envelope.messageID].compactMap { $0 }
        if deletedMessageIDs.containsAny(ids, chat: Self.deletionMemoryChat(chatID, author: envelope.senderAccountID)) {
            if content.threadRootMessageID == nil {
                applyDeletion(targets: ids, chat: chatID, author: envelope.senderAccountID, verifiedRoots: Set(ids))
            }
            return true
        }
        // A reply to a root its author deleted, whoever wrote the reply.
        if deletedMessageIDs.contains(content.threadRootMessageID, chat: Self.deletedThreadsMemoryChat(chatID)) {
            return true
        }
        // A message We already shows, under another transport id: its sender sealed it again (a send
        // retried after a relaunch). It keeps its place.
        if let clientMessageID = content.clientMessageID,
           messagesByContact[chatID]?.contains(where: {
               $0.clientMessageID == clientMessageID && $0.transportMessageID != nil
                   && $0.transportMessageID != envelope.messageID
           }) == true {
            return true
        }
        var message = TaoChatMessage(
            contactID: chatID,
            text: content.text,
            image: content.image,
            audio: content.audio,
            file: content.file,
            extraImages: content.extraImages,
            extraFiles: content.extraFiles,
            isOutgoing: isOwn,
            timestamp: taoSentAtDate(envelope.sentAt),
            sortSequence: envelope.serverSequence ?? legacyServerSequence,
            transportMessageID: envelope.messageID,
            threadRootMessageID: content.threadRootMessageID,
            clientMessageID: content.clientMessageID,
            forwardedFrom: content.forwardedFrom,
            replyTo: acceptedReply(content.replyTo, chat: chatID, threadRootID: content.threadRootMessageID),
            origin: content.origin,
            authorAccountID: isOwn ? nil : envelope.senderAccountID,
            contactCard: content.contactCard,
            location: content.location
        )
        if TaoGroups.isGroupID(chatID) {
            message.addressedTo = TaoGroupSend.addressedTo(in: plaintext)
            if !contacts.contains(where: { $0.id == chatID }) { syncGroupConversations() }
        } else {
            showWeConversation()
        }
        // The own copy is a sibling device's send, and history is a replay: neither is an arrival.
        if fromHistory || isOwn {
            appendOrRetimestampHistoryMessage(message)
        } else if appendMessage(message), let audio = message.audio {
            // An arrival of We plays and is transcribed as in a direct chat (M-AUD-05).
            if !isChatMuted(chatID) { playIncomingAudio(audio, contactID: chatID, messageID: message.id) }
            if audio.description?.nilIfEmpty == nil {
                transcribeIncomingAudio(audio, messageID: message.id)
            }
        }
        return true
    }
}

// MARK: - Deleting messages (docs/client.md "Deleting Messages", design-spec §4.14.8)

/// One deletion in the outbox: the tombstone each side is still owed, and the broker call. Both are
/// retried until the broker accepts them; persisted in `pending_deletions`.
private nonisolated struct TaoPendingDeletion: Codable, Hashable {
    var id = UUID()
    /// A contact's account id, the own id (Saved Messages) or `TaoWe.chatID`.
    var chat: String
    /// What the tombstone names: each message's client id, else its transport id.
    var targets: [String]
    var deletedAt: Int
    var request: TaoDeleteMessagesRequestPayload
    /// The local id of a message deleted while its send was in flight: the broker call waits for that
    /// send to end, or it could run before the broker stored the message.
    var messageID: UUID? = nil
    var sentToPeer = false
    var sentSelfSync = false
    /// The members of We that have a copy of the tombstone.
    var weAccepted: Set<String> = []
    var tombstoneDone = false
    var routeDone = false

    enum CodingKeys: String, CodingKey {
        case id
        case chat
        case targets
        case deletedAt = "deleted_at"
        case request
        case messageID = "message_id"
        case sentToPeer = "sent_to_peer"
        case sentSelfSync = "sent_self_sync"
        case weAccepted = "we_accepted"
        case tombstoneDone = "tombstone_done"
        case routeDone = "route_done"
    }
}

extension TaoClientModel {
    /// §4.14.2 item 13a: the broker deletes, the message has a target id, and in We it is one's own
    /// (and the account is still in We). In a direct chat and in Saved Messages any message may go,
    /// either side's.
    func canDelete(_ message: TaoChatMessage) -> Bool {
        supportsMessageDelete
            && message.targetMessageID != nil
            && TaoMessageDeletion.mayDelete(chatID: message.contactID, isOwn: message.isOutgoing)
            && (!TaoSharedChat.isShared(message.contactID) || canWrite(to: message.contactID))
    }

    /// Delete… — the menu item, the accessibility action and ⌫ all open the one dialog (§4.14.8).
    func beginDelete(_ message: TaoChatMessage) {
        guard canDelete(message) else { return }
        deleteRequest = TaoDeleteRequest(message: message)
    }

    /// ⌫: the bubble under the pointer (`hoveredMessageID`). False when there is none to delete, so
    /// the key passes through.
    func beginDeleteHoveredMessage() -> Bool {
        guard deleteRequest == nil, let id = hoveredMessageID,
              let message = message(withID: id), canDelete(message) else { return false }
        beginDelete(message)
        return true
    }

    func cancelDelete() {
        deleteRequest = nil
    }

    /// The dialog's title (§4.14.8): a root with replies takes its whole thread.
    func deleteConfirmationTitle(for message: TaoChatMessage) -> String {
        deletionThread(of: message).count > 1
            ? String(localized: "Delete thread?", comment: "Title of the confirmation that deletes a thread root and its replies")
            : String(localized: "Delete message?", comment: "Title of the delete-message confirmation")
    }

    /// The dialog's message (§4.14.8). There is no "delete for me", so it says who loses it.
    func deleteConfirmationText(for message: TaoChatMessage) -> String {
        let replies = deletionThread(of: message).count - 1
        guard replies == 0 else { return threadDeletionText(for: message, replies: replies) }
        if let record = groupRecord(message.contactID) {
            return TaoGroupText.deleteMessage(record.title)
        }
        if message.contactID == TaoWe.chatID {
            return String(localized: "It will be deleted for everyone in We.", comment: "Delete-message confirmation in We")
        }
        if message.contactID == account?.accountID {
            return String(localized: "It will be deleted on all your devices.", comment: "Delete-message confirmation in Saved Messages")
        }
        let name = contacts.first { $0.id == message.contactID }?.displayName ?? shortAccount(message.contactID)
        return String(
            localized: "It will be deleted for you and \(name) on every device.",
            comment: "Delete-message confirmation in a direct chat, with the contact's name"
        )
    }

    /// "This message and its N replies will be deleted …" — the whole thread goes (§4.14.8).
    private func threadDeletionText(for message: TaoChatMessage, replies: Int) -> String {
        if let record = groupRecord(message.contactID) {
            return TaoGroupText.deleteThread(record.title, replies: replies)
        }
        if message.contactID == TaoWe.chatID {
            return String(localized: "This message and its \(replies) replies will be deleted for everyone in We.",
                          comment: "Delete-thread confirmation in We, with the number of replies")
        }
        if message.contactID == account?.accountID {
            return String(localized: "This message and its \(replies) replies will be deleted on all your devices.",
                          comment: "Delete-thread confirmation in Saved Messages, with the number of replies")
        }
        let name = contacts.first { $0.id == message.contactID }?.displayName ?? shortAccount(message.contactID)
        return String(localized: "This message and its \(replies) replies will be deleted for you and \(name) on every device.",
                          comment: "Delete-thread confirmation in a direct chat, with the number of replies and the contact's name")
    }

    /// The dialog's **Delete**: the bubble goes at once (no spinner). The tombstones and the broker
    /// call wait in the outbox until they are accepted — a failure is retried, never undone. A
    /// pending message the broker never took is only dropped here.
    func deleteMessage(_ message: TaoChatMessage) {
        deleteRequest = nil
        guard canDelete(message), let current = self.message(withID: message.id) else { return }
        let thread = deletionThread(of: current)
        let neverAccepted = thread.allSatisfy { message in
            message.deliveryState == .pending
                && !pendingMessageIDsInFlight.contains(message.id)
                && (weAcceptedRecipients[message.id]?.isEmpty ?? true)
        }
        removeLocally(thread)
        guard !neverAccepted, !launchEnvironment.isHermetic else { return }
        queueDeletion(of: thread)
        outbox.sendDeletions()
    }

    /// The local half of a deletion this Mac makes: the messages go at once and are remembered.
    private func removeLocally(_ thread: [TaoChatMessage]) {
        guard let root = thread.first else { return }
        applyDeletion(
            targets: thread.flatMap { [$0.targetMessageID, $0.transportMessageID] }.compactMap { $0 },
            chat: root.contactID,
            author: TaoSharedChat.isShared(root.contactID) ? account?.accountID : nil
        )
        for message in thread {
            weAcceptedRecipients[message.id] = nil
        }
    }

    /// The outbox entry of one deletion — a message, or a root with the replies this Mac knows: the
    /// tombstone's targets and the broker call. In We the broker deletes only one's own copies (it
    /// takes everybody's replies with their root itself), so only those are named to it.
    private func queueDeletion(of thread: [TaoChatMessage]) {
        guard let root = thread.first else { return }
        let chat = root.contactID
        let own = TaoSharedChat.isShared(chat) ? thread.filter(\.isOutgoing) : thread
        // A file another message still shows (a forwarded copy shares it) stays.
        let referenced = Set(messagesByContact.values.joined().flatMap(Self.encryptedFileIDs(of:)))
        let request = TaoDeleteMessagesRequestPayload(
            chat: chat,
            clientMessageIDs: own.compactMap(\.clientMessageID).filter(TaoMessageDeletion.isValidKey),
            // The transport id finds the copies of a message without a client id, and those of one
            // sent before the broker kept deletion keys.
            messageIDs: own.compactMap(\.transportMessageID),
            fileIDs: own.flatMap(Self.encryptedFileIDs(of:)).filter { !referenced.contains($0) }
        )
        pendingDeletions.append(TaoPendingDeletion(
            chat: chat,
            // The root first: a tombstone names at most `maxIDs`, and the root takes its thread.
            targets: Array(thread.compactMap(\.targetMessageID).prefix(TaoMessageDeletion.maxIDs)),
            deletedAt: scope.clock.sentAtNow(),
            request: request,
            messageID: thread.first { pendingMessageIDsInFlight.contains($0.id) }?.id
        ))
        saveSnapshot()
    }

    /// The encrypted files a message's attachments live in, for the broker to delete with it.
    private static func encryptedFileIDs(of message: TaoChatMessage) -> [String] {
        blobFileIDs(of: message)
    }

    /// Every encrypted file the message's attachments name, the further photos and files included.
    private static func blobFileIDs(of message: TaoChatMessage) -> [String] {
        (message.images.map(\.blob) + [message.audio?.blob] + message.files.map(\.blob)).flatMap { $0?.fileIDs ?? [] }
    }

    /// Where the deletion memory keeps a chat's targets: the chat itself, and in We one set per
    /// author — a member's tombstone only ever stands for that member's own messages.
    nonisolated static func deletionMemoryChat(_ chat: String, author: String?) -> String {
        TaoSharedChat.isShared(chat) ? "\(chat):\(author ?? "")" : chat
    }

    /// The roots their authors deleted in a shared chat (We or a group).
    nonisolated static func deletedThreadsMemoryChat(_ chat: String) -> String {
        "\(chat)#threads"
    }

    /// The We roots their authors deleted: a reply to one is dropped, whoever wrote it. (A direct
    /// chat keeps its deleted roots with its other deleted ids.)
    nonisolated static let weDeletedThreadsMemoryChat = "\(TaoWe.chatID)#threads"

    /// What deleting `message` takes: the message, and for a thread root every reply this Mac has.
    private func deletionThread(of message: TaoChatMessage) -> [TaoChatMessage] {
        guard message.threadRootMessageID == nil, let rootID = message.threadIdentifier else { return [message] }
        return [message] + messagesByContact[message.contactID, default: []].filter { $0.threadRootMessageID == rootID }
    }

    /// Whether this message was deleted where it is (an older cache restored after the deletion).
    private func isDeleted(_ message: TaoChatMessage) -> Bool {
        guard TaoSharedChat.isShared(message.contactID) else {
            return deletedMessageIDs.containsAny(
                [message.clientMessageID, message.transportMessageID, message.threadRootMessageID],
                chat: message.contactID
            )
        }
        let author = message.isOutgoing ? account?.accountID : message.authorAccountID
        return deletedMessageIDs.containsAny(
            [message.clientMessageID, message.transportMessageID],
            chat: Self.deletionMemoryChat(message.contactID, author: author)
        ) || deletedMessageIDs.contains(message.threadRootMessageID, chat: Self.deletedThreadsMemoryChat(message.contactID))
    }

    /// Every id deleted in a chat, in We whoever wrote it.
    private func deletedIDs(in chat: String) -> Set<String> {
        guard TaoSharedChat.isShared(chat) else { return deletedMessageIDs.idsByChat[chat] ?? [] }
        let prefix = "\(chat):"
        return deletedMessageIDs.idsByChat.reduce(into: []) { ids, entry in
            if entry.key.hasPrefix(prefix) { ids.formUnion(entry.value) }
        }
    }

    /// A reaction, an edit or a stream chunk for a message deleted in that chat: dropped, so nothing
    /// comes back (a stream chunk would otherwise make the message anew).
    private func isUpdateForDeletedMessage(_ update: TaoMessageUpdate, chat: String) -> Bool {
        switch update {
        case let .reaction(target, _, _), let .edit(target, _), let .streamDelta(target, _), let .streamDone(target, _):
            deletedMessageIDs.contains(target, chat: chat)
        case let .location(payload):
            deletedMessageIDs.contains(payload.targetClientMessageID, chat: chat)
        case .read, .secretResponse:
            false
        }
    }

    /// A `tao-silence-delete`, live or from history: its targets go from its own chat only (the
    /// sender's, or the one a self-sync copy names), in We only the sender's own messages. Targets
    /// this Mac never had are remembered all the same.
    func applyTombstone(_ envelope: MessageEnvelopePayload, plaintext: Data, ownAccountID: String) {
        guard let tombstone = TaoDeletePayload.decode(plaintext),
              let chat = TaoMessageDeletion.chat(of: envelope, tombstone: tombstone, ownAccountID: ownAccountID) else {
            return
        }
        applyDeletion(
            targets: Array(tombstone.targetClientMessageIDs.prefix(TaoMessageDeletion.maxIDs)),
            chat: chat,
            author: TaoSharedChat.isShared(chat) ? envelope.senderAccountID : nil
        )
    }

    /// Removes the messages of `chat` that `targets` name — by client or transport id; in We only the
    /// ones `author` wrote — and with a root its whole thread, whoever wrote the replies
    /// (docs/protocol.md "A thread goes with its root"). In a direct chat any id a tombstone names may
    /// be a root; in We only a root its author deleted takes its thread: one here, or one of
    /// `verifiedRoots`. Every target is remembered, and every deleted root, so a late copy of either
    /// and a late reply stay gone.
    @discardableResult
    private func applyDeletion(
        targets: [String],
        chat: String,
        author: String?,
        verifiedRoots: Set<String> = []
    ) -> [TaoChatMessage] {
        let ids = Set(targets.filter { !$0.isEmpty })
        guard !ids.isEmpty else { return [] }
        deletedMessageIDs.insert(ids, chat: Self.deletionMemoryChat(chat, author: author))
        let isWe = TaoSharedChat.isShared(chat)
        let ownAccountID = account?.accountID
        func isTarget(_ message: TaoChatMessage) -> Bool {
            guard message.clientMessageID.map(ids.contains) == true
                    || message.transportMessageID.map(ids.contains) == true else { return false }
            return !isWe || (message.isOutgoing ? ownAccountID : message.authorAccountID) == author
        }
        var threadRoots = isWe ? verifiedRoots : ids
        for message in (replayedMessagesByContact ?? messagesByContact)[chat, default: []]
        where message.threadRootMessageID == nil && isTarget(message) {
            threadRoots.formUnion([message.clientMessageID, message.transportMessageID].compactMap { $0 })
        }
        deletedMessageIDs.insert(threadRoots, chat: isWe ? Self.deletedThreadsMemoryChat(chat) : chat)
        var removed: [TaoChatMessage] = []
        _ = editMessages(of: chat) { list in
            list.removeAll { message in
                guard isTarget(message) || message.threadRootMessageID.map(threadRoots.contains) == true else {
                    return false
                }
                removed.append(message)
                return true
            }
            return !removed.isEmpty
        }
        if !removed.isEmpty {
            cleanUpAfterDeletion(removed, chat: chat)
        }
        if !isReplayingHistory {
            saveSnapshot()
        }
        return removed
    }

    /// Everything that pointed at the removed messages: this account's pins on them (here and on the
    /// broker), the open thread of a removed root, an edit in progress, the player, the unread
    /// count, reply notices, delivered notifications and the cached attachment bytes.
    private func cleanUpAfterDeletion(_ removed: [TaoChatMessage], chat: String) {
        let removedIDs = Set(removed.map(\.id))
        if let pins = pinsByContact[chat] {
            let stale = pins.filter { pin in removed.contains { messageMatches(pin: pin, message: $0) } }
            if !stale.isEmpty {
                pinsByContact[chat] = pins.filter { !stale.contains($0) }
                unpinDeletedMessages(stale, chat: chat)
            }
        }
        // The thread of a deleted root went with it.
        if let rootID = selectedThreadRootMessageID, removedIDs.contains(rootID) {
            selectedThreadRootMessageID = nil
        }
        if let rootID = detachedThreadRootMessageID, removedIDs.contains(rootID) {
            detachedThreadRootMessageID = nil
        }
        if let editing = composerStates[chat]?.editingMessageID, removedIDs.contains(editing) {
            cancelEdit(for: chat)
        }
        for (rootID, state) in threadComposerStates {
            if removedIDs.contains(rootID) {
                threadComposerStates[rootID] = nil
            } else if let editing = state.editingMessageID, removedIDs.contains(editing) {
                cancelThreadEdit(for: rootID)
            }
        }
        if let target = scrollTargetMessageID, removedIDs.contains(target) {
            scrollTargetMessageID = nil
        }
        if let request = forwardRequest, let message = request.message, removedIDs.contains(message.id) {
            forwardRequest = nil
        }
        if let request = deleteRequest, removedIDs.contains(request.message.id) {
            deleteRequest = nil
        }
        if let hovered = hoveredMessageID, removedIDs.contains(hovered) {
            hoveredMessageID = nil
        }
        if let playing = playback.currentMessageID, removedIDs.contains(playing) {
            playback.stop()
        }
        if !isReplayingHistory {
            adjustUnreadAfterDeletion(removed, chat: chat)
        }
        if var notices = threadReplyNoticesByContact[chat] {
            let removedRoots = Set(removed.compactMap(\.threadIdentifier))
            for (rootID, notice) in notices {
                if removedRoots.contains(rootID) {
                    notices[rootID] = nil
                } else if removedIDs.contains(notice.latestReplyID) {
                    notices[rootID] = notice.count > 1
                        ? TaoThreadReplyNotice(count: notice.count - 1, latestReplyID: notice.latestReplyID)
                        : nil
                }
            }
            if threadReplyNoticesByContact[chat] != notices {
                threadReplyNoticesByContact[chat] = notices.isEmpty ? nil : notices
            }
        }
        let transportIDs = Set(removed.compactMap(\.transportMessageID))
        if !transportIDs.isEmpty {
            deliveredMessageNotificationRemover(transportIDs)
        }
        removeCachedAttachments(of: removed)
    }

    /// A deleted unread message no longer counts. The ones from the first unread on are taken off the
    /// count; when the anchor itself went, the next unread message takes its place.
    private func adjustUnreadAfterDeletion(_ removed: [TaoChatMessage], chat: String) {
        let unread = removed.filter { !$0.isOutgoing && !$0.isQuiet }
        guard !unread.isEmpty, let count = unreadCountsByContact[chat], count > 0,
              let anchorID = firstUnreadMessageIDByContact[chat] else { return }
        let remaining = messagesByContact[chat, default: []]
        guard let anchor = removed.first(where: { $0.id == anchorID }) ?? remaining.first(where: { $0.id == anchorID })
        else { return }
        let counted = unread.filter { $0.timestamp >= anchor.timestamp }.count
        guard counted > 0 else { return }
        let left = max(0, count - counted)
        if left == 0 {
            unreadCountsByContact[chat] = nil
            firstUnreadMessageIDByContact[chat] = nil
            firstUnreadIsThreadReplyByContact[chat] = nil
            return
        }
        unreadCountsByContact[chat] = left
        guard removed.contains(where: { $0.id == anchorID }) else { return }
        let next = remaining
            .filter { !$0.isOutgoing && !$0.isQuiet && $0.timestamp >= anchor.timestamp }
            .min { $0.timestamp < $1.timestamp }
        firstUnreadMessageIDByContact[chat] = next.flatMap(unreadAnchorID(for:))
        firstUnreadIsThreadReplyByContact[chat] = next.map { $0.threadRootMessageID != nil }
    }

    /// Each account keeps its own pins (docs/protocol.md "Pinned Messages"), so this account takes
    /// its pin off a deleted message itself. Another device of it may have done so already (404).
    private func unpinDeletedMessages(_ pins: [TaoPinnedMessage], chat: String) {
        guard !launchEnvironment.isHermetic, !TaoSharedChat.isShared(chat) else { return }
        Task { [weak self] in
            for pin in pins {
                guard let self else { return }
                let _: PinnedMessagePayload? = try? await self.signedRequest(
                    method: "DELETE",
                    path: "/v1/chats/\(chat)/pins/\(pin.pinID)",
                    body: Data()
                )
            }
        }
    }

    /// The bytes of a deleted message's attachments, unless another message still shows them (a
    /// forwarded copy shares its store file and, for the same recipient, its encrypted file).
    private func removeCachedAttachments(of removed: [TaoChatMessage]) {
        guard !launchEnvironment.isHermetic else { return }
        var storageIDs: Set<String> = []
        var fileIDs: Set<String> = []
        for message in removed {
            for (storageID, blob) in Self.attachmentReferences(of: message) {
                storageIDs.insert(storageID)
                if let blob { fileIDs.formUnion(blob.fileIDs) }
            }
        }
        for message in (replayedMessagesByContact ?? messagesByContact).values.joined() {
            for (storageID, blob) in Self.attachmentReferences(of: message) {
                storageIDs.remove(storageID)
                if let blob { fileIDs.subtract(blob.fileIDs) }
            }
        }
        for contact in contacts {
            if let avatar = contact.avatar { storageIDs.remove(avatar.storageID) }
        }
        if let avatar = profileAvatar { storageIDs.remove(avatar.storageID) }
        guard !storageIDs.isEmpty || !fileIDs.isEmpty else { return }
        let scope = scope
        let cacheScope = fileCacheScope
        Task.detached(priority: .utility) {
            for id in storageIDs { scope.attachments.remove(id) }
            if let cacheScope {
                for id in fileIDs { scope.files.remove(scope: cacheScope, id: id) }
            }
        }
    }

    private static func attachmentReferences(of message: TaoChatMessage) -> [(String, TaoEncryptedFileReference?)] {
        var references: [(String, TaoEncryptedFileReference?)] = []
        for image in message.images { references.append((image.storageID, image.blob)) }
        if let audio = message.audio { references.append((audio.storageID, audio.blob)) }
        for file in message.files { references.append((file.storageID, file.blob)) }
        return references
    }

    /// The outbox half: for each pending deletion the tombstones still owed, then the broker call.
    /// Whatever fails stays for the next round (`retryPendingMessages`).
    private func deliverPendingDeletions() async {
        guard !isDeliveringDeletions, !pendingDeletions.isEmpty, !launchEnvironment.isHermetic,
              let session = savedClientSession else { return }
        isDeliveringDeletions = true
        defer { isDeliveringDeletions = false }
        do {
            try await ensureServerReady()
        } catch {
            return
        }
        await flushPendingDeletions(session: session)
    }

    private func flushPendingDeletions(session: TaoSavedClientSession) async {
        for id in pendingDeletions.map(\.id) {
            guard (try? validateSavedClientSession(session)) != nil,
                  var deletion = pendingDeletions.first(where: { $0.id == id }) else { return }
            if let messageID = deletion.messageID, pendingMessageIDsInFlight.contains(messageID) {
                continue
            }
            do {
                if !deletion.tombstoneDone {
                    try await sendTombstone(&deletion)
                }
                if !deletion.routeDone {
                    for batch in deletion.request.batches {
                        let _: TaoDeleteMessagesResponsePayload = try await signedJSON(
                            method: "POST",
                            path: "/v1/messages/delete",
                            payload: batch
                        )
                    }
                    deletion.routeDone = true
                }
            } catch {
                status = String(localized: "Delete failed, will retry: \(error.localizedDescription)", comment: "Activity line; the message is sent again by itself")
            }
            guard (try? validateSavedClientSession(session)) != nil else { return }
            if let index = pendingDeletions.firstIndex(where: { $0.id == id }) {
                if deletion.tombstoneDone && deletion.routeDone {
                    pendingDeletions.remove(at: index)
                } else {
                    pendingDeletions[index] = deletion
                }
                saveSnapshot()
            }
        }
    }

    /// The tombstone (docs/protocol.md "Deleting Messages" step 1), never pushed and without deletion
    /// keys: to the peer plus the self-sync copy; in Saved Messages the self-sync copy only; in We a
    /// copy per member. Each half is recorded as it is accepted, so a retry sends only the rest.
    private func sendTombstone(_ deletion: inout TaoPendingDeletion) async throws {
        guard let account else { throw TaoClientError.missingAccount }
        let chat = deletion.chat
        if TaoGroups.isGroupID(chat) {
            // Out of the group, or in an archived one, nobody takes a copy: nothing is left to do
            // but the broker call (a former member's is refused too).
            guard let record = groupRecord(chat), record.canWrite(ownAccountID: account.accountID) else {
                deletion.tombstoneDone = true
                if groupRecord(chat)?.member != true { deletion.routeDone = true }
                return
            }
            let plaintext = try Self.deletePlaintext(targets: deletion.targets, deletedAt: deletion.deletedAt, chat: chat)
            var accepted = deletion.weAccepted
            do {
                if try await sendGroupUpdate(plaintext, groupID: chat, kind: TaoGroups.deleteKind, target: nil, accepted: &accepted) {
                    deletion.tombstoneDone = true
                }
            } catch {
                deletion.weAccepted = accepted
                throw error
            }
            deletion.weAccepted = accepted
            return
        }
        if chat == TaoWe.chatID {
            // Out of We, nobody takes a copy and the broker refuses the call: nothing is left to do.
            guard weState?.member != false else {
                deletion.tombstoneDone = true
                deletion.routeDone = true
                return
            }
            let plaintext = try Self.deletePlaintext(targets: deletion.targets, deletedAt: deletion.deletedAt, chat: TaoWe.chatID)
            var accepted = deletion.weAccepted
            do {
                _ = try await sendWeCopies(of: plaintext, accepted: &accepted, ownAccountID: account.accountID)
            } catch {
                deletion.weAccepted = accepted
                throw error
            }
            deletion.weAccepted = accepted
            if let state = weState, TaoWe.recipientsOwed(members: trustedWeMembers(state.sealableMembers(signedListRequired: requiresSignedWeList)), accepted: accepted).isEmpty {
                deletion.tombstoneDone = true
            }
            return
        }
        if chat == account.accountID {
            ensureSavedMessagesContact()
            guard let saved = contacts.first(where: { $0.accountID == account.accountID }) else { return }
            // `sendMessage` names the owner as the sync recipient on the way to Saved Messages.
            _ = try await sendMessage(
                Self.deletePlaintext(targets: deletion.targets, deletedAt: deletion.deletedAt),
                to: saved
            )
            deletion.tombstoneDone = true
            return
        }
        if !deletion.sentToPeer {
            if let contact = contacts.first(where: { $0.id == chat }) {
                do {
                    _ = try await sendMessage(
                        Self.deletePlaintext(targets: deletion.targets, deletedAt: deletion.deletedAt),
                        to: contact,
                        pushBehavior: "suppress"
                    )
                } catch TaoClientError.server(let message) where message.contains("accepted subscription required") {
                    // The peer is no longer subscribed to this account: there is nobody to tell.
                }
            }
            deletion.sentToPeer = true
        }
        if !deletion.sentSelfSync {
            try await sendSelfSyncMessage(Self.deletePlaintext(
                targets: deletion.targets,
                deletedAt: deletion.deletedAt,
                syncRecipientAccountID: chat
            ))
            deletion.sentSelfSync = true
        }
        deletion.tombstoneDone = true
    }
}

// MARK: - Contact cards (docs/client.md "Contact Cards", design-spec §4.9, §4.15)

extension TaoClientModel {
    /// The forward picker's choice for **Share Contact…**: that chat gets the card at once.
    func shareContactCard(_ contact: TaoContact, to chatID: String) {
        forwardRequest = nil
        guard let target = contacts.first(where: { $0.id == chatID }), canWrite(to: target.id) else { return }
        Task { [weak self] in
            await self?.sendContactCard(of: contact, to: target)
        }
    }

    private func sendContactCard(of contact: TaoContact, to target: TaoContact) async {
        let chatName = target.accountID == account?.accountID
            ? String(localized: "Saved Messages")
            : target.displayName
        do {
            let card = try await contactCard(for: contact)
            appendOutgoing(text: "", image: nil, audio: nil, file: nil, contactCard: card, to: target)
            // G-17 class A (§4.21): the card goes to another chat than the one on screen.
            report(String(localized: "Sent \(contact.displayName)'s contact to \(chatName).", comment: "Toast"), kind: .success)
        } catch {
            report(String(localized: "Sharing \(contact.displayName) failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    /// A contact's card: its id, both public keys and its kind. The roster keeps only the encryption
    /// key, so the signing key comes from the account itself; when the broker's encryption key is not
    /// the one this Mac holds, nothing is sent.
    private func contactCard(for contact: TaoContact) async throws -> TaoContactCard {
        guard !launchEnvironment.isHermetic else {
            // No broker to ask: a hermetic launch's cards carry the one key this Mac holds.
            return TaoContactCard(accountID: contact.accountID, displayName: contact.displayName,
                                  kind: contact.isBot ? "bot" : "person",
                                  signingPublicKey: contact.encryptionPublicKey,
                                  encryptionPublicKey: contact.encryptionPublicKey)
        }
        try await ensureServerReady()
        let publicAccount: AccountPublicPayload = try await signedRequest(
            method: "GET",
            path: "/v1/accounts/\(contact.accountID)",
            body: Data()
        )
        noteFrozenMark(publicAccount)
        guard publicAccount.accountID == contact.accountID,
              publicAccount.encryptionPublicKey == contact.encryptionPublicKey else {
            throw TaoClientError.server(String(localized: "The keys of \(contact.displayName) don't match the server's."))
        }
        return TaoContactCard(
            accountID: contact.accountID,
            displayName: contact.displayName,
            kind: publicAccount.kind ?? (contact.isBot ? "bot" : nil),
            signingPublicKey: publicAccount.signingPublicKey,
            encryptionPublicKey: publicAccount.encryptionPublicKey
        )
    }

    /// What a card's button does (§4.9): nothing for one's own account, Message for a contact, Add
    /// for anyone else.
    func contactCardIsOwn(_ card: TaoContactCard) -> Bool {
        card.accountID == account?.accountID
    }

    func contactCardContact(_ card: TaoContactCard) -> TaoContact? {
        contacts.first { $0.accountID == card.accountID && !$0.isSharedChat }
    }

    /// docs/client.md "Technical accounts": a card naming a known technical contact suggests
    /// nothing — no Message, no Add.
    func contactCardIsTechnical(_ card: TaoContactCard) -> Bool {
        contactCardContact(card)?.isTechnical == true
    }

    func openContactCardChat(_ card: TaoContactCard) {
        guard let contact = contactCardContact(card) else { return }
        commitRosterSelection(contactID: contact.id)
    }

    /// **Add** (docs/client.md "Contact Cards"): the card's keys against `GET /v1/accounts/{id}`
    /// first — a mismatch adds nothing — then as adding by account id does: the subscription
    /// request, the roster entry with the card's kind, one roster pull.
    func addContact(from card: TaoContactCard) {
        guard card.isValid, !contactCardIsOwn(card), !addingContactCardIDs.contains(card.accountID) else { return }
        if contactCardContact(card) != nil {
            openContactCardChat(card)
            return
        }
        addingContactCardIDs.insert(card.accountID)
        Task { [weak self] in
            await self?.addContactFromCard(card)
            self?.addingContactCardIDs.remove(card.accountID)
        }
    }

    private func addContactFromCard(_ card: TaoContactCard) async {
        let kind: TaoContactKind = card.isBot ? .bot : .person
        guard !launchEnvironment.isHermetic else {
            upsertContact(TaoContact(accountID: card.accountID, displayName: card.name,
                                     encryptionPublicKey: card.encryptionPublicKey, avatar: nil, kind: kind))
            saveSnapshot()
            report(String(localized: "Added \(card.name).", comment: "Toast; the argument is the contact\'s name"), kind: .success)
            return
        }
        do {
            try await ensureServerReady()
            let publicAccount: AccountPublicPayload = try await signedRequest(
                method: "GET",
                path: "/v1/accounts/\(card.accountID)",
                body: Data()
            )
            noteFrozenMark(publicAccount)
            guard card.keysMatch(publicAccount) else {
                report(String(localized: "The keys of \(card.name) don't match the server's. Not added.", comment: "Toast"), kind: .error)
                return
            }
            let contact = TaoContact(
                accountID: card.accountID,
                displayName: card.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    ?? publicAccount.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    ?? "Contact \(shortAccount(card.accountID))",
                encryptionPublicKey: publicAccount.encryptionPublicKey,
                avatar: publicAccount.avatar.flatMap { try? TaoImageAttachment(payload: $0) }?.avatarSized(),
                kind: kind,
                avatarVideo: publicAccount.avatarVideo,
                signingPublicKey: publicAccount.signingPublicKey,
                keyBundle: publicAccount.keyBundle,
                trust: publicAccount.accountTrust,
                acceptsCalls: publicAccount.acceptsCalls == true,
                technical: publicAccount.technical == true,
                notificationSound: publicAccount.notificationSound
            )
            // A bot then accepts on its own; a person answers the request.
            try await requestSubscriptionForSend(contact: contact)
            upsertContact(contact)
            _ = try? await upsertRosterEntry(
                contact,
                displayNameOverride: nil,
                assertsKind: card.kind == "bot" || card.kind == "person"
            )
            await syncRosterFromServer()
            dropContactRequest(contact.id)
            saveSnapshot()
            report(String(localized: "Added \(card.name).", comment: "Toast; the argument is the contact\'s name"), kind: .success)
        } catch {
            report(String(localized: "Adding \(card.name) failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
    }

    /// The face on a card (§4.9): the contact's own avatar, or the account's public one
    /// (`GET /v1/accounts/{id}/avatar`), fetched once per launch.
    func contactCardAvatar(_ card: TaoContactCard) async -> Data? {
        if let avatar = contactCardContact(card)?.avatar {
            return avatar.data
        }
        if contactCardIsOwn(card) {
            return profileAvatar?.data
        }
        if let cached = contactCardAvatars[card.accountID] {
            return cached
        }
        guard !launchEnvironment.isHermetic,
              TaoQRCodePayload.accountID(from: card.accountID) == card.accountID,
              let url = URL(string: serverURL + "/v1/accounts/\(card.accountID)/avatar") else { return nil }
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              data.count <= Self.maxProfileAvatarBytes,
              NSImage(data: data) != nil else { return nil }
        contactCardAvatars[card.accountID] = data
        return data
    }
}


#if DEBUG
// MARK: - Demo mode (DEBUG builds only)
//
// Kept in this file because the seed needs the fileprivate `TaoContact` / `TaoChatMessage`
// initializers and the model's private state. Everything here lives in memory: demo mode is a
// hermetic launch, so `saveSnapshot()` never runs and every request helper throws.
//
// The cast and the conversations are spec §11.2 / §11.3. State that today's model cannot hold yet
// (chat pins, manual unread, first-unread anchors, reaction names, audio duration, per-chat drafts)
// is seeded by the step that adds it — see plan §2.2 "future seeds".

extension TaoClientModel {
    /// Runs from `init` in place of `loadSnapshot()`.
    private func seedDemoData(_ options: TaoDemoOptions) {
        let now = Date()
        // Deterministic keys, kept in memory and never saved: the Keychain is untouched in demo
        // mode, and the account id and key fingerprint are identical in every screenshot.
        let ownAccount = TaoDemoSeed.ownAccount()
        account = ownAccount
        displayName = TaoDemoSeed.ownDisplayName
        deviceLabel = TaoDemoSeed.ownDeviceLabel
        deviceID = TaoDemoSeed.ownDeviceID
        profileAvatar = TaoDemoSeed.ownAvatar()
        audioInputDevices = [TaoAudioDevice(id: "demo-input", name: "MacBook Pro Microphone")]
        audioOutputDevices = [TaoAudioDevice(id: "demo-output", name: "MacBook Pro Speakers")]
        selectedAudioInputDeviceID = "demo-input"
        selectedAudioOutputDeviceID = "demo-output"
        // Issued by and containing the demo account, so Share My Contact renders without a server.
        contactShareBundle = TaoDemoSeed.contactShareBundle(
            for: ownAccount,
            displayName: TaoDemoSeed.ownDisplayName,
            now: now
        )

        switch options.scenario {
        case .family, .bots, .empty, .onboarding:
            markClientOnline()
            status = "Ready."
            setSyncPhase(.ready)
        case .offline:
            isClientOnline = false
            clientReconnectAttempt = 3
            clientReconnectDelaySeconds = 8
            status = "Inbox failed: The Internet connection appears to be offline."
            setSyncPhase(.ready)
        }

        // `-TaoSDemoError "<message>"` is an error toast (G-17), on top of the status line.
        // Set before the empty scenarios return, so it reaches every scenario.
        if let errorMessage = options.errorMessage {
            report(errorMessage, kind: .error)
        }

        // `-TaoSDemoStage skeleton` (M6): the one state that draws the sidebar's placeholder rows —
        // an empty roster while the startup sync is still running (§4.3.2 "States"). It replaces the
        // scenario's cast rather than adding to it, because a skeleton next to real rows is not a
        // state the app can be in.
        if options.stage == .skeleton {
            contacts = []
            setStatus(TaoStatusText.syncingContacts, .startup)
            setSyncPhase(.syncingContacts)
            return
        }

        // macOS has no onboarding flow (that is iOS's Welcome page), so `onboarding` looks like
        // `empty` here — plan §2.2 item 4.
        guard options.scenario != .empty, options.scenario != .onboarding else { return }

        let cast = TaoDemoSeed.family(ownAccountID: ownAccount.accountID, now: now, scenario: options.scenario)
        let we = demoWe(contacts: cast.contacts, ownAccountID: ownAccount.accountID, now: now)
        contacts = cast.contacts + [.we]
        weState = we.state
        // docs/group-chats.md §6.7: the family's group, which Anna manages, with its bot and a guest.
        let group = TaoDemoSeed.familyGroup(cast: cast.contacts, own: ownAccount, now: now)
        if let group {
            supportsGroups = true
            groupsState = group.state
            accountPins = group.pins
            syncGroupConversations()
        }
        unreadCountsByContact = cast.unreadCounts
        if group != nil { unreadCountsByContact[TaoGroupDemo.groupID] = 2 }
        pinsByContact = cast.pins
        bannersByContact = cast.banners
        if options.stage == .muted { seedDemoMutes() }
        if options.stage == .call || options.stage == .callIncoming || options.stage == .callNoMicrophone,
           let peer = cast.contacts.first(where: { $0.kind == .person && !$0.isWe }) {
            supportsCalls = true
            let ringing = options.stage == .callIncoming
            var session = TaoCallSession(
                id: "demo-call", uuid: UUID(), peerAccountID: peer.accountID, peerName: peer.displayName,
                isOutgoing: !ringing, phase: ringing ? .ringing : .talking,
                talkingSince: ringing ? nil : now.addingTimeInterval(-42), key: ""
            )
            session.isMicrophoneUnavailable = options.stage == .callNoMicrophone
            calls.debugPresent(session)
        }
        if let peer = cast.contacts.first(where: { $0.kind == .person && !$0.isWe }),
           calls.debugPresentVideo(stage: options.stage?.rawValue, peerAccountID: peer.accountID, peerName: peer.displayName, now: now) {
            supportsCalls = true
        }
        onlineContactAccountIDs = options.scenario == .offline ? [] : cast.onlineBotIDs
        // Assigned once: its didSet wipes every list cache.
        let groupMessages = group?.messages ?? []
        messagesByContact = Dictionary(grouping: cast.messages + we.messages + groupMessages, by: \.contactID)
        // A message sent now must sort after every seeded one.
        observeSortSequences(in: cast.messages + we.messages + groupMessages)
        // G-04: Weather was pinned last, so it sits at the very top; Mom follows (spec §11.2).
        pinnedChatIDs = cast.pinnedChatIDs
        // G-08: Masha carries a manual unread badge of 1 and no separator (spec §11.2).
        for contactID in cast.manuallyUnreadIDs {
            markChatUnread(contactID)
        }
        // G-07: Mom, Dad and Weather stopped being read somewhere; opening one of those chats turns
        // its anchor into the "Unread Messages" band, through the same `markChatRead` a real chat
        // takes. Masha's manual badge deliberately has no anchor and therefore no band.
        firstUnreadMessageIDByContact = cast.firstUnreadAnchors
        // G-10: the Assistant's newest message is a live stream, so the list and the header type.
        if cast.messages.contains(where: { $0.isStreaming }) {
            markTyping(TaoDemoSeed.assistantID)
        }
        // G-05: Grandma Lena's unsent birthday message is the seeded "Draft:" rung of §11.2.
        if contacts.contains(where: { $0.id == TaoDemoSeed.grandmaID }) {
            setDraftText(TaoDemoSeed.grandmaDraft, for: TaoDemoSeed.grandmaID)
        }
        selectedContactID = demoInitialChatID(named: options.initialChatName)
        if options.stage == .callAgent || options.stage == .callSummary {
            seedDemoAgentCall(now: now, isOnCall: options.stage == .callAgent)
            if options.initialChatName == nil { selectedContactID = TaoDemoSeed.assistantID }
        }

        if let composer = options.composer, let contactID = selectedContactID {
            seedDemoComposer(composer, for: contactID)
        }

        if options.isStress {
            startDemoStressStream()
        }
    }

    /// `-TaoSDemoStage callAgent|callSummary`: the Assistant takes calls, and a
    /// call with it shows four things through the real path — each one a chat message whose tiles the
    /// engine gets — then, for `callSummary`, the call line and the summary that follow a hang-up.
    private func seedDemoAgentCall(now: Date, isOnCall: Bool) {
        let contactID = TaoDemoSeed.assistantID
        guard let index = contacts.firstIndex(where: { $0.id == contactID }) else { return }
        contacts[index].acceptsCalls = true
        supportsCalls = true
        let callID = "demo-agent-call"
        if isOnCall {
            var session = TaoCallSession(
                id: callID, uuid: UUID(), peerAccountID: contactID, peerName: contacts[index].displayName,
                isOutgoing: true, phase: .talking, talkingSince: now.addingTimeInterval(-204), key: ""
            )
            session.agent = TaoCallAgent(state: .speaking, turn: 3, heard: "What's the weather tomorrow?",
                                         saying: "Tomorrow will be sunny, around fourteen degrees.")
            calls.debugPresent(session)
        }
        let shown = TaoDemoSeed.agentCallMessages(contactID: contactID, now: now)
        for message in shown {
            if isOnCall, let artifact = callArtifact(for: message) { calls.addArtifact(artifact) }
            appendMessage(message)
        }
        guard !isOnCall else { return }
        let record = TaoCallRecord(callID: callID, media: TaoCalls.audio, outcome: "answered", durationMs: 204_000)
        appendMessage(TaoChatMessage(contactID: contactID, text: record.label(isOutgoing: true), isOutgoing: true,
                                     timestamp: now.addingTimeInterval(-40), clientMessageID: "demo-agent-call-line"))
        appendMessage(TaoChatMessage(
            contactID: contactID, text: TaoDemoSeed.agentCallSummaryText, isOutgoing: false,
            timestamp: now.addingTimeInterval(-30), clientMessageID: "demo-agent-summary",
            callSummary: TaoCallSummary(callID: callID, durationMs: 204_000, artifacts: shown.compactMap(\.clientMessageID))
        ))
        // Read, so the chat opens at its newest message: the summary card.
        unreadCountsByContact[contactID] = nil
        firstUnreadMessageIDByContact[contactID] = nil
    }

    /// `-TaoSDemoStage sendItems`: the three files the sheet lists. `TaoDemoSeed` is private to this
    /// file, so the director asks through here.
    static func demoDropItems() -> [(data: Data, filename: String)] {
        TaoDemoSeed.dropItems()
    }

    /// `-TaoSDemoNotification <name>` (Appendix A, M6): the synthetic notification response the app
    /// delegate buffers **before** the model exists and replays once it is attached. It resolves the
    /// name against the seeded cast and uses that chat's newest incoming message as the payload's
    /// `message_id`, so the replay walks the real G-28 route — select, commit, resolve the transport
    /// id, scroll and highlight.
    ///
    /// It runs from `attach(model:)`, i.e. **before** the demo director applies `-TaoSDemoRoute`, so
    /// pass the two together only on purpose: a route that changes the selection (`chats`, `chat:`)
    /// wins, because it happens later. A real launch has no route.
    func openDemoNotificationChat(named name: String) {
        let match = contacts.first { $0.displayName.localizedCaseInsensitiveCompare(name) == .orderedSame }
            ?? contacts.first { $0.displayName.localizedCaseInsensitiveContains(name) }
        guard let contact = match else {
            TaoDemoDirector.warn("notification '\(name)' is not in the demo cast")
            return
        }
        let transportID = messages(for: contact.id).last { !$0.isOutgoing }?.transportMessageID
        openChat(accountID: contact.accountID, messageTransportID: transportID)
        TaoDemoDirector.stage("notification:\(contact.displayName)")
    }

    /// `-TaoSDemoComposer idle|typing|staged|editing|recording|toggled` (Appendix A): the composer
    /// state the open chat is photographed in. The recording states are **injected** — demo mode
    /// never touches the microphone (plan §0.3).
    private func seedDemoComposer(_ composer: TaoDemoOptions.Composer, for contactID: String) {
        switch composer {
        case .idle:
            setDraftText("", for: contactID)
        case .typing:
            // In a group, a draft addressed to its bot: the line over the field says who reads it.
            setDraftText(TaoGroups.isGroupID(contactID) ? TaoGroupDemo.typingDraft : TaoDemoSeed.typingDraft, for: contactID)
        case .staged:
            // No text: the placeholder then reads "Add a caption…" and Send is on because of the
            // staged attachment (§4.10 ③).
            setDraftText("", for: contactID)
            if let image = TaoDemoArtwork.seasidePhotoJPEG() {
                mutateComposer(contactID) {
                    $0.staged.append(.image(TaoImageAttachment(
                        filename: "Beach day.jpg",
                        mimeType: "image/jpeg",
                        data: image
                    )))
                }
            }
            mutateComposer(contactID) {
                $0.staged.append(.file(TaoFileAttachment(
                    kind: "file",
                    filename: "Tickets.pdf",
                    mimeType: "application/pdf",
                    documentType: "com.adobe.pdf",
                    data: TaoDemoArtwork.ticketsPDF()
                )))
            }
        case .editing:
            // The newest message of mine that has text — the only kind of message Edit is offered on
            // (M-REACT-03 PRESERVE).
            guard let mine = messages(for: contactID)
                .last(where: { $0.isOutgoing && !$0.text.isEmpty }) else {
                TaoDemoDirector.warn("chat has no message of mine to edit")
                return
            }
            beginEdit(messageID: mine.id)
            setDraftText(TaoDemoSeed.editedDraft(from: mine.text), for: contactID)
        case .recording:
            debugInjectRecording(startedAt: Date().addingTimeInterval(-7), toggled: false)
        case .toggled:
            debugInjectRecording(startedAt: Date().addingTimeInterval(-7), toggled: true)
        }
    }

    /// `chat:<name>` (and its legacy spelling `-TaoSDemoChat <name>`) picks the chat: exact display
    /// name first, then a substring match. Without it, the first chat with nothing unread opens —
    /// the detail pane marks the open chat read on appear, and the seeded unread badges should stay
    /// visible in the sidebar.
    private func demoInitialChatID(named name: String?) -> String? {
        if let name {
            if let exact = contacts.first(where: { $0.displayName.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
                return exact.id
            }
            if let partial = contacts.first(where: { $0.displayName.localizedCaseInsensitiveContains(name) }) {
                return partial.id
            }
        }
        return contacts.first { unreadCountsByContact[$0.id, default: 0] == 0 }?.id ?? contacts.first?.id
    }

    /// The demo Assistant answers anything sent to it with a short streamed reply, through the same
    /// stream-update path a real bot's deltas take.
    private func scheduleDemoBotReplyIfNeeded(contactID: String) {
        guard launchEnvironment.demoOptions != nil, contactID == TaoDemoSeed.assistantID else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await self?.streamDemoBotReply(contactID: contactID)
        }
    }

    private func streamDemoBotReply(contactID: String) async {
        let target = "demo-reply-\(UUID().uuidString)"
        for chunk in TaoDemoSeed.assistantReplyChunks {
            guard contacts.contains(where: { $0.id == contactID }) else { return }
            applyMessageUpdate(.streamDelta(target: target, delta: chunk), contactID: contactID, actorAccountID: contactID)
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        guard contacts.contains(where: { $0.id == contactID }) else { return }
        applyMessageUpdate(.streamDone(target: target, text: nil), contactID: contactID, actorAccountID: contactID)
    }

    /// `-TaoSDemoStress YES`: the Assistant streams one delta every 300 ms for 60 s, the load the
    /// later keyboard-stability and scroll-follow checks run against.
    private func startDemoStressStream() {
        Task { [weak self] in
            await self?.runDemoStressStream()
        }
    }

    private func runDemoStressStream() async {
        let contactID = TaoDemoSeed.assistantID
        let target = "demo-stress-\(UUID().uuidString)"
        let deadline = Date().addingTimeInterval(TaoDemoSeed.stressDuration)
        var index = 0
        while Date() < deadline {
            guard contacts.contains(where: { $0.id == contactID }) else { return }
            applyMessageUpdate(
                .streamDelta(target: target, delta: TaoDemoSeed.stressChunk(index)),
                contactID: contactID,
                actorAccountID: contactID
            )
            index += 1
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        guard contacts.contains(where: { $0.id == contactID }) else { return }
        applyMessageUpdate(.streamDone(target: target, text: nil), contactID: contactID, actorAccountID: contactID)
    }
}

// MARK: - DEBUG test hooks
//
// `TaoSTests` runs against a hermetic `TaoClientModel()` (the XCTest host is `.testHost`, so the
// model starts empty). These hooks let a test fill that model from plain values and decode a
// pre-redesign `client-state.json`, without exposing the fileprivate model initializers.

extension TaoClientModel {
    /// A contact for `debugInstallFixture(contacts:messages:unread:)`.
    struct DebugFixtureContact: Sendable {
        var displayName: String
        var accountID: String
        var isBot: Bool
        /// The contact's signing key, for a test that sends the model envelopes from it: with none,
        /// the envelopes have no key to verify under (docs/client.md "Message authenticity").
        var signingPublicKey: String?
        /// docs/client.md "Technical accounts": the roster marks the account technical.
        var isTechnical: Bool

        init(_ displayName: String, _ accountID: String, isBot: Bool = false, signingPublicKey: String? = nil,
             isTechnical: Bool = false) {
            self.displayName = displayName
            self.accountID = accountID
            self.isBot = isBot
            self.signingPublicKey = signingPublicKey
            self.isTechnical = isTechnical
        }
    }

    /// A message for `debugInstallFixture(contacts:messages:unread:)`. `secondsAgo` is measured from
    /// the moment the fixture is installed, so tests never depend on a wall-clock date.
    struct DebugFixtureMessage: Sendable {
        var contactID: String
        var text: String
        var isOutgoing: Bool
        var secondsAgo: TimeInterval
        var clientMessageID: String?
        var transportMessageID: String?
        var threadRootMessageID: String?
        var isPending: Bool
        var isEdited: Bool
        var isStreaming: Bool
        var areButtonsDisabled: Bool
        var reactions: [String: [String]]
        var readBy: [String]
        /// Attachment stand-ins for the Contact Info tests (M2): a filename is enough, the bytes are
        /// never decoded by the accessors under test.
        var imageFilename: String?
        var fileFilename: String?
        var audioFilename: String?
        /// Real audio bytes for the G-25 tests. Without it `audioFilename` installs a stand-in no
        /// player can open — which is exactly the "attachment with no measurable duration" case.
        var audioData: Data?

        init(
            contactID: String,
            text: String,
            isOutgoing: Bool = false,
            secondsAgo: TimeInterval = 0,
            clientMessageID: String? = nil,
            transportMessageID: String? = nil,
            threadRootMessageID: String? = nil,
            isPending: Bool = false,
            isEdited: Bool = false,
            isStreaming: Bool = false,
            areButtonsDisabled: Bool = false,
            reactions: [String: [String]] = [:],
            readBy: [String] = [],
            imageFilename: String? = nil,
            fileFilename: String? = nil,
            audioFilename: String? = nil,
            audioData: Data? = nil
        ) {
            self.imageFilename = imageFilename
            self.fileFilename = fileFilename
            self.audioFilename = audioFilename
            self.audioData = audioData
            self.contactID = contactID
            self.text = text
            self.isOutgoing = isOutgoing
            self.secondsAgo = secondsAgo
            self.clientMessageID = clientMessageID
            self.transportMessageID = transportMessageID
            self.threadRootMessageID = threadRootMessageID
            self.isPending = isPending
            self.isEdited = isEdited
            self.isStreaming = isStreaming
            self.areButtonsDisabled = areButtonsDisabled
            self.reactions = reactions
            self.readBy = readBy
        }
    }

    /// Fills a hermetic model with a fixture built from plain values, the way the demo seed fills it:
    /// `messagesByContact` is assigned once and the sort sequences are observed afterwards.
    func debugInstallFixture(
        contacts fixtureContacts: [DebugFixtureContact],
        messages fixtureMessages: [DebugFixtureMessage],
        unread: [String: Int] = [:]
    ) {
        let now = Date()
        contacts = fixtureContacts.enumerated().map { index, contact in
            var made = TaoDemoSeed.contact(
                contact.displayName,
                contact.accountID,
                contact.isBot ? .bot : .person,
                avatar: nil,
                keySeed: UInt8(truncatingIfNeeded: 200 + index),
                signingPublicKey: contact.signingPublicKey
            )
            if contact.isTechnical { made.technical = true }
            return made
        }
        let messages: [TaoChatMessage] = fixtureMessages.enumerated().map { index, fixture in
            var message = TaoChatMessage(
                contactID: fixture.contactID,
                text: fixture.text,
                image: fixture.imageFilename.map {
                    TaoImageAttachment(filename: $0, mimeType: "image/jpeg", data: Data([0x01]))
                },
                audio: fixture.audioFilename.map {
                    TaoAudioAttachment(
                        filename: $0,
                        mimeType: "audio/wav",
                        data: fixture.audioData ?? Data([0x02])
                    )
                },
                file: fixture.fileFilename.map {
                    TaoFileAttachment(filename: $0, mimeType: "application/pdf", data: Data([0x03]))
                },
                isOutgoing: fixture.isOutgoing,
                timestamp: now.addingTimeInterval(-fixture.secondsAgo),
                deliveryState: fixture.isPending ? .pending : .sent,
                outboundText: fixture.isPending ? fixture.text : nil,
                areButtonsDisabled: fixture.areButtonsDisabled,
                transportMessageID: fixture.transportMessageID ?? String(format: "fixture-tx-%03ld", index + 1),
                threadRootMessageID: fixture.threadRootMessageID,
                clientMessageID: fixture.clientMessageID ?? String(format: "fixture-msg-%03ld", index + 1),
                reactions: fixture.reactions.mapValues { Set($0) },
                isEdited: fixture.isEdited,
                readBy: Set(fixture.readBy),
                isStreaming: fixture.isStreaming
            )
            message.sortSequence = index + 1
            return message
        }
        unreadCountsByContact = Self.sanitizedUnreadCounts(unread)
        // Assigned once: its didSet wipes every list cache.
        messagesByContact = Dictionary(grouping: messages, by: \.contactID)
        observeSortSequences(in: messages)
    }

    // MARK: Redesign hooks (M1)

    // MARK: Redesign hooks (M3)

    /// Appends one **incoming** message through the real `appendMessage` path — ordering, unread
    /// counting and the G-07 anchor included — and returns its local id. The G-07 tests need the
    /// production path: setting `unreadCountsByContact` by hand would never set an anchor.
    /// `isOutgoing: true` stands for a self-sync copy from a sibling device.
    /// `quiet` is what the sender asked for; the chat's kind decides it, exactly as on arrival.
    @discardableResult
    func debugReceiveMessage(
        contactID: String,
        text: String,
        clientMessageID: String? = nil,
        threadRootMessageID: String? = nil,
        isOutgoing: Bool = false,
        secondsAgo: TimeInterval = 0,
        quiet: Bool = false,
        sortSequence: Int? = nil
    ) -> UUID {
        let isQuiet = !isOutgoing
            && (contacts.first { $0.id == contactID }.map { honoursQuiet(quiet, for: $0) } ?? false)
        let message = TaoChatMessage(
            contactID: contactID,
            text: text,
            isOutgoing: isOutgoing,
            timestamp: Date().addingTimeInterval(-secondsAgo),
            sortSequence: sortSequence,
            transportMessageID: clientMessageID.map { "\($0)-tx" } ?? UUID().uuidString,
            threadRootMessageID: threadRootMessageID,
            clientMessageID: clientMessageID ?? UUID().uuidString,
            isQuiet: isQuiet
        )
        appendMessage(message)
        return message.id
    }

    /// Fetched read-state rows (docs/protocol.md "Read State") through the real apply path.
    func debugApplyReadState(_ list: TaoReadStateListPayload) {
        for row in readState.noteFetched(list) { applyReadStateRow(row) }
    }

    /// The reads this Mac still has to report, per chat.
    var debugPendingReadReports: [String: TaoReadReportPayload] {
        readState.pending
    }

    /// One retained envelope through the real history path — decryption, the delegated self-sync
    /// check and the payload decode included. Needs `debugInstallOwnAccount()` first.
    func debugIngestHistoryEnvelope(_ envelope: MessageEnvelopePayload) {
        guard let account else { return }
        ingestHistoryEnvelope(envelope, ownAccountID: account.accountID, sortSequence: envelope.serverSequence)
    }

    /// The G-07 anchor of a chat, which is private state with no UI of its own until the chat is
    /// read (that is the point of the band: it is decided before it is shown).
    func debugFirstUnreadAnchor(for contactID: String) -> UUID? {
        firstUnreadMessageIDByContact[contactID]
    }

    /// Installs the deterministic demo identity as the signed-in account, so a test can check what
    /// "You" means in a reaction summary (G-36). Nothing is saved: the model is hermetic.
    @discardableResult
    /// A smoke runs a real session in a process of its own: it must never ask this Mac for notifications.
    func debugNeverAskForNotifications() { didRequestRemoteNotifications = true }
    func debugSetRequestHandler(_ handler: @escaping @MainActor (String, String, Data) async throws -> Data) { debugModelRequest = handler }
    /// docs/client.md "Registration by invitation": a code as Join would have left it.
    func debugSetPendingInviteCode(_ code: String?) { pendingInviteCode = code }
    private func debugFixtureResponse<T: Decodable>(method: String, path: String, body: Data) async throws -> T? {
        guard launchEnvironment.isHermetic, let handler = debugModelRequest else { return nil }
        return try JSONDecoder().decode(T.self, from: await handler(method, path, body))
    }
    func debugRestoreOwnedSnapshot(_ data: Data, identity: TaoAccount?, partitions: TaoSavedHistoryPartitions, pinnedFileIDs: Set<String> = []) {
        let previous = pendingOfflineSnapshotIDs
        pendingOfflineSnapshotIDs.formUnion(pinnedFileIDs)
        defer { pendingOfflineSnapshotIDs = previous }
        loadSnapshot(dataOverride: data, identityOverride: identity, partitions: partitions)
    }
    var debugSnapshotOwnershipFailure: String? { snapshotOwnershipError }
    func debugPollSavedInbox() async throws -> Int { try await pollInboxOnce() }
    func debugUpdateImportedProfile() async throws { try await updateAccountProfileOnServer() }
    func debugRefreshTransferredAccount() async { await refreshRosterAfterAccountTransfer() }
    /// Startup steps 4 and 5 (the roster pull, then the push of local-only contacts), answered by
    /// `debugSetRequestHandler`.
    func debugPullThenPushRoster() async {
        let pull = await syncRosterFromServer()
        await pushLocalRosterToServer(after: pull)
    }
    /// The contact-request refresh past its hermetic guard, answered by `debugSetRequestHandler`.
    func debugRefreshContactRequests() async { await loadContactRequests() }

    func debugSwitchSavedHistory(to identity: TaoAccount, partitions: TaoSavedHistoryPartitions) throws {
        try switchSavedHistory(to: identity, partitions: partitions, persist: false)
    }

    // MARK: We (docs/client.md "We")

    func debugApplyWeState(_ state: TaoWeState?) { applyWeState(state) }
    func debugLoadWeState() async throws { try await loadWeState() }
    func debugSendWeCopies(messageID: UUID) async throws -> Bool { try await sendWeCopies(messageID: messageID) }
    /// `confirmHandOver`, awaited.
    func debugConfirmHandOver() async {
        guard let request = pendingHandOver else { return }
        pendingHandOver = nil
        await handOver(request)
    }
    /// `confirmWeSigning`, awaited.
    func debugConfirmWeSigning() async {
        guard let request = pendingWeSigning else { return }
        pendingWeSigning = nil
        await signWe(request.document)
    }
    /// Appends a pending We message, as the composer does, without starting its delivery.
    func debugAppendPendingWeMessage(_ text: String) -> UUID {
        showWeConversation()
        let message = TaoChatMessage(
            contactID: TaoWe.chatID, text: text, isOutgoing: true, deliveryState: .pending,
            outboundText: text, clientMessageID: UUID().uuidString
        )
        appendMessage(message)
        return message.id
    }

    // MARK: Groups (docs/client.md "Groups")

    func debugSetSupportsGroups(_ supported: Bool) { supportsGroups = supported }
    func debugLoadGroups() async throws { try await loadGroups() }
    func debugSendGroupCopies(messageID: UUID, groupID: String) async throws -> Bool {
        try await sendGroupCopies(messageID: messageID, groupID: groupID)
    }
    /// Appends a pending group message, as the composer does, without starting its delivery.
    func debugAppendPendingGroupMessage(_ text: String, groupID: String, threadRootID: String? = nil) -> UUID {
        syncGroupConversations()
        let message = TaoChatMessage(
            contactID: groupID, text: text, isOutgoing: true, deliveryState: .pending,
            outboundText: text, threadRootMessageID: threadRootID, clientMessageID: UUID().uuidString
        )
        appendMessage(message)
        return message.id
    }
    func debugSendHeldGroupCopies(to accountID: String) async { await sendHeldGroupCopies(to: accountID) }
    var debugGroupHeldCopies: [String: [String]] { groupHeldCopies }
    func debugSnapshotData() throws -> Data { try JSON.data(snapshotForPersistence(includeAllHistory: true)) }

    // MARK: Deleting messages (docs/client.md "Deleting Messages")

    /// The ids deleted in a chat, as the deletion memory holds them (in We every author's).
    func debugDeletedIDs(in chat: String) -> Set<String> { deletedIDs(in: chat) }
    var debugPendingDeletions: [(chat: String, targets: [String], request: TaoDeleteMessagesRequestPayload)] {
        pendingDeletions.map { ($0.chat, $0.targets, $0.request) }
    }
    func debugSetSupportsMessageDelete(_ supported: Bool) { supportsMessageDelete = supported }
    /// The dialog's Delete with the outbox entry a real launch queues (a hermetic one keeps none).
    func debugDeleteAndQueue(_ messageID: UUID) {
        guard let message = message(withID: messageID) else { return }
        let thread = deletionThread(of: message)
        removeLocally(thread)
        queueDeletion(of: thread)
    }
    /// One outbox round past its hermetic guard and the registration, answered by
    /// `debugSetRequestHandler`.
    func debugFlushPendingDeletions() async {
        guard let session = savedClientSession else { return }
        await flushPendingDeletions(session: session)
    }

    /// The demo's We (docs/client.md "We"): Mom, Dad and Masha with this account, and a short exchange
    /// a few hours old, so the shared chat shows in the list and opens with its authors.
    private func demoWe(
        contacts cast: [TaoContact],
        ownAccountID: String,
        now: Date
    ) -> (state: TaoWeState, messages: [TaoChatMessage]) {
        let people = ["Mom", "Dad", "Masha"].compactMap { name in cast.first { $0.displayName == name } }
        let members = people.map {
            TaoWeMember(accountID: $0.accountID, displayName: $0.displayName, signingPublicKey: "",
                        encryptionPublicKey: $0.encryptionPublicKey, addedAt: 0)
        } + [TaoWeMember(accountID: ownAccountID, displayName: displayName, signingPublicKey: "",
                         encryptionPublicKey: "", addedAt: 0)]
        guard people.count == 3 else { return (TaoWeState(member: true, members: members), []) }
        let lines: [(author: String?, text: String, minutesAgo: Double)] = [
            (people[1].accountID, "Who's bringing what on Sunday?", 300),
            (people[0].accountID, "Salad from me 🥗", 297),
            (nil, "Pie! 🥧", 291),
            (people[2].accountID, "Can I bring a friend?", 284),
            (people[0].accountID, "Of course ❤️", 282),
        ]
        let messages = lines.enumerated().map { index, line in
            TaoChatMessage(
                contactID: TaoWe.chatID,
                text: line.text,
                isOutgoing: line.author == nil,
                timestamp: now.addingTimeInterval(-line.minutesAgo * 60),
                sortSequence: 10_000 + index,
                transportMessageID: String(format: "demo-we-tx-%02ld", index + 1),
                clientMessageID: String(format: "demo-we-%02ld", index + 1),
                authorAccountID: line.author
            )
        }
        return (TaoWeState(member: true, members: members), messages)
    }

    /// The broker's capabilities as step 1a would have read them (docs/client.md "Startup Sequence").
    func debugSetServerCapabilities(_ capabilities: Set<String>) { serverCapabilities = capabilities }
    /// What a broker with calls (`server-info` lists them) would have left.
    func debugSetSupportsCalls(_ value: Bool) { supportsCalls = value }
    /// The block list as `GET /v1/blocks` would have left it.
    func debugSetBlocked(_ accountIDs: Set<String>) { blockedAccountIDs = accountIDs }
    /// What a `403 account_frozen` (or a freeze check) does, without the hermetic guard.
    func debugApplyAccountFrozen(_ frozenAccountID: String, frozenAt: Int? = nil) {
        applyAccountFrozen(frozenAccountID, frozenAt: frozenAt, persist: false)
    }
    /// What a check answering `frozen: false` does, without starting the session again.
    func debugApplyUnfrozen() { applyUnfrozen(restart: false) }
    /// The frozen marks as a roster read would have left them.
    func debugApplyRosterFrozen(_ entries: [RosterContactPayload]) { applyRosterFrozenMarks(entries) }
    /// What `retryPendingMessages` would send again: the outbox.
    var debugOutboxMessageIDs: [UUID] {
        messagesByContact.values.flatMap { $0 }.filter { $0.isOutgoing && $0.deliveryState == .pending }.map(\.id)
    }

    func debugInstallOwnAccount() -> String {
        let identity = TaoDemoSeed.ownAccount()
        account = identity
        return identity.accountID
    }

    /// `identity` as the signed-in account (a test that needs its own keys, an admin's say).
    @discardableResult
    func debugInstallOwnAccount(_ identity: TaoAccount) -> String {
        account = identity
        return identity.accountID
    }

    /// A first run, of Add Account in demo mode.
    func debugForgetOwnAccount() {
        guard let owner = account?.accountID else { return }
        leaveDeletedAccount(owner, reason: .deleted)
        leftAccount = nil
    }

    /// Drives one stream delta through the real `applyMessageUpdate` path, so the G-10 typing tests
    /// exercise the code a bot's delta actually takes rather than a shortcut.
    /// `actorAccountID` defaults to the chat's peer, which is who sends a stream; our own account
    /// stands for a sibling device's self-sync copy.
    func debugApplyStreamDelta(contactID: String, target: String, delta: String, actorAccountID: String? = nil,
                               stamp: TaoUpdateStamp? = nil) {
        applyMessageUpdate(
            .streamDelta(target: target, delta: delta),
            contactID: contactID,
            actorAccountID: actorAccountID ?? contactID,
            stamp: stamp
        )
    }

    /// The `done` half of the same path.
    func debugApplyStreamDone(contactID: String, target: String, text: String? = nil, actorAccountID: String? = nil,
                              stamp: TaoUpdateStamp? = nil) {
        applyMessageUpdate(
            .streamDone(target: target, text: text),
            contactID: contactID,
            actorAccountID: actorAccountID ?? contactID,
            stamp: stamp
        )
    }

    /// An edit through the real `applyMessageUpdate` path, sent by `actorAccountID` — the peer, or
    /// our own account for a sibling device's self-sync copy. `stamp` makes it a received one,
    /// ordered among the others.
    func debugApplyEdit(contactID: String, target: String, text: String, actorAccountID: String,
                        stamp: TaoUpdateStamp? = nil) {
        applyMessageUpdate(.edit(target: target, text: text), contactID: contactID, actorAccountID: actorAccountID,
                           stamp: stamp)
    }

    /// A received reaction through the same path.
    func debugApplyReaction(contactID: String, target: String, emoji: String, add: Bool, actorAccountID: String,
                            stamp: TaoUpdateStamp?) {
        applyMessageUpdate(.reaction(target: target, emoji: emoji, add: add), contactID: contactID,
                           actorAccountID: actorAccountID, stamp: stamp)
    }

    /// The optimistic purge of `removeContact` and the closure that undoes it. A hermetic model never
    /// reaches the server, so the failure-restore branch can only be tested through this hook.
    @discardableResult
    func debugPurgeContactLocally(_ contactID: String) -> () -> Void {
        purgeContactLocally(contactID)
    }

    // MARK: Redesign hooks (M6)

    /// The payload-id → local-message resolution behind a notification tap (G-28), which is private
    /// because nothing but the route reads it.
    func debugMessage(transportID: String, contactID: String) -> TaoChatMessage? {
        message(transportID: transportID, contactID: contactID)
    }

    /// Adds a contact through the production `upsertContact` path — the one that retries a pending
    /// notification route (§3.8). `debugInstallFixture` assigns `contacts` wholesale and would not.
    @discardableResult
    func debugDiscoverContact(
        displayName: String, accountID: String, isBot: Bool = false, signingPublicKey: String? = nil,
        encryptionPublicKey: String? = nil, keyBundle: TaoKeyBundlePayload? = nil, trust: TaoAccountTrust? = nil
    ) -> Bool {
        upsertContact(
            TaoDemoSeed.contact(
                displayName,
                accountID,
                isBot ? .bot : .person,
                avatar: nil,
                keySeed: 181,
                signingPublicKey: signingPublicKey,
                encryptionPublicKey: encryptionPublicKey,
                keyBundle: keyBundle,
                trust: trust
            )
        )
    }

    // MARK: Trust and transfer hooks (docs/protocol.md "Account trust", "Account Transfer QR")

    /// The contact a roster entry becomes, through the real conversion of a roster sync.
    static func debugContact(fromRoster payload: RosterContactPayload) -> TaoContact {
        contact(from: payload, existing: nil)
    }

    /// The contacts a `client-state.json` restores, through the types and the conversion
    /// `loadSnapshot()` uses.
    static func debugDecodeSnapshotContacts(_ json: Data) throws -> [TaoContact] {
        try JSONDecoder().decode(TaoClientStartupSnapshot.self, from: json).contacts.map(TaoContact.init(snapshot:))
    }

    /// Puts a transfer QR on screen as if made at `madeAt`, without a key export (a hermetic model
    /// makes none) and without the timer, so `hideExpiredTransferQR(now:)` is what decides.
    func debugShowTransferQR(madeAt: Date) {
        transferQRPayload = TaoDemoSeed.transferQRPlaceholder
        transferQRCreatedAt = madeAt
    }

    /// How many unread the Dock badge was last given. The badge itself is never painted in a
    /// hermetic launch (plan §0.3), so this is what a test can see.
    var debugPublishedBadgeCount: Int {
        lastPublishedBadgeCount
    }

    /// Ages the pending notification route past its ten seconds, so the "a contact that turns up too
    /// late does not yank the selection" rule is testable without sleeping.
    func debugExpirePendingNotificationRoute() {
        pendingNotificationRoute?.deadline = .distantPast
    }

    // MARK: Redesign hooks (M5)

    /// Puts the recording bar on screen without going near the microphone (plan §0.3): the demo
    /// states `-TaoSDemoComposer recording|toggled`, and the tests that only care about the bar.
    func debugInjectRecording(startedAt: Date?, toggled: Bool) {
        if recordingStartedAt != startedAt { recordingStartedAt = startedAt }
        if isToggledRecording != toggled { isToggledRecording = toggled }
        if isRecordingActive != (startedAt != nil) { isRecordingActive = startedAt != nil }
    }

    /// Stages an attachment for one chat straight from bytes, so the G-05 tests can check what an
    /// edit, a chat switch or a send does to a staged attachment without an open panel.
    func debugStage(image: TaoImageAttachment?, file: TaoFileAttachment?, for contactID: String) {
        mutateComposer(contactID) { state in
            if let image { state.staged.append(.image(image)) }
            if let file { state.staged.append(.file(file)) }
        }
    }

    /// The counter behind the G-05 debounce test: how often drafts have actually been written.
    var debugDraftPersistenceWrites: Int {
        draftPersistenceWrites
    }

    /// What `drafts_by_contact` would hold right now.
    var debugPersistedDrafts: [String: String] {
        persistedDrafts
    }

    /// Drives the recording gate's recorder callbacks without a recorder, so the model ↔ gate
    /// integration (release while preparing, resign-active during a hold) is testable hermetically.
    func debugRecorderStarted(at date: Date = Date()) {
        applyRecording(recordingGate.handle(.recorderStarted(date), now: date))
    }

    /// The gate's phase, which is private state with no UI of its own while the recorder prepares.
    var debugRecordingPhase: TaoRecordingGate.Phase {
        recordingGate.phase
    }

    /// The chat a running recording will be sent to (captured at begin, UX-39).
    var debugRecordingTargetContactID: String? {
        recordingTargetContactID
    }

    /// The kept PNG encoder, so a test can build pasteboard and file fixtures the same way the
    /// paste path does.
    static func debugPNGData(from image: NSImage) -> Data? {
        pngData(from: image)
    }

    /// Decodes a `client-state.json` through exactly the types `loadSnapshot()` uses: the startup
    /// snapshot (settings + contacts), the message side-car, and the combined snapshot, converting
    /// every row into its model value. A field added to the snapshot types by a later step must stay
    /// Optional, or this throws on the pre-redesign fixtures in `TaoSnapshotCompatibilityTests`.
    static func debugDecodeLegacySnapshot(_ json: Data) throws -> (contacts: Int, messages: Int) {
        let files = TaoAppScope.hermetic().attachments
        let decoder = JSONDecoder()
        let startup = try decoder.decode(TaoClientStartupSnapshot.self, from: json)
        let contacts = try startup.contacts.map(TaoContact.init(snapshot:))
        let sideCar = try decoder.decode(TaoClientSnapshotMessages.self, from: json)
        let messages = try (sideCar.messages ?? []).map { try TaoChatMessage(snapshot: $0, files: files) }
        // The combined snapshot is what `TaoClientProbeCLI` reads; it must decode too.
        let combined = try decoder.decode(TaoClientSnapshot.self, from: json)
        guard combined.contacts.count == contacts.count,
              (combined.messages ?? []).count == messages.count else {
            throw TaoClientError.server("snapshot shapes disagree")
        }
        return (contacts.count, messages.count)
    }

    /// The snapshot bytes `saveSnapshot()` would write for the model's current state. Used once per
    /// step to capture the fixtures of `TaoSnapshotCompatibilityTests` with today's encoders; it
    /// never touches the file system or the Keychain.
    func debugEncodeLegacySnapshot(pinnedFileIDs: Set<String> = []) throws -> Data {
        let messages = Self.recentSnapshotMessages(messagesByContact.values.flatMap { $0 }, savedAccountID: account?.accountID, pinnedFileIDs: pinnedFileIDs.union(snapshotPinnedFileIDs))
        let snapshot = TaoClientSnapshot(
            displayName: displayName,
            serverURL: serverURL,
            deviceID: deviceID,
            deviceLabel: deviceLabel,
            selectedAudioInputDeviceID: selectedAudioInputDeviceID.nilIfEmpty,
            selectedAudioOutputDeviceID: selectedAudioOutputDeviceID.nilIfEmpty,
            speechRecognitionLocaleIdentifier: speechRecognitionLocaleIdentifier,
            account: nil,
            profileAvatar: profileAvatar?.payload(kind: "image"),
            contacts: contacts.map(TaoContactSnapshot.init(contact:)),
            selectedContactID: selectedContactID,
            unreadCountsByContact: Self.sanitizedUnreadCounts(unreadCountsByContact),
            pinnedChatIDs: pinnedChatIDs,
            firstUnreadByContact: Self.encodedFirstUnread(firstUnreadMessageIDByContact),
            firstUnreadThreadByContact: Self.encodedFirstUnreadThreadFlags(firstUnreadIsThreadReplyByContact),
            draftsByContact: persistedDrafts.isEmpty ? nil : persistedDrafts,
            threadReplyNoticesByContact: threadReplyNoticesByContact.isEmpty ? nil : threadReplyNoticesByContact,
            sentIAMAccountIDs: [],
            messages: messages.map { TaoChatMessageSnapshot(message: $0, files: scope.attachments) }
        )
        return try JSON.data(snapshot)
    }

    // MARK: Video hooks (docs/protocol.md "Video attachments", "Video avatars")

    /// The file attachment a `tao-silence-message` plaintext decodes into, through the real decoder.
    static func debugDecodedFile(_ plaintext: Data) throws -> TaoFileAttachment? {
        try decodeMessagePlaintext(plaintext).file
    }

    /// The plaintext a message with this file goes out as, through the real encoder.
    static func debugPlaintext(file: TaoFileAttachment) throws -> Data {
        try messagePlaintext(text: "", file: file, clientMessageID: "debug-video")
    }

    /// The plaintext and the push preview a shared location goes out with (docs/protocol.md
    /// "Locations"), through the real encoder.
    static func debugPlaintext(location: TaoLocation) throws -> (plaintext: Data, notificationBody: String?) {
        (try messagePlaintext(text: "", clientMessageID: "debug-location", location: location),
         TaoNotificationText.body(for: try messagePlaintext(text: "", clientMessageID: "notification", location: location)))
    }

    /// A message's photos and files through the real encoder and decoder (docs/protocol.md "Several
    /// attachments"): what a peer's client reads of it.
    static func debugMessage(text: String, images: [TaoImageAttachment], files: [TaoFileAttachment]) -> TaoChatMessage {
        TaoChatMessage(
            contactID: "debug", text: text, image: images.first, audio: nil, file: files.first,
            extraImages: Array(images.dropFirst()), extraFiles: Array(files.dropFirst()), isOutgoing: true
        )
    }

    static func debugWireRoundTrip(_ message: TaoChatMessage) throws -> TaoChatMessage {
        let plaintext = try messagePlaintext(
            text: message.text, image: message.image, file: message.file,
            extraImages: message.extraImages, extraFiles: message.extraFiles, clientMessageID: "debug-album"
        )
        let decoded = try decodeMessagePlaintext(plaintext)
        return TaoChatMessage(
            contactID: message.contactID, text: decoded.text, image: decoded.image, audio: decoded.audio,
            file: decoded.file, extraImages: decoded.extraImages, extraFiles: decoded.extraFiles, isOutgoing: false
        )
    }

    // MARK: Replies (docs/client.md "Replies")

    /// The plaintext a reply goes out as, through the real encoder.
    static func debugReplyPlaintext(text: String, replyTo: TaoReplyReference?) throws -> Data {
        try messagePlaintext(text: text, clientMessageID: "debug-reply", replyTo: replyTo)
    }

    /// What a peer's client reads of a `tao-silence-message` plaintext: its text and `reply_to`.
    static func debugDecodedReply(_ plaintext: Data) throws -> (text: String, replyTo: TaoReplyReference?) {
        let decoded = try decodeMessagePlaintext(plaintext)
        return (decoded.text, decoded.replyTo)
    }

    /// The ingest rule for a received `reply_to` (`acceptedReply`).
    func debugAcceptedReply(_ reply: TaoReplyReference?, chat: String, threadRootID: String?) -> TaoReplyReference? {
        acceptedReply(reply, chat: chat, threadRootID: threadRootID)
    }

    /// A tombstone of `targets` in `chat`, through the real deletion path.
    func debugApplyDeletion(targets: [String], chat: String) {
        applyDeletion(targets: targets, chat: chat, author: nil)
    }

    /// A message through the snapshot row and back, as a relaunch reads it.
    static func debugSnapshotRoundTrip(_ message: TaoChatMessage) throws -> TaoChatMessage {
        let row = try JSON.data(TaoChatMessageSnapshot(message: message, files: TaoAppScope.hermetic().attachments))
        return try TaoChatMessage(snapshot: JSONDecoder().decode(TaoChatMessageSnapshot.self, from: row), files: TaoAppScope.hermetic().attachments)
    }

    /// A message with this location through the snapshot row and back, as a relaunch reads it.
    static func debugSnapshotRoundTrip(location: TaoLocation) throws -> TaoLocation? {
        let message = TaoChatMessage(contactID: "debug", text: "", isOutgoing: true, location: location)
        let row = try JSON.data(TaoChatMessageSnapshot(message: message, files: TaoAppScope.hermetic().attachments))
        return try TaoChatMessage(snapshot: JSONDecoder().decode(TaoChatMessageSnapshot.self, from: row), files: TaoAppScope.hermetic().attachments).location
    }

    /// A message with this file through the snapshot row and back, as a relaunch reads it.
    static func debugSnapshotRoundTrip(file: TaoFileAttachment) throws -> TaoFileAttachment? {
        let message = TaoChatMessage(contactID: "debug", text: "", file: file, isOutgoing: true)
        let row = try JSON.data(TaoChatMessageSnapshot(message: message, files: TaoAppScope.hermetic().attachments))
        return try TaoChatMessage(snapshot: JSONDecoder().decode(TaoChatMessageSnapshot.self, from: row), files: TaoAppScope.hermetic().attachments).file
    }

    /// The file of a snapshot message row from raw JSON — what an older build wrote.
    static func debugDecodeSnapshotFile(_ json: Data) throws -> TaoFileAttachment? {
        try TaoChatMessage(snapshot: JSONDecoder().decode(TaoChatMessageSnapshot.self, from: json), files: TaoAppScope.hermetic().attachments).file
    }

    /// The `avatar_video` an IAM plaintext carries, through the real decoder; and the IAM the own
    /// profile would send with one.
    static func debugIAMAvatarVideo(_ plaintext: Data) throws -> TaoAvatarVideoReference? {
        try decodeMessagePlaintext(plaintext).iam?.avatarVideo
    }

    static func debugIAMPlaintext(avatar: TaoImageAttachment?, avatarVideo: TaoAvatarVideoReference?) throws -> Data {
        try iamPlaintext(displayName: "Anna", avatar: avatar, avatarVideo: avatarVideo)
    }
}

/// The demo cast and chats (spec §11.2 / §11.3). Kept in step with the iOS demo seed so the
/// screenshots of the two platforms compare.
private nonisolated enum TaoDemoSeed {
    static let ownDisplayName = "Anna"
    static let ownDeviceLabel = "Anna's MacBook Pro"
    static let ownDeviceID = "6F1D2C3B-0DE0-4A11-9A55-0A11A0DE3000"

    // Fixed ids shaped like real ones (base62 SHA-256 digests), so they are stable across runs.
    static let momID = "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"
    static let dadID = "P2SH5ScqLBawmij6Gp7B4o31sQRwz0WV6WyYDahiNug"
    static let mashaID = "VVbBahltMlWDjowc6z0woJmvjgJ7v9gxRPlVj32xk0i"
    static let grandmaID = "jE71LNowTdz9mYHgsCkU5zbLCrHXcT1xfMQqNQlWhgE"
    static let peteID = "17AUxr4BLbz4O34eRYBAjCFlS4rUoYSkO3AaB6eMkyI"
    static let weatherID = "6qXLrdJv5WZg2U4EvWEljaCBSAGeFUxMUFyAXGd7buG"
    static let assistantID = "8xhnmXh2D34X3R0iKvMBHoGWc9e0h9ZdoWfCTtD1TTd"

    /// What the Assistant shows during the demo call: a photo, a PDF, a link and
    /// a card with buttons, a few seconds apart.
    @MainActor
    static func agentCallMessages(contactID: String, now: Date) -> [TaoChatMessage] {
        func message(_ id: String, _ text: String, secondsAgo: Double, image: TaoImageAttachment? = nil,
                     file: TaoFileAttachment? = nil) -> TaoChatMessage {
            TaoChatMessage(contactID: contactID, text: text, image: image, file: file, isOutgoing: false,
                           timestamp: now.addingTimeInterval(-secondsAgo), clientMessageID: id)
        }
        return [
            message("demo-agent-photo", "", secondsAgo: 150, image: TaoDemoArtwork.seasidePhotoJPEG().map {
                TaoImageAttachment(filename: "Warnemünde.jpg", mimeType: "image/jpeg", data: $0)
            }),
            message("demo-agent-pdf", "", secondsAgo: 120, file: TaoFileAttachment(
                kind: "file", filename: "Timetable.pdf", mimeType: "application/pdf",
                documentType: "com.adobe.pdf", data: TaoDemoArtwork.ticketsPDF()
            )),
            message("demo-agent-link", "[Deutsche Bahn: Berlin → Rostock](https://www.bahn.de/)", secondsAgo: 90),
            message("demo-agent-card", "**Tomorrow in Berlin**\nSunny, 14°, a light west wind.\nNo umbrella needed.\n:::[Hourly] [Weekend]",
                    secondsAgo: 60),
        ]
    }

    static let agentCallSummaryText = """
        **What we covered**
        - Tomorrow in Berlin: sunny, 14°
        - The 9:12 train to Rostock, and the timetable
        - A photo of the beach at Warnemünde
        """
    static let calendarID = "KmYNmXFCJuh7LT41bHY7iani2BU4P1IhN1oevOJ92Il"
    static let riddlesID = "Rd9cLu2XqTm4YbEwN7sVhKzPoJ1aG5fQi8CtXe3ArWy"
    static let translatorID = "Tn4vBqZ6yUeH0sKcXo9LrPmA2dW7jFgI5tNbRhVxQeC"

    /// The demo identity. `TaoAccount.importRaw` with fixed raw keys, so the account id, the share
    /// bundle and the key fingerprint never move between runs.
    static let ownRawKeys = RawKeyExport(
        version: "v1",
        signingPrivateKey: Data((0..<32).map { UInt8(0x11 &+ $0 &* 3) }).base64URLString(),
        encryptionPrivateKey: Data((0..<32).map { UInt8(0x27 &+ $0 &* 5) }).base64URLString()
    )

    static func ownAccount() -> TaoAccount {
        (try? TaoAccount.importRaw(ownRawKeys)) ?? .generate()
    }

    static let weatherBanner = "**Berlin** 21°C ☀️ · rain after 18:00\n:::[Refresh=>/weather] [Tomorrow=>/weather tomorrow]"

    /// docs/group-chats.md §6.7: the demo's group (`TaoGroupDemo`) with this cast — its state, Aunt
    /// Olga's pin and the chat, whose photo, voice note and file fill Group Info's Media / Files /
    /// Voice. Nil when the cast lacks someone (the scenarios without the family).
    @MainActor
    static func familyGroup(cast: [TaoContact], own: TaoAccount, now: Date)
        -> (state: TaoGroupsState, pins: TaoAccountPinStore, messages: [TaoChatMessage])? {
        func person(_ name: String) -> TaoContact? { cast.first { $0.displayName == name } }
        guard let mom = person("Mom"), let dad = person("Dad"), let masha = person("Masha"),
              let assistant = person("Assistant") else { return nil }
        let people = [mom, dad, masha].map {
            TaoGroupDemo.Person(accountID: $0.accountID, name: $0.displayName, encryptionPublicKey: $0.encryptionPublicKey)
        }
        let bot = TaoGroupDemo.Person(accountID: assistant.accountID, name: assistant.displayName,
                                      encryptionPublicKey: assistant.encryptionPublicKey, isBot: true)
        let seed = TaoGroupDemo.seed(admin: own, adminName: ownDisplayName, people: people, bot: bot, now: now)
        let lines = TaoGroupDemo.lines(mom: mom.accountID, dad: dad.accountID, masha: masha.accountID,
                                       assistant: assistant.accountID)
        let messages = lines.enumerated().map { index, line in
            var message = TaoChatMessage(
                contactID: TaoGroupDemo.groupID,
                text: line.text,
                isOutgoing: line.author == nil,
                timestamp: now.addingTimeInterval(-line.minutesAgo * 60),
                sortSequence: TaoGroupDemo.firstSequence + index,
                transportMessageID: String(format: "demo-group-tx-%02ld", index + 1),
                clientMessageID: String(format: "demo-group-%02ld", index + 1),
                authorAccountID: line.author
            )
            message.addressedTo = line.addressedTo
            switch line.attachment {
            case .photo:
                message.image = TaoDemoArtwork.seasidePhotoJPEG().map {
                    TaoImageAttachment(filename: TaoGroupDemo.photoName, mimeType: "image/jpeg", data: $0)
                }
            case .voice:
                message.audio = voiceNote(TaoGroupDemo.voiceTranscript, seconds: 4, pitch: 230)
            case .file:
                message.file = TaoFileAttachment(kind: "file", filename: TaoGroupDemo.checklistName, mimeType: "application/pdf",
                                                 documentType: "com.adobe.pdf", data: TaoDemoArtwork.ticketsPDF())
            case nil:
                break
            }
            return message
        }
        return (seed.state, seed.pins, messages)
    }

    /// Masha's shared-items archive (§4.15 "See All"): seven photos and seven files, so each segment
    /// is over the six-item preview. The bytes are the two generated artworks reused under different
    /// names — the page proves the layout and the paging, not the painting.
    static let mashaArchivePhotos = [
        "Sports day.jpg", "School play.jpg", "Cat on the sofa.jpg", "Pancakes.jpg",
        "Bike ride.jpg", "Snow in the yard.jpg", "New shoes.jpg",
    ]
    static let mashaArchiveFiles = [
        "Timetable.pdf", "Reading list.pdf", "Field trip.pdf", "Report card.pdf",
        "Music practice.pdf", "Camp packing list.pdf", "Class photo order.pdf",
    ]

    static let assistantReplyChunks = [
        "Happy to help! 📸 ",
        "A few quick tips:\n\n",
        "1. Keep one photo per page for close-ups\n",
        "2. Add the date under each photo\n",
        "3. Leave the last page for everyone's signatures",
    ]

    /// G-05: the seeded per-chat draft of spec §11.2 — Grandma Lena's row reads "Draft: …" while the
    /// chat itself is untouched.
    static let grandmaDraft = "Happy birthday, Grandma! 🎂"

    /// `-TaoSDemoComposer typing`: the half-written message of spec §4.10 ②.
    static let typingDraft = "Hello, are you coming tonight"

    /// What Settings › Account draws instead of a transfer QR in demo mode (§4.18 shot). It is not a
    /// key export and not even a `taos://transfer-account` link: scanning it does nothing anywhere.
    static let transferQRPlaceholder = "taos-demo://account-transfer-placeholder/not-a-real-export"

    /// `-TaoSDemoComposer editing`: the edit in progress is the original with a change in it, so the
    /// shot shows an accessory and a field that differ (§4.10 ④).
    static func editedDraft(from original: String) -> String {
        guard !original.contains("7") else {
            return original.replacingOccurrences(of: "7", with: "8")
        }
        return original + " at 8"
    }

    /// `-TaoSDemoStage sendItems`: the three files the sheet lists (§5.1.6).
    @MainActor
    static func dropItems() -> [(data: Data, filename: String)] {
        [
            (TaoDemoArtwork.seasidePhotoJPEG() ?? Data([0x01]), "Beach day.jpg"),
            (TaoDemoArtwork.ticketsPDF(), "Tickets.pdf"),
            (TaoDemoArtwork.movieData(bytes: 48_000), "Sandcastle.mov"),
        ]
    }

    /// `-TaoSDemoStress YES`: one delta every 300 ms for 60 s.
    static let stressDuration: TimeInterval = 60

    static func stressChunk(_ index: Int) -> String {
        index == 0 ? "Streaming stress test: " : "chunk \(index) · "
    }

    @MainActor
    struct Family {
        var contacts: [TaoContact]
        var messages: [TaoChatMessage]
        var unreadCounts: [String: Int]
        var pins: [String: [TaoPinnedMessage]]
        var banners: [String: TaoChatBanner]
        var onlineBotIDs: Set<String>
        /// Chat pins, most recently pinned first (G-04).
        var pinnedChatIDs: [String]
        /// Chats marked unread by hand (G-08): badge, no separator.
        var manuallyUnreadIDs: [String]
        /// G-07: where reading stopped in each chat that has unread messages. Opening the chat turns
        /// the anchor into the "Unread Messages" band, exactly as a real `markChatRead` does.
        var firstUnreadAnchors: [String: UUID]
    }

    @MainActor
    static func family(
        ownAccountID me: String,
        now: Date,
        scenario: TaoDemoOptions.Scenario
    ) -> Family {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        func minutesAgo(_ minutes: Double) -> Date {
            now.addingTimeInterval(-minutes * 60)
        }
        func daysAgo(_ days: Int, _ hour: Int, _ minute: Int) -> Date {
            let day = calendar.date(byAdding: .day, value: -days, to: today) ?? today
            return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
        }
        func yesterday(_ hour: Int, _ minute: Int) -> Date {
            daysAgo(1, hour, minute)
        }

        let contacts = [
            contact("Mom", momID, .person, avatar: portrait(.mother), keySeed: 11),
            contact("Dad", dadID, .person, avatar: nil, keySeed: 23),
            contact("Masha", mashaID, .person, avatar: portrait(.daughter), keySeed: 37),
            contact("Grandma Lena", grandmaID, .person, avatar: portrait(.grandmother), keySeed: 53),
            contact("Uncle Pete", peteID, .person, avatar: nil, keySeed: 67),
            contact("Weather", weatherID, .bot, avatar: nil, keySeed: 79),
            contact("Assistant", assistantID, .bot, avatar: markAvatar(.robot), keySeed: 97),
            contact("Family Calendar", calendarID, .bot, avatar: markAvatar(.calendar), keySeed: 109),
            contact("Riddles", riddlesID, .bot, avatar: markAvatar(.die), keySeed: 127),
            contact("Translator", translatorID, .bot, avatar: nil, keySeed: 149),
        ]

        // Every message carries a client and a transport id: reactions, edits, pins, and threads all
        // target them.
        var messages: [TaoChatMessage] = []
        @discardableResult
        func add(
            _ contactID: String,
            _ text: String,
            outgoing: Bool = false,
            at timestamp: Date,
            image: TaoImageAttachment? = nil,
            audio: TaoAudioAttachment? = nil,
            file: TaoFileAttachment? = nil,
            pending: Bool = false,
            buttonsAnswered: Bool = false,
            inThread threadRootID: String? = nil,
            reactions: [String: Set<String>] = [:],
            edited: Bool = false,
            readBy: Set<String> = [],
            streaming: Bool = false
        ) -> (clientID: String, transportID: String) {
            let number = messages.count + 1
            let clientID = String(format: "demo-msg-%03ld", number)
            let transportID = String(format: "demo-tx-%03ld", number)
            messages.append(
                TaoChatMessage(
                    contactID: contactID,
                    text: text,
                    image: image,
                    audio: audio,
                    file: file,
                    isOutgoing: outgoing,
                    timestamp: timestamp,
                    deliveryState: pending ? .pending : .sent,
                    outboundText: pending ? text : nil,
                    areButtonsDisabled: buttonsAnswered,
                    transportMessageID: transportID,
                    threadRootMessageID: threadRootID,
                    clientMessageID: clientID,
                    reactions: reactions,
                    isEdited: edited,
                    readBy: readBy,
                    isStreaming: streaming
                )
            )
            return (clientID, transportID)
        }

        // MARK: Mom — bubbles, grouping, tails, day capsules, band, reactions, thread, media, voice,
        // file, ticks, pending, edited, jumbo.
        let tickets = add(momID, "Did you get the tickets for Saturday?", at: daysAgo(14, 19, 12))
        add(momID, "Yes! 🎟️", outgoing: true, at: daysAgo(14, 19, 20), readBy: [momID])
        add(
            momID,
            "",
            outgoing: true,
            at: daysAgo(14, 19, 21),
            file: TaoFileAttachment(
                kind: "file",
                filename: "Tickets.pdf",
                mimeType: "application/pdf",
                documentType: "com.adobe.pdf",
                data: TaoDemoArtwork.ticketsPDF()
            ),
            readBy: [momID]
        )
        // Edge-to-edge image with a footer overlay: the message carries no caption.
        add(
            momID,
            "",
            at: daysAgo(3, 16, 5),
            image: TaoDemoArtwork.crayonDrawingJPEG().map {
                TaoImageAttachment(filename: "Masha's drawing.jpg", mimeType: "image/jpeg", data: $0)
            },
            reactions: ["❤️": [me, momID]]
        )
        add(momID, "It's beautiful 😍", outgoing: true, at: daysAgo(3, 16, 9), readBy: [momID])
        let dinner = add(momID, "Dinner on Sunday? 🍲", at: yesterday(18, 40))
        // A 1:1 chat has no per-message author, so the family's replies all render as incoming.
        add(momID, "Yes! What should I bring?", at: yesterday(18, 44), inThread: dinner.clientID)
        add(momID, "Bring the pie 🥧", outgoing: true, at: yesterday(18, 46), inThread: dinner.clientID, readBy: [momID])
        add(
            momID,
            "",
            at: yesterday(18, 52),
            audio: voiceNote("And the kids' drawings", seconds: 4, pitch: 214),
            inThread: dinner.clientID
        )
        add(momID, "🎉🎉", outgoing: true, at: yesterday(19, 2), readBy: [momID])
        add(
            momID,
            "See you at 7 — the tickets are in my bag",
            outgoing: true,
            at: yesterday(19, 5),
            edited: true,
            readBy: [momID]
        )
        // Today, after the unread anchor: this is where Mom's "Unread Messages" band sits (G-07).
        let momFirstUnread = add(momID, "Are you coming at 7?", at: minutesAgo(15))
        add(momID, "Dad says hi 👋", at: minutesAgo(14))
        add(
            momID,
            "",
            outgoing: true,
            at: minutesAgo(9),
            audio: voiceNote("On my way, ten minutes", seconds: 7, pitch: 186)
        )
        add(
            momID,
            "",
            outgoing: true,
            at: minutesAgo(6),
            file: TaoFileAttachment(
                kind: "video",
                filename: "Beach.mov",
                mimeType: "video/quicktime",
                documentType: "com.apple.quicktime-movie",
                data: TaoDemoArtwork.movieData(bytes: 14_000_000)
            )
        )
        add(momID, "On my way", outgoing: true, at: minutesAgo(2), pending: true)

        // MARK: Dad — one sent-but-unread outgoing message, then a group of three unread replies.
        add(dadID, "Running late", outgoing: true, at: minutesAgo(64))
        let dadFirstUnread = add(dadID, "Traffic on the bridge", at: minutesAgo(21))
        add(dadID, "Leaving the office now", at: minutesAgo(20))
        add(dadID, "Can someone pick up Masha at 5?", at: minutesAgo(19))

        // MARK: Masha — an image without a caption, an image **with** one, and a voice note without
        // a transcript, on top of
        // a small archive that gives Contact Info's three segments more than six items each, so the
        // "See All" page of §4.15 has something to show (M2 → M4 carried requirement). Everything
        // here is older than the two messages below, so no chat row, badge or timeline shot changes.
        let holidayPhoto = TaoDemoArtwork.seasidePhotoJPEG()
        let drawingPhoto = TaoDemoArtwork.crayonDrawingJPEG()
        for (index, name) in TaoDemoSeed.mashaArchivePhotos.enumerated() {
            let bytes = index.isMultiple(of: 2) ? holidayPhoto : drawingPhoto
            add(
                mashaID,
                "",
                at: daysAgo(9 - index / 2, 15, 10 + index * 3),
                image: bytes.map { TaoImageAttachment(filename: name, mimeType: "image/jpeg", data: $0) }
            )
        }
        for (index, name) in TaoDemoSeed.mashaArchiveFiles.enumerated() {
            add(
                mashaID,
                "",
                at: daysAgo(8 - index / 3, 17, 20 + index * 2),
                file: TaoFileAttachment(
                    kind: "file",
                    filename: name,
                    mimeType: "application/pdf",
                    documentType: "com.adobe.pdf",
                    data: TaoDemoArtwork.ticketsPDF()
                )
            )
        }
        for index in 0..<7 {
            add(
                mashaID,
                "",
                at: daysAgo(6 - index / 3, 19, 5 + index * 4),
                audio: voiceNote(nil, seconds: Double(3 + index % 4), pitch: 220 + Double(index) * 11)
            )
        }
        add(
            mashaID,
            "",
            at: minutesAgo(140),
            image: holidayPhoto.map {
                TaoImageAttachment(filename: "Beach day.jpg", mimeType: "image/jpeg", data: $0)
            }
        )
        // The other half of the §4.9 media bubble, one bubble below the caption-less one: a photo
        // **with** a caption, so a shot can show that the picture is clipped at the bubble's top
        // corners and the caption sits under it inside the same bubble. Added in the M4 fix round;
        // it sits between the two newest messages, so no chat row, badge or unread anchor moves.
        add(
            mashaID,
            "I drew our house at school today 🎨",
            at: minutesAgo(139),
            image: drawingPhoto.map {
                TaoImageAttachment(filename: "Our house.jpg", mimeType: "image/jpeg", data: $0)
            }
        )
        add(mashaID, "", at: minutesAgo(138), audio: voiceNote(nil, seconds: 3, pitch: 268))

        // MARK: Grandma Lena — the draft ("Happy birthday, Grandma! 🎂") arrives with G-05 in M5.
        add(grandmaID, "How are my darlings? ❤️", at: daysAgo(3, 11, 20))
        add(grandmaID, "All good! Photos soon", outgoing: true, at: daysAgo(3, 11, 42), readBy: [grandmaID])

        // MARK: Uncle Pete, Translator — no messages ("Say hello 👋" / "Bot · tap to start").

        // MARK: Weather — a banner, a used keyboard, markdown with an inline data: image, 3 pins.
        let storm = add(weatherID, "⚠️ Storm warning for Berlin tonight, gusts up to 80 km/h.", at: daysAgo(3, 20, 10))
        let dayPicker = add(
            weatherID,
            "Which day would you like?\n:::[Today] [Tomorrow] [This week]",
            at: daysAgo(1, 7, 30),
            buttonsAnswered: true
        )
        add(weatherID, "Tomorrow", outgoing: true, at: daysAgo(1, 7, 31), readBy: [weatherID])
        let forecast = add(weatherID, weatherForecast(), at: minutesAgo(15))
        add(weatherID, "Rain starts at 18:10 — take an umbrella ☔️", at: minutesAgo(2))

        // MARK: Assistant — markdown with a code block and a 3-column table, a long plain-text
        // message (the macOS large-text fallback), and a streaming reply.
        add(
            assistantID,
            "Can you summarise the school newsletter?",
            outgoing: true,
            at: minutesAgo(15),
            readBy: [assistantID]
        )
        add(assistantID, newsletterAnswer, at: minutesAgo(14))
        add(assistantID, longPlainLog(), at: minutesAgo(13))
        // Scenario `bots`: the newest message is an empty stream, so the chat shows a typing bubble.
        add(
            assistantID,
            scenario == .bots ? "" : "The newsletter covers three things: ",
            at: minutesAgo(0.2),
            streaming: true
        )

        // MARK: Family Calendar — a used keyboard with my reply, then an active one.
        add(
            calendarID,
            "Pick up Masha at 17:00?\n:::[👍 Yes|Yes please=>yes] [No]",
            at: yesterday(14, 5),
            buttonsAnswered: true
        )
        add(calendarID, "Yes please", outgoing: true, at: yesterday(14, 6), readBy: [calendarID])
        add(
            calendarID,
            "Dentist tomorrow at 10:00 — confirm?\n:::[👍 Yes|Yes please=>yes] [No] [Remind me=>later]",
            at: minutesAgo(15)
        )

        // MARK: Riddles — six one-grapheme buttons, so they fit one row.
        add(riddlesID, "Roll the dice! 🎲\n:::[⚀] [⚁] [⚂] [⚃] [⚄] [⚅]", at: minutesAgo(15))

        // MARK: Dad — two locations (docs/protocol.md "Locations"): mine without a name, then his
        // with a place. Seeded last, so no earlier demo id moves; their times put them in his chat
        // before the unread band.
        add(dadID, "", outgoing: true, at: minutesAgo(66), readBy: [dadID])
        messages[messages.count - 1].location = TaoLocation(latitude: 52.50731, longitude: 13.39033, accuracyM: 12)
        add(dadID, "", at: minutesAgo(25))
        messages[messages.count - 1].location = TaoLocation(
            latitude: 52.52191, longitude: 13.41321, accuracyM: 8,
            title: "Alexanderplatz", address: "Alexanderplatz, 10178 Berlin"
        )

        // G-07: the anchors, resolved to the seeded messages' local ids.
        func localID(_ clientID: String) -> UUID? {
            messages.first { $0.clientMessageID == clientID }?.id
        }
        var firstUnreadAnchors: [String: UUID] = [:]
        firstUnreadAnchors[momID] = localID(momFirstUnread.clientID)
        firstUnreadAnchors[dadID] = localID(dadFirstUnread.clientID)
        firstUnreadAnchors[weatherID] = localID(forecast.clientID)

        // One strictly increasing sequence across all chats, in chronological order.
        let chronological = messages.indices.sorted { lhs, rhs in
            messages[lhs].timestamp != messages[rhs].timestamp
                ? messages[lhs].timestamp < messages[rhs].timestamp
                : lhs < rhs
        }
        for (offset, index) in chronological.enumerated() {
            messages[index].sortSequence = offset + 1
        }

        return Family(
            contacts: contacts,
            messages: messages,
            unreadCounts: [momID: 2, dadID: 3, weatherID: 2],
            pins: [
                momID: [
                    TaoPinnedMessage(
                        pinID: "demo-pin-mom-tickets",
                        clientMessageID: tickets.clientID,
                        transportMessageID: tickets.transportID,
                        pinnedAt: daysAgo(14, 19, 30)
                    ),
                ],
                weatherID: [
                    TaoPinnedMessage(
                        pinID: "demo-pin-weather-storm",
                        clientMessageID: storm.clientID,
                        transportMessageID: storm.transportID,
                        pinnedAt: minutesAgo(3 * 24 * 60)
                    ),
                    TaoPinnedMessage(
                        pinID: "demo-pin-weather-day",
                        clientMessageID: dayPicker.clientID,
                        transportMessageID: dayPicker.transportID,
                        pinnedAt: minutesAgo(24 * 60)
                    ),
                    TaoPinnedMessage(
                        pinID: "demo-pin-weather-forecast",
                        clientMessageID: forecast.clientID,
                        transportMessageID: forecast.transportID,
                        pinnedAt: minutesAgo(60)
                    ),
                ],
            ],
            banners: [
                weatherID: TaoChatBanner(
                    text: weatherBanner,
                    messageID: "demo-banner-weather",
                    updatedAt: minutesAgo(15)
                ),
            ],
            onlineBotIDs: [weatherID, assistantID],
            // Newest pin first: Weather was pinned last and therefore shows above Mom (spec §11.2).
            pinnedChatIDs: [weatherID, momID],
            manuallyUnreadIDs: [mashaID],
            firstUnreadAnchors: firstUnreadAnchors
        )
    }

    static func contactShareBundle(
        for account: TaoAccount,
        displayName: String,
        now: Date
    ) -> ContactBundleResponsePayload {
        ContactBundleResponsePayload(
            code: "DemoDemoDemoDemo",
            title: displayName,
            issuerAccountID: account.accountID,
            createdAt: Int(now.timeIntervalSince1970),
            expiresAt: nil,
            contacts: [
                ContactBundleAccountPayload(
                    accountID: account.accountID,
                    displayName: displayName,
                    avatar: nil,
                    signingPublicKey: account.signingPublicKey,
                    encryptionPublicKey: account.encryptionPublicKey
                ),
            ],
            shortPath: "/contact-bundles/DemoDemoDemoDemo",
            bundleURL: "taos://contact-bundle/DemoDemoDemoDemo",
            qrPayload: "taos://contact-bundle/DemoDemoDemoDemo"
        )
    }

    @MainActor
    static func contact(
        _ displayName: String,
        _ accountID: String,
        _ kind: TaoContactKind,
        avatar: TaoImageAttachment?,
        keySeed: UInt8,
        signingPublicKey: String? = nil,
        encryptionPublicKey: String? = nil,
        keyBundle: TaoKeyBundlePayload? = nil,
        trust: TaoAccountTrust? = nil
    ) -> TaoContact {
        TaoContact(
            accountID: accountID,
            displayName: displayName,
            // A well-formed key that nothing ever encrypts to (demo sends complete locally), fixed
            // per contact so the Contact Info fingerprint is the same in every screenshot.
            encryptionPublicKey: encryptionPublicKey ?? publicKey(seed: keySeed),
            avatar: avatar,
            kind: kind,
            signingPublicKey: signingPublicKey,
            keyBundle: keyBundle,
            trust: trust
        )
    }

    /// 32 deterministic bytes, base64url — the shape of a Curve25519 public key.
    static func publicKey(seed: UInt8) -> String {
        let start = Int(seed) * 37 + 7
        return Data((0..<32).map { (index: Int) -> UInt8 in UInt8((start + index * 11) % 251) }).base64URLString()
    }

    @MainActor
    static func ownAvatar() -> TaoImageAttachment? {
        TaoDemoArtwork.blossomAvatarPNG().map {
            TaoImageAttachment(filename: "anna.png", mimeType: "image/png", data: $0)
        }
    }

    @MainActor
    private static func portrait(_ style: TaoDemoArtwork.PortraitStyle) -> TaoImageAttachment? {
        TaoDemoArtwork.portraitAvatarPNG(style).map {
            TaoImageAttachment(filename: "avatar.png", mimeType: "image/png", data: $0)
        }
    }

    @MainActor
    private static func markAvatar(_ mark: TaoDemoArtwork.AvatarMark) -> TaoImageAttachment? {
        TaoDemoArtwork.markAvatarPNG(mark).map {
            TaoImageAttachment(filename: "avatar.png", mimeType: "image/png", data: $0)
        }
    }

    /// Carries its transcript already, so no speech recognition (or its permission prompt) runs.
    /// `nil` leaves the "Voice message" placeholder. The WAV really is `seconds` long, so the
    /// duration label M4 adds matches what plays.
    @MainActor
    private static func voiceNote(_ transcript: String?, seconds: Double, pitch: Double) -> TaoAudioAttachment {
        TaoAudioAttachment(
            filename: "voice-note.wav",
            mimeType: "audio/wav",
            data: TaoDemoArtwork.voiceNoteWAV(duration: seconds, pitch: pitch),
            description: transcript
        )
    }

    /// A heading, a bullet list and an inline map. The map is a `data:` URI — the markdown renderer
    /// would otherwise fetch an http(s) image, which a hermetic launch refuses. The whole message
    /// stays well under the 24,000-byte formatted-markdown limit.
    @MainActor
    private static func weatherForecast() -> String {
        var lines = [
            "## Berlin · next 24 hours",
            "",
            "- Morning: 16°C, sunny",
            "- Afternoon: 21°C, light breeze",
            "- Evening: rain from 18:10 🌧️",
            "- Night: 12°C, clearing",
        ]
        if let map = TaoDemoArtwork.rainMapPNG() {
            lines += ["", "![map](data:image/png;base64,\(map.base64EncodedString()))"]
        }
        return lines.joined(separator: "\n")
    }

    /// A fenced code block and a three-column table (spec §11.3, Assistant).
    static let newsletterAnswer = [
        "Three things this week:",
        "",
        "| Day | What | Who |",
        "| --- | --- | --- |",
        "| Tue | Swimming kit | Masha |",
        "| Thu | Bake sale | Both |",
        "| Fri | Parents' evening | You |",
        "",
        "Add it to the family calendar with:",
        "",
        "```",
        "taos calendar add --from newsletter.pdf \\",
        "                  --calendar family \\",
        "                  --remind 1d",
        "```",
    ].joined(separator: "\n")

    /// About 30 KB of plain text: past the 24,000-byte limit, so the macOS large-text fallback
    /// renders instead of the formatted view. The iOS seed keeps this one short (no fallback there).
    private static func longPlainLog() -> String {
        var log = "Here is the full log…\n"
        var line = 1
        while log.utf8.count < 30_000 {
            log += String(
                format: "Newsletter import · line %03ld · page %03ld · parsed OK · 0 warnings\n",
                line,
                (line + 19) / 20
            )
            line += 1
        }
        return log
    }
}

/// In-memory stand-ins for photos, avatars, voice notes, and documents. Nothing here touches the
/// file system, the network, or a permission-gated API.
///
/// Everything is drawn from shapes and gradients rather than from emoji glyphs: the iOS 26.3
/// simulator runtime ships without a colour-emoji font, and artwork built on emoji would come out as
/// "?" boxes in every iOS screenshot. (Emoji inside message *text* stay as the spec writes them.)
@MainActor
private enum TaoDemoArtwork {
    enum PortraitStyle {
        case mother
        case daughter
        case grandmother
    }

    /// The bot avatars of spec §11.2, drawn instead of set as emoji: 🤖, 📅, 🎲.
    enum AvatarMark {
        case robot
        case calendar
        case die
    }

    // MARK: Avatars (256 × 256 PNG on a pastel disc)

    /// Anna: a five-petal blossom.
    static func blossomAvatarPNG() -> Data? {
        render(width: 256, height: 256, as: .png) { rect in
            disc(rect, rgb(1.00, 0.90, 0.93))
            let center = NSPoint(x: rect.midX, y: rect.midY)
            let petal = rgb(0.93, 0.48, 0.62)
            for index in 0..<5 {
                let angle = Double(index) / 5 * 2 * .pi + .pi / 2
                let offset = NSPoint(x: center.x + cos(angle) * 46, y: center.y + sin(angle) * 46)
                petal.setFill()
                NSBezierPath(ovalIn: NSRect(x: offset.x - 38, y: offset.y - 38, width: 76, height: 76)).fill()
            }
            rgb(1.00, 0.82, 0.35).setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - 30, y: center.y - 30, width: 60, height: 60)).fill()
        }
    }

    /// A flat portrait: shoulders, head, hair. Three hair shapes tell the three people apart without
    /// a single glyph.
    static func portraitAvatarPNG(_ style: PortraitStyle) -> Data? {
        let background: NSColor
        let hair: NSColor
        let garment: NSColor
        let skin: NSColor
        switch style {
        case .mother:
            background = rgb(1.00, 0.88, 0.78)
            hair = rgb(0.36, 0.22, 0.16)
            garment = rgb(0.29, 0.45, 0.62)
            skin = rgb(0.98, 0.82, 0.70)
        case .daughter:
            background = rgb(0.88, 0.84, 0.99)
            hair = rgb(0.85, 0.66, 0.29)
            garment = rgb(0.55, 0.38, 0.76)
            skin = rgb(0.99, 0.85, 0.74)
        case .grandmother:
            background = rgb(0.85, 0.93, 0.87)
            hair = rgb(0.78, 0.78, 0.80)
            garment = rgb(0.35, 0.52, 0.42)
            skin = rgb(0.97, 0.83, 0.73)
        }

        return render(width: 256, height: 256, as: .png) { rect in
            disc(rect, background)
            let center = NSPoint(x: rect.midX, y: rect.midY)

            // Shoulders: a wide disc clipped by the avatar circle.
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(ovalIn: rect).addClip()
            garment.setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - 88, y: rect.minY - 42, width: 176, height: 140)).fill()

            // Hair behind the head.
            hair.setFill()
            switch style {
            case .mother:
                NSBezierPath(ovalIn: NSRect(x: center.x - 62, y: center.y - 38, width: 124, height: 130)).fill()
            case .daughter:
                NSBezierPath(ovalIn: NSRect(x: center.x - 56, y: center.y - 20, width: 112, height: 112)).fill()
                // Two pigtails.
                for side in [-1.0, 1.0] {
                    NSBezierPath(
                        ovalIn: NSRect(x: center.x + side * 58 - 20, y: center.y - 6, width: 40, height: 52)
                    ).fill()
                }
            case .grandmother:
                NSBezierPath(ovalIn: NSRect(x: center.x - 54, y: center.y - 16, width: 108, height: 108)).fill()
                // A bun.
                NSBezierPath(ovalIn: NSRect(x: center.x - 22, y: center.y + 62, width: 44, height: 44)).fill()
            }

            // Face.
            skin.setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - 44, y: center.y - 38, width: 88, height: 100)).fill()

            // Fringe: a cap of hair over the top of the face.
            hair.setFill()
            let fringe = NSBezierPath()
            fringe.move(to: NSPoint(x: center.x - 46, y: center.y + 24))
            fringe.curve(
                to: NSPoint(x: center.x + 46, y: center.y + 24),
                controlPoint1: NSPoint(x: center.x - 30, y: center.y + 74),
                controlPoint2: NSPoint(x: center.x + 30, y: center.y + 74)
            )
            fringe.curve(
                to: NSPoint(x: center.x - 46, y: center.y + 24),
                controlPoint1: NSPoint(x: center.x + 26, y: center.y + 46),
                controlPoint2: NSPoint(x: center.x - 26, y: center.y + 46)
            )
            fringe.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// Bot avatars: a robot head (Assistant), a calendar card (Family Calendar), a die (Riddles) —
    /// the three generated avatars of the spec's cast table, as drawings rather than emoji glyphs.
    ///
    /// The ground is the **squircle**, not a disc: §2.2 clips a bot's avatar to the squircle, and a
    /// round drawing inside that clip just looks round with four empty corners — the shape rule the
    /// screenshots are meant to evidence disappears. Measured on `shots/M3/mac-01-main-light.png`:
    /// Assistant's left edge traced a circle (inset 15, 12, 10, … 0 … 10, 12, 15) where Weather's
    /// initials squircle traced 7, 4, 3, 2, 1, 1, 1, 0 … (iOS took this decision in I1; S1 mirror).
    static func markAvatarPNG(_ mark: AvatarMark) -> Data? {
        render(width: 256, height: 256, as: .png) { rect in
            let center = NSPoint(x: rect.midX, y: rect.midY)
            switch mark {
            case .robot:
                botGround(rect, rgb(0.24, 0.22, 0.52))
                let shell = rgb(0.88, 0.91, 0.98)
                let ink = rgb(0.18, 0.20, 0.34)
                // Antenna: a stem with a warm bulb.
                shell.setFill()
                NSBezierPath(rect: NSRect(x: center.x - 5, y: center.y + 54, width: 10, height: 26)).fill()
                rgb(0.99, 0.86, 0.45).setFill()
                NSBezierPath(ovalIn: NSRect(x: center.x - 14, y: center.y + 76, width: 28, height: 28)).fill()
                // Ears, then the head over them.
                shell.setFill()
                for side in [-1.0, 1.0] {
                    NSBezierPath(
                        roundedRect: NSRect(x: center.x + side * 73 - 9, y: center.y - 20, width: 18, height: 40),
                        xRadius: 8,
                        yRadius: 8
                    ).fill()
                }
                NSBezierPath(
                    roundedRect: NSRect(x: center.x - 66, y: center.y - 58, width: 132, height: 112),
                    xRadius: 26,
                    yRadius: 26
                ).fill()
                // Eyes and mouth.
                ink.setFill()
                for side in [-1.0, 1.0] {
                    NSBezierPath(
                        ovalIn: NSRect(x: center.x + side * 30 - 13, y: center.y + 2, width: 26, height: 26)
                    ).fill()
                }
                NSBezierPath(
                    roundedRect: NSRect(x: center.x - 30, y: center.y - 36, width: 60, height: 12),
                    xRadius: 6,
                    yRadius: 6
                ).fill()
            case .calendar:
                botGround(rect, rgb(1.00, 0.80, 0.80))
                let card = NSRect(x: center.x - 66, y: center.y - 62, width: 132, height: 120)
                rgb(1.00, 0.99, 0.98).setFill()
                NSBezierPath(roundedRect: card, xRadius: 16, yRadius: 16).fill()
                rgb(0.83, 0.29, 0.32).setFill()
                NSBezierPath(
                    roundedRect: NSRect(x: card.minX, y: card.maxY - 34, width: card.width, height: 34),
                    xRadius: 16,
                    yRadius: 16
                ).fill()
                NSBezierPath(rect: NSRect(x: card.minX, y: card.maxY - 40, width: card.width, height: 12)).fill()
                rgb(0.72, 0.74, 0.78).setFill()
                for row in 0..<3 {
                    for column in 0..<4 {
                        let dot = NSRect(
                            x: card.minX + 16 + CGFloat(column) * 26,
                            y: card.maxY - 68 - CGFloat(row) * 24,
                            width: 14,
                            height: 14
                        )
                        NSBezierPath(ovalIn: dot).fill()
                    }
                }
            case .die:
                botGround(rect, rgb(0.80, 0.94, 0.88))
                let face = NSRect(x: center.x - 64, y: center.y - 64, width: 128, height: 128)
                rgb(1.00, 1.00, 1.00).setFill()
                NSBezierPath(roundedRect: face, xRadius: 26, yRadius: 26).fill()
                rgb(0.18, 0.34, 0.30).setFill()
                let pips: [(CGFloat, CGFloat)] = [(-1, 1), (1, 1), (0, 0), (-1, -1), (1, -1)]
                for (x, y) in pips {
                    let dot = NSRect(
                        x: face.midX + x * 34 - 11,
                        y: face.midY + y * 34 - 11,
                        width: 22,
                        height: 22
                    )
                    NSBezierPath(ovalIn: dot).fill()
                }
            }
        }
    }

    // MARK: Photos (1200 × 900 JPEG)

    /// "Masha's drawing": wax-crayon house, sun, tree and clouds on paper.
    static func crayonDrawingJPEG() -> Data? {
        render(width: 1200, height: 900, as: .jpeg) { rect in
            rgb(0.99, 0.97, 0.91).setFill()
            rect.fill()
            // Sky and grass.
            rgb(0.68, 0.85, 0.97).setFill()
            NSRect(x: 0, y: 470, width: 1200, height: 430).fill()
            rgb(0.62, 0.83, 0.45).setFill()
            NSRect(x: 0, y: 0, width: 1200, height: 470).fill()
            // Sun with rays.
            rgb(1.00, 0.83, 0.25).setFill()
            rgb(1.00, 0.83, 0.25).setStroke()
            NSBezierPath(ovalIn: NSRect(x: 940, y: 660, width: 150, height: 150)).fill()
            for index in 0..<12 {
                let angle = Double(index) / 12 * 2 * .pi
                let ray = NSBezierPath()
                ray.lineWidth = 12
                ray.lineCapStyle = .round
                ray.move(to: NSPoint(x: 1015 + cos(angle) * 92, y: 735 + sin(angle) * 92))
                ray.line(to: NSPoint(x: 1015 + cos(angle) * 128, y: 735 + sin(angle) * 128))
                ray.stroke()
            }
            // Clouds.
            rgb(1.00, 1.00, 1.00).setFill()
            for (x, y, scale) in [(180.0, 730.0, 1.0), (430.0, 790.0, 0.7)] {
                for (offsetX, offsetY, size) in [(0.0, 0.0, 96.0), (66.0, 18.0, 76.0), (-60.0, 12.0, 70.0)] {
                    NSBezierPath(
                        ovalIn: NSRect(
                            x: x + offsetX * scale - size * scale / 2,
                            y: y + offsetY * scale - size * scale / 2,
                            width: size * scale,
                            height: size * scale
                        )
                    ).fill()
                }
            }
            // House.
            rgb(0.97, 0.94, 0.86).setFill()
            NSRect(x: 300, y: 210, width: 320, height: 260).fill()
            rgb(0.84, 0.34, 0.28).setFill()
            let roof = NSBezierPath()
            roof.move(to: NSPoint(x: 268, y: 470))
            roof.line(to: NSPoint(x: 652, y: 470))
            roof.line(to: NSPoint(x: 460, y: 636))
            roof.close()
            roof.fill()
            rgb(0.44, 0.30, 0.20).setFill()
            NSRect(x: 420, y: 210, width: 86, height: 150).fill()
            rgb(0.55, 0.80, 0.94).setFill()
            NSRect(x: 330, y: 330, width: 74, height: 74).fill()
            NSRect(x: 528, y: 330, width: 74, height: 74).fill()
            // Tree.
            rgb(0.46, 0.31, 0.19).setFill()
            NSRect(x: 800, y: 210, width: 48, height: 180).fill()
            rgb(0.25, 0.62, 0.34).setFill()
            NSBezierPath(ovalIn: NSRect(x: 720, y: 330, width: 210, height: 200)).fill()
            // Three crayon flowers.
            for x in [120.0, 660.0, 1020.0] {
                rgb(0.35, 0.60, 0.30).setStroke()
                let stem = NSBezierPath()
                stem.lineWidth = 8
                stem.move(to: NSPoint(x: x, y: 90))
                stem.line(to: NSPoint(x: x, y: 170))
                stem.stroke()
                rgb(0.92, 0.42, 0.62).setFill()
                for index in 0..<5 {
                    let angle = Double(index) / 5 * 2 * .pi
                    NSBezierPath(
                        ovalIn: NSRect(x: x + cos(angle) * 20 - 17, y: 190 + sin(angle) * 20 - 17, width: 34, height: 34)
                    ).fill()
                }
                rgb(1.00, 0.85, 0.35).setFill()
                NSBezierPath(ovalIn: NSRect(x: x - 15, y: 175, width: 30, height: 30)).fill()
            }
        }
    }

    /// A seaside "photo": sky gradient, sun, sea, sand and two beach umbrellas.
    static func seasidePhotoJPEG() -> Data? {
        render(width: 1200, height: 900, as: .jpeg) { rect in
            NSGradient(starting: rgb(0.35, 0.63, 0.92), ending: rgb(0.85, 0.93, 0.99))?
                .draw(in: rect, angle: -90)
            rgb(1.00, 0.93, 0.66).setFill()
            NSBezierPath(ovalIn: NSRect(x: 880, y: 650, width: 160, height: 160)).fill()
            // Sea with a few highlight bands.
            rgb(0.10, 0.45, 0.62).setFill()
            NSRect(x: 0, y: 300, width: 1200, height: 300).fill()
            rgb(0.24, 0.62, 0.76).setFill()
            for index in 0..<7 {
                NSRect(x: 0, y: 320 + CGFloat(index) * 38, width: 1200, height: 9).fill()
            }
            // Sand.
            rgb(0.95, 0.87, 0.68).setFill()
            NSRect(x: 0, y: 0, width: 1200, height: 305).fill()
            // Two umbrellas.
            for (x, tint) in [(340.0, rgb(0.87, 0.31, 0.33)), (820.0, rgb(0.27, 0.55, 0.45))] {
                rgb(0.55, 0.45, 0.33).setStroke()
                let pole = NSBezierPath()
                pole.lineWidth = 10
                pole.move(to: NSPoint(x: x, y: 60))
                pole.line(to: NSPoint(x: x, y: 252))
                pole.stroke()
                tint.setFill()
                let canopy = NSBezierPath()
                canopy.move(to: NSPoint(x: x - 150, y: 252))
                canopy.curve(
                    to: NSPoint(x: x + 150, y: 252),
                    controlPoint1: NSPoint(x: x - 110, y: 392),
                    controlPoint2: NSPoint(x: x + 110, y: 392)
                )
                canopy.close()
                canopy.fill()
            }
        }
    }

    /// The small rain map inlined into the Weather markdown (about 9 KB).
    static func rainMapPNG() -> Data? {
        render(width: 160, height: 96, as: .png) { rect in
            rgb(0.11, 0.17, 0.24).setFill()
            rect.fill()
            let cells: [(NSRect, NSColor)] = [
                (NSRect(x: 14, y: 46, width: 58, height: 32), NSColor(srgbRed: 0.30, green: 0.78, blue: 0.42, alpha: 0.75)),
                (NSRect(x: 32, y: 53, width: 26, height: 16), NSColor(srgbRed: 0.98, green: 0.84, blue: 0.30, alpha: 0.85)),
                (NSRect(x: 94, y: 16, width: 50, height: 28), NSColor(srgbRed: 0.30, green: 0.62, blue: 0.95, alpha: 0.75)),
                (NSRect(x: 108, y: 23, width: 18, height: 11), NSColor(srgbRed: 0.35, green: 0.85, blue: 0.45, alpha: 0.9)),
            ]
            for (oval, color) in cells {
                color.setFill()
                NSBezierPath(ovalIn: oval).fill()
            }
            let center = NSPoint(x: rect.midX, y: rect.midY)
            NSColor(srgbRed: 0.55, green: 0.75, blue: 0.85, alpha: 0.55).setStroke()
            for radius in stride(from: 14.0, through: 74.0, by: 20.0) {
                let ring = NSBezierPath(
                    ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                )
                ring.lineWidth = 1
                ring.stroke()
            }
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - 2.5, y: center.y - 2.5, width: 5, height: 5)).fill()
        }
    }

    // MARK: Documents and media

    /// The two theatre tickets, drawn in memory with Core Graphics. Each page carries a fine
    /// security guilloche — a deterministic full-entropy texture — which is also what brings the
    /// file to the ~1.2 MB the spec's fixture shows on its file chip.
    static func ticketsPDF(guillocheEdge: Int = 690) -> Data {
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 420, height: 180)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return Data()
        }
        let guilloche = noiseImage(width: guillocheEdge, height: guillocheEdge * 5 / 6)
        let seats = [("14C", "Row 14 · Seat C"), ("14D", "Row 14 · Seat D")]
        for (seat, row) in seats {
            context.beginPDFPage(nil)
            context.setFillColor(NSColor(srgbRed: 0.99, green: 0.98, blue: 0.96, alpha: 1).cgColor)
            context.fill(mediaBox)
            if let guilloche {
                context.saveGState()
                context.setAlpha(0.05)
                context.draw(guilloche, in: mediaBox)
                context.restoreGState()
            }
            context.setFillColor(NSColor(srgbRed: 0.16, green: 0.32, blue: 0.56, alpha: 1).cgColor)
            context.fill(CGRect(x: 0, y: 140, width: 420, height: 40))
            context.setFillColor(NSColor(srgbRed: 0.16, green: 0.32, blue: 0.56, alpha: 0.18).cgColor)
            context.fill(CGRect(x: 300, y: 0, width: 2, height: 140))

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            text("KOMISCHE OPER · SATURDAY 19:30", at: NSPoint(x: 18, y: 152), size: 14, weight: .bold, color: .white)
            text("Der Nussknacker", at: NSPoint(x: 18, y: 96), size: 22, weight: .semibold, color: .black)
            text(row, at: NSPoint(x: 18, y: 68), size: 13, weight: .regular, color: .darkGray)
            text("Anna · Order TAO-4821", at: NSPoint(x: 18, y: 44), size: 12, weight: .regular, color: .darkGray)
            text("Doors 19:00 · Hall A", at: NSPoint(x: 18, y: 24), size: 12, weight: .regular, color: .darkGray)
            text("SEAT", at: NSPoint(x: 322, y: 104), size: 11, weight: .regular, color: .darkGray)
            text(seat, at: NSPoint(x: 322, y: 64), size: 30, weight: .bold, color: .black)
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    /// A QuickTime container of the requested size: a real `ftyp` box followed by one large `free`
    /// box. Nothing plays it — the file chip shows only the name and the size (14 MB for Beach.mov).
    static func movieData(bytes: Int) -> Data {
        var data = Data()
        func appendBox(_ type: String, payload: Data) {
            var length = UInt32(8 + payload.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(contentsOf: Array(type.utf8))
            data.append(payload)
        }
        var brands = Data()
        brands.append(contentsOf: Array("qt  ".utf8))
        brands.append(contentsOf: [0x20, 0x05, 0x03, 0x00])
        brands.append(contentsOf: Array("qt  ".utf8))
        appendBox("ftyp", payload: brands)
        let padding = max(0, bytes - data.count - 8)
        appendBox("free", payload: Data(repeating: 0, count: padding))
        return data
    }

    /// A 16 kHz, 16-bit mono PCM WAV of a quiet voice-like hum, so the bubble really plays and the
    /// waveform has something to hash.
    static func voiceNoteWAV(duration: Double = 1.2, pitch: Double) -> Data {
        let sampleRate = 16_000
        let sampleCount = Int(duration * Double(sampleRate))
        var samples = Data(capacity: sampleCount * 2)
        for index in 0..<sampleCount {
            let time = Double(index) / Double(sampleRate)
            let envelope = sin(Double.pi * time / duration) * (0.55 + 0.45 * sin(2 * Double.pi * 3.1 * time))
            let tone = 0.6 * sin(2 * Double.pi * pitch * time)
                + 0.3 * sin(4 * Double.pi * pitch * time)
                + 0.1 * sin(6 * Double.pi * pitch * time)
            let sample = Int16((max(-1, min(1, tone * envelope * 0.2)) * Double(Int16.max)).rounded())
            withUnsafeBytes(of: sample.littleEndian) { samples.append(contentsOf: $0) }
        }

        var wav = Data()
        func append(_ text: String) { wav.append(contentsOf: Array(text.utf8)) }
        func append(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        func append(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        append("RIFF")
        append(UInt32(36 + samples.count))
        append("WAVE")
        append("fmt ")
        append(UInt32(16))              // PCM format chunk size
        append(UInt16(1))               // linear PCM
        append(UInt16(1))               // mono
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2))  // byte rate
        append(UInt16(2))               // block align
        append(UInt16(16))              // bits per sample
        append("data")
        append(UInt32(samples.count))
        wav.append(samples)
        return wav
    }

    // MARK: Drawing helpers

    private static func disc(_ rect: NSRect, _ color: NSColor) {
        color.setFill()
        NSBezierPath(ovalIn: rect).fill()
    }

    /// The bot squircle of §2.2 (`TaoUIAvatar` clips to a continuous rounded rect of 0.28 × side),
    /// so a generated bot avatar fills the shape it is shown in.
    private static func botGround(_ rect: NSRect, _ color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.28, yRadius: rect.height * 0.28).fill()
    }

    private static func text(
        _ string: String,
        at point: NSPoint,
        size: CGFloat,
        weight: NSFont.Weight,
        color: NSColor
    ) {
        NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: color,
        ]).draw(at: point)
    }

    /// A deterministic full-entropy RGB image (a linear congruential generator, so it is the same in
    /// every run and compresses to about its own size inside a PDF).
    private static func noiseImage(width: Int, height: Int) -> CGImage? {
        var state: UInt64 = 0x2545_F491_4F6C_DD1D
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let value = UInt32(truncatingIfNeeded: state >> 33)
            pixels[index] = UInt8(truncatingIfNeeded: value)
            pixels[index + 1] = UInt8(truncatingIfNeeded: value >> 8)
            pixels[index + 2] = UInt8(truncatingIfNeeded: value >> 16)
            pixels[index + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private static func rgb(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }

    private static func render(
        width: Int,
        height: Int,
        as fileType: NSBitmapImageRep.FileType,
        draw: (NSRect) -> Void
    ) -> Data? {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            return nil
        }
        bitmap.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        draw(NSRect(x: 0, y: 0, width: width, height: height))
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        let properties: [NSBitmapImageRep.PropertyKey: Any] = fileType == .jpeg ? [.compressionFactor: 0.82] : [:]
        return bitmap.representation(using: fileType, properties: properties)
    }
}
#endif

// MARK: - Shared model conformances & security hooks

extension TaoContactRequest: TaoSharedContactRequest {}
extension TaoContact: TaoSharedContact {}
extension TaoImageAttachment: TaoSharedImageAttachment {}
extension TaoAudioAttachment: TaoSharedAudioAttachment {
    var callTileDetail: String { durationDescription ?? sizeDescription }
}
extension TaoFileAttachment: TaoSharedFileAttachment {}
extension TaoChatMessage: TaoSharedMessage {
    var parsedVisibleText: String { parsedMessage.text }
    var parsedButtons: [TaoMessageButton] { parsedMessage.buttons }
    var sharedAddressedTo: [String] {
        get { addressedTo }
        set { addressedTo = newValue }
    }

    static func makeCallRecordMessage(contactID: String, text: String, clientMessageID: String) -> TaoChatMessage {
        TaoChatMessage(contactID: contactID, text: text, isOutgoing: true, deliveryState: .sent, clientMessageID: clientMessageID)
    }
}

extension TaoClientModel: TaoSharedSecurityModel, TaoSharedCoreSyncModel, TaoSharedGroupsAndWeModel, TaoSharedMessagingEngineModel {
    typealias Contact = TaoContact
    typealias Message = TaoChatMessage
    typealias ContactRequest = TaoContactRequest

    static var deviceDisplayKind: String { "Mac" }

    /// Startup step 1a: the server's name titles the Server feed, which is read once.
    func didReadServerInfo(_ info: ServerInfoPayload) {
        noteSystemServerInfo(info)
        Task { [weak self] in await self?.uploadPushTokenIfPossible() }
    }

    func didRemoveDamagedSpace() {
        snapshotOwnershipError = nil
        status = ""
        saveSnapshot()
    }

    /// docs/client.md "System messages": the Dock badge counts the feed; a `security` message that
    /// arrives while TaoS runs is notified.
    func systemFeedDidChange(fresh: [TaoSystemMessage]) {
        updateDockBadge()
        // docs/client.md "Registration by invitation": someone joined — and is a contact already.
        pullRosterForSystemMessages(fresh)
        guard !launchEnvironment.isHermetic else { return }
        for message in notifiableSystemMessages(fresh) {
            let content = UNMutableNotificationContent()
            content.title = systemFeedTitle
            content.body = TaoSystemMessageText.words(for: message, chatName: mutedChatName)
            content.sound = .default
            content.subtitle = scope.titleAmongSeveral ?? ""
            content.threadIdentifier = TaoNotificationThread.scoped(TaoSystemFeed.threadIdentifier, slot: scope.slot)
            content.userInfo = ["kind": TaoSystemMessageText.kind, "system_id": message.id, TaoSpaceNotifications.slotKey: scope.slot]
            UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "\(content.threadIdentifier)-\(message.id)", content: content, trigger: nil
            ))
        }
    }

    /// A system message that a contact was made (`account.joined`) pulls the roster at once, so the
    /// new contact is in Chats without waiting for the daily pull. A pull is idempotent and these
    /// messages are rare, so there is no coalescing beyond one pull per batch of news.
    private func pullRosterForSystemMessages(_ fresh: [TaoSystemMessage]) {
        guard groupsReachBroker, account != nil, fresh.contains(where: \.asksForRosterPull) else { return }
        systemRosterPull = Task { [weak self] in
            _ = await self?.syncRosterFromServer()
        }
    }

    func miniAppLeavingIfDeleted<T>(_ request: @escaping () async throws -> T) async throws -> T {
        try await leavingIfDeleted(request)
    }

    var isContactRequestsSyncPaused: Bool { syncPhase.isSyncing }

    func makeContactRequest(contact: TaoContact) -> TaoContactRequest {
        TaoContactRequest(contact: contact)
    }

    func clearPendingSnapshotMessagesAfterHistoryLoad() {
        pendingSnapshotMessageData = nil
    }

    func handlePendingMessageInHermeticOrDemo(_ message: TaoChatMessage) -> Bool {
        guard launchEnvironment.isHermetic else { return false }
        #if DEBUG
        if debugDeliversOutbox { return false }
        #endif
        completePendingMessageLocally(message)
        return true
    }

    func sendIAMBeforeDirectSendIfNeeded(to contact: TaoContact) async throws {
        try await sendIAMIfNeeded(to: contact)
    }

    func encodeDirectPendingMessagePlaintext(_ message: TaoChatMessage, to contact: TaoContact) throws -> Data {
        try Self.messagePlaintext(
            text: message.outboundText ?? message.text,
            image: message.image,
            audio: message.audio,
            file: message.file,
            extraImages: message.extraImages,
            extraFiles: message.extraFiles,
            button: message.outboundButton,
            threadRootMessageID: message.threadRootMessageID,
            syncRecipientAccountID: contact.accountID,
            clientMessageID: message.clientMessageID,
            forwardedFrom: message.forwardedFrom,
            contactCard: message.contactCard,
            location: message.location,
            replyTo: message.replyTo
        )
    }

    func encodeSelfSyncPlaintext(_ plaintext: Data, serverSequence: Int?) throws -> Data {
        try Self.selfSyncPlaintext(plaintext, serverSequence: serverSequence)
    }

    func pollInboxAfterDirectSend() async {
        await pollInbox(retries: 8)
    }

    var hasPendingDeletions: Bool { !pendingDeletions.isEmpty }

    /// The Mac asks for no time in the background.
    func outboxWillReturnBackgroundTime() {}

    func flushPendingDeletionsInRetryLoop() async {
        await deliverPendingDeletions()
    }

    func didFinishAcceptingContactRequest(_ contactID: String) {
        commitRosterSelection(contactID: contactID)
    }

    func upsertContactForPerson(_ contact: TaoContact) {
        upsertContact(contact)
    }

    func upsertRosterEntryForPerson(_ contact: TaoContact) async {
        _ = try? await upsertRosterEntry(contact, displayNameOverride: nil, assertsKind: false)
    }

    func syncRosterBeforeHistoryRetry() async -> Bool {
        await syncRosterFromServer() != nil
    }

    func syncRosterFromServerForPerson() async {
        await syncRosterFromServer()
    }

    var baseServerURLString: String { serverURL }

    var hasPendingCachedMessagesOnDisk: Bool {
        !didLoadCachedMessages && pendingSnapshotMessageData != nil
    }

    var groupsReachBroker: Bool {
        #if DEBUG
        if debugModelRequest != nil { return true }
        #endif
        return !launchEnvironment.isHermetic
    }

    var demoGroupCandidatePeople: [TaoServerAdminPeoplePayload.Person]? {
        #if DEBUG
        if launchEnvironment.demoOptions != nil, let own = account?.accountID {
            let people = contacts.filter { $0.kind == .person && !$0.isSharedChat && $0.accountID != own }.map {
                TaoGroupDemo.Person(accountID: $0.accountID, name: $0.displayName, encryptionPublicKey: $0.encryptionPublicKey)
            }
            return TaoGroupDemo.candidates(own: own, ownName: displayName, people: people)
        }
        #endif
        return nil
    }

    func checkNetworkAllowed() throws {
        try requireNetworkAccess()
    }

    func clearThreadReplyNotices(for contactID: String) {
        if threadReplyNoticesByContact[contactID] != nil { threadReplyNoticesByContact[contactID] = nil }
    }

    func didRemoveWeConversation() {
        if selectedContactID == TaoWe.chatID {
            selectedContactID = nil
        }
    }

    func fetchServerCapabilitiesForWe() async throws -> Set<String> {
        #if DEBUG
        if let info: TaoWeCapabilitiesProbe = try await debugFixtureResponse(
            method: "GET", path: "/v1/server-info", body: Data()
        ) {
            return Set(info.capabilities ?? [])
        }
        #endif
        try requireNetworkAccess()
        let info = try await serverClient.serverInfo()
        if groupsState.groupBot != info.groupBot { groupsState.groupBot = info.groupBot }
        return Set(info.capabilities ?? [])
    }

    func didReceiveWeServerCapabilities(_ capabilities: Set<String>) {
        supportsWeFiles = capabilities.contains(TaoWe.filesCapability)
    }

    func preparePendingMessageBeforeSharedDelivery(messageID: UUID, recipient: String) async throws {
        if let message = message(withID: messageID), let audio = await audioWithDescriptionIfNeeded(message.audio) {
            updateMessageAudio(messageID: messageID, audio: audio)
        }
        try await preparePendingFile(messageID: messageID, recipient: recipient)
    }

    func encodeChatMessagePlaintext(_ message: TaoChatMessage, chat: String, useOutboundText: Bool) throws -> Data {
        try Self.messagePlaintext(
            text: useOutboundText ? (message.outboundText ?? message.text) : message.text,
            image: message.image, audio: message.audio, file: message.file,
            extraImages: message.extraImages, extraFiles: message.extraFiles,
            threadRootMessageID: message.threadRootMessageID, clientMessageID: message.clientMessageID,
            forwardedFrom: message.forwardedFrom, chat: chat, contactCard: message.contactCard,
            location: message.location, replyTo: message.replyTo
        )
    }

    func encodeHistoryMessagePlaintext(_ message: TaoChatMessage, chat: String) -> Data? {
        try? Self.messagePlaintext(
            text: message.text, image: message.image, audio: message.audio, file: message.file,
            extraImages: message.extraImages, extraFiles: message.extraFiles, chat: chat
        )
    }

    /// The chat of a group this account left goes from this Mac with what it held and owed.
    func removeGroupConversation(_ groupID: String) {
        contacts.removeAll { $0.id == groupID }
        messagesByContact[groupID] = nil
        unreadCountsByContact[groupID] = nil
        firstUnreadMessageIDByContact[groupID] = nil
        pinnedChatIDs.removeAll { $0 == groupID }
        composerStates[groupID] = nil
        pendingDeletions.removeAll { $0.chat == groupID }
        if selectedContactID == groupID { selectedContactID = nil }
        if groupInfoID == groupID { groupInfoID = nil }
        saveSnapshot()
    }

    func openNewlyCreatedGroup(_ groupID: String) {
        selectedContactID = groupID
        commitRosterSelection(contactID: groupID)
    }

    func openDirectChat(_ accountID: String) {
        guard isDirectContact(accountID) else { return }
        groupInfoID = nil
        selectedContactID = accountID
        commitRosterSelection(contactID: accountID)
    }

    func didFinishWipeInMemory(by: String) {
        leftAccount = nil
        serverURL = ""
        deviceID = UUID().uuidString
        serverCapabilities = []
        blockedAccountIDs = []
        devicesList = nil
        reportTarget = nil
        wipeMarker = TaoWipe.readMarker(scope.sharedDefaults) ?? TaoWipe.Marker(by: by, at: Int(Date().timeIntervalSince1970 * 1000))
        status = ""
    }

    func didAdoptIdentity(_ next: TaoAccount) {
        saveKeychainIdentity(next)
        saveSnapshot()
    }

    func reportShared(_ message: String, kind: TaoSharedFeedbackKind, contactID: String?) {
        let mapped: TaoFeedback.Kind = switch kind {
        case .error: .error
        case .success: .success
        case .info: .info
        }
        report(message, kind: mapped, contactID: contactID)
    }
}

// MARK: - Groups (docs/group-chats.md §6, docs/client.md "Groups")

extension TaoContact {
    /// A group's conversation (docs/client.md "Groups"): like We it sits in `contacts` with the
    /// group's id, outside the roster, with the title of its latest checked revision.
    static func group(_ record: TaoGroupRecord) -> TaoContact {
        TaoContact(accountID: record.groupID, displayName: record.title, encryptionPublicKey: "", avatar: nil, kind: .person)
    }

    var isGroup: Bool { TaoGroups.isGroupID(accountID) }

    /// We or a group: no account behind it — no roster entry, IAM, presence, calls or Contact Info.
    var isSharedChat: Bool { isWe || isGroup }
}
