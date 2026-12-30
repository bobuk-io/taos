//
//  TaoIOSChatsList.swift
//  TaoSiOS
//
//  The Chats list (design-spec §4.3.1): a real `List` over `model.chatListContacts` — so it has
//  swipe actions, a pressed highlight and an iPad selection. Selection and path are model state
//  (G-29); the search text and the sheets are view state.
//
//  Step I1 replaced the pre-redesign roster (ScrollView + LazyVStack + NavigationLink), its empty
//  card and the bottom status bar. `TaoIOSAvatarView` went with them: every avatar now comes from
//  the shared `TaoUIAvatar` through `TaoIOSContactAvatar`.
//
//  **Container (fixed in step I2).** iPad keeps the `NavigationSplitView` of spec §3.4; iPhone is a
//  plain `NavigationStack` whose path is derived from the model. I1 used the split view on both and
//  put a second `NavigationStack` in its detail column — and a navigation stack nested in a split
//  view column silently loses its navigation bar (the chat header and **Talk** never appeared) and
//  renders a pushed page as SwiftUI's yellow placeholder. Evidence: `shots/I2/probe-chat.png` (the
//  nested stack: no header at all) versus `shots/I2/probe-chat2.png` (same build without it: header,
//  Talk and the probe item all render). Both containers still write every navigation value through
//  the model's equality-gated setters, so G-29 is unchanged.
//

import SwiftUI
import UIKit

/// One page of the iPhone Chats stack. It is a **projection** of the model's `selectedChatID` and
/// `chatPath` (spec §3.6), not a second source of truth: the binding in `phonePathBinding` builds it
/// on read and writes both model values back on every change, SwiftUI's own pops included.
enum TaoIOSPhoneRoute: Hashable {
    case chat(String)
    case page(TaoIOSChatRoute)
}

struct TaoIOSChatsSplitView: View {
    @Bindable var model: TaoIOSModel
    @Binding var activeSheet: TaoIOSSheet?
    let idiom: UIUserInterfaceIdiom

    @State private var searchText = ""
    @State private var isShowingHistorySearch = false
    /// The iPad sidebar's Mini Apps sheet; the iPhone has its Apps tab instead.
    @State private var isShowingMiniApps = false
    @State private var contactPendingRemoval: TaoIOSContact?
    @State private var isShowingNewChatPopover = false
    /// The order actually on screen. It follows `model.chatListContacts`, but at most once a
    /// second and never while the list is being scrolled (spec §4.3.1 "Reorder rules").
    @State private var displayedOrder: [String] = []
    @State private var pendingOrder: [String]?
    @State private var lastOrderApplied = Date.distantPast
    @State private var isScrolling = false
    @State private var orderRetryTask: Task<Void, Never>?
    @State private var columnVisibility = TaoIOSChatsSplitView.initialColumnVisibility()
    #if DEBUG
    /// What the last `navigate(to:)` left selected, and when — the console note of `selectionBinding`
    /// compares foreign selection writes against it (step I1 review, finding 3).
    @State private var routedSelection: String?
    @State private var routedSelectionDate = Date.distantPast
    #endif

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    /// How long a reorder waits before it is applied.
    private static let reorderInterval: TimeInterval = 1

    /// Which host in this window is live (§4.21 "Host"): the roots below are covered by **any**
    /// presentation the window root can raise — `activeSheet` and the forward picker (G-21) — so a
    /// `report(…)` raised while one is up draws its toast there, not on the chat underneath.
    private var isRootTopmost: Bool {
        activeSheet == nil && model.forwardRequest == nil
    }

    /// `.automatic` is the system behaviour spec §3.4 asks for: the iPad sidebar shows side by side
    /// in landscape and overlays in portrait.
    ///
    /// DEBUG demo launches on iPad start at `.all` instead, because iPadOS 26's windowing refuses
    /// the simulator's programmatic rotation to landscape ("The current windowing mode does not
    /// allow for programmatic changes to interface orientation", step 0c), and a portrait shot
    /// would evidence neither the sidebar, the me-bar nor the New Chat popover. It is presentation
    /// of an unchanged layout, like the macOS demo's `appearsActive` (step 0c).
    private static func initialColumnVisibility() -> NavigationSplitViewVisibility {
        #if DEBUG
        if TaoIOSDemoLaunchOptions.current != nil, UIDevice.current.userInterfaceIdiom == .pad {
            return .all
        }
        #endif
        return .automatic
    }

