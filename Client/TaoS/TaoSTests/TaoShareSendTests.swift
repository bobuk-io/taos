//
//  TaoShareSendTests.swift
//  TaoSTests
//
//  docs/client.md "Sharing into TaoS": a send from the share sheet, ended after every single step and
//  taken over; what the broker ends up with; what the extension refuses to do by itself.
//

import CryptoKit
import Foundation
import os
import Testing
@testable import TaoS

/// The broker's part of a send: files, messages taken once per `message_id`, accounts, We, groups.
private final class ShareBroker: @unchecked Sendable {
    struct State {
        var files: [String: Data] = [:]
        var messages: [String: (envelope: MessageEnvelopePayload, sequence: Int)] = [:]
        var requests: [String] = []
        var accounts: [String: Any] = [:]
        var group: Any?
        var refusal: (path: String, status: Int, body: String)?
        var losesNextAnswer = false
        var offline = false
        var rejectsMember: String?
    }
    let state = OSAllocatedUnfairLock(uncheckedState: State())

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        try state.withLockUnchecked { state in
            if state.offline { throw URLError(.notConnectedToInternet) }
            let path = request.url!.path
            let body = request.httpBody ?? Data()
            state.requests.append(request.httpMethod! + " " + path)
            func reply(_ status: Int, _ object: Any) throws -> (Data, URLResponse) {
                (try JSONSerialization.data(withJSONObject: object),
                 HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            if let refusal = state.refusal, path.hasPrefix(refusal.path) {
                return (Data(refusal.body.utf8), HTTPURLResponse(url: request.url!, statusCode: refusal.status, httpVersion: nil, headerFields: nil)!)
            }
            if path.hasPrefix("/v1/files/raw/") {
                let id = String(format: "%032x", state.files.count + 1)
                state.files[id] = body
                return try reply(200, ["file_id": id, "sha256": TaoEncryptedFileReference.digest(body), "size_bytes": body.count])
            }
            func take(_ envelope: MessageEnvelopePayload) -> Int {
                if let known = state.messages[envelope.messageID] { return known.sequence }
                let sequence = 100 + state.messages.count
                state.messages[envelope.messageID] = (envelope, sequence)
                return sequence
            }
            if path == "/v1/messages" || path == "/v1/saved-messages" {
                let envelope = try JSONDecoder().decode(MessageEnvelopePayload.self, from: body)
                let sequence = take(envelope)
                if state.losesNextAnswer {
                    state.losesNextAnswer = false
                    throw URLError(.networkConnectionLost)
                }
                return try reply(200, ["message_id": envelope.messageID, "delivered_device_ids": [], "server_sequence": sequence])
            }
            if path.hasSuffix("/messages") {
                let copies = try JSONDecoder().decode(TaoWeSendRequestPayload.self, from: body).copies
                let rejected = copies.filter { $0.recipientAccountID == state.rejectsMember }
                let accepted = copies.filter { $0.recipientAccountID != state.rejectsMember }
                return try reply(200, [
                    "accepted": accepted.map { ["message_id": $0.messageID, "recipient_account_id": $0.recipientAccountID, "server_sequence": take($0)] },
                    "rejected": rejected.map { ["message_id": $0.messageID, "recipient_account_id": $0.recipientAccountID, "error": "not a member"] },
                    "missing_account_ids": [],
                ])
            }
            if path.hasPrefix("/v1/groups/"), let group = state.group { return try reply(200, group) }
            if let account = state.accounts[path.components(separatedBy: "/").last!] { return try reply(200, account) }
            return try reply(404, ["error": "not found"])
        }
    }

    func received(by account: TaoAccount) throws -> [[String: Any]] {
        try state.withLockUnchecked { Array($0.messages.values) }
            .filter { $0.envelope.recipientAccountID == account.accountID }
            .map { try JSONSerialization.jsonObject(with: account.decrypt(envelope: $0.envelope)) as! [String: Any] }
    }
}

private struct ProcessEnded: Error {}

@Suite("Share sheet sends")
struct TaoShareSendTests {
    private static let raw: Set<String> = ["encrypted-files", TaoRemoteFileTransport.rawUploadCapability, TaoWe.filesCapability, TaoGroups.capability]

