//
//  TaoFocusEditor.swift
//  TaoS
//
//  The focus editor (docs/client-ui.md §4.10.1, macOS only): ⌘E in a composer opens a window with
//  nothing on it but the composer's text — no toolbar, no title — and ⌘E there (or Esc) closes it
//  and puts the caret back in that composer. Settings › Appearance › Focus Editor picks its font, its
//  size and its scheme (Night / Day / Reverse / Auto), in the active colour theme's colours (§2.10).
//
//  The editor does not hold a copy of the text. It edits the composer's own draft — the model's
//  `TaoComposerState.text` (or the thread composer's) — live, both ways: every keystroke lands in the
//  draft, so the draft persistence that keeps a composer's text across a crash or a quit keeps the
//  editor's too, and whatever way the window goes away (⌘E, Esc, ⌘W, the app quitting) nothing is
//  left to copy back and nothing can be lost.
//

import AppKit
import Observation
import SwiftUI

// MARK: - Settings (device-local, never synced)

/// Which appearance the editor draws in. Auto follows the app's appearance (Settings › Appearance ›
/// Mode, which may itself follow the system); Reverse is its opposite.
nonisolated enum TaoFocusEditorScheme: String, CaseIterable, Identifiable, Sendable {
    case night
    case day
    case reverse
    case auto

    var id: String { rawValue }

    /// Whether the editor is dark while the app is (`appIsDark`) or is not.
    func isDark(appIsDark: Bool) -> Bool {
        switch self {
        case .night: return true
        case .day: return false
        case .reverse: return !appIsDark
        case .auto: return appIsDark
        }
    }

    var title: String {
        switch self {
        case .night: return String(localized: "Night", comment: "Focus editor scheme: always dark")
        case .day: return String(localized: "Day", comment: "Focus editor scheme: always light")
        case .reverse: return String(localized: "Reverse", comment: "Focus editor scheme: the opposite of the app's appearance")
        case .auto: return String(localized: "Auto", comment: "Focus editor scheme: the same as the app's appearance")
        }
    }
}

/// What Settings › Appearance › Focus Editor stores, in `UserDefaults` on this Mac only.
nonisolated struct TaoFocusEditorSettings: Equatable, Sendable {
    static let fontFamilyKey = "taos.focusEditor.fontFamily"
    static let fontSizeKey = "taos.focusEditor.fontSize"
    static let schemeKey = "taos.focusEditor.scheme"
    static let defaultFontSize = 17.0

    /// A font family (`NSFontManager.availableFontFamilies`); nil is the system font.
    var fontFamily: String?
    /// Points. Any finite number above zero: there is deliberately no other limit.
    var fontSize: Double = defaultFontSize
    var scheme: TaoFocusEditorScheme = .auto

    /// `value` when it can be a font size (finite, above zero), else nil.
    static func sanitizedSize(_ value: Double) -> Double? {
        value.isFinite && value > 0 ? value : nil
    }

    static func load(from defaults: UserDefaults) -> TaoFocusEditorSettings {
        load { defaults.object(forKey: $0) }
    }

    /// From any key-value source (the defaults, or the launch arguments alone, which are strings).
    static func load(_ value: (String) -> Any?) -> TaoFocusEditorSettings {
        var settings = TaoFocusEditorSettings()
        if let family = value(fontFamilyKey) as? String, !family.isEmpty {
            settings.fontFamily = family
        }
        let rawSize: Double?
        switch value(fontSizeKey) {
        case let number as NSNumber: rawSize = number.doubleValue
        case let text as String: rawSize = Double(text.trimmingCharacters(in: .whitespaces))
        default: rawSize = nil
        }
        if let rawSize, let size = sanitizedSize(rawSize) {
            settings.fontSize = size
        }
        if let raw = value(schemeKey) as? String, let scheme = TaoFocusEditorScheme(rawValue: raw.lowercased()) {
            settings.scheme = scheme
        }
        return settings
    }

    func save(to defaults: UserDefaults) {
        if let fontFamily {
            defaults.set(fontFamily, forKey: Self.fontFamilyKey)
        } else {
            defaults.removeObject(forKey: Self.fontFamilyKey)
        }
        defaults.set(fontSize, forKey: Self.fontSizeKey)
        defaults.set(scheme.rawValue, forKey: Self.schemeKey)
    }

    /// The font the editor draws in: the family at the size, or the system font when the family is
    /// the system's or is not installed (any more).
    @MainActor
    var font: NSFont {
        let size = CGFloat(fontSize)
        if let fontFamily,
           let font = NSFontManager.shared.font(withFamily: fontFamily, traits: [], weight: 5, size: size) {
            return font
        }
        return .systemFont(ofSize: size)
    }
}