    var body: some View {
        if idiom == .pad {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                sidebar
                    .taoIOSSidebarWidth(isPad: true)
            } detail: {
                detail
            }
            .taoIOSSplitStyle(isPad: true)
        } else {
            NavigationStack(path: phonePathBinding) {
                sidebar
                    .navigationDestination(for: TaoIOSPhoneRoute.self) { route in
                        phoneDestination(route)
                    }
            }
        }
    }

    // MARK: Sidebar

    /// The account's name with several of them; on iPhone the connection says its own when it is not on.
    private func chatsTitle(_ connection: TaoIOSConnectionState) -> String {
        let chats = model.accountsHost?.titleAmongSeveral(of: model) ?? String(localized: "Chats", comment: "Title of the chats list")
        return idiom == .pad || connection == .connected ? chats : connection.chatsTitle
    }

    private var sidebar: some View {
        let ordered = model.chatListContacts          // computed once per body (plan §3.3)
        let rows = displayedRows(ordered)
        let connection = TaoIOSConnectionState.resolve(
            isOnline: model.isClientOnline,
            isSyncing: model.syncPhase.isSyncing
        )
        let list = miniAppsEntry(chatListSurface(rows: rows))
        return list
        .navigationTitle(chatsTitle(connection))
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            sidebarToolbar(connection)
            ToolbarItem(placement: .topBarLeading) {
                TaoIOSQuickActionsMenu(
                    model: model,
                    idiom: idiom,
                    addContact: { activeSheet = .addContact },
                    showQR: { activeSheet = .shareContact },
                    searchMessages: { isShowingHistorySearch = true }
                )
            }
        }
        .sheet(isPresented: $isShowingHistorySearch) {
            TaoHistorySearchView(documents: model.historySearchDocuments, open: model.openHistorySearchResult)
        }
        .safeAreaInset(edge: .bottom) {
            if idiom == .pad {
                TaoIOSPadMeBar(model: model, connection: connection)
            }
        }
        .taoIOSToastHost(model: model, isTopmost: isRootTopmost)
        .taoIOSDemoStage("chats rows=\(rows.count)")
        .onScrollPhaseChange { _, phase in
            isScrolling = phase != .idle
            if !isScrolling { applyPendingOrder() }
        }
        .onChange(of: ordered.map(\.id), initial: true) { _, ids in
            pendingOrder = ids
            applyPendingOrder()
        }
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
        #if DEBUG
        .taoIOSDemoChatsRoute(searchText: $searchText, isShowingNewChatPopover: $isShowingNewChatPopover)
        .onChange(of: model.navigationEvent, initial: true) { _, _ in
            routedSelection = model.selectedChatID
            routedSelectionDate = Date()
        }
        #endif
    }

    private func chatListSurface(rows: [TaoIOSChatRowModel]) -> some View {
        // iPad: the split view's own selection opens the chat. iPhone: no selection binding — the
        // List deselects its row during a push, which would otherwise pop the chat straight back.
        let selection = idiom == .pad ? selectionBinding : .constant(nil)
        return List(selection: selection) {
            contactRequestRows
            chatRows(rows)
        }
        .scrollContentBackground(.hidden)
        .background(TaoUIColor.chatBackground)
        .taoIOSChatListStyle(isPad: idiom == .pad)
        .scrollDismissesKeyboard(.immediately)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: Text(String(localized: "Search", comment: "Search field of the chats list"))
        )
        .onSubmit(of: .search) {
            if let first = rows.first { open(first.contact) }
        }
        .refreshable { await model.pollInbox(isUserInitiated: true) }
        .overlay { emptyState(rowCount: rows.count + (model.showsSystemFeed ? 1 : 0)) }
    }

    /// Spec §4.3.1 "Contact requests": a "Requests" section above the pinned chats while there are
    /// requests and no search. Its rows open nothing — no selection, no swipe actions, no menu.
    @ViewBuilder
    private var contactRequestRows: some View {
        if !model.contactRequests.isEmpty, searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Section {
                ForEach(model.contactRequests) { request in
                    TaoIOSContactRequestRow(
                        request: request,
                        accept: { Task { await model.acceptContactRequest(request) } },
                        decline: { Task { await model.declineContactRequest(request) } },
                        block: model.supportsBlocks ? { Task { await model.blockContactRequest(request) } } : nil,
                        report: model.supportsReports ? {
                            model.reportTarget = TaoReportTarget(accountID: request.id, name: request.contact.displayName, chatID: nil)
                        } : nil
                    )
                    // ForEach tags every row with its id, which the iPad selection would take.
                    .selectionDisabled()
                    .listRowBackground(TaoUIColor.chatBackground)
                }
            } header: {
                Text(String(localized: "Requests", comment: "Chats list section of incoming contact requests"))
            }
        }
    }

    @ViewBuilder
    private func chatRows(_ rows: [TaoIOSChatRowModel]) -> some View {
        if showsSkeletons {
            ForEach(0..<6, id: \.self) { _ in
                TaoIOSChatRowSkeleton()
            }
        } else {
            // docs/client.md "System messages": the Server feed sorts among the chats by its last
            // line; it is not a contact, so a search does not list it.
            let feedIndex = systemFeedIndex(in: rows)
            contactRows(Array(rows.prefix(feedIndex ?? rows.count)))
            if let feedIndex {
                systemFeedRow
                contactRows(Array(rows.dropFirst(feedIndex)))
            }
        }
    }

    /// The Server feed's place among `rows`, or nil while it has no line or a search is on.
    private func systemFeedIndex(in rows: [TaoIOSChatRowModel]) -> Int? {
        guard model.showsSystemFeed, searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let date = model.systemFeed.lastLine?.date else { return nil }
        return TaoSystemFeed.rowIndex(
            ids: rows.map(\.contact.id), isPinned: model.isChatPinned, lastActivity: model.lastActivityDate(for:), feedDate: date
        )
    }

    @ViewBuilder
    private var systemFeedRow: some View {
        let row = TaoSystemFeedRow(
            title: model.systemFeedTitle,
            lastLine: model.systemFeed.lastLine,
            unreadCount: model.systemFeedUnreadCount,
            chatName: model.mutedChatName,
            markRead: { model.markSystemFeedRead() }
        )
        if idiom == .pad {
            row
                .tag(TaoSystemFeed.chatID)
                .listRowBackground(TaoUIColor.chatBackground)
        } else {
            NavigationLink(value: TaoIOSPhoneRoute.chat(TaoSystemFeed.chatID)) { row }
                .listRowBackground(TaoUIColor.chatBackground)
        }
    }

    @ViewBuilder
    private func contactRows(_ rows: [TaoIOSChatRowModel]) -> some View {
        ForEach(rows, id: \.contact.id) { row in
            rowLabel(row)
                .tag(row.contact.id)
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    unreadSwipeButton(row)
                    pinSwipeButton(row)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if row.contact.accountID != model.account?.accountID {
                        Button(role: .destructive) {
                            contactPendingRemoval = row.contact
                        } label: {
                            Label(
                                String(localized: "Remove", comment: "Swipe action: remove a contact"),
                                systemImage: "trash"
                            )
                        }
                    }
                }
                .contextMenu {
                    rowMenu(row)
                } preview: {
                    TaoIOSChatMiniPreview(
                        contact: row.contact,
                        messages: model.messages(for: row.contact.id).suffix(8)
                    )
                }
        }
    }

    @ToolbarContentBuilder
    private func sidebarToolbar(_ connection: TaoIOSConnectionState) -> some ToolbarContent {
        if idiom != .pad {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    model.navigate(to: .settings(.connection), idiom: idiom)
                } label: {
                    TaoIOSConnectionDot(state: connection)
                        .frame(width: TaoUIMetrics.minHitTarget, height: TaoUIMetrics.minHitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(connection.accessibilityLabel))
                .accessibilityValue(Text(model.status))
                .accessibilityShowsLargeContentViewer {
                    Label(connection.text, systemImage: "circle.fill")
                }
            }
            // A large-title bar has no slot beside its title, so the sync spinner sits next to the
            // lamp it belongs to.
            if connection.isSyncing {
                ToolbarItem(placement: .topBarLeading) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                if idiom == .pad {
                    isShowingNewChatPopover = true
                } else {
                    activeSheet = .newChat
                }
            } label: {
                Label(
                    String(localized: "New Chat", comment: "Toolbar button that opens the contacts directory"),
                    systemImage: "square.and.pencil"
                )
            }
            .accessibilityInputLabels(["New chat", "Compose"])
            .accessibilityShowsLargeContentViewer()
            .popover(isPresented: $isShowingNewChatPopover) {
                TaoIOSContactsDirectory(
                    model: model,
                    mode: .popover,
                    activeSheet: $activeSheet,
                    dismiss: { isShowingNewChatPopover = false }
                )
                .frame(minWidth: 380, minHeight: 560)
            }
        }
        if idiom == .pad {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    activeSheet = .addContact
                } label: {
                    Label(
                        String(localized: "Add Contact", comment: "Toolbar button that opens the Add Contact sheet"),
                        systemImage: "person.badge.plus"
                    )
                }
                .accessibilityShowsLargeContentViewer()
            }
            // The iPad has no tab bar, so Mini Apps get a button of their own beside the primary
            // actions — never an item of the ⋯ menu — whenever the server has them (§4.3.2).
            if model.supportsMiniApps {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isShowingMiniApps = true
                    } label: {
                        Label(
                            String(localized: "Mini Apps", comment: "iPad sidebar toolbar button"),
                            systemImage: "square.grid.2x2"
                        )
                    }
                    .accessibilityShowsLargeContentViewer()
                }
            }
        }
    }

    /// The iPad Apps button's sheet, and the refresh that tells whether the server has Mini Apps —
    /// which decides that button and the iPhone Apps tab's page (§4.3.2).
    private func miniAppsEntry<Content: View>(_ content: Content) -> some View {
        content
            .sheet(isPresented: $isShowingMiniApps) { TaoMiniAppLaunchpad(model: model) }
            .task(id: model.serverURL + "|" + (model.account?.accountID ?? "") + "|" + model.deviceID) {
                try? await model.refreshMiniApps()
            }
    }

    @ViewBuilder
    private func emptyState(rowCount: Int) -> some View {
        if rowCount == 0, !showsSkeletons {
            if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else if model.listedContacts.isEmpty, model.contactRequests.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Chats Yet")
                    } icon: {
                        TaoIOSEnsoMark(size: 64)
                            .foregroundStyle(.secondary)
                    }
                } description: {
                    Text("Add the people you want to talk to, or show them your QR code.")
                } actions: {
                    Button("Add Contact") { activeSheet = .addContact }
                        .taoProminentButtonStyle()
                    Button("Show My QR Code") { activeSheet = .shareContact }
                }
            }
        }
    }

    /// Startup sync with an empty roster: six redacted rows, never "No Chats Yet" (UX-03).
    private var showsSkeletons: Bool {
        model.syncPhase.isSyncing && model.listedContacts.isEmpty
    }

    // MARK: Detail

    /// The iPad detail column: the chat itself, with no navigation container of its own. Contact
    /// Info is the inspector there (spec §3.4), and "See All" pushes inside the inspector's own
    /// stack, so nothing on iPad needs `chatPath`.
    @ViewBuilder
    private var detail: some View {
        // The **id**, not the resolved contact: a contact removed on another device must reach the
        // chat view's "Contact Missing" state (I-CONT-05) rather than leave the detail blank.
        if model.selectedChatID == TaoSystemFeed.chatID {
            systemFeedPage
        } else if let contactID = model.selectedChatID {
            TaoIOSChatView(
                model: model,
                contactID: contactID,
                idiom: idiom,
                isTopmost: isRootTopmost
            )
        } else {
            TaoIOSNoChatSelected(
                hasContacts: !model.listedContacts.isEmpty,
                newChat: { presentNewChatFromDetail() },
                addContact: { activeSheet = .addContact }
            )
            #if DEBUG
            // `-TaoSDemoRoute newchat:detail`: hide the sidebar, then press this room's own New
            // Chat — the sequence the I1 review round 2 asked for evidence of.
            .taoIOSDemoNoChatNewChat(columnVisibility: $columnVisibility) {
                presentNewChatFromDetail()
            }
            #endif
        }
    }

    /// docs/client.md "System messages": the Server feed, read-only; opening it reads it.
    private var systemFeedPage: some View {
        TaoSystemFeedView(
            feed: model.systemFeed, title: model.systemFeedTitle, chatName: model.mutedChatName,
            openChat: { model.navigate(to: .chat(contactID: $0, messageID: nil), idiom: idiom) }
        ) {
            model.markSystemFeedRead()
        }
    }

    /// The iPhone stack's pages: the chat, then whatever the model's `chatPath` carries.
    @ViewBuilder
    private func phoneDestination(_ route: TaoIOSPhoneRoute) -> some View {
        switch route {
        case .chat(TaoSystemFeed.chatID):
            systemFeedPage
                .toolbar(.hidden, for: .tabBar)
        case let .chat(contactID):
            TaoIOSChatView(
                model: model,
                contactID: contactID,
                idiom: idiom,
                isTopmost: isRootTopmost
            )
            // The composer owns the bottom edge while a chat fills the screen.
            .toolbar(.hidden, for: .tabBar)
        case let .page(page):
            switch page {
            case let .contactInfo(contactID, _) where TaoGroups.isGroupID(contactID):
                TaoGroupInfoView(host: model, groupID: contactID, embedsNavigation: false)
                    .toolbar(.hidden, for: .tabBar)
            case let .contactInfo(contactID, origin):
                if let contact = model.contact(withID: contactID) {
                    TaoIOSContactInfo(
                        model: model,
                        contact: contact,
                        placement: .push(origin: origin),
                        idiom: idiom,
                        isTopmost: isRootTopmost
                    )
                    .toolbar(.hidden, for: .tabBar)
                }
            case let .sharedItems(contactID, kind):
                if let contact = model.contact(withID: contactID) {
                    TaoIOSSharedItemsPage(
                        model: model,
                        contact: contact,
                        kind: kind,
                        isTopmost: isRootTopmost
                    )
                    .toolbar(.hidden, for: .tabBar)
                }
            }
        }
    }

    /// The **detail's** own New Chat (spec §3.4 lists the action, not its container). It opens the
    /// New Chat *sheet* — the one the iPhone already uses, at form size on iPad — and not the
    /// sidebar's ✎ popover: that popover is anchored to a toolbar item of the sidebar column, and
    /// "No Chat Selected" is exactly the room in which the sidebar may be off screen (the user
    /// collapsed it, or the portrait overlay dismissed itself on the tap that reached this button).
    /// A popover whose anchor is not on screen either does nothing or throws in UIKit, so the
    /// detail gets its own door (I1 review round 2). The ✎ item keeps the popover: its anchor is by
    /// definition on screen whenever it can be tapped.
    private func presentNewChatFromDetail() {
        activeSheet = .newChat
    }

    // MARK: Bindings

    /// Every write goes through the model's equality-gated setter — including SwiftUI's own, when
    /// a collapsed split view writes nil on a back swipe (spec §3.6).
    private var selectionBinding: Binding<String?> {
        Binding(
            get: { model.selectedChatID },
            set: { newValue in
                #if DEBUG
                // One iPad demo launch in nine ended on the *first* sidebar row instead of the
                // routed chat (step I1 review, finding 3): something wrote a selection through this
                // binding right after the route — a focus-follows-selection write from the attached
                // hardware keyboard is the prime suspect. It is not reproducible, so nothing is
                // guarded here (a blind guard would swallow a real tap); instead the next
                // occurrence leaves a line in the launch console naming the two ids and the delay,
                // which is what a fix would need. Compiled out of Release.
                TaoIOSDemoDirector.noteSelectionOverride(
                    newValue,
                    routed: routedSelection,
                    routedAt: routedSelectionDate
                )
                #endif
                if newValue != nil {
                    searchText = ""
                }
                model.selectChat(newValue)
            }
        )
    }

    /// The iPhone stack's path, projected from the model (spec §3.6): the selected chat first, then
    /// its pages. SwiftUI's own writes — a back swipe, a pop — come back through the setter and land
    /// on the same equality-gated model setters the programmatic route uses.
    private var phonePathBinding: Binding<[TaoIOSPhoneRoute]> {
        Binding(
            get: {
                guard let contactID = model.selectedChatID else { return [] }
                return [.chat(contactID)] + model.chatPath.map(TaoIOSPhoneRoute.page)
            },
            set: { newValue in
                var contactID: String?
                var pages: [TaoIOSChatRoute] = []
                for element in newValue {
                    switch element {
                    case let .chat(id): contactID = id
                    case let .page(page): pages.append(page)
                    }
                }
                if contactID != nil {
                    searchText = ""
                }
                // `selectChat` clears the path, so it goes first and the pages follow.
                model.selectChat(contactID)
                model.setChatPath(pages)
            }
        )
    }

    private func open(_ contact: TaoIOSContact) {
        searchText = ""
        model.navigate(to: .chat(contactID: contact.id, messageID: nil), idiom: idiom)
    }

    // MARK: Rows

    /// The row itself. On iPad the split view's selection opens the chat, so the row is the plain
    /// label; on iPhone it is a `NavigationLink` whose value lands in `phonePathBinding` — a
    /// `List(selection:)` alone only responds to taps in edit mode outside a split view.
    @ViewBuilder
    private func rowLabel(_ row: TaoIOSChatRowModel) -> some View {
        if idiom == .pad {
            TaoIOSChatRow(row: row)
                .listRowBackground(TaoUIColor.chatBackground)
        } else {
            NavigationLink(value: TaoIOSPhoneRoute.chat(row.contact.id)) {
                TaoIOSChatRow(row: row)
            }
            .listRowBackground(TaoUIColor.chatBackground)
        }
    }

    /// The rows to draw: `displayedOrder` first (so a reorder never moves a row under a finger),
    /// then anything new that has not been folded in yet, filtered by the search field.
    private func displayedRows(_ ordered: [TaoIOSContact]) -> [TaoIOSChatRowModel] {
        var byID: [String: TaoIOSContact] = [:]
        for contact in ordered {
            byID[contact.id] = contact
        }
        var seen = Set<String>()
        var result: [TaoIOSContact] = []
        for id in displayedOrder {
            guard let contact = byID[id], seen.insert(id).inserted else { continue }
            result.append(contact)
        }
        for contact in ordered where !seen.contains(contact.id) {
            result.append(contact)
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.compactMap { contact in
            let row = rowModel(for: contact)
            guard !query.isEmpty else { return row }
            // M-LIST-01's predicate, now on iOS: name, account id or the row's own preview.
            let matches = [contact.displayName, contact.accountID, row.preview.text]
                .contains { $0.localizedStandardContains(query) }
            return matches ? row : nil
        }
    }

    private func rowModel(for contact: TaoIOSContact) -> TaoIOSChatRowModel {
        let last = model.lastMessage(for: contact.id)
        return TaoIOSChatRowModel(
            contact: contact,
            preview: TaoIOSChatRowPreview.resolve(
                isTyping: model.isTyping(contact.id),
                // G-05 (step I5): the chat's unsent draft, and nothing while it is editing — and
                // nothing for the chat that is **open** (§4.3.1 preview priority 2, the macOS twin's
                // rule). On iPad the sidebar sits beside the composer, so without this the open
                // chat's own row flips from "You: …" to "Draft: …" and re-renders on every keystroke
                // (review round 1; backlog #24/#30).
                draft: contact.id == model.selectedChatID ? nil : model.draft(for: contact.id),
                lastMessage: last,
                isBot: contact.isBot,
                authorName: last?.authorAccountID.map(model.weAuthorName)
            ),
            timestamp: last.map { TaoUIDate.rowTimestamp($0.timestamp) },
            unreadCount: model.unreadCount(for: contact.id),
            isPinned: model.isChatPinned(contact.id),
            isOnline: model.isContactOnline(contact.id),
            serverURL: model.serverURL,
            isFrozen: !contact.isSharedChat && model.isFrozenContact(contact.accountID),
            isMuted: model.isChatMuted(contact.id)
        )
    }

    @ViewBuilder
    private func unreadSwipeButton(_ row: TaoIOSChatRowModel) -> some View {
        let contactID = row.contact.id  // the id, never an index: rows move under revealed buttons
        if row.unreadCount > 0 {
            Button {
                model.markChatRead(contactID)
            } label: {
                Label(
                    String(localized: "Read", comment: "Swipe action: mark a chat as read"),
                    systemImage: "checkmark.message"
                )
            }
            .tint(TaoUIColor.accentFill)
        } else {
            Button {
                model.markChatUnread(contactID)
            } label: {
                Label(
                    String(localized: "Unread", comment: "Swipe action: mark a chat as unread"),
                    systemImage: "message.badge"
                )
            }
            .tint(TaoUIColor.accentFill)
        }
    }

    @ViewBuilder
    private func pinSwipeButton(_ row: TaoIOSChatRowModel) -> some View {
        let contactID = row.contact.id
        Button {
            model.setChatPinned(contactID, !row.isPinned)
        } label: {
            Label(
                row.isPinned
                    ? String(localized: "Unpin", comment: "Swipe action: unpin a chat")
                    : String(localized: "Pin", comment: "Swipe action: pin a chat"),
                systemImage: row.isPinned ? "pin.slash" : "pin"
            )
        }
        .tint(.orange)
    }

    /// The chat-row menu of spec §4.14.3, Talk (§4.19's third entry point) included: it routes to
    /// the chat and asks the chat screen to raise the walkie cover (`requestWalkieTalkie`).
    @ViewBuilder
    private func rowMenu(_ row: TaoIOSChatRowModel) -> some View {
        let contact = row.contact
        Button {
            model.setChatPinned(contact.id, !row.isPinned)
        } label: {
            Label(
                row.isPinned
                    ? String(localized: "Unpin Chat", comment: "Chat row menu")
                    : String(localized: "Pin Chat", comment: "Chat row menu"),
                systemImage: row.isPinned ? "pin.slash" : "pin"
            )
        }
        if row.unreadCount > 0 {
            Button {
                model.markChatRead(contact.id)
            } label: {
                Label(
                    String(localized: "Mark as Read", comment: "Chat row menu"),
                    systemImage: "checkmark.message"
                )
            }
        } else {
            Button {
                model.markChatUnread(contact.id)
            } label: {
                Label(
                    String(localized: "Mark as Unread", comment: "Chat row menu"),
                    systemImage: "message.badge"
                )
            }
        }
        TaoMuteMenuItem(host: model, chatID: contact.id)
        // We is no contact: no Contact Info, no walkie and nothing to remove (design-spec §4.17.1).
        // A group has Group Info and Leave Group… (docs/group-chats.md §6.3).
        if contact.isGroup {
            Button {
                model.navigate(to: .contactInfo(contactID: contact.id), idiom: idiom)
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
                // The one entry point (spec §3.6): a push on iPhone, the info inspector on iPad. It
                // selects the chat on the way, which is what Contact Info describes.
                model.navigate(to: .contactInfo(contactID: contact.id), idiom: idiom)
            } label: {
                Label(String(localized: "Contact Info", comment: "Chat row menu"), systemImage: "info.circle")
            }
            Button {
                model.requestWalkieTalkie(for: contact.id, idiom: idiom)
            } label: {
                Label(
                    String(localized: "Talk", comment: "Chat row menu: open the Walkie-Talkie"),
                    systemImage: "person.wave.2.fill"
                )
            }
        }
        if contact.accountID != model.account?.accountID, !contact.isSharedChat {
            Divider()
            Button(role: .destructive) {
                contactPendingRemoval = contact
            } label: {
                Label(
                    String(localized: "Remove Contact…", comment: "Chat row menu; opens the confirmation"),
                    systemImage: "trash"
                )
            }
        }
    }

    // MARK: Reorder coalescing

    private func applyPendingOrder(now: Date = Date()) {
        guard let pending = pendingOrder else { return }
        guard !isScrolling else { return }          // never move a row under a finger
        if displayedOrder.isEmpty {                 // first fill: no animation, no waiting
            commitOrder(pending, now: now, animated: false)
            return
        }
        let elapsed = now.timeIntervalSince(lastOrderApplied)
        guard elapsed >= Self.reorderInterval else {
            scheduleOrderRetry(after: Self.reorderInterval - elapsed)
            return
        }
        commitOrder(pending, now: now, animated: !voiceOverEnabled)
    }

    private func commitOrder(_ order: [String], now: Date, animated: Bool) {
        pendingOrder = nil
        lastOrderApplied = now
        orderRetryTask?.cancel()
        orderRetryTask = nil
        guard order != displayedOrder else { return }
        if animated {
            withAnimation(.easeInOut(duration: 0.25)) { displayedOrder = order }
        } else {
            displayedOrder = order
        }
    }

    private func scheduleOrderRetry(after delay: TimeInterval) {
        guard orderRetryTask == nil else { return }
        orderRetryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            orderRetryTask = nil
            guard !Task.isCancelled else { return }
            applyPendingOrder()
        }
    }
}

