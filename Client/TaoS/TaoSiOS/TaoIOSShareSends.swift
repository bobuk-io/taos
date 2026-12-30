//
//  TaoIOSShareSends.swift
//  TaoSiOS
//
//  docs/client.md "Sharing into TaoS": the app's side of a send from the share sheet. It writes down
//  which chats the extension may send to and what iOS may suggest, and it takes over the extension's
//  journal: every record becomes a message of its chat, sent or waiting in the outbox, and one that
//  may have reached the broker goes out again only as the envelopes the extension sealed.
//

import Foundation
import SwiftUI
import UserNotifications

/// A message of the outbox whose envelopes the Share extension sealed and may have sent.
struct TaoIOSShareSend {
    var record: TaoShareRecord
    let claim: TaoShareClaim
}

/// What the model keeps for the share sheet.
@MainActor
final class TaoIOSShareSheetState {
    /// By message.
    var sends: [UUID: TaoIOSShareSend] = [:]
    var journal: TaoShareJournal?
    /// The small pictures of the chats, by the attachment they were made from.
    var avatars: [String: (source: String, picture: Data?)] = [:]
    /// When a chat was last suggested to iOS.
    var donatedAt: [String: Date] = [:]
    var recheck: Task<Void, Never>?
    var isObserving = false
}

extension TaoIOSModel {
    // MARK: The chats the extension may send to

    /// Only the newest chats carry their picture: the file is written again with every sent message.
    private static let shareAvatarCount = 50

    func writeShareTargets() {
        guard scope.shareTargets.url != nil, let targets = makeShareTargets(previous: scope.shareTargets.load()) else { return }
        scope.shareTargets.save(targets)
    }

    func makeShareTargets(previous: TaoShareTargets?) -> TaoShareTargets? {
        guard let account else { return nil }
        var targets = TaoShareTargets(
            accountID: account.accountID, accountName: spaceTitle, capabilities: serverCapabilities.sorted(),
            requiresSignedWeList: requiresSignedWeList,
            lock: .init(minInterval: TaoAppLockStorage.readInterval(),
                        isExempt: TaoAppLockPolicy.isExempt(admin: TaoAppLockStorage.readAdminExempt(),
                                                            lockAnyway: TaoAppLockStorage.readLockAnyway())),
            targets: TaoShareTargets.keepingConversations(
                contacts.compactMap { shareTarget($0, own: account) }, previous: previous?.targets ?? []
            )
        )
        // The broker has not answered yet in this run: what it could do last time still stands.
        if targets.capabilities.isEmpty, let previous, previous.accountID == account.accountID {
            targets.capabilities = previous.capabilities
            targets.requiresSignedWeList = previous.requiresSignedWeList
        }
        for index in targets.targets.indices.prefix(Self.shareAvatarCount) {
            targets.targets[index].avatar = shareAvatar(targets.targets[index].id)
        }
        return targets
    }

    /// Nil for a chat nothing may be sent to at all: blocked, frozen, technical, a group that was left
    /// or closed. Its suggestion goes with it.
    private func shareTarget(_ contact: TaoIOSContact, own account: TaoAccount) -> TaoShareTargets.Target? {
        guard canWrite(to: contact.id), !contact.isTechnical else { return nil }
        let used = messagesByContact[contact.id]?.last { $0.isOutgoing }?.timestamp
        var target = TaoShareTargets.Target(
            id: contact.id, conversation: TaoShareTargets.newConversation(), kind: .person, name: contact.displayName,
            lastUsedMS: used.map { Int($0.timeIntervalSince1970 * 1000) } ?? 0
        )
        if contact.isWe {
            guard let state = weState else { return nil }
            target.kind = .we
            target.revision = state.document.map(TaoChatRevision.init)
            let members = state.sealableMembers(signedListRequired: requiresSignedWeList)
            let trusted = trustedWeMembers(members)
            target.members = trusted.filter { !$0.isFrozen }
            target.heldMembers = members.map(\.accountID).filter { id in !trusted.contains { $0.accountID == id } }
            return target
        }
        if contact.isGroup {
            guard let record = groupRecord(contact.id) else { return nil }
            let plan = TaoGroupSend.plan(record, ownAccountID: account.accountID, sealForBot: false, accepted: [], keys: pinnedKeys(for:))
            target.kind = .group
            target.revision = TaoChatRevision(record.latest)
            target.members = plan.seal
            target.heldMembers = plan.held
            // A member without keys here is looked up by the app: until then the group is not whole.
            target.canWrite = plan.unknown.isEmpty
            target.botAccountID = record.botAccountID
            target.mentionCandidates = groupMentionCandidates(contact.id).map {
                .init(accountID: $0.accountID, name: $0.name, isBot: $0.isBot)
            }
            return target
        }
        if contact.accountID == account.accountID {
            target.kind = .saved
            target.name = String(localized: "Saved Messages")
            return target
        }
        guard !isBlocked(contact.accountID), !isFrozenContact(contact.accountID), !contact.encryptionPublicKey.isEmpty else { return nil }
        target.kind = contact.isBot ? .bot : .person
        target.keyChangePending = isSendingPausedByKeyChange(contact.id)
        target.signingPublicKey = contact.signingPublicKey
        target.encryptionPublicKey = contact.encryptionPublicKey
        return target
    }