// MARK: - Colours and layout

/// The four colours of the editor, taken from the active colour theme (§2.10): Day draws in its
/// light variant, Night in its chosen dark one; the house theme in its own §2.1 tokens; custom
/// colours, while they are on, in their light and dark looks.
nonisolated struct TaoFocusEditorPalette: Equatable, Sendable {
    var background: TaoRGB
    var text: TaoRGB
    /// The caret: the theme's accent as text (readable on the page).
    var caret: TaoRGB
    var selection: TaoRGB

    static func make(theme: TaoTheme, darkVariantID: String?, dark: Bool, increaseContrast: Bool) -> TaoFocusEditorPalette {
        make(palette: theme.variant(dark: dark, darkVariantID: darkVariantID)?.palette, dark: dark, increaseContrast: increaseContrast)
    }

    /// What the app draws in now: the store's active palette for the look (custom colours or the
    /// theme), or the house tokens.
    static func make(store: TaoThemeStore, dark: Bool, increaseContrast: Bool) -> TaoFocusEditorPalette {
        make(palette: store.activePalette(dark: dark), dark: dark, increaseContrast: increaseContrast)
    }

    /// `palette` through §2.10's derivation; nil is the house theme.
    static func make(palette: TaoThemePalette?, dark: Bool, increaseContrast: Bool) -> TaoFocusEditorPalette {
        if let palette {
            let values = TaoThemeDerivation.values(for: palette, dark: dark, increaseContrast: increaseContrast)
            func rgb(_ token: TaoThemeToken) -> TaoRGB { TaoRGB(rgba: values[token] ?? 0) }
            let background = palette.bg
            return TaoFocusEditorPalette(
                background: background,
                text: rgb(.primaryText),
                caret: rgb(.accentText),
                selection: background.mixed(with: rgb(.accentFill), dark ? 0.38 : 0.26)
            )
        }
        // The house theme: the chat's own page, text and accent.
        func pick(_ token: TaoThemeToken) -> TaoRGB {
            guard let value = TaoThemeDerivation.house[token] else { return dark ? .white : .black }
            switch (dark, increaseContrast) {
            case (false, false): return TaoRGB(rgba: value.light)
            case (true, false): return TaoRGB(rgba: value.dark)
            case (false, true): return TaoRGB(rgba: value.contrastLight)
            case (true, true): return TaoRGB(rgba: value.contrastDark)
            }
        }
        let background = pick(.chatBackground)
        return TaoFocusEditorPalette(
            background: background,
            text: pick(.incomingText),
            caret: pick(.accentText),
            selection: background.mixed(with: pick(.accentFill), dark ? 0.38 : 0.26)
        )
    }
}

/// The text column: wide margins, as in a page, and a line no longer than it reads well.
nonisolated enum TaoFocusEditorLayout {
    /// Extra space between lines, as a share of the font size.
    static let lineSpacingRatio = 0.62
    static let defaultSize = CGSize(width: 600, height: 600)
    static let minimumSize = CGSize(width: 260, height: 180)

    /// The text container's inset (left = right, top = bottom) in a view of `size`.
    static func insets(for size: CGSize, fontSize: Double) -> CGSize {
        var horizontal = max(28, size.width * 0.11)
        // About 70 characters: past that the margins grow instead of the line.
        let column = max(320, fontSize * 36)
        if size.width - 2 * horizontal > column {
            horizontal = (size.width - column) / 2
        }
        // Clear of the hidden title bar (28 pt) whatever the height.
        let vertical = max(44, min(size.height * 0.13, 120))
        return CGSize(width: horizontal.rounded(), height: vertical.rounded())
    }
}

/// ⌘E, the one key that opens and closes the editor.
nonisolated enum TaoFocusEditorKeys {
    static let keyCodeE: UInt16 = 14

    /// ⌘E and nothing else held. On a Latin layout the letter decides (so Dvorak's E is E and its
    /// full stop on QWERTY's E key is not); on a layout whose letters are not Latin (Cyrillic …) the
    /// physical key of QWERTY's E does, as macOS menus do.
    static func isToggle(modifiers: NSEvent.ModifierFlags, characters: String?, keyCode: UInt16) -> Bool {
        let flags = modifiers.intersection([.command, .shift, .option, .control])
        guard flags == .command else { return false }
        let typed = (characters ?? "").lowercased()
        if typed == "e" { return true }
        guard keyCode == keyCodeE, typed.unicodeScalars.count == 1, let scalar = typed.unicodeScalars.first else { return false }
        return !scalar.isASCII && CharacterSet.letters.contains(scalar)
    }

    static func isToggle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        return isToggle(
            modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask),
            characters: event.charactersIgnoringModifiers,
            keyCode: event.keyCode
        )
    }

    /// Esc with nothing held (and no IME composition running — the caller checks that).
    static func isEscape(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.keyCode == 53
            && event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty
    }
}