/// Compact actions shared by the iPhone chat list and iPad sidebar. Mini Apps are not here: they have
/// the iPhone's Apps tab and the iPad sidebar's own toolbar button.
private struct TaoIOSQuickActionsMenu: View {
    @Bindable var model: TaoIOSModel
    let idiom: UIUserInterfaceIdiom
    let addContact: () -> Void
    let showQR: () -> Void
    let searchMessages: () -> Void

    var body: some View {
        Menu {
            Button {
                if idiom == .phone { model.setTab(.savedMessages) }
                else { model.openSavedMessages() }
            } label: {
                Label("Saved Messages", systemImage: "bookmark.fill")
            }
            .disabled(model.account == nil)
            Button(action: addContact) { Label("Add Contact", systemImage: "person.badge.plus") }
            Button(action: showQR) { Label("My QR Code", systemImage: "qrcode") }
            Divider()
            Button(action: searchMessages) { Label("Search Messages", systemImage: "magnifyingglass") }
        } label: {
            Image(systemName: "ellipsis.circle")
                .frame(width: TaoUIMetrics.minHitTarget, height: TaoUIMetrics.minHitTarget)
        }
        .accessibilityLabel(Text("Quick actions"))
        .accessibilityShowsLargeContentViewer()
    }
}

private extension View {
    /// `.balanced` is the iPad layout (spec §3.4); on iPhone the split view collapses to a stack
    /// and the style would only confuse it.
    @ViewBuilder
    func taoIOSSplitStyle(isPad: Bool) -> some View {
        if isPad {
            navigationSplitViewStyle(.balanced)
        } else {
            self
        }
    }

