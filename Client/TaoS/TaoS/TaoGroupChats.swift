//
//  TaoGroupChats.swift
//  TaoS
//
//  Groups on the Apple clients (docs/group-chats.md §6, docs/client.md "Groups"), the part both
//  models share: the broker's answers, what a device keeps of its groups (`TaoGroupsState`), the
//  shared pin store of accounts that are not contacts (`TaoAccountPinStore`, group members and We
//  members alike), the sync that checks every document and leave statement before it is applied
//  (`TaoGroupSync`), who a copy is sealed for (`TaoGroupSend`), the lines a chat draws from the
//  revisions (`TaoGroupEvents`), `@` mentions, and the admin's next revisions (`TaoGroupAdmin`).
//  The pure group code (canon, signatures, rules 1–5, `sealsForBot`) is `TaoGroups` in
//  `TaoCore.swift`, on the shared vectors.
//

import CryptoKit
import Foundation

// MARK: - The broker's answers (docs/protocol.md "Groups")

/// An account a group names, with its keys (`Group.members`, `GET /v1/groups` `admin`): a hint for
/// names and the first keys; who is in the group is the signed document alone.
nonisolated struct TaoGroupAccountPayload: Codable, Hashable, Sendable {
    var accountID: String
    var displayName: String?
    var kind: String?
    var signingPublicKey: String
    var encryptionPublicKey: String
    var keyBundle: TaoKeyBundlePayload? = nil
    var frozen: Bool? = nil

    var isBot: Bool { kind == "bot" }
    var isFrozen: Bool { frozen == true }
    var name: String? { displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case displayName = "display_name"
        case kind
        case signingPublicKey = "signing_public_key"
        case encryptionPublicKey = "encryption_public_key"
        case keyBundle = "key_bundle"
        case frozen
    }
}

/// One `Group` of `GET /v1/groups` (and the answer of `PUT`/`leave`).
nonisolated struct TaoGroupViewPayload: Codable, Hashable, Sendable {
    var groupID: String
    var member: Bool
    var archived: Bool
    var document: TaoGroupDocument
    var leaves: [TaoGroupLeave]
    var members: [TaoGroupAccountPayload]
    var afterSequence: Int

    enum CodingKeys: String, CodingKey {
        case groupID = "group_id"
        case member
        case archived
        case document
        case leaves
        case members
        case afterSequence = "after_sequence"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        groupID = try container.decode(String.self, forKey: .groupID)
        member = try container.decodeIfPresent(Bool.self, forKey: .member) ?? false
        archived = try container.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        document = try container.decode(TaoGroupDocument.self, forKey: .document)
        leaves = (try? container.decodeIfPresent([TaoGroupLeave].self, forKey: .leaves)) ?? []
        members = (try? container.decodeIfPresent([TaoGroupAccountPayload].self, forKey: .members)) ?? []
        afterSequence = try container.decodeIfPresent(Int.self, forKey: .afterSequence) ?? 0
    }

    init(groupID: String, member: Bool, archived: Bool, document: TaoGroupDocument, leaves: [TaoGroupLeave],
         members: [TaoGroupAccountPayload], afterSequence: Int) {
        self.groupID = groupID
        self.member = member
        self.archived = archived
        self.document = document
        self.leaves = leaves
        self.members = members
        self.afterSequence = afterSequence
    }
}

/// `GET /v1/groups`.
nonisolated struct TaoGroupsListPayload: Codable, Sendable {
    var revision: Int
    var admin: TaoGroupAccountPayload?
    var manager: Bool
    var groups: [TaoGroupViewPayload]
    /// docs/protocol.md "Handing over to a new admin": the groups this account still manages
    /// although it is no longer the server admin, which its client hands over to `admin`.
    var handOver: [String] = []

    enum CodingKeys: String, CodingKey {
        case revision, admin, manager, groups
        case handOver = "hand_over"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        revision = try container.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        admin = try? container.decodeIfPresent(TaoGroupAccountPayload.self, forKey: .admin)
        manager = try container.decodeIfPresent(Bool.self, forKey: .manager) ?? false
        // One group this client cannot read costs that group, never the others.
        groups = (try? container.decode([TaoLenient<TaoGroupViewPayload>].self, forKey: .groups))?.compactMap(\.value) ?? []
        handOver = (try? container.decodeIfPresent([String].self, forKey: .handOver)) ?? []
    }

    init(revision: Int, admin: TaoGroupAccountPayload?, manager: Bool, groups: [TaoGroupViewPayload], handOver: [String] = []) {
        self.revision = revision
        self.admin = admin
        self.manager = manager
        self.groups = groups
        self.handOver = handOver
    }
}

/// Decodes what it can: a value that does not read is nil instead of failing the whole list.
nonisolated struct TaoLenient<Value: Codable>: Codable {
    var value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    func encode(to encoder: Encoder) throws { try value?.encode(to: encoder) }
}

/// `GET /v1/groups/{id}/revisions`: the whole chain the account may see, oldest first.
nonisolated struct TaoGroupRevisionsPayload: Codable, Sendable {
    var revisions: [TaoGroupRevisionRecord]
    var leaves: [TaoGroupLeaveRecord]

    init(revisions: [TaoGroupRevisionRecord], leaves: [TaoGroupLeaveRecord]) {
        self.revisions = revisions
        self.leaves = leaves
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        revisions = (try? container.decode([TaoLenient<TaoGroupRevisionRecord>].self, forKey: .revisions))?.compactMap(\.value) ?? []
        leaves = (try? container.decode([TaoLenient<TaoGroupLeaveRecord>].self, forKey: .leaves))?.compactMap(\.value) ?? []
    }
}

/// `PUT /v1/groups/{id}`.
nonisolated struct TaoGroupPutPayload: Encodable, Sendable {
    var document: TaoGroupDocument
    var readd: [String]
}

/// `POST /v1/groups/{id}/leave`.
nonisolated struct TaoGroupLeaveRequestPayload: Encodable, Sendable {
    var statement: TaoGroupLeave
}

/// The live socket's `{"type": "groups", "revision": n}` (opened with `?groups=1`).
nonisolated struct TaoGroupsFrame: Decodable, Sendable {
    var type: String
    var revision: Int
}

/// `GET /v1/server-admin`, the part the New Group sheet reads: every person of the server and its
/// circle (`member` or `outer`).
nonisolated struct TaoServerAdminPeoplePayload: Decodable, Sendable {
    struct Person: Decodable, Hashable, Sendable {
        var accountID: String
        var displayName: String?
        var circle: String?
        /// docs/protocol.md "Technical accounts (schema 36)": every account row carries it; absent
        /// on older brokers. A technical account is never offered as a member.
        var technical: Bool? = nil
        enum CodingKeys: String, CodingKey {
            case accountID = "account_id"
            case displayName = "display_name"
            case circle
            case technical
        }
        var isGuest: Bool { circle == "outer" }
        var isTechnical: Bool { technical == true }
    }
    var people: [Person]
}

// MARK: - The shared pin store (docs/group-chats.md §4.2)

/// The keys pinned for one account that is not a contact of this device — a member of a group or
/// of We, a group's admin — as `TaoContact` pins a contact's (docs/client.md "Key pinning and the
/// safety code"): trusted on first use, the same keys pass, a rotation the account signed is taken,
/// any other key is held aside until the person compares the safety code or accepts it.
nonisolated struct TaoAccountPin: Codable, Hashable, Sendable {
    var signingPublicKey: String?
    var encryptionPublicKey: String
    var keyBundle: TaoKeyBundlePayload?
    var pending: TaoKeyPinning.Pending?
    var verifiedAt: Date?

    enum CodingKeys: String, CodingKey {
        case signingPublicKey = "signing_public_key"
        case encryptionPublicKey = "encryption_public_key"
        case keyBundle = "key_bundle"
        case pending
        case verifiedAt = "verified_at"
    }
}

/// Pins by account id, for the accounts a device seals to or checks without having them as
/// contacts. A contact's own pin stays on the contact; the models ask the contact first.
nonisolated struct TaoAccountPinStore: Codable, Hashable, Sendable {
    var pins: [String: TaoAccountPin] = [:]

    enum Outcome: Equatable, Sendable {
        /// The first keys, the same ones, or a rotation the account signed: stored.
        case applied
        /// Another key, held aside; `isNew` when it was not held before (tell the person once).
        case held(isNew: Bool)
        /// Nobody's keys: nothing stored.
        case refused(String)
    }

    subscript(accountID: String) -> TaoAccountPin? { pins[accountID] }

    @discardableResult
    mutating func offer(
        accountID: String, signingPublicKey: String?, encryptionPublicKey: String,
        keyBundle: TaoKeyBundlePayload?, bundleRequired: Bool = false, chains: TaoKeyChains, now: Date = Date()
    ) -> Outcome {
        let existing = pins[accountID]
        let decision = TaoKeyPinning.decide(
            pinned: existing.map {
                TaoKeyPinning.Pinned(signingPublicKey: $0.signingPublicKey, encryptionPublicKey: $0.encryptionPublicKey,
                                     keyBundle: $0.keyBundle, unsigned: $0.pending?.isUnsigned == true)
            },
            offered: TaoKeyPinning.Offered(
                accountID: accountID, signingPublicKey: signingPublicKey?.nilIfEmpty,
                encryptionPublicKey: encryptionPublicKey, keyBundle: keyBundle
            ),
            chains: chains,
            bundleRequired: bundleRequired,
            now: now
        )
        switch decision {
        case let .apply(signing, encryption, bundle):
            var pin = existing ?? TaoAccountPin(encryptionPublicKey: encryption)
            let rotated = existing != nil && existing?.encryptionPublicKey != encryption
            let chained = existing?.signingPublicKey != nil && signing != nil && signing != existing?.signingPublicKey
            pin.signingPublicKey = signing
            pin.encryptionPublicKey = encryption
            pin.keyBundle = bundle
            // docs/client.md "Key rotation": any new key, a chained rotation's too, drops the mark.
            if rotated || chained { pin.verifiedAt = nil }
            if rotated || pin.pending?.encryptionPublicKey == encryption { pin.pending = nil }
            pins[accountID] = pin
            return .applied
        case let .unsigned(signing, encryption):
            var pin = existing ?? TaoAccountPin(encryptionPublicKey: encryption)
            let isNew = pin.pending?.isUnsigned != true || pin.encryptionPublicKey != encryption
            pin.signingPublicKey = signing
            pin.encryptionPublicKey = encryption
            pin.keyBundle = nil
            pin.verifiedAt = nil
            pin.pending = TaoKeyPinning.Pending(signingPublicKey: signing, encryptionPublicKey: encryption,
                                                keyBundle: nil, seenAt: now, unsigned: true)
            pins[accountID] = pin
            return .held(isNew: isNew)
        case .hold(let pending):
            guard var pin = existing else { return .refused("nothing pinned to hold against") }
            let isNew = pin.pending?.encryptionPublicKey != pending.encryptionPublicKey
                || pin.pending?.signingPublicKey != pending.signingPublicKey
            pin.pending = pending
            pins[accountID] = pin
            return .held(isNew: isNew)
        case .refuse(let reason):
            return .refused(reason)
        }
    }

    /// **Accept New Key**: the held keys replace the pin; the verified mark goes with the old key.
    @discardableResult
    mutating func acceptPending(_ accountID: String, chains: TaoKeyChains) -> Bool {
        guard var pin = pins[accountID], let pending = pin.pending else { return false }
        // docs/client.md "Retired keys", Chains: accepting a key that came with a second chain takes it.
        chains.acceptSetAside(accountID, signingPublicKey: pending.signingPublicKey)
        pin.encryptionPublicKey = pending.encryptionPublicKey
        if let signing = pending.signingPublicKey { pin.signingPublicKey = signing }
        pin.keyBundle = pending.keyBundle
        pin.pending = nil
        pin.verifiedAt = nil
        pins[accountID] = pin
        return true
    }

    mutating func setVerified(_ verified: Bool, for accountID: String, now: Date = Date()) {
        guard pins[accountID] != nil else { return }
        pins[accountID]?.verifiedAt = verified ? now : nil
    }
}

