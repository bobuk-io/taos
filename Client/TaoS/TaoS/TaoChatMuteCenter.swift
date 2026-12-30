//
//  TaoChatMuteCenter.swift
//  TaoS, TaoSiOS
//
//  docs/client.md "Muted chats": the account's mutes on this device — the broker's list as last
//  read, sealed with the store key, and the person's changes on top of it until the broker answers.
//

import Foundation
import Observation

@MainActor @Observable
final class TaoChatMuteCenter {
    /// The broker's capability; without it nothing is muted and nothing is asked.
    static let capability = "chat-mute"
    private static let purpose = "chat-mutes"

    private struct Stored: Codable {
        var accountID: String
        var isSupported: Bool
        var revision: Int?
        var mutes: [TaoChatMute]
    }

    /// A change the broker has not answered yet; `mute` nil is an unmute.
    private struct Change {
        var id = UUID()
        var mute: TaoChatMute?
    }

    /// nil keeps the mutes in memory (a hermetic launch, a test).
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let store: TaoLocalStore
    @ObservationIgnored private let clock: TaoRequestClock

    private(set) var accountID: String?
    /// As the broker last said. A list kept from a broker that had mutes is not applied on one without.
    private(set) var isSupported = false
    private var rows: [String: TaoChatMute] = [:]
    private var changes: [String: Change] = [:]
    /// Moves when a mute ends: whoever drew a bell asks again.
    private var endings = 0

    /// The revision of the list kept here; nil before the first read.
    @ObservationIgnored private(set) var revision: Int?
    /// This run has read the list, and no answer since has shown a gap.
    @ObservationIgnored private var isCurrent = false
    /// Counts the broker's answers to changes: a list asked for before one may be older than it.
    @ObservationIgnored private(set) var answers = 0
    @ObservationIgnored private var endTask: Task<Void, Never>?
    /// Waits for the next end. The continuous clock goes on while the device sleeps; a test has its own.
    @ObservationIgnored var waitForEnd: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0, clock: .continuous) }
    /// The tail of the changes on their way: they go one after another.
    @ObservationIgnored private var changeTail: Task<Void, Never>?

    init(fileURL: URL?, store: TaoLocalStore, clock: TaoRequestClock) {
        self.fileURL = fileURL
        self.store = store
        self.clock = clock
    }

    // MARK: Asking

    /// The chat's mute, when one is in force right now.
    func mute(for chatID: String) -> TaoChatMute? {
        _ = endings
        guard isSupported else { return nil }
        let mute = changes[chatID].map(\.mute) ?? rows[chatID]
        guard let mute, mute.isInForce(at: clock.now()) else { return nil }
        return mute
    }

    func isMuted(_ chatID: String) -> Bool { mute(for: chatID) != nil }

    /// Every mute in force, for the notification extension's list.
    var inForce: [String: TaoChatMute] {
        Set(rows.keys).union(changes.keys).reduce(into: [:]) { result, chatID in result[chatID] = mute(for: chatID) }
    }

    // MARK: The account

    /// Reads this account's mutes; another account's are dropped.
    func load(accountID: String) {
        guard self.accountID != accountID else { return }
        forget()
        self.accountID = accountID
        if let fileURL, let data = try? store.read(fileURL, purpose: Self.purpose),
           let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.accountID == accountID {
            isSupported = stored.isSupported
            revision = stored.revision
            rows = Self.byChat(stored.mutes)
        }
        scheduleEnd()
    }

    /// Forgets everything (the account left, or its local data was cleared).
    func reset() {
        forget()
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
    }

    /// "Clear local data" drops the list; the next poll reads it again.
    func clearList() {
        rows = [:]
        changes = [:]
        revision = nil
        isCurrent = false
        answers += 1
        didChange()
    }

    private func forget() {
        accountID = nil
        isSupported = false
        rows = [:]
        changes = [:]
        revision = nil
        isCurrent = false
        answers += 1
        endTask?.cancel()
        endTask = nil
    }

    func setSupported(_ supported: Bool) {
        guard accountID != nil, supported != isSupported else { return }
        isSupported = supported
        save()
    }

    // MARK: The broker's list

    /// Once a run, and whenever the inbox names another revision (an absent one is 0).
    func needsFetch(inboxRevision: Int?) -> Bool {
        isSupported && (!isCurrent || (inboxRevision ?? 0) != revision)
    }

    /// `GET /v1/mutes` answered. `answersBefore` is `answers` when it was asked: a list older than a
    /// change answered meanwhile is not taken, and the next poll asks again.
    @discardableResult
    func apply(_ list: TaoChatMuteList, answersBefore: Int) -> Bool {
        if answersBefore != answers, let revision, list.revision < revision { return false }
        rows = Self.byChat(list.mutes)
        revision = list.revision
        isCurrent = true
        didChange()
        return true
    }

    // MARK: The person's changes

    /// Shows a change at once; the id takes it back or replaces it with the broker's answer.
    func begin(_ mute: TaoChatMute?, chatID: String) -> UUID {
        let change = Change(mute: mute)
        changes[chatID] = change
        scheduleEnd()
        return change.id
    }

    /// The broker refused, or did not answer: the chat is as it was.
    func rollBack(_ id: UUID, chatID: String) {
        guard changes[chatID]?.id == id else { return }
        changes[chatID] = nil
        scheduleEnd()
    }

    /// The broker's answer to a change. More than one revision ahead means another device's change is
    /// missing here: the list is read again.
    func finish(_ id: UUID, chatID: String, answer: TaoChatMuteAnswer) {
        if changes[chatID]?.id == id { changes[chatID] = nil }
        answers += 1
        let known = revision ?? 0
        // A list newer than this answer was taken already.
        guard answer.revision >= known else { return }
        rows[chatID] = answer.mute
        if revision == nil || answer.revision > known + 1 { isCurrent = false }
        revision = answer.revision
        didChange()
    }

    /// Changes go one after another, so that the last choice is the one that stays.
    func inOrder<Value: Sendable>(_ body: @escaping @MainActor () async -> Value) async -> Value {
        let previous = changeTail
        let task = Task { @MainActor in
            await previous?.value
            return await body()
        }
        changeTail = Task { _ = await task.value }
        return await task.value
    }

    // MARK: Keeping

    private static func byChat(_ mutes: [TaoChatMute]) -> [String: TaoChatMute] {
        Dictionary(mutes.map { ($0.chatID, $0) }, uniquingKeysWith: { $1 })
    }

    private func didChange() {
        scheduleEnd()
        save()
    }

    private func save() {
        guard let fileURL, let accountID else { return }
        let stored = Stored(accountID: accountID, isSupported: isSupported, revision: revision, mutes: rows.values.sorted { $0.chatID < $1.chatID })
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? store.write(data, to: fileURL, purpose: Self.purpose)
    }

    /// One timer for the nearest end, which takes the bell away. It looks again at least every hour:
    /// the device's clock may be set meanwhile.
    private func scheduleEnd() {
        endTask?.cancel()
        endTask = nil
        guard let next = inForce.values.compactMap(\.end).min() else { return }
        let wait = min(max(next.timeIntervalSince(clock.now()), 0) + 0.05, 3_600)
        endTask = Task { [weak self] in
            await self?.waitForEnd(.seconds(wait))
            guard !Task.isCancelled, let self else { return }
            endings += 1
            scheduleEnd()
        }
    }
}

