//
//  TaoDeviceRequestKeyTests.swift
//  TaoSTests
//
//  docs/protocol.md "Device request keys (schema 44)" and "Request canon v3" on the shared vectors
//  (`TaoEnvelopeVectors`, `device_key_v2` and `request_v3`, from `Bot/tests/envelope_vectors.json`),
//  and docs/client.md "Device request keys": the signer a request gets, the one retry with the other
//  signer, the claim, a rotation's packages and own certificate, and the transfer without the key.
//

import CryptoKit
import Foundation
import Testing
@testable import TaoS

struct TaoDeviceRequestKeyVectorTests {
    private struct CertificateCase: Decodable {
        let why: String
        let deviceID: String
        let deviceKey: TaoDeviceKeyPayload
        let canonical: String?
        enum CodingKeys: String, CodingKey { case why, deviceID = "device_id", deviceKey = "device_key", canonical }
    }
    private struct Certificates: Decodable {
        let accountID: String
        let accountSigningPublicKey: String
        let accountKeyGeneration: Int
        let requestKeys: [String: String]
        let valid: [CertificateCase]
        let invalid: [CertificateCase]
        enum CodingKeys: String, CodingKey {
            case accountID = "account_id", accountSigningPublicKey = "account_signing_public_key"
            case accountKeyGeneration = "account_key_generation", requestKeys = "request_keys", valid, invalid
        }
    }
    private struct RequestCase: Decodable {
        let name: String
        let host: String
        let signer: String
        let method: String
        let path: String
        let query: String
        let body: String
        let timestamp: Int
        let nonce: String
        let deviceID: String
        let canonical: String?
        let signedCanonical: String?
        let signature: String
        enum CodingKeys: String, CodingKey {
            case name, host, signer, method, path, query, body, timestamp, nonce, canonical, signature
            case deviceID = "device_id", signedCanonical = "signed_canonical"
        }
    }
    private struct Requests: Decodable {
        let accountID: String
        let accountSigningPublicKey: String
        let deviceRequestPublicKey: String
        let valid: [RequestCase]
        let invalid: [RequestCase]
        enum CodingKeys: String, CodingKey {
            case accountID = "account_id", accountSigningPublicKey = "account_signing_public_key"
            case deviceRequestPublicKey = "device_request_public_key", valid, invalid
        }
    }
    private struct Vectors: Decodable {
        let deviceKeyV2: Certificates
        let requestV3: Requests
        enum CodingKeys: String, CodingKey { case deviceKeyV2 = "device_key_v2", requestV3 = "request_v3" }
    }

    private let vectors: Vectors = {
        try! JSONDecoder().decode(Vectors.self, from: Data(TaoEnvelopeVectors.json.utf8))
    }()

    static func seed(_ s: Int) -> Data { Data((0..<32).map { UInt8((s + $0) % 256) }) }

