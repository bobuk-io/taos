//
//  TaoMultiAccountTests.swift
//  TaoSTests
//
//  docs/client.md "Several accounts": two accounts on one device — an order against one leaves every
//  byte of the other, each push and link finds its account, the badge and the lock count all of them,
//  and signing out. Folders under `tmp`, a settings suite and keys in memory for every test.
//

import Foundation
import Testing
import UserNotifications
@testable import TaoS

/// A device whose accounts have files, settings and keys like real ones. The models do not read their
/// snapshot in a test, so each gets its account from here.
@MainActor
final class Phone {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("TaoAccounts-\(UUID().uuidString)", isDirectory: true)
    let keys = TaoMemoryKeyStore()
    let suite = "TaoAccounts-\(UUID().uuidString)"
    let defaults: UserDefaults
    private(set) var places: TaoAccountPlaces
    var onEraseStep: ((String) -> Void)?
    private(set) var accounts: [String: TaoAccount] = [:]
    private(set) var servers: [String: String] = [:]
    private(set) var names: [String: String] = [:]
    var host: TaoAccountsHost!

    init() {
        defaults = UserDefaults(suiteName: suite)!
        places = TaoTest.places(root: root, keys: keys, defaults: defaults)
        places.didEraseStep = { [weak self] step in MainActor.assumeIsolated { self?.onEraseStep?(step) } }
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }

    var registryURL: URL { places.sharedRoot.appendingPathComponent(TaoAccountRegistry.fileName) }

    /// The device as it is now, for a launch of its own.
    func copy() -> Phone {
        let other = Phone()
        try? FileManager.default.removeItem(at: other.root)
        try? FileManager.default.copyItem(at: root, to: other.root)
        for item in [TaoKeychainItem.identity, .localStore, .pushContext, .accounts, .appLock] {
            for slot in keys.slots(of: item) ?? [] {
                if case .found(let data) = keys.read(item, slot: slot) { _ = other.keys.write(data, item, slot: slot) }
            }
        }
        other.defaults.setPersistentDomain(defaults.persistentDomain(forName: suite) ?? [:], forName: other.suite)
        (other.accounts, other.servers, other.names) = (accounts, servers, names)
        return other
    }

    /// An account that was just added: its keys and its entry, and nothing written yet.
    func addWithoutFiles(_ slot: String, name: String, server: String) throws {
        let account = TaoAccount.generate(), scope = TaoAppScope(slot: slot, places: places)
        (accounts[slot], servers[slot], names[slot]) = (account, server, name)
        scope.identity.save(account)
        try scope.store.prepareKey()
        scope.record(serverURL: server, accountID: account.accountID, deviceID: "device-\(name)", name: name)
    }

    func add(_ slot: String, name: String, server: String) throws {
        let account = TaoAccount.generate(), scope = TaoAppScope(slot: slot, places: places)
        accounts[slot] = account
        servers[slot] = server
        names[slot] = name
        scope.identity.save(account)
        #expect(scope.boot(scope.identity.lookup()) { _ in account.accountID } == .ready)
        for path in ["client-state.tsl", "attachments/one.tsl", "history-accounts/old.tsl", "encrypted-file-cache/f.tsl", "file-vault/journal.tsl"] {
            try scope.store.write(Data("\(name) \(path)".utf8), to: scope.layout.root.appendingPathComponent(path), purpose: Self.purpose(path))
        }
        scope.pushContext.save(TaoPushContext(serverURL: server, accountID: account.accountID, deviceID: "device-\(name)", serverAdminAccountID: nil))
        scope.defaults.set("[\"\(name)\"]", forKey: "taos.bannerExpanded")
        scope.record(serverURL: server, accountID: account.accountID, deviceID: "device-\(name)", name: name)
    }

    /// The snapshot opens at a launch, so it is sealed as the app does it.
    private static func purpose(_ path: String) -> String { path == "client-state.tsl" ? "snapshot/state" : path }

    /// What a launch finds after the account left.
    func forget(_ slot: String) { accounts[slot] = nil }

    func launch() -> TaoAccountsHost {
        let host = TaoAccountsHost(places: places) { [unowned self] scope in
            let model = TaoClientModel(scope: scope)
            if let account = accounts[scope.slot] {
                model.debugInstallOwnAccount(account)
                model.serverURL = servers[scope.slot] ?? ""
                model.displayName = names[scope.slot] ?? ""
            }
            return model
        }
        TaoAccountsHost.current = host
        host.start()
        self.host = host
        return host
    }

