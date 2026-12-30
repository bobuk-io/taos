//
//  TaoFocusEditorTests.swift
//  TaoSTests
//
//  docs/client-ui.md §4.10.1 "Focus editor": the scheme each setting resolves to, the settings kept
//  on the device, the colours taken from the active theme, ⌘E itself, and the text's round trip —
//  composer → editor → composer — for the chat that opened it, whichever way the window closes.
//

import AppKit
import Foundation
import Testing
@testable import TaoS

struct TaoFocusEditorSchemeTests {
    /// Auto follows the app, Reverse is its opposite, Night and Day ignore it.
    @Test(arguments: [
        (TaoFocusEditorScheme.auto, false, false),
        (.auto, true, true),
        (.reverse, false, true),
        (.reverse, true, false),
        (.night, false, true),
        (.night, true, true),
        (.day, false, false),
        (.day, true, false),
    ])
    func resolves(scheme: TaoFocusEditorScheme, appIsDark: Bool, editorIsDark: Bool) {
        #expect(scheme.isDark(appIsDark: appIsDark) == editorIsDark)
    }

    /// …and the store follows a change of the app's appearance live.
    @MainActor
    @Test func theStoreFollowsTheApp() {
        let store = TaoFocusEditorStore(defaults: nil, initial: TaoFocusEditorSettings(scheme: .reverse), appIsDark: false)
        #expect(store.isDark)
        store.setAppIsDark(true)
        #expect(!store.isDark)
        store.setScheme(.auto)
        #expect(store.isDark)
        store.setScheme(.day)
        #expect(!store.isDark)
    }

    @Test func darknessOfAnAppearance() {
        #expect(TaoFocusEditorStore.isDark(NSAppearance(named: .darkAqua)!))
        #expect(!TaoFocusEditorStore.isDark(NSAppearance(named: .aqua)!))
    }
}

@MainActor
struct TaoFocusEditorSettingsTests {
    private func freshDefaults() -> (UserDefaults, String) {
        let name = "taos.tests.focusEditor.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test func defaultsAreTheSystemFontAt17AndAuto() {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = TaoFocusEditorStore(defaults: defaults)
        #expect(store.settings == TaoFocusEditorSettings(fontFamily: nil, fontSize: 17, scheme: .auto))
        #expect(store.settings.font.familyName == NSFont.systemFont(ofSize: 17).familyName)
        #expect(store.settings.font.pointSize == 17)
    }

    @Test func theChoicePersistsOnTheDevice() {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = TaoFocusEditorStore(defaults: defaults)
        store.setFontFamily("Georgia")
        store.setFontSize(64.5)
        store.setScheme(.reverse)
        #expect(defaults.string(forKey: "taos.focusEditor.fontFamily") == "Georgia")
        #expect(defaults.double(forKey: "taos.focusEditor.fontSize") == 64.5)
        #expect(defaults.string(forKey: "taos.focusEditor.scheme") == "reverse")

        let reopened = TaoFocusEditorStore(defaults: defaults)
        #expect(reopened.settings == TaoFocusEditorSettings(fontFamily: "Georgia", fontSize: 64.5, scheme: .reverse))
        #expect(reopened.settings.font.familyName == "Georgia")
        #expect(reopened.settings.font.pointSize == 64.5)

        // Back to the system font: the key goes.
        reopened.setFontFamily(nil)
        #expect(defaults.object(forKey: "taos.focusEditor.fontFamily") == nil)
        #expect(TaoFocusEditorStore(defaults: defaults).settings.fontFamily == nil)
    }

