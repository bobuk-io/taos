//
//  TaoSharedMessagingEngine.swift
//  TaoS
//
//  Shared non-UI messaging engine compiled into both macOS (`TaoClientModel`) and
//  iOS (`TaoIOSModel`):
//  - History hydration & replay (`loadHistoryIfNeeded`, `replayHistory`)
//  - Inbox polling, verification, decryption, routing, ACKs & read receipts (`pollInboxOnce`,
//    `pollInboxOnceSingleFlight`, `pollInboxOnceRecoveringRegistration`)
//  - Outbox pending message delivery (`deliverPendingMessage`, `retryPendingMessages`; the schedule is
//    `TaoOutbox`, TaoSharedOutbox.swift)
//  - Direct-message read receipts & control payload builders
//  - Account deletion & registration check (`deleteAccount`, `accountIsOnServer`)
//  - Delegated self-sync (`setSelfSyncDelegation`, `sendSelfSyncDelegation`, `applySelfSyncDelegation`)
//  - Contact requests (`acceptContactRequest`, `declineContactRequest`, `addPerson`, etc.)
//

import Foundation

@MainActor
protocol TaoSharedMessagingEngineModel: TaoSharedGroupsAndWeModel, TaoSharedCallModel, TaoFileVaultHost, TaoSystemFeedHost, TaoOutboxHost
where ContactRequest.Contact == Contact {
    var account: TaoAccount? { get set }
    var savedClientSession: TaoSavedClientSession? { get }
    /// The retained history is in the chats (or was cleared here): nothing is left to load.
    var didLoadHistory: Bool { get set }
    var historyLoad: TaoHistoryLoadState { get }
    var outbox: TaoOutbox { get }
    var isReplayingHistory: Bool { get set }
    var replayedMessagesByContact: [String: [Message]]? { get set }
    var pendingMessageIDsInFlight: Set<UUID> { get set }
    /// Kept in the snapshot, like the pending messages.
    var owedSelfSyncCopies: [TaoOwedSelfSyncCopy] { get set }
    var owedSelfSyncCopyIDsInFlight: Set<String> { get set }
    var deletedMessageIDs: TaoDeletedMessageIDs { get }
    var latestInboxReadStateRevision: Int? { get set }
    var contactRequests: [ContactRequest] { get set }
    var contactRequestsGeneration: Int { get set }
    var isRefreshingContactRequests: Bool { get set }
    var lastContactRequestsRefresh: Date { get set }
    var isContactRequestsSyncPaused: Bool { get }
    var isAppActive: Bool { get }
    var selfSyncDelegateIDs: Set<String> { get set }
    var pendingSelfSyncDelegateIDs: Set<String> { get set }

    func validateSavedClientSession(_ session: TaoSavedClientSession) throws
    func ensureSavedMessagesContact()
    func contactForPerson(accountID: String) async throws -> Contact
    func makeContactRequest(contact: Contact) -> ContactRequest
    func clearPendingSnapshotMessagesAfterHistoryLoad()
    func hydrateCachedMessagesIfNeeded() async
    /// docs/client.md "Sharing into TaoS" (iPhone): a message whose envelopes the Share extension
    /// sealed goes out as those. Nil and false: an ordinary message.
    func resendSealedMessage(_ messageID: UUID, to contact: Contact) async throws -> (plaintext: Data, response: SendMessageResponsePayload)?
    func resendSealedCopies(_ messageID: UUID) async throws -> Bool
    func finishSealedMessage(_ messageID: UUID)
    func ingestHistoryEnvelope(
        _ envelope: MessageEnvelopePayload,
        opened: TaoOpenedEnvelope,
        ownAccountID: String,
        sortSequence: Int?
    )
    func applyTombstone(_ envelope: MessageEnvelopePayload, plaintext: Data, ownAccountID: String)
    func processDirectInboxMessage(
        envelope: MessageEnvelopePayload,
        plaintext: Data,
        probe: TaoPlaintextProbe,
        isSelfSync: Bool,
        actorAccountID: String,
        ownAccountID: String,
        session: TaoSavedClientSession
    ) async throws -> (received: Bool, readReceipt: (contactID: String, clientMessageID: String)?)

    /// docs/client.md "Reply and Mark as Read in a notification": how this device posts the notices.
    var actionNotices: TaoActionNotices { get set }
    /// A plain text through the ordinary send path; the pending row's `clientMessageID`, nil when it
    /// was refused.
    func sendPlainMessage(_ text: String, to contact: Contact) -> String?
    /// Adds `text` to the chat's unsent draft, which is saved at once.
    func appendToDraft(_ text: String, for contactID: String)

    func handlePendingMessageInHermeticOrDemo(_ message: Message) -> Bool
    func requestSubscriptionForSend(contact: Contact, bundleCode: String?) async throws -> String?
    func sendIAMBeforeDirectSendIfNeeded(to contact: Contact) async throws
    func encodeDirectPendingMessagePlaintext(_ message: Message, to contact: Contact) throws -> Data
    func encodeSelfSyncPlaintext(_ plaintext: Data, serverSequence: Int?) throws -> Data
    func pollInboxAfterDirectSend() async
    func didFinishAcceptingContactRequest(_ contactID: String)
    func upsertContactForPerson(_ contact: Contact)
    func upsertRosterEntryForPerson(_ contact: Contact) async
    func syncRosterFromServerForPerson() async
    /// The roster again before a history load is retried; false when the broker did not answer.
    func syncRosterBeforeHistoryRetry() async -> Bool
}

extension TaoSharedMessagingEngineModel {
    func resendSealedMessage(_ messageID: UUID, to contact: Contact) async throws -> (plaintext: Data, response: SendMessageResponsePayload)? { nil }
    func resendSealedCopies(_ messageID: UUID) async throws -> Bool { false }
    func finishSealedMessage(_ messageID: UUID) {}

    func sendIAMBeforeDirectSendIfNeeded(to contact: Contact) async throws {}

    func fileVaultLeavingIfDeleted<T>(_ request: @escaping () async throws -> T) async throws -> T {
        try await leavingIfDeleted(request)
    }

