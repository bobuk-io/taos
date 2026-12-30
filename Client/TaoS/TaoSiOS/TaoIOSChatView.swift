//
//  TaoIOSChatView.swift
//  TaoSiOS
//
//  The chat screen (design-spec §4.7): the principal header with the status line and **Talk**, the
//  top stack (pinned bar, bot banner), the missing-contact state, and the one `.inspector` that
//  hosts either the thread or — on iPad — Contact Info (§4.11, §4.15).
//
//  Split out of TaoIOSContentView.swift in step 0a-3; step I2 replaced the old metadata bar and the
//  unlabelled walkie toolbar button with this chrome. The timeline and the bubbles were restyled in
//  I3, the media in I4; step I5 put the composer on the per-chat state of G-05, gave the screen the
//  iPad drop target of §5.2.3 and made the pickers stage into **this** chat.
//

import AVFoundation
import Combine
import CoreImage.CIFilterBuiltins
import Foundation
import PhotosUI
import Speech
import SwiftUI
import Textual
import UIKit
import UniformTypeIdentifiers
import UserNotifications

struct TaoIOSChatView: View {
    @Bindable var model: TaoIOSModel
    let contactID: String
    /// Decided once per window by the root (spec §3.1): it tells the header whether Contact Info is
    /// a pushed page or the inspector column, never the size class.
    let idiom: UIUserInterfaceIdiom
    /// §3.7: this surface hosts the feedback only while no sheet of its window is up.
    var isTopmost = true

    @State private var isWalkieTalkiePresented = false
    @State private var isCapturingAttachmentPhoto = false
    @State private var isChoosingAttachmentPhoto = false
    @State private var isChoosingAttachmentFile = false
    /// The Share Location sheet (docs/protocol.md "Locations"): a fix, the point on a map, Send.
    @State private var isSharingLocation = false
    /// Several at once: each goes into the tray (docs/protocol.md "Several attachments").
    @State private var selectedAttachmentPhotoItems: [PhotosPickerItem] = []
    /// §5.2.3: whether a drag is currently over the chat detail (iPad).
    @State private var isDropTargeted = false
    /// The chat viewport, for the banner's 30 % cap (spec §4.7.3).
    @State private var viewportHeight: CGFloat = 0
    /// Whether the **software** keyboard is up: the bot banner collapses under it (§4.7.3). View
    /// state, so it restores itself when the keyboard hides.
    @State private var isSoftwareKeyboardVisible = false
    /// Whether a pin/unpin is waiting for the server (§4.7.4). View state, shared by the top stack
    /// and — from I3 — the bubble menu that starts one.
    @StateObject private var pinActivity = TaoIOSPinActivity()

    private var contact: TaoIOSContact? {
        model.contact(withID: contactID)
    }

    /// The height above which a keyboard frame is a real software keyboard and not the hardware
    /// keyboard's shortcut bar (spec §4.7.3).
    private static let softwareKeyboardMinimumHeight: CGFloat = 100

