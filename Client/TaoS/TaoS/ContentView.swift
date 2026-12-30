//
//  ContentView.swift
//  TaoS
//
//  Created by Grigoriy Bakunov on 04.06.2026.
//
//  The main window (design-spec §3.5): `NavigationSplitView` with the chat list and the chat, the
//  root sheets (which therefore work with no chat selected, M-APP-02 PRESERVE), the window-scoped
//  key monitor, the toast host and the chat context the menu bar reads.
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

/// Budget the sidebar against the two detail panes, including the split divider (1 pt) and
/// macOS 26's sidebar glass inset (8 pt). A restored/dragged wide sidebar must also fit at 900 pt.
enum TaoMacColumnLayout {
    static let minimumPaneWidth: CGFloat = 300

    static func sidebarMaximum(windowWidth: CGFloat, hasInspector: Bool) -> CGFloat {
        guard hasInspector else { return 380 }
        return max(240, min(380, windowWidth - 2 * minimumPaneWidth - 9))
    }

    static let inspectorIdealWidth: CGFloat = 360

    /// The inspector beside the chat: 300–520 pt, and the chat keeps 300 pt. Where a wide sidebar
    /// leaves less than two such panes, they share what there is: nothing may leave the window.
    static func inspectorWidth(wanted: CGFloat, detailWidth: CGFloat) -> CGFloat {
        let width = min(max(wanted, minimumPaneWidth), 520)
        return max(0, min(width, max(detailWidth - minimumPaneWidth, detailWidth / 2)))
    }
}

enum TaoWindowIdentifiers {
    static let main = "main"
    static let thread = "tao-thread-window"
    static let miniApp = "tao-mini-app-window"
}

struct ContentView: View {
    @Bindable var model: TaoClientModel
    /// §3.8: this window registers itself with the delegate, which needs to know whether a main
    /// window is visible and key when a notification arrives.
    let appDelegate: TaoAppDelegate
    @Environment(\.openWindow) private var openWindow

    /// The contact the **menu bar's** Remove Contact… is asking about; the sidebar's row menu keeps
    /// its own (M-CONT-05 PRESERVE: pending contact in view state, `isPresented` derived).
    @State private var contactPendingRemoval: TaoContact?
    /// Whether this window's inspector shows Contact Info (§4.11: per-window view state; an open
    /// thread wins over it). Every door — the header, the Chat menu, the row and directory menus —
    /// writes this one flag.
    @State private var showsContactInfo = false
    @State private var windowWidth: CGFloat = 1100

    private var hasInspector: Bool {
        showsContactInfo || model.selectedThreadRootMessageID != nil
    }

    /// The received-secret alert's title: who the answer is from.
    private var secretAlertTitle: String {
        guard let secret = model.incomingSecret else {
            return String(localized: "Secret", comment: "Placeholder of the secret input sheet's field")
        }
        return String(localized: "Secret from \(secret.senderName)", comment: "secret_alert_title: the alert of a received secret answer")
    }

    // The window in three steps, each a type of its own: as one expression a slower Mac's compiler
    // gives up on it.
    @ViewBuilder private var windowContent: some View {
        // docs/client.md "Frozen accounts": the frozen notice fills the main window, with no way
        // past it but the unfreeze — no chat list and no toolbar behind it.
        if let notice = model.frozenNotice, model.account != nil {
            TaoMacFrozenNotice(model: model, notice: notice)
        } else if let notice = model.keysLeftOutNotice, notice.isShown, model.account != nil {
            // docs/client.md "Key rotation" (client-ui.md §4.22.8): left out of a rotation, or an
            // order the server gave unsigned (§4.22.13), the window asks before anything else.
            TaoMacKeysLeftOutNotice(model: model, notice: notice)
        } else if let notice = model.deviceKeyBoundNotice, model.account != nil {
            // docs/client.md "Device request keys": another installation bound this Mac's id.
            TaoDeviceKeyBoundContent(notice: notice, move: { Task { await model.moveToNewDeviceID() } })
                .frame(maxWidth: 440)
                .padding(TaoUIMetrics.space[8])
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(TaoUIColor.chatBackground)
        } else {
            splitView
        }
    }