    /// Every file, setting and key of the device but the registry, which is not one account's.
    func bytes() throws -> [String: Data] {
        var found: [String: Data] = [:]
        let base = root.resolvingSymlinksInPath().path + "/"
        for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) ?? .init() {
            let path = url.resolvingSymlinksInPath().path
            guard !path.hasSuffix(TaoAccountRegistry.fileName), let data = try? Data(contentsOf: url) else { continue }
            found["file " + path.dropFirst(base.count)] = data
        }
        for (key, value) in defaults.persistentDomain(forName: suite) ?? [:] {
            found["setting " + key] = try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
        }
        for slot in keys.slots(of: .identity) ?? [] {
            for item in [TaoKeychainItem.identity, .localStore, .pushContext] {
                if case .found(let data) = keys.read(item, slot: slot) { found["key \(item.service) \(slot)"] = data }
            }
        }
        return found
    }

    /// The part that is this slot's.
    func bytes(of slot: String) throws -> [String: Data] {
        let others = names.keys.filter { $0 != TaoAccountSlot.primary }
        return try bytes().filter { key, _ in
            slot == TaoAccountSlot.primary ? !others.contains { key.contains($0) } : key.contains(slot)
        }
    }
}

@MainActor
private final class Cuts {
    var steps: [(String, Phone)] = []
}

private func link(_ string: String) -> URL { URL(string: string)! }

@Suite(.serialized) @MainActor
struct TaoMultiAccountTests {
    private let slot = TaoAccountSlot.make()

    /// "Home" in `primary` and "Work" in a space of its own.
    private func phone(sameServer: Bool = false) throws -> Phone {
        let phone = Phone()
        try phone.add("primary", name: "Home", server: "https://home.example")
        try phone.add(slot, name: "Work", server: sameServer ? "https://home.example" : "https://work.example")
        _ = phone.launch()
        return phone
    }

    // MARK: An order against one account

    @Test(arguments: [false, true]) func aWipeOfOneAccountLeavesEveryByteOfTheOther(ofPrimary: Bool) async throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        let gone = ofPrimary ? "primary" : slot, kept = ofPrimary ? slot : "primary"
        let before = try phone.bytes(of: kept)
        #expect(before.count >= 9, "files, a setting and three keys: \(before.keys.sorted())")
        let goneBefore = try phone.bytes(of: gone)
        #expect(!goneBefore.isEmpty)

        let model = try #require(phone.host.model(slot: gone)), stays = try #require(phone.host.model(slot: kept))
        model.wipeThisDevice(by: "admin")

        #expect(try phone.bytes(of: kept) == before)
        #expect(try phone.bytes(of: gone).keys.sorted() == [])
        #expect(phone.keys.slots(of: .identity) == [kept] && phone.keys.slots(of: .localStore) == [kept])
        #expect(phone.host.models.count == 1 && phone.host.active === stays && stays.account != nil)
        #expect(phone.host.notice == "The account “\(ofPrimary ? "Home" : "Work")” was erased from this device.")
        #expect(TaoWipe.readMarker(TaoScopedDefaults(phone.defaults)) == nil, "a marker would let the launch erase the other")
        guard case .registry(let registry) = phone.host.registry.read() else { Issue.record("no registry"); return }
        #expect(registry.spaces.map(\.slot) == [kept] && registry.active == kept && registry.erased == nil)