// MARK: - The model's part

/// What the interface needs to show and change a chat's mute.
@MainActor protocol TaoChatMuteHost: TaoScopedHost {
    func canMute(_ chatID: String) -> Bool
    /// nil unmutes. False when the broker refused or was not reached; the person was told.
    @discardableResult func setMute(_ choice: TaoMuteChoice?, for chatID: String) async -> Bool
}

extension TaoSharedSecurityModel {
    /// The signed-in account's mutes, before anything incoming may be announced.
    func prepareMutes() {
        guard let account, scope.mutes.accountID != account.accountID else { return }
        scope.mutes.load(accountID: account.accountID)
        if !serverCapabilities.isEmpty {
            scope.mutes.setSupported(serverCapabilities.contains(TaoChatMuteCenter.capability))
        }
    }

    /// `server-info` was read: whether the broker has mutes.
    func noteMuteSupport(_ capabilities: Set<String>) {
        prepareMutes()
        guard scope.mutes.accountID != nil else { return }
        let supported = capabilities.contains(TaoChatMuteCenter.capability)
        guard scope.mutes.isSupported != supported else { return }
        scope.mutes.setSupported(supported)
        mutesDidChange()
    }

    /// Whether the chat's messages are announced, by this device's own list and the corrected clock.
    func isChatMuted(_ chatID: String) -> Bool {
        guard let account, scope.mutes.accountID == account.accountID else { return false }
        return scope.mutes.isMuted(chatID)
    }

