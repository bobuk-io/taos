//
//  TaoAccountScope.swift
//  TaoS, TaoSiOS, TaoSiOSNotificationService
//
//  docs/client.md "Account spaces": everything one account keeps on this device — its keys, its
//  folders, its settings, the clock and the capabilities of its server, the key chains it has seen.
//  A model is made with a scope and passes it on; nothing that belongs to an account is static, so
//  two accounts in one process cannot reach each other's.
//

import Foundation
import os
import UserNotifications

/// Settings of one space. The primary space keeps the names every earlier build used; another
/// space's carry its slot. `store` nil (a hermetic launch) keeps nothing.
nonisolated struct TaoScopedDefaults: @unchecked Sendable {
    let store: UserDefaults?
    let slot: String

    init(_ store: UserDefaults?, slot: String = TaoAccountSlot.primary) {
        self.store = store
        self.slot = slot
    }

    func key(_ name: String) -> String { slot == TaoAccountSlot.primary ? name : name + "." + slot }

    func data(forKey name: String) -> Data? { store?.data(forKey: key(name)) }
    func string(forKey name: String) -> String? { store?.string(forKey: key(name)) }
    func integer(forKey name: String) -> Int { store?.integer(forKey: key(name)) ?? 0 }
    func stringArray(forKey name: String) -> [String]? { store?.stringArray(forKey: key(name)) }
    func dictionary(forKey name: String) -> [String: Any]? { store?.dictionary(forKey: key(name)) }
    func object(forKey name: String) -> Any? { store?.object(forKey: key(name)) }
    func set(_ value: Any?, forKey name: String) { store?.set(value, forKey: key(name)) }
    func removeObject(forKey name: String) { store?.removeObject(forKey: key(name)) }

    /// Every name kept through a scope, for the erase of the primary space while another account stays:
    /// its settings lie among the device's own and are told apart by name only.
    static let accountNames = [
        TaoWipe.markerKey, TaoFreeze.flagKey, TaoKeysLeftOut.flagKey, TaoKeysLeftOut.orderFlagKey, TaoKeyChains.learnedKey,
        "taos.signing-out", "taos.bannerExpanded",
        "taos.clock-offset", "taos.request-v2-origins", "taos.request-v3-origins", "taos.request-key-bound",
        "answered_secret_request_ids", "TaoIOSLeftAccount", "TaoIOSDidFinishOnboarding",
    ]
    private static let accountNamePrefixes = ["TaoIOSLiveLocationShares."]

    /// Takes this space's settings away; the device's and the other spaces' stay.
    func eraseAccount() {
        guard let store else { return }
        for key in store.dictionaryRepresentation().keys {
            let isOurs = slot == TaoAccountSlot.primary
                ? Self.accountNames.contains(key) || Self.accountNamePrefixes.contains { key.hasPrefix($0) }
                    && !key.split(separator: ".").dropFirst().contains { $0.count == 16 && TaoAccountSlot.isValid(String($0)) }
                : key.hasSuffix("." + slot)
            if isOurs { store.removeObject(forKey: key) }
        }
    }
}

