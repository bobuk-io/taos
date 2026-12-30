//
//  TaoRetiredKeysTests.swift
//  TaoSTests
//
//  docs/protocol.md "Retired keys" on the shared vectors (`TaoEnvelopeVectors`, `retired_keys`, from
//  `Bot/tests/envelope_vectors.json`): the verdict on an envelope under a retired key given where it
//  came from, the `learned_at` marks and the clock; `chain_replacement`; and what `TaoKeyChains` and
//  `TaoEnvelopeVerification.check` make of them. The registry is the process's: the tests use fresh
//  accounts (or read the marks they find) instead of resetting it under other suites.
//

import Foundation
import Testing
@testable import TaoS

struct TaoRetiredKeysTests {
    private struct EnvelopeCase: Decodable {
        let name: String
        let envelope: MessageEnvelopePayload
        let fromHistory: Bool
        let learnedAt: [String: Int]
        let now: Int
        let verdict: String
        let accept: Bool
        enum CodingKeys: String, CodingKey {
            case name, envelope, now, verdict, accept
            case fromHistory = "from_history", learnedAt = "learned_at"
        }
    }
    private struct ReplacementCase: Decodable {
        let name: String
        let held: [TaoKeyRotationRecord]
        let offered: [TaoKeyRotationRecord]
        let replacement: String
    }
    private struct Section: Decodable {
        let accountID: String
        let signingPublicKey: String
        let keyChain: [TaoKeyRotationRecord]
        let clientWindowMs: Int
        let envelopes: [EnvelopeCase]
        let chainReplacement: [ReplacementCase]
        enum CodingKeys: String, CodingKey {
            case accountID = "account_id", signingPublicKey = "signing_public_key", keyChain = "key_chain"
            case clientWindowMs = "client_window_ms", envelopes, chainReplacement = "chain_replacement"
        }
    }
    private struct Vectors: Decodable {
        let retiredKeys: Section
        enum CodingKeys: String, CodingKey { case retiredKeys = "retired_keys" }
    }

    private let vectors: Section = {
        try! JSONDecoder().decode(Vectors.self, from: Data(TaoEnvelopeVectors.json.utf8)).retiredKeys
    }()

    @Test func theWindowIsSevenDays() {
        #expect(vectors.clientWindowMs == TaoKeyRotation.retiredKeyClientWindowMs)
    }

    @Test func envelopeVerdictsFollowTheVectors() {
        for item in vectors.envelopes {
            let verdict = TaoKeyRotation.envelopeKeyVerdict(
                item.envelope, signerAccountID: vectors.accountID, signingPublicKey: vectors.signingPublicKey,
                chain: vectors.keyChain, fromHistory: item.fromHistory, now: item.now,
                learnedAt: { item.learnedAt[String($0.generation)] }
            )
            #expect(verdict.rawValue == item.verdict, "\(item.name)")
        }
    }

    @Test func theCheckTakesWhatTheVectorsAccept() {
        for item in vectors.envelopes {
            let outcome = TaoEnvelopeVerification.check(
                item.envelope, signingPublicKey: vectors.signingPublicKey, keyChain: vectors.keyChain,
                fromHistory: item.fromHistory, now: item.now, learnedAt: { item.learnedAt[String($0.generation)] }
            )
            #expect((outcome == .verified) == item.accept, "\(item.name): \(outcome)")
            if item.verdict == "retired_window_closed" {
                #expect(outcome == .failed(TaoEnvelopeVerification.retiredWindowClosed), "\(item.name)")
            }
        }
    }

