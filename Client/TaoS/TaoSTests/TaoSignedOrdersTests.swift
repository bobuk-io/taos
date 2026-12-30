//
//  TaoSignedOrdersTests.swift
//  TaoSTests
//
//  docs/protocol.md "Signed orders" on the shared vectors (`TaoEnvelopeVectors`, `signed_orders`, from
//  `Bot/tests/envelope_vectors.json`): the canons, the wipe orders and deletion statements a device must
//  follow and the ones it must not, `chain_extends`, a `key_rotated` chain that proves a rotation; the
//  orders this account signs; and the broker's refusals read with their order, statement and chain.
//

import Foundation
import Testing
@testable import TaoS

struct TaoSignedOrdersTests {
    private struct HolderCase: Decodable {
        let accountID: String
        let deviceID: String
        let signingPublicKey: String
        let keyGeneration: Int
        let heldChain: [TaoKeyRotationRecord]
        let pinnedAdmin: String?
        let adminHeldChain: [TaoKeyRotationRecord]
        enum CodingKeys: String, CodingKey {
            case accountID = "account_id", deviceID = "device_id", signingPublicKey = "signing_public_key"
            case keyGeneration = "key_generation", heldChain = "held_chain", pinnedAdmin = "pinned_admin"
            case adminHeldChain = "admin_held_chain"
        }
        var holder: TaoSignedOrders.Holder {
            TaoSignedOrders.Holder(accountID: accountID, deviceID: deviceID, signingPublicKey: signingPublicKey,
                                   keyGeneration: keyGeneration, heldChain: heldChain, pinnedAdmin: pinnedAdmin,
                                   adminHeldChain: adminHeldChain)
        }
    }
    private struct WipeCase: Decodable {
        let name: String
        let order: TaoWipeOrder
        let signer: TaoOrderSigner
        let holder: HolderCase
        let valid: Bool
    }
    private struct DeletionCase: Decodable {
        let name: String
        let statement: TaoDeletionStatement
        let signer: TaoOrderSigner
        let holder: HolderCase
        let valid: Bool
    }
    private struct ExtendsCase: Decodable {
        let name: String
        let held: [TaoKeyRotationRecord]
        let offered: [TaoKeyRotationRecord]
        let extends: Bool
    }
    private struct RotatedCase: Decodable {
        let name: String
        let holder: HolderCase
        let keyChain: [TaoKeyRotationRecord]
        let proven: Bool
        enum CodingKeys: String, CodingKey { case name, holder, keyChain = "key_chain", proven }
    }
    private struct Section: Decodable {
        let canonicalWipe: String
        let canonicalDelete: String
        let wipeOrders: [WipeCase]
        let deletionStatements: [DeletionCase]
        let chainExtends: [ExtendsCase]
        let keyRotated: [RotatedCase]
        enum CodingKeys: String, CodingKey {
            case canonicalWipe = "canonical_wipe", canonicalDelete = "canonical_delete", wipeOrders = "wipe_orders"
            case deletionStatements = "deletion_statements", chainExtends = "chain_extends", keyRotated = "key_rotated"
        }
    }
    private struct Vectors: Decodable {
        let signedOrders: Section
        enum CodingKeys: String, CodingKey { case signedOrders = "signed_orders" }
    }

    private let vectors: Section = {
        try! JSONDecoder().decode(Vectors.self, from: Data(TaoEnvelopeVectors.json.utf8)).signedOrders
    }()

    @Test func canonsMatchTheVectors() throws {
        let wipe = try #require(vectors.wipeOrders.first)
        #expect(TaoSignedOrders.canonical(wipe.order) == vectors.canonicalWipe)
        let deletion = try #require(vectors.deletionStatements.first)
        #expect(TaoSignedOrders.canonical(deletion.statement) == vectors.canonicalDelete)
    }

    @Test func wipeOrdersFollowTheVectors() {
        for item in vectors.wipeOrders {
            let problem = TaoSignedOrders.wipeOrderProblem(item.order, signer: item.signer, holder: item.holder.holder)
            #expect((problem == nil) == item.valid, "\(item.name): \(problem ?? "accepted")")
        }
    }

