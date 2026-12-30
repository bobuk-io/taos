//
//  TaoIOSSheets.swift
//  TaoSiOS
//
//  Sheets and the pages they became: Add Contacts, Share My Contact (a sheet and, inside Settings,
//  the My QR Code page), Account and Server Info.
//  Split out of TaoIOSContentView.swift (mechanical split, redesign step 0a-3).
//
//  Step I1 moved the Account and Server Info sheets into Settings as pages (I-SET-01…05 keep every
//  control, one room further in) and replaced the old `TaoIOSRosterSheet` bindings with the
//  environment's `dismiss`, because the root's sheet router is now `TaoIOSSheet`. Their content is
//  otherwise untouched; §4.5.1 / §4.6 / §4.16.1 rebuild them in step I6.
//
//  Step I5 added the "Send N items" confirmation of §5.2.3 (the twin of the Mac's §5.1.6 sheet).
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

/// Add Contact (design-spec §4.5.1). Step I6 rebuilt it:
/// * the QR doors **no longer dismiss the sheet** — the scanner and the two pickers open over it
///   through this sheet's own presenter host (§3.7), which is the UX-59 fix (I-QR-02 / I-CONT-02);
/// * a success closes the sheet and opens the imported chat, instead of leaving it open with the
///   result hidden in a status line nobody could see (I-CONT-02 **Changed**);
/// * a failure shows the message **inline in red** under the field, with an error haptic, next to
///   the toast (§4.5.1 "Failure", UX-04).
struct TaoIOSAddContactsSheet: View {
    @Bindable var model: TaoIOSModel
    @Environment(\.dismiss) private var dismiss

    @State private var errorText: String?
    @State private var isAdding = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        model.scanContactBundleQR()
                    } label: {
                        Label("Scan QR Code", systemImage: "qrcode.viewfinder")
                            // Fix round 1: inside a `Form` row SwiftUI resolves the automatic label
                            // style to title-only, so the glyph §4.5.1's wireframe draws vanished —
                            // and the same button on onboarding ④, which is not in a Form, kept it.
                            .labelStyle(.titleAndIcon)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, TaoUIMetrics.space[2])
                    }
                    .taoProminentButtonStyle()
                    .controlSize(.large)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                }

                Section {
                    HStack(spacing: TaoUIMetrics.space[4]) {
                        TextField(
                            String(localized: "Bundle URL or code", comment: "Add Contact field"),
                            text: $model.bundleDraft
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit { add() }

                        PasteButton(payloadType: String.self) { strings in
                            guard let value = strings.first?.trimmingCharacters(in: .whitespacesAndNewlines),
                                  !value.isEmpty else { return }
                            Task { @MainActor in
                                model.bundleDraft = value
                                errorText = nil
                            }
                        }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.capsule)
                        // §2.1: a non-text control needs 3:1. The system PasteButton's default tint
                        // draws a near-white clipboard on pale blue (1.50:1 measured), which next to
                        // a white field reads as a disabled placeholder (final audit).
                        .tint(TaoUIColor.accentFill)
                    }
                } header: {
                    Text(String(localized: "LINK OR CODE", comment: "Add Contact section"))
                } footer: {
                    if let errorText {
                        Text(errorText)
                            .foregroundStyle(TaoUIColor.draftLabel)
                    } else {
                        Text("Paste a link someone shared with you.")
                    }
                }

                Section(String(localized: "FROM A PICTURE", comment: "Add Contact section")) {
                    Button {
                        model.chooseContactBundleQRPhoto()
                    } label: {
                        Label("Choose QR from Photos", systemImage: "photo.on.rectangle")
                    }

                    Button {
                        model.chooseContactBundleQRFile()
                    } label: {
                        Label("Choose QR File…", systemImage: "folder")
                    }
                }
            }
            // Shorter than "Add Contact", which Russian and Ukrainian cut off between the two buttons.
            .navigationTitle(String(localized: "New Contact", comment: "Title of the Add Contact sheet, between Cancel and Add; keep it short"))
            .navigationBarTitleDisplayMode(.inline)
            .taoIOSDemoStage("addcontact-sheet")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isAdding {
                        ProgressView()
                    } else {
                        Button("Add") { add() }
                            .disabled(!model.canAddBundle)
                    }
                }
            }
            .onChange(of: model.bundleDraft) { errorText = nil }
        }
        // §4.21 "Host" / §3.7: while this sheet is up it is the topmost surface of its window, so it
        // hosts both the toast and the three presenters. That is what lets the scanner open **over**
        // it and come back to it, instead of replacing it (UX-59).
        .taoIOSToastHost(model: model, isTopmost: true)
        .taoQRPresenters(model: model, isTopmost: true)
        // A successful import navigates (spec §7.3 #1), and the sheet gets out of the way — from
        // whichever surface presented it, which is why it watches the event rather than a binding.
        .onChange(of: model.navigationEvent) { _, event in
            guard event != nil else { return }
            dismiss()
        }
    }

    private func add() {
        guard model.canAddBundle, !isAdding else { return }
        errorText = nil
        isAdding = true
        Task { @MainActor in
            let outcome = await model.addBundleFromDraft()
            isAdding = false
            // The model has already toasted and logged it; the sheet repeats it where the eye is.
            guard case let .failed(message) = outcome else { return }
            errorText = message
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }
}