    private func shareAvatar(_ contactID: String) -> Data? {
        guard let contact = contacts.first(where: { $0.id == contactID }) else { return nil }
        let source = (contact.avatar?.storageID ?? "") + "/" + contact.displayName
        if let known = shareSheet.avatars[contactID], known.source == source { return known.picture }
        let picture = drawnAvatar(contact, points: CGFloat(TaoShareTargets.avatarPoints))?.jpegData(compressionQuality: 0.8)
        shareSheet.avatars[contactID] = (source, picture)
        return picture
    }

    private func drawnAvatar(_ contact: TaoIOSContact, points: CGFloat) -> UIImage? {
        let renderer = ImageRenderer(content: TaoIOSContactAvatar(contact: contact, size: points, accessibilityHidden: true))
        renderer.scale = 3
        return renderer.uiImage
    }

    // MARK: Suggestions

    /// After a message the person sent was accepted; never for one that came in.
    func suggestToShareSheet(_ chatID: String, now: Date = Date()) {
        let defaults = TaoNotificationPrivacy.defaults
        guard !isHermeticLaunch, TaoShareSuggestionRules.isOn(defaults), TaoShareSuggestionRules.isExplained(defaults),
              shareSheet.donatedAt[chatID].map({ now.timeIntervalSince($0) >= TaoShareSuggestionRules.interval }) ?? true,
              let target = scope.shareTargets.load()?.target(chatID), TaoShareSuggestionRules.suggests(target),
              let contact = contacts.first(where: { $0.id == chatID }) else { return }
        shareSheet.donatedAt[chatID] = now
        // 360 px: what Apple asks for.
        scope.shareTargets.suggestions.donate(name: target.name, conversation: target.conversation, image: drawnAvatar(contact, points: 120)?.pngData())
    }

    // MARK: The journal

    /// Listens for the extension. The journal is read at start, on coming to the front and on its word.
    func observeShareSends() {
        guard !isHermeticLaunch, !shareSheet.isObserving else { return }
        shareSheet.isObserving = true
        TaoIOSShareSendsSignal.shared.add(self)
    }

    private var shareJournal: TaoShareJournal? {
        if let journal = shareSheet.journal { return journal }
        guard !isHermeticLaunch, scope.shareTargets.url != nil else { return nil }
        let journal = TaoShareJournal(scope: scope, isApp: true)
        shareSheet.journal = journal
        return journal
    }

    /// Takes every record nobody works on. One the extension still holds is looked at again when its
    /// owner would count as gone.
    func adoptShareSends() {
        guard let journal = shareJournal, let own = account?.accountID, screen == .roster, isMessageCacheReady else { return }
        journal.sweep()
        var isWaiting = false
        for id in journal.ids where !shareSheet.sends.values.contains(where: { $0.record.id == id }) {
            guard let claim = journal.claim(id) else {
                isWaiting = true
                continue
            }
            guard let record = claim.read(), record.accountID == own else {
                // Not to be read now (the key does not answer), or not this account's.
                claim.release()
                continue
            }
            adopt(record, claim: claim, own: own)
        }
        shareSheet.recheck?.cancel()
        shareSheet.recheck = isWaiting ? Task { [weak self] in
            try? await Task.sleep(for: .seconds(Double(TaoShareJournal.staleMinutes) * 60 + 5))
            guard !Task.isCancelled else { return }
            self?.adoptShareSends()
        } : nil
    }

