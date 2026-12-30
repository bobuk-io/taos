//
//  TaoLocalStore.swift
//  TaoS (macOS), TaoSiOS, TaoSiOSNotificationService, TaoSiOSShare
//
//  docs/client.md "Local store encryption": whoever copies the app's files — a backup, a file-system
//  dump, the disk of a stolen laptop — finds only ciphertext. One random store key per install seals
//  everything this device keeps that holds message content or decrypted bytes; the key lives in the
//  Keychain (on iOS in the access group the app shares with its extensions), never in a backup, and
//  is read once per process.
//
//  Self-contained on purpose: the extensions compile this file and nothing else of the app.
//

import CommonCrypto
import CryptoKit
import Foundation
import Security
import os

// MARK: - Sealed format v1

/// `"TSL1"` ‖ a 12-byte nonce ‖ the AES-256-GCM ciphertext ‖ the 16-byte tag, with the associated
/// data `taos-local:v1:<purpose>` — so one sealed value cannot be passed off as another. Every write
/// takes a new nonce. Byte-identical on all four clients (`Bot/tests/envelope_vectors.json`,
/// `local_store`).
nonisolated enum TaoLocalSeal {
    static let magic: [UInt8] = Array("TSL1".utf8)
    static let nonceLength = 12
    static let tagLength = 16
    /// What sealing adds to a value: the magic, the nonce and the tag.
    static let overhead = 4 + nonceLength + tagLength
    /// The extension of a file that holds one sealed value.
    static let fileExtension = "tsl"

    static func associatedData(_ purpose: String) -> Data {
        Data("taos-local:v1:\(purpose)".utf8)
    }

    static func seal(_ plaintext: Data, purpose: String, key: SymmetricKey, nonce: AES.GCM.Nonce = AES.GCM.Nonce()) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: associatedData(purpose))
        var sealed = Data(capacity: overhead + plaintext.count)
        sealed.append(contentsOf: magic)
        sealed.append(contentsOf: box.nonce.withUnsafeBytes { Array($0) })
        sealed.append(box.ciphertext)
        sealed.append(box.tag)
        return sealed
    }

    /// Whether `data` has the shape of a sealed value (not whether it opens).
    static func isSealed(_ data: Data) -> Bool {
        data.count >= overhead && data.prefix(magic.count).elementsEqual(magic)
    }

    /// Throws `.notSealed` for anything that is not a sealed value, `.unreadable` when the tag does
    /// not hold: another key, another purpose, a damaged file.
    static func open(_ sealed: Data, purpose: String, key: SymmetricKey) throws -> Data {
        guard isSealed(sealed) else { throw TaoLocalStoreError.notSealed }
        let start = sealed.startIndex
        let nonceStart = start + magic.count
        let cipherStart = nonceStart + nonceLength
        let tagStart = sealed.endIndex - tagLength
        do {
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: sealed[nonceStart..<cipherStart]),
                ciphertext: sealed[cipherStart..<tagStart],
                tag: sealed[tagStart..<sealed.endIndex]
            )
            return try AES.GCM.open(box, using: key, authenticating: associatedData(purpose))
        } catch {
            throw TaoLocalStoreError.unreadable
        }
    }
}

nonisolated enum TaoLocalStoreError: Error, Equatable {
    /// Not a sealed value at all.
    case notSealed
    /// The tag does not hold: another key, another purpose, or damaged bytes.
    case unreadable
    /// There is no store key (none made yet, or it was erased).
    case noKey
    /// The Keychain could not be read now — before the first unlock, or a missing entitlement. Never
    /// the same as "missing": nothing is deleted on this answer.
    case keychainUnavailable(OSStatus)
    /// The Keychain has no such key, but it is not the keychain the key would be in (`Lookup.unanswered`).
    case keychainUnanswered
}

// MARK: - Sealed files of any size

/// A sealed file streamed in pieces, so a long video never sits in memory whole (the Share
/// extension has about 120 MB). The bytes are exactly those of `TaoLocalSeal` — AES-GCM is a
/// counter-mode stream plus GHASH, and CommonCrypto gives the counter mode — so either side opens
/// what the other wrote.
nonisolated enum TaoLocalSealedFile {
    static let chunkSize = 1 << 20

    /// Seals the file at `source` into `destination`, replacing it atomically.
    static func seal(_ source: URL, to destination: URL, purpose: String, key: SymmetricKey,
                     nonce: [UInt8]? = nil) throws {
        let nonce = nonce ?? AES.GCM.Nonce().withUnsafeBytes { Array($0) }
        guard nonce.count == TaoLocalSeal.nonceLength else { throw TaoLocalStoreError.notSealed }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try writeAtomically(destination) { output in
            var stream = try TaoAESGCMStream(key: key, nonce: nonce, associatedData: TaoLocalSeal.associatedData(purpose))
            try output.write(contentsOf: TaoLocalSeal.magic + nonce)
            // Each piece is given back before the next: a share is sealed in an extension that iOS ends
            // when it grows.
            var isAtEnd = false
            while !isAtEnd {
                try autoreleasepool {
                    guard let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty else {
                        isAtEnd = true
                        return
                    }
                    try output.write(contentsOf: stream.encrypt(chunk))
                }
            }
            try output.write(contentsOf: stream.finish())
        }
    }

    /// Opens the sealed file at `source` into `destination` (plaintext), replacing it atomically.
    /// The tag is checked before `destination` appears; on a bad tag nothing is left behind.
    static func open(_ source: URL, to destination: URL, purpose: String, key: SymmetricKey) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let size = try input.seekToEnd()
        try input.seek(toOffset: 0)
        guard size >= UInt64(TaoLocalSeal.overhead),
              let head = try input.read(upToCount: TaoLocalSeal.magic.count + TaoLocalSeal.nonceLength),
              head.count == TaoLocalSeal.magic.count + TaoLocalSeal.nonceLength,
              head.prefix(TaoLocalSeal.magic.count).elementsEqual(TaoLocalSeal.magic) else {
            throw TaoLocalStoreError.notSealed
        }
        let nonce = Array(head.suffix(TaoLocalSeal.nonceLength))
        var remaining = size - UInt64(TaoLocalSeal.overhead)
        try writeAtomically(destination) { output in
            var stream = try TaoAESGCMStream(key: key, nonce: nonce, associatedData: TaoLocalSeal.associatedData(purpose))
            while remaining > 0 {
                let count = Int(min(UInt64(chunkSize), remaining))
                try autoreleasepool {
                    guard let chunk = try input.read(upToCount: count), chunk.count == count else {
                        throw TaoLocalStoreError.unreadable
                    }
                    try output.write(contentsOf: stream.decrypt(chunk))
                }
                remaining -= UInt64(count)
            }
            guard let tag = try input.read(upToCount: TaoLocalSeal.tagLength), tag.count == TaoLocalSeal.tagLength,
                  Self.constantTimeEqual(Array(tag), stream.finish()) else {
                throw TaoLocalStoreError.unreadable
            }
        }
    }

    /// Writes through a temporary file beside `destination` and renames it into place; the
    /// temporary file goes when `body` throws.
    private static func writeAtomically(_ destination: URL, _ body: (FileHandle) throws -> Void) throws {
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).partial")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let output = try FileHandle(forWritingTo: temporary)
            do {
                try body(output)
                try output.synchronize()
                try output.close()
            } catch {
                try? output.close()
                throw error
            }
            guard rename(temporary.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private static func constantTimeEqual(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in lhs.indices { difference |= lhs[index] ^ rhs[index] }
        return difference == 0
    }
}