    @Test func chainReplacementFollowsTheVectors() {
        for item in vectors.chainReplacement {
            #expect(TaoKeyRotation.chainReplacement(held: item.held, offered: item.offered).rawValue == item.replacement,
                    "\(item.name)")
        }
    }

    /// A chain for a fresh account (so no other test shares it): each key in `keys` retires the one
    /// before it, the first retiring `first`.
    private func chain(from first: TaoAccount, through keys: [TaoAccount], at issuedAt: Int = 1_790_000_000_000) throws
        -> [TaoKeyRotationRecord] {
        var records: [TaoKeyRotationRecord] = []
        var previous = first
        for (index, next) in keys.enumerated() {
            var record = TaoKeyRotationRecord(
                generation: index + 1, previousSigningPublicKey: previous.signingPublicKey,
                signingPublicKey: next.signingPublicKey, encryptionPublicKey: next.encryptionPublicKey,
                issuedAt: issuedAt + index * 1000, previousSignature: "", signature: ""
            )
            let canon = TaoKeyRotation.canonical(accountID: first.accountID, record: record)
            record.previousSignature = try previous.sign(canon)
            record.signature = try next.sign(canon)
            records.append(record)
            previous = next
        }
        return records
    }

    /// The registry takes a continuation, keeps what it holds against a stale answer and a fork, and
    /// notes the fork.
    @Test func theRegistryReplacesOnlyByAContinuation() throws {
        let first = TaoAccount.generate(), gen1 = TaoAccount.generate(), gen2 = TaoAccount.generate()
        let held = try chain(from: first, through: [gen1, gen2])
        let fork = try chain(from: first, through: [gen1, TaoAccount.generate()])
        let account = first.accountID
        #expect(TaoTest.scope.keyChains.register(account, Array(held.prefix(1))) == .replace)
        #expect(TaoTest.scope.keyChains.register(account, held) == .replace)
        #expect(TaoTest.scope.keyChains.register(account, Array(held.prefix(1))) == .keep)
        #expect(TaoTest.scope.keyChains.chain(for: account) == held)
        #expect(TaoTest.scope.keyChains.register(account, fork) == .conflict)
        #expect(TaoTest.scope.keyChains.chain(for: account) == held, "a fork never replaces the held chain")
        #expect(TaoTest.scope.keyChains.drainConflicts().contains(account))
        TaoTest.scope.keyChains.replace(account, fork)
        #expect(TaoTest.scope.keyChains.chain(for: account) == fork, "accepting the changed key takes the offered chain")
    }

    /// A mark is set once, at the first sight, never moved, and kept in the store.
    @Test func marksAreSetOnceAndPersist() throws {
        let suite = "taos-tests-retired-keys-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = TaoAccount.generate()
        let records = try chain(from: first, through: [TaoAccount.generate()])
        let account = first.accountID
        let clock = TaoRequestClock(defaults: nil)
        let chains = TaoKeyChains(clock: clock, learnedStore: TaoScopedDefaults(defaults))
        #expect(chains.learnedAt(accountID: account, record: records[0], now: 1_000) == 1_000)
        #expect(chains.learnedAt(accountID: account, record: records[0], now: 9_000) == 1_000, "never moved")
        let reopened = TaoKeyChains(clock: clock, learnedStore: TaoScopedDefaults(defaults))
        #expect(reopened.learnedAt(accountID: account, record: records[0], now: 9_000) == 1_000, "nor by a restart")
        let stored = defaults.dictionary(forKey: TaoKeyChains.learnedKey) as? [String: Int]
        #expect(stored?.values.contains(1_000) == true, "kept in the store")
    }

    /// The check reads the registry's marks by default: an envelope from the inbox under the first key
    /// passes while the mark is young and fails once it is 7 days old; from history it passes. A fresh
    /// account: the vectors' accounts are the other suites', and a chain registered for one of them
    /// changes what those see.
    @Test func theCheckReadsTheRegistrysMarks() throws {
        let first = TaoAccount.generate(), next = TaoAccount.generate()
        let envelope = try first.messageEnvelope(senderDeviceID: "d", recipientAccountID: next.accountID,
                                                 recipientEncryptionPublicKey: next.encryptionPublicKey, plaintext: Data("{}".utf8))
        let records = try chain(from: first, through: [next], at: envelope.sentAt + 1_000)
        TaoTest.scope.keyChains.register(first.accountID, records)
        let learned = TaoTest.scope.keyChains.learnedAt(accountID: first.accountID, record: records[0])
        let open = TaoEnvelopeVerification.check(envelope, signingPublicKey: next.signingPublicKey, now: learned + 1_000)
        #expect(open == .verified)
        let closed = TaoEnvelopeVerification.check(
            envelope, signingPublicKey: next.signingPublicKey, now: learned + TaoKeyRotation.retiredKeyClientWindowMs
        )
        #expect(closed == .failed(TaoEnvelopeVerification.retiredWindowClosed))
        let history = TaoEnvelopeVerification.check(
            envelope, signingPublicKey: next.signingPublicKey, fromHistory: true,
            now: learned + TaoKeyRotation.retiredKeyClientWindowMs
        )
        #expect(history == .verified)
    }

    /// This account's keys after a rotation (a fresh account each time).
    private func rotated(_ account: TaoAccount) throws -> TaoAccount {
        let device = account.withDeviceKey()
        return try TaoKeyRotation.rotate(device, devices: TaoDevicesPayload(devices: [
            TaoDeviceEntry(deviceID: "mac", deviceKey: try device.deviceKeyCertificate(deviceID: "mac")),
        ], wiped: nil, keyChain: []), ownDeviceID: "mac").account
    }

    /// "The outbox is signed again": an own envelope that does not verify under the current key gets a
    /// new signature — same envelope, same message id; one that verifies, or another sender's, goes as
    /// it is, byte for byte; We and group batches are signed copy by copy.
    @Test func theOutboxIsSignedAgainUnderTheCurrentKey() throws {
        let first = TaoAccount.generate()
        let now = try rotated(first)
        #expect(now.accountID == first.accountID && now.signingPublicKey != first.signingPublicKey)
        let stale = try first.messageEnvelope(senderDeviceID: "mac", recipientAccountID: first.accountID,
                                              recipientEncryptionPublicKey: first.encryptionPublicKey, plaintext: Data("{}".utf8))
        let fresh = try now.messageEnvelope(senderDeviceID: "mac", recipientAccountID: now.accountID,
                                            recipientEncryptionPublicKey: now.encryptionPublicKey, plaintext: Data("{}".utf8))
        let stranger = TaoAccount.generate()
        let theirs = try stranger.messageEnvelope(senderDeviceID: "s", recipientAccountID: now.accountID,
                                                  recipientEncryptionPublicKey: now.encryptionPublicKey, plaintext: Data("{}".utf8))
        #expect(TaoOutboxResign.resigned(fresh, account: now) == nil)
        #expect(TaoOutboxResign.resigned(theirs, account: now) == nil)
        for path in ["/v1/messages", "/v1/saved-messages"] {
            let body = try JSON.data(stale)
            #expect(TaoOutboxResign.body(body, path: path, account: first) == body, "verifies already")
            let signed = try JSONDecoder().decode(
                MessageEnvelopePayload.self, from: TaoOutboxResign.body(body, path: path, account: now)
            )
            #expect(signed.messageID == stale.messageID && signed.ciphertext == stale.ciphertext && signed.sentAt == stale.sentAt)
            #expect(TaoKeyRotation.verifies(now.signingPublicKey, canonicalMessage(signed), signed.envelopeSignature))
        }
        #expect(TaoOutboxResign.body(Data("{}".utf8), path: "/v1/messages", account: now) == Data("{}".utf8))
        for path in ["/v1/we/messages", "/v1/groups/g1/messages"] {
            let body = try JSON.data(TaoWeSendRequestPayload(copies: [stale, fresh]))
            let batch = try JSONDecoder().decode(
                TaoWeSendRequestPayload.self, from: TaoOutboxResign.body(body, path: path, account: now)
            )
            #expect(batch.copies.map(\.messageID) == [stale.messageID, fresh.messageID])
            #expect(batch.copies.allSatisfy {
                TaoKeyRotation.verifies(now.signingPublicKey, canonicalMessage($0), $0.envelopeSignature)
            })
            #expect(batch.copies[1].envelopeSignature == fresh.envelopeSignature, "a copy that verifies is not signed again")
        }
        let other = try JSON.data(stale)
        #expect(TaoOutboxResign.body(other, path: "/v1/files", account: now) == other, "other paths are left alone")
    }

    /// "The admin signs its groups again": a group whose latest revision this account signed with a
    /// retired key gets the next revision, same content, still this account's; one signed with the
    /// current key, another admin's, or one waiting for its hand-over gets none.
    @Test func theAdminSignsItsGroupsAgain() throws {
        let first = TaoAccount.generate()
        let now = try rotated(first)
        let anna = TaoAccount.generate()
        func group(_ signer: TaoAccount, admin: String) throws -> TaoGroupRecord {
            let document = try signer.signGroupDocument(TaoGroupDocument(
                groupID: TaoGroups.newGroupID(), revision: 1, previous: "", adminAccountID: admin, title: "Family",
                archived: false, members: [admin, anna.accountID], botAccountID: nil, issuedAt: 1
            ))
            return TaoGroupRecord(groupID: document.groupID, adminAccountID: admin,
                                  revisions: [TaoGroupRevisionRecord(document: document, afterSequence: 0)], member: true)
        }
        let stale = try group(first, admin: first.accountID)
        let current = try group(now, admin: now.accountID)
        let foreign = try group(anna, admin: anna.accountID)
        let waiting = try group(first, admin: first.accountID)
        var state = TaoGroupsState()
        for record in [stale, current, foreign, waiting] { state.groups[record.groupID] = record }
        state.handOver = [waiting.groupID]
        let due = TaoAdminResign.groups(state, ownAccountID: now.accountID, signingPublicKey: now.signingPublicKey, now: 50)
        #expect(due.map(\.groupID) == [stale.groupID])
        let next = try #require(due.first?.document)
        #expect(next.revision == 2 && next.previous == TaoGroups.documentHash(stale.latest))
        #expect(next.adminAccountID == now.accountID && next.title == "Family"
            && Set(next.members) == Set(stale.latest.members))
        let signed = try now.signGroupDocument(next)
        #expect(!TaoAdminResign.needsResign(signed, ownAccountID: now.accountID, signingPublicKey: now.signingPublicKey))
        // We the same way.
        var we = TaoWeState(member: false, members: [])
        we.document = stale.latest
        #expect(TaoAdminResign.we(we, ownAccountID: now.accountID, signingPublicKey: now.signingPublicKey)?.revision == 2)
        we.handOver = true
        #expect(TaoAdminResign.we(we, ownAccountID: now.accountID, signingPublicKey: now.signingPublicKey) == nil)
    }

    /// A pin meets a second chain for its account (`conflict`): the offered key is held aside with the
    /// blocking notice, and accepting it takes the offered chain.
    @Test func aSecondChainIsAChangedKey() throws {
        let first = TaoAccount.generate(), gen1 = TaoAccount.generate(), other = TaoAccount.generate()
        let held = try chain(from: first, through: [gen1])
        let fork = try chain(from: first, through: [other])
        let account = first.accountID
        #expect(TaoTest.scope.keyChains.register(account, held) == .replace)
        #expect(TaoTest.scope.keyChains.register(account, fork) == .conflict)
        var pins = TaoAccountPinStore()
        let firstOffer = pins.offer(accountID: account, signingPublicKey: gen1.signingPublicKey,
                                    encryptionPublicKey: gen1.encryptionPublicKey, keyBundle: nil)
        #expect(firstOffer == .applied)
        let outcome = pins.offer(accountID: account, signingPublicKey: other.signingPublicKey,
                                 encryptionPublicKey: other.encryptionPublicKey, keyBundle: nil)
        #expect(outcome == .held(isNew: true))
        #expect(pins[account]?.signingPublicKey == gen1.signingPublicKey, "the held key stays until accepted")
        let accepted = pins.acceptPending(account)
        #expect(accepted)
        #expect(pins[account]?.signingPublicKey == other.signingPublicKey)
        #expect(TaoTest.scope.keyChains.chain(for: account) == fork, "accepting takes the offered chain")
    }
}
