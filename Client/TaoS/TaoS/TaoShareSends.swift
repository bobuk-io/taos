//
//  TaoShareSends.swift
//  TaoS (tests), TaoSiOS, TaoSiOSShare
//
//  docs/client.md "Sharing into TaoS": a message sent from the iPhone's share sheet, by the Share
//  extension alone. The extension may be ended between any two steps, so every step is written down
//  before the next one starts (`TaoShareJournal`), and what is sent is sealed once and kept: whoever
//  finishes a send — the extension or the app — posts the very same envelopes, which the broker takes
//  once. The extension never opens the app's own store; the app reads the journal and shows each
//  record as a message of its chat.
//

import CryptoKit
import Foundation

/// One send, as the journal keeps it.
nonisolated struct TaoShareRecord: Codable, Sendable {
    enum State: String, Codable, Sendable {
        /// What was shared is in the journal; nothing has left the phone.
        case prepared
        /// Files are going up; each receipt is written at once.
        case uploading
        /// The envelopes are sealed and written, and may have been sent.
        case ready
        /// The broker took the message. The copy for the account's other devices may be owed.
        case accepted
        case done
    }

    struct File: Codable, Sendable, Equatable {
        enum Kind: String, Codable, Sendable { case image, video, file }

        /// Its name in the record's folder, and the one it is sent under.
        var name: String
        /// Its uniform type.
        var type: String
        var kind: Kind
        var mimeType: String
        var sizeBytes: Int
        var poster: TaoVideoPosterPayload?
        var durationMS: Int?
        var width: Int?
        var height: Int?
        /// Set with the first part: a send taken up again goes on under the same key.
        var key: String?
        var parts: [TaoEncryptedFilePart] = []

        var isUploaded: Bool { key != nil && !parts.isEmpty && uploadedBytes == sizeBytes }
        var uploadedBytes: Int { parts.reduce(0) { $0 + $1.sizeBytes - TaoEncryptedFileReference.overhead } }

        /// The descriptor of an uploaded file (docs/protocol.md "Big files in parts").
        var blob: TaoEncryptedFileReference? {
            guard isUploaded, let key, let first = parts.first else { return nil }
            return TaoEncryptedFileReference(fileID: first.fileID, key: key, sha256: first.sha256, sizeBytes: sizeBytes,
                                             parts: parts.count > 1 ? parts : nil)
        }
    }

    var version = 1
    /// The journal's name for it: a UUID, its folder.
    var id: String
    var accountID: String
    /// The chat: an account id, "we" or a group's id.
    var chat: String
    var chatName: String
    var clientMessageID: String
    var createdMS: Int
    var state: State = .prepared
    var caption: String
    var files: [File] = []
    /// The message's plaintext, from `ready` on.
    var payload: Data?
    /// One envelope for a direct chat, one per member for We and a group.
    var envelopes: [MessageEnvelopePayload] = []
    /// The key a direct chat's envelope is sealed to: another one pinned since, and it is sealed anew.
    var sealedTo: String?
    var acceptedRecipients: [String] = []
    /// Members whose keys are held aside: the app owes them their copy.
    var heldMembers: [String] = []
    var addressedTo: [String] = []
    var transportMessageID: String?
    var serverSequence: Int?
    var selfSync: MessageEnvelopePayload?

    var isShared: Bool { TaoSharedChat.isShared(chat) }
    /// Whether an envelope of it may be with the broker already.
    var mayHaveBeenSent: Bool { state == .ready || state == .accepted || state == .done }
}

/// Why a send stops in the extension. Whatever it is, the record stays for the app.
nonisolated enum TaoShareProblem: Error, Equatable, Sendable {
    /// Nothing reaches the broker now.
    case offline
    /// Only the app can go on: another list of members, a refusal, a mention of the group's bot.
    case needsApp
    case keyChanged
    case frozen
    case noAccount
    /// Another process has taken the record over.
    case lost

    static func of(_ error: any Error, ownAccountID: String) -> TaoShareProblem {
        switch error {
        case let known as TaoShareProblem: known
        case is URLError, is CancellationError: .offline
        case TaoClientError.accountFrozen(let id) where TaoFreeze.subject(of: id, ownAccountID: ownAccountID) == .thisAccount: .frozen
        case TaoClientError.accountDeleted: .noAccount
        // A proxy's page, a busy broker: tried again like a lost connection.
        case TaoClientError.server(let body) where !TaoShareSender.isAnswerOfBroker(body): .offline
        default: .needsApp
        }
    }
}

