//
//  TaoSharedCoreSync.swift
//  TaoS
//
//  Shared non-UI core protocol logic compiled into both macOS (`TaoClientModel`) and
//  iOS (`TaoIOSModel`):
//  - Key pinning & safety code
//  - Envelope signature verification & signing key lookup
//  - Core message & self-sync sending, account settings & link-preview envelopes
//  - Read-state sync & reporting
//  - AI completion & Mini App broker requests
//

import Foundation

/// What a contact's write tells the person about its keys.
enum TaoContactPinNotice: Equatable {
    /// Another key is held aside (docs/client.md "Key pinning and the safety code", step 2).
    case keyChanged
    /// The first keys came without a signed bundle on a broker with `key-bundle-v2`.
    case unsigned
}

/// The one pin rule of a contact's write, for both models (docs/client.md "Key pinning and the
/// safety code" and "Key rotation"): what is stored for `offered` given `existing`, and what to say.
/// `contact` nil stores nothing; `refusal` says why when the keys are nobody's.
enum TaoContactPin {
    static func resolve<C: TaoSharedContact>(
        _ offered: C, existing: C?, bundleRequired: Bool, chains: TaoKeyChains, now: Date = Date()
    ) -> (contact: C?, notice: TaoContactPinNotice?, refusal: String?) {
        var contact = offered
        contact.keysReissuedAt = existing?.keysReissuedAt
        let decision = TaoKeyPinning.decide(
            pinned: existing.map {
                TaoKeyPinning.Pinned(signingPublicKey: $0.signingPublicKey, encryptionPublicKey: $0.encryptionPublicKey,
                                     keyBundle: $0.keyBundle, unsigned: $0.pendingKeys?.isUnsigned == true)
            },
            offered: TaoKeyPinning.Offered(
                accountID: offered.accountID, signingPublicKey: offered.signingPublicKey,
                encryptionPublicKey: offered.encryptionPublicKey, keyBundle: offered.keyBundle
            ),
            chains: chains,
            bundleRequired: bundleRequired,
            now: now
        )
        switch decision {
        case .apply(let signing, let encryption, let bundle):
            contact.signingPublicKey = signing
            contact.encryptionPublicKey = encryption
            contact.keyBundle = bundle
            if let existing {
                let wasUnsigned = existing.pendingKeys?.isUnsigned == true
                let rotated = existing.encryptionPublicKey != encryption
                // docs/client.md "Key rotation": a rotation along the account's chain is taken, and
                // like any new key it drops the verified mark; the chat says the keys were reissued.
                let chained = signing != nil && existing.signingPublicKey != nil && signing != existing.signingPublicKey
                contact.keysVerifiedAt = rotated || chained ? nil : existing.keysVerifiedAt
                if chained, !wasUnsigned { contact.keysReissuedAt = now }
                contact.pendingKeys = rotated || wasUnsigned || existing.pendingKeys?.encryptionPublicKey == encryption
                    ? nil : existing.pendingKeys
            }
            return (contact, nil, nil)
        case .unsigned(let signing, let encryption):
            let sameHold = existing?.pendingKeys?.isUnsigned == true && existing?.encryptionPublicKey == encryption
            contact.signingPublicKey = signing
            contact.encryptionPublicKey = encryption
            contact.keyBundle = nil
            contact.keysVerifiedAt = existing?.encryptionPublicKey == encryption ? existing?.keysVerifiedAt : nil
            contact.pendingKeys = sameHold ? existing?.pendingKeys : TaoKeyPinning.Pending(
                signingPublicKey: signing, encryptionPublicKey: encryption, keyBundle: nil, seenAt: now, unsigned: true
            )
            return (contact, sameHold ? nil : .unsigned, nil)
        case .hold(let pending):
            guard let existing else { return (nil, nil, nil) }
            contact.signingPublicKey = existing.signingPublicKey
            contact.encryptionPublicKey = existing.encryptionPublicKey
            contact.keyBundle = existing.keyBundle
            contact.keysVerifiedAt = existing.keysVerifiedAt
            contact.pendingKeys = pending
            let isNew = existing.pendingKeys?.encryptionPublicKey != pending.encryptionPublicKey
            return (contact, isNew ? .keyChanged : nil, nil)
        case .refuse(let reason):
            return (nil, nil, reason)
        }
    }
}

/// What asking the broker about a signer again came to (`lookUpSigner`).
enum TaoSignerLookup {
    /// Its keys came, and its chain with them.
    case answered
    /// The broker knows no such account.
    case gone
    /// No answer: nothing is known about the signer's keys yet.
    case unreachable
}

