//
//  TaoSharedGroupsAndWe.swift
//  TaoS
//
//  Shared non-UI Groups (`docs/group-chats.md`), We (`docs/client.md "We"`), and admin hand-over
//  engines compiled into both macOS (`TaoClientModel`) and iOS (`TaoIOSModel`).
//

import Foundation

enum TaoGroupIngest {
    case taken
    case dropped
    case unknownGroup
}

@MainActor
protocol TaoSharedGroupsAndWeModel: TaoSharedCoreSyncModel, TaoGroupHost {
    var groupsState: TaoGroupsState { get set }
    var groupHeldCopies: [String: [String]] { get set }
    var supportsGroups: Bool { get set }
    var isSyncingGroups: Bool { get set }
    var isIssuingGroupCleanup: Bool { get set }
    var lastGroupsRefreshForUnknown: Date { get set }
    var groupInfoID: String? { get set }
    var leaveGroupRequestID: String? { get set }
    var supportsMessageDelete: Bool { get set }
    var supportsCalls: Bool { get set }
    var calls: TaoCallEngine { get }

    var pendingWeSigning: TaoWeSigningRequest? { get set }
    var declinedWeSigning: String? { get set }
    var pendingHandOver: TaoHandOverRequest? { get set }
    var declinedHandOver: String? { get set }
    /// client-ui.md §4.22.14: the admin's question about one unsigned order, and the ones after it.
    var pendingOrderSigning: TaoOrderSigningRequest? { get set }
    var unsignedOrderQueue: [TaoOrderSigningRequest] { get set }
    var askedOrderSignings: Set<String> { get set }
    var lastUnsignedOrdersRevision: Int? { get set }
    var isSigningWe: Bool { get set }
    var weAcceptedRecipients: [UUID: Set<String>] { get set }
    var lastWeRefreshForUnknownAuthor: Date { get set }

    var hasPendingCachedMessagesOnDisk: Bool { get }
    var groupsReachBroker: Bool { get }
    var demoGroupCandidatePeople: [TaoServerAdminPeoplePayload.Person]? { get }

    func didRemoveWeConversation()
    func removeGroupConversation(_ groupID: String)
    func openNewlyCreatedGroup(_ groupID: String)
    func fetchServerCapabilitiesForWe() async throws -> Set<String>
    func didReceiveWeServerCapabilities(_ capabilities: Set<String>)
    func ensureServerReady() async throws
    func isTechnicalContact(_ accountID: String) -> Bool
    func composerReply(_ contactID: String, threadRootID: String?) -> TaoReplyReference?
    func message(withID messageID: UUID) -> Message?
    func updateMessage(messageID: UUID, mutate: (inout Message) -> Void)
    func preparePendingMessageBeforeSharedDelivery(messageID: UUID, recipient: String) async throws
    func markMessageSent(messageID: UUID, transportMessageID: String, serverSequence: Int?)
    func encodeChatMessagePlaintext(_ message: Message, chat: String, useOutboundText: Bool) throws -> Data
    func encodeHistoryMessagePlaintext(_ message: Message, chat: String) -> Data?
    @discardableResult
    func ingestSharedCopy(
        _ envelope: MessageEnvelopePayload,
        chatID: String,
        plaintext: Data,
        probe: TaoPlaintextProbe,
        ownAccountID: String,
        fromHistory: Bool,
        legacyServerSequence: Int?
    ) -> Bool
}

extension TaoSharedGroupsAndWeModel {
    func didRemoveWeConversation() {}

    // MARK: - We (docs/client.md "We")

    /// Whether this account may write to We: the broker last said it is a member.
    var canWriteToWe: Bool {
        weState?.member == true
    }

    /// Whether `accountID` is in `chatID` now: the peer of a direct chat, a member of We by the
    /// current list, a person or the bot of the group's current membership.
    func isCurrentParticipant(_ accountID: String, in chatID: String) -> Bool {
        if chatID == TaoWe.chatID { return weState?.members.contains { $0.accountID == accountID } ?? false }
        if TaoGroups.isGroupID(chatID) { return groupRecord(chatID)?.memberIDs.contains(accountID) ?? false }
        return chatID == accountID
    }

    /// The name an author of We shows: the member list, then a group's names, then a contact, then the short id.
    func weAuthorName(_ accountID: String) -> String {
        if let name = weState?.name(of: accountID) {
            return name
        }
        // docs/client.md "Groups": the names the broker gave with the groups' documents.
        for record in groupsState.groups.values {
            if let name = record.name(of: accountID) { return name }
        }
        if accountID != account?.accountID,
           let known = contacts.first(where: { $0.accountID == accountID && !$0.isSharedChat }) {
            return known.displayName
        }
        return shortAccount(accountID)
    }

    /// The broker's member list (`GET /v1/we`), when it has We. A failure keeps what was known.
    func refreshWe() async {
        guard !isHermeticLaunch else { return }
        try? await loadWeState()
    }

    /// We is in the chat list while this account is in it or keeps its messages; otherwise it goes.
    func syncWeConversation() {
        let keepsHistory = !(messagesByContact[TaoWe.chatID]?.isEmpty ?? true)
        if account != nil, weState?.member == true || keepsHistory {
            showWeConversation()
            return
        }
        // Not while the cached messages are still on disk: We could be holding some of them.
        guard !hasPendingCachedMessagesOnDisk, let index = contacts.firstIndex(where: \.isWe) else { return }
        contacts.remove(at: index)
        didRemoveWeConversation()
        saveSnapshot()
    }

    func showWeConversation() {
        guard !contacts.contains(where: \.isWe) else { return }
        contacts.append(.we)
        saveSnapshot()
    }

    func loadWeState() async throws {
        guard let owner = account?.accountID else { return }
        let server = serverURL
        let capabilities = try await fetchServerCapabilitiesForWe()
        guard account?.accountID == owner, serverURL == server else { return }
        if supportsMessageDelete != capabilities.contains(TaoMessageDeletion.capability) {
            supportsMessageDelete.toggle()
        }
        if supportsCalls != capabilities.contains(TaoCalls.capability) {
            supportsCalls.toggle()
        }
        calls.serverSupportsVideo = supportsCalls && capabilities.contains(TaoCalls.videoCapability)
        supportsReadState = capabilities.contains(TaoReadStateTracker.capability)
        noteMuteSupport(capabilities)
        if supportsGroups != capabilities.contains(TaoGroups.capability) {
            supportsGroups.toggle()
        }
        didReceiveWeServerCapabilities(capabilities)
        guard capabilities.contains(TaoWe.capability) else {
            applyWeState(nil)
            return
        }
        let payload: TaoWeChatSignedPayload = try await signedRequest(method: "GET", path: "/v1/we", body: Data())
        guard account?.accountID == owner, serverURL == server else { return }
        await applyWeSigned(payload, owner: owner, signs: true)
    }

    // MARK: We's signed member list (docs/client.md "We's signed member list")

    /// `GET /v1/we` with the list the admin signed: the list is checked by the group rules before it
    /// is applied, and copies go only to the people it names. The server admin's own client then
    /// signs Server Admin's list (`signs`).
    func applyWeSigned(_ payload: TaoWeChatSignedPayload, owner: String, signs: Bool) async {
        if let admin = payload.admin, admin.accountID != owner,
           !contacts.contains(where: { $0.accountID == admin.accountID && !$0.isSharedChat }) {
            let before = accountPins
            _ = accountPins.offer(accountID: admin.accountID, signingPublicKey: admin.signingPublicKey,
                                  encryptionPublicKey: admin.encryptionPublicKey, keyBundle: admin.keyBundle, chains: scope.keyChains)
            if accountPins != before { saveSnapshot() }
        }
        let checked = await TaoWeSigned.check(payload, applied: weState?.document, known: weState?.revisions,
                                              groups: groupsState, io: groupSyncIO())
        guard account?.accountID == owner else { return }
        if let line = checked.log { status = line }
        var pins = groupsState
        checked.pins(into: &pins)
        if pins != groupsState { groupsState = pins }
        var state = TaoWeState.from(payload.chat, previous: weState)
        state.document = checked.document
        state.documentRefused = checked.refused ? true : nil
        state.revisions = checked.revisions
        state.serverAdminAccountID = payload.admin?.accountID ?? state.serverAdminAccountID
        state.handOver = payload.handOver ? true : nil
        applyWeState(state)
        planHandOver()
        guard payload.manager else {
            pendingWeSigning = nil
            return
        }
        if signs { await planWeSigning(payload.list, owner: owner) }
    }

    // MARK: Handing over to a new admin (docs/protocol.md "Handing over to a new admin")

