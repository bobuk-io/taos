//
//  TaoSidebar.swift
//  TaoS
//
//  The sidebar of the main window (design-spec §4.3.2): the chat list, its rows, its states and the
//  footer me-bar. Rewritten in step M1 — it was the pre-redesign `RosterView` / `RosterRow` /
//  `ClientConnectionStatusView` / `ContactAvatar`.
//

import AppKit
import SwiftUI

/// `List(selection:)` over `model.chatListContacts` (G-01/G-04/G-34), plus the search field, the
/// toolbar and the me-bar. Selection stays `model.selectedContactID`, so every main window mirrors
/// the same chat (M-APP-02 PRESERVE).
struct TaoChatsSidebar: View {
    @Environment(\.taoScope) private var scope
    @Bindable var model: TaoClientModel
    /// Opens Contact Info for a row (§4.14.3). The inspector is the window's view state, so the row
    /// menu asks the window root rather than the model (M2).
    let showContactInfo: (String) -> Void

    @FocusState private var isSearchFocused: Bool
    @State private var contactPendingRemoval: TaoContact?
    @State private var isShowingHistorySearch = false
    @State private var isShowingMiniApps = false
    @Environment(\.scenePhase) private var scenePhase
    /// The order actually on screen. It follows `chatListContacts` at most once a second, so a chat
    /// cannot slide out from under the pointer between aim and click (spec §4.3.1 "reorder rules").
    @State private var displayedOrder: [String] = []
    @State private var pendingOrder: [String]?
    @State private var lastReorder = Date.distantPast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverRunning

    /// Coalescing window and animation of a reorder (spec §4.3.1, §2.8).
    private static let reorderInterval: TimeInterval = 1
    private static let reorderAnimationDuration: TimeInterval = 0.25
    /// The startup-sync placeholder (spec §4.3.2 "States").
    private static let skeletonRowCount = 6

    var body: some View {
        // Read once per body: the order is computed, not published (spec §7.2 G-01).
        let chats = model.chatListContacts
        let ordered = displayed(chats)
        let query = Self.normalized(model.rosterSearchText)
        let matches = ordered.filter { matchesQuery($0, query: query) }

        VStack(spacing: 0) {
            chatList(chats: chats, matches: matches)
                // The list owns only the space ABOVE the footer. A transparent safe-area inset
                // let the last row paint through the profile's name and controls on macOS 26.
                .clipped()
            Divider()
            TaoMeBar(model: model)
        }
        .searchable(
            text: $model.rosterSearchText,
            placement: .sidebar,
            prompt: Text(String(localized: "Search", comment: "Placeholder of the sidebar search field"))
        )
        .searchFocused($isSearchFocused)
        .onSubmit(of: .search) {
            // M-LIST-01 kept: Return opens the first match, clears the search and focuses the composer.
            if let first = matches.first {
                model.commitRosterSelection(contactID: first.id)
            }
        }
        .onChange(of: model.rosterSearchFocusRequest) {
            isSearchFocused = true
        }
        .onChange(of: model.rosterListFocusRequest) {
            // ⌘J: with nothing selected, take the first row that is on screen (M-KB-03).
            if model.selectedContactID == nil, let first = matches.first {
                model.selectedContactID = first.id
            }
            isSearchFocused = false
        }
        .onChange(of: chats.map(\.id)) { _, newOrder in
            pendingOrder = newOrder
        }
        .task(id: pendingOrder) {
            await applyPendingOrder()
        }
        .confirmationDialog(
            Self.removalTitle(contactPendingRemoval),
            isPresented: isAskingRemoval,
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
        .sheet(isPresented: $isShowingHistorySearch) {
            TaoHistorySearchView(documents: model.historySearchDocuments, open: model.openHistorySearchResult)
        }
        .sheet(isPresented: $isShowingMiniApps) { TaoMiniAppLaunchpad(model: model) }
        .task(id: model.miniAppsOwner) {
            try? await model.refreshMiniApps()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { try? await model.refreshMiniApps() } }
        }
        .navigationTitle("TaoS")
        .toolbar { toolbarButtons }
    }

