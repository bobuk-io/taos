//
//  TaoTheme.swift
//  TaoS + TaoSiOS
//
//  Colour themes and the Light / Dark / System mode (design-spec §2.10): the palettes of
//  `docs/themes.json`, the derivation that turns a palette into the §2.1 tokens, custom colours
//  (a palette of one's own over a base theme), the device-local settings and the store `TaoUIColor`
//  reads its tokens from.
//
//  `docs/themes.json` is the one source of the palettes. Both app targets bundle that very file as a
//  resource (a file reference to `../../docs/themes.json` in their Resources phases), so there is
//  nothing to regenerate: edit the JSON and
//  rebuild. A bundle without it (a bare fixture binary) gets the house theme alone.
//
//  Rules (the same as `TaoUI.swift`): compiled into both app targets, every pure helper is
//  `nonisolated` so `TaoSTests` can call it, UIKit and AppKit only inside `#if os(…)`.
//

import Foundation
import Observation
import SwiftUI

#if os(macOS)
import AppKit
#endif

#if os(iOS)
import UIKit
#endif

// MARK: - sRGB arithmetic (the same everywhere, so every client derives the same colours)

/// An opaque sRGB colour with 8-bit channels.
nonisolated struct TaoRGB: Equatable, Hashable, Sendable, CustomStringConvertible {
    var red: Int
    var green: Int
    var blue: Int

    init(red: Int, green: Int, blue: Int) {
        self.red = min(255, max(0, red))
        self.green = min(255, max(0, green))
        self.blue = min(255, max(0, blue))
    }

    /// `#rrggbb` or `rrggbb`.
    init?(hex: String) {
        var digits = hex.trimmingCharacters(in: .whitespaces)
        if digits.hasPrefix("#") { digits.removeFirst() }
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        self.init(red: Int((value >> 16) & 0xFF), green: Int((value >> 8) & 0xFF), blue: Int(value & 0xFF))
    }

    /// The opaque part of a `0xRRGGBBAA` token value.
    init(rgba: UInt32) {
        self.init(red: Int((rgba >> 24) & 0xFF), green: Int((rgba >> 16) & 0xFF), blue: Int((rgba >> 8) & 0xFF))
    }

    static let white = TaoRGB(red: 255, green: 255, blue: 255)
    static let black = TaoRGB(red: 0, green: 0, blue: 0)

    var hex: String { String(format: "#%02x%02x%02x", red, green, blue) }
    var description: String { hex }

    /// `0xRRGGBBAA`, the form `Color(taoLight:dark:…)` takes; `alpha` is 0…1.
    func rgba(alpha: Double = 1) -> UInt32 {
        let a = UInt32((min(1, max(0, alpha)) * 255).rounded())
        return UInt32(red) << 24 | UInt32(green) << 16 | UInt32(blue) << 8 | a
    }

    /// WCAG relative luminance.
    var luminance: Double {
        func channel(_ value: Int) -> Double {
            let s = Double(value) / 255
            return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue)
    }

    /// WCAG contrast ratio, 1…21.
    func contrast(with other: TaoRGB) -> Double {
        let (x, y) = (luminance, other.luminance)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// `self` moved toward `other` by `amount` (0 = self, 1 = other), each channel rounded.
    func mixed(with other: TaoRGB, _ amount: Double) -> TaoRGB {
        func lerp(_ a: Int, _ b: Int) -> Int { Int((Double(a) + Double(b - a) * amount).rounded()) }
        return TaoRGB(red: lerp(red, other.red), green: lerp(green, other.green), blue: lerp(blue, other.blue))
    }

    /// §2.10: the colour kept when it already reads at `ratio` against every one of `backgrounds`;
    /// otherwise mixed toward `toward` in steps of 10 % until it does (or is `toward` itself).
    func readable(on backgrounds: [TaoRGB], toward: TaoRGB, ratio: Double) -> TaoRGB {
        func reads(_ color: TaoRGB) -> Bool { backgrounds.allSatisfy { color.contrast(with: $0) >= ratio } }
        var out = self
        var step = 1
        while !reads(out) && step <= 10 {
            out = mixed(with: toward, Double(step) / 10)
            step += 1
        }
        return out
    }

    func readable(on background: TaoRGB, toward: TaoRGB, ratio: Double) -> TaoRGB {
        readable(on: [background], toward: toward, ratio: ratio)
    }

    /// §2.10: text and glyphs on a fill — whichever of `candidates` contrasts most with it (the
    /// first on a tie).
    func bestForeground(from candidates: [TaoRGB]) -> TaoRGB {
        candidates.dropFirst().reduce(candidates[0]) { best, color in
            color.contrast(with: self) > best.contrast(with: self) ? color : best
        }
    }
}

/// As `#rrggbb` (the custom colours' stored form, §2.10 "Custom colours").
nonisolated extension TaoRGB: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let rgb = TaoRGB(hex: value) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a #rrggbb colour: \(value)")
        }
        self = rgb
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }
}

// MARK: - themes.json