    /// The sidebar column of spec §4.3.1 (iPad only; on iPhone it is the whole screen).
    @ViewBuilder
    func taoIOSSidebarWidth(isPad: Bool) -> some View {
        if isPad {
            navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 400)
        } else {
            self
        }
    }

    /// Plain rows on iPhone; the system sidebar look (and its selection) on iPad.
    ///
    /// The tint is `accentText`, not the `accentFill` of spec §2.1/§4.3.1. That line was written for
    /// a *filled* selection carrying white text (iPadOS 18 / macOS Multicolor). iPadOS 26 draws the
    /// selected sidebar row as a soft tinted fill with the label **in the tint colour**, so the
    /// two-token rule points the other way here. Measured on `shots/I1/ipad-05-selection-*`: the
    /// selected label uses the paper-green accent on the system selection fill in both appearances;
    /// `accentFill` remains the stronger surface token for white-on-accent controls.
    /// = 2.30:1 in dark. Logged for I3's `ipad-01-split` in requests-ios.md.
    @ViewBuilder
    func taoIOSChatListStyle(isPad: Bool) -> some View {
        if isPad {
            listStyle(.sidebar)
                .tint(TaoUIColor.accentText)
        } else {
            listStyle(.plain)
        }
    }
}

// MARK: - Row