/// A selection carried between a composer and the editor, kept inside the text it belongs to.
nonisolated enum TaoFocusEditorSelection {
    static func clamp(_ range: NSRange, toLength length: Int) -> NSRange {
        guard range.location != NSNotFound else { return NSRange(location: length, length: 0) }
        let location = min(max(0, range.location), length)
        return NSRange(location: location, length: min(max(0, range.length), length - location))
    }
}

/// Text of the focus editor and its settings, en / ru / uk in `Localizable.xcstrings`.
enum TaoFocusEditorText {
    static var focusEditor: String { String(localized: "Focus Editor", comment: "Settings › Appearance section: the ⌘E editor window") }
    static var openInEditor: String { String(localized: "Open in Editor", comment: "Chat menu item: open the message field's text in the focus editor (⌘E)") }
    static var font: String { String(localized: "Font", comment: "Settings › Appearance › Focus Editor: the font family") }
    static var systemFont: String { String(localized: "System Font", comment: "Settings › Appearance › Focus Editor: the default font") }
    static var size: String { String(localized: "Size", comment: "Settings › Appearance › Focus Editor: the font size") }
    static var scheme: String { String(localized: "Scheme", comment: "Settings › Appearance › Focus Editor: Night / Day / Reverse / Auto") }
    static var points: String { String(localized: "pt", comment: "Unit after a font size in points") }
    static var sample: String {
        String(localized: "Sunday still works for dinner.", comment: "Settings › Appearance › Focus Editor: preview text")
    }
    static var footer: String {
        String(
            localized: "⌘E in a message field opens its text in a window of its own; ⌘E or Esc there puts it back. Auto follows the app's appearance, Reverse is its opposite.",
            comment: "Settings › Appearance › Focus Editor footer"
        )
    }
    static func windowTitle(_ chat: String) -> String {
        String(localized: "\(chat) — Editor", comment: "Window menu title of the focus editor of a chat")
    }
    static var threadWindowTitle: String {
        String(localized: "Thread — Editor", comment: "Window menu title of the focus editor of a thread reply")
    }
}

// MARK: - The store

/// The editor's settings and the app appearance Auto and Reverse depend on. Open editors and the
/// Settings preview read it, so a change applies to them at once.
@MainActor
@Observable
final class TaoFocusEditorStore {
    static let frameKey = "taos.focusEditor.frame"
    static let shared = TaoFocusEditorStore.makeShared()

    private(set) var settings: TaoFocusEditorSettings
    /// The app's effective appearance is dark (`NSApp.effectiveAppearance`, which the Mode of
    /// Settings › Appearance sets or leaves to the system).
    private(set) var appIsDark: Bool
    /// Nil keeps everything in memory only (tests, hermetic launches).
    @ObservationIgnored let defaults: UserDefaults?
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?

    init(defaults: UserDefaults?, initial: TaoFocusEditorSettings? = nil, appIsDark: Bool = false) {
        self.defaults = defaults
        self.settings = initial ?? defaults.map(TaoFocusEditorSettings.load(from:)) ?? TaoFocusEditorSettings()
        self.appIsDark = appIsDark
    }

    /// The same rule as `TaoThemeStore`: tests and demo launches never read or write the stored
    /// choice and start from the launch arguments alone (`-taos.focusEditor.scheme night`).
    private static func makeShared() -> TaoFocusEditorStore {
        let environment = ProcessInfo.processInfo.environment
        let flags = UserDefaults.standard
        var hermetic = environment["XCTestConfigurationFilePath"] != nil || environment["TAOS_HERMETIC"] == "1"
            || flags.bool(forKey: "TaoSTestHost") || flags.bool(forKey: "TaoSHermetic")
        #if DEBUG
        if flags.bool(forKey: "TaoSDemoMode") || flags.bool(forKey: "TaoSSelfTest") {
            hermetic = true
        }
        #endif
        let store: TaoFocusEditorStore
        if hermetic {
            let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            store = TaoFocusEditorStore(defaults: nil, initial: TaoFocusEditorSettings.load { arguments[$0] })
        } else {
            store = TaoFocusEditorStore(defaults: .standard)
        }
        store.watchAppAppearance()
        return store
    }

    /// Whether the editor is dark right now.
    var isDark: Bool { settings.scheme.isDark(appIsDark: appIsDark) }

    func setFontFamily(_ family: String?) {
        let family = family?.nilIfEmpty
        guard settings.fontFamily != family else { return }
        settings.fontFamily = family
        persist()
    }

