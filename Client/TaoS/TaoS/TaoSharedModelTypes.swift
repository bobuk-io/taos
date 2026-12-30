//
//  TaoSharedModelTypes.swift
//  TaoS
//
//  Shared non-UI model types, wire payloads, speech transcription, and lightweight model-data
//  protocols compiled into both macOS (`TaoS`) and iOS (`TaoSiOS`).
//
//  Platform-specific snapshot Codable structs (`TaoContact`/`TaoIOSContact`,
//  `TaoChatMessage`/`TaoIOSChatMessage`, attachment structs) stay in their platform model files
//  so on-disk snapshots remain 100% byte-compatible, while conforming to the shared protocols here.
//

import Foundation
import Speech

// MARK: - Delivery state & chat chrome value types

enum TaoMessageDeliveryState: String, Codable, Hashable {
    case sent
    case pending
    /// `403 blocked`: the recipient blocks this account. Not delivered, never retried.
    case blockedByPeer = "blocked_by_peer"
    /// `403 account_frozen` naming the recipient: the server admin switched it off. Not delivered,
    /// never retried (docs/client.md "Frozen accounts").
    case frozenPeer = "frozen_peer"
}

typealias TaoIOSMessageDeliveryState = TaoMessageDeliveryState

struct TaoPinnedMessage: Identifiable, Hashable {
    var id: String { pinID }
    var pinID: String
    var clientMessageID: String?
    var transportMessageID: String?
    var pinnedAt: Date
}

typealias TaoIOSPinnedMessage = TaoPinnedMessage

struct TaoChatBanner: Hashable {
    var text: String
    var messageID: String
    var updatedAt: Date
}

typealias TaoIOSChatBanner = TaoChatBanner

/// The button under a contact card (design-spec §4.9).
enum TaoContactCardAction: Equatable {
    /// The account is in the roster: open its chat.
    case message
    /// It is not: add it.
    case add
    /// The card is this account's own: "This is you", nothing to press.
    case own
    /// The account is a technical contact (docs/client.md "Technical accounts"): nothing to suggest.
    case technical
}

typealias TaoIOSContactCardAction = TaoContactCardAction

/// Platform-agnostic toast kind bridged to each platform's feedback type.
/// What the status line is about, for the code that acts on it. The line itself is in the reader's
/// language, so it is never compared or searched (docs/client-ui.md §4.21).
enum TaoStatusKind: Sendable {
    /// A step of the startup sync: "Ready." takes its place when the sync ends.
    case startup
    /// A message is on its way out.
    case sending
    /// A voice message could not be recorded because the microphone is not allowed.
    case microphoneDenied
    /// A voice message could not be recorded or played.
    case voiceError
    case other
}

/// Status lines both Apple clients write.
enum TaoStatusText {
    static var starting: String { String(localized: "Starting...", comment: "Status line: the startup sync began") }
    static var syncingContacts: String { String(localized: "Syncing contacts...", comment: "Status line: a step of the startup sync") }
    static var syncingHistory: String { String(localized: "Syncing history...", comment: "Status line: a step of the startup sync") }
    static var preparingNotifications: String { String(localized: "Preparing notifications...", comment: "Status line: a step of the startup sync") }
    static var sending: String { String(localized: "Sending...", comment: "Delivery state of a message being sent") }

    static func received(_ count: Int) -> String {
        count == 0
            ? String(localized: "No new messages.", comment: "Status line after the inbox was read")
            : String(localized: "Received \(count) messages.", comment: "Status line after the inbox was read")
    }

    static func recordingFailed(_ reason: String) -> String {
        String(localized: "Recording failed: \(reason)", comment: "Error toast; the argument is the reason")
    }
}

enum TaoSharedFeedbackKind: Sendable {
    case error
    case success
    case info
}

// MARK: - Buttons & secrets

nonisolated struct TaoButtonReplyPayload: Codable, Hashable {
    var title: String
    var chatText: String
    var messageText: String

    enum CodingKeys: String, CodingKey {
        case title
        case chatText = "chat_text"
        case messageText = "message_text"
    }
}

nonisolated extension TaoButtonReplyPayload {
    /// A field left out reads as empty, so a `button` short of one never costs the message itself
    /// its decode (an empty `chat_text` shows the message's `text`).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        chatText = try container.decodeIfPresent(String.self, forKey: .chatText) ?? ""
        messageText = try container.decodeIfPresent(String.self, forKey: .messageText) ?? ""
    }
}

