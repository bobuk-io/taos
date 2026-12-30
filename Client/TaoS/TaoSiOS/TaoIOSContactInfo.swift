//
//  TaoIOSContactInfo.swift
//  TaoSiOS
//
//  Contact Info (design-spec §4.15, gap G-16): the page that finally shows what the app already
//  knew — the account id, the key fingerprint, the pinned messages and everything the chat has
//  shared — plus the doors to Talk, Pin Chat, Mark Unread and Remove Contact.
//
//  One view in two placements (spec §3.2): pushed on the Chats or Contacts stack (iPhone), or the
//  iPad inspector column with its own `NavigationStack` so "See All" pushes inside the column.
//
//  Created in step I2; step I4 put the shared-item leaves on the media viewer, Quick Look and the one
//  playback controller. The fingerprint formatter is `TaoKeyFingerprint` (0c, TaoCore).
//

import SwiftUI
import UIKit

/// Where this page is drawn — it decides the avatar size, the chrome and where "See All" pushes.
enum TaoIOSContactInfoPlacement: Equatable {
    /// A page on the chat stack (`origin: .chat`) or the contacts stack (`origin: .directory`).
    case push(origin: TaoIOSContactInfoOrigin)
    /// The iPad inspector column (spec §3.4).
    case inspector

    var origin: TaoIOSContactInfoOrigin {
        switch self {
        case let .push(origin): return origin
        // The inspector always sits next to the chat it describes.
        case .inspector: return .chat
        }
    }
}

/// The three shared-item segments (§4.15).
extension TaoIOSSharedItemsKind: CaseIterable, Identifiable {
    static var allCases: [TaoIOSSharedItemsKind] { [.media, .files, .voice] }

    var id: String { title }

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

struct TaoIOSContactInfo: View {
    @Bindable var model: TaoIOSModel
    let contact: TaoIOSContact
    let placement: TaoIOSContactInfoPlacement
    let idiom: UIUserInterfaceIdiom

    /// The inspector pushes "See All" inside its own stack and hands this closure in; the pushed
    /// placement leaves it nil and uses the model paths instead (spec §4.15).
    var seeAllInInspector: ((TaoIOSSharedItemsKind) -> Void)?
    /// §3.7: the pushed page hosts the feedback only while no sheet of its window is up. The
    /// inspector never hosts (see `root`), so it leaves this at the default.
    var isTopmost = true

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var segment: TaoIOSSharedItemsKind = .media
    @State private var contactPendingRemoval: TaoIOSContact?
    @State private var didCopyAccountID = false
    @State private var isConfirmingBlock = false
    @State private var isWalkieTalkiePresented = false

    /// How many items each segment shows before "See All" (§4.15).
    private static let previewCount = 6

    var body: some View {
        root
            // §4.15's wireframe draws a "Contact Info" heading on the iPad too, and the inspector
            // column's `NavigationStack` bar **merges into the chat detail's toolbar**, which
            // swallows a `navigationTitle` (the column read "Talk ⓘ ✕" with no heading — I2 → S1,
            // left to I6). The fix is the one I5 used for the thread column: draw the heading in the
            // column's own content, on its glass top bar, and keep the navigation title for the
            // pushed iPhone page where it works.
            .taoTopBar {
                if placement == .inspector {
                    inspectorHeading
                }
            }
            .navigationTitle(Text(String(
                localized: "Contact Info",
                comment: "Title of the Contact Info page"
            )))
            .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $isWalkieTalkiePresented) {
            TaoIOSWalkieTalkieView(model: model, contactID: contact.id)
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
        .taoBlockConfirmation(name: contact.displayName, isPresented: $isConfirmingBlock) {
            Task { await model.setBlocked(contact.accountID, true) }
        }
        // docs/client.md "Blocking and reporting": the list is read again when Contact Info opens;
        // "Frozen accounts": so is whether the contact is switched off.
        .task(id: contact.id) {
            await model.refreshBlocks()
            await model.refreshFrozenMark(for: contact.accountID)
        }
        // §4.15 "States": the contact disappeared (removed here or on another device) — the page pops
        // and the inspector closes.
        .onChange(of: model.contact(withID: contact.id) == nil) { _, isGone in
            guard isGone else { return }
            dismissSelf()
        }
        // The placement is part of the marker because SwiftUI builds the content of an `.inspector`
        // eagerly: without it a chat shot on iPhone would print the same line as the real page.
        .taoIOSDemoStage("contactinfo \(contact.displayName) \(placement == .inspector ? "inspector" : "push")")
    }

