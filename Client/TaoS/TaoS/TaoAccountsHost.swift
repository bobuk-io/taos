//
//  TaoAccountsHost.swift
//  TaoS, TaoSiOS
//
//  docs/client.md "Several accounts": the accounts of this process. One model per space, each with
//  its own scope, session and errors; the interface shows one of them. The host decides which, adds
//  and takes away spaces, and gives a notification, a link and the badge to the right one.
//

import Foundation
import SwiftUI
import UserNotifications

#if os(iOS)
typealias TaoAccountModel = TaoIOSModel
#else
typealias TaoAccountModel = TaoClientModel
#endif

@MainActor @Observable
final class TaoAccountsHost {
    /// Set once at launch: a push or a call may come before any window is there.
    @ObservationIgnored static var current: TaoAccountsHost?

    @ObservationIgnored let places: TaoAccountPlaces
    @ObservationIgnored let registry: TaoAccountRegistryFile
    @ObservationIgnored private let makeModel: @MainActor (TaoAppScope) -> TaoAccountModel

    /// In the switcher's order; never empty once `start` ran. The first run is one model without an
    /// account.
    private(set) var models: [TaoAccountModel] = []
    private var activeSlot = TaoAccountSlot.primary
    /// Add Account: a space that has no account yet. It joins `models` when it gets one.
    private(set) var adding: TaoAccountModel?
    /// The registry's entries as last read: the names people gave their accounts.
    private var entries: [String: TaoAccountRegistry.Space] = [:]

    /// The answer to something that happened to an account that is not here to say it itself.
    var notice: String?
    /// docs/client-ui.md "Which account?": a contact link that names no server, with several accounts.
    var pendingLink: URL?
    /// The server mark of the contact's Baukode `pendingLink` came from.
    @ObservationIgnored private var pendingMark: UInt8?
    /// `accounts_limit`, after Add Account.
    var isLimitShown = false
    /// The Accounts sheet of the iPhone.
    var isSwitcherShown = false

    init(places: TaoAccountPlaces, makeModel: @escaping @MainActor (TaoAppScope) -> TaoAccountModel = { TaoAccountModel(scope: $0) }) {
        self.places = places
        self.makeModel = makeModel
        registry = places.registry()
    }

    // MARK: The launch

    /// One model per space. A space the registry does not name but whose identity is here (a build
    /// without spaces made it, or the registry was lost) is opened too; what an interrupted Add
    /// Account or erase left behind goes.
    func start() {
        let identities = places.keys.slots(of: .identity)
        var slots: [String] = []
        let known: TaoAccountRegistry? = if case .registry(let known) = registry.read() { known } else { nil }
        slots = known?.ordered.map(\.slot) ?? []
        for slot in (identities ?? []).sorted(by: Self.primaryFirst) where !slots.contains(slot) && TaoAccountSlot.isValid(slot) {
            slots.append(slot)
        }
        if slots.isEmpty { slots = [TaoAccountSlot.primary] }
        models = slots.map(open)
        // A space the launch found empty (its account left while this was not running) is no account.
        let empty = models.filter { $0.account == nil && !$0.isSpaceDamaged && $0.snapshotOwnershipError == nil }
        if empty.count < models.count { models.removeAll { model in empty.contains { $0 === model } } }
        else if models.count > 1 || models[0].scope.slot != TaoAccountSlot.primary {
            models = [models.first { $0.scope.slot == TaoAccountSlot.primary } ?? open(TaoAccountSlot.primary)]
        }
        if known != nil, let identities { sweep(keeping: identities) }
        readRegistry()
        activeSlot = known.flatMap { known in models.first { $0.scope.slot == known.active }?.scope.slot } ?? models[0].scope.slot
        for model in models where model !== active { model.setAccountShown(false) }
        tellErased()
        updateLock()
    }

    private static func primaryFirst(_ a: String, _ b: String) -> Bool {
        a == TaoAccountSlot.primary || b != TaoAccountSlot.primary && a < b
    }

    private func open(_ slot: String) -> TaoAccountModel { makeModel(TaoAppScope(slot: slot, places: places, registry: registry)) }

