//
//  TaoAccountRegistry.swift
//  TaoS, TaoSiOS, TaoSiOSNotificationService, TaoSiOSShare
//
//  docs/client.md "Account spaces": the accounts this device holds. Each has a space of its own,
//  named by a slot; `primary` is the account of the builds before spaces, whose keys, files and
//  settings stay where they always were. The registry is the only thing kept for the whole device:
//  one sealed file with a key of its own, so it opens whichever space is erased.
//

import CryptoKit
import Foundation
import os

/// The name of an account's space: it names keys, files and settings, so that none of them shows a
/// server or an account.
nonisolated enum TaoAccountSlot {
    static let primary = "primary"
    private static let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")

    static func make() -> String {
        var generator = SystemRandomNumberGenerator()
        return String((0..<16).map { _ in alphabet.randomElement(using: &generator)! })
    }

    /// A slot goes into file names: nothing but `primary` or sixteen of our own characters.
    static func isValid(_ slot: String) -> Bool {
        slot == primary || (slot.count == 16 && slot.allSatisfy(alphabet.contains))
    }

    /// `<root>` for the primary space, `<root>/spaces/<slot>` for any other.
    static func directory(_ slot: String, in root: URL) -> URL {
        slot == primary ? root : root.appendingPathComponent(spacesFolder, isDirectory: true).appendingPathComponent(slot, isDirectory: true)
    }

    static let spacesFolder = "spaces"
}