    var body: some View {
        chatContent
            // Hidden behind the principal item; it is what the pushed Contact Info page uses as its
            // back-button title (spec §4.7.2).
            .navigationTitle(contact?.displayName ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { chatToolbar }
            .task(id: contactID) {
                model.enterChat(contactID: contactID)
                await model.pollInbox(reportNoMessages: false)
                if let contact {
                    await model.syncChatMetadata(for: contact)
                }
            }
            .onAppear {
                model.enterChat(contactID: contactID)
            }
            .onDisappear {
                model.leaveChat(contactID: contactID)
            }
            // §4.11: one container, thread over info — the inspector column on iPad, the same
            // content as a large sheet on iPhone.
            .taoIOSChatInspector(isPad: idiom == .pad, isPresented: inspectorBinding) {
                inspectorContent
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { note in
                let height = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect)?.height ?? 0
                setSoftwareKeyboardVisible(height > Self.softwareKeyboardMinimumHeight)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                setSoftwareKeyboardVisible(false)
            }
            .photosPicker(
                isPresented: $isChoosingAttachmentPhoto,
                selection: $selectedAttachmentPhotoItems,
                // As many as the tray still takes.
                maxSelectionCount: max(1, model.trayRoom(for: contactID)),
                selectionBehavior: .ordered,
                // Photos and videos: a video is converted before it is staged (docs/protocol.md).
                matching: .any(of: [.images, .videos])
            )
            .fileImporter(
                isPresented: $isChoosingAttachmentFile,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                handleAttachmentFileImport(result)
            }
            .onChange(of: selectedAttachmentPhotoItems) {
                handleSelectedAttachmentPhotoChange()
            }
            .fullScreenCover(isPresented: $isCapturingAttachmentPhoto) {
                TaoIOSCameraCaptureView { image in
                    model.attachCameraPhoto(image, to: contactID)
                    model.requestComposerFocus(for: contactID)
                } captureVideo: { url in
                    model.attachCameraVideo(url, to: contactID)
                    model.requestComposerFocus(for: contactID)
                }
                .ignoresSafeArea()
            }
            .fullScreenCover(isPresented: $isWalkieTalkiePresented) {
                TaoIOSWalkieTalkieView(model: model, contactID: contactID)
            }
            .sheet(isPresented: $isSharingLocation) {
                TaoIOSShareLocationSheet(model: model, contactID: contactID)
            }
            // §4.19 "Entry points": the chat/contact **row menus** are the third door. A row is not
            // this screen, and the walkie cover belongs to this screen, so the menu routes here and
            // leaves a request on the model; this picks it up — on appear when the route pushed the
            // chat, and on change when the chat was already open.
            .onAppear { presentWalkieTalkieIfRequested() }
            .onChange(of: model.pendingWalkieTalkieContactID) { presentWalkieTalkieIfRequested() }
    }

    private func presentWalkieTalkieIfRequested() {
        guard contact != nil, model.consumeWalkieTalkieRequest(for: contactID) else { return }
        isWalkieTalkiePresented = true
    }

    // MARK: Content

    @ViewBuilder
    private var chatContent: some View {
        if let contact {
            activeChat(for: contact)
        } else {
            missingContact
        }
    }

    private func activeChat(for contact: TaoIOSContact) -> some View {
        TaoIOSTimeline(
            model: model,
            contact: contact,
            messages: model.messages(for: contact.id)
        )
        // I-MSG-02 PRESERVE: a chat change resets the timeline's window and scroll state.
        .id(contact.id)
        // §4.21: the toast sits at the top of the timeline — below the top stack, never over the
        // pinned bar, the banner or the composer.
        .taoIOSToastHost(
            model: model,
            isTopmost: isTopmost,
            contactID: contact.id,
            // On iPad the sidebar is visible next to this column and hosts the unscoped
            // feedback; showing it here as well would draw the same toast twice (spec §4.21
            // hosts one toast per window). On iPhone this is the only visible surface.
            includesUnscoped: idiom != .pad
        )
        // §2.6 "Nav bars": the top of the timeline is cut at the bar instead of blurring softly
        // behind it, so a message scrolling under the header cannot collide with the title, the
        // "typing…" subtitle or the pinned bar's glass (final audit). The bottom keeps the spec'd
        // soft edge under the composer.
        .taoHardScrollEdge(.top)
        // §4.10 "Placement": the composer is the bottom bar, so on iOS 26 the timeline scrolls under
        // it with the soft edge effect and it rides the keyboard on every version.
        .taoBottomBar {
            if contact.isGroup, let text = model.groupReadOnlyText(contact.id) {
                TaoGroupReadOnlyFooter(text: text)
            } else if contact.isGroup, model.groupRecord(contact.id)?.isAdminPaused == true {
                // docs/group-chats.md §4.1 rule 3: another admin's group waits for Accept Admin.
                TaoGroupAdminBar(host: model, groupID: contact.id) { _ in openContactInfo(for: contact) }
            } else if contact.isWe, !model.canWriteToWe {
                TaoIOSNotInWeFootnote()
            } else if !contact.isSharedChat, model.isBlocked(contact.accountID) {
                // docs/client.md "Blocking and reporting": unblock before writing.
                TaoBlockedComposerBar(host: model, accountID: contact.accountID, name: contact.displayName)
            } else if !contact.isSharedChat, model.isFrozenContact(contact.accountID) {
                // docs/client.md "Frozen accounts": nothing to unblock — only the admin can.
                TaoFrozenComposerBar()
            } else if model.isSendingPausedByKeyChange(contact.id) {
                // docs/client.md "Key pinning and the safety code": no composer while the contact's
                // offered key is held aside.
                TaoIOSKeyChangedFootnote(model: model, contact: contact) {
                    model.setChatPath([.contactInfo(contactID: contact.id, origin: .chat)])
                }
            } else {
                TaoIOSComposer(
                    model: model,
                    mode: .chat(contact: contact),
                    chooseCamera: { showAttachmentCamera() },
                    choosePhoto: { isChoosingAttachmentPhoto = true },
                    chooseFile: { isChoosingAttachmentFile = true },
                    chooseLocation: { isSharingLocation = true }
                )
                // Plan §3.3 I5 / risk R7: the composer is keyed by chat. On iPad the detail column is
                // reused when the sidebar selection changes, so without this one instance served every
                // chat — its `@State` (height, hold state, slide offset) and its `FocusState` carried
                // over and `onAppear` never fired again, which made §4.10's "iPad focuses on chat open
                // with a hardware keyboard" true only for the first chat opened in that column
                // (review round 1). The timeline is keyed the same way, one level up.
                .id(contact.id)
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            viewportHeight = height
        }
        // §5.2.3 (G-27): one drop target over the chat detail. iOS threads take no attachments, so
        // the thread sheet / inspector deliberately has none. A drop stages the first item and the
        // rest go to the "Send N items" sheet.
        .onDrop(
            of: [.image, .movie, .fileURL, .item],
            isTargeted: $isDropTargeted
        ) { providers in
            // Not while the account may not write to We.
            guard model.canWrite(to: contact.id) else { return false }
            receiveDroppedItems(providers, contact: contact)
            return true
        }
        .overlay {
            if (isDropTargeted && model.canWrite(to: contact.id)) || isDemoDropTarget {
                TaoIOSDropTarget(title: String(
                    localized: "Drop to attach to \(contact.displayName)",
                    comment: "Drop-target capsule over a chat"
                ))
            }
        }
        .taoTopBar {
            TaoIOSChatTopStack(
                model: model,
                contact: contact,
                viewportHeight: viewportHeight,
                isSoftwareKeyboardVisible: isSoftwareKeyboardVisible,
                showAllPinnedMessages: { openContactInfo(for: contact) }
            )
        }
        .environmentObject(pinActivity)
        // §4.10 / §6.1: Magic Tap toggles recording **anywhere in the chat**. The composer carries
        // the same action for its own subtree; this one is what a two-finger double-tap reaches
        // while accessibility focus sits on a bubble, the header or the pinned bar, because the
        // gesture walks the responder chain from the focused element upwards (review round 1 — the
        // action used to exist only on the composer's own VStack).
        #if os(iOS)
        .accessibilityAction(.magicTap) {
            Task { await model.toggleAudioRecording(to: contact.id) }
        }
        #endif
        // §4.20: one media host per surface — the full-screen viewer, the Quick Look panel and the
        // share sheet. A bubble is a lazy row and cannot own any of them (step I4).
        .taoIOSMediaHost(model: model, contactID: contact.id)
        #if DEBUG
        // `walkie:<name>` and `-TaoSDemoStage sendItems`: a shot script cannot tap **Talk** or drag
        // three files in, so the screen presses its own doors (plan Appendix A).
        .taoIOSDemoWalkieRoute(model: model, contactID: contact.id) {
            isWalkieTalkiePresented = true
        }
        .taoIOSDemoLocationStage(model: model, contactID: contact.id, share: {
            isSharingLocation = true
        })
        .taoIOSDemoSendItemsStage(model: model, contactID: contact.id) { providers in
            Task { await model.stageDroppedItems(providers, for: contact.id) }
        }
        #endif
        .taoIOSDemoStage("chat \(contact.displayName)")
    }

    /// `-TaoSDemoStage dropTarget`: the highlight held on for the shot. Always false in Release.
    private var isDemoDropTarget: Bool {
        #if DEBUG
        return TaoIOSDemoDropStage.isActive
        #else
        return false
        #endif
    }

    /// §5.2.3 / §5.1.6 (**Changed**): every dropped item goes into the composer's tray.
    private func receiveDroppedItems(_ providers: [NSItemProvider], contact: TaoIOSContact) {
        guard !providers.isEmpty else { return }
        Task { await model.stageDroppedItems(providers, for: contact.id) }
    }

    /// I-CONT-05 (copy kept verbatim): the contact was removed on another device while its chat was
    /// open. No composer, no Talk, no info — the header and the trailing items are gone with it.
    private var missingContact: some View {
        ContentUnavailableView {
            Label("Contact Missing", systemImage: "person.crop.circle.badge.xmark")
        } description: {
            Text("This contact is no longer in the roster.")
        } actions: {
            if idiom != .pad {
                Button("Back to Chats") {
                    model.navigate(to: .chats, idiom: idiom)
                }
                .taoProminentButtonStyle()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TaoUIColor.chatBackground)
        .taoIOSToastHost(model: model, isTopmost: isTopmost, contactID: contactID, includesUnscoped: idiom != .pad)
        // §4.15 "States": nothing left to describe, so the inspector closes with the contact.
        .task {
            model.setInspector(nil)
            model.closeThread()
        }
        .taoIOSDemoStage("chat-missing")
    }

    // MARK: Header (design-spec §4.7.2, G-33)

    @ToolbarContentBuilder
    private var chatToolbar: some ToolbarContent {
        if let contact {
            ToolbarItem(placement: .principal) {
                TaoIOSChatHeader(
                    contact: contact,
                    status: status(for: contact),
                    isOnline: model.isContactOnline(contact.id),
                    isMuted: model.isChatMuted(contact.id)
                ) {
                    // We is no contact: the header opens nothing (design-spec §4.17.1).
                    guard !contact.isWe else { return }
                    openContactInfo(for: contact)
                }
            }

            // §4.7.2: the chat's latest threads, only while it has one.
            if !model.recentThreads(for: contact.id).isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    TaoIOSThreadsButton(model: model, contactID: contact.id)
                }
            }

            // We has no walkie and no Contact Info (design-spec §4.17.1), a group no walkie.
            if !contact.isSharedChat {
                ToolbarItem(placement: .topBarTrailing) {
                    talkButton
                }
            }

            // docs/protocol.md "Calls": a voice call, on a broker that has calls.
            if model.canCall(contact) {
                ToolbarItem(placement: .topBarTrailing) {
                    TaoIOSCallButton(model: model, contact: contact)
                }
            }

            if idiom == .pad, !contact.isWe {
                // A group's ⓘ opens Group Info in the same column.
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        openContactInfo(for: contact)
                    } label: {
                        Label(
                            contact.isGroup ? TaoGroupText.groupInfo
                                : String(localized: "Contact Info", comment: "Chat toolbar button"),
                            systemImage: "info.circle"
                        )
                    }
                    .accessibilityShowsLargeContentViewer()
                }
            }
        }
    }

    /// The walkie door (I-HDR-02): a labelled capsule instead of the old bare `waveform.circle`, and
    /// **hidden when the contact is missing** — the pre-redesign toolbar item was unconditional, so a
    /// removed contact could still be called (the I-CONT-05 / I-HDR-02 bug).
    ///
    /// The title is forced with `.labelStyle(.titleAndIcon)`: a `Label` inside a `ToolbarItem`
    /// inherits the bar's icon-only label style, so the primary form of §4.7.2 (icon **+** "Talk")
    /// rendered as a bare glyph on every idiom — the discoverability problem I-HDR-02 exists to fix
    /// (I2 review round 1; the iPad bar had ~1000 pt free and still showed no word).
    /// `ViewThatFits` keeps the §4.7.2 icon-only fallback for a bar that is genuinely tight, which
    /// includes the accessibility text sizes: at `accessibility-extra-large` the capsule is still
    /// labelled (`shots/I2/ios-I2-talk-ax-light.png`), and at `accessibility-extra-extra-extra-large`
    /// next to the 15-character name "Family Calendar" the second branch fires and the name keeps
    /// its room (`shots/I2/ios-I2-talk-ax-fallback-light.png`). A toolbar item's `dynamicTypeSize` is
    /// clamped by UIKit and never reports an accessibility size, so the fit — not a size test — is
    /// what has to decide this.
    private var talkButton: some View {
        Button {
            isWalkieTalkiePresented = true
        } label: {
            ViewThatFits(in: .horizontal) {
                Label(
                    String(localized: "Talk", comment: "Chat header button that opens Walkie-Talkie"),
                    systemImage: "person.wave.2.fill"
                )
                .labelStyle(.titleAndIcon)
                .fixedSize(horizontal: true, vertical: false)

                talkIcon
            }
            .font(.subheadline.weight(.semibold))
            .frame(height: 36)
            .padding(.horizontal, TaoUIMetrics.space[3])
        }
        .taoGlassButtonStyle()
        .frame(minHeight: TaoUIMetrics.minHitTarget)
        .accessibilityLabel(Text(String(localized: "Walkie-Talkie", comment: "Chat toolbar button")))
        .accessibilityHint(Text(String(
            localized: "Opens push-to-talk",
            comment: "Accessibility hint of the Talk button"
        )))
        .accessibilityShowsLargeContentViewer {
            Label(
                String(localized: "Talk", comment: "Chat header button that opens Walkie-Talkie"),
                systemImage: "person.wave.2.fill"
            )
        }
    }

    /// The icon-only fallback of the **Talk** capsule (§4.7.2).
    private var talkIcon: some View {
        Image(systemName: "person.wave.2.fill")
    }

    private func status(for contact: TaoIOSContact) -> TaoIOSChatStatus? {
        TaoIOSChatStatus.resolve(
            isOnline: model.isClientOnline,
            isSyncing: model.syncPhase.isSyncing,
            // iOS retries on a fixed 3 s timer and publishes no countdown (spec §4.21).
            reconnectIn: nil,
            isTyping: model.isTyping(contact.id),
            isBot: contact.isBot,
            isBotOnline: model.isContactOnline(contact.id),
            // docs/protocol.md "Account trust": the status line wears 🤖 ("🤖 Bot · online").
            isServerTrusted: contact.isServerTrusted
        )
    }

    // MARK: Inspector (design-spec §4.11, §4.15)

    /// Thread whenever this chat has one open, Contact Info when the iPad user asked for it. The
    /// setter reacts **only** to `false` (I-THR-01 PRESERVE), so a swipe-down or ✕ closes both.
    private var inspectorBinding: Binding<Bool> {
        Binding(
            get: {
                model.selectedThreadRootMessage(for: contactID) != nil
                    || (idiom == .pad && model.inspector == .info)
            },
            set: { isPresented in
                guard !isPresented else { return }
                model.closeThread()
                model.setInspector(nil)
            }
        )
    }

    @ViewBuilder
    private var inspectorContent: some View {
        if let threadRoot = model.selectedThreadRootMessage(for: contactID) {
            // §4.11: in the iPad column the thread's own navigation bar merges into this detail's
            // toolbar, so the heading moves into the column's content (step I5).
            TaoIOSThreadView(model: model, root: threadRoot, isInspectorColumn: idiom == .pad)
                // A new root tears the view down with its draft and scroll position (I-THR-01).
                .id(threadRoot.id)
                // The thread's bubbles carry the same Pin item as the chat's, and it spins the same
                // pinned bar — the inspector / sheet is outside `activeChat`'s own injection.
                .environmentObject(pinActivity)
        } else if let contact, model.inspector == .info {
            // The guard is the point: `.inspector(isPresented:)` builds its content closure — and
            // runs its `onAppear` — while the column is still collapsed, so **every** iPad chat open
            // was constructing Contact Info and its shared-item lookups invisibly (I5 observation,
            // seen in 81 launch consoles since I2). With the mode tested here the column is built
            // when it is actually asked for. The thread branch above is already gated by its root.
            if contact.isGroup {
                TaoGroupInfoView(host: model, groupID: contact.id) { model.setInspector(nil) }
            } else {
                TaoIOSContactInfoInspector(model: model, contact: contact, idiom: idiom)
            }
        }
    }

    /// iPhone pushes the page onto the chat stack, iPad toggles the inspector column (spec §3.6).
    private func openContactInfo(for contact: TaoIOSContact) {
        guard idiom == .pad else {
            model.setChatPath([.contactInfo(contactID: contact.id, origin: .chat)])
            return
        }
        if model.selectedThreadRootMessage(for: contact.id) != nil {
            // The thread owns the inspector; asking for Contact Info swaps the mode (§4.11).
            model.closeThread()
            model.setInspector(.info)
            return
        }
        model.setInspector(model.inspector == .info ? nil : .info)
    }

    // MARK: Keyboard

    private func setSoftwareKeyboardVisible(_ visible: Bool) {
        guard isSoftwareKeyboardVisible != visible else { return }
        isSoftwareKeyboardVisible = visible
    }

    // MARK: Attachments (§4.10 `+` menu — the pickers are presentations, so they live here)

    private func handleAttachmentFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            Task {
                for url in urls {
                    await model.attachFile(from: url, to: contactID)
                }
                // §4.10 "Focus": choosing an attachment gives the field the keyboard, so the
                // caption can be typed straight away.
                model.requestComposerFocus(for: contactID)
            }
        case .failure(let error):
            // G-17 class A: the user opened the picker, so its failure is a toast in this chat.
            model.report(String(localized: "File picker failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error, contactID: contactID)
        }
    }

    private func handleSelectedAttachmentPhotoChange() {
        let items = selectedAttachmentPhotoItems
        guard !items.isEmpty else { return }
        selectedAttachmentPhotoItems = []
        Task {
            for item in items {
                await model.attachPhoto(item, to: contactID)
            }
            model.requestComposerFocus(for: contactID)
        }
    }

    private func showAttachmentCamera() {
        guard model.allowsCameraCapture() else { return }
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            model.report(String(localized: "Camera is not available on this device.", comment: "Toast"), kind: .error, contactID: contactID)
            return
        }
        isCapturingAttachmentPhoto = true
    }
}

