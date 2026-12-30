//
//  TaoSheets.swift
//  TaoS
//
//  Share My Contact, Add Contact and — from M5 — the "Send N items" sheet a multi-file drop opens
//  (design-spec §5.1.6).
//  Split out of ContentView.swift (mechanical split, redesign step 0a-3).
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

// MARK: - Share My Contact (design-spec §4.6)

/// M-SHARE-01 **Improved**: the sheet opens in its **loading** state, which is the fix for the
/// one-frame error flash the pre-redesign view showed before `.task` had set `isCreatingContactShare`.
struct ShareContactView: View {
    @Bindable var model: TaoClientModel

    var body: some View {
        VStack(spacing: TaoUIMetrics.space[6]) {
            TaoSheetHeader(title: String(
                localized: "Share My Contact",
                comment: "Title of the Share My Contact sheet"
            )) {
                model.isSharingContact = false
            }

            if let bundle = model.currentContactShareBundle {
                ready(bundle)
            } else if let error = model.contactShareError, !model.isCreatingContactShare {
                failed(error)
            } else {
                // The first state, before the request has even started (M-SHARE-01 BUG fixed).
                Spacer()
                ProgressView("Creating contact link...")
                Spacer()
            }
        }
        .padding(22)
        .frame(width: 520)
        .frame(minHeight: 520)
        .task {
            await model.prepareContactShare()
        }
    }

    @ViewBuilder
    private func ready(_ bundle: ContactBundleResponsePayload) -> some View {
        VStack(spacing: TaoUIMetrics.space[3]) {
            TaoUIAvatar(
                image: model.profileAvatar?.image.map(Image.init(nsImage:)),
                name: model.displayName.nilIfEmpty ?? String(localized: "TaoS Contact"),
                seed: model.account?.accountID ?? model.displayName,
                size: 64
            )

            Text(model.displayName.nilIfEmpty ?? String(localized: "TaoS Contact"))
                .font(.title3.weight(.semibold))
            Text(shortAccount(model.account?.accountID ?? ""))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }

        if let image = QRCodeRenderer.image(from: bundle.qrPayload) {
            TaoQRCard(image: image, size: 240)
                .accessibilityLabel("My TaoS contact QR code")
        }

        Text("Ask another TaoS user to scan this QR code. Your contact will be added to their roster.")
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 380)

        HStack {
            ShareLink(
                item: bundle.qrPayload,
                subject: Text("My TaoS contact"),
                message: Text("Add me on TaoS")
            ) {
                Label("Share Link", systemImage: "square.and.arrow.up")
            }

            // §4.21 class E: the control confirms itself for two seconds; "Contact link copied."
            // reaches the Activity log and raises no toast.
            TaoCopyButton {
                model.copyContactShareLink()
            } label: { didCopy in
                Label(
                    didCopy ? TaoCopyButton<EmptyView>.copiedTitle : String(
                        localized: "Copy Link",
                        comment: "Share My Contact button"
                    ),
                    systemImage: didCopy ? "checkmark" : "doc.on.doc"
                )
            }

            Button {
                model.saveContactShareQRImage()
            } label: {
                Label("Save QR…", systemImage: "square.and.arrow.down")
            }
        }
    }

    @ViewBuilder
    private func failed(_ error: String) -> some View {
        Spacer()
        ContentUnavailableView(
            "Contact Link Unavailable",
            systemImage: "wifi.exclamationmark",
            description: Text(error)
        )
        Button("Try Again") {
            Task { await model.prepareContactShare(force: true) }
        }
        Spacer()
    }
}

/// The kept icon-only Close of both sheets (M-A11Y-01 PRESERVE: help **and** accessibility label
/// "Close"), which now also answers Esc — §4.5.1 / §4.6, UX-54.
struct TaoSheetHeader: View {
    let title: String
    let close: () -> Void

    var body: some View {
        HStack {
            Text(title)
                .font(.title2)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: close) {
                Label("Close", systemImage: "xmark")
            }
            .labelStyle(.iconOnly)
            .keyboardShortcut(.cancelAction)
            .help("Close")
            .accessibilityLabel("Close")
        }
    }
}

// MARK: - Add Contact (design-spec §4.5.1)

