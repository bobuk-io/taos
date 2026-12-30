//
//  TaoThemeTests.swift
//  TaoSTests
//
//  docs/client-ui.md §2.10 "Appearance and colour themes": `docs/themes.json` reaches the app as it
//  is, the derivation gives the same colours as the reference values and
//  keeps text readable, the house theme leaves every §2.1 token exactly as it was, and the choice
//  (mode, theme, dark variant per theme) persists on the device.
//

import AppKit
import Foundation
import Observation
import SwiftUI
import Testing
@testable import TaoS

struct TaoThemeCatalogTests {
    private static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The app bundles `docs/themes.json` byte for byte and loads all twenty themes from it.
    @Test func theBundledCatalogIsDocsThemesJSON() throws {
        let url = try #require(Bundle.main.url(forResource: "themes", withExtension: "json"))
        let bundled = try Data(contentsOf: url)
        let source = try Data(contentsOf: Self.sources.appendingPathComponent("docs/themes.json"))
        #expect(bundled == source)

        let catalog = TaoThemeCatalog.bundled
        #expect(catalog.defaultID == "taos")
        #expect(catalog.themes.map(\.id) == [
            "taos", "wuxing", "xuanmo", "qingci", "qinglu", "bauhaus",
            "catppuccin", "dracula", "nord", "gruvbox", "solarized", "tokyo-night", "rose-pine",
            "one", "github", "everforest", "kanagawa", "ayu", "monokai", "night-owl",
        ])
        #expect(catalog.themes[0].house && catalog.themes[0].light.isEmpty && catalog.themes[0].dark.isEmpty)
        // A theme may give the incoming bubble and the unread badge colours of their own.
        let bauhaus = catalog.theme(id: "bauhaus")
        let bauhausTokens = TaoThemeTokens.make(theme: bauhaus, darkVariantID: nil)
        #expect(bauhausTokens.dynamic[.messageFill]?.light == 0xFFD500FF)
        #expect(bauhausTokens.dynamic[.messageFill]?.dark == 0x0048BAFF)
        #expect(bauhausTokens.dynamic[.incomingBubble]?.light == 0xFFFFFFFF)
        #expect(bauhausTokens.dynamic[.badgeFill]?.light == 0xE2001AFF)
        #expect(bauhausTokens.dynamic[.onBadge]?.light == 0xFFFFFFFF)
        let plain = TaoThemeTokens.make(theme: catalog.theme(id: "nord"), darkVariantID: nil)
        #expect(plain.dynamic[.messageFill] == plain.dynamic[.incomingBubble])
        #expect(plain.dynamic[.badgeFill] == plain.dynamic[.accentFill])
        let custom = TaoCustomPalette(bauhaus.light[0].palette).applied(to: bauhaus.light[0].palette)
        #expect(custom.incoming == nil && custom.badge == nil)
        let catppuccin = catalog.theme(id: "catppuccin")
        #expect(catppuccin.light.map(\.id) == ["latte"])
        #expect(catppuccin.dark.map(\.id) == ["mocha", "macchiato", "frappe"])
        #expect(catppuccin.dark[0].palette.bg == TaoRGB(hex: "#1e1e2e"))
        #expect(catppuccin.dark[2].name == "Frappé")
        for theme in catalog.themes where !theme.house {
            #expect(!theme.light.isEmpty && !theme.dark.isEmpty, "\(theme.id)")
        }
    }

    @Test func anUnknownThemeIsTheDefault() {
        #expect(TaoThemeCatalog.bundled.theme(id: "no-such-theme").id == "taos")
        #expect(TaoThemeCatalog.houseOnly.themes == [.house])
    }

    @Test func aBrokenFileIsRefused() throws {
        func catalog(_ themes: String) -> Data { Data(##"{"version":1,"default":"taos","themes":[\##(themes)]}"##.utf8) }
        let house = ##"{"id":"taos","name":"TaoS","house":true,"light":[],"dark":[]}"##
        let palette = ##"{"bg":"#ffffff","card":"#ffffff","surface":"#eeeeee","border":"#dddddd","text":"#000000","subtext":"#555555","primary":"#0000ff","red":"#ff0000","green":"#00aa00","yellow":"#aaaa00","blue":"#0000ff","purple":"#880088","pink":"#ff88aa","cyan":"#008888"}"##
        let variant = ##"{"id":"v","name":"V","palette":\##(palette)}"##

        #expect(throws: (any Error).self) { try TaoThemeCatalog.decode(Data("not json".utf8)) }
        #expect(throws: TaoThemeCatalog.LoadError.noHouseTheme) {
            try TaoThemeCatalog.decode(catalog(##"{"id":"x","name":"X","light":[\##(variant)],"dark":[\##(variant)]}"##))
        }
        #expect(throws: TaoThemeCatalog.LoadError.duplicateID("taos")) {
            try TaoThemeCatalog.decode(catalog(house + "," + house))
        }
        #expect(throws: TaoThemeCatalog.LoadError.missingVariants("x")) {
            try TaoThemeCatalog.decode(catalog(house + ##",{"id":"x","name":"X","light":[\##(variant)],"dark":[]}"##))
        }
        let badHex = variant.replacingOccurrences(of: "#0000ff", with: "blue")
        #expect(throws: (any Error).self) {
            try TaoThemeCatalog.decode(catalog(house + ##",{"id":"x","name":"X","light":[\##(badHex)],"dark":[\##(variant)]}"##))
        }
        let good = try TaoThemeCatalog.decode(catalog(house + ##",{"id":"x","name":"X","light":[\##(variant)],"dark":[\##(variant)]}"##))
        #expect(good.themes.map(\.id) == ["taos", "x"])
        #expect(good.themes[1].house == false)
    }

    @Test func variantsFollowTheModeAndTheChoice() {
        let tokyo = TaoThemeCatalog.bundled.theme(id: "tokyo-night")
        #expect(tokyo.variant(dark: false, darkVariantID: "moon")?.id == "day")
        #expect(tokyo.variant(dark: true, darkVariantID: nil)?.id == "night")
        #expect(tokyo.variant(dark: true, darkVariantID: "moon")?.id == "moon")
        #expect(tokyo.variant(dark: true, darkVariantID: "gone")?.id == "night")
        #expect(TaoTheme.house.variant(dark: true, darkVariantID: nil) == nil)
    }
}

struct TaoThemeDerivationTests {
    private func palette(_ theme: String, _ variant: String) throws -> TaoThemePalette {
        let theme = TaoThemeCatalog.bundled.theme(id: theme)
        return try #require((theme.light + theme.dark).first { $0.id == variant }).palette
    }

    private func rgb(_ value: UInt32?) -> TaoRGB { TaoRGB(rgba: value ?? 0) }

    @Test func contrastIsWCAG() throws {
        #expect(abs(TaoRGB.white.contrast(with: .black) - 21) < 0.001)
        #expect(abs(try #require(TaoRGB(hex: "#365A46")).contrast(with: .white) - 7.76) < 0.01)
        #expect(TaoRGB(hex: "#zzzzzz") == nil)
        #expect(TaoRGB(hex: "#1e1e2e")?.hex == "#1e1e2e")
        #expect(TaoRGB(hex: "#000000")?.mixed(with: .white, 0.5) == TaoRGB(red: 128, green: 128, blue: 128))
    }

    /// Reference numbers every client gives:
    /// a colour is kept where it reads and otherwise mixed toward `text` in 10 % steps.
    @Test func mixingMatchesTheWeb() throws {
        let latte = try palette("catppuccin", "latte")
        // Latte's yellow is 2.2:1 on its page: mixed toward text until it reaches 3.5:1.
        #expect(latte.yellow.readable(on: latte.bg, toward: latte.text, ratio: 3.5) == TaoRGB(hex: "#a4753b"))
        #expect(latte.primary.readable(on: latte.bg, toward: latte.text, ratio: 3) == latte.primary)
        let snow = try palette("nord", "snow-storm")
        #expect(snow.yellow.readable(on: snow.bg, toward: snow.text, ratio: 3.5) == TaoRGB(hex: "#7a705e"))
    }

    @Test func accentAndTextOnItMatchTheWeb() throws {
        let cases: [(String, String, String, String, String)] = [
            ("catppuccin", "latte", "#8839ef", "#ffffff", "#e1d7f4"),
            ("catppuccin", "mocha", "#cba6f7", "#000000", "#36314a"),
            ("github", "dark", "#2f81f7", "#000000", "#122136"),
            ("gruvbox", "light", "#af3a03", "#ffffff", "#f0d7ac"),
            ("kanagawa", "lotus", "#624c83", "#ffffff", "#ded6b4"),
        ]
        for (theme, variant, fill, on, soft) in cases {
            let values = TaoThemeDerivation.values(for: try palette(theme, variant), dark: false, increaseContrast: false)
            #expect(rgb(values[.accentFill]) == TaoRGB(hex: fill), "\(theme)/\(variant) accent")
            #expect(rgb(values[.onAccent]) == TaoRGB(hex: on), "\(theme)/\(variant) on accent")
            #expect(rgb(values[.softAccentFill]) == TaoRGB(hex: soft), "\(theme)/\(variant) soft accent")
        }
    }

    /// Every variant of every theme, normal and Increase Contrast: accent text ≥ 3:1 (7:1), secondary
    /// text ≥ 4.5:1 (7:1) on page and card, hues ≥ 3.5:1 (7:1), and the best foreground on the accent.
    @Test func everyVariantReads() {
        #expect(TaoThemeSelfCheck.failures(TaoThemeCatalog.bundled) == [])
    }

    @Test func increaseContrastRaisesTextAndAccents() throws {
        let latte = try palette("catppuccin", "latte")
        let normal = TaoThemeDerivation.values(for: latte, dark: false, increaseContrast: false)
        let high = TaoThemeDerivation.values(for: latte, dark: false, increaseContrast: true)
        #expect(rgb(high[.accentText]).contrast(with: latte.bg) >= 7)
        #expect(rgb(normal[.accentText]).contrast(with: latte.bg) < 7)
        #expect(rgb(high[.incomingText]).contrast(with: latte.card) >= 7)
        #expect(rgb(high[.incomingSecondary]).contrast(with: latte.card) >= 7)
        #expect(high[.outgoingSecondary].map { $0 & 0xFF } == 0xFF)
    }

    @Test func aThemeFillsTheDynamicColourFromBothVariants() throws {
        let theme = TaoThemeCatalog.bundled.theme(id: "catppuccin")
        let tokens = TaoThemeTokens.make(theme: theme, darkVariantID: "macchiato")
        #expect(!tokens.isHouse)
        let page = try #require(tokens.dynamic[.chatBackground])
        #expect(rgb(page.light) == TaoRGB(hex: "#eff1f5"))
        #expect(rgb(page.dark) == TaoRGB(hex: "#24273a"))
        #expect(rgb(try #require(tokens.dynamic[.incomingBubble]).dark) == TaoRGB(hex: "#1e2030"))
        #expect(tokens.optional(.pageBackground) != nil)
        #expect(Set(tokens.dynamic.keys) == Set(TaoThemeToken.allCases))
    }
}

@Suite(.serialized)
struct TaoThemeHouseTests {
    /// §2.1's table, value by value: the house theme is Sumi & Pine.
    @Test func theHouseThemeIsSection2Point1() {
        let expected: [TaoThemeToken: [UInt32]] = [
            .accentFill: [0x234B3AFF, 0x2C5E49FF, 0x18382BFF, 0x214A39FF],
            .accentText: [0x1F4F3CFF, 0x89C4A8FF, 0x143A2BFF, 0xA7DBC1FF],
            .outgoingBubble: [0x1E332AFF, 0x1F3A30FF, 0x15261FFF, 0x183027FF],
            .outgoingSecondary: [0xC4D4CCFF, 0xB5C9BFFF, 0xFFFFFFFF, 0xFFFFFFFF],
            .incomingBubble: [0xFFFFFFFF, 0x1B1E1CFF, 0xFFFFFFFF, 0x202422FF],
            .incomingStroke: [0x191B1A1A, 0xEEF0EC1C, 0x191B1A38, 0xEEF0EC3D],
            .incomingText: [0x191B1AFF, 0xEEF0ECFF, 0x0B0D0CFF, 0xFFFFFFFF],
            .incomingSecondary: [0x5D625EFF, 0x98A09AFF, 0x3F4440FF, 0xBAC2BCFF],
            .chatBackground: [0xF6F4EFFF, 0x111312FF, 0xFAF9F5FF, 0x0A0C0BFF],
            .glassEdge: [0x191B1A24, 0xEEF0EC29, 0x191B1A66, 0xEEF0EC73],
            .bannerBackground: [0x234B3A0F, 0x89C4A81C, 0x234B3A0F, 0x89C4A81C],
            .bannerStroke: [0x234B3A33, 0x89C4A842, 0x18382B99, 0xA7DBC199],
            .unreadBandFill: [0x234B3A12, 0x89C4A81F, 0x234B3A12, 0x89C4A81F],
            .unreadBandHairline: [0x234B3A38, 0x89C4A847, 0x143A2BFF, 0xA7DBC1FF],
            .highlightFlash: [0x234B3A29, 0x2C5E494D, 0x234B3A29, 0x2C5E494D],
            .kindBadgeFill: [0xECEAE4FF, 0x262A28FF, 0xECEAE4FF, 0x262A28FF],
            .kindBadgeText: [0x4B504CFF, 0xC6CEC8FF, 0x191B1AFF, 0xEEF0ECFF],
            .draftLabel: [0xC23B26FF, 0xF06A57FF, 0x9E2A19FF, 0xFF8875FF],
            .reactionChipFill: [0xFFFFFFFF, 0x242826FF, 0xFFFFFFFF, 0x242826FF],
            .reactionChipMineFill: [0x234B3A1F, 0x2C5E4957, 0x234B3A1F, 0x2C5E4957],
            .reactionChipMineStroke: [0x1F4F3CFF, 0x89C4A8FF, 0x143A2BFF, 0xA7DBC1FF],
            .codeBackgroundIncoming: [0x191B1A0E, 0xFFFFFF12, 0x191B1A0E, 0xFFFFFF12],
            .codeBackgroundOutgoing: [0xFFFFFF1C, 0xFFFFFF1F, 0xFFFFFF1C, 0xFFFFFF1F],
            .copyChipIncoming: [0xC23B26FF, 0xF27D68FF, 0x9E2A19FF, 0xFF9682FF],
            .copyChipOutgoing: [0xFFB5A3FF, 0xFFAD99FF, 0xFFD4C9FF, 0xFFD0C4FF],
        ]
        for (token, values) in expected {
            let dynamic = TaoThemeDerivation.house[token]
            #expect(dynamic.map { [$0.light, $0.dark, $0.contrastLight, $0.contrastDark] } == values, "\(token)")
        }
    }

    /// The tokens §2.1 gives as system colours stay those system colours, and no page surface is
    /// painted.
    @Test func theHouseThemeKeepsTheSystemColours() {
        let house = TaoThemeTokens.house
        #expect(house.isHouse)
        #expect(house[.onAccent] == .white)
        #expect(house[.online] == .green)
        #expect(house[.connecting] == .orange)
        #expect(house[.offline] == .red)
        #expect(house[.destructive] == .red)
        #expect(house[.success] == .green)
        #expect(house[.warning] == .orange)
        for token in [TaoThemeToken.pageBackground, .cardBackground, .surface, .border, .primaryText, .secondaryText] {
            #expect(house.optional(token) == nil)
        }
        #expect(TaoThemeTokens.make(theme: .house, darkVariantID: "x").isHouse)
    }

    /// Under XCTest the shared store never reads the owner's choice: `TaoUIColor` is the house theme,
    /// resolved in each appearance to the §2.1 values.
    @MainActor @Test func taoUIColorResolvesToTheHouseValues() throws {
        #expect(TaoThemeStore.shared.tokens.isHouse)
        func resolved(_ color: Color, _ name: NSAppearance.Name) throws -> String {
            var hex = ""
            try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
                let ns = NSColor(color).usingColorSpace(.sRGB)!
                hex = String(format: "%02X%02X%02X", Int((ns.redComponent * 255).rounded()),
                             Int((ns.greenComponent * 255).rounded()), Int((ns.blueComponent * 255).rounded()))
            }
            return hex
        }
        #expect(try resolved(TaoUIColor.accentFill, .aqua) == "234B3A")
        #expect(try resolved(TaoUIColor.accentFill, .darkAqua) == "2C5E49")
        #expect(try resolved(TaoUIColor.accentText, .darkAqua) == "89C4A8")
        #expect(try resolved(TaoUIColor.outgoingBubble, .aqua) == "1E332A")
        #expect(try resolved(TaoUIColor.outgoingBubble, .darkAqua) == "1F3A30")
        #expect(try resolved(TaoUIColor.chatBackground, .aqua) == "F6F4EF")
        #expect(try resolved(TaoUIColor.chatBackground, .darkAqua) == "111312")
        #expect(try resolved(TaoUIColor.incomingBubble, .darkAqua) == "1B1E1C")
        #expect(TaoUIColor.outgoingText == .white)
        #expect(TaoUIColor.pageBackground == nil)
        #expect(TaoUIColor.accent == Color.accentColor)
    }
}

/// A view that only reads a token, the way every bubble and page does.
private struct TaoThemeProbeView: View {
    var body: some View {
        Rectangle().fill(TaoUIColor.chatBackground)
    }
}

extension TaoThemeHouseTests {
    /// §2.10 "Selecting applies at once": a hosted view repaints with the new theme's colour when
    /// the shared store changes, with nothing but the token read in its body.
    @MainActor @Test func aHostedViewRepaintsWhenTheThemeChanges() async throws {
        let store = TaoThemeStore.shared
        defer { store.setTheme(TaoTheme.houseID) }
        let probe = TaoHostedThemeProbe()

        try await probe.expect("#f6f4ef")
        store.setTheme("catppuccin")
        try await probe.expect("#eff1f5")
        store.setTheme(TaoTheme.houseID)
        try await probe.expect("#f6f4ef")
    }
}

struct TaoAppearanceSettingsTests {
    private func freshDefaults() -> (UserDefaults, String) {
        let name = "taos.tests.appearance.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test func defaultsAreSystemAndTheHouseTheme() {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = TaoThemeStore(catalog: .bundled, defaults: defaults)
        #expect(store.settings == TaoAppearanceSettings(mode: .system, themeID: "taos", darkVariants: [:]))
        #expect(store.tokens.isHouse)
        #expect(store.theme.id == "taos")
    }

    @Test func theChoicePersistsOnTheDevice() {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = TaoThemeStore(catalog: .bundled, defaults: defaults)
        store.setMode(.dark)
        store.setTheme("catppuccin")
        store.setDarkVariant("frappe", for: "catppuccin")
        store.setDarkVariant("moon", for: "rose-pine")

        #expect(defaults.string(forKey: "taos.appearance.mode") == "dark")
        #expect(defaults.string(forKey: "taos.appearance.theme") == "catppuccin")

        let reopened = TaoThemeStore(catalog: .bundled, defaults: defaults)
        #expect(reopened.settings.mode == .dark)
        #expect(reopened.settings.themeID == "catppuccin")
        #expect(reopened.settings.darkVariants == ["catppuccin": "frappe", "rose-pine": "moon"])
        #expect(reopened.darkVariantID(for: reopened.catalog.theme(id: "catppuccin")) == "frappe")
        #expect(reopened.darkVariantID(for: reopened.catalog.theme(id: "tokyo-night")) == "night")
        #expect(reopened.tokens.themeID == "catppuccin")
        #expect(TaoRGB(rgba: reopened.tokens.dynamic[.chatBackground]?.dark ?? 0) == TaoRGB(hex: "#303446"))
    }

    @Test func nonsenseIsIgnored() {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("sepia", forKey: "taos.appearance.mode")
        defaults.set("no-such-theme", forKey: "taos.appearance.theme")
        let store = TaoThemeStore(catalog: .bundled, defaults: defaults)
        #expect(store.settings.mode == .system)
        #expect(store.theme.id == "taos")
        #expect(store.tokens.isHouse)

        store.setDarkVariant("no-such-variant", for: "catppuccin")
        #expect(store.settings.darkVariants.isEmpty)
        store.setTheme("no-such-theme")
        #expect(store.settings.themeID == "taos")
    }

    @Test func aStoreWithoutDefaultsWritesNothing() {
        let store = TaoThemeStore(catalog: .bundled, defaults: nil, initial: .init(mode: .light, themeID: "nord"))
        #expect(store.settings.mode == .light)
        #expect(store.tokens.themeID == "nord")
        store.setTheme("dracula")
        #expect(store.tokens.themeID == "dracula")
    }

    /// Views re-render on a theme change because the tokens are observed state; a dark variant of
    /// a theme that is not the active one changes nothing on screen.
    @Test func aThemeChangeIsObserved() {
        final class Counter: @unchecked Sendable { var value = 0 }
        let store = TaoThemeStore(catalog: .bundled, defaults: nil)
        let counter = Counter()
        var changes: Int { counter.value }
        func observe() {
            withObservationTracking { _ = store.tokens } onChange: { counter.value += 1 }
        }
        observe()
        store.setDarkVariant("macchiato", for: "catppuccin")
        #expect(changes == 0)
        store.setTheme("catppuccin")
        #expect(changes == 1)
        #expect(TaoRGB(rgba: store.tokens.dynamic[.chatBackground]?.dark ?? 0) == TaoRGB(hex: "#24273a"))
        observe()
        store.setDarkVariant("mocha", for: "catppuccin")
        #expect(changes == 2)
        observe()
        store.setMode(.dark)
        #expect(changes == 2)
    }

    @Test func theAppearanceStringsAreTranslated() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: sources.appendingPathComponent("TaoS/Localizable.xcstrings"))
        let catalog = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(catalog["strings"] as? [String: [String: Any]])
        for key in ["Appearance", "Mode", "Theme", "Light", "Dark", "System", "Kept on this device only.",
                    "%@, dark variant", "Dark variant",
                    // §2.10 "Custom colours".
                    "Custom colours", "Use custom colours", "Instead of a ready-made theme. Kept on this %@ only.",
                    "Based on", "Use another theme…", "Editing", "Light look", "Dark look", "How it will look",
                    "Colours", "Same accent in the other look", "Reset to %@",
                    "The rest — text on the accent, the soft accent, Increase Contrast and the signal colours (from the base theme) — follows the same rules as the themes.",
                    "Custom colours are on. Choosing a theme turns them off; your colours stay saved and come back with the switch.",
                    "On", "Off", "Start from a theme", "Your custom colours become the theme's colours, in both looks.",
                    "Changed from the base theme", "Contrast %@",
                    "Contrast %@, hard to read; the app uses a colour with contrast %@ instead",
                    "Background", "Cards & incoming", "Fills & input field", "Lines", "Text", "Secondary text", "Accent",
                    "Anna", "typing…", "Today", "Is Sunday dinner still on?", "Yes, at 7 pm. I'll bring a pie",
                    "Here's the address:", "Message…"] {
            let localizations = strings[key]?["localizations"] as? [String: Any] ?? [:]
            #expect(localizations["ru"] != nil && localizations["uk"] != nil, "\(key)")
        }
    }
}

// MARK: - Custom colours (§2.10 "Custom colours")

struct TaoCustomColoursTests {
    private func freshDefaults() -> (UserDefaults, String) {
        let name = "taos.tests.custom.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    private func hex(_ value: String) -> TaoRGB { TaoRGB(hex: value)! }
    private func rgb(_ value: UInt32?) -> TaoRGB { TaoRGB(rgba: value ?? 0) }

    private func variant(_ theme: String, _ id: String) -> TaoThemePalette {
        let theme = TaoThemeCatalog.bundled.theme(id: theme)
        return (theme.light + theme.dark).first { $0.id == id }!.palette
    }

    /// Turning it on the first time copies the current theme's light variant and chosen dark one.
    @Test func turningOnCopiesTheCurrentTheme() throws {
        let store = TaoThemeStore(catalog: .bundled, defaults: nil, initial: .init(themeID: "catppuccin", darkVariants: ["catppuccin": "frappe"]))
        #expect(!store.isCustomOn && store.settings.custom == nil)
        store.setCustomColoursOn(true)
        let custom = try #require(store.settings.custom)
        #expect(custom.isOn)
        #expect(custom.baseThemeID == "catppuccin" && custom.baseDarkVariantID == "frappe")
        #expect(custom.light == TaoCustomPalette(variant("catppuccin", "latte")))
        #expect(custom.dark == TaoCustomPalette(variant("catppuccin", "frappe")))
        #expect(store.tokens.themeID == TaoCustomColours.tokensID)
        #expect(!store.tokens.isHouse)
        #expect(store.customBaseName == "Catppuccin · Latte / Frappé")
        // Unchanged colours: exactly the theme's tokens.
        let theme = TaoThemeTokens.make(theme: store.theme, darkVariantID: "frappe")
        #expect(store.tokens.dynamic == theme.dynamic)
    }

    /// The house theme as the base: §2.1's surfaces, text and accent as a palette.
    @Test func theHouseThemeCanBeTheBase() throws {
        let store = TaoThemeStore(catalog: .bundled, defaults: nil)
        store.setCustomColoursOn(true)
        let custom = try #require(store.settings.custom)
        #expect(custom.baseThemeID == TaoTheme.houseID && custom.baseDarkVariantID == nil)
        #expect(custom.light.bg == hex("#f6f4ef") && custom.dark.bg == hex("#111312"))
        #expect(custom.light.primary == hex("#234b3a") && custom.dark.primary == hex("#2c5e49"))
        #expect(store.customBaseName == "TaoS")
        #expect(!store.tokens.isHouse)
        #expect(rgb(store.tokens.dynamic[.chatBackground]?.light) == hex("#f6f4ef"))
        #expect(rgb(store.tokens.dynamic[.incomingText]?.dark) == hex("#eef0ec"))
        #expect(TaoThemeSelfCheck.failures(TaoThemeCatalog(version: 1, defaultID: "taos", themes: [
            .house,
            TaoTheme(id: "h", name: "H",
                     light: [.init(id: "l", name: "L", palette: TaoTheme.housePalette(dark: false))],
                     dark: [.init(id: "d", name: "D", palette: TaoTheme.housePalette(dark: true))]),
        ])) == [])
    }

    /// While on, the custom palette overrides the theme; off brings the theme back and keeps the
    /// palette; on again restores it (not a new copy of whatever theme is current).
    @Test func offKeepsThePaletteAndOnRestoresIt() throws {
        let store = TaoThemeStore(catalog: .bundled, defaults: nil, initial: .init(themeID: "catppuccin"))
        store.setCustomColoursOn(true)
        store.setCustomColour(.primary, hex("#f5a97f"), dark: true)
        store.setCustomColour(.bg, hex("#101010"), dark: false)
        #expect(rgb(store.tokens.dynamic[.accentFill]?.dark) == hex("#f5a97f"))
        #expect(rgb(store.tokens.dynamic[.chatBackground]?.light) == hex("#101010"))

        store.setCustomColoursOn(false)
        #expect(!store.isCustomOn)
        #expect(store.tokens.themeID == "catppuccin")
        #expect(rgb(store.tokens.dynamic[.chatBackground]?.light) == hex("#eff1f5"))
        #expect(store.settings.custom?.dark.primary == hex("#f5a97f"))

        // A different theme in between is not copied: the saved colours come back.
        store.setTheme("nord")
        store.setCustomColoursOn(true)
        #expect(store.settings.custom?.baseThemeID == "catppuccin")
        #expect(rgb(store.tokens.dynamic[.accentFill]?.dark) == hex("#f5a97f"))
        #expect(rgb(store.tokens.dynamic[.chatBackground]?.light) == hex("#101010"))
        #expect(store.settings.themeID == "nord")
    }

    /// Choosing a theme — another one or the current one, by card or by dark-variant chip — turns
    /// custom colours off; the palette stays.
    @Test func choosingAThemeTurnsThemOff() throws {
        let store = TaoThemeStore(catalog: .bundled, defaults: nil, initial: .init(themeID: "catppuccin"))
        store.setCustomColoursOn(true)
        store.setCustomColour(.text, hex("#123456"), dark: false)
        store.setTheme("catppuccin")
        #expect(!store.isCustomOn)
        #expect(store.tokens.themeID == "catppuccin")
        #expect(store.settings.custom?.light.text == hex("#123456"))

        store.setCustomColoursOn(true)
        store.setTheme("dracula")
        #expect(!store.isCustomOn && store.theme.id == "dracula" && store.tokens.themeID == "dracula")

        // A dark-variant chip of the active theme while custom colours are on: the chip's own two
        // steps (remember the variant, choose the theme) end with the theme, custom off.
        store.setCustomColoursOn(true)
        store.setDarkVariant("macchiato", for: "dracula")
        #expect(store.isCustomOn && store.tokens.themeID == TaoCustomColours.tokensID)
        store.setDarkVariant("macchiato", for: "catppuccin")
        store.setTheme("catppuccin")
        #expect(!store.isCustomOn)
        #expect(rgb(store.tokens.dynamic[.chatBackground]?.dark) == hex("#24273a"))
    }

    /// "Use another theme…", "Reset to …" (the edited look only) and "Same accent in the other look".
    @Test func restartResetAndSameAccent() throws {
        let store = TaoThemeStore(catalog: .bundled, defaults: nil, initial: .init(themeID: "catppuccin"))
        store.setCustomColoursOn(true)
        store.setCustomColour(.primary, hex("#ff0000"), dark: true)
        store.setCustomColour(.bg, hex("#fafafa"), dark: false)

        store.copyCustomAccentToOtherLook(fromDark: true)
        #expect(store.settings.custom?.light.primary == hex("#ff0000"))

        store.resetCustomColours(dark: true)
        #expect(store.settings.custom?.dark == TaoCustomPalette(variant("catppuccin", "mocha")))
        #expect(store.settings.custom?.light.bg == hex("#fafafa"))
        #expect(store.settings.custom?.light.primary == hex("#ff0000"))

        store.restartCustomColours(from: "tokyo-night", darkVariantID: "moon")
        let custom = try #require(store.settings.custom)
        #expect(custom.isOn && custom.baseThemeID == "tokyo-night" && custom.baseDarkVariantID == "moon")
        #expect(custom.light == TaoCustomPalette(variant("tokyo-night", "day")))
        #expect(custom.dark == TaoCustomPalette(variant("tokyo-night", "moon")))
        #expect(store.customBaseName == "Tokyo Night · Day / Moon")
        // The app's theme itself is untouched.
        #expect(store.settings.themeID == "catppuccin")
        // Without a variant: the one chosen for that theme, else its first.
        store.restartCustomColours(from: "rose-pine", darkVariantID: nil)
        #expect(store.settings.custom?.baseDarkVariantID == "main")
    }

    /// The hues (red, green, yellow, …) are the base theme's, through the same derivation.
    @Test func theHuesComeFromTheBase() throws {
        let store = TaoThemeStore(catalog: .bundled, defaults: nil, initial: .init(themeID: "gruvbox"))
        store.setCustomColoursOn(true)
        store.setCustomColour(.bg, hex("#202020"), dark: true)
        let palette = try #require(store.customPalette(dark: true))
        #expect(palette.red == variant("gruvbox", "dark").red && palette.green == variant("gruvbox", "dark").green)
        let expected = TaoThemeDerivation.values(for: palette, dark: true, increaseContrast: false)
        #expect(store.tokens.dynamic[.destructive]?.dark == expected[.destructive])
        #expect(store.tokens.dynamic[.online]?.dark == expected[.online])
    }

    /// Kept in the defaults (`taos.appearance.custom`, JSON) on this device; a reopened store reads
    /// it back, a broken value is ignored, and a launch argument carries it too.
    @Test func thePalettePersists() throws {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = TaoThemeStore(catalog: .bundled, defaults: defaults, initial: nil)
        store.setTheme("nord")
        store.setCustomColoursOn(true)
        store.setCustomColour(.card, hex("#abcdef"), dark: false)
        let json = try #require(defaults.string(forKey: TaoAppearanceSettings.customKey))
        #expect(json.contains("\"base\":\"nord\""))
        #expect(json.contains("#abcdef"))

        let reopened = TaoThemeStore(catalog: .bundled, defaults: defaults)
        #expect(reopened.settings.custom == store.settings.custom)
        #expect(reopened.isCustomOn)
        #expect(reopened.tokens.dynamic == store.tokens.dynamic)

        store.setCustomColoursOn(false)
        let off = TaoThemeStore(catalog: .bundled, defaults: defaults)
        #expect(!off.isCustomOn && off.settings.custom?.light.card == hex("#abcdef"))
        #expect(off.tokens.themeID == "nord")

        defaults.set("{not json", forKey: TaoAppearanceSettings.customKey)
        #expect(TaoThemeStore(catalog: .bundled, defaults: defaults).settings.custom == nil)

        let fromArguments = TaoAppearanceSettings.load { $0 == TaoAppearanceSettings.customKey ? json : nil }
        #expect(fromArguments.custom == store.settings.custom.map { var c = $0; c.isOn = true; return c })
    }

    /// Live: the tokens are observed state, so a colour change re-renders what used them.
    @Test func aColourChangeIsObserved() {
        final class Counter: @unchecked Sendable { var value = 0 }
        let store = TaoThemeStore(catalog: .bundled, defaults: nil)
        let counter = Counter()
        func observe() { withObservationTracking { _ = store.tokens } onChange: { counter.value += 1 } }
        observe()
        store.setCustomColoursOn(true)
        #expect(counter.value == 1)
        observe()
        store.setCustomColour(.primary, hex("#00ff00"), dark: false)
        #expect(counter.value == 2)
    }

    // MARK: Derivation with a custom palette

    /// A custom palette that does not read: §2.10 raises text to 4.5:1 (toward the far end of the
    /// scale), secondary text to 4.5:1 and the accent text to 3:1 (toward that text); 7:1 each
    /// under Increase Contrast. The chosen colours themselves stay as surfaces and fills.
    @Test func unreadableColoursAreRaised() {
        var p = TaoThemePalette(
            bg: hex("#1e1e2e"), card: hex("#181825"), surface: hex("#313244"), border: hex("#45475a"),
            text: hex("#3a3a4a"), subtext: hex("#2a2a3a"), primary: hex("#30305a"),
            red: hex("#f38ba8"), green: hex("#a6e3a1"), yellow: hex("#f9e2af"), blue: hex("#89b4fa"),
            purple: hex("#cba6f7"), pink: hex("#f5c2e7"), cyan: hex("#94e2d5")
        )
        let normal = TaoThemeDerivation.values(for: p, dark: true, increaseContrast: false)
        let text = rgb(normal[.primaryText])
        #expect(text != p.text)
        #expect(text.contrast(with: p.bg) >= 4.5 && text.contrast(with: p.card) >= 4.5)
        #expect(p.text.contrast(with: p.bg) < 4.5)
        #expect(rgb(normal[.incomingSecondary]).contrast(with: p.bg) >= 4.5)
        #expect(rgb(normal[.accentText]).contrast(with: p.bg) >= 3)
        #expect(rgb(normal[.chatBackground]) == p.bg)
        let on = rgb(normal[.onAccent])
        let fill = rgb(normal[.accentFill])
        #expect(on.contrast(with: fill) >= 4.5)
        #expect(fill.contrast(with: p.bg) >= 3)

        let high = TaoThemeDerivation.values(for: p, dark: true, increaseContrast: true)
        #expect(rgb(high[.primaryText]).contrast(with: p.bg) >= 7)
        #expect(rgb(high[.incomingSecondary]).contrast(with: p.bg) >= 7)
        #expect(rgb(high[.accentText]).contrast(with: p.bg) >= 7)

        // A light page in the dark look: text is raised toward black, the end that can read there.
        p.bg = hex("#f0f0f0"); p.card = hex("#ffffff"); p.text = hex("#dddddd")
        let lightPage = TaoThemeDerivation.values(for: p, dark: true, increaseContrast: false)
        #expect(rgb(lightPage[.primaryText]).contrast(with: p.bg) >= 4.5)
        #expect(rgb(lightPage[.primaryText]).luminance < p.text.luminance)
    }

    /// The text rule changes nothing for the catalog: every variant's text already reads at 4.5:1.
    @Test func theTextRuleKeepsEveryCatalogText() {
        for theme in TaoThemeCatalog.bundled.themes {
            for (dark, variants) in [(false, theme.light), (true, theme.dark)] {
                for variant in variants {
                    let values = TaoThemeDerivation.values(for: variant.palette, dark: dark, increaseContrast: false)
                    #expect(rgb(values[.primaryText]) == variant.palette.text, "\(theme.id)/\(variant.id)")
                }
            }
        }
    }

    /// The editor's chips: the contrast with the page, and what the app draws instead below the
    /// §2.10 threshold (text 4.5, secondary 4.5, accent 3); none for the surfaces.
    @Test func theContrastChecks() throws {
        let mocha = variant("catppuccin", "mocha")
        let good = try #require(TaoCustomColourCheck.make(.text, palette: mocha, dark: true))
        #expect(!good.isAdjusted && good.threshold == 4.5)
        #expect(abs(good.ratio - mocha.text.contrast(with: mocha.bg)) < 0.0001)
        #expect(TaoCustomColourCheck.make(.bg, palette: mocha, dark: true) == nil)
        #expect(TaoCustomColourCheck.make(.border, palette: mocha, dark: true) == nil)

        var latte = variant("catppuccin", "latte")
        latte.subtext = hex("#acb0be")
        let sub = try #require(TaoCustomColourCheck.make(.subtext, palette: latte, dark: false))
        #expect(sub.isAdjusted && sub.ratio < 4.5 && sub.threshold == 4.5)
        #expect((sub.adjustedRatio ?? 0) >= 4.5)
        let values = TaoThemeDerivation.values(for: latte, dark: false, increaseContrast: false)
        #expect(sub.adjusted == rgb(values[.incomingSecondary]))

        latte.primary = hex("#c8c0f0")
        let accent = try #require(TaoCustomColourCheck.make(.primary, palette: latte, dark: false))
        #expect(accent.isAdjusted && accent.threshold == 3 && (accent.adjustedRatio ?? 0) >= 3)
        #expect(accent.adjusted == rgb(values[.accentText]) || accent.adjusted != latte.primary)

        // Cut, not rounded: 4.46 shows as 4.4 under a 4.5 threshold.
        #expect(TaoCustomColoursText.ratio(4.46).hasPrefix("4") && !TaoCustomColoursText.ratio(4.46).hasSuffix("5"))
    }

    /// The JSON form round-trips; a missing look or a bad colour is refused.
    @Test func theStoredForm() throws {
        let custom = TaoCustomColours(theme: TaoThemeCatalog.bundled.theme(id: "nord"), darkVariantID: nil)
        let json = try #require(custom.json)
        #expect(TaoCustomColours(json: json) == custom)
        #expect(TaoCustomColours(json: json.replacingOccurrences(of: "#", with: "x")) == nil)
        #expect(TaoCustomColours(json: #"{"on":true,"base":"nord"}"#) == nil)
    }
}