// MARK: - Drop target (design-spec §5.1.6 / §5.2.3)

/// The dashed inset and the glass capsule a drag over the chat shows (fixes "no drop highlight",
/// UX-30). The twin of the macOS `TaoDropTarget`.
struct TaoIOSDropTarget: View {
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

private extension View {
    /// The chat's one thread / Contact Info container (spec §4.11).
    ///
    /// iPad gets the real `.inspector` column. iPhone gets the **sheet the spec describes for
    /// compact width** — `.presentationDetents([.large])` with a drag indicator — presented
    /// directly rather than through `.inspector`'s automatic compact behaviour: on iPhone the chat
    /// is a page inside a `NavigationStack`, and presenting an `.inspector` from there pops that
    /// page off the stack (step I2: the thread appeared and the app landed back on the Chats list —
    /// `shots/I2/probe-thread-inspector.png`; the model never wrote a navigation change, so the
    /// stack was reset by the presentation itself). The binding, the content and the detents are the
    /// same either way, so the setter semantics of I-THR-01 (only `false` closes) are untouched.
    @ViewBuilder
    func taoIOSChatInspector<C: View>(
        isPad: Bool,
        isPresented: Binding<Bool>,
        @ViewBuilder content: @escaping () -> C
    ) -> some View {
        if isPad {
            inspector(isPresented: isPresented) {
                content()
                    .inspectorColumnWidth(min: 320, ideal: 360, max: 480)
            }
        } else {
            sheet(isPresented: isPresented) {
                content()
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
        }
    }
}

// MARK: - Header (design-spec §4.7.2)

/// The principal toolbar item: avatar, name and the G-33 status line, as **one** button that opens
/// Contact Info. `ToolbarItem(placement: .principal)` on every iOS version, because
/// `navigationSubtitle` is 26-only and is not tappable (I-HDR-01 Improved).
struct TaoIOSChatHeader: View {
    let contact: TaoIOSContact
    let status: TaoIOSChatStatus?
    let isOnline: Bool
    var isMuted = false
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// At accessibility sizes the name takes the second line and the status gives way (spec §4.7.2).
    ///
    /// **Unobservable today, kept on purpose.** UIKit clamps the Dynamic Type of a `ToolbarItem`, so
    /// inside the navigation bar `dynamicTypeSize` never reports an accessibility size and this
    /// branch does not fire — the header stays one compact line while the timeline below it scales
    /// (I2 review round 2; the same clamp is why the Talk capsule's icon-only fallback comes from
    /// `ViewThatFits` and not from this test, `requests-ios.md` I2 → S1 item 6). The branch stays
    /// because the rule is the spec's and the clamp is UIKit's: the day the header is drawn outside
    /// a toolbar — or UIKit stops clamping — §6.1's two-line name is already here. `requests-ios.md`
    /// carries the note to S1/F.
    private var showsStatus: Bool {
        status != nil && !dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: TaoUIMetrics.space[3]) {
                TaoIOSContactAvatar(
                    contact: contact,
                    size: TaoUIMetrics.headerAvatar,
                    isOnline: isOnline,
                    // Inside a combined element (spec §2.2): the button's own label carries the
                    // avatar's words, including "Online" (requests-ios.md, 0c → I1 rule).
                    accessibilityHidden: true
                )

                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: TaoUIMetrics.space[1]) {
                        Text(contact.displayName)
                            .font(.headline)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                            .truncationMode(.tail)
                        if isMuted { TaoMutedBell() }
                    }
                    if showsStatus, let status {
                        Text(status.text)
                            .font(.caption)
                            .foregroundStyle(status.isAccent ? TaoUIColor.accentText : Color.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: 240)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(TaoUIColor.incomingText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(Text(String(
            localized: "Shows contact details",
            comment: "Accessibility hint of the chat header avatar"
        )))
    }

    /// "Weather, Bot, Online" (spec §6.1) — the avatar is hidden inside this element, so its words
    /// live here.
    private var accessibilityLabel: String {
        var parts = [contact.displayName]
        if contact.isBot {
            parts.append(String(localized: "Bot", comment: "Badge next to a bot's name"))
            if isOnline {
                parts.append(String(localized: "Online", comment: "Accessibility value of the presence dot"))
            }
        }
        // Every resolved status is appended except the two the bot words above already spell out
        // ("Bot", "Bot · online"), so a bot whose caption reads "Offline" or "Updating…" does not
        // lose that connection state to VoiceOver (I2 review round 1).
        // A server-trusted bot's 🤖 (docs/protocol.md "Account trust") is said in words.
        if case .serverBot = status {
            parts.append(TaoServerTrustText.spoken)
        } else if let status, status != .bot, status != .botOnline {
            parts.append(status.text)
        }
        if isMuted { parts.append(TaoMuteText.mutedChat) }
        return parts.joined(separator: ", ")
    }
}

/// Where the composer was, in We once the account is no longer in it (design-spec §4.17.1).
/// docs/client.md "Key pinning and the safety code": the composer's place while a contact's offered
/// key is held aside — sending is paused until the person compares the code or accepts the key.
struct TaoIOSKeyChangedFootnote: View {
    @Bindable var model: TaoIOSModel
    let contact: TaoIOSContact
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
            HStack(spacing: TaoUIMetrics.space[4]) {
                Button(String(localized: "Compare Safety Code", comment: "Key changed footnote: open Contact Info")) {
                    onCompare()
                }
                Button(model.isKeyUnsigned(contact.id)
                       ? TaoKeyPinText.acceptKey
                       : String(localized: "Accept New Key", comment: "Key changed footnote: replace the pinned key")) {
                    model.acceptPendingKeys(for: contact.id)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, TaoUIMetrics.space[5])
        .padding(.vertical, TaoUIMetrics.space[4])
        .background(TaoUIColor.chatBackground)
        .accessibilityIdentifier("key-changed-footnote")
    }
}

struct TaoIOSNotInWeFootnote: View {
    var body: some View {
        Text(String(localized: "You are not in We.", comment: "We: footnote instead of the composer once removed"))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, TaoUIMetrics.space[5])
            .background(TaoUIColor.chatBackground)
    }
}

// MARK: - Top stack (design-spec §4.7.3)

/// The at-most-two bars above the timeline: the pinned bar, then the bot banner. Renders nothing at
/// all when the chat has neither.
struct TaoIOSChatTopStack: View {
    @Bindable var model: TaoIOSModel
    let contact: TaoIOSContact
    let viewportHeight: CGFloat
    let isSoftwareKeyboardVisible: Bool
    let showAllPinnedMessages: () -> Void
    @EnvironmentObject private var pinActivity: TaoIOSPinActivity

