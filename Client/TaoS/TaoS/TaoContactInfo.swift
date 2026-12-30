//
//  TaoContactInfo.swift
//  TaoS
//
//  Contact Info (design-spec §4.15, gap G-16): the inspector page that finally shows what the Mac
//  app already knew — the account id, the key fingerprint, the pinned messages and everything the
//  chat has shared — plus the doors to Pin Chat, Mark Unread and Remove Contact.
//
//  Created in step M2; M4 gave the three shared-item segments the new media leaves of §4.9 and their
//  Quick Look taps (§4.20). The fingerprint formatter is `TaoKeyFingerprint` (0c, TaoCore).
//

import AppKit
import SwiftUI

/// The three shared-item segments (§4.15), each with its own "See All" page.
enum TaoSharedItemsKind: String, Hashable, CaseIterable, Identifiable {
    case media
    case files
    case voice

    var id: String { rawValue }

    var title: String {
        switch self {
        case .media:
            return String(localized: "Media", comment: "Contact Info shared-items segment")
        case .files:
            return String(localized: "Files", comment: "Contact Info shared-items segment")
        case .voice:
            return String(localized: "Voice", comment: "Contact Info shared-items segment")
        }
    }

    var emptyText: String {
        switch self {
        case .media:
            return String(localized: "No photos yet", comment: "Empty Contact Info media segment")
        case .files:
            return String(localized: "No files yet", comment: "Empty Contact Info files segment")
        case .voice:
            return String(localized: "No voice messages yet", comment: "Empty Contact Info voice segment")
        }
    }
}

struct TaoContactInfo: View {
    @Bindable var model: TaoClientModel
    let contact: TaoContact
    let onClose: () -> Void

    /// The See All page over Contact Info, drawn in place under the header — never pushed. A
    /// `NavigationStack` inside the inspector hands its pushes to the window's split view: See All
    /// replaced the whole chat with the grid and the window's title with the app's (M1, 2026-11-11;
    /// Group Info's member cards did the same until H1).
    @State private var page: TaoSharedItemsKind?
    /// Back from a See All page lands on the segments it was opened from, not at the top of the page.
    @State private var returnsToSharedItems = false
    @State private var segment: TaoSharedItemsKind = .media
    @State private var contactPendingRemoval: TaoContact?
    @State private var didCopyAccountID = false
    @State private var isConfirmingBlock = false

