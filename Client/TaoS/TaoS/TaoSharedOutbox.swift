//
//  TaoSharedOutbox.swift
//  TaoS
//
//  The schedule of what goes out and of what is tried again, for both macOS (`TaoClientModel`) and
//  iOS (`TaoIOSModel`), apart from the inbox loop (docs/client.md "Inbox And Outgoing Messages" and
//  "History Hydration"):
//  - `TaoOutbox`: one lane per chat for the pending messages, one for the pending deletions, one for
//    the copies the account's other devices are owed;
//  - `TaoHistoryLoadState`: the one history load that may run, and when a failed one is due again;
//  - `TaoRetryBackoff`: the growing pause between failures both use;
//  - `TaoSnapshotFailureStreak`: a failing snapshot write is said once, not with every save.
//

import Foundation

/// A pause that doubles with every failure in a row, up to `limit`.
nonisolated struct TaoRetryBackoff: Equatable, Sendable {
    var first: TimeInterval
    var limit: TimeInterval
    private(set) var failures = 0
    private(set) var notBefore: Date = .distantPast

    /// A chat's messages: 2 s, 4 s, 8 s … one minute.
    static let sending = TaoRetryBackoff(first: 2, limit: 60)
    /// A history load reads every page again, so it waits longer: 5 s, 10 s … five minutes.
    static let history = TaoRetryBackoff(first: 5, limit: 300)

    init(first: TimeInterval, limit: TimeInterval) {
        self.first = first
        self.limit = limit
    }

    mutating func fail(at now: Date) {
        failures += 1
        // Past 2^16 every delay is `limit` anyway, and the power must not overflow.
        notBefore = now.addingTimeInterval(min(first * pow(2, Double(min(failures, 17) - 1)), limit))
    }

    func isDue(at now: Date) -> Bool { now >= notBefore }
}

/// How one attempt at one pending message ended.
nonisolated enum TaoDeliveryOutcome: Equatable, Sendable {
    /// Nothing is left to send: accepted, given up for good (a block), or no longer there.
    case finished
    /// The broker or this device refused this message. It stays pending; the ones behind it may go.
    case refused
    /// Nothing reaches the broker now, or it cannot answer. The ones behind it wait, in order.
    case unreachable
}

/// The copy of a sent message this account's other devices have not got yet: the broker took the
/// message, and the copy was cut off — the time in the background was over, the connection went, the
/// app was ended. Kept in the snapshot with its sealed envelope, so whatever sends it again sends the
/// same `message_id` and the broker takes it once (docs/client.md "Inbox And Outgoing Messages").
nonisolated struct TaoOwedSelfSyncCopy: Codable, Sendable {
    /// The chat and the message in it, as the deletion memory names them.
    var chat: String
    var clientMessageID: String?
    var transportMessageID: String
    var envelope: MessageEnvelopePayload
    /// How often the broker answered that it does not want this one.
    var refusals = 0

    var id: String { envelope.messageID }

    /// A copy the broker keeps refusing is given up; one that did not reach it never is.
    static let maxRefusals = 5

    enum CodingKeys: String, CodingKey {
        case chat, envelope, refusals
        case clientMessageID = "client_message_id"
        case transportMessageID = "transport_message_id"
    }
}

/// What the outbox asks of the model that owns the messages.
@MainActor
protocol TaoOutboxHost: AnyObject {
    /// False without an account and while everything is stopped (a freeze, a rotation that left this
    /// device out, a device id bound elsewhere).
    var isOutboxOpen: Bool { get }
    /// The chats with a pending message.
    var outboxChatIDs: [String] { get }
    /// A chat's pending messages, oldest first.
    func outboxMessageIDs(inChat chatID: String) -> [UUID]
    func attemptDelivery(messageID: UUID) async -> TaoDeliveryOutcome
    var hasPendingDeletions: Bool { get }
    func flushPendingDeletionsInRetryLoop() async
    var hasOwedSelfSyncCopies: Bool { get }
    func flushOwedSelfSyncCopies() async
    /// The time in the background is about to be given back, so the process may be suspended and
    /// ended without another word: what the outbox changed must be on the disk.
    func outboxWillReturnBackgroundTime()
    /// A lane emptied and something of it was accepted.
    func outboxDidSend()
}

/// Time to finish a send after the app has left the screen. Only iOS has it to ask for.
@MainActor
protocol TaoBackgroundTime: AnyObject {
    /// `onExpiration` runs at most once, on the main actor, and must leave nothing running. The
    /// returned closure gives the time back; nil when the system grants none.
    func begin(onExpiration: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)?
}

/// Sends the pending messages, apart from the inbox loop: a big upload holds up only its own chat.
///
/// One lane per chat, one message at a time in it, so a chat's messages arrive in the order they were
/// written and none is sent twice. A lane that failed waits (`TaoRetryBackoff.sending`); the wait ends
/// when the person sends something in the chat or the connection is back.
@MainActor
final class TaoOutbox {
    weak var host: (any TaoOutboxHost)?
    var backgroundTime: (any TaoBackgroundTime)?

