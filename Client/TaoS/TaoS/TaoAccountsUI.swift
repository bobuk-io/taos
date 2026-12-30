//
//  TaoAccountsUI.swift
//  TaoS, TaoSiOS
//
//  docs/client-ui.md "Accounts": the switcher of several accounts — the iPhone's sheet, the Mac's menu
//  under the avatar and in the menu bar — and what the window's root says about them.
//

import SwiftUI

enum TaoAccountsText {
    static var accounts: String { String(localized: "Accounts", comment: "accounts: the switcher") }
    static var add: String { String(localized: "Add Account", comment: "account_add") }
    static var localName: String { String(localized: "Name on This Device", comment: "account_local_name: the person's own name for an account") }

    static func messageAs(_ name: String) -> String {
        String(localized: "Message as \(name)", comment: "composer_as: the composer's placeholder with several accounts; the account's name")
    }

    static var footer: String {
        String(localized: "All accounts receive messages at the same time. The servers are not told about each other, but both see the same phone's address and notification token.", comment: "accounts_footer")
    }

    static func limit(_ count: Int) -> String {
        String(localized: "This device already has \(count) accounts.", comment: "accounts_limit: after Add Account")
    }

    static func lockKept(_ hosts: [String]) -> String {
        String(localized: "The lock stays on because of the server \(hosts.formatted(.list(type: .and))).", comment: "Settings, App Lock: one account's admin turned it off, this one's did not; the host")
    }
}

extension TaoAccountsHost {
    /// The server's host, as the switcher shows it.
    func host(of model: TaoAccountModel) -> String { TaoServerAddress.displayHost(model.serverURL) }