    /// Store keys and folders of other spaces than those open or holding an identity: an Add Account
    /// that ended with the process. Only with a registry that opens and a key store that answers.
    private func sweep(keeping identities: Set<String>) {
        guard case .registry(let known) = registry.read(), let keys = places.keys.slots(of: .localStore) else { return }
        let kept = identities.union(known.spaces.map(\.slot)).union(models.map(\.scope.slot))
        // The keys go before the files, so an erase that was cut short may have left only files.
        var left = keys.union(TaoLocalStoreLayout.otherSpaces(than: TaoAccountSlot.primary, in: [places.applicationSupport, places.sharedRoot]))
        if !kept.contains(TaoAccountSlot.primary),
           TaoAppScope(slot: TaoAccountSlot.primary, places: places, registry: registry).layout.holdsAccountFiles {
            left.insert(TaoAccountSlot.primary)
        }
        for slot in left.subtracting(kept) where TaoAccountSlot.isValid(slot) {
            TaoAppScope(slot: slot, places: places, registry: registry).erase()
        }
    }

    // MARK: Which one is shown

    var active: TaoAccountModel { models.first { $0.scope.slot == activeSlot } ?? models[0] }
    /// What the interface shows: the account, or Add Account's first run.
    var shown: TaoAccountModel { adding ?? active }
    /// Everybody who has a session to run.
    var running: [TaoAccountModel] { models + (adding.map { [$0] } ?? []) }
    var hasSeveral: Bool { models.count > 1 }

    func model(slot: String) -> TaoAccountModel? { models.first { $0.scope.slot == slot } }

    func activate(_ slot: String) {
        guard let next = model(slot: slot) else { return }
        cancelAdding()
        guard slot != activeSlot else { return }
        active.setAccountShown(false)
        activeSlot = slot
        registry.update { $0.active = slot }
        show(next)
    }

    /// ⌃1…⌃5.
    func activate(position: Int) {
        guard models.indices.contains(position) else { return }
        activate(models[position].scope.slot)
    }

    private func show(_ model: TaoAccountModel) {
        TaoYouTubePresenter.shared.scope = model.scope
        model.setAccountShown(true)
    }

    /// The names, the order and the numbers of the switcher.
    func reorder(_ slots: [String]) {
        models.sort { (slots.firstIndex(of: $0.scope.slot) ?? .max) < (slots.firstIndex(of: $1.scope.slot) ?? .max) }
        registry.update { registry in
            for index in registry.spaces.indices {
                registry.spaces[index].order = slots.firstIndex(of: registry.spaces[index].slot) ?? registry.spaces.count
            }
        }
        readRegistry()
    }

    /// The person's own name for the account; without one, the name its server knows.
    func title(of model: TaoAccountModel) -> String {
        // A damaged space has no account to ask; the registry still knows whose it was.
        localName(of: model).nilIfEmpty ?? (model.account == nil ? entries[model.scope.slot]?.title : nil) ?? model.accountName
    }