    private struct Lane {
        let id = UUID()
        var task: Task<Void, Never>?
    }

    /// How many chats the retries send at once; what the person sends starts whatever is running.
    static let maxRetryLanes = 4
    /// Lanes that are no chat's: no chat id is empty or begins with a space.
    private static let deletionsLane = ""
    private static let copiesLane = " copies"
    private static let serviceLanes: Set<String> = [deletionsLane, copiesLane]

    private var lanes: [String: Lane] = [:]
    /// Lanes that were stopped but whose request has not returned yet. The next lane of the same chat
    /// waits for it, so a message is never in two requests at once.
    private var stopping: [String: Task<Void, Never>] = [:]
    private var backoff: [String: TaoRetryBackoff] = [:]
    private var deletionsRequested = false
    private var endBackgroundTime: (@MainActor () -> Void)?
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    var isBusy: Bool { !lanes.isEmpty }
    func isSending(chat chatID: String) -> Bool { lanes[chatID] != nil }
    func retryDate(chat chatID: String) -> Date? { backoff[chatID]?.notBefore }

    /// The person sent something in this chat: at once, whatever failed before. The task ends with the
    /// lane, which takes this message in its turn.
    @discardableResult
    func send(chat chatID: String) -> Task<Void, Never>? {
        backoff[chatID] = nil
        return lanes[chatID]?.task ?? start(chatID)
    }

    /// The person deleted something: at once.
    func sendDeletions() {
        backoff[Self.deletionsLane] = nil
        deletionsRequested = true
        if lanes[Self.deletionsLane] == nil { start(Self.deletionsLane) }
    }

    /// Everything pending whose pause is over. Returns at once: the inbox loop calls it every round.
    func retryDue() {
        guard let host, host.isOutboxOpen else { return }
        let date = now()
        for chatID in host.outboxChatIDs.sorted() where lanes[chatID] == nil && isDue(chatID, at: date) {
            guard lanes.keys.count(where: { !Self.serviceLanes.contains($0) }) < Self.maxRetryLanes else { break }
            start(chatID)
        }
        if host.hasPendingDeletions, lanes[Self.deletionsLane] == nil, isDue(Self.deletionsLane, at: date) {
            start(Self.deletionsLane)
        }
        if host.hasOwedSelfSyncCopies, lanes[Self.copiesLane] == nil, isDue(Self.copiesLane, at: date) {
            start(Self.copiesLane)
        }
    }

    /// The connection is back, or the app is in front again: nothing waits out its pause.
    func retryNow() {
        backoff.removeAll()
        retryDue()
    }

    /// Everything stops: the account is frozen, wiped, left or switched. Requests in flight are
    /// cancelled; what they had not finished stays pending with the messages.
    func stop() {
        for (key, lane) in lanes {
            lane.task?.cancel()
            stopping[key] = lane.task
        }
        lanes = [:]
        backoff = [:]
        deletionsRequested = false
        // Whoever stops everything decides what is saved: an erased account must not be.
        returnBackgroundTime(saving: false)
    }

    /// The time in the background is over. As `stop`, but the messages go again: after the first pause
    /// if the app keeps running, at once when it is in front (`retryNow`).
    private func backgroundTimeExpired() {
        let interrupted = Array(lanes.keys)
        host?.outboxWillReturnBackgroundTime()
        stop()
        for key in interrupted { backoff[key] = Self.failed(nil, at: now()) }
    }

    private func isDue(_ key: String, at date: Date) -> Bool { backoff[key]?.isDue(at: date) ?? true }

    private static func failed(_ backoff: TaoRetryBackoff?, at date: Date) -> TaoRetryBackoff {
        var next = backoff ?? .sending
        next.fail(at: date)
        return next
    }

    @discardableResult
    private func start(_ key: String) -> Task<Void, Never>? {
        guard let host, host.isOutboxOpen else { return nil }
        var lane = Lane()
        let id = lane.id
        let previous = stopping[key]
        // The lane is in the table before its task runs: the task starts on a later turn.
        let task = Task { [weak self] in
            if let previous {
                await previous.value
                self?.forgetStopped(key, previous)
            }
            guard let self, self.lanes[key]?.id == id else { return }
            switch key {
            case Self.deletionsLane: await self.runDeletions(id)
            case Self.copiesLane: await self.runCopies(id)
            default: await self.run(chat: key, id: id)
            }
        }
        lane.task = task
        lanes[key] = lane
        takeBackgroundTime()
        return task
    }

    private func forgetStopped(_ key: String, _ task: Task<Void, Never>) {
        if stopping[key] == task { stopping[key] = nil }
    }

    private func isCurrent(_ key: String, _ id: UUID) -> Bool {
        lanes[key]?.id == id && !Task.isCancelled && host?.isOutboxOpen == true
    }