    // The title, the binding and the toolbar stand apart from `body`: as one expression a slower Mac's
    // compiler gives up on it.
    static func removalTitle(_ contact: TaoContact?) -> String {
        guard let contact else {
            return String(localized: "Remove contact?", comment: "Title of the remove-contact confirmation")
        }
        return String(localized: "Remove \(contact.displayName)?", comment: "Title of the remove-contact confirmation")
    }

    private var isAskingRemoval: Binding<Bool> {
        Binding(get: { contactPendingRemoval != nil }, set: { if !$0 { contactPendingRemoval = nil } })
    }

    @ToolbarContentBuilder private var toolbarButtons: some ToolbarContent {
        ToolbarItemGroup {
            Menu {
                Button { isShowingHistorySearch = true } label: {
                    Label(String(localized: "Search messages"), systemImage: "magnifyingglass")
                }
                Button { model.openSavedMessages() } label: {
                    Label("Saved Messages", systemImage: "bookmark.fill")
                }
            } label: {
                Label("Quick Actions", systemImage: "ellipsis.circle")
            }
            .help(String(localized: "Quick actions"))
            // Mini Apps are a first-class door, never an item of the ⋯ menu: shown whenever the
            // server has them, an empty launchpad included (§4.3.2).
            if model.supportsMiniApps {
                Button {
                    isShowingMiniApps = true
                } label: {
                    Label(
                        String(localized: "Mini Apps", comment: "Sidebar toolbar button"),
                        systemImage: "square.grid.2x2"
                    )
                }
                .help(String(localized: "Mini Apps", comment: "Help of the sidebar Mini Apps button"))
            }
            Button {
                model.beginNewChat()
            } label: {
                Label(
                    String(localized: "New Chat", comment: "Sidebar toolbar button"),
                    systemImage: "square.and.pencil"
                )
            }
            .help("New chat")
            // §6.1 Voice Control: "New chat" and "Compose" both reach the ✎ (M5 fix 2 → M6).
            .accessibilityInputLabels([
                Text(String(localized: "New chat", comment: "Voice Control name of the New Chat button")),
                Text(String(localized: "Compose", comment: "Voice Control name of the New Chat button")),
            ])

            Button {
                model.beginAddingContact()
            } label: {
                Label(
                    String(localized: "Add Contact", comment: "Sidebar toolbar button"),
                    systemImage: "person.badge.plus"
                )
            }
            .help("Add bot or contact")
        }
    }

    private func chatList(chats: [TaoContact], matches: [TaoContact]) -> some View {
        List(selection: $model.selectedContactID) {
            contactRequestRows
            // docs/client.md "System messages": the Server feed sorts among the chats by its last
            // line; it is not a contact, so a search does not list it.
            let feedIndex = systemFeedIndex(in: matches)
            if chats.isEmpty {
                if feedIndex != nil { systemFeedRow }
                emptyOrLoadingRows
            } else if matches.isEmpty {
                ContentUnavailableView.search(text: model.rosterSearchText)
                    .selectionDisabled()
            } else {
                chatRows(Array(matches.prefix(feedIndex ?? matches.count)))
                if let feedIndex {
                    systemFeedRow
                    chatRows(Array(matches.dropFirst(feedIndex)))
                }
            }
        }
        .listStyle(.sidebar)
        .background(RosterFocusBridge(focusRequest: model.rosterListFocusRequest))
    }

    /// The Server feed's place in `matches`, or nil while it has no line or a search is on.
    private func systemFeedIndex(in matches: [TaoContact]) -> Int? {
        guard model.showsSystemFeed, Self.normalized(model.rosterSearchText).isEmpty,
              let date = model.systemFeed.lastLine?.date else { return nil }
        return TaoSystemFeed.rowIndex(
            ids: matches.map(\.id), isPinned: model.isChatPinned, lastActivity: model.lastActivityDate(for:), feedDate: date
        )
    }

    private var systemFeedRow: some View {
        TaoSystemFeedRow(
            title: model.systemFeedTitle,
            lastLine: model.systemFeed.lastLine,
            unreadCount: model.systemFeedUnreadCount,
            chatName: model.mutedChatName,
            markRead: { model.markSystemFeedRead() }
        )
        .padding(.trailing, TaoUIMetrics.space[4])
        .tag(TaoSystemFeed.chatID)
    }

