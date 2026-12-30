//
//  TaoChatView.swift
//  TaoS
//
//  The chat detail (design-spec §4.7): the header (title + status subtitle + avatar / info toolbar
//  items), the top stack (pinned bar, bot banner), the conversation pane and the one inspector that
//  hosts either the thread or Contact Info (§4.11, §4.15).
//
//  Split out of ContentView.swift in step 0a-3; the no-chat state arrived in M1, the chrome in M2.
//  The timeline and the bubbles are restyled in M3, the media in M4, the composer in M5.
//

import AppKit
import AVFoundation
import Combine
import CoreAudio
import CoreImage.CIFilterBuiltins
import PhotosUI
import Speech
import SwiftUI
import Textual
import UniformTypeIdentifiers
import UserNotifications

struct ChatView: View {
    @Bindable var model: TaoClientModel
    /// Per-window view state (§4.11): the user asked this window for Contact Info. The thread wins
    /// over it, so the inspector is never in two modes at once.
    @Binding var showsContactInfo: Bool
    /// §5.1.6: a drop of several files becomes a "Send N items" request. The window root presents
    /// the sheet (three presenters on one view break all but the last, §3.7), the detail detects it.
    @Environment(\.openWindow) private var openWindow
    /// Whether a drag is currently over this chat (§5.1.6 "a visible target").
    @State private var isDropTargeted = false
    /// Whether a pin/unpin is waiting for the server (§4.7.4). View state, shared by the top stack
    /// and — from M3 — the bubble menu that starts one.
    @StateObject private var pinActivity = TaoPinActivity()
    /// The chat this window showed before the current one (G-07, §4.7.6 lifecycle).
    @State private var previousChatID: String?
    /// How wide the inspector was dragged; what is shown also depends on the window.
    @State private var inspectorWidth = TaoMacColumnLayout.inspectorIdealWidth
    /// The one Quick Look panel of this detail (spec §4.20): the timeline, the inspector's thread and
    /// Contact Info all open it through `\.taoQuickLook`.
    @StateObject private var quickLook = TaoQuickLookController()

    var body: some View {
        // G-29: the chat the user can actually see — no `contacts.first` fallback anywhere.
        if let contact = model.activeChatContact {
            chat(for: contact)
        } else {
            TaoNoChatSelected(model: model)
                // The empty state fills the detail, so its toast lands at the top of the pane and
                // not in the middle of the ensō.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // An arrival plays whatever is on screen (M-AUD-05), so its Stop has to be here too:
                // the launch poll's voice notes sound before any chat is chosen (§4.12 "Stop").
                .taoTopBar {
                    TaoIncomingAudioBar(model: model, playback: model.playback)
                }
                // With no chat there is no top stack to stay clear of, so the empty state hosts the
                // (always unscoped) feedback itself.
                .taoToastHost(model: model, isActive: !isSheetOpen)
                // A removed or deselected chat takes its inspector with it (§4.15 "States").
                .task {
                    showsContactInfo = false
                    // G-07: going back to no chat at all still ends the band of the chat we left.
                    leavePreviousChat(next: nil)
                }
        }
    }

    /// §3.7: a sheet is the topmost surface and hosts the feedback itself, so the window root stops.
    private var isSheetOpen: Bool {
        model.isAddingContact
            || model.isSharingContact
            || model.isPresentingNewChat
            || model.forwardRequest != nil
    }

    @ViewBuilder
    private func chat(for contact: TaoContact) -> some View {
        // Neither a nested SwiftUI inspector nor an AppKit split (`HSplitView`) works under
        // NavigationSplitView on macOS 26: both count the sidebar's horizontal safe area into their
        // minimum width, so in a narrow window the detail was laid out too wide and off centre, with an
        // empty strip along the window's edge. These two panes are plain views inside the detail's width.
        GeometryReader { bounds in
            let showsInspector = model.selectedThreadRootMessage(for: contact.id) != nil || showsContactInfo
            let inspector = TaoMacColumnLayout.inspectorWidth(wanted: inspectorWidth, detailWidth: bounds.size.width)
            HStack(spacing: 0) {
                ChatConversationPane(
                    model: model,
                    contact: contact,
                    showAllPinnedMessages: { showContactInfo(for: contact) },
                    isToastHostActive: !isSheetOpen
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showsInspector {
                    inspectorContent(for: contact)
                        .frame(width: inspector)
                        .frame(maxHeight: .infinity)
                        .overlay(alignment: .leading) {
                            TaoInspectorDivider(width: inspector) {
                                inspectorWidth = TaoMacColumnLayout.inspectorWidth(wanted: $0, detailWidth: bounds.size.width)
                            }
                        }
                }
            }
            .frame(width: bounds.size.width, height: bounds.size.height)
        }
        // M-HDR-01 PRESERVE: the title sits on the view that wraps both the chat and the inspector,
        // so the window keeps the contact's name while a thread is open.
        .navigationTitle(contact.displayName)
        .navigationSubtitle(status(for: contact)?.text ?? "")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    // We is no contact: the header opens nothing (design-spec §4.17.1). A group's
                    // opens Group Info in the same inspector (docs/group-chats.md §6.3).
                    guard !contact.isWe else { return }
                    toggleContactInfo(for: contact)
                } label: {
                    TaoContactAvatar(
                        contact: contact,
                        size: TaoUIMetrics.headerAvatar,
                        isOnline: model.isContactOnline(contact),
                        accessibilityHidden: true
                    )
                }
                .buttonStyle(.plain)
                .help(contact.isWe ? "" : contact.isGroup ? TaoGroupText.groupInfo : String(localized: "Contact info"))
                .accessibilityLabel(Text(headerLabel(for: contact)))
                .accessibilityHint(Text(String(
                    localized: "Shows contact details",
                    comment: "Accessibility hint of the chat header avatar"
                )))
            }
            // Spec §2.6: the avatar is the one toolbar item without the shared toolbar background.
            .sharedBackgroundVisibility(.hidden)

            // docs/client-ui.md §4.3.1 "Muted chats": a window title is plain text, so the bell
            // stands beside it.
            if model.isChatMuted(contact.id) {
                ToolbarItem(placement: .navigation) {
                    TaoMutedBell()
                        .help(TaoMuteText.mutedChat)
                }
                .sharedBackgroundVisibility(.hidden)
            }