/// One variant's palette (§2.10): the page, the surfaces, the text, the accent and seven hues.
nonisolated struct TaoThemePalette: Equatable, Sendable, Decodable {
    var bg: TaoRGB
    var card: TaoRGB
    var surface: TaoRGB
    var border: TaoRGB
    var text: TaoRGB
    var subtext: TaoRGB
    var primary: TaoRGB
    var red: TaoRGB
    var green: TaoRGB
    var yellow: TaoRGB
    var blue: TaoRGB
    var purple: TaoRGB
    var pink: TaoRGB
    var cyan: TaoRGB
    /// The incoming bubble when it is not a card, and the unread badge when it is not the accent; a theme
    /// that names them keeps `text`, `subtext` and `primary` readable on `incoming`.
    var incoming: TaoRGB?
    var badge: TaoRGB?

    private enum CodingKeys: String, CodingKey {
        case bg, card, surface, border, text, subtext, primary, red, green, yellow, blue, purple, pink, cyan
        case incoming, badge
    }

    init(
        bg: TaoRGB, card: TaoRGB, surface: TaoRGB, border: TaoRGB, text: TaoRGB, subtext: TaoRGB,
        primary: TaoRGB, red: TaoRGB, green: TaoRGB, yellow: TaoRGB, blue: TaoRGB, purple: TaoRGB,
        pink: TaoRGB, cyan: TaoRGB, incoming: TaoRGB? = nil, badge: TaoRGB? = nil
    ) {
        self.bg = bg; self.card = card; self.surface = surface; self.border = border
        self.text = text; self.subtext = subtext; self.primary = primary; self.red = red
        self.green = green; self.yellow = yellow; self.blue = blue; self.purple = purple
        self.pink = pink; self.cyan = cyan; self.incoming = incoming; self.badge = badge
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func color(_ key: CodingKeys) throws -> TaoRGB {
            let value = try container.decode(String.self, forKey: key)
            guard let rgb = TaoRGB(hex: value) else {
                throw DecodingError.dataCorruptedError(
                    forKey: key, in: container, debugDescription: "Not a #rrggbb colour: \(value)"
                )
            }
            return rgb
        }
        self.init(
            bg: try color(.bg), card: try color(.card), surface: try color(.surface),
            border: try color(.border), text: try color(.text), subtext: try color(.subtext),
            primary: try color(.primary), red: try color(.red), green: try color(.green),
            yellow: try color(.yellow), blue: try color(.blue), purple: try color(.purple),
            pink: try color(.pink), cyan: try color(.cyan),
            incoming: container.contains(.incoming) ? try color(.incoming) : nil,
            badge: container.contains(.badge) ? try color(.badge) : nil
        )
    }
}

nonisolated struct TaoThemeVariant: Equatable, Sendable, Decodable, Identifiable {
    var id: String
    var name: String
    var palette: TaoThemePalette
}

nonisolated struct TaoTheme: Equatable, Sendable, Decodable, Identifiable {
    static let houseID = "taos"

    var id: String
    var name: String
    /// The house look of §2.1: it sets nothing, every token stays as it is.
    var house: Bool
    var light: [TaoThemeVariant]
    var dark: [TaoThemeVariant]

    private enum CodingKeys: String, CodingKey { case id, name, house, light, dark }

    init(id: String, name: String, house: Bool = false, light: [TaoThemeVariant], dark: [TaoThemeVariant]) {
        self.id = id
        self.name = name
        self.house = house
        self.light = light
        self.dark = dark
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        house = try container.decodeIfPresent(Bool.self, forKey: .house) ?? false
        light = try container.decodeIfPresent([TaoThemeVariant].self, forKey: .light) ?? []
        dark = try container.decodeIfPresent([TaoThemeVariant].self, forKey: .dark) ?? []
    }

    static let house = TaoTheme(id: houseID, name: "TaoS", house: true, light: [], dark: [])

    /// The light variant, or the dark one with `id` (the first when there is none such). Nil for
    /// the house theme, which has no palettes.
    func variant(dark isDark: Bool, darkVariantID: String?) -> TaoThemeVariant? {
        guard !house else { return nil }
        if isDark {
            return dark.first { $0.id == darkVariantID } ?? dark.first
        }
        return light.first
    }
}