typealias TaoIOSButtonReplyPayload = TaoButtonReplyPayload

nonisolated struct TaoMessageButton: Identifiable, Hashable {
    var title: String
    var chatText: String
    var messageText: String

    var id: String {
        "\(title)|\(chatText)|\(messageText)"
    }

    /// A Mini App's button (`=>tao-mini-app:<id>`): it opens in the chat, never from a call or walkie tile.
    var opensMiniApp: Bool { messageText.hasPrefix("tao-mini-app:") }

    /// docs/client.md "Mini Apps": a `tao-mini-app:` button is a bot's. From anybody else it
    /// is not drawn at all, so a person cannot dress a page of their choosing as an app.
    static func shown(_ buttons: [Self], miniAppsAllowed: Bool) -> [Self] {
        miniAppsAllowed ? buttons : buttons.filter { !$0.opensMiniApp }
    }

    init(title: String, chatText: String, messageText: String) {
        self.title = title
        self.chatText = chatText
        self.messageText = messageText
    }

    init(payload: TaoButtonReplyPayload) {
        self.title = payload.title
        self.chatText = payload.chatText
        self.messageText = payload.messageText
    }

    var payload: TaoButtonReplyPayload {
        TaoButtonReplyPayload(title: title, chatText: chatText, messageText: messageText)
    }
}

typealias TaoIOSMessageButton = TaoMessageButton

/// What a `tao-silence-secret-request` bubble carries: the id the answer references, the prompt
/// (also the bubble's text), and the input sheet's optional placeholder. Shared with the snapshot,
/// so it is Codable with the wire's snake_case keys.
nonisolated struct TaoSecretRequestInfo: Codable, Hashable {
    var requestID: String
    var prompt: String
    var placeholder: String?

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case prompt
        case placeholder
    }
}

typealias TaoIOSSecretRequestInfo = TaoSecretRequestInfo

/// A live secret answer, held only until its alert is dismissed — never written to the snapshot.
nonisolated struct TaoIncomingSecret: Identifiable, Hashable {
    let id = UUID()
    var text: String
    var senderName: String
}

typealias TaoIOSIncomingSecret = TaoIncomingSecret

// MARK: - Wire payloads

nonisolated struct TaoMiniAppActionPayload: Codable {
    var type: String
    var title: String
    var instanceID: String

    enum CodingKeys: String, CodingKey {
        case type
        case title
        case instanceID = "instance_id"
    }
}

typealias TaoIOSMiniAppActionPayload = TaoMiniAppActionPayload

nonisolated func taoMiniAppButtonMarkup(_ action: TaoMiniAppActionPayload?) -> String {
    guard let action else { return "" }
    return taoMiniAppButtonMarkup(type: action.type, title: action.title, instanceID: action.instanceID) ?? ""
}

nonisolated func taoMiniAppButtonMarkup(type: String, title: String, instanceID: String) -> String? {
    guard type == "mini_app", (8...128).contains(instanceID.count),
          instanceID.unicodeScalars.allSatisfy({ scalar in
              (48...57).contains(scalar.value) || (65...90).contains(scalar.value)
                  || (97...122).contains(scalar.value) || scalar.value == 45 || scalar.value == 95
          }) else { return nil }
    let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "|", with: "｜")
        .replacingOccurrences(of: "]", with: "］")
        .replacingOccurrences(of: "\n", with: " ")
    guard !title.isEmpty else { return nil }
    return "\n:::[\(title)|\(title)=>tao-mini-app:\(instanceID)]"
}

nonisolated struct TaoReactionPayload: Codable {
    var version: String
    var kind: String
    var targetClientMessageID: String
    var emoji: String
    var action: String
    var syncRecipientAccountID: String?
    /// "we" on a reaction in We (docs/protocol.md "Message features in We").
    var chat: String? = nil
    /// When it was made, in milliseconds: its place among the reactions to the message.
    var reactedAt: Int? = nil

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case targetClientMessageID = "target_client_message_id"
        case emoji
        case action
        case syncRecipientAccountID = "sync_recipient_account_id"
        case chat
        case reactedAt = "reacted_at"
    }
}

typealias TaoIOSReactionPayload = TaoReactionPayload

nonisolated struct TaoEditPayload: Codable {
    var version: String
    var kind: String
    var targetClientMessageID: String
    var text: String
    var syncRecipientAccountID: String?
    /// "we" on an edit in We.
    var chat: String? = nil
    /// When it was made, in milliseconds: its place among the edits of the message.
    var editedAt: Int? = nil

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case targetClientMessageID = "target_client_message_id"
        case text
        case syncRecipientAccountID = "sync_recipient_account_id"
        case chat
        case editedAt = "edited_at"
    }
}

