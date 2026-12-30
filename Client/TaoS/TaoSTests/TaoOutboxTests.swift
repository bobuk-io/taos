//
//  TaoOutboxTests.swift
//  TaoSTests
//
//  docs/client.md "Inbox And Outgoing Messages", "History Hydration" and "Local Snapshots": what goes
//  out and what is tried again (`TaoSharedOutbox.swift`), first on a host of plain values with a clock
//  of its own, then through the model against a stand-in broker.
//

import Foundation
import Testing
@testable import TaoS

/// Lets a test hold an attempt open, as an upload in progress would be.
@MainActor
private final class Gate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var isOpen = false
    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// Waits for what tasks on the main actor bring about, at most five seconds.
@MainActor
private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<1_000 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return condition()
}

@MainActor
private final class FakeOutboxHost: TaoOutboxHost {
    var isOutboxOpen = true
    var pending: [String: [UUID]] = [:]
    var attempts: [UUID] = []
    /// What an attempt does; a message without an entry is accepted.
    var behaviour: [UUID: @MainActor () async -> TaoDeliveryOutcome] = [:]
    var inFlight: Set<UUID> = []
    var sentTwiceAtOnce = false
    var hasPendingDeletions = false
    var deletionRounds = 0
    var deletionsSucceed = true
    var drained = 0

    var outboxChatIDs: [String] { pending.filter { !$0.value.isEmpty }.map(\.key) }
    func outboxMessageIDs(inChat chatID: String) -> [UUID] { pending[chatID] ?? [] }

    func attemptDelivery(messageID: UUID) async -> TaoDeliveryOutcome {
        attempts.append(messageID)
        if !inFlight.insert(messageID).inserted { sentTwiceAtOnce = true }
        defer { inFlight.remove(messageID) }
        let outcome = await behaviour[messageID]?() ?? .finished
        if outcome == .finished {
            for chat in pending.keys { pending[chat]?.removeAll { $0 == messageID } }
        }
        return outcome
    }

    func flushPendingDeletionsInRetryLoop() async {
        deletionRounds += 1
        if deletionsSucceed { hasPendingDeletions = false }
    }

    func outboxDidSend() { drained += 1 }

    var hasOwedSelfSyncCopies = false
    var copyRounds = 0
    var copiesSucceed = true
    func flushOwedSelfSyncCopies() async {
        copyRounds += 1
        if copiesSucceed { hasOwedSelfSyncCopies = false }
    }

    var savesBeforeSuspension = 0
    func outboxWillReturnBackgroundTime() { savesBeforeSuspension += 1 }
}

@MainActor
private final class FakeBackgroundTime: TaoBackgroundTime {
    var grants = true
    var open = 0
    var begun = 0
    var expire: (@MainActor () -> Void)?
    func begin(onExpiration: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)? {
        guard grants else { return nil }
        begun += 1
        open += 1
        expire = onExpiration
        return { self.open -= 1 }
    }
}

@MainActor
struct TaoOutboxTests {
    private final class Clock { var now = Date(timeIntervalSince1970: 1_000) }

    private static func outbox() -> (TaoOutbox, FakeOutboxHost, Clock) {
        let clock = Clock()
        let outbox = TaoOutbox(now: { clock.now })
        let host = FakeOutboxHost()
        outbox.host = host
        return (outbox, host, clock)
    }

    @Test func aChatGoesInOrderAndASlowOneHoldsUpOnlyItself() async {
        let (outbox, host, _) = Self.outbox()
        let slow = UUID(), after = UUID(), other = UUID()
        let gate = Gate()
        host.pending = ["a": [slow, after], "b": [other]]
        host.behaviour[slow] = { await gate.wait(); return .finished }

        outbox.retryDue()
        #expect(await eventually { !outbox.isSending(chat: "b") && host.attempts.contains(slow) })
        #expect(Set(host.attempts) == [slow, other])

        // Rounds of the inbox loop, and the person sending more in the busy chat, start nothing twice.
        let last = UUID()
        host.pending["a"]?.append(last)
        outbox.retryDue()
        let lane = outbox.send(chat: "a")
        gate.open()
        await lane?.value
        #expect(host.attempts.filter { $0 != other } == [slow, after, last])
        #expect(!host.sentTwiceAtOnce)
        #expect(!outbox.isBusy)
    }