/// Everything one row draws, resolved once per list body out of the model.
struct TaoIOSChatRowModel {
    let contact: TaoIOSContact
    let preview: TaoIOSChatRowPreview
    let timestamp: String?
    let unreadCount: Int
    let isPinned: Bool
    let isOnline: Bool
    /// Where a video avatar the avatar's tap plays is fetched from, if it is not on disk yet.
    var serverURL = ""
    /// docs/client.md "Frozen accounts": `frozen_contact_badge` after the name, the avatar at 50 %.
    var isFrozen = false
    /// docs/client-ui.md §4.3.1 "Muted chats": the crossed bell after the name, the badge grey.
    var isMuted = false
}

/// The two-line preview of a chat row (spec §4.3.1 "Preview priority"): typing → draft → last
/// message → the invitation. A value type, so the row draws and the rules are testable by eye in
/// one place.
struct TaoIOSChatRowPreview: Equatable {
    enum Kind: Equatable {
        case typing
        case draft
        case message
        case invitation
    }

    let kind: Kind
    let text: String
    /// The tick of my own last message (nil for incoming or non-message previews).
    let delivery: TaoIOSDeliveryState?

    /// `authorName`: in We, who wrote the last message, which an incoming preview opens with
    /// ("Anna: hello", design-spec §4.17.1).
    static func resolve(
        isTyping: Bool,
        draft: String?,
        lastMessage: TaoIOSChatMessage?,
        isBot: Bool,
        authorName: String? = nil
    ) -> TaoIOSChatRowPreview {
        if isTyping {
            return TaoIOSChatRowPreview(
                kind: .typing,
                text: String(localized: "typing", comment: "Chat row preview while the peer is composing"),
                delivery: nil
            )
        }
        if let draft, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return TaoIOSChatRowPreview(kind: .draft, text: draft, delivery: nil)
        }
        if let lastMessage {
            let text = body(of: lastMessage)
            return TaoIOSChatRowPreview(
                kind: .message,
                text: authorName.map { lastMessage.isOutgoing ? text : TaoWe.preview(author: $0, text: text) } ?? text,
                delivery: lastMessage.isOutgoing
                    ? TaoIOSDeliveryState(
                        isOutgoing: true,
                        isPending: lastMessage.deliveryState == .pending,
                        isRead: lastMessage.isRead
                    )
                    : nil
            )
        }
        return TaoIOSChatRowPreview(
            kind: .invitation,
            text: isBot
                ? String(localized: "Bot · tap to start", comment: "Chat row preview of a bot with no messages")
                : String(localized: "Say hello 👋", comment: "Chat row preview of a person with no messages"),
            delivery: nil
        )
    }

    /// The unified attachment wording of spec §4.3.1, with any caption after " · ". Button markup
    /// is stripped, because the preview uses the parsed text.
    private static func body(of message: TaoIOSChatMessage) -> String {
        let caption = plainText(message.parsedMessage.text)
        func labelled(_ label: String) -> String {
            caption.isEmpty ? label : "\(label) · \(caption)"
        }
        if let file = message.file {
            let isVideo = file.kind == "video" || file.mimeType.hasPrefix("video/")
            return labelled(
                isVideo
                    ? String(localized: "Video", comment: "Chat row preview of a video attachment")
                    : String(localized: "File · \(file.filename)", comment: "Chat row preview of a file attachment")
            )
        }
        if message.image != nil {
            return labelled(String(localized: "Photo", comment: "Chat row preview of an image attachment"))
        }
        if let audio = message.audio {
            // "Voice message 0:07" (spec §4.3.1). The length comes from the attachment, or — for a
            // note cached before step I4 — from `TaoIOSAudioDuration`'s non-persisted measurement.
            let word = String(localized: "Voice message", comment: "Chat row preview of a voice message")
            guard let seconds = TaoIOSAudioDuration.of(audio) else { return labelled(word) }
            return labelled("\(word) \(TaoUIDate.duration(seconds))")
        }
        if caption.isEmpty {
            return message.isStreaming
                ? String(localized: "typing…", comment: "Chat row preview of an answer still streaming")
                : String(localized: "Message", comment: "Chat row preview of a message with no visible content")
        }
        return caption
    }

    /// A row preview is plain text, so a markdown answer does not read "## Berlin today" there.
    /// The rule moved into the unit-tested twin at S1 (`TaoIOSPreviewText`), where the pinned bar and
    /// the bubble's VoiceOver sentence now read it too, and where the macOS side has the same copy.
    private static func plainText(_ text: String) -> String {
        TaoIOSPreviewText.plain(text)
    }
}