@MainActor
protocol TaoSharedCoreSyncModel: TaoSharedSecurityModel {
    var contacts: [Contact] { get set }
    var baseServerURLString: String { get }
    var accountPins: TaoAccountPinStore { get set }
    var weState: TaoWeState? { get set }
    var fetchedSigningKeys: [String: String] { get set }
    /// When the roster is pulled next; nil: after the next inbox poll.
    var rosterPullDueAt: Date? { get set }
    var reportedUnverifiedSigners: Set<String> { get set }
    var reportedUntrustedWeMembers: Set<String> { get set }
    var readState: TaoReadStateTracker { get set }
    var supportsReadState: Bool { get set }
    var latestInboxReadStateRevision: Int? { get }
    var readStateFlushTask: Task<Void, Never>? { get set }
    var unreadCountsByContact: [String: Int] { get set }
    var firstUnreadMessageIDByContact: [String: UUID] { get set }
    var firstUnreadIsThreadReplyByContact: [String: Bool] { get set }

    func checkNetworkAllowed() throws
    func pinnedKeys(for accountID: String) -> TaoPinnedKeys?
    func refreshWe() async
    func clearThreadReplyNotices(for contactID: String)
    func clearDeliveredNotifications(for contactID: String)
    func unreadAnchorID(for message: Message) -> UUID?
    /// Opens the contact's Contact Info at the safety code, for the person to compare.
    func showSafetyCode(for contactID: String)
}

extension TaoSharedCoreSyncModel {
    // MARK: - Key pinning and the safety code (docs/client.md)

    /// The 60 digits of this account's and `contactID`'s pinned keys; nil without an account, a
    /// contact, or keys that are not 32 bytes each.
    func safetyCode(for contactID: String) -> String? {
        guard let account, let contact = contacts.first(where: { $0.id == contactID }),
              let signing = contact.signingPublicKey else { return nil }
        return TaoSafetyCode.digits(
            signingA: account.signingPublicKey, encryptionA: account.encryptionPublicKey,
            signingB: signing, encryptionB: contact.encryptionPublicKey
        )
    }

    /// The QR of Contact Info: `taos://safety-code/{own}/{contact}/{digits}`.
    func safetyCodeLink(for contactID: String) -> String? {
        guard let account, let digits = safetyCode(for: contactID) else { return nil }
        return TaoKeyPinning.link(ownAccountID: account.accountID, contactAccountID: contactID, digits: digits)
    }

    /// Sending to a contact whose offered keys are held aside is paused: a message would be sealed
    /// to a key nobody vouched for.
    func isSendingPausedByKeyChange(_ contactID: String) -> Bool {
        contacts.first { $0.id == contactID }?.pendingKeys != nil
    }

    /// **Accept new key**: the held keys replace the pin; the verified badge goes with the old key.
    func acceptPendingKeys(for contactID: String) {
        guard let index = contacts.firstIndex(where: { $0.id == contactID }),
              let pending = contacts[index].pendingKeys else { return }
        // docs/client.md "Retired keys", Chains: accepting a key that came with a second chain takes it.
        scope.keyChains.acceptSetAside(contacts[index].accountID, signingPublicKey: pending.signingPublicKey)
        contacts[index].encryptionPublicKey = pending.encryptionPublicKey
        if let signing = pending.signingPublicKey { contacts[index].signingPublicKey = signing }
        contacts[index].keyBundle = pending.keyBundle
        contacts[index].pendingKeys = nil
        contacts[index].keysVerifiedAt = nil
        saveSnapshot()
        reportShared(
            String(localized: "New key accepted for \(contacts[index].displayName).",
                   comment: "Toast after the person accepts a contact's changed key"),
            kind: .success, contactID: contactID
        )
    }

    /// **Mark as verified** after comparing the safety code, or unmark; local to this device.
    func setKeysVerified(_ verified: Bool, for contactID: String) {
        guard let index = contacts.firstIndex(where: { $0.id == contactID }) else { return }
        contacts[index].keysVerifiedAt = verified ? Date() : nil
        // An unsigned hold's keys are the ones the code was computed from: compared, they are vouched for.
        if verified, contacts[index].pendingKeys?.isUnsigned == true { contacts[index].pendingKeys = nil }
        // Compared again after a reissue: the chat's note has done its job.
        if verified { contacts[index].keysReissuedAt = nil }
        saveSnapshot()
    }

