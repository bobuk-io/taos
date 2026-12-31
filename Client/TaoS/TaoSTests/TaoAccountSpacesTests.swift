//
//  TaoAccountSpacesTests.swift
//  TaoSTests
//
//  docs/client.md "Account spaces": today's account stays where it is, a keychain that cannot answer
//  is never "no account", one space's erase leaves the other, two servers keep their own clocks, and
//  push tags. Folders under `tmp`, a settings suite per test and keys in memory: nothing of this
//  Mac's keychain or container is touched.
//

import CryptoKit
import Foundation
import os
import Testing
@testable import TaoS

/// A device with an account as a build before spaces left it.
private final class Device {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("TaoSpaces-\(UUID().uuidString)", isDirectory: true)
    let keys = TaoMemoryKeyStore()
    let suite = "TaoSpaces-\(UUID().uuidString)"
    let defaults: UserDefaults
    let account = TaoAccount.generate()
    let state: Data
    var support: URL { root.appendingPathComponent("TaoS", isDirectory: true) }

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        state = try JSONSerialization.data(withJSONObject: [
            "history_owner_account_id": account.accountID, "server_url": "https://one.example",
            "messages": [["text": "hello"]], "drafts_by_contact": ["anna": "not sent"], "pending_deletions": ["m-1"],
        ], options: [.sortedKeys])
        // Written with the services, names and folders of the earlier build, not through a scope.
        let key = SymmetricKey(size: .bits256)
        _ = keys.write(key.withUnsafeBytes { Data($0) }, .localStore, slot: "primary")
        _ = keys.write(try JSONEncoder().encode(account.rawExport()), .identity, slot: "primary")
        _ = keys.write(try JSONEncoder().encode(TaoPushContext(serverURL: "https://one.example", accountID: account.accountID, deviceID: "mac-1",
                                                           serverAdminAccountID: nil)), .pushContext, slot: "primary")
        for (path, purpose, data) in [
            ("client-state.tsl", "snapshot/state", state),
            ("attachments/7D3C1D3C-7C1E-4E0C-9C57-3F2B6C1C1C11.tsl", "attachment/7D3C1D3C-7C1E-4E0C-9C57-3F2B6C1C1C11", Data("photo".utf8)),
            ("history-accounts/archive.tsl", "archive", Data("archive".utf8)),
            ("file-vault/journal.tsl", "vault", Data("journal".utf8)),
        ] {
            let url = support.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try TaoLocalSeal.seal(data, purpose: purpose, key: key).write(to: url)
        }
        defaults.set(-600.0, forKey: "unrelated")
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }

    var places: TaoAccountPlaces { TaoTest.places(root: root, keys: keys, defaults: defaults) }
    /// A launch: nothing cached from the one before.
    func launch(_ slot: String = TaoAccountSlot.primary) -> TaoAppScope { TaoAppScope(slot: slot, places: places) }

    func files() throws -> [String: Data] {
        var found: [String: Data] = [:]
        // Resolved: `/var` and `/private/var` are one folder with two names.
        let base = support.resolvingSymlinksInPath().path + "/"
        for case let url as URL in FileManager.default.enumerator(at: support, includingPropertiesForKeys: [.isRegularFileKey]) ?? .init() {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let path = url.resolvingSymlinksInPath().path
            found[path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path] = try Data(contentsOf: url)
        }
        return found
    }

    @discardableResult
    func boot(_ scope: TaoAppScope) -> TaoLocalStoreBootOutcome {
        scope.boot(scope.identity.lookup()) { TaoSavedHistoryPartitions.owner(in: $0) }
    }
}

struct TaoAccountSpacesTests {
    private func record(_ scope: TaoAppScope, _ account: TaoAccount, server: String = "https://one.example", device: String = "mac-1") -> TaoAccountRegistry.Space? {
        scope.record(serverURL: server, accountID: account.accountID, deviceID: device)
    }

    // MARK: Today's account stays in place

