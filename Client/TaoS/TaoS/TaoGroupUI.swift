//
//  TaoGroupUI.swift
//  TaoS
//
//  The views of groups both Apple clients share (docs/group-chats.md §6.3–§6.5, design-spec
//  §4.17.2): the group's avatar, the lines its chat draws, the banners and the read-only footer,
//  the `@` suggestions with the bot line, Group Info with its member cards, the admin's member
//  picker and rename sheet, and Settings › Groups. Each model answers `TaoGroupHost`, as
//  `TaoSecurityUI` does with `TaoSecurityHost`.
//

import SwiftUI

@MainActor protocol TaoGroupHost: TaoChatMuteHost {
    var groupsState: TaoGroupsState { get }
    var isGroupManager: Bool { get }
    var offeredGroupBot: TaoGroupBotInfo? { get }
    var groupOwnAccountID: String? { get }
    func groupRecord(_ groupID: String) -> TaoGroupRecord?
    func canWrite(to chatID: String) -> Bool
    func groupMemberName(_ accountID: String) -> String
    func pinnedKeys(for accountID: String) -> TaoPinnedKeys?
    func memberSafetyCode(_ accountID: String) -> String?
    /// The QR of a member's card: `taos://safety-code/{own}/{member}/{digits}`, as Contact Info's.
    func memberSafetyCodeLink(_ accountID: String) -> String?
    /// Media / Files / Voice of the group's chat, as a 1:1 Contact Info shows them: each platform
    /// draws its own leaves (Quick Look on the Mac, the media viewer on iOS). `seeAll` pushes a
    /// segment's page (`TaoGroupInfoPage.sharedItems`) in Group Info's own stack; nil on a page
    /// already in the platform's stack, which pushes its own route.
    func groupSharedItems(_ groupID: String, seeAll: ((String) -> Void)?) -> AnyView
    /// A segment's See All page, by its name ("media", "files", "voice").
    func groupSharedItemsPage(_ groupID: String, kind: String) -> AnyView
    func heldGroupMembers(_ groupID: String) -> [String]
    func pinnedServerAdminName() -> String
    func groupEvents(_ groupID: String) -> [TaoGroupEvent]
    func groupReadOnlyText(_ groupID: String) -> String?
    func groupMentionCandidates(_ groupID: String) -> [TaoGroupMentions.Candidate]
    func groupBotNotice(_ groupID: String, text: String, threadRootID: String?) -> String?
    func isDirectContact(_ accountID: String) -> Bool
    func openDirectChat(_ accountID: String)
    func isChatPinned(_ contactID: String) -> Bool
    func setChatPinned(_ contactID: String, _ pinned: Bool)
    func markChatUnread(_ contactID: String)
    func acceptGroupAdmin(_ groupID: String)
    func acceptGroupMemberKey(_ accountID: String)
    func setGroupMemberVerified(_ verified: Bool, accountID: String)
    func beginLeaveGroup(_ groupID: String)
    func loadGroupCandidates() async -> [TaoServerAdminPeoplePayload.Person]
    func createGroup(title: String, members: [String], includeBot: Bool) async -> String?
    func renameGroup(_ groupID: String, to title: String) async
    func addGroupMembers(_ groupID: String, _ accountIDs: [String], includeBot: Bool?) async
    func removeGroupMember(_ groupID: String, _ accountID: String) async
    func setGroupArchived(_ groupID: String, _ archived: Bool) async
}

/// A page Group Info pushes in its own navigation: a member's card, or one segment's See All
/// ("media", "files", "voice").
enum TaoGroupInfoPage: Hashable {
    case member(String)
    case sharedItems(String)

    /// The accessibility identifier of the row that opens this page (TaoInspectorPagesTests).
    var rowIdentifier: String {
        switch self {
        case .member(let accountID): return "group-info-member-\(accountID)"
        case .sharedItems: return "group-info-see-all"
        }
    }
}

/// A group id as a sheet's item.
struct TaoGroupSheetID: Identifiable, Hashable {
    let id: String
    init(_ id: String) { self.id = id }
}

// MARK: - The group's avatar and the lines of its chat

/// A circle of the palette colour the group's id picks, with the group glyph (docs/group-chats.md
/// §6.3: no picture in v1).
struct TaoGroupAvatar: View {
    let groupID: String
    let size: CGFloat
    var accessibilityHidden = false