    /// The chat's "{name} reissued their keys" note, dismissed.
    func dismissKeysReissued(for contactID: String) {
        guard let index = contacts.firstIndex(where: { $0.id == contactID }),
              contacts[index].keysReissuedAt != nil else { return }
        contacts[index].keysReissuedAt = nil
        saveSnapshot()
    }

    /// The chat's note after a contact's chained rotation (docs/client.md "Key rotation").
    func keysReissuedNote(for contactID: String) -> String? {
        guard let contact = contacts.first(where: { $0.id == contactID }), contact.keysReissuedAt != nil else { return nil }
        return TaoKeyPinText.reissued(contact.displayName)
    }

    /// Whether a contact's held keys are an unsigned first sight rather than a changed key.
    func isKeyUnsigned(_ contactID: String) -> Bool {
        contacts.first { $0.id == contactID }?.pendingKeys?.isUnsigned == true
    }

    /// The status line and toast of a contact write's notice.
    func announcePinNotice(_ notice: TaoContactPinNotice?, name: String, contactID: String) {
        switch notice {
        case .keyChanged:
            status = String(localized: "\(name)'s security key changed: the new key is held until you compare the safety code or accept it.", comment: "Status line")
            reportShared(
                String(localized: "\(name)'s security key has changed.",
                       comment: "Toast when a contact's encryption key differs from the pinned one"),
                kind: .error, contactID: contactID
            )
        case .unsigned:
            status = String(localized: "\(name) has no signed key yet: sending waits until you compare the safety code or accept the key.", comment: "Status line")
            reportShared(TaoKeyPinText.unsignedToast(name), kind: .error, contactID: contactID)
        case nil:
            break
        }
    }

    /// The contact a `taos://safety-code/{a}/{b}/…` is about: the account of the two that is not this
    /// one, when it is a contact here. Nil — after the "another conversation" toast — otherwise.
    private func safetyCodeContactID(accountA: String, accountB: String) -> String? {
        let ownAccountID = account?.accountID
        let contactID: String?
        if let ownAccountID, accountA == ownAccountID {
            contactID = accountB
        } else if let ownAccountID, accountB == ownAccountID {
            contactID = accountA
        } else {
            contactID = nil
        }
        guard let contactID, contacts.contains(where: { $0.id == contactID }) else {
            reportShared(
                String(localized: "This safety code is for another conversation.", comment: "Toast when scanning a safety code QR that does not match any contact on this device"),
                kind: .error
            )
            return nil
        }
        return contactID
    }

    /// A safety code that did **not** come through the in-app camera — a `taos://` link opened
    /// from outside, one tapped in a message, a QR read from a picture — marks nothing. The code is
    /// computed from public keys, so anybody can make a matching one; only the person comparing it
    /// with the other phone may say it matches. It opens the contact's safety code to compare, and
    /// returns that contact (nil when the code is for another conversation).
    @discardableResult
    func openSafetyCodeLink(accountA: String, accountB: String) -> String? {
        guard let contactID = safetyCodeContactID(accountA: accountA, accountB: accountB) else { return nil }
        showSafetyCode(for: contactID)
        return contactID
    }

    /// Verifies a `taos://safety-code/{a}/{b}/{digits}` the **in-app camera** read against the
    /// matching contact (docs/client.md "Key pinning and the safety code"). Never called for a link
    /// or a picture: `openSafetyCodeLink` is.
    func verifyScannedSafetyCode(accountA: String, accountB: String, digits: String) {
        guard let contactID = safetyCodeContactID(accountA: accountA, accountB: accountB) else { return }
        guard let contact = contacts.first(where: { $0.id == contactID }),
              let expected = safetyCode(for: contactID) else {
            reportShared(
                String(localized: "This safety code is for another conversation.", comment: "Toast when scanning a safety code QR that does not match any contact on this device"),
                kind: .error
            )
            return
        }
        if expected == digits {
            setKeysVerified(true, for: contactID)
            reportShared(
                String(localized: "Safety code verified for \(contact.displayName).", comment: "Toast when a scanned safety code QR matches the contact"),
                kind: .success,
                contactID: contactID
            )
        } else {
            reportShared(
                String(localized: "Safety code does not match \(contact.displayName).", comment: "Toast when a scanned safety code QR does not match the contact"),
                kind: .error,
                contactID: contactID
            )
        }
    }