    /// No limits on the size but "above zero": huge and tiny are kept, nonsense is not.
    @Test func anySizeAboveZero() {
        let (defaults, name) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = TaoFocusEditorStore(defaults: defaults)
        store.setFontSize(1000)
        #expect(store.settings.fontSize == 1000)
        store.setFontSize(0.01)
        #expect(store.settings.fontSize == 0.01)
        for nonsense: Double in [0, -3, .nan, .infinity, -.infinity] {
            store.setFontSize(nonsense)
            #expect(store.settings.fontSize == 0.01)
        }
        defaults.set(-5.0, forKey: "taos.focusEditor.fontSize")
        defaults.set("sepia", forKey: "taos.focusEditor.scheme")
        #expect(TaoFocusEditorStore(defaults: defaults).settings == TaoFocusEditorSettings())
    }

    /// A family that is not installed draws in the system font rather than failing.
    @Test func aMissingFamilyFallsBackToTheSystemFont() {
        let settings = TaoFocusEditorSettings(fontFamily: "No Such Font Family 42", fontSize: 20)
        #expect(settings.font.familyName == NSFont.systemFont(ofSize: 20).familyName)
    }

    /// Screenshots pass the settings as launch arguments, which arrive as strings.
    @Test func launchArgumentsAreStrings() {
        let arguments: [String: Any] = [
            "taos.focusEditor.fontFamily": "Menlo",
            "taos.focusEditor.fontSize": "48",
            "taos.focusEditor.scheme": "Night",
        ]
        let settings = TaoFocusEditorSettings.load { arguments[$0] }
        #expect(settings == TaoFocusEditorSettings(fontFamily: "Menlo", fontSize: 48, scheme: .night))
    }
}

struct TaoFocusEditorPaletteTests {
    private let catalog = TaoThemeCatalog.bundled

    /// The house theme: Sumi & Pine paper/obsidian, sumi ink and deep-pine caret.
    @Test func theHouseThemeUsesItsOwnTokens() {
        let house = catalog.theme(id: "taos")
        let day = TaoFocusEditorPalette.make(theme: house, darkVariantID: nil, dark: false, increaseContrast: false)
        let night = TaoFocusEditorPalette.make(theme: house, darkVariantID: nil, dark: true, increaseContrast: false)
        #expect(day.background == TaoRGB(hex: "#f6f4ef"))
        #expect(day.text == TaoRGB(hex: "#191b1a"))
        #expect(day.caret == TaoRGB(hex: "#1f4f3c"))
        #expect(night.background == TaoRGB(hex: "#111312"))
        #expect(night.text == TaoRGB(hex: "#eef0ec"))
        #expect(night.caret == TaoRGB(hex: "#89c4a8"))
    }

    /// Day is the theme's light variant, Night its chosen dark one; the text and caret read.
    @Test func dayIsTheLightVariantNightTheChosenDarkOne() throws {
        let catppuccin = catalog.theme(id: "catppuccin")
        let day = TaoFocusEditorPalette.make(theme: catppuccin, darkVariantID: "macchiato", dark: false, increaseContrast: false)
        let night = TaoFocusEditorPalette.make(theme: catppuccin, darkVariantID: "macchiato", dark: true, increaseContrast: false)
        let mocha = TaoFocusEditorPalette.make(theme: catppuccin, darkVariantID: nil, dark: true, increaseContrast: false)
        #expect(day.background == TaoRGB(hex: "#eff1f5"))
        #expect(night.background == TaoRGB(hex: "#24273a"))
        #expect(mocha.background == TaoRGB(hex: "#1e1e2e"))
        for palette in [day, night, mocha] {
            #expect(palette.text.contrast(with: palette.background) >= 4.5)
            #expect(palette.caret.contrast(with: palette.background) >= 3)
            #expect(palette.selection != palette.background)
        }
    }

    /// The column: margins of about a tenth, a line no longer than ~70 characters, clear of the
    /// hidden title bar.
    @Test func theTextColumn() {
        let small = TaoFocusEditorLayout.insets(for: CGSize(width: 600, height: 600), fontSize: 17)
        #expect(small.width == 66)
        #expect(small.height == 78)
        let wide = TaoFocusEditorLayout.insets(for: CGSize(width: 2000, height: 1000), fontSize: 17)
        #expect(2000 - 2 * wide.width == 612)
        let tiny = TaoFocusEditorLayout.insets(for: CGSize(width: 200, height: 120), fontSize: 17)
        #expect(tiny.width == 28 && tiny.height == 44)
    }
}

