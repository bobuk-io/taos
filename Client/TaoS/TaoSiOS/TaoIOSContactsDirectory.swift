//
//  TaoIOSContactsDirectory.swift
//  TaoSiOS
//
//  The contacts directory (design-spec §4.4): one view used as the iPhone Contacts tab root, the
//  iPhone ✎ New Chat sheet and the iPad ✎ popover. People first, then Bots — this is a family
//  messenger — with the short account id as every row's subtitle, which is where the account-id
//  fallback of the old chat rows went (I-LIST-02 Changed).
//

import SwiftUI
import UIKit

struct TaoIOSContactsDirectory: View {
    enum Mode {
        /// The Contacts tab: the parent owns the `NavigationStack`.
        case tab
        /// The iPhone New Chat sheet.
        case sheet
        /// The iPad New Chat popover.
        case popover
    }

    @Bindable var model: TaoIOSModel
    let mode: Mode
    @Binding var activeSheet: TaoIOSSheet?
    var dismiss: () -> Void = {}

    @State private var searchText = ""
    @State private var contactPendingRemoval: TaoIOSContact?

    var body: some View {
        switch mode {
        case .tab:
            content
                .navigationTitle(Text("Contacts"))
                .navigationBarTitleDisplayMode(.large)
                .taoIOSToastHost(model: model, isTopmost: activeSheet == nil)
                // The pages this stack can push (spec §3.2): Contact Info with `origin: .directory`
                // and its Shared Items lists.
                .navigationDestination(for: TaoIOSChatRoute.self) { route in
                    switch route {
                    case let .contactInfo(contactID, origin):
                        if let contact = model.contact(withID: contactID) {
                            TaoIOSContactInfo(
                                model: model,
                                contact: contact,
                                placement: .push(origin: origin),
                                idiom: UIDevice.current.userInterfaceIdiom,
                                isTopmost: activeSheet == nil
                            )
                        }
                    case let .sharedItems(contactID, kind):
                        if let contact = model.contact(withID: contactID) {
                            TaoIOSSharedItemsPage(
                                model: model,
                                contact: contact,
                                kind: kind,
                                isTopmost: activeSheet == nil
                            )
                        }
                    }
                }
                .taoIOSDemoStage("contacts people=\(people.count) bots=\(bots.count)")
                #if DEBUG
                // `-TaoSDemoRoute info:<name>:directory` presses this list's own ⓘ, the only door
                // that opens Contact Info with `origin: .directory` (spec §4.15).
                .taoIOSDemoContactInfoFollowUp(model: model) { showContactInfo($0) }
                #endif
        case .sheet, .popover:
            NavigationStack {
                content
                    .navigationTitle(Text("New Chat"))
                    .navigationBarTitleDisplayMode(.inline)
                    // §4.21 "Host": while the New Chat **sheet** is up it is this window's topmost
                    // surface, so it has to host the toast — the root's host is suppressed by
                    // `isTopmost`, and a `report(…)` raised from here (a failed Remove from the row
                    // menu, a failed QR picker) was dropped silently (I1 review carry-over). Inside
                    // the `NavigationStack`, so §4.21's "below the sheet's nav bar" holds. The iPad
                    // **popover** is not a full surface: it floats over the sidebar, which stays
                    // visible and keeps hosting.
                    .taoIOSToastHost(model: model, isTopmost: mode == .sheet)
                    // §3.7: the New Chat **sheet** is the topmost surface of its window, so its own
                    // host is what shows the scanner and the pickers — the sheet stays up behind the
                    // cover (UX-59). The iPad **popover** is not a surface of its own: the sidebar
                    // behind it is still the root, and the root's host presents there.
                    .taoQRPresenters(model: model, isTopmost: mode == .sheet)
                    .taoIOSDemoStage("newchat people=\(people.count) bots=\(bots.count)")
                    .toolbar {
                        if mode == .sheet {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Cancel") { dismissSelf() }
                            }
                        }
                    }
            }
            // A popover's own background is glass, and a grouped list inside it keeps a clear
            // ground, so the sidebar rows read straight through the action rows (spec §2.6: glass
            // is for controls that float over content — content is never glass). The popover keeps
            // its glass edge; its content gets the grouped background it would have in a sheet.
            .taoIOSOpaquePopoverGround(mode == .popover)
            #if DEBUG
            // `-TaoSDemoRoute newchat:<addcontact|myqr>` taps the action row the route names, so a
            // screenshot can show where it leads (`present(_:)` below).
            .taoIOSDemoNewChatFollowUp { present($0) }
            #endif
        }
    }

    private var content: some View {
        List {
            // §2.10: a theme's card colour on every row (the house theme keeps the system's).
            Group {
            Section {
                actionRow(
                    title: String(localized: "Add Contact", comment: "Directory action row"),
                    systemImage: "person.badge.plus"
                ) {
                    present(.addContact)
                }
                actionRow(
                    title: String(localized: "My Baukode", comment: "Directory action row"),
                    systemImage: TaoCodeSymbol.baukode
                ) {
                    present(.shareContact)
                }
                actionRow(
                    title: String(localized: "Scan Baukode", comment: "Directory action row"),
                    systemImage: TaoCodeSymbol.scan
                ) {
                    startScan()
                }
                // docs/group-chats.md §6.4: the admin's New Group.
                if model.isGroupManager {
                    actionRow(title: TaoGroupText.newGroup, systemImage: "person.2.badge.plus") {
                        if mode != .tab { dismissSelf() }
                        Task { @MainActor in
                            if mode != .tab { try? await Task.sleep(nanoseconds: 350_000_000) }
                            model.isPresentingNewGroup = true
                        }
                    }
                }
            }

            if !people.isEmpty {
                Section(String(localized: "PEOPLE", comment: "Directory section of human contacts")) {
                    ForEach(people) { contact in
                        row(contact)
                    }
                }
            }
            if !bots.isEmpty {
                Section(String(localized: "BOTS", comment: "Directory section of bots")) {
                    ForEach(bots) { contact in
                        row(contact)
                    }
                }
            }
            }
            .taoThemedRowBackground()
        }
        .scrollContentBackground(.hidden)
        .background(TaoUIColor.chatBackground)
        .listStyle(.insetGrouped)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: Text(String(localized: "Search contacts", comment: "Directory search field"))
        )
        .overlay { emptyState }
        .confirmationDialog(
            contactPendingRemoval.map { String(localized: "Remove \($0.displayName)?", comment: "Remove contact dialog") }
                ?? String(localized: "Remove contact?", comment: "Remove contact dialog fallback"),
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

    @ViewBuilder
    private var emptyState: some View {
        if people.isEmpty, bots.isEmpty {
            if searchQuery.isEmpty {
                // The three action rows stay reachable behind it, so the overlay only fills the
                // list area below them.
                ContentUnavailableView {
                    Text("No contacts yet")
                        .font(.headline)
                } description: {
                    Text("Add the people you want to talk to, or show them your Baukode.")
                }
                .allowsHitTesting(false)
                .padding(.top, 140)
            } else {
                ContentUnavailableView.search(text: searchText)
            }
        }
    }

    // MARK: Rows

    private func actionRow(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: systemImage)
                    .foregroundStyle(TaoUIColor.accentText)
                Spacer(minLength: 8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func row(_ contact: TaoIOSContact) -> some View {
        HStack(spacing: 8) {
            contactButton(contact)
            infoButton(contact)
        }
    }

    @ViewBuilder
    private func contactButton(_ contact: TaoIOSContact) -> some View {
        if contact.avatarVideo != nil {
            // The avatar is its own button that plays the video avatar (§2.2), beside the row's —
            // a button inside the row's label would not keep the tap to itself.
            withRowChrome(contact) {
                HStack(spacing: 12) {
                    TaoIOSRowContactAvatar(
                        contact: contact,
                        size: TaoUIMetrics.directoryAvatar,
                        isOnline: model.isContactOnline(contact.id),
                        surface: Self.avatarSurface,
                        serverURL: model.serverURL
                    )
                    .opacity(model.isFrozenContact(contact.accountID) ? 0.5 : 1)
                    Button {
                        open(contact)
                    } label: {
                        contactText(contact)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open(contact) }
            .taoPlayVideoAvatarAction(
                key: TaoIOSRowContactAvatar.key(surface: Self.avatarSurface, contact: contact),
                accountID: contact.accountID,
                reference: contact.avatarVideo,
                serverURL: model.serverURL
            )
        } else {
            withRowChrome(contact) {
                Button {
                    open(contact)
                } label: {
                    HStack(spacing: 12) {
                        TaoIOSContactAvatar(
                            contact: contact,
                            size: TaoUIMetrics.directoryAvatar,
                            isOnline: model.isContactOnline(contact.id),
                            accessibilityHidden: true
                        )
                        .opacity(model.isFrozenContact(contact.accountID) ? 0.5 : 1)
                        contactText(contact)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// The directory's name for its row avatars in the one-at-a-time player.
    private static let avatarSurface = "directory"

    private func contactText(_ contact: TaoIOSContact) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(contact.displayName)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if contact.isBot { TaoIOSKindBadge() }
                    if model.isFrozenContact(contact.accountID) { TaoFrozenBadge() }
                }
                Text(shortAccount(contact.accountID))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
        }
    }

    /// One combined element per row with the row's own label, hint and menu.
    private func withRowChrome<Content: View>(_ contact: TaoIOSContact, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(accessibilityLabel(for: contact)))
            .accessibilityHint(Text(String(localized: "Opens chat", comment: "Chat row accessibility hint")))
            .contextMenu {
                rowMenu(contact)
            }
    }

    /// The ⓘ of spec §3.2: the directory's own door to Contact Info, opened with `origin:
    /// .directory` so the page offers **Message** where a chat would offer Mark Unread (§4.15).
    private func infoButton(_ contact: TaoIOSContact) -> some View {
        Button {
            showContactInfo(contact)
        } label: {
            Image(systemName: "info.circle")
                .foregroundStyle(TaoUIColor.accentText)
                .frame(width: TaoUIMetrics.minHitTarget, height: TaoUIMetrics.minHitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(String(localized: "Contact Info", comment: "Contact row menu")))
        .accessibilityShowsLargeContentViewer()
    }

    /// The contact-row menu of spec §4.14.4, Talk (§4.19's third entry point) included.
    @ViewBuilder
    private func rowMenu(_ contact: TaoIOSContact) -> some View {
        Button {
            open(contact)
        } label: {
            Label(String(localized: "Message", comment: "Contact row menu"), systemImage: "bubble.left")
        }
        Button {
            showContactInfo(contact)
        } label: {
            Label(String(localized: "Contact Info", comment: "Contact row menu"), systemImage: "info.circle")
        }
        Button {
            model.setChatPinned(contact.id, !model.isChatPinned(contact.id))
        } label: {
            Label(
                model.isChatPinned(contact.id)
                    ? String(localized: "Unpin Chat", comment: "Chat row menu")
                    : String(localized: "Pin Chat", comment: "Chat row menu"),
                systemImage: model.isChatPinned(contact.id) ? "pin.slash" : "pin"
            )
        }
        Button {
            // Same shape as `open(_:)`: step out of a sheet or popover first, because the walkie
            // cover is raised by the chat screen behind it.
            if mode != .tab { dismissSelf() }
            model.requestWalkieTalkie(for: contact.id)
        } label: {
            Label(
                String(localized: "Talk", comment: "Contact row menu: open the Walkie-Talkie"),
                systemImage: "person.wave.2.fill"
            )
        }
        Divider()
        Button(role: .destructive) {
            contactPendingRemoval = contact
        } label: {
            // Spec §4.14.4: the ellipsis marks the confirmation dialog (§4.14.6) that follows.
            Label(
                String(localized: "Remove Contact…", comment: "Contact row menu; opens the confirmation"),
                systemImage: "trash"
            )
        }
    }

    private func accessibilityLabel(for contact: TaoIOSContact) -> String {
        var parts = [
            String(
                localized: "Open chat with \(contact.displayName), \(shortAccount(contact.accountID))",
                comment: "Directory row accessibility label"
            ),
        ]
        if contact.isBot {
            parts.append(String(localized: "bot", comment: "Chat row accessibility: the contact is a bot"))
        }
        if model.isContactOnline(contact.id) {
            parts.append(String(localized: "Online", comment: "Accessibility value of the presence dot"))
        }
        return parts.joined(separator: ", ")
    }

    // MARK: Data

    private var searchQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func matching(_ contacts: [TaoIOSContact]) -> [TaoIOSContact] {
        let query = searchQuery
        let filtered = query.isEmpty
            ? contacts
            : contacts.filter {
                $0.displayName.localizedStandardContains(query)
                    || $0.accountID.localizedStandardContains(query)
            }
        return filtered.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// An unknown kind is a person (spec §4.4).
    private var people: [TaoIOSContact] {
        // We is a chat, not a contact (design-spec §4.17.1); a technical account is no contact
        // (docs/client.md "Technical accounts").
        matching(model.listedContacts.filter { !$0.isBot && !$0.isSharedChat })
    }

    private var bots: [TaoIOSContact] {
        matching(model.listedContacts.filter(\.isBot))
    }

    // MARK: Actions

    private func open(_ contact: TaoIOSContact) {
        if mode != .tab { dismissSelf() }
        model.navigate(to: .chat(contactID: contact.id, messageID: nil))
    }

    /// In the Contacts tab the page is pushed on this stack with `origin: .directory`. From the New
    /// Chat sheet or popover there is no stack to push on, so the door is the same one the Mac's
    /// directory ⓘ uses (spec §4.15): step aside, then open Contact Info next to its chat.
    private func showContactInfo(_ contact: TaoIOSContact) {
        guard mode == .tab else {
            dismissSelf()
            let model = model
            Task { @MainActor in
                // One dismissal animation, like `present(_:)` above.
                try? await Task.sleep(nanoseconds: 350_000_000)
                model.navigate(to: .contactInfo(contactID: contact.id))
            }
            return
        }
        model.setContactsPath([.contactInfo(contactID: contact.id, origin: .directory)])
    }

    /// Add Contact / My QR Code are sheets of the **root**, so this view steps aside first and lets
    /// the root present one runloop *and one dismissal animation* later. Swapping `activeSheet` from
    /// `.newChat` straight to `.addContact` while the New Chat sheet is up would rely on
    /// `.sheet(item:)` re-presenting on an identity change, which is exactly the kind of "it usually
    /// works" the three-row header of this list cannot afford.
    ///
    /// The **popover** needs the same delay (I1 review round 2): closing it and presenting in the
    /// same runloop made UIKit build the Add Contacts sheet and then tear it down again with the
    /// popover — `-TaoSDemoRoute newchat:addcontact` on iPad printed `stage addcontact-sheet` and the
    /// screen ended up showing neither. Verified on the simulator afterwards for both doors:
    /// shots `I1/ios-I1-newchat-addcontact-light.png` (iPhone sheet) and
    /// `I1/ipad-I1-newchat-addcontact-light.png` (iPad popover).
    private func present(_ sheet: TaoIOSSheet) {
        guard mode != .tab else {
            activeSheet = sheet
            return
        }
        dismissSelf()
        let root = $activeSheet
        Task { @MainActor in
            // One dismissal animation; presenting into a sheet or popover that is still going away
            // is dropped by UIKit.
            try? await Task.sleep(nanoseconds: 350_000_000)
            root.wrappedValue = sheet
        }
    }

    /// The scanner is presented by the topmost host (spec §3.7), and **nothing steps aside** — that
    /// is the whole UX-59 fix, finished in step I6: the cover opens over this sheet (whose own
    /// presenter host is attached below) or over the sidebar behind the iPad popover, and closing it
    /// puts the user back where they were. I1's 350 ms dismissal delay is gone with the dismissal.
    private func startScan() {
        model.scanContactBundleQR()
    }

    private func dismissSelf() {
        switch mode {
        case .tab:
            break
        case .sheet:
            activeSheet = nil
        case .popover:
            dismiss()
        }
    }
}

private extension View {
    /// The grouped ground a list has in a sheet, given to the list inside the iPad popover: the
    /// popover keeps its floating glass edge, its **content** stops being transparent (spec §2.6).
    @ViewBuilder
    func taoIOSOpaquePopoverGround(_ isPopover: Bool) -> some View {
        if isPopover {
            scrollContentBackground(.hidden)
                .background(TaoUIColor.pageBackground ?? Color(uiColor: .systemGroupedBackground))
        } else {
            self
        }
    }
}