struct TaoCustomColoursFocusEditorTests {
    /// The focus editor's Day and Night follow custom colours while they are on, and the theme when
    /// they are off.
    @Test func theFocusEditorFollowsCustomColours() {
        let store = TaoThemeStore(catalog: .bundled, defaults: nil, initial: .init(themeID: "catppuccin"))
        store.setCustomColoursOn(true)
        store.setCustomColour(.bg, TaoRGB(hex: "#102030")!, dark: true)
        store.setCustomColour(.primary, TaoRGB(hex: "#f5a97f")!, dark: true)
        store.setCustomColour(.bg, TaoRGB(hex: "#fdf6e3")!, dark: false)

        let night = TaoFocusEditorPalette.make(store: store, dark: true, increaseContrast: false)
        #expect(night.background == TaoRGB(hex: "#102030"))
        #expect(night.caret == TaoRGB(hex: "#f5a97f"))
        #expect(night.text.contrast(with: night.background) >= 4.5)
        let day = TaoFocusEditorPalette.make(store: store, dark: false, increaseContrast: false)
        #expect(day.background == TaoRGB(hex: "#fdf6e3"))
        let high = TaoFocusEditorPalette.make(store: store, dark: true, increaseContrast: true)
        #expect(high.text.contrast(with: high.background) >= 7)

        store.setCustomColoursOn(false)
        let themed = TaoFocusEditorPalette.make(store: store, dark: true, increaseContrast: false)
        #expect(themed == TaoFocusEditorPalette.make(theme: store.theme, darkVariantID: nil, dark: true, increaseContrast: false))
        #expect(themed.background == TaoRGB(hex: "#1e1e2e"))

        // The house theme with custom colours off: its own §2.1 tokens (Sumi & Pine).
        let house = TaoThemeStore(catalog: .bundled, defaults: nil)
        #expect(TaoFocusEditorPalette.make(store: house, dark: false, increaseContrast: false).background == TaoRGB(hex: "#f6f4ef"))
    }
}