/// One chat in the list (spec §4.3.1 "Row anatomy").
struct TaoIOSChatRow: View {
    let row: TaoIOSChatRowModel

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isUnread: Bool { row.unreadCount > 0 }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // A video avatar plays once in place on a tap, which never opens the chat (§2.2).
            TaoIOSRowContactAvatar(
                contact: row.contact,
                size: TaoUIMetrics.rowAvatar,
                isOnline: row.isOnline,
                surface: Self.avatarSurface,
                serverURL: row.serverURL
            )
            .opacity(row.isFrozen ? 0.5 : 1)
            VStack(alignment: .leading, spacing: 2) {
                if dynamicTypeSize.isAccessibilitySize {
                    nameLine
                    if let timestamp = row.timestamp {
                        timeText(timestamp)
                    }
                } else {
                    HStack(spacing: 6) {
                        nameLine
                        Spacer(minLength: 6)
                        if row.isPinned { pinMark }
                        if let timestamp = row.timestamp { timeText(timestamp) }
                    }
                }
                previewLine
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityHint(Text(String(localized: "Opens chat", comment: "Chat row accessibility hint")))
        .taoPlayVideoAvatarAction(
            key: TaoIOSRowContactAvatar.key(surface: Self.avatarSurface, contact: row.contact),
            accountID: row.contact.accountID,
            reference: row.contact.avatarVideo,
            serverURL: row.serverURL
        )
    }