nonisolated struct TaoThemeCatalog: Equatable, Sendable, Decodable {
    var version: Int
    var defaultID: String
    var themes: [TaoTheme]

    private enum CodingKeys: String, CodingKey {
        case version
        case defaultID = "default"
        case themes
    }

    enum LoadError: Error, Equatable {
        case duplicateID(String)
        case missingVariants(String)
        case noHouseTheme
    }

    /// Only the house theme: what a bundle without `themes.json` gets.
    static let houseOnly = TaoThemeCatalog(version: 1, defaultID: TaoTheme.houseID, themes: [.house])

    init(version: Int, defaultID: String, themes: [TaoTheme]) {
        self.version = version
        self.defaultID = defaultID
        self.themes = themes
    }

    /// Decodes and checks a `themes.json`: unique ids, a house theme, and a light and a dark variant
    /// for every other theme.
    static func decode(_ data: Data) throws -> TaoThemeCatalog {
        let catalog = try JSONDecoder().decode(TaoThemeCatalog.self, from: data)
        var seen = Set<String>()
        for theme in catalog.themes {
            guard seen.insert(theme.id).inserted else { throw LoadError.duplicateID(theme.id) }
            if !theme.house && (theme.light.isEmpty || theme.dark.isEmpty) {
                throw LoadError.missingVariants(theme.id)
            }
        }
        guard catalog.themes.contains(where: \.house) else { throw LoadError.noHouseTheme }
        return catalog
    }

    /// `themes.json` from the app bundle; the house theme alone when it is missing or broken.
    static func load(from bundle: Bundle) -> TaoThemeCatalog {
        guard let url = bundle.url(forResource: "themes", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? decode(data) else {
            return .houseOnly
        }
        return catalog
    }

    static let bundled: TaoThemeCatalog = load(from: .main)

    var defaultTheme: TaoTheme {
        themes.first { $0.id == defaultID } ?? themes.first { $0.house } ?? .house
    }

    /// The theme with `id`; the default one for an id this catalog does not know.
    func theme(id: String) -> TaoTheme {
        themes.first { $0.id == id } ?? defaultTheme
    }
}

// MARK: - Custom colours (§2.10 "Custom colours", Apple only for now)

nonisolated extension TaoTheme {
    /// The house look as a palette, for custom colours that start from it: the §2.1 page, bubble,
    /// badge fill, hairline, text, secondary text and accent fill, with Apple's system hues (the
    /// house red is its draft red, its warnings orange).
    static func housePalette(dark: Bool) -> TaoThemePalette {
        func rgb(_ hex: String) -> TaoRGB { TaoRGB(hex: hex) ?? .black }
        if dark {
            return TaoThemePalette(
                bg: rgb("#111312"), card: rgb("#1b1e1c"), surface: rgb("#262a28"), border: rgb("#313633"),
                text: rgb("#eef0ec"), subtext: rgb("#98a09a"), primary: rgb("#2c5e49"),
                red: rgb("#f06a57"), green: rgb("#39c96e"), yellow: rgb("#f2a73b"), blue: rgb("#0a84ff"),
                purple: rgb("#bf5af2"), pink: rgb("#ff375f"), cyan: rgb("#64d2ff")
            )
        }
        return TaoThemePalette(
            bg: rgb("#f6f4ef"), card: rgb("#ffffff"), surface: rgb("#eceae4"), border: rgb("#d9d8d2"),
            text: rgb("#191b1a"), subtext: rgb("#5d625e"), primary: rgb("#234b3a"),
            red: rgb("#c23b26"), green: rgb("#248a4d"), yellow: rgb("#c77714"), blue: rgb("#007aff"),
            purple: rgb("#af52de"), pink: rgb("#ff2d55"), cyan: rgb("#32ade6")
        )
    }

    /// The light variant's palette and the dark one's with `darkVariantID` (the first when there is
    /// none such); the house theme's are `housePalette`.
    func palettes(darkVariantID: String?) -> (light: TaoThemePalette, dark: TaoThemePalette) {
        guard let light = variant(dark: false, darkVariantID: nil),
              let dark = variant(dark: true, darkVariantID: darkVariantID) else {
            return (Self.housePalette(dark: false), Self.housePalette(dark: true))
        }
        return (light.palette, dark.palette)
    }
}

/// The seven main colours a person can set (§2.10 "Custom colours"). The hues stay the base theme's.
nonisolated enum TaoCustomColourRole: String, CaseIterable, Identifiable, Sendable {
    case bg, card, surface, border, text, subtext, primary

    var id: String { rawValue }

    var keyPath: WritableKeyPath<TaoCustomPalette, TaoRGB> {
        switch self {
        case .bg: \.bg
        case .card: \.card
        case .surface: \.surface
        case .border: \.border
        case .text: \.text
        case .subtext: \.subtext
        case .primary: \.primary
        }
    }

    /// The token the app draws this colour as where it must read on the page — text, secondary text,
    /// accent text (§2.10's thresholds) — and that threshold; nil for the surfaces.
    var readability: (token: TaoThemeToken, ratio: Double)? {
        switch self {
        case .text: (.primaryText, 4.5)
        case .subtext: (.incomingSecondary, 4.5)
        case .primary: (.accentText, 3)
        default: nil
        }
    }
}

/// One look (light or dark) of the custom colours: the seven main colours of a palette.
nonisolated struct TaoCustomPalette: Equatable, Hashable, Sendable, Codable {
    var bg: TaoRGB
    var card: TaoRGB
    var surface: TaoRGB
    var border: TaoRGB
    var text: TaoRGB
    var subtext: TaoRGB
    var primary: TaoRGB

    init(bg: TaoRGB, card: TaoRGB, surface: TaoRGB, border: TaoRGB, text: TaoRGB, subtext: TaoRGB, primary: TaoRGB) {
        self.bg = bg; self.card = card; self.surface = surface; self.border = border
        self.text = text; self.subtext = subtext; self.primary = primary
    }

    /// A theme palette's seven main colours.
    init(_ palette: TaoThemePalette) {
        self.init(
            bg: palette.bg, card: palette.card, surface: palette.surface, border: palette.border,
            text: palette.text, subtext: palette.subtext, primary: palette.primary
        )
    }

    subscript(role: TaoCustomColourRole) -> TaoRGB {
        get { self[keyPath: role.keyPath] }
        set { self[keyPath: role.keyPath] = newValue }
    }

    /// `base` with these seven colours: its hues stay, its own bubble and badge colours do not.
    func applied(to base: TaoThemePalette) -> TaoThemePalette {
        var out = base
        out.bg = bg; out.card = card; out.surface = surface; out.border = border
        out.text = text; out.subtext = subtext; out.primary = primary
        out.incoming = nil; out.badge = nil
        return out
    }
}

/// The one custom palette of this device (§2.10 "Custom colours"): on or off, the theme (and dark
/// variant) it started from — whose hues it keeps — and its light and dark looks. Off keeps it, so
/// the switch brings the same colours back.
nonisolated struct TaoCustomColours: Equatable, Sendable, Codable {
    /// `TaoThemeTokens.themeID` while custom colours are on.
    static let tokensID = "custom"

    var isOn: Bool
    var baseThemeID: String
    var baseDarkVariantID: String?
    var light: TaoCustomPalette
    var dark: TaoCustomPalette

    private enum CodingKeys: String, CodingKey {
        case isOn = "on"
        case baseThemeID = "base"
        case baseDarkVariantID = "baseDark"
        case light, dark
    }

    /// Starts from `theme` with its dark variant `darkVariantID`: both looks copied as they are.
    init(isOn: Bool = true, theme: TaoTheme, darkVariantID: String?) {
        let palettes = theme.palettes(darkVariantID: darkVariantID)
        self.isOn = isOn
        self.baseThemeID = theme.id
        self.baseDarkVariantID = theme.variant(dark: true, darkVariantID: darkVariantID)?.id
        self.light = TaoCustomPalette(palettes.light)
        self.dark = TaoCustomPalette(palettes.dark)
    }

    func palette(dark isDark: Bool) -> TaoCustomPalette { isDark ? dark : light }

    mutating func setPalette(_ palette: TaoCustomPalette, dark isDark: Bool) {
        if isDark { dark = palette } else { light = palette }
    }

    /// The stored form: compact JSON (`{"on":true,"base":"catppuccin","baseDark":"mocha","light":{…},"dark":{…}}`).
    var json: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    init?(json: String) {
        guard let value = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)) else { return nil }
        self = value
    }
}

/// What the custom colours' editor shows next to text, secondary text and the accent: the colour's
/// contrast with the page, and — when §2.10's derivation does not keep it — what the app draws
/// instead and that colour's contrast.
nonisolated struct TaoCustomColourCheck: Equatable, Sendable {
    var ratio: Double
    var threshold: Double
    /// Nil when the colour is drawn as chosen.
    var adjusted: TaoRGB?
    var adjustedRatio: Double?

    var isAdjusted: Bool { adjusted != nil }

    /// `role` in the look `dark` of `palette` (the custom colours applied to the base), as the
    /// derivation draws it without Increase Contrast. Nil for the surfaces.
    static func make(_ role: TaoCustomColourRole, palette: TaoThemePalette, dark: Bool) -> TaoCustomColourCheck? {
        guard let readability = role.readability else { return nil }
        let chosen = TaoCustomPalette(palette)[role]
        let values = TaoThemeDerivation.values(for: palette, dark: dark, increaseContrast: false)
        let drawn = TaoRGB(rgba: values[readability.token] ?? 0)
        let ratio = chosen.contrast(with: palette.bg)
        guard drawn != chosen else {
            return TaoCustomColourCheck(ratio: ratio, threshold: readability.ratio, adjusted: nil, adjustedRatio: nil)
        }
        return TaoCustomColourCheck(
            ratio: ratio, threshold: readability.ratio, adjusted: drawn, adjustedRatio: drawn.contrast(with: palette.bg)
        )
    }
}