    /// What this account, an earlier server admin, still has to hand over — asked once; Not Now
    /// puts it off until the app starts again or what waits changes.
    func planHandOver() {
        guard let own = account?.accountID,
              let request = TaoHandOver.request(groups: groupsState, we: weState, ownAccountID: own, now: scope.clock.sentAtNow(), name: { [weak self] id in
                  self?.groupMemberName(id)
              }) else {
            pendingHandOver = nil
            return
        }
        if declinedHandOver != request.id, pendingHandOver != request { pendingHandOver = request }
    }

    func confirmHandOver() {
        guard let request = pendingHandOver else { return }
        pendingHandOver = nil
        Task { [weak self] in await self?.handOver(request) }
    }

    func declineHandOver() {
        declinedHandOver = pendingHandOver?.id
        pendingHandOver = nil
    }

    /// Signs and sends the hand-over of every group and of We the request names, each the next
    /// revision naming the new admin, then reads the groups and We again.
    func handOver(_ request: TaoHandOverRequest) async {
        guard let account else { return }
        var failure: String?
        for groupID in request.groups {
            guard let record = groupsState.groups[groupID],
                  let unsigned = TaoHandOver.groupDocument(record, to: request.newAdminAccountID, now: scope.clock.sentAtNow()) else { continue }
            do {
                let signed = try account.signHandOver(unsigned, of: record.latest)
                let _: TaoGroupViewPayload = try await signedJSON(
                    method: "PUT", path: "/v1/groups/\(groupID)", payload: TaoGroupPutPayload(document: signed, readd: [])
                )
            } catch {
                failure = error.localizedDescription
            }
        }
        if request.we, let state = weState, let applied = state.document,
           let unsigned = TaoHandOver.weDocument(state, to: request.newAdminAccountID, now: scope.clock.sentAtNow()) {
            do {
                let signed = try account.signHandOver(unsigned, of: applied)
                let payload: TaoWeChatSignedPayload = try await signedJSON(
                    method: "PUT", path: "/v1/we/document", payload: TaoWeDocumentPutPayload(document: signed)
                )
                await applyWeSigned(payload, owner: account.accountID, signs: false)
            } catch {
                failure = error.localizedDescription
            }
        }
        try? await loadGroups()
        if let failure {
            reportShared(TaoHandOver.failed(failure), kind: .error)
        } else {
            status = String(localized: "Handed over to \(request.newAdminName ?? shortAccount(request.newAdminAccountID)).", comment: "Status line")
        }
    }

    /// Server Admin's list against the latest signed one: removals are signed at once, additions
    /// wait for the admin's yes (a question it may put off until the list changes again).
    func planWeSigning(_ list: [TaoWeListEntryPayload]?, owner: String) async {
        guard let list else { return }
        switch TaoWeSigned.plan(list: list, applied: weState?.document, adminAccountID: owner, now: scope.clock.sentAtNow()) {
        case .none:
            pendingWeSigning = nil
        case .sign(let document):
            pendingWeSigning = nil
            await signWe(document)
        case .ask(let request):
            if declinedWeSigning != request.id, pendingWeSigning != request { pendingWeSigning = request }
        }
    }

    func confirmWeSigning() {
        guard let request = pendingWeSigning else { return }
        pendingWeSigning = nil
        Task { [weak self] in await self?.signWe(request.document) }
    }

    func declineWeSigning() {
        declinedWeSigning = pendingWeSigning?.id
        pendingWeSigning = nil
    }

    /// Signs and sends the next We document. When another device of the admin signed first (`409`),
    /// We is read again and what is still owed is signed — unless that now adds someone the admin
    /// was not asked about.
    func signWe(_ document: TaoGroupDocument) async {
        guard let account, !isSigningWe else { return }
        isSigningWe = true
        defer { isSigningWe = false }
        var next = document
        for attempt in 0..<2 {
            do {
                let signed = try account.signGroupDocument(next)
                let payload: TaoWeChatSignedPayload = try await signedJSON(
                    method: "PUT", path: "/v1/we/document", payload: TaoWeDocumentPutPayload(document: signed)
                )
                await applyWeSigned(payload, owner: account.accountID, signs: false)
                status = "We's members signed (revision \(signed.revision))."
                return
            } catch TaoClientError.server(let message) where message.contains("revision conflict") && attempt == 0 {
                guard let payload: TaoWeChatSignedPayload = try? await signedRequest(method: "GET", path: "/v1/we", body: Data()) else {
                    return
                }
                await applyWeSigned(payload, owner: account.accountID, signs: false)
                switch TaoWeSigned.plan(list: payload.list ?? [], applied: weState?.document, adminAccountID: account.accountID, now: scope.clock.sentAtNow()) {
                case .none:
                    return
                case .sign(let fresh):
                    next = fresh
                case .ask(let request):
                    guard request.document.members == next.members else {
                        pendingWeSigning = request
                        return
                    }
                    next = request.document
                }
            } catch {
                reportShared(TaoWeSigned.signFailed(error.localizedDescription), kind: .error)
                return
            }
        }
    }

    func applyWeState(_ state: TaoWeState?) {
        if weState != state {
            weState = state
            saveSnapshot()
        }
        syncWeConversation()
        releaseHeldSharedCopies()
    }

    /// A copy of a We message — both markers said "we" — into the shared chat.
    @discardableResult
    func ingestWeCopy(
        _ envelope: MessageEnvelopePayload,
        plaintext: Data,
        probe: TaoPlaintextProbe,
        ownAccountID: String,
        fromHistory: Bool,
        legacyServerSequence: Int? = nil
    ) -> Bool {
        // docs/protocol.md "The chat's revision in a payload": the author is judged by the signed
        // list the copy names; without one (an older client, or no list yet), by whether it was in We
        // by the signed lists when the broker stored the copy. The own copy is outgoing.
        if envelope.senderAccountID != ownAccountID {
            let legacyHolds = TaoWeSigned.authorHolds(
                envelope.senderAccountID, atServerSequence: envelope.serverSequence ?? legacyServerSequence,
                revisions: weState?.revisions
            )
            guard judgeSharedCopy(
                envelope, chatID: TaoWe.chatID, plaintext: plaintext, verdict: weCopyVerdict(envelope, plaintext: plaintext),
                legacyHolds: legacyHolds, fromHistory: fromHistory, legacyServerSequence: legacyServerSequence
            ) else { return false }
        }
        let taken = ingestSharedCopy(envelope, chatID: TaoWe.chatID, plaintext: plaintext, probe: probe,
                                     ownAccountID: ownAccountID, fromHistory: fromHistory,
                                     legacyServerSequence: legacyServerSequence)
        if taken, probe.v1Kind == "tao-silence-message", envelope.senderAccountID != ownAccountID,
           weState?.name(of: envelope.senderAccountID) == nil {
            refreshWeForUnknownAuthor()
        }
        return taken
    }

    /// An author the list does not name has joined since: read it again, at most once a minute.
    func refreshWeForUnknownAuthor() {
        guard !isHermeticLaunch,
              Date().timeIntervalSince(lastWeRefreshForUnknownAuthor) > 60 else { return }
        lastWeRefreshForUnknownAuthor = Date()
        Task { [weak self] in
            try? await self?.loadWeState()
        }
    }


    /// Seals the pending We message for every member that has no copy yet and sends the copies.
    /// True once every member on the latest list has one.
    func sendWeCopies(messageID: UUID) async throws -> Bool {
        guard let account, let message = message(withID: messageID), message.deliveryState == .pending else {
            return true
        }
        let plaintext = try encodeChatMessagePlaintext(message, chat: TaoWe.chatID, useOutboundText: true)
        var accepted = weAcceptedRecipients[messageID] ?? []
        let result: (isComplete: Bool, ownCopy: TaoWeCopyAcceptedPayload?)
        do {
            result = try await sendWeCopies(of: plaintext, accepted: &accepted, ownAccountID: account.accountID)
        } catch {
            weAcceptedRecipients[messageID] = accepted
            throw error
        }
        weAcceptedRecipients[messageID] = accepted
        guard result.isComplete else { return false }
        weAcceptedRecipients[messageID] = nil
        // Deleted while it was going out: nothing is left to mark (`deleteMessage`).
        guard self.message(withID: messageID) != nil else { return true }
        markMessageSent(
            messageID: messageID,
            transportMessageID: result.ownCopy?.messageID ?? message.clientMessageID ?? messageID.uuidString,
            serverSequence: result.ownCopy?.serverSequence
        )
        return true
    }