extension TaoThemeHouseTests {
    /// §2.10 "Custom colours" apply at once: a hosted view repaints when they are turned on or a
    /// colour changes, and the theme comes back when they are off.
    @MainActor @Test func aHostedViewRepaintsWithCustomColours() async throws {
        let store = TaoThemeStore.shared
        defer {
            store.setCustomColoursOn(false)
            store.setTheme(TaoTheme.houseID)
        }
        let probe = TaoHostedThemeProbe()

        store.setTheme("catppuccin")
        store.setCustomColoursOn(true)
        store.setCustomColour(.bg, TaoRGB(hex: "#d0e0f0")!, dark: false)
        try await probe.expect("#d0e0f0")
        store.setCustomColour(.bg, TaoRGB(hex: "#e0d0c0")!, dark: false)
        try await probe.expect("#e0d0c0")
        store.setCustomColoursOn(false)
        try await probe.expect("#eff1f5")
    }
}

/// `TaoThemeProbeView` in a window, beside the wanted colour painted the same way: the display's profile
/// moves both alike, by an amount that differs between Macs.
@MainActor private final class TaoHostedThemeProbe {
    @Observable final class Wanted { var color = Color.black }

    /// Only this view reads the wanted colour, so changing it does not repaint the probe.
    struct Reference: View {
        let wanted: Wanted
        var body: some View { Rectangle().fill(wanted.color) }
    }