            // docs/protocol.md "Calls": a voice call, on a broker that has calls.
            if model.canCall(contact) {
                ToolbarItem(placement: .primaryAction) {
                    TaoCallButton(model: model, contact: contact)
                }
            }
            if model.canVideoCall(contact) {
                ToolbarItem(placement: .primaryAction) {
                    TaoCallButton(model: model, contact: contact, isVideo: true)
                }
            }

            // §4.7.2: the chat's latest threads, only while it has one.
            if !model.recentThreads(for: contact.id).isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    TaoThreadsButton(model: model, contactID: contact.id)
                }
            }
        }
        // §2.6 "Nav bars, toolbars … automatic system glass". Automatic means the bar is bare until
        // AppKit decides content is under it, and with a photo scrolling under the title "Mom" was
        // read over the picture (M3 carry-over). Asking for the bar's own background makes the
        // window title's ground the toolbar material in every scroll position.
        .toolbarBackground(TaoUIColor.chatBackground, for: .windowToolbar)
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .environmentObject(pinActivity)
        // §4.20: one host for the whole detail — the timeline, the inspector's thread and Contact
        // Info share it, so only one panel can ever be up in this window.
        .taoQuickLookHost(model: model, controller: quickLook)
        // §5.1.6: dropped files go into the tray. The thread's own `.onDrop` is innermost and wins
        // over this one, so a drop on the thread pane stays in the thread (UX-30).
        .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
            // Out of We the chat is read-only (design-spec §4.17.1).
            guard model.canWrite(to: contact.id) else { return false }
            return model.loadDroppedFileURLs(from: providers, contactID: contact.id) { urls in
                receiveDroppedFiles(urls, contact: contact)
            }
        }
        .overlay {
            // Nothing is advertised that is going to be refused: while the composer is editing the
            // drop still reports the kept toast, but the dashed inset stays away (fix round 2).
            if (isDropTargeted && model.canWrite(to: contact.id) && !model.isComposerEditing(for: contact.id))
                || isDemoDropTarget {
                TaoDropTarget(title: String(
                    localized: "Drop to attach to \(contact.displayName)",
                    comment: "Drop-target capsule over a chat"
                ))
            }
        }
        .onPasteCommand(of: [UTType.image, UTType.movie, UTType.fileURL]) { _ in
            model.stageClipboardMedia(into: .chat(contact.id))
        }
        .task(id: contact.id) {
            // §4.7.6 lifecycle, in this order: the chat we left loses its band, this chat's anchor
            // becomes its band (inside `markChatRead`), then the metadata sync runs.
            leavePreviousChat(next: contact.id)
            model.markChatRead(contact.id)
            await model.syncChatMetadata(for: contact)
        }
        .task(id: contact.id) {
            await openDemoQuickLookIfNeeded(contact)
        }
        .task(id: contact.id) {
            await openDemoSendItemsIfNeeded(contact)
        }
    }

    /// `-TaoSDemoStage dropTarget`: the highlight held on for the shot. Always false in Release.
    private var isDemoDropTarget: Bool {
        #if DEBUG
        return TaoDemoDropStage.isActive
        #else
        return false
        #endif
    }

    /// §5.1.6 (**Changed**): every dropped file goes into the composer's tray, to go as one message.
    private func receiveDroppedFiles(_ urls: [URL], contact: TaoContact) {
        guard !urls.isEmpty else { return }
        // Refused while editing — at the drop, for one file and for many alike (fix round 2; the
        // toast is the kept "Finish editing before sending attachments.").
        guard !model.refuseDropWhileEditing(contactID: contact.id) else { return }
        model.stageDroppedFiles(urls, into: .chat(contact.id))
    }

    /// `-TaoSDemoStage sendItems` (Appendix A): a screenshot cannot drag three files out of Finder,
    /// so the demo writes them and drops them into the tray as the drop would. Compiled out of Release.
    private func openDemoSendItemsIfNeeded(_ contact: TaoContact) async {
        #if DEBUG
        guard TaoDemoDropStage.opensSendItems else { return }
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        guard !Task.isCancelled else { return }
        guard let urls = await TaoDemoDropStage.itemURLs() else {
            TaoDemoDirector.warn("could not write the demo drop items")
            return
        }
        model.stageDroppedFiles(urls, into: .chat(contact.id))
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        guard !Task.isCancelled else { return }
        TaoDemoDirector.stage("sendItems")
        #endif
    }

    /// `-TaoSDemoRoute viewer:<name>` (Appendix A): a screenshot cannot click a photo, so the demo
    /// route opens the panel here — this view owns the Quick Look host. A no-op outside demo mode,
    /// and compiled out of Release entirely.
    private func openDemoQuickLookIfNeeded(_ contact: TaoContact) async {
        #if DEBUG
        guard let name = TaoDemoMediaStage.contactName,
              contact.displayName.localizedCaseInsensitiveContains(name) else { return }
        // The opening scroll first (a state change mid-layout cancels it), then the panel.
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        guard !Task.isCancelled else { return }
        guard let latest = model.mediaMessages(for: contact.id).last else {
            TaoDemoDirector.warn("chat '\(contact.displayName)' has no photo for Quick Look")
            return
        }
        quickLook.open(.message(id: latest.id, contactID: contact.id), model: model)
        // The panel is a window of its own; give it time to come up before the shot script is told.
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        guard !Task.isCancelled else { return }
        TaoDemoDirector.stage(TaoDemoMediaStage.label(name))
        #endif
    }

    /// G-07: `clearUnreadSeparator` is called for the **previous** chat only, so no chat can clear
    /// another's band.
    private func leavePreviousChat(next: String?) {
        guard let previous = previousChatID, previous != next else {
            previousChatID = next
            return
        }
        model.clearUnreadSeparator(for: previous)
        previousChatID = next
    }

    // MARK: Header status (G-33)

    private func status(for contact: TaoContact) -> TaoChatStatus? {
        TaoChatStatus.resolve(
            isOnline: model.isClientOnline,
            isSyncing: model.syncPhase.isSyncing,
            reconnectIn: model.clientReconnectDelaySeconds,
            isTyping: model.isTyping(contact.id),
            isBot: contact.isBot,
            isBotOnline: model.isContactOnline(contact),
            // docs/protocol.md "Account trust": the subtitle wears 🤖 ("🤖 Bot · online").
            isServerTrusted: contact.isServerTrusted
        )
    }

    /// "Weather, Bot, online" (spec §6.1); a person with nothing to report is just the name. The
    /// avatar itself is hidden from VoiceOver here, so this element carries the presence word
    /// (`requests-mac.md`, 0c → M1 carried requirement), and a server-trusted bot's 🤖 as words.
    private func headerLabel(for contact: TaoContact) -> String {
        var parts = [contact.displayName]
        if contact.isBot {
            parts.append(String(localized: "Bot", comment: "Badge next to a bot's name"))
            if model.isContactOnline(contact) {
                parts.append(String(localized: "Online", comment: "Accessibility value of the presence dot"))
            }
        }
        if contact.isServerTrusted {
            parts.append(TaoServerTrustText.spoken)
        }
        return parts.joined(separator: ", ")
    }

    // MARK: Inspector (§4.11)

    @ViewBuilder
    private func inspectorContent(for contact: TaoContact) -> some View {
        if let threadRoot = model.selectedThreadRootMessage(for: contact.id) {
            ThreadPanel(
                model: model,
                root: threadRoot,
                replies: model.threadMessages(for: threadRoot),
                contactName: contact.displayName,
                onClose: {
                    model.closeThread()
                },
                onOpenInWindow: {
                    openThreadInWindow(threadRoot)
                }
            )
            // M-THR-01 PRESERVE: a new root tears the panel down (draft, attachments, scroll).
            .id(threadRoot.id)
        } else if contact.isGroup {
            TaoGroupInfoView(host: model, groupID: contact.id) {
                showsContactInfo = false
            }
        } else {
            TaoContactInfo(model: model, contact: contact) {
                showsContactInfo = false
            }
        }
    }

    private func toggleContactInfo(for contact: TaoContact) {
        if model.selectedThreadRootMessage(for: contact.id) != nil {
            // The thread owns the inspector; asking for Contact Info swaps the mode (§4.11).
            model.closeThread()
            showsContactInfo = true
            return
        }
        showsContactInfo.toggle()
    }

    private func showContactInfo(for contact: TaoContact) {
        model.closeThread()
        showsContactInfo = true
    }

    private func openThreadInWindow(_ root: TaoChatMessage) {
        model.openDetachedThread(for: root)
        model.closeThread()
        DispatchQueue.main.async {
            openWindow(id: TaoWindowIdentifiers.thread)
        }
    }
}