    // MARK: - Control payload builders & transport helpers

    /// A sender lookup that will fail the same way every time: the broker holds no such account.
    static func isPermanentSenderLookupFailure(_ error: Error) -> Bool {
        guard case TaoClientError.server(let body) = error else { return false }
        return body.contains("account not found")
    }

    static func isMissingRegistrationError(_ message: String) -> Bool {
        message.contains("account not found") || message.contains("device not found")
    }

    static func nextReconnectDelay(_ delay: TimeInterval) -> TimeInterval {
        min(max(delay * 2, 1.0), 30.0)
    }

    func reactionPlaintext(
        target: String,
        emoji: String,
        add: Bool,
        at reactedAt: Int? = nil,
        syncRecipientAccountID: String? = nil,
        chat: String? = nil
    ) throws -> Data {
        // `reacted_at` places it among the reactions to the message (docs/protocol.md): the
        // time the user reacted, which the local mark was keyed with too.
        try JSON.data(
            TaoReactionPayload(
                version: "v1",
                kind: "tao-silence-reaction",
                targetClientMessageID: target,
                emoji: emoji,
                action: add ? "add" : "remove",
                syncRecipientAccountID: syncRecipientAccountID,
                chat: chat,
                reactedAt: reactedAt ?? scope.clock.sentAtNow()
            )
        )
    }

    func editPlaintext(
        target: String,
        text: String,
        at editedAt: Int? = nil,
        syncRecipientAccountID: String? = nil,
        chat: String? = nil
    ) throws -> Data {
        try JSON.data(
            TaoEditPayload(
                version: "v1",
                kind: "tao-silence-edit",
                targetClientMessageID: target,
                text: text,
                syncRecipientAccountID: syncRecipientAccountID,
                chat: chat,
                editedAt: editedAt ?? scope.clock.sentAtNow()
            )
        )
    }

    /// The `tao-silence-delete` tombstone (docs/protocol.md "Deleting Messages").
    static func deletePlaintext(
        targets: [String],
        deletedAt: Int,
        syncRecipientAccountID: String? = nil,
        chat: String? = nil
    ) throws -> Data {
        try JSON.data(TaoDeletePayload(
            targetClientMessageIDs: targets,
            deletedAt: deletedAt,
            chat: chat,
            syncRecipientAccountID: syncRecipientAccountID
        ))
    }

    static func readReceiptPlaintext(_ ids: [String]) throws -> Data {
        try JSON.data(
            TaoReadPayload(
                version: "v1",
                kind: "tao-silence-read",
                clientMessageIDs: ids
            )
        )
    }

    static func secretResponsePlaintext(requestID: String, text: String) throws -> Data {
        try JSON.data(
            TaoSecretResponsePayload(
                version: "v1",
                kind: "tao-silence-secret-response",
                requestID: requestID,
                text: text
            )
        )
    }

    // MARK: - Durable history hydration & replay

    /// Hydrates locally-missing messages from the server's durable history, once per launch when it
    /// succeeds. A second caller joins the load that is running; a failed one is tried again by the
    /// inbox loop (`retryHistoryIfDue`).
    func loadHistoryIfNeeded() async {
        ensureSavedMessagesContact()
        guard !didLoadHistory, account != nil, let session = savedClientSession else { return }
        await historyLoad.run(session) { [weak self] in
            await self?.loadHistory(session) ?? false
        }.value
    }

    /// The inbox loop's share, once per round and without waiting: a history load that failed, or that
    /// the startup sync never reached, is tried again after its pause — at once when the connection
    /// is back. The roster, We and the groups come first, as at startup: the replay skips the chats
    /// it does not know, and those messages would then be missing until the next launch.
    func retryHistoryIfDue(connectionReturned: Bool) {
        guard !didLoadHistory else { return }
        if connectionReturned { historyLoad.connectionReturned() }
        historyLoad.retryIfDue { [weak self] in
            guard let self, let session = self.savedClientSession else { return }
            guard await self.syncRosterBeforeHistoryRetry() else {
                if !Task.isCancelled { self.historyLoad.noteFailure() }
                return
            }
            do {
                await self.refreshWe()
                try await self.loadGroups()
                try self.validateSavedClientSession(session)
            } catch {
                if !Task.isCancelled { self.historyLoad.noteFailure() }
                return
            }
            await self.loadHistoryIfNeeded()
        }
    }

    /// The startup sync failed before (or in) its history step: the inbox loop loads it.
    func noteStartupSyncFailed() {
        guard !Task.isCancelled, !didLoadHistory, historyLoad.backoff == nil else { return }
        historyLoad.noteFailure()
    }

    /// Everything the messaging engine has running for the account in use stops: a freeze, a wipe, a
    /// rotation that left this device out, a deleted account or a switch to another one.
    func stopMessagingWork() {
        outbox.stop()
        historyLoad.stop()
    }