/// AES-256-GCM over a stream (96-bit nonce): CommonCrypto's AES-CTR from the counter block
/// `nonce ‖ 2` gives the ciphertext, GHASH over it gives the tag `GHASH(A, C) ⊕ AES(nonce ‖ 1)`.
/// Pieces may have any length; the counter's low 32 bits would wrap only past 64 GiB.
nonisolated struct TaoAESGCMStream {
    private var cryptor: TaoCTRCryptor
    private var ghash: TaoGHash
    private let tagMask: [UInt8]
    private let associatedBits: UInt64
    private var textBytes: UInt64 = 0
    /// Ciphertext bytes GHASH has not taken yet: fewer than one block.
    private var pending: [UInt8] = []

    init(key: SymmetricKey, nonce: [UInt8], associatedData: Data) throws {
        let keyBytes = key.withUnsafeBytes { Array($0) }
        guard keyBytes.count == kCCKeySizeAES256, nonce.count == 12 else { throw TaoLocalStoreError.noKey }
        let hashKey = try Self.encryptBlock([UInt8](repeating: 0, count: 16), key: keyBytes)
        tagMask = try Self.encryptBlock(nonce + [0, 0, 0, 1], key: keyBytes)
        cryptor = try TaoCTRCryptor(key: keyBytes, counter: nonce + [0, 0, 0, 2])
        ghash = TaoGHash(hashKey: hashKey)
        associatedBits = UInt64(associatedData.count) * 8
        var padded = Array(associatedData)
        if padded.count % 16 != 0 { padded += [UInt8](repeating: 0, count: 16 - padded.count % 16) }
        padded.withUnsafeBufferPointer { ghash.absorb($0) }
    }

    mutating func encrypt(_ plaintext: Data) throws -> Data {
        let ciphertext = try cryptor.update(plaintext)
        hash(ciphertext)
        return ciphertext
    }

    mutating func decrypt(_ ciphertext: Data) throws -> Data {
        hash(ciphertext)
        return try cryptor.update(ciphertext)
    }

    /// The tag. The stream is spent afterwards.
    mutating func finish() -> [UInt8] {
        if !pending.isEmpty {
            pending += [UInt8](repeating: 0, count: 16 - pending.count)
            pending.withUnsafeBufferPointer { ghash.absorb($0) }
            pending = []
        }
        var lengths = [UInt8](repeating: 0, count: 16)
        let textBits = textBytes * 8
        for index in 0..<8 {
            lengths[index] = UInt8(truncatingIfNeeded: associatedBits >> (56 - 8 * index))
            lengths[8 + index] = UInt8(truncatingIfNeeded: textBits >> (56 - 8 * index))
        }
        lengths.withUnsafeBufferPointer { ghash.absorb($0) }
        let digest = ghash.digest
        return (0..<16).map { digest[$0] ^ tagMask[$0] }
    }

    private mutating func hash(_ ciphertext: Data) {
        textBytes += UInt64(ciphertext.count)
        var bytes = ciphertext[...]
        if !pending.isEmpty {
            let take = min(16 - pending.count, bytes.count)
            pending += bytes.prefix(take)
            bytes = bytes.dropFirst(take)
            guard pending.count == 16 else { return }
            pending.withUnsafeBufferPointer { ghash.absorb($0) }
            pending = []
        }
        let whole = bytes.count - bytes.count % 16
        if whole > 0 {
            bytes.prefix(whole).withUnsafeBytes { raw in
                ghash.absorb(raw.bindMemory(to: UInt8.self))
            }
        }
        pending = Array(bytes.dropFirst(whole))
    }

    private static func encryptBlock(_ block: [UInt8], key: [UInt8]) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                             key, key.count, nil, block, 16, &output, 16, &moved)
        guard status == kCCSuccess, moved == 16 else { throw TaoLocalStoreError.noKey }
        return output
    }
}