    /// Whether a push or a notification is a message of a muted chat.
    func isSilenced(_ subject: TaoNotificationSubject) -> Bool {
        prepareMutes()
        return subject.isSilenced(isMuted: isChatMuted)
    }

    /// The name this device has for a chat, for the lines about it in the system feed.
    func mutedChatName(_ chatID: String) -> String? {
        contacts.first { $0.id == chatID }?.displayName.nilIfEmpty
    }
}

extension TaoSharedGroupsAndWeModel {
    /// Not Saved Messages, the "TaoS" system chat or the server's own machinery (the Server Admin
    /// app); and only a chat of the list: an unknown sender is blocked, not muted.
    func canMute(_ chatID: String) -> Bool {
        guard scope.mutes.isSupported, let account, scope.mutes.accountID == account.accountID,
              chatID != account.accountID, chatID != TaoSystemFeed.chatID,
              let contact = contacts.first(where: { $0.id == chatID }) else { return false }
        return !contact.isTechnical
    }

    /// Before the messages of a poll are taken: a chat muted on another device must be silent already.
    /// A failed read keeps the list and is tried with the next poll.
    func syncMutes(inboxRevision: Int?) async {
        prepareMutes()
        let mutes = scope.mutes
        guard groupsReachBroker, let owner = account?.accountID, mutes.accountID == owner,
              mutes.needsFetch(inboxRevision: inboxRevision) else { return }
        let answers = mutes.answers
        guard let list: TaoChatMuteList = try? await signedRequest(method: "GET", path: "/v1/mutes", body: Data()),
              account?.accountID == owner, mutes.accountID == owner else { return }
        if mutes.apply(list, answersBefore: answers) { mutesDidChange() }
    }

    @discardableResult
    func setMute(_ choice: TaoMuteChoice?, for chatID: String) async -> Bool {
        guard canMute(chatID), let owner = account?.accountID else { return false }
        let mutes = scope.mutes
        let request = choice?.request(after: scope.clock.now())
        let change = mutes.begin(
            request.map { TaoChatMute(chatID: chatID, untilMs: $0.untilMs, forever: $0.forever == true) }, chatID: chatID
        )
        mutesDidChange()
        guard groupsReachBroker else {
            // Demo: there is no broker to keep it, so the choice stays as shown.
            return true
        }
        return await mutes.inOrder { [weak self] in
            guard let self, self.account?.accountID == owner, mutes.accountID == owner else { return false }
            let path = "/v1/chats/\(chatID)/mute"
            do {
                let answer: TaoChatMuteAnswer = if let request {
                    try await self.signedJSON(method: "PUT", path: path, payload: request)
                } else {
                    try await self.signedRequest(method: "DELETE", path: path, body: Data())
                }
                guard self.account?.accountID == owner, mutes.accountID == owner else { return false }
                mutes.finish(change, chatID: chatID, answer: answer)
                self.mutesDidChange()
                await self.syncMutes(inboxRevision: mutes.revision)
                return true
            } catch {
                guard self.account?.accountID == owner, mutes.accountID == owner else { return false }
                mutes.rollBack(change, chatID: chatID)
                self.mutesDidChange()
                self.reportShared(
                    String(localized: "Couldn't change the notifications of this chat: \(taoServerErrorText(error))",
                           comment: "mute_failed; the argument is the reason"),
                    kind: .error, contactID: chatID
                )
                return false
            }
        }
    }
}

#if DEBUG
extension TaoSharedGroupsAndWeModel {
    /// `-TaoSDemoStage muted`: a broker with mutes, and two of them.
    func seedDemoMutes() {
        noteMuteSupport([TaoChatMuteCenter.capability])
        let people = contacts.filter { canMute($0.id) && !$0.isBot && !$0.isSharedChat }.prefix(2).map(\.id)
        let morning = TaoMuteChoice.morning.request(after: scope.clock.now()).untilMs
        let mutes = zip(people, [TaoChatMute(chatID: "", untilMs: nil, forever: true, setBy: TaoChatMute.admin),
                                 TaoChatMute(chatID: "", untilMs: morning, forever: false)]).map { chatID, mute in
            TaoChatMute(chatID: chatID, untilMs: mute.untilMs, forever: mute.forever, setBy: mute.setBy)
        }
        scope.mutes.apply(TaoChatMuteList(revision: 1, mutes: mutes), answersBefore: scope.mutes.answers)
    }
}
#endif