    @ViewBuilder
    private func chatRows(_ matches: [TaoContact]) -> some View {
        ForEach(matches) { contact in
            TaoChatRow(
                contact: contact,
                lastMessage: model.lastChatMessage(for: contact.id),
                unreadCount: model.unreadCount(for: contact.id),
                isPinned: model.isChatPinned(contact.id),
                isTyping: model.isTyping(contact.id),
                isOnline: model.isContactOnline(contact),
                draft: contact.id == model.selectedContactID ? nil : model.draft(for: contact.id),
                serverURL: model.serverURL,
                authorName: model.lastChatMessage(for: contact.id)?.authorAccountID.map(model.weAuthorName),
                isFrozen: model.isFrozenContact(contact.accountID),
                isMuted: model.isChatMuted(contact.id)
            )
            // Leave a gutter for both overlay and always-visible system scroll indicators.
            .padding(.trailing, TaoUIMetrics.space[4])
            .tag(contact.id)
            .simultaneousGesture(
                TapGesture().onEnded {
                    DispatchQueue.main.async {
                        // A click on a video avatar plays it; it does not open the chat.
                        let key = TaoRowContactAvatar.key(surface: TaoChatRow.avatarSurface, contact: contact)
                        guard !scope.avatarPreview.didJustTap(key) else { return }
                        model.commitRosterSelection(contactID: contact.id)
                    }
                }
            )
            .contextMenu { rowMenu(for: contact) }
        }
    }

    /// Spec §4.3.2 "Contact requests": the "Requests" section heads the list while there are
    /// requests and no search. Its rows carry no selection, so clicks and ↑/↓ skip them.
    @ViewBuilder
    private var contactRequestRows: some View {
        if !model.contactRequests.isEmpty, Self.normalized(model.rosterSearchText).isEmpty {
            Section {
                ForEach(model.contactRequests) { request in
                    TaoContactRequestRow(
                        request: request,
                        accept: { Task { await model.acceptContactRequest(request) } },
                        decline: { Task { await model.declineContactRequest(request) } },
                        block: model.supportsBlocks ? { Task { await model.blockContactRequest(request) } } : nil,
                        report: model.supportsReports ? {
                            model.reportTarget = TaoReportTarget(accountID: request.id, name: request.contact.displayName, chatID: nil)
                        } : nil
                    )
                    .padding(.trailing, TaoUIMetrics.space[4])
                    // ForEach tags every row with its id, which the list's selection would take.
                    .selectionDisabled()
                }
            } header: {
                Text(String(localized: "Requests", comment: "Sidebar section of incoming contact requests"))
            }
        }
    }

    // MARK: States

