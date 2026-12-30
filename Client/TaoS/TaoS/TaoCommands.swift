//
//  TaoCommands.swift
//  TaoS
//
//  The menu bar (design-spec §5.1.1): every shortcut the key monitor implements becomes a visible,
//  discoverable menu item (UX-51). Items are enabled through `@FocusedValue(\.taoChatContext)`,
//  which the key main window's root publishes — so in Settings, behind a sheet, or with no chat
//  selected the chat items are disabled and a key equivalent can never act behind modal UI.
//
//  Created in step M1; M2 added Contact Info and the thread items. Record Voice Message arrives in
//  M5, the jump items in M3.
//

import SwiftUI

/// What the key window can tell the menu bar about the chat it is showing.
struct TaoChatContext {
    /// The model of the window that published this context; the menu items act on it.
    let model: TaoClientModel
    /// nil when no chat is selected — every chat item is then disabled (G-29).
    let contactID: String?
    let contactName: String?
    let isPinned: Bool
    let isUnread: Bool
    /// G-07: this chat shows an "Unread Messages" band right now.
    let hasUnreadBand: Bool
    let isThreadOpen: Bool
    /// True while a root sheet is up: the File items that open a sheet are disabled, so a key
    /// equivalent cannot stack a second sheet on the first (§5.1.2).
    let isSheetOpen: Bool
    /// Asks the window to run the remove-contact confirmation (§4.14.6). The dialog belongs to a
    /// view, so the menu item only requests it.
    let requestRemoveContact: () -> Void
    /// Chat › Contact Info: the inspector mode is per-window view state, so the menu asks the window
    /// rather than the model (§4.11, §4.15).
    let toggleContactInfo: () -> Void
    /// Chat › Open Thread in New Window: needs the window's `openWindow` action (M-WIN-01).
    let openThreadInWindow: () -> Void
}

extension TaoChatContext: Equatable {
    /// The closure is identity, not value: two contexts are equal when they describe the same chat
    /// in the same state, which is what the menu's enabled state depends on.
    static func == (lhs: TaoChatContext, rhs: TaoChatContext) -> Bool {
        lhs.model === rhs.model
            && lhs.contactID == rhs.contactID
            && lhs.contactName == rhs.contactName
            && lhs.isPinned == rhs.isPinned
            && lhs.isUnread == rhs.isUnread
            && lhs.hasUnreadBand == rhs.hasUnreadBand
            && lhs.isThreadOpen == rhs.isThreadOpen
            && lhs.isSheetOpen == rhs.isSheetOpen
    }
}

struct TaoChatContextKey: FocusedValueKey {
    typealias Value = TaoChatContext
}

extension FocusedValues {
    var taoChatContext: TaoChatContext? {
        get { self[TaoChatContextKey.self] }
        set { self[TaoChatContextKey.self] = newValue }
    }
}

struct TaoCommands: Commands {
    /// Held as a plain reference: the menu's *enabled* state comes from the focused value, which is
    /// republished whenever the key window's body runs.
    let model: TaoClientModel

    @FocusedValue(\.taoChatContext) private var chat

