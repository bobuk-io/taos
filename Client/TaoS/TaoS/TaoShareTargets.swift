//
//  TaoShareTargets.swift
//  TaoS (tests), TaoSiOS, TaoSiOSShare, TaoSiOSNotificationService
//
//  docs/client.md "Sharing into TaoS": the chats the iPhone's Share extension may send to, written by
//  the app into the App Group and sealed, and the suggestions iOS shows for them in the share sheet.
//  iOS learns a chat by a random name kept here (`conversation`), never by its account id; a chat that
//  leaves this list takes its suggestion with it.
//

import Foundation
import os
#if os(iOS)
import Intents
#endif

/// `share-targets.tsl` of one space: what a send from the share sheet needs and the notification
/// directory has not. Only the app writes it.
nonisolated struct TaoShareTargets: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case person, bot, we, group, saved

        var isShared: Bool { self == .we || self == .group }
    }

    struct Candidate: Codable, Equatable, Hashable, Sendable {
        var accountID: String
        var name: String
        var isBot: Bool
    }

    struct Target: Codable, Equatable, Identifiable, Sendable {
        /// The chat: an account id, "we" or a group's id.
        var id: String
        /// What iOS knows the chat by; means nothing outside this phone.
        var conversation: String
        var kind: Kind
        var name: String
        /// The avatar as the app draws it, a small JPEG.
        var avatar: Data?
        /// The last message this account sent there, in milliseconds; 0 for none.
        var lastUsedMS = 0
        var canWrite = true
        /// The chat's keys, or a member's, are held aside until the person decides.
        var keyChangePending = false
        /// A direct chat's pinned keys.
        var signingPublicKey: String?
        var encryptionPublicKey: String?
        /// We and groups: the signed list the copies are sealed under, the members the app checked
        /// (this account among them) with their pinned keys, the ones held aside, and the bot.
        var revision: TaoChatRevision?
        var members: [TaoWeMember]?
        var heldMembers: [String]?
        var botAccountID: String?
        var mentionCandidates: [Candidate]?
    }

    /// The app lock as the app last knew it (docs/client.md "App lock").
    struct Lock: Codable, Equatable, Sendable {
        var minInterval: TimeInterval
        var isExempt: Bool

        /// Whether TaoS's own lock is due now, by the rule of a cold start.
        func isDue(isAvailable: Bool, mark: TaoAppLockUnlockMark?, boot: String?, now: TimeInterval) -> Bool {
            TaoAppLockPolicy(
                isAvailable: isAvailable, hasAccount: true, minInterval: minInterval,
                lastUnlockAt: TaoAppLockPolicy.lastUnlock(from: mark, boot: boot, now: now), now: now, isExempt: isExempt
            ).isLocked
        }
    }

    var version = 1
    var accountID: String
    /// The account's name, for a device with several.
    var accountName: String?
    var capabilities: [String]
    /// docs/client.md "We's signed member list": We is not written to without a signed list.
    var requiresSignedWeList = false
    var lock: Lock
    var targets: [Target]

    static let purpose = "share-targets"
    static let fileName = "share-targets.tsl"
    static let maxTargets = 200
    static let avatarPoints = 60

    static func newConversation() -> String {
        "s1-" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    func target(_ chatID: String) -> Target? { targets.first { $0.id == chatID } }
    func target(conversation: String) -> Target? { targets.first { $0.conversation == conversation } }

    /// The newest `maxTargets` chats, each with the conversation it had: `previous` is what the last
    /// list named. A chat with another name gets a new one, so the old name leaves the share sheet.
    static func keepingConversations(_ targets: [Target], previous: [Target], forgotten: Set<String> = []) -> [Target] {
        let known = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return targets.sorted { ($0.lastUsedMS, $1.id) > ($1.lastUsedMS, $0.id) }.prefix(maxTargets).map { target in
            var target = target
            if let old = known[target.id], old.name == target.name, !forgotten.contains(target.id) {
                target.conversation = old.conversation
            }
            return target
        }
    }
}