    /// Ignores anything that is not a font size (zero, negative, not finite).
    func setFontSize(_ size: Double) {
        guard let size = TaoFocusEditorSettings.sanitizedSize(size), settings.fontSize != size else { return }
        settings.fontSize = size
        persist()
    }

    func setScheme(_ scheme: TaoFocusEditorScheme) {
        guard settings.scheme != scheme else { return }
        settings.scheme = scheme
        persist()
    }

    func setAppIsDark(_ dark: Bool) {
        guard appIsDark != dark else { return }
        appIsDark = dark
    }

    /// Follows `NSApp.effectiveAppearance` from now on (the Mode setting, the system's switch).
    func watchAppAppearance() {
        guard appearanceObservation == nil else { return }
        let app = NSApplication.shared
        setAppIsDark(Self.isDark(app.effectiveAppearance))
        appearanceObservation = app.observe(\.effectiveAppearance, options: [.new]) { [weak self] app, _ in
            let dark = Self.isDark(app.effectiveAppearance)
            Task { @MainActor in self?.setAppIsDark(dark) }
        }
    }

    nonisolated static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    private func persist() {
        guard let defaults else { return }
        settings.save(to: defaults)
    }

    // MARK: The window's frame (the last one closed or moved; every editor opens there)

    var savedFrame: NSRect? {
        guard let text = defaults?.string(forKey: Self.frameKey) else { return nil }
        let frame = NSRectFromString(text)
        return frame.width >= TaoFocusEditorLayout.minimumSize.width
            && frame.height >= TaoFocusEditorLayout.minimumSize.height ? frame : nil
    }

    func saveFrame(_ frame: NSRect) {
        defaults?.set(NSStringFromRect(frame), forKey: Self.frameKey)
    }
}

// MARK: - The model's side

extension TaoClientModel {
    /// The text of the composer `target` names: the chat's draft, or the thread reply's.
    func composerText(for target: TaoComposerTarget) -> String {
        switch target {
        case .chat(let contactID): return composer(for: contactID).text
        case .thread(let rootID): return threadComposer(for: rootID).text
        }
    }

    func setComposerText(_ text: String, for target: TaoComposerTarget) {
        switch target {
        case .chat(let contactID): setDraftText(text, for: contactID)
        case .thread(let rootID): setThreadDraftText(text, for: rootID)
        }
    }
}

// MARK: - The controller

/// Opens, finds and closes the editors: one per composer (a chat's, a thread's), held here. It also
/// owns the ⌘E / Esc key monitor, which sees the key before the menu bar and any view does.
@MainActor
final class TaoFocusEditorController: NSObject, NSWindowDelegate {
    static let shared = TaoFocusEditorController()

    /// How an editor went away: ⌘E or Esc go back to the composer; ⌘W, the close button or the app
    /// quitting only close (the text is in the draft either way).
    enum CloseReason {
        case returnToComposer
        case close
    }

    private final class Session {
        let target: TaoComposerTarget
        weak var model: TaoClientModel?
        /// The window ⌘E came from: the one to come back to.
        weak var sourceWindow: NSWindow?
        let window: TaoFocusEditorWindow
        let editor: TaoFocusEditorView
        var reason: CloseReason = .close

        init(target: TaoComposerTarget, model: TaoClientModel, sourceWindow: NSWindow?, window: TaoFocusEditorWindow, editor: TaoFocusEditorView) {
            self.target = target
            self.model = model
            self.sourceWindow = sourceWindow
            self.window = window
            self.editor = editor
        }
    }

    private var sessions: [TaoComposerTarget: Session] = [:]
    /// The selection a composer takes when it is next drawn, set only on the way back (⌘E / Esc).
    private var pendingSelections: [TaoComposerTarget: NSRange] = [:]
    private var monitor: Any?

    var store: TaoFocusEditorStore = .shared

    // MARK: Queries

    func isOpen(_ target: TaoComposerTarget) -> Bool { sessions[target] != nil }

    func window(for target: TaoComposerTarget) -> NSWindow? { sessions[target]?.window }

    func textView(for target: TaoComposerTarget) -> NSTextView? { sessions[target]?.editor.textView }

    var openTargets: [TaoComposerTarget] { Array(sessions.keys) }

    /// The selection the composer of `target` should take now, once.
    func takePendingSelection(for target: TaoComposerTarget) -> NSRange? {
        pendingSelections.removeValue(forKey: target)
    }

    // MARK: Opening