    @ViewBuilder
    private var emptyOrLoadingRows: some View {
        if model.syncPhase.isSyncing {
            // Never "No chats yet" while the roster is still arriving (UX-03).
            ForEach(0..<Self.skeletonRowCount, id: \.self) { index in
                TaoChatSkeletonRow(seed: index)
                    .selectionDisabled()
            }
            .redacted(reason: .placeholder)
        } else {
            Text(String(localized: "No chats yet", comment: "Sidebar caption with an empty roster"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .selectionDisabled()
        }
    }

    // MARK: Row menu (§4.14.3)

    @ViewBuilder
    private func rowMenu(for contact: TaoContact) -> some View {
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

        if model.unreadCount(for: contact.id) > 0 {
            Button {
                model.markChatRead(contact.id)
            } label: {
                Label(
                    String(localized: "Mark as Read", comment: "Chat row menu item"),
                    systemImage: "checkmark.message"
                )
            }
        } else {
            Button {
                model.markChatUnread(contact.id)
            } label: {
                Label(
                    String(localized: "Mark as Unread", comment: "Chat row menu item"),
                    systemImage: "message.badge"
                )
            }
        }
        TaoMuteMenuItem(host: model, chatID: contact.id)

        // We is no contact: no Contact Info and nothing to remove (design-spec §4.17.1). A group has
        // Group Info and Leave Group… (docs/group-chats.md §6.3).
        if contact.isGroup {
            Button {
                showContactInfo(contact.id)
            } label: {
                Label(TaoGroupText.groupInfo, systemImage: "info.circle")
            }
            if model.canLeaveGroup(contact.id) {
                Divider()
                Button(role: .destructive) {
                    model.beginLeaveGroup(contact.id)
                } label: {
                    Label(TaoGroupText.leaveGroup, systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        } else if !contact.isWe {
            Button {
                showContactInfo(contact.id)
            } label: {
                Label(
                    String(localized: "Contact Info", comment: "Chat row menu item"),
                    systemImage: "info.circle"
                )
            }
        }

        if contact.accountID != model.account?.accountID, !contact.isSharedChat {
            Divider()
            Button(role: .destructive) {
                contactPendingRemoval = contact
            } label: {
                Label("Remove Contact...", systemImage: "trash")
            }
        }
    }

    // MARK: Order and search

    /// `chatListContacts` re-ordered by what is currently on screen. Contacts the displayed order
    /// does not know about (new ones) keep their place in the model's order, and removed ones vanish
    /// at once — only *reordering* waits.
    private func displayed(_ chats: [TaoContact]) -> [TaoContact] {
        guard !displayedOrder.isEmpty else { return chats }
        let byID = Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = displayedOrder.compactMap { byID[$0] }
        let placed = Set(result.map(\.id))
        for contact in chats where !placed.contains(contact.id) {
            result.append(contact)
        }
        return result
    }

    private func applyPendingOrder() async {
        guard let order = pendingOrder else { return }
        let elapsed = Date().timeIntervalSince(lastReorder)
        if elapsed < Self.reorderInterval, !displayedOrder.isEmpty {
            let wait = Self.reorderInterval - elapsed
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
        }
        // No animation at all while VoiceOver runs (spec §2.8).
        let animation: Animation? = (reduceMotion || isVoiceOverRunning)
            ? nil
            : .easeInOut(duration: Self.reorderAnimationDuration)
        withAnimation(animation) {
            displayedOrder = order
        }
        lastReorder = Date()
        pendingOrder = nil
    }

    /// M-LIST-01 kept: the trimmed query matched against the display name, the account id and the
    /// row's own preview string — case- and diacritic-insensitively (G-22).
    private func matchesQuery(_ contact: TaoContact, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        if contact.displayName.localizedStandardContains(query) { return true }
        if contact.accountID.localizedStandardContains(query) { return true }
        return model.lastMessage(for: contact.id)?.localizedStandardContains(query) ?? false
    }

    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Row

/// One chat row (design-spec §4.3.1 anatomy at the Mac metrics of §4.3.2): avatar 40, name, badges,
/// time, two-line preview, unread badge. Every value arrives as a plain value, so the row re-renders
/// only when its own inputs change.
struct TaoChatRow: View {
    let contact: TaoContact
    let lastMessage: TaoChatMessage?
    let unreadCount: Int
    let isPinned: Bool
    let isTyping: Bool
    let isOnline: Bool
    /// The unsent text of this chat, or nil (G-05). Non-empty means the row shows a "Draft:" rung
    /// instead of the last message (§4.3.1 preview priority).
    var draft: String?
    /// Where a video avatar the avatar's click plays is fetched from, if it is not on disk yet.
    var serverURL = ""
    /// We: the name of the last message's author, which the preview opens with (design-spec §4.17.1).
    var authorName: String?
    /// docs/client.md "Frozen accounts": `frozen_contact_badge` after the name, the avatar at 50 %.
    var isFrozen = false
    /// docs/client-ui.md §4.3.1 "Muted chats": the crossed bell after the name, the badge grey.
    var isMuted = false

    private var isUnread: Bool { unreadCount > 0 }

    /// typing → draft → last message → invitation (§4.3.1), the same order the iOS twin resolves.
    private var draftText: String? {
        guard !isTyping, let draft, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return draft
    }

    var body: some View {
        HStack(alignment: .top, spacing: TaoUIMetrics.space[4]) {
            // A video avatar plays once in place on a click, which never selects the row (§2.2).
            TaoRowContactAvatar(
                contact: contact,
                size: TaoUIMetrics.rowAvatar,
                isOnline: isOnline,
                surface: Self.avatarSurface,
                serverURL: serverURL
            )
            .opacity(isFrozen ? 0.5 : 1)

            VStack(alignment: .leading, spacing: TaoUIMetrics.space[0]) {
                HStack(spacing: TaoUIMetrics.space[1]) {
                    Text(contact.displayName)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if contact.isBot {
                        TaoKindBadge()
                    }

                    if isFrozen {
                        TaoFrozenBadge()
                    }

                    if isMuted {
                        TaoMutedBell()
                    }

                    Spacer(minLength: TaoUIMetrics.space[1])

                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }

                    if let timestamp = lastMessage?.timestamp {
                        Text(TaoUIDate.rowTimestamp(timestamp))
                            .font(.caption)
                            .foregroundStyle(isUnread ? AnyShapeStyle(TaoUIColor.accentText) : AnyShapeStyle(.secondary))
                    }
                }

                HStack(alignment: .top, spacing: TaoUIMetrics.space[1]) {
                    preview
                    Spacer(minLength: TaoUIMetrics.space[1])
                    TaoUnreadBadge(count: unreadCount, isMuted: isMuted)
                }
            }
        }
        .padding(.vertical, TaoUIMetrics.space[2])
        .frame(minHeight: 52 - 2 * TaoUIMetrics.space[2], alignment: .top)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityHint(Text(String(localized: "Opens chat", comment: "Accessibility hint of a chat row")))
        .taoPlayVideoAvatarAction(
            key: TaoRowContactAvatar.key(surface: Self.avatarSurface, contact: contact),
            accountID: contact.accountID,
            reference: contact.avatarVideo,
            serverURL: serverURL
        )
    }

    /// The chat list's name for its row avatars in the one-at-a-time player.
    static let avatarSurface = "chats"

    // MARK: Preview (§4.3.1 priority: typing → draft → last message → invitation)

    @ViewBuilder
    private var preview: some View {
        if isTyping {
            HStack(spacing: TaoUIMetrics.space[1]) {
                Text(Self.typingWord)
                TaoTypingIndicator()
            }
            .font(.caption)
            .foregroundStyle(TaoUIColor.accentText)
            .lineLimit(1)
        } else if let draftText {
            // Only the prefix is red (§4.3.1); the draft itself reads like any other preview. Two
            // styled `Text`s interpolated into one — `Text + Text` is deprecated as of macOS 26 and
            // warns on every clean build (fix round 2). Same two-`Text` shape as the iOS twin.
            let prefix = Text(String(localized: "Draft: ", comment: "Chat row preview prefix of an unsent draft"))
                .foregroundStyle(TaoUIColor.draftLabel)
            let body = Text(draftText).foregroundStyle(.secondary)
            Text("\(prefix)\(body)")
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: TaoUIMetrics.space[1]) {
                if let lastMessage, lastMessage.isOutgoing {
                    TaoDeliveryGlyph(
                        state: TaoDeliveryState(
                            isOutgoing: true,
                            isPending: lastMessage.deliveryState == .pending,
                            isRead: lastMessage.isRead
                        )
                    )
                    .foregroundStyle(.secondary)
                }

                Text(previewText)
                    .font(.caption)
                    .fontWeight(isUnread ? .semibold : .regular)
                    .foregroundStyle(isUnread ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        }
    }

    /// The row's words, without the delivery glyph: "You: " for my own messages, the unified
    /// attachment labels, and the "Say hello 👋" / "Bot · tap to start" invitations of §4.3.1
    /// (**Changed**: the account-id fallback is gone).
    private var previewText: String {
        guard let lastMessage else {
            return contact.isBot
                ? String(localized: "Bot · tap to start", comment: "Chat row preview of a bot with no messages")
                : String(localized: "Say hello 👋", comment: "Chat row preview of a person with no messages")
        }
        let text = lastMessage.rosterPreviewText ?? ""
        if let authorName, !lastMessage.isOutgoing {
            return TaoWe.preview(author: authorName, text: text)
        }
        guard lastMessage.isOutgoing else { return text }
        return String(localized: "You: \(text)", comment: "Chat row preview of my own last message")
    }

    private static var typingWord: String {
        String(localized: "typing", comment: "Chat row preview while the other side is typing")
    }

    /// "Open chat with <name>, <preview>, <time>, N unread" plus ", pinned" / ", bot" / ", typing"
    /// (spec §6.1). The presence dot's word rides here because the avatar is hidden inside this
    /// combined element (0c → M1 carried requirement).
    private var accessibilityLabel: String {
        var parts: [String] = [
            String(localized: "Open chat with \(contact.displayName)", comment: "Accessibility label of a chat row"),
        ]
        if isFrozen { parts.append(TaoSecurityStrings.frozenBadge) }
        if isMuted { parts.append(TaoMuteText.mutedChat) }
        if isTyping {
            parts.append(Self.typingWord)
        } else if let draftText {
            parts.append(draftText)
        } else {
            parts.append(previewText)
        }
        if let timestamp = lastMessage?.timestamp {
            parts.append(TaoUIDate.rowTimestamp(timestamp))
        }
        if unreadCount > 0 {
            parts.append(String(localized: "\(unreadCount) unread", comment: "Accessibility label of the unread badge"))
        }
        if isPinned {
            parts.append(String(localized: "pinned", comment: "Accessibility label part of a pinned chat row"))
        }
        if contact.isBot {
            parts.append(String(localized: "bot", comment: "Accessibility label part of a bot chat row"))
        }
        if isOnline {
            parts.append(String(localized: "Online", comment: "Accessibility value of the presence dot"))
        }
        if isTyping {
            parts.append(Self.typingWord)
        }
        if draftText != nil {
            parts.append(String(localized: "draft", comment: "Chat row accessibility: an unsent draft"))
        }
        return parts.joined(separator: ", ")
    }
}

/// One incoming contact request (spec §4.3.2, after §4.3.1 "Contact requests"): avatar 40, the name
/// over "Wants to add you", then **Decline** and **Accept**. While an answer is in flight both are
/// disabled and a spinner stands in for Accept. VoiceOver reads one element with the two answers as
/// its actions.
struct TaoContactRequestRow: View {
    let request: TaoContactRequest
    let accept: () -> Void
    let decline: () -> Void
    /// client-ui.md §4.22.4: **Block** beside Accept and Decline (it asks first), and Report in the
    /// row's menu — each only when the broker lists `blocks` / `reports`.
    var block: (() -> Void)? = nil
    var report: (() -> Void)? = nil
    @State private var isConfirmingBlock = false

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[4]) {
            TaoContactAvatar(contact: request.contact, size: TaoUIMetrics.rowAvatar, accessibilityHidden: true)
            // At the sidebar's usual widths the name rarely fits beside both buttons; then the
            // buttons go under it.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: TaoUIMetrics.space[3]) {
                    nameAndSubtitle
                    Spacer(minLength: TaoUIMetrics.space[1])
                    buttons
                }
                VStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
                    nameAndSubtitle
                    HStack(spacing: TaoUIMetrics.space[3]) { buttons }
                }
            }
        }
        .controlSize(.small)
        .padding(.vertical, TaoUIMetrics.space[2])
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(String(
            localized: "\(request.contact.displayName) wants to add you",
            comment: "Accessibility label of a contact request row"
        )))
        .accessibilityAction(named: Text(Self.acceptTitle), accept)
        .accessibilityAction(named: Text(Self.declineTitle), decline)
        .contextMenu {
            if let report {
                Button(action: report) {
                    Label(TaoSecurityStrings.reportContact(request.contact.displayName), systemImage: "exclamationmark.bubble")
                }
            }
        }
        .taoBlockConfirmation(name: request.contact.displayName, isPresented: $isConfirmingBlock) { block?() }
    }