    @Test func anUnreachableBrokerKeepsTheOrderAndTheWaitGrows() async {
        let (outbox, host, clock) = Self.outbox()
        let first = UUID(), second = UUID()
        host.pending = ["a": [first, second]]
        host.behaviour[first] = { .unreachable }

        var waits: [TimeInterval] = []
        for _ in 0..<8 {
            outbox.retryDue()
            #expect(await eventually { !outbox.isBusy })
            let due = outbox.retryDate(chat: "a") ?? .distantPast
            waits.append(due.timeIntervalSince(clock.now))
            // One round early changes nothing.
            clock.now = due.addingTimeInterval(-0.1)
            let before = host.attempts.count
            outbox.retryDue()
            #expect(!outbox.isBusy && host.attempts.count == before)
            clock.now = due
        }
        #expect(waits == [2, 4, 8, 16, 32, 60, 60, 60])
        #expect(!host.attempts.contains(second))

        // The person sends: at once, and from the first pause again.
        clock.now = clock.now.addingTimeInterval(-30)
        await outbox.send(chat: "a")?.value
        #expect(outbox.retryDate(chat: "a") == clock.now.addingTimeInterval(2))

        // The connection is back: nothing waits, and the order holds.
        host.behaviour[first] = nil
        host.attempts = []
        outbox.retryNow()
        #expect(await eventually { !outbox.isBusy })
        #expect(host.attempts == [first, second])
        #expect(outbox.retryDate(chat: "a") == nil)
        #expect(host.drained == 1)
    }

    @Test func aRefusedMessageLetsTheOnesBehindItGo() async {
        let (outbox, host, clock) = Self.outbox()
        let refused = UUID(), next = UUID()
        host.pending = ["a": [refused, next]]
        host.behaviour[refused] = { .refused }
        await outbox.send(chat: "a")?.value
        #expect(host.attempts == [refused, next])
        #expect(host.pending["a"] == [refused])
        #expect(outbox.retryDate(chat: "a") == clock.now.addingTimeInterval(2))
    }

    @Test func retriesRunInAFewChatsAtATime() async {
        let (outbox, host, _) = Self.outbox()
        let gate = Gate()
        for index in 0..<10 {
            let id = UUID()
            host.pending["chat\(index)"] = [id]
            host.behaviour[id] = { await gate.wait(); return .finished }
        }
        outbox.retryDue()
        #expect(await eventually { host.attempts.count == TaoOutbox.maxRetryLanes })
        outbox.retryDue()
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(host.attempts.count == TaoOutbox.maxRetryLanes)
        gate.open()
        #expect(await eventually { outbox.retryDue(); return host.outboxChatIDs.isEmpty })
    }

    @Test func aStoppedLaneIsNeverOvertakenByTheNextOne() async {
        let (outbox, host, _) = Self.outbox()
        let message = UUID()
        let gate = Gate()
        host.pending = ["a": [message]]
        // A request that does not answer to its cancellation at once.
        host.behaviour[message] = { await gate.wait(); return Task.isCancelled ? .unreachable : .finished }
        let stopped = outbox.send(chat: "a")
        #expect(await eventually { host.attempts.count == 1 })

        // Frozen, and back at once.
        host.isOutboxOpen = false
        outbox.stop()
        #expect(outbox.send(chat: "a") == nil)
        host.isOutboxOpen = true
        let resumed = outbox.send(chat: "a")
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(host.attempts.count == 1)
        gate.open()
        await stopped?.value
        await resumed?.value
        #expect(host.attempts == [message, message])
        #expect(!host.sentTwiceAtOnce)
        #expect(host.pending["a"] == [])
    }