    /// One load, every page of it. True when the history is in the chats.
    private func loadHistory(_ session: TaoSavedClientSession) async -> Bool {
        prepareAccountSettings(session.accountID)
        do {
            var replayItems: [TaoHistoryReplayItem] = []
            var before: Int?
            var beforeSequence: Int? = Int.max
            while true {
                var query = "?limit=500"
                if let beforeSequence {
                    query += "&before_sequence=\(beforeSequence)"
                } else if let before {
                    query += "&before=\(before)"
                }
                let response: HistoryResponsePayload = try await signedRequest(
                    method: "GET",
                    path: "/v1/history/\(deviceID)",
                    body: Data(),
                    query: query
                )
                try validateSavedClientSession(session)
                replayItems.append(
                    contentsOf: taoHistoryReplayItems(
                        messages: response.messages,
                        serverSequences: response.serverSequences
                    )
                )
                guard response.hasMore else {
                    break
                }
                if let nextBeforeSequence = response.nextBeforeSequence {
                    beforeSequence = nextBeforeSequence
                    before = nil
                } else if let oldest = response.messages.map({ taoTimestampMillis($0.sentAt) }).min() {
                    beforeSequence = nil
                    before = oldest
                } else {
                    break
                }
            }
            // New servers expose acceptance sequence so replay is causal even when sender clocks
            // differ. Older servers only expose newest-first envelopes, so keep the legacy reverse.
            let orderedReplayItems = taoHistoryReplayOrder(
                replayItems,
                fallbackOrder: .newestFirst
            )
            // Re-read `self.account` after network calls: a 401 key_rotated retry may have installed
            // reissued keys in `self.account`.
            try validateSavedClientSession(session)
            guard let currentAccount = self.account else { throw TaoClientError.missingAccount }
            try await replayHistory(orderedReplayItems, account: currentAccount, session: session)
            didLoadHistory = true
            scope.settings.markHistoryRead()
            clearPendingSnapshotMessagesAfterHistoryLoad()
            saveSnapshot()
            return true
        } catch {
            // The inbox and the live path still deliver everything else, and what this device has
            // cached shows meanwhile. A cancelled load leaves the chats of whatever came after alone.
            if !Task.isCancelled { await hydrateCachedMessagesIfNeeded() }
            return false
        }
    }

    /// Applies a launch's retained history, in broker order. Every envelope is opened off the main
    /// actor first (`TaoHistoryDecryption`); throws when the account or the server changed meanwhile.
    func replayHistory(
        _ items: [TaoHistoryReplayItem],
        account: TaoAccount,
        session: TaoSavedClientSession
    ) async throws {
        let signingKeys = await self.signingKeys(for: items.map(\.envelope))
        try validateSavedClientSession(session)
        let currentAccount = self.account ?? account
        var opened = await TaoHistoryDecryption.open(
            items.map(\.envelope), account: currentAccount, signingKeys: signingKeys, chains: scope.keyChains
        )
        var lookups: [String: TaoSignerLookup] = [:]
        for (index, item) in items.enumerated() {
            guard let outcome = opened[index]?.verification, !dropsAsBlocked(item.envelope),
                  TaoEnvelopeVerification.mayBeNewerKey(
                    item.envelope, outcome: outcome, ownAccountID: currentAccount.accountID, fromHistory: true
                  ) else { continue }
            opened[index]?.verification = await checkIncoming(
                item.envelope, signingPublicKey: signingKeys[TaoEnvelopeVerification.signerAccountID(item.envelope)],
                fromHistory: true, lookups: &lookups
            )
        }
        try validateSavedClientSession(session)
        // docs/client.md "Delegated Self-Sync": the account's own settings first, so a delegation
        // recorded anywhere in the history counts for the delegated copies around it. The merge does
        // not depend on order, so applying them again in the pass below changes nothing.
        for (item, opened) in zip(items, opened) {
            guard let opened, case .verified = opened.verification, item.envelope.delegatedBy == nil,
                  opened.probe.v1Kind == TaoAccountSettingsRules.kind else { continue }
            _ = noteLinkPreviewEnvelope(item.envelope, plaintext: opened.plaintext, probe: opened.probe,
                                        ownAccountID: currentAccount.accountID)
        }
        // One pass with no suspension, into a copy of the chats published once.
        isReplayingHistory = true
        replayedMessagesByContact = messagesByContact
        for (item, opened) in zip(items, opened) {
            guard let opened else { continue }
            guard noteVerification(of: item.envelope, outcome: opened.verification) == .take else { continue }
            ingestHistoryEnvelope(
                item.envelope,
                opened: opened,
                ownAccountID: currentAccount.accountID,
                sortSequence: item.serverSequence
            )
        }
        if let replayed = replayedMessagesByContact {
            replayedMessagesByContact = nil
            messagesByContact = replayed
        }
        isReplayingHistory = false
    }

    // MARK: - Inbox polling