/// The visible drop target of §5.1.6: a 2 pt dashed `accentText` inset and a glass capsule naming
/// where the files would land. Shown over the chat detail and over the thread pane, whichever is
/// under the pointer (fixes "no drop highlight", UX-30).
struct TaoDropTarget: View {
    let title: String

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    TaoUIColor.accentText,
                    style: StrokeStyle(lineWidth: 2, dash: [7, 5])
                )
                .padding(12)

            Text(title)
                .font(.callout.weight(.medium))
                .padding(.horizontal, TaoUIMetrics.space[6])
                .padding(.vertical, TaoUIMetrics.space[3])
                .taoGlass(Capsule(), interactive: false)
                .background(TaoUIColor.chatBackground, in: Capsule())
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .transition(.opacity)
    }
}

/// The Mac's explicit "no chat" state (design-spec §4.7.7, G-29), shown whenever `selectedContactID`
/// is nil or points at a contact that is gone. It replaces "Choose a chat" (M-HDR-02) and is the one
/// place in the window that offers every way to start talking to somebody.
struct TaoNoChatSelected: View {
    @Bindable var model: TaoClientModel
    @Environment(\.openSettings) private var openSettings
    @AppStorage("taos.settingsTab") private var settingsTab = TaoSettingsTab.general.rawValue