    private var windowWithSheets: some View {
        Group { windowContent }
        .frame(minWidth: 860, minHeight: 560)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
        .sheet(isPresented: $model.isAddingContact) {
            AddContactView(model: model)
        }
        .sheet(isPresented: $model.isSharingContact) {
            ShareContactView(model: model)
        }
        // Its own subview: stacking presenters on one view is what breaks all but the last
        // (M-SET-01 note), and this window now has three.
        .background(
            Color.clear
                .frame(width: 0, height: 0)
                .sheet(isPresented: $model.isPresentingNewChat) {
                    TaoContactsDirectory(model: model, onFinish: finishNewChat)
                        // The topmost surface hosts the feedback (§3.7, §4.21): removing a contact
                        // from the directory has to show its toast here, not behind the sheet.
                        .taoToastHost(model: model)
                }
        )
        // Its own subview, for the same reason as the two sheets above (§3.7). The request lives on
        // the model, so "Forward…" from a thread — inline or in its own window — opens it here.
        .background(
            Color.clear
                .frame(width: 0, height: 0)
                .sheet(item: $model.forwardRequest) { request in
                    TaoForwardPicker(model: model, request: request) { contactID in
                        guard let contactID else {
                            model.cancelForward()
                            return
                        }
                        if let contact = request.sharedContact {
                            model.shareContactCard(contact, to: contactID)
                        } else if let message = request.message {
                            model.forwardMessage(message, to: contactID)
                        }
                    }
                }
        )
        // The "Enter secret" sheet, on the window root for the same reason as the forward picker.
        .background(
            Color.clear
                .frame(width: 0, height: 0)
                .sheet(item: $model.secretAnswerRequest) { request in
                    TaoSecretInputSheet(model: model, request: request)
                }
        )
        // The Invitation sheet (§4.2; docs/client.md "Registration by invitation"), its own subview
        // for the same reason.
        .background(
            Color.clear
                .frame(width: 0, height: 0)
                .sheet(isPresented: $model.isInviteSheetPresented) {
                    TaoInviteSheet(model: model)
                }
        )
        // The report sheet (client-ui.md §4.22.3), its own subview for the same reason.
        .background(TaoReportSheetHost(model: model))
        // Groups (docs/group-chats.md §6.4): New Group, the admin's Group Info outside a chat, and
        // the Leave Group… confirmation.
        .modifier(TaoGroupPresentations(model: model))
    }

    var body: some View {
        windowWithSheets
        .background(TaoKeyboardShortcutBridge(model: model))
        // §3.8: the weak registry of main windows. The delegate asks it whether one is visible (open
        // one if not) and whether one is key (suppress this chat's banner, N-02).
        .background(
            TaoHostWindowReader { window in
                appDelegate.registerMainWindow(window)
            }
            .frame(width: 0, height: 0)
        )
        // A window becoming or resigning key changes the N-02 answer without the app's own
        // activation changing (two main windows, or Settings taking focus).
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            appDelegate.updateMainWindowKeyState()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            appDelegate.updateMainWindowKeyState()
        }
        .focusedSceneValue(\.taoChatContext, chatContext)
        // §3.8: a notification tapped with every window closed opens one through this action.
        .taoMainWindowOpener(appDelegate: appDelegate)
        // G-05 persistence: the chat that is being left writes its draft now, so a crash or a quit
        // cannot lose more than the last two seconds of typing (spec §7.2 G-05 "Persistence").
        .onChange(of: model.selectedContactID) { previous, _ in
            guard let previous else { return }
            model.flushDraft(for: previous)
        }
        // Resigning active flushes too — that half now belongs to the app delegate's
        // `applicationDidResignActive()` (G-09), so it runs once per app rather than once per window.
        .confirmationDialog(
            TaoChatsSidebar.removalTitle(contactPendingRemoval),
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
        // §4.14.8: one dialog for the menu item and ⌫, on the window root like the forward picker.
        .modifier(TaoDeleteMessageConfirmation(model: model))
        // A secret answer surfaces once, here, and is gone when the alert closes — it is never a
        // message, and a history replay never sets `incomingSecret`.
        .alert(
            secretAlertTitle,
            isPresented: Binding(
                get: { model.incomingSecret != nil },
                set: { if !$0 { model.incomingSecret = nil } }
            ),
            presenting: model.incomingSecret
        ) { secret in
            Button(String(localized: "Copy", comment: "Secret alert button")) {
                // This Mac only, cleared after 60 seconds.
                TaoSecretPasteboard.copy(secret.text)
                model.incomingSecret = nil
            }
            Button(String(localized: "Close", comment: "Secret alert button"), role: .cancel) {
                model.incomingSecret = nil
            }
        } message: { secret in
            Text(secret.text)
        }
        // docs/protocol.md "Account Transfer QR": an opened transfer link asks first whenever it would
        // change the account, its keys or its server on this Mac, or set one up on a Mac with none.
        .taoAccountReplacementAlert(model: model, origin: .link)
        // docs/protocol.md "Account transfer v2": an opened `taos://link-device` link shows its code here.
        .background { Color.clear.frame(width: 0, height: 0).taoTransferV2JoinSheet(model.transferV2, place: .main) }
        // docs/client.md "We's signed member list": the admin says yes before this Mac signs people
        // into We; docs/protocol.md "Handing over to a new admin": an earlier server admin says yes
        // before this Mac hands its groups and We over. On background views of their own, so they do
        // not stack on the alerts above. With them: a contact link says who it would add
        // before anybody is added: a safety code that came by link or picture opens Contact
        // Info at the code.
        .background { TaoAdminQuestions(model: model, showContactInfo: showContactInfo(for:)) }
        .taoDemoRoutes(model: model, showsContactInfo: $showsContactInfo)
    }