    /// VoiceOver's sentence for a row: the name, the server, the unread count.
    func spokenLabel(of model: TaoAccountModel) -> String {
        let count = unread(of: model)
        return [title(of: model), host(of: model), count > 0 ? count.formatted() : ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// A screen that covers the chats, with the switcher under it, must not lock the other accounts away.
    fileprivate var coveringNeedsSwitcher: Bool {
        let model = shown
        guard adding == nil, hasSeveral else { return false }
        return model.frozenNotice != nil || model.keysLeftOutNotice?.isShown == true || model.deviceKeyBoundNotice != nil
            || model.isSpaceDamaged || model.inviteRefusal != nil || model.account == nil
    }

    /// An invitation its server refused leaves an account that no server knows.
    fileprivate var canDropShown: Bool { adding == nil && hasSeveral && shown.inviteRefusal != nil }
}

struct TaoAccountAvatar: View {
    let host: TaoAccountsHost
    let model: TaoAccountModel
    let size: CGFloat

    var body: some View {
        TaoUIAvatar(image: image, name: host.title(of: model), seed: model.account?.accountID ?? "", size: size, accessibilityHidden: true)
    }

    private var image: Image? {
        #if os(iOS)
        model.profileAvatar?.image.map(Image.init(uiImage:))
        #else
        model.profileAvatar.flatMap { TaoImageThumbnail.filling($0.data, points: size) }.map(Image.init(nsImage:))
        #endif
    }
}

/// The dot on the active account's avatar: another account has unread messages.
struct TaoOtherAccountsDot: ViewModifier {
    let isShown: Bool

    func body(content: Content) -> some View {
        content.overlay(alignment: .topTrailing) {
            if isShown {
                Circle()
                    .fill(TaoUIColor.accentFill)
                    .stroke(TaoUIColor.chatBackground, lineWidth: 1.5)
                    .frame(width: 9, height: 9)
                    .offset(x: 1, y: -1)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// The accounts as the items of a menu.
struct TaoAccountMenuItems: View {
    let host: TaoAccountsHost

    var body: some View {
        Section(TaoAccountsText.accounts) {
            ForEach(host.models, id: \.scope.slot) { model in
                Toggle(isOn: Binding(get: { model === host.shown }, set: { _ in host.activate(model.scope.slot) })) {
                    Text(verbatim: Self.line(host, model))
                }
            }
        }
        Button { host.addAccount() } label: { Label(TaoAccountsText.add, systemImage: "plus") }
    }

    /// "Work — taos.example.com (3)": a menu item is one line of text.
    static func line(_ host: TaoAccountsHost, _ model: TaoAccountModel) -> String {
        let server = host.host(of: model), count = host.unread(of: model)
        return host.title(of: model) + (server.isEmpty ? "" : " — " + server) + (count > 0 ? " (\(count.formatted()))" : "")
    }
}

/// The person's own name for an account; it stays on this device.
struct TaoAccountLocalNameField: View {
    let host: TaoAccountsHost
    let model: TaoAccountModel
    @State private var name = ""

    var body: some View {
        TextField(TaoAccountsText.localName, text: $name, prompt: Text(verbatim: model.accountName))
            .onAppear { name = host.localName(of: model) }
            .onChange(of: name) { host.setLocalName(name, of: model) }
    }
}

/// The switcher's bar over a screen that has none, and Add Account's Cancel.
private struct TaoAccountsBar: View {
    let host: TaoAccountsHost
    @State private var isAskingToDrop = false

    var body: some View {
        if host.adding != nil {
            bar {
                Button("Cancel") { host.cancelAdding() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Text(TaoAccountsText.add).font(.headline)
                Spacer()
                // As wide as Cancel, so the title is in the middle.
                Text("Cancel").hidden()
            }
        } else if host.coveringNeedsSwitcher {
            bar {
                if host.canDropShown {
                    Button("Cancel") { isAskingToDrop = true }
                }
                Spacer()
                Menu { TaoAccountMenuItems(host: host) } label: {
                    Label { Text(verbatim: host.title(of: host.shown)) } icon: { Image(systemName: "person.2") }
                }
                .fixedSize()
            }
            .alert(
                String(localized: "Sign out of \(host.title(of: host.shown))?", comment: "sign_out_title; the account's name"),
                isPresented: $isAskingToDrop
            ) {
                Button(String(localized: "Sign Out", comment: "The destructive button of the Sign Out question"), role: .destructive) {
                    if host.canDropShown { host.shown.finishSignOut() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(TaoSignOut.consequences)
            }
        }
    }

    private func bar(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(content: content)
            .padding(.horizontal, TaoUIMetrics.space[6])
            .padding(.vertical, TaoUIMetrics.space[4])
            .background(TaoUIColor.chatBackground)
            .tint(TaoUIColor.accentText)
    }
}

/// On the window's root, outside the shown account's view: these outlive a switch.
struct TaoAccountsPresentations: ViewModifier {
    @Bindable var host: TaoAccountsHost

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) { TaoAccountsBar(host: host) }
            .background {
                Color.clear.alert(Text(verbatim: host.notice ?? ""), isPresented: Binding(get: { host.notice != nil }, set: { if !$0 { host.notice = nil } })) {
                    Button("OK", role: .cancel) {}
                }
            }
            .background {
                Color.clear.alert(TaoAccountsText.limit(TaoAccountRegistry.limit), isPresented: $host.isLimitShown) {
                    Button("OK", role: .cancel) {}
                }
            }
            .background {
                Color.clear.confirmationDialog(
                    String(localized: "Which account?", comment: "choose_account: a contact link that fits several accounts"),
                    isPresented: Binding(get: { host.pendingLink != nil }, set: { if !$0 { host.pendingLink = nil } }),
                    titleVisibility: .visible, presenting: host.pendingLink
                ) { url in
                    ForEach(host.choices(for: url), id: \.scope.slot) { model in
                        Button { host.openPending(url, in: model) } label: { Text(verbatim: TaoAccountMenuItems.line(host, model)) }
                    }
                    Button("Cancel", role: .cancel) {}
                }
            }
            #if os(iOS)
            .background { Color.clear.sheet(isPresented: $host.isSwitcherShown) { TaoIOSAccountsSheet(host: host) } }
            #endif
    }
}

#if os(iOS)
/// The iPhone's **Accounts**: who is here, how many unread, and one more.
struct TaoIOSAccountsSheet: View {
    let host: TaoAccountsHost
    @Environment(\.dismiss) private var dismiss
    @State private var editMode = EditMode.inactive

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(host.models, id: \.scope.slot) { model in row(model) }
                        .onMove { from, to in
                            var slots = host.models.map(\.scope.slot)
                            slots.move(fromOffsets: from, toOffset: to)
                            host.reorder(slots)
                        }
                    if !editMode.isEditing {
                        Button {
                            dismiss()
                            host.addAccount()
                        } label: {
                            Label(TaoAccountsText.add, systemImage: "plus")
                        }
                    }
                } footer: {
                    Text(TaoAccountsText.footer)
                }
            }
            .environment(\.editMode, $editMode)
            .scrollContentBackground(.hidden)
            .background(TaoUIColor.chatBackground)
            .navigationTitle(Text(TaoAccountsText.accounts))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(editMode.isEditing ? "Done" : "Edit") { withAnimation { editMode = editMode.isEditing ? .inactive : .active } }
                }
                ToolbarItem(placement: .cancellationAction) {
                    if !editMode.isEditing { Button("Close") { dismiss() } }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(TaoUIColor.chatBackground)
        .tint(TaoUIColor.accentText)
        .taoIOSDemoStage("accounts")
    }

    @ViewBuilder
    private func row(_ model: TaoAccountModel) -> some View {
        let content = HStack(spacing: TaoUIMetrics.space[5]) {
            TaoAccountAvatar(host: host, model: model, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                if editMode.isEditing {
                    TaoAccountLocalNameField(host: host, model: model)
                } else {
                    Text(verbatim: host.title(of: model)).font(.headline).lineLimit(1)
                }
                Text(verbatim: host.host(of: model)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: TaoUIMetrics.space[3])
            if !editMode.isEditing {
                if host.unread(of: model) > 0 {
                    Text(host.unread(of: model), format: .number)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(TaoUIColor.accentFill, in: Capsule())
                }
                Image(systemName: "checkmark")
                    .foregroundStyle(TaoUIColor.accentText)
                    .opacity(model === host.shown ? 1 : 0)
            }
        }
        if editMode.isEditing {
            content
        } else {
            Button {
                dismiss()
                host.activate(model.scope.slot)
            } label: {
                content.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: host.spokenLabel(of: model)))
            .accessibilityAddTraits(model === host.shown ? .isSelected : [])
        }
    }
}

/// A long press on the Settings tab opens Accounts. SwiftUI gives a tab no gesture, so this one is put
/// on the tab bar itself and takes only a press in the last of its four parts.
struct TaoIOSSettingsTabPress: UIViewRepresentable {
    let action: () -> Void

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.action = action }

    final class Probe: UIView, UIGestureRecognizerDelegate {
        var action: () -> Void = {}
        private weak var press: UILongPressGestureRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let press { press.view?.removeGestureRecognizer(press) }
            // The tab bar is made in the same pass as this view, after it.
            DispatchQueue.main.async { [weak self] in self?.attach() }
        }

        private func attach() {
            guard press == nil, let window, let bar = Self.tabBar(in: window) else { return }
            let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed))
            press.delegate = self
            bar.addGestureRecognizer(press)
            self.press = press
        }

        private static func tabBar(in view: UIView) -> UITabBar? {
            (view as? UITabBar) ?? view.subviews.lazy.compactMap(tabBar).first
        }

        override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let bar = gesture.view else { return false }
            let place = gesture.location(in: bar).x / max(bar.bounds.width, 1)
            return bar.effectiveUserInterfaceLayoutDirection == .rightToLeft ? place < 0.25 : place > 0.75
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began { action() }
        }
    }
}
#else
/// The menu bar's **Account**: the switcher with ⌃1…⌃5.
struct TaoAccountCommands: Commands {
    let host: TaoAccountsHost