    private func adopt(_ record: TaoShareRecord, claim: TaoShareClaim, own: String) {
        func drop() {
            claim.remove()
            Self.cancelShareReminder(record.id)
        }
        guard !deletedMessageIDs.containsAny([record.clientMessageID, record.transportMessageID], chat: record.chat) else { return drop() }
        guard contacts.contains(where: { $0.id == record.chat }) else {
            // The chat is gone. What never left the phone is offered for another one.
            if record.state == .prepared || record.state == .uploading { return returnToInbox(record, claim: claim, drop: drop) }
            if record.state != .ready { return drop() }
            return claim.release()
        }
        let known = messagesByContact[record.chat]?.first { $0.clientMessageID == record.clientMessageID }
        if let known, known.deliveryState != .pending { return drop() }

        switch record.state {
        case .prepared, .uploading:
            guard known == nil else { return drop() }
            guard let message = pendingShareMessage(record, claim: claim) else { return claim.release() }
            appendMessage(message)
            guard saveNow(record.clientMessageID) else { return claim.release() }
            drop()
            Task { [weak self] in await self?.deliverPendingMessage(messageID: message.id) }
        case .ready:
            guard let message = known ?? sentShareMessage(record, state: .pending) else { return claim.release() }
            if known == nil { appendMessage(message) }
            saveSnapshot()
            // The record stays until the broker has answered: a restart finds the envelopes again.
            shareSheet.sends[message.id] = TaoIOSShareSend(record: record, claim: claim)
            Self.cancelShareReminder(record.id)
            Task { [weak self] in await self?.deliverPendingMessage(messageID: message.id) }
        case .accepted, .done:
            if let known {
                if let transport = record.transportMessageID {
                    markMessageSent(messageID: known.id, transportMessageID: transport, serverSequence: record.serverSequence)
                }
            } else if let message = sentShareMessage(record, state: .sent) {
                appendMessage(message)
            }
            if record.state == .accepted { oweShareCopy(record, own: own) }
            if record.chat != TaoWe.chatID, record.isShared, !record.heldMembers.isEmpty,
               let message = messagesByContact[record.chat]?.first(where: { $0.clientMessageID == record.clientMessageID }) {
                groupHeldCopies[message.id.uuidString] = record.heldMembers
            }
            guard saveNow(record.clientMessageID) else { return claim.release() }
            drop()
            Task { [weak self] in await self?.flushOwedSelfSyncCopies() }
        }
    }

    /// The copy for the other devices that the extension did not get to: the envelope it sealed, else
    /// a new one — then none was ever sent.
    private func oweShareCopy(_ record: TaoShareRecord, own: String) {
        guard !record.isShared, record.chat != own, let payload = record.payload, let transport = record.transportMessageID else { return }
        guard let envelope = record.selfSync
                ?? (try? selfSyncEnvelope(TaoShareSender.selfSyncPlaintext(payload, serverSequence: record.serverSequence))) else { return }
        owedSelfSyncCopies.append(TaoOwedSelfSyncCopy(chat: record.chat, clientMessageID: record.clientMessageID,
                                                      transportMessageID: transport, envelope: envelope))
    }

    /// The record goes only when the message is on the disk.
    private func saveNow(_ clientMessageID: String) -> Bool {
        saveSnapshot()
        flushSnapshot()
        return isHermeticLaunch || savedMessagesHold(clientMessageID)
    }

    private func returnToInbox(_ record: TaoShareRecord, claim: TaoShareClaim, drop: () -> Void) {
        do {
            let staging = try TaoShareInbox.makeStagingDirectory()
            defer { try? FileManager.default.removeItem(at: staging) }
            for file in record.files { try claim.openFile(file, to: staging.appendingPathComponent(file.name)) }
            let share = try TaoShareInbox.makeDirectory()
            let manifest = TaoShareInbox.Manifest(created: Date(), files: record.files.map { .init(name: $0.name, type: $0.type) },
                                                  text: record.caption.isEmpty ? nil : record.caption)
            do {
                try TaoShareInbox.commit(manifest, id: share.id, in: share.directory, staging: staging, store: scope.store)
            } catch {
                TaoShareInbox.remove(id: share.id)
                throw error
            }
            drop()
            checkSharedInbox(preferring: share.id)
        } catch {
            claim.release()
        }
    }