    func pollInboxOnce() async throws -> Int {
        ensureSavedMessagesContact()
        guard account != nil, let session = savedClientSession else { return 0 }

        let inbox: InboxResponsePayload = try await signedRequest(
            method: "GET",
            path: "/v1/inbox/\(deviceID)",
            body: Data()
        )
        // docs/protocol.md "Calls": every poll says which calls ring or talk.
        calls.apply(inbox.calls ?? [])
        latestInboxReadStateRevision = inbox.readStateRevision
        noteInboxGroupsRevision(inbox.groupsRevision)
        // docs/client.md "System messages": the account's newest system message id.
        noteInboxSystemRevision(inbox.systemRevision)
        // docs/client.md "Muted chats": before the messages, which a muted chat takes silently.
        await syncMutes(inboxRevision: inbox.mutesRevision)
        // docs/client.md "Key rotation": the admin erased or removed a device of this account.
        if inbox.keyRotationDue == true { reissueKeysWhenDue() }

        var acked: [String] = []
        var received = 0
        var readReceiptsByContact: [String: [String]] = [:]
        var lookups: [String: TaoSignerLookup] = [:]
        try validateSavedClientSession(session)

        for item in inbox.messages {
            try validateSavedClientSession(session)
            // docs/client.md "Blocking and reporting": a direct envelope from a blocked signer is
            // acked and dropped before anything is looked up or opened.
            if dropsAsBlocked(item.envelope) {
                _ = verifyIncoming(item.envelope, signingPublicKey: nil)
                acked.append(item.envelope.messageID)
                continue
            }
            // docs/client.md "Message authenticity": the signature, under the signer's key, first.
            let signer = TaoEnvelopeVerification.signerAccountID(item.envelope)
            // A sender or signer that is not an account id never will be one: acked and dropped
            // before it goes into a request path.
            guard TaoAccountPath.isWireAccountID(signer), TaoAccountPath.isWireAccountID(item.envelope.senderAccountID) else {
                status = "Dropped message \(item.envelope.messageID): its sender is not an account id."
                acked.append(item.envelope.messageID)
                continue
            }
            let signingKey = await signingKey(for: signer)
            try validateSavedClientSession(session)
            let outcome = await checkIncoming(item.envelope, signingPublicKey: signingKey, lookups: &lookups)
            try validateSavedClientSession(session)
            switch noteVerification(of: item.envelope, outcome: outcome) {
            case .take:
                break
            case .dropAcked:
                acked.append(item.envelope.messageID)
                continue
            case .retryLater:
                continue
            }
            // Re-read `self.account` after network calls: a 401 key_rotated retry may have updated
            // this device's keys, and decrypting with the stale old account would permanently drop
            // valid messages.
            guard let currentAccount = self.account else { throw TaoClientError.missingAccount }
            // An envelope that does not open with this account's key never will: it is acked and
            // dropped, like one from a delegate aimed at the wrong chat. Left in the inbox it
            // would come back with every poll and, thrown here, stop every envelope behind it —
            // one bad ciphertext from any contact (or the broker) and nothing arrived any more.
            guard let plaintext = try? currentAccount.decrypt(envelope: item.envelope) else {
                status = "Dropped a message from \(item.envelope.senderAccountID) that does not open."
                acked.append(item.envelope.messageID)
                continue
            }
            if taoIsFileGrant(plaintext) { acked.append(item.envelope.messageID); continue }
            // A delegate's copy aimed anywhere but its own chat: acked, so the inbox moves on, and
            // dropped (docs/protocol.md "Delegated Self-Sync").
            guard TaoDelegatedSelfSync.accepts(item.envelope, plaintext: plaintext, ownAccountID: currentAccount.accountID,
                                               delegates: scope.settings.selfSyncDelegates) else {
                acked.append(item.envelope.messageID)
                continue
            }
            // A tombstone (docs/client.md "Deleting Messages") finds its own chat, We and groups included.
            let probe = TaoPlaintextProbe(plaintext)
            if probe.v1Kind == TaoMessageDeletion.kind {
                applyTombstone(item.envelope, plaintext: plaintext, ownAccountID: currentAccount.accountID)
                acked.append(item.envelope.messageID)
                continue
            }
            // We (docs/client.md "We") and groups ("Groups"): the broker's chat and the payload's must agree.
            switch TaoChatRoute.of(envelopeChatID: item.envelope.chatID, payloadChat: probe.chat) {
            case .drop:
                acked.append(item.envelope.messageID)
                continue
            case .we:
                if ingestWeCopy(item.envelope, plaintext: plaintext, probe: probe, ownAccountID: currentAccount.accountID,
                                fromHistory: false) {
                    received += 1
                }
                acked.append(item.envelope.messageID)
                continue
            case .group(let groupID):
                var outcome = ingestGroupCopy(item.envelope, plaintext: plaintext, probe: probe, groupID: groupID,
                                              ownAccountID: currentAccount.accountID, fromHistory: false)
                if outcome == .unknownGroup {
                    // A group this device does not know yet: read the groups once, then decide.
                    try? await loadGroups()
                    try validateSavedClientSession(session)
                    outcome = ingestGroupCopy(item.envelope, plaintext: plaintext, probe: probe, groupID: groupID,
                                              ownAccountID: currentAccount.accountID, fromHistory: false)
                }
                if outcome == .taken { received += 1 }
                acked.append(item.envelope.messageID)
                continue
            case .direct:
                break
            }
            if noteLinkPreviewEnvelope(item.envelope, plaintext: plaintext, probe: probe, ownAccountID: currentAccount.accountID) {
                acked.append(item.envelope.messageID)
                continue
            }
            let isSelfSync = item.envelope.senderAccountID == currentAccount.accountID
                && item.envelope.recipientAccountID == currentAccount.accountID
            let actorAccountID = isSelfSync ? currentAccount.accountID : item.envelope.senderAccountID

            let directResult: (received: Bool, readReceipt: (contactID: String, clientMessageID: String)?)
            do {
                directResult = try await processDirectInboxMessage(
                    envelope: item.envelope,
                    plaintext: plaintext,
                    probe: probe,
                    isSelfSync: isSelfSync,
                    actorAccountID: actorAccountID,
                    ownAccountID: currentAccount.accountID,
                    session: session
                )
            } catch where Self.isPermanentSenderLookupFailure(error) {
                // A sender the broker no longer knows (deleted, or never there) will not be
                // found on the next poll either. Thrown, it would leave this envelope — and every
                // one behind it — in the inbox for good; acked and dropped, the inbox moves on. The
                // same words for this account's own registration go back up, to register again.
                guard await accountIsOnServer() else { throw error }
                try validateSavedClientSession(session)
                status = "Dropped message \(item.envelope.messageID) from \(shortAccount(item.envelope.senderAccountID)): the server does not know that account."
                acked.append(item.envelope.messageID)
                continue
            }
            if let receipt = directResult.readReceipt {
                readReceiptsByContact[receipt.contactID, default: []].append(receipt.clientMessageID)
            }
            acked.append(item.envelope.messageID)
            if directResult.received { received += 1 }
        }

        try validateSavedClientSession(session)
        if !acked.isEmpty {
            let request = AckRequestPayload(messageIDs: acked)
            let _: AckResponsePayload = try await signedJSON(
                method: "POST",
                path: "/v1/inbox/\(deviceID)/ack",
                payload: request
            )
        }

        for (contactID, clientMessageIDs) in readReceiptsByContact {
            try validateSavedClientSession(session)
            await sendReadReceipts(contactID: contactID, clientMessageIDs: clientMessageIDs)
        }

        await scope.settings.flush()
        return received
    }

    /// One inbox poll at a time.
    func pollInboxOnceSingleFlight() async throws -> Int {
        if let existing = inboxPollTask {
            return try await existing.value
        }
        let task = Task<Int, any Error> { [weak self] in
            guard let self else { return 0 }
            return try await self.pollInboxOnceRecoveringRegistration()
        }
        inboxPollTask = task
        defer { inboxPollTask = nil }
        return try await task.value
    }

    func pollInboxOnceRecoveringRegistration() async throws -> Int {
        do {
            return try await pollInboxOnce()
        } catch TaoClientError.server(let message) where Self.isMissingRegistrationError(message) {
            try await ensureServerReady()
            return try await pollInboxOnce()
        }
    }

