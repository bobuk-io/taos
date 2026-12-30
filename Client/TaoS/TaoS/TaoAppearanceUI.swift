//
//  TaoAppearanceUI.swift
//  TaoS + TaoSiOS
//
//  Settings › Appearance (design-spec §2.10): the Light / Dark / System control, the theme grid of
//  preview cards with their dark-variant chips, and the modifiers that put the active appearance on
//  a window (the mode, the theme's tint, its page and row backgrounds).
//
//  Compiled into both app targets (like `TaoUI.swift`); platform differences stay inside `#if os`.
//

import SwiftUI

// MARK: - Window root

/// Applies the chosen mode to the app (`TaoAppearanceApplier`) and a non-house theme's accent as the
/// tint. Every window / scene root carries it; the house theme's tint stays the asset's.
private struct TaoAppearanceRootModifier: ViewModifier {
    func body(content: Content) -> some View {
        let store = TaoThemeStore.shared
        content
            .tint(store.tokens.isHouse ? nil : TaoUIColor.accentText)
            .onAppear { TaoAppearanceApplier.apply(store.settings.mode) }
            .onChange(of: store.settings.mode) { _, mode in TaoAppearanceApplier.apply(mode) }
    }
}

/// A page (list, form, directory) on a non-house theme's `bg`; the house theme keeps the system's.
private struct TaoThemedPageBackground: ViewModifier {
    func body(content: Content) -> some View {
        let page = TaoUIColor.pageBackground
        content
            .scrollContentBackground(page == nil ? .automatic : .hidden)
            .background(page ?? .clear)
    }
}

extension View {
    /// §2.10: the mode on every window and a theme's tint. Put on each scene's root view.
    func taoAppearanceRoot() -> some View {
        modifier(TaoAppearanceRootModifier())
    }

    /// A scrolling list or form on the theme's page colour (house: unchanged).
    func taoThemedPageBackground() -> some View {
        modifier(TaoThemedPageBackground())
    }

    /// List rows on the theme's card colour (house: the system's). On a `Section` it reaches every
    /// row of it; a row's own `listRowBackground` still wins.
    func taoThemedRowBackground() -> some View {
        listRowBackground(TaoUIColor.cardBackground)
    }
}

// MARK: - Settings › Appearance

/// Text of the Appearance settings, en / ru / uk in `Localizable.xcstrings`.
enum TaoAppearanceText {
    static var appearance: String { String(localized: "Appearance", comment: "Settings section and tab: Light/Dark mode and colour theme") }
    static var mode: String { String(localized: "Mode", comment: "Settings › Appearance: Light / Dark / System") }
    static var theme: String { String(localized: "Theme", comment: "Settings › Appearance: the colour theme") }
    static var footer: String {
        String(localized: "Kept on this device only.", comment: "Settings › Appearance footer: the choice is not synced")
    }
    static func darkVariant(_ name: String) -> String {
        String(localized: "\(name), dark variant", comment: "Accessibility label of a theme's dark-variant chip")
    }
    static var darkVariants: String {
        String(localized: "Dark variant", comment: "Settings › Appearance: label of a theme's dark-variant chips")
    }
}

/// Light / Dark / System, segmented.
struct TaoAppearanceModePicker: View {
    private var store: TaoThemeStore { TaoThemeStore.shared }

    var body: some View {
        Picker(TaoAppearanceText.mode, selection: Binding(
            get: { store.settings.mode },
            set: { store.setMode($0) }
        )) {
            ForEach(TaoAppearanceMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }
}

/// The theme grid as a picker of something else than the app's theme: custom colours' "Use
/// another theme…" (§2.10). A card or a chip hands its theme and dark variant to `pick`.
struct TaoThemeGridPicker {
    var selectedThemeID: String?
    var selectedDarkVariantID: String?
    var pick: (_ themeID: String, _ darkVariantID: String?) -> Void
}

/// The theme grid: a preview card per theme in the current mode, the chosen one marked, and the
/// dark-variant chips under a theme that has several. While custom colours are on it is dimmed under
/// a note (choosing a theme turns them off); with a `picker` it picks for that instead.
struct TaoThemeGrid: View {
    var minimumCardWidth: CGFloat = 150
    var picker: TaoThemeGridPicker? = nil
    private var store: TaoThemeStore { TaoThemeStore.shared }

    var body: some View {
        let dimmed = picker == nil && store.isCustomOn
        VStack(alignment: .leading, spacing: 12) {
            if dimmed {
                Text(TaoCustomColoursText.gridNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: minimumCardWidth), spacing: 14, alignment: .top)],
                alignment: .leading,
                spacing: 16
            ) {
                ForEach(store.catalog.themes) { theme in
                    TaoThemeGridCell(theme: theme, picker: picker)
                }
            }
            .opacity(dimmed ? 0.45 : 1)
        }
    }
}

private struct TaoThemeGridCell: View {
    let theme: TaoTheme
    let picker: TaoThemeGridPicker?
    @Environment(\.colorScheme) private var colorScheme
    private var store: TaoThemeStore { TaoThemeStore.shared }

    private var isSelected: Bool { (picker.map { $0.selectedThemeID } ?? store.settings.themeID) == theme.id }