    var body: some View {
        Circle()
            .fill(TaoUIAvatarPalette.gradient(for: groupID))
            .overlay {
                Image(systemName: "person.2.fill")
                    .font(.system(size: max(8, size * 0.38), weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
            .accessibilityElement(children: .ignore)
            .accessibilityHidden(accessibilityHidden)
            .accessibilityLabel(Text(TaoGroupText.groupWord))
    }
}

/// A change of the group, centred in its chat (docs/group-chats.md §6.2): never a bubble.
struct TaoGroupEventRow: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, TaoUIMetrics.space[2])
            .accessibilityAddTraits(.isStaticText)
    }
}

/// The small "Bot" capsule next to a bot's name (an author header, a member row).
struct TaoGroupBotBadge: View {
    var body: some View {
        Text(TaoGroupText.bot)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.secondary.opacity(0.18)))
            .foregroundStyle(.secondary)
    }
}

// MARK: - Banners, footers, the `@` suggestions

/// The read-only footer of a group this account left the effective membership of, or archived.
struct TaoGroupReadOnlyFooter: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, TaoUIMetrics.space[5])
    }
}

/// "{name}: the security key has changed…" over the timeline, one per member whose key is held
/// aside; sending to them waits, the rest of the group still gets every message.
struct TaoGroupKeyBanner: View {
    let host: any TaoGroupHost
    let groupID: String
    let onCompare: (String) -> Void

    var body: some View {
        let held = host.heldGroupMembers(groupID)
        if !held.isEmpty {
            VStack(spacing: TaoUIMetrics.space[2]) {
                ForEach(held, id: \.self) { accountID in
                    VStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
                        Label {
                            Text(TaoGroupText.keyChanged(host.groupMemberName(accountID)))
                                .font(.footnote)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.shield")
                                .foregroundStyle(TaoUIColor.warning)
                        }
                        HStack {
                            Button(TaoGroupText.compareSafetyCode) { onCompare(accountID) }
                            Button(TaoGroupText.acceptNewKey) { host.acceptGroupMemberKey(accountID) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(TaoUIMetrics.space[4])
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 12).fill(TaoUIColor.warning.opacity(0.12)))
                }
            }
            .padding(.horizontal, TaoUIMetrics.space[4])
            .padding(.top, TaoUIMetrics.space[2])
        }
    }
}

/// Rule 3 of docs/group-chats.md §4.1, instead of the composer: another admin manages this group,
/// and nothing is sent until the person accepts that admin.
struct TaoGroupAdminBar: View {
    let host: any TaoGroupHost
    let groupID: String
    let onCompare: (String) -> Void

    var body: some View {
        if let record = host.groupRecord(groupID) {
            VStack(spacing: TaoUIMetrics.space[3]) {
                Text(TaoGroupText.foreignAdmin(host.groupMemberName(record.adminAccountID), pinned: host.pinnedServerAdminName()))
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(TaoGroupText.compareSafetyCode) { onCompare(record.adminAccountID) }
                    Button(TaoGroupText.acceptAdmin) { host.acceptGroupAdmin(groupID) }
                        .buttonStyle(.borderedProminent)
                }
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity)
            .padding(TaoUIMetrics.space[5])
        }
    }
}

/// Above a group's composer: the `@` suggestions while a token is typed (the bot first, then people
/// by name), and "{bot} will read this and the group's conversation" while the draft is addressed
/// to the bot (docs/group-chats.md §6.3: what goes to the bot is never a surprise).
struct TaoGroupComposerAccessory: View {
    let host: any TaoGroupHost
    let groupID: String
    let text: String
    var threadRootID: String? = nil
    let onPick: (String) -> Void

