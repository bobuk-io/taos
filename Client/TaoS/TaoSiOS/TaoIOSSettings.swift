//
//  TaoIOSSettings.swift
//  TaoSiOS
//
//  Settings (design-spec §4.16.1): the iPhone Settings tab root and the iPad me-bar sheet, over the
//  model-owned `settingsPath` (G-29), plus the pages §4.16.1 / §4.18 push.
//
//  Step I1 built the minimal set the day-one rooms needed (My QR Code, Account, Server Info,
//  Connection & Activity). Step I6 completes §4.16.1: the profile row and Edit Profile (G-14), the
//  Audio section, the read-only Notifications state, the Account rows inline with Your Key
//  Fingerprint / Transfer to Another Device / Use an Existing Account…, and Advanced › Storage. The
//  three "step aside, wait 350 ms, present" hand-overs of I1 are gone from this file: the iPad sheet
//  now presents Add Contact as its **own** sheet (§3.7's one-host rule is kept by `childSheet`).
//

import PhotosUI
import SwiftUI
import UIKit
import UserNotifications

struct TaoIOSSettingsRoot: View {
    @AppStorage(TaoIOSMessageTextSize.key) private var messageTextSize = 0
    @Bindable var model: TaoIOSModel
    @Binding var activeSheet: TaoIOSSheet?
    /// iPad presents Settings as a sheet and needs a Done button; the iPhone tab does not.
    let isSheet: Bool

    /// A sheet this surface presents itself. Only the iPad sheet uses it: presenting Add Contact from
    /// the window root while Settings **is** the root's sheet used to need a dismissal and a 350 ms
    /// wait (I1). A sheet of its own has no hand-over to lose. On iPhone, Settings is a tab and the
    /// window root presents as it always did.
    @State private var childSheet: TaoIOSSheet?
    /// §4.18.1: Delete Account asks first.
    @State private var isConfirmingDeleteAccount = false
    /// The iPad's Accounts, over the Settings sheet; the iPhone's is the root's.
    @State private var isShowingAccounts = false

    /// The anchor `-TaoSDemoStage settingsBottom` scrolls to.
    private static let footerID = "tao-settings-footer"

    /// §3.7: exactly one presenter host per window is live. This one is live while Settings is the
    /// topmost surface and is not itself presenting something.
    private var isTopmost: Bool {
        (isSheet || activeSheet == nil) && childSheet == nil && !isShowingAccounts
    }

