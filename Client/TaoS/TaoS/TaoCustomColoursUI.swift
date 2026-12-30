//
//  TaoCustomColoursUI.swift
//  TaoS + TaoSiOS
//
//  Settings › Appearance › Custom colours (design-spec §2.10 "Custom colours", Apple only for now):
//  the switch, the base theme, the look being edited, a live preview of a chat in the custom
//  palette, and a row per main colour with the system colour well, its contrast and a mark when it
//  differs from the base. The Mac shows it as a group of the Appearance tab, iOS as a page of its own.
//
//  Compiled into both app targets (like `TaoAppearanceUI.swift`); platform differences stay inside
//  `#if os`.
//

import SwiftUI

#if os(macOS)
import AppKit
#endif

#if os(iOS)
import UIKit
#endif

// MARK: - Text

/// Text of the custom colours, en / ru / uk in `Localizable.xcstrings`.
enum TaoCustomColoursText {
    static var title: String {
        String(localized: "Custom colours", comment: "Settings › Appearance: a palette of one's own instead of a theme (group, row and page title)")
    }
    static var useCustom: String {
        String(localized: "Use custom colours", comment: "Settings › Appearance › Custom colours: the switch")
    }
    /// "Instead of a ready-made theme. Kept on this Mac only."
    static var footnote: String {
        #if os(iOS)
        let device = UIDevice.current.localizedModel
        #else
        let device = "Mac"
        #endif
        return String(
            localized: "Instead of a ready-made theme. Kept on this \(device) only.",
            comment: "Settings › Appearance › Custom colours: under the switch; the argument is the device (Mac, iPhone, iPad)"
        )
    }
    static var basedOn: String {
        String(localized: "Based on", comment: "Settings › Appearance › Custom colours: the theme the colours started from")
    }
    static var useAnotherTheme: String {
        String(localized: "Use another theme…", comment: "Settings › Appearance › Custom colours: start over from another theme")
    }
    static var editing: String {
        String(localized: "Editing", comment: "Settings › Appearance › Custom colours: which look (light or dark) is being edited")
    }
    static var lightLook: String {
        String(localized: "Light look", comment: "Settings › Appearance › Custom colours: the colours used in light mode")
    }
    static var darkLook: String {
        String(localized: "Dark look", comment: "Settings › Appearance › Custom colours: the colours used in dark mode")
    }
    static var preview: String {
        String(localized: "How it will look", comment: "Settings › Appearance › Custom colours: header of the live preview (iOS)")
    }
    static var colours: String {
        String(localized: "Colours", comment: "Settings › Appearance › Custom colours: header of the colour rows (iOS)")
    }
    static var sameAccent: String {
        String(localized: "Same accent in the other look", comment: "Settings › Appearance › Custom colours: copies the accent to the other (light/dark) look")
    }
    static func reset(_ theme: String) -> String {
        String(localized: "Reset to \(theme)", comment: "Settings › Appearance › Custom colours: the edited look goes back to the base theme's colours; the argument is the theme")
    }
    static var rest: String {
        String(
            localized: "The rest — text on the accent, the soft accent, Increase Contrast and the signal colours (from the base theme) — follows the same rules as the themes.",
            comment: "Settings › Appearance › Custom colours: footnote"
        )
    }
    static var gridNote: String {
        String(
            localized: "Custom colours are on. Choosing a theme turns them off; your colours stay saved and come back with the switch.",
            comment: "Settings › Appearance: above the dimmed theme grid while custom colours are on"
        )
    }
    static var on: String { String(localized: "On", comment: "Settings › Appearance: the Custom colours row's value when they are on (iOS)") }
    static var off: String { String(localized: "Off", comment: "Settings › Appearance: the Custom colours row's value when they are off (iOS)") }
    static var pickerTitle: String {
        String(localized: "Start from a theme", comment: "Settings › Appearance › Custom colours: title of the theme picker that starts the colours over")
    }
    static var pickerMessage: String {
        String(
            localized: "Your custom colours become the theme's colours, in both looks.",
            comment: "Settings › Appearance › Custom colours: under the theme picker's title"
        )
    }
    static var changed: String {
        String(localized: "Changed from the base theme", comment: "Accessibility label and tooltip of the mark on a custom colour that differs from the base theme")
    }
    static func contrast(_ ratio: String) -> String {
        String(localized: "Contrast \(ratio)", comment: "Accessibility label and tooltip of a custom colour's contrast with the background")
    }
    static func contrastAdjusted(_ ratio: String, _ adjusted: String) -> String {
        String(
            localized: "Contrast \(ratio), hard to read; the app uses a colour with contrast \(adjusted) instead",
            comment: "Accessibility label and tooltip of a custom colour that does not read on the background; the chosen colour's contrast, then the adjusted one's"
        )
    }