        // The next launches, and what the erased model still tries to do.
        model.recordSpace(owner: "someone")
        for _ in 0..<2 {
            let again = phone.launch()
            #expect(again.models.map(\.scope.slot) == [kept] && again.notice == nil)
            let scope = again.active.scope
            #expect(scope.boot(scope.identity.lookup()) { _ in phone.accounts[kept]?.accountID } == .ready)
            #expect(try scope.store.read(scope.layout.root.appendingPathComponent("client-state.tsl"), purpose: "snapshot/state")
                    == Data("\(ofPrimary ? "Work" : "Home") client-state.tsl".utf8))
        }
        #expect(try phone.bytes(of: kept) == before)
    }

    /// The iPhone's extension carries out an order while the app is not running.
    @Test func aWipeInTheExtensionIsToldByTheApp() throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        let before = try phone.bytes(of: "primary")
        let scope = TaoAccountScope(slot: slot, places: phone.places)
        let title = scope.title
        let keepingOthers = scope.mayHaveOtherAccounts()
        #expect(keepingOthers, "another account stays")
        scope.shredKeys(keepingOthers: keepingOthers)
        scope.finishErase(by: "account", title: title, keepingOthers: keepingOthers)
        let host = phone.launch()
        #expect(host.models.map(\.scope.slot) == ["primary"] && host.notice == "The account “Work” was erased from this device.")
        #expect(try phone.bytes(of: "primary") == before)
        #expect(phone.launch().notice == nil, "told once")
    }

    @Test func theLastAccountWipedLeavesTheMarkerAsBefore() throws {
        let phone = Phone()
        defer { TaoAccountsHost.current = nil }
        try phone.add("primary", name: "Home", server: "https://home.example")
        let model = phone.launch().active
        model.wipeThisDevice(by: "admin")
        #expect(TaoWipe.readMarker(TaoScopedDefaults(phone.defaults))?.by == "admin")
        #expect(phone.host.active === model && model.wipeMarker != nil && phone.keys.slots(of: .identity) == [])
        #expect(try phone.bytes().keys.allSatisfy { $0.hasPrefix("setting ") })
    }

    // MARK: An account that has no files yet, and an erase cut short

    enum Leave: CaseIterable, Sendable { case wipe, deletion, signOut }

    private func leave(_ model: TaoClientModel, _ how: Leave) throws {
        switch how {
        case .wipe: model.wipeThisDevice(by: "admin")
        case .deletion: model.leaveAccount(try #require(model.account?.accountID), reason: .deletedElsewhere, notice: "gone")
        case .signOut: model.finishSignOut()
        }
    }

    /// Work was just added: keys and an entry in the registry, no folder under any root. `isRegistryLost`:
    /// the registry's file does not open, so only the keychain knows of it.
    private func phoneWithNewAccount(isRegistryLost: Bool = false) throws -> Phone {
        let phone = Phone()
        try phone.add("primary", name: "Home", server: "https://home.example")
        try phone.addWithoutFiles(slot, name: "Work", server: "https://work.example")
        if isRegistryLost { try Data("not sealed".utf8).write(to: phone.registryURL) }
        return phone
    }

    @Test(arguments: Leave.allCases, [false, true])
    func anAccountWithoutFilesOutlivesTheOther(how: Leave, isRegistryLost: Bool) throws {
        let phone = try phoneWithNewAccount(isRegistryLost: isRegistryLost)
        defer { TaoAccountsHost.current = nil }
        let model = try #require(phone.launch().model(slot: "primary"))
        #expect(phone.host.models.count == 2)
        // The launch makes empty folders; on the iPhone the second root has none until something is written.
        try? FileManager.default.removeItem(at: phone.root.appendingPathComponent("TaoS/spaces"))
        let before = try phone.bytes(of: slot)
        try leave(model, how)
        #expect(FileManager.default.fileExists(atPath: phone.registryURL.path), "the registry went with the other account in it")
        #expect(TaoWipe.readMarker(TaoScopedDefaults(phone.defaults)) == nil)
        #expect(try phone.bytes(of: slot) == before && phone.bytes(of: "primary").isEmpty)
        for _ in 0..<2 {
            let host = phone.launch()
            #expect(host.models.map(\.scope.slot) == [slot] && host.active.account?.accountID == phone.accounts[slot]?.accountID)
            #expect(host.active.scope.boot(host.active.scope.identity.lookup()) { _ in phone.accounts[slot]?.accountID } == .ready)
        }
    }

    /// Neither the registry nor the keychain says anything: nobody is ruled out.
    @Test func withoutAnAnswerAnotherAccountIsAssumed() throws {
        let phone = Phone()
        try phone.add("primary", name: "Home", server: "https://home.example")
        let scope = TaoAppScope(places: phone.places)
        #expect(!scope.mayHaveOtherAccounts(), "the registry opens and names one")
        try Data("not sealed".utf8).write(to: phone.registryURL)
        #expect(!TaoAppScope(places: phone.places).mayHaveOtherAccounts(), "the keychain has one identity")
        phone.keys.answer(.identity, with: .unavailable(errSecInteractionNotAllowed))
        let unsure = TaoAppScope(places: phone.places)
        #expect(unsure.mayHaveOtherAccounts())
        unsure.shredKeys(keepingOthers: true)
        TaoDeviceErase.eraseEverything(scope: unsure, keepingOthers: true)
        unsure.finishErase(by: "admin", title: nil, keepingOthers: true)
        #expect(FileManager.default.fileExists(atPath: phone.registryURL.path) && TaoWipe.readMarker(TaoScopedDefaults(phone.defaults)) == nil)
        #expect(!unsure.layout.holdsAccountFiles)
        phone.keys.answer(.identity, with: nil)
        // The files of a space nobody can name are such a sign too.
        let folder = phone.root.appendingPathComponent("TaoS/spaces/\(slot)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(TaoAppScope(places: phone.places).mayHaveOtherAccounts())
    }

    /// The iPhone keeps an account under two roots, and the registry in the second.
    @Test func theRootOfTheAppGroupIsJudgedLikeTheFirst() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TaoRoots-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("app/TaoS"), group = root.appendingPathComponent("group")
        let layout = TaoLocalStoreLayout.iOS(root: support, appGroup: group)
        let kept = ["app/TaoS/spaces/\(slot)/state/metadata.tsl", "group/TaoS/accounts.tsl", "group/SharedInbox/one.tsl"]
        let own = ["app/TaoS/state/metadata.tsl", "group/TaoS/block-list.tsl"]
        for path in kept + own {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        let exists = { (path: String) in FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) }
        layout.eraseAll(defaults: nil, keepingOthers: true)
        #expect(kept.allSatisfy(exists) && !own.contains(where: exists))
        layout.eraseAll(defaults: nil, keepingOthers: false)
        #expect(!kept.contains(where: exists))
    }

    /// The process ends after any step of an erase, and TaoS starts again.
    @Test(arguments: Leave.allCases, [false, true])
    func anEraseCutShortAnywhereKeepsTheOther(how: Leave, isRegistryLost: Bool) throws {
        for gone in ["primary", slot] {
            let kept = gone == "primary" ? slot : "primary"
            let phone = Phone()
            // In the first round the account that stays has no files, in the second it has.
            if gone == "primary" {
                try phone.add("primary", name: "Home", server: "https://home.example")
                try phone.addWithoutFiles(slot, name: "Work", server: "https://work.example")
            } else {
                try phone.add("primary", name: "Home", server: "https://home.example")
                try phone.add(slot, name: "Work", server: "https://work.example")
            }
            if isRegistryLost { try Data("not sealed".utf8).write(to: phone.registryURL) }
            let model = try #require(phone.launch().model(slot: gone))
            if gone == "primary" { try? FileManager.default.removeItem(at: phone.root.appendingPathComponent("TaoS/spaces")) }
            let before = try phone.bytes(of: kept)
            let cuts = Cuts()
            phone.onEraseStep = { cuts.steps.append(($0, phone.copy())) }
            try leave(model, how)
            phone.onEraseStep = nil
            #expect(Set(cuts.steps.map(\.0)).isSuperset(of: ["registry", "identity", "store-key", "folders", "settings"]))
            for (step, cut) in cuts.steps {
                #expect(TaoWipe.readMarker(TaoScopedDefaults(cut.defaults)) == nil, "\(gone) after \(step)")
                for launch in 1...2 {
                    if cut.keys.slots(of: .identity)?.contains(gone) != true { cut.forget(gone) }
                    let host = cut.launch()
                    let scope = try #require(host.model(slot: kept), "\(gone) after \(step), launch \(launch): the other is not opened").scope
                    #expect(scope.boot(scope.identity.lookup()) { _ in phone.accounts[kept]?.accountID } == .ready, "\(gone) after \(step)")
                    #expect(try cut.bytes(of: kept) == before, "\(gone) after \(step), launch \(launch)")
                }
                // With the registry open a launch also finishes what the erase had begun.
                if cut.accounts[gone] == nil, !isRegistryLost {
                    #expect(!TaoAppScope(slot: gone, places: cut.places).layout.holdsAccountFiles, "\(gone) after \(step): files stay")
                }
            }
            TaoAccountsHost.current = nil
        }
    }

    // MARK: Accounts of the device

    @Test func theAccountsAreThereAfterALaunch() throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        #expect(phone.host.models.map(\.scope.slot) == ["primary", slot] && phone.host.active.scope.slot == "primary")
        #expect(phone.host.active.isAccountShown && phone.host.model(slot: slot)?.isAccountShown == false)
        phone.host.activate(slot)
        #expect(phone.host.active.isAccountShown && phone.host.model(slot: "primary")?.isAccountShown == false)
        phone.host.reorder([slot, "primary"])
        let again = phone.launch()
        #expect(again.models.map(\.scope.slot) == [slot, "primary"] && again.active.scope.slot == slot, "the order and the choice stay")
        again.activate(position: 1)
        #expect(again.active.scope.slot == "primary")
        again.activate(position: 4)
        #expect(again.active.scope.slot == "primary", "no fifth account")
    }

    @Test func aRegistryOfTheEarlierBuildOpens() throws {
        let old = #"{"version":1,"active":"primary","spaces":[{"slot":"primary","server_url":"https://a.example","account_id":"abcdefghij","device_id":"d","push_tag":"t","order":0}]}"#
        let registry = try JSONDecoder().decode(TaoAccountRegistry.self, from: Data(old.utf8))
        #expect(registry.spaces[0].title == "abcdefgh" && registry.erased == nil && registry.spaces[0].isTagged == nil)
        #expect(try JSONDecoder().decode(TaoAccountRegistry.self, from: JSONEncoder().encode(registry)) == registry)
    }

    @Test func theLocalNameGoesFirstAndStaysHere() throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        let work = try #require(phone.host.model(slot: slot))
        phone.host.setLocalName("  Office ", of: work)
        #expect(phone.host.title(of: work) == "Office" && phone.host.titleAmongSeveral(of: work) == "Office")
        #expect(work.scope.titleAmongSeveral == "Office", "the extension reads the same")
        phone.host.setLocalName(" ", of: work)
        #expect(phone.host.localName(of: work).isEmpty && phone.host.title(of: work) == work.accountName)
    }

    @Test func addAccountOpensASpaceAndCancelLeavesNothing() throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        let before = try phone.bytes()
        phone.host.addAccount()
        let adding = try #require(phone.host.adding)
        #expect(phone.host.shown === adding && phone.host.models.count == 2 && phone.host.running.count == 3)
        #expect(!phone.host.active.isAccountShown)
        try adding.scope.store.prepareKey()
        try adding.scope.store.write(Data("x".utf8), to: adding.scope.layout.stateFiles[0].sealed, purpose: "snapshot/state")
        phone.host.cancelAdding()
        #expect(phone.host.adding == nil && phone.host.shown.scope.slot == "primary" && phone.host.active.isAccountShown)
        #expect(try phone.bytes() == before && phone.keys.slots(of: .localStore) == ["primary", slot])

        // The process ended during Add Account: the next launch sweeps it.
        let lost = TaoAppScope(slot: TaoAccountSlot.make(), places: phone.places)
        try lost.store.prepareKey()
        try lost.store.write(Data("x".utf8), to: lost.layout.stateFiles[0].sealed, purpose: "snapshot/state")
        _ = phone.launch()
        #expect(try phone.bytes() == before && phone.keys.slots(of: .localStore) == ["primary", slot])
    }

    @Test func anAddedAccountIsShownOnceItHasOne() throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        phone.host.addAccount()
        let adding = try #require(phone.host.adding), account = TaoAccount.generate()
        adding.debugInstallOwnAccount(account)
        adding.serverURL = "https://club.example"
        adding.recordSpace(owner: account.accountID)
        #expect(phone.host.adding == nil && phone.host.models.count == 3 && phone.host.active === adding)
        guard case .registry(let registry) = phone.host.registry.read() else { Issue.record("no registry"); return }
        #expect(registry.spaces.count == 3 && registry.active == adding.scope.slot)
        #expect(Set(registry.spaces.map(\.pushTag)).count == 3)
    }

    @Test func fiveAccountsAtMost() throws {
        let phone = Phone()
        defer { TaoAccountsHost.current = nil }
        try phone.add("primary", name: "1", server: "https://one.example")
        for number in 2...5 { try phone.add(TaoAccountSlot.make(), name: "\(number)", server: "https://one.example") }
        #expect(phone.launch().models.count == 5)
        phone.host.addAccount()
        #expect(phone.host.adding == nil && phone.host.isLimitShown)
    }

    // MARK: Independent

    @Test func oneFrozenAccountLeavesTheOther() throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        let home = phone.host.active, work = try #require(phone.host.model(slot: slot))
        for (model, unread) in [(home, 3), (work, 2)] {
            let peer = TaoAccount.generate()
            model.debugInstallFixture(contacts: [.init("Anna", peer.accountID, signingPublicKey: peer.signingPublicKey)], messages: [])
            for number in 0..<unread {
                _ = model.debugReceiveMessage(contactID: peer.accountID, text: "m", clientMessageID: "c\(number)", sortSequence: number + 1)
            }
        }
        #expect(phone.host.totalUnread == 5 && phone.host.hasUnreadElsewhere)
        home.debugApplyAccountFrozen(try #require(home.account?.accountID))
        #expect(home.frozenNotice != nil && work.frozenNotice == nil)
        #expect(phone.host.totalUnread == 2 && phone.host.unread(of: home) == 0)
        #expect(work.canWrite(to: try #require(work.contacts.first).id))
        #expect(work.scope.clock !== home.scope.clock)
    }

    /// The acceptance's "a dead server A does not delay B by more than a second".
    @Test func aDeadServerDoesNotHoldTheOther() async throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        let home = phone.host.active, work = try #require(phone.host.model(slot: slot))
        home.debugSetRequestHandler { _, _, _ in
            try await Task.sleep(for: .seconds(30))
            throw URLError(.timedOut)
        }
        var asked: [String] = []
        work.debugSetRequestHandler { method, path, _ in
            asked.append(method + " " + path)
            return Data(#"{"devices":[],"wiped":[]}"#.utf8)
        }
        work.debugSetServerCapabilities([TaoSignOut.capability])
        home.debugSetServerCapabilities([TaoSignOut.capability])
        let stuck = Task { let _: TaoDevicesPayload = try await home.signedRequest(method: "GET", path: "/v1/devices", body: Data()) }
        defer { stuck.cancel() }
        let start = ContinuousClock.now
        let _: TaoDevicesPayload = try await work.signedRequest(method: "GET", path: "/v1/devices", body: Data())
        #expect(ContinuousClock.now - start < .seconds(1) && asked == ["GET /v1/devices"])
    }

    @Test func bannersAreOneAccountsOwn() throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        let home = phone.host.active.scope, work = try #require(phone.host.model(slot: slot)).scope
        #expect(home.expandedBanners.contains("Home") && !work.expandedBanners.contains("Home"))
        work.expandedBanners.set(true, for: "anna")
        #expect(!home.expandedBanners.contains("anna"))
        #expect(phone.defaults.string(forKey: "taos.bannerExpanded") == "[\"Home\"]", "under the name of earlier builds")
        #expect(TaoExpandedBanners(defaults: work.defaults).contains("anna"))
    }

    // MARK: Pushes and notifications

    private func registry(_ phone: Phone) throws -> TaoAccountRegistry {
        guard case .registry(let known) = phone.host.registry.read() else { throw TaoClientError.invalidURL }
        return known
    }

    @Test func aPushOpensItsAccount() throws {
        let phone = try phone(sameServer: true)
        defer { TaoAccountsHost.current = nil }
        let known = try registry(phone)
        for space in known.spaces {
            #expect(phone.host.model(ofPush: ["push_tag": space.pushTag, "sender_account_id": "anna"])?.scope.slot == space.slot)
        }
        #expect(TaoAccountsHost.isGone(["push_tag": "of-an-account-that-left"]))
        #expect(phone.host.model(ofPush: ["push_tag": "of-an-account-that-left"]) == nil)

        // Brokers without tags: the account that knows the sender, or nobody's.
        let reading = TaoAccountRegistryFile.Reading.registry(known)
        #expect(TaoPushRoute.of(["sender_account_id": "anna"], registry: reading) == .unclear)
        #expect(TaoPushRoute.of(["sender_account_id": "anna"], registry: reading) { slot, id in slot != "primary" && id == "anna" } == .space(slot: slot))
        #expect(TaoPushRoute.of(["sender_account_id": "anna"], registry: reading) { _, _ in true } == .unclear)
        #expect(TaoPushRoute.of(["kind": "wipe", "device_id": "device-Work"], registry: reading) == .space(slot: slot))
        #expect(TaoPushRoute.of(["kind": "wipe", "device_id": "device-other"], registry: reading) == .unclear, "an order for nobody here erases nobody")
        // One broker took its tag, so what comes without one is the other's.
        phone.host.active.notePushTagTaken(true)
        #expect(TaoPushRoute.of(["sender_account_id": "stranger"], registry: phone.host.registry.read()) == .space(slot: slot))
    }

    @Test func aNotificationOfTheAppNamesItsSpaceAndAPushMayNot() throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        let work = try #require(phone.host.model(slot: slot))
        let request = TaoActionNotices.notice("text", chatID: "anna", title: "Anna", identifier: "x", in: work.scope)
        #expect(phone.host.model(of: request) === work)
        #expect(request.content.subtitle == "Work" && request.content.threadIdentifier == "taos-\(slot)-anna")
        let own = TaoSpaceNotifications(work.scope), others = TaoSpaceNotifications(phone.host.active.scope)
        #expect(own.owns(request) && !others.owns(request))
        #expect(!own.owns(userInfo: [TaoSpaceNotifications.slotKey: slot], thread: "taos-anna", isPush: true), "a server's word")
        let tag = try #require(try registry(phone).space(slot)?.pushTag)
        #expect(own.owns(userInfo: ["push_tag": tag], thread: "taos-anna", isPush: true))
        #expect(!others.owns(userInfo: ["push_tag": tag], thread: "taos-anna", isPush: true))
    }

    @Test func oneContactInTwoAccountsIsTwoConversations() {
        #expect(TaoNotificationThread.id("anna", slot: "primary") == "taos-anna")
        #expect(TaoNotificationThread.id("anna", slot: slot) == "taos-\(slot)-anna")
        #expect(TaoNotificationThread.scoped("taos-\(slot)-anna", slot: slot) == "taos-\(slot)-anna")
        #expect(TaoNotificationThread.subtitle(account: "Work", before: "Anna") == "Work · Anna")
        #expect(TaoNotificationThread.subtitle(account: "Work", before: "") == "Work")
    }

    // MARK: The lock

    @Test func oneAdminsExemptionDoesNotOpenTheLock() {
        let one = TaoAppLockPolicy.merged([(3600, true), (600, false)])
        #expect(one.interval == 600 && one.isExempt == false)
        let unread = TaoAppLockPolicy.merged([(3600, true), (nil, nil)])
        #expect(unread.isExempt != true, "a server that has not said it yet does not exempt")
        #expect(TaoAppLockPolicy.merged([(3600, true), (600, true)]).isExempt == true)
    }

    @Test func theSettingsNameTheServerThatKeepsTheLock() throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        phone.host.noteLock(of: phone.host.active, interval: 3600, isExempt: true)
        phone.host.noteLock(of: try #require(phone.host.model(slot: slot)), interval: 600, isExempt: false)
        #expect(phone.host.serversKeepingLock == ["work.example"])
    }

    // MARK: Links

    @Test func aContactLinkFindsItsAccount() throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        phone.host.open(link("taos://contact-bundle/ABCD?server=https://work.example"))
        #expect(phone.host.active.scope.slot == slot && phone.host.pendingLink == nil)
        phone.host.open(link("taos://contact-bundle/ABCD?server=https://other.example"))
        #expect(phone.host.notice == "This link is for the server other.example, and you have no account there.")
        let plain = link("taos://contact-bundle/ABCD")
        phone.host.open(plain)
        #expect(phone.host.pendingLink == plain && phone.host.choices(for: plain).map(\.scope.slot) == [slot, "primary"])
        phone.host.openPending(plain, in: phone.host.models[0])
        #expect(phone.host.pendingLink == nil && phone.host.active.scope.slot == "primary")
    }

    @Test func aContactBaukodeFindsItsAccount() throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        let work = try #require(phone.host.model(slot: slot)), first = phone.host.models[0]
        let mark = TaoCodePicture.serverMark("https://work.example")
        #expect(phone.host.owner(ofContactMark: mark, readBy: work) == .reader)
        #expect(phone.host.owner(ofContactMark: mark, readBy: first) == .others)
        let stranger = try #require((0...255).map { UInt8($0) }.first { mark in
            !phone.host.models.contains { TaoCodePicture.serverMark($0.serverURL) == mark }
        })
        #expect(phone.host.owner(ofContactMark: stranger, readBy: first) == .nobody)
        phone.host.openContactCode("AAECAwQFBgcICQoL", mark: mark)
        #expect(phone.host.active === work && phone.host.pendingLink == nil)
        // Two accounts on servers with this mark are asked about, and only they.
        first.serverURL = "https://work.example"
        #expect(phone.host.owner(ofContactMark: mark, readBy: work) == .others)
        phone.host.openContactCode("AAECAwQFBgcICQoL", mark: mark)
        let link = try #require(phone.host.pendingLink)
        #expect(phone.host.choices(for: link).count == 2)
    }

    @Test func aTransferOfAnAccountThatIsHereOpensIt() throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        var opened: TaoClientModel?
        let payload = try #require(phone.accounts[slot])
            .transferPayloadJSON(deviceID: "d", label: "L", serverURL: "https://work.example", now: .now).base64URLString()
        phone.host.addTransfer(payload) { opened = $0 }
        #expect(opened?.scope.slot == slot && phone.host.active === opened && phone.host.adding == nil)
        let other = try TaoAccount.generate()
            .transferPayloadJSON(deviceID: "d", label: "L", serverURL: "https://club.example", now: .now).base64URLString()
        phone.host.addTransfer(other) { opened = $0 }
        #expect(phone.host.adding != nil && opened === phone.host.adding, "one more account, and none is replaced")
    }

    @Test func anInvitationIsOneMoreAccount() throws {
        let phone = try phone()
        defer { TaoAccountsHost.current = nil }
        phone.host.open(link("taos://invite?server=https://club.example&code=AbCdEfGhIjKlMnOpQrStUv"))
        #expect(phone.host.adding != nil && phone.host.models.count == 2)
    }

    // MARK: Signing out

    /// `answer` for the sign-out; `devices` in the account's list besides this one.
    private func signingOut(others devices: Int, _ answer: @escaping () throws -> Data = { Data(#"{"signed_out":true}"#.utf8) }) throws
        -> (Phone, TaoClientModel, () -> [String]) {
        let phone = try phone()
        let model = try #require(phone.host.model(slot: slot))
        model.debugSetServerCapabilities([TaoSignOut.capability])
        var sent: [String] = []
        model.debugSetRequestHandler { method, path, body in
            if path.hasSuffix("/sign-out") {
                sent.append(String(decoding: body, as: UTF8.self))
                return try answer()
            }
            guard path == "/v1/devices" else { throw TaoClientError.invalidURL }
            let rows = ([model.deviceID] + (0..<devices).map { "other-\($0)" }).map { #"{"device_id":"\#($0)","label":"L"}"# }
            return Data(#"{"devices":[\#(rows.joined(separator: ","))],"wiped":[]}"#.utf8)
        }
        return (phone, model, { sent })
    }

    @Test func signingOutErasesOnlyThisAccount() async throws {
        let (phone, model, sent) = try signingOut(others: 1)
        defer { TaoAccountsHost.current = nil }
        let before = try phone.bytes(of: "primary")
        await model.beginSignOut()
        #expect(model.scope.signOut.step == .warning(isOnlyDevice: false) && sent().isEmpty, "nothing before the answer")
        await model.confirmSignOut(isOnlyDevice: false)
        #expect(sent() == ["{}"])
        #expect(try phone.bytes(of: slot).isEmpty && phone.bytes(of: "primary") == before)
        #expect(phone.host.models.map(\.scope.slot) == ["primary"] && phone.keys.slots(of: .identity) == ["primary"])
        #expect(phone.host.notice == "You signed out of “Work” on this device.")
    }

    @Test func theOnlyDeviceSaysSoOnlyAfterTheHardWarning() async throws {
        let (_, model, sent) = try signingOut(others: 0)
        defer { TaoAccountsHost.current = nil }
        await model.beginSignOut()
        #expect(model.scope.signOut.step == .warning(isOnlyDevice: true) && sent().isEmpty)
        await model.confirmSignOut(isOnlyDevice: true)
        #expect(sent() == [#"{"last_device":true}"#] && model.account == nil)
    }

    /// The other device was erased between the list and the request.
    @Test func aRefusalForTheLastDeviceAsksAgain() async throws {
        let (phone, model, sent) = try signingOut(others: 1) { throw TaoClientError.lastDevice }
        defer { TaoAccountsHost.current = nil }
        await model.beginSignOut()
        await model.confirmSignOut(isOnlyDevice: false)
        #expect(sent() == ["{}"] && model.scope.signOut.step == .warning(isOnlyDevice: true))
        #expect(model.account != nil && phone.host.models.count == 2 && !TaoSignOut.wasSent(model.scope.defaults))
    }

    @Test func aLostAnswerIsRepeatedAndSignedOutIsSuccess() async throws {
        var tries = 0
        let (phone, model, _) = try signingOut(others: 1) {
            tries += 1
            throw tries == 1 ? URLError(.networkConnectionLost) as any Error : TaoClientError.deviceSignedOut
        }
        defer { TaoAccountsHost.current = nil }
        await model.beginSignOut()
        await model.confirmSignOut(isOnlyDevice: false)
        #expect(model.scope.signOut.step == .offline && TaoSignOut.wasSent(model.scope.defaults))
        guard case .found = phone.keys.read(.identity, slot: slot) else { Issue.record("the key a repeat needs is gone"); return }
        model.scope.signOut.step = .idle
        await model.confirmSignOut(isOnlyDevice: false)
        #expect(tries == 2 && model.account == nil && phone.host.models.count == 1)
    }

    @Test func withoutTheServerThePersonDecides() async throws {
        let (phone, model, _) = try signingOut(others: 1) { throw URLError(.cannotConnectToHost) }
        defer { TaoAccountsHost.current = nil }
        model.signOutWithoutServer()
        #expect(model.account != nil, "only from the offline question")
        await model.beginSignOut()
        await model.confirmSignOut(isOnlyDevice: false)
        model.signOutWithoutServer()
        #expect(model.account == nil && phone.host.models.count == 1)
    }

    @Test func aBrokerWithoutTheRouteShowsNoAction() async throws {
        let (_, model, sent) = try signingOut(others: 1)
        defer { TaoAccountsHost.current = nil }
        model.debugSetServerCapabilities(["device-wipe"])
        #expect(!model.supportsSignOut)
        await model.beginSignOut()
        #expect(model.scope.signOut.step == .idle && sent().isEmpty)
    }

    @Test func theLastAccountSignsOutToTheFirstRun() async throws {
        let phone = Phone()
        defer { TaoAccountsHost.current = nil }
        try phone.add("primary", name: "Home", server: "https://home.example")
        let model = phone.launch().active
        phone.forget("primary")
        model.finishSignOut()
        #expect(phone.host.models.count == 1 && phone.host.active !== model && phone.host.active.account == nil)
        #expect(phone.host.active.scope.slot == "primary" && !phone.host.active.scope.isRetired)
        #expect(try phone.bytes().isEmpty)
    }

    @Test func theFeedSaysThatADeviceSignedOut() throws {
        let row = #"{"id":7,"code":"device.signed_out","category":"security","params":{"device_id":"d-1","label":"Anna's iPad"},"created_at":1}"#
        let message = try JSONDecoder().decode(TaoSystemMessage.self, from: Data(row.utf8))
        #expect(TaoSystemMessageText.words(for: message) == "Anna's iPad signed out of the account.")
    }
}