/// CommonCrypto's AES-CTR with a big-endian 128-bit counter.
nonisolated private final class TaoCTRCryptor {
    private var reference: CCCryptorRef?

    init(key: [UInt8], counter: [UInt8]) throws {
        let status = CCCryptorCreateWithMode(
            CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
            counter, key, key.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &reference
        )
        guard status == kCCSuccess, reference != nil else { throw TaoLocalStoreError.noKey }
    }

    deinit {
        if let reference { CCCryptorRelease(reference) }
    }

    func update(_ input: Data) throws -> Data {
        guard !input.isEmpty else { return Data() }
        var output = Data(count: input.count)
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { inBytes in
                CCCryptorUpdate(reference, inBytes.baseAddress, input.count, out.baseAddress, input.count, &moved)
            }
        }
        guard status == kCCSuccess, moved == input.count else { throw TaoLocalStoreError.unreadable }
        return output
    }
}

/// GHASH over GF(2^128) with Shoup's 4-bit tables (the GCM specification's bit order).
nonisolated private struct TaoGHash {
    private var tableHigh = [UInt64](repeating: 0, count: 16)
    private var tableLow = [UInt64](repeating: 0, count: 16)
    private var stateHigh: UInt64 = 0
    private var stateLow: UInt64 = 0

    private static let reduction: [UInt64] = [
        0x0000, 0x1c20, 0x3840, 0x2460, 0x7080, 0x6ca0, 0x48c0, 0x54e0,
        0xe100, 0xfd20, 0xd940, 0xc560, 0x9180, 0x8da0, 0xa9c0, 0xb5e0,
    ]

    init(hashKey: [UInt8]) {
        var high = Self.word(hashKey, 0)
        var low = Self.word(hashKey, 8)
        tableHigh[8] = high
        tableLow[8] = low
        var index = 4
        while index > 0 {
            let carry = (low & 1) * 0xe100_0000
            low = (high << 63) | (low >> 1)
            high = (high >> 1) ^ (carry << 32)
            tableHigh[index] = high
            tableLow[index] = low
            index >>= 1
        }
        index = 2
        while index <= 8 {
            let baseHigh = tableHigh[index]
            let baseLow = tableLow[index]
            for offset in 1..<index {
                tableHigh[index + offset] = baseHigh ^ tableHigh[offset]
                tableLow[index + offset] = baseLow ^ tableLow[offset]
            }
            index *= 2
        }
    }

    /// Takes whole blocks: `blocks.count` is a multiple of 16.
    mutating func absorb(_ blocks: UnsafeBufferPointer<UInt8>) {
        var high = stateHigh
        var low = stateLow
        tableHigh.withUnsafeBufferPointer { th in
            tableLow.withUnsafeBufferPointer { tl in
                Self.reduction.withUnsafeBufferPointer { red in
                    var offset = 0
                    while offset + 16 <= blocks.count {
                        high ^= Self.word(blocks, offset)
                        low ^= Self.word(blocks, offset + 8)
                        // Multiply (high, low) by H, four bits at a time from the last byte.
                        var zh = th[Int(low & 0xf)]
                        var zl = tl[Int(low & 0xf)]
                        for position in stride(from: 15, through: 0, by: -1) {
                            let byte = position < 8
                                ? UInt8(truncatingIfNeeded: high >> (56 - 8 * position))
                                : UInt8(truncatingIfNeeded: low >> (56 - 8 * (position - 8)))
                            let lowNibble = Int(byte & 0xf)
                            let highNibble = Int(byte >> 4)
                            if position != 15 {
                                let remainder = Int(zl & 0xf)
                                zl = (zh << 60) | (zl >> 4)
                                zh = (zh >> 4) ^ (red[remainder] << 48)
                                zh ^= th[lowNibble]
                                zl ^= tl[lowNibble]
                            }
                            let remainder = Int(zl & 0xf)
                            zl = (zh << 60) | (zl >> 4)
                            zh = (zh >> 4) ^ (red[remainder] << 48)
                            zh ^= th[highNibble]
                            zl ^= tl[highNibble]
                        }
                        high = zh
                        low = zl
                        offset += 16
                    }
                }
            }
        }
        stateHigh = high
        stateLow = low
    }

    var digest: [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: stateHigh >> (56 - 8 * $0)) }
            + (0..<8).map { UInt8(truncatingIfNeeded: stateLow >> (56 - 8 * $0)) }
    }

    private static func word(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        bytes.withUnsafeBufferPointer { word($0, offset) }
    }

    private static func word(_ bytes: UnsafeBufferPointer<UInt8>, _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 { value = (value << 8) | UInt64(bytes[offset + index]) }
        return value
    }
}

// MARK: - The Keychain

/// The Keychain access group the iOS app shares with its notification and Share extensions:
/// `$(AppIdentifierPrefix)$(TAO_KEYCHAIN_GROUP)` (Config/TaoS.xcconfig), which each iOS target's Info.plist
/// carries as `TaoKeychainAccessGroup` (expanded at build time) and its entitlements list. nil on
/// the Mac, whose items are the app's own (TaoMacKeychain.swift).
nonisolated enum TaoKeychainAccessGroup {
    static let shared: String? = {
        #if os(iOS)
        guard let value = Bundle.main.object(forInfoDictionaryKey: "TaoKeychainAccessGroup") as? String,
              value.hasSuffix(".iOS.shared"), !value.contains("$(") else { return nil }
        return value
        #else
        return nil
        #endif
    }()

    /// The app's own group, `<prefix><bundle id>` (its application identifier), where
    /// builds before the shared group kept the identity.
    static let appOwn: String? = shared.map { String($0.dropLast(".shared".count)) }
}

/// The Keychain items TaoS keeps (docs/client.md "Local store encryption"): generic passwords, each
/// `AfterFirstUnlockThisDeviceOnly` — never in a backup, never on another device.
nonisolated enum TaoKeychainItem: Sendable {
    case identity
    case localStore
    case pushContext
    /// The app lock's last successful unlock (docs/client.md "App lock"), iOS only.
    case appLock
    /// The key of the account registry (docs/client.md "Account spaces"), one for the device.
    case accounts

    var service: String {
        switch self {
        case .identity: "team.oranges.taos.identity"
        case .localStore: "team.oranges.taos.local-store"
        case .pushContext: "team.oranges.taos.push-context"
        case .appLock: "team.oranges.taos.app-lock"
        case .accounts: "team.oranges.taos.accounts"
        }
    }

    enum Lookup: Equatable, Sendable {
        case found(Data)
        case missing
        /// Not there, but the keychain that would hold it was not the one that answered: this build is
        /// signed without the entitlement for it. Fit for a first start, never a proof that an account
        /// is gone.
        case unanswered
        case unavailable(OSStatus)
    }
}