    static func role(_ role: TaoCustomColourRole) -> String {
        switch role {
        case .bg: String(localized: "Background", comment: "Settings › Appearance › Custom colours: the page colour")
        case .card: String(localized: "Cards & incoming", comment: "Settings › Appearance › Custom colours: lists, sheets and the incoming bubble")
        case .surface: String(localized: "Fills & input field", comment: "Settings › Appearance › Custom colours: inputs, chips and secondary fills")
        case .border: String(localized: "Lines", comment: "Settings › Appearance › Custom colours: borders and hairlines")
        case .text: String(localized: "Text", comment: "Settings › Appearance › Custom colours: the text colour")
        case .subtext: String(localized: "Secondary text", comment: "Settings › Appearance › Custom colours: timestamps and secondary text")
        case .primary: String(localized: "Accent", comment: "Settings › Appearance › Custom colours: the accent (my bubbles, links, badges)")
        }
    }

    // The preview's sample chat.
    static var sampleName: String { String(localized: "Anna", comment: "Custom colours preview: the sample contact's name") }
    static var sampleTyping: String { String(localized: "typing…", comment: "Custom colours preview: the contact's status") }
    static var sampleDay: String { String(localized: "Today", comment: "Custom colours preview: the day separator") }
    static var sampleIncoming: String {
        String(localized: "Is Sunday dinner still on?", comment: "Custom colours preview: an incoming message")
    }
    static var sampleOutgoing: String {
        String(localized: "Yes, at 7 pm. I'll bring a pie", comment: "Custom colours preview: my reply")
    }
    static var sampleAddress: String {
        String(localized: "Here's the address:", comment: "Custom colours preview: an incoming message before a link")
    }
    static var sampleComposer: String { String(localized: "Message…", comment: "Custom colours preview: the composer's placeholder") }

    /// "4.8": one decimal, cut rather than rounded, so a 4.46 under a 4.5 threshold never shows 4.5.
    static func ratio(_ value: Double) -> String {
        (floor(value * 10) / 10).formatted(.number.precision(.fractionLength(1)))
    }
}

// MARK: - Colour conversion

extension TaoRGB {
    /// The sRGB value of a picked colour (the colour wells hand back any colour space).
    init?(color: Color) {
        #if os(macOS)
        guard let ns = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        let (r, g, b) = (ns.redComponent, ns.greenComponent, ns.blueComponent)
        #else
        var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        #endif
        func channel(_ value: CGFloat) -> Int { Int((min(1, max(0, value)) * 255).rounded()) }
        self.init(red: channel(r), green: channel(g), blue: channel(b))
    }
}

// MARK: - Preview