/// Where a process keeps its accounts: the folders, the settings and the key store the scopes are
/// made from. The app and its extensions use `system()`; the tests make their own.
nonisolated struct TaoAccountPlaces: @unchecked Sendable {
    /// `Application Support/TaoS`; the primary space's root.
    var applicationSupport: URL
    /// `<App Group>` on the iPhone; nil on the Mac and in a build signed without it.
    var appGroup: URL?
    var defaults: UserDefaults?
    /// What the notification extension reads too: the App Group's settings on the iPhone.
    var sharedDefaults: UserDefaults?
    var keys: any TaoKeyStore
    var isHermetic: Bool
    /// The real places of the installed app: only then may an erase take what belongs to no space —
    /// `tmp`, the caches, the cookies, every setting.
    var isSystem = false
    /// Where the share sheet's suggestions go: iOS for the installed iPhone app, nowhere otherwise.
    var shareSuggestions: any TaoShareSuggestions = TaoNoShareSuggestions()
    /// Told after each step of an erase. For the tests, which cut an erase short there and launch again.
    var didEraseStep: (@Sendable (String) -> Void)?

    static func system() -> TaoAccountPlaces {
        #if os(iOS)
        let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TaoNotificationDirectory.appGroup)
        let shared = UserDefaults(suiteName: TaoNotificationDirectory.appGroup) ?? .standard
        #else
        let group: URL? = nil
        let shared = UserDefaults.standard
        #endif
        var places = TaoAccountPlaces(applicationSupport: TaoLocalStoreLayout.applicationSupportRoot, appGroup: group,
                                      defaults: .standard, sharedDefaults: shared, keys: TaoSystemKeyStore(), isHermetic: false, isSystem: true)
        #if os(iOS)
        places.shareSuggestions = TaoSystemShareSuggestions()
        #endif
        return places
    }

    /// A demo, a self-test, a test host: keys in memory, no settings, and a folder of its own under
    /// `tmp` that nothing is written to unless a check asks for it.
    static func hermetic() -> TaoAccountPlaces {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TaoSHermetic", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        return TaoAccountPlaces(applicationSupport: root.appendingPathComponent("TaoS", isDirectory: true), appGroup: nil,
                                defaults: nil, sharedDefaults: nil, keys: TaoMemoryKeyStore(), isHermetic: true)
    }

    /// The folder both the app and its extensions reach: the App Group's `TaoS`, or the app's own.
    var sharedRoot: URL { appGroup?.appendingPathComponent("TaoS", isDirectory: true) ?? applicationSupport }

    func localStore(slot: String) -> TaoLocalStore {
        TaoLocalStore(keySource: TaoKeychainLocalStoreKey(keys: keys, slot: slot))
    }

    func registry() -> TaoAccountRegistryFile {
        TaoAccountRegistryFile(url: isHermetic ? nil : sharedRoot.appendingPathComponent(TaoAccountRegistry.fileName), keys: keys)
    }
}

