//
//  TaoAppUpdater.swift
//  TaoS
//
//  Updates for the Developer ID build handed out on a download page, through Sparkle 2
//  (readme "Updates (macOS)"). A release build knows its feed (`SUFeedURL`) and the token that
//  fetches it (`TaoUpdateToken`): build settings put both into Info.plist. A build without
//  them — every build from Xcode, the unit-test host, demo mode — never starts Sparkle: no checks,
//  no menu item, no error.
//

import Combine
import Foundation
import Observation
import Sparkle
import SwiftUI

/// Where this build looks for updates and the token that fetches them, read from Info.plist.
/// Nil for anything incomplete — a key missing, a build setting left unresolved, a token too short,
/// a feed that is not HTTPS — and then the updater stays off.
nonisolated struct TaoUpdateConfiguration: Equatable, Sendable {
    static let feedURLKey = "SUFeedURL"
    static let tokenKey = "TaoUpdateToken"
    static let publicKeyKey = "SUPublicEDKey"
    /// The download page's token is at least 32 characters, as the Android updater's.
    static let minimumTokenLength = 32
    /// Plain HTTP only for a feed on this Mac: the local end-to-end test of the updater.
    private static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1"]
    private static let tokenCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~+/="
    )

    let feedURL: URL
    let token: String

    /// The header every request to the download page carries: the appcast and the update itself.
    var httpHeaders: [String: String] { ["Authorization": "Bearer \(token)"] }

    init?(info: [String: Any]) {
        guard
            let feed = (info[Self.feedURLKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            let url = URL(string: feed), let host = url.host(percentEncoded: false), !host.isEmpty,
            url.scheme == "https" || (url.scheme == "http" && Self.loopbackHosts.contains(host)),
            let token = info[Self.tokenKey] as? String,
            token.count >= Self.minimumTokenLength,
            token.unicodeScalars.allSatisfy(Self.tokenCharacters.contains),
            // Sparkle refuses updates it cannot verify; without the key nothing could ever install.
            let publicKey = info[Self.publicKeyKey] as? String,
            Data(base64Encoded: publicKey)?.count == 32
        else { return nil }
        self.feedURL = url
        self.token = token
    }

    static var main: TaoUpdateConfiguration? {
        TaoUpdateConfiguration(info: Bundle.main.infoDictionary ?? [:])
    }
}

/// The version line of Settings › General: "1.0 (20261111120000)".
nonisolated enum TaoAppVersion {
    static func display(info: [String: Any]) -> String {
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    static var current: String { display(info: Bundle.main.infoDictionary ?? [:]) }
}

/// Owns Sparkle's standard updater: the scheduled checks (every six hours, Info.plist
/// `SUScheduledCheckInterval`), the "Check for Updates…" of the app menu and of Settings, and the
/// two settings Sparkle keeps in the app's defaults. Off — `isEnabled` false — without a
/// configuration or in a hermetic launch.
@MainActor
@Observable
final class TaoAppUpdater {
    static let shared = TaoAppUpdater(
        configuration: .main,
        hermetic: TaoClientLaunchEnvironment.current.isHermetic
    )

    let configuration: TaoUpdateConfiguration?
    private let hermetic: Bool
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var canCheckObservation: AnyCancellable?

    /// False while a check or an update is already under way.
    private(set) var canCheckForUpdates = false
    private(set) var automaticallyChecksForUpdates = false
    private(set) var automaticallyDownloadsUpdates = false

    init(configuration: TaoUpdateConfiguration?, hermetic: Bool) {
        self.configuration = configuration
        self.hermetic = hermetic
    }

    /// Whether this build updates itself at all.
    var isEnabled: Bool { configuration != nil && !hermetic }
    var isStarted: Bool { controller != nil }

    /// Starts Sparkle once, as the app finishes launching. The token goes into its headers before
    /// the first request, so the appcast and the download both carry it.
    func start() {
        guard isEnabled, let configuration, controller == nil else { return }
        let controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil
        )
        let updater = controller.updater
        updater.httpHeaders = configuration.httpHeaders
        self.controller = controller
        controller.startUpdater()
        canCheckObservation = updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in self?.canCheckForUpdates = value }
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ value: Bool) {
        guard let updater = controller?.updater else { return }
        updater.automaticallyChecksForUpdates = value
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
    }

    func setAutomaticallyDownloadsUpdates(_ value: Bool) {
        guard let updater = controller?.updater else { return }
        updater.automaticallyDownloadsUpdates = value
        automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
    }
}

enum TaoUpdateText {
    static var updates: String { String(localized: "Updates", comment: "Settings › General section: app updates") }
    static var checkForUpdates: String {
        String(localized: "Check for Updates…", comment: "App menu item and Settings button: look for a newer TaoS now")
    }
    static var version: String { String(localized: "Version", comment: "Settings › General › Updates: this app's version and build") }
    static var automaticallyCheck: String {
        String(localized: "Automatically check for updates", comment: "Settings › General › Updates toggle")
    }
    static var automaticallyInstall: String {
        String(localized: "Automatically download and install updates", comment: "Settings › General › Updates toggle")
    }
    static var footer: String {
        String(
            localized: "TaoS looks for a new build every six hours. An update downloaded by itself is installed when you quit TaoS.",
            comment: "Settings › General › Updates footer"
        )
    }
    static var disabled: String {
        String(localized: "This build does not update itself.", comment: "Settings › General › Updates: a development build without an update feed")
    }
}

/// App menu › Check for Updates…, under About TaoS.
struct TaoCheckForUpdatesCommand: View {
    let updater: TaoAppUpdater

    var body: some View {
        if updater.isEnabled {
            Button(TaoUpdateText.checkForUpdates) { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
        }
    }
}

/// Settings › General › Updates.
struct TaoUpdateSettingsSection: View {
    let updater: TaoAppUpdater

    var body: some View {
        Section {
            LabeledContent(TaoUpdateText.version, value: TaoAppVersion.current)
            if updater.isEnabled {
                Toggle(TaoUpdateText.automaticallyCheck, isOn: Binding(
                    get: { updater.automaticallyChecksForUpdates },
                    set: { updater.setAutomaticallyChecksForUpdates($0) }
                ))
                Toggle(TaoUpdateText.automaticallyInstall, isOn: Binding(
                    get: { updater.automaticallyDownloadsUpdates },
                    set: { updater.setAutomaticallyDownloadsUpdates($0) }
                ))
                // Sparkle downloads by itself only while it checks by itself.
                .disabled(!updater.automaticallyChecksForUpdates)
                Button(TaoUpdateText.checkForUpdates) { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            }
        } header: {
            Text(TaoUpdateText.updates)
        } footer: {
            Text(updater.isEnabled ? TaoUpdateText.footer : TaoUpdateText.disabled)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