    private var bannerExpanded: Binding<Bool> {
        Binding(
            get: { model.scope.expandedBanners.contains(contact.id) },
            set: { model.scope.expandedBanners.set($0, for: contact.id) }
        )
    }

    private var pins: [TaoIOSPinnedMessage] {
        model.pins(for: contact.id)
    }

    var body: some View {
        VStack(spacing: 0) {
            // docs/client.md "Live locations": this iPhone shares its location in this chat.
            if !contact.isSharedChat {
                TaoIOSLiveLocationBar(model: model, contactAccountID: contact.accountID)
            }
            pinsAndBanner
            // docs/group-chats.md §6.3: a member's changed key, over the timeline.
            if contact.isGroup {
                TaoGroupKeyBanner(host: model, groupID: contact.id) { _ in
                    model.setChatPath([.contactInfo(contactID: contact.id, origin: .chat)])
                }
            }
            // docs/client.md "Key rotation": the contact reissued its keys along its chain.
            if let note = model.keysReissuedNote(for: contact.id) {
                TaoKeysReissuedBanner(text: note) { model.dismissKeysReissued(for: contact.id) }
            }
        }
    }

    @ViewBuilder
    private var pinsAndBanner: some View {
        let banner = model.banner(for: contact.id)
        if !pins.isEmpty || pinActivity.isPending || banner != nil {
            VStack(spacing: TaoUIMetrics.space[1]) {
                if !pins.isEmpty || pinActivity.isPending {
                    TaoIOSPinnedBar(
                        model: model,
                        contact: contact,
                        showAllPinnedMessages: showAllPinnedMessages,
                        bannerAction: banner == nil ? nil : { bannerExpanded.wrappedValue.toggle() },
                        isBannerExpanded: bannerExpanded.wrappedValue && !isSoftwareKeyboardVisible
                    )
                }

                if let banner, pins.isEmpty && !pinActivity.isPending || bannerExpanded.wrappedValue && !isSoftwareKeyboardVisible {
                    TaoIOSBotBanner(
                        model: model,
                        contact: contact,
                        banner: banner,
                        isExpanded: bannerExpanded,
                        maxExpandedHeight: viewportHeight * TaoUIMetrics.bannerMaxViewportFraction,
                        isSoftwareKeyboardVisible: isSoftwareKeyboardVisible
                    )
                }
            }
            .padding(.horizontal, TaoUIMetrics.space[5])
            // 4 pt, not 6: the §4.7.3 budget is "≤ 100 pt including margins" and the worst case is
            // both bars with the banner in its keyboard-up collapsed form — 44 + 4 + 44 = 92, which
            // leaves exactly 4 pt above and below (I2 review round 1: 6 pt made it 104).
            .padding(.vertical, TaoUIMetrics.space[1])
        }
    }
}

// MARK: - Pinned-message bar (design-spec §4.7.4, I-PIN-01)

/// The compact pinned row above the timeline: which pin is showing, its preview, the list of all pins and
/// the jump. Pins are ordered newest `pinnedAt` first and the bar advances to the next older one on
/// each tap, wrapping around (Telegram cycling).
struct TaoIOSPinnedBar: View {
    @Bindable var model: TaoIOSModel
    let contact: TaoIOSContact
    let showAllPinnedMessages: () -> Void
    var bannerAction: (() -> Void)?
    var isBannerExpanded = false
    @EnvironmentObject private var pinActivity: TaoIOSPinActivity
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var index = 0