/// The local notification that says a share still waits, a quarter of an hour after Send.
nonisolated enum TaoShareReminder {
    static let delay: TimeInterval = 15 * 60
    static func identifier(_ recordID: String) -> String { "share-send-" + recordID }
}

// MARK: - The journal

/// `share-sends/` of one space in the App Group: a folder per send, `<uuid>` while nobody works on it
/// and `<uuid>.<owner>.<minute>` while somebody does. Taking a record is one rename, which only one
/// process can win; no lock is held, because iOS ends a suspended process that holds one in a shared
/// container.
nonisolated struct TaoShareJournal: Sendable {
    let root: URL
    let store: TaoLocalStore
    /// Who this process is: `app` followed by eight characters, or `ext`.
    let owner: String
    var now: @Sendable () -> Date = { Date() }

    static let folder = "share-sends"
    static let recordName = "record." + TaoLocalSeal.fileExtension
    /// Darwin notification: the journal has something for the app.
    static let changedNotification = "TaoS.share-sends"
    /// An owner that has not said a word for this long is gone.
    static let staleMinutes = 2
    private static let appPrefix = "app"

    init(root: URL, store: TaoLocalStore, isApp: Bool, now: @escaping @Sendable () -> Date = { Date() }) {
        self.root = root
        self.store = store
        owner = (isApp ? Self.appPrefix : "ext") + UUID().uuidString.prefix(8).lowercased()
        self.now = now
    }

    init(scope: TaoAccountScope, isApp: Bool) {
        self.init(root: scope.sharedRoot.appendingPathComponent(Self.folder, isDirectory: true), store: scope.store, isApp: isApp)
    }

    fileprivate var minute: Int { Int(now().timeIntervalSince1970 / 60) }

    private struct Entry {
        var name: String
        var id: String
        var owner: String?
        var minute = 0

        init?(_ name: String) {
            let parts = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 1 || parts.count == 3, UUID(uuidString: parts[0]) != nil else { return nil }
            self.name = name
            id = parts[0]
            if parts.count == 3 {
                owner = parts[1]
                guard let minute = Int(parts[2]) else { return nil }
                self.minute = minute
            }
        }
    }

    private func entries() -> [Entry] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).compactMap(Entry.init)
    }

    var ids: [String] { entries().map(\.id) }
    var isEmpty: Bool { entries().isEmpty }

    /// Free, this process's own, an earlier run of the app's when this is the app (there is one app at
    /// a time), or left by a process that is gone.
    private func mayTake(_ entry: Entry) -> Bool {
        guard let holder = entry.owner else { return true }
        if holder == owner { return true }
        if holder.hasPrefix(Self.appPrefix), owner.hasPrefix(Self.appPrefix) { return true }
        return abs(minute - entry.minute) >= Self.staleMinutes
    }

    /// Takes the record `id` for this process; nil while another one works on it, or when it is gone.
    func claim(_ id: String) -> TaoShareClaim? {
        guard let entry = entries().first(where: { $0.id == id }), mayTake(entry) else { return nil }
        let name = "\(id).\(owner).\(minute)"
        let url = root.appendingPathComponent(name, isDirectory: true)
        if entry.name != name, rename(root.appendingPathComponent(entry.name).path, url.path) != 0 { return nil }
        return TaoShareClaim(id: id, journal: self, minute: minute)
    }

    /// A new record with its files (plaintext in `staging`, by their names), sealed. It counts from
    /// the last step on, a rename: a folder still being filled is nobody's record.
    func create(_ record: TaoShareRecord, staging: URL) throws -> TaoShareClaim {
        let draft = root.appendingPathComponent(".new-" + record.id, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
            for file in record.files {
                try store.sealFile(staging.appendingPathComponent(file.name), to: draft.appendingPathComponent(Self.sealedName(file.name)),
                                   purpose: Self.purpose(record.id, file.name))
            }
            try seal(record).write(to: draft.appendingPathComponent(Self.recordName), options: .atomic)
            let claim = TaoShareClaim(id: record.id, journal: self, minute: minute)
            guard rename(draft.path, claim.url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            return claim
        } catch {
            try? FileManager.default.removeItem(at: draft)
            throw error
        }
    }

    /// Folders of records that were never finished being written, a day old: no record was ever there.
    func sweep() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix(".new-") {
            let url = root.appendingPathComponent(name)
            let made = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if now().timeIntervalSince(made) > 24 * 60 * 60 { try? FileManager.default.removeItem(at: url) }
        }
    }

    fileprivate func seal(_ record: TaoShareRecord) throws -> Data {
        try store.seal(JSONEncoder().encode(record), purpose: Self.purpose(record.id, Self.recordName))
    }

    static func sealedName(_ name: String) -> String { "f-" + name + "." + TaoLocalSeal.fileExtension }
    static func purpose(_ id: String, _ name: String) -> String { "share-send/\(id)/\(name)" }

    static func postChanged() {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(changedNotification as CFString), nil, nil, true)
    }
}