/// The keys a device holds for an account it seals to: what a send and a check read, whichever
/// store they came from (a contact, the shared pin store, this account itself).
nonisolated struct TaoPinnedKeys: Hashable, Sendable {
    var signingPublicKey: String?
    var encryptionPublicKey: String
    /// Other keys are held aside: nothing is sealed to this account until the person decides.
    var isHeld: Bool
    var verifiedAt: Date?
}

// MARK: - What a device keeps of its groups (docs/group-chats.md §6.2)

/// One group as this device checked it: every revision it holds, each signed by the group's admin,
/// and every leave statement, each signed by its leaver, with the broker's `after_sequence`; the
/// names and kinds the broker gave for its accounts; and how this account stands in it.
nonisolated struct TaoGroupRecord: Codable, Hashable, Sendable {
    var groupID: String
    var adminAccountID: String
    /// Sorted by revision; never empty.
    var revisions: [TaoGroupRevisionRecord]
    var leaves: [TaoGroupLeaveRecord] = []
    /// Names, kinds and the broker's keys of the accounts its documents named.
    var accounts: [String: TaoGroupAccountPayload] = [:]
    /// The broker says this account is a member now (and the latest document agrees).
    var member: Bool
    /// Rule 3 of docs/group-chats.md §4.1: another admin than this device's pinned server admin
    /// manages it. Shown with a banner, nothing sent until the person accepts that admin.
    var foreignAdmin: Bool = false
    var adminAccepted: Bool = false
    /// The accounts the latest document names that the broker no longer has (no keys in `members`):
    /// out of the effective membership, and out of the admin's next revision.
    var deleted: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case groupID = "group_id"
        case adminAccountID = "admin_account_id"
        case revisions
        case leaves
        case accounts
        case member
        case foreignAdmin = "foreign_admin"
        case adminAccepted = "admin_accepted"
        case deleted
    }

    var latestRecord: TaoGroupRevisionRecord { revisions[revisions.count - 1] }
    var latest: TaoGroupDocument { latestRecord.document }
    var title: String { latest.title }
    var isArchived: Bool { latest.archived }

    /// The leave statements against the latest revision.
    var currentLeaves: [TaoGroupLeave] {
        leaves.map(\.statement).filter { $0.revision == latest.revision }
    }

    /// The effective membership of the latest revision (people and the bot, less leaves and
    /// deleted accounts).
    func membership() -> TaoGroupMembership {
        TaoGroups.effectiveMembership(latest, leaves: currentLeaves, deleted: deleted ?? [])
    }

    /// Whether any revision this device holds listed `accountID` among the people: a group it is or
    /// was in, which it shows as a chat (the admin sees the others only in Settings › Groups).
    func everListed(_ accountID: String) -> Bool {
        revisions.contains { $0.document.members.contains(accountID) }
    }

    /// The people of the effective membership, then the bot: what Group Info lists.
    var memberIDs: [String] {
        let membership = membership()
        return membership.members + (membership.botAccountID.map { [$0] } ?? [])
    }

    var botAccountID: String? { membership().botAccountID }

    func isMember(_ accountID: String, atServerSequence sequence: Int?) -> Bool {
        TaoGroups.isMember(accountID, atServerSequence: sequence ?? Int.max, revisions: revisions, leaves: leaves)
    }

    /// Whether `accountID` left by a statement of its own (against any revision it was listed in).
    func hasLeft(_ accountID: String) -> Bool {
        leaves.contains { $0.statement.accountID == accountID }
            && !membership().members.contains(accountID)
    }

    /// Paused until the person accepts the other admin (rule 3).
    var isAdminPaused: Bool { foreignAdmin && !adminAccepted }

    /// docs/protocol.md "Handing over to a new admin": the server has another admin than the one
    /// who signed the group, so nobody can change who is in it until that one hands it over.
    func isFrozen(serverAdminAccountID: String?) -> Bool {
        guard let serverAdmin = serverAdminAccountID?.nilIfEmpty else { return false }
        return adminAccountID != serverAdmin
    }

    /// This account may write here: a member of a group that is not archived and not paused.
    func canWrite(ownAccountID: String) -> Bool {
        member && !isArchived && !isAdminPaused && membership().members.contains(ownAccountID)
    }

    func name(of accountID: String) -> String? {
        accounts[accountID]?.name
    }

    func isBot(_ accountID: String) -> Bool {
        revisions.contains { $0.document.bot == accountID } || accounts[accountID]?.isBot == true
    }

    /// The revisions and statements merged in: a revision number already held keeps the newer
    /// record, statements are deduplicated by leaver and revision.
    mutating func merge(revisions newRevisions: [TaoGroupRevisionRecord], leaves newLeaves: [TaoGroupLeaveRecord]) {
        var byNumber = Dictionary(revisions.map { ($0.document.revision, $0) }, uniquingKeysWith: { _, new in new })
        for record in newRevisions { byNumber[record.document.revision] = record }
        revisions = byNumber.keys.sorted().compactMap { byNumber[$0] }
        for record in newLeaves where !leaves.contains(where: {
            $0.statement.accountID == record.statement.accountID && $0.statement.revision == record.statement.revision
        }) {
            leaves.append(record)
        }
        leaves.sort { $0.afterSequence < $1.afterSequence }
    }
}

