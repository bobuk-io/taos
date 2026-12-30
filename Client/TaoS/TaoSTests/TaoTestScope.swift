import CryptoKit
import Foundation
@testable import TaoS

/// The space of a test that needs one and is not about spaces: keys in memory, no settings, a
/// folder of its own under `tmp`. Production code names its space everywhere; these overloads are
/// the tests' shorthand and exist only here.
enum TaoTest {
    static let scope = TaoAppScope.hermetic()

    /// Real places without anything of this Mac's: folders under `root`, settings of a suite of their
    /// own, keys in `keys`. What the launch, the registry and an erase do there is real.
    static func places(root: URL, keys: TaoMemoryKeyStore, defaults: UserDefaults) -> TaoAccountPlaces {
        TaoAccountPlaces(applicationSupport: root.appendingPathComponent("TaoS", isDirectory: true), appGroup: nil,
                         defaults: defaults, sharedDefaults: defaults, keys: keys, isHermetic: false)
    }
}

extension TaoClientModel {
    convenience init() { self.init(scope: .hermetic()) }
}

extension TaoServerClient {
    init(serverURL: String) { self.init(serverURL: serverURL, scope: TaoTest.scope) }
}

extension TaoTransferV2Flow {
    convenience init() { self.init(scope: TaoTest.scope) }
}

extension TaoSystemFeedCenter {
    convenience init(fileURL: URL?) { self.init(fileURL: fileURL, store: TaoTest.scope.store) }
}

extension TaoSavedHistoryPartitions {
    init(root: URL) { self.init(root: root, store: TaoTest.scope.store) }
}

extension TaoFileVaultController {
    convenience init(root: URL, request: @escaping Request) {
        self.init(root: root, disk: TaoFileVaultDisk(store: TaoTest.scope.store), clock: TaoTest.scope.clock, request: request)
    }
}

nonisolated extension TaoRequestClock {
    convenience init(defaults: UserDefaults?) { self.init(defaults: TaoScopedDefaults(defaults)) }
}

nonisolated func taoSentAtNow() -> Int { TaoTest.scope.clock.sentAtNow() }

nonisolated extension TaoAccount {
    func messageEnvelope(
        senderDeviceID: String, recipientAccountID: String, recipientEncryptionPublicKey: String, plaintext: Data,
        pushBehavior: String? = nil, chatID: String? = nil
    ) throws -> MessageEnvelopePayload {
        try messageEnvelope(senderDeviceID: senderDeviceID, recipientAccountID: recipientAccountID,
                            recipientEncryptionPublicKey: recipientEncryptionPublicKey, plaintext: plaintext,
                            pushBehavior: pushBehavior, chatID: chatID, clock: TaoTest.scope.clock)
    }

    func signedHeaders(method: String, path: String, body: Data, deviceID: String, url: URL? = nil,
                       signer: TaoRequestSigner? = nil) throws -> [String: String] {
        try signedHeaders(method: method, path: path, body: body, deviceID: deviceID, url: url, clock: TaoTest.scope.clock, signer: signer)
    }

    func deviceKeyCertificateV2(deviceID: String) throws -> TaoDeviceKeyPayload {
        try deviceKeyCertificateV2(deviceID: deviceID, issuedAt: taoSentAtNow())
    }

    static func importTransferPayload(_ payload: String) throws -> TaoTransferredAccount {
        try importTransferPayload(payload, now: TaoTest.scope.clock.now())
    }

    func chatCopies(plaintext: Data, deviceID: String, chatID: String, members: [TaoWeMember],
                    botAccountID: String? = nil, botPlaintext: Data? = nil) throws -> [MessageEnvelopePayload] {
        try chatCopies(plaintext: plaintext, deviceID: deviceID, chatID: chatID, members: members,
                       botAccountID: botAccountID, botPlaintext: botPlaintext, clock: TaoTest.scope.clock)
    }
}

extension TaoAccount {
    func weCopies(plaintext: Data, deviceID: String, members: [TaoWeMember]) throws -> [MessageEnvelopePayload] {
        try weCopies(plaintext: plaintext, deviceID: deviceID, members: members, clock: TaoTest.scope.clock)
    }
}

nonisolated extension TaoEnvelopeVerification {
    static func check(
        _ envelope: MessageEnvelopePayload, signingPublicKey: String?, keyChain: [TaoKeyRotationRecord]? = nil,
        fromHistory: Bool = false, now: Int? = nil, learnedAt: ((TaoKeyRotationRecord) -> Int?)? = nil
    ) -> Outcome {
        check(envelope, signingPublicKey: signingPublicKey, chains: TaoTest.scope.keyChains, keyChain: keyChain,
              fromHistory: fromHistory, now: now, learnedAt: learnedAt)
    }
}

nonisolated extension TaoKeyPinning {
    static func decide(pinned: Pinned?, offered: Offered, bundleRequired: Bool = false, now: Date = Date()) -> Decision {
        decide(pinned: pinned, offered: offered, chains: TaoTest.scope.keyChains, bundleRequired: bundleRequired, now: now)
    }
}

extension TaoContactPin {
    static func resolve<C: TaoSharedContact>(_ offered: C, existing: C?, bundleRequired: Bool, now: Date = Date())
        -> (contact: C?, notice: TaoContactPinNotice?, refusal: String?) {
        resolve(offered, existing: existing, bundleRequired: bundleRequired, chains: TaoTest.scope.keyChains, now: now)
    }
}

nonisolated extension TaoHistoryDecryption {
    static func open(_ envelopes: [MessageEnvelopePayload], account: TaoAccount, signingKeys: [String: String] = [:]) async -> [TaoOpenedEnvelope?] {
        await open(envelopes, account: account, signingKeys: signingKeys, chains: TaoTest.scope.keyChains)
    }
}

