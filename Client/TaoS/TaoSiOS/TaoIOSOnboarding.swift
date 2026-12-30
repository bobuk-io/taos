//
//  TaoIOSOnboarding.swift
//  TaoSiOS
//
//  Onboarding (design-spec §4.1): four Apple-style pages — ① Welcome, ② Move Your Account,
//  ③ Your Profile, ④ Add Your People — over the existing model `screen` (`.keys` / `.bundle`).
//
//  Step I6 replaced the pre-redesign wizard chrome (I-ONB-01 **Changed**): the uppercase "Setup"
//  caption, the "Step N: <title>" large title next to a second large title, the "N/2" counter and the
//  capsule progress bar were two stacked large titles and a progress bar for a two-step flow (UX-57).
//  What replaced them is three page dots, one headline per page, and the primary action pinned to the
//  bottom safe area. **No model state was added** (§4.1): pages ①–③ are the view-local
//  `TaoIOSOnboardingPage` below, and ④ is `screen == .bundle` exactly as before.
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

// MARK: - ①–③ (screen == .keys)

/// The account pages. Which one shows is view state, per §4.1:
/// * the initial value is `account == nil ? .welcome : .profile`;
/// * an account appearing or changing (created on ①, imported on ② or from Settings) shows ③;
/// * ③'s **Use a different account…** shows ②, even though an account exists;
/// * ②'s **Back** goes to ③ when an account exists, else ①.
struct TaoIOSKeysOnboardingView: View {
    @Bindable var model: TaoIOSModel

    @State private var page: TaoIOSOnboardingPage
    @State private var name = ""
    @State private var avatarItem: PhotosPickerItem?
    @State private var avatarData: Data?
    @State private var avatarVideo: TaoAvatarVideoReference?
    @State private var isPreparingAvatarVideo = false
    @State private var avatarChange: TaoIOSProfileAvatarChange = .keep
    @State private var isSavingProfile = false
    @State private var didPrefillName = false
    /// ①a: the code as typed (a pasted link leaves only its code here) and the link's server.
    @State private var inviteCode = ""
    @State private var inviteLinkServer: String?
    @State private var inviteProblem: String?
    @State private var isAcceptingInvite = false

    init(model: TaoIOSModel) {
        self.model = model
        var initial: TaoIOSOnboardingPage = model.account == nil ? .welcome : .profile
        // A refusal or an opened invitation link lands on ①a (docs/client.md "Registration by invitation").
        if model.inviteRefusal != nil || model.inviteLinkDraft != nil {
            initial = .invite
        }
        #if DEBUG
        initial = TaoIOSDemoDirector.onboardingPage(default: initial)
        #endif
        _page = State(initialValue: initial)
    }

    var body: some View {
        Group {
            switch page {
            case .welcome:
                welcome
            case .moveAccount:
                moveAccount
            case .invite:
                invite
            case .profile:
                profile
            }
        }
        .onAppear(perform: takeInviteLinkDraft)
        .onChange(of: model.inviteLinkDraft) { takeInviteLinkDraft() }
        .onChange(of: model.inviteRefusal) { _, refusal in
            // The broker refused this account: ①a asks for a (new) code, wherever onboarding was.
            if refusal != nil { page = .invite }
        }
        .onChange(of: model.account?.accountID) { _, newValue in
            // §4.18.1: the account was deleted while a page past ① was up — back to ①, which says so.
            guard newValue != nil else {
                page = .welcome
                return
            }
            // An account appeared or changed: created on ①, imported on ② or, per §4.18, imported
            // from Settings with zero local contacts.
            // Fix round 1: ③ is view state, and a *second* visit is reachable — ③ → **Use a
            // different account…** → ② → scan a transfer QR → back here. Without this reset the
            // view still held the previous account's name, photo and `avatarChange`, so Continue
            // published them over the server name §4.18 says a transferred account keeps (the model
            // clears its own `profileDisplayName` / `profileAvatar` on import; the view did not),
            // and the latch below skipped §4.1's "pre-filled from fetchOwnServerDisplayName()".
            didPrefillName = false
            name = ""
            avatarData = nil
            avatarVideo = nil
            avatarChange = .keep
            page = .profile
        }
        // The account id is part of the id so a new identity re-runs the prefill even when ③ was
        // already the page on screen.
        .task(id: prefillKey) {
            await prefillNameIfNeeded()
        }
        // §3.7: the onboarding pages are the window root, so the root's own presenter host is the
        // one that shows the scanner and the pickers. Nothing is attached here.
    }