    /// The editor of `target` with the composer's text, the caret at `selection` (the end when nil).
    /// When it is open already it comes to the front instead.
    func open(
        model: TaoClientModel,
        target: TaoComposerTarget,
        title: String,
        selection: NSRange?,
        source: NSTextView?
    ) {
        installKeyMonitor()
        if let session = sessions[target] {
            session.window.makeKeyAndOrderFront(nil)
            session.window.makeFirstResponder(session.editor.textView)
            return
        }
        pendingSelections[target] = nil
        store.watchAppAppearance()

        let window = TaoFocusEditorWindow(
            contentRect: NSRect(origin: .zero, size: TaoFocusEditorLayout.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.minSize = TaoFocusEditorLayout.minimumSize
        window.collectionBehavior.insert(.fullScreenPrimary)
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
        window.identifier = NSUserInterfaceItemIdentifier("tao-focus-editor")

        let editor = TaoFocusEditorView(model: model, target: target, store: store)
        window.contentView = editor
        if let source {
            editor.adoptTextChecking(from: source)
        }
        editor.loadText(selection: selection)

        let sourceWindow = source?.window ?? NSApp.keyWindow
        window.setFrame(initialFrame(near: sourceWindow), display: false)
        window.delegate = self
        sessions[target] = Session(target: target, model: model, sourceWindow: sourceWindow, window: window, editor: editor)

        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor.textView)
        editor.textView.scrollRangeToVisible(editor.textView.selectedRange())
    }

    /// Chat › Open in Editor: the composer that has the keys, else the open chat's.
    func openFromMenu(model: TaoClientModel) {
        if let textView = NSApp.keyWindow?.firstResponder as? MessageTextView, let open = textView.onOpenFocusEditor {
            open(textView)
            return
        }
        guard let contact = model.activeChatContact else { return }
        open(
            model: model,
            target: .chat(contact.id),
            title: TaoFocusEditorText.windowTitle(contact.displayName),
            selection: nil,
            source: nil
        )
    }

    // MARK: Closing

    /// ⌘E / Esc: closes the editor and goes back to its composer — the chat it came from is selected
    /// again if the user went elsewhere, its window comes forward and the caret is where it was here.
    func returnToComposer(_ target: TaoComposerTarget) {
        guard let session = sessions[target] else { return }
        session.reason = .returnToComposer
        session.window.close()
    }

    /// Closes without going anywhere (the text stays in the draft).
    func close(_ target: TaoComposerTarget) {
        sessions[target]?.window.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? TaoFocusEditorWindow,
              let session = sessions.values.first(where: { $0.window === window }) else { return }
        sessions[session.target] = nil
        store.saveFrame(window.frame)
        session.editor.finish()
        guard session.reason == .returnToComposer, let model = session.model else { return }
        let length = (model.composerText(for: session.target) as NSString).length
        pendingSelections[session.target] = TaoFocusEditorSelection.clamp(session.editor.textView.selectedRange(), toLength: length)
        let target = session.target
        let sourceWindow = session.sourceWindow
        // After the window has gone, so that the composer's window becomes key, not this one again.
        DispatchQueue.main.async { [weak self] in
            self?.focusComposer(target, model: model, sourceWindow: sourceWindow)
        }
        // A composer that never redraws (its chat is gone) must not take this selection much later,
        // in the middle of other typing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.pendingSelections[target] = nil
        }
    }

    func windowDidMove(_ notification: Notification) {
        saveFrame(of: notification)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        saveFrame(of: notification)
    }

    private func saveFrame(of notification: Notification) {
        guard let window = notification.object as? NSWindow, window.isVisible,
              !window.styleMask.contains(.fullScreen) else { return }
        store.saveFrame(window.frame)
    }

    private func focusComposer(_ target: TaoComposerTarget, model: TaoClientModel, sourceWindow: NSWindow?) {
        switch target {
        case .chat(let contactID):
            guard model.contacts.contains(where: { $0.id == contactID }) else { return }
            if model.activeChatContact?.id != contactID {
                // The same door a click in the chat list opens; it focuses the composer too.
                model.commitRosterSelection(contactID: contactID)
            } else {
                model.focusComposer()
            }
            let window = sourceWindow.flatMap { $0.isVisible && Self.isMainWindow($0) ? $0 : nil }
                ?? NSApp.windows.first { Self.isMainWindow($0) && $0.isVisible }
            window?.makeKeyAndOrderFront(nil)
        case .thread(let rootID):
            let window: NSWindow?
            if model.detachedThreadRootMessageID == rootID {
                window = NSApp.windows.first { $0.identifier?.rawValue.hasPrefix(TaoWindowIdentifiers.thread) == true && $0.isVisible }
            } else if model.selectedThreadRootMessageID == rootID {
                window = sourceWindow.flatMap { $0.isVisible ? $0 : nil }
                    ?? NSApp.windows.first { Self.isMainWindow($0) && $0.isVisible }
            } else {
                // The thread is not open anywhere: its draft keeps the text until it is.
                pendingSelections[target] = nil
                return
            }
            model.threadComposerFocusRequest += 1
            window?.makeKeyAndOrderFront(nil)
        }
    }