nonisolated class TaoAccountScope: @unchecked Sendable {
    let slot: String
    let places: TaoAccountPlaces
    let registry: TaoAccountRegistryFile
    let layout: TaoLocalStoreLayout
    let store: TaoLocalStore
    /// The app's settings of this space.
    let defaults: TaoScopedDefaults
    /// Its settings the notification extension reads and writes too: the clock, the freeze, the wipe
    /// marker, the `learned_at` marks.
    let sharedDefaults: TaoScopedDefaults
    let clock: TaoRequestClock
    let keyChains: TaoKeyChains
    let identity: TaoIdentityStore
    let pushContext: TaoPushContextStore
    let notificationDirectory: TaoNotificationDirectoryFile
    let attachments: TaoAttachmentStore
    /// docs/client.md "Sharing into TaoS": the chats the share sheet may send to.
    let shareTargets: TaoShareTargetsFile

    var isHermetic: Bool { places.isHermetic }

    private let retired = OSAllocatedUnfairLock(initialState: false)
    /// The space is erased, or about to be: what still runs for it writes nothing back.
    var isRetired: Bool { retired.withLock { $0 } }
    func retire() { retired.withLock { $0 = true } }

    init(slot: String = TaoAccountSlot.primary, places: TaoAccountPlaces, registry: TaoAccountRegistryFile? = nil,
         store: TaoLocalStore? = nil) {
        precondition(TaoAccountSlot.isValid(slot), "not a slot")
        self.slot = slot
        self.places = places
        self.registry = registry ?? places.registry()
        let root = TaoAccountSlot.directory(slot, in: places.applicationSupport)
        #if os(iOS)
        layout = .iOS(root: root, appGroup: places.appGroup, slot: slot)
        #else
        layout = .mac(root: root)
        #endif
        let store = store ?? places.localStore(slot: slot)
        self.store = store
        if places.isHermetic { _ = try? store.prepareKey() }
        defaults = TaoScopedDefaults(places.defaults, slot: slot)
        sharedDefaults = TaoScopedDefaults(places.sharedDefaults, slot: slot)
        clock = TaoRequestClock(defaults: sharedDefaults)
        keyChains = TaoKeyChains(clock: clock, learnedStore: sharedDefaults)
        identity = TaoIdentityStore(keys: places.keys, slot: slot)
        pushContext = TaoPushContextStore(keys: places.keys, slot: slot)
        let shared = TaoAccountSlot.directory(slot, in: places.sharedRoot)
        sharedRoot = shared
        notificationDirectory = TaoNotificationDirectoryFile(
            url: places.appGroup == nil ? nil : shared.appendingPathComponent("notification-directory.tsl"), store: store
        )
        shareTargets = TaoShareTargetsFile(
            url: places.appGroup == nil ? nil : shared.appendingPathComponent(TaoShareTargets.fileName), store: store,
            suggestions: places.shareSuggestions
        )
        attachments = TaoAttachmentStore(directory: places.isHermetic ? nil : layout.attachments, store: store)
    }

    /// This space's part of the folder the extensions reach.
    let sharedRoot: URL

    // MARK: The block list

    private var blockListURL: URL { sharedRoot.appendingPathComponent("block-list.tsl") }

    func loadBlockList(for accountID: String) -> Set<String>? {
        TaoBlockList.load(for: accountID, at: blockListURL, store: store)
    }

    func saveBlockList(_ blocked: Set<String>, for accountID: String) {
        TaoBlockList.save(blocked, for: accountID, at: blockListURL, store: store)
    }

    // MARK: The launch

    /// Whether another account is on this device, or cannot be ruled out: the registry, and the identities of
    /// the key store. A registry that is missing or does not open leaves it to the key store and the folders,
    /// and a key store that does not answer then rules nothing out. Asked **once, before an erase deletes
    /// anything**, and handed to every step of it: each step takes away what this is read from.
    func mayHaveOtherAccounts() -> Bool {
        let identities = places.keys.slots(of: .identity)
        if identities?.contains(where: { $0 != slot }) == true { return true }
        if case .registry(let known) = registry.read() { return known.spaces.contains { $0.slot != slot } }
        guard identities != nil else { return !isHermetic }
        return TaoLocalStoreLayout.holdsOtherSpaces(than: slot, in: [places.applicationSupport, places.sharedRoot])
    }

    /// What the launch asks before a missing identity is taken for a reason to erase.
    func bootEvidence() -> TaoLocalStoreBoot.Evidence {
        TaoLocalStoreBoot.Evidence(
            hasRegistry: registry.exists,
            mayHaveOtherIdentities: places.keys.slots(of: .identity).map { !$0.subtracting([slot]).isEmpty } ?? true,
            wasWiped: TaoWipe.readMarker(sharedDefaults) != nil,
            mayHaveOtherAccounts: mayHaveOtherAccounts()
        )
    }

    /// The launch of this space's local store. A space that turns out to hold no account loses the
    /// registry entry an earlier account (or an older build, which knows no registry) left.
    func boot(_ found: TaoIdentityStore.Lookup, stateOwner: (Data) -> String?) -> TaoLocalStoreBootOutcome {
        let identity: TaoLocalStoreBoot.Identity
        switch found {
        case .found: identity = .present
        case .missing: identity = .missing
        case .unanswered: identity = .unanswered
        case .unavailable, .damaged: return .unavailable
        }
        let evidence = bootEvidence()
        let outcome = TaoLocalStoreBoot.run(
            layout: layout, store: store, identity: identity, evidence: evidence,
            defaults: places.defaults ?? .standard, stateOwner: stateOwner
        )
        if identity != .present, outcome == .ready || outcome == .erased, registry.exists {
            registry.remove(slot: slot, keepingOthers: evidence.mayHaveOtherAccounts)
        }
        return outcome
    }

    /// The account of this space as it is now, in the registry (docs/client.md "Account spaces").
    @discardableResult
    func record(serverURL: String, accountID: String, deviceID: String, name: String? = nil) -> TaoAccountRegistry.Space? {
        guard !isHermetic, !isRetired, !serverURL.isEmpty else { return nil }
        return registry.record(slot: slot, serverURL: serverURL, accountID: accountID, deviceID: deviceID, name: name)
    }

    /// Erases the keys, the registry entry first: a launch that finds the entry without the keys
    /// takes the space for damaged. From here every sealed file is ciphertext without a key.
    func shredKeys(keepingOthers: Bool) {
        // While the list still opens: the suggestions iOS shows for this account go first.
        shareTargets.forget()
        registry.remove(slot: slot, keepingOthers: keepingOthers)
        places.didEraseStep?("registry")
        identity.clear()
        places.didEraseStep?("identity")
        store.eraseKey()
        places.didEraseStep?("store-key")
        pushContext.clear()
        // The app lock is the device's: its unlock time goes with the last account.
        if !keepingOthers { places.keys.delete(.appLock, slot: TaoAccountSlot.primary) }
        places.didEraseStep?("keys")
    }

    /// This space's folders. With the last account goes everything of the device, whichever space it was in:
    /// the inbox, and what an erase that was cut short left.
    func eraseFolders(keepingOthers: Bool) {
        // The snapshot keys of builds before the sealed store belong to the primary space.
        layout.eraseAll(defaults: slot == TaoAccountSlot.primary ? places.defaults : nil, keepingOthers: keepingOthers)
        if !keepingOthers, slot != TaoAccountSlot.primary {
            #if os(iOS)
            let whole = TaoLocalStoreLayout.iOS(root: places.applicationSupport, appGroup: places.appGroup)
            #else
            let whole = TaoLocalStoreLayout.mac(root: places.applicationSupport)
            #endif
            whole.eraseAll(defaults: places.defaults, keepingOthers: false)
        }
        places.didEraseStep?("folders")
    }

    /// What the registry calls this account; nil for a space it does not hold.
    var title: String? {
        guard case .registry(let known) = registry.read() else { return nil }
        return known.space(slot)?.title
    }

    /// This account's own line in a notification while others are here too.
    var titleAmongSeveral: String? {
        guard case .registry(let known) = registry.read(), known.hasSeveral else { return nil }
        return known.space(slot)?.title
    }

    func notificationThread(_ chatID: String) -> String { TaoNotificationThread.id(chatID, slot: slot) }

    /// After an order erased the space: the last account leaves the marker the erased screen shows;
    /// with others here the registry keeps the account's name, and the app says which one went.
    /// `title` was read before the keys were shredded.
    func finishErase(by: String, title: String?, keepingOthers: Bool, at date: Date = Date()) {
        defaults.eraseAccount()
        sharedDefaults.eraseAccount()
        places.didEraseStep?("settings")
        // Never a marker beside another account: to the launch it says that what is left may go.
        guard !keepingOthers else {
            registry.update { $0.erased = ($0.erased ?? []) + [title ?? ""] }
            return
        }
        TaoWipe.writeMarker(by: by, at: date, TaoScopedDefaults(places.sharedDefaults))
    }

    /// The account left this device on purpose (it was deleted): its keys and its registry entry go.
    /// The store key stays, for what belongs to the device.
    func forgetAccount() {
        let keepingOthers = mayHaveOtherAccounts()
        shareTargets.forget()
        registry.remove(slot: slot, keepingOthers: keepingOthers)
        places.didEraseStep?("registry")
        identity.clear()
        places.didEraseStep?("identity")
        pushContext.clear()
        keyChains.forgetAll()
        places.didEraseStep?("keys")
    }
}