// MARK: - Mode and settings (device-local, never synced)

nonisolated enum TaoAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case light
    case dark
    case system

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .light: return .light
        case .dark: return .dark
        case .system: return nil
        }
    }

    var title: String {
        switch self {
        case .light: return String(localized: "Light", comment: "Appearance mode")
        case .dark: return String(localized: "Dark", comment: "Appearance mode")
        case .system: return String(localized: "System", comment: "Appearance mode: follow the system")
        }
    }
}

/// What Settings › Appearance stores, in `UserDefaults` on this device only (§2.10).
nonisolated struct TaoAppearanceSettings: Equatable, Sendable {
    static let modeKey = "taos.appearance.mode"
    static let themeKey = "taos.appearance.theme"
    static let darkVariantsKey = "taos.appearance.darkVariants"
    /// §2.10 "Custom colours": `TaoCustomColours.json`.
    static let customKey = "taos.appearance.custom"

    var mode: TaoAppearanceMode = .system
    var themeID: String = TaoTheme.houseID
    /// The dark variant chosen per theme id; a theme missing here uses its first.
    var darkVariants: [String: String] = [:]
    /// The custom palette, kept while it is off; nil until it is first turned on.
    var custom: TaoCustomColours?

    static func load(from defaults: UserDefaults) -> TaoAppearanceSettings {
        load { defaults.object(forKey: $0) }
    }

    /// From any key-value source (the defaults, or the launch arguments alone).
    static func load(_ value: (String) -> Any?) -> TaoAppearanceSettings {
        var settings = TaoAppearanceSettings()
        if let raw = value(modeKey) as? String, let mode = TaoAppearanceMode(rawValue: raw) {
            settings.mode = mode
        }
        if let theme = value(themeKey) as? String, !theme.isEmpty {
            settings.themeID = theme
        }
        if let variants = value(darkVariantsKey) as? [String: String] {
            settings.darkVariants = variants
        }
        if let json = value(customKey) as? String {
            settings.custom = TaoCustomColours(json: json)
        } else if let data = value(customKey) as? Data {
            settings.custom = TaoCustomColours(json: String(decoding: data, as: UTF8.self))
        }
        return settings
    }

    func save(to defaults: UserDefaults) {
        defaults.set(mode.rawValue, forKey: Self.modeKey)
        defaults.set(themeID, forKey: Self.themeKey)
        defaults.set(darkVariants, forKey: Self.darkVariantsKey)
        if let json = custom?.json {
            defaults.set(json, forKey: Self.customKey)
        } else {
            defaults.removeObject(forKey: Self.customKey)
        }
    }
}

// MARK: - Tokens

/// The colour tokens a theme sets (§2.1 plus the few §2.10 adds). `mediaOverlay`, `qrCard` and
/// `mediaViewerBackground` are not here: they are the same in every theme.
nonisolated enum TaoThemeToken: String, CaseIterable, Sendable {
    case accentFill, accentText, onAccent, outgoingBubble, outgoingSecondary
    case incomingBubble, incomingStroke, incomingText, incomingSecondary
    /// The incoming message bubble alone (`incomingBubble` is also the composer, toasts and buttons), and the
    /// unread badge.
    case messageFill, badgeFill, onBadge
    case chatBackground, glassEdge, bannerBackground, bannerStroke
    case unreadBandFill, unreadBandHairline, highlightFlash
    case kindBadgeFill, kindBadgeText, draftLabel
    case reactionChipFill, reactionChipMineFill, reactionChipMineStroke
    case codeBackgroundIncoming, codeBackgroundOutgoing, copyChipIncoming, copyChipOutgoing
    case softAccentFill
    case online, connecting, offline
    case destructive, onDestructive, success, warning
    // Surfaces only a non-house theme sets; the house theme keeps the system colours there.
    case pageBackground, cardBackground, surface, border, primaryText, secondaryText
}

/// The four values of one dynamic colour, `0xRRGGBBAA` each.
nonisolated struct TaoUIDynamicColor: Equatable, Hashable, Sendable {
    var light: UInt32
    var dark: UInt32
    var contrastLight: UInt32
    var contrastDark: UInt32

    init(light: UInt32, dark: UInt32, contrastLight: UInt32? = nil, contrastDark: UInt32? = nil) {
        self.light = light
        self.dark = dark
        self.contrastLight = contrastLight ?? light
        self.contrastDark = contrastDark ?? dark
    }

    var color: Color {
        Color(taoLight: light, dark: dark, contrastLight: contrastLight, contrastDark: contrastDark)
    }
}