    /// The chat list and the chat (design-spec §3.5).
    private var splitView: some View {
            NavigationSplitView {
                TaoChatsSidebar(model: model, showContactInfo: showContactInfo(for:))
                    .navigationSplitViewColumnWidth(
                        min: 240, ideal: 290,
                        max: TaoMacColumnLayout.sidebarMaximum(windowWidth: windowWidth, hasInspector: hasInspector)
                    )
            } detail: {
                // The toast host lives inside `ChatView`, at the top of the timeline: §4.21 puts it below
                // the top stack, and only the chat itself knows where that ends.
                Group {
                    if model.selectedContactID == TaoSystemFeed.chatID {
                        // docs/client.md "System messages": the Server feed, read-only.
                        TaoSystemFeedView(
                            feed: model.systemFeed, title: model.systemFeedTitle, chatName: model.mutedChatName,
                            openChat: { model.openChat(accountID: $0, messageTransportID: nil) }
                        ) {
                            if model.isAppActive { model.markSystemFeedRead() }
                        }
                        .onChange(of: model.isAppActive) { _, active in
                            if active { model.markSystemFeedRead() }
                        }
                    } else {
                        ChatView(
                            model: model,
                            showsContactInfo: $showsContactInfo
                        )
                    }
                }
                .navigationSplitViewColumnWidth(min: hasInspector ? 601 : 420, ideal: 700)
            }
            .navigationSplitViewStyle(.balanced)
    }

    private var isSheetOpen: Bool {
        model.isAddingContact || model.isSharingContact || model.isPresentingNewChat || model.isInviteSheetPresented
    }

    /// What the menu bar knows about this window (§5.1.1).
    private var chatContext: TaoChatContext {
        let contact = model.activeChatContact
        return TaoChatContext(
            model: model,
            contactID: contact?.id,
            contactName: contact?.displayName,
            isPinned: contact.map { model.isChatPinned($0.id) } ?? false,
            isUnread: contact.map { model.unreadCount(for: $0.id) > 0 } ?? false,
            // G-07: Chat › Jump to First Unread is only enabled while this chat shows a band.
            hasUnreadBand: contact.map { model.unreadSeparatorMessageID(for: $0.id) != nil } ?? false,
            isThreadOpen: model.selectedThreadRootMessageID != nil,
            isSheetOpen: isSheetOpen,
            requestRemoveContact: { contactPendingRemoval = model.activeChatContact },
            toggleContactInfo: toggleContactInfo,
            openThreadInWindow: openThreadInWindow
        )
    }

    /// Contact Info for a chat the user picked somewhere else (a row menu, the directory): select the
    /// chat first, so the inspector always sits next to the chat it describes (§4.15).
    private func showContactInfo(for contactID: String) {
        if model.selectedContactID != contactID {
            model.selectedContactID = contactID
            model.commitRosterSelection(contactID: contactID)
        }
        model.closeThread()
        showsContactInfo = true
    }

    /// Chat › Contact Info (§5.1.1): the same toggle the header's ⓘ performs.
    private func toggleContactInfo() {
        guard let contact = model.activeChatContact else { return }
        if model.selectedThreadRootMessage(for: contact.id) != nil {
            model.closeThread()
            showsContactInfo = true
            return
        }
        showsContactInfo.toggle()
    }