    private func sentShareMessage(_ record: TaoShareRecord, state: TaoIOSMessageDeliveryState) -> TaoIOSChatMessage? {
        shareMessage(record, state: state) { file in file.blob.map { (Data(), $0) } }
    }

    /// Files that went up whole keep their descriptors; the rest is uploaded by the outbox.
    private func pendingShareMessage(_ record: TaoShareRecord, claim: TaoShareClaim) -> TaoIOSChatMessage? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TaoSShareSend-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        return shareMessage(record, state: .pending) { file in
            if let blob = file.blob { return (Data(), blob) }
            let url = folder.appendingPathComponent(file.name)
            guard (try? claim.openFile(file, to: url)) != nil, let data = try? Data(contentsOf: url) else { return nil }
            return (data, nil)
        }
    }

    // MARK: The outbox

    /// Whether the broker may hold a message of the outbox that the extension sent.
    func mayHaveBeenSentFromShareSheet(_ messageID: UUID) -> Bool { shareSheet.sends[messageID] != nil }

    /// `TaoSharedMessagingEngineModel`: the direct message `messageID` as the extension sealed it. Nil
    /// when it is an ordinary one, or becomes one: the contact has another key now, or the broker does
    /// not want this envelope.
    func resendSealedMessage(_ messageID: UUID, to contact: TaoIOSContact) async throws -> (plaintext: Data, response: SendMessageResponsePayload)? {
        guard let send = shareSheet.sends[messageID], !send.record.isShared else { return nil }
        guard let envelope = send.record.envelopes.first, let plaintext = send.record.payload,
              contact.accountID == account?.accountID || send.record.sealedTo == contact.encryptionPublicKey else {
            finishSealedMessage(messageID)
            return nil
        }
        do {
            let response: SendMessageResponsePayload = try await signedRequest(
                method: "POST", path: contact.accountID == account?.accountID ? "/v1/saved-messages" : "/v1/messages", body: try JSON.data(envelope)
            )
            return (plaintext, response)
        } catch where Self.isRefusalOfOneMessage(error) {
            finishSealedMessage(messageID)
            return nil
        }
    }

    /// The same for We and a group. True when every copy is with the broker and the message is marked;
    /// false when the ordinary way goes on, for the members who have none yet.
    func resendSealedCopies(_ messageID: UUID) async throws -> Bool {
        guard var send = shareSheet.sends[messageID], send.record.isShared else { return false }
        let path = send.record.chat == TaoWe.chatID ? "/v1/we/messages" : "/v1/groups/\(send.record.chat)/messages"
        let accepted = Set(send.record.acceptedRecipients)
        do {
            for batch in TaoWe.batches(send.record.envelopes.filter { !accepted.contains($0.recipientAccountID) }) {
                try Task.checkCancellation()
                let answer: TaoWeSendResponsePayload = try await signedJSON(method: "POST", path: path, payload: TaoWeSendRequestPayload(copies: batch))
                for copy in answer.accepted {
                    send.record.acceptedRecipients.append(copy.recipientAccountID)
                    if copy.recipientAccountID == account?.accountID {
                        send.record.transportMessageID = copy.messageID
                        send.record.serverSequence = copy.serverSequence
                    }
                }
                send.record.acceptedRecipients += TaoWe.frozenRecipients(answer)
                shareSheet.sends[messageID] = send
                try? send.claim.write(send.record)
                if answer.membershipChanged {
                    weAcceptedRecipients[messageID] = Set(send.record.acceptedRecipients)
                    finishSealedMessage(messageID)
                    return false
                }
            }
        } catch where Self.isRefusalOfOneMessage(error) {
            weAcceptedRecipients[messageID] = Set(send.record.acceptedRecipients)
            finishSealedMessage(messageID)
            return false
        }
        if send.record.chat != TaoWe.chatID, !send.record.heldMembers.isEmpty { groupHeldCopies[messageID.uuidString] = send.record.heldMembers }
        if message(withID: messageID) != nil {
            markMessageSent(messageID: messageID, transportMessageID: send.record.transportMessageID ?? send.record.clientMessageID,
                            serverSequence: send.record.serverSequence)
        }
        finishSealedMessage(messageID)
        return true
    }

    /// The journal's part is over: the message is sent, deleted, or an ordinary one now.
    func finishSealedMessage(_ messageID: UUID) {
        guard let send = shareSheet.sends.removeValue(forKey: messageID) else { return }
        flushSnapshot()
        send.claim.remove()
    }

    static func cancelShareReminder(_ recordID: String) {
        let id = TaoShareReminder.identifier(recordID)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
    }
}

