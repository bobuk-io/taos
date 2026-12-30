//
//  TaoSettingsView.swift
//  TaoS
//
//  The Settings scene (design-spec §4.16.2) and the Server Info pane (§4.17).
//
//  Step M6 regroups the five pre-redesign tabs (General · Server · Audio · Identity · QR) into the
//  four rooms of §4.16.2 — **General · Audio · Account · Advanced** — without removing a single
//  setting (§4.16.3 is the map). Nothing about a setting's behaviour changes except the two the spec
//  names: the display name commits once instead of on every keystroke (M-SET-02 **Changed**, G-14),
//  and the global status line grows into Connection & Activity (M-SET-05 **Improved**, G-17).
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

/// The tab identifiers `@AppStorage("taos.settingsTab")` stores. The me-bar writes them before it
/// calls `openSettings()` (§3.5), so a click on the name lands on General and a click on the
/// connection line on Advanced.
enum TaoSettingsTab: String, CaseIterable {
    case general
    /// §2.10: Light / Dark / System and the colour theme.
    case appearance
    case audio
    case account
    case advanced
    /// docs/group-chats.md §6.4: the admin's every group.
    case groups
}

/// Settings › Groups (docs/group-chats.md §6.4): every group of the server; a click opens its Group
/// Info in management mode, New Group… makes another.
struct TaoGroupsSettings: View {
    @Bindable var model: TaoClientModel
    @State private var openGroup: TaoGroupSheetID?
    @State private var isCreating = false

    var body: some View {
        Form {
            Section {
                TaoGroupsSettingsList(host: model) { groupID in
                    openGroup = TaoGroupSheetID(groupID)
                }
            } header: {
                Text(TaoGroupText.groups)
            } footer: {
                Button(TaoGroupText.newGroup) { isCreating = true }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $openGroup) { item in
            TaoGroupInfoView(host: model, groupID: item.id) { openGroup = nil }
                .frame(width: 420, height: 600)
        }
        .sheet(isPresented: $isCreating) {
            TaoGroupMemberPicker(host: model, mode: .create)
        }
        .task { await model.refreshGroups() }
    }
}

struct TaoSettingsView: View {
    @Bindable var model: TaoClientModel
    /// Written by the me-bar and by "Edit Profile…" on the No Chat Selected state (§3.5, §4.7.7).
    @AppStorage("taos.settingsTab") private var selectedTab = TaoSettingsTab.general.rawValue
    /// The Settings window itself, which closes once the account is gone (§4.18.1).
    @State private var window: NSWindow?

    /// §4.16.2 "Window size": every tab is 600 wide and as tall as it needs, capped at 720 — past
    /// which the grouped `Form` scrolls rather than the window growing off the screen.
    static let width: CGFloat = 600
    static let maxHeight: CGFloat = 720

    var body: some View {
        TabView(selection: $selectedTab) {
            TaoSettingsTabHost { TaoGeneralSettings(model: model) }
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(TaoSettingsTab.general.rawValue)

            TaoSettingsTabHost { TaoAppearanceSettingsTab() }
                .tabItem { Label(TaoAppearanceText.appearance, systemImage: "paintpalette") }
                .tag(TaoSettingsTab.appearance.rawValue)

            TaoSettingsTabHost { TaoAudioSettings(model: model) }
                .tabItem { Label("Audio", systemImage: "speaker.wave.2") }
                .tag(TaoSettingsTab.audio.rawValue)

            TaoSettingsTabHost { TaoAccountSettings(model: model) }
                .tabItem { Label("Account", systemImage: "person.crop.circle") }
                .tag(TaoSettingsTab.account.rawValue)

            TaoSettingsTabHost { TaoAdvancedSettings(model: model) }
                .tabItem { Label("Advanced", systemImage: "slider.horizontal.3") }
                .tag(TaoSettingsTab.advanced.rawValue)

            if model.isGroupManager {
                TaoSettingsTabHost { TaoGroupsSettings(model: model) }
                    .tabItem { Label(TaoGroupText.groups, systemImage: "person.2") }
                    .tag(TaoSettingsTab.groups.rawValue)
            }
        }
        // §4.21: the Settings window is a hosting surface of its own — an avatar failure or a
        // transfer result raised here has to be visible here, not behind the main window.
        .taoToastHost(model: model)
        // §4.18.1: once the account is deleted, here or elsewhere, the main window's no-account
        // state is where the user goes on; Settings has nothing left to show for it.
        .background(TaoHostWindowReader { window = $0 })
        .onChange(of: model.leftAccount) { _, left in
            if left != nil { window?.close() }
        }
        // docs/client.md "Remote wipe": the erased screen fills the main window; nothing is left here.
        .onChange(of: model.wipeMarker) { _, marker in
            if marker != nil { window?.close() }
        }
    }
}

/// §4.16.2 "Window size": 600 wide and **as tall as the tab needs**, capped at 720 — past which this
/// scroll view takes over. The tab's own `Form` never scrolls (`scrollDisabled` + `fixedSize`), so
/// its height is its content's height and the window can follow it, where a `Form` left to itself
/// reports no intrinsic height at all and the window settles on AppKit's default.
private struct TaoSettingsTabHost<Content: View>: View {
    @ViewBuilder var content: Content
    @State private var contentHeight: CGFloat = TaoSettingsView.maxHeight