    var body: some View {
        NavigationStack(path: settingsPathBinding) {
            ScrollViewReader { scroll in
            Form {
                // §2.10: a theme's card colour on every row (the house theme keeps the system's).
                Group {
                Section {
                    profileRow
                    accountsRow
                    NavigationLink(value: TaoIOSSettingsDestination.myQRCode) {
                        Label(
                            String(localized: "My QR Code", comment: "Settings row"),
                            systemImage: "qrcode"
                        )
                    }
                    // A row of the same section reads as the same kind of control: primary label and
                    // icon, like the "My QR Code" link above it (spec §4.16.1's wireframe draws both
                    // as plain rows). Only the chevron tells them apart — this one presents the Add
                    // Contact sheet, the other pushes a page.
                    Button {
                        present(.addContact)
                    } label: {
                        HStack {
                            Label(
                                String(localized: "Add Contact", comment: "Settings row"),
                                systemImage: "person.badge.plus"
                            )
                            Spacer(minLength: 8)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                appearanceSection
                chatsSection
                TaoLinkPreviewSettingsSection { model.setAccountSetting($0, $1) }
                TaoFileVaultSettings(model: model)
                TaoFileCacheSettings(model: model)
                audioSection
                notificationsSection
                // §4.22.6: between NOTIFICATIONS and ACCOUNT; Devices and Blocked only when the
                // broker lists device-wipe / blocks.
                TaoIOSPrivacySettingsSection(
                    showsDevices: model.supportsDeviceWipe,
                    showsBlocked: model.supportsBlocks,
                    blockedCount: model.blockedAccountIDs.count
                )
                Section {
                    TaoIOSShareSuggestionsToggle()
                } footer: {
                    Text(TaoIOSShareSuggestionsToggle.footer)
                }

                Section(String(localized: "ACCOUNT", comment: "Settings section")) {
                    accountRows
                }
                deleteAccountSection

                // docs/group-chats.md §6.4: the admin's groups.
                if model.isGroupManager {
                    Section {
                        NavigationLink(value: TaoIOSSettingsDestination.groups) {
                            Label(TaoGroupText.groups, systemImage: "person.2")
                        }
                    }
                }

                Section(String(localized: "ADVANCED", comment: "Settings section")) {
                    NavigationLink(value: TaoIOSSettingsDestination.serverInfo) {
                        Label(
                            String(localized: "Server Info", comment: "Settings row"),
                            systemImage: "gearshape.2"
                        )
                    }
                    NavigationLink(value: TaoIOSSettingsDestination.connection) {
                        Label(
                            String(localized: "Connection & Activity", comment: "Settings row"),
                            systemImage: "antenna.radiowaves.left.and.right"
                        )
                    }
                    NavigationLink(value: TaoIOSSettingsDestination.storage) {
                        Label(
                            String(localized: "Storage", comment: "Settings row"),
                            systemImage: "internaldrive"
                        )
                    }
                }

                Section {
                    footer
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                        .id(Self.footerID)
                }
                }
                .taoThemedRowBackground()
            }
            .scrollContentBackground(.hidden)
            .background(TaoUIColor.chatBackground)
            #if DEBUG
            // `-TaoSDemoStage settingsBottom`: §4.16.1 is one page in the wireframe and two screens
            // on an iPhone, so Advanced and the ensō footer need a shot that reaches them.
            .taoIOSDemoSettingsBottom { scroll.scrollTo(Self.footerID, anchor: .bottom) }
            #endif
            }
            .navigationTitle(Text("Settings"))
            .navigationBarTitleDisplayMode(.large)
            .taoIOSDemoStage("settings")
            #if DEBUG
            // `-TaoSDemoRoute settings:addcontact` presses the Add Contact row once this root is on
            // screen, so the hand-over below is evidenced by a shot instead of asserted.
            .taoIOSDemoSettingsFollowUp { present($0) }
            #endif
            .navigationDestination(for: TaoIOSSettingsDestination.self) { destination in
                page(for: destination)
            }
            .toolbar { doneItem }
        }
        .task {
            // The Notifications row is read-only state, so it is read when the room opens and when
            // the app comes back from the system Settings the row links to.
            model.refreshNotificationAuthorization()
        }
        .sheet(isPresented: $isShowingAccounts) {
            if let host = model.accountsHost { TaoIOSAccountsSheet(host: host) }
        }
        .sheet(item: $childSheet) { sheet in
            TaoIOSSettingsChildSheet(model: model, sheet: sheet)
        }
        .taoIOSToastHost(model: model, isTopmost: isTopmost)
        // §3.7: while Settings is the iPad sheet it is the topmost host, so the account-transfer
        // scanner and pickers open from here instead of from a root that is behind it.
        .taoQRPresenters(model: model, isTopmost: isSheet && childSheet == nil)
    }

    private var settingsPathBinding: Binding<[TaoIOSSettingsDestination]> {
        Binding(get: { model.settingsPath }, set: { model.setSettingsPath($0) })
    }

    /// §4.16.1: **Done** on the iPad sheet, nothing on the iPhone tab. A pushed page declares its own
    /// toolbar and therefore **replaces** the root's, so this is applied to the pages as well (fix
    /// round 2): a pushed page that shows only the back chevron leaves the interactive swipe as the
    /// single door out of the sheet, which is the "one door per action is never the only door" rule.
    @ToolbarContentBuilder
    private var doneItem: some ToolbarContent {
        if isSheet {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { activeSheet = nil }
            }
        }
    }

    /// On iPad, Settings is itself the root's sheet: it presents its own (§3.7's host rule is kept by
    /// `childSheet`, which turns this surface's presenters off while the child is up). On iPhone,
    /// Settings is a tab and the window root owns the sheet, which also turns the root's own
    /// presenters off — so exactly one host is live either way.
    private func present(_ sheet: TaoIOSSheet) {
        if isSheet {
            childSheet = sheet
        } else {
            activeSheet = sheet
        }
    }

    // MARK: Rows

    /// §4.16.1: the profile card — avatar, the account's own name, and what the page behind it does.
    private var profileRow: some View {
        NavigationLink(value: TaoIOSSettingsDestination.profile) {
            HStack(spacing: TaoUIMetrics.space[6]) {
                TaoUIAvatar(
                    image: model.profileAvatar?.image.map(Image.init(uiImage:)),
                    name: model.ownDisplayName,
                    seed: model.account?.accountID ?? "",
                    size: 60,
                    accessibilityHidden: true
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.ownDisplayName)
                        .font(.headline)
                        .lineLimit(1)
                    Text("Edit name and photo")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, TaoUIMetrics.space[2])
        }
        .accessibilityLabel(Text(String(
            localized: "\(model.ownDisplayName), edit name and photo",
            comment: "Accessibility label of the Settings profile row"
        )))
    }

    /// docs/client-ui.md "Accounts": the switcher, or Add Account while there is one.
    @ViewBuilder
    private var accountsRow: some View {
        if let host = model.accountsHost {
            Button {
                if isSheet { isShowingAccounts = true } else { host.isSwitcherShown = true }
            } label: {
                HStack {
                    Label(TaoAccountsText.accounts, systemImage: "person.2")
                    Spacer(minLength: 8)
                    if host.hasSeveral {
                        Text(host.models.count, format: .number).foregroundStyle(.secondary)
                        if host.hasUnreadElsewhere {
                            Circle().fill(TaoUIColor.accentFill).frame(width: 9, height: 9).accessibilityHidden(true)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    /// §2.10: Light / Dark / System right here; custom colours and the theme grid one push away.
    private var appearanceSection: some View {
        Section {
            TaoAppearanceModePicker()
                .labelsHidden()
            NavigationLink(value: TaoIOSSettingsDestination.customColours) {
                LabeledContent {
                    Text(TaoThemeStore.shared.isCustomOn ? TaoCustomColoursText.on : TaoCustomColoursText.off)
                } label: {
                    Label(TaoCustomColoursText.title, systemImage: "eyedropper.halffull")
                }
            }
            NavigationLink(value: TaoIOSSettingsDestination.appearance) {
                LabeledContent {
                    Text(verbatim: TaoIOSAppearancePage.currentThemeName)
                } label: {
                    Label(TaoAppearanceText.theme, systemImage: "paintpalette")
                }
            }
        } header: {
            Text(TaoAppearanceText.appearance)
        }
    }

    /// I-SET-02 kept, re-homed: the same picker, the same label, the same footnote — in a section
    /// named **Audio**, like the Mac tab that holds it (principle 9; it was "Voice Transcription").
    /// The chats' text size (per device). "System" keeps following Dynamic Type.
    private var chatsSection: some View {
        Section(String(localized: "CHATS", comment: "Settings section")) {
            Picker(
                String(localized: "Message text size", comment: "Settings row"),
                selection: $messageTextSize
            ) {
                ForEach(0...TaoIOSMessageTextSize.options.count, id: \.self) { value in
                    Text(TaoIOSMessageTextSize.label(for: value)).tag(value)
                }
            }
            .pickerStyle(.navigationLink)
            Text("The quick brown fox jumps over the lazy dog.")
                .font(.body)
                .foregroundStyle(.secondary)
                .modifier(TaoIOSMessageTextSizeModifier())
            // docs/client.md "Replies": what the swipe does (kept on this device).
            Picker(selection: $model.replyMode) {
                ForEach(TaoReplies.Mode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(TaoReplies.Mode.settingTitle)
                    Text(TaoReplies.Mode.settingHint)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .pickerStyle(.navigationLink)
        }
    }

    private var audioSection: some View {
        Section(String(localized: "AUDIO", comment: "Settings section")) {
            Picker("Speech language", selection: $model.speechRecognitionLocaleIdentifier) {
                ForEach(model.speechRecognitionLocaleOptions) { option in
                    Text(option.displayName).tag(option.identifier)
                }
            }
            .pickerStyle(.navigationLink)
            // Do NOT re-assign the selection here. Writing a Picker's own bound value back inside its
            // onChange makes the iOS picker snap back to the previous value (it looked like it always
            // reverted to the default). Every tag already comes from SFSpeechRecognizer.supportedLocales(),
            // so there is nothing to normalize at selection time — loadSnapshot() and transcribe(...)
            // still resolve the value.
            .onChange(of: model.speechRecognitionLocaleIdentifier) {
                model.persistSettings()
            }
            Text("Language used to transcribe voice notes on this device before sending.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    /// §4.16.1: read-only authorization state; the tap opens the app's page in system Settings.
    /// Below it "Hide message text in notifications" (docs/client.md "Notifications").
    private var notificationsSection: some View {
        Section {
            Button {
                guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
                UIApplication.shared.open(url)
            } label: {
                HStack {
                    Text("Notifications")
                        .foregroundStyle(.primary)
                    Spacer(minLength: 16)
                    Text(Self.authorizationText(model.notificationAuthorization))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Notifications"))
            .accessibilityValue(Text(Self.authorizationText(model.notificationAuthorization)))
            .accessibilityHint(Text(String(
                localized: "Opens notification settings",
                comment: "Accessibility hint of the Settings notifications row"
            )))
            TaoIOSHideNotificationTextToggle()
        } header: {
            Text(String(localized: "NOTIFICATIONS", comment: "Settings section"))
        } footer: {
            Text(String(localized: "Notifications show who wrote, but not what.",
                        comment: "Settings, footer of Hide message text in notifications"))
        }
    }

    /// The ACCOUNT rows. Used by the root section **and** by the `.account` destination, so the two
    /// can never drift (§7.2 G-29 lists `.account`; §4.16.1's wireframe draws these rows inline).
    @ViewBuilder
    private var accountRows: some View {
        TaoIOSCopyableAccountIDRow(accountID: model.account?.accountID) {
            model.copyAccountID()
        }
        LabeledContent("Device ID", value: model.deviceID)
        NavigationLink(value: TaoIOSSettingsDestination.keyFingerprint) {
            Text("Your Key Fingerprint")
        }
        NavigationLink(value: TaoIOSSettingsDestination.transfer) {
            Text("Transfer to Another Device")
        }
        NavigationLink(value: TaoIOSSettingsDestination.useExistingAccount) {
            Text("Use an Existing Account…")
        }
        TaoSignOutRow(model: model)
    }

    /// §4.18.1: the last section of Settings › Account (docs/client.md "Deleting the account"). On
    /// success the root swaps to onboarding ①, and this surface goes with it.
    private var deleteAccountSection: some View {
        Section {
            Button(role: .destructive) {
                isConfirmingDeleteAccount = true
            } label: {
                if model.isDeletingAccount {
                    HStack(spacing: TaoUIMetrics.space[4]) {
                        ProgressView()
                        Text("Deleting…")
                    }
                } else {
                    Text("Delete Account…")
                }
            }
            .disabled(model.account == nil || model.isDeletingAccount)
        } header: {
            Text(String(localized: "DELETE ACCOUNT", comment: "Settings section"))
        } footer: {
            Text("Deletes this account from the server for good: your profile, your contacts, and the messages and files the server keeps. Every device using it is signed out.")
        }
        .confirmationDialog(
            "Delete your account?",
            isPresented: $isConfirmingDeleteAccount,
            titleVisibility: .visible
        ) {
            Button("Delete Account", role: .destructive) {
                Task { await model.deleteAccount() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your account, your contacts and the messages and files the server keeps for it will be deleted, and every device using it will be signed out. This cannot be undone.")
        }
        .taoOwnerCheckWarning(model.ownerCheck, for: [.deleteAccount])
    }

    static func authorizationText(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .authorized, .provisional, .ephemeral:
            return String(localized: "Allowed", comment: "Notification authorization state")
        case .denied:
            return String(localized: "Off", comment: "Notification authorization state")
        default:
            // The Mac twin's word (`notificationAuthorizationText`). "Not determined" was a
            // transliteration of `UNAuthorizationStatus.notDetermined` — developer vocabulary on the
            // one state every new user sees before the permission has ever been asked for.
            return String(localized: "Not Requested Yet", comment: "Notification authorization state")
        }
    }

    private var footer: some View {
        VStack(spacing: 6) {
            TaoIOSEnsoMark(size: 24)
                .foregroundStyle(.secondary)
            Text(verbatim: "TaoS \(Self.appVersion)")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    static var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        return version
    }

    static var appBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    /// Every pushed page of the iPad sheet keeps **Done** (fix round 2) — except Edit Profile, whose
    /// own `.confirmationAction` is **Save**, and whose Save pops back to this root on success. Two
    /// buttons in one confirmation slot would read as two ways to commit, which is worse than the
    /// back chevron it already has.
    @ViewBuilder
    private func page(for destination: TaoIOSSettingsDestination) -> some View {
        switch destination {
        case .profile:
            TaoIOSEditProfilePage(model: model)
        default:
            pageContent(for: destination)
                .toolbar { doneItem }
        }
    }

    @ViewBuilder
    private func pageContent(for destination: TaoIOSSettingsDestination) -> some View {
        switch destination {
        case .profile:
            TaoIOSEditProfilePage(model: model)
        case .myQRCode:
            TaoIOSShareContactContent(model: model)
                .navigationTitle(Text("My QR Code"))
                .navigationBarTitleDisplayMode(.inline)
                .taoIOSDemoStage("settings:myqr")
        case .account:
            // No row of §4.16.1's root points here — the ACCOUNT rows are a section of the root.
            // The destination exists because §7.2 G-29 names it and `navigate(to: .settings(.account))`
            // has to land somewhere; it shows the same rows, from the same builder.
            Form {
                Section(String(localized: "ACCOUNT", comment: "Settings section")) { accountRows }
                deleteAccountSection
            }
                .navigationTitle(Text("Account"))
                .navigationBarTitleDisplayMode(.inline)
                .taoIOSDemoStage("settings:account")
        case .keyFingerprint:
            TaoIOSKeyFingerprintPage(model: model)
        case .transfer:
            TaoIOSTransferPage(model: model)
        case .useExistingAccount:
            TaoIOSUseExistingAccountPage(model: model)
        case .serverInfo:
            TaoIOSServerInfoPage(model: model)
        case .connection:
            TaoIOSConnectionActivityPage(model: model, activity: model.activity)
        case .storage:
            TaoIOSStoragePage(model: model)
        case .devices:
            TaoDevicesList(host: model)
                .navigationTitle(Text(TaoSecurityStrings.devicesTitle))
                .navigationBarTitleDisplayMode(.inline)
                .taoIOSDemoStage("settings:devices")
        case .blocked:
            TaoBlockedList(host: model)
                .navigationTitle(Text(TaoSecurityStrings.blockedTitle))
                .navigationBarTitleDisplayMode(.inline)
                .taoIOSDemoStage("settings:blocked")
        case .groups:
            TaoIOSGroupsSettingsPage(model: model)
        case .appearance:
            TaoIOSAppearancePage()
        case .customColours:
            TaoIOSCustomColoursPage()
        }
    }
}

/// A sheet the iPad Settings sheet presents itself. It carries its own toast host and its own
/// presenter host, which is what makes it the single live host while it is up (§3.7, §4.21).
private struct TaoIOSSettingsChildSheet: View {
    @Bindable var model: TaoIOSModel
    let sheet: TaoIOSSheet

    var body: some View {
        Group {
            switch sheet {
            case .addContact:
                TaoIOSAddContactsSheet(model: model)
            case .shareContact:
                TaoIOSShareContactSheet(model: model)
            case .newChat, .settings:
                // Settings never opens these from itself; the root router owns them (spec §3.6).
                EmptyView()
            }
        }
        .presentationSizing(.form)
    }
}

// MARK: - Settings › Edit Profile (G-14, spec §4.16.1)

/// Avatar 96 with Choose / Remove Photo, a name field, and **Save** in the confirmation slot. Save is
/// the only thing that publishes: one PUT and one IAM per person (never a bot, R-05). This is what
/// replaces the hard-wired `UIDevice.current.name` — iOS stops renaming an account shared with a Mac
/// on every startup sync (UX-65).
/// Settings › Appearance › Theme (§2.10): the mode again, so a card can be seen in both, and the
/// grid of theme cards with their dark-variant chips.
struct TaoIOSAppearancePage: View {
    /// "Catppuccin · Mocha" when the theme has several dark variants, else the theme's name.
    static var currentThemeName: String {
        let store = TaoThemeStore.shared
        let theme = store.theme
        guard theme.dark.count > 1,
              let variant = theme.variant(dark: true, darkVariantID: store.darkVariantID(for: theme)) else {
            return theme.name
        }
        return "\(theme.name) · \(variant.name)"
    }

    var body: some View {
        Form {
            Section {
                TaoAppearanceModePicker()
                    .labelsHidden()
            } header: {
                Text(TaoAppearanceText.mode)
            }
            .taoThemedRowBackground()
            Section {
                TaoThemeGrid(minimumCardWidth: 140)
                    .padding(.vertical, TaoUIMetrics.space[2])
            } header: {
                Text(TaoAppearanceText.theme)
            } footer: {
                Text(TaoAppearanceText.footer)
            }
            .taoThemedRowBackground()
        }
        .taoThemedPageBackground()
        .navigationTitle(Text(TaoAppearanceText.theme))
        .navigationBarTitleDisplayMode(.inline)
        .taoIOSDemoStage("settings:appearance")
    }
}

struct TaoIOSEditProfilePage: View {
    @Bindable var model: TaoIOSModel

    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var avatarItem: PhotosPickerItem?
    @State private var avatarData: Data?
    @State private var avatarVideo: TaoAvatarVideoReference?
    @State private var isPreparingAvatarVideo = false
    @State private var avatarChange: TaoIOSProfileAvatarChange = .keep
    @State private var isSaving = false
    @State private var didLoad = false

    var body: some View {
        Form {
            Section {
                TaoIOSProfileAvatarEditor(
                    name: name,
                    seed: model.account?.accountID ?? "",
                    data: avatarData,
                    videoURL: model.avatarVideoFileURL(avatarVideo),
                    isPreparingVideo: isPreparingAvatarVideo,
                    item: $avatarItem
                ) {
                    avatarData = nil
                    avatarVideo = nil
                    avatarChange = .remove
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }

            Section {
                TextField(
                    String(localized: "Name", comment: "Edit Profile name field"),
                    text: $name
                )
                .textContentType(.givenName)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit { save() }
            } footer: {
                Text("Your name and photo are shown to people you talk to.")
            }
        }
        .navigationTitle(Text("Edit Profile"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(String(localized: "Save", comment: "Edit Profile toolbar button")) {
                    save()
                }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving
                    || isPreparingAvatarVideo)
            }
        }
        .task {
            guard !didLoad else { return }
            didLoad = true
            avatarData = model.profileAvatar?.data
            avatarVideo = model.profileAvatarVideo
            // Fix round 1 (G-14): the field is seeded from the **chosen** profile name only.
            // `ownDisplayName` is a *display* fallback chain that ends in `shortAccount(accountID)`,
            // so seeding from it pre-filled "e2Hz48…KNqzlW" for every account that had never chosen
            // a name — and Save then persisted, PUT and broadcast that id as the person's name. That
            // is the rename-by-accident class UX-65 / G-14 exists to remove. It also overwrote the
            // *server* name §4.18 promises a transferred account keeps (`importTransferPayload`
            // clears the local profile precisely so the move keeps it).
            if let chosen = model.profileDisplayName, !chosen.isEmpty {
                name = chosen
                return
            }
            // No chosen name: ask the server for the one it already knows, the way onboarding ③
            // does. If it knows none, the "Name" placeholder shows and Save stays disabled until a
            // real name is typed.
            guard let server = await model.fetchOwnServerDisplayName() else { return }
            if name.isEmpty { name = server }
        }
        .onChange(of: avatarItem) {
            Task { await loadAvatarItem() }
        }
        .taoIOSDemoStage("settings:profile")
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSaving else { return }
        isSaving = true
        Task { @MainActor in
            let outcome = await model.updateProfile(name: trimmed, avatar: avatarChange)
            isSaving = false
            // A failed commit keeps the editor open (fix round 3, the rule the Mac's Settings relies
            // on): dismissing threw the staged photo and the typed name away on the one path that
            // stores nothing — a photo the second validation refuses. The reason is visible over this
            // page, because the Settings toast host wraps the whole navigation stack, and pressing
            // Save again is the retry.
            guard outcome.failureMessage == nil else { return }
            avatarChange = .keep
            dismiss()
        }
    }

    private func loadAvatarItem() async {
        guard let avatarItem else { return }
        isPreparingAvatarVideo = TaoIOSPickedMovie.isMovie(avatarItem)
        defer { isPreparingAvatarVideo = false }
        do {
            let picked = try await TaoIOSProfileAvatarEditor.load(avatarItem, model: model)
            avatarData = picked.still
            avatarVideo = picked.video
            avatarChange = picked.change
        } catch {
            model.report(String(localized: "Profile update failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
        }
        self.avatarItem = nil
    }
}

// MARK: - Settings › Account › Your Key Fingerprint (spec §4.16.1)

/// My own fingerprint, large and selectable, next to the one sentence that says what it is for. The
/// same eight groups Contact Info shows for the other side (G-16), from the same shared formatter.
struct TaoIOSKeyFingerprintPage: View {
    @Bindable var model: TaoIOSModel

    var body: some View {
        Form {
            Section {
                if let fingerprint = model.ownKeyFingerprint {
                    Text(fingerprint)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, TaoUIMetrics.space[5])
                        .accessibilityLabel(Text(String(
                            localized: "Your key fingerprint",
                            comment: "Accessibility label of the own key fingerprint"
                        )))
                        .accessibilityValue(Text(fingerprint.replacingOccurrences(of: "\n", with: " ")))
                } else {
                    Text("No key on this device yet.")
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("Show this to the person you are talking to; it should match what their Contact Info shows for you.")
            }
        }
        .navigationTitle(Text("Your Key Fingerprint"))
        .navigationBarTitleDisplayMode(.inline)
        .taoIOSDemoStage("settings:keyfingerprint")
    }
}

// MARK: - Settings › Account › Transfer to Another Device (spec §4.18, I-SET-04)

struct TaoIOSTransferPage: View {
    @Bindable var model: TaoIOSModel

    var body: some View {
        Form {
            Section {
                // docs/protocol.md "Account transfer v2": on a broker with `transfer-v2` the code is
                // an invitation with no keys in it, so the warning about keys is not shown there.
                if !model.serverCapabilities.contains(TaoTransferV2.capability) {
                    Text("Export this account as a QR code without a password. Anyone who scans it can copy this TaoS account.")
                        .foregroundStyle(.secondary)
                }

                Button {
                    Task { await model.createTransferQR() }
                } label: {
                    Label("Export Account QR", systemImage: "qrcode")
                }
                .disabled(model.account == nil || model.transferV2.isStartingOffer)
            }

            if let image = TaoIOSQRCodeRenderer.image(from: model.transferV2.offerLink) {
                Section {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 220, maxHeight: 220)
                        .padding(12)
                        .background(TaoUIColor.qrCard, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, TaoUIMetrics.space[4])
                        .accessibilityLabel(Text(String(
                            localized: "Account transfer QR code",
                            comment: "Accessibility label of the account transfer QR"
                        )))
                        .accessibilityIgnoresInvertColors()
                        .listRowBackground(Color.clear)
                    if let line = model.transferV2.offerStatusLine {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(line).foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        model.copyTransferLink()
                    } label: {
                        Label(String(localized: "Copy Link", comment: "transfer_v2_copy_link: copies the v2 transfer link"), systemImage: "doc.on.doc")
                    }
                } footer: {
                    Text(String(localized: "Scan this code with TaoS on your new device.", comment: "transfer_v2_scan_hint: under the v2 transfer QR"))
                }
            } else if let image = TaoIOSQRCodeRenderer.image(from: model.transferQRPayload) {
                Section {
                    // §4.18 (new): the QR sits on a white card with its own quiet zone, so a camera
                    // can read it in dark mode too — it used to be drawn straight on the grouped
                    // background, where the dark appearance inverted the code.
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 220, maxHeight: 220)
                        .padding(12)
                        .background(TaoUIColor.qrCard, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, TaoUIMetrics.space[4])
                        .accessibilityLabel(Text(String(
                            localized: "Account transfer QR code",
                            comment: "Accessibility label of the account transfer QR"
                        )))
                        .accessibilityIgnoresInvertColors()
                        .listRowBackground(Color.clear)
                } footer: {
                    // docs/protocol.md "Account Transfer QR": it is hidden when its ten minutes are up.
                    Text(String(
                        localized: "This QR works for ten minutes, then it is hidden. Export again for a new one.",
                        comment: "Under the account transfer QR"
                    ))
                }
            }
        }
        // A QR whose ten minutes passed while the app was away is hidden before it is seen again.
        .onAppear { model.hideExpiredTransferQR() }
        // docs/protocol.md "Account transfer v2": leaving the transfer page cancels the rendezvous.
        .onDisappear { model.transferV2.cancelOffer() }
        .taoTransferV2Question(model.transferV2)
        .taoOwnerCheckWarning(model.ownerCheck, for: [.showTransferQR])
        .navigationTitle(Text("Transfer to Another Device"))
        .navigationBarTitleDisplayMode(.inline)
        .taoIOSDemoStage("settings:transfer qr=\(model.transferQRPayload.isEmpty ? "none" : "ready")")
    }
}

// MARK: - Settings › Account › Use an Existing Account… (spec §4.18)

/// The three import doors. They no longer dismiss anything first: a pushed page is inside the
/// topmost presentation host, so the scanner and the pickers open **over** Settings and come back to
/// it (§3.7, UX-59).
struct TaoIOSUseExistingAccountPage: View {
    @Bindable var model: TaoIOSModel

    var body: some View {
        Form {
            Section {
                Text("The account is added to this device, next to the one you have here.")
                    .foregroundStyle(.secondary)

                Button {
                    model.scanAccountTransferQR()
                } label: {
                    Label("Import Account QR", systemImage: "qrcode.viewfinder")
                }

                Button {
                    model.chooseAccountTransferQRPhoto()
                } label: {
                    Label("Import Account QR from Photos", systemImage: "photo.on.rectangle")
                }

                Button {
                    model.chooseAccountTransferQRFile()
                } label: {
                    Label("Import Account QR File", systemImage: "folder")
                }

                // docs/protocol.md "Account transfer v2": the other device's link, pasted.
                PasteButton(payloadType: String.self) { strings in
                    guard let text = strings.first else { return }
                    Task { @MainActor in model.useTransferLink(text) }
                }
            } footer: {
                Text(String(localized: "Or paste the transfer link from your other device.", comment: "transfer_v2_paste_hint: under the import doors"))
            }
        }
        .navigationTitle(Text("Use an Existing Account"))
        .navigationBarTitleDisplayMode(.inline)
        .taoIOSDemoStage("settings:useexisting")
    }
}

// MARK: - Settings › Advanced › Storage (I-SET-03, Moved; copy fix UX-78)

struct TaoIOSStoragePage: View {
    @Bindable var model: TaoIOSModel
    @State private var isConfirmingClearHistory = false

    /// **Changed** (UX-78): "iPhone" becomes the real device model, so an iPad stops being told it is
    /// an iPhone. The model call is unchanged.
    private var deviceModel: String { UIDevice.current.localizedModel }

    var body: some View {
        Form {
            Section {
                Button(role: .destructive) {
                    isConfirmingClearHistory = true
                } label: {
                    Label {
                        Text("Clear Local History…")
                    } icon: {
                        // Fix round 2: inside a `Form`, `role: .destructive` reddens the **title**
                        // only and the glyph takes the list tint — accent blue — while Contact
                        // Info's "Remove Contact…" is red throughout. `.tint(.red)` on the button
                        // does not reach the icon either (photographed), so the icon says it
                        // itself, and says the disabled state itself too: an explicit foreground
                        // style is not dimmed by `.disabled` the way an inherited one is.
                        Image(systemName: "trash")
                            .foregroundStyle(model.hasLocalHistory ? TaoUIColor.destructive : Color.secondary)
                    }
                }
                .disabled(!model.hasLocalHistory)
            } footer: {
                Text("\(model.localHistoryMessageCount) messages cached on this \(deviceModel).")
            }
        }
        .confirmationDialog(
            "Clear local history?",
            isPresented: $isConfirmingClearHistory
        ) {
            Button("Clear Local History", role: .destructive) {
                model.clearLocalHistory()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes cached messages on this \(deviceModel). Server history is not deleted.")
        }
        .navigationTitle(Text("Storage"))
        .navigationBarTitleDisplayMode(.inline)
        .taoIOSDemoStage("settings:storage messages=\(model.localHistoryMessageCount)")
    }
}

// MARK: - Settings › Advanced › Connection & Activity (spec §4.21, §4.16.1)

/// The current status first, then the connection, the sync phase, the push status, the addresses and
/// the app version, and the Activity log with **Copy All**.
struct TaoIOSConnectionActivityPage: View {
    @Bindable var model: TaoIOSModel
    @ObservedObject var activity: TaoIOSActivityLog

    @State private var didCopy = false

    var body: some View {
        Form {
            Section(String(localized: "STATUS", comment: "Connection & Activity section")) {
                Text(model.status.isEmpty ? String(localized: "Ready.", comment: "Placeholder when no status was written yet") : model.status)
                    .font(.callout)
                    .textSelection(.enabled)
                LabeledContent(
                    String(localized: "Connection", comment: "Connection & Activity row"),
                    value: TaoIOSConnectionState
                        .resolve(isOnline: model.isClientOnline, isSyncing: model.syncPhase.isSyncing)
                        .text
                )
                LabeledContent(
                    String(localized: "Sync", comment: "Connection & Activity row"),
                    value: Self.phaseText(model.syncPhase)
                )
                LabeledContent(
                    String(localized: "Push", comment: "Connection & Activity row"),
                    value: model.pushNotificationStatus.isEmpty
                        ? String(localized: "Not registered", comment: "Push status placeholder")
                        : model.pushNotificationStatus
                )
                LabeledContent(String(localized: "Server URL", comment: "Connection & Activity row"), value: model.serverURL)
                LabeledContent(String(localized: "Device ID", comment: "Connection & Activity row"), value: model.deviceID)
                LabeledContent(
                    String(localized: "Version", comment: "Connection & Activity row"),
                    value: "\(TaoIOSSettingsRoot.appVersion) (\(TaoIOSSettingsRoot.appBuild))"
                )
            }

            Section {
                if activity.entries.isEmpty {
                    Text("No activity yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(activity.entries) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.text)
                                .font(.callout)
                            Text(entry.date, style: .time)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .textSelection(.enabled)
                    }
                }
            } header: {
                HStack {
                    Text(String(localized: "ACTIVITY", comment: "Connection & Activity section"))
                    Spacer()
                    Button(didCopy
                        ? String(localized: "Copied ✓", comment: "Copy confirmation on the control")
                        : String(localized: "Copy All", comment: "Copies the activity log")
                    ) {
                        UIPasteboard.general.string = activity.joined()
                        didCopy = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            didCopy = false
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .textCase(nil)
                    .disabled(activity.entries.isEmpty)
                }
            }
        }
        .navigationTitle(Text("Connection & Activity"))
        .navigationBarTitleDisplayMode(.inline)
        .taoIOSDemoStage("settings:connection entries=\(activity.entries.count)")
    }

    private static func phaseText(_ phase: TaoIOSSyncPhase) -> String {
        switch phase {
        case .starting:
            return String(localized: "Starting…", comment: "Sync phase")
        case .syncingContacts:
            return String(localized: "Syncing contacts…", comment: "Sync phase")
        case .syncingHistory:
            return String(localized: "Syncing history…", comment: "Sync phase")
        case .preparingNotifications:
            return String(localized: "Preparing notifications…", comment: "Sync phase")
        case .ready:
            return String(localized: "Ready", comment: "Sync phase")
        }
    }
}

/// Settings › Groups (docs/group-chats.md §6.4): every group of the server; a tap opens its Group
/// Info in management mode, New Group makes another.
struct TaoIOSGroupsSettingsPage: View {
    @Bindable var model: TaoIOSModel

    var body: some View {
        Form {
            Section {
                TaoGroupsSettingsList(host: model) { groupID in
                    model.groupInfoID = groupID
                }
            }
            Section {
                Button {
                    model.isPresentingNewGroup = true
                } label: {
                    Label(TaoGroupText.newGroup, systemImage: "person.2.badge.plus")
                }
            }
        }
        .navigationTitle(Text(TaoGroupText.groups))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await model.refreshGroups() }
        .task { await model.refreshGroups() }
        .taoIOSDemoStage("settings:groups")
    }
}

/// Settings › Notifications › "Hide message text in notifications": kept in the App Group's
/// defaults, where the notification extension reads it (`TaoNotificationPrivacy`).
struct TaoIOSHideNotificationTextToggle: View {
    @AppStorage(TaoNotificationPrivacy.hideTextKey, store: TaoNotificationPrivacy.defaults)
    private var hidesText = false

    var body: some View {
        Toggle(String(localized: "Hide message text in notifications", comment: "Settings toggle"), isOn: $hidesText)
    }
}