/// A record this process works on. Its folder carries the minute of the last sign of life, renewed
/// with every write; once another process has taken the record, every write here fails (`lost`).
nonisolated final class TaoShareClaim: @unchecked Sendable {
    let id: String
    private let journal: TaoShareJournal
    private let lock = NSLock()
    private var minute: Int

    fileprivate init(id: String, journal: TaoShareJournal, minute: Int) {
        self.id = id
        self.journal = journal
        self.minute = minute
    }

    fileprivate var url: URL { folder(minute) }

    private func folder(_ minute: Int) -> URL {
        journal.root.appendingPathComponent("\(id).\(journal.owner).\(minute)", isDirectory: true)
    }

    /// Says that this process still works on it.
    func renew() throws { try lock.withLock { try renewing() } }

    private func renewing() throws {
        let next = journal.minute
        if next != minute {
            guard rename(folder(minute).path, folder(next).path) == 0 else { throw TaoShareProblem.lost }
            minute = next
        } else if !FileManager.default.fileExists(atPath: folder(minute).path) {
            throw TaoShareProblem.lost
        }
    }

    func read() -> TaoShareRecord? {
        lock.withLock {
            guard let data = try? Data(contentsOf: folder(minute).appendingPathComponent(TaoShareJournal.recordName)),
                  let plain = try? journal.store.open(data, purpose: TaoShareJournal.purpose(id, TaoShareJournal.recordName)) else { return nil }
            return try? JSONDecoder().decode(TaoShareRecord.self, from: plain)
        }
    }

    func write(_ record: TaoShareRecord) throws {
        let sealed = try journal.seal(record)
        try lock.withLock {
            try renewing()
            // The folder is not made again: gone means taken over.
            do {
                try sealed.write(to: folder(minute).appendingPathComponent(TaoShareJournal.recordName), options: .atomic)
            } catch {
                throw FileManager.default.fileExists(atPath: folder(minute).path) ? error : TaoShareProblem.lost
            }
        }
    }

    /// The plaintext of one of its files as the file `destination`.
    func openFile(_ file: TaoShareRecord.File, to destination: URL) throws {
        let source = lock.withLock { folder(minute).appendingPathComponent(TaoShareJournal.sealedName(file.name)) }
        try journal.store.openFile(source, to: destination, purpose: TaoShareJournal.purpose(id, file.name))
    }

    /// The message is with the broker, and so are its files.
    func removeFiles() {
        lock.withLock {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder(minute).path)) ?? [] where name != TaoShareJournal.recordName {
                try? FileManager.default.removeItem(at: folder(minute).appendingPathComponent(name))
            }
        }
    }

    /// Free for whoever comes next.
    func release() {
        lock.withLock { _ = rename(folder(minute).path, journal.root.appendingPathComponent(id, isDirectory: true).path) }
    }

    func remove() {
        lock.withLock { try? FileManager.default.removeItem(at: folder(minute)) }
    }
}

// MARK: - Sending