/// The key store of the spaces: every item is kept once per slot, under the services of
/// `TaoKeychainItem` with the slot as the account name. The primary slot is `primary`, the account
/// name of every build before spaces.
nonisolated protocol TaoKeyStore: AnyObject, Sendable {
    func read(_ item: TaoKeychainItem, slot: String) -> TaoKeychainItem.Lookup
    @discardableResult
    func write(_ data: Data, _ item: TaoKeychainItem, slot: String) -> OSStatus
    func delete(_ item: TaoKeychainItem, slot: String)
    /// The slots that hold `item`; nil when the store cannot say.
    func slots(of item: TaoKeychainItem) -> Set<String>?
}

nonisolated final class TaoSystemKeyStore: TaoKeyStore {
    func read(_ item: TaoKeychainItem, slot: String) -> TaoKeychainItem.Lookup {
        let entry = TaoKeychainEntry(service: item.service, account: slot)
        return item == .identity ? entry.readMovingToSharedGroup() : entry.read()
    }

    func write(_ data: Data, _ item: TaoKeychainItem, slot: String) -> OSStatus {
        TaoKeychainEntry(service: item.service, account: slot).write(data)
    }

    func delete(_ item: TaoKeychainItem, slot: String) {
        TaoKeychainEntry(service: item.service, account: slot).delete()
    }

    func slots(of item: TaoKeychainItem) -> Set<String>? {
        TaoKeychainEntry.accounts(service: item.service)
    }
}

/// Keys in memory: a hermetic launch, and the tests, which also make it fail (`answer`).
nonisolated final class TaoMemoryKeyStore: TaoKeyStore {
    private struct Key: Hashable { var item: TaoKeychainItem; var slot: String }
    private struct State {
        var values: [Key: Data] = [:]
        var answers: [TaoKeychainItem: TaoKeychainItem.Lookup] = [:]
        var writeStatus = errSecSuccess
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// What every read of `item` answers until it is set back to nil.
    func answer(_ item: TaoKeychainItem, with lookup: TaoKeychainItem.Lookup?) {
        state.withLock { $0.answers[item] = lookup }
    }

    func failWrites(with status: OSStatus) { state.withLock { $0.writeStatus = status } }

    func read(_ item: TaoKeychainItem, slot: String) -> TaoKeychainItem.Lookup {
        state.withLock { state in
            state.answers[item] ?? state.values[Key(item: item, slot: slot)].map { .found($0) } ?? .missing
        }
    }

    func write(_ data: Data, _ item: TaoKeychainItem, slot: String) -> OSStatus {
        state.withLock { state in
            if state.writeStatus == errSecSuccess { state.values[Key(item: item, slot: slot)] = data }
            return state.writeStatus
        }
    }

    func delete(_ item: TaoKeychainItem, slot: String) {
        state.withLock { $0.values[Key(item: item, slot: slot)] = nil }
    }

    func slots(of item: TaoKeychainItem) -> Set<String>? {
        state.withLock { state in
            if case .unavailable? = state.answers[item] { return nil }
            return Set(state.values.keys.filter { $0.item == item }.map(\.slot))
        }
    }
}

/// One generic password of the system's keychain.
nonisolated struct TaoKeychainEntry: Sendable {
    typealias Lookup = TaoKeychainItem.Lookup
    let service: String
    let account: String

    #if os(macOS)
    private var mac: TaoMacKeychain { TaoMacKeychain(service: service, account: account) }

    func read() -> Lookup { mac.read() }

    @discardableResult
    func write(_ data: Data) -> OSStatus { mac.write(data) }

    func delete() { mac.delete() }

    func readMovingToSharedGroup() -> Lookup { mac.read() }

    static func accounts(service: String) -> Set<String>? { TaoMacKeychain.accounts(service: service) }
    #else
    /// Reads the item from `group`; nil, or a group this build is not signed for, is the default search.
    func read(group: String? = TaoKeychainAccessGroup.shared) -> Lookup {
        let result = search(group: group)
        // A build signed without the shared group (a provisioning slip) reads where items always
        // were — and finding nothing there is no proof that the account is gone.
        if result == .unavailable(errSecMissingEntitlement), group != nil { return read(group: nil) }
        return group == nil && result == .missing ? .unanswered : result
    }

    static func accounts(service: String) -> Set<String>? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        if let group = TaoKeychainAccessGroup.shared { query[kSecAttrAccessGroup as String] = group }
        var items: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &items) {
        case errSecSuccess:
            return Set((items as? [[String: Any]] ?? []).compactMap { $0[kSecAttrAccount as String] as? String })
        case errSecItemNotFound: return []
        default: return nil
        }
    }

    private func search(group: String?) -> Lookup {
        var query = baseQuery(group: group)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return .unavailable(errSecDecode) }
            return .found(data)
        case errSecItemNotFound:
            return .missing
        default:
            return .unavailable(status)
        }
    }

    /// Replaces the item in `group`. A build without the shared group's entitlement (a missing
    /// `TaoKeychainAccessGroup`) writes where the item always was.
    @discardableResult
    func write(_ data: Data, group: String? = TaoKeychainAccessGroup.shared) -> OSStatus {
        let match = baseQuery(group: group)
        SecItemDelete(match as CFDictionary)
        var insert = match
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(insert as CFDictionary, nil)
        if status == errSecMissingEntitlement, group != nil { return write(data, group: nil) }
        return status
    }

    /// Deletes the item from `group` and from the app's own group too.
    func delete(group: String? = TaoKeychainAccessGroup.shared) {
        SecItemDelete(baseQuery(group: group) as CFDictionary)
        if let own = TaoKeychainAccessGroup.appOwn, own != group {
            SecItemDelete(baseQuery(group: own) as CFDictionary)
        }
    }

    private func baseQuery(group: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let group { query[kSecAttrAccessGroup as String] = group }
        return query
    }

    /// The item from the shared group, or — written by a build before it — from the app's own
    /// group, which is then moved: written to the shared group, read back, and only then deleted
    /// from the old one (docs/client.md "Migration", step 2).
    func readMovingToSharedGroup() -> Lookup {
        guard let shared = TaoKeychainAccessGroup.shared, let own = TaoKeychainAccessGroup.appOwn else {
            return read(group: nil)
        }
        let current = read(group: shared)
        guard current == .missing else { return current }
        let old = read(group: own)
        guard case .found(let data) = old else { return old }
        if write(data, group: shared) == errSecSuccess, read(group: shared) == .found(data) {
            SecItemDelete(baseQuery(group: own) as CFDictionary)
        }
        return .found(data)
    }
    #endif
}