    @Test func theValidCertificatesReproduceTheirCanonAndVerify() throws {
        let section = vectors.deviceKeyV2
        #expect(section.valid.count == 2)
        for item in section.valid {
            let key = item.deviceKey
            #expect(key.isV2, "\(item.why)")
            #expect(key.publicKey == key.packagePublicKey, "\(item.why): the package key reads as public_key too")
            let canon = TaoKeyRotation.canonicalDeviceKeyV2(
                accountID: section.accountID, deviceID: item.deviceID, requestPublicKey: try #require(key.requestPublicKey),
                packagePublicKey: try #require(key.packagePublicKey), keyGeneration: try #require(key.keyGeneration),
                issuedAt: try #require(key.issuedAt)
            )
            #expect(canon == item.canonical, "\(item.why)")
            #expect(key.requestPublicKey == section.requestKeys[item.deviceID])
            #expect(TaoKeyRotation.deviceKeyV2Verifies(
                accountID: section.accountID, deviceID: item.deviceID, key: key,
                signingKey: section.accountSigningPublicKey, keyGeneration: section.accountKeyGeneration
            ), "\(item.why)")
        }
    }

    @Test func theInvalidCertificatesAreRefused() throws {
        let section = vectors.deviceKeyV2
        #expect(section.invalid.count == 10)
        for item in section.invalid {
            #expect(!TaoKeyRotation.deviceKeyV2Verifies(
                accountID: section.accountID, deviceID: item.deviceID, key: item.deviceKey,
                signingKey: section.accountSigningPublicKey, keyGeneration: section.accountKeyGeneration
            ), "\(item.why)")
        }
    }

    /// The certificate Swift makes for the vectors' keys has the vectors' canon and verifies (CryptoKit's
    /// Ed25519 signatures are randomized, so the signatures themselves differ).
    @Test func aliceMacCertifiesTheVectorKeysTheSameWay() throws {
        let section = vectors.deviceKeyV2
        let item = try #require(section.valid.first { $0.deviceID == "alice-mac" })
        let account = TaoAccount(
            signingKey: try Curve25519.Signing.PrivateKey(rawRepresentation: Self.seed(1)),
            encryptionKey: Curve25519.KeyAgreement.PrivateKey(),
            deviceKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.seed(50)),
            requestKey: try Curve25519.Signing.PrivateKey(rawRepresentation: Self.seed(70))
        )
        #expect(account.accountID == section.accountID)
        let made = try account.deviceKeyCertificateV2(deviceID: "alice-mac", issuedAt: try #require(item.deviceKey.issuedAt))
        #expect(made.requestPublicKey == item.deviceKey.requestPublicKey)
        #expect(made.packagePublicKey == item.deviceKey.packagePublicKey)
        #expect(TaoKeyRotation.deviceKeyV2Verifies(
            accountID: section.accountID, deviceID: "alice-mac", key: made,
            signingKey: section.accountSigningPublicKey, keyGeneration: 0
        ))
        // On the wire: version 2's own fields, no `public_key`.
        let wire = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(made)) as? [String: Any])
        #expect(wire["public_key"] == nil)
        #expect(wire["version"] as? Int == 2)
        #expect(Set(wire.keys) == ["version", "request_public_key", "package_public_key", "key_generation", "issued_at",
                                   "signature", "request_signature"])
        // A v1 certificate keeps its two fields.
        let v1 = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            try account.deviceKeyCertificate(deviceID: "alice-mac"))) as? [String: Any])
        #expect(Set(v1.keys) == ["public_key", "signature"])
    }

    private func verifies(_ canonical: String, signature: String, key: String) throws -> Bool {
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64URL: key))
        return publicKey.isValidSignature(try Data(base64URL: signature), for: Data(canonical.utf8))
    }

    private func key(for signer: String) -> String {
        signer == "device" ? vectors.requestV3.deviceRequestPublicKey : vectors.requestV3.accountSigningPublicKey
    }

    @Test func theValidRequestsReproduceTheirCanonAndVerify() throws {
        let section = vectors.requestV3
        #expect(section.valid.count == 5)
        for item in section.valid {
            let canonical = canonicalRequestV3(
                host: item.host, signer: item.signer, method: item.method, path: item.path, query: item.query,
                timestamp: item.timestamp, nonce: item.nonce, body: Data(item.body.utf8),
                accountID: section.accountID, deviceID: item.deviceID
            )
            #expect(canonical == item.canonical, "\(item.name)")
            #expect(try verifies(canonical, signature: item.signature, key: key(for: item.signer)), "\(item.name)")
        }
    }

    @Test func theInvalidRequestsDoNotVerify() throws {
        let section = vectors.requestV3
        #expect(section.invalid.count == 5)
        for item in section.invalid {
            // As the broker checks it: v3 over the host and signer that arrived, under the signer's key.
            let canonical = canonicalRequestV3(
                host: item.host, signer: item.signer, method: item.method, path: item.path, query: item.query,
                timestamp: item.timestamp, nonce: item.nonce, body: Data(item.body.utf8),
                accountID: section.accountID, deviceID: item.deviceID
            )
            #expect(try !verifies(canonical, signature: item.signature, key: key(for: item.signer)), "\(item.name)")
        }
    }

    /// alice-phone signs the vector requests the same way: v3, the signer the clock's binding says.
    @Test func alicePhoneSignsV3AsTheBindingSays() throws {
        let section = vectors.requestV3
        let account = TaoAccount(
            signingKey: try Curve25519.Signing.PrivateKey(rawRepresentation: Self.seed(1)),
            encryptionKey: Curve25519.KeyAgreement.PrivateKey(),
            deviceKey: Curve25519.KeyAgreement.PrivateKey(),
            requestKey: try Curve25519.Signing.PrivateKey(rawRepresentation: Self.seed(80))
        )
        #expect(account.requestPublicKey == section.deviceRequestPublicKey)
        let clock = TaoRequestClock(defaults: nil)
        clock.noteServerInfo(TaoRequestV2Tests.info(capabilities: [TaoRequestClock.requestV2Capability, TaoRequestClock.requestV3Capability]),
                             serverURL: "https://chat.example.org")
        let url = try #require(URL(string: "https://chat.example.org/v1/history/alice-phone?limit=200"))
        func check(_ headers: [String: String], signer: String) throws {
            #expect(headers["x-tao-signature-version"] == "v3")
            #expect(headers["x-tao-signer"] == signer)
            #expect(headers["x-tao-host"] == "https://chat.example.org")
            let canonical = canonicalRequestV3(
                host: "https://chat.example.org", signer: signer, method: "GET", path: "/v1/history/alice-phone",
                query: "limit=200", timestamp: Int(try #require(headers["x-tao-timestamp"]))!,
                nonce: try #require(headers["x-tao-nonce"]), body: Data(), accountID: account.accountID, deviceID: "alice-phone"
            )
            #expect(try verifies(canonical, signature: #require(headers["x-tao-signature"]), key: key(for: signer)))
        }
        // Not bound yet: the account's key.
        try check(account.signedHeaders(method: "GET", path: "/v1/history/alice-phone", body: Data(), deviceID: "alice-phone",
                                        url: url, clock: clock), signer: "account")
        clock.setBound(true, serverURL: "https://chat.example.org", accountID: account.accountID, deviceID: "alice-phone")
        #expect(clock.isBound(serverURL: "https://Chat.Example.org:443/", accountID: account.accountID, deviceID: "alice-phone"))
        // Bound: the request key; another device id of the same account is not bound.
        try check(account.signedHeaders(method: "GET", path: "/v1/history/alice-phone", body: Data(), deviceID: "alice-phone",
                                        url: url, clock: clock), signer: "device")
        #expect(!clock.isBound(serverURL: "https://chat.example.org", accountID: account.accountID, deviceID: "alice-mac"))
        // POST /v1/devices is the account's, always.
        let devices = try #require(URL(string: "https://chat.example.org/v1/devices"))
        let registration = try account.signedHeaders(method: "POST", path: "/v1/devices", body: Data("{}".utf8),
                                                     deviceID: "alice-phone", url: devices, clock: clock)
        #expect(registration["x-tao-signer"] == "account")
        // An identity without a request key signs with the account even when bound.
        let keyless = TaoAccount(signingKey: try Curve25519.Signing.PrivateKey(rawRepresentation: Self.seed(1)),
                                 encryptionKey: Curve25519.KeyAgreement.PrivateKey())
        let headers = try keyless.signedHeaders(method: "GET", path: "/v1/roster", body: Data(), deviceID: "alice-phone",
                                                url: try #require(URL(string: "https://chat.example.org/v1/roster")), clock: clock)
        #expect(headers["x-tao-signer"] == "account")
        // A broker that does not list request-v3 gets v2, as before.
        let other = try account.signedHeaders(method: "GET", path: "/v1/roster", body: Data(), deviceID: "alice-phone",
                                              url: try #require(URL(string: "https://elsewhere.example/v1/roster")), clock: clock)
        #expect(other["x-tao-signature-version"] == nil)
        #expect(other["x-tao-signer"] == nil)
    }

    @Test func theOriginIsNormalizedAsThePublicAddress() throws {
        func origin(_ text: String) throws -> String? { TaoRequestClock.origin(of: try #require(URL(string: text))) }
        #expect(try origin("https://Chat.Example.ORG/v1/roster?x=1") == "https://chat.example.org")
        #expect(try origin("https://chat.example.org:443/v1") == "https://chat.example.org")
        #expect(try origin("https://chat.example.org:8443/v1") == "https://chat.example.org:8443")
        #expect(try origin("http://localhost:80/v1") == "http://localhost")
        #expect(try origin("http://127.0.0.1:1033/v1") == "http://127.0.0.1:1033")
    }

    @Test func theRequestKeyStaysOutOfTransfersButInTheKeychainExport() throws {
        let account = TaoAccount.generate().withDeviceKey()
        let requestKey = try #require(account.requestKey)
        #expect(account.deviceKey != nil)
        #expect(account.transferExport().requestPrivateKey == nil)
        #expect(account.transferExport().devicePrivateKey == nil)
        let export = account.rawExport()
        #expect(export.requestPrivateKey == requestKey.rawRepresentation.base64URLString())
        let restored = try TaoAccount.importRaw(JSONDecoder().decode(RawKeyExport.self, from: JSONEncoder().encode(export)))
        #expect(restored.requestKey?.rawRepresentation == requestKey.rawRepresentation)
        // withDeviceKey keeps what is there.
        #expect(restored.withDeviceKey().requestKey?.rawRepresentation == requestKey.rawRepresentation)
        // The transfer QR carries neither device key.
        let link = try account.transferQRPayload(deviceID: "d", label: "L", serverURL: "https://chat.example.org")
        let imported = try TaoAccount.importTransferPayload(String(try #require(link.components(separatedBy: "payload=").last)))
        #expect(imported.account.requestKey == nil)
        #expect(imported.account.deviceKey == nil)
    }
}

// MARK: - Rotation

struct TaoDeviceRequestKeyRotationTests {
    private func certified(_ account: TaoAccount, _ deviceID: String, generation: Int? = nil) throws -> TaoDeviceKeyPayload {
        let device = TaoAccount(
            signingKey: try Curve25519.Signing.PrivateKey(rawRepresentation: account.signingPrivateKeyData),
            encryptionKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: account.encryptionPrivateKeyData),
            accountID: account.accountID, keyGeneration: generation ?? account.keyGeneration
        ).withDeviceKey()
        return try device.deviceKeyCertificateV2(deviceID: deviceID)
    }

    /// Packages go to a v2 device certified under the current key at the current generation and to a
    /// v1 device; a stale or forged v2 certificate is left out; the body carries this device's own
    /// certificate under the new keys.
    @Test func aRotationSealsToCurrentCertificatesAndRecertifiesItself() throws {
        let mac = TaoAccount.generate().withDeviceKey()
        let mallory = TaoAccount.generate()
        let v1Device = mac.withDeviceKey()
        let devices = TaoDevicesPayload(devices: [
            TaoDeviceEntry(deviceID: "mac", thisDevice: true, deviceKey: try mac.deviceKeyCertificateV2(deviceID: "mac")),
            TaoDeviceEntry(deviceID: "phone", deviceKey: try certified(mac, "phone")),
            TaoDeviceEntry(deviceID: "ipad-v1", deviceKey: try v1Device.deviceKeyCertificate(deviceID: "ipad-v1")),
            TaoDeviceEntry(deviceID: "stale", deviceKey: try certified(mac, "stale", generation: 3)),
            TaoDeviceEntry(deviceID: "forged", deviceKey: try certified(
                TaoAccount(signingKey: try Curve25519.Signing.PrivateKey(rawRepresentation: mallory.signingPrivateKeyData),
                           encryptionKey: Curve25519.KeyAgreement.PrivateKey(), accountID: mac.accountID, keyGeneration: 1),
                "forged", generation: 0)),
            TaoDeviceEntry(deviceID: "copied", deviceKey: try certified(mac, "phone")),
        ], wiped: nil, keyChain: [])
        let outcome = try TaoKeyRotation.rotate(mac, devices: devices, ownDeviceID: "mac")
        let body = try #require(try JSONSerialization.jsonObject(with: outcome.body) as? [String: Any])
        let packaged = Set((body["packages"] as? [[String: String]] ?? []).compactMap { $0["device_id"] })
        #expect(packaged == ["phone", "ipad-v1"])
        #expect(Set(body["leave_out"] as? [String] ?? []) == ["stale", "forged", "copied"])
        let own = try JSONDecoder().decode(TaoDeviceKeyPayload.self, from: JSONSerialization.data(withJSONObject: try #require(body["device_key"])))
        #expect(TaoKeyRotation.deviceKeyV2Verifies(
            accountID: mac.accountID, deviceID: "mac", key: own,
            signingKey: outcome.account.signingPublicKey, keyGeneration: 1
        ), "the own certificate is under the new keys")
        #expect(own.requestPublicKey == mac.requestPublicKey, "the request key does not change in a rotation")
        #expect(outcome.account.requestKey?.rawRepresentation == mac.requestKey?.rawRepresentation)
    }

    private func twin(_ account: TaoAccount) throws -> TaoAccount {
        TaoAccount(
            signingKey: try Curve25519.Signing.PrivateKey(rawRepresentation: account.signingPrivateKeyData),
            encryptionKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: account.encryptionPrivateKeyData)
        ).withDeviceKey()
    }

    private func listed(
        _ entries: [(id: String, account: TaoAccount, waiting: Bool)], chain: [TaoKeyRotationRecord], own: String = "mac"
    ) throws -> TaoDevicesPayload {
        TaoDevicesPayload(devices: try entries.map { entry in
            TaoDeviceEntry(
                deviceID: entry.id, label: "Label \(entry.id)", thisDevice: entry.id == own,
                deviceKey: try entry.account.deviceKeyCertificateV2(deviceID: entry.id),
                keyPackageWaiting: entry.waiting ? true : nil)
        }, wiped: nil, keyChain: chain)
    }

    private struct RotateBody: Decodable {
        struct Package: Decodable { var device_id: String; var package: String }
        var rotation: TaoKeyRotationRecord
        var packages: [Package]
        var leave_out: [String]
        func package(_ id: String) -> String? { packages.first { $0.device_id == id }?.package }
    }

    /// docs/protocol.md "Late devices": two erasures in a row reissue the keys twice while the phone is
    /// offline; it takes the last package, two generations on, and keeps the account.
    @Test func aDeviceOfflineThroughTwoReissuesKeepsTheAccount() throws {
        let mac = TaoAccount.generate().withDeviceKey()
        let phone = try twin(mac), tablet = try twin(mac)
        let one = try TaoKeyRotation.rotate(
            mac, devices: try listed([("mac", mac, false), ("phone", phone, false), ("tablet", tablet, false)], chain: []), ownDeviceID: "mac")
        let first = try JSONDecoder().decode(RotateBody.self, from: one.body)
        #expect(one.leftOut.isEmpty)
        // What the device keeps between the two is its stored export; a transfer never carries the list.
        let mac1 = try TaoAccount.importRaw(JSONDecoder().decode(RawKeyExport.self, from: JSONEncoder().encode(one.account.rawExport())))
        #expect(mac1.packagedDevices.map(\.deviceID) == ["phone", "tablet"])
        #expect(mac1.transferExport().packagedDevices == nil)
        // The tablet took the first package and knows about the phone from inside it.
        let tablet1 = try TaoKeyRotation.install(
            tablet, response: TaoKeyPackagePayload(keyGeneration: 1, package: try #require(first.package("tablet")), keyChain: [first.rotation]),
            deviceID: "tablet")
        for (reissuer, own) in [(mac1, "mac"), (tablet1, "tablet")] {
            let list = try listed([("mac", mac1, false), ("phone", phone, true), ("tablet", tablet1, false)], chain: [first.rotation], own: own)
            #expect(TaoServerClient.keyRecipients(list, account: reissuer).leftBehind.isEmpty)
            let two = try TaoKeyRotation.rotate(reissuer, devices: list, ownDeviceID: own)
            let second = try JSONDecoder().decode(RotateBody.self, from: two.body)
            #expect(second.leave_out.isEmpty)
            let phone2 = try TaoKeyRotation.install(
                phone, response: TaoKeyPackagePayload(
                    keyGeneration: 2, package: try #require(second.package("phone")), keyChain: [first.rotation, second.rotation]),
                deviceID: "phone")
            #expect(phone2.keyGeneration == 2 && phone2.signingPublicKey == two.account.signingPublicKey)
            #expect(phone2.previousEncryptionKeys.map(\.rawRepresentation) == [mac.encryptionPrivateKeyData, mac1.encryptionPrivateKeyData])
        }
    }

    /// A retired key alone certifies nothing: only the id and package key the last rotation gave a
    /// package, and only while the broker holds it. The rest are named before the keys change.
    @Test func aRetiredKeyEarnsNoPackageForALateDevice() throws {
        let mac = TaoAccount.generate().withDeviceKey()
        let phone = try twin(mac), thief = try twin(mac)
        let one = try TaoKeyRotation.rotate(mac, devices: try listed([("mac", mac, false), ("phone", phone, false)], chain: []), ownDeviceID: "mac")
        let chain = [try JSONDecoder().decode(RotateBody.self, from: one.body).rotation]
        for (id, account, waiting, why) in [
            ("phone", thief, true, "another package key"), ("burner", thief, true, "another device id"),
            ("phone", phone, false, "an old broker, or no package left"),
        ] {
            let list = try listed([("mac", one.account, false), (id, account, waiting)], chain: chain)
            let two = try TaoKeyRotation.rotate(one.account, devices: list, ownDeviceID: "mac")
            #expect(two.leftOut == [id], "\(why)")
            #expect(try JSONDecoder().decode(RotateBody.self, from: two.body).packages.isEmpty, "\(why)")
            let recipients = TaoServerClient.keyRecipients(list, account: one.account)
            #expect(recipients.leftBehind == ["Label \(id)"] && recipients.reached.count == 1, "\(why)")
            #expect(TaoServerClient.keyRecipients(list, account: one.account, erasing: list.devices[1]).leftBehind.isEmpty)
        }
    }

    /// The phone's package installs with the request key kept, and it recertifies under the new generation.
    @Test func anInstalledPackageKeepsTheRequestKey() throws {
        let mac = TaoAccount.generate().withDeviceKey()
        let phone = TaoAccount(
            signingKey: try Curve25519.Signing.PrivateKey(rawRepresentation: mac.signingPrivateKeyData),
            encryptionKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: mac.encryptionPrivateKeyData)
        ).withDeviceKey()
        let devices = TaoDevicesPayload(devices: [
            TaoDeviceEntry(deviceID: "phone", deviceKey: try phone.deviceKeyCertificateV2(deviceID: "phone")),
        ], wiped: nil, keyChain: [])
        let outcome = try TaoKeyRotation.rotate(mac, devices: devices, ownDeviceID: "mac")
        let body = try #require(try JSONSerialization.jsonObject(with: outcome.body) as? [String: Any])
        let rotation = try JSONDecoder().decode(TaoKeyRotationRecord.self, from: JSONSerialization.data(withJSONObject: try #require(body["rotation"])))
        let package = try #require((body["packages"] as? [[String: String]])?.first?["package"])
        let installed = try TaoKeyRotation.install(
            phone, response: TaoKeyPackagePayload(keyGeneration: 1, package: package, keyChain: [rotation]), deviceID: "phone"
        )
        #expect(installed.requestKey?.rawRepresentation == phone.requestKey?.rawRepresentation)
        let recertified = try installed.deviceKeyCertificateV2(deviceID: "phone")
        #expect(TaoKeyRotation.deviceKeyV2Verifies(
            accountID: mac.accountID, deviceID: "phone", key: recertified,
            signingKey: installed.signingPublicKey, keyGeneration: 1
        ))
    }
}

// MARK: - Transport

/// A broker on an `.invalid` host whose answers a test scripts by the request's signer.
private final class SignerBrokerProtocol: URLProtocol, @unchecked Sendable {
    static let host = "signer-broker.invalid"
    struct Seen: Sendable { var method: String; var path: String; var signer: String?; var version: String? }
    nonisolated(unsafe) static var seen: [Seen] = []
    /// What to answer `(method, path, signer)`: status and body.
    nonisolated(unsafe) static var answer: @Sendable (String, String, String?) -> (Int, String) = { _, _, _ in (200, "{}") }
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let method = request.httpMethod ?? "GET", path = request.url?.path ?? ""
        let signer = request.value(forHTTPHeaderField: "x-tao-signer")
        Self.lock.lock()
        Self.seen.append(Seen(method: method, path: path, signer: signer, version: request.value(forHTTPHeaderField: "x-tao-signature-version")))
        let (status, body) = Self.answer(method, path, signer)
        Self.lock.unlock()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
        )!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct TaoDeviceRequestKeyTransportTests {
    private static let server = "https://\(SignerBrokerProtocol.host)"

    private func withBroker(_ answer: @escaping @Sendable (String, String, String?) -> (Int, String), _ body: () async throws -> Void) async rethrows {
        URLProtocol.registerClass(SignerBrokerProtocol.self)
        TaoAPISession.register(SignerBrokerProtocol.self)
        SignerBrokerProtocol.seen = []
        SignerBrokerProtocol.answer = answer
        defer {
            URLProtocol.unregisterClass(SignerBrokerProtocol.self)
            TaoAPISession.unregister(SignerBrokerProtocol.self)
        }
        try await body()
    }

    private func client() -> TaoServerClient {
        let scope = TaoAppScope.hermetic()
        let clock = scope.clock
        clock.noteServerInfo(TaoRequestV2Tests.info(capabilities: [
            TaoRequestClock.requestV2Capability, TaoRequestClock.requestV3Capability, TaoRequestClock.deviceKeysV2Capability,
        ]), serverURL: Self.server)
        return TaoServerClient(serverURL: Self.server, scope: scope)
    }

    @Test func deviceKeyRequiredSignsOnceMoreWithTheRequestKeyAndRemembers() async throws {
        let account = TaoAccount.generate().withDeviceKey()
        let client = client()
        try await withBroker({ _, _, signer in
            signer == "device" ? (200, #"{"contacts":[],"removed":[]}"#) : (401, #"{"error":"device_key_required"}"#)
        }) {
            let _: RosterResponsePayload = try await client.signedRequest(method: "GET", path: "/v1/roster", body: Data(), account: account, deviceID: "mac")
            #expect(SignerBrokerProtocol.seen.map(\.signer) == ["account", "device"])
            #expect(SignerBrokerProtocol.seen.allSatisfy { $0.version == "v3" })
            #expect(client.clock.isBound(serverURL: Self.server, accountID: account.accountID, deviceID: "mac"))
            // From now on the request key signs first.
            SignerBrokerProtocol.seen = []
            let _: RosterResponsePayload = try await client.signedRequest(method: "GET", path: "/v1/roster", body: Data(), account: account, deviceID: "mac")
            #expect(SignerBrokerProtocol.seen.map(\.signer) == ["device"])
        }
    }

    @Test func deviceKeyUnknownForgetsTheBindingAndSignsWithTheAccount() async throws {
        let account = TaoAccount.generate().withDeviceKey()
        let client = client()
        client.clock.setBound(true, serverURL: Self.server, accountID: account.accountID, deviceID: "mac")
        try await withBroker({ _, _, signer in
            signer == "account" ? (200, #"{"contacts":[],"removed":[]}"#) : (401, #"{"error":"device_key_unknown"}"#)
        }) {
            let _: RosterResponsePayload = try await client.signedRequest(method: "GET", path: "/v1/roster", body: Data(), account: account, deviceID: "mac")
            #expect(SignerBrokerProtocol.seen.map(\.signer) == ["device", "account"])
            #expect(!client.clock.isBound(serverURL: Self.server, accountID: account.accountID, deviceID: "mac"))
        }
    }

    @Test func aSecondRefusalIsAnErrorNotALoop() async throws {
        let account = TaoAccount.generate().withDeviceKey()
        let client = client()
        await withBroker({ _, _, _ in (401, #"{"error":"device_key_required"}"#) }) {
            await #expect(throws: TaoClientError.self) {
                let _: RosterResponsePayload = try await client.signedRequest(method: "GET", path: "/v1/roster", body: Data(), account: account, deviceID: "mac")
            }
            #expect(SignerBrokerProtocol.seen.count == 2)
        }
    }

    @Test func theClaimIsSignedByTheAccountAndBinds() async throws {
        let account = TaoAccount.generate().withDeviceKey()
        let client = client()
        try await withBroker({ method, path, signer in
            method == "PUT" && path == "/v1/devices/mac/key" && signer == "account" ? (200, "{}") : (500, "{}")
        }) {
            try await client.registerDeviceKey(account: account, deviceID: "mac", deviceKeysV2: true)
            #expect(SignerBrokerProtocol.seen.map(\.signer) == ["account"])
            #expect(client.clock.isBound(serverURL: Self.server, accountID: account.accountID, deviceID: "mac"))
        }
    }

    @Test func aBoundDeviceRecertifiesWithItsRequestKey() async throws {
        let account = TaoAccount.generate().withDeviceKey()
        let client = client()
        client.clock.setBound(true, serverURL: Self.server, accountID: account.accountID, deviceID: "mac")
        try await withBroker({ _, _, signer in signer == "device" ? (200, "{}") : (500, "{}") }) {
            try await client.registerDeviceKey(account: account, deviceID: "mac", deviceKeysV2: true)
            #expect(SignerBrokerProtocol.seen.map(\.signer) == ["device"])
        }
    }

    /// The id is bound to another request key: the account's claim is `device_key_required` and this
    /// device's own key is refused — another installation bound it first.
    @Test func anIdBoundElsewhereIsDeviceKeyBound() async throws {
        let account = TaoAccount.generate().withDeviceKey()
        let client = client()
        await withBroker({ _, _, signer in
            signer == "device" ? (401, #"{"error":"invalid signature"}"#) : (401, #"{"error":"device_key_required"}"#)
        }) {
            do {
                try await client.registerDeviceKey(account: account, deviceID: "mac", deviceKeysV2: true)
                Issue.record("the claim of a bound id succeeded")
            } catch TaoClientError.deviceKeyBound {
            } catch {
                Issue.record("expected deviceKeyBound, got \(error)")
            }
            #expect(SignerBrokerProtocol.seen.map(\.signer) == ["account", "device"])
            #expect(!client.clock.isBound(serverURL: Self.server, accountID: account.accountID, deviceID: "mac"))
        }
    }

    @Test func aNewDeviceRegistersWithItsCertificateAndIsBound() async throws {
        let account = TaoAccount.generate().withDeviceKey()
        let client = client()
        try await withBroker({ method, _, signer in
            method == "POST" && signer == "account" ? (200, #"{"account_id":"a","device_id":"new"}"#) : (500, "{}")
        }) {
            try await client.registerDevice(account: account, deviceID: "new", label: "Mac", deviceKeysV2: true)
            #expect(client.clock.isBound(serverURL: Self.server, accountID: account.accountID, deviceID: "new"))
        }
        await withBroker({ _, _, _ in (409, #"{"error":"device_key_bound"}"#) }) {
            await #expect(throws: TaoClientError.self) {
                try await client.registerDevice(account: account, deviceID: "taken", label: "Mac", deviceKeysV2: true)
            }
        }
    }

    /// `401 key_rotated` for a generation this device already holds (its certificate is stale) only
    /// recertifies; a newer generation fetches the package and then recertifies.
    @MainActor @Test func aStaleCertificateOnlyRecertifies() async throws {
        let model = TaoClientModel()
        // An account that reissued its keys once: generation 1.
        let first = TaoAccount.generate()
        let reissued = TaoAccount(
            signingKey: Curve25519.Signing.PrivateKey(), encryptionKey: Curve25519.KeyAgreement.PrivateKey(),
            accountID: first.accountID, keyGeneration: 1
        ).withDeviceKey()
        _ = model.debugInstallOwnAccount(reissued)
        let before = try #require(model.account)
        #expect(before.requestKey != nil && before.keyGeneration == 1)
        var fetched = 0, recertified = 0
        let recertify = TaoRecertification { _, _ in recertified += 1 }
        try await model.takeReissuedKeys(generation: 1, recertify: recertify) { account, _ in fetched += 1; return account }
        #expect((fetched, recertified) == (0, 1), "a stale certificate: recertified only")
        try await model.takeReissuedKeys(generation: 2, recertify: recertify) { account, _ in fetched += 1; return account }
        #expect((fetched, recertified) == (1, 2), "new keys: the package, then the certificate")
        // An unknown generation (0) takes the package as before.
        try await model.takeReissuedKeys(generation: 0, recertify: recertify) { account, _ in fetched += 1; return account }
        #expect(fetched == 2)
    }

    /// docs/client.md "Device request keys" with "Signed orders": a stale certificate needs no chain
    /// to be recertified (the device keeps its keys); a newer generation without a chain is not taken.
    @MainActor @Test func aStaleCertificateNeedsNoChainUnderSignedOrders() throws {
        let model = TaoClientModel()
        let first = TaoAccount.generate()
        let reissued = TaoAccount(
            signingKey: Curve25519.Signing.PrivateKey(), encryptionKey: Curve25519.KeyAgreement.PrivateKey(),
            accountID: first.accountID, keyGeneration: 1
        ).withDeviceKey()
        _ = model.debugInstallOwnAccount(reissued)
        model.serverCapabilities = [TaoSignedOrders.capability, TaoRequestClock.deviceKeysV2Capability]
        #expect(model.certificateOnlyStale(TaoKeyRotatedRefusal(generation: 1)))
        #expect(!model.certificateOnlyStale(TaoKeyRotatedRefusal(generation: 2)))
        #expect(!model.certificateOnlyStale(TaoKeyRotatedRefusal(generation: 0)))
        #expect(!model.keyRotationProven(TaoKeyRotatedRefusal(generation: 2)), "no chain, no new keys")
        // A device without a request key has no certificate to renew.
        let plain = TaoClientModel()
        _ = plain.debugInstallOwnAccount(TaoAccount(
            signingKey: Curve25519.Signing.PrivateKey(), encryptionKey: Curve25519.KeyAgreement.PrivateKey(),
            accountID: first.accountID, keyGeneration: 1
        ))
        if plain.account?.requestKey == nil {
            #expect(!plain.certificateOnlyStale(TaoKeyRotatedRefusal(generation: 1)))
        }
    }
}