    func localName(of model: TaoAccountModel) -> String {
        entries[model.scope.slot]?.localName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    func setLocalName(_ name: String, of model: TaoAccountModel) {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.localNameLimit))
        registry.updateSpace(model.scope.slot) { $0.localName = trimmed.nilIfEmpty }
        if places.isHermetic {
            var entry = entries[model.scope.slot] ?? TaoAccountRegistry.Space(
                slot: model.scope.slot, serverURL: "", accountID: "", deviceID: "", pushTag: "", order: 0)
            entry.localName = trimmed.nilIfEmpty
            entries[model.scope.slot] = entry
        }
        readRegistry()
    }

    static let localNameLimit = 40

    /// `composer_as`, the chat list's title, a call's line: only with several accounts.
    func titleAmongSeveral(of model: TaoAccountModel) -> String? { hasSeveral ? title(of: model) : nil }

    private func readRegistry() {
        guard case .registry(let known) = registry.read() else { return }
        let next = Dictionary(known.spaces.map { ($0.slot, $0) }, uniquingKeysWith: { first, _ in first })
        if next != entries { entries = next }
    }

    // MARK: Numbers

    /// A frozen or damaged account counts nothing.
    func unread(of model: TaoAccountModel) -> Int {
        model.frozenNotice != nil || model.isSpaceDamaged ? 0 : model.totalUnreadCount
    }

    var totalUnread: Int { models.reduce(0) { $0 + unread(of: $1) } }
    /// The dot on the active account's avatar.
    var hasUnreadElsewhere: Bool { models.contains { $0 !== active && unread(of: $0) > 0 } }

    // MARK: Add Account

    var isFull: Bool { models.filter { $0.account != nil }.count >= TaoAccountRegistry.limit }

    /// The first run in a space of its own. `then` runs with the model that will hold the account:
    /// the present one while it has none.
    func addAccount(then: ((TaoAccountModel) -> Void)? = nil) {
        isSwitcherShown = false
        if let adding { then?(adding); return }
        if active.account == nil, !active.isSpaceDamaged, active.snapshotOwnershipError == nil { then?(active); return }
        guard !isFull else {
            isLimitShown = true
            return
        }
        let next = open(TaoAccountSlot.make())
        active.setAccountShown(false)
        adding = next
        show(next)
        then?(next)
    }

    /// Cancel of Add Account: a space without an account leaves nothing behind.
    func cancelAdding() {
        guard let model = adding, model.account == nil else { return }
        adding = nil
        model.setAccountShown(false)
        retire(model)
        show(active)
    }

    /// A model saved an account: the one being added is one of the accounts from now on.
    func didRecord(_ recorded: any TaoScopedHost) {
        if let model = adding, model === recorded {
            adding = nil
            models.append(model)
            activeSlot = model.scope.slot
            registry.update { $0.active = model.scope.slot }
            updateLock()
        }
        readRegistry()
    }

    /// docs/client.md "Several accounts", Links: the account is here already, in any space.
    /// The registry answers for a model that is still reading its account.
    func model(holding accountID: String) -> TaoAccountModel? {
        models.first { ($0.account?.accountID ?? entries[$0.scope.slot]?.accountID) == accountID }
    }

    // MARK: Leaving

    /// Whether the space of this model goes with its account. The last account's `primary` space
    /// stays, as it did before there were several: the first run or the erased screen follows in it.
    func retires(_ model: any TaoScopedHost) -> Bool {
        models.contains { $0 === model } && (models.count > 1 || model.scope.slot != TaoAccountSlot.primary)
    }

    /// The account of `model` left and its space is erased. The next in order is shown; with none
    /// left the first run starts in `primary`.
    func didLeave(_ model: AnyObject, notice: String?) {
        guard let index = models.firstIndex(where: { $0 === model }) else { return }
        let model = models[index]
        let wasActive = model === active
        model.setAccountShown(false)
        model.scope.retire()
        models.remove(at: index)
        if models.isEmpty { models = [open(TaoAccountSlot.primary)] }
        if wasActive {
            activeSlot = models[0].scope.slot
            registry.update { $0.active = activeSlot }
            if adding == nil { show(active) }
        }
        if let notice, !notice.isEmpty { self.notice = notice }
        readRegistry()
        active.publishTotalUnread(force: true)
        updateLock()
    }

    private func retire(_ model: TaoAccountModel) {
        model.scope.retire()
        if !places.isHermetic { model.scope.erase() }
    }

    /// `space_erased` for what an order erased, here or in the notification extension.
    func tellErased() {
        guard case .registry(let known) = registry.read(), let names = known.erased, !names.isEmpty else { return }
        registry.update { $0.erased = nil }
        notice = names.map(Self.erasedNotice).joined(separator: "\n")
    }

    static func erasedNotice(_ name: String) -> String {
        String(localized: "The account “\(name)” was erased from this device.", comment: "space_erased: an order erased one of several accounts; its name")
    }

    // MARK: The app lock (docs/client.md "App lock")

    /// What one account's server asks. nil leaves the last value.
    func noteLock(of model: TaoAccountModel, interval: TimeInterval? = nil, isExempt: Bool? = nil) {
        registry.updateSpace(model.scope.slot) { space in
            if let interval { space.lockInterval = interval }
            if let isExempt { space.lockExempt = isExempt }
        }
        readRegistry()
        #if os(iOS)
        if entries[model.scope.slot] == nil, !hasSeveral {
            // A registry that cannot be written: one account here, and its server's word counts.
            if let interval { TaoIOSAppLock.shared.setMinInterval(interval) }
            if let isExempt { TaoIOSAppLock.shared.setAdminExempt(isExempt) }
        }
        #endif
        updateLock()
    }

    private var lockSpaces: [TaoAccountRegistry.Space] { models.compactMap { entries[$0.scope.slot] } }

    /// The shortest interval, and the exemption only when every account's admin gives it.
    func updateLock() {
        #if os(iOS)
        guard !places.isHermetic else { return }
        let lock = TaoIOSAppLock.shared
        lock.setHasAccount(models.contains(where: \.hasAccountForAppLock))
        let rule = TaoAppLockPolicy.merged(lockSpaces.map { ($0.lockInterval, $0.lockExempt) })
        if let interval = rule.interval { lock.setMinInterval(interval) }
        if let isExempt = rule.isExempt { lock.setAdminExempt(isExempt) }
        #endif
    }

    /// The servers that keep the lock on while another's admin exempts this device.
    var serversKeepingLock: [String] {
        guard lockSpaces.contains(where: { $0.lockExempt == true }) else { return [] }
        return lockSpaces.filter { $0.lockExempt != true }.map { TaoServerAddress.displayHost($0.serverURL) }
    }

    // MARK: Pushes and notifications

    private func route(_ userInfo: [AnyHashable: Any]) -> TaoPushRoute {
        TaoPushRoute.of(userInfo, registry: registry.read()) { slot, id in
            self.model(slot: slot)?.contacts.contains { $0.id == id } == true
        }
    }

    /// The account a push is for; nil when it was sent to one that left, or says too little.
    func model(ofPush userInfo: [AnyHashable: Any]) -> TaoAccountModel? {
        guard case .space(let slot) = route(userInfo) else { return nil }
        return model(slot: slot)
    }

    func scope(ofPush userInfo: [AnyHashable: Any]) -> TaoAppScope? { model(ofPush: userInfo)?.scope }

    /// The same for a notification: one the app itself added names its space, a pushed one never may.
    func model(of request: UNNotificationRequest) -> TaoAccountModel? {
        let userInfo = request.content.userInfo
        let isPush = request.trigger is UNPushNotificationTrigger
        if !isPush, let slot = userInfo[TaoSpaceNotifications.slotKey] as? String { return model(slot: slot) }
        if !isPush, let call = userInfo["call_id"] as? String { return models.first { $0.calls.session?.id == call } }
        return model(ofPush: userInfo)
    }

    /// Whether a push or a notification is for an account that left. Without a host (a test) nothing is.
    static func isGone(_ userInfo: [AnyHashable: Any]) -> Bool {
        current.map { $0.route(userInfo) == .gone } ?? false
    }

    // MARK: Calls

    /// One call on the device: the account that has it, or whose last one is still on the screen.
    var modelOnCall: TaoAccountModel? {
        models.first { $0.calls.session.map { $0.phase != .ended } == true } ?? models.first { $0.calls.session != nil }
    }

    /// Whose call the call screen, the call window and CallKit act on: the account that has one, whichever
    /// is shown; without a call the shown one, for the alerts of a call that could not start.
    var callModel: TaoAccountModel { modelOnCall ?? shown }

    /// Whether another account than the engine's has a call that is not over.
    static func isOnCall(besides engine: TaoCallEngine) -> Bool {
        guard let models = current?.running, models.contains(where: { $0.calls === engine }) else { return false }
        return models.contains { $0.calls !== engine && $0.calls.session.map { $0.phase != .ended } == true }
    }

    // MARK: Links

    /// Every `taos://` link comes here. An invitation or a transfer always means one more account, a
    /// contact link the account it is opened for, a safety code the account it is about.
    func open(_ url: URL) {
        guard !places.isHermetic, url.scheme?.lowercased() == "taos" else { return shown.open(url) }
        if TaoInviteLink.parseLink(url.absoluteString) != nil {
            // An account its server has not taken yet waits for this very link.
            if active.inviteRefusal != nil { return active.open(url) }
            return addAccount { $0.open(url) }
        }
        #if os(iOS)
        if let shareID = TaoShareInbox.id(fromLink: url) {
            if let owner = models.first(where: { TaoShareInbox.share(id: shareID, store: $0.scope.store) != nil }) { activate(owner.scope.slot) }
            return active.open(url)
        }
        #endif
        switch try? TaoQRCodePayload.parse(url.absoluteString) {
        case .accountTransfer(let payload):
            addTransfer(payload) { $0.open(url) }
        case .transferInvitation:
            addAccount { $0.open(url) }
        case .contactBundle:
            openContactLink(url)
        case .safetyCode(let a, let b, _):
            if let owner = model(holding: a) ?? model(holding: b) { activate(owner.scope.slot) }
            active.open(url)
        default:
            active.open(url)
        }
    }

    /// The transferred account's own space when it is here already, else a new one.
    func addTransfer(_ payload: String, then: @escaping (TaoAccountModel) -> Void) {
        let incoming = try? TaoAccount.importTransferPayload(payload, now: active.scope.clock.now()).account.accountID
        guard let incoming, let owner = model(holding: incoming) else { return addAccount(then: then) }
        activate(owner.scope.slot)
        then(owner)
    }

    private func openContactLink(_ url: URL) {
        let accounts = models.filter { $0.account != nil }
        let server = Self.server(of: url)
        let there = server.map { server in accounts.filter { TaoServerAddress.same($0.serverURL, server) } } ?? accounts
        if let server, there.isEmpty, !accounts.isEmpty {
            notice = String(localized: "This link is for the server \(TaoServerAddress.displayHost(server)), and you have no account there.", comment: "link_other_server: a contact link opened on a device without an account on its server; the server's host")
        } else if there.count > 1 {
            pendingMark = nil
            pendingLink = url
        } else {
            openPending(url, in: there.first ?? active)
        }
    }

    /// The accounts `choose_account` offers for the link, the active one first.
    func choices(for url: URL) -> [TaoAccountModel] {
        let server = Self.server(of: url)
        let fitting = models.filter { model in
            model.account != nil && server.map { TaoServerAddress.same(model.serverURL, $0) } ?? true
                && pendingMark.map { TaoCodePicture.serverMark(model.serverURL) == $0 } ?? true
        }
        return fitting.filter { $0 === active } + fitting.filter { $0 !== active }
    }

    /// Whose a contact's Baukode is, by the mark of its server.
    enum ContactCodeOwner {
        /// The account that read it, and no other.
        case reader
        /// Another account, or several to ask about: `openContactCode`.
        case others
        /// Nobody here: no server is asked.
        case nobody
    }

    func owner(ofContactMark mark: UInt8, readBy reader: TaoAccountModel) -> ContactCodeOwner {
        let there = running.filter { $0.account != nil && TaoCodePicture.serverMark($0.serverURL) == mark }
        guard let first = there.first else { return .nobody }
        return there.count == 1 && first === reader ? .reader : .others
    }

    /// The code as a link, for the account whose server has the mark; several are asked about.
    func openContactCode(_ code: String, mark: UInt8) {
        guard let segment = taoPathSegment(code), let url = URL(string: "taos://contact-bundle/\(segment)") else { return }
        let there = models.filter { $0.account != nil && TaoCodePicture.serverMark($0.serverURL) == mark }
        if there.count > 1 {
            pendingMark = mark
            pendingLink = url
        } else if let only = there.first {
            openPending(url, in: only)
        }
    }

    func openPending(_ url: URL, in model: TaoAccountModel) {
        pendingLink = nil
        pendingMark = nil
        activate(model.scope.slot)
        model.open(url)
    }

    /// `?server=` of a contact link; links without it are what every client makes today.
    static func server(of url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "server" }?.value
            .flatMap(TaoServerAddress.normalized)
    }

    #if DEBUG
    /// Demo and tests: accounts that no registry names.
    func debugInstall(_ models: [TaoAccountModel], active slot: String? = nil) {
        self.models = models
        activeSlot = slot ?? models[0].scope.slot
        for model in models { model.setAccountShown(model === active) }
    }
    #endif
}

/// The sessions of every account, whichever is shown: a child of the root view, so they live as long as
/// a window does, and each starts again on its own account's changes only.
struct TaoAccountSessions: View {
    let host: TaoAccountsHost

    var body: some View {
        ForEach(host.running, id: \.scope.slot) { model in
            Color.clear
                .frame(width: 0, height: 0)
                .task(id: model.sessionTaskID) { await model.startClientSession() }
        }
        .accessibilityHidden(true)
    }
}