/// A small chat drawn in a palette through §2.10's derivation: a header with avatar, name, status
/// and an unread badge, a day pill, an incoming bubble, my bubble, a link, and the composer.
struct TaoCustomColoursPreview: View {
    let palette: TaoThemePalette
    let dark: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let values = TaoThemeDerivation.values(for: palette, dark: dark, increaseContrast: contrast == .increased)
        func color(_ token: TaoThemeToken) -> Color {
            let rgba = values[token] ?? 0
            return Color(.sRGB,
                         red: Double((rgba >> 24) & 0xFF) / 255, green: Double((rgba >> 16) & 0xFF) / 255,
                         blue: Double((rgba >> 8) & 0xFF) / 255, opacity: Double(rgba & 0xFF) / 255)
        }
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return VStack(spacing: 0) {
            HStack(spacing: 9) {
                Circle()
                    .fill(color(.accentFill))
                    .frame(width: 26, height: 26)
                    .overlay(
                        Text(verbatim: String(TaoCustomColoursText.sampleName.prefix(1)))
                            .font(.caption.weight(.bold))
                            .foregroundStyle(color(.onAccent))
                    )
                VStack(alignment: .leading, spacing: 1) {
                    Text(TaoCustomColoursText.sampleName)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(color(.primaryText))
                    Text(TaoCustomColoursText.sampleTyping)
                        .font(.caption2)
                        .foregroundStyle(color(.secondaryText))
                }
                Spacer(minLength: 0)
                Text(verbatim: "3")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(color(.onAccent))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(color(.accentFill)))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(color(.cardBackground))
            .overlay(alignment: .bottom) {
                Rectangle().fill(color(.border)).frame(height: 1)
            }

            VStack(spacing: 6) {
                Text(TaoCustomColoursText.sampleDay)
                    .font(.caption2)
                    .foregroundStyle(color(.kindBadgeText))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(color(.kindBadgeFill)))
                    .frame(maxWidth: .infinity)

                bubble(incoming: true, color: color) {
                    Text(TaoCustomColoursText.sampleIncoming).foregroundStyle(color(.incomingText))
                    time("12:41", color(.incomingSecondary))
                }
                bubble(incoming: false, color: color) {
                    Text(TaoCustomColoursText.sampleOutgoing).foregroundStyle(color(.onAccent))
                    time("12:42 ✓✓", color(.outgoingSecondary))
                }
                bubble(incoming: true, color: color) {
                    Text(Self.addressLine(text: color(.incomingText), link: color(.accentText)))
                    time("12:43", color(.incomingSecondary))
                }
            }
            .padding(12)

            HStack(spacing: 8) {
                Text(TaoCustomColoursText.sampleComposer)
                    .font(.callout)
                    .foregroundStyle(color(.secondaryText))
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Capsule().fill(color(.surface)))
                Circle()
                    .fill(color(.accentFill))
                    .frame(width: 28, height: 28)
                    .overlay(
                        Image(systemName: "arrow.up")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(color(.onAccent))
                    )
            }
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 11)
        }
        .font(.callout)
        .background(shape.fill(color(.chatBackground)))
        .clipShape(shape)
        .overlay(shape.strokeBorder(color(.border), lineWidth: 1))
        .environment(\.colorScheme, dark ? .dark : .light)
        .accessibilityHidden(true)
    }

    private func bubble<Content: View>(
        incoming: Bool, color: (TaoThemeToken) -> Color, @ViewBuilder content: () -> Content
    ) -> some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: 15,
            bottomLeadingRadius: incoming ? 5 : 15,
            bottomTrailingRadius: incoming ? 15 : 5,
            topTrailingRadius: 15,
            style: .continuous
        )
        return HStack(alignment: .lastTextBaseline, spacing: 5) {
            content()
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(shape.fill(color(incoming ? .incomingBubble : .accentFill)))
        .overlay(shape.strokeBorder(incoming ? color(.incomingStroke) : .clear, lineWidth: 1))
        .frame(maxWidth: .infinity, alignment: incoming ? .leading : .trailing)
        .padding(incoming ? .trailing : .leading, 24)
    }

    /// "Here's the address: maps.example/park", the link underlined in the accent, as one text
    /// that wraps as a whole.
    private static func addressLine(text: Color, link: Color) -> AttributedString {
        var line = AttributedString(TaoCustomColoursText.sampleAddress + " ")
        line.foregroundColor = text
        var url = AttributedString("maps.example/park")
        url.foregroundColor = link
        url.underlineStyle = .single
        return line + url
    }

    private func time(_ text: String, _ color: Color) -> some View {
        Text(verbatim: text).font(.caption2).foregroundStyle(color)
    }
}

// MARK: - Rows

