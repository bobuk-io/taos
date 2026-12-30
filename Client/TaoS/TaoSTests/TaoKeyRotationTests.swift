//
//  TaoKeyRotationTests.swift
//  TaoSTests
//
//  docs/protocol.md "Key rotation and device keys" on the shared vectors (`TaoEnvelopeVectors`,
//  `key_rotation`, from `Bot/tests/envelope_vectors.json`): the chain that holds and the ones that
//  must not, retired keys and their envelopes, device key certificates, the package byte for byte,
//  taking a package, two devices reissuing in turn, a transfer that carries the generation, and a
//  pin that follows the chain silently.
//

import CryptoKit
import Foundation
import Testing
@testable import TaoS

struct TaoKeyRotationTests {
    private struct Keys: Decodable {
        let signingPrivateKey: String
        let encryptionPrivateKey: String
        let signingPublicKey: String
        let encryptionPublicKey: String
        enum CodingKeys: String, CodingKey {
            case signingPrivateKey = "signing_private_key", encryptionPrivateKey = "encryption_private_key"
            case signingPublicKey = "signing_public_key", encryptionPublicKey = "encryption_public_key"
        }
    }
    private struct InvalidChain: Decodable {
        let why: String
        let accountID: String
        let keyChain: [TaoKeyRotationRecord]
        let signingPublicKey: String
        let encryptionPublicKey: String
        let problem: String
        enum CodingKeys: String, CodingKey {
            case why, accountID = "account_id", keyChain = "key_chain", signingPublicKey = "signing_public_key"
            case encryptionPublicKey = "encryption_public_key", problem
        }
    }
    private struct EnvelopeCase: Decodable {
        let why: String
        let envelope: MessageEnvelopePayload
        let valid: Bool
    }
    private struct DeviceCase: Decodable {
        let why: String
        let deviceID: String
        let publicKey: String
        let signature: String
        enum CodingKeys: String, CodingKey { case why, deviceID = "device_id", publicKey = "public_key", signature }
    }
    private struct DeviceKeys: Decodable {
        let canonicalOfFirst: String
        let valid: [DeviceCase]
        let invalid: [DeviceCase]
        enum CodingKeys: String, CodingKey { case canonicalOfFirst = "canonical_of_first", valid, invalid }
    }
    private struct Holder: Decodable {
        let keyGeneration: Int
        let signingPrivateKey: String
        let encryptionPrivateKey: String
        let previousEncryptionPrivateKeys: [String]
        enum CodingKeys: String, CodingKey {
            case keyGeneration = "key_generation", signingPrivateKey = "signing_private_key"
            case encryptionPrivateKey = "encryption_private_key"
            case previousEncryptionPrivateKeys = "previous_encryption_private_keys"
        }
    }
    private struct Package: Decodable {
        let deviceID: String
        let devicePrivateKey: String
        let devicePublicKey: String
        let keyGeneration: Int
        let ephemeralPrivateKey: String
        let nonce: String
        let aad: String
        let plaintext: String
        let sealed: String
        let response: TaoKeyPackagePayload
        let holder: Holder
        let installedPreviousEncryptionPrivateKeys: [String]
        let wrongDevicePrivateKey: String
        enum CodingKeys: String, CodingKey {
            case deviceID = "device_id", devicePrivateKey = "device_private_key", devicePublicKey = "device_public_key"
            case keyGeneration = "key_generation", ephemeralPrivateKey = "ephemeral_private_key", nonce, aad, plaintext
            case sealed, response, holder
            case installedPreviousEncryptionPrivateKeys = "installed_previous_encryption_private_keys"
            case wrongDevicePrivateKey = "wrong_device_private_key"
        }
    }
    private struct RetiredKey: Decodable {
        let key: String
        let retiredAt: Int?
        enum CodingKeys: String, CodingKey { case key, retiredAt = "retired_at" }
    }
    private struct Rotation: Decodable {
        let accountID: String
        let canonicalOfFirst: String
        let keyChain: [TaoKeyRotationRecord]
        let signingPublicKey: String
        let encryptionPublicKey: String
        let keyBundle: TaoKeyBundlePayload
        let signingKeys: [RetiredKey]
        let keys: [String: Keys]
        let invalidChains: [InvalidChain]
        let envelopes: [EnvelopeCase]
        let deviceKey: DeviceKeys
        let package: Package
        enum CodingKeys: String, CodingKey {
            case accountID = "account_id", canonicalOfFirst = "canonical_of_first", keyChain = "key_chain"
            case signingPublicKey = "signing_public_key", encryptionPublicKey = "encryption_public_key"
            case keyBundle = "key_bundle", signingKeys = "signing_keys", keys, invalidChains = "invalid_chains"
            case envelopes, deviceKey = "device_key", package
        }
    }
    private struct Vectors: Decodable {
        let keyRotation: Rotation
        enum CodingKeys: String, CodingKey { case keyRotation = "key_rotation" }
    }