    var body: some Commands {
        // TaoS › Check for Updates…, right under About TaoS; only in a build that updates itself.
        CommandGroup(after: .appInfo) {
            TaoCheckForUpdatesCommand(updater: .shared)
        }

        // File › New Chat… / Add Contact… / Share My Contact…. ⌘N stays New Window (M-KB-09).
        CommandGroup(after: .newItem) {
            Button(String(localized: "New Chat…", comment: "File menu item")) {
                model.beginNewChat()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(isSheetOpen)

            Button(String(localized: "Add Contact…", comment: "File menu item")) {
                model.beginAddingContact()
            }
            .disabled(isSheetOpen)

            Button(String(localized: "Share My Contact…", comment: "File menu item")) {
                model.beginSharingContact()
            }
            .disabled(isSheetOpen)

            Divider()
        }

        CommandMenu(String(localized: "Chat", comment: "Menu bar menu")) {
            Button(String(localized: "Go to Chat List", comment: "Chat menu item")) {
                chat?.model.focusRoster()
            }
            .keyboardShortcut("j", modifiers: .command)
            .disabled(!isWindowEnabled)

            Button(String(localized: "Search", comment: "Chat menu item")) {
                chat?.model.focusRosterSearch()
            }
            .keyboardShortcut("k", modifiers: .command)
            .disabled(!isWindowEnabled)

            Button(String(localized: "Go to Message Field", comment: "Chat menu item")) {
                chat?.model.focusComposer()
            }
            .keyboardShortcut("l", modifiers: .command)
            .disabled(!isChatEnabled)

            Button(String(localized: "Go to Thread Reply", comment: "Chat menu item")) {
                _ = chat?.model.focusThreadComposer()
            }
            .keyboardShortcut(";", modifiers: .command)
            .disabled(!isWindowEnabled || chat?.isThreadOpen != true)

            // docs/client-ui.md §4.10.1: the focused composer's text (else the open chat's) in the
            // focus editor. In a composer the editor's key monitor takes ⌘E first; the item is the
            // discoverable door and the one for a click.
            Button(TaoFocusEditorText.openInEditor) {
                guard let chat else { return }
                TaoFocusEditorController.shared.openFromMenu(model: chat.model)
            }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(!isChatEnabled)

            Divider()

            // §4.7.6: both jumps the timeline knows, as menu items — the button in the corner is
            // the pointer door, this is the keyboard one.
            Button(String(localized: "Jump to Latest", comment: "Chat menu item")) {
                chat?.model.requestJumpToLatest()
            }
            .disabled(!isChatEnabled)

            Button(String(localized: "Jump to First Unread", comment: "Chat menu item")) {
                chat?.model.requestJumpToFirstUnread()
            }
            .disabled(!isChatEnabled || !hasUnreadBand)

            Divider()

            // §4.10 / §5.1.1: a menu click cannot be held, so this is the toggle — the same door the
            // mic's accessibility default action opens. The key monitor sees ⌘R first and consumes
            // it while a chat is selected, so the equivalent never fires twice (§5.1.3).
            Button(String(localized: "Record Voice Message", comment: "Chat menu item")) {
                guard let chat else { return }
                Task { await chat.model.toggleHoldRecording() }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!isChatEnabled)

            Divider()

            Button(markUnreadTitle) {
                guard let chat, let contactID = chat.contactID else { return }
                if chat.isUnread {
                    chat.model.markChatRead(contactID)
                } else {
                    chat.model.markChatUnread(contactID)
                }
            }
            .disabled(!isChatEnabled)

            Button(pinTitle) {
                guard let chat, let contactID = chat.contactID else { return }
                chat.model.setChatPinned(contactID, !chat.isPinned)
            }
            .disabled(!isChatEnabled)

            Button(String(localized: "Contact Info", comment: "Chat menu item")) {
                chat?.toggleContactInfo()
            }
            .disabled(!isChatEnabled)

            Divider()

            Button(String(localized: "Open Thread in New Window", comment: "Chat menu item")) {
                chat?.openThreadInWindow()
            }
            .disabled(!isWindowEnabled || chat?.isThreadOpen != true)

            Button(String(localized: "Close Thread", comment: "Chat menu item")) {
                chat?.model.closeThread()
            }
            .disabled(!isWindowEnabled || chat?.isThreadOpen != true)

            Divider()

            Button(String(localized: "Remove Contact...", comment: "Chat menu item"), role: .destructive) {
                chat?.requestRemoveContact()
            }
            .disabled(!isChatEnabled)
        }
    }

    private var isSheetOpen: Bool {
        chat?.isSheetOpen ?? false
    }

    /// A main window is key and no sheet is in front of it — the same condition the key monitor uses
    /// (§5.1.3), so a menu key equivalent can never act behind modal UI either.
    private var isWindowEnabled: Bool {
        chat != nil && !isSheetOpen
    }

    /// …and that window is showing a chat.
    private var isChatEnabled: Bool {
        isWindowEnabled && chat?.contactID != nil
    }

    /// "Jump to First Unread" only means something while this chat has a band (G-07).
    private var hasUnreadBand: Bool {
        chat?.hasUnreadBand ?? false
    }

    private var markUnreadTitle: String {
        chat?.isUnread == true
            ? String(localized: "Mark as Read", comment: "Chat menu item")
            : String(localized: "Mark as Unread", comment: "Chat menu item")
    }

    private var pinTitle: String {
        chat?.isPinned == true
            ? String(localized: "Unpin Chat", comment: "Chat menu item")
            : String(localized: "Pin Chat", comment: "Chat menu item")
    }
}