/// The contrast of text, secondary text or the accent with the page: "4.8" when it reads, or
/// "2.1 → 4.6" with a swatch of what the app draws instead when it does not.
struct TaoCustomContrastChip: View {
    let check: TaoCustomColourCheck

    var body: some View {
        let ratio = TaoCustomColoursText.ratio(check.ratio)
        Group {
            if let adjusted = check.adjusted, let adjustedRatio = check.adjustedRatio {
                let fixed = TaoCustomColoursText.ratio(adjustedRatio)
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Color(taoRGB: adjusted))
                        .overlay(RoundedRectangle(cornerRadius: 2, style: .continuous).strokeBorder(Color.primary.opacity(0.3), lineWidth: 0.5))
                        .frame(width: 9, height: 9)
                    Text(verbatim: "\(ratio) → \(fixed)")
                }
                .foregroundStyle(Self.warningText)
                .padding(.horizontal, 7)
                .padding(.vertical, 1)
                .background(Capsule().fill(Self.warningFill))
                .help(TaoCustomColoursText.contrastAdjusted(ratio, fixed))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(TaoCustomColoursText.contrastAdjusted(ratio, fixed)))
            } else {
                Text(verbatim: ratio)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
                    .help(TaoCustomColoursText.contrast(ratio))
                    .accessibilityLabel(Text(TaoCustomColoursText.contrast(ratio)))
            }
        }
        .font(.caption.monospacedDigit())
        .lineLimit(1)
        .fixedSize()
    }

    /// Amber, readable in both appearances (fixed: the chip warns about the palette, not the app's
    /// theme).
    private static let warningText = Color(taoLight: 0x8A5A00FF, dark: 0xFFD479FF)
    private static let warningFill = Color(taoLight: 0xFFE7B3FF, dark: 0xFFBE3C29)
}

/// The mark on a colour that differs from the base theme's.
private struct TaoCustomChangedMark: View {
    let isChanged: Bool

    var body: some View {
        Circle()
            .fill(isChanged ? Color.orange : Color.clear)
            .frame(width: 6, height: 6)
            .help(isChanged ? TaoCustomColoursText.changed : "")
            .accessibilityHidden(!isChanged)
            .accessibilityLabel(Text(TaoCustomColoursText.changed))
    }
}

/// One of the seven colours: its name, the changed mark, the contrast chip (text, secondary text,
/// accent), on the Mac an editable hex field, and the system colour well.
struct TaoCustomColourRow: View {
    let role: TaoCustomColourRole
    let dark: Bool
    private var store: TaoThemeStore { TaoThemeStore.shared }

    var body: some View {
        let custom = store.settings.custom
        let color = custom?.palette(dark: dark)[role] ?? .black
        let base = store.customBasePalettes.map { TaoCustomPalette(dark ? $0.dark : $0.light)[role] }
        let check = store.customPalette(dark: dark).flatMap { TaoCustomColourCheck.make(role, palette: $0, dark: dark) }
        HStack(spacing: 8) {
            TaoCustomChangedMark(isChanged: base != nil && base != color)
            Text(TaoCustomColoursText.role(role))
                .lineLimit(1)
            Spacer(minLength: 8)
            if let check {
                TaoCustomContrastChip(check: check)
            }
            #if os(macOS)
            TaoCustomHexField(color: color) { store.setCustomColour(role, $0, dark: dark) }
                .frame(width: 72)
            #endif
            ColorPicker(
                TaoCustomColoursText.role(role),
                selection: Binding(
                    get: { Color(taoRGB: color) },
                    set: { picked in
                        if let rgb = TaoRGB(color: picked) { store.setCustomColour(role, rgb, dark: dark) }
                    }
                ),
                supportsOpacity: false
            )
            .labelsHidden()
        }
    }
}

#if os(macOS)
/// `#rrggbb`, editable on a click (a field from the start would take the Settings window's first
/// focus): a valid value applies on Return or when the field loses focus; anything else, or Esc,
/// goes back to the colour.
private struct TaoCustomHexField: View {
    let color: TaoRGB
    let commit: (TaoRGB) -> Void
    @State private var text = ""
    @State private var isEditing = false
    @FocusState private var isFocused: Bool