    var body: some View {
        if model.account == nil, let marker = model.wipeMarker {
            wiped(marker)
        } else if model.isSpaceDamaged {
            TaoDamagedSpaceContent { model.removeDamagedSpace() }
                .frame(maxWidth: 420)
                .padding(TaoUIMetrics.space[8])
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.account == nil {
            firstRun
        } else {
            noChatSelected
        }
    }

    /// §4.22.1: with no account the Mac shows the first run and makes no identity silently
    /// (M-APP-03 is retired) — an invitation or a transfer brings the account and its server. After
    /// Delete Account its notice stands above (§4.18.1).
    private var firstRun: some View {
        VStack(spacing: TaoUIMetrics.space[6]) {
            if let left = model.leftAccount {
                Text(left.notice)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            TaoEnsoMark(size: 96)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("TaoS")
                .font(.system(.largeTitle, design: .serif).weight(.semibold))
            Text("Quiet, private conversations with your family and bots.")
                .foregroundStyle(.secondary)
            Text(String(localized: "TaoS works on your own server. Join it with an invitation, or move your account here from another device.", comment: "welcome_body"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            VStack(spacing: TaoUIMetrics.space[4]) {
                Button(String(localized: "I Have an Invitation", comment: "welcome_invitation")) {
                    model.isInviteSheetPresented = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button(String(localized: "Transfer from Another Device", comment: "welcome_transfer")) {
                    settingsTab = TaoSettingsTab.account.rawValue
                    openSettings()
                }
                .controlSize(.large)
            }
            .padding(.top, TaoUIMetrics.space[4])
        }
        .padding(TaoUIMetrics.space[8])
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// §4.22.5: the erased screen fills the main window; Continue goes to the first run.
    private func wiped(_ marker: TaoWipe.Marker) -> some View {
        VStack(spacing: TaoUIMetrics.space[8]) {
            TaoWipedContent(marker: marker)
                .frame(maxWidth: 420)
            Button(TaoWipedContent.continueTitle) {
                model.continueAfterWipe()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(TaoUIMetrics.space[8])
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noChatSelected: some View {
        ContentUnavailableView {
            Label {
                // One of the three places the brand serif appears (spec §2.9).
                Text(String(localized: "No Chat Selected", comment: "Mac detail pane with no chat selected"))
                    .font(.system(.title2, design: .serif))
            } icon: {
                TaoEnsoMark(size: 64)
                    .foregroundStyle(.secondary)
            }
        } description: {
            Text(String(
                localized: "Choose a conversation, or start a new one.",
                comment: "Mac detail pane with no chat selected"
            ))
        } actions: {
            VStack(spacing: TaoUIMetrics.space[4]) {
                // docs/client.md "Registration by invitation": while the broker refuses this account,
                // the way back to the Invitation sheet a person closed.
                if model.inviteRefusal != nil {
                    Button(String(localized: "Enter Invitation…", comment: "No Chat Selected action while the server wants an invitation")) {
                        model.isInviteSheetPresented = true
                    }
                    .buttonStyle(.borderedProminent)
                }

                HStack(spacing: TaoUIMetrics.space[4]) {
                    // Nothing to choose from yet: with an empty roster the door is Add Contact.
                    if !model.listedContacts.isEmpty {
                        Button(String(localized: "New Chat", comment: "No Chat Selected action")) {
                            model.beginNewChat()
                        }
                    }

                    Button(String(localized: "Add Contact", comment: "No Chat Selected action")) {
                        model.beginAddingContact()
                    }
                }

                HStack(spacing: TaoUIMetrics.space[6]) {
                    Button(String(localized: "Share My Contact…", comment: "No Chat Selected action")) {
                        model.beginSharingContact()
                    }
                    .buttonStyle(.link)

                    Button(String(localized: "Edit Profile…", comment: "No Chat Selected action")) {
                        settingsTab = TaoSettingsTab.general.rawValue
                        openSettings()
                    }
                    .buttonStyle(.link)
                }
            }
        }
    }
}

/// The line between the chat and the inspector: drag it to share the width.
private struct TaoInspectorDivider: View {
    let width: CGFloat
    let resize: (CGFloat) -> Void
    @State private var startWidth: CGFloat?

    var body: some View {
        Divider()
            .ignoresSafeArea(.container, edges: .top)
            .frame(maxHeight: .infinity)
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    // Global: the divider itself moves with the drag.
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { drag in
                            let start = startWidth ?? width
                            startWidth = start
                            resize(start - drag.translation.width)
                        }
                        .onEnded { _ in startWidth = nil })
            }
            .accessibilityHidden(true)
    }
}

/// Top stack → timeline → composer (M-HDR-03 PRESERVE, with the bars now hosted in `taoTopBar`,
/// spec §4.7.3). `.id(contact.id)` still resets the list's scroll state per chat.
struct ChatConversationPane: View {
    @Bindable var model: TaoClientModel
    let contact: TaoContact
    let showAllPinnedMessages: () -> Void
    let isToastHostActive: Bool
    /// The chat viewport, for the banner's 30 % cap (spec §4.7.3).
    @State private var viewportHeight: CGFloat = 0

    var body: some View {
        conversation
            // §4.21: the toast sits at the top of the timeline — below the top stack, never over
            // the pinned bar, the banner or the composer.
            .taoToastHost(model: model, contactID: contact.id, isActive: isToastHostActive)
            // §2.6: the timeline scrolls **under** the top stack, the window toolbar and (since the
            // composer became a `.taoBottomBar`) the composer, so both edges get the soft
            // scroll-edge treatment. Without it a photo passing under the bars kept its full
            // contrast and showed straight through both the pinned bar and the window title (M3
            // carry-over, measured on `shots/M3/mac-01-main-light.png`).
            .taoSoftScrollEdge([.top, .bottom])
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                viewportHeight = height
            }
            // §4.10 "Placement": the composer is the bottom bar on **both** platforms (26
            // `safeAreaBar(edge: .bottom)`, 18 `safeAreaInset`), so the timeline scrolls under it.
            // It was a plain `VStack` row below a `Divider()` until M5 fix round 1, which left
            // `taoBottomBar` with only its iOS caller and the two platforms apart on a shared rule.
            .taoBottomBar {
                if contact.isGroup, let text = model.groupReadOnlyText(contact.id) {
                    TaoGroupReadOnlyFooter(text: text)
                        .background(TaoUIColor.chatBackground)
                } else if contact.isGroup, model.groupRecord(contact.id)?.isAdminPaused == true {
                    // docs/group-chats.md §4.1 rule 3: another admin's group waits for Accept Admin.
                    TaoGroupAdminBar(host: model, groupID: contact.id) { _ in showAllPinnedMessages() }
                        .background(TaoUIColor.chatBackground)
                } else if contact.isWe, !model.canWriteToWe {
                    TaoNotInWeFootnote()
                        .background(TaoUIColor.chatBackground)
                } else if !contact.isSharedChat, model.isBlocked(contact.accountID) {
                    // docs/client.md "Blocking and reporting": unblock before writing.
                    TaoBlockedComposerBar(host: model, accountID: contact.accountID, name: contact.displayName)
                } else if !contact.isSharedChat, model.isFrozenContact(contact.accountID) {
                    // docs/client.md "Frozen accounts": nothing to unblock — only the admin can.
                    TaoFrozenComposerBar()
                } else if model.isSendingPausedByKeyChange(contact.id) {
                    // docs/client.md "Key pinning and the safety code": no composer while the
                    // contact's offered key is held aside.
                    // `showAllPinnedMessages` opens Contact Info, where the safety code is.
                    TaoKeyChangedFootnote(model: model, contact: contact, onCompare: showAllPinnedMessages)
                        .background(TaoUIColor.chatBackground)
                } else {
                    TaoComposer(model: model, mode: .chat(contact: contact))
                        // G-05: one composer per chat. The `NSTextView` behind it is torn down and
                        // rebuilt on a chat change, so no caret, undo stack or coordinator crosses
                        // chats (R7).
                        .id(contact.id)
                        .background(TaoUIColor.chatBackground)
                }
            }
            .taoTopBar {
                VStack(spacing: 0) {
                    TaoChatTopStack(
                        model: model,
                        contact: contact,
                        viewportHeight: viewportHeight,
                        showAllPinnedMessages: showAllPinnedMessages
                    )
                    // docs/group-chats.md §6.3: a member's changed key, over the timeline.
                    if contact.isGroup {
                        TaoGroupKeyBanner(host: model, groupID: contact.id) { _ in showAllPinnedMessages() }
                    }
                    // docs/client.md "Key rotation": the contact reissued its keys along its chain.
                    if let note = model.keysReissuedNote(for: contact.id) {
                        TaoKeysReissuedBanner(text: note) { model.dismissKeysReissued(for: contact.id) }
                    }
                }
            }
    }

    /// The three states of §4.7.7 that share the timeline's place: history, a chat with no messages
    /// yet, and a chat whose history is still arriving.
    @ViewBuilder
    private var conversation: some View {
        let messages = model.messages(for: contact.id)
        if !messages.isEmpty {
            TaoTimeline(
                model: model,
                contact: contact,
                messages: messages
            )
            // M-MSG-01 PRESERVE: a chat change resets the timeline's scroll state.
            .id(contact.id)
        } else if model.syncPhase.isSyncing {
            // UX-03: "no messages yet" was a lie while the history was still on its way.
            TaoChatLoadingState()
        } else if contact.isGroup {
            TaoGroupEmptyState(contact: contact, events: model.groupEvents(contact.id))
        } else {
            TaoEmptyChatState(contact: contact)
                // §4.7.7: "The composer is focused on Mac" — there is nothing to read, so the
                // caret is the only sensible place to be (M3 → M5 carried requirement).
                .task(id: contact.id) {
                    model.focusComposer()
                }
        }
    }
}

/// Where the composer was, in We once the account is no longer in it (design-spec §4.17.1).
/// docs/client.md "Key pinning and the safety code": the composer's place while a contact's offered
/// key is held aside — sending is paused until the person compares the code or accepts the key.
struct TaoKeyChangedFootnote: View {
    @Bindable var model: TaoClientModel
    let contact: TaoContact
    let onCompare: () -> Void

    var body: some View {
        VStack(spacing: TaoUIMetrics.space[3]) {
            Label {
                // docs/client.md "Key pinning and the safety code", step 2: first keys without a
                // signed bundle say so instead of "changed".
                if model.isKeyUnsigned(contact.id) {
                    Text(TaoKeyPinText.unsignedFootnote(contact.displayName))
                } else {
                    Text("\(contact.displayName)'s security key has changed. Sending is paused until you compare the safety code or accept the new key.")
                }
            } icon: {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(TaoUIColor.warning)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            HStack(spacing: TaoUIMetrics.space[3]) {
                Button(String(localized: "Compare Safety Code", comment: "Key changed footnote: open Contact Info")) {
                    onCompare()
                }
                Button(model.isKeyUnsigned(contact.id)
                       ? TaoKeyPinText.acceptKey
                       : String(localized: "Accept New Key", comment: "Key changed footnote: replace the pinned key")) {
                    model.acceptPendingKeys(for: contact.id)
                }
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, TaoUIMetrics.space[5])
        .padding(.vertical, TaoUIMetrics.space[4])
        .accessibilityIdentifier("key-changed-footnote")
    }
}

struct TaoNotInWeFootnote: View {
    var body: some View {
        Text(String(localized: "You are not in We.", comment: "We: footnote instead of the composer once removed"))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, TaoUIMetrics.space[5])
    }
}

/// A group with no messages yet: its avatar and title, and the changes it has had.
struct TaoGroupEmptyState: View {
    let contact: TaoContact
    let events: [TaoGroupEvent]

    var body: some View {
        VStack(spacing: TaoUIMetrics.space[4]) {
            TaoGroupAvatar(groupID: contact.id, size: TaoUIMetrics.infoAvatar, accessibilityHidden: true)
            Text(contact.displayName)
                .font(.system(.title2, design: .serif))
            ForEach(events) { event in
                TaoGroupEventRow(text: event.text)
            }
        }
        .padding(TaoUIMetrics.space[7])
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A chat with no messages at all (spec §4.7.7): the invitation to start, and for bots the honest
/// note about who can read what is sent.
struct TaoEmptyChatState: View {
    let contact: TaoContact

    var body: some View {
        VStack(spacing: TaoUIMetrics.space[4]) {
            TaoContactAvatar(contact: contact, size: TaoUIMetrics.infoAvatar, accessibilityHidden: true)
            Text(contact.displayName)
                .font(.system(.title2, design: .serif))
            Text(invitation)
                .foregroundStyle(TaoUIColor.incomingSecondary)
            if contact.isBot {
                Text(String(
                    localized: "\(contact.displayName) is a bot. Whoever runs it can read what you send.",
                    comment: "Footnote under the empty state of a bot chat"
                ))
                .font(.footnote)
                .foregroundStyle(TaoUIColor.incomingSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TaoUIColor.chatBackground)
        .accessibilityElement(children: .combine)
    }

    private var invitation: String {
        contact.isBot
            ? String(localized: "Send a message to get started.", comment: "Empty state of a bot chat")
            : String(localized: "Say hello 👋", comment: "Empty state of a person's chat")
    }
}

/// History is still syncing and there is nothing to show yet (UX-03).
struct TaoChatLoadingState: View {
    var body: some View {
        VStack(spacing: TaoUIMetrics.space[4]) {
            ProgressView()
            Text(String(localized: "Loading messages…", comment: "Chat state while the history syncs"))
                .foregroundStyle(TaoUIColor.incomingSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TaoUIColor.chatBackground)
        .accessibilityElement(children: .combine)
    }
}

/// The at-most-two bars above the timeline (spec §4.7.3): the pinned bar, then the bot banner —
/// and, only while an incoming voice message auto-plays, the Stop bar above them (§4.12 "Stop").
/// Renders nothing at all when the chat has none of the three.
struct TaoChatTopStack: View {
    @Bindable var model: TaoClientModel
    let contact: TaoContact
    let viewportHeight: CGFloat
    let showAllPinnedMessages: () -> Void
    @EnvironmentObject private var pinActivity: TaoPinActivity

    private var bannerExpanded: Binding<Bool> {
        Binding(
            get: { model.scope.expandedBanners.contains(contact.id) },
            set: { model.scope.expandedBanners.set($0, for: contact.id) }
        )
    }

    private var pins: [TaoPinnedMessage] {
        model.pins(for: contact.id)
    }

    var body: some View {
        let banner = model.banner(for: contact.id)
        VStack(spacing: 0) {
            // Its own view, observing the player itself: the 10 Hz elapsed-time tick redraws this
            // capsule and nothing else in the stack (spec §7.1 rule 4). It carries its own padding
            // because it decides for itself whether it is there.
            TaoIncomingAudioBar(model: model, playback: model.playback)

            if !pins.isEmpty || pinActivity.isPending || banner != nil {
                VStack(spacing: TaoUIMetrics.space[1]) {
                    if !pins.isEmpty || pinActivity.isPending {
                        TaoPinnedBar(
                            model: model,
                            contact: contact,
                            showAllPinnedMessages: showAllPinnedMessages,
                            bannerAction: banner == nil ? nil : { bannerExpanded.wrappedValue.toggle() },
                            isBannerExpanded: bannerExpanded.wrappedValue
                        )
                    }

                    if let banner, pins.isEmpty && !pinActivity.isPending || bannerExpanded.wrappedValue {
                        TaoBotBanner(
                            model: model,
                            contact: contact,
                            banner: banner,
                            isExpanded: bannerExpanded,
                            maxExpandedHeight: viewportHeight * TaoUIMetrics.bannerMaxViewportFraction
                        )
                    }
                }
                .padding(.horizontal, TaoUIMetrics.space[5])
                .padding(.vertical, TaoUIMetrics.space[2])
            }
        }
    }
}

// MARK: - Incoming auto-play Stop bar (design-spec §4.12 "Stop", M-AUD-05)

/// The control incoming auto-play never had. A voice message plays the moment it arrives, in
/// whatever chat is open (M-AUD-05) — including the ones the launch poll brings in, so the app used
/// to open and read out yesterday's note with nothing on screen to stop it. While an arrival sounds,
/// this capsule sits above the timeline (or at the top of the empty detail) and names it: who sent
/// it, how far it is, and **Stop**. Esc does the same (§5.1.2). A note a bubble started is not
/// shown here: it has its own pause button.
///
/// Observes the player directly, like a voice row, so its 10 Hz tick redraws only this capsule.
struct TaoIncomingAudioBar: View {
    @Bindable var model: TaoClientModel
    @ObservedObject var playback: TaoAudioPlaybackController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var senderName: String? {
        guard let contactID = playback.currentContactID else { return nil }
        return model.contacts.first(where: { $0.id == contactID })?.displayName
    }

    private var elapsed: String? {
        guard playback.duration > 0 else { return nil }
        return "\(TaoUIDate.duration(playback.currentTime)) / \(TaoUIDate.duration(playback.duration))"
    }

    var body: some View {
        if playback.isAutoPlaying {
            HStack(spacing: TaoUIMetrics.space[3]) {
                Image(systemName: "waveform")
                    .font(.system(size: 13))
                    .foregroundStyle(TaoUIColor.accentText)
                    .symbolEffect(.variableColor.iterative, isActive: !reduceMotion)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 0) {
                    Text(String(localized: "Voice message", comment: "Label of the bar shown while an incoming voice message plays"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(TaoUIColor.accentText)
                    Text(title)
                        .font(.subheadline)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let elapsed {
                    Text(elapsed)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }

                Button {
                    model.stopIncomingAudio()
                } label: {
                    Label(
                        String(localized: "Stop", comment: "Button that stops an incoming voice message that is playing"),
                        systemImage: "stop.fill"
                    )
                    .labelStyle(.titleAndIcon)
                    .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Stop playing (Esc)", comment: "Tooltip of the Stop button of an incoming voice message"))
            }
            .padding(.horizontal, TaoUIMetrics.space[4])
            .frame(minHeight: TaoUIMetrics.pinnedBarHeight)
            .taoGlass(Capsule(), interactive: true)
            // The same opaque ground the pinned bar has (§2.6): the capsule floats over the timeline,
            // and glass alone let a bubble read straight through it.
            .background(TaoUIColor.chatBackground, in: Capsule())
            .padding(.horizontal, TaoUIMetrics.space[5])
            .padding(.vertical, TaoUIMetrics.space[2])
            .accessibilityElement(children: .contain)
            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
        }
    }

    private var title: String {
        if let senderName {
            return String(
                localized: "Playing a voice message from \(senderName)",
                comment: "Bar shown while an incoming voice message plays; the name is the sender's"
            )
        }
        return String(
            localized: "Playing an incoming voice message",
            comment: "Bar shown while an incoming voice message plays and the sender is unknown"
        )
    }
}

// MARK: - Pinned-message bar (design-spec §4.7.4, M-PIN-01)

/// The compact pinned row above the timeline: which pin is showing, its preview, the list of all pins, and
/// the jump. Pins are ordered newest `pinnedAt` first and the bar advances to the next older one on
/// each tap, wrapping around (Telegram cycling).
struct TaoPinnedBar: View {
    @Bindable var model: TaoClientModel
    let contact: TaoContact
    let showAllPinnedMessages: () -> Void
    var bannerAction: (() -> Void)?
    var isBannerExpanded = false
    @EnvironmentObject private var pinActivity: TaoPinActivity
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var index = 0

    /// The pin's photo slot, so the frame and the decode that feeds it are the same number (G-37).
    private static let thumbnailSize: CGFloat = 32

    private var pins: [TaoPinnedMessage] {
        model.pins(for: contact.id).sorted { $0.pinnedAt > $1.pinnedAt }
    }

    var body: some View {
        let pins = self.pins
        let current = pins.isEmpty ? nil : pins[min(index, pins.count - 1)]

        HStack(spacing: TaoUIMetrics.space[3]) {
            indicator(count: pins.count)

            Button {
                advance(pins)
            } label: {
                HStack(spacing: TaoUIMetrics.space[3]) {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(TaoUIColor.accentText)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 0) {
                        Text(label(pins.count))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(TaoUIColor.accentText)
                        Text(preview(current))
                            .font(.subheadline)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(current?.pinID ?? "placeholder")
                    .transition(reduceMotion ? .opacity : .push(from: .bottom))

                    if let image = current.flatMap({ thumbnail(for: $0) }) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: Self.thumbnailSize, height: Self.thumbnailSize)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .accessibilityHidden(true)
                            .accessibilityIgnoresInvertColors()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(current == nil)
            .accessibilityLabel(Text(accessibilityLabel(pins.count, current: current)))
            .accessibilityHint(Text(String(
                localized: "Jumps to the pinned message",
                comment: "Accessibility hint of the pinned-message bar"
            )))

            trailingControl(pins)
            if let bannerAction {
                Button(action: bannerAction) {
                    Image(systemName: "text.bubble")
                        .foregroundStyle(TaoUIColor.accentText)
                        .frame(width: TaoUIMetrics.minHitTarget, height: TaoUIMetrics.minHitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isBannerExpanded ? "Collapse banner" : "Expand banner")
                .accessibilityLabel(isBannerExpanded ? "Collapse banner" : "Expand banner")
            }
        }
        .padding(.horizontal, TaoUIMetrics.space[4])
        // A floor, not a clamp (iOS proved the difference at accessibility sizes in I2; macOS text is
        // fixed size, so this only guards the Increase-Contrast / large-title edge, but the twin
        // layouts should not drift). §4.7.3's "≤ 100 pt" top-stack budget is a default-size budget.
        .frame(minHeight: TaoUIMetrics.pinnedBarHeight)
        .background(TaoUIColor.chatBackground)
        .contextMenu {
            menu(pins, current: current)
        }
        .onChange(of: pins.map(\.pinID)) { _, signature in
            // A pin arriving or leaving settles the spinner and keeps the index in range.
            pinActivity.pinsChanged(signature: signature)
            if index >= signature.count {
                index = 0
            }
        }
        .onChange(of: contact.id) {
            index = 0
        }
    }

    // MARK: Pieces

    /// `min(N, 4)` segments; with more pins than segments the highlighted one shows the pin's
    /// proportional position (`TaoPinnedBarIndicator`, unit-tested).
    @ViewBuilder
    private func indicator(count: Int) -> some View {
        let segments = TaoPinnedBarIndicator.segments(count: count)
        if segments > 0 {
            let highlighted = TaoPinnedBarIndicator.highlighted(index: index, count: count)
            VStack(spacing: 1) {
                ForEach(0..<segments, id: \.self) { segment in
                    Capsule()
                        .fill(
                            segment == highlighted
                                ? TaoUIColor.accentFill
                                : TaoUIColor.accentFill.opacity(0.30)
                        )
                }
            }
            .frame(width: 3, height: 22)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func trailingControl(_ pins: [TaoPinnedMessage]) -> some View {
        if pinActivity.isPending {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(Text(String(
                    localized: "Updating pinned messages",
                    comment: "Accessibility label of the pinned bar's progress spinner"
                )))
        } else if pins.count > 1 {
            Menu {
                ForEach(pins) { pin in
                    Button {
                        jump(to: pin)
                    } label: {
                        Text(verbatim: "\(preview(pin)) · \(TaoUIDate.rowTimestamp(pin.pinnedAt))")
                    }
                }
            } label: {
                Image(systemName: "list.bullet")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Show all pinned messages")
            .accessibilityLabel(Text(String(
                localized: "Show All Pinned Messages",
                comment: "Pinned bar menu"
            )))
        }
    }

    @ViewBuilder
    private func menu(_ pins: [TaoPinnedMessage], current: TaoPinnedMessage?) -> some View {
        // §4.14.5. Unpin needs the message itself, which is only there once its history is loaded.
        if let current, let message = model.pinnedMessage(current, contactID: contact.id) {
            Button {
                pinActivity.begin(signature: pins.map(\.pinID))
                model.togglePin(messageID: message.id)
            } label: {
                Label(String(localized: "Unpin", comment: "Pinned bar menu item"), systemImage: "pin.slash")
            }
        }

        Button {
            showAllPinnedMessages()
        } label: {
            Label(
                String(localized: "Show All Pinned Messages", comment: "Pinned bar menu item"),
                systemImage: "list.bullet"
            )
        }
    }

    // MARK: Values

    private func label(_ count: Int) -> String {
        guard count > 1 else {
            return String(localized: "Pinned", comment: "Pinned bar label with a single pin")
        }
        return String(
            localized: "Pinned \(min(index, count - 1) + 1) of \(count)",
            comment: "Pinned bar label: which pin of how many is shown"
        )
    }

    private func preview(_ pin: TaoPinnedMessage?) -> String {
        guard let pin else { return "" }
        return model.pinPreview(pin, contactID: contact.id)
    }

    /// G-37: a 32 pt slot filled by `scaledToFill`, not the whole photo — the bar redraws with the
    /// chat header, and this decoded a full-resolution attachment on every one of those passes.
    private func thumbnail(for pin: TaoPinnedMessage) -> NSImage? {
        guard let attachment = model.pinnedMessage(pin, contactID: contact.id)?.image else { return nil }
        return TaoImageThumbnail.filling(attachment.data, points: Self.thumbnailSize)
    }

    private func accessibilityLabel(_ count: Int, current: TaoPinnedMessage?) -> String {
        guard current != nil else {
            return String(localized: "Pinned", comment: "Pinned bar label with a single pin")
        }
        return "\(label(count)), \(preview(current))"
    }

    // MARK: Actions

    private func advance(_ pins: [TaoPinnedMessage]) {
        guard !pins.isEmpty else { return }
        let shown = min(index, pins.count - 1)
        model.jumpToPin(pins[shown], contactID: contact.id)
        let next = (shown + 1) % pins.count
        if reduceMotion {
            index = next
        } else {
            withAnimation(.snappy(duration: 0.25)) {
                index = next
            }
        }
    }

    private func jump(to pin: TaoPinnedMessage) {
        model.jumpToPin(pin, contactID: contact.id)
        if let position = pins.firstIndex(where: { $0.pinID == pin.pinID }) {
            index = position
        }
    }
}

/// Records that a pin/unpin is in flight, so the pinned bar can show a spinner where its menu button
/// is until `pins(for:)` changes or five seconds pass (spec §4.7.4). Pin operations stay
/// non-optimistic (M-PIN-02 PRESERVE) — this is view state only, never a model flag.
@MainActor
final class TaoPinActivity: ObservableObject {
    @Published private(set) var isPending = false
    private var signature: [String] = []
    private var deadline: Task<Void, Never>?

    /// How long the spinner waits for the server before giving up on its own.
    static let timeout: TimeInterval = 5

    /// `signature` is `pins(for:)` as it was when the user asked for the change.
    func begin(signature: [String]) {
        self.signature = signature
        deadline?.cancel()
        if !isPending {
            isPending = true
        }
        deadline = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(TaoPinActivity.timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.settle()
        }
    }

    func pinsChanged(signature: [String]) {
        guard isPending, signature != self.signature else { return }
        settle()
    }

    func settle() {
        deadline?.cancel()
        deadline = nil
        guard isPending else { return }
        isPending = false
    }
}

// MARK: - Bot banner (design-spec §4.7.5, M-BOT-03)

/// The bot's banner card under the pinned bar. Content, never glass (spec §2.6): the banner is what
/// the bot says, not a control floating over the chat. It is not a bubble — no reactions, thread or
/// edit (M-BOT-03 PRESERVE) — and its buttons are never disabled.
struct TaoBotBanner: View {
    @Bindable var model: TaoClientModel
    let contact: TaoContact
    let banner: TaoChatBanner
    @Binding var isExpanded: Bool
    let maxExpandedHeight: CGFloat
    @State private var pendingButtonID: String?
    /// The banner text's own height, so the card is exactly as tall as it needs to be up to the
    /// 30 % cap — and scrolls only beyond it (spec §4.7.3).
    @State private var textHeight: CGFloat = 0

    private var parsed: TaoParsedMessage {
        TaoParsedMessage.parse(banner.text)
    }

    private var isCollapsed: Bool {
        !isExpanded
    }

    var body: some View {
        Group {
            if isCollapsed {
                collapsed
            } else {
                expanded
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Two grounds, the tint nearest the content and the opaque chat paper behind it
        // (`.background(A).background(B)` layers B *behind* A). `taoTopBar` floats the top stack over
        // the timeline on macOS 26, and `bannerBackground` is 7 % accent — alone it let the messages
        // read straight through the card (measured on `shots/M3/mac-05-weather-light.png`: the strip
        // beside the banner text carried 57 distinct colours where a solid card has 1). iOS hit the
        // same thing in I2; mirrored at S1.
        .background(isCollapsed ? TaoUIColor.chatBackground : TaoUIColor.bannerBackground)
        .background(TaoUIColor.chatBackground)
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isCollapsed ? Color.clear : TaoUIColor.bannerStroke, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onChange(of: banner) {
            // The re-fetch after a hidden button reply landed: the spinner has done its job.
            pendingButtonID = nil
        }
        .task(id: pendingButtonID) {
            guard pendingButtonID != nil else { return }
            try? await Task.sleep(nanoseconds: UInt64(TaoPinActivity.timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            pendingButtonID = nil
        }
    }

    /// One 36 pt line: the banner's first line and the chevron that brings it back (spec §4.7.5).
    private var collapsed: some View {
        Button {
            setCollapsed(false)
        } label: {
            HStack(spacing: TaoUIMetrics.space[4]) {
                firstLineText
                    .font(.callout)
                    .lineLimit(1)
                    .foregroundStyle(TaoUIColor.incomingText)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(TaoUIColor.accentText)
            }
            .padding(.horizontal, TaoUIMetrics.space[4])
            .frame(minHeight: TaoUIMetrics.bannerCollapsedHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Expand banner")
        .accessibilityValue(firstLine)
    }

    private var expanded: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
            HStack(alignment: .top, spacing: TaoUIMetrics.space[4]) {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
                        if !parsed.text.isEmpty {
                            MessageText(text: parsed.text)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        textHeight = height
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                // Spec §4.7.3: as tall as the text, but never more than 30 % of the chat — beyond
                // that the card keeps its height and the text scrolls inside it.
                .frame(height: min(max(textHeight, 1), max(44, maxExpandedHeight)))

                collapseButton(isCollapsed: false)
            }

            if !parsed.buttons.isEmpty {
                BannerButtons(
                    buttons: parsed.buttons,
                    pendingButtonID: pendingButtonID,
                    onTap: tap(_:)
                )
            }
        }
        .padding(TaoUIMetrics.space[4])
    }

    private func collapseButton(isCollapsed collapsed: Bool) -> some View {
        Button {
            setCollapsed(!collapsed)
        } label: {
            Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                .font(.caption.weight(.semibold))
                .foregroundStyle(TaoUIColor.accentText)
                .frame(width: TaoUIMetrics.minHitTarget, height: TaoUIMetrics.minHitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(collapsed ? "Expand banner" : "Collapse banner")
        .accessibilityLabel(Text(collapsed
            ? String(localized: "Expand banner", comment: "Bot banner control")
            : String(localized: "Collapse banner", comment: "Bot banner control")))
    }

    private var firstLine: String {
        let text = parsed.text.isEmpty ? banner.text : parsed.text
        return text.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
    }

    /// The collapsed line is one line of the same markdown the card renders, so `**Berlin** 21°C` does
    /// not fall back to its asterisks. Inline syntax only — a heading marker is left as written, exactly
    /// as the pinned bar's preview leaves it.
    private var firstLineText: Text {
        let line = firstLine
        guard let attributed = try? AttributedString(
            markdown: line,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return Text(line)
        }
        return Text(attributed)
    }

    /// The tapped button waits for the banner to be re-fetched; further taps are ignored while it
    /// does, but nothing is ever disabled (M-BOT-03 PRESERVE, UX-60).
    private func tap(_ button: TaoMessageButton) {
        guard pendingButtonID == nil else { return }
        pendingButtonID = button.id
        model.sendBannerButtonReply(button, contactID: contact.id)
    }

    // MARK: Collapse persistence

    private func setCollapsed(_ collapsed: Bool) {
        isExpanded = !collapsed
    }
}