    private let rotation: Rotation = {
        try! JSONDecoder().decode(Vectors.self, from: Data(TaoEnvelopeVectors.json.utf8)).keyRotation
    }()

    private func account(_ keys: Keys, id: String? = nil, generation: Int = 0, previous: [String] = [], device: String? = nil) throws -> TaoAccount {
        try TaoAccount.importRaw(RawKeyExport(
            version: "v1", signingPrivateKey: keys.signingPrivateKey, encryptionPrivateKey: keys.encryptionPrivateKey,
            accountID: id, keyGeneration: generation, previousEncryptionPrivateKeys: previous, devicePrivateKey: device
        ))
    }

    private var holder: TaoAccount {
        get throws {
            let holder = rotation.package.holder
            return try TaoAccount.importRaw(RawKeyExport(
                version: "v1", signingPrivateKey: holder.signingPrivateKey, encryptionPrivateKey: holder.encryptionPrivateKey,
                accountID: rotation.accountID, keyGeneration: holder.keyGeneration,
                previousEncryptionPrivateKeys: holder.previousEncryptionPrivateKeys,
                devicePrivateKey: rotation.package.devicePrivateKey
            ))
        }
    }

    @Test func theChainHoldsAndTheBrokenOnesDoNot() {
        #expect(TaoKeyRotation.canonical(accountID: rotation.accountID, record: rotation.keyChain[0]) == rotation.canonicalOfFirst)
        #expect(TaoKeyRotation.chainProblem(
            accountID: rotation.accountID, chain: rotation.keyChain,
            signingPublicKey: rotation.signingPublicKey, encryptionPublicKey: rotation.encryptionPublicKey
        ) == nil)
        let keys = TaoKeyRotation.signingKeys(chain: rotation.keyChain, current: rotation.signingPublicKey)
        #expect(keys.map(\.key) == rotation.signingKeys.map(\.key))
        #expect(keys.map(\.retiredAt) == rotation.signingKeys.map(\.retiredAt))
        for broken in rotation.invalidChains {
            #expect(TaoKeyRotation.chainProblem(
                accountID: broken.accountID, chain: broken.keyChain,
                signingPublicKey: broken.signingPublicKey, encryptionPublicKey: broken.encryptionPublicKey
            ) == broken.problem, "\(broken.why)")
        }
    }

    @Test func retiredKeysVerifyOnlyWhatTheySignedBeforeRetirement() {
        for item in rotation.envelopes {
            let outcome = TaoEnvelopeVerification.check(
                item.envelope, signingPublicKey: rotation.signingPublicKey, keyChain: rotation.keyChain
            )
            #expect((outcome == .verified) == item.valid, "\(item.why)")
        }
    }

    @Test func deviceKeyCertificates() {
        let keys = rotation.signingKeys.map(\.key)
        #expect(TaoKeyRotation.canonicalDeviceKey(
            accountID: rotation.accountID, deviceID: "alice-mac", publicKey: rotation.deviceKey.valid[0].publicKey
        ) == rotation.deviceKey.canonicalOfFirst)
        for item in rotation.deviceKey.valid {
            #expect(TaoKeyRotation.deviceKeyVerifies(
                accountID: rotation.accountID, deviceID: item.deviceID,
                key: TaoDeviceKeyPayload(publicKey: item.publicKey, signature: item.signature), signingKeys: keys
            ), "\(item.why)")
        }
        for item in rotation.deviceKey.invalid {
            #expect(!TaoKeyRotation.deviceKeyVerifies(
                accountID: rotation.accountID, deviceID: item.deviceID,
                key: TaoDeviceKeyPayload(publicKey: item.publicKey, signature: item.signature), signingKeys: keys
            ), "\(item.why)")
        }
    }

    @Test func thePackageSealsByteForByteAndOpens() throws {
        let package = rotation.package
        #expect(String(decoding: TaoKeyRotation.packageAAD(
            accountID: rotation.accountID, deviceID: package.deviceID, generation: package.keyGeneration
        ), as: UTF8.self) == package.aad)
        let sealed = try TaoKeyRotation.sealPackage(
            devicePublicKey: package.devicePublicKey, accountID: rotation.accountID, deviceID: package.deviceID,
            generation: package.keyGeneration, plaintext: Data(package.plaintext.utf8),
            ephemeral: Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64URL: package.ephemeralPrivateKey)),
            nonce: Data(base64URL: package.nonce)
        )
        let wrapper = try JSONSerialization.jsonObject(with: Data(base64URL: sealed)) as? [String: String]
        #expect(wrapper?["ciphertext"] == package.sealed)
        let device = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64URL: package.devicePrivateKey))
        let opened = try TaoKeyRotation.openPackage(
            deviceKey: device, package: package.response.package, accountID: rotation.accountID,
            deviceID: package.deviceID, generation: package.keyGeneration
        )
        #expect(String(decoding: opened, as: UTF8.self) == package.plaintext)
        let wrong = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64URL: package.wrongDevicePrivateKey))
        #expect(throws: (any Error).self) {
            try TaoKeyRotation.openPackage(deviceKey: wrong, package: package.response.package, accountID: rotation.accountID,
                                           deviceID: package.deviceID, generation: package.keyGeneration)
        }
        #expect(throws: (any Error).self) {
            try TaoKeyRotation.openPackage(deviceKey: device, package: package.response.package, accountID: rotation.accountID,
                                           deviceID: "alice-phone", generation: package.keyGeneration)
        }
    }

    @Test func theVectorPackageMovesItsDeviceToTheNewKeys() throws {
        let installed = try TaoKeyRotation.install(try holder, response: rotation.package.response, deviceID: rotation.package.deviceID)
        #expect(installed.accountID == rotation.accountID)
        #expect(installed.keyGeneration == 2)
        #expect(installed.signingPublicKey == rotation.signingPublicKey)
        #expect(installed.encryptionPublicKey == rotation.encryptionPublicKey)
        #expect(installed.rawExport().previousEncryptionPrivateKeys == rotation.package.installedPreviousEncryptionPrivateKeys)
        #expect(installed.deviceKey != nil)
        #expect(throws: TaoClientError.self) {
            try TaoKeyRotation.install(try holder, response: rotation.package.response, deviceID: "alice-phone")
        }
        #expect(throws: TaoClientError.self) {
            try TaoKeyRotation.install(installed, response: rotation.package.response, deviceID: rotation.package.deviceID)
        }
        // What the Keychain keeps comes back whole.
        let stored = try TaoAccount.importRaw(installed.rawExport())
        #expect(stored.accountID == rotation.accountID && stored.keyGeneration == 2 && stored.deviceKey != nil)
    }

    @Test func twoDevicesReissueInTurnAndOldMailStillOpens() throws {
        let first = TaoAccount.generate()
        let mac = first.withDeviceKey()
        let phone = first.withDeviceKey()
        let devices = TaoDevicesPayload(devices: [
            TaoDeviceEntry(deviceID: "mac", deviceKey: try mac.deviceKeyCertificate(deviceID: "mac")),
            TaoDeviceEntry(deviceID: "phone", deviceKey: try phone.deviceKeyCertificate(deviceID: "phone")),
            TaoDeviceEntry(deviceID: "old"),
        ], wiped: nil, keyChain: [])
        // A self-sync copy the mac signs before the rotation: it verifies for the phone afterwards.
        let selfCopy = try mac.messageEnvelope(senderDeviceID: "mac", recipientAccountID: first.accountID,
                                               recipientEncryptionPublicKey: first.encryptionPublicKey, plaintext: Data("{}".utf8))
        let outcome = try TaoKeyRotation.rotate(mac, devices: devices, ownDeviceID: "mac", now: Date().addingTimeInterval(1))
        #expect(outcome.leftOut == ["old"])
        let body = try JSONSerialization.jsonObject(with: outcome.body) as? [String: Any]
        let packages = body?["packages"] as? [[String: String]]
        #expect(packages?.map { $0["device_id"] } == ["phone"])
        // Every other active device is in `packages` or named in `leave_out`.
        #expect(body?["leave_out"] as? [String] == ["old"])
        let record = try JSONDecoder().decode(TaoKeyRotationRecord.self, from: JSONSerialization.data(withJSONObject: body?["rotation"] as Any))
        #expect(outcome.account.accountID == first.accountID && outcome.account.keyGeneration == 1)
        let phoneNow = try TaoKeyRotation.install(
            phone, response: TaoKeyPackagePayload(keyGeneration: 1, package: packages?[0]["package"] ?? "", keyChain: [record]),
            deviceID: "phone"
        )
        #expect(phoneNow.signingPublicKey == outcome.account.signingPublicKey)
        let sender = TaoAccount.generate()
        let old = try sender.messageEnvelope(senderDeviceID: "s", recipientAccountID: first.accountID,
                                             recipientEncryptionPublicKey: first.encryptionPublicKey, plaintext: Data("before".utf8))
        let new = try sender.messageEnvelope(senderDeviceID: "s", recipientAccountID: first.accountID,
                                             recipientEncryptionPublicKey: outcome.account.encryptionPublicKey, plaintext: Data("after".utf8))
        for device in [outcome.account, phoneNow] {
            #expect(try device.decrypt(envelope: old) == Data("before".utf8))
            #expect(try device.decrypt(envelope: new) == Data("after".utf8))
            #expect(try device.messageKey(for: old).withUnsafeBytes { Data($0) } == (try first.messageKey(for: old)).withUnsafeBytes { Data($0) })
        }
        #expect(throws: (any Error).self) { try first.decrypt(envelope: new) }
        #expect(TaoEnvelopeVerification.check(selfCopy, signingPublicKey: phoneNow.signingPublicKey, keyChain: [record]) == .verified)
        // What the mac's old key signs after the rotation does not.
        let late = try mac.messageEnvelope(senderDeviceID: "mac", recipientAccountID: first.accountID,
                                           recipientEncryptionPublicKey: first.encryptionPublicKey, plaintext: Data("{}".utf8))
        var lateCopy = late
        lateCopy.sentAt = record.issuedAt + 1
        lateCopy.envelopeSignature = try mac.sign(canonicalMessage(lateCopy))
        #expect(TaoEnvelopeVerification.check(lateCopy, signingPublicKey: phoneNow.signingPublicKey, keyChain: [record]) != .verified)
        // docs/protocol.md "Retired keys": a v1 certificate under the retired key gets no package…
        let stale = try TaoKeyRotation.rotate(phoneNow, devices: TaoDevicesPayload(devices: [
            TaoDeviceEntry(deviceID: "mac", deviceKey: try mac.deviceKeyCertificate(deviceID: "mac")),
        ], wiped: nil, keyChain: [record]), ownDeviceID: "phone")
        #expect(stale.leftOut == ["mac"], "a certificate of a retired key certifies nothing")
        // …so the mac certifies its key again under the new one, and the second rotation, from the
        // phone, reaches it.
        let again = try TaoKeyRotation.rotate(phoneNow, devices: TaoDevicesPayload(devices: [
            TaoDeviceEntry(deviceID: "mac", deviceKey: try outcome.account.deviceKeyCertificate(deviceID: "mac")),
        ], wiped: nil, keyChain: [record]), ownDeviceID: "phone")
        let body2 = try JSONSerialization.jsonObject(with: again.body) as? [String: Any]
        let record2 = try JSONDecoder().decode(TaoKeyRotationRecord.self, from: JSONSerialization.data(withJSONObject: body2?["rotation"] as Any))
        let package2 = (body2?["packages"] as? [[String: String]])?.first?["package"] ?? ""
        let macNow = try TaoKeyRotation.install(
            outcome.account, response: TaoKeyPackagePayload(keyGeneration: 2, package: package2, keyChain: [record, record2]), deviceID: "mac"
        )
        #expect(macNow.signingPublicKey == again.account.signingPublicKey)
        #expect(try macNow.decrypt(envelope: old) == Data("before".utf8))
        // Keys a newer chain retired cannot reissue.
        #expect(throws: TaoClientError.self) {
            try TaoKeyRotation.rotate(outcome.account, devices: TaoDevicesPayload(devices: [], wiped: nil, keyChain: [record, record2]), ownDeviceID: "mac")
        }
    }

    @Test func aTransferCarriesTheGenerationAndTheEarlierKeysButNoDeviceKey() throws {
        let holder = try holder
        let link = try holder.transferQRPayload(
            deviceID: "new", label: "New", serverURL: "https://chat.example.org", keyChain: [rotation.keyChain[0]]
        )
        #expect(!link.contains("device_private_key"))
        let payload = String(link.dropFirst("taos://transfer-account?payload=".count))
        let wrapper = try JSONDecoder().decode(AccountTransferPayload.self, from: Data(base64URL: payload))
        #expect(wrapper.keyChain == [rotation.keyChain[0]], "the chain travels with the keys")
        let moved = try TaoAccount.importTransferPayload(payload).account
        #expect(moved.accountID == rotation.accountID)
        #expect(moved.keyGeneration == 1)
        #expect(moved.deviceKey == nil)
        #expect(moved.previousEncryptionKeys.count == 1)
        // A reissued account whose chain this device does not hold makes no QR: every importer would refuse it.
        #expect(throws: TaoClientError.self) {
            try holder.transferQRPayload(deviceID: "new", label: "New", serverURL: "https://chat.example.org")
        }
        #expect(throws: TaoClientError.self) {
            try holder.transferQRPayload(deviceID: "new", label: "New", serverURL: "https://chat.example.org", keyChain: rotation.keyChain)
        }
    }

    /// docs/protocol.md "Account Transfer QR": a payload of a reissued account, as anyone could make it.
    private func transferPayload(
        signing: String, encryption: String, accountID: String, generation: Int, chain: [TaoKeyRotationRecord]?,
        now: Date = Date()
    ) throws -> String {
        try JSON.data(AccountTransferPayload(
            version: "v1", kind: "tao-account-transfer", createdAt: Int(now.timeIntervalSince1970), deviceID: "d",
            label: "L", accountID: accountID, serverURL: "https://evil.example.net", keyChain: chain,
            account: RawKeyExport(
                version: "v1", signingPrivateKey: signing, encryptionPrivateKey: encryption,
                accountID: generation > 0 ? accountID : nil, keyGeneration: generation > 0 ? generation : nil
            )
        )).base64URLString()
    }

    private func isInvalid(_ error: any Error) -> Bool {
        if case TaoClientError.invalidExport = error { return true }
        return false
    }

    /// The account id of a reissued account is believed only through its chain, from the key the
    /// id names to the signing key the payload carries.
    @Test func aTransferWithSomeoneElsesIDAndOwnKeysIsRefused() throws {
        let attacker = TaoAccount.generate()
        let signing = attacker.signingPrivateKeyData.base64URLString()
        let encryption = attacker.encryptionPrivateKeyData.base64URLString()
        // No chain at all: refused, and the words say the other device needs a newer TaoS.
        #expect {
            try TaoAccount.importTransferPayload(try transferPayload(
                signing: signing, encryption: encryption, accountID: rotation.accountID, generation: 1, chain: nil))
        } throws: { error in
            if case TaoClientError.transferNoKeyChain = error { return true }
            return false
        }
        #expect(TaoClientError.transferNoKeyChain.errorDescription == TaoClientError.transferNoServer.errorDescription)
        // The victim's real chain does not end at the attacker's key.
        #expect {
            try TaoAccount.importTransferPayload(try transferPayload(
                signing: signing, encryption: encryption, accountID: rotation.accountID, generation: 1, chain: [rotation.keyChain[0]]))
        } throws: { isInvalid($0) }
        // A chain the attacker signed starts at the attacker's own first key, which names another id.
        let forged = try TaoKeyRotation.rotate(TaoAccount.generate(), devices: TaoDevicesPayload(devices: [], wiped: nil, keyChain: []), ownDeviceID: "x", fresh: attacker)
        let forgedBody = try JSONSerialization.jsonObject(with: forged.body) as? [String: Any]
        let forgedRecord = try JSONDecoder().decode(TaoKeyRotationRecord.self, from: JSONSerialization.data(withJSONObject: forgedBody?["rotation"] as Any))
        #expect {
            try TaoAccount.importTransferPayload(try transferPayload(
                signing: signing, encryption: encryption, accountID: rotation.accountID, generation: 1, chain: [forgedRecord]))
        } throws: { isInvalid($0) }
        // The right keys and chain, but a generation the chain does not have.
        let gen1 = rotation.keys["gen1"]!
        #expect {
            try TaoAccount.importTransferPayload(try transferPayload(
                signing: gen1.signingPrivateKey, encryption: gen1.encryptionPrivateKey, accountID: rotation.accountID,
                generation: 2, chain: [rotation.keyChain[0]]))
        } throws: { isInvalid($0) }
        // An account that never reissued carries no chain.
        let first = rotation.keys["first"]!
        #expect {
            try TaoAccount.importTransferPayload(try transferPayload(
                signing: first.signingPrivateKey, encryption: first.encryptionPrivateKey, accountID: rotation.accountID,
                generation: 0, chain: [rotation.keyChain[0]]))
        } throws: { isInvalid($0) }
        // The chain that holds imports, at either generation.
        let moved = try TaoAccount.importTransferPayload(try transferPayload(
            signing: gen1.signingPrivateKey, encryption: gen1.encryptionPrivateKey, accountID: rotation.accountID,
            generation: 1, chain: [rotation.keyChain[0]]))
        #expect(moved.account.accountID == rotation.accountID && moved.account.signingPublicKey == gen1.signingPublicKey)
        let gen2 = rotation.keys["gen2"]!
        let latest = try TaoAccount.importTransferPayload(try transferPayload(
            signing: gen2.signingPrivateKey, encryption: gen2.encryptionPrivateKey, accountID: rotation.accountID,
            generation: 2, chain: rotation.keyChain))
        #expect(latest.account.accountID == rotation.accountID && latest.account.keyGeneration == 2)
    }

    @Test func aPinFollowsAChainTheAccountSignedSilently() throws {
        let first = rotation.keys["first"]!
        let pinned = TaoKeyPinning.Pinned(signingPublicKey: first.signingPublicKey, encryptionPublicKey: first.encryptionPublicKey, keyBundle: nil)
        let offered = TaoKeyPinning.Offered(
            accountID: rotation.accountID, signingPublicKey: rotation.signingPublicKey,
            encryptionPublicKey: rotation.encryptionPublicKey, keyBundle: rotation.keyBundle, keyChain: rotation.keyChain
        )
        #expect(TaoKeyPinning.decide(pinned: pinned, offered: offered) == .apply(
            signingPublicKey: rotation.signingPublicKey, encryptionPublicKey: rotation.encryptionPublicKey, keyBundle: rotation.keyBundle
        ))
        // A broken chain is refused; a new signing key without one is not the account's.
        var broken = offered
        broken.keyChain = rotation.invalidChains[0].keyChain
        if case .refuse = TaoKeyPinning.decide(pinned: pinned, offered: broken) {} else { Issue.record("a broken chain is refused") }
        var unchained = offered
        unchained.keyChain = []
        if case .refuse = TaoKeyPinning.decide(pinned: pinned, offered: unchained) {} else { Issue.record("no chain, no rotation") }
        // First sight of a rotated account pins its current keys.
        #expect(TaoKeyPinning.decide(pinned: nil, offered: offered) == .apply(
            signingPublicKey: rotation.signingPublicKey, encryptionPublicKey: rotation.encryptionPublicKey, keyBundle: rotation.keyBundle
        ))
    }

    @Test func retiredKeyRejectsPostRetirementEnvelopeEvenWithSecondPrecisionSentAt() throws {
        let first = rotation.keys["first"]!
        let retiredAtMs = try #require(rotation.keyChain.first?.issuedAt)
        // A legacy second-precision timestamp AFTER retirement (in seconds, numerically smaller than retiredAtMs)
        // must be normalized to milliseconds and rejected, not accepted via raw `sentAt <= retiredAtMs`.
        let afterRetirementSec = (retiredAtMs / 1000) + 60
        let oldSigner = try TaoAccount.importRaw(RawKeyExport(
            version: "v1",
            signingPrivateKey: first.signingPrivateKey,
            encryptionPrivateKey: first.encryptionPrivateKey
        ))
        let recipient = TaoAccount.generate()
        var env = try oldSigner.messageEnvelope(
            senderDeviceID: "dev",
            recipientAccountID: recipient.accountID,
            recipientEncryptionPublicKey: recipient.encryptionPublicKey,
            plaintext: Data("late".utf8)
        )
        env.sentAt = afterRetirementSec
        env.envelopeSignature = try oldSigner.sign(canonicalMessage(env))
        #expect(!TaoKeyRotation.envelopeVerifies(
            env, signerAccountID: rotation.accountID,
            signingPublicKey: rotation.signingPublicKey, chain: rotation.keyChain
        ))
    }

    /// A rotation with nothing left out still says so, and a device being erased is in neither list.
    @Test func theRotateBodyNamesEveryDeviceLeftOut() throws {
        let first = TaoAccount.generate()
        let mac = first.withDeviceKey()
        var erased = TaoDeviceEntry(deviceID: "erased")
        erased.wipe = TaoWipeOrderPayload(state: "pending", orderedAt: 1, by: "account")
        let devices = TaoDevicesPayload(devices: [
            TaoDeviceEntry(deviceID: "mac", deviceKey: try mac.deviceKeyCertificate(deviceID: "mac")),
            erased,
        ], wiped: nil, keyChain: [])
        let outcome = try TaoKeyRotation.rotate(mac, devices: devices, ownDeviceID: "mac")
        let body = try #require(try JSONSerialization.jsonObject(with: outcome.body) as? [String: Any])
        #expect(body["leave_out"] as? [String] == [])
        #expect((body["packages"] as? [Any])?.isEmpty == true)
    }

    /// `404 key_package_not_found` (or a package that does not check) no longer erases the
    /// device: it stops, keeps its account and data, and asks.
    @MainActor @Test func aDeviceLeftOutAsksInsteadOfErasingItself() async throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [.init("Peer", "peerAccount000000000000000000000000000000009")],
                                  messages: [.init(contactID: "peerAccount000000000000000000000000000000009", text: "kept")])
        let before = try #require(model.account)
        await #expect(throws: TaoClientError.self) {
            try await model.takeReissuedKeys { _, _ in throw TaoClientError.keysLeftOut }
        }
        #expect(model.keysLeftOutNotice != nil, "the left-out question is up")
        #expect(model.keysLeftOutNotice?.showsNotMe == false)
        #expect(model.account?.signingPublicKey == before.signingPublicKey, "the old keys stay")
        #expect(model.wipeMarker == nil, "nothing was erased")
        #expect(model.messages(for: "peerAccount000000000000000000000000000000009").count == 1, "the history stays")
        // "It wasn't me" explains; it changes nothing else.
        model.showKeysLeftOutNotMe()
        #expect(model.keysLeftOutNotice?.showsNotMe == true)
        #expect(model.account != nil)
        // "It was me": the erase (a hermetic launch never erases, so only the question goes).
        model.eraseAfterKeysLeftOut()
        #expect(model.keysLeftOutNotice == nil)
    }

    @Test func theLeftOutFlagIsKeptWithTheAccount() throws {
        let suite = "taos.tests.keys-left-out.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(TaoKeysLeftOut.readFlag(for: "acc-1", defaults) == nil)
        TaoKeysLeftOut.writeFlag(TaoKeysLeftOut.Flag(accountID: "acc-1", at: 1_796_000_000_000), defaults)
        #expect(TaoKeysLeftOut.readFlag(for: "acc-1", defaults)?.at == 1_796_000_000_000)
        #expect(TaoKeysLeftOut.readFlag(for: "acc-2", defaults) == nil, "another account's flag is stale")
        TaoKeysLeftOut.clearFlag(defaults)
        #expect(TaoKeysLeftOut.readFlag(for: "acc-1", defaults) == nil)
    }

    /// A contact's rotation along its chain is taken, but the verified mark goes and the chat
    /// says the keys were reissued.
    @MainActor @Test func aContactsChainedRotationDropsVerifiedAndLeavesANote() throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let first = TaoAccount.generate()
        #expect(model.debugDiscoverContact(displayName: "Alice", accountID: first.accountID,
                                           signingPublicKey: first.signingPublicKey, encryptionPublicKey: first.encryptionPublicKey,
                                           keyBundle: try first.keyBundle(issuedAt: 1_790_000_000_000)))
        model.setKeysVerified(true, for: first.accountID)
        #expect(model.contacts.first { $0.accountID == first.accountID }?.keysVerifiedAt != nil)
        #expect(model.keysReissuedNote(for: first.accountID) == nil)

        let outcome = try TaoKeyRotation.rotate(first, devices: TaoDevicesPayload(devices: [], wiped: nil, keyChain: []), ownDeviceID: "d")
        let body = try #require(try JSONSerialization.jsonObject(with: outcome.body) as? [String: Any])
        let record = try JSONDecoder().decode(TaoKeyRotationRecord.self, from: JSONSerialization.data(withJSONObject: body["rotation"] as Any))
        model.scope.keyChains.register(first.accountID, [record])
        #expect(model.debugDiscoverContact(displayName: "Alice", accountID: first.accountID,
                                           signingPublicKey: outcome.account.signingPublicKey,
                                           encryptionPublicKey: outcome.account.encryptionPublicKey,
                                           keyBundle: try outcome.account.keyBundle(issuedAt: record.issuedAt)))
        let rotated = try #require(model.contacts.first { $0.accountID == first.accountID })
        #expect(rotated.signingPublicKey == outcome.account.signingPublicKey, "the rotation is taken")
        #expect(rotated.pendingKeys == nil && !model.isSendingPausedByKeyChange(first.accountID))
        #expect(rotated.keysVerifiedAt == nil, "the verified mark goes")
        #expect(model.keysReissuedNote(for: first.accountID) == "Alice reissued their keys. Compare the safety code again to mark them verified.")
        model.dismissKeysReissued(for: first.accountID)
        #expect(model.keysReissuedNote(for: first.accountID) == nil)
    }

    @Test func notificationDirectoryPersistsKeyChainForRotatedContacts() throws {
        var dir = TaoNotificationDirectory()
        dir.contacts[rotation.accountID] = .init(
            name: "Alice",
            signingPublicKey: rotation.signingPublicKey,
            keyChain: rotation.keyChain
        )
        let data = try JSONEncoder().encode(dir)
        let decoded = try JSONDecoder().decode(TaoNotificationDirectory.self, from: data)
        #expect(decoded.entry(for: rotation.accountID)?.keyChain == rotation.keyChain)

        // Legacy entries without `key_chain` decode cleanly with `keyChain == nil`.
        let legacyJSON = Data(#"{"contacts":{"acc1":{"name":"Bob","signing_public_key":"k"}},"we_members":{}}"#.utf8)
        let legacy = try JSONDecoder().decode(TaoNotificationDirectory.self, from: legacyJSON)
        #expect(legacy.entry(for: "acc1")?.name == "Bob")
        #expect(legacy.entry(for: "acc1")?.keyChain == nil)
    }
}