    /// The chat list's name for its row avatars in the one-at-a-time player.
    static let avatarSurface = "chats"

    private var nameLine: some View {
        HStack(spacing: 6) {
            Text(row.contact.displayName)
                .font(.body.weight(isUnread ? .bold : .semibold))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .truncationMode(.tail)
            if row.contact.isBot { TaoIOSKindBadge() }
            if row.isFrozen { TaoFrozenBadge() }
            if row.isMuted { TaoMutedBell() }
            if dynamicTypeSize.isAccessibilitySize, row.isPinned { pinMark }
        }
    }

    private var pinMark: some View {
        Image(systemName: "pin.fill")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private func timeText(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(isUnread ? AnyShapeStyle(TaoUIColor.accentText) : AnyShapeStyle(.secondary))
    }

    private var previewLine: some View {
        HStack(alignment: .top, spacing: 6) {
            previewText
                .font(.subheadline)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            if row.unreadCount > 0 {
                TaoIOSUnreadBadge(unreadCount: row.unreadCount, isMuted: row.isMuted)
            }
        }
    }

    @ViewBuilder
    private var previewText: some View {
        switch row.preview.kind {
        case .typing:
            HStack(spacing: 4) {
                Text(row.preview.text)
                TaoIOSTypingIndicator()
            }
            .foregroundStyle(TaoUIColor.accentText)
        case .draft:
            // Only the prefix is red (§4.3.1); the draft itself reads like any other preview. Two
            // styled `Text`s interpolated into one — `Text + Text` is deprecated as of macOS 26 and
            // the Mac twin lost it in M5 fix round 2; step F takes the same shape here so the two
            // rungs stay identical (iOS 18.0 does not warn, so nothing was broken meanwhile).
            let prefix = Text(String(localized: "Draft: ", comment: "Chat row preview prefix of an unsent draft"))
                .foregroundStyle(TaoUIColor.draftLabel)
            let body = Text(row.preview.text).foregroundStyle(.secondary)
            Text("\(prefix)\(body)")
        case .message:
            HStack(spacing: 4) {
                if let delivery = row.preview.delivery {
                    TaoIOSDeliveryGlyph(state: delivery)
                        .foregroundStyle(.secondary)
                }
                Text(row.preview.delivery == nil
                    ? row.preview.text
                    : String(localized: "You: \(row.preview.text)", comment: "Chat row preview of my own message"))
                    .fontWeight(isUnread ? .semibold : .regular)
                    .foregroundStyle(isUnread ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            }
        case .invitation:
            Text(row.preview.text)
                .foregroundStyle(.secondary)
        }
    }

    /// I-LIST-02 / §6.1: one element per row, extended with the new row facts.
    private var accessibilityLabel: String {
        var parts: [String] = [
            String(
                localized: "Open chat with \(row.contact.displayName), \(spokenPreview)",
                comment: "Chat row accessibility label"
            ),
        ]
        if row.isFrozen { parts.append(TaoSecurityStrings.frozenBadge) }
        if row.isMuted { parts.append(TaoMuteText.mutedChat) }
        if let timestamp = row.timestamp { parts.append(timestamp) }
        if row.unreadCount > 0 {
            let unreadCount = row.unreadCount
            parts.append(String(localized: "\(unreadCount) unread", comment: "Unread badge"))
        }
        if row.isPinned {
            parts.append(String(localized: "pinned", comment: "Chat row accessibility: the chat is pinned"))
        }
        if row.contact.isBot {
            parts.append(String(localized: "bot", comment: "Chat row accessibility: the contact is a bot"))
        }
        if row.isOnline {
            // The avatar's own "Online" value is hidden with it inside this combined element, so
            // the row says it (requests-ios.md, 0c → I1).
            parts.append(String(localized: "Online", comment: "Accessibility value of the presence dot"))
        }
        if row.preview.kind == .typing {
            parts.append(String(localized: "typing", comment: "Accessibility label of the typing indicator"))
        }
        if row.preview.kind == .draft {
            parts.append(String(localized: "draft", comment: "Chat row accessibility: an unsent draft"))
        }
        return parts.joined(separator: ", ")
    }

    private var spokenPreview: String {
        switch row.preview.kind {
        case .message where row.preview.delivery != nil:
            return String(localized: "You: \(row.preview.text)", comment: "Chat row preview of my own message")
        default:
            return row.preview.text
        }
    }
}

/// One incoming contact request (spec §4.3.1 "Contact requests"): avatar 52, the name over "Wants
/// to add you", then **Decline** and **Accept**. While an answer is in flight both are disabled and a
/// spinner stands in for Accept. VoiceOver reads one element with the two answers as its actions.
struct TaoIOSContactRequestRow: View {
    let request: TaoIOSContactRequest
    let accept: () -> Void
    let decline: () -> Void
    /// client-ui.md §4.22.4: **Block** beside Accept and Decline (it asks first), and Report in the
    /// row's menu — each only when the broker lists `blocks` / `reports`.
    var block: (() -> Void)? = nil
    var report: (() -> Void)? = nil
    @State private var isConfirmingBlock = false

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 12) {
            TaoIOSContactAvatar(contact: request.contact, size: TaoUIMetrics.rowAvatar, accessibilityHidden: true)
            // The iPad sidebar, and any accessibility size, can leave no room for the name beside
            // both buttons; then the buttons go under it.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    nameAndSubtitle
                    Spacer(minLength: 6)
                    buttons
                }
                VStack(alignment: .leading, spacing: 6) {
                    nameAndSubtitle
                    HStack(spacing: 8) { buttons }
                }
            }
        }
        .controlSize(.small)
        .padding(.vertical, 4)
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
        VStack(alignment: .leading, spacing: 2) {
            Text(request.contact.displayName)
                .font(.body.weight(.semibold))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .truncationMode(.tail)
            Text(String(localized: "Wants to add you", comment: "Subtitle of a contact request row"))
                .font(.subheadline)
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

/// The startup-sync placeholder row (spec §4.3.1 "States"): the row's own shape, redacted.
struct TaoIOSChatRowSkeleton: View {
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Circle()
                .fill(.quaternary)
                .frame(width: TaoUIMetrics.rowAvatar, height: TaoUIMetrics.rowAvatar)
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(.quaternary)
                    .frame(width: 120, height: 13)
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(.quaternary)
                    .frame(maxWidth: .infinity, minHeight: 11, maxHeight: 11)
            }
        }
        .padding(.vertical, 4)
        .redacted(reason: .placeholder)
        .accessibilityHidden(true)
    }
}