struct TaoFocusEditorKeyTests {
    @Test func commandEOpensAndCloses() {
        #expect(TaoFocusEditorKeys.isToggle(modifiers: .command, characters: "e", keyCode: 14))
        // Caps Lock is not a modifier that matters.
        #expect(TaoFocusEditorKeys.isToggle(modifiers: [.command, .capsLock], characters: "E", keyCode: 14))
        // Russian / Ukrainian layouts: the letter on that key is «у», the key is E's.
        #expect(TaoFocusEditorKeys.isToggle(modifiers: .command, characters: "у", keyCode: 14))
        // Dvorak: E is elsewhere, and the key QWERTY calls E types a full stop.
        #expect(TaoFocusEditorKeys.isToggle(modifiers: .command, characters: "e", keyCode: 2))
        #expect(!TaoFocusEditorKeys.isToggle(modifiers: .command, characters: ".", keyCode: 14))
        #expect(!TaoFocusEditorKeys.isToggle(modifiers: .command, characters: "r", keyCode: 14))
        // Anything else held is another shortcut.
        #expect(!TaoFocusEditorKeys.isToggle(modifiers: [.command, .shift], characters: "e", keyCode: 14))
        #expect(!TaoFocusEditorKeys.isToggle(modifiers: [.command, .option], characters: "e", keyCode: 14))
        #expect(!TaoFocusEditorKeys.isToggle(modifiers: [], characters: "e", keyCode: 14))
    }

    @Test func aSelectionStaysInsideItsText() {
        #expect(TaoFocusEditorSelection.clamp(NSRange(location: 3, length: 2), toLength: 10) == NSRange(location: 3, length: 2))
        #expect(TaoFocusEditorSelection.clamp(NSRange(location: 8, length: 5), toLength: 10) == NSRange(location: 8, length: 2))
        #expect(TaoFocusEditorSelection.clamp(NSRange(location: 40, length: 0), toLength: 10) == NSRange(location: 10, length: 0))
        #expect(TaoFocusEditorSelection.clamp(NSRange(location: NSNotFound, length: 0), toLength: 4) == NSRange(location: 4, length: 0))
    }
}

// MARK: - The round trip

@MainActor
@Suite(.serialized)
struct TaoFocusEditorRoundTripTests {
    private static let momID = "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"
    private static let dadID = "P2SH5ScqLBawmij6Gp7B4o31sQRwz0WV6WyYDahiNug"

    private var controller: TaoFocusEditorController { .shared }