/// Where the store key comes from: the Keychain, or memory for a hermetic launch and the tests.
nonisolated protocol TaoLocalStoreKeySource: AnyObject, Sendable {
    /// nil when there is none; throws `.keychainUnavailable` when the Keychain cannot answer now.
    func loadKey() throws -> SymmetricKey?
    func saveKey(_ key: SymmetricKey) throws
    func deleteKey()
}

/// The store key of one space (or the registry's own) in its key store.
nonisolated final class TaoKeychainLocalStoreKey: TaoLocalStoreKeySource {
    private let keys: any TaoKeyStore
    private let item: TaoKeychainItem
    private let slot: String

    init(keys: any TaoKeyStore, item: TaoKeychainItem = .localStore, slot: String) {
        self.keys = keys
        self.item = item
        self.slot = slot
    }

    func loadKey() throws -> SymmetricKey? {
        switch keys.read(item, slot: slot) {
        case .found(let data):
            guard data.count == 32 else { return nil }
            return SymmetricKey(data: data)
        case .missing:
            return nil
        case .unanswered:
            throw TaoLocalStoreError.keychainUnanswered
        case .unavailable(let status):
            throw TaoLocalStoreError.keychainUnavailable(status)
        }
    }

    func saveKey(_ key: SymmetricKey) throws {
        let status = keys.write(key.withUnsafeBytes { Data($0) }, item, slot: slot)
        guard status == errSecSuccess else { throw TaoLocalStoreError.keychainUnavailable(status) }
    }

    func deleteKey() {
        keys.delete(item, slot: slot)
    }
}

nonisolated final class TaoMemoryLocalStoreKey: TaoLocalStoreKeySource {
    private let stored = OSAllocatedUnfairLock<SymmetricKey?>(initialState: nil)

    init(_ key: SymmetricKey? = nil) {
        stored.withLock { $0 = key }
    }

    func loadKey() throws -> SymmetricKey? { stored.withLock { $0 } }
    func saveKey(_ key: SymmetricKey) throws { stored.withLock { $0 = key } }
    func deleteKey() { stored.withLock { $0 = nil } }
}

// MARK: - The store

/// The store key of one space and what is sealed under it.
nonisolated final class TaoLocalStore: @unchecked Sendable {
    private struct State {
        var source: any TaoLocalStoreKeySource
        var key: SymmetricKey?
    }

    private let state: OSAllocatedUnfairLock<State>

    init(keySource: any TaoLocalStoreKeySource) {
        state = OSAllocatedUnfairLock(uncheckedState: State(source: keySource, key: nil))
    }

    /// The store key, read once per process. nil when there is none.
    func existingKey() throws -> SymmetricKey? {
        try state.withLockUnchecked { state in
            if let key = state.key { return key }
            let key = try state.source.loadKey()
            state.key = key
            return key
        }
    }

    /// The key, made now when there is none (migration step 1). Only the app makes one: an
    /// extension that finds none says so instead.
    @discardableResult
    func prepareKey() throws -> (key: SymmetricKey, isNew: Bool) {
        do {
            if let key = try existingKey() { return (key, false) }
        } catch TaoLocalStoreError.keychainUnanswered {
            // Nothing is there and nothing is lost by making one; what is sealed already is the
            // launch's question (`TaoLocalStoreBoot`), which it asks before this.
        }
        return (try replaceKey(), true)
    }

    /// A new key in place of the old one; whatever was sealed under the old one cannot be opened.
    @discardableResult
    func replaceKey() throws -> SymmetricKey {
        try state.withLockUnchecked { state in
            let key = SymmetricKey(size: .bits256)
            state.source.deleteKey()
            try state.source.saveKey(key)
            state.key = key
            return key
        }
    }

    /// Erases the key: what is sealed under it is shredded (remote wipe, a lost identity).
    func eraseKey() {
        state.withLockUnchecked { state in
            state.source.deleteKey()
            state.key = nil
        }
    }

    /// Forgets the key read into memory, so the next use reads the Keychain again (another
    /// process — the notification extension — may have erased it).
    func forgetCachedKey() {
        state.withLockUnchecked { $0.key = nil }
    }

    private func requireKey() throws -> SymmetricKey {
        guard let key = try existingKey() else { throw TaoLocalStoreError.noKey }
        return key
    }

    func seal(_ plaintext: Data, purpose: String) throws -> Data {
        try TaoLocalSeal.seal(plaintext, purpose: purpose, key: requireKey())
    }

    func open(_ sealed: Data, purpose: String) throws -> Data {
        try TaoLocalSeal.open(sealed, purpose: purpose, key: requireKey())
    }

    /// Seals `plaintext` into the file at `url`, atomically, with owner-only permissions.
    func write(_ plaintext: Data, to url: URL, purpose: String) throws {
        let sealed = try seal(plaintext, purpose: purpose)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try sealed.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// The plaintext of the sealed file at `url`; nil when there is no such file.
    func read(_ url: URL, purpose: String) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try open(Data(contentsOf: url, options: .mappedIfSafe), purpose: purpose)
    }

    /// Seals the file at `source` into `destination`, in pieces (any size).
    func sealFile(_ source: URL, to destination: URL, purpose: String) throws {
        try TaoLocalSealedFile.seal(source, to: destination, purpose: purpose, key: requireKey())
    }

    /// Opens the sealed file at `source` into the plaintext file `destination`, in pieces.
    func openFile(_ source: URL, to destination: URL, purpose: String) throws {
        try TaoLocalSealedFile.open(source, to: destination, purpose: purpose, key: requireKey())
    }

    /// Migration step 3 for one file: seals the plaintext file at `plain` into `sealed`, reads the
    /// sealed copy back, and only then deletes the plaintext. A crash leaves the plaintext or a
    /// verified sealed copy, never neither; plaintext found later is converted again.
    func convert(plain: URL, to sealed: URL, purpose: String) throws {
        guard FileManager.default.fileExists(atPath: plain.path) else { return }
        let data = try Data(contentsOf: plain, options: .mappedIfSafe)
        try write(data, to: sealed, purpose: purpose)
        guard try read(sealed, purpose: purpose) == data else { throw TaoLocalStoreError.unreadable }
        try FileManager.default.removeItem(at: plain)
    }
}

