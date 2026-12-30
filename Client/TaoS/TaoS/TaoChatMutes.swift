//
//  TaoChatMutes.swift
//  TaoS, TaoSiOS, TaoSiOSNotificationService
//
//  docs/client.md "Muted chats" and "Reply and Mark as Read in a notification": the rules, without
//  UI or network — what a mute is and when it is in force, the end each choice gives, what a push
//  names and whether it is silenced, and the notification categories. docs/protocol.md "Muted chats".
//

import Foundation
import UserNotifications

/// One muted chat as the broker keeps it for the account.
nonisolated struct TaoChatMute: Codable, Equatable, Sendable {
    var chatID: String
    /// Unix milliseconds; nil for a mute without an end.
    var untilMs: Int64?
    var forever: Bool
    /// "account" or "admin".
    var setBy: String

    static let admin = "admin"
    var isSetByAdmin: Bool { setBy == Self.admin }

    enum CodingKeys: String, CodingKey {
        case chatID = "chat_id"
        case untilMs = "until_ms"
        case forever
        case setBy = "set_by"
    }

    init(chatID: String, untilMs: Int64?, forever: Bool, setBy: String = "account") {
        self.chatID = chatID
        self.untilMs = untilMs
        self.forever = forever
        self.setBy = setBy
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        chatID = try container.decode(String.self, forKey: .chatID)
        untilMs = try container.decodeIfPresent(Int64.self, forKey: .untilMs)
        forever = try container.decodeIfPresent(Bool.self, forKey: .forever) ?? false
        setBy = (try? container.decodeIfPresent(String.self, forKey: .setBy)) ?? "account"
    }

    /// Asked at the moment of use, with the clock requests are signed with. The end itself is over.
    func isInForce(at now: Date) -> Bool {
        if forever { return true }
        guard let untilMs else { return false }
        return Double(untilMs) > now.timeIntervalSince1970 * 1000
    }

    var end: Date? { forever ? nil : untilMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
}

/// `GET /v1/mutes`.
nonisolated struct TaoChatMuteList: Decodable, Sendable {
    var revision: Int
    var mutes: [TaoChatMute]

    private enum CodingKeys: String, CodingKey { case revision, mutes }
    private struct Row: Decodable {
        var mute: TaoChatMute?
        init(from decoder: Decoder) throws { mute = try? TaoChatMute(from: decoder) }
    }

    init(revision: Int, mutes: [TaoChatMute]) {
        self.revision = revision
        self.mutes = mutes
    }

    /// A row this client cannot read costs that row, never the list.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        revision = try container.decode(Int.self, forKey: .revision)
        mutes = try container.decode([Row].self, forKey: .mutes).compactMap(\.mute)
    }
}

/// The answer of `PUT` and `DELETE /v1/chats/{chat_id}/mute`; `mute` is null after `DELETE`.
nonisolated struct TaoChatMuteAnswer: Decodable, Sendable {
    var revision: Int
    var mute: TaoChatMute?
}

/// The body of `PUT /v1/chats/{chat_id}/mute`: one of the two.
nonisolated struct TaoChatMuteRequest: Encodable, Equatable, Sendable {
    var untilMs: Int64?
    var forever: Bool?

    enum CodingKeys: String, CodingKey {
        case untilMs = "until_ms"
        case forever
    }
}

nonisolated enum TaoMuteChoice: CaseIterable, Sendable {
    case hour, morning, forever

    static let morningHour = 8

    /// When the mute ends, nil for "forever". `now` is the corrected clock; the morning is the
    /// next 08:00 of the device's own calendar and time zone, by calendar parts — a night the
    /// clocks change is an hour shorter or longer.
    func end(after now: Date, calendar: Calendar = .current) -> Date? {
        switch self {
        case .hour:
            return now.addingTimeInterval(3_600)
        case .morning:
            return calendar.nextDate(
                after: now, matching: DateComponents(hour: Self.morningHour, minute: 0, second: 0), matchingPolicy: .nextTime
            ) ?? now.addingTimeInterval(12 * 3_600)
        case .forever:
            return nil
        }
    }

    func request(after now: Date, calendar: Calendar = .current) -> TaoChatMuteRequest {
        guard let end = end(after: now, calendar: calendar) else { return TaoChatMuteRequest(untilMs: nil, forever: true) }
        return TaoChatMuteRequest(untilMs: Int64((end.timeIntervalSince1970 * 1000).rounded()), forever: nil)
    }
}

/// The end of a mute in words: the time when it is today or tomorrow before noon, else the date and
/// the time — in the zone the device is in now.
nonisolated enum TaoMuteEndText {
    static func text(_ end: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        var style = isNear(end, now: now, calendar: calendar)
            ? Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar)
            : Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, calendar: calendar)
        style.timeZone = calendar.timeZone
        return end.formatted(style)
    }

    static func isNear(_ end: Date, now: Date, calendar: Calendar) -> Bool {
        if calendar.isDate(end, inSameDayAs: now) { return true }
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(end, inSameDayAs: tomorrow) else { return false }
        return calendar.component(.hour, from: end) < 12
    }
}

/// What a push or a notification is about, read from its `userInfo` (docs/protocol.md "What a push carries").
nonisolated struct TaoNotificationSubject: Equatable, Sendable {
    static let messageKind = "message"

    var kind: String
    /// The chat: `chat_id` for We and a group, else the sender's direct chat.
    var chatID: String?
    var messageID: String?

    init(kind: String, chatID: String?, messageID: String? = nil) {
        self.kind = kind
        self.chatID = chatID
        self.messageID = messageID
    }

    init(userInfo: [AnyHashable: Any]) {
        func string(_ key: String) -> String? {
            let value = (userInfo[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        kind = string("kind") ?? Self.messageKind
        chatID = string("chat_id") ?? string("sender_account_id")
        messageID = string("message_id")
    }

    /// Only a message is ever silenced by its chat's mute: never a call, a system message or a wipe.
    func isSilenced(isMuted: (String) -> Bool) -> Bool {
        guard kind == Self.messageKind, let chatID else { return false }
        return isMuted(chatID)
    }
}

/// The categories a message notification can have and their actions.
nonisolated enum TaoMessageNotification {
    static let replyAction = "taos.reply"
    static let readAction = "taos.read"
    /// A chat this account cannot write to: Mark as Read only.
    static let readOnlyCategory = "taos.message.readonly"
    /// No chat of the list (an unknown sender), or a secret: the hidden-preview words, no actions.
    static let plainCategory = "taos.message.plain"
    /// Set by the notification extension: it decrypted the message, and it is no secret.
    static let openedKey = "taos_opened"

    static func category(isKnownChat: Bool, canWrite: Bool, isSecret: Bool) -> String {
        guard isKnownChat, !isSecret else { return plainCategory }
        return canWrite ? TaoNotificationPrivacy.messageCategory : readOnlyCategory
    }
}