    var body: some Commands {
        CommandMenu(String(localized: "Account", comment: "The menu bar's menu of the accounts on this Mac")) {
            ForEach(Array(host.models.enumerated()), id: \.element.scope.slot) { position, model in
                Toggle(isOn: Binding(get: { model === host.shown }, set: { _ in host.activate(position: position) })) {
                    Text(verbatim: TaoAccountMenuItems.line(host, model))
                }
                .keyboardShortcut(KeyEquivalent(Character(String(position + 1))), modifiers: .control)
            }
            Divider()
            Button(TaoAccountsText.add + "…") { host.addAccount() }
        }
    }
}
#endif

#if DEBUG
extension TaoAccountsHost {
    /// `-TaoSDemoAccounts 2`: the demo's account and others with the same chats, on servers of their own.
    func installDemoAccounts() {
        let count = UserDefaults.standard.integer(forKey: "TaoSDemoAccounts")
        guard UserDefaults.standard.bool(forKey: "TaoSDemoMode"), count > 1, let first = models.first else { return }
        let others = (1..<min(count, TaoAccountRegistry.limit)).map { _ in
            TaoAccountModel(scope: TaoAppScope(slot: TaoAccountSlot.make(), places: places, registry: registry))
        }
        debugInstall([first] + others)
        for (model, name) in zip(others, ["Work", "Club", "School", "Studio"]) { setLocalName(name, of: model) }
        let arguments = UserDefaults.standard
        if arguments.bool(forKey: "TaoSDemoAccountsSheet") { isSwitcherShown = true }
        if arguments.bool(forKey: "TaoSDemoAddAccount") {
            // The demo gives every model its account; this one has none yet.
            addAccount { Self.debugForgetAccount($0) }
        }
        // `-TaoSDemoSignOut row|warning|only|offline`, on Settings › Account.
        if let step = arguments.string(forKey: "TaoSDemoSignOut") {
            first.serverCapabilities.insert(TaoSignOut.capability)
            let steps: [String: TaoSignOutState.Step] = ["warning": .warning(isOnlyDevice: false), "only": .warning(isOnlyDevice: true), "offline": .offline]
            first.scope.signOut.step = steps[step] ?? .idle
        }
        // `-TaoSDemoCover frozen|damaged`: a screen over the chats, with the switcher on it.
        switch arguments.string(forKey: "TaoSDemoCover") {
        case "frozen": first.frozenNotice = TaoFrozenNotice(frozenAt: 1_790_000_000_000)
        case "damaged":
            Self.debugForgetAccount(first)
            first.isSpaceDamaged = true
        default: break
        }
    }

    private static func debugForgetAccount(_ model: TaoAccountModel) {
        #if os(iOS)
        model.debugSetAccount(nil)
        model.debugSetFinishedOnboarding(false)
        #else
        model.debugForgetOwnAccount()
        #endif
    }
}
#endif