// MARK: - Where things live

/// The sealed stores of one client, by the names docs/client.md gives them.
nonisolated struct TaoLocalStoreLayout: Sendable {
    /// One sealed state file and the plaintext it replaces.
    struct StateFile: Sendable {
        var sealed: URL
        var purpose: String
        /// The plaintext file of earlier builds (the Mac's `client-state.json`).
        var plaintextFile: URL?
        /// The `UserDefaults` keys of earlier builds (iOS), the first one present being the source.
        var defaultsKeys: [String] = []
    }

    /// `Application Support/TaoS`.
    var root: URL
    var stateFiles: [StateFile]
    /// Kept out of backups and erased with everything else: on iOS the App Group's `TaoS` and
    /// `SharedInbox`.
    var otherRoots: [URL] = []

    var attachments: URL { root.appendingPathComponent("attachments", isDirectory: true) }
    var historyAccounts: URL { root.appendingPathComponent("history-accounts", isDirectory: true) }
    var fileVault: URL { root.appendingPathComponent("file-vault", isDirectory: true) }

    static var applicationSupportRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("TaoS", isDirectory: true)
    }

    /// The Mac: `client-state.json` → `client-state.tsl`.
    static func mac(root: URL = applicationSupportRoot) -> Self {
        Self(root: root, stateFiles: [
            StateFile(sealed: root.appendingPathComponent("client-state.tsl"), purpose: "snapshot/state",
                      plaintextFile: root.appendingPathComponent("client-state.json")),
        ])
    }

    /// iOS: the `UserDefaults` snapshot → `state/metadata.tsl` and `state/messages.tsl`.
    static func iOS(root: URL = applicationSupportRoot, appGroup: URL? = nil, slot: String = TaoAccountSlot.primary) -> Self {
        let state = root.appendingPathComponent("state", isDirectory: true)
        var otherRoots: [URL] = []
        if let appGroup {
            otherRoots.append(TaoAccountSlot.directory(slot, in: appGroup.appendingPathComponent("TaoS", isDirectory: true)))
            // What other apps share in goes with the last account; the primary space erases it.
            if slot == TaoAccountSlot.primary { otherRoots.append(appGroup.appendingPathComponent(sharedInboxFolder, isDirectory: true)) }
        }
        // The plaintext of earlier builds is the primary space's: they had no other.
        let isPrimary = slot == TaoAccountSlot.primary
        return Self(root: root, stateFiles: [
            StateFile(sealed: state.appendingPathComponent("metadata.tsl"), purpose: "snapshot/metadata",
                      defaultsKeys: isPrimary ? ["TaoIOSClientMetadataSnapshot", "TaoIOSClientSnapshot"] : []),
            StateFile(sealed: state.appendingPathComponent("messages.tsl"), purpose: "snapshot/messages",
                      defaultsKeys: isPrimary ? ["TaoIOSClientMessageSnapshot", "TaoIOSClientSnapshot"] : []),
        ], otherRoots: otherRoots)
    }

    static let sharedInboxFolder = "SharedInbox"

    /// Every `UserDefaults` key an earlier build kept the snapshot under.
    var allDefaultsKeys: [String] {
        var keys: [String] = []
        for file in stateFiles { for key in file.defaultsKeys where !keys.contains(key) { keys.append(key) } }
        return keys
    }

    /// Whether anything sealed is on disk: the state, an attachment, an archive, a journal.
    var hasSealedData: Bool {
        if stateFiles.contains(where: { FileManager.default.fileExists(atPath: $0.sealed.path) }) { return true }
        return [attachments, historyAccounts, fileVault].contains { directory in
            ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
                .contains { $0.hasSuffix("." + TaoLocalSeal.fileExtension) }
        }
    }

    /// Deletes everything sealed (the store key is gone or wrong): the state, attachments,
    /// archives and journals. The encrypted-file cache stays — ciphertext already, its keys come
    /// back with the history.
    func deleteSealedData() {
        for file in stateFiles { try? FileManager.default.removeItem(at: file.sealed) }
        for directory in [attachments, historyAccounts, fileVault] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            where name.hasSuffix("." + TaoLocalSeal.fileExtension) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }

    /// Whether a folder of another space than `slot` holds anything: the spaces stand in the primary one's
    /// folders. No sign of an account by itself (an Add Account that was cut short leaves one too).
    static func holdsOtherSpaces(than slot: String, in roots: [URL]) -> Bool {
        !otherSpaces(than: slot, in: roots).isEmpty
    }

    static func otherSpaces(than slot: String, in roots: [URL]) -> Set<String> {
        var found: Set<String> = []
        for root in roots {
            let spaces = root.appendingPathComponent(TaoAccountSlot.spacesFolder, isDirectory: true)
            found.formUnion((try? FileManager.default.contentsOfDirectory(atPath: spaces.path)) ?? [])
        }
        return found.filter { $0 != slot && $0 != TaoAccountSlot.primary && TaoAccountSlot.isValid($0) }
    }

    /// Whether files of an account are here, sealed or cached: what an erase that was cut short leaves.
    var holdsAccountFiles: Bool {
        hasSealedData || ["encrypted-file-cache", "avatar-videos"].contains { name in
            !((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(name).path)) ?? []).isEmpty
        }
    }

    /// Everything this space keeps, as a wipe erases it (docs/client.md "Remote wipe"). `keepingOthers`
    /// is `TaoAccountScope.mayHaveOtherAccounts()` from before anything was deleted, never what lies in these
    /// folders now: another account may have nothing under one of them yet.
    func eraseAll(defaults: UserDefaults?, keepingOthers: Bool) {
        for folder in [root] + otherRoots {
            // Another space's folder holds nobody else's.
            guard keepingOthers, folder.deletingLastPathComponent().lastPathComponent != TaoAccountSlot.spacesFolder else {
                try? FileManager.default.removeItem(at: folder)
                continue
            }
            // The inbox holds what was shared into any account, each under its own key: this one's cannot be
            // opened any more and goes with the daily sweep, the others' wait for their account.
            if folder.lastPathComponent == Self.sharedInboxFolder { continue }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name != TaoAccountSlot.spacesFolder && name != TaoAccountRegistry.fileName {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
        for key in allDefaultsKeys { defaults?.removeObject(forKey: key) }
    }

    /// Step 4: `isExcludedFromBackup` on `Application Support/TaoS` (and on iOS on the App Group's
    /// folders), at every launch — it is cheap.
    func excludeFromBackup() {
        for directory in [root] + otherRoots {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var url = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
    }
}

// MARK: - The launch

/// What the launch did with the local store (docs/client.md "Migration" and "When a key is missing
/// or wrong").
nonisolated enum TaoLocalStoreBootOutcome: Equatable, Sendable {
    /// The store opens (after converting whatever plaintext there was).
    case ready
    /// Account keys present, the store key missing or wrong: the sealed data went, a new key was
    /// made, and the client rebuilds from the server (`local_store_rebuilt`).
    case rebuilt
    /// No account keys but data of an account, and nothing says the account should be here: everything
    /// local went with the store key; the client starts over (the first run, or the wiped screen).
    case erased
    /// No account keys, but the device's other records say this space holds an account: nothing was
    /// touched and nothing may be written. The person is told, and may remove the space (`space_damaged`).
    case damaged
    /// The Keychain cannot answer yet (before the first unlock): nothing was touched, and nothing
    /// may be written this launch.
    case unavailable
}

nonisolated enum TaoLocalStoreBoot {
    /// Whether the account keys are there. `unavailable` is never treated as missing.
    enum Identity: Equatable, Sendable {
        case present
        /// The key store answered, and it is not there.
        case missing
        /// It is not there, but the keychain it would be in did not answer (`TaoKeychainItem.Lookup.unanswered`).
        case unanswered
        case unavailable
    }

    /// What else this device knows, asked before a missing identity is taken for a reason to erase
    /// (docs/client.md "Account spaces", "When an identity is missing").
    struct Evidence: Equatable, Sendable {
        /// The registry's file is there, whether or not it opens.
        var hasRegistry: Bool
        /// An identity in any other slot, or a key store that cannot list them.
        var mayHaveOtherIdentities: Bool
        /// The wipe marker: the keys went on an order, so what is left must go.
        var wasWiped: Bool
        /// Another account is here or cannot be ruled out: what is erased is this space's only.
        var mayHaveOtherAccounts = false
    }

    /// Runs the launch steps in order: the missing-key table, the store key (step 1), the
    /// conversion of every plaintext store (step 3, all of it idempotent) and the backup exclusions
    /// (step 4). The identity's move to the shared group (step 2) is `TaoKeychainEntry.readMovingToSharedGroup()`,
    /// which the
    /// caller ran to learn `identity`. `ownerOfPlaintext` reads the owner of an
    /// unconverted state (`history_owner_account_id`).
    static func run(
        layout: TaoLocalStoreLayout,
        store: TaoLocalStore,
        identity: Identity,
        evidence: Evidence,
        defaults: UserDefaults = .standard,
        stateOwner: (Data) -> String?
    ) -> TaoLocalStoreBootOutcome {
        guard identity != .unavailable else { return .unavailable }
        let existing: SymmetricKey?
        do {
            existing = try store.existingKey()
        } catch TaoLocalStoreError.keychainUnanswered {
            // Sealed data and no word about its key: it may open tomorrow, so it is not thrown away.
            guard !layout.hasSealedData || (identity != .present && evidence.wasWiped) else { return .unavailable }
            existing = nil
        } catch {
            return .unavailable
        }

        // Row three: no account keys, but the state belongs to an account — what a wipe in the
        // notification extension or a reset Keychain leaves. Its owner is read from the plaintext
        // or, with the key, from the sealed copy; without the key it cannot be read, so whatever is
        // sealed is unreadable anyway. Erased only when nothing else speaks for the account.
        if identity != .present, belongsToAnAccount(layout: layout, key: existing, defaults: defaults, stateOwner: stateOwner) {
            if !evidence.wasWiped {
                if identity == .unanswered { return .unavailable }
                if evidence.hasRegistry || evidence.mayHaveOtherIdentities { return .damaged }
            }
            layout.eraseAll(defaults: defaults, keepingOthers: evidence.mayHaveOtherAccounts)
            store.eraseKey()
            return .erased
        }

        var outcome = TaoLocalStoreBootOutcome.ready
        if existing == nil {
            // Row two when anything was sealed before: it was sealed under a key that is gone.
            if layout.hasSealedData {
                layout.deleteSealedData()
                if identity == .present { outcome = .rebuilt }
            }
            do { try store.replaceKey() } catch { return .unavailable }
        }

        convertPlaintext(layout: layout, store: store, defaults: defaults)

        // Row two for a key that is there but wrong: the state does not open.
        if outcome == .ready, stateFails(layout: layout, store: store) {
            layout.deleteSealedData()
            do { try store.replaceKey() } catch { return .unavailable }
            if identity == .present { outcome = .rebuilt }
        }
        layout.excludeFromBackup()
        return outcome
    }

    /// Step 3 for the state, the archives and the journals. Attachments convert in the background
    /// (`TaoAttachmentStore.convertPlaintextFiles()`) and on first use: there may be many.
    static func convertPlaintext(layout: TaoLocalStoreLayout, store: TaoLocalStore, defaults: UserDefaults) {
        var convertedKeys: [String] = []
        var allConverted = true
        for file in layout.stateFiles {
            if let plain = file.plaintextFile {
                do { try store.convert(plain: plain, to: file.sealed, purpose: file.purpose) } catch { allConverted = false }
            }
            guard let source = file.defaultsKeys.lazy.compactMap({ key in defaults.data(forKey: key).map { (key, $0) } }).first else {
                continue
            }
            do {
                try store.write(source.1, to: file.sealed, purpose: file.purpose)
                guard try store.read(file.sealed, purpose: file.purpose) == source.1 else { throw TaoLocalStoreError.unreadable }
                convertedKeys.append(contentsOf: file.defaultsKeys)
            } catch {
                allConverted = false
            }
        }
        // The keys go only once every state file they feed is sealed and read back.
        if allConverted {
            for key in Set(convertedKeys) { defaults.removeObject(forKey: key) }
        }
        convertDirectory(layout.historyAccounts, store: store) { "history-account/\($0)" }
        convertDirectory(layout.fileVault, store: store) { "file-vault/\($0)" }
    }

    /// `<name>.json` → `<name>.tsl` for every plaintext file of an archive or journal directory.
    static func convertDirectory(_ directory: URL, store: TaoLocalStore, purpose: (String) -> String) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasSuffix(".json") {
            let stem = String(name.dropLast(".json".count))
            try? store.convert(plain: directory.appendingPathComponent(name),
                               to: directory.appendingPathComponent(stem + "." + TaoLocalSeal.fileExtension),
                               purpose: purpose(stem))
        }
    }

    private static func belongsToAnAccount(layout: TaoLocalStoreLayout, key: SymmetricKey?, defaults: UserDefaults,
                                           stateOwner: (Data) -> String?) -> Bool {
        for file in layout.stateFiles {
            if let plain = file.plaintextFile, let data = try? Data(contentsOf: plain), stateOwner(data) != nil { return true }
            for defaultsKey in file.defaultsKeys {
                if let data = defaults.data(forKey: defaultsKey), stateOwner(data) != nil { return true }
            }
            guard let sealed = try? Data(contentsOf: file.sealed) else { continue }
            guard let key else { return true }
            guard let data = try? TaoLocalSeal.open(sealed, purpose: file.purpose, key: key) else { return true }
            if stateOwner(data) != nil { return true }
        }
        return false
    }

    private static func stateFails(layout: TaoLocalStoreLayout, store: TaoLocalStore) -> Bool {
        layout.stateFiles.contains { file in
            guard FileManager.default.fileExists(atPath: file.sealed.path) else { return false }
            do {
                _ = try store.read(file.sealed, purpose: file.purpose)
                return false
            } catch TaoLocalStoreError.unreadable, TaoLocalStoreError.notSealed {
                return true
            } catch {
                return false
            }
        }
    }
}

// MARK: - The push context

/// `{"server_url", "account_id", "device_id"}` in the Keychain (on iOS in the shared group), which
/// the app rewrites whenever one of them changes: the notification extension signs its requests
/// with it, and a rebuild (`TaoLocalStoreBootOutcome.rebuilt`) finds its server and device in it.
nonisolated struct TaoPushContext: Codable, Equatable, Sendable {
    var serverURL: String
    var accountID: String
    var deviceID: String
    /// docs/client.md "Signed orders": the server admin the app pinned, so the extension can check an
    /// admin's wipe order. Absent in a context written before it.
    var serverAdminAccountID: String? = nil

    enum CodingKeys: String, CodingKey {
        case serverURL = "server_url"
        case accountID = "account_id"
        case deviceID = "device_id"
        case serverAdminAccountID = "server_admin_account_id"
    }
}

/// The push context of one space, in its key store.
nonisolated final class TaoPushContextStore: Sendable {
    private let keys: any TaoKeyStore
    private let slot: String
    private let lastWritten = OSAllocatedUnfairLock<TaoPushContext?>(initialState: nil)

    init(keys: any TaoKeyStore, slot: String) {
        self.keys = keys
        self.slot = slot
    }

    func load() -> TaoPushContext? {
        guard case .found(let data) = keys.read(.pushContext, slot: slot),
              let context = try? JSONDecoder().decode(TaoPushContext.self, from: data) else { return nil }
        lastWritten.withLock { $0 = context }
        return context
    }

    /// Writes it when it differs from what this process last wrote or read.
    func save(_ context: TaoPushContext) {
        guard lastWritten.withLock({ $0 }) != context, let data = try? JSONEncoder().encode(context) else { return }
        if keys.write(data, .pushContext, slot: slot) == errSecSuccess {
            lastWritten.withLock { $0 = context }
        }
    }

    func clear() {
        keys.delete(.pushContext, slot: slot)
        lastWritten.withLock { $0 = nil }
    }
}