    // MARK: - Outbox & read receipts

    /// What the person just sent: its chat's lane takes it at once, behind the chat's earlier pending
    /// messages, and this returns when the lane is done.
    func deliverPendingMessage(messageID: UUID) async {
        guard let message = message(withID: messageID), message.deliveryState == .pending else { return }
        if handlePendingMessageInHermeticOrDemo(message) { return }
        await outbox.send(chat: message.contactID)?.value
    }

    /// Everything pending whose pause is over, deletions included. Returns at once: the inbox loop
    /// calls it, and receiving never waits for a send.
    func retryPendingMessages() {
        outbox.retryDue()
    }

    var isOutboxOpen: Bool {
        account != nil && frozenNotice == nil && keysLeftOutNotice == nil && deviceKeyBoundNotice == nil
    }

    var outboxChatIDs: [String] {
        messagesByContact.compactMap { chatID, rows in
            rows.contains { $0.isOutgoing && $0.deliveryState == .pending } ? chatID : nil
        }
    }

    func outboxMessageIDs(inChat chatID: String) -> [UUID] {
        (messagesByContact[chatID] ?? []).filter { $0.isOutgoing && $0.deliveryState == .pending }.map(\.id)
    }

    func outboxDidSend() {
        Task { [weak self] in await self?.pollInboxAfterDirectSend() }
    }

    /// One attempt at one pending message; only its chat's lane calls it (`TaoOutbox`).
    func attemptDelivery(messageID: UUID) async -> TaoDeliveryOutcome {
        guard let message = message(withID: messageID), message.deliveryState == .pending else { return .finished }
        guard !pendingMessageIDsInFlight.contains(messageID) else { return .refused }
        guard let owner = account?.accountID,
              let contact = contacts.first(where: { $0.id == message.contactID }) else { return .refused }

        pendingMessageIDsInFlight.insert(messageID)
        defer { pendingMessageIDsInFlight.remove(messageID) }
        do {
            try await ensureServerReady()
            try validateOutboxOwner(owner)
        } catch {
            _ = noteDeliveryFailure(error, owner: owner)
            return .unreachable
        }
        if contact.isSharedChat {
            // The copies a share sheet sealed go before any new ones.
            do {
                if try await resendSealedCopies(messageID) { return .finished }
                try validateOutboxOwner(owner)
            } catch {
                return noteDeliveryFailure(error, owner: owner)
            }
        }
        if contact.isWe {
            return await deliverPendingWeMessage(messageID: messageID, owner: owner)
        }
        if contact.isGroup {
            return await deliverPendingGroupMessage(messageID: messageID, groupID: contact.id, owner: owner)
        }

        do {
            let sealed = try await resendSealedMessage(messageID, to: contact)
            try validateOutboxOwner(owner)
            if sealed == nil { _ = try await requestSubscriptionForSend(contact: contact, bundleCode: nil) }
            try validateOutboxOwner(owner)
            if sealed == nil {
                try await sendIAMBeforeDirectSendIfNeeded(to: contact)
                try await preparePendingMessageBeforeSharedDelivery(messageID: messageID, recipient: contact.accountID)
            }
            try validateOutboxOwner(owner)
            guard let currentMessage = self.message(withID: messageID) else { return .finished }
            // The upload may have taken minutes: the contact's keys and name are the ones held now.
            guard let contact = contacts.first(where: { $0.id == message.contactID }) else { return .refused }
            let builtPlaintext = try sealed?.plaintext ?? encodeDirectPendingMessagePlaintext(currentMessage, to: contact)
            // docs/protocol.md "Link Previews": ✕ on the composer's strip.
            let plaintext = scope.settings.allowsPreview(messageIDs: [currentMessage.clientMessageID])
                ? builtPlaintext : TaoLinkPreviewPayload.withoutPreview(builtPlaintext)
            let grantSession = savedClientSession
            let response: SendMessageResponsePayload
            if let sealed { response = sealed.response } else { response = try await sendMessage(plaintext, to: contact) }
            // Deleted while it was going out (`deleteMessage`): the tombstone covers it, and no
            // device needs a copy of it any more. Also when the account was switched meanwhile: the
            // chats are another account's. An accepted message is marked even when the lane was
            // stopped, or it would go again.
            guard account?.accountID == owner, self.message(withID: messageID) != nil else { return .finished }
            // Owed from the moment the message counts as sent, and saved with it: whatever ends the
            // lane now, the other devices still get their copy.
            let copyID = contact.accountID == owner ? nil : oweSelfSyncCopy(
                of: plaintext, chat: contact.id, clientMessageID: currentMessage.clientMessageID, response: response
            )
            markMessageSent(
                messageID: messageID,
                transportMessageID: response.messageID,
                serverSequence: response.serverSequence
            )
            if sealed != nil { finishSealedMessage(messageID) }
            if let grantSession, savedClientSession == grantSession, contact.accountID == grantSession.accountID {
                let source = currentMessage.clientMessageID ?? response.messageID
                let candidates = fileVaultCandidates.filter { $0.sourceMessageID == source }
                Task { await fileVault.noteSaved(candidates, host: self, expected: grantSession) }
            }
            do {
                if let copyID { try await sendOwedSelfSyncCopy(copyID) }
                status = String(localized: "Sent.", comment: "Status line")
            } catch {
                if !Task.isCancelled { status = String(localized: "Sent. Device sync failed: \(error.localizedDescription)", comment: "Status line; the last argument is the reason") }
            }
            return .finished
        } catch TaoClientError.blocked {
            // docs/client.md "Blocking and reporting": final — out of the outbox, never retried.
            markBlockedByPeer(messageID: messageID)
            return .finished
        } catch TaoClientError.accountFrozen(let frozen) where TaoFreeze.subject(of: frozen, ownAccountID: account?.accountID) != .thisAccount {
            // docs/client.md "Frozen accounts": the contact is switched off — final, like a block.
            markFrozenPeer(messageID: messageID)
            return .finished
        } catch {
            return noteDeliveryFailure(error, owner: owner)
        }
    }