/// Which space a push is for (docs/client.md "Account spaces", Pushes).
nonisolated enum TaoPushRoute: Equatable, Sendable {
    case space(slot: String)
    /// A tag no space here has: it was sent to an account that left. Nothing is shown.
    case gone
    /// An untagged push several accounts could own: it is shown without saying whose it is, and its
    /// tap only opens the app.
    case unclear

    /// `knows`: whether the space of this slot has the sender or the chat, asked only when the push
    /// carries no tag and several accounts are here.
    static func of(_ userInfo: [AnyHashable: Any], registry: TaoAccountRegistryFile.Reading,
                   knows: (_ slot: String, _ accountOrChatID: String) -> Bool = { _, _ in false }) -> TaoPushRoute {
        func string(_ key: String) -> String? { (userInfo[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        // Without a registry that opens there is one account here to ask.
        guard case .registry(let known) = registry, !known.spaces.isEmpty else { return .space(slot: TaoAccountSlot.primary) }
        if let tag = string("push_tag") { return known.space(pushTag: tag).map { .space(slot: $0.slot) } ?? .gone }
        if known.spaces.count == 1 { return .space(slot: known.spaces[0].slot) }
        if string("kind") == "wipe" {
            return known.spaces.first { $0.deviceID == string("device_id") }.map { .space(slot: $0.slot) } ?? .unclear
        }
        // A space whose broker took its tag gets none without it.
        let untagged = known.ordered.filter { $0.isTagged != true }
        let candidates = untagged.isEmpty ? known.ordered : untagged
        if candidates.count == 1 { return .space(slot: candidates[0].slot) }
        guard let subject = string("chat_id") ?? string("sender_account_id") else { return .unclear }
        let knowing = candidates.filter { knows($0.slot, subject) }
        return knowing.count == 1 ? .space(slot: knowing[0].slot) : .unclear
    }
}

/// Thread and local ids of notifications: the primary space's are those of every earlier build,
/// another's carry its slot, because the broker's are the same for a sender two accounts know.
nonisolated enum TaoNotificationThread {
    static let prefix = "taos-"

    static func id(_ chatID: String, slot: String) -> String { scoped(prefix + chatID, slot: slot) }

    /// The broker's thread id in this space.
    static func scoped(_ thread: String, slot: String) -> String {
        guard slot != TaoAccountSlot.primary, thread.hasPrefix(prefix), !thread.hasPrefix(prefix + slot + "-") else { return thread }
        return prefix + slot + "-" + thread.dropFirst(prefix.count)
    }

    /// The line under the title that names the account, before whatever stood there ("Work · Anna").
    static func subtitle(account: String, before author: String) -> String {
        author.isEmpty ? account : account + " · " + author
    }
}

/// The notifications of one space among those of the app. Made before its keys go: afterwards the
/// registry no longer says which tag was its own.
nonisolated struct TaoSpaceNotifications: Sendable {
    /// In a notification the app itself adds: its space. Never taken from a push, whose words are its
    /// server's: a push names its space by the tag.
    static let slotKey = "taos_slot"

    let slot: String
    let tag: String?
    let hasOthers: Bool
    /// Every other account's broker took its tag, so an untagged push can only be this one's.
    let ownsUntagged: Bool

    init(_ scope: TaoAccountScope) {
        slot = scope.slot
        if case .registry(let known) = scope.registry.read() {
            tag = known.space(scope.slot)?.pushTag
            hasOthers = known.spaces.contains { $0.slot != scope.slot }
            ownsUntagged = known.spaces.allSatisfy { $0.slot == scope.slot || $0.isTagged == true }
        } else {
            tag = nil
            hasOthers = scope.mayHaveOtherAccounts()
            ownsUntagged = !hasOthers
        }
    }

    func owns(userInfo: [AnyHashable: Any], thread: String, isPush: Bool) -> Bool {
        guard hasOthers else { return true }
        if let pushed = userInfo["push_tag"] as? String { return pushed == tag }
        if !isPush, let named = userInfo[Self.slotKey] as? String { return named == slot }
        if ownsUntagged, isPush { return true }
        return slot != TaoAccountSlot.primary && thread.hasPrefix(TaoNotificationThread.prefix + slot + "-")
    }

    func owns(_ request: UNNotificationRequest) -> Bool {
        owns(userInfo: request.content.userInfo, thread: request.content.threadIdentifier, isPush: request.trigger is UNPushNotificationTrigger)
    }

    /// Takes away what is shown for this space: all of it, or what `matching` picks.
    func removeDelivered(matching: @Sendable (UNNotificationRequest) -> Bool = { _ in true }) async {
        let center = UNUserNotificationCenter.current()
        let ids = await center.deliveredNotifications().map(\.request).filter { owns($0) && matching($0) }.map(\.identifier)
        if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }

    /// A chat's notifications: its thread as this space writes it, or as the broker did (the Mac shows
    /// a push as it came).
    func removeDelivered(chatID: String) async {
        let threads = [TaoNotificationThread.id(chatID, slot: slot), TaoNotificationThread.prefix + chatID]
        await removeDelivered { threads.contains($0.content.threadIdentifier) }
    }

    func removeDelivered(messageIDs: Set<String>) async {
        await removeDelivered { ($0.content.userInfo["message_id"] as? String).map(messageIDs.contains) == true }
    }

    func removePending() async {
        let center = UNUserNotificationCenter.current()
        let ids = await center.pendingNotificationRequests().filter(owns).map(\.identifier)
        if !ids.isEmpty { center.removePendingNotificationRequests(withIdentifiers: ids) }
    }
}