    /// Chat › Open Thread in New Window (§5.1.1): the same route the thread header's ⧉ takes, so the
    /// inline panel closes and the window opens on the next runloop turn (M-WIN-01 PRESERVE).
    private func openThreadInWindow() {
        guard let contact = model.activeChatContact,
              let root = model.selectedThreadRootMessage(for: contact.id) else {
            return
        }
        model.openDetachedThread(for: root)
        model.closeThread()
        DispatchQueue.main.async {
            openWindow(id: TaoWindowIdentifiers.thread)
        }
    }

    /// The directory sheet closes first, and whatever it asked for opens on the next runloop turn —
    /// two sheets are never up at the same time.
    private func finishNewChat(_ action: TaoContactsDirectory.Action) {
        model.isPresentingNewChat = false
        DispatchQueue.main.async {
            switch action {
            case .cancel:
                break
            case .openChat(let contactID):
                model.selectedContactID = contactID
                model.commitRosterSelection(contactID: contactID)
            case .openContactInfo(let contactID):
                showContactInfo(for: contactID)
            case .addContact:
                model.beginAddingContact()
            case .shareMyContact:
                model.beginSharingContact()
            case .newGroup:
                model.isPresentingNewGroup = true
            }
        }
    }
}

/// The report sheet's presenter (client-ui.md §4.22.3): a zero-size view of its own, like the other
/// sheets of the main window.
private struct TaoReportSheetHost: View {
    @Bindable var model: TaoClientModel

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .sheet(item: $model.reportTarget) { target in
                TaoReportSheet(host: model, target: target)
            }
    }
}

/// docs/client.md "Frozen accounts" (client-ui.md §4.22.7): the frozen notice fills the main window.
private struct TaoMacFrozenNotice: View {
    let model: TaoClientModel
    let notice: TaoFrozenNotice

    var body: some View {
        TaoFrozenContent(notice: notice) {
            Task { await model.checkFreeze(userInitiated: true) }
        }
        .frame(maxWidth: 440)
        .padding(TaoUIMetrics.space[8])
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TaoUIColor.chatBackground)
    }
}

/// docs/client.md "Key rotation" (client-ui.md §4.22.8): a Mac left out of a rotation asks.
private struct TaoMacKeysLeftOutNotice: View {
    let model: TaoClientModel
    let notice: TaoKeysLeftOutNotice

    var body: some View {
        TaoKeysLeftOutContent(notice: notice, erase: { model.eraseAfterKeysLeftOut() },
                              notMe: { model.showKeysLeftOutNotMe() },
                              confirmOrder: { Task { await model.confirmUnconfirmedOrder() } },
                              keep: { model.keepUnconfirmedOrder() })
            .taoOwnerCheckWarning(model.ownerCheck, for: [.eraseThisDevice, .deleteAccount])
            .frame(maxWidth: 440)
            .padding(TaoUIMetrics.space[8])
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(TaoUIColor.chatBackground)
    }
}

/// The group sheets and the leave confirmation on the window root, each its own subview (§3.7).
struct TaoGroupPresentations: ViewModifier {
    @Bindable var model: TaoClientModel

    func body(content: Content) -> some View {
        content
            .background(
                Color.clear
                    .frame(width: 0, height: 0)
                    .sheet(isPresented: $model.isPresentingNewGroup) {
                        TaoGroupMemberPicker(host: model, mode: .create)
                            .taoToastHost(model: model)
                    }
            )
            .background(
                Color.clear
                    .frame(width: 0, height: 0)
                    .sheet(item: Binding(
                        get: { model.groupInfoID.map(TaoGroupSheetID.init) },
                        set: { model.groupInfoID = $0?.id }
                    )) { item in
                        TaoGroupInfoView(host: model, groupID: item.id) { model.groupInfoID = nil }
                            .frame(width: 420, height: 600)
                            .taoToastHost(model: model)
                    }
            )
            .background(
                Color.clear
                    .frame(width: 0, height: 0)
                    .confirmationDialog(
                        TaoGroupText.leaveTitle(model.leaveGroupRequestID.flatMap { model.groupRecord($0)?.title } ?? ""),
                        isPresented: Binding(
                            get: { model.leaveGroupRequestID != nil },
                            set: { if !$0 { model.leaveGroupRequestID = nil } }
                        ),
                        titleVisibility: .visible
                    ) {
                        Button(TaoGroupText.leave, role: .destructive) {
                            guard let groupID = model.leaveGroupRequestID else { return }
                            Task { await model.leaveGroup(groupID) }
                        }
                        Button(String(localized: "Cancel", comment: "Cancel button"), role: .cancel) {
                            model.leaveGroupRequestID = nil
                        }
                    } message: {
                        Text(TaoGroupText.leaveMessage)
                    }
            )
    }
}