    // MARK: - The copy for the account's other devices

    /// Seals the copy of an accepted message and writes it down as owed. Nil when it cannot be
    /// sealed, which no later try would change.
    private func oweSelfSyncCopy(
        of plaintext: Data, chat: String, clientMessageID: String?, response: SendMessageResponsePayload
    ) -> String? {
        guard let copy = try? encodeSelfSyncPlaintext(plaintext, serverSequence: response.serverSequence),
              let envelope = try? selfSyncEnvelope(copy) else { return nil }
        owedSelfSyncCopies.append(TaoOwedSelfSyncCopy(
            chat: chat, clientMessageID: clientMessageID, transportMessageID: response.messageID, envelope: envelope
        ))
        return envelope.messageID
    }

    var hasOwedSelfSyncCopies: Bool { !owedSelfSyncCopies.isEmpty }

    /// Every owed copy once, oldest first; the first one that does not reach the broker ends the round.
    func flushOwedSelfSyncCopies() async {
        guard let owner = account?.accountID else { return }
        do { try await ensureServerReady() } catch { return }
        for id in owedSelfSyncCopies.map(\.id) {
            guard !Task.isCancelled, account?.accountID == owner, isOutboxOpen else { return }
            do {
                try await sendOwedSelfSyncCopy(id)
            } catch {
                guard Self.isRefusalOfOneMessage(error) else { return }
            }
        }
    }

    /// Sends one owed copy and strikes it off. The envelope is the one sealed when the message was
    /// accepted, so a copy whose answer was lost is not a second one for the broker. A message deleted
    /// meanwhile needs none: its tombstone covers it.
    private func sendOwedSelfSyncCopy(_ id: String) async throws {
        guard let owner = account?.accountID, !owedSelfSyncCopyIDsInFlight.contains(id),
              let copy = owedSelfSyncCopies.first(where: { $0.id == id }) else { return }
        guard !deletedMessageIDs.containsAny([copy.clientMessageID, copy.transportMessageID], chat: copy.chat) else {
            owedSelfSyncCopies.removeAll { $0.id == id }
            saveSnapshot()
            return
        }
        owedSelfSyncCopyIDsInFlight.insert(id)
        defer { owedSelfSyncCopyIDsInFlight.remove(id) }
        do {
            try await postSelfSyncEnvelope(copy.envelope)
        } catch {
            if account?.accountID == owner, Self.isRefusalOfOneMessage(error),
               let index = owedSelfSyncCopies.firstIndex(where: { $0.id == id }) {
                owedSelfSyncCopies[index].refusals += 1
                if owedSelfSyncCopies[index].refusals >= TaoOwedSelfSyncCopy.maxRefusals { owedSelfSyncCopies.remove(at: index) }
                saveSnapshot()
            }
            throw error
        }
        // The list is another account's after a switch; this copy went back into its own snapshot, and
        // the broker takes it once.
        guard account?.accountID == owner else { return }
        owedSelfSyncCopies.removeAll { $0.id == id }
        saveSnapshot()
    }

    private func deliverPendingWeMessage(messageID: UUID, owner: String) async -> TaoDeliveryOutcome {
        do {
            try await preparePendingMessageBeforeSharedDelivery(messageID: messageID, recipient: TaoWe.chatID)
            try validateOutboxOwner(owner)
            if try await sendWeCopies(messageID: messageID) {
                status = String(localized: "Sent.", comment: "Status line")
                return .finished
            }
            status = String(localized: "Send failed, will retry: We changed while the message was going out.", comment: "Activity line; the message is sent again by itself")
            return .unreachable
        } catch {
            return noteDeliveryFailure(error, owner: owner)
        }
    }

    private func deliverPendingGroupMessage(messageID: UUID, groupID: String, owner: String) async -> TaoDeliveryOutcome {
        do {
            try await preparePendingMessageBeforeSharedDelivery(messageID: messageID, recipient: groupID)
            try validateOutboxOwner(owner)
            if try await sendGroupCopies(messageID: messageID, groupID: groupID) {
                status = String(localized: "Sent.", comment: "Status line")
                return .finished
            }
            status = String(localized: "Send failed, will retry: the group changed while the message was going out.", comment: "Activity line; the message is sent again by itself")
            return .unreachable
        } catch {
            return noteDeliveryFailure(error, owner: owner)
        }
    }

    /// The lane still sends for the account it began with.
    func validateOutboxOwner(_ owner: String) throws {
        try Task.checkCancellation()
        guard account?.accountID == owner else { throw CancellationError() }
    }

    /// The message stays in the outbox. A stopped lane — this account frozen, wiped, switched or left —
    /// says nothing: the notice of what stopped it stands.
    func noteDeliveryFailure(_ error: any Error, owner: String) -> TaoDeliveryOutcome {
        guard !Task.isCancelled, account?.accountID == owner, isOutboxOpen else { return .unreachable }
        status = String(localized: "Send failed, will retry: \(error.localizedDescription)", comment: "Activity line; the message is sent again by itself")
        saveSnapshot()
        return Self.isRefusalOfOneMessage(error) ? .refused : .unreachable
    }

    /// Whether a failure is about the message itself, so the ones behind it need not wait for it: the
    /// broker's own refusal, or something this device cannot send. Everything else — no connection, a
    /// proxy's page, a broker that is busy or cannot reach its storage — stops the chat's lane, which
    /// keeps the order.
    static func isRefusalOfOneMessage(_ error: any Error) -> Bool {
        switch error {
        case TaoClientError.server(let body):
            guard let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
                  let reason = object["error"] as? String else { return false }
            return !["storage error", "server busy"].contains(reason)
        case TaoClientError.invalidFile, TaoClientError.invalidImage, TaoClientError.invalidAudio,
             TaoClientError.imageTooLarge, TaoClientError.contactKeyChanged:
            return true
        default:
            return error is EncodingError
        }
    }