    /// One phone's share: a journal, two accounts, a broker.
    private final class Phone {
        let broker = ShareBroker()
        let me = TaoAccount.generate()
        let anna = TaoAccount.generate()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TaoShareSends-\(UUID().uuidString)", isDirectory: true)
        let store = TaoLocalStore(keySource: TaoMemoryLocalStoreKey())
        let scope = TaoTest.scope
        var clockMinute = OSAllocatedUnfairLock(initialState: 0)

        init() throws {
            try store.prepareKey()
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            publish(anna)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        var staging: URL { root.appendingPathComponent("staging", isDirectory: true) }

        func publish(_ account: TaoAccount, as id: String? = nil) {
            let id = id ?? account.accountID
            let payload: [String: Any] = ["account_id": id, "signing_public_key": account.signingPublicKey,
                                          "encryption_public_key": account.encryptionPublicKey, "active_device_ids": []]
            broker.state.withLockUnchecked { $0.accounts[id] = payload }
        }

        func journal(isApp: Bool) -> TaoShareJournal {
            let minutes = clockMinute
            return TaoShareJournal(root: root.appendingPathComponent("share-sends", isDirectory: true), store: store, isApp: isApp,
                                   now: { Date(timeIntervalSince1970: 1_800_000_000 + Double(minutes.withLock { $0 }) * 60) })
        }

        func sender(after: (@Sendable (TaoShareSender.Step) throws -> Void)? = nil) -> TaoShareSender {
            let broker = broker
            return TaoShareSender(
                account: me, deviceID: "phone",
                requests: TaoSignedRequests(serverURL: "https://share.test", clock: scope.clock, keyChains: scope.keyChains,
                                            load: { try broker.answer($0) }),
                capabilities: TaoShareSendTests.raw, after: after
            )
        }

        func target(_ account: TaoAccount) -> TaoShareTargets.Target {
            TaoShareTargets.Target(id: account.accountID, conversation: "s1-a", kind: .person, name: "Anna",
                                   signingPublicKey: account.signingPublicKey, encryptionPublicKey: account.encryptionPublicKey)
        }

        func record(chat: String, files: [(String, Data)], caption: String = "Look") throws -> TaoShareRecord {
            for (name, data) in files { try data.write(to: staging.appendingPathComponent(name)) }
            return TaoShareRecord(
                id: UUID().uuidString, accountID: me.accountID, chat: chat, chatName: "Anna", clientMessageID: UUID().uuidString,
                createdMS: 1, caption: caption,
                files: files.map { TaoShareRecord.File(name: $0.0, type: "public.jpeg", kind: .image, mimeType: "image/jpeg", sizeBytes: $0.1.count) }
            )
        }

        /// Runs `record` in one process; the plaintext is read from the journal, as a process that
        /// took it over would.
        func run(_ record: inout TaoShareRecord, claim: TaoShareClaim, target: TaoShareTargets.Target,
                 after: (@Sendable (TaoShareSender.Step) throws -> Void)? = nil) async throws {
            let folder = root.appendingPathComponent("opened-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try await sender(after: after).run(&record, claim: claim, target: target, requiresSignedWeList: true, plaintext: { file in
                let url = folder.appendingPathComponent(file.name)
                if !FileManager.default.fileExists(atPath: url.path) { try claim.openFile(file, to: url) }
                return url
            })
        }
    }

    /// The bytes of the first photo a received payload names.
    private static func photo(_ payload: [String: Any], in broker: ShareBroker) throws -> Data {
        let attachment = try #require((payload["attachments"] as? [[String: Any]])?.first)
        let blob = try JSONDecoder().decode(TaoEncryptedFileReference.self, from: JSONSerialization.data(withJSONObject: attachment["blob"]!))
        try blob.validate()
        return try blob.partReferences.reduce(into: Data()) { bytes, part in
            bytes += try part.decrypt(broker.state.withLockUnchecked { $0.files[part.fileID]! })
        }
    }