    /// How many items each segment shows before "See All" (§4.15).
    private static let previewCount = 6

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let page {
                sharedItemsPage(page)
            } else {
                root
            }
        }
        // Another chat's Contact Info opens on its own first page.
        .onChange(of: contact.id) { page = nil }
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
        .taoBlockConfirmation(name: contact.displayName, isPresented: $isConfirmingBlock) {
            Task { await model.setBlocked(contact.accountID, true) }
        }
        // docs/client.md "Blocking and reporting": the list is read again when Contact Info opens;
        // "Frozen accounts": so is whether the contact is switched off.
        .task(id: contact.id) {
            await model.refreshBlocks()
            await model.refreshFrozenMark(for: contact.accountID)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: TaoUIMetrics.space[3]) {
            if let kind = page {
                Button {
                    returnsToSharedItems = true
                    page = nil
                } label: {
                    Label(
                        String(localized: "Back", comment: "Contact Info back button"),
                        systemImage: "chevron.backward"
                    )
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Back to contact info")
                .accessibilityIdentifier("contact-info-back")

                Text(kind.title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            } else {
                Text(String(localized: "Contact Info", comment: "Title of the Contact Info inspector"))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }

            Spacer(minLength: 0)

            Button(action: onClose) {
                Label(String(localized: "Close", comment: "Closes the Contact Info inspector"), systemImage: "xmark")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Close contact info")
        }
        .padding(.horizontal, TaoUIMetrics.space[5])
        .frame(height: 30)
    }

    // MARK: Root page

    private var root: some View {
        ScrollViewReader { proxy in
            rootScroll
                .onAppear {
                    guard returnsToSharedItems else { return }
                    returnsToSharedItems = false
                    proxy.scrollTo(Self.sharedItemsAnchor, anchor: .center)
                }
        }
    }

    private static let sharedItemsAnchor = "contact-info-shared-items"

    private var rootScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[7]) {
                identity
                actions
                TaoMuteSection(host: model, chatID: contact.id)
                accountID
                safetyCode
                security
                aboutBots
                otherApps
                pinnedMessages
                sharedItems
                    .id(Self.sharedItemsAnchor)
                shareContact
                blockAndReport
                removeContact
            }
            .padding(.horizontal, TaoUIMetrics.space[6])
            .padding(.vertical, TaoUIMetrics.space[6])
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var identity: some View {
        VStack(spacing: TaoUIMetrics.space[3]) {
            // The hero (§4.15): a square the inspector's width, capped. The one large avatar of a
            // contact — its video avatar loops here, and only here.
            TaoContactHeroAvatar(contact: contact, videoURL: model.avatarVideoURL(for: contact))
                .accessibilityHidden(true)

            Text(contact.displayName)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)

            // docs/protocol.md "Account trust": the server's own bot wears 🤖 ("🤖 Bot · online").
            Text(liveContact.isServerTrusted ? TaoServerTrustText.marked(subtitle) : subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)

            // docs/client.md "Frozen accounts": `frozen_contact_info` under the name.
            if isFrozen {
                Text(TaoSecurityStrings.frozenContactInfo)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(identityLabel))
        .accessibilityAddTraits(.isHeader)
    }

    /// "Weather, Bot, Server bot": the hero's words for VoiceOver, the 🤖 said in words.
    private var identityLabel: String {
        var parts = [contact.displayName, subtitle]
        if liveContact.isServerTrusted { parts.append(TaoServerTrustText.spoken) }
        if isFrozen { parts.append(TaoSecurityStrings.frozenContactInfo) }
        return parts.joined(separator: ", ")
    }

    private var isFrozen: Bool {
        !contact.isSharedChat && contact.accountID != model.account?.accountID && model.isFrozenContact(contact.accountID)
    }

    /// "Bot · online" / "Bot" / "Person" (§4.15). There is no rename here (G-15 is out of scope).
    private var subtitle: String {
        guard contact.isBot else {
            return String(localized: "Person", comment: "Contact Info subtitle of a person")
        }
        if model.isContactOnline(contact) {
            return String(localized: "Bot · online", comment: "Chat header status: a bot that answers right now")
        }
        return String(localized: "Bot", comment: "Chat header status: a bot")
    }

    /// Mac: Pin Chat and Mark Unread (§4.15; Talk is iOS only, and Message is unnecessary because
    /// Contact Info on the Mac always sits next to its chat).
    private var actions: some View {
        HStack(spacing: TaoUIMetrics.space[4]) {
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
                .frame(maxWidth: .infinity)
            }

            let isUnread = model.unreadCount(for: contact.id) > 0
            Button {
                if isUnread {
                    model.markChatRead(contact.id)
                } else {
                    model.markChatUnread(contact.id)
                }
            } label: {
                Label(
                    isUnread
                        ? String(localized: "Mark as Read", comment: "Chat row menu item")
                        : String(localized: "Mark as Unread", comment: "Chat row menu item"),
                    systemImage: isUnread ? "checkmark.message" : "message.badge"
                )
                .frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.bordered)
        .frame(maxWidth: .infinity)
    }

    // MARK: Account id (§4.15, catalogue class E: the row itself confirms)

    private var accountID: some View {
        section(String(localized: "Account ID", comment: "Contact Info section")) {
            Button {
                model.copyAccountID(for: contact)
                didCopyAccountID = true
            } label: {
                HStack(spacing: TaoUIMetrics.space[4]) {
                    Text(didCopyAccountID
                        ? String(localized: "Copied ✓", comment: "Copy row confirmation")
                        : shortAccount(contact.accountID))
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    Image(systemName: "doc.on.doc")
                        .foregroundStyle(.secondary)
                        .imageScale(.small)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Copy Account ID")
            .accessibilityLabel("Copy Account ID")
            .task(id: didCopyAccountID) {
                guard didCopyAccountID else { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                didCopyAccountID = false
            }
        }
    }

    // MARK: Security (§4.15 — no encryption claim is made anywhere, R-02)

    @ViewBuilder
    private var security: some View {
        if let fingerprint = model.keyFingerprint(for: contact.id) {
            section(String(localized: "Security", comment: "Contact Info section")) {
                HStack(alignment: .top, spacing: TaoUIMetrics.space[4]) {
                    Image(systemName: "key.horizontal")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: TaoUIMetrics.space[1]) {
                        Text(String(localized: "Key fingerprint", comment: "Contact Info security row"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(fingerprint)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                }

                Text("Compare this with the fingerprint shown on \(contact.displayName)'s device in Settings › Account. If they match, you're talking to the right account.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The contact as the model holds it now: `contact` is the value this page opened with, and the
    /// held key or the verified mark change under it.
    private var liveContact: TaoContact { model.contacts.first { $0.id == contact.id } ?? contact }

    /// docs/client.md "Key pinning and the safety code": the 60 digits of this account's and the
    /// contact's pinned keys, the QR of their link, the held key if any, and the local verified mark.
    @ViewBuilder
    private var safetyCode: some View {
        if let digits = model.safetyCode(for: contact.id) {
            section(String(localized: "Safety code", comment: "Contact Info section")) {
                if let pending = liveContact.pendingKeys {
                    Label {
                        if pending.isUnsigned {
                            Text(TaoKeyPinText.unsignedFootnote(contact.displayName))
                        } else {
                            Text("A different key for \(contact.displayName) arrived \(pending.seenAt.formatted(date: .abbreviated, time: .shortened)). It is held aside and sending is paused; compare the code below, then accept it or keep the old key.")
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.shield.fill").foregroundStyle(TaoUIColor.warning)
                    }
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    Button(pending.isUnsigned ? TaoKeyPinText.acceptKey
                           : String(localized: "Accept New Key", comment: "Contact Info: replace the pinned key")) {
                        model.acceptPendingKeys(for: contact.id)
                    }
                    .controlSize(.small)
                }
                Text(TaoSafetyCode.formatted(digits))
                    .font(.title3.monospaced())
                    .textSelection(.enabled)
                    .accessibilityLabel("Safety code \(digits)")
                if let link = model.safetyCodeLink(for: contact.id), let image = QRCodeRenderer.image(from: link) {
                    Image(nsImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 160, height: 160)
                        .accessibilityLabel("Safety code QR")
                }
                Text("Compare these digits with the ones \(contact.displayName) sees for you in their Contact Info — read them to each other or hold the devices side by side. If they match, nobody is between you.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let verifiedAt = liveContact.keysVerifiedAt {
                    HStack(spacing: TaoUIMetrics.space[3]) {
                        Label {
                            Text("Verified \(verifiedAt.formatted(date: .abbreviated, time: .shortened))")
                        } icon: {
                            Image(systemName: "checkmark.seal.fill").foregroundStyle(TaoUIColor.success)
                        }
                        .font(.callout)
                        Button(String(localized: "Unmark", comment: "Contact Info: drop the verified mark")) {
                            model.setKeysVerified(false, for: contact.id)
                        }
                        .controlSize(.small)
                    }
                } else {
                    Button(String(localized: "Mark as Verified", comment: "Contact Info: the person compared the safety code")) {
                        model.setKeysVerified(true, for: contact.id)
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder
    private var aboutBots: some View {
        if contact.isBot || liveContact.isServerTrusted {
            section(String(localized: "About Bots", comment: "Contact Info section")) {
                HStack(alignment: .top, spacing: TaoUIMetrics.space[4]) {
                    Image(systemName: "cpu")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("This is an automated account. Whoever runs it can read and keep what you send it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // docs/protocol.md "Account trust": why the server reads this one.
                if liveContact.isServerTrusted {
                    HStack(alignment: .top, spacing: TaoUIMetrics.space[4]) {
                        Text(TaoServerTrustText.mark)
                            .accessibilityHidden(true)
                        Text(TaoServerTrustText.explanation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    /// Delegated self-sync (§4.15 "Other Apps", docs/protocol.md): whether this bot may post what
    /// the person writes to it elsewhere into this chat as their own messages. The switch shows what
    /// the server holds once the page appears; a failed change flips it back with a toast.
    @ViewBuilder
    private var otherApps: some View {
        if contact.isBot {
            section(String(localized: "Other Apps", comment: "Contact Info section")) {
                Toggle(isOn: Binding(
                    get: { model.isSelfSyncDelegated(contact.id) },
                    set: { model.setSelfSyncDelegation(contact.id, enabled: $0) }
                )) {
                    Text(String(
                        localized: "Show my messages from other apps here",
                        comment: "Contact Info switch that lets a bot copy the user's messages from other apps into the chat"
                    ))
                    .font(.callout)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(model.isSelfSyncDelegationPending(contact.id))

                Text("\(contact.displayName) can post what you write to it in the browser into this chat as your own messages.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .task(id: contact.id) {
                await model.refreshSelfSyncDelegations()
            }
        }
    }

    // MARK: Pinned messages

    @ViewBuilder
    private var pinnedMessages: some View {
        let pins = model.pins(for: contact.id).sorted { $0.pinnedAt > $1.pinnedAt }
        if !pins.isEmpty {
            section(String(
                localized: "Pinned Messages (\(pins.count))",
                comment: "Contact Info section with the number of pinned messages"
            )) {
                ForEach(pins) { pin in
                    Button {
                        model.jumpToPin(pin, contactID: contact.id)
                    } label: {
                        HStack(spacing: TaoUIMetrics.space[3]) {
                            Text(model.pinPreview(pin, contactID: contact.id))
                                .font(.callout)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Text(TaoUIDate.rowTimestamp(pin.pinnedAt))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.forward")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text(String(
                        localized: "Jumps to the pinned message",
                        comment: "Accessibility hint of the pinned-message bar"
                    )))
                }
            }
        }
    }

    // MARK: Shared items

    private var sharedItems: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[4]) {
            Picker(
                String(localized: "Shared Items", comment: "Contact Info segmented control"),
                selection: $segment
            ) {
                ForEach(TaoSharedItemsKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            let items = messages(segment)
            if items.isEmpty {
                Text(segment.emptyText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                content(segment, messages: Array(items.prefix(Self.previewCount)))

                if items.count > Self.previewCount {
                    Button {
                        page = segment
                    } label: {
                        HStack(spacing: TaoUIMetrics.space[1]) {
                            Text(String(localized: "See All", comment: "Contact Info shared items"))
                            Image(systemName: "chevron.forward")
                                .font(.caption)
                                .accessibilityHidden(true)
                        }
                    }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("contact-info-see-all")
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
    }

    private func sharedItemsPage(_ kind: TaoSharedItemsKind) -> some View {
        ScrollView {
            let items = messages(kind)
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[4]) {
                if items.isEmpty {
                    Text(kind.emptyText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    content(kind, messages: items)
                }
            }
            .padding(TaoUIMetrics.space[6])
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // No `navigationTitle` here: the page lives inside the inspector, and a title set in it would
        // travel up into the window's title bar, which must stay the contact's name (M-HDR-01
        // PRESERVE). The header row carries the title instead.
        .accessibilityIdentifier("contact-info-page-\(kind.rawValue)")
    }

    private func messages(_ kind: TaoSharedItemsKind) -> [TaoChatMessage] {
        model.sharedItems(for: contact.id, kind: kind)
    }

    private func content(_ kind: TaoSharedItemsKind, messages: [TaoChatMessage]) -> some View {
        TaoSharedItemsContent(model: model, contactID: contact.id, kind: kind, messages: messages)
    }

    // MARK: Share

    /// §4.15 "Share Contact…": the forward picker, We and Saved Messages among the targets; the chosen
    /// chat gets a contact card (docs/protocol.md "Contact Cards").
    @ViewBuilder
    private var shareContact: some View {
        if contact.accountID != model.account?.accountID {
            Button {
                model.beginSharingContactCard(contact)
            } label: {
                Label("Share Contact…", systemImage: "person.crop.circle.badge.plus")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: Block and report (client-ui.md §4.22.4)

    /// Above Remove Contact…: Block / Unblock and Report, each when the broker lists `blocks` /
    /// `reports`; never for one's own account or We.
    @ViewBuilder
    private var blockAndReport: some View {
        if contact.accountID != model.account?.accountID, !contact.isWe {
            if model.supportsBlocks {
                if model.isBlocked(contact.accountID) {
                    Button {
                        Task { await model.setBlocked(contact.accountID, false) }
                    } label: {
                        Label(TaoSecurityStrings.unblock(contact.displayName), systemImage: "hand.raised.slash")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button(role: .destructive) {
                        isConfirmingBlock = true
                    } label: {
                        Label(TaoSecurityStrings.block(contact.displayName), systemImage: "hand.raised")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(TaoUIColor.destructive)
                }
            }
            if model.supportsReports {
                Button {
                    model.reportTarget = TaoReportTarget(accountID: contact.accountID, name: contact.displayName, chatID: contact.id)
                } label: {
                    Label(TaoSecurityStrings.reportContact(contact.displayName), systemImage: "exclamationmark.bubble")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Remove

    private var removeContact: some View {
        Button(role: .destructive) {
            contactPendingRemoval = contact
        } label: {
            Label("Remove Contact...", systemImage: "trash")
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(TaoUIColor.destructive)
    }

    // MARK: Section chrome

    @ViewBuilder
    private func section<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
            Text(title)
                .font(.caption.weight(.semibold))
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Shared items, drawn once (§4.15)

extension TaoClientModel {
    /// The one lookup behind the segmented control and the See All pages, of a contact's chat or a
    /// group's (G-16).
    func sharedItems(for contactID: String, kind: TaoSharedItemsKind) -> [TaoChatMessage] {
        switch kind {
        case .media: return sharedMedia(for: contactID)
        case .files: return sharedFiles(for: contactID)
        case .voice: return voiceNotes(for: contactID)
        }
    }

    /// Group Info's Media / Files / Voice (docs/group-chats.md §6.3), `TaoGroupHost`'s door to them.
    func groupSharedItems(_ groupID: String, seeAll: ((String) -> Void)?) -> AnyView {
        AnyView(TaoGroupSharedItems(model: self, chatID: groupID, seeAll: seeAll))
    }

    func groupSharedItemsPage(_ groupID: String, kind: String) -> AnyView {
        AnyView(TaoGroupSharedItemsPage(model: self, chatID: groupID, kind: TaoSharedItemsKind(rawValue: kind) ?? .media))
    }
}

/// The grid or list of one segment, the same in Contact Info, Group Info and their See All pages: a
/// photo or a file opens Quick Look on the chat's items (§4.20), a video the player, a voice note
/// plays with the one playback controller.
struct TaoSharedItemsContent: View {
    @Bindable var model: TaoClientModel
    let contactID: String
    let kind: TaoSharedItemsKind
    let messages: [TaoChatMessage]
    @Environment(\.taoQuickLook) private var quickLook

    var body: some View {
        switch kind {
        case .media:
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: TaoUIMetrics.space[1]), count: 3),
                spacing: TaoUIMetrics.space[1]
            ) {
                ForEach(messages) { message in
                    if let image = message.image {
                        TaoSharedMediaTile(attachment: image) {
                            // §4.20: the same window of items the bubble opens, so the panel's arrow
                            // keys walk the chat's media from here too.
                            quickLook(.message(id: message.id, contactID: contactID))
                        }
                    } else if let video = message.file, video.isVideoMessage {
                        // Video messages sit with the photos; a click plays one in the player sheet.
                        TaoSharedVideoTile(details: video.video, filename: video.filename,
                                           cornerRadius: TaoMediaMetrics.sharedTileRadius) {
                            quickLook(.video(video))
                        }
                    }
                }
            }
        case .files:
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
                ForEach(messages) { message in
                    if let file = message.file {
                        MessageFile(attachment: file) {
                            quickLook(.message(id: message.id, contactID: contactID))
                        }
                    }
                }
            }
        case .voice:
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
                ForEach(messages) { message in
                    if let audio = message.audio {
                        MessageAudio(
                            playback: model.playback,
                            attachment: audio,
                            messageID: message.id,
                            contactID: contactID
                        ) {
                            model.toggleVoicePlayback(audio, messageID: message.id, contactID: contactID)
                        }
                    }
                }
            }
        }
    }
}

/// Media / Files / Voice of a group's chat in Group Info, as Contact Info shows a contact's: the
/// first six of the segment picked and See All, pushed in Group Info's own navigation (`seeAll`).
/// Group Info sits beside its chat in the inspector, which has the detail's Quick Look, or opens as
/// a sheet, which has none — then this view hosts its own.
struct TaoGroupSharedItems: View {
    @Bindable var model: TaoClientModel
    let chatID: String
    let seeAll: ((String) -> Void)?

    @State private var segment: TaoSharedItemsKind = .media
    private static let previewCount = 6

    var body: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[4]) {
            Picker(
                String(localized: "Shared Items", comment: "Contact Info segmented control"),
                selection: $segment
            ) {
                ForEach(TaoSharedItemsKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            let items = model.sharedItems(for: chatID, kind: segment)
            if items.isEmpty {
                Text(segment.emptyText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                TaoSharedItemsContent(model: model, contactID: chatID, kind: segment,
                                      messages: Array(items.prefix(Self.previewCount)))
                if items.count > Self.previewCount, let seeAll {
                    Button {
                        seeAll(segment.rawValue)
                    } label: {
                        HStack(spacing: TaoUIMetrics.space[1]) {
                            Text(String(localized: "See All", comment: "Contact Info shared items"))
                            Image(systemName: "chevron.forward")
                                .font(.caption)
                                .accessibilityHidden(true)
                        }
                    }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("group-info-see-all")
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .padding(.vertical, TaoUIMetrics.space[2])
        .modifier(TaoQuickLookFallback(model: model))
    }
}

/// See All of Group Info: every item of one segment.
struct TaoGroupSharedItemsPage: View {
    @Bindable var model: TaoClientModel
    let chatID: String
    let kind: TaoSharedItemsKind

    var body: some View {
        ScrollView {
            let items = model.sharedItems(for: chatID, kind: kind)
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[4]) {
                if items.isEmpty {
                    Text(kind.emptyText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    TaoSharedItemsContent(model: model, contactID: chatID, kind: kind, messages: items)
                }
            }
            .padding(TaoUIMetrics.space[6])
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // No `navigationTitle`: Group Info's header names the page (a title here would travel up
        // into the window's title bar, M-HDR-01).
        .accessibilityIdentifier("group-info-page-\(kind.rawValue)")
        .modifier(TaoQuickLookFallback(model: model))
    }
}

/// Quick Look for a surface that may sit outside the chat's detail (Group Info as a sheet): the
/// detail's panel when there is one, else a host of its own.
private struct TaoQuickLookFallback: ViewModifier {
    let model: TaoClientModel
    @Environment(\.taoQuickLook) private var inherited
    @StateObject private var controller = TaoQuickLookController()

    func body(content: Content) -> some View {
        if inherited.isAvailable {
            content
        } else {
            content.taoQuickLookHost(model: model, controller: controller)
        }
    }
}

/// One square photo in the Contact Info grid. A click opens Quick Look on it (§4.15, §4.20, G-23).
struct TaoSharedMediaTile: View {
    let attachment: TaoImageAttachment
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image = attachment.image {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .accessibilityIgnoresInvertColors()
                    } else {
                        Image(systemName: "photo")
                            .foregroundStyle(.secondary)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: TaoMediaMetrics.sharedTileRadius, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: TaoMediaMetrics.sharedTileRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(attachment.image == nil ? Text("Image unavailable") : Text("Open image"))
        .accessibilityValue(Text(attachment.filename))
        .help(attachment.filename)
    }
}