/// The server admin's questions, each on a background view of its own: signing people into We, and
/// handing groups and We over to the new admin.
private struct TaoAdminQuestions: View {
    let model: TaoClientModel
    let showContactInfo: (String) -> Void

    var body: some View {
        TaoWeSigningQuestion(model: model)
            .background { TaoHandOverQuestion(model: model) }
            .background { TaoOrderSigningQuestion(model: model) }
            .background { TaoLinkQuestionsHost(model: model, showContactInfo: showContactInfo) }
    }
}

/// docs/client.md "Signed orders" (client-ui.md §4.22.14): the server admin signs an order it made,
/// one alert per order; it waits while We's signing question or the hand-over is up.
private struct TaoOrderSigningQuestion: View {
    let model: TaoClientModel

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .alert(
                model.pendingOrderSigning?.title ?? "",
                isPresented: Binding(
                    get: { model.pendingOrderSigning != nil && model.pendingWeSigning == nil && model.pendingHandOver == nil },
                    set: { if !$0, model.pendingOrderSigning != nil { model.declineOrderSigning() } }
                ),
                presenting: model.pendingOrderSigning
            ) { request in
                Button(TaoOrderSigningRequest.sign) { model.confirmOrderSigning(request) }
                Button(TaoOrderSigningRequest.notNow, role: .cancel) { model.declineOrderSigning() }
            } message: { request in
                Text(verbatim: request.message)
            }
            .taoOwnerCheckWarning(model.ownerCheck, for: [.signOrder])
    }
}

/// docs/client.md "Contact Requests", "Links ask first": Add or Cancel before a contact link
/// adds anybody. And "Key pinning and the safety code": a safety code by link or picture
/// opens Contact Info at the code, marking nothing.
private struct TaoLinkQuestionsHost: View {
    let model: TaoClientModel
    let showContactInfo: (String) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .alert(
                TaoContactBundleQuestion.title,
                isPresented: Binding(
                    get: { model.pendingContactBundle != nil },
                    set: { if !$0, model.pendingContactBundle != nil { model.cancelContactBundle() } }
                ),
                presenting: model.pendingContactBundle
            ) { question in
                Button(TaoContactBundleQuestion.add) { model.confirmContactBundle(question) }
                Button(TaoContactBundleQuestion.cancel, role: .cancel) { model.cancelContactBundle() }
            } message: { question in
                Text(verbatim: question.message)
            }
            .onChange(of: model.safetyCodeRequest) { _, contactID in
                guard let contactID else { return }
                model.safetyCodeRequest = nil
                showContactInfo(contactID)
            }
    }
}

/// docs/client.md "We's signed member list": the admin's question before this Mac signs people into
/// We.
private struct TaoWeSigningQuestion: View {
    let model: TaoClientModel

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .alert(
                TaoWeSigned.questionTitle,
                isPresented: Binding(
                    get: { model.pendingWeSigning != nil },
                    set: { if !$0, model.pendingWeSigning != nil { model.declineWeSigning() } }
                ),
                presenting: model.pendingWeSigning
            ) { _ in
                Button(TaoWeSigned.sign) { model.confirmWeSigning() }
                Button(TaoWeSigned.notNow, role: .cancel) { model.declineWeSigning() }
            } message: { request in
                Text(TaoWeSigned.questionMessage(
                    added: TaoWeSigned.names(request.added),
                    removed: request.removed.map(model.groupMemberName).joined(separator: ", ")
                ))
            }
    }
}

/// docs/protocol.md "Handing over to a new admin": the previous admin's question, on a background
/// view of its own so it does not stack on the other alerts; it waits while We's signing question
/// is up.
private struct TaoHandOverQuestion: View {
    let model: TaoClientModel

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .alert(
                TaoHandOver.title,
                isPresented: Binding(
                    get: { model.pendingHandOver != nil && model.pendingWeSigning == nil },
                    set: { if !$0, model.pendingHandOver != nil { model.declineHandOver() } }
                ),
                presenting: model.pendingHandOver
            ) { _ in
                Button(TaoHandOver.handOver) { model.confirmHandOver() }
                Button(TaoWeSigned.notNow, role: .cancel) { model.declineHandOver() }
            } message: { request in
                Text(TaoHandOver.message(request))
            }
    }
}