typealias TaoIOSEditPayload = TaoEditPayload

nonisolated struct TaoReadPayload: Codable {
    var version: String
    var kind: String
    var clientMessageIDs: [String]

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case clientMessageIDs = "client_message_ids"
    }
}

typealias TaoIOSReadPayload = TaoReadPayload

nonisolated struct TaoStreamPayload: Codable {
    var version: String
    var kind: String
    var targetClientMessageID: String
    var delta: String?
    var state: String
    var text: String?
    var threadRootMessageID: String? = nil
    var syncRecipientAccountID: String?
    /// A delta's place in its stream, from 1; none on `done`, nor from an older sender.
    var seq: Int? = nil

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case targetClientMessageID = "target_client_message_id"
        case delta
        case state
        case text
        case threadRootMessageID = "thread_root_id"
        case syncRecipientAccountID = "sync_recipient_account_id"
        case seq
    }
}

// MARK: - The order of updates to one message (docs/protocol.md)

/// An update's place among the updates to its message: `at` is the payload's own time
/// (`edited_at`, `reacted_at`), else the envelope's signed `sent_at`, both normalized to
/// milliseconds; `id` is the envelope's transport id, compared byte for byte. A local change is
/// keyed with an empty id, so the copy of it that comes back (same time, a real id) is not older.
nonisolated struct TaoUpdateKey: Codable, Hashable, Sendable, Comparable {
    var at: Int
    var id: String

    init(at: Int, id: String) {
        self.at = at
        self.id = id
    }

    init(time: Int?, sentAt: Int, messageID: String) {
        at = taoTimestampMillis(time ?? sentAt)
        id = messageID
    }

    static func < (lhs: TaoUpdateKey, rhs: TaoUpdateKey) -> Bool {
        lhs.at != rhs.at ? lhs.at < rhs.at : Array(lhs.id.utf8).lexicographicallyPrecedes(Array(rhs.id.utf8))
    }
}