    func sendReadReceipts(contactID: String, clientMessageIDs: [String]) async {
        // docs/client.md "Blocking and reporting": a blocked account gets no read receipts.
        guard !clientMessageIDs.isEmpty, !TaoSharedChat.isShared(contactID),
              let contact = contacts.first(where: { $0.id == contactID }), !isBlocked(contact.accountID) else { return }
        do {
            _ = try await sendMessage(Self.readReceiptPlaintext(clientMessageIDs), to: contact)
        } catch {
            // Read receipts are best-effort.
        }
    }

    // MARK: - Account deletion & registration probe

    /// Settings › Account › Delete Account, after its confirmation: `DELETE /v1/accounts/me`, then
    /// this device leaves the account. A 410 says it is gone already — the same landing. Any other
    /// failure changes nothing here.
    func deleteAccount() async {
        guard let accountID = account?.accountID, !isDeletingAccount else { return }
        // docs/client.md "Confirming the device's owner": right before the request, whatever the
        // app lock's interval.
        guard await ownerCheck.confirm(.deleteAccount), account?.accountID == accountID, !isDeletingAccount else { return }
        isDeletingAccount = true
        defer { isDeletingAccount = false }
        do {
            // docs/protocol.md "Signed orders": the statement other devices of the account follow.
            guard let owner = account, owner.accountID == accountID else { return }
            let statement = try TaoSignedOrders.deletionStatement(
                account: owner, accountID: accountID, deletedBy: "account", issuedAt: TaoSignedOrders.nowMillis
            )
            let _: AccountDeletedPayload = try await signedRequest(
                method: "DELETE",
                path: "/v1/accounts/me",
                body: try TaoSignedOrders.body(statement: statement)
            )
        } catch TaoClientError.accountDeleted {
            // Deleted already, from another device or by the server admin; the owner asked to leave.
        } catch {
            reportShared(String(localized: "Account deletion failed: \(taoServerErrorText(error))", comment: "Error toast; the last argument is the reason"), kind: .error)
            return
        }
        leaveAccount(accountID, reason: .deleted, notice: String(localized: "Account deleted.", comment: "Toast"))
    }

    /// Whether the broker knows this account, for a `403` that should have been a `409`.
    func accountIsOnServer() async -> Bool {
        guard let owner = account?.accountID else { return false }
        do {
            let _: AccountPublicPayload = try await signedRequest(method: "GET", path: "/v1/accounts/\(owner)", body: Data())
            return true
        } catch TaoClientError.server(let body) {
            // Signed by a device the broker does not know yet: the account is there all the same.
            return !body.contains("account not found")
        } catch {
            return false
        }
    }

    // MARK: - Delegated self-sync (§4.15 "Other Apps", docs/protocol.md "Delegated Self-Sync")

    func isSelfSyncDelegated(_ contactID: String) -> Bool {
        selfSyncDelegateIDs.contains(contactID)
    }

    func isSelfSyncDelegationPending(_ contactID: String) -> Bool {
        pendingSelfSyncDelegateIDs.contains(contactID)
    }

    /// Contact Info's `.task`: what the server holds. A failure keeps the last known state and writes
    /// `status` only — opening a page is not an action to toast about (§4.21).
    func refreshSelfSyncDelegations() async {
        // A hermetic launch has no server: the switch keeps its in-memory state.
        guard !isHermeticLaunch, account != nil else { return }
        do {
            let response: DelegationsResponsePayload = try await signedRequest(
                method: "GET",
                path: "/v1/delegations",
                body: Data()
            )
            let listed = Set(
                response.delegations
                    .filter { ($0.scope ?? TaoDelegatedSelfSync.scope) == TaoDelegatedSelfSync.scope }
                    .map(\.delegateAccountID)
            )
            // docs/client.md "Delegated Self-Sync": a grant counts only when an own device recorded
            // it (the account settings); one the broker lists alone shows off until the switch is
            // turned on again. A recorded grant the broker no longer lists was revoked: recorded so.
            let settings = scope.settings
            let recorded = settings.selfSyncDelegates
            for revoked in recorded.subtracting(listed).subtracting(pendingSelfSyncDelegateIDs) {
                settings.setSelfSyncDelegate(revoked, granted: false, deviceID: deviceID)
            }
            let granted = listed.intersection(recorded)
            // A switch that is being flipped right now keeps the state it was flipped to.
            let merged = granted.subtracting(pendingSelfSyncDelegateIDs)
                .union(selfSyncDelegateIDs.intersection(pendingSelfSyncDelegateIDs))
            if merged != selfSyncDelegateIDs {
                selfSyncDelegateIDs = merged
            }
        } catch {
            status = String(localized: "Delegations sync failed: \(error.localizedDescription)", comment: "Status line; the last argument is the reason")
        }
    }

    /// The Contact Info switch: flips at once, then `PUT` (on) or `DELETE` (off). A failure flips it
    /// back and toasts the server's error in this chat.
    func setSelfSyncDelegation(_ contactID: String, enabled: Bool) {
        guard let contact = contacts.first(where: { $0.id == contactID }),
              contact.isBot,
              !pendingSelfSyncDelegateIDs.contains(contactID),
              isSelfSyncDelegated(contactID) != enabled else { return }
        applySelfSyncDelegation(contactID, enabled: enabled)
        guard !isHermeticLaunch else { return }
        pendingSelfSyncDelegateIDs.insert(contactID)
        Task { [weak self] in
            await self?.sendSelfSyncDelegation(contact, enabled: enabled)
        }
    }

    func sendSelfSyncDelegation(_ contact: Contact, enabled: Bool) async {
        defer { pendingSelfSyncDelegateIDs.remove(contact.id) }
        do {
            try await ensureServerReady()
            let path = "/v1/delegations/\(contact.accountID)"
            if enabled {
                let _: TaoEmptyResponse = try await signedJSON(
                    method: "PUT",
                    path: path,
                    payload: DelegationGrantRequestPayload(scope: TaoDelegatedSelfSync.scope)
                )
            } else {
                let _: TaoEmptyResponse = try await signedRequest(method: "DELETE", path: path, body: Data())
            }
            // The account's own record of the grant, sent to its other devices (docs/client.md
            // "Delegated Self-Sync"): what decides whether a delegated copy counts.
            scope.settings.setSelfSyncDelegate(contact.accountID, granted: enabled, deviceID: deviceID)
        } catch {
            applySelfSyncDelegation(contact.id, enabled: !enabled)
            reportShared(
                String(localized: "Other apps setting failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"),
                kind: .error,
                contactID: contact.id
            )
        }
    }