/// §2.10's derivation for one appearance of one variant.
nonisolated enum TaoThemeDerivation {
    /// Every themed token's `0xRRGGBBAA` for `palette` in one appearance.
    static func values(
        for p: TaoThemePalette, dark: Bool, increaseContrast: Bool
    ) -> [TaoThemeToken: UInt32] {
        let accentRatio = increaseContrast ? 7.0 : 3.0
        let secondaryRatio = increaseContrast ? 7.0 : 4.5
        let hueRatio = increaseContrast ? 7.0 : 3.5
        // The far end of the scale from the page: white on a dark page, black on a light one (for
        // every catalog palette the same as the look's own end; custom colours can put a light
        // page into the dark look).
        let extreme = p.bg.bestForeground(from: [dark ? .white : .black, dark ? .black : .white])

        // `text` itself must read on page and card: raised to 4.5:1 toward the far end of the scale
        // (the only way left) when it does not. Every catalog palette already reads, so this is
        // `p.text` for all of them; it matters for custom colours (§2.10).
        let baseText = p.text.readable(on: [p.bg, p.card], toward: extreme, ratio: 4.5)
        // The fill keeps the web's ≥ 3:1 accent (the same colour as its links, so every client
        // matches); text on it is the best of bg / text / white / black.
        let accentFill = p.primary.readable(on: p.bg, toward: baseText, ratio: 3)
        let onAccent = accentFill.bestForeground(from: [p.bg, baseText, .white, .black])
        // Under Increase Contrast text is raised further, to 7:1, and everything else mixes toward
        // that raised text.
        let text = increaseContrast ? baseText.readable(on: [p.bg, p.card], toward: extreme, ratio: 7) : baseText
        let accentText = p.primary.readable(on: p.bg, toward: text, ratio: accentRatio)
        let secondary = p.subtext.readable(on: [p.bg, p.card], toward: text, ratio: secondaryRatio)
        func hue(_ color: TaoRGB, on backgrounds: [TaoRGB] = [p.bg, p.card]) -> TaoRGB {
            color.readable(on: backgrounds, toward: text, ratio: hueRatio)
        }
        let red = hue(p.red)
        let badge = p.badge ?? accentFill

        return [
            .accentFill: accentFill.rgba(),
            .accentText: accentText.rgba(),
            .onAccent: onAccent.rgba(),
            .outgoingBubble: accentFill.rgba(),
            .outgoingSecondary: onAccent.rgba(alpha: increaseContrast ? 1 : (dark ? 0.92 : 0.85)),
            .incomingBubble: p.card.rgba(),
            .messageFill: (p.incoming ?? p.card).rgba(),
            .badgeFill: badge.rgba(),
            .onBadge: badge.bestForeground(from: [p.bg, baseText, .white, .black]).rgba(),
            .incomingStroke: increaseContrast ? baseText.rgba(alpha: 0.35) : p.border.rgba(),
            .incomingText: text.rgba(),
            .incomingSecondary: secondary.rgba(),
            .chatBackground: p.bg.rgba(),
            .glassEdge: increaseContrast ? baseText.rgba(alpha: 0.45) : p.border.rgba(),
            .bannerBackground: accentText.rgba(alpha: 0.12),
            .bannerStroke: accentText.rgba(alpha: increaseContrast ? 0.6 : 0.3),
            .unreadBandFill: accentText.rgba(alpha: dark ? 0.12 : 0.08),
            .unreadBandHairline: accentText.rgba(alpha: increaseContrast ? 1 : 0.45),
            .highlightFlash: accentFill.rgba(alpha: dark ? 0.28 : 0.2),
            .kindBadgeFill: p.surface.rgba(),
            .kindBadgeText: p.subtext.readable(on: p.surface, toward: text, ratio: secondaryRatio).rgba(),
            .draftLabel: red.rgba(),
            .reactionChipFill: p.surface.rgba(),
            .reactionChipMineFill: accentFill.rgba(alpha: dark ? 0.3 : 0.16),
            .reactionChipMineStroke: accentText.rgba(),
            .codeBackgroundIncoming: baseText.rgba(alpha: 0.08),
            .codeBackgroundOutgoing: onAccent.rgba(alpha: 0.16),
            .copyChipIncoming: hue(p.red, on: [p.incoming ?? p.card]).rgba(),
            .copyChipOutgoing: p.red.readable(on: accentFill, toward: onAccent, ratio: hueRatio).rgba(),
            .softAccentFill: p.bg.mixed(with: p.primary, 0.14).rgba(),
            .online: hue(p.green).rgba(),
            .connecting: hue(p.yellow).rgba(),
            .offline: red.rgba(),
            .destructive: red.rgba(),
            .onDestructive: red.bestForeground(from: [p.bg, baseText, .white, .black]).rgba(),
            .success: hue(p.green).rgba(),
            .warning: hue(p.yellow).rgba(),
            .pageBackground: p.bg.rgba(),
            .cardBackground: p.card.rgba(),
            .surface: p.surface.rgba(),
            .border: p.border.rgba(),
            .primaryText: text.rgba(),
            .secondaryText: secondary.rgba(),
        ]
    }

    /// Every themed token of a light and a dark variant, normal and Increase Contrast.
    static func dynamicColors(light: TaoThemePalette, dark: TaoThemePalette) -> [TaoThemeToken: TaoUIDynamicColor] {
        let l = values(for: light, dark: false, increaseContrast: false)
        let d = values(for: dark, dark: true, increaseContrast: false)
        let lc = values(for: light, dark: false, increaseContrast: true)
        let dc = values(for: dark, dark: true, increaseContrast: true)
        var out: [TaoThemeToken: TaoUIDynamicColor] = [:]
        for token in TaoThemeToken.allCases {
            out[token] = TaoUIDynamicColor(
                light: l[token] ?? 0, dark: d[token] ?? 0, contrastLight: lc[token], contrastDark: dc[token]
            )
        }
        return out
    }

    /// The house theme (Sumi & Pine): warm washi paper and pure obsidian night, sumi carbon ink,
    /// deep pine interactive accents separated from calmer sumi-pine outgoing bubbles, and a single
    /// hanko vermilion accent for drafts and copy chips. Tokens that stay system colours (white on
    /// accent, semantic status dots, system surfaces) live in `TaoThemeTokens.house`.
    static let house: [TaoThemeToken: TaoUIDynamicColor] = [
        .accentFill: .init(light: 0x234B3AFF, dark: 0x2C5E49FF, contrastLight: 0x18382BFF, contrastDark: 0x214A39FF),
        .accentText: .init(light: 0x1F4F3CFF, dark: 0x89C4A8FF, contrastLight: 0x143A2BFF, contrastDark: 0xA7DBC1FF),
        .outgoingBubble: .init(light: 0x1E332AFF, dark: 0x1F3A30FF, contrastLight: 0x15261FFF, contrastDark: 0x183027FF),
        .outgoingSecondary: .init(light: 0xC4D4CCFF, dark: 0xB5C9BFFF, contrastLight: 0xFFFFFFFF, contrastDark: 0xFFFFFFFF),
        .incomingBubble: .init(light: 0xFFFFFFFF, dark: 0x1B1E1CFF, contrastLight: 0xFFFFFFFF, contrastDark: 0x202422FF),
        .messageFill: .init(light: 0xFFFFFFFF, dark: 0x1B1E1CFF, contrastLight: 0xFFFFFFFF, contrastDark: 0x202422FF),
        .badgeFill: .init(light: 0x234B3AFF, dark: 0x2C5E49FF, contrastLight: 0x18382BFF, contrastDark: 0x214A39FF),
        .incomingStroke: .init(light: 0x191B1A1A, dark: 0xEEF0EC1C, contrastLight: 0x191B1A38, contrastDark: 0xEEF0EC3D),
        .incomingText: .init(light: 0x191B1AFF, dark: 0xEEF0ECFF, contrastLight: 0x0B0D0CFF, contrastDark: 0xFFFFFFFF),
        .incomingSecondary: .init(light: 0x5D625EFF, dark: 0x98A09AFF, contrastLight: 0x3F4440FF, contrastDark: 0xBAC2BCFF),
        .chatBackground: .init(light: 0xF6F4EFFF, dark: 0x111312FF, contrastLight: 0xFAF9F5FF, contrastDark: 0x0A0C0BFF),
        .glassEdge: .init(light: 0x191B1A24, dark: 0xEEF0EC29, contrastLight: 0x191B1A66, contrastDark: 0xEEF0EC73),
        .bannerBackground: .init(light: 0x234B3A0F, dark: 0x89C4A81C),
        .bannerStroke: .init(light: 0x234B3A33, dark: 0x89C4A842, contrastLight: 0x18382B99, contrastDark: 0xA7DBC199),
        .unreadBandFill: .init(light: 0x234B3A12, dark: 0x89C4A81F),
        .unreadBandHairline: .init(light: 0x234B3A38, dark: 0x89C4A847, contrastLight: 0x143A2BFF, contrastDark: 0xA7DBC1FF),
        .highlightFlash: .init(light: 0x234B3A29, dark: 0x2C5E494D),
        .kindBadgeFill: .init(light: 0xECEAE4FF, dark: 0x262A28FF),
        .kindBadgeText: .init(light: 0x4B504CFF, dark: 0xC6CEC8FF, contrastLight: 0x191B1AFF, contrastDark: 0xEEF0ECFF),
        .draftLabel: .init(light: 0xC23B26FF, dark: 0xF06A57FF, contrastLight: 0x9E2A19FF, contrastDark: 0xFF8875FF),
        .reactionChipFill: .init(light: 0xFFFFFFFF, dark: 0x242826FF),
        .reactionChipMineFill: .init(light: 0x234B3A1F, dark: 0x2C5E4957),
        .reactionChipMineStroke: .init(light: 0x1F4F3CFF, dark: 0x89C4A8FF, contrastLight: 0x143A2BFF, contrastDark: 0xA7DBC1FF),
        .codeBackgroundIncoming: .init(light: 0x191B1A0E, dark: 0xFFFFFF12),
        .codeBackgroundOutgoing: .init(light: 0xFFFFFF1C, dark: 0xFFFFFF1F),
        .copyChipIncoming: .init(light: 0xC23B26FF, dark: 0xF27D68FF, contrastLight: 0x9E2A19FF, contrastDark: 0xFF9682FF),
        .copyChipOutgoing: .init(light: 0xFFB5A3FF, dark: 0xFFAD99FF, contrastLight: 0xFFD4C9FF, contrastDark: 0xFFD0C4FF),
        .softAccentFill: .init(light: 0x234B3A1C, dark: 0x89C4A829, contrastLight: 0x234B3A2E, contrastDark: 0x89C4A83D),
    ]
}