/// `share-targets.tsl` of one space and the suggestions made from it. `url` nil: nothing is kept (the
/// Mac, a hermetic launch, a build signed without the App Group).
nonisolated final class TaoShareTargetsFile: Sendable {
    let url: URL?
    private let store: TaoLocalStore
    private let state: OSAllocatedUnfairLock<TaoShareTargets?>
    let suggestions: any TaoShareSuggestions

    init(url: URL?, store: TaoLocalStore, suggestions: any TaoShareSuggestions) {
        self.url = url
        self.store = store
        self.suggestions = suggestions
        state = OSAllocatedUnfairLock(initialState: nil)
    }

    func load() -> TaoShareTargets? {
        if let known = state.withLock({ $0 }) { return known }
        guard let url, let data = try? store.read(url, purpose: TaoShareTargets.purpose),
              let targets = try? JSONDecoder().decode(TaoShareTargets.self, from: data) else { return nil }
        state.withLock { $0 = targets }
        return targets
    }

    /// Writes the list and takes back the suggestions of the chats that are no longer in it, or that
    /// stand in it under a new conversation.
    func save(_ next: TaoShareTargets) {
        guard let url else { return }
        let previous = load()
        guard previous != next else { return }
        let kept = Set(next.targets.map(\.conversation))
        for target in previous?.targets ?? [] where !kept.contains(target.conversation) {
            suggestions.delete(target.conversation)
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try store.write(encoder.encode(next), to: url, purpose: TaoShareTargets.purpose)
            state.withLock { $0 = next }
        } catch {
            // The list on disk still names the old conversations: the next save compares with it.
        }
    }

    /// The account left this device: its suggestions go with the list. A list that does not open
    /// cannot say which they are, so all go.
    func forget() {
        guard let url else { return }
        if let known = load() {
            for target in known.targets { suggestions.delete(target.conversation) }
        } else if FileManager.default.fileExists(atPath: url.path) {
            suggestions.deleteAll()
        }
        try? FileManager.default.removeItem(at: url)
        state.withLock { $0 = nil }
    }
}

// MARK: - The suggestions

/// Where the suggestions of the share sheet go: iOS, or a test's list.
nonisolated protocol TaoShareSuggestions: Sendable {
    /// Only for a chat the person wrote to: iOS gets its name, its picture and the moment.
    func donate(name: String, conversation: String, image: Data?)
    func delete(_ conversation: String)
    func deleteAll()
}

nonisolated enum TaoShareSuggestionRules {
    /// Settings › Privacy & Security › Show Chats in the Share Sheet; on until switched off.
    static let switchKey = "taos.share-suggestions"
    /// Whether the person has been told what iOS gets. Nothing is donated before.
    static let explainedKey = "taos.share-suggestions-explained"
    /// At most one donation of a chat in this time.
    static let interval: TimeInterval = 10 * 60

    static func isOn(_ defaults: UserDefaults?) -> Bool { defaults?.object(forKey: switchKey) as? Bool ?? true }
    static func setExplained(_ defaults: UserDefaults?) { defaults?.set(true, forKey: explainedKey) }
    static func isExplained(_ defaults: UserDefaults?) -> Bool { defaults?.bool(forKey: explainedKey) ?? false }

    /// Saved Messages would be the first suggestion for ever; a chat that cannot be written to now
    /// has nothing to suggest.
    static func suggests(_ target: TaoShareTargets.Target) -> Bool {
        target.kind != .saved && target.canWrite && !target.keyChangePending
    }
}

/// Nothing: the Mac, a demo, a self-test.
nonisolated struct TaoNoShareSuggestions: TaoShareSuggestions {
    func donate(name: String, conversation: String, image: Data?) {}
    func delete(_ conversation: String) {}
    func deleteAll() {}
}

#if os(iOS)
/// The system's own list ("Supporting suggestions in your app's share extension").
nonisolated struct TaoSystemShareSuggestions: TaoShareSuggestions {
    func donate(name: String, conversation: String, image: Data?) {
        let intent = INSendMessageIntent(
            recipients: nil, outgoingMessageType: .outgoingMessageText, content: nil,
            speakableGroupName: INSpeakableString(spokenPhrase: name), conversationIdentifier: conversation,
            serviceName: nil, sender: nil, attachments: nil
        )
        if let image { intent.setImage(INImage(imageData: image), forParameterNamed: \.speakableGroupName) }
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .outgoing
        interaction.groupIdentifier = conversation
        interaction.donate(completion: nil)
    }

    func delete(_ conversation: String) { INInteraction.delete(with: conversation, completion: nil) }
    func deleteAll() { INInteraction.deleteAll(completion: nil) }
}
#endif