    @Test func deletionsHaveTheirOwnLaneAndPause() async {
        let (outbox, host, clock) = Self.outbox()
        host.hasPendingDeletions = true
        host.deletionsSucceed = false
        outbox.retryDue()
        #expect(await eventually { !outbox.isBusy })
        outbox.retryDue()
        #expect(!outbox.isBusy && host.deletionRounds == 1)
        clock.now = clock.now.addingTimeInterval(2)
        host.deletionsSucceed = true
        outbox.retryDue()
        #expect(await eventually { !outbox.isBusy })
        #expect(host.deletionRounds == 2 && !host.hasPendingDeletions)
    }

    @Test func owedCopiesHaveTheirOwnLaneAndPause() async {
        let (outbox, host, clock) = Self.outbox()
        host.hasOwedSelfSyncCopies = true
        host.copiesSucceed = false
        outbox.retryDue()
        #expect(await eventually { !outbox.isBusy })
        outbox.retryDue()
        #expect(!outbox.isBusy && host.copyRounds == 1)
        clock.now = clock.now.addingTimeInterval(2)
        host.copiesSucceed = true
        outbox.retryDue()
        #expect(await eventually { !outbox.isBusy })
        outbox.retryDue()
        #expect(host.copyRounds == 2 && !outbox.isBusy)
    }

    @Test func backgroundTimeCoversTheLanesAndItsEndLeavesNothingRunning() async {
        let (outbox, host, clock) = Self.outbox()
        let time = FakeBackgroundTime()
        outbox.backgroundTime = time
        let gate = Gate(), quickGate = Gate()
        let slow = UUID(), quick = UUID()
        host.pending = ["a": [slow], "b": [quick]]
        host.behaviour[slow] = { await gate.wait(); return Task.isCancelled ? .unreachable : .finished }
        host.behaviour[quick] = { await quickGate.wait(); return .finished }
        outbox.retryDue()
        // One assertion for both lanes, held until the last of them ends.
        #expect(time.begun == 1 && time.open == 1)
        quickGate.open()
        #expect(await eventually { !outbox.isSending(chat: "b") })
        #expect(time.open == 1)

        time.expire?()
        #expect(time.open == 0)
        #expect(host.savesBeforeSuspension == 1)
        #expect(!outbox.isBusy)
        gate.open()
        #expect(await eventually { host.inFlight.isEmpty })
        #expect(host.pending["a"] == [slow])
        // Still running (a call, a live location): after a pause. In front again: at once.
        outbox.retryDue()
        #expect(!outbox.isBusy)
        #expect(outbox.retryDate(chat: "a") == clock.now.addingTimeInterval(2))
        outbox.retryNow()
        #expect(await eventually { !outbox.isBusy })
        #expect(host.pending["a"] == [])
        #expect(time.begun == 2 && time.open == 0)
    }

    @Test func onlyARefusalOfTheMessageItselfLetsOthersPass() {
        let refuses = TaoClientModel.isRefusalOfOneMessage
        #expect(refuses(TaoClientError.server(#"{"error":"accepted subscription required"}"#)))
        #expect(refuses(TaoClientError.invalidFile))
        #expect(!refuses(TaoClientError.server(#"{"error":"storage error"}"#)))
        #expect(!refuses(TaoClientError.server(#"{"error":"server busy","retry_after":5}"#)))
        #expect(!refuses(TaoClientError.server("<html>502 Bad Gateway</html>")))
        #expect(!refuses(URLError(.notConnectedToInternet)))
        #expect(!refuses(CancellationError()))
    }
}

/// The same through `TaoClientModel`, against a stand-in broker.
@MainActor
struct TaoOutboxModelTests {
    /// Answers what a sync and a send ask; a test holds or refuses single requests with `hook`.
    @MainActor
    private final class Broker {
        let accounts: [TaoAccount]
        var hook: (@MainActor (String, String, Data) async throws -> Data?)?
        var log: [String] = []
        init(_ accounts: [TaoAccount]) { self.accounts = accounts }