    struct Pair: View {
        let wanted: Wanted
        var body: some View {
            HStack(spacing: 0) {
                TaoThemeProbeView()
                Reference(wanted: wanted)
            }
        }
    }

    private let wanted = Wanted()
    /// The colour before this one: light themes are close, so the reference has to have moved.
    private var last: (hex: String, painted: TaoRGB)?
    private let host: NSHostingView<Pair>
    private let window: NSWindow

    init() {
        host = NSHostingView(rootView: Pair(wanted: wanted))
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(x: 0, y: 0, width: 80, height: 40)
        window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
    }

    /// Waits for the view to be painted in `hex`; a busy Mac takes longer than one pass.
    func expect(_ hex: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let rgb = try #require(TaoRGB(hex: hex), sourceLocation: sourceLocation)
        wanted.color = Color(nsColor: NSColor(
            srgbRed: CGFloat(rgb.red) / 255, green: CGFloat(rgb.green) / 255, blue: CGFloat(rgb.blue) / 255, alpha: 1))
        // The reference must have reached its own colour too: two stale halves would also agree.
        func isPainted(_ pair: (seen: TaoRGB, wanted: TaoRGB)) -> Bool {
            Self.near(pair.seen, pair.wanted, by: 1) && Self.near(pair.wanted, rgb, by: 12)
                && (hex == last?.hex || pair.wanted != last?.painted)
        }
        var pair = try colours()
        for _ in 0..<200 where !isPainted(pair) {
            try await Task.sleep(nanoseconds: 50_000_000)
            pair = try colours()
        }
        #expect(isPainted(pair), "\(pair.seen), not \(pair.wanted) (\(hex))", sourceLocation: sourceLocation)
        last = (hex, pair.wanted)
    }

    private func colours() throws -> (seen: TaoRGB, wanted: TaoRGB) {
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        func colour(_ x: Int) throws -> TaoRGB {
            let color = try #require(rep.colorAt(x: x, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            return TaoRGB(
                red: Int((color.redComponent * 255).rounded()),
                green: Int((color.greenComponent * 255).rounded()),
                blue: Int((color.blueComponent * 255).rounded())
            )
        }
        return (try colour(rep.pixelsWide / 4), try colour(rep.pixelsWide * 3 / 4))
    }

    private static func near(_ a: TaoRGB, _ b: TaoRGB, by limit: Int) -> Bool {
        abs(a.red - b.red) <= limit && abs(a.green - b.green) <= limit && abs(a.blue - b.blue) <= limit
    }
}
