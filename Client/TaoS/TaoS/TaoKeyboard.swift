//
//  TaoKeyboard.swift
//  TaoS
//
//  The single engine for the custom macOS shortcuts (design-spec §5.1.3) and the window reader every
//  window-scoped feature uses. `RosterFocusBridge` lives next to the list it focuses, in
//  TaoSidebar.swift (§5.1.4).
//
//  Step M1 scopes the monitor to its own window and teaches Return-in-list to ask about *this*
//  window's chat table. The key codes, the repeat swallowing and the ⌘-only modifier rule are
//  unchanged (M-KB-01 PRESERVE).
//

import AppKit
import SwiftUI

/// A zero-size view that reports the `NSWindow` it ends up in. Used by the key monitor to learn its
/// own window, and from M6 by the main-window registry of §3.8.
struct TaoHostWindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        TaoWindowReportingView(onWindow: onWindow)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? TaoWindowReportingView)?.onWindow = onWindow
    }
}

/// The `NSView` behind `TaoHostWindowReader`: it reports its window whenever it moves into one.
final class TaoWindowReportingView: NSView {
    var onWindow: (NSWindow?) -> Void

    init(onWindow: @escaping (NSWindow?) -> Void) {
        self.onWindow = onWindow
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindow(window)
    }
}

/// The local `NSEvent` monitor that implements ⌘V, ⌘J, ⌘L, ⌘K, ⌘;, hold ⌘R and Return-in-list.
///
/// **Scoping (new in M1, §5.1.3):** each instance learns its own window and acts only on events of
/// that window, and only while the window has no sheet attached. With two main windows nothing fires
/// twice, and Settings or a sheet gets plain, unmodified keys (UX-29/51). Menu key equivalents carry
/// the same shortcuts; a local monitor sees the event first, so a consumed key never double-fires.
struct TaoKeyboardShortcutBridge: NSViewRepresentable {
    /// Which set of keys this instance handles (§5.1.3).
    enum Mode {
        /// The main window: every custom key.
        case main
        /// The detached Thread window: only ⌘V (stage into its composer) and hold ⌘R; ⌘J/⌘L/⌘K/⌘;
        /// pass through. Attached in M5, when the Thread window is restyled.
        case threadWindow
    }

