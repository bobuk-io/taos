//
//  TaoContactsDirectory.swift
//  TaoS
//
//  The contacts directory (design-spec §4.4): on the Mac it is the **New Chat** sheet, 440 × 560,
//  Esc cancels. It lists every contact — People first, then Bots — because a chat list ordered by
//  activity is no longer a place to browse the roster (G-34).
//
//  Created in step M1; M2 added the ⓘ door to Contact Info.
//

import AppKit
import SwiftUI

struct TaoContactsDirectory: View {
    @Bindable var model: TaoClientModel
    /// Called when a row or an action row was chosen, so the host can dismiss the sheet first and
    /// then open the next thing on the following runloop turn (two sheets never race).
    let onFinish: (Action) -> Void

    enum Action: Equatable {
        case cancel
        case openChat(contactID: String)
        /// §4.15: the Mac's ⓘ dismisses the sheet, selects the chat and opens the info inspector, so
        /// Contact Info always sits next to its chat.
        case openContactInfo(contactID: String)
        case addContact
        case shareMyContact
        /// docs/group-chats.md §6.4: the admin's New Group sheet.
        case newGroup
    }

    @State private var search = ""
    @State private var contactPendingRemoval: TaoContact?

    static let sheetSize = CGSize(width: 440, height: 560)