/// What a received update carries for its order: its key's parts and, on a stream delta, `seq`.
/// Read from the opened plaintext and its envelope; nil for local and demo updates, which apply
/// as they come.
nonisolated struct TaoUpdateStamp: Hashable, Sendable {
    var time: Int?
    var sentAt: Int
    var messageID: String
    var seq: Int?

    var key: TaoUpdateKey { TaoUpdateKey(time: time, sentAt: sentAt, messageID: messageID) }

    init(time: Int?, sentAt: Int, messageID: String, seq: Int? = nil) {
        self.time = time
        self.sentAt = sentAt
        self.messageID = messageID
        self.seq = seq
    }

    /// The stamp of a reaction, edit or stream payload in `envelope`.
    init(_ envelope: MessageEnvelopePayload, plaintext: Data) {
        let object = (try? JSONSerialization.jsonObject(with: plaintext)) as? [String: Any]
        func int(_ key: String) -> Int? {
            guard let number = object?[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return number.intValue
        }
        self.init(time: int("edited_at") ?? int("reacted_at"), sentAt: envelope.sentAt,
                  messageID: envelope.messageID, seq: int("seq"))
    }
}

/// One reactor's latest add or remove of one emoji, with its key: a remove stays as a tombstone,
/// so an older add delivered again does not bring the reaction back.
nonisolated struct TaoReactionMark: Codable, Hashable, Sendable {
    var reactor: String
    var emoji: String
    var added: Bool
    var key: TaoUpdateKey
}

/// The memory a message keeps of its updates (docs/protocol.md "Reactions, Edits, Read Receipts,
/// and Streaming"): the key of the edit it shows, the latest mark per reactor and emoji, and its
/// stream's progress. Persisted with the message, and nil until an ordered update arrives.
nonisolated struct TaoMessageUpdateOrder: Codable, Hashable, Sendable {
    static let maxStreamMemory = 1024

    var edit: TaoUpdateKey? = nil
    var reactions: [TaoReactionMark] = []
    var streamDone = false
    var nextSeq = 1
    var waiting: [Int: String] = [:]
    var seen: [String] = []

    enum CodingKeys: String, CodingKey {
        case edit
        case reactions
        case streamDone = "stream_done"
        case nextSeq = "next_seq"
        case waiting
        case seen
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        edit = try? container.decodeIfPresent(TaoUpdateKey.self, forKey: .edit)
        reactions = (try? container.decodeIfPresent([TaoReactionMark].self, forKey: .reactions)) ?? []
        streamDone = (try? container.decodeIfPresent(Bool.self, forKey: .streamDone)) ?? false
        nextSeq = (try? container.decodeIfPresent(Int.self, forKey: .nextSeq)) ?? 1
        waiting = (try? container.decodeIfPresent([Int: String].self, forKey: .waiting)) ?? [:]
        seen = (try? container.decodeIfPresent([String].self, forKey: .seen)) ?? []
    }

    /// Whether an edit keyed `key` replaces the text: only one above the edit shown. Recorded.
    mutating func admitsEdit(_ key: TaoUpdateKey) -> Bool {
        if let edit, key <= edit { return false }
        edit = key
        return true
    }

    /// Whether `reactor`'s add or remove of `emoji` keyed `key` is newer than the mark held. Recorded.
    mutating func admitsReaction(reactor: String, emoji: String, added: Bool, key: TaoUpdateKey) -> Bool {
        let mark = TaoReactionMark(reactor: reactor, emoji: emoji, added: added, key: key)
        if let index = reactions.firstIndex(where: { $0.reactor == reactor && $0.emoji == emoji }) {
            guard reactions[index].key < key else { return false }
            reactions[index] = mark
        } else {
            reactions.append(mark)
        }
        return true
    }

    /// The text a stream delta adds now, in seq order: nil when nothing (a repeat, a delta after
    /// `done`, or one waiting for a gap to fill). A delta without `seq` goes by arrival.
    mutating func admitDelta(_ delta: String, seq: Int?, messageID: String) -> String? {
        guard !streamDone, !seen.contains(messageID) else { return nil }
        guard let seq else {
            remember(messageID)
            return delta
        }
        guard seq >= nextSeq, waiting[seq] == nil, waiting.count < Self.maxStreamMemory else { return nil }
        remember(messageID)
        waiting[seq] = delta
        var text = ""
        while let next = waiting.removeValue(forKey: nextSeq) {
            text += next
            nextSeq += 1
        }
        return text.isEmpty ? nil : text
    }

    /// Whether `done` applies: once, and nothing of the stream after it.
    mutating func admitDone() -> Bool {
        guard !streamDone else { return false }
        streamDone = true
        waiting = [:]
        seen = []
        return true
    }

    private mutating func remember(_ messageID: String) {
        seen.append(messageID)
        if seen.count > Self.maxStreamMemory { seen.removeFirst(seen.count - Self.maxStreamMemory) }
    }
}

typealias TaoIOSStreamPayload = TaoStreamPayload

nonisolated struct TaoSecretRequestPayload: Codable {
    var version: String
    var kind: String
    var requestID: String
    var clientMessageID: String?
    var prompt: String
    var placeholder: String?

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case requestID = "request_id"
        case clientMessageID = "client_message_id"
        case prompt
        case placeholder
    }
}

typealias TaoIOSSecretRequestPayload = TaoSecretRequestPayload

nonisolated struct TaoSecretResponsePayload: Codable {
    var version: String
    var kind: String
    var requestID: String
    var text: String

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case requestID = "request_id"
        case text
    }
}

typealias TaoIOSSecretResponsePayload = TaoSecretResponsePayload

/// docs/client.md "Secret requests": which answers are shown, and what the input sheet says
/// about where an answer goes.
nonisolated enum TaoSecretAnswers {
    /// A `tao-silence-secret-response` is shown only when it answers a request this account made
    /// in that chat — one of its own, held as an outgoing (self-synced) message there. Any other is
    /// dropped: nobody asked for it, and its alert would put words in front of the person.
    static func isSolicited(requestID: String, ownRequestIDs: some Sequence<String>) -> Bool {
        !requestID.isEmpty && ownRequestIDs.contains(requestID)
    }

    /// The app-owned line of the input sheet, under the bot's prompt: who gets the answer.
    static func recipientLine(name: String, accountID: String) -> String {
        String(localized: "Your answer goes to \(name) (\(shortAccount(accountID)))",
               comment: "secret_answer_recipient: the secret input sheet names who receives the answer")
    }
}

/// The one field of `GET /v1/server-info` the We check reads.
nonisolated struct TaoWeCapabilitiesProbe: Decodable {
    var capabilities: [String]?
}

// MARK: - Speech recognition

nonisolated struct TaoSpeechRecognitionLocaleOption: Identifiable, Hashable {
    var identifier: String
    var displayName: String

    var id: String { identifier }
}