    func applySelfSyncDelegation(_ contactID: String, enabled: Bool) {
        if enabled {
            selfSyncDelegateIDs.insert(contactID)
        } else {
            selfSyncDelegateIDs.remove(contactID)
        }
    }

    // MARK: - Contact requests (docs/client.md "Contact Requests")

    static var contactRequestsRefreshInterval: TimeInterval { 5 * 60 }

    func refreshContactRequests() async {
        guard !isHermeticLaunch else { return }
        await loadContactRequests()
    }

    /// Rebuilds `contactRequests` from `GET /v1/subscriptions/pending`. A requester who is already a
    /// contact is accepted silently and never listed; a new one is looked up for a name and an
    /// avatar, and left out until the next refresh when that fails.
    func loadContactRequests() async {
        guard !isRefreshingContactRequests, let session = savedClientSession else { return }
        isRefreshingContactRequests = true
        defer { isRefreshingContactRequests = false }
        lastContactRequestsRefresh = Date()
        let generation = contactRequestsGeneration
        do {
            let response: PendingSubscriptionsResponsePayload = try await signedRequest(
                method: "GET",
                path: "/v1/subscriptions/pending",
                body: Data()
            )
            let triage = TaoContactRequestTriage.split(
                pending: response.requests.map(\.requesterAccountID),
                contactIDs: Set(contacts.map(\.accountID)),
                ownAccountID: session.accountID
            )
            for accountID in triage.silentlyAccepted {
                try validateSavedClientSession(session)
                guard let contact = contacts.first(where: { $0.accountID == accountID }) else { continue }
                _ = try? await requestSubscriptionForSend(contact: contact, bundleCode: nil)
            }
            var requests: [ContactRequest] = []
            for accountID in triage.listed {
                try validateSavedClientSession(session)
                if let listed = contactRequests.first(where: { $0.id == accountID }) {
                    requests.append(listed)
                } else if let contact = try? await contactForPerson(accountID: accountID) {
                    requests.append(makeContactRequest(contact: contact))
                }
            }
            try validateSavedClientSession(session)
            guard generation == contactRequestsGeneration else { return }
            let changed = requests.count != contactRequests.count
                || zip(requests, contactRequests).contains { $0.id != $1.id || $0.isAnswering != $1.isAnswering || $0.contact != $1.contact }
            guard changed else { return }
            contactRequests = requests
        } catch {
            // Reports nothing (docs/client.md): the last list stays on screen.
        }
    }

    /// Every refresh but the startup one, which they wait for: its roster pull is what tells a
    /// request from a contact. `onlyWhenDue` is the poll loop's: then only 5 minutes with the app
    /// active since the last refresh make one.
    func refreshContactRequestsAfterStartup(onlyWhenDue: Bool = false) async {
        guard !isContactRequestsSyncPaused else { return }
        if onlyWhenDue {
            guard isAppActive,
                  Date().timeIntervalSince(lastContactRequestsRefresh) >= Self.contactRequestsRefreshInterval
            else { return }
        }
        await refreshContactRequests()
    }

    /// A request's **Accept**: the person is added like a one-person contact link adds them, the
    /// request leaves the list and their chat opens. When the subscription request fails the request
    /// stays, its buttons come back, and the error is reported.
    func acceptContactRequest(_ request: ContactRequest) async {
        guard setContactRequest(request.id, answering: true) else { return }
        do {
            try await addPerson(request.contact)
        } catch {
            setContactRequest(request.id, answering: false)
            reportShared(String(localized: "Could not accept the request: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
            return
        }
        reportShared(String(localized: "\(request.contact.displayName) added.", comment: "Toast; the argument is the contact\'s name"), kind: .success)
        didFinishAcceptingContactRequest(request.id)
    }

    /// A request's **Decline**: `revoke`, which takes it off the list on every device of the
    /// account. Not a block — if that person asks again, the request comes back.
    func declineContactRequest(_ request: ContactRequest) async {
        guard setContactRequest(request.id, answering: true) else { return }
        do {
            let _: SubscriptionResponsePayload = try await signedJSON(
                method: "POST",
                path: "/v1/subscriptions/revoke",
                payload: SubscriptionRevokePayload(otherAccountID: request.id)
            )
        } catch {
            setContactRequest(request.id, answering: false)
            reportShared(String(localized: "Could not decline the request: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"), kind: .error)
            return
        }
        dropContactRequest(request.id)
    }

    /// The row's in-flight state: both buttons disabled and a spinner for Accept. False when the
    /// request is no longer listed or is already in that state — a second tap starts nothing.
    @discardableResult
    func setContactRequest(_ accountID: String, answering: Bool) -> Bool {
        guard let index = contactRequests.firstIndex(where: { $0.id == accountID }),
              contactRequests[index].isAnswering != answering else { return false }
        contactRequests[index].isAnswering = answering
        contactRequestsGeneration += 1
        return true
    }

    func dropContactRequest(_ accountID: String) {
        contactRequestsGeneration += 1
        guard contactRequests.contains(where: { $0.id == accountID }) else { return }
        contactRequests.removeAll { $0.id == accountID }
    }

    /// Adds one person — an accepted request or a pasted account id — subscription request first.
    func addPerson(_ contact: Contact) async throws {
        try await ensureServerReady()
        _ = try await requestSubscriptionForSend(contact: contact, bundleCode: nil)
        upsertContactForPerson(contact)
        await upsertRosterEntryForPerson(contact)
        await syncRosterFromServerForPerson()
        // The subscription answered their request, if there was one.
        dropContactRequest(contact.id)
        saveSnapshot()
    }
}