/// The resolved colours of the active theme, which `TaoUIColor` hands out.
nonisolated struct TaoThemeTokens: @unchecked Sendable {
    let themeID: String
    let isHouse: Bool
    /// The four values behind every token that is not a system colour (tests and previews read it).
    let dynamic: [TaoThemeToken: TaoUIDynamicColor]
    private let colors: [TaoThemeToken: Color]

    subscript(token: TaoThemeToken) -> Color {
        colors[token] ?? .clear
    }

    /// A surface only a non-house theme sets (`pageBackground`, `cardBackground`, …): nil keeps the
    /// system colour there.
    func optional(_ token: TaoThemeToken) -> Color? {
        isHouse ? nil : colors[token]
    }

    private init(themeID: String, isHouse: Bool, dynamic: [TaoThemeToken: TaoUIDynamicColor], overrides: [TaoThemeToken: Color]) {
        self.themeID = themeID
        self.isHouse = isHouse
        self.dynamic = dynamic
        var colors = dynamic.mapValues(\.color)
        colors.merge(overrides) { _, new in new }
        self.colors = colors
    }

    /// §2.1 exactly, with its system colours where §2.1 names them.
    static let house = TaoThemeTokens(
        themeID: TaoTheme.houseID,
        isHouse: true,
        dynamic: TaoThemeDerivation.house,
        overrides: [
            .onAccent: .white,
            .onBadge: .white,
            .online: .green,
            .connecting: .orange,
            .offline: .red,
            .destructive: .red,
            .onDestructive: .white,
            .success: .green,
            .warning: .orange,
        ]
    )

    /// `theme` with its light variant and the dark one with `darkVariantID`.
    static func make(theme: TaoTheme, darkVariantID: String?) -> TaoThemeTokens {
        guard !theme.house,
              let light = theme.variant(dark: false, darkVariantID: nil),
              let dark = theme.variant(dark: true, darkVariantID: darkVariantID) else {
            return .house
        }
        return make(themeID: theme.id, light: light.palette, dark: dark.palette)
    }

    /// Any light and dark palette (a theme's variants, or custom colours) through §2.10's derivation.
    static func make(themeID: String, light: TaoThemePalette, dark: TaoThemePalette) -> TaoThemeTokens {
        TaoThemeTokens(
            themeID: themeID,
            isHouse: false,
            dynamic: TaoThemeDerivation.dynamicColors(light: light, dark: dark),
            overrides: [:]
        )
    }
}

// MARK: - The store

