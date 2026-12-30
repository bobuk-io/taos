//
//  TaoMacKeychain.swift
//  TaoS (macOS)
//
//  docs/client.md "Local store encryption", "The Mac's Keychain": the items live in the data protection
//  keychain, which only this app's own signature opens. Builds before it kept them in the login
//  keychain, a file; that copy is still written beside the new one, so an earlier build can be started
//  again, and goes away three releases later (backlog #mac-keychain-legacy).
//

#if os(macOS)
import Foundation
import Security

/// One generic password in one of the Mac's two keychains.
nonisolated protocol TaoMacKeychainPlace: Sendable {
    /// What is there, and when it was last written.
    func read() -> (value: TaoKeychainItem.Lookup, modified: Date?)
    func write(_ data: Data) -> OSStatus
    func delete()
}

/// An item kept in the data protection keychain, with the login keychain's copy beside it.
nonisolated struct TaoMacKeychain: Sendable {
    let current: any TaoMacKeychainPlace
    let legacy: any TaoMacKeychainPlace

    init(current: any TaoMacKeychainPlace, legacy: any TaoMacKeychainPlace) {
        self.current = current
        self.legacy = legacy
    }

    init(service: String, account: String) {
        self.init(current: TaoSystemKeychainPlace(service: service, account: account, dataProtection: true),
                  legacy: TaoSystemKeychainPlace(service: service, account: account, dataProtection: false))
    }

    /// `.missing` only when both keychains say so: a missing identity erases the local data, so a
    /// keychain that cannot answer is never taken for an empty one.
    func read() -> TaoKeychainItem.Lookup {
        let new = current.read()
        let old = legacy.read()
        switch (new.value, old.value) {
        case (.found(let data), .found(let other)):
            // An earlier build, started again, wrote only the login keychain: its value is the newer one.
            guard other != data, let written = old.modified, let known = new.modified, written > known else {
                return new.value
            }
            _ = current.write(other)
            return old.value
        case (.found, _):
            return new.value
        case (.missing, .found(let data)):
            _ = current.write(data)
            return old.value
        case (.missing, _), (.unanswered, _):
            return old.value
        case (.unavailable(errSecMissingEntitlement), _):
            // A build signed without a team has no data protection keychain at all, so what the login
            // keychain does not hold may still be in the other.
            return old.value == .missing ? .unanswered : old.value
        case (.unavailable, .found):
            return old.value
        case (.unavailable, _):
            return new.value
        }
    }

    /// The accounts that have an item of `service` in either keychain; nil when one of them that may
    /// hold some does not say.
    static func accounts(service: String) -> Set<String>? {
        var found: Set<String> = []
        for dataProtection in [true, false] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecUseDataProtectionKeychain as String: dataProtection,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            var items: CFTypeRef?
            switch SecItemCopyMatching(query as CFDictionary, &items) {
            case errSecSuccess:
                found.formUnion((items as? [[String: Any]] ?? []).compactMap { $0[kSecAttrAccount as String] as? String })
            case errSecItemNotFound: continue
            default: return nil
            }
        }
        return found
    }

    /// Success when either keychain took it: `read` prefers the newer of two different values.
    func write(_ data: Data) -> OSStatus {
        let status = current.write(data)
        let copied = legacy.write(data)
        return status == errSecSuccess ? status : copied
    }

    /// Both copies, or the erased account would come back from the other one.
    func delete() {
        current.delete()
        legacy.delete()
    }
}

nonisolated struct TaoSystemKeychainPlace: TaoMacKeychainPlace {
    let service: String
    let account: String
    let dataProtection: Bool

    /// The keychain is always named: a query that does not say may reach both.
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: dataProtection,
        ]
    }

    func read() -> (value: TaoKeychainItem.Lookup, modified: Date?) {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let found = item as? [String: Any], let data = found[kSecValueData as String] as? Data else {
                return (.unavailable(errSecDecode), nil)
            }
            return (.found(data), found[kSecAttrModificationDate as String] as? Date)
        case errSecItemNotFound:
            return (.missing, nil)
        default:
            return (.unavailable(status), nil)
        }
    }

    func write(_ data: Data) -> OSStatus {
        var insert = query
        insert[kSecValueData as String] = data
        guard dataProtection else {
            SecItemDelete(query as CFDictionary)
            return SecItemAdd(insert as CFDictionary, nil)
        }
        // Updated in place, so a write that fails leaves the value that was there.
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard status == errSecItemNotFound else { return status }
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(insert as CFDictionary, nil)
    }

    func delete() {
        SecItemDelete(query as CFDictionary)
    }
}
#endif