    var body: some View {
        Group {
            if isEditing {
                TextField(text: $text, prompt: Text(verbatim: "#rrggbb")) { Text(verbatim: "Hex") }
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .focused($isFocused)
                    .onAppear {
                        text = color.hex
                        isFocused = true
                    }
                    .onSubmit(apply)
                    .onExitCommand { isEditing = false }
                    .onChange(of: isFocused) { _, focused in if !focused { apply() } }
            } else {
                Button {
                    isEditing = true
                } label: {
                    Text(verbatim: color.hex)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text(verbatim: "#rrggbb"))
            }
        }
        .font(.system(.callout, design: .monospaced))
    }

    private func apply() {
        guard isEditing else { return }
        if let rgb = TaoRGB(hex: text) { commit(rgb) }
        isEditing = false
    }
}
#endif

// MARK: - The theme picker ("Use another theme…")

/// The theme grid in picking mode: a card (or a dark-variant chip) starts the custom colours over
/// from that theme, and the sheet closes.
struct TaoCustomColoursThemePicker: View {
    @Environment(\.dismiss) private var dismiss
    private var store: TaoThemeStore { TaoThemeStore.shared }

    var body: some View {
        let picker = TaoThemeGridPicker(
            selectedThemeID: store.settings.custom?.baseThemeID,
            selectedDarkVariantID: store.settings.custom?.baseDarkVariantID
        ) { themeID, variantID in
            store.restartCustomColours(from: themeID, darkVariantID: variantID)
            dismiss()
        }
        #if os(macOS)
        VStack(alignment: .leading, spacing: 12) {
            Text(TaoCustomColoursText.pickerTitle).font(.headline)
            Text(TaoCustomColoursText.pickerMessage).font(.callout).foregroundStyle(.secondary)
            ScrollView {
                TaoThemeGrid(minimumCardWidth: 150, picker: picker)
                    .padding(.vertical, 4)
            }
            .frame(height: 440)
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        #else
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(TaoCustomColoursText.pickerMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    TaoThemeGrid(minimumCardWidth: 140, picker: picker)
                }
                .padding(16)
            }
            .taoThemedPageBackground()
            .navigationTitle(Text(TaoCustomColoursText.pickerTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }
                }
            }
        }
        #endif
    }
}

// MARK: - The look being edited

/// Light look / Dark look. It starts at the look on screen and follows the mode (the mockup: a
/// change of Mode moves the editor to that look), and can be switched by hand.
private struct TaoCustomLookPicker: View {
    @Binding var dark: Bool

    var body: some View {
        Picker(TaoCustomColoursText.editing, selection: $dark) {
            Text(TaoCustomColoursText.lightLook).tag(false)
            Text(TaoCustomColoursText.darkLook).tag(true)
        }
        .pickerStyle(.segmented)
    }
}

// MARK: - macOS: the group of the Appearance tab