    private func run(chat chatID: String, id: UUID) async {
        var attempted: Set<UUID> = []
        var failed = false
        var sent = false
        // The list is read again each time: what the person sends meanwhile goes in the same pass.
        pass: while isCurrent(chatID, id),
                    let next = host?.outboxMessageIDs(inChat: chatID).first(where: { !attempted.contains($0) }) {
            attempted.insert(next)
            switch await host?.attemptDelivery(messageID: next) {
            case .finished: sent = true
            case .refused: failed = true
            case .unreachable:
                failed = true
                break pass
            case nil: break pass
            }
        }
        // Stopped meanwhile: the table belongs to whatever came after.
        guard lanes[chatID]?.id == id else { return }
        lanes[chatID] = nil
        backoff[chatID] = failed ? Self.failed(backoff[chatID], at: now()) : nil
        if sent { host?.outboxDidSend() }
        // A deletion waits while its message is on the wire.
        if sent, host?.hasPendingDeletions == true { sendDeletions() }
        if lanes.isEmpty { returnBackgroundTime() }
    }

    private func runDeletions(_ id: UUID) async {
        let key = Self.deletionsLane
        repeat {
            deletionsRequested = false
            await host?.flushPendingDeletionsInRetryLoop()
        } while isCurrent(key, id) && deletionsRequested
        guard lanes[key]?.id == id else { return }
        lanes[key] = nil
        backoff[key] = host?.hasPendingDeletions == true ? Self.failed(backoff[key], at: now()) : nil
        if lanes.isEmpty { returnBackgroundTime() }
    }

    private func runCopies(_ id: UUID) async {
        let key = Self.copiesLane
        await host?.flushOwedSelfSyncCopies()
        guard lanes[key]?.id == id else { return }
        lanes[key] = nil
        backoff[key] = host?.hasOwedSelfSyncCopies == true ? Self.failed(backoff[key], at: now()) : nil
        if lanes.isEmpty { returnBackgroundTime() }
    }

    private func takeBackgroundTime() {
        guard endBackgroundTime == nil else { return }
        endBackgroundTime = backgroundTime?.begin { [weak self] in self?.backgroundTimeExpired() }
    }

    private func returnBackgroundTime(saving: Bool = true) {
        guard let end = endBackgroundTime else { return }
        endBackgroundTime = nil
        if saving { host?.outboxWillReturnBackgroundTime() }
        end()
    }
}

/// The history load of the account in use: at most one at a time, and a failed one is due again.
@MainActor
final class TaoHistoryLoadState {
    private(set) var task: Task<Void, Never>?
    private var session: TaoSavedClientSession?
    private var retryTask: Task<Void, Never>?
    /// Set once a load failed (or never began because the startup sync did); nil when none is owed.
    private(set) var backoff: TaoRetryBackoff?
    /// A load began for this account, so what the chats hold is written with the snapshot.
    private(set) var didStart = false
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// The load running for `session`, or a new one of `body`, which says whether it succeeded.
    func run(_ session: TaoSavedClientSession, _ body: @escaping @MainActor () async -> Bool) -> Task<Void, Never> {
        if let task, self.session == session { return task }
        task?.cancel()
        didStart = true
        self.session = session
        let next = Task { [weak self] in
            let loaded = await body()
            // Cancelled: the account was switched, left or stopped, and its next start loads.
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            if loaded { self.backoff = nil } else { self.noteFailure() }
        }
        task = next
        return next
    }

    func noteFailure() {
        var next = backoff ?? .history
        next.fail(at: now())
        backoff = next
    }

    /// Runs `body` when a failed load is due and nothing else loads. Returns at once.
    func retryIfDue(_ body: @escaping @MainActor () async -> Void) {
        guard let backoff, backoff.isDue(at: now()), task == nil, retryTask == nil else { return }
        retryTask = Task { [weak self] in
            await body()
            guard !Task.isCancelled else { return }
            self?.retryTask = nil
        }
    }

    /// The connection is back: a load that is owed is due now.
    func connectionReturned() {
        if backoff != nil { backoff = .history }
    }

    /// The account is stopped, left or switched, or its history was cleared here.
    func stop() {
        task?.cancel(); task = nil
        retryTask?.cancel(); retryTask = nil
        session = nil
        backoff = nil
        didStart = false
    }
}

/// Whether the snapshot reaches the disk. A full disk fails every save, and there is one every few
/// seconds: the person is told when a streak begins, and again only after a write has succeeded.
nonisolated struct TaoSnapshotFailureStreak: Equatable, Sendable {
    private var failing: Set<String> = []

    var isFailing: Bool { !failing.isEmpty }

    /// True when this failure begins a streak. A save writes more than one file on iOS; whichever of
    /// them fail are one streak.
    mutating func failed(_ file: String) -> Bool {
        let begins = failing.isEmpty
        failing.insert(file)
        return begins
    }

    mutating func succeeded(_ file: String) {
        failing.remove(file)
    }

    /// The toast of a streak's first failure; the system's reason goes to the Activity log.
    static var message: String {
        String(
            localized: "TaoS can't save to this device. Check that it has free space; TaoS keeps trying.",
            comment: "Toast when the local snapshot cannot be written, usually a full disk"
        )
    }
}