    // MARK: Ended after every step

    @Test("Ended after any step and taken over, one message arrives", arguments: [
        TaoShareSender.Step.checked, .partUploaded, .uploaded, .ready, .posted, .accepted, .selfSyncSealed, .selfSynced, .done,
    ])
    func endedAfterEveryStep(step: TaoShareSender.Step) async throws {
        let phone = try Phone()
        let photo = Data((0..<3000).map { UInt8(truncatingIfNeeded: $0) })
        var record = try phone.record(chat: phone.anna.accountID, files: [("a.jpg", photo), ("b.jpg", Data([1, 2, 3]))])
        let first = try phone.journal(isApp: false).create(record, staging: phone.staging)
        await #expect(throws: ProcessEnded.self) {
            try await phone.run(&record, claim: first, target: phone.target(phone.anna), after: { if $0 == step { throw ProcessEnded() } })
        }
        // The process is gone without a word: nobody may take the record at once, later the app does.
        let app = phone.journal(isApp: true)
        #expect(app.claim(record.id) == nil)
        phone.clockMinute.withLock { $0 += 2 }
        let second = try #require(app.claim(record.id))
        var taken = try #require(second.read())
        #expect(taken.clientMessageID == record.clientMessageID)
        try await phone.run(&taken, claim: second, target: phone.target(phone.anna))
        #expect(taken.state == .done)

        let arrived = try phone.broker.received(by: phone.anna)
        #expect(arrived.count == 1)
        #expect(arrived.first?["client_message_id"] as? String == record.clientMessageID)
        #expect(arrived.first?["text"] as? String == "Look")
        #expect(try Self.photo(arrived[0], in: phone.broker) == photo)
        // The other devices of the sender hear of it once, with its place in the chat.
        let copies = try phone.broker.received(by: phone.me)
        #expect(copies.count == 1)
        #expect(copies.first?["sync_server_sequence"] as? Int == taken.serverSequence)
        // The extension comes back to life: the record is not its any more, and nothing goes twice.
        #expect(throws: TaoShareProblem.lost) { try first.write(taken) }
    }

    @Test("An answer that got lost is asked for again with the same envelope")
    func lostAnswer() async throws {
        let phone = try Phone()
        phone.broker.state.withLockUnchecked { $0.losesNextAnswer = true }
        var record = try phone.record(chat: phone.anna.accountID, files: [])
        let claim = try phone.journal(isApp: false).create(record, staging: phone.staging)
        do {
            try await phone.run(&record, claim: claim, target: phone.target(phone.anna))
            Issue.record("the lost answer went unnoticed")
        } catch {
            #expect(TaoShareProblem.of(error, ownAccountID: phone.me.accountID) == .offline)
        }
        claim.release()
        let app = try #require(phone.journal(isApp: true).claim(record.id))
        var taken = try #require(app.read())
        #expect(taken.state == .ready)
        try await phone.run(&taken, claim: app, target: phone.target(phone.anna))
        #expect(try phone.broker.received(by: phone.anna).count == 1)
    }

    @Test("Two processes cannot hold one record")
    func oneOwner() throws {
        let phone = try Phone()
        let record = try phone.record(chat: phone.anna.accountID, files: [("a.jpg", Data([1]))])
        let claim = try phone.journal(isApp: false).create(record, staging: phone.staging)
        let app = phone.journal(isApp: true)
        #expect(app.claim(record.id) == nil)
        // A long upload says that it goes on.
        phone.clockMinute.withLock { $0 += 1 }
        try claim.renew()
        phone.clockMinute.withLock { $0 += 1 }
        #expect(app.claim(record.id) == nil)
        claim.release()
        let taken = try #require(app.claim(record.id))
        #expect(phone.journal(isApp: false).claim(record.id) == nil)
        // The app was started again: its own earlier run holds nothing back.
        #expect(phone.journal(isApp: true).claim(record.id) != nil)
        _ = taken
    }