/// Everything a device keeps of groups: one optional key of each client's snapshot.
nonisolated struct TaoGroupsState: Codable, Hashable, Sendable {
    /// Rule 3: the admin of the first group this device applied on this server.
    var serverAdminAccountID: String?
    /// The account's groups revision `GET /v1/groups` last answered.
    var revision: Int = 0
    /// This account is the server admin, who manages every group.
    var manager: Bool = false
    /// The server admin as the broker last named it, with its keys.
    var admin: TaoGroupAccountPayload?
    /// `group_bot` of `server-info`, for the admin's New Group sheet.
    var groupBot: TaoGroupBotInfo?
    var groups: [String: TaoGroupRecord] = [:]
    /// Groups this account left, here or on another of its devices: their chats are gone.
    var left: Set<String> = []
    /// docs/protocol.md "Handing over to a new admin": earlier server admins the pin moved from by a
    /// hand-over; their groups are no other admin's either.
    var formerServerAdmins: Set<String> = []
    /// The groups this account must hand over to `admin` (it signed them as an earlier server admin).
    var handOver: [String] = []
    /// docs/protocol.md "The chat's revision in a payload": copies of groups and We that name a
    /// revision this device has not applied yet, kept aside unseen (`TaoSharedChatHold`).
    var held: [TaoHeldSharedCopy] = []
    /// The lines groups and We draw for copies not shown (`TaoSharedChatNotice`).
    var notices: [TaoSharedChatNotice] = []

    /// Nothing worth a snapshot: no group, no pinned admin, not the manager, and nothing held
    /// or noted for We or a group.
    var isBlank: Bool {
        groups.isEmpty && serverAdminAccountID == nil && !manager && held.isEmpty && notices.isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case serverAdminAccountID = "server_admin_account_id"
        case revision
        case manager
        case admin
        case groupBot = "group_bot"
        case groups
        case left
        case formerServerAdmins = "former_server_admin_account_ids"
        case handOver = "hand_over"
        case held = "held_copies"
        case notices = "chat_notices"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        serverAdminAccountID = try container.decodeIfPresent(String.self, forKey: .serverAdminAccountID)
        revision = (try? container.decodeIfPresent(Int.self, forKey: .revision)) ?? 0
        manager = (try? container.decodeIfPresent(Bool.self, forKey: .manager)) ?? false
        admin = try? container.decodeIfPresent(TaoGroupAccountPayload.self, forKey: .admin)
        groupBot = try? container.decodeIfPresent(TaoGroupBotInfo.self, forKey: .groupBot)
        let raw = (try? container.decodeIfPresent([String: TaoLenient<TaoGroupRecord>].self, forKey: .groups)) ?? [:]
        // A record that does not hold together is read from the broker again. Revisions before a
        // hand-over name the previous admin; the latest names the group's.
        groups = raw.compactMapValues { $0.value }.filter { id, record in
            id == record.groupID && !record.revisions.isEmpty
                && record.revisions.allSatisfy { $0.document.groupID == id }
                && record.latest.adminAccountID == record.adminAccountID
        }
        left = (try? container.decodeIfPresent(Set<String>.self, forKey: .left)) ?? []
        formerServerAdmins = (try? container.decodeIfPresent(Set<String>.self, forKey: .formerServerAdmins)) ?? []
        handOver = (try? container.decodeIfPresent([String].self, forKey: .handOver)) ?? []
        held = (try? container.decodeIfPresent([TaoLenient<TaoHeldSharedCopy>].self, forKey: .held))?.compactMap(\.value) ?? []
        notices = (try? container.decodeIfPresent([TaoLenient<TaoSharedChatNotice>].self, forKey: .notices))?
            .compactMap(\.value) ?? []
    }

    /// The pinned server admin, one it moved from by a hand-over, or anyone before there is a pin:
    /// an admin whose groups are not another admin's (rule 3).
    func isKnownAdmin(_ accountID: String) -> Bool {
        serverAdminAccountID == nil || serverAdminAccountID == accountID || formerServerAdmins.contains(accountID)
    }

    /// The server admin pin passed to `TaoGroups.decision` for a document of `adminAccountID`: an
    /// earlier admin's own document is judged as the pinned one's.
    func serverAdminPin(for adminAccountID: String) -> String? {
        formerServerAdmins.contains(adminAccountID) ? adminAccountID : serverAdminAccountID
    }

    /// The server admin pin moved along the hand-overs of a checked chain (oldest first): a
    /// hand-over from the pinned admin pins the new one, the earlier staying known.
    mutating func followHandOvers(_ revisions: [TaoGroupRevisionRecord]) {
        let ordered = revisions.sorted { $0.document.revision < $1.document.revision }
        for (before, after) in zip(ordered, ordered.dropFirst())
        where after.document.revision == before.document.revision + 1
            && after.document.adminAccountID != before.document.adminAccountID
            && serverAdminAccountID == before.document.adminAccountID {
            formerServerAdmins.insert(before.document.adminAccountID)
            serverAdminAccountID = after.document.adminAccountID
            formerServerAdmins.remove(after.document.adminAccountID)
        }
    }

    /// Whether a group is frozen: the server admin the broker names did not sign it.
    func isFrozen(_ record: TaoGroupRecord) -> Bool {
        record.isFrozen(serverAdminAccountID: admin?.accountID)
    }

    /// The groups this device shows as chats: those this account is or was in, except those it left.
    func chatGroups(ownAccountID: String) -> [TaoGroupRecord] {
        groups.values.filter { !left.contains($0.groupID) && $0.everListed(ownAccountID) }.sorted { $0.groupID < $1.groupID }
    }

    /// Every group, by title: Settings › Groups of the admin.
    var allGroups: [TaoGroupRecord] {
        groups.values.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func record(_ groupID: String) -> TaoGroupRecord? { groups[groupID] }
}

// MARK: - The sync (docs/group-chats.md §4.1, §6.2)

/// What the sync needs from a model: the chain of a group, an account's signing key as the device
/// holds it (a contact's pin, the shared store, this account itself), and a fresh lookup of an
/// account (`GET /v1/accounts/{id}`, which registers its key chain).
struct TaoGroupSyncIO {
    /// The key chains the account of this sync holds.
    var keyChains: TaoKeyChains
    var revisions: (String) async throws -> TaoGroupRevisionsPayload
    var knownSigningKey: (String) -> String?
    var lookupSigningKey: (String) async -> String?
}

struct TaoGroupSyncResult {
    var state: TaoGroupsState
    var pins: TaoAccountPinStore
    /// Activity-log lines: documents and statements not applied, keys refused.
    var log: [String] = []
    /// Accounts whose offered keys were newly held aside (a banner in their groups).
    var newlyHeld: [String] = []
    /// Groups this account just left (on another device): their chats go.
    var leftNow: [String] = []
    /// Groups seen for the first time here.
    var added: [String] = []
}

/// `GET /v1/groups` checked document by document and statement by statement, as the bot library's
/// `sync_groups`: the admin's key as pinned (or the broker's hint, trusted on first use), its key
/// chain when it reissued its keys; a group whose revision this device sees for the first time has
/// its chain read; rule 3 flags another admin's new group instead of dropping it.
enum TaoGroupSync {
    static func apply(
        _ list: TaoGroupsListPayload, to state: TaoGroupsState, pins: TaoAccountPinStore,
        ownAccountID: String, contactIDs: Set<String>, io: TaoGroupSyncIO
    ) async -> TaoGroupSyncResult {
        var result = TaoGroupSyncResult(state: state, pins: pins)
        result.state.manager = list.manager
        result.state.admin = list.admin
        result.state.handOver = list.handOver
        if let admin = list.admin { seed(admin, into: &result, ownAccountID: ownAccountID, contactIDs: contactIDs, chains: io.keyChains) }
        for view in list.groups {
            await applyView(view, result: &result, ownAccountID: ownAccountID, contactIDs: contactIDs, io: io)
        }
        result.state.revision = max(result.state.revision, list.revision)
        return result
    }

    /// One group's view (also the answer of `PUT` and `leave`).
    static func applyView(
        _ view: TaoGroupViewPayload, result: inout TaoGroupSyncResult,
        ownAccountID: String, contactIDs: Set<String>, io: TaoGroupSyncIO
    ) async {
        let groupID = view.groupID
        guard TaoGroups.isGroupID(groupID), view.document.groupID == groupID else {
            result.log.append("Group \(groupID): its document names another group; not applied.")
            return
        }
        for account in view.members {
            seed(account, into: &result, ownAccountID: ownAccountID, contactIDs: contactIDs, chains: io.keyChains)
        }
        let existing = result.state.groups[groupID]
        let document = view.document
        let decision = await decide(
            document, applied: existing?.latest, serverAdmin: result.state.serverAdminPin(for: document.adminAccountID), io: io
        )
        var record: TaoGroupRecord
        switch decision {
        case .handOver, .otherGroupAdmin, .invalid:
            // docs/protocol.md "Handing over to a new admin": only the chain proves a document of
            // another admin than the applied one's — or one its previous admin signed.
            let chain = (try? await io.revisions(groupID)) ?? TaoGroupRevisionsPayload(revisions: [], leaves: [])
            let (revisions, leaves) = await checkedChain(
                groupID: groupID, target: document, targetAfterSequence: view.afterSequence, chain: chain, io: io,
                knownLeaves: existing?.leaves ?? [], log: &result.log
            )
            // A hand-over of the applied revision was checked against it already.
            let reaches = existing.map { held in
                revisions.contains { TaoGroups.documentHash($0.document) == TaoGroups.documentHash(held.latest) }
            } ?? true
            var proven = decision == .handOver
            if !proven { proven = await chainHolds(target: document, revisions, io: io) && reaches }
            guard proven else {
                result.log.append("Group \(groupID): revision \(document.revision) not applied (\(decision.rawValue)).")
                return
            }
            if result.state.serverAdminAccountID == nil, let first = revisions.first {
                result.state.serverAdminAccountID = first.document.adminAccountID
            }
            result.state.followHandOvers(revisions)
            if var held = existing {
                held.merge(revisions: revisions, leaves: leaves)
                held.adminAccountID = document.adminAccountID
                held.foreignAdmin = held.foreignAdmin && !result.state.isKnownAdmin(document.adminAccountID)
                record = held
            } else {
                record = TaoGroupRecord(groupID: groupID, adminAccountID: document.adminAccountID, revisions: revisions,
                                        leaves: leaves, member: view.member)
                record.foreignAdmin = !result.state.isKnownAdmin(document.adminAccountID)
                result.added.append(groupID)
            }
            result.log.append("Group \(groupID): managed by \(shortAccount(document.adminAccountID)) since revision \(document.revision).")
        case .apply, .foreignAdmin:
            let chain = (try? await io.revisions(groupID)) ?? TaoGroupRevisionsPayload(revisions: [], leaves: [])
            let (revisions, leaves) = await checkedChain(
                groupID: groupID, target: document, targetAfterSequence: view.afterSequence, chain: chain, io: io,
                knownLeaves: existing?.leaves ?? [], log: &result.log
            )
            if var held = existing, held.adminAccountID == document.adminAccountID {
                held.merge(revisions: revisions, leaves: leaves)
                record = held
            } else {
                record = TaoGroupRecord(groupID: groupID, adminAccountID: document.adminAccountID, revisions: revisions,
                                        leaves: leaves, member: view.member)
                result.added.append(groupID)
            }
            if decision == .foreignAdmin, existing == nil { record.foreignAdmin = true }
            if decision == .apply, existing == nil, result.state.serverAdminAccountID == nil {
                result.state.serverAdminAccountID = document.adminAccountID
            }
        case .same:
            guard var known = existing else { return }
            var fresh: [TaoGroupLeave] = []
            for leave in view.leaves where !known.leaves.contains(where: {
                $0.statement.accountID == leave.accountID && $0.statement.revision == leave.revision
            }) {
                if await leaveHolds(groupID: groupID, leave, io: io) { fresh.append(leave) }
            }
            if !fresh.isEmpty {
                // A statement's after_sequence is in the chain only.
                let chain = (try? await io.revisions(groupID)) ?? TaoGroupRevisionsPayload(revisions: [], leaves: [])
                var leaves: [TaoGroupLeaveRecord] = []
                for item in chain.leaves where fresh.contains(where: {
                    $0.accountID == item.statement.accountID && $0.revision == item.statement.revision
                }) {
                    var statement = item.statement
                    statement.groupID = groupID
                    leaves.append(TaoGroupLeaveRecord(statement: statement, afterSequence: item.afterSequence))
                }
                for leave in fresh where !leaves.contains(where: { $0.statement.accountID == leave.accountID && $0.statement.revision == leave.revision }) {
                    var statement = leave
                    statement.groupID = groupID
                    leaves.append(TaoGroupLeaveRecord(statement: statement, afterSequence: view.afterSequence))
                }
                known.merge(revisions: [], leaves: leaves)
            }
            record = known
        default:
            result.log.append("Group \(groupID): revision \(document.revision) not applied (\(decision.rawValue)).")
            return
        }
        for account in view.members { record.accounts[account.accountID] = account }
        if !view.members.isEmpty {
            let named = Set(view.members.map(\.accountID))
            let deleted = (record.latest.members + (record.latest.bot.map { [$0] } ?? [])).filter { !named.contains($0) }
            record.deleted = deleted.isEmpty ? nil : deleted
        }
        // The broker's word and the signed document must agree before this account writes here.
        record.member = view.member && (record.membership().members.contains(ownAccountID))
        let wasLeft = result.state.left.contains(groupID)
        if record.membership().members.contains(ownAccountID) {
            // Added back by the admin: the chat returns.
            result.state.left.remove(groupID)
        } else if record.hasLeft(ownAccountID), !wasLeft {
            result.state.left.insert(groupID)
            result.leftNow.append(groupID)
        }
        result.state.groups[groupID] = record
    }

    /// The broker's keys for an account the device has not pinned yet (trust on first use); a pinned
    /// account's other keys are held aside. A contact keeps its own pin.
    private static func seed(
        _ account: TaoGroupAccountPayload, into result: inout TaoGroupSyncResult, ownAccountID: String, contactIDs: Set<String>,
        chains: TaoKeyChains
    ) {
        guard account.accountID != ownAccountID, !contactIDs.contains(account.accountID),
              !account.encryptionPublicKey.isEmpty else { return }
        switch result.pins.offer(
            accountID: account.accountID, signingPublicKey: account.signingPublicKey,
            encryptionPublicKey: account.encryptionPublicKey, keyBundle: account.keyBundle, chains: chains
        ) {
        case .applied:
            break
        case .held(let isNew):
            if isNew { result.newlyHeld.append(account.accountID) }
        case .refused(let reason):
            result.log.append("Keys offered for \(account.name ?? shortAccount(account.accountID)) are not the account's: \(reason).")
        }
    }

    /// `TaoGroups.decision` with the admin's key as the device holds it, and the applied revision's
    /// admin's when the document names another (a hand-over); a document that does not verify
    /// under it is tried once more after a fresh lookup (the admin may have reissued its keys).
    static func decide(
        _ document: TaoGroupDocument, applied: TaoGroupDocument?, serverAdmin: String?, io: TaoGroupSyncIO
    ) async -> TaoGroups.Decision {
        if let applied, applied.groupID == document.groupID, applied.adminAccountID != document.adminAccountID {
            if applied.revision == document.revision, TaoGroups.documentHash(applied) == TaoGroups.documentHash(document) {
                return .same
            }
            return await handOverHolds(document, previous: applied, io: io, currentOnly: true) ? .handOver : .otherGroupAdmin
        }
        let admin = document.adminAccountID
        var key = io.knownSigningKey(admin)
        if key == nil || io.keyChains.needsLookup(accountID: admin, signingKey: key ?? "") {
            key = await io.lookupSigningKey(admin) ?? key
        }
        guard let first = key else { return .invalid }
        let decision = TaoGroups.decision(
            for: document, adminSigningPublicKey: first, adminKeyChain: io.keyChains.chain(for: admin),
            applied: applied, serverAdminAccountID: serverAdmin
        )
        guard decision == .invalid, let fresh = await io.lookupSigningKey(admin), fresh != first else { return decision }
        return TaoGroups.decision(
            for: document, adminSigningPublicKey: fresh, adminKeyChain: io.keyChains.chain(for: admin),
            applied: applied, serverAdminAccountID: serverAdmin
        )
    }

    /// A hand-over holds under the previous admin's key as the device holds it (once more after a
    /// fresh lookup). `currentOnly`: it is to be the latest revision, so only that admin's current key
    /// signs it (docs/protocol.md "Retired keys"); in a chain's history an older key of its time does.
    static func handOverHolds(
        _ document: TaoGroupDocument, previous: TaoGroupDocument, io: TaoGroupSyncIO, currentOnly: Bool = false
    ) async -> Bool {
        let signer = previous.adminAccountID
        var key = io.knownSigningKey(signer)
        if key == nil || io.keyChains.needsLookup(accountID: signer, signingKey: key ?? "") {
            key = await io.lookupSigningKey(signer) ?? key
        }
        guard let key else { return false }
        if TaoGroups.verifyHandOver(document, previous: previous, previousAdminSigningPublicKey: key,
                                    keyChain: io.keyChains.chain(for: signer), currentOnly: currentOnly) {
            return true
        }
        guard let fresh = await io.lookupSigningKey(signer), fresh != key else { return false }
        return TaoGroups.verifyHandOver(document, previous: previous, previousAdminSigningPublicKey: fresh,
                                        keyChain: io.keyChains.chain(for: signer), currentOnly: currentOnly)
    }

    /// A revision of a chain holds: its admin signed it, or it hands `before` over and `before`'s
    /// admin signed it. `currentOnly` for the revision to be applied as the latest (docs/protocol.md
    /// "Retired keys"): the signer's current key alone.
    static func revisionHolds(
        _ document: TaoGroupDocument, after before: TaoGroupDocument?, io: TaoGroupSyncIO, currentOnly: Bool = false
    ) async -> Bool {
        if let before, before.adminAccountID != document.adminAccountID {
            return await handOverHolds(document, previous: before, io: io, currentOnly: currentOnly)
        }
        let admin = document.adminAccountID
        var key = io.knownSigningKey(admin)
        if key == nil || io.keyChains.needsLookup(accountID: admin, signingKey: key ?? "") {
            key = await io.lookupSigningKey(admin) ?? key
        }
        guard let key else { return false }
        if TaoGroups.verifyDocument(
            document, adminSigningPublicKey: key, keyChain: io.keyChains.chain(for: admin), currentOnly: currentOnly
        ) { return true }
        // The admin may have reissued its keys since: once more after a fresh lookup.
        guard currentOnly, let fresh = await io.lookupSigningKey(admin), fresh != key else { return false }
        return TaoGroups.verifyDocument(
            document, adminSigningPublicKey: fresh, keyChain: io.keyChains.chain(for: admin), currentOnly: true
        )
    }

    /// Whether a chain from `checkedChain` proves `target`, which the device could not check alone
    /// (a hand-over, or the revisions after one): the revision before it is in the chain and
    /// `target` holds after it.
    static func chainHolds(target: TaoGroupDocument, _ revisions: [TaoGroupRevisionRecord], io: TaoGroupSyncIO) async -> Bool {
        guard let before = revisions.first(where: { $0.document.revision == target.revision - 1 }) else { return false }
        return await revisionHolds(target, after: before.document, io: io, currentOnly: true)
    }

    /// A leave statement the device has not stored holds under the leaver's **current** key alone
    /// (docs/protocol.md "Retired keys"); stored ones are not checked again.
    static func leaveHolds(groupID: String, _ leave: TaoGroupLeave, io: TaoGroupSyncIO) async -> Bool {
        let leaver = leave.accountID
        var key = io.knownSigningKey(leaver)
        if key == nil || io.keyChains.needsLookup(accountID: leaver, signingKey: key ?? "") {
            key = await io.lookupSigningKey(leaver) ?? key
        }
        guard let key else { return false }
        if TaoGroups.verifyLeave(groupID: groupID, leave, signingPublicKey: key, keyChain: io.keyChains.chain(for: leaver),
                                 currentOnly: true) {
            return true
        }
        guard let fresh = await io.lookupSigningKey(leaver), fresh != key else { return false }
        return TaoGroups.verifyLeave(groupID: groupID, leave, signingPublicKey: fresh, keyChain: io.keyChains.chain(for: leaver),
                                     currentOnly: true)
    }

    /// The revisions and statements of the chain that hold, up to the target: each revision signed
    /// by its own admin, or — a hand-over — by the admin of the revision right before it; each
    /// exactly followed by the one that names its hash, and another admin's only through its
    /// hand-over (never across a gap); every statement signed by its leaver. The target is always
    /// in: the caller checked it, or the chain proves it (`chainHolds`).
    static func checkedChain(
        groupID: String, target: TaoGroupDocument, targetAfterSequence: Int, chain: TaoGroupRevisionsPayload,
        io: TaoGroupSyncIO, knownLeaves: [TaoGroupLeaveRecord] = [], log: inout [String]
    ) async -> ([TaoGroupRevisionRecord], [TaoGroupLeaveRecord]) {
        var parsed: [Int: TaoGroupRevisionRecord] = [:]
        for record in chain.revisions where record.document.groupID == groupID && record.document.revision <= target.revision {
            parsed[record.document.revision] = record
        }
        let targetHash = TaoGroups.documentHash(target)
        if parsed[target.revision].map({ TaoGroups.documentHash($0.document) != targetHash }) ?? true {
            parsed[target.revision] = TaoGroupRevisionRecord(document: target, afterSequence: targetAfterSequence)
        }
        var byNumber: [Int: TaoGroupRevisionRecord] = [:]
        for (number, record) in parsed {
            var holds = TaoGroups.documentHash(record.document) == targetHash
            if !holds { holds = await revisionHolds(record.document, after: parsed[number - 1]?.document, io: io) }
            if holds {
                byNumber[number] = record
            } else {
                log.append("Group \(groupID): revision \(number) left out, it does not hold.")
            }
        }
        var ordered: [TaoGroupRevisionRecord] = []
        for number in byNumber.keys.sorted(by: >) {
            guard let record = byNumber[number] else { continue }
            if let later = ordered.last?.document,
               (later.revision == number + 1 && later.previous != TaoGroups.documentHash(record.document))
                || (later.adminAccountID != record.document.adminAccountID
                    && !TaoGroups.isHandOver(later, previous: record.document)) {
                log.append("Group \(groupID): revision \(number) left out, revision \(later.revision) does not follow it.")
                continue
            }
            ordered.append(record)
        }
        ordered.reverse()
        var leaves: [TaoGroupLeaveRecord] = []
        for record in chain.leaves {
            var statement = record.statement
            guard statement.groupID.isEmpty || statement.groupID == groupID else { continue }
            statement.groupID = groupID
            // A statement this device stored already stays; a new one needs the leaver's current key.
            let stored = knownLeaves.contains {
                $0.statement.accountID == statement.accountID && $0.statement.revision == statement.revision
                    && $0.statement.signature == statement.signature
            }
            if stored {
                leaves.append(TaoGroupLeaveRecord(statement: statement, afterSequence: record.afterSequence))
            } else if await leaveHolds(groupID: groupID, statement, io: io) {
                leaves.append(TaoGroupLeaveRecord(statement: statement, afterSequence: record.afterSequence))
            } else {
                log.append("Group \(groupID): a leave statement of \(shortAccount(statement.accountID)) does not hold.")
            }
        }
        return (ordered, leaves)
    }
}

// MARK: - Sending (docs/group-chats.md §6.2, §7.1)

nonisolated enum TaoGroupSend {
    /// The copies of one group message still owed, as `TaoWeMember`s to seal to: the people of the
    /// effective membership (this account among them, for its other devices) and the bot when it
    /// gets one, less those already `accepted`. `held` are the people whose keys are held aside:
    /// their copy waits. `unknown` are accounts without keys here.
    struct Plan: Equatable, Sendable {
        var seal: [TaoWeMember]
        var held: [String]
        var unknown: [String]
    }

    static func plan(
        _ record: TaoGroupRecord, ownAccountID: String, sealForBot: Bool, accepted: Set<String>,
        keys: (String) -> TaoPinnedKeys?
    ) -> Plan {
        var plan = Plan(seal: [], held: [], unknown: [])
        let membership = record.membership()
        for accountID in TaoGroups.recipients(membership, ownAccountID: ownAccountID, sealForBot: sealForBot)
        where !accepted.contains(accountID) {
            if record.accounts[accountID]?.isFrozen == true { continue }
            guard let pinned = keys(accountID) else {
                plan.unknown.append(accountID)
                continue
            }
            if pinned.isHeld {
                plan.held.append(accountID)
                continue
            }
            plan.seal.append(TaoWeMember(
                accountID: accountID, displayName: record.name(of: accountID),
                signingPublicKey: pinned.signingPublicKey ?? "", encryptionPublicKey: pinned.encryptionPublicKey, addedAt: 0
            ))
        }
        return plan
    }

    /// The people a sent message must reach before it counts as sent: the effective membership,
    /// less frozen members and those whose keys are held aside.
    static func owedPeople(_ record: TaoGroupRecord, held: Set<String>) -> Set<String> {
        Set(record.membership().members.filter { record.accounts[$0]?.isFrozen != true && !held.contains($0) })
    }

    /// The plaintext with `addressed_to` (a message's, when it addresses anyone) and, for the bot's
    /// copy only, the `history` package.
    static func plaintext(_ plaintext: Data, addressedTo: [String], history: [TaoGroupHistoryEntry]? = nil) -> Data {
        guard !addressedTo.isEmpty || history != nil,
              var object = (try? JSONSerialization.jsonObject(with: plaintext)) as? [String: Any] else { return plaintext }
        if !addressedTo.isEmpty { object["addressed_to"] = addressedTo }
        if let history,
           let encoded = try? JSONEncoder().encode(history),
           let array = try? JSONSerialization.jsonObject(with: encoded) {
            object["history"] = array
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? plaintext
    }

    /// `addressed_to` of a received payload.
    static func addressedTo(in plaintext: Data) -> [String] {
        struct Probe: Decodable { var addressed_to: [String]? }
        return (try? JSONDecoder().decode(Probe.self, from: plaintext))?.addressed_to ?? []
    }

    /// The `attachments` a payload carries, as they are: a history entry keeps them.
    static func attachments(in plaintext: Data) -> [TaoJSONValue]? {
        struct Probe: Decodable { var attachments: [TaoJSONValue]? }
        let attachments = (try? JSONDecoder().decode(Probe.self, from: plaintext))?.attachments
        return attachments?.isEmpty == false ? attachments : nil
    }
}

// MARK: - `@` mentions (docs/group-chats.md §5.4, §6.3)

nonisolated enum TaoGroupMentions {
    struct Candidate: Hashable, Sendable {
        var accountID: String
        var name: String
        var isBot: Bool
    }

    /// The `@` token being typed at the end of `text`: what follows the last `@` that starts a word,
    /// when it holds no line break; nil otherwise.
    static func activeQuery(in text: String) -> String? {
        guard let at = text.lastIndex(of: "@") else { return nil }
        if at > text.startIndex {
            let before = text[text.index(before: at)]
            guard before.isWhitespace || before.isPunctuation else { return nil }
        }
        let query = text[text.index(after: at)...]
        guard !query.contains(where: \.isNewline), query.count <= 40 else { return nil }
        return String(query)
    }

    /// The suggestions for `query`: the bot first, then people by name; this account never.
    static func suggestions(_ candidates: [Candidate], query: String, ownAccountID: String) -> [Candidate] {
        let needle = query.lowercased()
        return candidates
            .filter { $0.accountID != ownAccountID && (needle.isEmpty || $0.name.lowercased().contains(needle)) }
            .sorted { lhs, rhs in
                if lhs.isBot != rhs.isBot { return lhs.isBot }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    /// `text` with the token being typed replaced by `@Name `.
    static func insert(_ candidate: Candidate, into text: String) -> String {
        guard let at = text.lastIndex(of: "@") else { return text + "@\(candidate.name) " }
        return String(text[..<at]) + "@\(candidate.name) "
    }

    /// The accounts whose `@Name` token stands in `text` (the name followed by the end, white space
    /// or punctuation), in byte order.
    static func mentioned(in text: String, candidates: [Candidate]) -> [String] {
        var found = Set<String>()
        for candidate in candidates where !candidate.name.isEmpty {
            var search = text.startIndex..<text.endIndex
            while let range = text.range(of: "@" + candidate.name, options: [.caseInsensitive], range: search) {
                let startsWord = range.lowerBound == text.startIndex
                    || text[text.index(before: range.lowerBound)].isWhitespace
                    || text[text.index(before: range.lowerBound)].isPunctuation
                let endsWord = range.upperBound == text.endIndex
                    || text[range.upperBound].isWhitespace || text[range.upperBound].isPunctuation
                if startsWord && endsWord {
                    found.insert(candidate.accountID)
                    break
                }
                search = range.upperBound..<text.endIndex
            }
        }
        return found.sorted(by: TaoGroups.precedes)
    }
}

// MARK: - The lines a group's chat draws (docs/group-chats.md §6.2 "System lines")

/// A change of the group, drawn in its chat where the broker accepted it (`after_sequence`): never
/// a message, never unread, never spoken.
nonisolated struct TaoGroupEvent: Hashable, Identifiable, Sendable {
    var id: String
    var afterSequence: Int
    var text: String
}

nonisolated enum TaoGroupEvents {
    static func events(_ record: TaoGroupRecord, name: (String) -> String) -> [TaoGroupEvent] {
        var events: [TaoGroupEvent] = []
        var previous: TaoGroupDocument?
        for item in record.revisions {
            let document = item.document
            let id = "\(record.groupID)#r\(document.revision)"
            guard let before = previous else {
                if document.revision == 1 {
                    events.append(TaoGroupEvent(id: id, afterSequence: item.afterSequence, text: groupCreated))
                }
                previous = document
                continue
            }
            func people(_ document: TaoGroupDocument) -> Set<String> {
                Set(document.members + (document.bot.map { [$0] } ?? []))
            }
            let added = people(document).subtracting(people(before))
            let leftBefore = Set(record.leaves.filter { $0.statement.revision == before.revision }.map(\.statement.accountID))
            let removed = people(before).subtracting(people(document)).subtracting(leftBefore)
            if !added.isEmpty {
                events.append(TaoGroupEvent(id: id + "+", afterSequence: item.afterSequence,
                                            text: nowInGroup(names(added, name))))
            }
            if !removed.isEmpty {
                events.append(TaoGroupEvent(id: id + "-", afterSequence: item.afterSequence,
                                            text: noLongerInGroup(names(removed, name))))
            }
            if document.adminAccountID != before.adminAccountID {
                events.append(TaoGroupEvent(id: id + "h", afterSequence: item.afterSequence,
                                            text: nowManages(name(document.adminAccountID))))
            }
            if document.title != before.title {
                events.append(TaoGroupEvent(id: id + "t", afterSequence: item.afterSequence, text: renamed(document.title)))
            }
            if document.archived != before.archived {
                events.append(TaoGroupEvent(id: id + "a", afterSequence: item.afterSequence,
                                            text: document.archived ? archived : reopened))
            }
            previous = document
        }
        for leave in record.leaves {
            events.append(TaoGroupEvent(
                id: "\(record.groupID)#l\(leave.statement.revision)-\(leave.statement.accountID)",
                afterSequence: leave.afterSequence, text: leftGroup(name(leave.statement.accountID))
            ))
        }
        return events.enumerated().sorted { lhs, rhs in
            lhs.element.afterSequence != rhs.element.afterSequence
                ? lhs.element.afterSequence < rhs.element.afterSequence : lhs.offset < rhs.offset
        }.map(\.element)
    }

    private static func names(_ ids: Set<String>, _ name: (String) -> String) -> String {
        ids.map(name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }.joined(separator: ", ")
    }

    /// Which of `events` go before each message: an event sits before the first message stored
    /// after it (a `server_sequence` above its `after_sequence`); the rest after the last message.
    static func placement(_ events: [TaoGroupEvent], messages: [(id: UUID, sequence: Int?)]) -> (before: [UUID: [TaoGroupEvent]], trailing: [TaoGroupEvent]) {
        var before: [UUID: [TaoGroupEvent]] = [:]
        var remaining = events[...]
        for message in messages {
            guard let sequence = message.sequence else { continue }
            var here: [TaoGroupEvent] = []
            while let first = remaining.first, first.afterSequence < sequence {
                here.append(first)
                remaining = remaining.dropFirst()
            }
            if !here.isEmpty { before[message.id] = here }
        }
        return (before, Array(remaining))
    }

    static var groupCreated: String { String(localized: "Group created", comment: "Group chat: system line for revision 1") }
    static func nowInGroup(_ names: String) -> String {
        String(localized: "Now in the group: \(names)", comment: "Group chat: system line, the members a revision added")
    }
    static func noLongerInGroup(_ names: String) -> String {
        String(localized: "No longer in the group: \(names)", comment: "Group chat: system line, the members a revision removed")
    }
    static func leftGroup(_ name: String) -> String {
        String(localized: "\(name) left the group", comment: "Group chat: system line, a member's leave statement")
    }
    static func renamed(_ title: String) -> String {
        String(localized: "Group renamed to “\(title)”", comment: "Group chat: system line, a new title")
    }
    static var archived: String { String(localized: "The group is archived", comment: "Group chat: system line, archived") }
    static var reopened: String { String(localized: "The group is open again", comment: "Group chat: system line, unarchived") }
    static func nowManages(_ name: String) -> String {
        String(localized: "\(name) now manages the group",
               comment: "Group chat: system line, the previous admin handed the group over to this one")
    }

    /// The line at the end of a frozen group's chat (docs/protocol.md "Handing over to a new admin").
    static func frozen(_ record: TaoGroupRecord, serverAdmin: String, name: (String) -> String) -> TaoGroupEvent {
        TaoGroupEvent(id: "\(record.groupID)#frozen", afterSequence: Int.max,
                      text: TaoGroupText.frozen(server: name(serverAdmin), previous: name(record.adminAccountID)))
    }
}

/// The lines We's chat draws from its signed lists (docs/client.md "We's signed member list"): who
/// came in and who went at each revision after the first, and a hand-over — never messages, never
/// unread. The first signed list draws nothing: it signed a We that was already there.
nonisolated enum TaoWeEvents {
    static func events(_ revisions: [TaoGroupRevisionRecord], name: (String) -> String) -> [TaoGroupEvent] {
        let ordered = revisions.sorted { $0.document.revision < $1.document.revision }
        var events: [TaoGroupEvent] = []
        for (before, item) in zip(ordered, ordered.dropFirst()) where item.document.revision == before.document.revision + 1 {
            let document = item.document
            let id = "we#r\(document.revision)"
            let added = Set(document.members).subtracting(before.document.members)
            let removed = Set(before.document.members).subtracting(document.members)
            if document.adminAccountID != before.document.adminAccountID {
                events.append(TaoGroupEvent(id: id + "h", afterSequence: item.afterSequence,
                                            text: nowManagesWe(name(document.adminAccountID))))
            }
            if !added.isEmpty {
                events.append(TaoGroupEvent(id: id + "+", afterSequence: item.afterSequence, text: nowInWe(names(added, name))))
            }
            if !removed.isEmpty {
                events.append(TaoGroupEvent(id: id + "-", afterSequence: item.afterSequence, text: noLongerInWe(names(removed, name))))
            }
        }
        return events
    }

    /// The line at the end of We's chat while it is frozen: the server's admin did not sign its list.
    static func frozen(document: TaoGroupDocument, serverAdmin: String, name: (String) -> String) -> TaoGroupEvent {
        TaoGroupEvent(id: "we#frozen", afterSequence: Int.max,
                      text: TaoGroupText.frozenWe(server: name(serverAdmin), previous: name(document.adminAccountID)))
    }

    private static func names(_ ids: Set<String>, _ name: (String) -> String) -> String {
        ids.map(name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }.joined(separator: ", ")
    }

    static func nowInWe(_ names: String) -> String {
        String(localized: "Now in We: \(names)", comment: "We chat: system line, the people a signed list added")
    }
    static func noLongerInWe(_ names: String) -> String {
        String(localized: "No longer in We: \(names)", comment: "We chat: system line, the people a signed list took off")
    }
    static func nowManagesWe(_ name: String) -> String {
        String(localized: "\(name) now manages We", comment: "We chat: system line, the previous admin handed We over to this one")
    }
}

// MARK: - The chat's revision in a payload (docs/protocol.md)

/// A group or We copy whose `chat_revision` names a revision this device has not applied yet: kept
/// aside, acknowledged and unseen, and judged again whenever the groups or We change, for at most
/// `TaoSharedChatHold.keptFor`. The envelope is kept as its JSON, the plaintext as it opened.
nonisolated struct TaoHeldSharedCopy: Codable, Hashable, Sendable {
    var chatID: String
    var messageID: String
    var envelope: Data
    var plaintext: Data
    var heldAt: Date
    var fromHistory: Bool
    var legacyServerSequence: Int?

    enum CodingKeys: String, CodingKey {
        case chatID = "chat_id"
        case messageID = "message_id"
        case envelope
        case plaintext
        case heldAt = "held_at"
        case fromHistory = "from_history"
        case legacyServerSequence = "legacy_server_sequence"
    }

    var envelopePayload: MessageEnvelopePayload? {
        try? JSONDecoder().decode(MessageEnvelopePayload.self, from: envelope)
    }

    /// A message, rather than a reaction, an edit or a tombstone: only a message draws the line.
    var isMessage: Bool { TaoPlaintextProbe(plaintext).v1Kind == TaoGroups.messageKind }

    var serverSequence: Int? { envelopePayload?.serverSequence ?? legacyServerSequence }
}

/// A line a group or We draws for a copy it did not show: its author was no
/// longer in the chat, its TaoS sends no `chat_revision`, or the member list it named never came.
nonisolated struct TaoSharedChatNotice: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case removed
        case outdated
        case expired
    }

    /// The copy's transport id: one line per copy, however often it is delivered again.
    var id: String
    var chatID: String
    var kind: Kind
    var authorAccountID: String
    /// Where the line sits: before the first message stored after it, as a group's events.
    var afterSequence: Int

    enum CodingKeys: String, CodingKey {
        case id
        case chatID = "chat_id"
        case kind
        case authorAccountID = "author_account_id"
        case afterSequence = "after_sequence"
    }
}

nonisolated enum TaoSharedChatHold {
    /// A held copy whose revision never came is dropped after a week.
    static let keptFor: TimeInterval = 7 * 24 * 60 * 60
    /// At most this many copies are held, the oldest dropped first.
    static let maxHeld = 200
    /// At most this many lines per chat, the newest kept.
    static let maxNotices = 100

    /// `state` with `copy` held (once per transport id); whether it changed.
    @discardableResult
    static func hold(_ copy: TaoHeldSharedCopy, in state: inout TaoGroupsState) -> Bool {
        guard !state.held.contains(where: { $0.messageID == copy.messageID }) else { return false }
        state.held.append(copy)
        if state.held.count > maxHeld { state.held.removeFirst(state.held.count - maxHeld) }
        return true
    }

    /// `state` with a line for a copy not shown (once per transport id); whether it changed.
    @discardableResult
    static func note(_ notice: TaoSharedChatNotice, in state: inout TaoGroupsState) -> Bool {
        guard !state.notices.contains(where: { $0.id == notice.id }) else { return false }
        state.notices.append(notice)
        let inChat = state.notices.filter { $0.chatID == notice.chatID }
        if inChat.count > maxNotices {
            let dropped = Set(inChat.sorted { $0.afterSequence < $1.afterSequence }.prefix(inChat.count - maxNotices).map(\.id))
            state.notices.removeAll { $0.chatID == notice.chatID && dropped.contains($0.id) }
        }
        return true
    }

    /// A line's place for a copy stored at `sequence`: right before it; at the end without one.
    static func afterSequence(_ sequence: Int?) -> Int {
        sequence.map { $0 - 1 } ?? Int.max - 1
    }

    /// The lines of `chatID` among `events` (a group's or We's), in the order `placement` needs:
    /// one per copy not shown, and one while a message of it is held.
    static func events(
        chatID: String, state: TaoGroupsState, adding events: [TaoGroupEvent], name: (String) -> String
    ) -> [TaoGroupEvent] {
        var lines: [TaoGroupEvent] = state.notices.filter { $0.chatID == chatID }.map { notice in
            TaoGroupEvent(id: "\(chatID)#n-\(notice.id)", afterSequence: notice.afterSequence,
                          text: text(notice, isWe: chatID == TaoWe.chatID, name: name))
        }
        if let first = state.held.first(where: { $0.chatID == chatID && $0.isMessage }) {
            lines.append(TaoGroupEvent(id: "\(chatID)#held", afterSequence: afterSequence(first.serverSequence),
                                       text: TaoGroupText.waitingForMemberList))
        }
        guard !lines.isEmpty else { return events }
        return (events + lines).enumerated().sorted { lhs, rhs in
            lhs.element.afterSequence != rhs.element.afterSequence
                ? lhs.element.afterSequence < rhs.element.afterSequence : lhs.offset < rhs.offset
        }.map(\.element)
    }

    static func text(_ notice: TaoSharedChatNotice, isWe: Bool, name: (String) -> String) -> String {
        switch notice.kind {
        case .removed:
            isWe ? TaoGroupText.removedFromWe(name(notice.authorAccountID))
                : TaoGroupText.removedFromGroup(name(notice.authorAccountID))
        case .outdated:
            TaoGroupText.senderOutdated(name(notice.authorAccountID))
        case .expired:
            TaoGroupText.memberListNeverCame
        }
    }
}

// MARK: - The admin's revisions (docs/group-chats.md §6.4)

nonisolated enum TaoGroupAdmin {
    /// Revision 1 of a new group: the title trimmed, the people, the bot (or none).
    static func newGroup(title: String, members: [String], bot: String?, admin: String, now: Int) -> TaoGroupDocument {
        TaoGroupDocument(
            groupID: TaoGroups.newGroupID(), revision: 1, previous: "", adminAccountID: admin,
            title: TaoGroups.trimmedTitle(title), archived: false, members: members, botAccountID: bot, issuedAt: now
        )
    }

    /// The next revision after `latest` with `change` applied (unsigned).
    static func next(after latest: TaoGroupDocument, now: Int, _ change: (inout TaoGroupDocument) -> Void) -> TaoGroupDocument {
        var document = latest
        document.revision = latest.revision + 1
        document.previous = TaoGroups.documentHash(latest)
        document.signature = ""
        document.issuedAt = max(now, latest.issuedAt + 1)
        change(&document)
        return document
    }

    /// The silent clean-up of the admin's client (docs/group-chats.md §6.2): the members who left
    /// against the latest revision and the deleted accounts go. Nil when there is nothing to do.
    static func cleanup(_ record: TaoGroupRecord, deleted: Set<String>, now: Int) -> TaoGroupDocument? {
        let leaving = Set(record.currentLeaves.map(\.accountID)).union(deleted)
        let latest = record.latest
        let members = latest.members.filter { !leaving.contains($0) }
        let bot = latest.bot.flatMap { leaving.contains($0) ? nil : $0 }
        guard members != latest.members || bot != latest.bot else { return nil }
        return next(after: latest, now: now) { document in
            document.members = members
            document.botAccountID = bot
            // A group without people must be archived (the shape rule).
            if members.isEmpty { document.archived = true }
        }
    }
}

// MARK: - We's signed member list (docs/protocol.md "We's signed member list")

/// An entry of the admin's list in `GET /v1/we` (only for the server admin): what its client signs.
nonisolated struct TaoWeListEntryPayload: Codable, Hashable, Sendable {
    var accountID: String
    var displayName: String?

    var name: String? { displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case displayName = "display_name"
    }
}

/// `GET /v1/we` with the signed list: what `TaoWeChatPayload` reads, plus the latest We document,
/// the admin's keys to check it, and for the server admin `manager` and the list it signs. Brokers
/// before schema 34 send none of them.
nonisolated struct TaoWeChatSignedPayload: Decodable, Sendable, TaoCarriesKeyChains {
    var chat: TaoWeChatPayload
    var document: TaoGroupDocument?
    var admin: TaoGroupAccountPayload?
    var manager: Bool
    var list: [TaoWeListEntryPayload]?
    /// The highest `server_sequence` when the broker accepted `document`.
    var afterSequence: Int?
    /// docs/protocol.md "Handing over to a new admin": this account signed `document` as an earlier
    /// server admin, and hands it over to `admin`.
    var handOver: Bool

    enum CodingKeys: String, CodingKey {
        case document
        case admin
        case manager
        case list
        case afterSequence = "after_sequence"
        case handOver = "hand_over"
    }

    init(chat: TaoWeChatPayload, document: TaoGroupDocument? = nil, admin: TaoGroupAccountPayload? = nil,
         manager: Bool = false, list: [TaoWeListEntryPayload]? = nil, afterSequence: Int? = nil, handOver: Bool = false) {
        self.chat = chat
        self.document = document
        self.admin = admin
        self.manager = manager
        self.list = list
        self.afterSequence = afterSequence
        self.handOver = handOver
    }

    init(from decoder: Decoder) throws {
        chat = try TaoWeChatPayload(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        document = try? container.decodeIfPresent(TaoGroupDocument.self, forKey: .document)
        admin = try? container.decodeIfPresent(TaoGroupAccountPayload.self, forKey: .admin)
        manager = (try? container.decodeIfPresent(Bool.self, forKey: .manager)) ?? false
        list = try? container.decodeIfPresent([TaoWeListEntryPayload].self, forKey: .list)
        afterSequence = try? container.decodeIfPresent(Int.self, forKey: .afterSequence)
        handOver = (try? container.decodeIfPresent(Bool.self, forKey: .handOver)) ?? false
    }

    func registerKeyChains(in chains: TaoKeyChains) { chat.registerKeyChains(in: chains) }
}

/// `PUT /v1/we/document`.
nonisolated struct TaoWeDocumentPutPayload: Encodable, Sendable {
    var document: TaoGroupDocument
}

/// The admin's question before its client signs people into We: the people added (name and short
/// id, since a name is the broker's word), those taken off, and the unsigned next revision.
nonisolated struct TaoWeSigningRequest: Hashable, Identifiable, Sendable {
    var added: [TaoWeListEntryPayload]
    var removed: [String]
    var document: TaoGroupDocument

    var id: String { "\(document.revision):\(document.members.joined(separator: ","))" }
}

/// docs/protocol.md "We's signed member list", docs/client.md "We's signed member list": a member
/// checks the list the admin signed with the group code and seals only to it; the admin's client
/// signs Server Admin's list — removals without asking, additions only on the admin's yes.
enum TaoWeSigned {
    /// `PUT /v1/we/document` takes it.
    static let capability = "we-signed"

    struct Checked {
        var document: TaoGroupDocument?
        /// The checked chain up to `document` (`GET /v1/we/revisions`), the known one kept.
        var revisions: [TaoGroupRevisionRecord]?
        var refused: Bool
        /// The server admin pin and the earlier admins it moved from (rule 3, shared with groups):
        /// pinned by the first list applied here, moved along a hand-over.
        var serverAdmin: String?
        var formerServerAdmins: Set<String>
        var log: String?

        /// The pins as they now stand, into the groups' state.
        func pins(into state: inout TaoGroupsState) {
            state.serverAdminAccountID = serverAdmin
            state.formerServerAdmins = formerServerAdmins
        }
    }

    /// The document `GET /v1/we` named, checked against the applied one by the group rules 1–4
    /// (`TaoGroupSync.decide`): applied when it holds, the applied one kept otherwise. No document
    /// keeps what was applied; a refused one with nothing applied stops We's sending. A hand-over
    /// (docs/protocol.md "Handing over to a new admin") holds under the previous admin's key, or —
    /// for a device that did not see it come — through the chain. The chain up to the applied list
    /// is read whenever the applied one is new to it.
    static func check(
        _ payload: TaoWeChatSignedPayload, applied: TaoGroupDocument?, known: [TaoGroupRevisionRecord]?,
        groups: TaoGroupsState, io: TaoGroupSyncIO
    ) async -> Checked {
        var pins = groups
        var result = Checked(document: applied, revisions: known, refused: false, serverAdmin: pins.serverAdminAccountID,
                             formerServerAdmins: pins.formerServerAdmins, log: nil)
        guard let document = payload.document else {
            if applied != nil { result.log = "We: the broker named no signed list; the one applied here stays." }
            return result
        }
        guard TaoGroups.isWeDocument(document) else {
            result.refused = applied == nil
            result.log = "We: the broker's signed list names another chat; not applied."
            return result
        }
        let decision = await TaoGroupSync.decide(
            document, applied: applied, serverAdmin: pins.serverAdminPin(for: document.adminAccountID), io: io
        )
        var chain: [TaoGroupRevisionRecord]?
        switch decision {
        case .apply:
            if applied == nil, pins.serverAdminAccountID == nil { pins.serverAdminAccountID = document.adminAccountID }
            result.document = document
        case .same:
            break
        case .handOver, .invalid, .otherGroupAdmin:
            var log: [String] = []
            let fetched = (try? await io.revisions(TaoWe.chatID)) ?? TaoGroupRevisionsPayload(revisions: [], leaves: [])
            let (revisions, _) = await TaoGroupSync.checkedChain(
                groupID: TaoWe.chatID, target: document, targetAfterSequence: payload.afterSequence ?? 0, chain: fetched,
                io: io, log: &log
            )
            let reaches = applied.map { held in
                revisions.contains { TaoGroups.documentHash($0.document) == TaoGroups.documentHash(held) }
            } ?? true
            var proven = decision == .handOver
            if !proven { proven = await TaoGroupSync.chainHolds(target: document, revisions, io: io) && reaches }
            if proven {
                if pins.serverAdminAccountID == nil, let first = revisions.first {
                    pins.serverAdminAccountID = first.document.adminAccountID
                }
                pins.followHandOvers((known ?? []) + revisions)
            }
            if proven, applied != nil || pins.isKnownAdmin(document.adminAccountID) {
                result.document = document
                chain = revisions
            } else {
                result.refused = applied == nil
                result.log = "We: signed list revision \(document.revision) not applied (\(decision.rawValue))."
            }
        default:
            result.refused = applied == nil
            result.log = "We: signed list revision \(document.revision) not applied (\(decision.rawValue))."
        }
        if let current = result.document {
            let currentHash = TaoGroups.documentHash(current)
            if chain == nil, !(known ?? []).contains(where: { TaoGroups.documentHash($0.document) == currentHash }) {
                var log: [String] = []
                let fetched = (try? await io.revisions(TaoWe.chatID)) ?? TaoGroupRevisionsPayload(revisions: [], leaves: [])
                let afterSequence = current == document ? payload.afterSequence ?? 0 : 0
                chain = await TaoGroupSync.checkedChain(
                    groupID: TaoWe.chatID, target: current, targetAfterSequence: afterSequence, chain: fetched, io: io, log: &log
                ).0
            }
            if let chain {
                var byNumber = Dictionary((known ?? []).map { ($0.document.revision, $0) }, uniquingKeysWith: { _, new in new })
                for record in chain { byNumber[record.document.revision] = record }
                result.revisions = byNumber.keys.sorted().filter { $0 <= current.revision }.compactMap { byNumber[$0] }
            }
        }
        result.serverAdmin = pins.serverAdminAccountID
        result.formerServerAdmins = pins.formerServerAdmins
        return result
    }

    /// docs/client.md "We's signed member list": whether the author of a We copy stored at
    /// `sequence` was in We by the lists this device checked (`TaoGroups.isWeMember`). A copy older
    /// than every list it holds, when those do not reach back to the first, is not judged.
    static func authorHolds(_ accountID: String, atServerSequence sequence: Int?, revisions: [TaoGroupRevisionRecord]?) -> Bool {
        guard let revisions, let oldest = revisions.min(by: { $0.document.revision < $1.document.revision }) else { return true }
        let sequence = sequence ?? Int.max
        if oldest.document.revision > 1, sequence <= oldest.afterSequence { return true }
        return TaoGroups.isWeMember(accountID, atServerSequence: sequence, revisions: revisions)
    }

    enum Plan: Equatable {
        case none
        /// Only removals: signed without asking.
        case sign(TaoGroupDocument)
        /// Additions: the admin is asked first.
        case ask(TaoWeSigningRequest)
    }

    /// What the admin's client does with Server Admin's `list` against the latest list it applied:
    /// nothing when they agree (or the chain is another admin's), else the next revision.
    static func plan(list: [TaoWeListEntryPayload], applied: TaoGroupDocument?, adminAccountID: String,
                     now: Int) -> Plan {
        if let applied, applied.adminAccountID != adminAccountID { return .none }
        let wanted = Set(list.map(\.accountID))
        let have = Set(applied?.members ?? [])
        guard wanted != have || applied == nil, !(applied == nil && wanted.isEmpty) else { return .none }
        var document = TaoGroups.nextWeDocument(adminAccountID: adminAccountID, members: Array(wanted),
                                                issuedAt: now, applied: applied)
        if let applied { document.issuedAt = max(now, applied.issuedAt + 1) }
        let added = list.filter { !have.contains($0.accountID) }
            .sorted { ($0.name ?? $0.accountID).localizedStandardCompare($1.name ?? $1.accountID) == .orderedAscending }
        guard !added.isEmpty else { return .sign(document) }
        let removed = have.subtracting(wanted).sorted()
        return .ask(TaoWeSigningRequest(added: added, removed: removed, document: document))
    }

    /// "Anna (a1b2c3…d4e5f6), Boris (…)": a name with its short id, as the question shows it.
    static func names(_ entries: [TaoWeListEntryPayload]) -> String {
        entries.map { entry in
            entry.name.map { "\($0) (\(shortAccount(entry.accountID)))" } ?? shortAccount(entry.accountID)
        }.joined(separator: ", ")
    }

    static var questionTitle: String {
        String(localized: "Sign who is in We?", comment: "We's signed members: the admin's question before its app signs people into We")
    }

    static func questionMessage(added: String, removed: String?) -> String {
        let addedLine = String(
            format: String(localized: "Server Admin added to We: %@. Members' apps send We messages only to the people your signature lists.",
                           comment: "We's signed members: the question's text; the argument is the people added, each with a short id"),
            added
        )
        guard let removed, !removed.isEmpty else { return addedLine }
        return addedLine + "\n" + String(
            format: String(localized: "Taken off: %@.", comment: "We's signed members: the people taken off We, in the question"),
            removed
        )
    }

    static var sign: String { String(localized: "Sign", comment: "We's signed members: signs the list") }
    static var notNow: String { String(localized: "Not Now", comment: "We's signed members: leaves the list unsigned for now") }

    static func signFailed(_ error: String) -> String {
        String(format: String(localized: "Couldn't sign We's members: %@", comment: "We's signed members: toast when signing failed"), error)
    }

    /// A Server Admin command that may change the admin's list: the client reads We again after it
    /// (the broker also says so with the groups revision).
    static func changesList(_ event: [String: TaoJSONValue]) -> Bool {
        guard case .string(let type)? = event["type"] else { return false }
        return ["we.add", "we.remove", "we.set", "circle.set", "account.delete"].contains(type)
    }

    /// docs/client.md "We's signed member list": no signed list is applied yet on a broker that
    /// keeps one; the message stays in the outbox.
    static var membershipUnknown: String {
        String(localized: "We's member list is not signed yet; the message waits.",
               comment: "we_membership_unknown")
    }

    static var notSigned: String {
        String(localized: "We's member list is not signed by this server's admin, so nothing was sent.",
               comment: "We: a send stopped because the signed member list could not be checked")
    }
}

// MARK: - Handing over to a new admin (docs/protocol.md "Handing over to a new admin")

/// The previous admin's question before its client hands groups and We over: the server's admin
/// now (name and short id, since a name is the broker's word) and what it would get.
nonisolated struct TaoHandOverRequest: Hashable, Identifiable, Sendable {
    var newAdminAccountID: String
    var newAdminName: String?
    var groups: [String]
    var titles: [String]
    var we: Bool

    var id: String { "\(newAdminAccountID):\(groups.joined(separator: ",")):\(we)" }
}

/// docs/client.md "Retired keys", "The admin signs its groups again": a group or We whose latest
/// revision this account signed with a key it no longer holds gets the next revision with the same
/// content — the hand-over's preparation, keeping this account as the admin — signed with the
/// current key, without a question. One that waits for its hand-over is handed over instead.
nonisolated enum TaoAdminResign {
    /// `document` is this account's and its signature does not verify under `signingPublicKey`.
    static func needsResign(_ document: TaoGroupDocument, ownAccountID: String, signingPublicKey: String) -> Bool {
        document.adminAccountID == ownAccountID && !document.signature.isEmpty
            && !TaoKeyRotation.verifies(signingPublicKey, TaoGroups.canonicalDocument(document), document.signature)
    }

    /// The unsigned next revision of each group to sign again, by group id.
    static func groups(_ state: TaoGroupsState, ownAccountID: String, signingPublicKey: String, now: Int)
        -> [(groupID: String, document: TaoGroupDocument)] {
        state.groups.values
            .filter { !state.handOver.contains($0.groupID) }
            .filter { needsResign($0.latest, ownAccountID: ownAccountID, signingPublicKey: signingPublicKey) }
            .sorted { $0.groupID < $1.groupID }
            .compactMap { record in
                TaoHandOver.groupDocument(record, to: ownAccountID, now: now).map { (record.groupID, $0) }
            }
    }

    /// The unsigned next revision of We to sign again, when it needs one.
    static func we(_ state: TaoWeState?, ownAccountID: String, signingPublicKey: String, now: Int)
        -> TaoGroupDocument? {
        guard let state, state.handOver != true, let applied = state.document,
              needsResign(applied, ownAccountID: ownAccountID, signingPublicKey: signingPublicKey) else { return nil }
        return TaoHandOver.weDocument(state, to: ownAccountID, now: now)
    }
}

/// After `TAO_ADMIN_ACCOUNT_ID` changes, the groups and We the previous admin signed stay as they
/// are until its own client hands them over: the next revision of each, naming the new admin and
/// signed by this account, with the same title, archive and bot, and only the people still in.
nonisolated enum TaoHandOver {
    /// What this account has to hand over: the groups `GET /v1/groups` lists in `hand_over` whose
    /// latest revision it signed, and We when `GET /v1/we` says `hand_over` and it signed the list.
    static func request(groups: TaoGroupsState, we: TaoWeState?, ownAccountID: String, now: Int,
                        name: (String) -> String?) -> TaoHandOverRequest? {
        let newAdmin = groups.admin?.accountID ?? we?.serverAdminAccountID
        guard let newAdmin, newAdmin != ownAccountID else { return nil }
        let records = groups.handOver.compactMap { groups.groups[$0] }
            .filter { $0.adminAccountID == ownAccountID && groupDocument($0, to: newAdmin, now: now) != nil }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let handsWe = we?.handOver == true && we?.document?.adminAccountID == ownAccountID
        guard !records.isEmpty || handsWe else { return nil }
        return TaoHandOverRequest(
            newAdminAccountID: newAdmin, newAdminName: groups.admin?.name ?? name(newAdmin),
            groups: records.map(\.groupID), titles: records.map(\.title), we: handsWe
        )
    }

    /// The unsigned hand-over of a group: its effective members (those who left against the latest
    /// revision and deleted accounts out), its bot unless gone. Nil when that no longer makes a
    /// group (nobody left in one that is not archived).
    static func groupDocument(_ record: TaoGroupRecord, to newAdmin: String, now: Int) -> TaoGroupDocument? {
        let membership = record.membership()
        var document = TaoGroups.nextHandOver(record.latest, to: newAdmin, issuedAt: now, members: membership.members)
        document.botAccountID = membership.botAccountID
        return TaoGroups.isWellFormed(document) ? document : nil
    }

    /// The unsigned hand-over of We: its people, less those the broker no longer names when this
    /// account is in We (a removal is the safe direction).
    static func weDocument(_ state: TaoWeState, to newAdmin: String, now: Int) -> TaoGroupDocument? {
        guard let applied = state.document else { return nil }
        let named = Set(state.members.map(\.accountID))
        let members = state.member ? applied.members.filter(named.contains) : applied.members
        return TaoGroups.nextHandOver(applied, to: newAdmin, issuedAt: now, members: members)
    }

    static var title: String {
        String(localized: "Hand over to the new admin?", comment: "Hand-over: the previous admin's question")
    }

    static func message(_ request: TaoHandOverRequest) -> String {
        let admin = request.newAdminName.map { "\($0) (\(shortAccount(request.newAdminAccountID)))" }
            ?? shortAccount(request.newAdminAccountID)
        let chats = ((request.we ? [TaoWe.displayName] : []) + request.titles.map { "“\($0)”" }).joined(separator: ", ")
        return String(
            format: String(localized: "This server's admin is now %1$@. Until you hand over %2$@, nobody can change who is in them.",
                           comment: "Hand-over: the question's text; the new admin with a short id, then We and the groups' titles"),
            admin, chats
        )
    }

    static var handOver: String { String(localized: "Hand Over", comment: "Hand-over: signs the hand-over") }

    static func failed(_ error: String) -> String {
        String(format: String(localized: "Couldn't hand over: %@", comment: "Hand-over: toast when it failed"), error)
    }
}

// MARK: - Strings (docs/group-chats.md §6.5)

nonisolated enum TaoGroupText {
    static func memberCount(_ count: Int) -> String {
        String(localized: "Group · \(count) members", comment: "Group Info subtitle with the number of members (plural)")
    }
    static func managedBy(_ name: String) -> String {
        String(localized: "Managed by \(name)", comment: "Group Info: the admin who manages the group")
    }
    static var members: String { String(localized: "Members", comment: "Group Info: the members section") }
    static var botCaption: String {
        String(localized: "Reads and answers only what is addressed to it: an @mention or a reply in its thread.",
               comment: "Group Info: the caption under the group's bot")
    }
    static func botReads(_ bot: String) -> String {
        String(localized: "\(bot) will read this and the group's conversation",
               comment: "Group composer: the line above the field while the message is addressed to the bot")
    }
    static var groups: String { String(localized: "Groups", comment: "Forward picker and Settings: the groups section") }
    static var leaveGroup: String { String(localized: "Leave Group…", comment: "Group: the action that leaves it") }
    static func leaveTitle(_ title: String) -> String {
        String(localized: "Leave “\(title)”?", comment: "Leave-group confirmation title with the group's title")
    }
    static var leaveMessage: String {
        String(localized: "The chat is removed from all your devices and its messages stop coming. Only the admin can add you back.",
               comment: "Leave-group confirmation text")
    }
    static var leave: String { String(localized: "Leave", comment: "Leave-group confirmation button") }
    static func left(_ title: String) -> String {
        String(localized: "Left “\(title)”.", comment: "Toast after leaving a group, with its title")
    }
    static func leavingFailed(_ error: String) -> String {
        String(localized: "Leaving failed: \(error)", comment: "Toast when leaving a group failed, with the error")
    }
    static var notInGroup: String { String(localized: "You are no longer in this group.", comment: "Group: read-only footer for a former member") }
    static var archivedFooter: String { String(localized: "This group is archived.", comment: "Group: read-only footer of an archived group") }
    static func deleteMessage(_ title: String) -> String {
        String(localized: "It will be deleted for everyone in “\(title)”.", comment: "Delete-message confirmation in a group, with its title")
    }
    static func deleteThread(_ title: String, replies: Int) -> String {
        String(localized: "This message and its \(replies) replies will be deleted for everyone in “\(title)”.",
               comment: "Delete-thread confirmation in a group, with the number of replies and the title")
    }
    static func keyChanged(_ name: String) -> String {
        String(localized: "\(name): the security key has changed. Your messages are not sent to this member until you compare the safety code or accept the new key.",
               comment: "Group banner: a member's key changed")
    }
    static func foreignAdmin(_ name: String, pinned: String) -> String {
        String(localized: "Managed by a different admin: \(name). Your other groups are managed by \(pinned). Compare safety codes before you write here.",
               comment: "Group banner instead of the composer: another admin manages this group")
    }
    static var compareSafetyCode: String { String(localized: "Compare Safety Code", comment: "Group banner button") }
    static var acceptNewKey: String { String(localized: "Accept New Key", comment: "Group banner button") }
    static var acceptAdmin: String { String(localized: "Accept Admin", comment: "Group banner button") }
    static var newGroup: String { String(localized: "New Group", comment: "Admin: the action that makes a group") }
    static var groupName: String { String(localized: "Group Name", comment: "Admin: the group title field") }
    static var people: String { String(localized: "People", comment: "Admin: the people section of the member picker") }
    static var guests: String { String(localized: "Guests", comment: "Admin: the outer-circle section of the member picker") }
    static var bot: String { String(localized: "Bot", comment: "Admin: the bot section of the member picker") }
    static var you: String { String(localized: "You", comment: "Admin: this account in the member picker") }
    static func selected(_ count: Int) -> String {
        String(localized: "\(count) selected", comment: "Admin: the member picker's footer with the number chosen")
    }
    static var create: String { String(localized: "Create", comment: "Admin: the button that makes the group") }
    static var rename: String { String(localized: "Rename…", comment: "Admin: Group Info action") }
    static var addMembers: String { String(localized: "Add Members…", comment: "Admin: Group Info action") }
    static var removeFromGroup: String { String(localized: "Remove from Group", comment: "Admin: member row action") }
    static var archiveGroup: String { String(localized: "Archive Group…", comment: "Admin: Group Info action") }
    static var unarchiveGroup: String { String(localized: "Unarchive Group", comment: "Admin: Group Info action") }
    static var renameGroup: String { String(localized: "Rename Group", comment: "Admin: the rename sheet's title") }
    static func removeTitle(_ name: String, from title: String) -> String {
        String(localized: "Remove \(name) from “\(title)”?", comment: "Admin: remove-member confirmation title")
    }
    static var removeMessage: String {
        String(localized: "New messages stop going to them; what they already have stays on their devices.",
               comment: "Admin: remove-member confirmation text")
    }
    static var remove: String { String(localized: "Remove", comment: "Admin: remove-member confirmation button") }
    static func archiveTitle(_ title: String) -> String {
        String(localized: "Archive “\(title)”?", comment: "Admin: archive confirmation title")
    }
    static var archiveMessage: String {
        String(localized: "Nobody can write to it until you unarchive it. Members keep its history.",
               comment: "Admin: archive confirmation text")
    }
    static var archive: String { String(localized: "Archive", comment: "Admin: archive confirmation button") }
    static var noGroups: String { String(localized: "No groups yet", comment: "Admin settings: the groups list is empty") }
    static var archivedBadge: String { String(localized: "Archived", comment: "Admin settings: a group in the archive") }
    static func createFailed(_ error: String) -> String {
        String(localized: "Couldn't create the group: \(error)", comment: "Admin toast: creating a group failed")
    }
    static func changeFailed(_ error: String) -> String {
        String(localized: "Couldn't change the group: \(error)", comment: "Admin toast: changing a group failed")
    }
    static var groupInfo: String { String(localized: "Group Info", comment: "Menu item and title of a group's info") }
    static var groupWord: String { String(localized: "Group", comment: "Accessibility: the kind of chat that is a group") }
    static var messageMember: String { String(localized: "Message", comment: "Member card: open the direct chat") }
    static var markVerified: String { String(localized: "Mark as Verified", comment: "Member card: mark the safety code compared") }
    static var unmarkVerified: String { String(localized: "Mark as Not Verified", comment: "Member card: unmark") }
    static var verified: String { String(localized: "Verified", comment: "Member card: the safety code was compared") }
    static var safetyCode: String { String(localized: "Safety Code", comment: "Member card: the section with the 60 digits") }
    static var safetyCodeBaukode: String { String(localized: "Safety code Baukode", comment: "Member card: accessibility label of the safety code's Baukode") }
    static func compareMemberCode(_ name: String) -> String {
        String(localized: "Compare these digits with the ones \(name) sees for you — read them to each other or scan the code. If they match, nobody is between you.",
               comment: "Member card: how to compare the safety code with a group member")
    }
    static var guestBadge: String { String(localized: "Guest", comment: "Admin: a guest of the outer circle") }
    /// docs/protocol.md "Handing over to a new admin".
    static func frozen(server: String, previous: String) -> String {
        String(localized: "Frozen: the server's admin is now \(server). Who is in this group stays as it is until \(previous) hands it over.",
               comment: "Group: the line of a group its previous admin has not handed over yet; the new admin, then the previous one")
    }
    static func frozenWe(server: String, previous: String) -> String {
        String(localized: "Frozen: the server's admin is now \(server). Who is in We stays as it is until \(previous) hands it over.",
               comment: "We: the line while the previous admin has not handed We over yet; the new admin, then the previous one")
    }
    static var waitingForHandOver: String {
        String(localized: "Waiting for hand-over", comment: "Admin settings: a group the previous admin has not handed over yet")
    }

    // docs/protocol.md "The chat's revision in a payload": the lines for copies a group or We did not show.
    static var waitingForMemberList: String {
        String(localized: "A message is waiting for the member list to update",
               comment: "Group or We chat: system line while a copy names a member list this device has not received yet")
    }
    static var memberListNeverCame: String {
        String(localized: "A message was not shown: the member list it names never arrived",
               comment: "Group or We chat: system line, a held copy dropped after a week")
    }
    static func removedFromGroup(_ name: String) -> String {
        String(localized: "A message from \(name), sent before they were removed from the group, is not shown",
               comment: "Group chat: system line, a copy from a member no longer in the group that names an older member list")
    }
    static func removedFromWe(_ name: String) -> String {
        String(localized: "A message from \(name), sent before they were removed from We, is not shown",
               comment: "We chat: system line, a copy from someone no longer in We that names an older member list")
    }
    static func senderOutdated(_ name: String) -> String {
        String(localized: "A message from \(name) is not shown: their TaoS needs an update",
               comment: "Group or We chat: system line, a copy from an app too old to name the member list")
    }
}

#if DEBUG
// MARK: - The demo's group (docs/group-chats.md §6.7)

/// The group of DEBUG demo mode on both Apple clients: "Family", which the demo account manages — Mom,
/// Dad and Masha with the Assistant as its bot, then Aunt Olga, who is not a contact, so her keys sit
/// in the shared pin store and her member card shows a safety code and its QR. Signed by the demo
/// account, it holds as a real group would; the screens read it like any other. The timeline places
/// "Group created" before the first message and "Now in the group: Aunt Olga" after the fourth.
nonisolated enum TaoGroupDemo {
    static let groupID = "grp_DemoFamilyGroup0000001"
    static let title = "Family"
    static let olgaName = "Aunt Olga"
    /// The sort sequences of the group's messages start here, past every other seeded chat's.
    static let firstSequence = 20_001
    static let createdAfter = 20_000
    static let olgaAddedAfter = 20_004
    /// `-TaoSDemoComposer typing` in the group: a draft addressed to the bot, which shows the line
    /// "{bot} will read this and the group's conversation" above the field.
    static let typingDraft = "@Assistant and on Sunday?"

    /// Aunt Olga's deterministic keys: the same safety code in every shot.
    static func olga() -> TaoAccount {
        let export = RawKeyExport(
            version: "v1",
            signingPrivateKey: Data((0..<32).map { UInt8(truncatingIfNeeded: 0x41 &+ $0 &* 7) }).base64URLString(),
            encryptionPrivateKey: Data((0..<32).map { UInt8(truncatingIfNeeded: 0x59 &+ $0 &* 13) }).base64URLString()
        )
        return (try? TaoAccount.importRaw(export)) ?? .generate()
    }

    struct Person {
        var accountID: String
        var name: String
        var encryptionPublicKey: String
        var isBot = false
    }

    /// The groups state and the pins the demo starts with: the demo account is the server admin and
    /// the group's, `bot` is the server's group bot (so New Group offers it).
    static func seed(admin: TaoAccount, adminName: String, people: [Person], bot: Person, now: Date)
        -> (state: TaoGroupsState, pins: TaoAccountPinStore) {
        let olga = olga()
        let issued = Int(now.timeIntervalSince1970 * 1000)
        var first = TaoGroupDocument(
            groupID: groupID, revision: 1, previous: "", adminAccountID: admin.accountID, title: title,
            archived: false, members: [admin.accountID] + people.map(\.accountID), botAccountID: bot.accountID,
            issuedAt: issued - 2 * 86_400_000
        )
        first = (try? admin.signGroupDocument(first)) ?? first
        var second = first
        second.revision = 2
        second.previous = TaoGroups.documentHash(first)
        second.members = first.members + [olga.accountID]
        second.issuedAt = issued - 86_400_000
        second = (try? admin.signGroupDocument(second)) ?? second
        var record = TaoGroupRecord(
            groupID: groupID, adminAccountID: admin.accountID,
            revisions: [
                TaoGroupRevisionRecord(document: first, afterSequence: createdAfter),
                TaoGroupRevisionRecord(document: second, afterSequence: olgaAddedAfter),
            ],
            member: true
        )
        func payload(_ accountID: String, _ name: String, kind: String, signing: String, encryption: String) -> TaoGroupAccountPayload {
            TaoGroupAccountPayload(accountID: accountID, displayName: name, kind: kind,
                                   signingPublicKey: signing, encryptionPublicKey: encryption)
        }
        let adminPayload = payload(admin.accountID, adminName, kind: "person",
                                   signing: admin.signingPublicKey, encryption: admin.encryptionPublicKey)
        record.accounts[admin.accountID] = adminPayload
        for person in people {
            record.accounts[person.accountID] = payload(person.accountID, person.name, kind: "person", signing: "",
                                                        encryption: person.encryptionPublicKey)
        }
        record.accounts[bot.accountID] = payload(bot.accountID, bot.name, kind: "bot", signing: "", encryption: bot.encryptionPublicKey)
        record.accounts[olga.accountID] = payload(olga.accountID, olgaName, kind: "person",
                                                  signing: olga.signingPublicKey, encryption: olga.encryptionPublicKey)
        var state = TaoGroupsState()
        state.serverAdminAccountID = admin.accountID
        state.manager = true
        state.admin = adminPayload
        state.groupBot = TaoGroupBotInfo(accountID: bot.accountID, displayName: bot.name)
        state.revision = 2
        state.groups[groupID] = record
        var pins = TaoAccountPinStore()
        _ = pins.offer(accountID: olga.accountID, signingPublicKey: olga.signingPublicKey,
                       encryptionPublicKey: olga.encryptionPublicKey, keyBundle: try? olga.keyBundle(issuedAt: issued), chains: TaoAccountScope(places: .hermetic()).keyChains)
        return (state, pins)
    }

    /// The people of the server for the demo's New Group sheet (`GET /v1/server-admin`): the cast's
    /// people and Aunt Olga, a guest of the outer circle.
    static func candidates(own: String, ownName: String, people: [Person]) -> [TaoServerAdminPeoplePayload.Person] {
        [TaoServerAdminPeoplePayload.Person(accountID: own, displayName: ownName, circle: "member")]
            + people.map { TaoServerAdminPeoplePayload.Person(accountID: $0.accountID, displayName: $0.name, circle: "member") }
            + [TaoServerAdminPeoplePayload.Person(accountID: olga().accountID, displayName: olgaName, circle: "outer")]
    }

    /// One line of the group's chat, in order: who wrote it (nil: the demo account), the text, and
    /// what it carries — the chat's Media / Files / Voice are seeded from these.
    enum Attachment { case photo, voice, file }
    struct Line {
        var author: String?
        var text: String
        var minutesAgo: Double
        var attachment: Attachment? = nil
        var addressedTo: [String] = []
    }

    static func lines(mom: String, dad: String, masha: String, assistant: String) -> [Line] {
        let olgaID = olga().accountID
        return [
            Line(author: mom, text: "Who's coming to the dacha on Saturday? 🌲", minutesAgo: 26 * 60),
            Line(author: dad, text: "Me — I'll bring the grill 🔥", minutesAgo: 25.8 * 60),
            Line(author: masha, text: "Can we swim this time?", minutesAgo: 25.5 * 60, attachment: .photo),
            Line(author: nil, text: "Count me in! The pie is on me 🥧", minutesAgo: 25 * 60),
            Line(author: olgaID, text: "Hello, everyone! What can I bring?", minutesAgo: 90),
            Line(author: mom, text: "", minutesAgo: 80, attachment: .voice),
            Line(author: dad, text: "", minutesAgo: 45, attachment: .file),
            Line(author: nil, text: "@Assistant what's the weather at the dacha on Saturday?", minutesAgo: 12, addressedTo: [assistant]),
            Line(author: assistant, text: "Saturday near the dacha: sunny, 18°C, a light west wind. Good weather for the grill ☀️",
                 minutesAgo: 11),
        ]
    }

    static let voiceTranscript = "The big salad bowl, please"
    static let checklistName = "Dacha checklist.pdf"
    static let photoName = "Lake.jpg"
}
#endif