    /// docs/client.md "Key pinning and the safety code", step 4: an account registered before the
    /// bundle existed sends its checkable signature once a launch until the broker shows it. An older
    /// broker has no such route; nothing else depends on the answer.
    func publishKeyBundleIfNeeded() async {
        guard let account, !isHermeticLaunch else { return }
        do {
            let _: AccountPublicPayload = try await signedJSON(
                method: "PUT", path: "/v1/accounts/me/keys",
                payload: TaoKeyBundleUpdatePayload(keyBundle: try account.keyBundle())
            )
            status = "Key bundle published."
        } catch {
            status = "Key bundle not published: \(error.localizedDescription)"
        }
    }

    /// The members of We whose keys are their own (docs/client.md "Key pinning and the safety code"):
    /// a copy is never sealed to a key that fails its bundle check. Each such member is noted once.
    func trustedWeMembers(_ members: [TaoWeMember]) -> [TaoWeMember] {
        let pinsBefore = accountPins
        let trusted = members.compactMap { member -> TaoWeMember? in
            if case .failed(let reason) = TaoKeyBundleVerification.check(
                accountID: member.accountID, signingPublicKey: member.signingPublicKey,
                encryptionPublicKey: member.encryptionPublicKey, bundle: member.keyBundle
            ) {
                if reportedUntrustedWeMembers.insert(member.accountID).inserted {
                    status = "We member \(member.displayName ?? shortAccount(member.accountID)) has keys that are not the account's (\(reason)): no copy is sealed for them."
                }
                return nil
            }
            // docs/group-chats.md §4.2: We's members are pinned like a group's — in the shared pin
            // store unless they are contacts — and a member whose other keys are held aside gets no
            // copy until the person decides.
            if member.accountID != account?.accountID,
               !contacts.contains(where: { $0.accountID == member.accountID && !$0.isSharedChat }) {
                accountPins.offer(accountID: member.accountID, signingPublicKey: member.signingPublicKey,
                                  encryptionPublicKey: member.encryptionPublicKey, keyBundle: member.keyBundle,
                                  bundleRequired: requiresKeyBundle, chains: scope.keyChains)
            }
            guard let keys = pinnedKeys(for: member.accountID) else { return member }
            guard !keys.isHeld else { return nil }
            var pinned = member
            pinned.encryptionPublicKey = keys.encryptionPublicKey
            return pinned
        }
        if accountPins != pinsBefore { saveSnapshot() }
        return trusted
    }

    // MARK: - Message authenticity (docs/client.md)

    /// The signing key this device already holds for `accountID`: its own, a contact's, a We
    /// member's, a group pin's, or one fetched before; nil otherwise.
    func knownSigningKey(for accountID: String) -> String? {
        if accountID == account?.accountID { return account?.signingPublicKey }
        if let key = contacts.first(where: { $0.accountID == accountID })?.signingPublicKey { return key }
        if let key = weState?.members.first(where: { $0.accountID == accountID })?.signingPublicKey { return key }
        if let key = accountPins[accountID]?.signingPublicKey { return key }
        return fetchedSigningKeys[accountID]
    }

    /// Every signing key this device holds, by account id — for a history replay, which checks many
    /// envelopes off the main actor.
    func knownSigningKeys() -> [String: String] {
        var keys = fetchedSigningKeys
        for member in weState?.members ?? [] { keys[member.accountID] = member.signingPublicKey }
        for (accountID, pin) in accountPins.pins { if let key = pin.signingPublicKey { keys[accountID] = key } }
        for contact in contacts { if let key = contact.signingPublicKey { keys[contact.accountID] = key } }
        if let account { keys[account.accountID] = account.signingPublicKey }
        return keys
    }

    /// `knownSigningKeys()`, and the broker's key for every signer of `envelopes` this device has none
    /// for. Under `drop` an envelope whose signer's key is unknown is skipped, so a history page asks
    /// the broker first, as the inbox does envelope by envelope.
    func signingKeys(for envelopes: [MessageEnvelopePayload]) async -> [String: String] {
        var keys = knownSigningKeys()
        for signer in Set(envelopes.map(TaoEnvelopeVerification.signerAccountID))
        where keys[signer].map({ scope.keyChains.needsLookup(accountID: signer, signingKey: $0) }) ?? true {
            if let key = await signingKey(for: signer) { keys[signer] = key }
        }
        return keys
    }

    /// The signing key of `accountID`, asked of the broker when this device has none; nil when the
    /// broker cannot say either.
    func signingKey(for accountID: String) async -> String? {
        // docs/client.md "Key rotation": a key that does not name its account needs the account's
        // chain, which the lookup brings (and `TaoKeyChains` keeps).
        if let key = knownSigningKey(for: accountID), !scope.keyChains.needsLookup(accountID: accountID, signingKey: key) { return key }
        guard TaoAccountPath.isWireAccountID(accountID) else { return nil }
        guard let payload: AccountPublicPayload = try? await signedRequest(
            method: "GET",
            path: "/v1/accounts/\(accountID)",
            body: Data()
        ) else { return nil }
        fetchedSigningKeys[accountID] = payload.signingPublicKey
        return payload.signingPublicKey
    }