/// The wire form of what the share sheet sends: the same keys the app writes for a message with
/// photos, videos and files (docs/protocol.md "Messages").
nonisolated struct TaoShareWireMessage: Encodable {
    struct Attachment: Encodable {
        var kind: String
        var filename: String
        var mimeType: String
        var documentType: String?
        var data = ""
        var blob: TaoEncryptedFileReference
        var poster: TaoVideoPosterPayload?
        var durationMS: Int?
        var width: Int?
        var height: Int?

        enum CodingKeys: String, CodingKey {
            case kind, filename, data, blob, poster, width, height
            case mimeType = "mime_type"
            case documentType = "document_type"
            case durationMS = "duration_ms"
        }
    }

    var version = "v1"
    var kind = "tao-silence-message"
    var text: String
    var attachments: [Attachment]
    var syncRecipientAccountID: String?
    var clientMessageID: String
    var chat: String?

    enum CodingKeys: String, CodingKey {
        case version, kind, text, attachments, chat
        case syncRecipientAccountID = "sync_recipient_account_id"
        case clientMessageID = "client_message_id"
    }

    /// The photos, then the files, as the app orders them (docs/protocol.md "Several attachments").
    init(_ record: TaoShareRecord) throws {
        text = record.caption
        attachments = try (record.files.filter { $0.kind == .image } + record.files.filter { $0.kind != .image }).map { file in
            guard let blob = file.blob else { throw TaoClientError.invalidFile }
            try blob.validate()
            return Attachment(kind: file.kind.rawValue, filename: file.name, mimeType: file.mimeType,
                              documentType: file.kind == .image ? nil : file.type, blob: blob,
                              poster: file.poster, durationMS: file.durationMS, width: file.width, height: file.height)
        }
        clientMessageID = record.clientMessageID
        chat = record.isShared ? record.chat : nil
        syncRecipientAccountID = record.isShared ? nil : record.chat
    }
}