    @Bindable var model: TaoClientModel
    var mode: Mode = .main

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, mode: mode)
    }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.installMonitor()
        let view = TaoWindowReportingView { [weak coordinator = context.coordinator] window in
            coordinator?.ownWindow = window
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.model = model
        context.coordinator.mode = mode
    }

    @MainActor
    final class Coordinator {
        var model: TaoClientModel
        var mode: Mode
        /// The window this bridge belongs to; events of any other window are ignored.
        weak var ownWindow: NSWindow?
        private var monitor: Any?
        private var resignObserver: (any NSObjectProtocol)?
        private var isRecordingByCommandR = false
        /// Esc (or a resign-active) during a ⌘R hold ends the recording, and the R keyUp that is
        /// still to come must not end it a second time (§5.1.2).
        private var swallowNextRKeyUp = false

        init(model: TaoClientModel, mode: Mode) {
            self.model = model
            self.mode = mode
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            if let resignObserver {
                NotificationCenter.default.removeObserver(resignObserver)
            }
        }

        func installMonitor() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                let shouldConsume = MainActor.assumeIsolated {
                    self?.handle(
                        type: event.type,
                        keyCode: event.keyCode,
                        isCommandDown: event.modifierFlags
                            .intersection(.deviceIndependentFlagsMask)
                            .contains(.command),
                        isRepeat: event.isARepeat,
                        window: event.window
                    ) ?? false
                }
                return shouldConsume ? nil : event
            }
            // §5.1.3 "lost keyUp": the R keyUp never arrives once the app is not active any more, so
            // a hold that was running becomes a **toggled** recording rather than one nobody can see.
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isRecordingByCommandR else { return }
                    self.isRecordingByCommandR = false
                    self.swallowNextRKeyUp = true
                    self.model.switchToToggledRecording()
                }
            }
        }

        /// The scoping rule: this window's events, and no sheet in front of them.
        private func isOwnEvent(_ window: NSWindow?) -> Bool {
            guard let ownWindow, let window, window === ownWindow else { return false }
            return ownWindow.attachedSheet == nil
        }

        private func handle(
            type: NSEvent.EventType,
            keyCode: UInt16,
            isCommandDown: Bool,
            isRepeat: Bool,
            window: NSWindow?
        ) -> Bool {
            guard isOwnEvent(window) else {
                // A key that arrives elsewhere while this window holds a ⌘R recording still has to
                // end it, or the hold would run on unseen.
                if type == .keyUp, keyCode == 15, isRecordingByCommandR || swallowNextRKeyUp {
                    return handleKeyUp(keyCode: keyCode)
                }
                return false
            }
            switch type {
            case .keyDown:
                return handleKeyDown(keyCode: keyCode, isCommandDown: isCommandDown, isRepeat: isRepeat)
            case .keyUp:
                return handleKeyUp(keyCode: keyCode)
            default:
                return false
            }
        }

        private func handleKeyDown(keyCode: UInt16, isCommandDown: Bool, isRepeat: Bool) -> Bool {
            let isReturn = keyCode == 36 || keyCode == 76
            if mode == .main, !isCommandDown, isReturn, isRosterListFocused {
                guard !isRepeat else { return true }
                model.commitRosterSelection()
                return true
            }

            // Esc during a ⌘R hold discards the clip (§5.1.2, new with G-26).
            if keyCode == 53, !isCommandDown, isRecordingByCommandR {
                isRecordingByCommandR = false
                swallowNextRKeyUp = true
                model.cancelHoldRecording()
                return true
            }

            // Esc while an incoming voice message auto-plays stops it (§4.12 "Stop"), whatever has
            // the focus and in either window: the note sounds app-wide and used to have no stop at
            // all. Esc anywhere else is the composer's or the sheet's, and passes through untouched.
            if keyCode == 53, !isCommandDown, model.playback.isAutoPlaying {
                model.stopIncomingAudio()
                return true
            }

            // ⌫ (or ⌦) deletes the bubble under the pointer through the Delete dialog (§4.14.8),
            // unless a text field has the keys — then it is the field's, as always.
            if keyCode == 51 || keyCode == 117, !isCommandDown, !isTextInputFocused {
                guard !isRepeat else { return model.hoveredMessageID != nil }
                return model.beginDeleteHoveredMessage()
            }

            guard isCommandDown else {
                return false
            }

            switch keyCode {
            case 9:
                guard !isRepeat else { return true }
                return handlePaste()
            case 38 where mode == .main:
                guard !isRepeat else { return true }
                model.focusRoster()
                return true
            case 37 where mode == .main:
                guard !isRepeat else { return true }
                // ⌘L is always consumed (M-KB-04 PRESERVE). With nothing selected it first commits
                // the top chat, the explicit replacement of the old `contacts.first` fallback (G-29).
                if model.activeChatContact == nil, let first = model.chatListContacts.first {
                    model.commitRosterSelection(contactID: first.id)
                } else {
                    model.focusComposer()
                }
                return true
            case 40 where mode == .main:
                guard !isRepeat else { return true }
                model.focusRosterSearch()
                return true
            case 41 where mode == .main:
                guard !isRepeat else { return true }
                return model.focusThreadComposer()
            case 15:
                // G-29: with no chat selected ⌘R passes through instead of recording into a chat
                // the user cannot see.
                guard model.activeChatContact != nil else { return false }
                guard !isRepeat else { return true }
                isRecordingByCommandR = true
                swallowNextRKeyUp = false
                model.beginHoldRecording(fromKeyboard: true)
                return true
            default:
                return false
            }
        }

        /// ⌘V (spec §5.1.2 / §4.11). Photos and videos go into the composer that has the focus — the
        /// thread's when its field is first responder, or always in the Thread window — and the key
        /// passes through when the pasteboard holds neither, so text, spreadsheet cells included
        /// (UX-29), pastes as text.
        private func handlePaste() -> Bool {
            guard let window = ownWindow else { return false }
            let responder = window.firstResponder
            let composerTarget = (responder as? MessageTextView)?.composerTarget
            // §5.1.3: a text view that is not a composer (a search or a form field) keeps its own
            // paste; anything that is not a text view at all is fair game.
            if responder is NSTextView, composerTarget == nil {
                return false
            }

            if mode == .threadWindow {
                guard let rootID = model.detachedThreadRootMessageID else { return false }
                return model.stageClipboardMedia(into: .thread(rootID))
            }
            if case .thread(let rootID) = composerTarget {
                return model.stageClipboardMedia(into: .thread(rootID))
            }
            guard let contact = model.activeChatContact else { return false }
            return model.stageClipboardMedia(into: .chat(contact.id))
        }

        /// An editable text view — a composer, a search field's editor, a form field — has the keys.
        private var isTextInputFocused: Bool {
            (ownWindow?.firstResponder as? NSTextView)?.isEditable == true
        }

        /// "The chat list is focused" = the first responder is **this window's** recorded chat table
        /// (§5.1.4), so another List or Table in the window can never hijack Return.
        private var isRosterListFocused: Bool {
            guard let window = ownWindow, window.isKeyWindow else { return false }
            return TaoRosterTableRegistry.shared.isChatList(window.firstResponder, in: window)
        }

        private func handleKeyUp(keyCode: UInt16) -> Bool {
            guard keyCode == 15 else { return false }
            // Esc (or the app going inactive) already ended this hold: swallow the keyUp it left
            // behind so it cannot stop the recording a second time (§5.1.2).
            if swallowNextRKeyUp {
                swallowNextRKeyUp = false
                return true
            }
            guard isRecordingByCommandR else { return false }
            isRecordingByCommandR = false
            Task { await model.endHoldRecording() }
            return true
        }
    }
}