#if os(macOS)
/// Settings › Appearance › Custom colours on the Mac, between Mode and Theme.
struct TaoCustomColoursSection: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var editingDark = false
    @State private var isPickingTheme = false
    private var store: TaoThemeStore { TaoThemeStore.shared }

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { store.isCustomOn }, set: { store.setCustomColoursOn($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(TaoCustomColoursText.useCustom)
                    Text(TaoCustomColoursText.footnote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)

            if store.isCustomOn, let palette = store.customPalette(dark: editingDark) {
                LabeledContent(TaoCustomColoursText.basedOn) {
                    HStack(spacing: 10) {
                        Text(verbatim: store.customBaseName ?? "")
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.secondary.opacity(0.12)))
                        Button(TaoCustomColoursText.useAnotherTheme) { isPickingTheme = true }
                            .buttonStyle(.link)
                    }
                }
                LabeledContent(TaoCustomColoursText.editing) {
                    TaoCustomLookPicker(dark: $editingDark)
                        .labelsHidden()
                        .fixedSize()
                }
                TaoCustomColoursPreview(palette: palette, dark: editingDark)
                    .padding(.vertical, 4)
                ForEach(TaoCustomColourRole.allCases) { role in
                    TaoCustomColourRow(role: role, dark: editingDark)
                }
                HStack {
                    Button(TaoCustomColoursText.sameAccent) { store.copyCustomAccentToOtherLook(fromDark: editingDark) }
                        .buttonStyle(.link)
                    Spacer()
                    Button(TaoCustomColoursText.reset(store.customBaseTheme?.name ?? "")) {
                        store.resetCustomColours(dark: editingDark)
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(.red)
                }
            }
        } header: {
            Text(TaoCustomColoursText.title)
        } footer: {
            if store.isCustomOn {
                Text(TaoCustomColoursText.rest)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            editingDark = colorScheme == .dark
            #if DEBUG
            if TaoClientLaunchEnvironment.current.demoOptions?.stage == .customColoursPicker { isPickingTheme = true }
            #endif
        }
        .onChange(of: colorScheme) { _, scheme in editingDark = scheme == .dark }
        .sheet(isPresented: $isPickingTheme) {
            TaoCustomColoursThemePicker()
        }
    }
}
#endif

// MARK: - iOS: the page

#if os(iOS)
/// Settings › Appearance › Custom colours on iOS: a page of its own, pushed from the row above Theme.
struct TaoIOSCustomColoursPage: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var editingDark = false
    @State private var isPickingTheme = false
    private var store: TaoThemeStore { TaoThemeStore.shared }

    /// Where `-TaoSDemoStage customColours` scrolls to.
    private static let rowsID = "tao-custom-colours-rows"

    var body: some View {
        ScrollViewReader { scroll in
        Form {
            Section {
                Toggle(TaoCustomColoursText.useCustom, isOn: Binding(
                    get: { store.isCustomOn },
                    set: { store.setCustomColoursOn($0) }
                ))
            } footer: {
                Text(TaoCustomColoursText.footnote)
            }
            .taoThemedRowBackground()

            if store.isCustomOn, let palette = store.customPalette(dark: editingDark) {
                Section {
                    TaoCustomLookPicker(dark: $editingDark)
                        .labelsHidden()
                } header: {
                    Text(TaoCustomColoursText.editing)
                }
                .taoThemedRowBackground()

                Section {
                    TaoCustomColoursPreview(palette: palette, dark: editingDark)
                        .padding(.vertical, 6)
                } header: {
                    Text(TaoCustomColoursText.preview)
                }
                .taoThemedRowBackground()

                Section {
                    ForEach(TaoCustomColourRole.allCases) { role in
                        TaoCustomColourRow(role: role, dark: editingDark)
                    }
                } header: {
                    Text(TaoCustomColoursText.colours)
                }
                .id(Self.rowsID)
                .taoThemedRowBackground()

                Section {
                    Button {
                        isPickingTheme = true
                    } label: {
                        HStack {
                            Text(TaoCustomColoursText.basedOn).foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            Text(verbatim: store.customBaseName ?? "")
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text(TaoCustomColoursText.useAnotherTheme))
                    Button(TaoCustomColoursText.sameAccent) { store.copyCustomAccentToOtherLook(fromDark: editingDark) }
                    Button(TaoCustomColoursText.reset(store.customBaseTheme?.name ?? ""), role: .destructive) {
                        store.resetCustomColours(dark: editingDark)
                    }
                } footer: {
                    Text(TaoCustomColoursText.rest)
                }
                .taoThemedRowBackground()
            }
        }
        .taoThemedPageBackground()
        #if DEBUG
        .taoIOSDemoCustomColoursRows { scroll.scrollTo(Self.rowsID, anchor: .top) }
        #endif
        }
        .navigationTitle(Text(TaoCustomColoursText.title))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { editingDark = colorScheme == .dark }
        .onChange(of: colorScheme) { _, scheme in editingDark = scheme == .dark }
        .sheet(isPresented: $isPickingTheme) {
            TaoCustomColoursThemePicker()
        }
        .taoIOSDemoStage("settings:customColours")
    }
}
#endif