/// Takes a record from one state to the next for one account. The extension runs all of it; the app
/// uses `post` for a record that got as far as `ready`.
nonisolated struct TaoShareSender: Sendable {
    /// Every step after which the process may be ended.
    enum Step: Equatable, Sendable {
        case checked, partUploaded, uploaded, ready, posted, accepted, selfSyncSealed, selfSynced, done
    }

    let account: TaoAccount
    let deviceID: String
    let requests: TaoSignedRequests
    let capabilities: Set<String>
    /// Called after every step (tests: ends the send there).
    var after: (@Sendable (Step) throws -> Void)?

    /// The plaintext of one part. Small on purpose: sealing holds a part in memory twice, and iOS ends
    /// an extension that grows (docs/protocol.md "Big files in parts" lets a reader take any size).
    static let partBytes = 8 * 1024 * 1024 - TaoEncryptedFileReference.overhead
    /// What one share may weigh here; more goes through the app.
    static let maxBytes = 200 * 1024 * 1024
    /// One message's attachments (`TaoAttachmentLimit.perMessage`).
    static let maxFiles = 10
    /// A longer video is not converted here.
    static let maxVideoSeconds: Double = 3 * 60

    /// Whether `body` is the broker's own refusal, not a proxy's page or a busy broker.
    static func isAnswerOfBroker(_ body: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
              let reason = object["error"] as? String else { return false }
        return !["storage error", "server busy"].contains(reason)
    }

    /// The whole send, from wherever the record stands.
    func run(_ record: inout TaoShareRecord, claim: TaoShareClaim, target: TaoShareTargets.Target, requiresSignedWeList: Bool,
             plaintext: @Sendable (TaoShareRecord.File) throws -> URL,
             progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        if !record.mayHaveBeenSent {
            try await check(target, requiresSignedWeList: requiresSignedWeList)
            try after?(.checked)
            try await upload(&record, claim: claim, plaintext: plaintext, progress: progress)
            try after?(.uploaded)
            try seal(&record, for: target)
            // Written down before it is sent: from here on only these envelopes go.
            try claim.write(record)
            try after?(.ready)
        }
        if record.state == .ready {
            try await post(&record, claim: claim)
            claim.removeFiles()
            try after?(.accepted)
        }
        if record.state == .accepted {
            try await sendSelfSync(&record, claim: claim)
            record.state = .done
            try claim.write(record)
            try after?(.done)
        }
    }

    // MARK: Before anything is sealed

    /// Whether the chat is still what the app wrote down: a person's keys, the signed list of a group.
    /// Anything else is for the app, which has the rules for a changed key and a changed list.
    func check(_ target: TaoShareTargets.Target, requiresSignedWeList: Bool) async throws {
        guard target.canWrite else { throw TaoShareProblem.needsApp }
        guard !target.keyChangePending else { throw TaoShareProblem.keyChanged }
        guard capabilities.contains("encrypted-files") else { throw TaoShareProblem.needsApp }
        switch target.kind {
        case .saved:
            break
        case .person, .bot:
            let current: AccountPublicPayload = try await get("/v1/accounts/\(target.id)")
            guard current.accountID == target.id, current.frozen != true else { throw TaoShareProblem.needsApp }
            guard let pinned = target.encryptionPublicKey, current.encryptionPublicKey == pinned,
                  target.signingPublicKey == nil || current.signingPublicKey == target.signingPublicKey else {
                throw TaoShareProblem.keyChanged
            }
        case .we:
            guard capabilities.contains(TaoWe.filesCapability) else { throw TaoShareProblem.needsApp }
            let current: TaoWeChatSignedPayload = try await get("/v1/we")
            guard current.chat.member else { throw TaoShareProblem.needsApp }
            guard target.revision != nil || !requiresSignedWeList,
                  current.document.map(TaoChatRevision.init) == target.revision else { throw TaoShareProblem.needsApp }
        case .group:
            let current: TaoGroupViewPayload = try await get("/v1/groups/\(target.id)")
            guard current.member, !current.archived, let known = target.revision,
                  TaoChatRevision(current.document) == known else { throw TaoShareProblem.needsApp }
        }
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        try await requests.signedRequest(method: "GET", path: path, body: Data(), account: account, deviceID: deviceID)
    }

    // MARK: Files

    private func upload(_ record: inout TaoShareRecord, claim: TaoShareClaim,
                        plaintext: @Sendable (TaoShareRecord.File) throws -> URL,
                        progress: @Sendable (Double) -> Void) async throws {
        let total = max(1, record.files.reduce(0) { $0 + $1.sizeBytes })
        if record.state == .prepared, !record.files.isEmpty {
            record.state = .uploading
            try claim.write(record)
        }
        for index in record.files.indices {
            while !record.files[index].isUploaded {
                try Task.checkCancellation()
                let file = record.files[index]
                let offset = file.uploadedBytes
                let key = try file.key.map { SymmetricKey(data: try Data(base64URL: $0)) } ?? SymmetricKey(size: .bits256)
                let chunk = try Self.chunk(of: plaintext(file), at: offset, size: min(Self.partBytes, file.sizeBytes - offset))
                let part = try await keepingAlive(claim) {
                    try await requests.uploadPart(chunk, key: key, recipient: record.chat, account: account, deviceID: deviceID,
                                                  raw: capabilities.contains(TaoRemoteFileTransport.rawUploadCapability)).part
                }
                record.files[index].key = key.withUnsafeBytes { Data($0) }.base64URLString()
                record.files[index].parts.append(part)
                try claim.write(record)
                progress(Double(record.files.reduce(0) { $0 + $1.uploadedBytes }) / Double(total))
                try after?(.partUploaded)
            }
        }
    }

    private static func chunk(of url: URL, at offset: Int, size: Int) throws -> Data {
        try autoreleasepool {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            guard size > 0 else { return Data() }
            guard let data = try handle.read(upToCount: size), data.count == size else { throw TaoClientError.invalidFile }
            return data
        }
    }

    /// One part may take longer than the time after which an owner counts as gone.
    private func keepingAlive<T: Sendable>(_ claim: TaoShareClaim, _ body: () async throws -> T) async throws -> T {
        let sign = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(40))
                try claim.renew()
            }
        }
        defer { sign.cancel() }
        return try await body()
    }

    // MARK: The envelopes

    private func seal(_ record: inout TaoShareRecord, for target: TaoShareTargets.Target) throws {
        var plaintext = try JSON.data(TaoShareWireMessage(record))
        switch target.kind {
        case .saved:
            record.envelopes = [try envelope(to: account.accountID, key: account.encryptionPublicKey,
                                             TaoSavedMessagesWire.plaintext(plaintext, ownAccountID: account.accountID), quiet: true)]
        case .person, .bot:
            guard let key = target.encryptionPublicKey else { throw TaoShareProblem.needsApp }
            record.sealedTo = key
            record.envelopes = [try envelope(to: target.id, key: key, plaintext, quiet: false)]
        case .we, .group:
            guard let members = target.members, members.contains(where: { $0.accountID == account.accountID }) else {
                throw TaoShareProblem.needsApp
            }
            plaintext = TaoGroupSend.plaintext(plaintext, addressedTo: record.addressedTo)
            record.heldMembers = target.heldMembers ?? []
            record.envelopes = try account.chatCopies(
                plaintext: TaoChatRevision.stamp(plaintext, with: target.revision), deviceID: deviceID, chatID: target.id,
                members: members, clock: requests.clock
            )
        }
        record.payload = plaintext
        record.state = .ready
    }

    private func envelope(to recipient: String, key: String, _ plaintext: Data, quiet: Bool) throws -> MessageEnvelopePayload {
        try account.messageEnvelope(senderDeviceID: deviceID, recipientAccountID: recipient, recipientEncryptionPublicKey: key,
                                    plaintext: plaintext, pushBehavior: quiet ? "suppress" : nil, clock: requests.clock)
    }

    /// Whom a caption in a group speaks to; nil when it is the group's bot, whose copy carries the
    /// history only the app has.
    static func addressedTo(_ caption: String, in target: TaoShareTargets.Target, ownAccountID: String) -> [String]? {
        guard target.kind == .group else { return [] }
        let candidates = (target.mentionCandidates ?? []).map {
            TaoGroupMentions.Candidate(accountID: $0.accountID, name: $0.name, isBot: $0.isBot)
        }
        let addressed = TaoGroups.addressedTo(
            sender: ownAccountID, mentioned: TaoGroupMentions.mentioned(in: caption, candidates: candidates),
            botAccountID: target.botAccountID, threadRoot: nil, replyToAuthor: nil
        )
        if let bot = target.botAccountID, addressed.contains(bot) { return nil }
        return addressed
    }

    // MARK: To the broker

    /// Sends the envelopes that are not taken yet, as they were sealed.
    func post(_ record: inout TaoShareRecord, claim: TaoShareClaim) async throws {
        if record.isShared {
            let path = record.chat == TaoWe.chatID ? "/v1/we/messages" : "/v1/groups/\(record.chat)/messages"
            let accepted = Set(record.acceptedRecipients)
            for batch in TaoWe.batches(record.envelopes.filter { !accepted.contains($0.recipientAccountID) }) {
                let answer: TaoWeSendResponsePayload = try await requests.signedJSON(
                    method: "POST", path: path, payload: TaoWeSendRequestPayload(copies: batch), account: account, deviceID: deviceID
                )
                try after?(.posted)
                for copy in answer.accepted {
                    record.acceptedRecipients.append(copy.recipientAccountID)
                    if copy.recipientAccountID == account.accountID {
                        record.transportMessageID = copy.messageID
                        record.serverSequence = copy.serverSequence
                    }
                }
                record.acceptedRecipients += TaoWe.frozenRecipients(answer)
                try claim.write(record)
                if answer.membershipChanged { throw TaoShareProblem.needsApp }
            }
        } else {
            guard let envelope = record.envelopes.first else { throw TaoClientError.invalidCiphertext }
            let answer: SendMessageResponsePayload = try await requests.signedRequest(
                method: "POST", path: record.chat == account.accountID ? "/v1/saved-messages" : "/v1/messages",
                body: try JSON.data(envelope), account: account, deviceID: deviceID
            )
            try after?(.posted)
            record.transportMessageID = answer.messageID
            record.serverSequence = answer.serverSequence
        }
        record.state = .accepted
        try claim.write(record)
    }

    /// The copy for the account's other devices; We, a group and Saved Messages bring their own.
    private func sendSelfSync(_ record: inout TaoShareRecord, claim: TaoShareClaim) async throws {
        guard !record.isShared, record.chat != account.accountID, let payload = record.payload else { return }
        if record.selfSync == nil {
            record.selfSync = try envelope(to: account.accountID, key: account.encryptionPublicKey,
                                           Self.selfSyncPlaintext(payload, serverSequence: record.serverSequence), quiet: true)
            try claim.write(record)
            try after?(.selfSyncSealed)
        }
        if let copy = record.selfSync {
            let _: SendMessageResponsePayload = try await requests.signedRequest(
                method: "POST", path: "/v1/messages", body: try JSON.data(copy), account: account, deviceID: deviceID
            )
            try after?(.selfSynced)
        }
    }

    static func selfSyncPlaintext(_ plaintext: Data, serverSequence: Int?) -> Data {
        guard let serverSequence, var object = (try? JSONSerialization.jsonObject(with: plaintext)) as? [String: Any] else { return plaintext }
        object["sync_server_sequence"] = serverSequence
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? plaintext
    }
}