/// The sheet wrapper; Settings pushes the same content as the "My QR Code" page, so there is one QR
/// screen, not two.
struct TaoIOSShareContactSheet: View {
    @Bindable var model: TaoIOSModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            TaoIOSShareContactContent(model: model)
                .navigationTitle("My QR Code")
                .navigationBarTitleDisplayMode(.inline)
                .taoIOSDemoStage("myqr-sheet")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        // §4.21 "Host": a sheet is its window's topmost surface, so the copy/share feedback of this
        // screen has somewhere to land.
        .taoIOSToastHost(model: model, isTopmost: true)
    }
}

/// My QR Code — Share My Contact (design-spec §4.6, I-SHARE-01).
///
/// Step I6 changes three things and keeps everything else: the name is the **profile** name rather
/// than `UIDevice.current.name` (G-14), the avatar is the real one instead of a generic glyph, and
/// **Share QR** was added (`ShareLink(item: Image…)`, which is also how a QR reaches Photos — UX-64).
/// The initial state is Loading, which is what removes the one-frame error flash M-SHARE-01 filed.
struct TaoIOSShareContactContent: View {
    @Bindable var model: TaoIOSModel

    @State private var didCopy = false

    var body: some View {
        Form {
            Section {
                // The order is the macOS twin's (`ShareContactView`) and it is what fixes the
                // M-SHARE-01 flash: `isCreatingContactShare` is still `false` on the **first** body
                // pass, because only `.task` starts the request — so a leading `isCreatingContactShare`
                // test fell through to the error card for one frame on every first open (fix round 3).
                // Loading is therefore the *last* branch: the failure card needs a failure to show.
                if let bundle = model.currentContactShareBundle {
                    card(bundle)
                        .listRowBackground(Color.clear)
                } else if let error = model.contactShareError, !model.isCreatingContactShare {
                    ContentUnavailableView(
                        "Contact Link Unavailable",
                        systemImage: "wifi.exclamationmark",
                        // The failure's own words, or the generic line when it carries none.
                        description: Text(
                            error.nilIfEmpty
                                ?? String(
                                    localized: "Connect to the server and try again.",
                                    comment: "My QR Code failure description with no error text"
                                )
                        )
                    )
                    .frame(maxWidth: .infinity)

                    Button("Try Again") {
                        Task { await model.prepareContactShare(force: true) }
                    }
                } else {
                    HStack {
                        Spacer()
                        ProgressView("Creating contact link…")
                        Spacer()
                    }
                    .padding(.vertical, 48)
                    .listRowBackground(Color.clear)
                }
            }

            if let bundle = model.currentContactShareBundle {
                Section {
                    ShareLink(
                        item: bundle.qrPayload,
                        subject: Text("My TaoS contact"),
                        message: Text("Add me on TaoS")
                    ) {
                        Label("Share Link", systemImage: "square.and.arrow.up")
                    }

                    if let image = TaoIOSQRCodeRenderer.image(from: bundle.qrPayload) {
                        // §4.6: sharing the **picture** is what puts a QR into Photos, Messages or a
                        // printout; iOS had no way to do either before (UX-64).
                        ShareLink(
                            item: Image(uiImage: image),
                            preview: SharePreview(
                                Text("My TaoS contact"),
                                image: Image(uiImage: image)
                            )
                        ) {
                            Label("Share QR", systemImage: "qrcode")
                        }
                    }

                    Button {
                        model.copyContactShareLink()
                        didCopy = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            didCopy = false
                        }
                    } label: {
                        // Class E (spec §4.21): a copy confirms **on the control**, for 2 s, and the
                        // catalogue string goes to the Activity log instead of adding toast traffic.
                        Label(
                            didCopy
                                ? String(localized: "Copied ✓", comment: "Copy confirmation on the control")
                                : String(localized: "Copy Link", comment: "My QR Code button"),
                            systemImage: didCopy ? "checkmark" : "doc.on.doc"
                        )
                    }
                }
            }
        }
        .task {
            await model.prepareContactShare()
        }
    }

    private func card(_ bundle: ContactBundleResponsePayload) -> some View {
        VStack(spacing: TaoUIMetrics.space[6]) {
            TaoUIAvatar(
                image: model.profileAvatar?.image.map(Image.init(uiImage:)),
                name: model.ownContactCardName,
                seed: model.account?.accountID ?? "",
                size: 64,
                accessibilityHidden: true
            )

            VStack(spacing: 2) {
                // §4.6's own chain, which stops at "TaoS Contact" — the short id is the line below,
                // so `ownDisplayName`'s id fallback would print it twice (fix round 2).
                Text(model.ownContactCardName)
                    .font(.title3.bold())
                Text(shortAccount(model.account?.accountID ?? ""))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            if let image = TaoIOSQRCodeRenderer.image(from: bundle.qrPayload) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 240, maxHeight: 240)
                    .padding(16)
                    .background(TaoUIColor.qrCard, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
                    .accessibilityLabel("My TaoS contact QR code")
                    .accessibilityIgnoresInvertColors()
            }

            Text("Ask a family member to scan this code in TaoS.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, TaoUIMetrics.space[5])
    }
}

/// The whole-row copy control of I-SET-01, kept. Step I6 added the class E confirmation of §4.21:
/// the row itself says "Copied ✓" for 2 s, because "Account ID copied." goes to the Activity log and
/// raises no toast.
struct TaoIOSCopyableAccountIDRow: View {
    var accountID: String?
    var copy: () -> Void

    @State private var didCopy = false

    var body: some View {
        Button {
            copy()
            didCopy = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                didCopy = false
            }
        } label: {
            HStack(spacing: 12) {
                Text("Account ID")
                    .foregroundStyle(.primary)
                Spacer(minLength: 16)
                if didCopy {
                    Text(String(localized: "Copied ✓", comment: "Copy confirmation on the control"))
                        .foregroundStyle(.secondary)
                } else {
                    Text(accountID ?? "-")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "doc.on.doc")
                        .foregroundStyle(.secondary)
                        .imageScale(.small)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(accountID == nil)
        .accessibilityLabel("Copy Account ID")
        .accessibilityValue(Text(accountID ?? "-"))
    }
}

/// Settings › Advanced › Server Info (spec §4.17). Today's sheet, pushed as a page (I-SET-05).
struct TaoIOSServerInfoPage: View {
    @Bindable var model: TaoIOSModel
    @State private var info: ServerInfoPayload?
    /// False while the signed counts cannot be read: the count rows show "—" (§4.17).
    @State private var countsKnown = true
    @State private var errorMessage = ""
    @State private var isLoading = false

    var body: some View {
        Form {
            Section("Connection") {
                LabeledContent("Server URL", value: model.serverURL)
                // §4.17 (iOS addition): the push status was shown **nowhere** before the redesign
                // (I-SET-05 PRESERVE names this row as the candidate home for it).
                LabeledContent(
                    String(localized: "Push Notifications", comment: "Server Info row"),
                    value: model.pushNotificationStatus.isEmpty
                        ? String(localized: "Not registered", comment: "Push status placeholder")
                        : model.pushNotificationStatus
                )
                if isLoading {
                    HStack {
                        ProgressView()
                        Text("Loading")
                            .foregroundStyle(.secondary)
                    }
                } else if !errorMessage.isEmpty {
                    Text(errorMessage)
                        .foregroundStyle(.secondary)
                }
            }

            if let info {
                Section("Version") {
                    LabeledContent("Server", value: info.name)
                    LabeledContent("Version", value: info.version)
                    LabeledContent("Protocol", value: info.protocolVersion)
                    LabeledContent("Server Time", value: serverTimeText(info.serverTime))
                }

                Section("Accounts and Devices") {
                    TaoIOSServerStatRow("Accounts", countsKnown ? info.stats.accountCount : nil)
                    TaoIOSServerStatRow("Devices", countsKnown ? info.stats.deviceCount : nil)
                    TaoIOSServerStatRow("Active Devices", countsKnown ? info.stats.activeDeviceCount : nil)
                    TaoIOSServerStatRow("Online Accounts", countsKnown ? info.stats.onlineAccountCount : nil)
                    TaoIOSServerStatRow("Online Devices", countsKnown ? info.stats.onlineDeviceCount : nil)
                    TaoIOSServerStatRow("Push Tokens", countsKnown ? info.stats.pushTokenCount : nil)
                }

                Section("Broker") {
                    TaoIOSServerStatRow("Subscriptions", countsKnown ? info.stats.subscriptionCount : nil)
                    TaoIOSServerStatRow("Requested", countsKnown ? info.stats.requestedSubscriptionCount : nil)
                    TaoIOSServerStatRow("Accepted", countsKnown ? info.stats.acceptedSubscriptionCount : nil)
                    TaoIOSServerStatRow("Revoked", countsKnown ? info.stats.revokedSubscriptionCount : nil)
                    TaoIOSServerStatRow("Stored Messages", countsKnown ? info.stats.messageCount : nil)
                    TaoIOSServerStatRow("Pending Deliveries", countsKnown ? info.stats.pendingDeliveryCount : nil)
                    TaoIOSServerStatRow("Contact Bundles", countsKnown ? info.stats.contactBundleCount : nil)
                }
            }
        }
        .navigationTitle("Server Info")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await load() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isLoading)
            }
        }
        // §4.17: keyed on the server URL, like the Mac's twin. iOS shows the URL read-only, so today
        // it can only change under the page from a transfer import or a snapshot reload — but the
        // bullet is stated for both platforms and the two should not drift (fix round 2).
        .task(id: model.serverURL) {
            await load()
        }
        // Every other Settings sub-page reports itself (`settings:myqr`, `settings:storage`, …);
        // this one never did, so `ios-F-serverinfo` could not be captured by `--expect` at all and
        // the matrix silently kept a stale frame (final audit).
        .taoIOSDemoStage("settings:serverinfo")
    }

    private func load() async {
        guard !isLoading else { return }
        // Demo and test launches never touch the network (this request bypasses the model's
        // helpers, so it needs its own guard). Always false on a normal launch.
        guard !TaoIOSLaunchEnvironment.isHermetic else {
            info = nil
            errorMessage = "Server info is unavailable in demo mode."
            return
        }
        isLoading = true
        errorMessage = ""
        do {
            // docs/protocol.md "Server stats": the counts from the signed route when it is listed.
            let loaded = try await TaoServerClient(serverURL: model.serverURL, scope: model.scope)
                .serverInfoWithStats(account: model.account, deviceID: model.deviceID)
            info = loaded.info
            countsKnown = loaded.countsKnown
        } catch {
            info = nil
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func serverTimeText(_ timestamp: Int) -> String {
        taoSentAtDate(timestamp)
            .formatted(date: .abbreviated, time: .standard)
    }
}

struct TaoIOSServerStatRow: View {
    let title: LocalizedStringKey
    /// nil: not known (the signed counts could not be read) — shown as "—".
    let value: Int?

    init(_ title: LocalizedStringKey, _ value: Int?) {
        self.title = title
        self.value = value
    }

    var body: some View {
        LabeledContent(title, value: value?.formatted() ?? "—")
    }
}

// MARK: - Forward to… (design-spec §4.4.1, §4.14.1 item 1a, G-21)

/// One message — or, from Contact Info's Share Contact… (§4.15), one contact to send as a card —
/// waiting for a chat. Held on the model rather than in a view, so "Forward…" works the same from the
/// timeline and from a thread, and so only one picker is ever up.
struct TaoIOSForwardRequest: Identifiable, Hashable {
    /// The message Forward… copies; nil when the request shares `sharedContact` or `incomingShare`.
    var message: TaoIOSChatMessage?
    /// The contact Share Contact… sends as a contact card (docs/protocol.md "Contact Cards").
    var sharedContact: TaoIOSContact?
    /// What another app shared to TaoS from the system share sheet (docs/client.md "Sharing into
    /// TaoS"): it goes into the chosen chat's composer rather than straight out.
    var incomingShare: TaoIOSIncomingShare?

    init(message: TaoIOSChatMessage) {
        self.message = message
    }

    init(sharing contact: TaoIOSContact) {
        sharedContact = contact
    }

    init(incoming share: TaoIOSIncomingShare) {
        incomingShare = share
    }

    var id: String {
        if let incomingShare { return "share-" + incomingShare.id }
        return message?.id.uuidString ?? "contact-" + (sharedContact?.accountID ?? "")
    }

    /// The picker's header line: what goes to the chat.
    var previewText: String {
        if let message { return message.previewText }
        if let incomingShare { return incomingShare.previewText }
        guard let sharedContact else { return "" }
        return String(
            localized: "Contact: \(sharedContact.displayName)",
            comment: "Preview of a contact card message with no text"
        )
    }
}

/// What the Share extension left in the App Group's inbox (docs/client.md "Sharing into TaoS"):
/// files, in the order they were shared, and the text and links that came with them.
struct TaoIOSIncomingShare: Identifiable, Hashable {
    struct File: Hashable {
        /// The name it is staged under.
        var name: String
        /// Its uniform type, as the sharing app said it.
        var type: String
        /// Where the extension left it, sealed, in the share's inbox directory.
        var url: URL
        /// What it is sealed under (`share/<uuid>/<name>`).
        var purpose: String
    }

    let id: String
    let files: [File]
    let text: String?

    init(_ share: TaoShareInbox.Share) {
        id = share.id
        files = share.manifest.files.map { File(name: $0.name, type: $0.type, url: share.url(of: $0), purpose: share.purpose(of: $0)) }
        text = share.manifest.text
    }

    init(id: String, files: [File], text: String?) {
        self.id = id
        self.files = files
        self.text = text
    }

    /// "Photo", "3 photos", "report.pdf"… and the text below it.
    var previewText: String {
        let types = files.map { UTType($0.type) }
        let photos = types.filter { $0?.conforms(to: .image) == true }.count
        let videos = types.filter { $0?.conforms(to: .movie) == true }.count
        let count = files.count
        let summary: String?
        if count == 0 {
            summary = nil
        } else if count == 1, photos == 1 {
            summary = String(localized: "Photo", comment: "Send to sheet: one shared photo")
        } else if count == 1, videos == 1 {
            summary = String(localized: "Video", comment: "Send to sheet: one shared video")
        } else if count == 1 {
            summary = files[0].name
        } else if photos == count {
            summary = String(localized: "\(count) photos", comment: "Send to sheet: several shared photos")
        } else if videos == count {
            summary = String(localized: "\(count) videos", comment: "Send to sheet: several shared videos")
        } else {
            summary = String(localized: "\(count) files", comment: "Send to sheet: several shared files of mixed kinds")
        }
        return [summary, text].compactMap { $0 }.joined(separator: "\n")
    }
}

// MARK: - Secret entry (tao-silence-secret-request)

/// A `tao-silence-secret-request` bubble the user tapped. Held on the model like
/// `TaoIOSForwardRequest`, because the tap comes from a lazy bubble row and only one sheet may be up.
struct TaoIOSSecretEntryRequest: Identifiable, Hashable {
    let id = UUID()
    var contactID: String
    var requestID: String
    var prompt: String
    var placeholder: String?
}

/// The sheet "Enter secret" opens: the requester's prompt and one SecureField. What is typed here
/// leaves the device only inside the encrypted response payload — the push preview is neutral, and
/// nothing is written to the local timeline or the snapshot.
struct TaoIOSSecretEntrySheet: View {
    let request: TaoIOSSecretEntryRequest
    /// docs/protocol.md "Account trust": the request came from a server-trusted bot, so Send asks
    /// first — the server's operator can read the secret.
    var serverReadsSecret = false
    /// docs/client.md "Secret requests": "Your answer goes to <name> (<short id>)", the app's words.
    var recipientLine: String? = nil
    let onSend: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var secret = ""
    @State private var isConfirmingServerReads = false
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(request.prompt)
                } footer: {
                    if let recipientLine {
                        Label(recipientLine, systemImage: "lock")
                    }
                }
                Section {
                    SecureField(
                        request.placeholder ?? String(
                            localized: "Secret",
                            comment: "Placeholder of the secret input sheet's field"
                        ),
                        text: $secret
                    )
                    .focused($isFieldFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }
            }
            .navigationTitle(String(
                localized: "Enter Secret",
                comment: "Title of the secret entry sheet"
            ))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel", comment: "Secret input sheet")) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Send", comment: "Secret input sheet")) {
                        if serverReadsSecret {
                            isConfirmingServerReads = true
                            return
                        }
                        onSend(secret)
                        dismiss()
                    }
                    .disabled(secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert(TaoServerTrustText.secretTitle, isPresented: $isConfirmingServerReads) {
                Button(String(localized: "Send", comment: "Secret to a server-trusted bot: send it anyway")) {
                    onSend(secret)
                    dismiss()
                }
                Button(String(localized: "Cancel", comment: "Secret to a server-trusted bot: keep it"), role: .cancel) {}
            } message: {
                Text(TaoServerTrustText.secretQuestion)
            }
        }
        .onAppear { isFieldFocused = true }
    }
}