    /// The dark variant the card shows: the picker's choice for its selected theme, else the one
    /// chosen for the theme.
    private var darkVariantID: String? {
        if let picker, picker.selectedThemeID == theme.id, let chosen = picker.selectedDarkVariantID {
            return theme.variant(dark: true, darkVariantID: chosen)?.id
        }
        return store.darkVariantID(for: theme)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if let picker {
                    picker.pick(theme.id, darkVariantID)
                } else {
                    store.setTheme(theme.id)
                }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    TaoThemePreviewCard(
                        swatch: .init(theme: theme, dark: colorScheme == .dark, darkVariantID: darkVariantID),
                        isSelected: isSelected
                    )
                    HStack(spacing: 4) {
                        Text(verbatim: theme.name)
                            .font(.callout.weight(isSelected ? .semibold : .regular))
                            .lineLimit(1)
                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(TaoUIColor.accentText)
                                .imageScale(.small)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: theme.name))
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)

            if theme.dark.count > 1 {
                TaoUIFlowLayout(spacing: 4) {
                    ForEach(theme.dark) { variant in
                        TaoThemeVariantChip(theme: theme, variant: variant, picker: picker, chosenID: darkVariantID)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text(TaoAppearanceText.darkVariants))
            }
        }
    }
}

private struct TaoThemeVariantChip: View {
    let theme: TaoTheme
    let variant: TaoThemeVariant
    let picker: TaoThemeGridPicker?
    /// The dark variant the theme's card shows.
    let chosenID: String?
    private var store: TaoThemeStore { TaoThemeStore.shared }

    private var isChosen: Bool { chosenID == variant.id }

    var body: some View {
        Button {
            if let picker {
                picker.pick(theme.id, variant.id)
            } else {
                store.setDarkVariant(variant.id, for: theme.id)
                store.setTheme(theme.id)
            }
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(Color(taoRGB: variant.palette.bg))
                    .overlay(Circle().fill(Color(taoRGB: variant.palette.primary)).padding(3))
                    .overlay(Circle().strokeBorder(Color.secondary.opacity(0.4), lineWidth: 0.5))
                    .frame(width: 12, height: 12)
                Text(verbatim: variant.name)
                    .font(.caption)
                    .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(isChosen ? TaoUIColor.softAccentFill : Color.clear)
            )
            .overlay(
                Capsule().strokeBorder(
                    isChosen ? TaoUIColor.accentText : Color.secondary.opacity(0.35),
                    lineWidth: isChosen ? 1 : 0.5
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(TaoAppearanceText.darkVariant(variant.name)))
        .accessibilityAddTraits(isChosen ? [.isButton, .isSelected] : .isButton)
    }
}

/// The colours a preview card draws, for one theme in one mode.
struct TaoThemeSwatch: Equatable {
    var page: TaoRGB
    var incoming: TaoRGB
    var border: TaoRGB
    var text: TaoRGB
    var subtext: TaoRGB
    var accent: TaoRGB
    var onAccent: TaoRGB

    init(theme: TaoTheme, dark: Bool, darkVariantID: String?) {
        if let variant = theme.variant(dark: dark, darkVariantID: darkVariantID) {
            let p = variant.palette
            let values = TaoThemeDerivation.values(for: p, dark: dark, increaseContrast: false)
            page = p.bg
            incoming = p.incoming ?? p.card
            border = p.border
            text = p.text
            subtext = TaoRGB(rgba: values[.incomingSecondary] ?? 0)
            accent = TaoRGB(rgba: values[.accentFill] ?? 0)
            onAccent = TaoRGB(rgba: values[.onAccent] ?? 0)
        } else {
            // The house theme: the §2.1 values themselves.
            let house = TaoThemeDerivation.house
            func pick(_ token: TaoThemeToken) -> TaoRGB {
                guard let value = house[token] else { return .black }
                return TaoRGB(rgba: dark ? value.dark : value.light)
            }
            page = pick(.chatBackground)
            incoming = pick(.messageFill)
            border = dark ? TaoRGB(red: 0x3A, green: 0x40, blue: 0x39) : TaoRGB(red: 0xE2, green: 0xDF, blue: 0xD5)
            text = pick(.incomingText)
            subtext = pick(.incomingSecondary)
            accent = pick(.accentFill)
            onAccent = .white
        }
    }
}

/// A small chat drawn in a theme's colours: the page, their bubble with two lines of text, my
/// bubble in the accent, and a line of secondary text with an accent dot.
struct TaoThemePreviewCard: View {
    let swatch: TaoThemeSwatch
    var isSelected = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    bar(Color(taoRGB: swatch.text), width: 52)
                    bar(Color(taoRGB: swatch.subtext), width: 34)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color(taoRGB: swatch.incoming))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(Color(taoRGB: swatch.border), lineWidth: 0.5)
                        )
                )
                Spacer(minLength: 0)
            }
            HStack {
                Spacer(minLength: 0)
                bar(Color(taoRGB: swatch.onAccent), width: 44)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color(taoRGB: swatch.accent))
                    )
            }
            HStack(spacing: 5) {
                Circle().fill(Color(taoRGB: swatch.accent)).frame(width: 7, height: 7)
                bar(Color(taoRGB: swatch.subtext), width: 40)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
        .background(shape.fill(Color(taoRGB: swatch.page)))
        .overlay(
            shape.strokeBorder(
                isSelected ? TaoUIColor.accentText : Color.secondary.opacity(0.3),
                lineWidth: isSelected ? 2.5 : 0.5
            )
        )
        .accessibilityHidden(true)
    }

    private func bar(_ color: Color, width: CGFloat) -> some View {
        Capsule().fill(color).frame(width: width, height: 4)
    }
}

extension Color {
    /// An opaque sRGB colour, the same in every appearance (previews of a fixed palette).
    init(taoRGB rgb: TaoRGB) {
        self.init(.sRGB, red: Double(rgb.red) / 255, green: Double(rgb.green) / 255, blue: Double(rgb.blue) / 255)
    }
}

// MARK: - Flow layout

/// Lays its subviews out left to right, wrapping onto the next line when the width runs out (the
/// dark-variant chips under a theme card).
struct TaoUIFlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width.map { min($0, width) } ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            if !row.indices.isEmpty && needed > width {
                rows.append(row)
                row = Row()
            }
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}