/// The active appearance: what Settings › Appearance chose, and the tokens it resolves to.
/// `TaoUIColor` reads `tokens` from view bodies, so SwiftUI's observation tracking re-renders every
/// view that used a token when the theme changes — live, without a restart.
@Observable
nonisolated final class TaoThemeStore: @unchecked Sendable {
    static let shared = TaoThemeStore.makeShared()

    let catalog: TaoThemeCatalog
    private(set) var settings: TaoAppearanceSettings
    private(set) var tokens: TaoThemeTokens
    /// Nil keeps the settings in memory only (tests, hermetic launches).
    @ObservationIgnored private let defaults: UserDefaults?

    init(catalog: TaoThemeCatalog, defaults: UserDefaults?, initial: TaoAppearanceSettings? = nil) {
        self.catalog = catalog
        self.defaults = defaults
        let settings = initial ?? defaults.map(TaoAppearanceSettings.load(from:)) ?? TaoAppearanceSettings()
        self.settings = settings
        self.tokens = Self.tokens(catalog: catalog, settings: settings)
    }

    private static func tokens(catalog: TaoThemeCatalog, settings: TaoAppearanceSettings) -> TaoThemeTokens {
        if let custom = settings.custom, custom.isOn {
            let palettes = customPalettes(custom, catalog: catalog)
            return TaoThemeTokens.make(themeID: TaoCustomColours.tokensID, light: palettes.light, dark: palettes.dark)
        }
        let theme = catalog.theme(id: settings.themeID)
        return TaoThemeTokens.make(theme: theme, darkVariantID: settings.darkVariants[theme.id])
    }

    /// The custom colours applied to their base theme's palettes (whose hues they keep).
    private static func customPalettes(
        _ custom: TaoCustomColours, catalog: TaoThemeCatalog
    ) -> (light: TaoThemePalette, dark: TaoThemePalette) {
        let base = catalog.theme(id: custom.baseThemeID).palettes(darkVariantID: custom.baseDarkVariantID)
        return (custom.light.applied(to: base.light), custom.dark.applied(to: base.dark))
    }

    /// The shared store persists to the standard defaults, except under XCTest (the test host
    /// shares the installed app's container) and in a DEBUG demo launch (no persistence, plan
    /// Appendix A): those keep the choice in memory and start from the launch arguments alone
    /// (`-taos.appearance.theme catppuccin`, for screenshots), never from the stored choice.
    private static func makeShared() -> TaoThemeStore {
        let environment = ProcessInfo.processInfo.environment
        let flags = UserDefaults.standard
        var hermetic = environment["XCTestConfigurationFilePath"] != nil || environment["TAOS_HERMETIC"] == "1"
            || flags.bool(forKey: "TaoSTestHost") || flags.bool(forKey: "TaoSHermetic")
        #if DEBUG
        if flags.bool(forKey: "TaoSDemoMode") || flags.bool(forKey: "TaoSSelfTest") {
            hermetic = true
        }
        #endif
        guard hermetic else { return TaoThemeStore(catalog: .bundled, defaults: .standard) }
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        return TaoThemeStore(
            catalog: .bundled,
            defaults: nil,
            initial: TaoAppearanceSettings.load { arguments[$0] }
        )
    }

    var theme: TaoTheme { catalog.theme(id: settings.themeID) }

    /// The dark variant `theme` uses: the one chosen for it, else its first.
    func darkVariantID(for theme: TaoTheme) -> String? {
        theme.variant(dark: true, darkVariantID: settings.darkVariants[theme.id])?.id
    }

    func setMode(_ mode: TaoAppearanceMode) {
        guard settings.mode != mode else { return }
        settings.mode = mode
        persist()
    }

    /// Chooses a theme. Choosing one (even the current one) turns custom colours off; they stay
    /// saved and come back with the switch (§2.10 "Custom colours").
    func setTheme(_ id: String) {
        let theme = catalog.theme(id: id)
        guard settings.themeID != theme.id || isCustomOn else { return }
        settings.themeID = theme.id
        settings.custom?.isOn = false
        rebuild()
        persist()
    }

    /// Remembers `variantID` as `themeID`'s dark variant; rebuilds the tokens when it is the
    /// active theme.
    func setDarkVariant(_ variantID: String, for themeID: String) {
        let theme = catalog.theme(id: themeID)
        guard theme.id == themeID, theme.dark.contains(where: { $0.id == variantID }),
              settings.darkVariants[themeID] != variantID else { return }
        settings.darkVariants[themeID] = variantID
        if settings.themeID == themeID && !isCustomOn { rebuild() }
        persist()
    }

    // MARK: Custom colours (§2.10)

    var isCustomOn: Bool { settings.custom?.isOn == true }

    /// The theme the custom colours started from (its hues are theirs), when there are any.
    var customBaseTheme: TaoTheme? {
        settings.custom.map { catalog.theme(id: $0.baseThemeID) }
    }

    /// The base theme's palettes for the custom colours: what Reset goes back to and what the
    /// "changed" marks compare with.
    var customBasePalettes: (light: TaoThemePalette, dark: TaoThemePalette)? {
        settings.custom.map { catalog.theme(id: $0.baseThemeID).palettes(darkVariantID: $0.baseDarkVariantID) }
    }

    /// "Catppuccin · Latte / Mocha": the base theme with the variants the custom colours started
    /// from; "TaoS" for the house theme.
    var customBaseName: String? {
        guard let custom = settings.custom else { return nil }
        let theme = catalog.theme(id: custom.baseThemeID)
        guard let light = theme.variant(dark: false, darkVariantID: nil),
              let dark = theme.variant(dark: true, darkVariantID: custom.baseDarkVariantID) else { return theme.name }
        return "\(theme.name) · \(light.name) / \(dark.name)"
    }

    /// The palette everything is drawn in for a look: the custom colours on their base while they
    /// are on, else the theme's variant; nil for the house theme (its §2.1 tokens stand).
    func activePalette(dark: Bool) -> TaoThemePalette? {
        if let custom = settings.custom, custom.isOn {
            let palettes = Self.customPalettes(custom, catalog: catalog)
            return dark ? palettes.dark : palettes.light
        }
        return theme.variant(dark: dark, darkVariantID: darkVariantID(for: theme))?.palette
    }

    /// The custom colours of a look applied to their base, whether they are on or not (the editor's
    /// preview and checks).
    func customPalette(dark: Bool) -> TaoThemePalette? {
        guard let custom = settings.custom else { return nil }
        let palettes = Self.customPalettes(custom, catalog: catalog)
        return dark ? palettes.dark : palettes.light
    }

    /// The switch. On for the first time: both looks of the current theme (its chosen dark variant)
    /// are copied as the base; later the saved colours come back. Off keeps them.
    func setCustomColoursOn(_ on: Bool) {
        guard on != isCustomOn else { return }
        if on {
            if settings.custom == nil {
                let theme = self.theme
                settings.custom = TaoCustomColours(theme: theme, darkVariantID: darkVariantID(for: theme))
            } else {
                settings.custom?.isOn = true
            }
        } else {
            settings.custom?.isOn = false
        }
        rebuild()
        persist()
    }

    /// "Use another theme…": starts over from `themeID` (with its dark variant `darkVariantID`, else
    /// the one chosen for it): both looks become that theme's, and it is the new base. Stays on.
    func restartCustomColours(from themeID: String, darkVariantID: String?) {
        let theme = catalog.theme(id: themeID)
        let wasOn = settings.custom?.isOn ?? true
        settings.custom = TaoCustomColours(
            isOn: wasOn, theme: theme, darkVariantID: darkVariantID ?? self.darkVariantID(for: theme)
        )
        rebuild()
        persist()
    }

    func setCustomColour(_ role: TaoCustomColourRole, _ color: TaoRGB, dark: Bool) {
        guard var custom = settings.custom else { return }
        var palette = custom.palette(dark: dark)
        guard palette[role] != color else { return }
        palette[role] = color
        custom.setPalette(palette, dark: dark)
        settings.custom = custom
        if custom.isOn { rebuild() }
        persist()
    }

    /// "Reset to <base>": the look `dark` goes back to the base theme's colours.
    func resetCustomColours(dark: Bool) {
        guard var custom = settings.custom, let base = customBasePalettes else { return }
        custom.setPalette(TaoCustomPalette(dark ? base.dark : base.light), dark: dark)
        guard custom != settings.custom else { return }
        settings.custom = custom
        if custom.isOn { rebuild() }
        persist()
    }

    /// "Same accent in the other look": the accent of the look `dark` goes to the other one too.
    func copyCustomAccentToOtherLook(fromDark dark: Bool) {
        guard let custom = settings.custom else { return }
        setCustomColour(.primary, custom.palette(dark: dark).primary, dark: !dark)
    }

    private func rebuild() {
        tokens = Self.tokens(catalog: catalog, settings: settings)
    }

    private func persist() {
        guard let defaults else { return }
        settings.save(to: defaults)
    }
}