    /// The heading the iPad inspector column draws for itself (see the comment on `body`).
    private var inspectorHeading: some View {
        Text(String(localized: "Contact Info", comment: "Title of the Contact Info page"))
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, TaoUIMetrics.space[2])
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: Root page

    private var root: some View {
        ScrollView {
            VStack(spacing: 0) {
                // iPhone: the hero runs edge to edge above the padded page (§4.15).
                if isEdgeToEdgeHero {
                    hero
                }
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
                    shareContact
                    blockAndReport
                    removeContact
                }
                .padding(.horizontal, TaoUIMetrics.space[6])
                .padding(.vertical, TaoUIMetrics.space[6])
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(TaoUIColor.pageBackground ?? Color(uiColor: .systemGroupedBackground))
        // Spec §4.21 hosts **one** toast per window. The pushed page covers the list it was pushed
        // from, so it has to host: its own "Pinned." / "Button failed: …" would otherwise land on a
        // surface nobody can see. The iPad inspector is the opposite case — it sits *beside* the
        // chat column (which already hosts this contact's feedback) and the sidebar (which hosts the
        // unscoped lines), so hosting here would draw every toast twice (I2 review round 1).
        .taoIOSToastHost(
            model: model,
            isTopmost: isTopmost && placement != .inspector,
            contactID: contact.id,
            includesUnscoped: placement != .inspector
        )
        // §4.20: this page can be reached from the Contacts tab, where no chat screen is below it, so
        // it installs its own viewer / Quick Look / share host rather than borrowing the chat's.
        .taoIOSMediaHost(model: model, contactID: contact.id)
        #if DEBUG
        // `-TaoSDemoStage sharedMedia` presses this page's own See All (the iPhone inspector copy is
        // built eagerly and must not consume the stage).
        .taoIOSDemoSharedItemsStage(isEnabled: placement != .inspector || idiom == .pad) { seeAll($0) }
        #endif
    }

    /// The page's hero (§4.15): the contact's avatar as a square, edge to edge on iPhone, the
    /// column's width capped and rounded on iPad. Its video avatar loops here, and only here.
    private var hero: some View {
        TaoIOSContactHeroAvatar(
            contact: contact,
            cornerRadius: isEdgeToEdgeHero ? 0 : TaoUIMetrics.heroAvatarRadius,
            videoURL: model.avatarVideoURL(for: contact)
        )
        .frame(maxWidth: isEdgeToEdgeHero ? .infinity : TaoUIMetrics.heroAvatarMaxSide)
        .accessibilityHidden(true)
    }

    private var isEdgeToEdgeHero: Bool {
        idiom == .phone
    }

    private var identity: some View {
        VStack(spacing: TaoUIMetrics.space[3]) {
            if !isEdgeToEdgeHero {
                hero
            }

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

    /// "Bot · online" / "Bot" / "Person" (§4.15); an unknown kind reads "Contact" rather than
    /// claiming the contact is a person. There is no rename here (G-15 is out of scope).
    private var subtitle: String {
        guard let kind = contact.kind else {
            return String(localized: "Contact", comment: "Contact Info subtitle of a contact of unknown kind")
        }
        guard kind == .bot else {
            return String(localized: "Person", comment: "Contact Info subtitle of a person")
        }
        if model.isContactOnline(contact.id) {
            return String(localized: "Bot · online", comment: "Chat header status: a bot that answers right now")
        }
        return String(localized: "Bot", comment: "Chat header status: a bot")
    }

    /// Always three 72 × 56 buttons (§4.15): Talk, Pin Chat, and a third that depends on where the
    /// page was opened — Mark Unread from a chat, Message from the Contacts directory.
    ///
    /// At accessibility text sizes the three **stack** into full-width rows instead (spec §6.1:
    /// "Buttons wrap or stack", "there are no fixed-width text containers"). A 72 pt box cannot hold
    /// "Mark as Unread" at AX5 — it drew outside its own glass, exactly like the pinned bar did
    /// (I2 review round 2) — and `minimumScaleFactor` alone would answer an accessibility setting by
    /// shrinking the text it asked to enlarge.
    @ViewBuilder
    private var actions: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: TaoUIMetrics.space[3]) {
                actionButtons
            }
        } else {
            HStack(spacing: TaoUIMetrics.space[4]) {
                actionButtons
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        Group {
            actionButton(
                title: String(localized: "Talk", comment: "Chat header button that opens Walkie-Talkie"),
                systemImage: "person.wave.2.fill",
                accessibilityLabel: String(localized: "Walkie-Talkie", comment: "Chat toolbar button")
            ) {
                isWalkieTalkiePresented = true
            }

            let isPinned = model.isChatPinned(contact.id)
            actionButton(
                title: isPinned
                    ? String(localized: "Unpin Chat", comment: "Chat row menu")
                    : String(localized: "Pin Chat", comment: "Chat row menu"),
                systemImage: isPinned ? "pin.slash" : "pin"
            ) {
                model.setChatPinned(contact.id, !isPinned)
            }

            if placement.origin == .directory {
                actionButton(
                    title: String(localized: "Message", comment: "Contact row menu"),
                    systemImage: "bubble.left"
                ) {
                    model.navigate(to: .chat(contactID: contact.id, messageID: nil), idiom: idiom)
                }
            } else {
                let isUnread = model.unreadCount(for: contact.id) > 0
                actionButton(
                    title: isUnread
                        ? String(localized: "Mark as Read", comment: "Chat row menu")
                        : String(localized: "Mark as Unread", comment: "Chat row menu"),
                    systemImage: isUnread ? "checkmark.message" : "message.badge"
                ) {
                    if isUnread {
                        model.markChatRead(contact.id)
                    } else {
                        model.markChatUnread(contact.id)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func actionButton(
        title: String,
        systemImage: String,
        accessibilityLabel: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            Button(action: action) {
                HStack(spacing: TaoUIMetrics.space[4]) {
                    Image(systemName: systemImage)
                        .font(.body.weight(.semibold))
                    Text(title)
                        .font(.callout)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, TaoUIMetrics.space[4])
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, TaoUIMetrics.space[3])
            }
            .taoGlassButtonStyle()
            // The height floor of §4.15 survives; the width is the page's, so a wrapped
            // "Mark as Unread" stays inside its own glass (spec §6.1).
            .frame(maxWidth: .infinity, minHeight: 56)
            .foregroundStyle(TaoUIColor.accentText)
            .accessibilityLabel(Text(accessibilityLabel ?? title))
        } else {
            Button(action: action) {
                VStack(spacing: TaoUIMetrics.space[0]) {
                    Image(systemName: systemImage)
                        .font(.system(size: 17, weight: .semibold))
                    Text(title)
                        .font(.caption2)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.7)
                        // Wrap the second word onto the second line instead of truncating it.
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .taoGlassButtonStyle()
            // Spec §4.15: three 72 × 56 buttons. The frame goes **outside** the style, or the glass
            // background adds its own padding around a 72 pt label and the row grows to fill the page.
            .frame(width: 72, height: 56)
            .foregroundStyle(TaoUIColor.accentText)
            .accessibilityLabel(Text(accessibilityLabel ?? title))
        }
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
                        .foregroundStyle(TaoUIColor.incomingText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    Image(systemName: "doc.on.doc")
                        .foregroundStyle(.secondary)
                        .imageScale(.small)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: TaoUIMetrics.minHitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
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
    private var liveContact: TaoIOSContact { model.contact(withID: contact.id) ?? contact }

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
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Text(TaoSafetyCode.formatted(digits))
                    .font(.title3.monospaced())
                    .textSelection(.enabled)
                    .accessibilityLabel("Safety code \(digits)")
                if let link = model.safetyCodeLink(for: contact.id), let image = TaoIOSQRCodeRenderer.image(from: link) {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 160, height: 160)
                        .accessibilityLabel("Safety code QR")
                }
                Text("Compare these digits with the ones \(contact.displayName) sees for you in their Contact Info — read them to each other or hold the phones side by side. If they match, nobody is between you.")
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
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                } else {
                    Button(String(localized: "Mark as Verified", comment: "Contact Info: the person compared the safety code")) {
                        model.setKeysVerified(true, for: contact.id)
                    }
                    .buttonStyle(.bordered)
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
                .frame(minHeight: TaoUIMetrics.minHitTarget)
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
                        jump(to: pin)
                    } label: {
                        HStack(spacing: TaoUIMetrics.space[3]) {
                            Text(model.pinPreview(pin, contactID: contact.id))
                                .font(.callout)
                                .foregroundStyle(TaoUIColor.incomingText)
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
                        .frame(minHeight: TaoUIMetrics.minHitTarget)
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
                ForEach(TaoIOSSharedItemsKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            let items = model.sharedItems(for: contact.id, kind: segment)
            if items.isEmpty {
                Text(segment.emptyText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                TaoIOSSharedItemsContent(
                    model: model,
                    contact: contact,
                    kind: segment,
                    messages: Array(items.prefix(Self.previewCount))
                )

                if items.count > Self.previewCount {
                    Button {
                        seeAll(segment)
                    } label: {
                        HStack(spacing: TaoUIMetrics.space[1]) {
                            Text(String(localized: "See All", comment: "Contact Info shared items"))
                            Image(systemName: "chevron.forward")
                                .font(.caption)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: TaoUIMetrics.minHitTarget)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(TaoUIColor.accentText)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
    }

    // MARK: Share

    /// §4.15 **Share Contact…**: the forward picker, We and Saved Messages among its chats; the chosen
    /// one gets this contact's card at once (docs/protocol.md "Contact Cards").
    private var shareContact: some View {
        Button {
            model.beginShareContact(contact)
        } label: {
            Label(
                String(localized: "Share Contact…", comment: "Contact Info row; opens the chat picker"),
                systemImage: "person.crop.circle.badge.plus"
            )
            .frame(maxWidth: .infinity, minHeight: TaoUIMetrics.minHitTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(TaoUIColor.accentText)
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
                            .frame(maxWidth: .infinity, minHeight: TaoUIMetrics.minHitTarget, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(TaoUIColor.accentText)
                } else {
                    Button(role: .destructive) {
                        isConfirmingBlock = true
                    } label: {
                        Label(TaoSecurityStrings.block(contact.displayName), systemImage: "hand.raised")
                            .frame(maxWidth: .infinity, minHeight: TaoUIMetrics.minHitTarget, alignment: .leading)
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
                        .frame(maxWidth: .infinity, minHeight: TaoUIMetrics.minHitTarget, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(TaoUIColor.accentText)
            }
        }
    }

    // MARK: Remove

    private var removeContact: some View {
        Button(role: .destructive) {
            contactPendingRemoval = contact
        } label: {
            Label(
                String(localized: "Remove Contact…", comment: "Chat row menu; opens the confirmation"),
                systemImage: "trash"
            )
            .frame(maxWidth: .infinity, minHeight: TaoUIMetrics.minHitTarget, alignment: .leading)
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

    // MARK: Actions

    /// "See All" pushes inside the inspector's own stack on iPad, and onto the model path that
    /// carried this page on iPhone (spec §4.15).
    private func seeAll(_ kind: TaoIOSSharedItemsKind) {
        let route = TaoIOSChatRoute.sharedItems(contactID: contact.id, kind: kind)
        switch placement {
        case .inspector:
            seeAllInInspector?(kind)
        case let .push(origin):
            if origin == .directory {
                model.setContactsPath(model.contactsPath + [route])
            } else {
                model.setChatPath(model.chatPath + [route])
            }
        }
    }

    /// A pinned message lives in the conversation, so the page steps aside first (spec §4.15:
    /// "iPhone pops back to the chat first"); from the directory that means opening the chat.
    private func jump(to pin: TaoIOSPinnedMessage) {
        switch placement {
        case .inspector:
            model.setInspector(nil)
        case let .push(origin):
            if origin == .directory {
                model.navigate(to: .chat(contactID: contact.id, messageID: nil), idiom: idiom)
            } else {
                model.setChatPath([])
            }
        }
        model.jumpToPin(pin, contactID: contact.id)
    }

    private func dismissSelf() {
        switch placement {
        case .inspector:
            model.setInspector(nil)
        case let .push(origin):
            if origin == .directory {
                model.setContactsPath([])
            } else {
                model.setChatPath([])
            }
        }
    }
}

/// The iPad inspector column (spec §3.4): the same page inside its **own** `NavigationStack`, so
/// "See All" pushes within the column instead of taking over the chat.
///
/// It is a separate view on purpose: putting the stack in one branch of a conditional inside
/// `TaoIOSContactInfo` made SwiftUI refuse to render the pushed iPhone page at all (it drew its
/// yellow placeholder — `shots/I2/probe-info5.png`; the same build without the conditional is
/// `shots/I2/probe-info4.png`).
struct TaoIOSContactInfoInspector: View {
    @Bindable var model: TaoIOSModel
    let contact: TaoIOSContact
    let idiom: UIUserInterfaceIdiom

    @State private var path: [TaoIOSSharedItemsKind] = []

    var body: some View {
        NavigationStack(path: $path) {
            TaoIOSContactInfo(
                model: model,
                contact: contact,
                placement: .inspector,
                idiom: idiom,
                seeAllInInspector: { path.append($0) }
            )
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        model.setInspector(nil)
                    } label: {
                        Label(
                            String(localized: "Close", comment: "Closes the Contact Info inspector"),
                            systemImage: "xmark"
                        )
                    }
                }
            }
            .navigationDestination(for: TaoIOSSharedItemsKind.self) { kind in
                TaoIOSSharedItemsPage(
                    model: model,
                    contact: contact,
                    kind: kind,
                    // The inspector column never hosts: the chat beside it already does.
                    hostsFeedback: false
                )
            }
        }
    }
}

// MARK: - Shared items

extension TaoIOSModel {
    /// The one lookup behind the segmented control and both "See All" pages (G-16).
    func sharedItems(for contactID: String, kind: TaoIOSSharedItemsKind) -> [TaoIOSChatMessage] {
        switch kind {
        case .media: return sharedMedia(for: contactID)
        case .files: return sharedFiles(for: contactID)
        case .voice: return voiceNotes(for: contactID)
        }
    }
}

extension TaoIOSModel {
    /// Group Info's Media / Files / Voice (docs/group-chats.md §6.3), `TaoGroupHost`'s door to them.
    func groupSharedItems(_ groupID: String, seeAll: ((String) -> Void)?) -> AnyView {
        AnyView(TaoIOSGroupSharedItems(model: self, chatID: groupID, seeAll: seeAll))
    }

    func groupSharedItemsPage(_ groupID: String, kind: String) -> AnyView {
        guard let chat = contact(withID: groupID) else { return AnyView(EmptyView()) }
        return AnyView(TaoIOSSharedItemsPage(model: self, contact: chat, kind: TaoIOSSharedItemsKind(pageName: kind)))
    }
}

extension TaoIOSSharedItemsKind {
    /// The segment's name in Group Info's navigation (`TaoGroupInfoPage.sharedItems`).
    var pageName: String {
        switch self {
        case .media: return "media"
        case .files: return "files"
        case .voice: return "voice"
        }
    }

    init(pageName: String) {
        switch pageName {
        case "files": self = .files
        case "voice": self = .voice
        default: self = .media
        }
    }
}

/// Media / Files / Voice of a group's chat in Group Info, as Contact Info shows a contact's: the
/// first six of the segment picked and See All, pushed in Group Info's own stack (`seeAll`: the iPad
/// inspector, a sheet) or as the chat path's route on iPhone. Group Info can open with no chat
/// screen below it (a sheet from the list or Settings), so this installs its own viewer host.
struct TaoIOSGroupSharedItems: View {
    @Bindable var model: TaoIOSModel
    let chatID: String
    let seeAll: ((String) -> Void)?

    @State private var segment: TaoIOSSharedItemsKind = .media
    private static let previewCount = 6

    var body: some View {
        if let chat = model.contact(withID: chatID) {
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[4]) {
                Picker(
                    String(localized: "Shared Items", comment: "Contact Info segmented control"),
                    selection: $segment
                ) {
                    ForEach(TaoIOSSharedItemsKind.allCases) { kind in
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
                    TaoIOSSharedItemsContent(model: model, contact: chat, kind: segment,
                                             messages: Array(items.prefix(Self.previewCount)))
                    if items.count > Self.previewCount {
                        Button {
                            if let seeAll {
                                seeAll(segment.pageName)
                            } else {
                                model.setChatPath(model.chatPath + [.sharedItems(contactID: chatID, kind: segment)])
                            }
                        } label: {
                            HStack(spacing: TaoUIMetrics.space[1]) {
                                Text(String(localized: "See All", comment: "Contact Info shared items"))
                                Image(systemName: "chevron.forward")
                                    .font(.caption)
                                    .accessibilityHidden(true)
                            }
                            .frame(minHeight: TaoUIMetrics.minHitTarget)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(TaoUIColor.accentText)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
            .padding(.vertical, TaoUIMetrics.space[2])
            .taoIOSMediaHost(model: model, contactID: chatID)
        }
    }
}

/// The full "See All" list (spec §4.15): pushed on the chat / contacts stack on iPhone and inside
/// the inspector's own stack on iPad.
struct TaoIOSSharedItemsPage: View {
    @Bindable var model: TaoIOSModel
    let contact: TaoIOSContact
    let kind: TaoIOSSharedItemsKind
    /// The pushed page covers the surface it was pushed from and therefore hosts the feedback
    /// (spec §4.21 "Host"); the iPad inspector's copy sits *beside* the chat column, which already
    /// hosts this contact's toasts, so it passes `false` and nothing is drawn twice. Nothing raises
    /// a toast from here yet — I4's share / save / Quick Look failures will (I2 review round 2).
    var hostsFeedback = true
    /// §3.7: a page hosts only while no sheet of its window is up.
    var isTopmost = true

    var body: some View {
        ScrollView {
            let items = model.sharedItems(for: contact.id, kind: kind)
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[4]) {
                if items.isEmpty {
                    Text(kind.emptyText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    TaoIOSSharedItemsContent(
                        model: model,
                        contact: contact,
                        kind: kind,
                        messages: items
                    )
                }
            }
            .padding(TaoUIMetrics.space[6])
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(TaoUIColor.pageBackground ?? Color(uiColor: .systemGroupedBackground))
        .navigationTitle(Text(kind.title))
        .navigationBarTitleDisplayMode(.inline)
        .taoIOSToastHost(
            model: model,
            isTopmost: isTopmost && hostsFeedback,
            contactID: contact.id,
            includesUnscoped: hostsFeedback
        )
        .taoIOSMediaHost(model: model, contactID: contact.id)
        .taoIOSDemoStage("shareditems \(kind.title)")
    }
}

/// The grid or list of one segment, drawn the same way in the Contact Info preview and on the full
/// page. Step I4 put the leaves on the media viewer, Quick Look and the one playback controller, so
/// a photo, a file and a voice note behave here exactly as they do in the timeline (§4.15, §4.20).
struct TaoIOSSharedItemsContent: View {
    @Bindable var model: TaoIOSModel
    let contact: TaoIOSContact
    let kind: TaoIOSSharedItemsKind
    let messages: [TaoIOSChatMessage]

    @Environment(\.taoIOSMedia) private var media

    var body: some View {
        switch kind {
        case .media:
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: TaoUIMetrics.space[1]), count: 3),
                spacing: TaoUIMetrics.space[1]
            ) {
                ForEach(messages) { message in
                    if let image = message.image {
                        TaoIOSSharedMediaTile(attachment: image) {
                            media.openViewer(TaoIOSMediaViewerTarget(
                                contactID: contact.id,
                                messageID: message.id,
                                attachment: image,
                                sourceURL: nil,
                                sourceID: "shared-\(message.id.uuidString)"
                            ))
                        }
                        .taoIOSMediaZoomSource(id: "shared-\(message.id.uuidString)")
                    } else if let video = message.file, video.isVideoMessage {
                        // Video messages sit with the photos and open in the same viewer.
                        TaoSharedVideoTile(details: video.video, filename: video.filename) {
                            media.openViewer(TaoIOSMediaViewerTarget(
                                contactID: contact.id,
                                messageID: message.id,
                                attachment: nil,
                                video: video,
                                sourceURL: nil,
                                sourceID: "shared-\(message.id.uuidString)"
                            ))
                        }
                        .taoIOSMediaZoomSource(id: "shared-\(message.id.uuidString)")
                    }
                }
            }
        case .files:
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
                ForEach(messages) { message in
                    if let file = message.file {
                        HStack {
                            TaoIOSMessageFile(attachment: file, isOutgoing: false) {
                                media.openQuickLook(file, model: model, contactID: contact.id)
                            }
                            if let blob = file.blob { TaoOfflineFileButton(model: model, reference: blob) }
                        }
                    }
                }
            }
        case .voice:
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
                ForEach(messages) { message in
                    if let audio = message.audio {
                        if let blob = audio.blob {
                            TaoLazyRemoteAttachment(model: model, reference: blob, filename: audio.filename) { bytes in
                                voiceRow(audio.resolved(with: bytes), messageID: message.id)
                            }
                        } else { voiceRow(audio, messageID: message.id) }
                    }
                }
            }
        }
    }

    private func voiceRow(_ audio: TaoIOSAudioAttachment, messageID: UUID) -> some View {
        TaoIOSVoiceRow(playback: model.playback, attachment: audio, messageID: messageID,
                       contactID: contact.id, isOutgoing: false, surface: .info)
    }
}

/// One square photo in the Contact Info grid — a tap opens the full-screen viewer, which pages
/// through the whole chat's photos from there (§4.20).
struct TaoIOSSharedMediaTile: View {
    let attachment: TaoIOSImageAttachment
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image = attachment.image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .accessibilityIgnoresInvertColors()
                    } else {
                        Image(systemName: "photo")
                            .foregroundStyle(.secondary)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(attachment.image == nil
            ? String(localized: "Image unavailable", comment: "Placeholder of a photo that cannot be decoded")
            : String(localized: "Open image", comment: "Accessibility label of a photo in a bubble")))
        .accessibilityValue(Text(attachment.filename))
        .accessibilityAddTraits(.isButton)
    }
}