nonisolated extension TaoNotificationText {
    static func body(of envelope: MessageEnvelopePayload, pushedMessageID: String, signingPublicKey: String?, account: TaoAccount) -> String? {
        body(of: envelope, pushedMessageID: pushedMessageID, signingPublicKey: signingPublicKey, account: account, chains: TaoTest.scope.keyChains)
    }
}

nonisolated extension TaoFreeze {
    static func readFlag(for accountID: String?, _ defaults: UserDefaults) -> Flag? { readFlag(for: accountID, TaoScopedDefaults(defaults)) }
    static func writeFlag(_ flag: Flag, _ defaults: UserDefaults) { writeFlag(flag, TaoScopedDefaults(defaults)) }
    static func clearFlag(_ defaults: UserDefaults) { clearFlag(TaoScopedDefaults(defaults)) }
}

nonisolated extension TaoKeysLeftOut {
    static func readFlag(for accountID: String?, _ defaults: UserDefaults) -> Flag? { readFlag(for: accountID, TaoScopedDefaults(defaults)) }
    static func writeFlag(_ flag: Flag, _ defaults: UserDefaults) { writeFlag(flag, TaoScopedDefaults(defaults)) }
    static func clearFlag(_ defaults: UserDefaults) { clearFlag(TaoScopedDefaults(defaults)) }
    static func clearOrderFlag(_ defaults: UserDefaults) { clearOrderFlag(TaoScopedDefaults(defaults)) }
}

nonisolated extension TaoWipe {
    static func readMarker(_ defaults: UserDefaults) -> Marker? { readMarker(TaoScopedDefaults(defaults)) }
    static func writeMarker(by: String, at date: Date = Date(), _ defaults: UserDefaults) { writeMarker(by: by, at: date, TaoScopedDefaults(defaults)) }
    static func clearMarker(_ defaults: UserDefaults) { clearMarker(TaoScopedDefaults(defaults)) }
    static func acknowledgement(account: TaoAccount, deviceID: String, serverURL: String) -> URLRequest? {
        acknowledgement(account: account, deviceID: deviceID, serverURL: serverURL, clock: TaoTest.scope.clock)
    }
}

nonisolated extension TaoLocalStoreBoot {
    /// A device with nothing else to say about the account.
    static func run(layout: TaoLocalStoreLayout, store: TaoLocalStore, identity: Identity, defaults: UserDefaults = .standard,
                    stateOwner: (Data) -> String?) -> TaoLocalStoreBootOutcome {
        run(layout: layout, store: store, identity: identity,
            evidence: Evidence(hasRegistry: false, mayHaveOtherIdentities: false, wasWiped: false),
            defaults: defaults, stateOwner: stateOwner)
    }
}

nonisolated extension TaoCallInvitePayload {
    static func key(of call: TaoCallPayload, account: TaoAccount, signingPublicKey: String?) -> String? {
        key(of: call, account: account, signingPublicKey: signingPublicKey, chains: TaoTest.scope.keyChains)
    }
}

nonisolated extension TaoGroupAdmin {
    static func next(after latest: TaoGroupDocument, _ change: (inout TaoGroupDocument) -> Void) -> TaoGroupDocument {
        next(after: latest, now: taoSentAtNow(), change)
    }
}

extension TaoAccountPinStore {
    @discardableResult
    mutating func offer(accountID: String, signingPublicKey: String?, encryptionPublicKey: String,
                        keyBundle: TaoKeyBundlePayload?, bundleRequired: Bool = false, now: Date = Date()) -> Outcome {
        offer(accountID: accountID, signingPublicKey: signingPublicKey, encryptionPublicKey: encryptionPublicKey,
              keyBundle: keyBundle, bundleRequired: bundleRequired, chains: TaoTest.scope.keyChains, now: now)
    }

    @discardableResult
    mutating func acceptPending(_ accountID: String) -> Bool { acceptPending(accountID, chains: TaoTest.scope.keyChains) }
}

nonisolated extension TaoAccount {
    func transferQRPayload(deviceID: String, label: String, serverURL: String, keyChain: [TaoKeyRotationRecord] = []) throws -> String {
        try transferQRPayload(deviceID: deviceID, label: label, serverURL: serverURL, keyChain: keyChain, now: TaoTest.scope.clock.now())
    }

    func transferPayloadJSON(deviceID: String, label: String, serverURL: String, keyChain: [TaoKeyRotationRecord] = []) throws -> Data {
        try transferPayloadJSON(deviceID: deviceID, label: label, serverURL: serverURL, keyChain: keyChain, now: TaoTest.scope.clock.now())
    }
}

nonisolated extension TaoSignedOrders {
    static func holder(account: TaoAccount, deviceID: String, pinnedAdmin: String?) -> Holder {
        holder(account: account, deviceID: deviceID, pinnedAdmin: pinnedAdmin, chains: TaoTest.scope.keyChains)
    }
}

nonisolated extension TaoAdminResign {
    static func groups(_ state: TaoGroupsState, ownAccountID: String, signingPublicKey: String) -> [(groupID: String, document: TaoGroupDocument)] {
        groups(state, ownAccountID: ownAccountID, signingPublicKey: signingPublicKey, now: taoSentAtNow())
    }

    static func we(_ state: TaoWeState?, ownAccountID: String, signingPublicKey: String) -> TaoGroupDocument? {
        we(state, ownAccountID: ownAccountID, signingPublicKey: signingPublicKey, now: taoSentAtNow())
    }
}

nonisolated extension TaoWeSigned {
    static func plan(list: [TaoWeListEntryPayload], applied: TaoGroupDocument?, adminAccountID: String) -> Plan {
        plan(list: list, applied: applied, adminAccountID: adminAccountID, now: taoSentAtNow())
    }
}