typealias TaoIOSSpeechRecognitionLocaleOption = TaoSpeechRecognitionLocaleOption

private nonisolated final class TaoSpeechRecognitionContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false

    func resume(_ continuation: CheckedContinuation<String, Error>, returning value: String) {
        guard beginResume() else { return }
        continuation.resume(returning: value)
    }

    func resume(_ continuation: CheckedContinuation<String, Error>, throwing error: Error) {
        guard beginResume() else { return }
        continuation.resume(throwing: error)
    }

    private func beginResume() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !didResume else { return false }
        didResume = true
        return true
    }
}

nonisolated enum TaoSpeechAudioTranscriber {
    static func supportedLocaleOptions() -> [TaoSpeechRecognitionLocaleOption] {
        SFSpeechRecognizer.supportedLocales()
            .map { locale in
                let identifier = canonicalLocaleIdentifier(locale.identifier)
                return TaoSpeechRecognitionLocaleOption(
                    identifier: identifier,
                    displayName: displayName(for: identifier)
                )
            }
            .sorted { lhs, rhs in
                lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
    }

    static func defaultLocaleIdentifier() -> String {
        resolvedLocaleIdentifier(Locale.current.identifier)
    }

    static func resolvedLocaleIdentifier(_ identifier: String) -> String {
        let supported = Set(SFSpeechRecognizer.supportedLocales().map { canonicalLocaleIdentifier($0.identifier) })
        let candidate = canonicalLocaleIdentifier(identifier)
        if supported.contains(candidate) {
            return candidate
        }

        let candidateLanguage = Locale(identifier: candidate).language.languageCode?.identifier
        if let candidateLanguage,
           let languageMatch = supported.first(where: {
               Locale(identifier: $0).language.languageCode?.identifier == candidateLanguage
           }) {
            return languageMatch
        }

        if supported.contains("en-US") {
            return "en-US"
        }
        return supported.sorted().first ?? "en-US"
    }

    static func transcribe(data: Data, filename: String, localeIdentifier: String) async throws -> String {
        let status = await requestAuthorization()
        guard status == .authorized else {
            throw TaoClientError.speechRecognitionDenied
        }
        let locale = Locale(identifier: resolvedLocaleIdentifier(localeIdentifier))
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else {
            throw TaoClientError.speechRecognitionUnavailable
        }

        let fileURL = temporaryAudioURL(filename: filename)
        try data.write(to: fileURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        guard let request = recognitionRequest(url: fileURL, supportsOnDeviceRecognition: recognizer.supportsOnDeviceRecognition) else {
            throw TaoClientError.speechRecognitionUnavailable
        }

        return try await withCheckedThrowingContinuation { continuation in
            let state = TaoSpeechRecognitionContinuation()
            var task: SFSpeechRecognitionTask?
            task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    task?.cancel()
                    state.resume(continuation, returning: result.bestTranscription.formattedString)
                    return
                }
                if let error {
                    task?.cancel()
                    state.resume(continuation, throwing: error)
                }
            }
        }
    }

    /// docs/client.md "Voice messages": a voice message is transcribed **on this device or not at
    /// all**. Where the recognizer for the language cannot run on the device there is no
    /// request, so nothing ever goes to Apple's servers; the message simply has no transcript.
    static func recognitionRequest(url: URL, supportsOnDeviceRecognition: Bool) -> SFSpeechURLRecognitionRequest? {
        guard supportsOnDeviceRecognition else { return nil }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = true
        return request
    }

    private static func requestAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let status = SFSpeechRecognizer.authorizationStatus()
        guard status == .notDetermined else { return status }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private static func temporaryAudioURL(filename: String) -> URL {
        let fileExtension = URL(fileURLWithPath: filename).pathExtension.nilIfEmpty ?? "m4a"
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("taos-speech-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension)
    }

    private static func canonicalLocaleIdentifier(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: "_", with: "-")
    }

    private static func displayName(for identifier: String) -> String {
        let localized = Locale.current.localizedString(forIdentifier: identifier) ?? identifier
        return "\(localized) (\(identifier))"
    }
}

// MARK: - Shared model data protocols

protocol TaoSharedContactRequest {
    associatedtype Contact: TaoSharedContact
    var id: String { get }
    var contact: Contact { get }
    var isAnswering: Bool { get set }
}