    var body: some View {
        ScrollView {
            content
                .scrollDisabled(true)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: TaoSettingsView.width)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    contentHeight = height
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        #if DEBUG
        // `-TaoSDemoStage focusEditorSettings` / `customColours`: a screenshot cannot scroll to the
        // Focus Editor section or to the custom colours' rows.
        .defaultScrollAnchor(Self.demoScrollAnchor)
        #endif
        .frame(
            width: TaoSettingsView.width,
            height: min(max(contentHeight, 1), TaoSettingsView.maxHeight)
        )
    }

    #if DEBUG
    private static var demoScrollAnchor: UnitPoint? {
        switch TaoClientLaunchEnvironment.current.demoOptions?.stage {
        case .focusEditorSettings: .bottom
        case .customColours: UnitPoint(x: 0.5, y: 0.42)
        default: nil
        }
    }
    #endif
}

// MARK: - Appearance (§2.10)

/// Light / Dark / System, custom colours and the theme grid; all apply at once and stay on this Mac.
private struct TaoAppearanceSettingsTab: View {
    var body: some View {
        Form {
            Section {
                TaoAppearanceModePicker()
                    .labelsHidden()
            } header: {
                Text(TaoAppearanceText.mode)
            }
            // §2.10 "Custom colours": between Mode and Theme.
            TaoCustomColoursSection()
            Section {
                TaoThemeGrid(minimumCardWidth: 160)
                    .padding(.vertical, TaoUIMetrics.space[2])
            } header: {
                Text(TaoAppearanceText.theme)
            } footer: {
                Text(TaoAppearanceText.footer)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            // docs/client-ui.md §4.10.1: the ⌘E editor's font, size and scheme (Mac only).
            TaoFocusEditorSettingsSection()
        }
        .formStyle(.grouped)
    }
}

// MARK: - General (§4.16.2)

private struct TaoGeneralSettings: View {
    @Bindable var model: TaoClientModel

    /// M-SET-02 **Changed** (UX-63): the field is local and commits on Return or focus loss through
    /// `commitProfile(name:)`, where the pre-redesign binding persisted and re-broadcast the profile
    /// on every keystroke behind an 800 ms debounce.
    @State private var nameDraft = ""
    @FocusState private var isNameFocused: Bool
    @State private var isDropTargeted = false