    @Test func theFirstLaunchAddsTheRegistryAndTouchesNothingElse() throws {
        let device = try Device()
        let before = try device.files()
        let scope = device.launch()
        #expect(device.boot(scope) == .ready)
        let space = try #require(record(scope, device.account))
        #expect(space.slot == "primary" && space.accountID == device.account.accountID)

        var after = try device.files()
        let registry = try #require(after["accounts.tsl"])
        after["accounts.tsl"] = nil
        #expect(after == before, "every file of the earlier build is there byte for byte, under its own name")
        #expect(registry.range(of: Data("one.example".utf8)) == nil && registry.range(of: Data(device.account.accountID.utf8)) == nil, "sealed")
        guard case .found(let identity) = scope.identity.lookup() else { Issue.record("the identity is gone"); return }
        #expect(identity.accountID == device.account.accountID)
        #expect(try scope.store.read(scope.layout.stateFiles[0].sealed, purpose: "snapshot/state") == device.state,
                "messages, the draft and what was still to be sent")
        #expect(scope.attachments.load("7D3C1D3C-7C1E-4E0C-9C57-3F2B6C1C1C11") == Data("photo".utf8))
        #expect(scope.pushContext.load()?.deviceID == "mac-1")
    }

    @Test func theEarlierBuildStillOpensItsAccountAfterwards() throws {
        let device = try Device()
        let scope = device.launch()
        device.boot(scope)
        _ = record(scope, device.account)
        // What the earlier build reads: these items, under this name, and this file with that key.
        guard case .found(let key) = device.keys.read(.localStore, slot: "primary"),
              case .found = device.keys.read(.identity, slot: "primary"),
              case .found = device.keys.read(.pushContext, slot: "primary") else { Issue.record("an item moved"); return }
        let sealed = try Data(contentsOf: device.support.appendingPathComponent("client-state.tsl"))
        #expect(try TaoLocalSeal.open(sealed, purpose: "snapshot/state", key: SymmetricKey(data: key)) == device.state)
        #expect(TaoKeychainItem.identity.service == "team.oranges.taos.identity" && TaoAccountSlot.primary == "primary")
        #expect(TaoScopedDefaults(device.defaults).key("taos.freeze") == "taos.freeze", "the settings keep their names")
    }

    @Test func aSecondLaunchChangesNothing() throws {
        let device = try Device()
        let first = device.launch()
        device.boot(first)
        let tag = record(first, device.account)?.pushTag
        let before = try device.files()
        let second = device.launch()
        #expect(device.boot(second) == .ready)
        #expect(record(second, device.account)?.pushTag == tag)
        #expect(try device.files() == before)
    }

    // MARK: A keychain that does not answer is not "no account"

    @Test(arguments: [TaoKeychainItem.Lookup.unavailable(errSecInteractionNotAllowed), .unavailable(errSecAuthFailed), .unanswered])
    func anIdentityThatCannotBeReadErasesNothing(_ answer: TaoKeychainItem.Lookup) throws {
        let device = try Device()
        let before = try device.files()
        device.keys.answer(.identity, with: answer)
        #expect(device.boot(device.launch()) == .unavailable)
        #expect(try device.files() == before)
        // It answers again: the account is as it was.
        device.keys.answer(.identity, with: nil)
        let again = device.launch()
        #expect(device.boot(again) == .ready)
        #expect(try again.store.read(again.layout.stateFiles[0].sealed, purpose: "snapshot/state") == device.state)
    }

    @Test(arguments: [TaoKeychainItem.Lookup.unavailable(errSecInteractionNotAllowed), .unavailable(errSecAuthFailed), .unanswered])
    func aStoreKeyThatCannotBeReadErasesNothing(_ answer: TaoKeychainItem.Lookup) throws {
        let device = try Device()
        let before = try device.files()
        device.keys.answer(.localStore, with: answer)
        #expect(device.boot(device.launch()) == .unavailable)
        #expect(try device.files() == before)
        device.keys.answer(.localStore, with: nil)
        #expect(device.boot(device.launch()) == .ready)
    }

    @Test func anIdentityThatDoesNotDecodeErasesNothing() throws {
        let device = try Device()
        _ = device.keys.write(Data("rubbish".utf8), .identity, slot: "primary")
        let before = try device.files()
        #expect(device.boot(device.launch()) == .unavailable)
        #expect(try device.files() == before)
    }

    @Test func aRegistryThatCannotBeReadLeavesTheAccountAlone() throws {
        let device = try Device()
        let scope = device.launch()
        device.boot(scope)
        _ = record(scope, device.account)
        let before = try device.files()
        device.keys.answer(.accounts, with: .unavailable(errSecInteractionNotAllowed))
        let again = device.launch()
        #expect(again.registry.read() == .unreadable)
        #expect(device.boot(again) == .ready, "the account opens without it")
        #expect(record(again, device.account) == nil, "no tag rather than a wrong one")
        #expect(try device.files() == before)
    }

    @Test func aMissingIdentityWithARegistryIsDamagedNotErased() throws {
        let device = try Device()
        let scope = device.launch()
        device.boot(scope)
        _ = record(scope, device.account)
        device.keys.delete(.identity, slot: "primary")
        let before = try device.files()
        let again = device.launch()
        #expect(device.boot(again) == .damaged)
        #expect(try device.files() == before)
        guard case .found = device.keys.read(.localStore, slot: "primary") else { Issue.record("the store key went"); return }
        // The identity comes back (a restored keychain): so does everything.
        _ = device.keys.write(try JSONEncoder().encode(device.account.rawExport()), .identity, slot: "primary")
        #expect(device.boot(device.launch()) == .ready)
    }

    @Test func aRegistryThatDoesNotOpenIsStillASign() throws {
        let device = try Device()
        try Data("not sealed".utf8).write(to: device.support.appendingPathComponent("accounts.tsl"))
        device.keys.delete(.identity, slot: "primary")
        let before = try device.files()
        #expect(device.boot(device.launch()) == .damaged)
        #expect(try device.files() == before)
    }

    @Test func anotherSpacesIdentityIsASignToo() throws {
        let device = try Device()
        _ = device.keys.write(try JSONEncoder().encode(TaoAccount.generate().rawExport()), .identity, slot: TaoAccountSlot.make())
        device.keys.delete(.identity, slot: "primary")
        let before = try device.files()
        #expect(device.boot(device.launch()) == .damaged)
        #expect(try device.files() == before)
    }

    // MARK: What still erases

    @Test func withoutAnyOtherSignAMissingIdentityErasesAsBefore() throws {
        let device = try Device()
        device.keys.delete(.identity, slot: "primary")
        #expect(device.boot(device.launch()) == .erased)
        #expect(try device.files().isEmpty)
    }

    @Test func aWipeErasesWhateverElseIsThere() throws {
        let device = try Device()
        let scope = device.launch()
        device.boot(scope)
        _ = record(scope, device.account)
        device.keys.delete(.identity, slot: "primary")
        TaoWipe.writeMarker(by: "admin", scope.sharedDefaults)
        #expect(device.boot(device.launch()) == .erased)
        #expect(try device.files().isEmpty)
    }

    @Test func theAccountLeftOnPurposeIsNoDamage() throws {
        let device = try Device()
        let scope = device.launch()
        device.boot(scope)
        _ = record(scope, device.account)
        scope.forgetAccount()
        try scope.store.write(Data(#"{"left_account":"deleted"}"#.utf8), to: scope.layout.stateFiles[0].sealed, purpose: "snapshot/state")
        #expect(!scope.registry.exists)
        #expect(device.boot(device.launch()) == .ready)
    }

    /// An older build knows no registry: what it did meanwhile is what counts.
    @Test func anOlderBuildLeftOrReplacedTheAccount() throws {
        let left = try Device()
        var scope = left.launch()
        left.boot(scope)
        _ = record(scope, left.account)
        left.keys.delete(.identity, slot: "primary")
        try scope.store.write(Data(#"{"left_account":"deleted"}"#.utf8), to: scope.layout.stateFiles[0].sealed, purpose: "snapshot/state")
        scope = left.launch()
        #expect(left.boot(scope) == .ready)
        #expect(scope.registry.read() == .none, "the stale entry goes")

        let replaced = try Device()
        scope = replaced.launch()
        replaced.boot(scope)
        let old = try #require(record(scope, replaced.account))
        let other = TaoAccount.generate()
        _ = replaced.keys.write(try JSONEncoder().encode(other.rawExport()), .identity, slot: "primary")
        scope = replaced.launch()
        #expect(replaced.boot(scope) == .ready)
        let new = try #require(record(scope, other))
        #expect(new.pushTag != old.pushTag)
        #expect(TaoPushRoute.of(["push_tag": old.pushTag], registry: scope.registry.read()) == .gone)
    }

    // MARK: Two spaces

    @MainActor @Test func erasingOneSpaceLeavesEveryByteOfTheOther() throws {
        let device = try Device()
        let one = device.launch()
        device.boot(one)
        _ = record(one, device.account)
        let slot = TaoAccountSlot.make(), second = TaoAccount.generate()
        let two = device.launch(slot)
        two.identity.save(second)
        #expect(device.boot(two) == .ready)
        try two.store.write(Data("two".utf8), to: two.layout.stateFiles[0].sealed, purpose: "snapshot/state")
        _ = record(two, second, server: "https://two.example", device: "mac-2")
        two.defaults.set("two", forKey: "taos.setting")
        one.defaults.set("one", forKey: "taos.setting")
        #expect(two.layout.root.path.hasPrefix(device.support.path + "/spaces/"))
        let ofTwo = try device.files().filter { $0.key.hasPrefix("spaces/") }
        #expect(!ofTwo.isEmpty)

        let keepingOthers = one.mayHaveOtherAccounts()
        #expect(keepingOthers)
        one.shredKeys(keepingOthers: keepingOthers)
        TaoDeviceErase.eraseEverything(scope: one, keepingOthers: keepingOthers)
        let left = try device.files()
        #expect(left.filter { $0.key.hasPrefix("spaces/") } == ofTwo)
        #expect(Set(left.keys.filter { !$0.hasPrefix("spaces/") }) == ["accounts.tsl"])
        #expect(device.keys.slots(of: .identity) == [slot] && device.keys.slots(of: .localStore) == [slot])
        let again = device.launch(slot)
        #expect(device.boot(again) == .ready)
        #expect(try again.store.read(again.layout.stateFiles[0].sealed, purpose: "snapshot/state") == Data("two".utf8))
        #expect(again.defaults.string(forKey: "taos.setting") == "two")
        guard case .registry(let registry) = again.registry.read() else { Issue.record("the registry went"); return }
        #expect(registry.spaces.map(\.slot) == [slot] && registry.active == slot)
    }

    @Test func aRegistryThatCannotBeReadStaysWhileAnotherSpaceMayBeHere() throws {
        let device = try Device()
        let one = device.launch()
        device.boot(one)
        _ = record(one, device.account)
        let slot = TaoAccountSlot.make()
        device.launch(slot).identity.save(TaoAccount.generate())
        device.keys.answer(.accounts, with: .unavailable(errSecInteractionNotAllowed))
        let again = device.launch()
        again.shredKeys(keepingOthers: again.mayHaveOtherAccounts())
        #expect(again.registry.exists)
    }

    @MainActor @Test func aDamagedSpaceIsErasedOnlyWhenThePersonSaysSo() throws {
        let device = try Device()
        let scope = device.launch()
        device.boot(scope)
        _ = record(scope, device.account)
        device.keys.delete(.identity, slot: "primary")
        let again = device.launch()
        #expect(device.boot(again) == .damaged)
        let model = TaoClientModel(scope: again)
        model.isSpaceDamaged = true
        model.removeDamagedSpace()
        #expect(!model.isSpaceDamaged && !again.registry.exists)
        #expect(try device.files().isEmpty)
        #expect(device.boot(device.launch()) == .ready, "a first start")
    }

    // MARK: Push tags

    @Test func aTagIsRandomAndWithinTheBrokersRules() {
        let tags = Set((0..<50).map { _ in TaoAccountRegistry.newPushTag() })
        #expect(tags.count == 50)
        #expect(tags.allSatisfy { $0.count == 22 && $0.wholeMatch(of: /[A-Za-z0-9_-]+/) != nil })
    }

    @Test func aPushFindsItsSpace() throws {
        let device = try Device()
        let scope = device.launch()
        #expect(TaoPushRoute.of(["push_tag": "anything"], registry: scope.registry.read()) == .space(slot: "primary"), "no registry yet")
        let one = try #require(record(scope, device.account))
        let slot = TaoAccountSlot.make()
        let two = try #require(record(device.launch(slot), TaoAccount.generate(), server: "https://two.example"))
        let reading = device.launch().registry.read()
        #expect(TaoPushRoute.of(["push_tag": one.pushTag], registry: reading) == .space(slot: "primary"))
        #expect(TaoPushRoute.of(["push_tag": two.pushTag], registry: reading) == .space(slot: slot))
        #expect(TaoPushRoute.of([:], registry: reading) == .unclear, "an older broker sends none")
        #expect(TaoPushRoute.of(["push_tag": "gone"], registry: reading) == .gone)
        #expect(TaoPushRoute.of(["push_tag": "gone"], registry: .unreadable) == .space(slot: "primary"), "the message itself is checked anyway")
        // The server moved or the device id changed: the pushes under way still count.
        let moved = record(device.launch(), device.account, server: "https://new.example", device: "mac-9")
        #expect(moved?.pushTag == one.pushTag && moved?.deviceID == "mac-9")
    }

    @MainActor @Test func theTagGoesOnlyToABrokerThatTakesOne() throws {
        let device = try Device()
        let model = TaoClientModel(scope: device.launch())
        #expect(model.pushTag == nil, "no account")
        _ = model.debugInstallOwnAccount()
        model.serverCapabilities = ["device-wipe"]
        #expect(model.pushTag == nil)
        model.serverCapabilities = ["push-tags"]
        let tag = try #require(model.pushTag)
        #expect(model.pushTag == tag)
        let request = PushTokenRegistrationRequest(platform: "apns", environment: "production", token: "t", bundleID: "b", pushTag: tag)
        let sent = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: String])
        #expect(sent["push_tag"] == tag)
        let plain = PushTokenRegistrationRequest(platform: "apns", environment: "production", token: "t", bundleID: "b")
        #expect(!String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("push_tag"))
        #expect(model.tokenUpload(request) != model.tokenUpload(plain), "a new tag sends the token again")
    }

    // MARK: Nothing of an account is static

    @Test func noAccountStoreIsShared() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        // Of the process or the device, not of an account.
        let device: Set<String> = [
            "TaoRosterTableRegistry", "TaoAttachmentFileStore", "TaoYouTubePresenter", "TaoAppUpdater", "TaoThemeStore",
            "TaoMacCallRinger", "TaoMacCallWindow", "TaoRemoteFileDownloads", "TaoIOSPerf", "TaoFocusEditorStore", "TaoFocusEditorController",
            "TaoIOSCallCenter", "TaoIOSAppLock", "TaoIOSShareSendsSignal", "String", "URLSession",
        ]
        for folder in ["TaoS", "TaoSiOS", "TaoSiOSNotificationService", "TaoSiOSShare"] {
            let directory = sources.appendingPathComponent(folder)
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name.hasSuffix(".swift") {
                let text = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
                for match in text.matches(of: /static (?:let|var) shared\b\s*(?::\s*(\w+)\??)?\s*(?:=\s*(\w+))?/) {
                    let type = String(match.1 ?? match.2 ?? "")
                    #expect(device.contains(type), "\(name): a shared \(type)")
                }
                for match in text.matches(of: /static (?:let|var) \w+(?:: \w+)? = (Tao\w*(?:Store|Cache|Center|Chains|Clock|File|Disk|Partitions))\(/) {
                    let type = String(match.1)
                    #expect(device.contains(type), "\(name): a static \(type)")
                }
            }
        }
    }
}

// MARK: - Two servers, two clocks

/// Two brokers ten minutes apart in opposite directions: a request more than five minutes off its own
/// broker's clock answers `clock_skew`, as the real one does.
private final class TwoClocksProtocol: URLProtocol, @unchecked Sendable {
    static let offsets = ["early-broker.invalid": -600, "late-broker.invalid": 600]
    static let log = OSAllocatedUnfairLock<[(host: String, accepted: Bool)]>(initialState: [])

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host.map { offsets[$0] != nil } ?? false }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url!.host!, now = Int(Date().timeIntervalSince1970) + Self.offsets[host]!
        let signed = request.value(forHTTPHeaderField: "x-tao-timestamp").flatMap(Int.init) ?? 0
        let accepted = abs(signed - now) <= 300
        Self.log.withLock { $0.append((host, accepted)) }
        let body = accepted ? #"{"messages":[],"has_more":false,"read_up_to_id":7}"# : #"{"error":"clock_skew","server_time":\#(now)}"#
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: accepted ? 200 : 400, httpVersion: nil,
                                                              headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct TaoTwoServersTests {
    @Test func bothSpacesSyncAndNeitherMovesTheOthersClock() async throws {
        TaoAPISession.register(TwoClocksProtocol.self)
        defer { TaoAPISession.unregister(TwoClocksProtocol.self) }
        let device = try Device()
        let early = device.launch(), late = device.launch(TaoAccountSlot.make())
        let clients = [TaoServerClient(serverURL: "https://early-broker.invalid", scope: early),
                       TaoServerClient(serverURL: "https://late-broker.invalid", scope: late)]
        let account = TaoAccount.generate()
        func sync(_ client: TaoServerClient) async throws -> Int {
            let page: TaoSystemMessagesPage = try await client.signedRequest(
                method: "GET", path: "/v1/system-messages", body: Data(), account: account, deviceID: "mac", query: "?after=0")
            return page.readUpToID
        }
        // Side by side, and again: once each clock is set, no request is refused any more.
        async let first = sync(clients[0])
        async let second = sync(clients[1])
        let positions: [Int] = try await [first, second]
        #expect(positions == [7, 7])
        TwoClocksProtocol.log.withLock { $0 = [] }
        for client in clients + clients { #expect(try await sync(client) == 7) }
        #expect(TwoClocksProtocol.log.withLock { $0.allSatisfy(\.accepted) && $0.count == 4 })
        // A busy machine may take seconds to get here; the brokers are ten minutes off.
        #expect(abs(early.clock.offset + 600) <= 60 && abs(late.clock.offset - 600) <= 60)
        // Each is kept in its own space.
        #expect(abs(device.launch().clock.offset + 600) <= 60)
        #expect(abs(device.launch(late.slot).clock.offset - 600) <= 60)
    }
}