    private var nameAndSubtitle: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[0]) {
            Text(request.contact.displayName)
                .fontWeight(.semibold)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(String(localized: "Wants to add you", comment: "Subtitle of a contact request row"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var buttons: some View {
        if block != nil {
            Button(TaoSecurityStrings.blockButton) { isConfirmingBlock = true }
                .buttonStyle(.bordered)
                .disabled(request.isAnswering)
        }
        Button(Self.declineTitle, action: decline)
            .buttonStyle(.bordered)
            .disabled(request.isAnswering)
        if request.isAnswering {
            ProgressView()
                .controlSize(.small)
        } else {
            Button(Self.acceptTitle, action: accept)
                .buttonStyle(.borderedProminent)
                .tint(TaoUIColor.accentFill)
        }
    }

    private static var acceptTitle: String {
        String(localized: "Accept", comment: "Contact request row button")
    }

    private static var declineTitle: String {
        String(localized: "Decline", comment: "Contact request row button")
    }
}

/// One redacted placeholder row, shown while the startup sync runs with an empty roster.
private struct TaoChatSkeletonRow: View {
    let seed: Int

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[4]) {
            Circle()
                .fill(.quaternary)
                .frame(width: TaoUIMetrics.rowAvatar, height: TaoUIMetrics.rowAvatar)
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[1]) {
                Text(String(repeating: "M", count: 6 + seed % 4))
                    .fontWeight(.semibold)
                Text(String(repeating: "m", count: 14 + seed % 7))
                    .font(.caption)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, TaoUIMetrics.space[2])
        .accessibilityHidden(true)
    }
}