    /// The pin's photo slot, so the frame and the decode that feeds it are the same number (G-37).
    private static let thumbnailSize: CGFloat = 32

    private var pins: [TaoIOSPinnedMessage] {
        model.pins(for: contact.id).sorted { $0.pinnedAt > $1.pinnedAt }
    }

    /// At accessibility sizes the capsule keeps **one** line: the preview, the thing the tap acts on.
    /// "Pinned 2 of 3" is dropped from the visual stack and stays in `accessibilityLabel`, so
    /// VoiceOver loses nothing while the bar stops needing two scaled lines it cannot hold
    /// (spec §6.1 "no fixed-width text containers" / "buttons wrap or stack"; I2 review round 2).
    private var showsCountLabel: Bool {
        !dynamicTypeSize.isAccessibilitySize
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
                        if showsCountLabel {
                            Text(label(pins.count))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(TaoUIColor.accentText)
                        }
                        Text(preview(current))
                            .font(.subheadline)
                            .foregroundStyle(TaoUIColor.incomingText)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(current?.pinID ?? "placeholder")
                    .transition(reduceMotion ? .opacity : .push(from: .bottom))

                    if let image = current.flatMap({ thumbnail(for: $0) }) {
                        Image(uiImage: image)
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
                .accessibilityLabel(isBannerExpanded ? "Collapse banner" : "Expand banner")
            }
        }
        .padding(.horizontal, TaoUIMetrics.space[4])
        // `minHeight`, not `height`: 44 pt is the *floor* of the capsule, not its ceiling. A fixed
        // height let the two scaled lines draw straight **outside** the glass at accessibility text
        // sizes — the label over the header's status line, the preview over the banner below it
        // (I2 review round 2, `shots/I2/ios-I2-talk-ax-light.png`). The bar now grows with its one
        // remaining line, and the §4.7.3 100 pt top-stack budget is a default-size budget (the step
        // report records the deviation).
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
    /// proportional position (`TaoIOSPinnedBarIndicator`, twin-checked and unit-tested on macOS).
    @ViewBuilder
    private func indicator(count: Int) -> some View {
        let segments = TaoIOSPinnedBarIndicator.segments(count: count)
        if segments > 0 {
            let highlighted = TaoIOSPinnedBarIndicator.highlighted(index: index, count: count)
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
            .frame(width: 3, height: 26)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func trailingControl(_ pins: [TaoIOSPinnedMessage]) -> some View {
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
                    .foregroundStyle(TaoUIColor.accentText)
                    .frame(width: TaoUIMetrics.minHitTarget, height: TaoUIMetrics.minHitTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(String(
                localized: "Show All Pinned Messages",
                comment: "Pinned bar menu"
            )))
        }
    }

    @ViewBuilder
    private func menu(_ pins: [TaoIOSPinnedMessage], current: TaoIOSPinnedMessage?) -> some View {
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

    private func preview(_ pin: TaoIOSPinnedMessage?) -> String {
        guard let pin else { return "" }
        return model.pinPreview(pin, contactID: contact.id)
    }

    /// G-37: a 32 pt slot filled by `scaledToFill`, not the whole photo — the bar redraws with the
    /// chat header, and this decoded a full-resolution attachment on every one of those passes.
    private func thumbnail(for pin: TaoIOSPinnedMessage) -> UIImage? {
        guard let attachment = model.pinnedMessage(pin, contactID: contact.id)?.image else { return nil }
        return TaoIOSImageThumbnail.filling(attachment.data, points: Self.thumbnailSize)
    }

    private func accessibilityLabel(_ count: Int, current: TaoIOSPinnedMessage?) -> String {
        guard current != nil else {
            return String(localized: "Pinned", comment: "Pinned bar label with a single pin")
        }
        return "\(label(count)), \(preview(current))"
    }

    // MARK: Actions

    private func advance(_ pins: [TaoIOSPinnedMessage]) {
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

    private func jump(to pin: TaoIOSPinnedMessage) {
        model.jumpToPin(pin, contactID: contact.id)
        if let position = pins.firstIndex(where: { $0.pinID == pin.pinID }) {
            index = position
        }
    }
}

/// Records that a pin/unpin is in flight, so the pinned bar can show a spinner where its menu button
/// is until `pins(for:)` changes or five seconds pass (spec §4.7.4). Pin operations stay
/// non-optimistic (I-PIN-01 kept) — this is view state only, never a model flag.
@MainActor
final class TaoIOSPinActivity: ObservableObject {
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
            try? await Task.sleep(nanoseconds: UInt64(TaoIOSPinActivity.timeout * 1_000_000_000))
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

// MARK: - Bot banner (design-spec §4.7.5, I-PIN-01/03)

/// The bot's banner card under the pinned bar. Content, never glass (spec §2.6): the banner is what
/// the bot says, not a control floating over the chat. It is not a bubble — no reactions, thread or
/// edit (I-PIN-01 PRESERVE) — and its buttons are never disabled.
struct TaoIOSBotBanner: View {
    @Bindable var model: TaoIOSModel
    let contact: TaoIOSContact
    let banner: TaoIOSChatBanner
    @Binding var isExpanded: Bool
    let maxExpandedHeight: CGFloat
    let isSoftwareKeyboardVisible: Bool
    @State private var pendingButtonID: String?
    /// The banner text's own height, so the card is exactly as tall as it needs to be up to the
    /// 30 % cap — and scrolls only beyond it (spec §4.7.3).
    @State private var textHeight: CGFloat = 0

    private var parsed: TaoIOSParsedMessage {
        TaoIOSParsedMessage.parse(banner.text)
    }

    /// The user's own choice, or the software keyboard forcing the one-line form (§4.7.3). The
    /// keyboard's collapse restores itself; the user's does not.
    private var isCollapsed: Bool {
        !isExpanded || isSoftwareKeyboardVisible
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
        // Two grounds, nearest the content first: the §4.7.5 accent tint, and **behind it** the
        // opaque chat ground — `.taoTopBar` floats the stack over the scrolling timeline on iOS 26,
        // and the 7 % tint alone would let the messages read straight through the card (spec §2.6:
        // the banner is content, not glass). `.background(A).background(B)` layers B *behind* A, so
        // the order below is what paints the tint over paper rather than paper over the tint.
        .background(isCollapsed ? TaoUIColor.chatBackground : TaoUIColor.bannerBackground)
        .background(TaoUIColor.chatBackground)
        .overlay {
            // `strokeBorder`, not `stroke`: a centred 1 pt stroke loses its outer half to the
            // `.clipShape` below and the §4.7.5 border rendered as a 0.5 pt hairline (I2 review
            // round 2). `strokeBorder` insets the line so the full width survives the clip.
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isCollapsed ? Color.clear : TaoUIColor.bannerStroke, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onChange(of: banner) {
            // The re-fetch after a hidden button reply landed: the spinner has done its job.
            pendingButtonID = nil
        }
        .task(id: pendingButtonID) {
            guard pendingButtonID != nil else { return }
            try? await Task.sleep(nanoseconds: UInt64(TaoIOSPinActivity.timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            pendingButtonID = nil
        }
    }

    /// One 44 pt line: the banner's first line and the chevron that brings it back (spec §4.7.5).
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
            HStack(alignment: .top, spacing: TaoUIMetrics.space[2]) {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
                        if !parsed.text.isEmpty {
                            TaoIOSMessageText(text: parsed.text)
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
                TaoIOSBannerButtons(
                    buttons: parsed.buttons,
                    pendingButtonID: pendingButtonID,
                    onTap: tap(_:)
                )
            }
        }
        .padding(TaoUIMetrics.space[5])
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
        .accessibilityLabel(Text(collapsed
            ? String(localized: "Expand banner", comment: "Bot banner control")
            : String(localized: "Collapse banner", comment: "Bot banner control")))
    }

    private var firstLine: String {
        let text = parsed.text.isEmpty ? banner.text : parsed.text
        return text.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
    }

    /// The collapsed line is one line of the same markdown the card renders, so `**Berlin** 21°C` does
    /// not fall back to its asterisks. Inline syntax only — a heading marker is left as written,
    /// exactly as the pinned bar's preview leaves it.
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
    /// does, but nothing is ever disabled (I-PIN-03 PRESERVE, UX-60).
    private func tap(_ button: TaoIOSMessageButton) {
        guard pendingButtonID == nil else { return }
        pendingButtonID = button.id
        model.sendBannerButtonReply(button, contactID: contact.id)
    }

    // MARK: Collapse persistence

    private func setCollapsed(_ collapsed: Bool) {
        isExpanded = !collapsed
    }
}