    /// Seals `plaintext` for every member not in `accepted` and sends the copies; a message's may
    /// notify, a reaction's, edit's or tombstone's never do (`TaoAccount.weCopies`).
    func sendWeCopies(
        of plaintext: Data,
        accepted: inout Set<String>,
        ownAccountID: String
    ) async throws -> (isComplete: Bool, ownCopy: TaoWeCopyAcceptedPayload?) {
        guard let account, account.accountID == ownAccountID else { throw TaoClientError.missingAccount }
        if weState?.member != true || weState?.members.isEmpty != false
            || (requiresSignedWeList && weState?.document == nil) {
            try await loadWeState()
        }
        var ownCopy: TaoWeCopyAcceptedPayload?
        for _ in 0..<TaoWe.membershipRounds {
            guard let state = weState, state.member else {
                throw TaoClientError.server(String(
                    localized: "You are not in We.",
                    comment: "We: the account is no longer a member and cannot write"
                ))
            }
            // docs/client.md "We's signed member list": a signed list the device cannot apply stops
            // the send rather than fall back to the broker's word.
            if state.documentRefused == true, state.document == nil {
                throw TaoClientError.server(TaoWeSigned.notSigned)
            }
            // On a broker with `we-signed`, no applied list means the membership is unknown: the
            // message waits (it stays in the outbox) instead of going to the broker's list.
            if requiresSignedWeList, state.document == nil {
                throw TaoClientError.server(TaoWeSigned.membershipUnknown)
            }
            let owed = TaoWe.recipientsOwed(members: trustedWeMembers(state.sealableMembers(signedListRequired: requiresSignedWeList)), accepted: accepted)
            guard !owed.isEmpty else { break }
            var changed = false
            // docs/protocol.md "The chat's revision in a payload": every copy names the signed
            // list it is sealed under — none before the first one this device applied.
            let sealed = TaoChatRevision.stamp(plaintext, with: state.document.map(TaoChatRevision.init))
            for batch in TaoWe.batches(try account.weCopies(plaintext: sealed, deviceID: deviceID, members: owed, clock: scope.clock)) {
                // The account was stopped or switched: no copy of its goes out any more.
                try Task.checkCancellation()
                let response: TaoWeSendResponsePayload = try await signedJSON(
                    method: "POST",
                    path: "/v1/we/messages",
                    payload: TaoWeSendRequestPayload(copies: batch)
                )
                for copy in response.accepted {
                    accepted.insert(copy.recipientAccountID)
                    if copy.recipientAccountID == account.accountID {
                        ownCopy = copy
                    }
                }
                accepted.formUnion(TaoWe.frozenRecipients(response))
                changed = changed || response.membershipChanged
            }
            guard changed else { break }
            try await loadWeState()
        }
        guard let state = weState else { return (false, ownCopy) }
        return (TaoWe.recipientsOwed(members: trustedWeMembers(state.sealableMembers(signedListRequired: requiresSignedWeList)), accepted: accepted).isEmpty, ownCopy)
    }

    func sendWeCopies(
        _ plaintext: Data,
        accepted: inout Set<String>
    ) async throws -> (isComplete: Bool, ownCopy: TaoWeCopyAcceptedPayload?) {
        guard let ownAccountID = account?.accountID else { throw TaoClientError.missingAccount }
        return try await sendWeCopies(of: plaintext, accepted: &accepted, ownAccountID: ownAccountID)
    }

    /// docs/client.md "Blocking and reporting": a reaction is not sealed for a blocked member — the
    /// copies count as sent to them.
    func blockedSkippedByUpdate(_ plaintext: Data) -> Set<String> {
        TaoPlaintextProbe(plaintext).v1Kind == "tao-silence-reaction" ? blockedAccountIDs : []
    }

    /// A reaction or an edit in We: one copy per member, never pushed; a failure toasts.
    func sendWeUpdate(_ plaintext: Data, failure: String) async {
        guard !isHermeticLaunch, let ownAccountID = account?.accountID else { return }
        do {
            try await ensureServerReady()
            var accepted = blockedSkippedByUpdate(plaintext)
            _ = try await sendWeCopies(of: plaintext, accepted: &accepted, ownAccountID: ownAccountID)
        } catch {
            reportShared("\(failure): \(error.localizedDescription)", kind: .error, contactID: TaoWe.chatID)
        }
    }

    /// A reaction or an edit in We, throwing on failure so the caller reports it.
    func sendWeUpdate(_ plaintext: Data) async throws {
        try await ensureServerReady()
        var accepted = blockedSkippedByUpdate(plaintext)
        guard try await sendWeCopies(plaintext, accepted: &accepted).isComplete else {
            throw TaoClientError.server(String(
                localized: "We changed while the message was going out.",
                comment: "We: the member list kept moving during a send"
            ))
        }
    }

    // MARK: - Groups (docs/group-chats.md §6, docs/client.md "Groups")

    /// The broker lists `groups`.
    var hasGroups: Bool { supportsGroups }

    /// This account manages the server's groups: the broker said so and has groups.
    var isGroupManager: Bool { supportsGroups && groupsState.manager }

    /// The group bot `server-info` offers, when there is one.
    var offeredGroupBot: TaoGroupBotInfo? { groupsState.groupBot }

    var groupOwnAccountID: String? { account?.accountID }

    func groupRecord(_ groupID: String) -> TaoGroupRecord? {
        groupsState.groups[groupID]
    }

    /// Whether this account may write to a chat: a direct chat always, We while it is a member, a
    /// group while the checked document lists it, the group is open and its admin is not paused.
    func canWrite(to chatID: String) -> Bool {
        if chatID == TaoWe.chatID { return canWriteToWe }
        guard TaoGroups.isGroupID(chatID) else { return true }
        guard let own = account?.accountID, let record = groupRecord(chatID) else { return false }
        return record.canWrite(ownAccountID: own)
    }

    /// The footer that stands instead of a group's composer, or nil when it can be written to.
    func groupReadOnlyText(_ groupID: String) -> String? {
        guard let record = groupRecord(groupID), let own = account?.accountID else { return nil }
        if !record.member || !record.membership().members.contains(own) { return TaoGroupText.notInGroup }
        if record.isArchived { return TaoGroupText.archivedFooter }
        return nil
    }

    /// The keys this device holds for an account it seals to: its own, a contact's pin, else the shared
    /// pin store's (docs/group-chats.md §4.2).
    func pinnedKeys(for accountID: String) -> TaoPinnedKeys? {
        if let account, accountID == account.accountID {
            return TaoPinnedKeys(signingPublicKey: account.signingPublicKey, encryptionPublicKey: account.encryptionPublicKey, isHeld: false)
        }
        if let contact = contacts.first(where: { $0.accountID == accountID && !$0.isSharedChat }), !contact.encryptionPublicKey.isEmpty {
            return TaoPinnedKeys(signingPublicKey: contact.signingPublicKey, encryptionPublicKey: contact.encryptionPublicKey,
                                 isHeld: contact.pendingKeys != nil, verifiedAt: contact.keysVerifiedAt)
        }
        if let pin = accountPins[accountID] {
            return TaoPinnedKeys(signingPublicKey: pin.signingPublicKey, encryptionPublicKey: pin.encryptionPublicKey,
                                 isHeld: pin.pending != nil, verifiedAt: pin.verifiedAt)
        }
        return nil
    }

    /// A member's name as the groups and We know it, then a contact's, then the short id.
    func groupMemberName(_ accountID: String) -> String {
        if accountID == account?.accountID { return TaoGroupText.you }
        return weAuthorName(accountID)
    }

    /// The members of a group whose keys are held aside (the banner over its timeline).
    func heldGroupMembers(_ groupID: String) -> [String] {
        guard let record = groupRecord(groupID), let own = account?.accountID else { return [] }
        return record.membership().members.filter { $0 != own && pinnedKeys(for: $0)?.isHeld == true }
    }

    /// The pinned server admin's name for the "different admin" banner.
    func pinnedServerAdminName() -> String {
        groupsState.serverAdminAccountID.map(groupMemberName) ?? ""
    }

    func isDirectContact(_ accountID: String) -> Bool {
        accountID != account?.accountID && contacts.contains { $0.accountID == accountID && !$0.isSharedChat }
    }

    /// Whether a message may carry Mini App buttons (docs/client.md "Mini Apps"): a bot's — the bot
    /// of a direct chat or a group's bot — or one's own (shown as a preview only).
    func mayOpenMiniApps(authorAccountID: String?, chatID: String, isOutgoing: Bool) -> Bool {
        if isOutgoing { return true }
        let author = authorAccountID ?? chatID
        if TaoSharedChat.isShared(chatID) { return isGroupBot(author, in: chatID) }
        return contacts.contains { $0.accountID == author && !$0.isSharedChat && $0.isBot }
    }

    /// Whether `accountID` is the bot of the group `chatID` (the author header's badge).
    func isGroupBot(_ accountID: String, in chatID: String) -> Bool {
        guard TaoGroups.isGroupID(chatID) else { return false }
        return groupRecord(chatID)?.isBot(accountID) == true
    }

    /// Leave Group… is offered to a member that is not the group's admin: the admin does not leave
    /// its own group (docs/group-chats.md §6.3).
    func canLeaveGroup(_ groupID: String) -> Bool {
        guard let own = account?.accountID, let record = groupRecord(groupID) else { return false }
        return record.member && record.membership().members.contains(own) && record.adminAccountID != own
    }