    @Test func deletionStatementsFollowTheVectors() {
        for item in vectors.deletionStatements {
            let problem = TaoSignedOrders.deletionStatementProblem(item.statement, signer: item.signer, holder: item.holder.holder)
            #expect((problem == nil) == item.valid, "\(item.name): \(problem ?? "accepted")")
        }
    }

    @Test func chainExtendsFollowsTheVectors() {
        for item in vectors.chainExtends {
            #expect(TaoKeyRotation.chainExtends(held: item.held, offered: item.offered) == item.extends, "\(item.name)")
        }
    }

    @Test func keyRotatedFollowsTheVectors() {
        for item in vectors.keyRotated {
            let holder = item.holder
            #expect(TaoSignedOrders.keyRotatedProven(
                accountID: holder.accountID, signingPublicKey: holder.signingPublicKey, keyGeneration: holder.keyGeneration,
                heldChain: holder.heldChain, keyChain: item.keyChain
            ) == item.proven, "\(item.name)")
        }
    }

    @Test func missingOrderOrSignerIsAProblem() throws {
        let item = try #require(vectors.wipeOrders.first)
        #expect(TaoSignedOrders.wipeOrderProblem(nil, signer: item.signer, holder: item.holder.holder) != nil)
        #expect(TaoSignedOrders.wipeOrderProblem(item.order, signer: nil, holder: item.holder.holder) != nil)
    }

    /// An order and a statement this account signs pass a sibling device's checks; another device's or
    /// a changed time does not.
    @Test func ownOrdersRoundTrip() throws {
        let account = TaoAccount.generate()
        let holder = TaoSignedOrders.Holder(accountID: account.accountID, deviceID: "phone",
                                            signingPublicKey: account.signingPublicKey, keyGeneration: 0)
        let signer = TaoOrderSigner(accountID: account.accountID, signingPublicKey: account.signingPublicKey, keyChain: [])
        let order = try TaoSignedOrders.wipeOrder(account: account, accountID: account.accountID, deviceID: "phone",
                                                  orderedBy: "account", orderedAt: 1_795_000_000_000)
        #expect(TaoSignedOrders.wipeOrderProblem(order, signer: signer, holder: holder) == nil)
        let other = try TaoSignedOrders.wipeOrder(account: account, accountID: account.accountID, deviceID: "mac",
                                                  orderedBy: "account", orderedAt: 1_795_000_000_000)
        #expect(TaoSignedOrders.wipeOrderProblem(other, signer: signer, holder: holder) != nil)
        var later = order
        later.orderedAt += 1
        #expect(TaoSignedOrders.wipeOrderProblem(later, signer: signer, holder: holder) != nil)
        let statement = try TaoSignedOrders.deletionStatement(account: account, accountID: account.accountID,
                                                              deletedBy: "account", issuedAt: 1_795_000_000_000)
        #expect(TaoSignedOrders.deletionStatementProblem(statement, signer: signer, holder: holder) == nil)
    }

    /// The order the Devices list sends: `{"order": …}` with the canon's fields.
    @Test func wipeBodyCarriesTheOrder() throws {
        let account = TaoAccount.generate()
        let order = try TaoSignedOrders.wipeOrder(account: account, accountID: account.accountID, deviceID: "mac",
                                                  orderedBy: "account", orderedAt: 1_795_000_000_000)
        let body = try TaoSignedOrders.body(order: order)
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let sent = try #require(object["order"] as? [String: Any])
        #expect(sent["device_id"] as? String == "mac")
        #expect(sent["ordered_by"] as? String == "account")
        #expect(sent["signer_account_id"] as? String == account.accountID)
        #expect(sent["ordered_at"] as? Int == 1_795_000_000_000)
        #expect((sent["signature"] as? String)?.isEmpty == false)
    }

    // MARK: The broker's refusals

    @Test func deviceWipedCarriesOrderAndSigner() throws {
        let item = try #require(vectors.wipeOrders.first)
        let body = try JSONSerialization.data(withJSONObject: [
            "error": "device_wiped", "by": "account",
            "order": try JSONSerialization.jsonObject(with: JSONEncoder().encode(item.order)),
            "signer": try JSONSerialization.jsonObject(with: JSONEncoder().encode(item.signer)),
        ])
        guard case .deviceWiped(let refusal) = TaoServerClient.securityError(status: 403, body: body) else {
            Issue.record("403 device_wiped is not deviceWiped")
            return
        }
        #expect(refusal.by == "account")
        #expect(refusal.order == item.order)
        #expect(refusal.signer == item.signer)
    }

    @Test func deviceWipedWithoutOrder() {
        let body = Data(#"{"error":"device_wiped","by":"admin"}"#.utf8)
        guard case .deviceWiped(let refusal) = TaoServerClient.securityError(status: 403, body: body) else {
            Issue.record("403 device_wiped is not deviceWiped")
            return
        }
        #expect(refusal.by == "admin")
        #expect(refusal.order == nil && refusal.signer == nil)
    }

    @Test func accountDeletedCarriesStatement() throws {
        let item = try #require(vectors.deletionStatements.first)
        let body = try JSONSerialization.data(withJSONObject: [
            "error": "account deleted",
            "statement": try JSONSerialization.jsonObject(with: JSONEncoder().encode(item.statement)),
            "signer": try JSONSerialization.jsonObject(with: JSONEncoder().encode(item.signer)),
        ])
        let proof = TaoDeletionProof.parse(body)
        #expect(proof.statement == item.statement)
        #expect(proof.signer == item.signer)
        #expect(TaoDeletionProof.parse(Data(#"{"error":"account deleted"}"#.utf8)) == TaoDeletionProof())
    }

    @Test func keyRotatedCarriesTheChain() throws {
        let item = try #require(vectors.keyRotated.first { $0.proven })
        let body = try JSONSerialization.data(withJSONObject: [
            "error": "key_rotated", "key_generation": item.keyChain.count,
            "key_chain": try JSONSerialization.jsonObject(with: JSONEncoder().encode(item.keyChain)),
        ])
        guard case .keyRotated(let refusal) = TaoServerClient.securityError(status: 401, body: body) else {
            Issue.record("401 key_rotated is not keyRotated")
            return
        }
        #expect(refusal.generation == item.keyChain.count)
        #expect(refusal.keyChain == item.keyChain)
    }

    // MARK: The unconfirmed flag

    @Test func unconfirmedFlagKeepsKindAndBy() throws {
        let defaults = try #require(UserDefaults(suiteName: "TaoSignedOrdersTests-\(UUID().uuidString)"))
        TaoKeysLeftOut.writeFlag(TaoKeysLeftOut.Flag(accountID: "a", at: 5, kind: .unconfirmedWipe(by: "account")), defaults)
        #expect(TaoKeysLeftOut.readFlag(for: "a", defaults)?.kind == .unconfirmedWipe(by: "account"))
        TaoKeysLeftOut.writeFlag(TaoKeysLeftOut.Flag(accountID: "a", at: 6, kind: .unconfirmedDeletion), defaults)
        #expect(TaoKeysLeftOut.readFlag(for: "a", defaults)?.kind == .unconfirmedDeletion)
        // docs/client.md: the order's flag is its own key; clearing it leaves a left-out flag alone.
        #expect(defaults.data(forKey: TaoKeysLeftOut.orderFlagKey) != nil)
        TaoKeysLeftOut.clearOrderFlag(defaults)
        #expect(TaoKeysLeftOut.readFlag(for: "a", defaults) == nil)
        // A flag written before signed orders is a left-out one.
        defaults.set(Data(#"{"account_id":"a","at":7}"#.utf8), forKey: TaoKeysLeftOut.flagKey)
        #expect(TaoKeysLeftOut.readFlag(for: "a", defaults)?.kind == .leftOut)
        TaoKeysLeftOut.clearFlag(defaults)
        #expect(TaoKeysLeftOut.readFlag(for: "a", defaults) == nil)
    }

    // MARK: The iOS extension's check (the push carries the signer's key, no chain)

    @Test func aPushOrderIsCheckedWithWhatTheExtensionHolds() throws {
        let own = TaoAccount.generate()
        let admin = TaoAccount.generate()
        let holder = TaoSignedOrders.Holder(accountID: own.accountID, deviceID: "phone",
                                            signingPublicKey: own.signingPublicKey, keyGeneration: own.keyGeneration,
                                            pinnedAdmin: admin.accountID)
        let byAccount = try TaoSignedOrders.wipeOrder(account: own, accountID: own.accountID, deviceID: "phone",
                                                      orderedBy: "account", orderedAt: 1)
        #expect(TaoSignedOrders.pushOrderProblem(byAccount, signingPublicKey: own.signingPublicKey, holder: holder) == nil)
        let byAdmin = try TaoSignedOrders.wipeOrder(account: admin, accountID: own.accountID, deviceID: "phone",
                                                    orderedBy: "admin", orderedAt: 1)
        #expect(TaoSignedOrders.pushOrderProblem(byAdmin, signingPublicKey: admin.signingPublicKey, holder: holder) == nil)

        // Another device, no pin, a stranger's key, a missing order or key: not erased.
        let other = try TaoSignedOrders.wipeOrder(account: own, accountID: own.accountID, deviceID: "laptop",
                                                  orderedBy: "account", orderedAt: 1)
        #expect(TaoSignedOrders.pushOrderProblem(other, signingPublicKey: own.signingPublicKey, holder: holder) != nil)
        var unpinned = holder
        unpinned.pinnedAdmin = nil
        #expect(TaoSignedOrders.pushOrderProblem(byAdmin, signingPublicKey: admin.signingPublicKey, holder: unpinned) != nil)
        let stranger = TaoAccount.generate()
        let forged = try TaoSignedOrders.wipeOrder(account: stranger, accountID: own.accountID, deviceID: "phone",
                                                   orderedBy: "account", orderedAt: 1)
        #expect(TaoSignedOrders.pushOrderProblem(forged, signingPublicKey: stranger.signingPublicKey, holder: holder) != nil)
        var tampered = byAccount
        tampered.orderedAt = 2
        #expect(TaoSignedOrders.pushOrderProblem(tampered, signingPublicKey: own.signingPublicKey, holder: holder) != nil)
        #expect(TaoSignedOrders.pushOrderProblem(nil, signingPublicKey: own.signingPublicKey, holder: holder) != nil)
        #expect(TaoSignedOrders.pushOrderProblem(byAccount, signingPublicKey: nil, holder: holder) != nil)
    }

    // MARK: The admin's list (client-ui.md §4.22.14)

    @Test func theUnsignedListReadsAndAsksOncePerLaunch() throws {
        let body = Data(#"""
        {"unsigned":[{"account_id":"b","display_name":"Petya","device_id":"d2","label":"Petya's iPhone","ordered_at":20},
                     {"account_id":"a","display_name":null,"device_id":"d1","label":null,"ordered_at":10}],
         "unsigned_deletions":[{"account_id":"c","display_name":"Olga","deleted_at":5}]}
        """#.utf8)
        let payload = try JSONDecoder().decode(TaoUnsignedOrdersPayload.self, from: body)
        #expect(payload.unsigned.count == 2 && payload.unsignedDeletions.count == 1)
        let pending = TaoOrderSigningRequest.pending(payload, asked: [])
        #expect(pending.map(\.id) == ["wipe:a/d1/10", "wipe:b/d2/20", "delete:c/5"])
        #expect(TaoOrderSigningRequest.pending(payload, asked: ["wipe:a/d1/10"]).count == 2)
        #expect(pending[1].message.contains("Petya's iPhone") && pending[1].message.contains(shortAccount("b")))
        #expect(pending[2].message.contains("Olga"))
        #expect(try JSONDecoder().decode(TaoUnsignedOrdersPayload.self, from: Data("{}".utf8)).unsigned.isEmpty)
    }
}
