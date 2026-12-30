//
//  TaoAppUpdaterTests.swift
//  TaoSTests
//
//  readme "Updates (macOS)": a build updates itself only with a complete configuration in its
//  Info.plist — an HTTPS feed, the download token and Sparkle's public key — and never in a
//  hermetic launch; the token reaches Sparkle as a bearer header.
//

import Foundation
import Testing
@testable import TaoS

struct TaoUpdateConfigurationTests {
    private static let token = String(repeating: "aB3-_", count: 9) + "xyz"
    private static let publicKey = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
    private static let feed = "https://downloads.example.org/download/mac/appcast.xml"

    private static func info(
        feed: Any? = feed, token: Any? = token, publicKey: Any? = publicKey
    ) -> [String: Any] {
        var info: [String: Any] = [:]
        info["SUFeedURL"] = feed
        info["TaoUpdateToken"] = token
        info["SUPublicEDKey"] = publicKey
        return info
    }

    @Test func aCompleteConfigurationIsReadWithItsBearerHeader() throws {
        let configuration = try #require(TaoUpdateConfiguration(info: Self.info()))
        #expect(configuration.feedURL == URL(string: Self.feed))
        #expect(configuration.token == Self.token)
        #expect(configuration.httpHeaders == ["Authorization": "Bearer \(Self.token)"])
    }

    /// A build without the release script's settings: Info.plist holds empty strings.
    @Test func anEmptyFeedOrTokenTurnsTheUpdaterOff() {
        #expect(TaoUpdateConfiguration(info: Self.info(feed: "")) == nil)
        #expect(TaoUpdateConfiguration(info: Self.info(token: "")) == nil)
        #expect(TaoUpdateConfiguration(info: Self.info(feed: nil)) == nil)
        #expect(TaoUpdateConfiguration(info: Self.info(token: nil)) == nil)
        #expect(TaoUpdateConfiguration(info: [:]) == nil)
    }

    @Test func aMalformedTokenIsRefused() {
        #expect(TaoUpdateConfiguration(info: Self.info(token: String(Self.token.prefix(31)))) == nil)
        #expect(TaoUpdateConfiguration(info: Self.info(token: "$(TAO_UPDATE_TOKEN)")) == nil)
        #expect(TaoUpdateConfiguration(info: Self.info(token: Self.token + " ")) == nil)
        #expect(TaoUpdateConfiguration(info: Self.info(token: Self.token + "\nX-Other: 1")) == nil)
        #expect(TaoUpdateConfiguration(info: Self.info(token: 42)) == nil)
    }

    @Test func theFeedMustBeHTTPSExceptOnThisMac() {
        #expect(TaoUpdateConfiguration(info: Self.info(feed: "http://downloads.example.org/appcast.xml")) == nil)
        #expect(TaoUpdateConfiguration(info: Self.info(feed: "ftp://downloads.example.org/appcast.xml")) == nil)
        #expect(TaoUpdateConfiguration(info: Self.info(feed: "https:/download/mac/appcast.xml")) == nil)
        #expect(TaoUpdateConfiguration(info: Self.info(feed: "$(TAO_UPDATE_FEED_URL)")) == nil)
        #expect(TaoUpdateConfiguration(info: Self.info(feed: "http://127.0.0.1:8765/appcast.xml")) != nil)
        #expect(TaoUpdateConfiguration(info: Self.info(feed: "http://localhost:8765/appcast.xml")) != nil)
    }

    @Test func withoutSparklesPublicKeyNothingCouldInstall() {
        #expect(TaoUpdateConfiguration(info: Self.info(publicKey: nil)) == nil)
        #expect(TaoUpdateConfiguration(info: Self.info(publicKey: "")) == nil)
        #expect(TaoUpdateConfiguration(info: Self.info(publicKey: "bm90IGEga2V5")) == nil)
    }

    @Test func theVersionLineShowsVersionAndBuild() {
        #expect(TaoAppVersion.display(info: ["CFBundleShortVersionString": "1.0", "CFBundleVersion": "20261111120000"])
            == "1.0 (20261111120000)")
    }
}

@MainActor
struct TaoAppUpdaterTests {
    private static func configuration() throws -> TaoUpdateConfiguration {
        try #require(TaoUpdateConfiguration(info: [
            "SUFeedURL": "https://downloads.example.org/download/mac/appcast.xml",
            "TaoUpdateToken": String(repeating: "t", count: 48),
            "SUPublicEDKey": "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=",
        ]))
    }

    /// This test host is a development build: no feed, no token, so no updater.
    @Test func theTestHostDoesNotUpdateItself() {
        #expect(TaoUpdateConfiguration.main == nil)
        #expect(!TaoAppUpdater.shared.isEnabled)
        TaoAppUpdater.shared.start()
        #expect(!TaoAppUpdater.shared.isStarted)
    }

    @Test func withoutAConfigurationTheUpdaterStaysOff() {
        let updater = TaoAppUpdater(configuration: nil, hermetic: false)
        #expect(!updater.isEnabled)
        updater.start()
        #expect(!updater.isStarted)
        updater.checkForUpdates()
        #expect(!updater.canCheckForUpdates)
    }

    @Test func aHermeticLaunchNeverStartsIt() throws {
        let updater = TaoAppUpdater(configuration: try Self.configuration(), hermetic: true)
        #expect(!updater.isEnabled)
        updater.start()
        #expect(!updater.isStarted)
    }

    @Test func aReleaseConfigurationEnablesIt() throws {
        // Not started: that would schedule real checks from the test host.
        let updater = TaoAppUpdater(configuration: try Self.configuration(), hermetic: false)
        #expect(updater.isEnabled)
    }
}