/// The long-press preview of a chat row: the last eight root messages, read only — opening it
/// must not mark the chat read (spec §4.3.1). The real bubbles arrive with step I3; until then
/// this is a faithful shape, not a second bubble implementation.
struct TaoIOSChatMiniPreview: View {
    let contact: TaoIOSContact
    let messages: ArraySlice<TaoIOSChatMessage>

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                TaoIOSContactAvatar(contact: contact, size: 28, accessibilityHidden: true)
                Text(contact.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(TaoUIColor.incomingText)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: TaoUIMetrics.betweenGroups) {
                    ForEach(messages) { message in
                        bubble(message)
                    }
                }
                .padding(12)
            }
            .scrollDisabled(true)
        }
        .frame(width: 320, height: 420)
        .background(TaoUIColor.chatBackground)
        .accessibilityHidden(true)
    }

    private func bubble(_ message: TaoIOSChatMessage) -> some View {
        let preview = TaoIOSChatRowPreview.resolve(
            isTyping: false,
            draft: nil,
            lastMessage: message,
            isBot: contact.isBot
        )
        // The row preview already strips button markup and names attachments; in the mini chat the
        // "You: " prefix would be noise, because the side of the bubble says it.
        return HStack {
            if message.isOutgoing { Spacer(minLength: 40) }
            Text(preview.text)
                .font(.subheadline)
                .foregroundStyle(message.isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.incomingText)
                .padding(TaoUIMetrics.bubblePadding)
                .frame(maxWidth: 220, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .taoBubble(isOutgoing: message.isOutgoing, tail: message.isOutgoing ? .trailing : .leading)
            if !message.isOutgoing { Spacer(minLength: 40) }
        }
    }
}