    /// Asks the broker about `accountID` whatever key this device holds. The answer's chain is
    /// registered as it is decoded, and only when it continues the one held, so a key pinned here
    /// then verifies what the account signs with its newer one. Keys that are not the ones held make
    /// the roster due, which brings the contact's new encryption key and the note in its chat.
    func lookUpSigner(_ accountID: String) async -> TaoSignerLookup {
        guard TaoAccountPath.isWireAccountID(accountID) else { return .gone }
        do {
            let payload: AccountPublicPayload = try await signedRequest(
                method: "GET", path: "/v1/accounts/\(accountID)", body: Data()
            )
            if payload.signingPublicKey != knownSigningKey(for: accountID) { rosterPullDueAt = nil }
            fetchedSigningKeys[accountID] = payload.signingPublicKey
            return .answered
        } catch TaoClientError.server(let body) where body.contains("account not found") {
            return .gone
        } catch {
            return .unreachable
        }
    }

    /// `TaoEnvelopeVerification.check`, and when it fails under the key held here, once more after
    /// asking the broker about the signer: it may have reissued its keys since (docs/client.md "Key
    /// rotation", Contacts). A broker that does not answer leaves the envelope unchecked, so the inbox
    /// keeps it. `lookups` holds one answer per signer for the whole page, which was read before it.
    func checkIncoming(
        _ envelope: MessageEnvelopePayload, signingPublicKey: String?, fromHistory: Bool = false,
        lookups: inout [String: TaoSignerLookup]
    ) async -> TaoEnvelopeVerification.Outcome {
        let outcome = TaoEnvelopeVerification.check(
            envelope, signingPublicKey: signingPublicKey, chains: scope.keyChains, fromHistory: fromHistory
        )
        guard TaoEnvelopeVerification.mayBeNewerKey(
            envelope, outcome: outcome, ownAccountID: account?.accountID, fromHistory: fromHistory
        ) else { return outcome }
        let signer = TaoEnvelopeVerification.signerAccountID(envelope)
        let lookup: TaoSignerLookup
        if let known = lookups[signer] { lookup = known } else { lookup = await lookUpSigner(signer) }
        lookups[signer] = lookup
        switch lookup {
        case .gone: return outcome
        case .unreachable: return .unknownKey
        case .answered:
            return TaoEnvelopeVerification.check(
                envelope, signingPublicKey: signingPublicKey, chains: scope.keyChains, fromHistory: fromHistory
            )
        }
    }

    /// `signingKeys(for:)` for a page of stored envelopes that is then checked in one pass without a
    /// suspension: the signers whose envelopes fail are looked up here, before it.
    func signingKeys(forPage envelopes: [MessageEnvelopePayload]) async -> [String: String] {
        let keys = await signingKeys(for: envelopes)
        var lookups: [String: TaoSignerLookup] = [:]
        for envelope in envelopes where !dropsAsBlocked(envelope) {
            _ = await checkIncoming(
                envelope, signingPublicKey: keys[TaoEnvelopeVerification.signerAccountID(envelope)], fromHistory: true, lookups: &lookups
            )
        }
        return keys
    }

    /// A chat's banner, a stored envelope of its own: checked, its signer looked up again when that fails.
    func verifyBanner(_ envelope: MessageEnvelopePayload) async -> TaoEnvelopeVerification.Disposition {
        let key = await signingKey(for: TaoEnvelopeVerification.signerAccountID(envelope))
        var lookups: [String: TaoSignerLookup] = [:]
        return noteVerification(of: envelope, outcome: await checkIncoming(
            envelope, signingPublicKey: key, fromHistory: true, lookups: &lookups
        ))
    }

    /// Checks who signed `envelope` and returns what the policy makes of it (docs/client.md
    /// "Message authenticity"). `fromHistory`: a stored record (a bot's banner), not the inbox — only
    /// there is a v1 envelope from before the flag day taken (docs/protocol.md "Envelope v1, read only").
    func verifyIncoming(
        _ envelope: MessageEnvelopePayload, signingPublicKey: String?, fromHistory: Bool = false
    ) -> TaoEnvelopeVerification.Disposition {
        noteVerification(of: envelope, outcome: TaoEnvelopeVerification.check(
            envelope, signingPublicKey: signingPublicKey, chains: scope.keyChains, fromHistory: fromHistory
        ))
    }