    // MARK: Groups sync

    func refreshGroups() async {
        guard groupsReachBroker else { return }
        try? await loadGroups()
    }

    /// `GET /v1/groups`, every document and statement checked (`TaoGroupSync`). Throws only when the
    /// broker could not be read, so the start-up sync can stop before history (docs/group-chats.md §6.2).
    func loadGroups() async throws {
        guard supportsGroups, groupsReachBroker, let owner = account?.accountID else { return }
        if isSyncingGroups { return }
        isSyncingGroups = true
        defer { isSyncingGroups = false }
        let server = serverURL
        let list: TaoGroupsListPayload = try await signedRequest(method: "GET", path: "/v1/groups", body: Data())
        guard account?.accountID == owner, serverURL == server else { return }
        let result = await TaoGroupSync.apply(
            list, to: groupsState, pins: accountPins, ownAccountID: owner,
            contactIDs: Set(contacts.filter { !$0.isSharedChat }.map(\.accountID)), io: groupSyncIO()
        )
        guard account?.accountID == owner, serverURL == server else { return }
        var synced = result
        // docs/client.md "Signed orders": a device with no admin pinned yet pins the `admin` of its
        // first list that names one, so an admin's orders can be checked before any group exists.
        if synced.state.serverAdminAccountID?.nilIfEmpty == nil, let admin = list.admin?.accountID.nilIfEmpty {
            synced.state.serverAdminAccountID = admin
        }
        applyGroupSync(synced)
        planHandOver()
        await issueGroupCleanupRevisions()
        await resignAdministeredGroups()
        await planOrderSigning(admin: list.admin?.accountID, revision: list.revision)
    }

    // MARK: The admin signs its own orders (docs/client.md "Signed orders", client-ui.md §4.22.14)

    /// At launch and whenever the groups revision changes, the server admin's client reads what waits
    /// for its signature and asks about what it has not asked in this launch.
    func planOrderSigning(admin: String?, revision: Int) async {
        guard !isHermeticLaunch, let own = account?.accountID, admin == own,
              serverCapabilities.contains(TaoSignedOrders.capability),
              lastUnsignedOrdersRevision != revision else { return }
        lastUnsignedOrdersRevision = revision
        await refreshUnsignedOrders()
    }

    func refreshUnsignedOrders() async {
        guard let account else { return }
        let owner = account.accountID
        guard let payload = try? await serverClient.unsignedOrders(account: account, deviceID: deviceID),
              self.account?.accountID == owner else { return }
        unsignedOrderQueue = TaoOrderSigningRequest.pending(payload, asked: askedOrderSignings)
        showNextOrderSigning()
    }

    func showNextOrderSigning() {
        guard pendingOrderSigning == nil, !unsignedOrderQueue.isEmpty else { return }
        let next = unsignedOrderQueue.removeFirst()
        askedOrderSignings.insert(next.id)
        pendingOrderSigning = next
    }

    /// Not Now: the question comes back at the next launch.
    func declineOrderSigning() {
        pendingOrderSigning = nil
        showNextOrderSigning()
    }

    /// Sign, from the alert: the question goes at once (so the alert's own dismissal is no Not Now),
    /// and the signing follows.
    func confirmOrderSigning(_ request: TaoOrderSigningRequest) {
        guard pendingOrderSigning == request else { return }
        pendingOrderSigning = nil
        Task { [weak self] in await self?.signOrder(request) }
    }

    /// The owner check, then the signature with the account key and the stored time; the next
    /// question after it.
    func signOrder(_ request: TaoOrderSigningRequest) async {
        defer { showNextOrderSigning() }
        guard let account, await ownerCheck.confirm(.signOrder), self.account?.accountID == account.accountID else { return }
        do {
            switch request {
            case .wipe(let item): try await serverClient.signWipeOrder(item, account: account, deviceID: deviceID)
            case .deletion(let item): try await serverClient.signDeletionStatement(item, account: account, deviceID: deviceID)
            }
        } catch {
            reportShared(taoServerErrorText(error), kind: .error)
        }
    }

    func groupSyncIO() -> TaoGroupSyncIO {
        TaoGroupSyncIO(
            keyChains: scope.keyChains,
            revisions: { [weak self] groupID in
                guard let self else { throw CancellationError() }
                // docs/protocol.md "We's signed member list": We's chain has a route of its own.
                let path = groupID == TaoWe.chatID ? "/v1/we/revisions" : "/v1/groups/\(groupID)/revisions"
                return try await self.signedRequest(method: "GET", path: path, body: Data())
            },
            knownSigningKey: { [weak self] accountID in
                self?.knownSigningKey(for: accountID)
            },
            lookupSigningKey: { [weak self] accountID in
                await self?.lookUpSigningKey(accountID)
            }
        )
    }

    /// `GET /v1/accounts/{id}`, which brings the account's key chain along (`TaoKeyChains`).
    func lookUpSigningKey(_ accountID: String) async -> String? {
        guard let payload: AccountPublicPayload = try? await signedRequest(
            method: "GET", path: "/v1/accounts/\(accountID)", body: Data()
        ) else { return nil }
        fetchedSigningKeys[accountID] = payload.signingPublicKey
        return payload.signingPublicKey
    }

    func applyGroupSync(_ result: TaoGroupSyncResult) {
        for line in result.log { status = line }
        for accountID in result.newlyHeld {
            status = String(localized: "\(groupMemberName(accountID))'s security key changed: copies to this member wait until you compare the safety code or accept it.", comment: "Status line")
        }
        // The copies held and the lines noted while the sync was reading the broker stay.
        var state = result.state
        state.held = groupsState.held
        state.notices = groupsState.notices
        let changed = groupsState != state || accountPins != result.pins
        groupsState = state
        accountPins = result.pins
        for groupID in result.leftNow { removeGroupConversation(groupID) }
        syncGroupConversations()
        if changed { saveSnapshot() }
        releaseHeldSharedCopies()
    }

    /// Every group this account sees has its chat; a group it left has none.
    func syncGroupConversations() {
        var changed = false
        guard let own = account?.accountID else { return }
        for record in groupsState.chatGroups(ownAccountID: own) {
            if let index = contacts.firstIndex(where: { $0.id == record.groupID }) {
                if contacts[index].displayName != record.title {
                    contacts[index].displayName = record.title
                    changed = true
                }
            } else {
                contacts.append(.group(record))
                changed = true
            }
        }
        for groupID in groupsState.left where contacts.contains(where: { $0.id == groupID }) {
            removeGroupConversation(groupID)
            changed = true
        }
        if changed { saveSnapshot() }
    }

    /// A group copy from a group this device does not know, or an author its chain does not name: read
    /// the groups again, at most once a minute.
    func refreshGroupsForUnknown() {
        guard groupsReachBroker, Date().timeIntervalSince(lastGroupsRefreshForUnknown) > 60 else { return }
        lastGroupsRefreshForUnknown = Date()
        Task { [weak self] in try? await self?.loadGroups() }
    }

    /// After an inbox poll: the groups changed when the inbox shows another revision.
    func noteInboxGroupsRevision(_ revision: Int?) {
        guard let revision, revision > groupsState.revision, supportsGroups else { return }
        Task { [weak self] in
            try? await self?.loadGroups()
            // docs/protocol.md "We's signed member list": the same signal says We's signed list (or,
            // for the admin, Server Admin's list) changed.
            await self?.refreshWe()
        }
    }

    // MARK: Groups receiving (docs/group-chats.md §4.3)

    /// A copy whose markers named a group: checked against the group's chain (the author was a member
    /// when the broker stored it), then shown as We shows its copies. `unknownGroup` asks the caller
    /// to read the groups once before dropping it.
    @discardableResult
    func ingestGroupCopy(
        _ envelope: MessageEnvelopePayload, plaintext: Data, probe: TaoPlaintextProbe, groupID: String,
        ownAccountID: String, fromHistory: Bool, legacyServerSequence: Int? = nil
    ) -> TaoGroupIngest {
        guard let record = groupRecord(groupID) else {
            refreshGroupsForUnknown()
            return .unknownGroup
        }
        if groupsState.left.contains(groupID) { return .dropped }
        let isOwn = envelope.senderAccountID == ownAccountID
        // docs/protocol.md "The chat's revision in a payload": the author is judged by the revision
        // the copy names, never by the broker's server_sequence alone.
        if !isOwn {
            let legacyHolds = record.isMember(envelope.senderAccountID, atServerSequence: envelope.serverSequence ?? legacyServerSequence)
            guard judgeSharedCopy(
                envelope, chatID: groupID, plaintext: plaintext, verdict: groupCopyVerdict(envelope, plaintext: plaintext, record: record),
                legacyHolds: legacyHolds, fromHistory: fromHistory, legacyServerSequence: legacyServerSequence
            ) else { return .dropped }
        }
        return ingestSharedCopy(envelope, chatID: groupID, plaintext: plaintext, probe: probe, ownAccountID: ownAccountID,
                                fromHistory: fromHistory, legacyServerSequence: legacyServerSequence) ? .taken : .dropped
    }