        func answer(_ method: String, _ path: String, _ body: Data) async throws -> Data {
            log.append("\(method) \(path)")
            if let answer = try await hook?(method, path, body) { return answer }
            if method == "POST", path == "/v1/accounts" { throw TaoClientError.server("account already exists") }
            if method == "POST", path == "/v1/devices" { throw TaoClientError.server("device already exists") }
            if let account = accounts.first(where: { path == "/v1/accounts/\($0.accountID)" }) ?? (path == "/v1/accounts/me/profile" ? accounts.first : nil) {
                return try JSONEncoder().encode(AccountPublicPayload(accountID: account.accountID, displayName: "Me",
                    avatar: nil, signingPublicKey: account.signingPublicKey, encryptionPublicKey: account.encryptionPublicKey,
                    activeDeviceIDs: []))
            }
            if path == "/v1/roster" { return Data(#"{"contacts":[],"removed":[]}"#.utf8) }
            if path == "/v1/subscriptions/request" { return Data(#"{"account_a":"a","account_b":"b","state":"accepted"}"#.utf8) }
            if path == "/v1/messages" {
                return Data(#"{"message_id":"\#(UUID().uuidString)","delivered_device_ids":[],"server_sequence":\#(100 + log.count)}"#.utf8)
            }
            if path.hasPrefix("/v1/inbox/") { return Data(#"{"messages":[]}"#.utf8) }
            throw TaoClientError.server("Unexpected request \(method) \(path)")
        }
        func count(_ entry: String) -> Int { log.count { $0 == entry } }
    }

    private struct Setup {
        let model: TaoClientModel
        let own: TaoAccount
        let broker: Broker
        let partitions: TaoSavedHistoryPartitions
        let root: URL
    }

    private static func setup(_ peers: [TaoAccount], pending: [(TaoAccount, String)]) throws -> Setup {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let partitions = TaoSavedHistoryPartitions(root: root)
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let own = TaoAccount.generate()
        try model.debugSwitchSavedHistory(to: own, partitions: partitions)
        model.debugInstallFixture(
            contacts: peers.map { .init("Peer", $0.accountID, signingPublicKey: $0.signingPublicKey) },
            messages: pending.enumerated().map { index, item in
                .init(contactID: item.0.accountID, text: item.1, isOutgoing: true, secondsAgo: Double(100 - index),
                      clientMessageID: item.1, isPending: true)
            }
        )
        let broker = Broker([own] + peers)
        model.debugSetRequestHandler { try await broker.answer($0, $1, $2) }
        model.debugDeliversOutbox = true
        return Setup(model: model, own: own, broker: broker, partitions: partitions, root: root)
    }

    private static func target(of body: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["target_account_id"] as? String
    }

    @Test func theInboxIsReadWhileASendIsStuck() async throws {
        let slow = TaoAccount.generate(), quick = TaoAccount.generate()
        let test = try Self.setup([slow, quick], pending: [(slow, "big"), (slow, "after"), (quick, "hello")])
        defer { try? FileManager.default.removeItem(at: test.root) }
        let gate = Gate()
        test.broker.hook = { _, path, body in
            if path == "/v1/subscriptions/request", Self.target(of: body) == slow.accountID { await gate.wait() }
            return nil
        }
        let model = test.model
        model.retryPendingMessages()
        #expect(await eventually { model.messages(for: quick.accountID).allSatisfy { $0.deliveryState == .sent } })
        #expect(try await model.debugPollSavedInbox() == 0)
        #expect(model.debugOutboxMessageIDs.count == 2)
        gate.open()
        #expect(await eventually { model.debugOutboxMessageIDs.isEmpty })
        let rows = model.messages(for: slow.accountID)
        #expect(rows.map(\.text) == ["big", "after"])
        #expect(rows.compactMap(\.sortSequence) == rows.compactMap(\.sortSequence).sorted())
    }

    @Test func aFreezeStopsASendAndTheMessageGoesOnceAfterIt() async throws {
        let peer = TaoAccount.generate()
        let test = try Self.setup([peer], pending: [(peer, "hello")])
        defer { try? FileManager.default.removeItem(at: test.root) }
        let gate = Gate()
        test.broker.hook = { _, path, _ in
            if path == "/v1/subscriptions/request" { await gate.wait() }
            return nil
        }
        let model = test.model
        model.retryPendingMessages()
        #expect(await eventually { test.broker.count("POST /v1/subscriptions/request") == 1 })
        model.debugApplyAccountFrozen(test.own.accountID)
        model.retryPendingMessages()
        gate.open()
        #expect(await eventually { model.pendingMessageIDsInFlight.isEmpty })
        #expect(test.broker.count("POST /v1/messages") == 0)
        #expect(model.debugOutboxMessageIDs.count == 1)
        #expect(model.status == "", "the notice's silence was broken: \(model.status)")

        model.debugApplyUnfrozen()
        model.retryPendingMessages()
        #expect(await eventually { model.debugOutboxMessageIDs.isEmpty })
        #expect(test.broker.count("POST /v1/subscriptions/request") == 2)
    }

    @Test func aSwitchedAccountSendsNothingOfThePreviousOne() async throws {
        let peer = TaoAccount.generate()
        let test = try Self.setup([peer], pending: [(peer, "hello")])
        defer { try? FileManager.default.removeItem(at: test.root) }
        let gate = Gate()
        test.broker.hook = { _, path, _ in
            if path == "/v1/subscriptions/request" { await gate.wait() }
            return nil
        }
        let model = test.model
        model.retryPendingMessages()
        #expect(await eventually { test.broker.count("POST /v1/subscriptions/request") == 1 })
        try model.debugSwitchSavedHistory(to: TaoAccount.generate(), partitions: test.partitions)
        gate.open()
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(test.broker.count("POST /v1/messages") == 0)
        #expect(model.debugOutboxMessageIDs.isEmpty)

        // Back on the first account the message is still pending, and goes.
        try model.debugSwitchSavedHistory(to: test.own, partitions: test.partitions)
        #expect(model.debugOutboxMessageIDs.count == 1)
        model.retryPendingMessages()
        #expect(await eventually { model.debugOutboxMessageIDs.isEmpty })
    }

    @Test func anAcceptedMessageIsMarkedEvenWhenItsLaneWasStopped() async throws {
        let peer = TaoAccount.generate()
        let test = try Self.setup([peer], pending: [(peer, "hello")])
        defer { try? FileManager.default.removeItem(at: test.root) }
        let gate = Gate()
        let model = test.model
        test.broker.hook = { _, path, _ in
            // The IAM of a first contact goes ahead of the message. The broker has taken the message;
            // its answer is on the way.
            if path == "/v1/messages", test.broker.count("POST /v1/messages") == 2 { await gate.wait() }
            return nil
        }
        model.retryPendingMessages()
        #expect(await eventually { test.broker.count("POST /v1/messages") == 2 })
        model.outbox.stop()
        gate.open()
        #expect(await eventually { model.debugOutboxMessageIDs.isEmpty })
        model.retryPendingMessages()
        #expect(!model.outbox.isBusy)
    }

    // MARK: The copy the other devices are owed

    private static func envelope(_ body: Data) throws -> MessageEnvelopePayload {
        try JSONDecoder().decode(MessageEnvelopePayload.self, from: body)
    }

    @Test func aCopyCutOffAfterTheSendGoesOnceLaterEvenFromTheNextLaunch() async throws {
        let peer = TaoAccount.generate()
        let test = try Self.setup([peer], pending: [(peer, "hello")])
        defer { try? FileManager.default.removeItem(at: test.root) }
        let model = test.model
        var copies: [MessageEnvelopePayload] = []
        var isOnline = false
        test.broker.hook = { _, path, body in
            guard path == "/v1/messages", let sent = try? Self.envelope(body), sent.recipientAccountID == test.own.accountID else { return nil }
            copies.append(sent)
            // The broker may have taken it: only the answer is lost.
            guard isOnline else { throw URLError(.networkConnectionLost) }
            return nil
        }
        model.retryPendingMessages()
        #expect(await eventually { model.debugOutboxMessageIDs.isEmpty && !model.outbox.isBusy })
        #expect(copies.count == 1 && model.owedSelfSyncCopies.count == 1)

        // Away and back: it travels with this account's snapshot, and is nobody else's.
        try model.debugSwitchSavedHistory(to: TaoAccount.generate(), partitions: test.partitions)
        #expect(model.owedSelfSyncCopies.isEmpty)
        try model.debugSwitchSavedHistory(to: test.own, partitions: test.partitions)
        #expect(model.owedSelfSyncCopies.count == 1)

        isOnline = true
        model.outbox.retryNow()
        #expect(await eventually { model.owedSelfSyncCopies.isEmpty && !model.outbox.isBusy })
        #expect(copies.count == 2)
        #expect(copies.first?.messageID == copies.last?.messageID)
        #expect(copies.first?.ciphertext == copies.last?.ciphertext)
        let copy = try #require(copies.last)
        let plaintext = try #require(JSONSerialization.jsonObject(with: try test.own.decrypt(envelope: copy)) as? [String: Any])
        #expect(plaintext["text"] as? String == "hello")
        #expect(plaintext["sync_recipient_account_id"] as? String == peer.accountID)
        #expect(plaintext["sync_server_sequence"] as? Int == model.messages(for: peer.accountID).first?.sortSequence)
        model.outbox.retryNow()
        #expect(!model.outbox.isBusy)
    }

    @Test func aDeletedMessageOwesNoCopyAndARefusedOneIsGivenUp() async throws {
        let peer = TaoAccount.generate()
        let test = try Self.setup([peer], pending: [(peer, "gone"), (peer, "refused")])
        defer { try? FileManager.default.removeItem(at: test.root) }
        let model = test.model
        var copies = 0
        var answer: any Error = URLError(.networkConnectionLost)
        test.broker.hook = { _, path, body in
            guard path == "/v1/messages", let sent = try? Self.envelope(body), sent.recipientAccountID == test.own.accountID else { return nil }
            copies += 1
            throw answer
        }
        model.retryPendingMessages()
        #expect(await eventually { model.debugOutboxMessageIDs.isEmpty && !model.outbox.isBusy })
        #expect(model.owedSelfSyncCopies.map(\.clientMessageID) == ["gone", "refused"])

        let gone = try #require(model.messages(for: peer.accountID).first { $0.text == "gone" })
        model.deleteMessage(gone)
        answer = TaoClientError.server(#"{"error":"envelope refused"}"#)
        for round in 1...TaoOwedSelfSyncCopy.maxRefusals {
            #expect(model.owedSelfSyncCopies.contains { $0.clientMessageID == "refused" })
            copies = 0
            model.outbox.retryNow()
            #expect(await eventually { !model.outbox.isBusy })
            #expect(copies == 1, "round \(round)")
        }
        #expect(model.owedSelfSyncCopies.isEmpty)
    }

    // MARK: History

    private static func page(_ messages: [MessageEnvelopePayload], next: Int?) throws -> Data {
        try JSONEncoder().encode(HistoryResponsePayload(messages: messages, hasMore: next != nil, serverSequences: nil,
                                                        nextBeforeSequence: next))
    }

    private static func envelope(_ text: String, sequence: Int, from peer: TaoAccount, to own: TaoAccount) throws -> MessageEnvelopePayload {
        var envelope = try peer.messageEnvelope(
            senderDeviceID: "peer-device", recipientAccountID: own.accountID, recipientEncryptionPublicKey: own.encryptionPublicKey,
            plaintext: try JSONSerialization.data(withJSONObject: [
                "version": "v1", "kind": "tao-silence-message", "text": text, "client_message_id": text,
            ])
        )
        envelope.serverSequence = sequence
        return envelope
    }

    @Test func anInterruptedHistoryLoadIsTriedAgainWhenTheConnectionIsBack() async throws {
        let peer = TaoAccount.generate()
        let test = try Self.setup([peer], pending: [])
        defer { try? FileManager.default.removeItem(at: test.root) }
        let model = test.model
        let newest = try Self.page([try Self.envelope("two", sequence: 2, from: peer, to: test.own)], next: 2)
        let oldest = try Self.page([try Self.envelope("one", sequence: 1, from: peer, to: test.own)], next: nil)
        var pages = 0
        var isOnline = false
        test.broker.hook = { _, path, _ in
            guard path.hasPrefix("/v1/history/") else { return nil }
            pages += 1
            if pages % 2 == 1 { return newest }
            guard isOnline else { throw URLError(.networkConnectionLost) }
            return oldest
        }
        await model.loadHistoryIfNeeded()
        #expect(pages == 2)
        #expect(!model.didLoadHistory)
        #expect(model.messages(for: peer.accountID).isEmpty)

        // Not yet: its pause is not over and the connection did not come back.
        model.retryHistoryIfDue(connectionReturned: false)
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(pages == 2)

        isOnline = true
        // Several rounds, and another caller, make one load.
        model.retryHistoryIfDue(connectionReturned: true)
        model.retryHistoryIfDue(connectionReturned: true)
        async let joined: Void = model.loadHistoryIfNeeded()
        await joined
        #expect(await eventually { model.didLoadHistory })
        #expect(pages == 4)
        #expect(model.messages(for: peer.accountID).map(\.text) == ["one", "two"])
        #expect(model.historyLoad.backoff == nil)
        model.retryHistoryIfDue(connectionReturned: true)
        await model.loadHistoryIfNeeded()
        #expect(pages == 4)
    }

    @Test func aSwitchedAccountsLoadLeavesTheNextAccountItsOwn() async throws {
        let peer = TaoAccount.generate()
        let test = try Self.setup([peer], pending: [])
        defer { try? FileManager.default.removeItem(at: test.root) }
        let model = test.model
        let first = try Self.page([try Self.envelope("theirs", sequence: 1, from: peer, to: test.own)], next: nil)
        let empty = try Self.page([], next: nil)
        let gate = Gate()
        var requests = 0
        test.broker.hook = { _, path, _ in
            guard path.hasPrefix("/v1/history/") else { return nil }
            requests += 1
            if requests == 1 { await gate.wait(); return first }
            return empty
        }
        let load = Task { await model.loadHistoryIfNeeded() }
        #expect(await eventually { requests == 1 })
        try model.debugSwitchSavedHistory(to: TaoAccount.generate(), partitions: test.partitions)
        await model.loadHistoryIfNeeded()
        #expect(model.didLoadHistory)
        gate.open()
        await load.value
        #expect(requests == 2)
        #expect(model.messages(for: peer.accountID).isEmpty)
    }

    @Test func historyWaitsForARosterTheBrokerCannotGive() async throws {
        let peer = TaoAccount.generate()
        let test = try Self.setup([peer], pending: [])
        defer { try? FileManager.default.removeItem(at: test.root) }
        let model = test.model
        test.broker.hook = { _, path, _ in
            if path == "/v1/roster" { throw URLError(.timedOut) }
            return nil
        }
        // What a startup sync that never reached its history step leaves.
        model.noteStartupSyncFailed()
        model.retryHistoryIfDue(connectionReturned: true)
        #expect(await eventually { model.historyLoad.backoff?.failures == 1 })
        #expect(!test.broker.log.contains { $0.contains("/v1/history/") })
    }

    // MARK: Snapshot writes

    @Test func aFailingSaveIsSaidOncePerStreak() {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let full = CocoaError(.fileWriteOutOfSpace)
        model.noteSnapshotSaveFailed("state", full)
        let toast = model.feedback
        #expect(toast?.kind == .error)
        #expect(toast?.displayText == TaoSnapshotFailureStreak.message)
        model.feedback.map { model.dismissFeedback($0.id) }
        model.noteSnapshotSaveFailed("state", full)
        #expect(model.feedback == nil)
        model.noteSnapshotSaved("state")
        model.noteSnapshotSaveFailed("state", full)
        #expect(model.feedback != nil)
    }

    @Test func theFilesOfOneSaveAreOneStreak() {
        var streak = TaoSnapshotFailureStreak()
        // The macro cannot call a mutating member itself.
        let begins = ["metadata", "messages"].map { streak.failed($0) }
        #expect(begins == [true, false])
        streak.succeeded("metadata")
        let stillFailing = streak.failed("messages")
        #expect(!stillFailing)
        #expect(streak.isFailing)
        streak.succeeded("messages")
        #expect(!streak.isFailing)
        let beginsAgain = streak.failed("messages")
        #expect(beginsAgain)
    }
}