    // MARK: ① Welcome

    private var welcome: some View {
        TaoIOSOnboardingPageLayout(
            page: .welcome,
            // §4.22.1: no server until an invitation or a transfer brings one, so there is no Create
            // New Account — an invitation makes the account (docs/client.md "The server's address").
            primary: TaoIOSOnboardingButton(
                title: String(localized: "I Have an Invitation", comment: "welcome_invitation"),
                isEnabled: true,
                isBusy: false
            ) {
                inviteProblem = nil
                page = .invite
            },
            secondary: TaoIOSOnboardingButton(
                title: String(localized: "Transfer from Another Device", comment: "welcome_transfer"),
                isEnabled: true,
                isBusy: false
            ) {
                page = .moveAccount
            },
            // §4.18.1: where the app lands once its account was deleted, here or elsewhere.
            footnote: model.leftAccount?.notice
        ) {
            VStack(spacing: TaoUIMetrics.space[6]) {
                TaoIOSEnsoMark(size: 120)
                    .foregroundStyle(TaoUIColor.incomingText)
                    .accessibilityHidden(true)
                Text("TaoS")
                    .font(.system(.largeTitle, design: .serif).weight(.semibold))
                    .multilineTextAlignment(.center)
                Text("Quiet, private conversations with your family and bots.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text(String(localized: "TaoS works on your own server. Join it with an invitation, or move your account here from another device.", comment: "welcome_body"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, TaoUIMetrics.space[9])
        }
        .taoIOSDemoStage("onboarding welcome")
    }

    // MARK: ② Move Your Account

    private var moveAccount: some View {
        TaoIOSOnboardingPageLayout(
            page: .moveAccount,
            back: {
                page = model.account == nil ? .welcome : .profile
            },
            primary: TaoIOSOnboardingButton(
                title: String(localized: "Scan Transfer Code", comment: "Onboarding ② primary"),
                isEnabled: true,
                isBusy: false
            ) {
                model.scanAccountTransferQR()
            },
            secondary: nil,
            footnote: model.status.nilIfEmpty
        ) {
            VStack(spacing: TaoUIMetrics.space[6]) {
                TaoIOSOnboardingGlyph(systemImage: "iphone.and.arrow.forward")
                Text("Move Your Account")
                    .font(.title.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text("On your other device open Settings › Account › Transfer to Another Device and scan its code.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: TaoUIMetrics.space[5]) {
                    Button {
                        model.chooseAccountTransferQRPhoto()
                    } label: {
                        Label("Choose from Photos", systemImage: "photo.on.rectangle")
                            .frame(maxWidth: .infinity)
                    }
                    Button {
                        model.chooseAccountTransferQRFile()
                    } label: {
                        Label("Files", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .padding(.top, TaoUIMetrics.space[4])

                // docs/protocol.md "Account transfer v2": the other device's link, pasted.
                VStack(spacing: TaoUIMetrics.space[2]) {
                    Text(String(localized: "Or paste the transfer link from your other device.", comment: "transfer_v2_paste_hint: under the import doors"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    PasteButton(payloadType: String.self) { strings in
                        guard let text = strings.first else { return }
                        Task { @MainActor in model.useTransferLink(text) }
                    }
                }

                if model.account != nil {
                    // Information only; the import behaves as today (no confirmation, N-05 deferred).
                    Text("The imported account is added next to the one created on this iPhone.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, TaoUIMetrics.space[8])
        }
        .taoIOSDemoStage("onboarding move")
    }

    // MARK: ①a Invitation (docs/client.md "Registration by invitation")

    private var invite: some View {
        TaoIOSOnboardingPageLayout(
            page: .invite,
            back: {
                inviteProblem = nil
                page = model.account == nil ? .welcome : .profile
            },
            primary: TaoIOSOnboardingButton(
                title: String(localized: "Continue", comment: "Onboarding ①a primary: check the invitation"),
                isEnabled: !inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isAcceptingInvite,
                isBusy: isAcceptingInvite
            ) {
                acceptInvite()
            },
            secondary: nil,
            footnote: inviteProblem ?? model.inviteRefusal?.message
        ) {
            VStack(spacing: TaoUIMetrics.space[6]) {
                TaoIOSOnboardingGlyph(systemImage: "envelope.open")
                Text("Invitation")
                    .font(.title.weight(.semibold))
                    .multilineTextAlignment(.center)
                // §4.22.1: without an account no server is set — the link or its QR names it. For an
                // account whose registration was refused the page is as before: its server is set
                // and a bare code is taken.
                Group {
                    if let current = refusedAccountServer {
                        Text(String(
                            localized: "\(TaoInviteLink.displayHost(current)) creates accounts by invitation. Enter the code from your invitation, or paste the invitation link.",
                            comment: "Onboarding ①a: the server's host first"
                        ))
                    } else {
                        Text(String(localized: "Scan the invitation's Baukode or paste the invitation code or link.", comment: "invite_body"))
                    }
                }
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: TaoUIMetrics.space[4]) {
                    TextField(
                        String(localized: "Invitation code or link", comment: "Onboarding ①a field"),
                        text: $inviteCode
                    )
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.continue)
                    .onSubmit { acceptInvite() }

                    PasteButton(payloadType: String.self) { strings in
                        guard let value = strings.first?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !value.isEmpty else { return }
                        Task { @MainActor in inviteCode = value }
                    }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.capsule)
                    .tint(TaoUIColor.accentFill)
                }
                .padding(.top, TaoUIMetrics.space[4])
                .onChange(of: inviteCode) { _, value in
                    // A pasted link names its server: the field keeps only the code.
                    if TaoInviteLink.namesRefusedServer(value) {
                        inviteProblem = TaoInviteProblem.httpsOnly.message
                        return
                    }
                    if let link = TaoInviteLink.parseLink(value) {
                        inviteLinkServer = link.serverURL ?? inviteLinkServer
                        inviteCode = link.code
                    }
                    inviteProblem = nil
                }

                Button {
                    model.scanInvitationQR()
                } label: {
                    Label(String(localized: "Scan Baukode", comment: "invite_scan"), systemImage: TaoCodeSymbol.scan)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                if let inviteServer {
                    Text(String(localized: "Server: \(TaoInviteLink.displayHost(inviteServer))", comment: "Onboarding ①a: where the account will be created"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, TaoUIMetrics.space[8])
        }
        .taoIOSDemoStage("onboarding invite")
    }

    /// The server ①a will use: the link's, else that of an account here whose registration the
    /// broker refused; nil until a link names one.
    private var inviteServer: String? {
        inviteLinkServer ?? refusedAccountServer
    }

    private var refusedAccountServer: String? {
        model.account != nil && !model.serverURL.isEmpty ? model.serverURL : nil
    }

    private func takeInviteLinkDraft() {
        guard let link = model.inviteLinkDraft else { return }
        model.inviteLinkDraft = nil
        inviteLinkServer = link.serverURL
        inviteCode = link.code
        inviteProblem = nil
        page = .invite
    }

    private func acceptInvite() {
        guard !isAcceptingInvite, !inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isAcceptingInvite = true
        inviteProblem = nil
        let hadAccount = model.account != nil
        Task { @MainActor in
            let problem = await model.acceptInvite(code: inviteCode, linkServer: inviteLinkServer)
            isAcceptingInvite = false
            guard problem == nil else {
                inviteProblem = problem
                return
            }
            inviteCode = ""
            inviteLinkServer = nil
            // No account before: the new one shows ③ through `onChange(of: account)`. One the broker
            // refused goes back to ③ and registers with the code at once, its name still typed there.
            guard hadAccount else { return }
            page = .profile
            if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                saveProfileAndContinue()
            }
        }
    }

    // MARK: ③ Your Profile (G-14)

    private var profile: some View {
        TaoIOSOnboardingPageLayout(
            page: .profile,
            primary: TaoIOSOnboardingButton(
                title: String(localized: "Continue", comment: "Onboarding ③ primary"),
                isEnabled: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSavingProfile
                    && !isPreparingAvatarVideo,
                isBusy: isSavingProfile
            ) {
                saveProfileAndContinue()
            },
            secondary: TaoIOSOnboardingButton(
                title: String(localized: "Use a different account…", comment: "Onboarding ③ secondary"),
                isEnabled: !isSavingProfile,
                isBusy: false
            ) {
                page = .moveAccount
            },
            footnote: model.status.nilIfEmpty
        ) {
            VStack(spacing: TaoUIMetrics.space[6]) {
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

                Text("Your Profile")
                    .font(.title.weight(.semibold))
                    .multilineTextAlignment(.center)

                TextField(
                    String(localized: "Name", comment: "Onboarding ③ name field"),
                    text: $name
                )
                .textContentType(.givenName)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .submitLabel(.continue)
                .onSubmit { saveProfileAndContinue() }
                .accessibilityLabel(Text(String(localized: "Name", comment: "Onboarding ③ name field")))

                Text("Your name and photo are shown to people you talk to.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, TaoUIMetrics.space[8])
        }
        .onChange(of: avatarItem) {
            Task { await loadAvatarItem() }
        }
        .taoIOSDemoStage("onboarding profile")
    }

    private func saveProfileAndContinue() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSavingProfile else { return }
        isSavingProfile = true
        Task { @MainActor in
            let outcome = await model.updateProfile(name: trimmed, avatar: avatarChange)
            isSavingProfile = false
            // Nothing was written (a refused photo): ③ stays, and the reason is already the page
            // footnote — `report` writes `status`, which is §4.21's class A surface on an onboarding
            // page (fix round 3).
            guard outcome.didCommit else { return }
            // The broker would not register the account without a (good) invitation: ①a, not ④.
            if model.inviteRefusal != nil {
                page = .invite
                return
            }
            avatarChange = .keep
            model.continueToBundleStep()
            // The profile *is* stored and the PUT is retried on the next sync, so a failed IAM
            // fan-out must not trap a first launch on ③ — but `continueToBundleStep` clears `status`,
            // and the onboarding root hosts no toast, so the line is re-stated on ④ rather than lost.
            if let message = outcome.failureMessage {
                model.status = message
            }
        }
    }

    /// Page plus identity: a prefill belongs to one account, so ③ re-opened for a *different*
    /// account is a different job (fix round 1).
    private var prefillKey: String {
        "\(page)#\(model.account?.accountID ?? "")"
    }

    /// §4.1 ②/③: the name comes pre-filled from the server for an account that already has one —
    /// which is what makes a transferred account arrive as itself instead of as a blank field.
    private func prefillNameIfNeeded() async {
        guard page == .profile, !didPrefillName else { return }
        didPrefillName = true
        avatarData = model.profileAvatar?.data
        avatarVideo = model.profileAvatarVideo
        if let local = model.profileDisplayName, !local.isEmpty {
            name = local
            return
        }
        if let server = await model.fetchOwnServerDisplayName() {
            // Only if the user has not started typing in the meantime.
            if name.isEmpty { name = server }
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
            // §4.21: an onboarding page's footnote replaces the toast.
            model.status = String(localized: "Profile update failed: \(error.localizedDescription)", comment: "Status line; the last argument is the reason")
        }
        self.avatarItem = nil
    }
}

// MARK: - ④ Add Your People (screen == .bundle)

struct TaoIOSBundleOnboardingView: View {
    @Bindable var model: TaoIOSModel

    @State private var isDownloading = false

    var body: some View {
        TaoIOSOnboardingPageLayout(
            page: nil,
            dotIndex: 2,
            primary: TaoIOSOnboardingButton(
                title: model.listedContacts.isEmpty
                    ? String(localized: "Skip for Now", comment: "Onboarding ④ primary with no contacts")
                    : String(localized: "Start Messaging", comment: "Onboarding ④ primary"),
                // Kept rule (I-ONB-03 PRESERVE): the button is never disabled, whatever the count.
                isEnabled: true,
                isBusy: false
            ) {
                model.finishOnboarding()
            },
            secondary: nil,
            footnote: model.status.nilIfEmpty
        ) {
            VStack(spacing: TaoUIMetrics.space[6]) {
                TaoIOSOnboardingGlyph(systemImage: "person.2.badge.plus")
                Text("Add Your People")
                    .font(.title.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text("Scan the Baukode a family member shows in TaoS, or paste their link.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    model.scanContactBundleQR()
                } label: {
                    Label("Scan Baukode", systemImage: TaoCodeSymbol.scan)
                        .frame(maxWidth: .infinity)
                }
                .taoProminentButtonStyle()
                .controlSize(.large)
                .padding(.top, TaoUIMetrics.space[4])

                HStack(spacing: TaoUIMetrics.space[5]) {
                    Button {
                        model.chooseContactBundleQRPhoto()
                    } label: {
                        Label("Photos", systemImage: "photo.on.rectangle")
                            .frame(maxWidth: .infinity)
                    }
                    Button {
                        model.chooseContactBundleQRFile()
                    } label: {
                        Label("Files", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                // §4.1 ④ **Changed**: the field is always visible, where the pre-redesign page hid it
                // inside a collapsed "Manual Bundle Code" disclosure that nobody opened.
                HStack(spacing: TaoUIMetrics.space[4]) {
                    TextField(
                        String(localized: "Link or code", comment: "Onboarding ④ bundle field"),
                        text: $model.bundleDraft
                    )
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.go)
                    .onSubmit { download() }

                    PasteButton(payloadType: String.self) { strings in
                        guard let value = strings.first?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !value.isEmpty else { return }
                        Task { @MainActor in model.bundleDraft = value }
                    }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.capsule)
                    // §2.1: a non-text control needs 3:1. The system PasteButton's default tint
                    // draws a near-white clipboard on pale blue (1.50:1 measured), which next to a
                    // white field reads as a disabled placeholder (final audit).
                    .tint(TaoUIColor.accentFill)
                }
                .padding(.top, TaoUIMetrics.space[4])

                Button {
                    download()
                } label: {
                    Label("Download Contacts", systemImage: "arrow.down.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(!model.canAddBundle || isDownloading)
                .overlay(alignment: .trailing) {
                    if isDownloading {
                        ProgressView()
                            .padding(.trailing, TaoUIMetrics.space[6])
                    }
                }

                resultLine
            }
            .frame(maxWidth: .infinity)
            .padding(.top, TaoUIMetrics.space[8])
        }
        .taoIOSDemoStage("onboarding people contacts=\(model.listedContacts.count)")
    }

    /// The kept result strings (I-ONB-03 PRESERVE), with the ✓ glyph §4.1 adds above zero.
    @ViewBuilder
    private var resultLine: some View {
        // docs/client.md "Technical accounts": a technical contact is not counted.
        if model.listedContacts.isEmpty {
            Text("No bundle selected yet.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else {
            Label {
                Text("\(model.listedContacts.count) contacts ready.")
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(TaoUIColor.online)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }

    private func download() {
        guard model.canAddBundle, !isDownloading else { return }
        isDownloading = true
        Task { @MainActor in
            // §7.3 #1: this is **the** onboarding call, the one import that may reset onboarding.
            await model.addBundleFromDraft(fromOnboarding: true)
            isDownloading = false
        }
    }
}

// MARK: - Shared page chrome (§4.1 "Layout")

/// One onboarding page: a scrolling 520 pt column on paper, three dots at the top, and the primary
/// (and optional secondary) button in the bottom safe-area inset, where the thumb is.
struct TaoIOSOnboardingPageLayout<Content: View>: View {
    var page: TaoIOSOnboardingPage?
    /// ④ has no view-local page, so it names its dot directly.
    var dotIndex: Int?
    var back: (() -> Void)?
    var primary: TaoIOSOnboardingButton
    var secondary: TaoIOSOnboardingButton?
    var footnote: String?
    @ViewBuilder var content: Content

    init(
        page: TaoIOSOnboardingPage?,
        dotIndex: Int? = nil,
        back: (() -> Void)? = nil,
        primary: TaoIOSOnboardingButton,
        secondary: TaoIOSOnboardingButton?,
        footnote: String?,
        @ViewBuilder content: () -> Content
    ) {
        self.page = page
        self.dotIndex = dotIndex
        self.back = back
        self.primary = primary
        self.secondary = secondary
        self.footnote = footnote
        self.content = content()
    }

    private var resolvedDotIndex: Int {
        dotIndex ?? page?.dotIndex ?? 0
    }

    var body: some View {
        ScrollView {
            VStack(spacing: TaoUIMetrics.space[7]) {
                header
                content
                if let footnote, !footnote.isEmpty {
                    Text(footnote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isStaticText)
                }
            }
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, TaoUIMetrics.space[8])
            .padding(.bottom, TaoUIMetrics.space[8])
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(TaoUIColor.chatBackground.ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            bottomBar
        }
    }

    private var header: some View {
        ZStack {
            TaoIOSOnboardingDots(index: resolvedDotIndex)
            if let back {
                HStack {
                    Button(action: back) {
                        Label("Back", systemImage: "chevron.left")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                }
            }
        }
        .padding(.top, TaoUIMetrics.space[6])
    }

    private var bottomBar: some View {
        VStack(spacing: TaoUIMetrics.space[4]) {
            Button(action: primary.action) {
                ZStack {
                    Text(primary.title)
                        .opacity(primary.isBusy ? 0 : 1)
                    if primary.isBusy {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .taoProminentButtonStyle()
            .controlSize(.large)
            .disabled(!primary.isEnabled)

            if let secondary {
                Button(secondary.title, action: secondary.action)
                    .buttonStyle(.borderless)
                    .controlSize(.large)
                    .disabled(!secondary.isEnabled)
            }
        }
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, TaoUIMetrics.space[8])
        .padding(.top, TaoUIMetrics.space[5])
        .padding(.bottom, TaoUIMetrics.space[5])
        .background(TaoUIColor.chatBackground)
    }
}

/// One button of the bottom inset. A value rather than a closure pair, so a page reads as a list of
/// what it offers instead of a nest of view builders.
struct TaoIOSOnboardingButton {
    var title: String
    var isEnabled: Bool
    var isBusy: Bool
    var action: () -> Void
}

/// The three page dots of §4.1 (Account · Profile · People) as **one** accessibility element, so
/// VoiceOver says "Step 2 of 3" instead of reading three anonymous shapes.
struct TaoIOSOnboardingDots: View {
    var index: Int

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[3]) {
            ForEach(0..<3, id: \.self) { dot in
                Circle()
                    .fill(dot == index ? TaoUIColor.accentFill : Color.secondary.opacity(0.3))
                    .frame(width: 8, height: 8)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(String(
            localized: "Step \(index + 1) of 3",
            comment: "Accessibility label of the onboarding page dots"
        )))
    }
}

/// The tinted glyph tile pages ② and ④ open with.
struct TaoIOSOnboardingGlyph: View {
    var systemImage: String

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 44, weight: .semibold))
            .foregroundStyle(TaoUIColor.accentText)
            .frame(width: 88, height: 88)
            .background(
                TaoUIColor.accentFill.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

// MARK: - Profile avatar editor (§4.1 ③ and §4.16.1 Edit Profile share it)

/// Avatar 96 with **Add Photo** / **Remove Photo** (G-14, R-04). The picker offers photos and
/// videos: a photo the broker does not store (`TaoIOSModel.profileAvatarContentTypes`) is refused by
/// `TaoIOSModel.validatedProfileAvatar` before it can be saved, with the class A message of §4.21,
/// and a video becomes a video avatar (docs/protocol.md "Video avatars") — a silent square loop the
/// preview plays, with its first frame as the still.
struct TaoIOSProfileAvatarEditor: View {
    var name: String
    var seed: String
    var data: Data?
    /// The chosen video avatar's file, looping in the preview.
    var videoURL: URL? = nil
    /// True while a picked movie is being made into the avatar.
    var isPreparingVideo = false
    @Binding var item: PhotosPickerItem?
    var remove: () -> Void

    var body: some View {
        VStack(spacing: TaoUIMetrics.space[4]) {
            if data == nil, name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // §2.2's fallback is the short account id, which is right for a *contact* — but on
                // the one screen whose job is "this is you", before a name has been typed, it put
                // two meaningless characters ("E2") in a large orange circle (final audit). The
                // initials appear the moment the user types.
                Image(systemName: "person.crop.circle")
                    .resizable()
                    .scaledToFit()
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: TaoUIMetrics.infoAvatar, height: TaoUIMetrics.infoAvatar)
                    .accessibilityHidden(true)
            } else {
                TaoUIAvatar(
                    image: data.flatMap(UIImage.init(data:)).map(Image.init(uiImage:)),
                    name: name,
                    seed: seed,
                    size: TaoUIMetrics.infoAvatar,
                    accessibilityHidden: true,
                    videoURL: videoURL
                )
                .overlay {
                    if isPreparingVideo {
                        Circle()
                            .fill(TaoUIColor.mediaOverlay)
                            .overlay { ProgressView().tint(.white) }
                    }
                }
            }

            HStack(spacing: TaoUIMetrics.space[6]) {
                PhotosPicker(selection: $item, matching: .any(of: [.images, .videos])) {
                    Text(data == nil
                        ? String(localized: "Add Photo or Video", comment: "Profile avatar button")
                        : String(localized: "Choose Photo or Video", comment: "Profile avatar button"))
                }
                .disabled(isPreparingVideo)
                if data != nil {
                    Button(String(localized: "Remove Photo", comment: "Profile avatar button"), action: remove)
                        .disabled(isPreparingVideo)
                }
            }
            .font(.callout)
            .buttonStyle(.borderless)
        }
    }

    /// What a picked item becomes: a photo, checked as the broker will check it, or a movie made into
    /// a video avatar — the loop cached for the preview, its first frame as the still.
    static func load(
        _ item: PhotosPickerItem,
        model: TaoIOSModel
    ) async throws -> (still: Data, video: TaoAvatarVideoReference?, change: TaoIOSProfileAvatarChange) {
        if TaoIOSPickedMovie.isMovie(item) {
            guard let movie = try await item.loadTransferable(type: TaoIOSPickedMovie.self) else {
                throw TaoVideoError.notAVideo
            }
            defer { TaoIOSPickedMovie.discard(movie.url) }
            let made = try await model.makeProfileAvatarVideo(from: movie.url)
            _ = try TaoIOSModel.validatedProfileAvatar(data: made.still, mimeType: "image/jpeg")
            return (made.still, made.video, .setVideo(still: made.still, video: made.video))
        }
        guard let data = try await item.loadTransferable(type: Data.self) else {
            throw TaoClientError.invalidImage
        }
        let mimeType = Self.mimeType(for: item)
        _ = try TaoIOSModel.validatedProfileAvatar(data: data, mimeType: mimeType)
        return (data, nil, .set(data: data, mimeType: mimeType))
    }

    /// The MIME type of a picked item, from its own uniform type. The validator refuses anything the
    /// broker does not store, so an unknown type is passed through rather than guessed at.
    static func mimeType(for item: PhotosPickerItem) -> String {
        let type = item.supportedContentTypes.first { supported in
            TaoIOSModel.profileAvatarContentTypes.contains { supported.conforms(to: $0) }
        }
        return type?.preferredMIMEType ?? "application/octet-stream"
    }
}

// MARK: - The erased screen (client-ui.md §4.22.5)

/// docs/client.md "Remote wipe": shown once, with the Welcome page's layout; Continue removes the
/// marker and goes on to the first run.
struct TaoIOSWipedView: View {
    @Bindable var model: TaoIOSModel

    var body: some View {
        TaoIOSOnboardingPageLayout(
            page: .welcome,
            primary: TaoIOSOnboardingButton(title: TaoWipedContent.continueTitle, isEnabled: true, isBusy: false) {
                model.continueAfterWipe()
            },
            secondary: nil,
            footnote: nil
        ) {
            if let marker = model.wipeMarker {
                TaoWipedContent(marker: marker)
                    .padding(.top, TaoUIMetrics.space[9])
            }
        }
        .taoIOSDemoStage("wiped")
    }
}