    /// Says what a signature check found — a status line for the Activity log, and one toast per
    /// signer per launch when it failed — and returns what the policy makes of it.
    func noteVerification(
        of envelope: MessageEnvelopePayload, outcome: TaoEnvelopeVerification.Outcome
    ) -> TaoEnvelopeVerification.Disposition {
        let signer = TaoEnvelopeVerification.signerAccountID(envelope)
        let name = contacts.first { $0.accountID == signer }?.displayName ?? shortAccount(signer)
        // docs/client.md "Blocking and reporting": a direct envelope a blocked account signed is
        // dropped on every path — inbox, history, a chat's banner — whatever its signature.
        if dropsAsBlocked(envelope) {
            status = "Dropped message \(envelope.messageID) from \(name), who is blocked."
            return .dropAcked
        }
        switch outcome {
        case .verified, .unknownKey:
            break
        case .failed(let reason):
            status = "Message \(envelope.messageID) from \(name) did not verify and was dropped: \(reason)."
            if reportedUnverifiedSigners.insert(signer).inserted {
                reportShared(
                    String(localized: "A message from \(name) failed its signature check and was not shown.",
                           comment: "Toast for an envelope whose signature does not verify under its sender's key"),
                    kind: .error
                )
            }
        }
        return TaoEnvelopeVerification.disposition(for: outcome)
    }

    // MARK: - Core sending, account settings & link preview flags

    func sendMessage(
        _ plaintext: Data,
        to contact: Contact,
        pushBehavior: String? = nil
    ) async throws -> SendMessageResponsePayload {
        guard let account else { throw TaoClientError.missingAccount }
        guard !isSendingPausedByKeyChange(contact.id) else {
            throw TaoClientError.contactKeyChanged(contact.displayName)
        }

        // Unless the caller says otherwise, only a message announces itself: a reaction, edit, read
        // receipt or profile update goes quiet, as in We (`TaoPlaintextProbe.mayNotify`).
        let quietByKind = TaoPlaintextProbe(plaintext).mayNotify ? nil : "suppress"
        let envelope = try account.messageEnvelope(
            senderDeviceID: deviceID,
            recipientAccountID: contact.accountID,
            recipientEncryptionPublicKey: contact.encryptionPublicKey,
            plaintext: contact.accountID == account.accountID ? try TaoSavedMessagesWire.plaintext(plaintext, ownAccountID: account.accountID) : plaintext,
            pushBehavior: contact.accountID == account.accountID ? "suppress" : pushBehavior ?? quietByKind,
            clock: scope.clock
        )

        var lastError: Error?
        for _ in 0..<10 {
            do {
                return try await signedRequest(
                    method: "POST",
                    path: contact.accountID == account.accountID ? "/v1/saved-messages" : "/v1/messages",
                    body: try JSON.data(envelope)
                )
            } catch TaoClientError.server(let message) where message.contains("accepted subscription required") {
                lastError = TaoClientError.server(message)
                try? await Task.sleep(nanoseconds: 20_000_000)
            } catch {
                throw error
            }
        }

        throw lastError ?? TaoClientError.server(String(localized: "The message was not accepted.", comment: "Reason of a failed send"))
    }

    @discardableResult
    func sendSelfSyncMessage(_ plaintext: Data) async throws -> SendMessageResponsePayload {
        try await postSelfSyncEnvelope(try selfSyncEnvelope(plaintext))
    }

    func selfSyncEnvelope(_ plaintext: Data) throws -> MessageEnvelopePayload {
        guard let account else { throw TaoClientError.missingAccount }
        return try account.messageEnvelope(
            senderDeviceID: deviceID,
            recipientAccountID: account.accountID,
            recipientEncryptionPublicKey: account.encryptionPublicKey,
            plaintext: plaintext,
            // A copy of one's own message, reaction or edit must not buzz one's other devices. The
            // broker refuses to announce a self-sync envelope on its own now; saying so on the wire
            // means an older broker stops too.
            pushBehavior: "suppress",
            clock: scope.clock
        )
    }

    @discardableResult
    func postSelfSyncEnvelope(_ envelope: MessageEnvelopePayload) async throws -> SendMessageResponsePayload {
        try await signedRequest(
            method: "POST",
            path: "/v1/messages",
            body: try JSON.data(envelope)
        )
    }