    @Test("Nothing of a share is on the disk in the clear, and a wiped key opens nothing")
    func sealed() throws {
        let phone = try Phone()
        let secret = Data("the family photo".utf8)
        let record = try phone.record(chat: phone.anna.accountID, files: [("secret.jpg", secret)], caption: "a caption nobody reads")
        let claim = try phone.journal(isApp: false).create(record, staging: phone.staging)
        let journal = phone.root.appendingPathComponent("share-sends")
        let files = try #require(FileManager.default.enumerator(at: journal, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        for url in files where !url.hasDirectoryPath {
            let data = (try? Data(contentsOf: url)) ?? Data()
            #expect(data.range(of: secret) == nil && data.range(of: Data("caption".utf8)) == nil)
        }
        phone.store.eraseKey()
        #expect(claim.read() == nil)
    }

    // MARK: What the extension does not do

    @Test("A person whose keys are others now gets nothing from the extension")
    func changedKeys() async throws {
        let phone = try Phone()
        phone.publish(.generate(), as: phone.anna.accountID)
        var record = try phone.record(chat: phone.anna.accountID, files: [])
        let claim = try phone.journal(isApp: false).create(record, staging: phone.staging)
        await #expect(throws: TaoShareProblem.keyChanged) { try await phone.run(&record, claim: claim, target: phone.target(phone.anna)) }
        #expect(phone.broker.state.withLockUnchecked { $0.messages.isEmpty })
        #expect(claim.read()?.state == .prepared)
        // The same when the app already knew of a change, without a request.
        phone.broker.state.withLockUnchecked { $0.requests = [] }
        var held = phone.target(phone.anna)
        held.keyChangePending = true
        await #expect(throws: TaoShareProblem.keyChanged) { try await phone.run(&record, claim: claim, target: held) }
        #expect(phone.broker.state.withLockUnchecked { $0.requests.isEmpty })
    }

    @Test("What the broker answers decides who goes on")
    func problems() {
        func problem(_ error: any Error) -> TaoShareProblem { .of(error, ownAccountID: "me") }
        #expect(problem(URLError(.timedOut)) == .offline)
        #expect(problem(TaoClientError.accountFrozen("me")) == .frozen)
        #expect(problem(TaoClientError.accountFrozen("anna")) == .needsApp)
        #expect(problem(TaoClientError.blocked) == .needsApp)
        #expect(problem(TaoClientError.server("<html>bad gateway</html>")) == .offline)
        #expect(problem(TaoClientError.server("{\"error\":\"server busy\"}")) == .offline)
        #expect(problem(TaoClientError.server("{\"error\":\"accepted subscription required\"}")) == .needsApp)
        #expect(problem(TaoClientError.deviceKeyBound) == .needsApp)
    }

    // MARK: Big files

    @Test("A big file goes in parts of 8 MiB and is taken up at the part it stopped at")
    func bigFile() async throws {
        let phone = try Phone()
        let big = Data(count: 40 * 1024 * 1024 + 5)
        var record = try phone.record(chat: phone.anna.accountID, files: [("big.jpg", big)])
        let claim = try phone.journal(isApp: false).create(record, staging: phone.staging)
        let parts = OSAllocatedUnfairLock(initialState: 0)
        await #expect(throws: ProcessEnded.self) {
            try await phone.run(&record, claim: claim, target: phone.target(phone.anna), after: { step in
                if step == .partUploaded, parts.withLock({ $0 += 1; return $0 }) == 3 { throw ProcessEnded() }
            })
        }
        var again = try #require(claim.read())
        #expect(again.files[0].parts.count == 3)
        try await phone.run(&again, claim: claim, target: phone.target(phone.anna))
        #expect(phone.broker.state.withLockUnchecked { $0.files.count } == 6)
        let arrived = try phone.broker.received(by: phone.anna)
        #expect(try Self.photo(arrived[0], in: phone.broker) == big)
    }

    // MARK: Groups

    @Test("A group's copies go under the revision the app checked; another list is the app's")
    func groups() async throws {
        let phone = try Phone()
        let document = try phone.me.signGroupDocument(TaoGroupAdmin.newGroup(
            title: "Family", members: [phone.me.accountID, phone.anna.accountID], bot: nil, admin: phone.me.accountID, now: 1
        ))
        func publish(_ document: TaoGroupDocument) throws {
            let view = TaoGroupViewPayload(groupID: document.groupID, member: true, archived: false, document: document, leaves: [], members: [], afterSequence: 0)
            let object = try JSONSerialization.jsonObject(with: JSON.data(view))
            phone.broker.state.withLockUnchecked { $0.group = object }
        }
        try publish(document)
        func member(_ account: TaoAccount) -> TaoWeMember {
            TaoWeMember(accountID: account.accountID, signingPublicKey: account.signingPublicKey, encryptionPublicKey: account.encryptionPublicKey, addedAt: 0)
        }
        var target = TaoShareTargets.Target(id: document.groupID, conversation: "s1-g", kind: .group, name: "Family")
        target.revision = TaoChatRevision(document)
        target.members = [member(phone.me), member(phone.anna)]
        target.mentionCandidates = [
            TaoShareTargets.Candidate(accountID: phone.anna.accountID, name: "Anna", isBot: false),
            TaoShareTargets.Candidate(accountID: "bot", name: "Tao", isBot: true),
        ]
        target.botAccountID = "bot"
        #expect(TaoShareSender.addressedTo("Hi @Anna", in: target, ownAccountID: phone.me.accountID) == [phone.anna.accountID])
        #expect(TaoShareSender.addressedTo("@Tao what is this", in: target, ownAccountID: phone.me.accountID) == nil)

        var record = try phone.record(chat: document.groupID, files: [])
        let claim = try phone.journal(isApp: false).create(record, staging: phone.staging)
        try await phone.run(&record, claim: claim, target: target)
        #expect(record.state == .done)
        let arrived = try phone.broker.received(by: phone.anna)
        #expect(arrived.count == 1 && arrived[0]["chat"] as? String == document.groupID)
        #expect((arrived[0]["chat_revision"] as? [String: Any])?["revision"] as? Int == 1)

        // One member refused: what was taken is remembered, the rest is the app's.
        phone.broker.state.withLockUnchecked { $0.rejectsMember = phone.anna.accountID }
        var second = try phone.record(chat: document.groupID, files: [])
        let other = try phone.journal(isApp: false).create(second, staging: phone.staging)
        await #expect(throws: TaoShareProblem.needsApp) { try await phone.run(&second, claim: other, target: target) }
        #expect(other.read()?.acceptedRecipients == [phone.me.accountID])

        // The group changed since the app looked.
        phone.broker.state.withLockUnchecked { $0.rejectsMember = nil; $0.requests = [] }
        try publish(phone.me.signGroupDocument(TaoGroupAdmin.next(after: document, now: 2) { $0.title = "Family 2" }))
        var third = try phone.record(chat: document.groupID, files: [])
        let last = try phone.journal(isApp: false).create(third, staging: phone.staging)
        await #expect(throws: TaoShareProblem.needsApp) { try await phone.run(&third, claim: last, target: target) }
        #expect(phone.broker.state.withLockUnchecked { $0.requests }.allSatisfy { $0.hasPrefix("GET ") })
    }

    // MARK: The list and the suggestions

    private final class Suggested: TaoShareSuggestions {
        let shown = OSAllocatedUnfairLock<Set<String>>(initialState: [])
        func donate(name: String, conversation: String, image: Data?) { shown.withLock { _ = $0.insert(conversation) } }
        func delete(_ conversation: String) { shown.withLock { _ = $0.remove(conversation) } }
        func deleteAll() { shown.withLock { $0 = [] } }
    }

    @Test("A suggestion goes with its chat, its name, the account and a list that does not open")
    func suggestions() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TaoShareTargets-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TaoLocalStore(keySource: TaoMemoryLocalStoreKey())
        try store.prepareKey()
        let suggested = Suggested()
        let url = folder.appendingPathComponent(TaoShareTargets.fileName)
        let file = TaoShareTargetsFile(url: url, store: store, suggestions: suggested)
        func list(_ names: [String: String], forgotten: Set<String> = []) -> TaoShareTargets {
            let targets = names.map { TaoShareTargets.Target(id: $0.key, conversation: TaoShareTargets.newConversation(), kind: .person, name: $0.value) }
            return TaoShareTargets(accountID: "me", capabilities: [], lock: .init(minInterval: 60, isExempt: false),
                                   targets: TaoShareTargets.keepingConversations(targets, previous: file.load()?.targets ?? [], forgotten: forgotten))
        }
        file.save(list(["a": "Anna", "b": "Boris", "c": "Clara", "d": "Dina"]))
        for target in file.load()!.targets { suggested.donate(name: target.name, conversation: target.conversation, image: nil) }
        let first = Dictionary(uniqueKeysWithValues: file.load()!.targets.map { ($0.id, $0.conversation) })
        #expect(first.values.allSatisfy { $0.hasPrefix("s1-") } && Set(first.values).count == 4)

        // Boris left, Clara is Claire now, Dina's chat was cleared; Anna stays what she was to iOS.
        file.save(list(["a": "Anna", "c": "Claire", "d": "Dina"], forgotten: ["d"]))
        #expect(suggested.shown.withLock { $0 } == [first["a"]!])
        #expect(file.load()?.target("a")?.conversation == first["a"])
        #expect(file.load()?.target("d")?.conversation != first["d"])

        // Another run of the app takes the account away.
        TaoShareTargetsFile(url: url, store: store, suggestions: suggested).forget()
        #expect(suggested.shown.withLock { $0 }.isEmpty && !FileManager.default.fileExists(atPath: url.path))

        file.save(list(["a": "Anna"]))
        suggested.donate(name: "Anna", conversation: "s1-old", image: nil)
        try store.replaceKey()
        TaoShareTargetsFile(url: url, store: store, suggestions: suggested).forget()
        #expect(suggested.shown.withLock { $0 }.isEmpty)
    }

    @Test("Saved Messages, a chat that cannot be written to and one with changed keys are never suggested")
    func whoIsSuggested() {
        var target = TaoShareTargets.Target(id: "a", conversation: "s1", kind: .person, name: "Anna")
        #expect(TaoShareSuggestionRules.suggests(target))
        target.keyChangePending = true
        #expect(!TaoShareSuggestionRules.suggests(target))
        target.keyChangePending = false
        target.canWrite = false
        #expect(!TaoShareSuggestionRules.suggests(target))
        target.canWrite = true
        target.kind = .saved
        #expect(!TaoShareSuggestionRules.suggests(target))
    }

    @Test("Face ID is asked by the rule of a cold start")
    func lock() {
        let lock = TaoShareTargets.Lock(minInterval: 3600, isExempt: false)
        let mark = TaoAppLockUnlockMark(boot: "b", at: 1000)
        #expect(!lock.isDue(isAvailable: true, mark: mark, boot: "b", now: 2000))
        #expect(lock.isDue(isAvailable: true, mark: mark, boot: "b", now: 5000))
        #expect(lock.isDue(isAvailable: true, mark: mark, boot: "after a reboot", now: 2000))
        #expect(lock.isDue(isAvailable: true, mark: nil, boot: "b", now: 2000))
        #expect(!lock.isDue(isAvailable: false, mark: nil, boot: "b", now: 2000))
        #expect(!TaoShareTargets.Lock(minInterval: 3600, isExempt: true).isDue(isAvailable: true, mark: nil, boot: "b", now: 2000))
    }
}