// MARK: - Me-bar

/// The sidebar footer (design-spec §3.5, §4.3.2): who I am and how the connection is doing, with the
/// two doors that used to live in the toolbar — Share My Contact and Settings (M-LIST-07 moved).
struct TaoMeBar: View {
    @Bindable var model: TaoClientModel
    @Environment(\.openSettings) private var openSettings
    @AppStorage("taos.settingsTab") private var settingsTab = TaoSettingsTab.general.rawValue

    private var connection: TaoConnectionState {
        TaoConnectionState.resolve(
            isOnline: model.isClientOnline,
            isSyncing: model.syncPhase.isSyncing,
            reconnectIn: model.clientReconnectDelaySeconds
        )
    }

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[4]) {
            // Two doors into two rooms (§3.5, §4.3.2): the name and photo open Settings › General,
            // where they live; the connection line opens Advanced › Connection & Activity, where the
            // status, the sync phase and the Activity log are. M1 pointed both at General because
            // the Advanced tab did not exist yet (M1 → M6 carried requirement).
            avatar

            VStack(alignment: .leading, spacing: 1) {
                Button {
                    showSettings(tab: TaoSettingsTab.general.rawValue)
                } label: {
                    Text(model.accountsHost?.titleAmongSeveral(of: model) ?? model.displayName)
                        .font(.callout)
                        .lineLimit(1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(model.displayName))
                .accessibilityHint(Text(String(
                    localized: "Opens settings",
                    comment: "Accessibility hint of the me-bar"
                )))

                Button {
                    showSettings(tab: TaoSettingsTab.advanced.rawValue)
                } label: {
                    HStack(spacing: TaoUIMetrics.space[1]) {
                        TaoConnectionDot(state: connection)
                        Text(connection.text)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(connection.text))
                .accessibilityHint(Text(String(
                    localized: "Opens connection and activity settings",
                    comment: "Accessibility hint of the me-bar connection line"
                )))
            }

            Spacer(minLength: TaoUIMetrics.space[1])

            Button {
                model.beginSharingContact()
            } label: {
                Label("Share My Contact", systemImage: TaoCodeSymbol.baukode)
            }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            .help("Share my contact")

            SettingsLink {
                Label("Settings", systemImage: "gearshape")
            }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            .help("Open settings")
        }
        .padding(.horizontal, TaoUIMetrics.space[5])
        .padding(.vertical, TaoUIMetrics.space[4])
    }

    /// docs/client-ui.md "Accounts": the menu of the accounts. Without a host (tests) the picture opens
    /// Settings, like the name beside it.
    @ViewBuilder
    private var avatar: some View {
        let picture = TaoUIAvatar(
            // G-37, as for a contact's photo: my own avatar is decoded to the 24 pt circle the me-bar
            // draws, not to whatever the picker handed over.
            image: model.profileAvatar
                .flatMap { TaoImageThumbnail.filling($0.data, points: TaoUIMetrics.headerAvatar) }
                .map(Image.init(nsImage:)),
            name: model.displayName,
            seed: model.account?.accountID ?? model.displayName,
            size: TaoUIMetrics.headerAvatar,
            accessibilityHidden: true
        )
        if let host = model.accountsHost {
            Menu { TaoAccountMenuItems(host: host) } label: {
                picture.modifier(TaoOtherAccountsDot(isShown: host.hasUnreadElsewhere))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(Text(TaoAccountsText.accounts))
            .help(Text(TaoAccountsText.accounts))
        } else {
            Button { showSettings(tab: TaoSettingsTab.general.rawValue) } label: { picture }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
        }
    }

    /// The connection line and the name open the same room: Settings, on the tab that owns what was
    /// clicked (spec §3.5; the tabs themselves are regrouped in M6).
    private func showSettings(tab: String) {
        settingsTab = tab
        openSettings()
    }
}

// MARK: - Focus bridge (§5.1.4)

/// ⌘J's other half: a zero-size view attached as the chat list's `.background` that walks **up** to
/// the nearest ancestor holding the list's table and makes it first responder. Walking up from
/// itself (rather than searching down from the window) means another List or Table in the window can
/// never be focused by mistake, and it records the table it found so `TaoKeyboardShortcutBridge` can
/// ask "is the chat list focused?" about that exact view (UX-52).
struct RosterFocusBridge: NSViewRepresentable {
    let focusRequest: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(focusRequest: focusRequest)
    }

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // Find the table once per window, so its identity is known before the first ⌘J. The lookup
        // repeats only while it has not succeeded (the List's table appears a runloop turn later).
        if context.coordinator.table?.window == nil {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let table = Self.enclosingTable(of: nsView) else { return }
                    context.coordinator.table = table
                    TaoRosterTableRegistry.shared.record(table)
                }
            }
        }
        guard context.coordinator.focusRequest != focusRequest else { return }
        context.coordinator.focusRequest = focusRequest
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let window = nsView.window, let table = Self.enclosingTable(of: nsView) else { return }
                context.coordinator.table = table
                TaoRosterTableRegistry.shared.record(table)
                window.makeFirstResponder(table)
            }
        }
    }

    /// The nearest ancestor of this view that contains the list's `NSTableView` / `NSOutlineView`.
    private static func enclosingTable(of view: NSView) -> NSView? {
        var ancestor: NSView? = view.superview
        while let current = ancestor {
            if let table = firstTable(in: current) {
                return table
            }
            ancestor = current.superview
        }
        return nil
    }

    private static func firstTable(in view: NSView) -> NSView? {
        if view is NSOutlineView || view is NSTableView {
            return view
        }
        for subview in view.subviews {
            if let found = firstTable(in: subview) {
                return found
            }
        }
        return nil
    }

    final class Coordinator {
        var focusRequest: Int
        weak var table: NSView?

        init(focusRequest: Int) {
            self.focusRequest = focusRequest
        }
    }
}

/// The tables the sidebar bridges have found, one per window. "The chat list is focused" means the
/// key window's first responder is **this window's** recorded table — not merely some table
/// (M-KB-08 PRESERVE, hardened per §5.1.4).
@MainActor
final class TaoRosterTableRegistry {
    static let shared = TaoRosterTableRegistry()

    private var tables: [ObjectIdentifier: WeakBox] = [:]

    private struct WeakBox {
        weak var view: NSView?
    }

    private init() {}

    func record(_ table: NSView) {
        guard let window = table.window else { return }
        tables[ObjectIdentifier(window)] = WeakBox(view: table)
        // Drop entries whose window or table is gone.
        tables = tables.filter { $0.value.view?.window != nil }
    }

    /// True when `responder` is the chat-list table of `window`, or a subview of it.
    func isChatList(_ responder: NSResponder?, in window: NSWindow?) -> Bool {
        guard let window, let table = tables[ObjectIdentifier(window)]?.view else { return false }
        var current = responder as? NSView
        while let view = current {
            if view === table { return true }
            current = view.superview
        }
        return false
    }
}