/// M-CONT-01…04. The sheet keeps its model binding, its drafts and every import door; §4.5.1
/// regroups them so the **link or code** is the primary path and the bot-by-account-id one is a
/// collapsed disclosure whose label finally says "Bot" (UX-55, M-CONT-02 "honest label").
struct AddContactView: View {
    @Bindable var model: TaoClientModel
    @State private var selectedBundleQRPhotoItem: PhotosPickerItem?
    @State private var isChoosingBundleQRFile = false
    @State private var isShowingBotFields = false

    var body: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[5]) {
            TaoSheetHeader(title: String(
                localized: "Add Contact",
                comment: "Title of the Add Contact sheet"
            )) {
                model.isAddingContact = false
            }

            Form {
                Section {
                    HStack {
                        TextField("Link or code", text: $model.contactBundleDraft)
                            .onSubmit(addBundle)
                        PasteButton(payloadType: String.self) { strings in
                            guard let text = strings.first else { return }
                            Task { @MainActor in
                                model.contactBundleDraft = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        }
                        .labelStyle(.iconOnly)
                    }
                } header: {
                    Text("Link or Code")
                } footer: {
                    // UX-04: the failure replaces the hint, in `draftLabel` red.
                    if let error = model.contactBundleError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(TaoUIColor.draftLabel)
                    } else {
                        Text("Paste a link someone shared with you.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("From a Picture") {
                    PhotosPicker(selection: $selectedBundleQRPhotoItem, matching: .images) {
                        Label("Choose QR from Photos", systemImage: "photo.on.rectangle")
                    }

                    Button {
                        isChoosingBundleQRFile = true
                    } label: {
                        Label("Choose QR File…", systemImage: "folder")
                    }
                }

                Section {
                    DisclosureGroup(isExpanded: $isShowingBotFields) {
                        // UX-55: `addContactFromDraft()` always creates kind `.bot`, so the label
                        // says so (M-CONT-02 "honest label"); no model change.
                        TextField("Account ID", text: $model.contactDraftAccountID)
                            .onSubmit(addBot)
                        TextField("Name", text: $model.contactDraftName, prompt: Text("optional"))
                            .onSubmit(addBot)
                        HStack {
                            Spacer()
                            Button("Add Bot", action: addBot)
                                .disabled(!model.canAddContactDraft)
                        }
                        if let error = model.contactDraftError {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(TaoUIColor.draftLabel)
                        }
                    } label: {
                        Text("Add a Bot by Account ID")
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                if model.isResolvingContact {
                    ProgressView()
                        .controlSize(.small)
                    Text("Adding...")
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("Cancel") {
                    model.isAddingContact = false
                }
                .keyboardShortcut(.cancelAction)

                // §4.5.1: the primary action is the link or code. The bot path submits from its own
                // fields, so nothing is out of reach of the keyboard.
                Button("Add", action: addBundle)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canAddContactBundleDraft)
            }
        }
        .padding(22)
        .frame(width: 520)
        // M-CONT-04 PRESERVE: this importer lives on the sheet root, separate from the Settings
        // importers — two stacked on one view break all but the last.
        .fileImporter(
            isPresented: $isChoosingBundleQRFile,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    Task { await model.addContactBundleFromQRImage(from: url) }
                }
            case .failure(let error):
                model.report(String(localized: "QR file picker failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
            }
        }
        .onChange(of: selectedBundleQRPhotoItem) {
            guard let selectedBundleQRPhotoItem else { return }
            Task {
                await model.addContactBundleFromQRPhoto(selectedBundleQRPhotoItem)
                await MainActor.run {
                    // M-CONT-04 PRESERVE: reset, so the same photo can be chosen twice.
                    self.selectedBundleQRPhotoItem = nil
                }
            }
        }
        // A failure in the bot path opens the disclosure that raised it, so its red line is visible.
        .onChange(of: model.contactDraftError) { _, new in
            if new != nil { isShowingBotFields = true }
        }
    }

    private func addBundle() {
        guard model.canAddContactBundleDraft else { return }
        Task { await model.addContactBundleFromDraft() }
    }

    private func addBot() {
        guard model.canAddContactDraft else { return }
        Task { await model.addContactFromDraft() }
    }
}

// MARK: - Forward to… (design-spec §4.4.1, §4.14.2 item 2a, G-21)

/// One message waiting for a chat — or a contact, for Contact Info's **Share Contact…** (§4.15).
/// Held on the model rather than in a view, so "Forward…" works the same from the timeline, a thread
/// and the hover bar, and so only one picker is ever up.
struct TaoForwardRequest: Identifiable, Hashable {
    let id: UUID
    var message: TaoChatMessage?
    /// The contact whose card goes to the chosen chat (docs/protocol.md "Contact Cards").
    var sharedContact: TaoContact?

    init(message: TaoChatMessage) {
        id = message.id
        self.message = message
    }

    init(sharedContact: TaoContact) {
        id = UUID()
        self.sharedContact = sharedContact
    }
}

/// The message waiting for the Delete confirmation (§4.14.8): held on the model like the forward
/// request, so the menu item and ⌫ open the one dialog on the window root.
struct TaoDeleteRequest: Identifiable, Hashable {
    var message: TaoChatMessage

    var id: UUID { message.id }
}

/// The chat picker "Forward…" opens: the same 440 × 560 sheet as **New Chat** (§4.4), minus its
/// action rows, plus a line of what is being forwarded. Choosing a row sends the copy right away —
/// there is no second confirmation, because the toast names the chat it went to.
struct TaoForwardPicker: View {
    @Bindable var model: TaoClientModel
    let request: TaoForwardRequest
    let onFinish: (String?) -> Void

    @State private var search = ""

    static let sheetSize = TaoContactsDirectory.sheetSize

    var body: some View {
        VStack(spacing: 0) {
            header
            searchField
            Divider()

            List {
                if people.isEmpty, bots.isEmpty, chats.isEmpty, groups.isEmpty {
                    Text(String(localized: "No contacts yet", comment: "Empty contacts directory"))
                        .foregroundStyle(.secondary)
                } else {
                    // We, the server's shared chat, is a target too (design-spec §4.17.1).
                    if !chats.isEmpty {
                        Section(String(localized: "Chats", comment: "Forward sheet section of shared chats")) {
                            ForEach(chats) { contact in
                                row(for: contact)
                            }
                        }
                    }
                    // docs/group-chats.md §6.3: the groups this account may write to.
                    if !groups.isEmpty {
                        Section(TaoGroupText.groups) {
                            ForEach(groups) { contact in
                                row(for: contact)
                            }
                        }
                    }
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
    }

    // MARK: Pieces

    private var title: String {
        request.sharedContact == nil
            ? String(localized: "Forward to", comment: "Title of the Forward sheet")
            : String(localized: "Share Contact", comment: "Title of the forward sheet opened by Share Contact…")
    }

    private var previewText: String {
        if let contact = request.sharedContact {
            return String(localized: "Contact: \(contact.displayName)", comment: "Forward sheet line naming the shared contact")
        }
        return request.message?.previewText ?? ""
    }

    private var header: some View {
        VStack(spacing: TaoUIMetrics.space[2]) {
            HStack {
                Button(String(localized: "Cancel", comment: "Dismisses the Forward sheet")) {
                    onFinish(nil)
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Text(title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)

                Spacer()

                // Balances Cancel so the title stays centred, as in the New Chat header.
                Button(String(localized: "Cancel", comment: "Dismisses the Forward sheet")) {}
                    .hidden()
                    .accessibilityHidden(true)
            }

            Text(previewText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, TaoUIMetrics.space[6])
        .padding(.vertical, TaoUIMetrics.space[5])
    }

    /// A plain field for the same reason the directory uses one: a sheet has no navigation bar.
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

    private func row(for contact: TaoContact) -> some View {
        Button {
            onFinish(contact.id)
        } label: {
            HStack(spacing: TaoUIMetrics.space[4]) {
                TaoContactAvatar(
                    contact: contact,
                    size: TaoUIMetrics.directoryAvatar,
                    isOnline: model.isContactOnline(contact),
                    accessibilityHidden: true
                )

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: TaoUIMetrics.space[1]) {
                        Text(contact.displayName)
                            .lineLimit(1)
                        if contact.isBot {
                            TaoKindBadge()
                        }
                    }
                    Text(shortAccount(contact.accountID))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(request.sharedContact == nil
            ? String(
                localized: "Forward to \(contact.displayName)",
                comment: "Accessibility label of a row in the Forward sheet"
            )
            : String(
                localized: "Send contact to \(contact.displayName)",
                comment: "Accessibility label of a row in the Share Contact sheet"
            )))
    }

    // MARK: Sections

    /// We, while this account may write to it. Saved Messages is among the people, as in the
    /// directory.
    private var chats: [TaoContact] {
        sorted(model.forwardTargetChats.filter(\.isWe))
    }

    private var groups: [TaoContact] {
        sorted(model.forwardTargetChats.filter(\.isGroup))
    }

    private var people: [TaoContact] {
        // We is a chat, not a contact (design-spec §4.17.1).
        // A technical account is no contact (docs/client.md "Technical accounts").
        sorted(model.listedContacts.filter { !$0.isBot && !$0.isSharedChat && !isSharedContact($0) })
    }

    private var bots: [TaoContact] {
        sorted(model.listedContacts.filter { $0.isBot && !$0.isSharedChat && !isSharedContact($0) })
    }

    /// A contact's card never goes to that contact's own chat.
    private func isSharedContact(_ contact: TaoContact) -> Bool {
        request.sharedContact?.id == contact.id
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

// MARK: - Delete message (design-spec §4.14.8)

/// "Delete message?" for `model.deleteRequest`: on the window root like the forward picker, so a
/// thread — inline or in its own window — asks here too. There is no "delete for me".
struct TaoDeleteMessageConfirmation: ViewModifier {
    @Bindable var model: TaoClientModel

    func body(content: Content) -> some View {
        content.confirmationDialog(
            model.deleteRequest.map { model.deleteConfirmationTitle(for: $0.message) }
                ?? String(localized: "Delete message?", comment: "Title of the delete-message confirmation"),
            isPresented: Binding(
                get: { model.deleteRequest != nil },
                set: { if !$0 { model.cancelDelete() } }
            ),
            titleVisibility: .visible,
            presenting: model.deleteRequest
        ) { request in
            Button(String(localized: "Delete", comment: "Delete-message confirmation button"), role: .destructive) {
                model.deleteMessage(request.message)
            }
            Button(String(localized: "Cancel", comment: "Delete-message confirmation button"), role: .cancel) {
                model.cancelDelete()
            }
        } message: { request in
            Text(model.deleteConfirmationText(for: request.message))
        }
    }
}

// MARK: - Secret input (tao-silence-secret-request)

/// The secret request whose "Enter secret" button was tapped. Held on the model (like
/// `forwardRequest`), so the sheet is window-modal and only one is ever up.
struct TaoSecretAnswerRequest: Identifiable, Equatable {
    let id = UUID()
    var requestID: String
    var prompt: String
    var placeholder: String?
    var contactID: String
}

/// The sheet a secret request opens: the bot's prompt, one SecureField, Cancel / Send — a
/// caption-style sheet with a secure field. The answer leaves as a
/// `tao-silence-secret-response` and never appears in the timeline.
struct TaoSecretInputSheet: View {
    @Bindable var model: TaoClientModel
    let request: TaoSecretAnswerRequest

    @State private var secret = ""
    /// docs/protocol.md "Account trust": the question before a secret goes to a server-trusted bot.
    @State private var isConfirmingServerReads = false

    var body: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[6]) {
            Text(request.prompt)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            // docs/client.md "Secret requests": the app, not the requester, says who gets the answer.
            if let recipient = model.contacts.first(where: { $0.id == request.contactID }) {
                Label(TaoSecretAnswers.recipientLine(name: recipient.displayName, accountID: recipient.accountID),
                      systemImage: "lock")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            SecureField(
                request.placeholder ?? String(
                    localized: "Secret",
                    comment: "Placeholder of the secret input sheet's field"
                ),
                text: $secret
            )
            .textFieldStyle(.roundedBorder)
            .onSubmit(send)

            HStack {
                Spacer()
                Button(String(localized: "Cancel", comment: "Secret input sheet")) {
                    model.secretAnswerRequest = nil
                }
                .keyboardShortcut(.cancelAction)

                Button(String(localized: "Send", comment: "Secret input sheet"), action: send)
                    .keyboardShortcut(.defaultAction)
                    .disabled(secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(TaoUIMetrics.space[7])
        .frame(width: 420)
        .alert(TaoServerTrustText.secretTitle, isPresented: $isConfirmingServerReads) {
            Button(String(localized: "Send", comment: "Secret to a server-trusted bot: send it anyway")) {
                model.sendSecretResponse(
                    requestID: request.requestID, text: secret, to: request.contactID, serverReadsConfirmed: true
                )
            }
            Button(String(localized: "Cancel", comment: "Secret to a server-trusted bot: keep it"), role: .cancel) {}
        } message: {
            Text(TaoServerTrustText.secretQuestion)
        }
    }

    /// Sending also dismisses: `sendSecretResponse` clears the model's `secretAnswerRequest`. To a
    /// server-trusted bot it asks first, and the sheet stays until the answer.
    private func send() {
        guard !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if model.secretAnswerIsReadByServer(contactID: request.contactID) {
            isConfirmingServerReads = true
            return
        }
        model.sendSecretResponse(requestID: request.requestID, text: secret, to: request.contactID)
    }
}

// MARK: - Invitation (design-spec §4.2, docs/client.md "Registration by invitation")

/// The broker registers new accounts only by invitation: the code (or the invitation link, pasted or
/// opened) and Join, which checks it with `GET /v1/invites/{code}` and registers this Mac's account.
struct TaoInviteSheet: View {
    @Bindable var model: TaoClientModel

    @State private var code = ""
    /// The server of an invitation link, which Join moves the account to.
    @State private var linkServer: String?
    @State private var problem: String?
    @State private var isJoining = false
    @State private var isChoosingQRImage = false

    var body: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[6]) {
            Text(String(localized: "Join by Invitation", comment: "Invitation sheet title"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            // §4.22.1: without an account no server is set — the link or its QR names it. An account
            // whose registration was refused keeps its server, and a bare code is taken for it.
            if let current = refusedAccountServer {
                Text(String(
                    localized: "\(TaoInviteLink.displayHost(current)) creates accounts by invitation. Enter the code from your invitation, or paste the invitation link.",
                    comment: "Invitation sheet: the server's host first"
                ))
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(String(localized: "Scan the invitation's QR code or paste the invitation code or link.", comment: "invite_body"))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                TextField(
                    String(localized: "Invitation code or link", comment: "Invitation sheet field"),
                    text: $code
                )
                .textFieldStyle(.roundedBorder)
                .disableAutocorrection(true)
                .onSubmit(join)
                .onChange(of: code) { _, value in
                    // A pasted link names its server: the field keeps only the code.
                    if TaoInviteLink.namesRefusedServer(value) {
                        problem = TaoInviteProblem.httpsOnly.message
                        return
                    }
                    if let link = TaoInviteLink.parseLink(value) {
                        linkServer = link.serverURL ?? linkServer
                        code = link.code
                    }
                    problem = nil
                }

                Button(String(localized: "Choose QR Image…", comment: "Invitation sheet: read the invitation's QR from an image file")) {
                    isChoosingQRImage = true
                }
            }

            if let server {
                Text(String(localized: "Server: \(TaoInviteLink.displayHost(server))", comment: "Invitation sheet: where the account will be created"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let message = problem ?? (model.inviteRefusal == .invalid ? TaoInviteRefusal.invalid.message : nil) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(TaoUIColor.destructive)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(String(localized: "Cancel", comment: "Invitation sheet")) {
                    model.inviteLinkDraft = nil
                    model.isInviteSheetPresented = false
                }
                .keyboardShortcut(.cancelAction)

                Button(action: join) {
                    if isJoining {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(String(localized: "Join", comment: "Invitation sheet: check the code and create the account"))
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isJoining)
            }
        }
        .padding(TaoUIMetrics.space[7])
        .frame(width: 440)
        .onAppear(perform: takeLinkDraft)
        .onChange(of: model.inviteLinkDraft) { takeLinkDraft() }
        .fileImporter(isPresented: $isChoosingQRImage, allowedContentTypes: [.image], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let text = try? QRCodeImageReader.read(from: url) else {
                problem = String(localized: "No QR code was found in that image.", comment: "Invitation sheet: the chosen image has no QR")
                return
            }
            code = text
        }
    }

    /// The server of an account here whose registration the broker refused; nil otherwise.
    private var refusedAccountServer: String? {
        model.account != nil && !model.serverURL.isEmpty ? model.serverURL : nil
    }

    private var server: String? {
        linkServer ?? refusedAccountServer
    }

    private func takeLinkDraft() {
        guard let link = model.inviteLinkDraft else { return }
        linkServer = link.serverURL
        code = link.code
        problem = nil
    }

    private func join() {
        guard !isJoining, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isJoining = true
        problem = nil
        Task { @MainActor in
            problem = await model.acceptInvite(code: code, linkServer: linkServer)
            isJoining = false
        }
    }
}