    private static func isMainWindow(_ window: NSWindow) -> Bool {
        guard let id = window.identifier?.rawValue else { return false }
        return id == TaoWindowIdentifiers.main || id.hasPrefix(TaoWindowIdentifiers.main + "-")
    }

    /// The last frame an editor had (cascaded off another open editor), else the default size in
    /// the middle of the window ⌘E came from; always on a screen that exists now.
    private func initialFrame(near window: NSWindow?) -> NSRect {
        var frame: NSRect
        if let saved = store.savedFrame,
           NSScreen.screens.contains(where: { $0.visibleFrame.intersects(saved) }) {
            frame = saved
        } else {
            let size = TaoFocusEditorLayout.defaultSize
            let around = window?.frame ?? NSScreen.main?.visibleFrame ?? NSRect(origin: .zero, size: size)
            frame = NSRect(x: around.midX - size.width / 2, y: around.midY - size.height / 2, width: size.width, height: size.height)
        }
        let others = sessions.values.map(\.window.frame)
        while others.contains(where: { abs($0.minX - frame.minX) < 4 && abs($0.maxY - frame.maxY) < 4 }) {
            frame = frame.offsetBy(dx: 24, dy: -24)
        }
        if let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(frame) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            frame.size.width = min(frame.width, visible.width)
            frame.size.height = min(frame.height, visible.height)
            frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        }
        return frame
    }

    // MARK: Keys

    /// ⌘E in a composer opens its editor; ⌘E or Esc in an editor goes back. A local monitor sees the
    /// key before the menu bar and any view, so the order of key-equivalent dispatch never matters.
    /// (Before the editor ⌘E was bound to nothing in TaoS: there is no Find menu, and a text view's
    /// key bindings have no ⌘E. Elsewhere it is Chat › Open in Editor now.)
    func installKeyMonitor() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handleKeyDown(event) ?? false }
            return consumed ? nil : event
        }
    }

    /// True when the key was ⌘E or Esc for an editor, and is consumed. Internal for the tests.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard let window = event.window else { return false }
        if let session = sessions.values.first(where: { $0.window === window }) {
            if TaoFocusEditorKeys.isToggle(event) {
                // A held ⌘E opened this window; its repeats must not close it again.
                if !event.isARepeat { returnToComposer(session.target) }
                return true
            }
            if TaoFocusEditorKeys.isEscape(event), !session.editor.textView.hasMarkedText() {
                returnToComposer(session.target)
                return true
            }
            return false
        }
        guard TaoFocusEditorKeys.isToggle(event), window.attachedSheet == nil,
              let textView = window.firstResponder as? MessageTextView,
              let open = textView.onOpenFocusEditor else { return false }
        if !event.isARepeat { open(textView) }
        return true
    }
}

// MARK: - The window and its view

/// A titled window with its title bar hidden (full-size content, transparent, no buttons): it moves
/// by the strip at its top, resizes by its edges and goes full screen; ⌘W still closes it.
final class TaoFocusEditorWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// File › Close (⌘W) asks the close button, which is hidden here; close all the same.
    override func performClose(_ sender: Any?) {
        if let delegate, delegate.windowShouldClose?(self) == false { return }
        close()
    }
}

/// The editor's text view: plain text, the app's usual editing (undo, spelling, IME, services).
final class TaoFocusEditorTextView: NSTextView {}

/// The page: a scroll view with the text, drawn in the editor's scheme. It reads the draft and the
/// settings through Observation, so a draft changed elsewhere (the composer, a send) and a setting
/// changed in Settings show here at once.
final class TaoFocusEditorView: NSView, NSTextViewDelegate {
    let scrollView = NSScrollView()
    let textView: TaoFocusEditorTextView
    let target: TaoComposerTarget
    private weak var model: TaoClientModel?
    private let store: TaoFocusEditorStore
    private var isFinished = false
    /// True while this view writes the draft, so the change it causes is not read back into it.
    private var isWritingDraft = false
    private var contrastObserver: (any NSObjectProtocol)?
    private(set) var palette: TaoFocusEditorPalette?
    private(set) var isDark = false