    // MARK: The chat's revision in a payload (docs/protocol.md)

    /// The verdict on a group copy by the revision its payload names, against the group's checked chain.
    func groupCopyVerdict(_ envelope: MessageEnvelopePayload, plaintext: Data, record: TaoGroupRecord) -> TaoChatRevisionVerdict {
        TaoGroups.chatRevisionVerdict(author: envelope.senderAccountID, named: TaoChatRevision.named(in: plaintext),
                                      revisions: record.revisions, leaves: record.leaves, sentAt: envelope.sentAt)
    }

    /// The same for We, against the signed lists this device checked (none before the first).
    func weCopyVerdict(_ envelope: MessageEnvelopePayload, plaintext: Data) -> TaoChatRevisionVerdict {
        let revisions = weState?.revisions ?? weState?.document.map { [TaoGroupRevisionRecord(document: $0, afterSequence: 0)] } ?? []
        return TaoGroups.chatRevisionVerdict(author: envelope.senderAccountID, named: TaoChatRevision.named(in: plaintext),
                                             revisions: revisions, leaves: [], sentAt: envelope.sentAt)
    }

    /// Whether another author's copy of a group or We goes on into the chat, by `verdict`; what it
    /// does not show is acknowledged by the caller. `legacyHolds` is the old rule — the author was
    /// a member when the broker stored the copy — which judges a copy without `chat_revision` and,
    /// for one that names a revision, only makes the device read the chat's members again.
    func judgeSharedCopy(
        _ envelope: MessageEnvelopePayload, chatID: String, plaintext: Data, verdict: TaoChatRevisionVerdict,
        legacyHolds: Bool, fromHistory: Bool, legacyServerSequence: Int?
    ) -> Bool {
        let isWe = chatID == TaoWe.chatID
        let author = envelope.senderAccountID
        let chatName = isWe ? TaoWe.displayName : (groupRecord(chatID)?.title ?? chatID)
        func refresh() {
            if isWe { refreshWeForUnknownAuthor() } else { refreshGroupsForUnknown() }
        }
        func note(_ kind: TaoSharedChatNotice.Kind) {
            guard TaoPlaintextProbe(plaintext).v1Kind == TaoGroups.messageKind else { return }
            // A history replay meets the same copy at every launch: one line, one save.
            if TaoSharedChatHold.note(TaoSharedChatNotice(
                id: envelope.messageID, chatID: chatID, kind: kind, authorAccountID: author,
                afterSequence: TaoSharedChatHold.afterSequence(envelope.serverSequence ?? legacyServerSequence)
            ), in: &groupsState) {
                saveSnapshot()
            }
        }
        switch verdict {
        case .accept:
            if !legacyHolds { refresh() }
            return true
        case .legacy:
            guard legacyHolds else {
                status = "Dropped a copy in \(chatName) from \(shortAccount(author)), who was not a member then."
                refresh()
                return false
            }
            return true
        case .hold:
            guard let encoded = try? JSONEncoder().encode(envelope) else { return false }
            if TaoSharedChatHold.hold(TaoHeldSharedCopy(
                chatID: chatID, messageID: envelope.messageID, envelope: encoded, plaintext: plaintext, heldAt: Date(),
                fromHistory: fromHistory, legacyServerSequence: legacyServerSequence
            ), in: &groupsState) {
                saveSnapshot()
            }
            status = "A copy in \(chatName) from \(shortAccount(author)) waits for a member list this device has not read yet."
            refresh()
            return false
        case .mismatch:
            status = "Dropped a copy in \(chatName) from \(shortAccount(author)): the member list it names is not this chat's."
            refresh()
            return false
        case .notMember:
            status = "Dropped a copy in \(chatName) from \(shortAccount(author)), who is not in the member list it names."
            return false
        case .removed:
            status = "Dropped a copy in \(chatName) from \(shortAccount(author)), who is no longer a member."
            note(.removed)
            return false
        case .outdated:
            status = "Dropped a copy in \(chatName) from \(shortAccount(author)): its TaoS names no member list."
            note(.outdated)
            return false
        }
    }

    /// The held copies judged again — after the groups or We changed: one whose revision came goes
    /// on into its chat (or is dropped by what it now is); one still waiting stays, until a week
    /// after it came, when it is dropped with a line.
    func releaseHeldSharedCopies(now: Date = Date()) {
        guard let own = account?.accountID, !groupsState.held.isEmpty else { return }
        let held = groupsState.held
        var keep: [TaoHeldSharedCopy] = []
        var release: [TaoHeldSharedCopy] = []
        var expired: [TaoHeldSharedCopy] = []
        for copy in held {
            guard let envelope = copy.envelopePayload else { continue }
            let verdict: TaoChatRevisionVerdict?
            if copy.chatID == TaoWe.chatID {
                verdict = weCopyVerdict(envelope, plaintext: copy.plaintext)
            } else {
                verdict = groupRecord(copy.chatID).map { groupCopyVerdict(envelope, plaintext: copy.plaintext, record: $0) }
            }
            if verdict == .hold || verdict == nil {
                if now.timeIntervalSince(copy.heldAt) >= TaoSharedChatHold.keptFor { expired.append(copy) } else { keep.append(copy) }
            } else {
                release.append(copy)
            }
        }
        guard keep.count != held.count else { return }
        groupsState.held = keep
        for copy in expired where copy.isMessage {
            guard let envelope = copy.envelopePayload else { continue }
            TaoSharedChatHold.note(TaoSharedChatNotice(
                id: copy.messageID, chatID: copy.chatID, kind: .expired, authorAccountID: envelope.senderAccountID,
                afterSequence: TaoSharedChatHold.afterSequence(copy.serverSequence)
            ), in: &groupsState)
        }
        for copy in release {
            guard let envelope = copy.envelopePayload else { continue }
            let probe = TaoPlaintextProbe(copy.plaintext)
            if copy.chatID == TaoWe.chatID {
                ingestWeCopy(envelope, plaintext: copy.plaintext, probe: probe, ownAccountID: own,
                             fromHistory: copy.fromHistory, legacyServerSequence: copy.legacyServerSequence)
            } else {
                ingestGroupCopy(envelope, plaintext: copy.plaintext, probe: probe, groupID: copy.chatID, ownAccountID: own,
                                fromHistory: copy.fromHistory, legacyServerSequence: copy.legacyServerSequence)
            }
        }
        saveSnapshot()
    }

    // MARK: Groups sending (docs/group-chats.md §6.2, §7.1)

    /// What a message, reaction or edit in a group refers to: its author and whom it was addressed to.
    func groupMessageRef(chatID: String, target: String?) -> TaoGroupMessageRef? {
        guard let target, let own = account?.accountID,
              let message = messagesByContact[chatID]?.first(where: { $0.clientMessageID == target || $0.transportMessageID == target })
        else { return nil }
        return TaoGroupMessageRef(authorAccountID: message.isOutgoing ? own : (message.authorAccountID ?? ""),
                                  addressedTo: message.sharedAddressedTo)
    }

    /// The `@` candidates of a group: its bot and its people, with the names they show.
    func groupMentionCandidates(_ groupID: String) -> [TaoGroupMentions.Candidate] {
        guard let record = groupRecord(groupID) else { return [] }
        let membership = record.membership()
        var candidates = membership.members.map {
            TaoGroupMentions.Candidate(accountID: $0, name: groupMemberName($0), isBot: false)
        }
        if let bot = membership.botAccountID {
            candidates.append(TaoGroupMentions.Candidate(accountID: bot, name: groupMemberName(bot), isBot: true))
        }
        return candidates
    }

    /// `addressed_to` of a draft in a group (docs/group-chats.md §5.4): the `@Name` tokens it holds,
    /// and the bot when it replies in the bot's thread.
    func groupAddressedTo(_ groupID: String, text: String, threadRootID: String?, replyToAuthor: String? = nil) -> [String] {
        guard let own = account?.accountID, let record = groupRecord(groupID) else { return [] }
        let candidates = groupMentionCandidates(groupID)
        return TaoGroups.addressedTo(
            sender: own, mentioned: TaoGroupMentions.mentioned(in: text, candidates: candidates),
            botAccountID: record.botAccountID, threadRoot: groupMessageRef(chatID: groupID, target: threadRootID),
            replyToAuthor: replyToAuthor
        )
    }