    private func makeModel() -> TaoClientModel {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID), .init("Dad", Self.dadID)],
            messages: [
                .init(contactID: Self.momID, text: "Dinner on Sunday?", secondsAgo: 300, clientMessageID: "mom-root"),
                .init(contactID: Self.dadID, text: "On my way", isOutgoing: true, secondsAgo: 150, clientMessageID: "dad-mine"),
            ]
        )
        model.commitRosterSelection(contactID: Self.momID)
        return model
    }

    /// Lets the main queue run: the editor reads the draft back and focuses the composer there.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(80))
    }

    private func closeAll() {
        for target in controller.openTargets { controller.close(target) }
    }

    /// The text, the caret and the selection come along; typing lands in the draft as it happens.
    @Test func opensWithTheComposersTextAndMirrorsTyping() async throws {
        defer { closeAll() }
        let model = makeModel()
        model.setDraftText("Hello there", for: Self.momID)
        controller.open(model: model, target: .chat(Self.momID), title: "Mom — Editor", selection: NSRange(location: 6, length: 5), source: nil)

        let textView = try #require(controller.textView(for: .chat(Self.momID)))
        #expect(textView.string == "Hello there")
        #expect(textView.selectedRange() == NSRange(location: 6, length: 5))
        #expect(textView.isRichText == false)
        #expect(textView.allowsUndo)

        textView.insertText("Mom", replacementRange: textView.selectedRange())
        #expect(model.composer(for: Self.momID).text == "Hello Mom")
        #expect(model.composer(for: Self.dadID).text.isEmpty)
    }

    /// ⌘E goes back: the editor closes, the draft holds what was written, the composer gets the
    /// caret — and that chat is selected again although the user went to another one meanwhile.
    @Test func commandEPutsTheTextBackIntoTheChatThatOpenedIt() async throws {
        defer { closeAll() }
        let model = makeModel()
        model.setDraftText("Draft", for: Self.momID)
        controller.open(model: model, target: .chat(Self.momID), title: "Mom — Editor", selection: nil, source: nil)
        let window = try #require(controller.window(for: .chat(Self.momID)))
        let textView = try #require(controller.textView(for: .chat(Self.momID)))
        #expect(textView.selectedRange() == NSRange(location: 5, length: 0))
        textView.insertText(" for Sunday dinner", replacementRange: textView.selectedRange())
        textView.setSelectedRange(NSRange(location: 0, length: 5))

        model.commitRosterSelection(contactID: Self.dadID)
        model.setDraftText("Dad's own", for: Self.dadID)
        let focusBefore = model.composerFocusRequest

        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "e",
            charactersIgnoringModifiers: "e", isARepeat: false, keyCode: 14
        ))
        #expect(event.window === window)
        #expect(controller.handleKeyDown(event))

        #expect(!controller.isOpen(.chat(Self.momID)))
        #expect(!window.isVisible)
        #expect(model.composer(for: Self.momID).text == "Draft for Sunday dinner")
        #expect(model.composer(for: Self.dadID).text == "Dad's own")
        #expect(controller.takePendingSelection(for: .chat(Self.momID)) == NSRange(location: 0, length: 5))

        await settle()
        #expect(model.selectedContactID == Self.momID)
        #expect(model.composerFocusRequest > focusBefore)
    }

    /// ⌘W (File › Close, the hidden close button's action) keeps the text too, and goes nowhere.
    @Test func commandWKeepsTheText() async throws {
        let model = makeModel()
        controller.open(model: model, target: .chat(Self.momID), title: "Mom — Editor", selection: nil, source: nil)
        let window = try #require(controller.window(for: .chat(Self.momID)))
        let textView = try #require(controller.textView(for: .chat(Self.momID)))
        textView.insertText("Written in the editor", replacementRange: textView.selectedRange())
        model.commitRosterSelection(contactID: Self.dadID)

        window.performClose(nil)

        #expect(!controller.isOpen(.chat(Self.momID)))
        #expect(model.composer(for: Self.momID).text == "Written in the editor")
        #expect(controller.takePendingSelection(for: .chat(Self.momID)) == nil)
        await settle()
        #expect(model.selectedContactID == Self.dadID)
    }

    /// Esc is ⌘E's twin; a composer's ⌘E opens the editor, and one chat has one editor.
    @Test func escapeReturnsAndCommandEInAComposerOpensOnce() async throws {
        defer { closeAll() }
        let model = makeModel()
        model.setDraftText("Hi", for: Self.momID)

        // A window whose first responder is a composer that can open the editor.
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        defer { host.close() }
        let composer = MessageTextView(frame: host.contentView!.bounds)
        composer.composerTarget = .chat(Self.momID)
        composer.string = "Hi"
        composer.onOpenFocusEditor = { textView in
            TaoFocusEditorController.shared.open(model: model, target: .chat(Self.momID), title: "Mom — Editor", selection: textView.selectedRange(), source: textView)
        }
        host.contentView!.addSubview(composer)
        host.orderFront(nil)
        host.makeFirstResponder(composer)
        composer.setSelectedRange(NSRange(location: 1, length: 0))

        func commandE(in window: NSWindow) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "e",
                charactersIgnoringModifiers: "e", isARepeat: false, keyCode: 14
            ))
        }
        #expect(controller.handleKeyDown(try commandE(in: host)))
        #expect(controller.isOpen(.chat(Self.momID)))
        #expect(controller.textView(for: .chat(Self.momID))?.selectedRange() == NSRange(location: 1, length: 0))
        let first = controller.window(for: .chat(Self.momID))

        // Again from the composer: the same window comes forward, no second one.
        #expect(controller.handleKeyDown(try commandE(in: host)))
        #expect(controller.window(for: .chat(Self.momID)) === first)
        #expect(controller.openTargets.count == 1)

        // ⌘E anywhere that is not a composer is not the monitor's (the Chat menu item's, if any).
        host.makeFirstResponder(nil)
        #expect(!controller.handleKeyDown(try commandE(in: host)))

        let editorWindow = try #require(first)
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: editorWindow.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        #expect(controller.handleKeyDown(escape))
        #expect(!controller.isOpen(.chat(Self.momID)))
        #expect(model.composer(for: Self.momID).text == "Hi")
    }

    /// The draft is the editor's text: a send from the composer empties the editor, typing there
    /// shows here.
    @Test func theEditorFollowsTheDraft() async throws {
        defer { closeAll() }
        let model = makeModel()
        model.setDraftText("One", for: Self.momID)
        controller.open(model: model, target: .chat(Self.momID), title: "Mom — Editor", selection: nil, source: nil)
        let textView = try #require(controller.textView(for: .chat(Self.momID)))

        model.setDraftText("One two", for: Self.momID)
        await settle()
        #expect(textView.string == "One two")
        model.setDraftText("", for: Self.momID)
        await settle()
        #expect(textView.string.isEmpty)
    }

    /// A thread reply's composer has its editor too, keyed by its root, apart from the chat's.
    @Test func aThreadComposerHasItsOwnEditor() async throws {
        defer { closeAll() }
        let model = makeModel()
        let rootID = UUID()
        model.setThreadDraftText("In the thread", for: rootID)
        model.setDraftText("In the chat", for: Self.momID)
        controller.open(model: model, target: .thread(rootID), title: "Thread — Editor", selection: nil, source: nil)
        controller.open(model: model, target: .chat(Self.momID), title: "Mom — Editor", selection: nil, source: nil)
        #expect(controller.openTargets.count == 2)
        let threadText = try #require(controller.textView(for: .thread(rootID)))
        #expect(threadText.string == "In the thread")
        threadText.insertText("!", replacementRange: threadText.selectedRange())
        controller.close(.thread(rootID))
        #expect(model.threadComposer(for: rootID).text == "In the thread!")
        #expect(model.composer(for: Self.momID).text == "In the chat")
    }

    /// A setting changed in Settings reaches an open editor at once.
    @Test func settingsApplyLive() async throws {
        defer { closeAll() }
        let store = TaoFocusEditorStore.shared
        let saved = store.settings
        defer {
            store.setFontFamily(saved.fontFamily)
            store.setFontSize(saved.fontSize)
            store.setScheme(saved.scheme)
        }
        let model = makeModel()
        store.setScheme(.night)
        controller.open(model: model, target: .chat(Self.momID), title: "Mom — Editor", selection: nil, source: nil)
        let textView = try #require(controller.textView(for: .chat(Self.momID)))
        let window = try #require(controller.window(for: .chat(Self.momID)))
        #expect(window.appearance?.name == .darkAqua)

        store.setScheme(.day)
        store.setFontSize(41)
        store.setFontFamily("Menlo")
        await settle()
        #expect(window.appearance?.name == .aqua)
        #expect(textView.font?.pointSize == 41)
        #expect(textView.font?.familyName == "Menlo")
        #expect(window.titleVisibility == .hidden)
        #expect(window.styleMask.contains(.fullSizeContentView))
        #expect(window.standardWindowButton(.closeButton)?.isHidden == true)
    }
}