    var body: some View {
        Form {
            TaoFileVaultSettings(model: model)
            TaoFileCacheSettings(model: model)
            Section("Profile") {
                HStack(alignment: .top, spacing: TaoUIMetrics.space[5]) {
                    avatar
                    VStack(alignment: .leading, spacing: TaoUIMetrics.space[3]) {
                        HStack {
                            Button("Choose Photo or Video…") {
                                model.isChoosingProfileAvatar = true
                            }
                            .disabled(model.isPreparingProfileAvatarVideo)
                            Button("Remove Photo") {
                                model.clearProfileAvatar()
                            }
                            .disabled(model.profileAvatar == nil || model.isPreparingProfileAvatarVideo)
                        }
                        Text("Drag an image or a short video onto the picture to change it. A video loops silently, its first ten seconds at most.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                // §4.2 makes this the day-one path for fixing the auto-generated name, and a Form
                // row draws a bare right-aligned value with no box and no caret — it read as a
                // read-only row until it was clicked (final audit). Bordered, like every other
                // editable field in the app.
                TextField("Display name", text: $nameDraft)
                    .textFieldStyle(.roundedBorder)
                    .focused($isNameFocused)
                    .onSubmit { model.commitProfile(name: nameDraft) }
                    .onChange(of: isNameFocused) { _, focused in
                        // Focus loss is the second commit door of §4.16.2.
                        if !focused { model.commitProfile(name: nameDraft) }
                    }

                Button("Share Profile Now") {
                    Task { await model.broadcastProfileToRoster() }
                }
                .help("Send your name and photo to everyone in your roster")
            }

            TaoMessageTextSizeSection(model: model)
            TaoLinkPreviewSettingsSection { model.setAccountSetting($0, $1) }

            Section("Notifications") {
                LabeledContent("Status", value: model.notificationAuthorizationText)
                Button("Open Notification Settings…") {
                    TaoSystemSettings.open(TaoSystemSettings.notificationsURLString)
                }
            }

            TaoUpdateSettingsSection(updater: .shared)
        }
        .formStyle(.grouped)
        // M-SET-01 PRESERVE: each `fileImporter` sits on its own subview — two stacked on one view
        // silently break, and only the last one ever presents.
        .fileImporter(
            isPresented: $model.isChoosingProfileAvatar,
            allowedContentTypes: TaoClientModel.profileAvatarContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    model.attachProfileAvatar(from: url)
                }
            case .failure(let error):
                model.report(String(localized: "Avatar picker failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
            }
        }
        .task {
            nameDraft = model.displayName
            await model.refreshNotificationAuthorization()
        }
        // A name changed elsewhere (an account transfer) must not be overwritten by a stale draft.
        .onChange(of: model.displayName) { _, new in
            guard !isNameFocused else { return }
            nameDraft = new
        }
    }

    /// The 64 pt avatar of §4.16.2, which is also a drop target for an image or a movie file. A video
    /// avatar loops here, muted; a spinner covers it while a picked movie is being made into one.
    private var avatar: some View {
        TaoUIAvatar(
            image: model.profileAvatar?.image.map(Image.init(nsImage:)),
            name: model.displayName,
            seed: model.account?.accountID ?? model.displayName,
            size: 64,
            videoURL: model.profileAvatarVideoURL
        )
        .overlay {
            if model.isPreparingProfileAvatarVideo {
                Circle()
                    .fill(TaoUIColor.mediaOverlay)
                    .overlay { ProgressView().controlSize(.small).tint(.white) }
            }
        }
        .overlay {
            if isDropTargeted {
                Circle().strokeBorder(TaoUIColor.accentText, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
            model.loadDroppedFileURLs(from: providers, contactID: nil) { urls in
                guard let url = urls.first else { return }
                model.attachProfileAvatar(from: url)
            }
        }
        .accessibilityLabel(Text(String(
            localized: "Profile photo",
            comment: "Accessibility label of the Settings avatar"
        )))
    }
}

// MARK: - Audio (§4.16.2; M-SET-07 unchanged)

/// The message text size of the chats (per device). The preview is drawn with the bubble's own
/// markdown look, so what it shows is what the chats will show.
private struct TaoMessageTextSizeSection: View {
    @Bindable var model: TaoClientModel
    @AppStorage(TaoBubbleMarkdown.fontSizeKey) private var size = Double(TaoBubbleMarkdown.defaultFontSize)

    var body: some View {
        Section("Chats") {
            Picker("Message text size", selection: $size) {
                ForEach(TaoBubbleMarkdown.fontSizeOptions, id: \.self) { option in
                    Text(option == TaoBubbleMarkdown.defaultFontSize ? "\(Int(option)) pt (Default)" : "\(Int(option)) pt")
                        .tag(Double(option))
                }
            }
            Text("The quick brown fox jumps over the lazy dog.")
                .modifier(TaoBubbleMarkdown(isOutgoing: false))
                .environment(\.taoMessageFontSize, TaoBubbleMarkdown.clamped(size))
                .foregroundStyle(.secondary)
            // docs/client.md "Replies": what a double-click and the hover bar's reply button do
            // (kept on this device).
            Picker(selection: $model.replyMode) {
                ForEach(TaoReplies.Mode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            } label: {
                Text(TaoReplies.Mode.settingTitle)
                Text(TaoReplies.Mode.settingHint)
            }
        }
    }
}

private struct TaoAudioSettings: View {
    @Bindable var model: TaoClientModel

    var body: some View {
        Form {
            Section {
                Picker("Microphone", selection: $model.selectedAudioInputDeviceID) {
                    Text("System Default").tag("")
                    ForEach(model.audioInputDevices) { device in
                        Text(device.name).tag(device.id)
                    }
                }
                .onChange(of: model.selectedAudioInputDeviceID) {
                    model.persistSettings()
                }

                Picker("Speaker", selection: $model.selectedAudioOutputDeviceID) {
                    Text("System Default").tag("")
                    ForEach(model.audioOutputDevices) { device in
                        Text(device.name).tag(device.id)
                    }
                }
                .onChange(of: model.selectedAudioOutputDeviceID) {
                    model.persistSettings()
                }

                Picker("Speech language", selection: $model.speechRecognitionLocaleIdentifier) {
                    ForEach(model.speechRecognitionLocaleOptions) { option in
                        Text(option.displayName).tag(option.identifier)
                    }
                }
                // Don't re-assign the Picker's bound value in its own onChange — it breaks selection
                // on iOS (snaps back to the previous value), and the tags are all supported locale
                // identifiers already, so there's nothing to normalize (loadSnapshot/transcribe still
                // resolve). Kept consistent with the iOS client (M-SET-07 PRESERVE).
                .onChange(of: model.speechRecognitionLocaleIdentifier) {
                    model.persistSettings()
                }

                Button("Reload Audio Devices") {
                    model.refreshAudioDevices()
                }

                if model.isRecordingAudio {
                    Label("Recording", systemImage: "mic.fill")
                        .foregroundStyle(TaoUIColor.destructive)
                }
            } footer: {
                // docs/client.md "Calls": the call card switches the same two while talking.
                Text("The microphone and the speaker are used for calls and voice messages.")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Account (§4.16.2, §4.18)

private struct TaoAccountSettings: View {
    @Bindable var model: TaoClientModel

    var body: some View {
        Form {
            Section("Identity") {
                TaoCopyableAccountIDRow(accountID: model.account?.accountID) {
                    model.copyAccountID()
                }
                LabeledContent("Device ID", value: model.deviceID)
                LabeledContent("Signing key", value: model.account?.signingPublicKey ?? "-")
                LabeledContent("Encryption key", value: model.account?.encryptionPublicKey ?? "-")
                // G-16: the same fingerprint a contact compares against (§4.15).
                LabeledContent("Your key fingerprint") {
                    Text(model.ownKeyFingerprint ?? "-")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .multilineTextAlignment(.trailing)
                }

                HStack {
                    // M-SET-08: acts immediately, without a confirmation. Create New Account is gone
                    // (§4.22.1): a new account needs an invitation — Delete Account, then the first run.
                    Button("New Device ID") {
                        model.rotateDeviceID()
                    }
                }
            }

            if let host = model.accountsHost, host.hasSeveral {
                Section(TaoAccountsText.accounts) {
                    TaoAccountLocalNameField(host: host, model: model)
                    Text(TaoAccountsText.footer).font(.caption).foregroundStyle(.secondary)
                }
            }
            TaoAccountTransferSection(model: model)
            TaoAccountImportSection(model: model)
            // §4.22.6: DEVICES and BLOCKED, shown when the broker lists device-wipe / blocks.
            if model.supportsDeviceWipe {
                Section { } header: { Text(TaoSecurityStrings.devicesTitle).font(.headline) }
                TaoDevicesSections(host: model)
            }
            if model.supportsBlocks {
                Section { } header: { Text(TaoSecurityStrings.blockedTitle).font(.headline) }
                Section { TaoBlockedSections(host: model) }
            }
            if model.supportsSignOut {
                Section { TaoSignOutRow(model: model) }
            }
            TaoDeleteAccountSection(model: model)
        }
        .formStyle(.grouped)
    }
}

/// §4.18.1: the last section of the Account tab (docs/client.md "Deleting the account").
private struct TaoDeleteAccountSection: View {
    @Bindable var model: TaoClientModel
    @State private var isConfirming = false

    var body: some View {
        Section("Delete Account") {
            Text("Deletes this account from the server for good: your profile, your contacts, and the messages and files the server keeps. Every device using it is signed out.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Button(role: .destructive) {
                isConfirming = true
            } label: {
                // Inside a `Form` AppKit reddens nothing for `role: .destructive` (see Clear Local
                // History), so the label states its colour, and its disabled state, itself.
                if model.isDeletingAccount {
                    HStack(spacing: TaoUIMetrics.space[3]) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Deleting…")
                    }
                } else {
                    Text("Delete Account…")
                        .foregroundStyle(model.account == nil ? Color.secondary : TaoUIColor.destructive)
                }
            }
            .disabled(model.account == nil || model.isDeletingAccount)
        }
        .alert("Delete your account?", isPresented: $isConfirming) {
            Button("Delete Account", role: .destructive) {
                Task { await model.deleteAccount() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your account, your contacts and the messages and files the server keeps for it will be deleted, and every device using it will be signed out. This cannot be undone.")
        }
        .taoOwnerCheckWarning(model.ownerCheck, for: [.deleteAccount])
    }
}

/// §4.18 export half. Its own view so the QR card stays next to the warning.
private struct TaoAccountTransferSection: View {
    @Bindable var model: TaoClientModel

    var body: some View {
        Section("Transfer to Another Device") {
            // docs/protocol.md "Account transfer v2": on a broker with `transfer-v2` the code is an
            // invitation with no keys in it, so the warning about keys is not shown there.
            if !model.serverCapabilities.contains(TaoTransferV2.capability) {
                Label(
                    "Export this account as a QR code without a password. Anyone who scans it can copy this TaoS account.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .foregroundStyle(.secondary)
                .labelStyle(TaoWarningLabelStyle())
            }

            // No "Save QR…": the code carries the account's private keys and is never written to a
            // file. Export asks the Mac's owner first.
            Button("Export Account QR") {
                Task { await model.createTransferQR() }
            }
            .disabled(model.account == nil || model.transferV2.isStartingOffer)

            if let image = QRCodeRenderer.image(from: model.transferV2.offerLink) {
                // docs/protocol.md "Account transfer v2": the invitation, on the same white card.
                TaoQRCard(image: image, size: 220)
                    .accessibilityLabel(Text(String(
                        localized: "Account transfer QR code",
                        comment: "Accessibility label of the account transfer QR"
                    )))
                    .frame(maxWidth: .infinity, alignment: .center)
                if let line = model.transferV2.offerStatusLine {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(line)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                Text(String(localized: "Scan this code with TaoS on your new device.", comment: "transfer_v2_scan_hint: under the v2 transfer QR"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                Button(String(localized: "Copy Link", comment: "transfer_v2_copy_link: copies the v2 transfer link")) {
                    model.copyTransferLink()
                }
                .frame(maxWidth: .infinity, alignment: .center)
            } else if let image = QRCodeRenderer.image(from: model.transferQRPayload) {
                // §4.18 (new): the QR sits on a white card, and it has a label to read out.
                TaoQRCard(image: image, size: 220)
                    .accessibilityLabel(Text(String(
                        localized: "Account transfer QR code",
                        comment: "Accessibility label of the account transfer QR"
                    )))
                    .frame(maxWidth: .infinity, alignment: .center)

                // docs/protocol.md "Account Transfer QR": it is hidden when its ten minutes are up.
                Text(String(
                    localized: "This QR works for ten minutes, then it is hidden. Export again for a new one.",
                    comment: "Under the account transfer QR"
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        // A Mac that slept past the ten minutes hides the QR before it is seen again.
        .onAppear { model.hideExpiredTransferQR() }
        // docs/protocol.md "Account transfer v2": leaving the transfer screen cancels the rendezvous.
        .onDisappear { model.transferV2.cancelOffer() }
        .taoTransferV2Question(model.transferV2)
        .taoOwnerCheckWarning(model.ownerCheck, for: [.showTransferQR])
    }
}

extension View {
    /// docs/protocol.md "Account Transfer QR" ("Confirmation"): the question before a transfer link or
    /// QR changes the account, its keys or its server on this Mac, or sets up the account of a link
    /// opened with none here — Replace (or Continue) and Cancel — asked in the window it came from:
    /// the main window for an opened link, Settings for a QR read there.
    func taoAccountReplacementAlert(model: TaoClientModel, origin: TaoAccountReplacementRequest.Origin) -> some View {
        let request = model.pendingAccountReplacement.flatMap { $0.origin == origin ? $0 : nil }
        return alert(
            request?.title ?? "",
            isPresented: Binding(
                get: { model.pendingAccountReplacement?.origin == origin },
                set: { isPresented in
                    if !isPresented, model.pendingAccountReplacement?.origin == origin {
                        model.cancelAccountReplacement()
                    }
                }
            ),
            presenting: request
        ) { request in
            if request.question.isReplacement {
                Button(String(localized: "Replace", comment: "Replaces the account on this device with the transferred one"), role: .destructive) {
                    model.confirmAccountReplacement()
                }
            } else {
                Button(String(localized: "Continue", comment: "Imports the transferred account after the question")) {
                    model.confirmAccountReplacement()
                }
            }
            Button(String(localized: "Cancel", comment: "Keeps the account on this device"), role: .cancel) {
                model.cancelAccountReplacement()
            }
        } message: { request in
            Text(request.message)
        }
    }
}

/// §4.18 import half — **its own subview**, because its `fileImporter` may not share a view with the
/// avatar importer of the General tab (M-SET-01 PRESERVE).
private struct TaoAccountImportSection: View {
    @Bindable var model: TaoClientModel
    @State private var selectedQRImportPhotoItem: PhotosPickerItem?

    var body: some View {
        Section("Use an Existing Account") {
            Text("The account is added to this device, next to the one you have here.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                PhotosPicker(selection: $selectedQRImportPhotoItem, matching: .images) {
                    Label("Import Account QR from Photos…", systemImage: "photo.on.rectangle")
                }

                Button {
                    model.isChoosingQRImportImage = true
                } label: {
                    Label("Import Account QR File…", systemImage: "folder")
                }
            }

            // §4.22.1 / docs/protocol.md "Account transfer v2": a Mac has no camera to scan with, so
            // the other device's link can be pasted here.
            HStack {
                TextField(
                    String(localized: "Transfer link", comment: "transfer_v2_link_field: Settings › Account, a pasted taos://link-device link"),
                    text: $transferLink
                )
                .textFieldStyle(.roundedBorder)
                .onSubmit(useLink)
                Button(String(localized: "Use Link", comment: "transfer_v2_use_link: imports from the pasted transfer link"), action: useLink)
                    .disabled(transferLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .fileImporter(
            isPresented: $model.isChoosingQRImportImage,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    model.readQRImportImage(from: url)
                }
            case .failure(let error):
                model.report(String(localized: "QR image picker failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
            }
        }
        .onChange(of: selectedQRImportPhotoItem) {
            guard let selectedQRImportPhotoItem else { return }
            Task {
                await model.readQRImportPhoto(selectedQRImportPhotoItem)
                await MainActor.run {
                    // M-SET-10 PRESERVE: reset, so the same photo can be picked twice.
                    self.selectedQRImportPhotoItem = nil
                }
            }
        }
        // A QR read here that would replace the account on this Mac asks first, in this window.
        .taoAccountReplacementAlert(model: model, origin: .settings)
        // A v2 code read or pasted here: its code and the wait, in this window.
        .taoTransferV2JoinSheet(model.transferV2, place: .settings)
    }

    @State private var transferLink = ""

    private func useLink() {
        let text = transferLink
        transferLink = ""
        model.useTransferLink(text)
    }
}

// MARK: - Advanced (§4.16.2, §4.17, §4.21)

private struct TaoAdvancedSettings: View {
    @Bindable var model: TaoClientModel
    @State private var isConfirmingClearHistory = false

    var body: some View {
        Form {
            Section("Server") {
                // §4.22.1: read-only — the server comes from an invitation or a transfer and follows
                // the broker's public_url (docs/client.md "The server's address").
                LabeledContent(String(localized: "Server: \(TaoServerAddress.displayHost(model.serverURL))", comment: "Settings › Advanced: the server, read-only")) {
                    Button {
                        model.copy(model.serverURL)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help(model.serverURL)
                    .accessibilityLabel(String(localized: "Copy Server Address", comment: "Settings › Advanced: copy the server address"))
                    .disabled(model.serverURL.isEmpty)
                }

                TextField("Device label", text: $model.deviceLabel)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: model.deviceLabel) {
                        model.persistSettings()
                    }

                HStack {
                    Button("Register Account") {
                        Task { await model.registerAccountOnServer() }
                    }
                    Button("Register Device") {
                        Task { await model.registerDeviceOnServer() }
                    }
                }
            }

            TaoServerInfoSettingsView(model: model)

            Section("Storage") {
                LabeledContent("Cached messages", value: model.localHistoryMessageCount.formatted())
                Button(role: .destructive) {
                    isConfirmingClearHistory = true
                } label: {
                    // Step F (the twin of I6 fix round 2 item 3): inside a `Form` AppKit gives a
                    // `role: .destructive` button the ordinary bordered chrome and reddens
                    // **nothing** — so this row read as an ordinary action while Contact Info's
                    // "Remove Contact…" is red throughout (`TaoContactInfo.removeContact`). The
                    // label states the colour itself, and states the disabled case itself too: an
                    // explicit foreground style is not dimmed by `.disabled` the way an inherited
                    // one is. Same reasoning, same two colours, as the iOS twin.
                    Label("Clear Local History…", systemImage: "trash")
                        .foregroundStyle(model.hasLocalHistory ? TaoUIColor.destructive : Color.secondary)
                }
                .disabled(!model.hasLocalHistory)
            }

            TaoConnectionActivitySection(model: model)
        }
        .formStyle(.grouped)
        .confirmationDialog(
            "Clear local history?",
            isPresented: $isConfirmingClearHistory
        ) {
            Button("Clear Local History", role: .destructive) {
                model.clearLocalHistory()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes cached messages on this Mac. Server history is not deleted.")
        }
    }
}

/// §4.21 / M-SET-05 **Improved**: the room the pre-redesign status line moved into — the current
/// status, how far the startup sync has got, the push status, and the Activity log with Copy All.
private struct TaoConnectionActivitySection: View {
    @Bindable var model: TaoClientModel
    @ObservedObject private var activity: TaoActivityLog

    init(model: TaoClientModel) {
        self.model = model
        self.activity = model.activity
    }

    private var connection: TaoConnectionState {
        TaoConnectionState.resolve(
            isOnline: model.isClientOnline,
            isSyncing: model.syncPhase.isSyncing,
            reconnectIn: model.clientReconnectDelaySeconds
        )
    }

    var body: some View {
        Section("Connection & Activity") {
            LabeledContent("Status") {
                HStack(spacing: TaoUIMetrics.space[2]) {
                    TaoConnectionDot(state: connection)
                    Text(model.status.isEmpty ? connection.text : model.status)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .multilineTextAlignment(.trailing)
                }
            }
            LabeledContent("Sync", value: syncPhaseText)
            LabeledContent("Push", value: model.pushNotificationStatus.isEmpty
                ? String(localized: "Not registered yet", comment: "Push row with no push status yet")
                : model.pushNotificationStatus)

            LabeledContent("Activity") {
                Button {
                    model.copy(activity.joined())
                } label: {
                    Label("Copy All", systemImage: "doc.on.doc")
                }
                .disabled(activity.entries.isEmpty)
            }

            // Newest first, selectable (§4.21). A ring of 100 lines is short enough to draw whole.
            ScrollView {
                VStack(alignment: .leading, spacing: TaoUIMetrics.space[1]) {
                    ForEach(activity.entries) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: TaoUIMetrics.space[3]) {
                            Text(entry.date.formatted(date: .omitted, time: .standard))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            Text(entry.text)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 150)
            .accessibilityLabel(Text(String(
                localized: "Activity log",
                comment: "Accessibility label of the Settings activity list"
            )))
        }
    }

    private var syncPhaseText: String {
        switch model.syncPhase {
        case .starting:
            return String(localized: "Starting", comment: "Sync phase row in Settings")
        case .syncingContacts:
            return String(localized: "Syncing contacts", comment: "Sync phase row in Settings")
        case .syncingHistory:
            return String(localized: "Syncing history", comment: "Sync phase row in Settings")
        case .preparingNotifications:
            return String(localized: "Preparing notifications", comment: "Sync phase row in Settings")
        case .ready:
            return String(localized: "Ready", comment: "Sync phase row in Settings")
        }
    }
}

// MARK: - Shared leaves

/// The white QR card of §4.6 / §4.18: a quiet zone, radius 20, a soft shadow — and always white, in
/// both appearances, because a QR is only scannable dark-on-light.
struct TaoQRCard: View {
    let image: NSImage
    let size: CGFloat

    var body: some View {
        Image(nsImage: image)
            .interpolation(.none)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .padding(16)
            .background(.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.08), radius: 12)
            // §6.1 Smart Invert: a QR is only scannable dark-on-light, so it opts out of inversion.
            .accessibilityIgnoresInvertColors()
    }
}

/// The ⚠ warning of §4.18: the triangle keeps its own colour, the text stays readable.
private struct TaoWarningLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: TaoUIMetrics.space[3]) {
            configuration.icon
                .foregroundStyle(TaoUIColor.connecting)
                .accessibilityHidden(true)
            configuration.title
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct TaoCopyableAccountIDRow: View {
    var accountID: String?
    var copy: () -> Void

    var body: some View {
        // §4.21 class E: "Account ID copied." goes to the Activity log and the control says so
        // itself for two seconds. The whole row is the button (M-SET-08 PRESERVE).
        TaoCopyButton(action: copy) { didCopy in
            HStack(spacing: 12) {
                Text("Account ID")
                Spacer(minLength: 16)
                Text(accountID ?? "-")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if didCopy {
                    Text(TaoCopyButton<EmptyView>.copiedTitle)
                        .font(.caption)
                        .foregroundStyle(TaoUIColor.online)
                } else {
                    Image(systemName: "doc.on.doc")
                        .foregroundStyle(.secondary)
                        .imageScale(.small)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(accountID == nil)
        .help(accountID == nil ? "No account ID to copy" : "Copy Account ID")
        .accessibilityLabel("Copy Account ID")
    }
}

/// §4.17: content and behaviour unchanged, re-homed into Advanced as a section of that tab's Form.
struct TaoServerInfoSettingsView: View {
    @Bindable var model: TaoClientModel
    @State private var info: ServerInfoPayload?
    /// False while the signed counts cannot be read: the count rows show "—" (§4.17).
    @State private var countsKnown = true
    @State private var errorMessage = ""
    @State private var isLoading = false

    var body: some View {
        Group {
            Section {
                LabeledContent("Server URL", value: model.serverURL)
                HStack {
                    Button {
                        Task { await load() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(isLoading)

                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else if !errorMessage.isEmpty {
                        Text(errorMessage)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            } header: {
                Text("Server Info")
            }

            if let info {
                Section("Version") {
                    LabeledContent("Server", value: info.name)
                    LabeledContent("Version", value: info.version)
                    LabeledContent("Protocol", value: info.protocolVersion)
                    LabeledContent("Server Time", value: serverTimeText(info.serverTime))
                }

                Section("Accounts and Devices") {
                    TaoServerInfoRow("Accounts", countsKnown ? info.stats.accountCount : nil)
                    TaoServerInfoRow("Devices", countsKnown ? info.stats.deviceCount : nil)
                    TaoServerInfoRow("Active Devices", countsKnown ? info.stats.activeDeviceCount : nil)
                    TaoServerInfoRow("Online Accounts", countsKnown ? info.stats.onlineAccountCount : nil)
                    TaoServerInfoRow("Online Devices", countsKnown ? info.stats.onlineDeviceCount : nil)
                    TaoServerInfoRow("Push Tokens", countsKnown ? info.stats.pushTokenCount : nil)
                }

                Section("Broker") {
                    TaoServerInfoRow("Subscriptions", countsKnown ? info.stats.subscriptionCount : nil)
                    TaoServerInfoRow("Requested", countsKnown ? info.stats.requestedSubscriptionCount : nil)
                    TaoServerInfoRow("Accepted", countsKnown ? info.stats.acceptedSubscriptionCount : nil)
                    TaoServerInfoRow("Revoked", countsKnown ? info.stats.revokedSubscriptionCount : nil)
                    TaoServerInfoRow("Stored Messages", countsKnown ? info.stats.messageCount : nil)
                    TaoServerInfoRow("Pending Deliveries", countsKnown ? info.stats.pendingDeliveryCount : nil)
                    TaoServerInfoRow("Contact Bundles", countsKnown ? info.stats.contactBundleCount : nil)
                }
            }
        }
        .task(id: model.serverURL) {
            await load()
        }
    }

    private func load() async {
        guard !isLoading else { return }
        // This view builds its own client, so it skips the model's request guards. Hermetic
        // launches (demo mode, the test host) never contact a server, whatever the URL says.
        if let message = model.networkDisabledMessage {
            info = nil
            errorMessage = message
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

struct TaoServerInfoRow: View {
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