/// The Darwin notification the extension posts, for every space of the app.
@MainActor
final class TaoIOSShareSendsSignal {
    static let shared = TaoIOSShareSendsSignal()
    private var models: [WeakModel] = []

    private struct WeakModel { weak var model: TaoIOSModel? }

    func add(_ model: TaoIOSModel) {
        if models.isEmpty {
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), nil,
                { _, _, _, _, _ in Task { @MainActor in TaoIOSShareSendsSignal.shared.deliver() } },
                TaoShareJournal.changedNotification as CFString, nil, .deliverImmediately
            )
        }
        models.removeAll { $0.model == nil }
        models.append(WeakModel(model: model))
    }

    private func deliver() { for entry in models { entry.model?.adoptShareSends() } }
}

/// Settings › Privacy & Security › Show Chats in the Share Sheet. Off takes everything back.
struct TaoIOSShareSuggestionsToggle: View {
    @AppStorage(TaoShareSuggestionRules.switchKey, store: TaoNotificationPrivacy.defaults)
    private var isOn = true
    @Environment(\.taoScope) private var scope

    static var title: String { String(localized: "Show Chats in the Share Sheet", comment: "Settings toggle: chats suggested in the iOS share sheet") }
    static var footer: String {
        String(localized: "iOS gets the names and pictures of the chats you write to, never the messages. Turning this off deletes them.",
               comment: "Footer of Show Chats in the Share Sheet; also shown once at the first start")
    }

    var body: some View {
        Toggle(Self.title, isOn: $isOn)
            .onChange(of: isOn) { _, on in
                TaoShareSuggestionRules.setExplained(TaoNotificationPrivacy.defaults)
                if !on { scope.shareTargets.suggestions.deleteAll() }
            }
    }
}

/// The words of the switch, once, at the first start that has it: iOS is told nothing before.
struct TaoIOSShareSuggestionsNotice: ViewModifier {
    let model: TaoIOSModel
    @State private var isShown = false

    func body(content: Content) -> some View {
        content
            .task(id: isReady) {
                guard isReady else { return }
                #if DEBUG
                if model.isHermeticLaunch {
                    isShown = UserDefaults.standard.string(forKey: "TaoSDemoStage") == "shareNotice"
                    return
                }
                #endif
                isShown = !model.isHermeticLaunch && !TaoShareSuggestionRules.isExplained(TaoNotificationPrivacy.defaults)
            }
            .alert(TaoIOSShareSuggestionsToggle.title, isPresented: $isShown) {
                Button(String(localized: "OK", comment: "The one-time words about the share sheet: keep it on")) { decide(true) }
                Button(String(localized: "Turn Off", comment: "The one-time words about the share sheet: switch it off"), role: .cancel) { decide(false) }
            } message: {
                Text(TaoIOSShareSuggestionsToggle.footer)
            }
    }

    private var isReady: Bool {
        model.screen == .roster && model.account != nil && model.frozenNotice == nil && !TaoIOSAppLock.shared.isLocked
    }

    private func decide(_ on: Bool) {
        guard !model.isHermeticLaunch else { return }
        let defaults = TaoNotificationPrivacy.defaults
        TaoShareSuggestionRules.setExplained(defaults)
        if !on { defaults.set(false, forKey: TaoShareSuggestionRules.switchKey) }
    }
}