    var body: some View {
        let suggestions = TaoGroupMentions.activeQuery(in: text).map {
            TaoGroupMentions.suggestions(host.groupMentionCandidates(groupID), query: $0, ownAccountID: host.groupOwnAccountID ?? "")
        } ?? []
        let notice = host.groupBotNotice(groupID, text: text, threadRootID: threadRootID)
        if !suggestions.isEmpty || notice != nil {
            VStack(alignment: .leading, spacing: 0) {
                if !suggestions.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(suggestions.prefix(8), id: \.accountID) { candidate in
                                Button {
                                    onPick(TaoGroupMentions.insert(candidate, into: text))
                                } label: {
                                    HStack(spacing: TaoUIMetrics.space[3]) {
                                        TaoUIAvatar(image: nil, name: candidate.name, seed: candidate.accountID, size: 24,
                                                    shape: candidate.isBot ? .squircle : .circle, accessibilityHidden: true)
                                        Text(candidate.name).lineLimit(1)
                                        if candidate.isBot { TaoGroupBotBadge() }
                                        Spacer(minLength: 0)
                                    }
                                    .contentShape(Rectangle())
                                    .padding(.horizontal, TaoUIMetrics.space[4])
                                    .padding(.vertical, TaoUIMetrics.space[2])
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 200)
                }
                if let notice {
                    Label(notice, systemImage: "eye")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, TaoUIMetrics.space[4])
                        .padding(.vertical, TaoUIMetrics.space[2])
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Group Info (docs/group-chats.md §6.3, §6.4)

/// Group Info: the hero, Pin Chat and Mark Unread, who manages it, the members (each row opens the
/// member's card in this view's own navigation stack), Leave Group…; for the admin Rename…, Add
/// Members…, Remove from Group and Archive. Inside the Mac's inspector and on the phone's page.
struct TaoGroupInfoView: View {
    let host: any TaoGroupHost
    let groupID: String
    var onClose: (() -> Void)? = nil
    /// False on a page already inside a navigation stack (the iPhone's chat path): the member cards
    /// are pushed onto that one.
    var embedsNavigation = true

    @State private var isRenaming = false
    @State private var isAddingMembers = false
    @State private var removing: String?
    @State private var isArchiving = false
    /// The pages over Group Info: in its own `NavigationStack` on iOS; on the Mac drawn in place under
    /// a header with Back, because a stack nested in the window's split view (the inspector) hands
    /// its pushes to the split view's detail column — a member card replaced the whole chat.
    @State private var path: [TaoGroupInfoPage] = []
    /// A member card opened without a tap on a page in the platform's stack: `-TaoSDemoStage
    /// memberCard` (DEBUG demo mode).
    @State private var openedCard: String?

    var body: some View {
        navigation
        .sheet(isPresented: $isRenaming) {
            TaoGroupRenameSheet(host: host, groupID: groupID)
        }
        .sheet(isPresented: $isAddingMembers) {
            TaoGroupMemberPicker(host: host, mode: .add(groupID))
        }
        .confirmationDialog(
            removeTitle, isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible
        ) {
            Button(TaoGroupText.remove, role: .destructive) {
                guard let accountID = removing else { return }
                removing = nil
                Task { await host.removeGroupMember(groupID, accountID) }
            }
        } message: {
            Text(TaoGroupText.removeMessage)
        }
        .confirmationDialog(
            TaoGroupText.archiveTitle(host.groupRecord(groupID)?.title ?? ""), isPresented: $isArchiving, titleVisibility: .visible
        ) {
            Button(TaoGroupText.archive, role: .destructive) {
                Task { await host.setGroupArchived(groupID, true) }
            }
        } message: {
            Text(TaoGroupText.archiveMessage)
        }
    }

    @ViewBuilder
    private var navigation: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            macHeader
            Divider()
            if let top = path.last {
                page(top)
            } else {
                content
            }
        }
        #else
        if embedsNavigation {
            NavigationStack(path: $path) {
                content
                    .navigationDestination(for: TaoGroupInfoPage.self) { page($0) }
            }
        } else {
            content
        }
        #endif
    }

    #if os(macOS)
    /// The Mac's header, as Contact Info's: Back over a page, the page's title, and Close.
    private var macHeader: some View {
        HStack(spacing: TaoUIMetrics.space[3]) {
            if !path.isEmpty {
                Button {
                    path.removeLast()
                } label: {
                    Label(String(localized: "Back", comment: "Contact Info back button"), systemImage: "chevron.backward")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(String(localized: "Back", comment: "Contact Info back button"))
                .accessibilityIdentifier("group-info-back")
            }
            Text(pageTitle)
                .font(.headline)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let onClose {
                Button(action: onClose) {
                    Label(String(localized: "Close", comment: "Closes the Contact Info inspector"), systemImage: "xmark")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(String(localized: "Close", comment: "Closes the Contact Info inspector"))
            }
        }
        .padding(.horizontal, TaoUIMetrics.space[5])
        .frame(height: 36)
    }

    private var pageTitle: String {
        switch path.last {
        case nil: return TaoGroupText.groupInfo
        case .member(let accountID): return host.groupMemberName(accountID)
        case .sharedItems(let kind): return TaoSharedItemsKind(rawValue: kind)?.title ?? ""
        }
    }
    #endif

    private func card(_ accountID: String) -> some View {
        TaoGroupMemberCard(host: host, groupID: groupID, accountID: accountID)
    }

    @ViewBuilder
    private func page(_ page: TaoGroupInfoPage) -> some View {
        switch page {
        case .member(let accountID):
            card(accountID)
        case .sharedItems(let kind):
            host.groupSharedItemsPage(groupID, kind: kind)
        }
    }

    /// A row that opens a page: by value in Group Info's own stack, by destination on a page that is
    /// already in the platform's stack (the iPhone's chat path, whose routes are its own).
    @ViewBuilder
    private func link<Label: View>(to target: TaoGroupInfoPage, @ViewBuilder label: () -> Label) -> some View {
        #if os(macOS)
        Button {
            path.append(target)
        } label: {
            HStack(spacing: TaoUIMetrics.space[2]) {
                label()
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(target.rowIdentifier)
        #else
        if embedsNavigation {
            NavigationLink(value: target, label: label)
        } else {
            NavigationLink(destination: { page(target) }, label: label)
        }
        #endif
    }

    #if DEBUG
    /// `-TaoSDemoStage memberCard` of a demo launch, read the way both platforms' launch options are.
    private static var demoOpensMemberCard: Bool {
        UserDefaults.standard.bool(forKey: "TaoSDemoMode")
            && UserDefaults.standard.string(forKey: "TaoSDemoStage")?.lowercased() == "membercard"
    }
    #endif

    private var removeTitle: String {
        guard let removing, let record = host.groupRecord(groupID) else { return "" }
        return TaoGroupText.removeTitle(host.groupMemberName(removing), from: record.title)
    }

    @ViewBuilder
    private var content: some View {
        if let record = host.groupRecord(groupID) {
            let own = host.groupOwnAccountID ?? ""
            let manages = host.isGroupManager && record.adminAccountID == own
            // The bot first, then the people by name (as the `@` list and Android's Group Info).
            let members = record.memberIDs.sorted { lhs, rhs in
                if record.isBot(lhs) != record.isBot(rhs) { return record.isBot(lhs) }
                return host.groupMemberName(lhs).localizedStandardCompare(host.groupMemberName(rhs)) == .orderedAscending
            }
            Form {
                Section {
                    VStack(spacing: TaoUIMetrics.space[3]) {
                        TaoGroupAvatar(groupID: groupID, size: TaoUIMetrics.infoAvatar, accessibilityHidden: true)
                        Text(record.title)
                            .font(.system(.title2, design: .serif))
                            .multilineTextAlignment(.center)
                        Text(TaoGroupText.memberCount(record.membership().members.count))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if record.isArchived {
                            Text(TaoGroupText.archivedBadge)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        if manages {
                            Button(TaoGroupText.rename) { isRenaming = true }
                                .buttonStyle(.borderless)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, TaoUIMetrics.space[3])
                }
                if record.everListed(own) {
                    Section {
                        Button {
                            host.setChatPinned(groupID, !host.isChatPinned(groupID))
                        } label: {
                            Label(host.isChatPinned(groupID)
                                  ? String(localized: "Unpin Chat", comment: "Chat action")
                                  : String(localized: "Pin Chat", comment: "Chat action"),
                                  systemImage: host.isChatPinned(groupID) ? "pin.slash" : "pin")
                        }
                        Button {
                            host.markChatUnread(groupID)
                        } label: {
                            Label(String(localized: "Mark as Unread", comment: "Chat action"), systemImage: "envelope.badge")
                        }
                    }
                }
                if host.canMute(groupID) {
                    Section {
                        TaoMuteRow(host: host, chatID: groupID)
                    } footer: {
                        TaoMuteFooter(host: host, chatID: groupID)
                    }
                }
                Section {
                    link(to: .member(record.adminAccountID)) {
                        Text(TaoGroupText.managedBy(host.groupMemberName(record.adminAccountID)))
                    }
                } footer: {
                    // docs/protocol.md "Handing over to a new admin": nobody changes a frozen group.
                    if host.groupsState.isFrozen(record), let serverAdmin = host.groupsState.admin?.accountID {
                        Label(TaoGroupText.frozen(server: host.groupMemberName(serverAdmin),
                                                  previous: host.groupMemberName(record.adminAccountID)),
                              systemImage: "snowflake")
                    }
                }
                Section(TaoGroupText.members) {
                    ForEach(members, id: \.self) { accountID in
                        memberRow(accountID, record: record)
                            .contextMenu {
                                if manages, accountID != own { // The admin does not take itself out (docs/group-chats.md §6.3).
                                    Button(TaoGroupText.removeFromGroup, role: .destructive) { removing = accountID }
                                }
                            }
                            #if os(iOS)
                            .swipeActions {
                                if manages, accountID != own {
                                    Button(TaoGroupText.removeFromGroup, role: .destructive) { removing = accountID }
                                }
                            }
                            #endif
                    }
                    if manages, !record.isArchived {
                        Button {
                            isAddingMembers = true
                        } label: {
                            Label(TaoGroupText.addMembers, systemImage: "person.badge.plus")
                        }
                    }
                }
                // Media / Files / Voice of the chat (docs/group-chats.md §6.3), for a group this
                // account is or was in: the admin outside it has no chat to show.
                if record.everListed(own) {
                    Section {
                        host.groupSharedItems(groupID, seeAll: embedsNavigation ? { path.append(.sharedItems($0)) } : nil)
                    }
                }
                Section {
                    if record.member, record.membership().members.contains(own), record.adminAccountID != own {
                        Button(TaoGroupText.leaveGroup, role: .destructive) { host.beginLeaveGroup(groupID) }
                    }
                    if manages {
                        if record.isArchived {
                            Button(TaoGroupText.unarchiveGroup) { Task { await host.setGroupArchived(groupID, false) } }
                        } else {
                            Button(TaoGroupText.archiveGroup, role: .destructive) { isArchiving = true }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            #if os(iOS)
            .navigationTitle(TaoGroupText.groupInfo)
            .navigationDestination(item: $openedCard) { accountID in card(accountID) }
            .taoIOSDemoStage("groupinfo \(record.title)")
            .toolbar {
                if let onClose {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "Close", comment: "Closes the Contact Info inspector"), action: onClose)
                    }
                }
            }
            #endif
            #if DEBUG
            .onAppear {
                guard path.isEmpty, openedCard == nil, Self.demoOpensMemberCard,
                      let accountID = members.first(where: { $0 != own && !record.isBot($0) && !host.isDirectContact($0) })
                else { return }
                // After a beat, as a click would: the stack is on screen by then.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    if embedsNavigation { path = [.member(accountID)] } else { openedCard = accountID }
                }
            }
            #endif
        } else {
            ContentUnavailableView(TaoGroupText.groupInfo, systemImage: "person.2")
        }
    }

    private func memberRow(_ accountID: String, record: TaoGroupRecord) -> some View {
        let isBot = record.latest.bot == accountID
        let name = host.groupMemberName(accountID)
        return link(to: .member(accountID)) {
            HStack(spacing: TaoUIMetrics.space[4]) {
                TaoUIAvatar(image: nil, name: name, seed: accountID, size: 32, shape: isBot ? .squircle : .circle,
                            accessibilityHidden: true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: TaoUIMetrics.space[2]) {
                        Text(name).lineLimit(1)
                        if isBot { TaoGroupBotBadge() }
                        if host.pinnedKeys(for: accountID)?.isHeld == true {
                            Image(systemName: "exclamationmark.shield").foregroundStyle(TaoUIColor.warning)
                        }
                    }
                    Text(isBot ? TaoGroupText.botCaption : shortAccount(accountID))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// A member's card (docs/group-chats.md §4.2): the name and account id, the safety code with this
/// account and Mark as Verified, the held key with Accept New Key, and Message for a contact.
struct TaoGroupMemberCard: View {
    let host: any TaoGroupHost
    let groupID: String
    let accountID: String

    var body: some View {
        let name = host.groupMemberName(accountID)
        let keys = host.pinnedKeys(for: accountID)
        let isBot = host.groupRecord(groupID)?.isBot(accountID) == true
        let isSelf = accountID == host.groupOwnAccountID
        Form {
            Section {
                VStack(spacing: TaoUIMetrics.space[3]) {
                    TaoUIAvatar(image: nil, name: name, seed: accountID, size: TaoUIMetrics.infoAvatar,
                                shape: isBot ? .squircle : .circle, accessibilityHidden: true)
                    HStack {
                        Text(name).font(.system(.title3, design: .serif))
                        if isBot { TaoGroupBotBadge() }
                    }
                    Text(accountID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, TaoUIMetrics.space[3])
            }
            if keys?.isHeld == true {
                Section {
                    Text(TaoGroupText.keyChanged(name)).font(.footnote)
                    Button(TaoGroupText.acceptNewKey) { host.acceptGroupMemberKey(accountID) }
                }
            }
            if !isSelf, let digits = host.memberSafetyCode(accountID) {
                Section(TaoGroupText.safetyCode) {
                    Text(TaoSafetyCode.formatted(digits))
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .accessibilityLabel(Text(TaoGroupText.safetyCode))
                        .accessibilityValue(Text(digits))
                    // The QR of the same digits, as Contact Info shows it for a contact.
                    if let link = host.memberSafetyCodeLink(accountID), let qr = TaoGroupQRCode.image(link) {
                        qr
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 160, height: 160)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .accessibilityLabel(Text(TaoGroupText.safetyCodeQR))
                    }
                    Text(TaoGroupText.compareMemberCode(name))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if keys?.verifiedAt != nil {
                        Label(TaoGroupText.verified, systemImage: "checkmark.seal.fill")
                            .foregroundStyle(TaoUIColor.success)
                        Button(TaoGroupText.unmarkVerified) { host.setGroupMemberVerified(false, accountID: accountID) }
                    } else {
                        Button(TaoGroupText.markVerified) { host.setGroupMemberVerified(true, accountID: accountID) }
                    }
                }
            }
            if !isSelf, host.isDirectContact(accountID) {
                Section {
                    Button(TaoGroupText.messageMember) { host.openDirectChat(accountID) }
                }
            }
        }
        .formStyle(.grouped)
        #if os(iOS)
        .navigationTitle(name)
        .taoIOSDemoStage("membercard \(name)")
        #endif
    }
}

/// The QR of a safety-code link, drawn by each platform's renderer.
enum TaoGroupQRCode {
    static func image(_ text: String) -> Image? {
        #if os(macOS)
        QRCodeRenderer.image(from: text).map { Image(nsImage: $0) }
        #else
        TaoIOSQRCodeRenderer.image(from: text).map { Image(uiImage: $0) }
        #endif
    }
}

// MARK: - The admin's sheets (docs/group-chats.md §6.4)

/// New Group, or Add Members… of a group: the people of the server ("You" first), the guests of
/// the outer circle, the group bot when the server names one; a search, the count, and Create.
struct TaoGroupMemberPicker: View {
    enum Mode: Equatable {
        case create
        case add(String)
    }

    let host: any TaoGroupHost
    let mode: Mode
    var onCreated: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var people: [TaoServerAdminPeoplePayload.Person] = []
    @State private var selected: Set<String> = []
    @State private var includeBot = false
    @State private var query = ""
    @State private var isWorking = false
    @State private var didLoad = false

    private var existing: Set<String> {
        guard case .add(let groupID) = mode, let record = host.groupRecord(groupID) else { return [] }
        return Set(record.membership().members)
    }

    var body: some View {
        NavigationStack {
            Form {
                if mode == .create {
                    Section {
                        TextField(TaoGroupText.groupName, text: $title)
                    }
                }
                let own = host.groupOwnAccountID
                let filtered = people.filter { person in
                    query.isEmpty || (person.displayName ?? "").localizedCaseInsensitiveContains(query) || person.accountID.contains(query)
                }
                Section(TaoGroupText.people) {
                    ForEach(filtered.filter { !$0.isGuest }, id: \.accountID) { person in
                        row(person, isSelf: person.accountID == own)
                    }
                }
                let guests = filtered.filter(\.isGuest)
                if !guests.isEmpty {
                    Section(TaoGroupText.guests) {
                        ForEach(guests, id: \.accountID) { person in row(person, isSelf: false) }
                    }
                }
                if let bot = host.offeredGroupBot, mode == .create || botMissing {
                    Section(TaoGroupText.bot) {
                        Toggle(isOn: $includeBot) {
                            VStack(alignment: .leading) {
                                Text(bot.displayName ?? shortAccount(bot.accountID))
                                Text(TaoGroupText.botCaption).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section {
                } footer: {
                    Text(TaoGroupText.selected(selected.count + (includeBot ? 1 : 0)))
                }
            }
            .formStyle(.grouped)
            .searchable(text: $query)
            .navigationTitle(mode == .create ? TaoGroupText.newGroup : TaoGroupText.addMembers)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel", comment: "Cancel button")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(mode == .create ? TaoGroupText.create : String(localized: "Add", comment: "Adds the chosen members")) {
                        submit()
                    }
                    .disabled(!canSubmit || isWorking)
                }
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 560)
        #endif
        .task {
            guard !didLoad else { return }
            didLoad = true
            people = await host.loadGroupCandidates()
            if mode == .create, let own = host.groupOwnAccountID, people.contains(where: { $0.accountID == own }) {
                selected.insert(own)
            }
            if case .add(let groupID) = mode, let record = host.groupRecord(groupID) {
                includeBot = record.latest.bot != nil
            }
        }
    }

    private var botMissing: Bool {
        guard case .add(let groupID) = mode else { return false }
        return host.groupRecord(groupID)?.latest.bot == nil
    }

    private var canSubmit: Bool {
        switch mode {
        case .create:
            return TaoGroups.isValidTitle(title) && !selected.isEmpty
        case .add:
            return !selected.subtracting(existing).isEmpty || (includeBot && botMissing)
        }
    }

    private func row(_ person: TaoServerAdminPeoplePayload.Person, isSelf: Bool) -> some View {
        let isExisting = existing.contains(person.accountID)
        let isOn = isExisting || selected.contains(person.accountID)
        let name = isSelf ? TaoGroupText.you : (person.displayName?.nilIfEmpty ?? shortAccount(person.accountID))
        return Button {
            guard !isExisting else { return }
            if selected.contains(person.accountID) { selected.remove(person.accountID) } else { selected.insert(person.accountID) }
        } label: {
            HStack(spacing: TaoUIMetrics.space[4]) {
                TaoUIAvatar(image: nil, name: name, seed: person.accountID, size: 28, accessibilityHidden: true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).lineLimit(1)
                    if person.isGuest {
                        Text(TaoGroupText.guestBadge).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isOn ? TaoUIColor.accent : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isExisting)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func submit() {
        isWorking = true
        Task {
            switch mode {
            case .create:
                if let id = await host.createGroup(title: title, members: Array(selected), includeBot: includeBot) {
                    onCreated?(id)
                    dismiss()
                }
            case .add(let groupID):
                await host.addGroupMembers(groupID, Array(selected.subtracting(existing)),
                                           includeBot: botMissing && includeBot ? true : nil)
                dismiss()
            }
            isWorking = false
        }
    }
}

/// Rename…: the title, checked by the same rule the document is (1–120 characters).
struct TaoGroupRenameSheet: View {
    let host: any TaoGroupHost
    let groupID: String

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField(TaoGroupText.groupName, text: $title)
            }
            .formStyle(.grouped)
            .navigationTitle(TaoGroupText.renameGroup)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel", comment: "Cancel button")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Save", comment: "Saves the new group title")) {
                        let value = title
                        Task { await host.renameGroup(groupID, to: value) }
                        dismiss()
                    }
                    .disabled(!TaoGroups.isValidTitle(title) || TaoGroups.trimmedTitle(title) == host.groupRecord(groupID)?.title)
                }
            }
        }
        #if os(macOS)
        .frame(width: 400, height: 180)
        #endif
        .onAppear { title = host.groupRecord(groupID)?.title ?? "" }
    }
}

/// Settings › Groups of the admin: every group of the server, those it is not in and archived ones.
struct TaoGroupsSettingsList: View {
    let host: any TaoGroupHost
    let onOpen: (String) -> Void

    var body: some View {
        let groups = host.groupsState.allGroups
        if groups.isEmpty {
            Text(TaoGroupText.noGroups).foregroundStyle(.secondary)
        } else {
            ForEach(groups, id: \.groupID) { record in
                Button {
                    onOpen(record.groupID)
                } label: {
                    HStack(spacing: TaoUIMetrics.space[4]) {
                        TaoGroupAvatar(groupID: record.groupID, size: 28, accessibilityHidden: true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(record.title).lineLimit(1)
                            Text(TaoGroupText.memberCount(record.membership().members.count))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if host.groupsState.isFrozen(record) {
                            Label(TaoGroupText.waitingForHandOver, systemImage: "snowflake")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if record.isArchived {
                            Text(TaoGroupText.archivedBadge).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}