    var body: some View {
        VStack(spacing: 0) {
            header
            searchField
            Divider()

            List {
                Section {
                    actionRow(
                        title: String(localized: "Add Contact", comment: "Contacts directory action row"),
                        systemImage: "person.badge.plus"
                    ) {
                        onFinish(.addContact)
                    }
                    actionRow(
                        title: String(localized: "My Baukode", comment: "Contacts directory action row"),
                        systemImage: TaoCodeSymbol.baukode
                    ) {
                        onFinish(.shareMyContact)
                    }
                    if model.isGroupManager {
                        actionRow(title: TaoGroupText.newGroup, systemImage: "person.2.badge.plus") {
                            onFinish(.newGroup)
                        }
                    }
                }

                if people.isEmpty, bots.isEmpty {
                    Text(String(localized: "No contacts yet", comment: "Empty contacts directory"))
                        .foregroundStyle(.secondary)
                } else {
                    if !people.isEmpty {
                        Section(String(localized: "People", comment: "Contacts directory section")) {
                            ForEach(people) { contact in
                                row(for: contact)
                            }
                        }
                    }
                    if !bots.isEmpty {
                        Section(String(localized: "Bots", comment: "Contacts directory section")) {
                            ForEach(bots) { contact in
                                row(for: contact)
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
        .frame(width: Self.sheetSize.width, height: Self.sheetSize.height)
        .confirmationDialog(
            contactPendingRemoval.map { String(localized: "Remove \($0.displayName)?", comment: "Title of the remove-contact confirmation") }
                ?? String(localized: "Remove contact?", comment: "Title of the remove-contact confirmation"),
            isPresented: Binding(
                get: { contactPendingRemoval != nil },
                set: { if !$0 { contactPendingRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let contact = contactPendingRemoval {
                    model.removeContact(contact)
                }
                contactPendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { contactPendingRemoval = nil }
        } message: {
            Text("The contact and this chat are removed from every device signed into your account. Messages already stored on the server are kept, so re-adding the contact restores the chat.")
        }
    }

    // MARK: Pieces

    private var header: some View {
        HStack {
            Button(String(localized: "Cancel", comment: "Dismisses the New Chat sheet")) {
                onFinish(.cancel)
            }
            .keyboardShortcut(.cancelAction)

            Spacer()

            Text(String(localized: "New Chat", comment: "Title of the New Chat sheet"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            Spacer()

            // Balances the Cancel button so the title stays centred.
            Button(String(localized: "Cancel", comment: "Dismisses the New Chat sheet")) {}
                .hidden()
                .accessibilityHidden(true)
        }
        .padding(.horizontal, TaoUIMetrics.space[6])
        .padding(.vertical, TaoUIMetrics.space[5])
    }

    /// A plain field rather than `.searchable`: a macOS sheet has no navigation bar to host one.
    private var searchField: some View {
        HStack(spacing: TaoUIMetrics.space[3]) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(
                String(localized: "Search contacts", comment: "Contacts directory search field"),
                text: $search
            )
            .textFieldStyle(.plain)
        }
        .padding(.horizontal, TaoUIMetrics.space[6])
        .padding(.bottom, TaoUIMetrics.space[4])
    }

    private func actionRow(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: TaoUIMetrics.space[4]) {
                Image(systemName: systemImage)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(TaoUIColor.accentText)
                    .frame(width: 20)
                Text(title)
                    .foregroundStyle(TaoUIColor.accentText)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func row(for contact: TaoContact) -> some View {
        if contact.avatarVideo != nil {
            // The avatar is its own button that plays the video avatar (§2.2), beside the row's —
            // a button inside the row's label would not keep the click to itself.
            withRowChrome(for: contact) {
                HStack(spacing: TaoUIMetrics.space[4]) {
                    TaoRowContactAvatar(
                        contact: contact,
                        size: TaoUIMetrics.directoryAvatar,
                        isOnline: model.isContactOnline(contact),
                        surface: Self.avatarSurface,
                        serverURL: model.serverURL
                    )
                    .opacity(model.isFrozenContact(contact.accountID) ? 0.5 : 1)
                    Button {
                        onFinish(.openChat(contactID: contact.id))
                    } label: {
                        rowText(for: contact)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onFinish(.openChat(contactID: contact.id)) }
            .taoPlayVideoAvatarAction(
                key: TaoRowContactAvatar.key(surface: Self.avatarSurface, contact: contact),
                accountID: contact.accountID,
                reference: contact.avatarVideo,
                serverURL: model.serverURL
            )
        } else {
            withRowChrome(for: contact) {
                Button {
                    onFinish(.openChat(contactID: contact.id))
                } label: {
                    HStack(spacing: TaoUIMetrics.space[4]) {
                        TaoContactAvatar(
                            contact: contact,
                            size: TaoUIMetrics.directoryAvatar,
                            isOnline: model.isContactOnline(contact),
                            accessibilityHidden: true
                        )
                        .opacity(model.isFrozenContact(contact.accountID) ? 0.5 : 1)
                        rowText(for: contact)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// The directory's name for its row avatars in the one-at-a-time player.
    private static let avatarSurface = "directory"

    private func rowText(for contact: TaoContact) -> some View {
        HStack(spacing: TaoUIMetrics.space[4]) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: TaoUIMetrics.space[1]) {
                    Text(contact.displayName)
                        .lineLimit(1)
                    if contact.isBot {
                        TaoKindBadge()
                    }
                    if model.isFrozenContact(contact.accountID) {
                        TaoFrozenBadge()
                    }
                }
                Text(shortAccount(contact.accountID))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
    }

    /// One combined element per row with the row's own label, hint and menu.
    private func withRowChrome<Content: View>(for contact: TaoContact, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(accessibilityLabel(for: contact)))
            .accessibilityHint(Text(String(localized: "Opens chat", comment: "Accessibility hint of a chat row")))
            .contextMenu {
                rowMenu(for: contact)
            }
    }

    /// §4.14.4, minus Talk (iOS only).
    @ViewBuilder
    private func rowMenu(for contact: TaoContact) -> some View {
        Button {
            onFinish(.openChat(contactID: contact.id))
        } label: {
            Label(String(localized: "Message", comment: "Contact row menu item"), systemImage: "bubble.left")
        }

        Button {
            onFinish(.openContactInfo(contactID: contact.id))
        } label: {
            Label(
                String(localized: "Contact Info", comment: "Chat row menu item"),
                systemImage: "info.circle"
            )
        }

        let isPinned = model.isChatPinned(contact.id)
        Button {
            model.setChatPinned(contact.id, !isPinned)
        } label: {
            Label(
                isPinned
                    ? String(localized: "Unpin Chat", comment: "Chat row menu item")
                    : String(localized: "Pin Chat", comment: "Chat row menu item"),
                systemImage: isPinned ? "pin.slash" : "pin"
            )
        }

        Divider()

        Button(role: .destructive) {
            contactPendingRemoval = contact
        } label: {
            Label("Remove Contact...", systemImage: "trash")
        }
    }

    private func accessibilityLabel(for contact: TaoContact) -> String {
        var parts = [
            String(localized: "Open chat with \(contact.displayName)", comment: "Accessibility label of a chat row"),
            shortAccount(contact.accountID),
        ]
        if contact.isBot {
            parts.append(String(localized: "bot", comment: "Accessibility label part of a bot chat row"))
        }
        if model.isContactOnline(contact) {
            parts.append(String(localized: "Online", comment: "Accessibility value of the presence dot"))
        }
        return parts.joined(separator: ", ")
    }

    // MARK: Sections

    private var people: [TaoContact] {
        // We is a chat, not a contact (design-spec §4.17.1).
        // A technical account is no contact (docs/client.md "Technical accounts").
        sorted(model.listedContacts.filter { !$0.isBot && !$0.isSharedChat })
    }

    private var bots: [TaoContact] {
        sorted(model.listedContacts.filter(\.isBot))
    }

    private func sorted(_ contacts: [TaoContact]) -> [TaoContact] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return contacts
            .filter { contact in
                guard !query.isEmpty else { return true }
                return contact.displayName.localizedStandardContains(query)
                    || contact.accountID.localizedStandardContains(query)
            }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }
}