// MARK: - Applying the mode

/// Light / Dark / System for the whole app (§2.10): `NSApp.appearance` on the Mac — every window,
/// sheet and the Settings scene follow it — and the scenes' trait overrides on iOS, which reach
/// every window of a scene, the app-lock window included.
@MainActor
enum TaoAppearanceApplier {
    /// Set by a DEBUG demo launch that pins its appearance (`-TaoSDemoAppearance`): the user's mode
    /// then stays out of the way of the screenshot.
    static var isPinned = false

    static func apply(_ mode: TaoAppearanceMode) {
        guard !isPinned else { return }
        #if os(macOS)
        switch mode {
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        case .system: NSApp.appearance = nil
        }
        #endif

        #if os(iOS)
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            switch mode {
            case .light: scene.traitOverrides.userInterfaceStyle = .light
            case .dark: scene.traitOverrides.userInterfaceStyle = .dark
            case .system: scene.traitOverrides.remove(UITraitUserInterfaceStyle.self)
            }
        }
        #endif
    }
}

// MARK: - Self-check (the iOS self-test and the Mac's tests share it)

nonisolated enum TaoThemeSelfCheck {
    /// Problems with `catalog`'s derivation: every non-house variant must give accent text ≥ 3:1 on
    /// its page, secondary text ≥ 4.5:1 on page and card, hues ≥ 3.5:1, ≥ 7:1 under Increase
    /// Contrast — unless mixing all the way to `text` could not get there, which is then reported
    /// only if `text` itself would have done better.
    static func failures(_ catalog: TaoThemeCatalog) -> [String] {
        var failures: [String] = []
        for theme in catalog.themes where !theme.house {
            for (isDark, variants) in [(false, theme.light), (true, theme.dark)] {
                for variant in variants {
                    let p = variant.palette
                    for ic in [false, true] {
                        let values = TaoThemeDerivation.values(for: p, dark: isDark, increaseContrast: ic)
                        func rgb(_ token: TaoThemeToken) -> TaoRGB { TaoRGB(rgba: values[token] ?? 0) }
                        func check(_ token: TaoThemeToken, on bg: TaoRGB, ratio: Double) {
                            let got = rgb(token).contrast(with: bg)
                            // Reaching `text` is the end of the mixing; anything at least as good passes.
                            let ceiling = rgb(.incomingText).contrast(with: bg)
                            if got + 0.01 < min(ratio, ceiling) {
                                failures.append("\(theme.id)/\(variant.id)\(ic ? "/ic" : ""): \(token) \(String(format: "%.2f", got)) < \(ratio)")
                            }
                        }
                        check(.accentText, on: p.bg, ratio: ic ? 7 : 3)
                        check(.incomingSecondary, on: p.bg, ratio: ic ? 7 : 4.5)
                        check(.incomingSecondary, on: p.card, ratio: ic ? 7 : 4.5)
                        check(.draftLabel, on: p.bg, ratio: ic ? 7 : 3.5)
                        check(.online, on: p.bg, ratio: ic ? 7 : 3.5)
                        let fill = rgb(.accentFill)
                        let on = rgb(.onAccent)
                        let best = [p.bg, p.text, .white, .black].map { $0.contrast(with: fill) }.max() ?? 0
                        if on.contrast(with: fill) + 0.001 < best {
                            failures.append("\(theme.id)/\(variant.id): onAccent is not the best foreground")
                        }
                    }
                }
            }
        }
        if !catalog.themes.contains(where: { $0.id == TaoTheme.houseID && $0.house }) {
            failures.append("no house theme \(TaoTheme.houseID)")
        }
        return failures
    }
}