protocol TaoSharedContact: Identifiable, Hashable where ID == String {
    var accountID: String { get }
    var displayName: String { get set }
    var encryptionPublicKey: String { get set }
    var signingPublicKey: String? { get set }
    var isBot: Bool { get }
    var isWe: Bool { get }
    var isGroup: Bool { get }
    var isSharedChat: Bool { get }
    var isTechnical: Bool { get }
    var acceptsCalls: Bool? { get }
    var keyBundle: TaoKeyBundlePayload? { get set }
    var pendingKeys: TaoKeyPinning.Pending? { get set }
    var keysVerifiedAt: Date? { get set }
    var keysReissuedAt: Date? { get set }

    static var we: Self { get }
    static func group(_ record: TaoGroupRecord) -> Self
}

protocol TaoSharedImageAttachment {
    var filename: String { get }
    var mimeType: String { get }
    var blob: TaoEncryptedFileReference? { get }
}

protocol TaoSharedAudioAttachment {
    var filename: String { get }
    var mimeType: String { get }
    var blob: TaoEncryptedFileReference? { get }
    var duration: TimeInterval? { get }
    var callTileDetail: String { get }
}

protocol TaoSharedFileAttachment {
    var kind: String { get }
    var filename: String { get }
    var mimeType: String { get }
    var blob: TaoEncryptedFileReference? { get }
    var sizeDescription: String { get }
    var systemImageName: String { get }
}

protocol TaoSharedMessage: Identifiable, Hashable where ID == UUID {
    associatedtype ImageAttachment: TaoSharedImageAttachment
    associatedtype AudioAttachment: TaoSharedAudioAttachment
    associatedtype FileAttachment: TaoSharedFileAttachment

    var contactID: String { get }
    var text: String { get set }
    var isOutgoing: Bool { get }
    var isQuiet: Bool { get }
    var timestamp: Date { get }
    var sortSequence: Int? { get }
    var deliveryState: TaoMessageDeliveryState { get set }
    var outboundText: String? { get }
    var transportMessageID: String? { get set }
    var threadRootMessageID: String? { get }
    var clientMessageID: String? { get set }
    var forwardedFrom: TaoForwardOrigin? { get }
    var replyTo: TaoReplyReference? { get }
    var authorAccountID: String? { get }
    var location: TaoLocation? { get }
    var contactCard: TaoContactCard? { get }
    var sharedAddressedTo: [String] { get set }
    var image: ImageAttachment? { get }
    var audio: AudioAttachment? { get }
    var file: FileAttachment? { get }
    var images: [ImageAttachment] { get }
    var files: [FileAttachment] { get }
    var parsedVisibleText: String { get }
    var parsedButtons: [TaoMessageButton] { get }

    static func makeCallRecordMessage(contactID: String, text: String, clientMessageID: String) -> Self
}

// MARK: - Contact links that ask first

/// docs/client.md "Contact Requests", "Links ask first": a contact link that did not come from the
/// Add Contact sheet — a `taos://contact-bundle/…` opened from outside, or one tapped in a message —
/// says who it would add and waits for **Add** or **Cancel**. Nothing reaches the roster before Add,
/// and Add takes exactly the people shown (the bundle is not fetched again).
struct TaoContactBundleQuestion: Identifiable {
    let id = UUID()
    let code: String
    let bundle: ContactBundleResponsePayload
    /// The people Add brings in: the bundle without this account.
    let people: [ContactBundleAccountPayload]

    /// Nil when the bundle adds nobody (it holds only this account): there is nothing to ask.
    init?(code: String, bundle: ContactBundleResponsePayload, ownAccountID: String?) {
        let people = bundle.contacts.filter { $0.accountID != ownAccountID }
        guard !people.isEmpty else { return nil }
        self.code = code
        self.bundle = bundle
        self.people = people
    }

    /// "Olga (AbCdEf...uVwXyZ), …": each name with its short id, since the names are the link
    /// author's word.
    var names: String {
        people.map { person in
            let name = person.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let name, !name.isEmpty else { return shortAccount(person.accountID) }
            return "\(name.prefix(64)) (\(shortAccount(person.accountID)))"
        }
        .joined(separator: ", ")
    }

    static var title: String {
        String(localized: "Add Contacts?", comment: "Title of the question a contact link asks before adding anybody")
    }

    var message: String {
        String(localized: "This link adds: \(names).", comment: "Question a contact link asks before adding anybody; the argument lists the names with short ids")
    }

    static var add: String { String(localized: "Add", comment: "Button that adds the contacts of a link") }
    static var cancel: String { String(localized: "Cancel", comment: "Cancel button") }
}