    /// "{bot} will read this and the group's conversation", while a draft is addressed to the bot.
    func groupBotNotice(_ groupID: String, text: String, threadRootID: String?) -> String? {
        guard let bot = groupRecord(groupID)?.botAccountID,
              groupAddressedTo(groupID, text: text, threadRootID: threadRootID,
                               replyToAuthor: composerReply(groupID, threadRootID: threadRootID)?.authorAccountID)
                .contains(bot) else { return nil }
        return TaoGroupText.botReads(groupMemberName(bot))
    }

    /// The history package for the bot's copy of `message` (docs/group-chats.md §7.1): the group as
    /// this device holds it before the message, after the last message somebody addressed to the bot.
    func groupBotHistory(_ groupID: String, before message: Message) -> [TaoGroupHistoryEntry] {
        guard let own = account?.accountID, let bot = groupRecord(groupID)?.botAccountID else { return [] }
        let timeline = messagesByContact[groupID, default: []]
            .filter { $0.id != message.id && $0.timestamp <= message.timestamp }
            .compactMap { item -> TaoGroupTimelineItem? in
                guard let id = item.clientMessageID ?? item.transportMessageID else { return nil }
                let plaintext = encodeHistoryMessagePlaintext(item, chat: groupID)
                return TaoGroupTimelineItem(
                    entry: TaoGroupHistoryEntry(
                        clientMessageID: id, authorAccountID: item.isOutgoing ? own : (item.authorAccountID ?? ""),
                        sentAt: Int(item.timestamp.timeIntervalSince1970 * 1000), text: item.text,
                        threadRootID: item.threadRootMessageID, attachments: plaintext.flatMap(TaoGroupSend.attachments(in:))
                    ),
                    addressedTo: item.sharedAddressedTo
                )
            }
        return TaoGroups.botHistory(timeline, botAccountID: bot)
    }


    /// Seals the pending group message for every member still owed a copy. True once every person of
    /// the effective membership has one, but those whose keys are held aside (their copies wait in
    /// `groupHeldCopies` until the key is accepted).
    func sendGroupCopies(messageID: UUID, groupID: String) async throws -> Bool {
        guard let account, let message = message(withID: messageID), message.deliveryState == .pending else { return true }
        let plaintext = try encodeChatMessagePlaintext(message, chat: groupID, useOutboundText: true)
        // `addressed_to` is fixed when the message first goes (docs/group-chats.md §7.1: an edit
        // never adds an addressee).
        var addressed = message.sharedAddressedTo
        if addressed.isEmpty {
            addressed = groupAddressedTo(groupID, text: message.text, threadRootID: message.threadRootMessageID,
                                         replyToAuthor: message.replyTo?.authorAccountID)
            if !addressed.isEmpty { updateMessage(messageID: messageID) { $0.sharedAddressedTo = addressed } }
        }
        let bot = groupRecord(groupID)?.botAccountID
        let sealForBot = TaoGroups.sealsForBot(kind: TaoGroups.messageKind, addressedTo: addressed, botAccountID: bot)
        let people = TaoGroupSend.plaintext(plaintext, addressedTo: addressed)
        let botCopy = sealForBot ? TaoGroupSend.plaintext(plaintext, addressedTo: addressed,
                                                          history: groupBotHistory(groupID, before: message)) : nil
        var accepted = weAcceptedRecipients[messageID] ?? []
        let outcome: (own: TaoWeCopyAcceptedPayload?, complete: Bool, held: [String])
        do {
            outcome = try await sendGroupCopies(of: people, groupID: groupID, accepted: &accepted, ownAccountID: account.accountID,
                                                sealForBot: sealForBot, botPlaintext: botCopy)
        } catch {
            weAcceptedRecipients[messageID] = accepted
            throw error
        }
        weAcceptedRecipients[messageID] = accepted
        guard outcome.complete else { return false }
        weAcceptedRecipients[messageID] = nil
        if !outcome.held.isEmpty { groupHeldCopies[messageID.uuidString] = outcome.held }
        guard self.message(withID: messageID) != nil else { return true }
        markMessageSent(
            messageID: messageID,
            transportMessageID: outcome.own?.messageID ?? message.clientMessageID ?? messageID.uuidString,
            serverSequence: outcome.own?.serverSequence
        )
        return true
    }

    /// Seals `plaintext` for every member of the checked document not in `accepted` yet — the people,
    /// and the bot when `sealForBot` — and sends the copies (`POST /v1/groups/{id}/messages`); a
    /// refused copy or a member without one reads the groups again, at most `TaoWe.membershipRounds`
    /// times. A copy goes only to an account the document lists, whatever the broker names.
    func sendGroupCopies(
        of plaintext: Data, groupID: String, accepted: inout Set<String>, ownAccountID: String,
        sealForBot: Bool, botPlaintext: Data? = nil
    ) async throws -> (own: TaoWeCopyAcceptedPayload?, complete: Bool, held: [String]) {
        guard let account, account.accountID == ownAccountID else { throw TaoClientError.missingAccount }
        if groupRecord(groupID) == nil { try await loadGroups() }
        var ownCopy: TaoWeCopyAcceptedPayload?
        var held: [String] = []
        for _ in 0..<TaoWe.membershipRounds {
            guard let record = groupRecord(groupID), record.canWrite(ownAccountID: ownAccountID) else {
                throw TaoClientError.server(groupReadOnlyText(groupID) ?? TaoGroupText.notInGroup)
            }
            var plan = TaoGroupSend.plan(record, ownAccountID: ownAccountID, sealForBot: sealForBot, accepted: accepted,
                                         keys: pinnedKeys(for:))
            if !plan.unknown.isEmpty {
                for accountID in plan.unknown { await pinKeysFromLookup(accountID) }
                plan = TaoGroupSend.plan(record, ownAccountID: ownAccountID, sealForBot: sealForBot, accepted: accepted,
                                         keys: pinnedKeys(for:))
            }
            held = plan.held
            guard !plan.seal.isEmpty else { break }
            var changed = false
            // docs/protocol.md "The chat's revision in a payload": every copy names the revision it
            // is sealed under, read again after the group changed under the send.
            let revision = TaoChatRevision(record.latest)
            let copies = try account.chatCopies(
                plaintext: TaoChatRevision.stamp(plaintext, with: revision), deviceID: deviceID, chatID: groupID,
                members: plan.seal, botAccountID: record.botAccountID,
                botPlaintext: botPlaintext.map { TaoChatRevision.stamp($0, with: revision) }, clock: scope.clock
            )
            for batch in TaoWe.batches(copies) {
                // The account was stopped or switched: no copy of its goes out any more.
                try Task.checkCancellation()
                let response: TaoWeSendResponsePayload = try await signedJSON(
                    method: "POST", path: "/v1/groups/\(groupID)/messages", payload: TaoWeSendRequestPayload(copies: batch)
                )
                for copy in response.accepted {
                    accepted.insert(copy.recipientAccountID)
                    if copy.recipientAccountID == ownAccountID { ownCopy = copy }
                }
                accepted.formUnion(TaoWe.frozenRecipients(response))
                changed = changed || response.membershipChanged
            }
            guard changed else { break }
            try await loadGroups()
        }
        guard let record = groupRecord(groupID) else { return (ownCopy, true, held) }
        return (ownCopy, TaoGroupSend.owedPeople(record, held: Set(held)).isSubset(of: accepted), held)
    }

    /// The keys of an account a group names but this device has not pinned: looked up and pinned as a
    /// group member's are (trust on first use, held aside when they differ).
    func pinKeysFromLookup(_ accountID: String) async {
        guard let payload: AccountPublicPayload = try? await signedRequest(
            method: "GET", path: "/v1/accounts/\(accountID)", body: Data()
        ) else { return }
        if case .held(true) = accountPins.offer(
            accountID: accountID, signingPublicKey: payload.signingPublicKey,
            encryptionPublicKey: payload.encryptionPublicKey, keyBundle: payload.keyBundle,
            bundleRequired: requiresKeyBundle, chains: scope.keyChains
        ) {
            status = String(localized: "\(groupMemberName(accountID))'s security key changed.", comment: "Status line")
        }
        saveSnapshot()
    }

    /// A reaction, an edit or a tombstone in a group: one copy per member, the bot's by
    /// `sealsForBot`. True once every person has one.
    @discardableResult
    func sendGroupUpdate(_ plaintext: Data, groupID: String, kind: String, target: TaoGroupMessageRef?,
                         accepted: inout Set<String>) async throws -> Bool {
        guard let own = account?.accountID else { throw TaoClientError.missingAccount }
        let sealForBot = TaoGroups.sealsForBot(kind: kind, addressedTo: [], botAccountID: groupRecord(groupID)?.botAccountID, target: target)
        return try await sendGroupCopies(of: plaintext, groupID: groupID, accepted: &accepted, ownAccountID: own,
                                         sealForBot: sealForBot).complete
    }