nonisolated struct TaoAccountRegistry: Codable, Equatable, Sendable {
    struct Space: Codable, Equatable, Sendable {
        var slot: String
        var serverURL: String
        var accountID: String
        var deviceID: String
        /// docs/protocol.md "Push tags and extra pushes": what the broker puts back into this
        /// space's pushes, so a push names its account without naming it to anyone else.
        var pushTag: String
        var order: Int
        /// The account's name as its server knows it, for a notification and a switcher that have not
        /// opened the space; and the person's own name for it, which stays on this device.
        var name: String?
        var localName: String?
        /// docs/client.md "App lock": what this account's server asks. nil until it was read.
        var lockInterval: Double?
        var lockExempt: Bool?
        /// The broker took this space's tag with the push token: a push without one is not for it.
        var isTagged: Bool?

        /// What the switcher and a notification call the account.
        var title: String {
            [localName, name].lazy.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
                ?? String(accountID.prefix(8))
        }

        enum CodingKeys: String, CodingKey {
            case slot, order, name
            case localName = "local_name"
            case lockInterval = "lock_interval"
            case lockExempt = "lock_exempt"
            case isTagged = "tagged"
            case serverURL = "server_url"
            case accountID = "account_id"
            case deviceID = "device_id"
            case pushTag = "push_tag"
        }
    }

    var version = 1
    var active: String
    var spaces: [Space]
    /// Names of accounts an order erased here while others stayed (`space_erased`), until they are told.
    var erased: [String]?

    /// docs/client.md "Several accounts": the iPhone's extension opens one space per push, and every
    /// account polls. The one place that says how many.
    static let limit = 5

    static let purpose = "accounts"
    static let fileName = "accounts.tsl"

    func space(_ slot: String) -> Space? { spaces.first { $0.slot == slot } }
    func space(pushTag: String) -> Space? { spaces.first { $0.pushTag == pushTag } }
    /// In the switcher's order.
    var ordered: [Space] { spaces.sorted { ($0.order, $0.slot) < ($1.order, $1.slot) } }
    var hasSeveral: Bool { spaces.count > 1 }

    /// Sixteen random bytes, base64url: 22 characters of the 64 the broker takes.
    static func newPushTag() -> String {
        SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// This registry with `slot` holding this account. The tag stays while the account does (a new
    /// server address or device id is still the same account, and its pushes under way still count);
    /// another account in the slot gets a new one, so what is still sent to the old is recognised.
    func recording(slot: String, serverURL: String, accountID: String, deviceID: String) -> TaoAccountRegistry {
        var next = self
        if let index = spaces.firstIndex(where: { $0.slot == slot }) {
            next.spaces[index].serverURL = serverURL
            next.spaces[index].deviceID = deviceID
            if spaces[index].accountID != accountID {
                next.spaces[index] = Space(slot: slot, serverURL: serverURL, accountID: accountID, deviceID: deviceID,
                                           pushTag: Self.newPushTag(), order: spaces[index].order)
            }
        } else {
            next.spaces.append(Space(slot: slot, serverURL: serverURL, accountID: accountID, deviceID: deviceID,
                                     pushTag: Self.newPushTag(), order: (spaces.map(\.order).max() ?? -1) + 1))
        }
        if next.space(next.active) == nil { next.active = slot }
        return next
    }

    func removing(slot: String) -> TaoAccountRegistry {
        var next = self
        next.spaces.removeAll { $0.slot == slot }
        if let first = next.ordered.first, next.space(next.active) == nil { next.active = first.slot }
        return next
    }
}

/// The registry's file and its key. One per process: the app writes it, the extensions read it.
nonisolated final class TaoAccountRegistryFile: @unchecked Sendable {
    enum Reading: Equatable, Sendable {
        /// No file: a device that never had a build with spaces, or holds no account.
        case none
        case registry(TaoAccountRegistry)
        /// A file that does not open: its key is gone, or the key store cannot answer now. Still a
        /// sign that this device holds an account (`exists`).
        case unreadable
    }

    let url: URL?
    private let keys: any TaoKeyStore
    private let store: TaoLocalStore
    private let lock = NSLock()

    init(url: URL?, keys: any TaoKeyStore) {
        self.url = url
        self.keys = keys
        store = TaoLocalStore(keySource: TaoKeychainLocalStoreKey(keys: keys, item: .accounts, slot: TaoAccountSlot.primary))
    }

    var exists: Bool { url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    func read() -> Reading {
        lock.withLock { reading() }
    }

    private func reading() -> Reading {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return .none }
        guard let data = try? store.read(url, purpose: TaoAccountRegistry.purpose),
              let registry = try? JSONDecoder().decode(TaoAccountRegistry.self, from: data),
              registry.spaces.allSatisfy({ TaoAccountSlot.isValid($0.slot) }) else { return .unreadable }
        return .registry(registry)
    }

    /// The account of `slot` as it is now, written only when that changes something. nil when it could
    /// not be written: the caller then goes on as a build without spaces does. A registry that does
    /// not open is started again, but only by a key store that answers.
    func record(slot: String, serverURL: String, accountID: String, deviceID: String, name: String? = nil) -> TaoAccountRegistry.Space? {
        lock.withLock {
            guard let url, TaoAccountSlot.isValid(slot) else { return nil }
            let current: TaoAccountRegistry? = if case .registry(let known) = reading() { known } else { nil }
            var next = (current ?? TaoAccountRegistry(active: slot, spaces: []))
                .recording(slot: slot, serverURL: serverURL, accountID: accountID, deviceID: deviceID)
            if let name, let index = next.spaces.firstIndex(where: { $0.slot == slot }) { next.spaces[index].name = name }
            if next != current {
                do {
                    if current == nil, FileManager.default.fileExists(atPath: url.path) { store.forgetCachedKey() }
                    try store.prepareKey()
                    try store.write(JSONEncoder().encode(next), to: url, purpose: TaoAccountRegistry.purpose)
                } catch {
                    return nil
                }
            }
            return next.space(slot)
        }
    }

    /// Changes a registry that opens; nothing is written when it does not, or when nothing changed.
    @discardableResult
    func update(_ change: (inout TaoAccountRegistry) -> Void) -> Bool {
        lock.withLock {
            guard let url, case .registry(let known) = reading() else { return false }
            var next = known
            change(&next)
            guard next != known else { return true }
            guard let data = try? JSONEncoder().encode(next) else { return false }
            return (try? store.write(data, to: url, purpose: TaoAccountRegistry.purpose)) != nil
        }
    }

    func updateSpace(_ slot: String, _ change: (inout TaoAccountRegistry.Space) -> Void) {
        update { registry in
            if let index = registry.spaces.firstIndex(where: { $0.slot == slot }) { change(&registry.spaces[index]) }
        }
    }

    /// The space of `slot` is gone from this device; the last one takes the file and the key.
    /// `keepingOthers` is `TaoAccountScope.mayHaveOtherAccounts()` from before anything was deleted: the file
    /// is a sign of the other accounts then, also when it does not open or does not name them.
    func remove(slot: String, keepingOthers: Bool) {
        lock.withLock {
            guard let url else { return }
            if case .registry(let known) = reading() {
                let rest = known.removing(slot: slot)
                if keepingOthers || !rest.spaces.isEmpty {
                    if let data = try? JSONEncoder().encode(rest) { try? store.write(data, to: url, purpose: TaoAccountRegistry.purpose) }
                    return
                }
            }
            if keepingOthers { return }
            try? FileManager.default.removeItem(at: url)
            store.eraseKey()
        }
    }
}