    /// Reads the account's settings and lets them reach the account's other devices.
    func prepareAccountSettings(_ accountID: String) {
        let settings = scope.settings
        settings.load(accountID: accountID)
        settings.sender = { [weak self] plaintext in
            guard let self else { return false }
            return (try? await self.sendSelfSyncMessage(plaintext)) != nil
        }
    }

    /// A `tao-silence-settings` of this account is applied and taken (true); a message whose sender
    /// asked for no link preview is remembered.
    func noteLinkPreviewEnvelope(
        _ envelope: MessageEnvelopePayload, plaintext: Data, probe: TaoPlaintextProbe, ownAccountID: String
    ) -> Bool {
        prepareAccountSettings(ownAccountID)
        if probe.v1Kind == TaoAccountSettingsRules.kind {
            if envelope.senderAccountID == ownAccountID, envelope.recipientAccountID == ownAccountID {
                scope.settings.apply(plaintext: plaintext, senderAccountID: envelope.senderAccountID,
                                                      senderDeviceID: envelope.senderDeviceID)
            }
            return true
        }
        if probe.v1Kind == "tao-silence-message",
           plaintext.range(of: Data("link_preview".utf8)) != nil,
           TaoLinkPreviewPayload.asksNoPreview(plaintext) {
            scope.settings.noteNoPreview(probe.clientMessageID ?? envelope.messageID)
        }
        return false
    }

    /// A Settings switch (§4.16): kept here and sent to the account's other devices.
    func setAccountSetting(_ key: String, _ value: Bool) {
        guard let account else { return }
        prepareAccountSettings(account.accountID)
        scope.settings.set(key, value, deviceID: deviceID)
    }

    // MARK: - Read state (docs/protocol.md "Read State")

    /// Queues "read up to the highest `server_sequence` this chat holds" for the broker.
    func reportChatRead(_ contactID: String, including message: Message? = nil) {
        let sequences = messagesByContact[contactID, default: []].compactMap(\.sortSequence)
            + [message?.sortSequence].compactMap { $0 }
        readState.noteRead(contactID, upTo: sequences.max())
        if readState.pending[contactID] != nil { scheduleReadStateFlush() }
    }