    func sendGroupUpdate(_ plaintext: Data, groupID: String, kind: String, targetID: String, failure: String) async {
        guard groupsReachBroker else { return }
        do {
            if !isHermeticLaunch { try await ensureServerReady() }
            var accepted = blockedSkippedByUpdate(plaintext)
            try await sendGroupUpdate(plaintext, groupID: groupID, kind: kind,
                                      target: groupMessageRef(chatID: groupID, target: targetID), accepted: &accepted)
        } catch {
            reportShared("\(failure): \(error.localizedDescription)", kind: .error, contactID: groupID)
        }
    }

    // MARK: Keys held aside (docs/group-chats.md §4.2)

    /// **Accept New Key** for a group member who is not a contact; the copies that waited for it go.
    func acceptGroupMemberKey(_ accountID: String) {
        if let contact = contacts.first(where: { $0.accountID == accountID && !$0.isSharedChat }), contact.pendingKeys != nil {
            acceptPendingKeys(for: contact.id)
        } else if accountPins.acceptPending(accountID, chains: scope.keyChains) {
            saveSnapshot()
            reportShared(String(localized: "New key accepted for \(groupMemberName(accountID)).",
                                comment: "Toast after the person accepts a contact's changed key"),
                         kind: .success)
        }
        Task { [weak self] in await self?.sendHeldGroupCopies(to: accountID) }
    }

    /// The copies of sent group messages that waited for `accountID`'s key, sealed to it now under
    /// the same `client_message_id`.
    func sendHeldGroupCopies(to accountID: String) async {
        guard let own = account?.accountID, groupsReachBroker, pinnedKeys(for: accountID)?.isHeld == false else { return }
        for (key, held) in groupHeldCopies where held.contains(accountID) {
            guard let messageID = UUID(uuidString: key), let message = message(withID: messageID),
                  let record = groupRecord(message.contactID) else {
                groupHeldCopies[key] = nil
                continue
            }
            do {
                let raw = try encodeChatMessagePlaintext(message, chat: message.contactID, useOutboundText: false)
                let plaintext = TaoGroupSend.plaintext(raw, addressedTo: message.sharedAddressedTo)
                var accepted = Set(record.memberIDs).subtracting([accountID])
                _ = try await sendGroupCopies(of: plaintext, groupID: message.contactID, accepted: &accepted,
                                              ownAccountID: own, sealForBot: false)
                if accepted.contains(accountID) {
                    let rest = held.filter { $0 != accountID }
                    groupHeldCopies[key] = rest.isEmpty ? nil : rest
                }
            } catch {
                status = "A held copy for \(groupMemberName(accountID)) did not go: \(error.localizedDescription)"
            }
        }
        saveSnapshot()
    }

    /// Mark as Verified on a member's card: a contact's mark, else the shared pin's.
    func setGroupMemberVerified(_ verified: Bool, accountID: String) {
        if contacts.contains(where: { $0.accountID == accountID && !$0.isSharedChat }) {
            setKeysVerified(verified, for: accountID)
        } else {
            accountPins.setVerified(verified, for: accountID)
            saveSnapshot()
        }
    }

    /// The 60 digits with a group member (docs/group-chats.md §4.2), from the keys pinned here.
    func memberSafetyCode(_ accountID: String) -> String? {
        guard let account, let keys = pinnedKeys(for: accountID), let signing = keys.signingPublicKey else { return nil }
        return TaoSafetyCode.digits(signingA: account.signingPublicKey, encryptionA: account.encryptionPublicKey,
                                    signingB: signing, encryptionB: keys.encryptionPublicKey)
    }

    /// The QR of a member's card: `taos://safety-code/{own}/{member}/{digits}`.
    func memberSafetyCodeLink(_ accountID: String) -> String? {
        guard let account, let digits = memberSafetyCode(accountID) else { return nil }
        return TaoKeyPinning.link(ownAccountID: account.accountID, contactAccountID: accountID, digits: digits)
    }

    /// **Accept Admin** (rule 3): this group's other admin is taken; sending is no longer paused.
    func acceptGroupAdmin(_ groupID: String) {
        guard groupsState.groups[groupID] != nil else { return }
        groupsState.groups[groupID]?.adminAccepted = true
        saveSnapshot()
    }

    // MARK: Leaving (docs/group-chats.md §6.2)

    func beginLeaveGroup(_ groupID: String) {
        guard groupRecord(groupID) != nil else { return }
        leaveGroupRequestID = groupID
    }

    /// The leave statement, signed and sent; the chat goes from this device and, through `GET
    /// /v1/groups`, from the account's other devices. What was not sent to the group is dropped.
    func leaveGroup(_ groupID: String) async {
        leaveGroupRequestID = nil
        guard let account, let record = groupRecord(groupID) else { return }
        let title = record.title
        do {
            if groupsReachBroker {
                if !isHermeticLaunch { try await ensureServerReady() }
                var revision = record.latest.revision
                for attempt in 0..<2 {
                    let statement = try account.signGroupLeave(groupID: groupID, revision: revision, issuedAt: scope.clock.sentAtNow())
                    do {
                        let _: TaoGroupViewPayload = try await signedJSON(
                            method: "POST", path: "/v1/groups/\(groupID)/leave", payload: TaoGroupLeaveRequestPayload(statement: statement)
                        )
                        break
                    } catch TaoClientError.server(let message) where message.contains("revision conflict") && attempt == 0 {
                        try await loadGroups()
                        revision = groupRecord(groupID)?.latest.revision ?? revision
                    }
                }
            }
            groupsState.left.insert(groupID)
            removeGroupConversation(groupID)
            reportShared(TaoGroupText.left(title), kind: .success)
            Task { [weak self] in try? await self?.loadGroups() }
        } catch {
            reportShared(TaoGroupText.leavingFailed(error.localizedDescription), kind: .error, contactID: groupID)
        }
    }

    // MARK: The admin's screens (docs/group-chats.md §6.4)

    /// The people of the server for the member picker (`GET /v1/server-admin`), this account first.
    func loadGroupCandidates() async -> [TaoServerAdminPeoplePayload.Person] {
        guard isGroupManager else { return [] }
        var people = demoGroupCandidatePeople ?? []
        if demoGroupCandidatePeople == nil {
            let payload: TaoServerAdminPeoplePayload? = try? await signedRequest(method: "GET", path: "/v1/server-admin", body: Data())
            // docs/client.md "Technical accounts": no technical account in the picker, whether the
            // row or the roster says so.
            people = (payload?.people ?? []).filter { !$0.isTechnical && !isTechnicalContact($0.accountID) }
        }
        let own = account?.accountID
        return people.sorted { lhs, rhs in
            if (lhs.accountID == own) != (rhs.accountID == own) { return lhs.accountID == own }
            return (lhs.displayName ?? lhs.accountID).localizedStandardCompare(rhs.displayName ?? rhs.accountID) == .orderedAscending
        }
    }

    /// **Create**: revision 1 signed and sent; the chat opens when this account is in the group,
    /// Group Info otherwise. Returns the new group's id.
    @discardableResult
    func createGroup(title: String, members: [String], includeBot: Bool) async -> String? {
        guard let account, isGroupManager else { return nil }
        let document = TaoGroupAdmin.newGroup(
            title: title, members: members, bot: includeBot ? groupsState.groupBot?.accountID : nil, admin: account.accountID, now: scope.clock.sentAtNow()
        )
        do {
            if !isHermeticLaunch { try await ensureServerReady() }
            let signed = try account.signGroupDocument(document)
            let _: TaoGroupViewPayload = try await signedJSON(
                method: "PUT", path: "/v1/groups/\(signed.groupID)", payload: TaoGroupPutPayload(document: signed, readd: [])
            )
            try await loadGroups()
            if signed.members.contains(account.accountID) {
                openNewlyCreatedGroup(signed.groupID)
            } else {
                groupInfoID = signed.groupID
            }
            return signed.groupID
        } catch {
            reportShared(TaoGroupText.createFailed(error.localizedDescription), kind: .error)
            return nil
        }
    }

    func renameGroup(_ groupID: String, to title: String) async {
        await changeGroup(groupID) { $0.title = TaoGroups.trimmedTitle(title) }
    }

    func addGroupMembers(_ groupID: String, _ accountIDs: [String], includeBot: Bool? = nil) async {
        let readd = groupRecord(groupID).map { record in
            accountIDs.filter { id in record.currentLeaves.contains { $0.accountID == id } }
        } ?? []
        await changeGroup(groupID, readd: readd) { document in
            document.members = Array(Set(document.members).union(accountIDs))
            if let includeBot { document.botAccountID = includeBot ? (self.groupsState.groupBot?.accountID ?? document.bot) : nil }
        }
    }