/// The chat picker "Forward…" opens: the directory of §4.4 without its action rows, plus a line of
/// what is being forwarded. Tapping a row sends the copy right away — there is no second
/// confirmation, because the toast names the chat it went to.
struct TaoIOSForwardPicker: View {
    @Bindable var model: TaoIOSModel
    let request: TaoIOSForwardRequest
    /// `nil` means the user backed out; the caller maps that onto `cancelForward()`.
    let onFinish: (String?) -> Void

    @State private var searchText = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(request.previewText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                // Saved Messages and We are chats rather than contacts, so they lead (§4.4.1, §4.15).
                if !chats.isEmpty {
                    Section {
                        ForEach(chats) { contact in
                            row(contact)
                        }
                    }
                }
                // docs/group-chats.md §6.3: the groups this account may write to.
                if !groups.isEmpty {
                    Section(TaoGroupText.groups) {
                        ForEach(groups) { contact in
                            row(contact)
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
            .listStyle(.insetGrouped)
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(String(localized: "Search contacts", comment: "Directory search field"))
            )
            .overlay { emptyState }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel", comment: "Dismisses the Forward sheet")) {
                        onFinish(nil)
                    }
                }
            }
        }
    }

    private var title: Text {
        if request.incomingShare != nil {
            return Text(String(localized: "Send to", comment: "Title of the chat picker a share from another app opens"))
        }
        return request.sharedContact == nil
            ? Text("Forward to")
            : Text(String(localized: "Share Contact", comment: "Title of the chat picker Share Contact… opens"))
    }

    @ViewBuilder
    private var emptyState: some View {
        if chats.isEmpty, people.isEmpty, bots.isEmpty, groups.isEmpty {
            if searchQuery.isEmpty {
                ContentUnavailableView {
                    Text("No contacts yet")
                        .font(.headline)
                } description: {
                    Text("Add the people you want to talk to, or show them your QR code.")
                }
            } else {
                ContentUnavailableView.search(text: searchText)
            }
        }
    }

    private func row(_ contact: TaoIOSContact) -> some View {
        Button {
            onFinish(contact.id)
        } label: {
            HStack(spacing: 12) {
                TaoIOSContactAvatar(
                    contact: contact,
                    size: TaoUIMetrics.directoryAvatar,
                    isOnline: model.isContactOnline(contact.id),
                    accessibilityHidden: true
                )
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(contact.displayName)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if contact.isBot { TaoIOSKindBadge() }
                    }
                    // A chat that is no account (We) or this account's own has no id to tell apart.
                    if !contact.isSharedChat, contact.accountID != model.account?.accountID {
                        Text(shortAccount(contact.accountID))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(request.message != nil
            ? String(
                localized: "Forward to \(contact.displayName)",
                comment: "Accessibility label of a row in the Forward sheet"
            )
            : String(
                localized: "Send to \(contact.displayName)",
                comment: "Accessibility label of a row in the Share Contact sheet"
            )))
    }

    // MARK: Data

    private var searchQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The directory's own filter and order (§4.4): People first, then Bots, each by name.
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

    /// Saved Messages, then We while this account may write to it (design-spec §4.17.1).
    private var chats: [TaoIOSContact] {
        let own = model.contacts.filter { $0.accountID == model.account?.accountID }
        let we = model.canWriteToWe ? model.contacts.filter(\.isWe) : []
        let query = searchQuery
        return (own + we).filter { query.isEmpty || $0.displayName.localizedStandardContains(query) }
    }

    private var people: [TaoIOSContact] {
        // We is a chat, not a contact (design-spec §4.17.1), and Saved Messages leads with it; a
        // technical account is no contact (docs/client.md "Technical accounts").
        matching(model.listedContacts.filter { !$0.isBot && !$0.isSharedChat && $0.accountID != model.account?.accountID })
    }

    private var groups: [TaoIOSContact] {
        matching(model.contacts.filter { $0.isGroup && model.canWrite(to: $0.id) })
    }

    private var bots: [TaoIOSContact] {
        matching(model.listedContacts.filter(\.isBot))
    }
}