    init(model: TaoClientModel, target: TaoComposerTarget, store: TaoFocusEditorStore) {
        self.model = model
        self.target = target
        self.store = store
        let size = TaoFocusEditorLayout.defaultSize
        textView = TaoFocusEditorTextView(frame: NSRect(origin: .zero, size: size))
        super.init(frame: NSRect(origin: .zero, size: size))

        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        // The page runs under the hidden title bar; the text's own inset keeps clear of it.
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets()

        textView.minSize = NSSize(width: 0, height: size.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFontPanel = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.drawsBackground = true
        textView.delegate = self
        scrollView.documentView = textView
        addSubview(scrollView)

        applyStyle()
        observeStyle()
        observeDraft()
        contrastObserver = NotificationCenter.default.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyStyle() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Spelling, grammar and substitutions as the composer had them (Edit › Spelling and Grammar,
    /// Substitutions), so the editor checks what the field checked.
    func adoptTextChecking(from source: NSTextView) {
        textView.isContinuousSpellCheckingEnabled = source.isContinuousSpellCheckingEnabled
        textView.isGrammarCheckingEnabled = source.isGrammarCheckingEnabled
        textView.isAutomaticSpellingCorrectionEnabled = source.isAutomaticSpellingCorrectionEnabled
        textView.isAutomaticQuoteSubstitutionEnabled = source.isAutomaticQuoteSubstitutionEnabled
        textView.isAutomaticDashSubstitutionEnabled = source.isAutomaticDashSubstitutionEnabled
        textView.isAutomaticTextReplacementEnabled = source.isAutomaticTextReplacementEnabled
        textView.smartInsertDeleteEnabled = source.smartInsertDeleteEnabled
    }

    /// The draft as it is now, the caret at `selection` (the end of the text when nil).
    func loadText(selection: NSRange?) {
        let text = model?.composerText(for: target) ?? ""
        textView.string = text
        applyTextAttributes()
        textView.undoManager?.removeAllActions()
        let length = (text as NSString).length
        let range = selection.map { TaoFocusEditorSelection.clamp($0, toLength: length) } ?? NSRange(location: length, length: 0)
        textView.setSelectedRange(range)
    }

    /// The window is going: write the text one last time and stop following the model.
    func finish() {
        guard !isFinished else { return }
        writeDraft()
        isFinished = true
        if let contrastObserver {
            NotificationCenter.default.removeObserver(contrastObserver)
        }
        contrastObserver = nil
    }

    // MARK: Text ⇄ draft

    func textDidChange(_ notification: Notification) {
        writeDraft()
    }

    private func writeDraft() {
        guard !isFinished, let model else { return }
        isWritingDraft = true
        model.setComposerText(textView.string, for: target)
        isWritingDraft = false
    }

    /// Follows the draft: a send from the composer empties it, typing there shows here.
    private func observeDraft() {
        guard !isFinished, let model else { return }
        let target = target
        withObservationTracking {
            _ = model.composerText(for: target)
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.isFinished else { return }
                    self.syncFromDraft()
                    self.observeDraft()
                }
            }
        }
    }

    private func syncFromDraft() {
        guard !isWritingDraft, let model else { return }
        let text = model.composerText(for: target)
        // An equal write would reset the caret and the undo stack; and never under an IME composition.
        guard textView.string != text, !textView.hasMarkedText() else { return }
        let selection = textView.selectedRange()
        textView.string = text
        applyTextAttributes()
        textView.setSelectedRange(TaoFocusEditorSelection.clamp(selection, toLength: (text as NSString).length))
    }

    // MARK: Style

    private func observeStyle() {
        guard !isFinished else { return }
        let store = store
        withObservationTracking {
            _ = store.settings
            _ = store.isDark
            _ = TaoThemeStore.shared.tokens.themeID
            _ = TaoThemeStore.shared.settings
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.isFinished else { return }
                    self.applyStyle()
                    self.observeStyle()
                }
            }
        }
    }

    /// Font, colours and the window's appearance from the settings and the active theme.
    func applyStyle() {
        isDark = store.isDark
        let palette = TaoFocusEditorPalette.make(
            store: TaoThemeStore.shared,
            dark: isDark,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        )
        self.palette = palette
        let background = NSColor(taoRGB: palette.background)
        // The window's own appearance: the spelling marks, the menus, the IME candidates and the
        // scroller match the page rather than the app.
        appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        window?.appearance = appearance
        window?.backgroundColor = background
        textView.backgroundColor = background
        textView.insertionPointColor = NSColor(taoRGB: palette.caret)
        textView.selectedTextAttributes = [.backgroundColor: NSColor(taoRGB: palette.selection)]
        applyTextAttributes()
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        window.appearance = appearance
        if let palette {
            window.backgroundColor = NSColor(taoRGB: palette.background)
        }
    }

    private func applyTextAttributes() {
        let font = store.settings.font
        let color = NSColor(taoRGB: palette?.text ?? .black)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = (font.pointSize * TaoFocusEditorLayout.lineSpacingRatio).rounded()
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        textView.font = font
        textView.textColor = color
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = attributes
        if let storage = textView.textStorage, storage.length > 0, !textView.hasMarkedText() {
            storage.beginEditing()
            storage.addAttributes(attributes, range: NSRange(location: 0, length: storage.length))
            storage.endEditing()
        }
        updateInsets()
    }

    override func layout() {
        super.layout()
        updateInsets()
    }

    private func updateInsets() {
        let inset = TaoFocusEditorLayout.insets(for: scrollView.contentSize, fontSize: store.settings.fontSize)
        if textView.textContainerInset != inset {
            textView.textContainerInset = inset
        }
    }
}