    func removeGroupMember(_ groupID: String, _ accountID: String) async {
        await changeGroup(groupID) { document in
            document.members.removeAll { $0 == accountID }
            if document.bot == accountID { document.botAccountID = nil }
            if document.members.isEmpty { document.archived = true }
        }
    }

    func setGroupArchived(_ groupID: String, _ archived: Bool) async {
        await changeGroup(groupID) { $0.archived = archived }
    }

    /// One admin edit as the next revision, signed and sent. A `409` (another edit came first) reads
    /// the group again and applies the edit to the new latest revision, once.
    func changeGroup(_ groupID: String, readd: [String] = [], _ change: @escaping (inout TaoGroupDocument) -> Void) async {
        guard let account, isGroupManager else { return }
        do {
            if !isHermeticLaunch { try await ensureServerReady() }
            try await putNextRevision(groupID, account: account, readd: readd, change)
        } catch {
            reportShared(TaoGroupText.changeFailed(error.localizedDescription), kind: .error, contactID: groupID)
        }
    }

    func putNextRevision(
        _ groupID: String, account: TaoAccount, readd: [String], _ change: (inout TaoGroupDocument) -> Void
    ) async throws {
        for attempt in 0..<2 {
            guard let record = groupRecord(groupID) else { throw TaoClientError.server(String(localized: "The group was not found.", comment: "Reason of a failed group action")) }
            let document = try account.signGroupDocument(TaoGroupAdmin.next(after: record.latest, now: scope.clock.sentAtNow(), change))
            do {
                let _: TaoGroupViewPayload = try await signedJSON(
                    method: "PUT", path: "/v1/groups/\(groupID)", payload: TaoGroupPutPayload(document: document, readd: readd)
                )
                try await loadGroups()
                return
            } catch TaoClientError.server(let message) where message.contains("revision conflict") && attempt == 0 {
                try await loadGroups()
            }
        }
    }

    /// The admin's client, after every sync: a group with leaves against its latest revision or
    /// deleted accounts gets the next revision without them, silently (docs/group-chats.md §6.2).
    func issueGroupCleanupRevisions() async {
        guard let account, isGroupManager, groupsReachBroker, !isIssuingGroupCleanup else { return }
        isIssuingGroupCleanup = true
        defer { isIssuingGroupCleanup = false }
        var issued = false
        for record in groupsState.groups.values where record.adminAccountID == account.accountID {
            guard TaoGroupAdmin.cleanup(record, deleted: Set(record.deleted ?? []), now: scope.clock.sentAtNow()) != nil else { continue }
            do {
                for attempt in 0..<2 {
                    guard let current = groupRecord(record.groupID),
                          let next = TaoGroupAdmin.cleanup(current, deleted: Set(current.deleted ?? []), now: scope.clock.sentAtNow()) else { break }
                    let signed = try account.signGroupDocument(next)
                    do {
                        let _: TaoGroupViewPayload = try await signedJSON(
                            method: "PUT", path: "/v1/groups/\(record.groupID)", payload: TaoGroupPutPayload(document: signed, readd: [])
                        )
                        break
                    } catch TaoClientError.server(let message) where message.contains("revision conflict") && attempt == 0 {
                        let list: TaoGroupsListPayload = try await signedRequest(method: "GET", path: "/v1/groups", body: Data())
                        applyGroupSync(await TaoGroupSync.apply(
                            list, to: groupsState, pins: accountPins, ownAccountID: account.accountID,
                            contactIDs: Set(contacts.filter { !$0.isSharedChat }.map(\.accountID)), io: groupSyncIO()
                        ))
                    }
                }
                issued = true
            } catch {
                status = "The group \(record.title) was not cleaned up: \(error.localizedDescription)"
            }
        }
        if issued, let list: TaoGroupsListPayload = try? await signedRequest(method: "GET", path: "/v1/groups", body: Data()) {
            applyGroupSync(await TaoGroupSync.apply(
                list, to: groupsState, pins: accountPins, ownAccountID: account.accountID,
                contactIDs: Set(contacts.filter { !$0.isSharedChat }.map(\.accountID)), io: groupSyncIO()
            ))
        }
    }

    /// docs/client.md "Retired keys", "The admin signs its groups again": after every groups read —
    /// at start, and so after this account's keys changed — each group and We this account administers
    /// whose latest revision does not verify under its current key gets the next revision with the same
    /// content, signed with it, silently. A `409` reads again and tries once more; any other failure
    /// waits for the next read.
    func resignAdministeredGroups() async {
        guard let account, groupsReachBroker, !isIssuingGroupCleanup else { return }
        let own = account.accountID
        let pending = TaoAdminResign.groups(groupsState, ownAccountID: own, signingPublicKey: account.signingPublicKey, now: scope.clock.sentAtNow())
        let we = TaoAdminResign.we(weState, ownAccountID: own, signingPublicKey: account.signingPublicKey, now: scope.clock.sentAtNow())
        guard !pending.isEmpty || we != nil else { return }
        isIssuingGroupCleanup = true
        defer { isIssuingGroupCleanup = false }
        var issued = false
        for (groupID, first) in pending {
            var next = first
            do {
                for attempt in 0..<2 {
                    do {
                        let _: TaoGroupViewPayload = try await signedJSON(
                            method: "PUT", path: "/v1/groups/\(groupID)",
                            payload: TaoGroupPutPayload(document: try account.signGroupDocument(next), readd: [])
                        )
                        issued = true
                        break
                    } catch TaoClientError.server(let message) where message.contains("revision conflict") && attempt == 0 {
                        let list: TaoGroupsListPayload = try await signedRequest(method: "GET", path: "/v1/groups", body: Data())
                        applyGroupSync(await TaoGroupSync.apply(
                            list, to: groupsState, pins: accountPins, ownAccountID: own,
                            contactIDs: Set(contacts.filter { !$0.isSharedChat }.map(\.accountID)), io: groupSyncIO()
                        ))
                        guard let fresh = TaoAdminResign.groups(groupsState, ownAccountID: own, signingPublicKey: account.signingPublicKey, now: scope.clock.sentAtNow())
                            .first(where: { $0.groupID == groupID }) else { break }
                        next = fresh.document
                    }
                }
            } catch {
                status = "The group \(groupID) was not signed again: \(error.localizedDescription)"
            }
        }
        if var next = we {
            do {
                for attempt in 0..<2 {
                    do {
                        let payload: TaoWeChatSignedPayload = try await signedJSON(
                            method: "PUT", path: "/v1/we/document",
                            payload: TaoWeDocumentPutPayload(document: try account.signGroupDocument(next))
                        )
                        await applyWeSigned(payload, owner: own, signs: false)
                        break
                    } catch TaoClientError.server(let message) where message.contains("revision conflict") && attempt == 0 {
                        let payload: TaoWeChatSignedPayload = try await signedRequest(method: "GET", path: "/v1/we", body: Data())
                        await applyWeSigned(payload, owner: own, signs: false)
                        guard let fresh = TaoAdminResign.we(weState, ownAccountID: own, signingPublicKey: account.signingPublicKey, now: scope.clock.sentAtNow())
                        else { break }
                        next = fresh
                    }
                }
            } catch {
                status = "We was not signed again: \(error.localizedDescription)"
            }
        }
        if issued, let list: TaoGroupsListPayload = try? await signedRequest(method: "GET", path: "/v1/groups", body: Data()) {
            applyGroupSync(await TaoGroupSync.apply(
                list, to: groupsState, pins: accountPins, ownAccountID: own,
                contactIDs: Set(contacts.filter { !$0.isSharedChat }.map(\.accountID)), io: groupSyncIO()
            ))
        }
    }

    /// The changes a group's chat — or We's — draws, by where they happened, and the frozen line at
    /// the end while the server's admin did not sign it (docs/protocol.md "Handing over to a new
    /// admin").
    func groupEvents(_ groupID: String) -> [TaoGroupEvent] {
        let name: (String) -> String = { [weak self] id in self?.groupMemberName(id) ?? shortAccount(id) }
        if groupID == TaoWe.chatID {
            var events = weState.map { TaoWeEvents.events($0.revisions ?? [], name: name) } ?? []
            if let state = weState, state.isFrozen, let document = state.document, let admin = state.serverAdminAccountID {
                events.append(TaoWeEvents.frozen(document: document, serverAdmin: admin, name: name))
            }
            return TaoSharedChatHold.events(chatID: groupID, state: groupsState, adding: events, name: name)
        }
        guard let record = groupRecord(groupID) else { return [] }
        var events = TaoGroupEvents.events(record, name: name)
        if groupsState.isFrozen(record), let admin = groupsState.admin?.accountID {
            events.append(TaoGroupEvents.frozen(record, serverAdmin: admin, name: name))
        }
        return TaoSharedChatHold.events(chatID: groupID, state: groupsState, adding: events, name: name)
    }
}