    /// Reads arrive in bursts (a chat opened, then its newest messages shown): one report a second.
    func scheduleReadStateFlush() {
        guard readStateFlushTask == nil else { return }
        readStateFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self else { return }
            self.readStateFlushTask = nil
            await self.flushReadReports()
        }
    }

    /// Sends what is queued; what cannot reach the broker stays queued for the next inbox poll.
    func flushReadReports() async {
        guard supportsReadState, !isHermeticLaunch, let owner = account?.accountID else { return }
        let server = serverURL
        for (chat, report) in readState.pending {
            do {
                let row: TaoReadStateRow = try await signedRequest(
                    method: "PUT", path: "/v1/chats/\(chat)/read", body: try JSON.data(report)
                )
                guard account?.accountID == owner, serverURL == server else { return }
                readState.noteReported(chat, report: report, row: row)
            } catch TaoClientError.server {
                // Refused — a chat the broker does not know (its account is gone): this report
                // will never go, and must not hold up the others.
                readState.dropReport(chat, report)
            } catch {
                // Unreachable: everything stays queued for the next inbox poll.
                return
            }
        }
    }

    /// After each inbox poll: the queued reports go out, then the rows are fetched again when the
    /// inbox shows another revision (and once after launch) and applied.
    func syncReadState() async {
        guard supportsReadState, !isHermeticLaunch, let owner = account?.accountID else { return }
        let server = serverURL
        await flushReadReports()
        guard readState.needsFetch(inboxRevision: latestInboxReadStateRevision) else { return }
        do {
            let list: TaoReadStateListPayload = try await signedRequest(method: "GET", path: "/v1/read-state", body: Data())
            guard account?.accountID == owner, serverURL == server else { return }
            for row in readState.noteFetched(list) { applyReadStateRow(row) }
        } catch {
            // The next poll asks again.
        }
    }

    /// One chat's row: its count drops to the messages above the row's position — a row never
    /// raises it, but the unread mark keeps one. At zero the anchor, the thread notices and the
    /// delivered notifications go, as when the chat is read here.
    func applyReadStateRow(_ row: TaoReadStateRow) {
        let chat = row.peerAccountID
        let local = unreadCountsByContact[chat, default: 0]
        let marked = row.unread && !readState.ignoresUnreadMark(chat)
        let countable = messagesByContact[chat, default: []].filter { !$0.isOutgoing && !$0.isQuiet }
        let remaining = TaoReadStateTracker.remainingUnread(
            countableSequences: countable.map(\.sortSequence), above: row.serverSequence
        )
        let target = TaoReadStateTracker.appliedCount(local: local, remaining: remaining, markedUnread: marked)
        guard target != local else { return }
        if target == 0 {
            unreadCountsByContact[chat] = nil
            firstUnreadMessageIDByContact[chat] = nil
            firstUnreadIsThreadReplyByContact[chat] = nil
            clearThreadReplyNotices(for: chat)
            clearDeliveredNotifications(for: chat)
        } else {
            unreadCountsByContact[chat] = target
            if target < local {
                // The anchor moves to the first message still unread.
                let next = countable
                    .filter { ($0.sortSequence ?? Int.min) > row.serverSequence }
                    .min { ($0.sortSequence ?? 0) < ($1.sortSequence ?? 0) }
                firstUnreadMessageIDByContact[chat] = next.flatMap(unreadAnchorID(for:))
                firstUnreadIsThreadReplyByContact[chat] = next.map { $0.threadRootMessageID != nil }
            }
        }
        saveSnapshot()
    }

    // MARK: - AI & Mini Apps

    func completeAI(_ request: TaoAIRequest) async throws -> TaoAICompleteResponse {
        try checkNetworkAllowed()
        guard account != nil else { throw TaoClientError.missingAccount }
        return try await leavingIfDeleted {
            guard let currentAccount = self.account else { throw TaoClientError.missingAccount }
            return try await self.serverClient.completeAI(
                action: request.action,
                text: request.text,
                account: currentAccount,
                deviceID: self.deviceID
            )
        }
    }

    func launchMiniApp(instanceID: String, title: String) async throws -> TaoMiniAppLaunch {
        try checkNetworkAllowed()
        guard account != nil else { throw TaoClientError.missingAccount }
        guard Self.isValidMiniAppInstanceID(instanceID),
              let base = URL(string: baseServerURLString) else { throw TaoClientError.invalidURL }
        let response = try await leavingIfDeleted {
            guard let currentAccount = self.account else { throw TaoClientError.missingAccount }
            return try await self.serverClient.launchMiniApp(
                instanceID: instanceID, account: currentAccount, deviceID: self.deviceID
            )
        }
        guard let url = URL(string: response.url, relativeTo: base)?.absoluteURL,
              url.scheme == base.scheme, url.host == base.host, url.port == base.port,
              url.user == nil, url.password == nil else {
            throw TaoClientError.invalidURL
        }
        return TaoMiniAppLaunch(instanceID: instanceID, title: title, url: url)
    }

    func miniAppState(instanceID: String) async throws -> TaoMiniAppStateResponse {
        try checkNetworkAllowed()
        guard account != nil else { throw TaoClientError.missingAccount }
        return try await leavingIfDeleted {
            guard let currentAccount = self.account else { throw TaoClientError.missingAccount }
            return try await self.serverClient.miniAppState(
                instanceID: instanceID, account: currentAccount, deviceID: self.deviceID
            )
        }
    }

    func setMiniAppState(
        instanceID: String, state: [String: TaoJSONValue], expectedVersion: Int64
    ) async throws -> TaoMiniAppStateResponse {
        try checkNetworkAllowed()
        guard account != nil else { throw TaoClientError.missingAccount }
        return try await leavingIfDeleted {
            guard let currentAccount = self.account else { throw TaoClientError.missingAccount }
            return try await self.serverClient.setMiniAppState(
                instanceID: instanceID, state: state, expectedVersion: expectedVersion,
                account: currentAccount, deviceID: self.deviceID
            )
        }
    }

    func sendMiniAppEvent(instanceID: String, event: [String: TaoJSONValue]) async throws {
        try checkNetworkAllowed()
        guard account != nil else { throw TaoClientError.missingAccount }
        let eventID = UUID().uuidString.lowercased()
        try await leavingIfDeleted {
            guard let currentAccount = self.account else { throw TaoClientError.missingAccount }
            try await self.serverClient.sendMiniAppEvent(
                instanceID: instanceID, eventID: eventID,
                event: event, account: currentAccount, deviceID: self.deviceID
            )
        }
        // Server Admin changed who is on We's list: this, the admin's client, signs it.
        if TaoWeSigned.changesList(event) {
            Task { [weak self] in await self?.refreshWe() }
        }
    }

    static func isValidMiniAppInstanceID(_ value: String) -> Bool {
        value.count >= 8 && value.count <= 128
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
}