extension NSColor {
    /// An opaque sRGB colour.
    convenience init(taoRGB rgb: TaoRGB) {
        self.init(srgbRed: CGFloat(rgb.red) / 255, green: CGFloat(rgb.green) / 255, blue: CGFloat(rgb.blue) / 255, alpha: 1)
    }
}

// MARK: - Settings › Appearance › Focus Editor

/// Font (any installed family), size (any number above zero) and scheme, with a preview in the
/// editor's own colours.
struct TaoFocusEditorSettingsSection: View {
    private var store: TaoFocusEditorStore { TaoFocusEditorStore.shared }
    @State private var families: [String] = []

    var body: some View {
        Section {
            Picker(TaoFocusEditorText.font, selection: Binding(
                get: { store.settings.fontFamily ?? "" },
                set: { store.setFontFamily($0) }
            )) {
                Text(TaoFocusEditorText.systemFont).tag("")
                Divider()
                ForEach(familyOptions, id: \.self) { family in
                    Text(verbatim: family).tag(family)
                }
            }

            LabeledContent(TaoFocusEditorText.size) {
                HStack(spacing: TaoUIMetrics.space[2]) {
                    TextField(TaoFocusEditorText.size, value: Binding(
                        get: { store.settings.fontSize },
                        set: { store.setFontSize($0) }
                    ), format: .number.precision(.fractionLength(0...2)))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 72)
                    Text(TaoFocusEditorText.points)
                        .foregroundStyle(.secondary)
                    Stepper(TaoFocusEditorText.size) {
                        let size = store.settings.fontSize
                        store.setFontSize(size < 1 ? min(1, size * 2) : size.rounded(.down) + 1)
                    } onDecrement: {
                        let size = store.settings.fontSize
                        // Down by a point to 1 pt, then by halves: never to zero.
                        store.setFontSize(size > 1 ? max(1, size.rounded(.up) - 1) : size / 2)
                    }
                    .labelsHidden()
                }
            }

            Picker(TaoFocusEditorText.scheme, selection: Binding(
                get: { store.settings.scheme },
                set: { store.setScheme($0) }
            )) {
                ForEach(TaoFocusEditorScheme.allCases) { scheme in
                    Text(scheme.title).tag(scheme)
                }
            }
            .pickerStyle(.segmented)

            TaoFocusEditorPreview(store: store)
        } header: {
            Text(TaoFocusEditorText.focusEditor)
        } footer: {
            Text(TaoFocusEditorText.footer)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .task {
            store.watchAppAppearance()
            families = NSFontManager.shared.availableFontFamilies
                .filter { !$0.hasPrefix(".") }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
    }

    /// The installed families, and the chosen one even when it is not installed (any more).
    private var familyOptions: [String] {
        guard let chosen = store.settings.fontFamily, !families.contains(chosen) else { return families }
        return [chosen] + families
    }
}

/// A line of text as the editor would draw it: its page, its text, its caret.
private struct TaoFocusEditorPreview: View {
    let store: TaoFocusEditorStore

    var body: some View {
        let palette = TaoFocusEditorPalette.make(store: TaoThemeStore.shared, dark: store.isDark, increaseContrast: false)
        // Real size up to a point; a 200 pt setting still previews as a line, not one letter.
        let size = min(store.settings.fontSize, 30)
        HStack(alignment: .center, spacing: 1) {
            Text(TaoFocusEditorText.sample)
                .font(Font(Self.font(family: store.settings.fontFamily, size: size)))
                .foregroundStyle(Color(taoRGB: palette.text))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            Rectangle()
                .fill(Color(taoRGB: palette.caret))
                .frame(width: 1.5, height: size * 1.25)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(taoRGB: palette.background))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.secondary.opacity(0.3), lineWidth: 0.5)
        )
        .accessibilityHidden(true)
    }

    private static func font(family: String?, size: Double) -> NSFont {
        var settings = TaoFocusEditorSettings()
        settings.fontFamily = family
        settings.fontSize = size
        return settings.font
    }
}
