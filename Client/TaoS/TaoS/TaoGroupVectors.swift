//
//  TaoGroupVectors.swift
//  TaoS
//
//  docs/group-chats.md §6.1: the shared vectors of the group code (`Bot/tests/group_vectors.json`,
//  also run by the bot library and tao-core) and the one runner both Apple clients use — the Mac's
//  TaoGroupTests and the iOS self-test. The JSON at the end is written by
//  `Bot/tests/make_group_vectors.py`; never edit it by hand.
//

import CryptoKit
import Foundation

#if DEBUG
nonisolated enum TaoGroupVectors {
    /// Every case `TaoGroups`, `TaoChatRoute` or the signing extension gets wrong, as
    /// "section: case"; empty when all pass.
    static func failures() -> [String] {
        let vectors: Vectors
        do {
            vectors = try JSONDecoder().decode(Vectors.self, from: Data(json.utf8))
        } catch {
            return ["the vectors do not decode: \(error)"]
        }
        var failures: [String] = []
        func check(_ passed: Bool, _ what: @autoclosure () -> String) {
            if !passed { failures.append(what()) }
        }

        for item in vectors.canon {
            check(TaoGroups.canonicalDocument(item.document) == item.canonical, "canon: \(item.name)")
            check(TaoGroups.documentHash(item.document) == item.hash, "hash: \(item.name)")
            let roundTrip = (try? JSONEncoder().encode(item.document))
                .flatMap { try? JSONDecoder().decode(TaoGroupDocument.self, from: $0) }
            check(roundTrip == item.document, "JSON round trip: \(item.name)")
        }
        for item in vectors.leaveCanon {
            check(TaoGroups.canonicalLeave(groupID: item.groupID, item.statement) == item.canonical, "leave canon")
        }

        // CryptoKit's Ed25519 signatures are randomized, so the bytes differ from the vectors'; what
        // is signed and that it verifies must not.
        let sign = vectors.sign
        if let account = try? TaoAccount.importRaw(RawKeyExport(
            version: "v1", signingPrivateKey: sign.signingPrivateKey, encryptionPrivateKey: sign.encryptionPrivateKey
        )) {
            if let signed = try? account.signGroupDocument(sign.document) {
                var unsigned = signed, expected = sign.signed
                unsigned.signature = ""
                expected.signature = ""
                check(unsigned == expected, "sign: the signed document is the vectors' one")
                check(TaoGroups.verifyDocument(signed, adminSigningPublicKey: account.signingPublicKey), "sign: verifies")
            } else {
                failures.append("sign: the admin could not sign")
            }
            if let leave = try? account.signGroupLeave(
                groupID: sign.leave.groupID, revision: sign.leave.revision, issuedAt: sign.leave.issuedAt
            ) {
                var unsigned = leave, expected = sign.signedLeave
                unsigned.signature = ""
                expected.signature = ""
                check(unsigned == expected, "sign: the leave is the vectors' one")
                check(TaoGroups.verifyLeave(groupID: sign.leave.groupID, leave, signingPublicKey: account.signingPublicKey),
                      "sign: the leave verifies")
            } else {
                failures.append("sign: the leave could not be signed")
            }
            if let handed = try? account.signGroupHandOver(
                sign.handOver.previous, to: sign.handOver.newAdminAccountID, issuedAt: sign.handOver.issuedAt
            ) {
                var unsigned = handed, expected = sign.signedHandOver
                unsigned.signature = ""
                expected.signature = ""
                check(unsigned == expected, "sign: the hand-over is the vectors' one")
                check(TaoGroups.verifyHandOver(handed, previous: sign.handOver.previous,
                                               previousAdminSigningPublicKey: account.signingPublicKey),
                      "sign: the hand-over verifies")
            } else {
                failures.append("sign: the hand-over could not be signed")
            }
            check((try? TaoAccount.generate().signGroupHandOver(
                sign.handOver.previous, to: sign.handOver.newAdminAccountID, issuedAt: sign.handOver.issuedAt
            )) == nil, "sign: only the previous admin hands over")
            check((try? account.signGroupHandOver(
                sign.handOver.previous, to: sign.handOver.newAdminAccountID, issuedAt: sign.handOver.issuedAt,
                members: ["somebody"]
            )) == nil, "sign: a hand-over moves nobody in")
            var broken = sign.document
            broken.title = ""
            check((try? account.signGroupDocument(broken)) == nil, "sign: a broken document is refused")
            check((try? TaoAccount.generate().signGroupDocument(sign.document)) == nil, "sign: only the admin signs")
        } else {
            failures.append("sign: the admin's keys do not import")
        }

        // A case with a key chain checks the signer by it (docs/protocol.md "Key rotation and device keys").
        for item in vectors.documents {
            check(TaoGroups.verifyDocument(
                item.document, adminSigningPublicKey: item.signingPublicKey, keyChain: item.keyChain ?? []
            ) == item.valid, "documents: \(item.name)")
        }
        for item in vectors.leaves {
            check(TaoGroups.verifyLeave(
                groupID: item.groupID, item.statement, signingPublicKey: item.signingPublicKey, keyChain: item.keyChain ?? []
            ) == item.valid, "leaves: \(item.name)")
            check(TaoGroups.verifyLeave(
                groupID: item.groupID, item.statement, signingPublicKey: item.signingPublicKey, keyChain: item.keyChain ?? [],
                currentOnly: true
            ) == item.current, "leaves, current key only: \(item.name)")
        }
        for item in vectors.decisions {
            let decision = TaoGroups.decision(
                for: item.document, adminSigningPublicKey: item.signingPublicKey, adminKeyChain: item.adminKeyChain ?? [],
                applied: item.applied, serverAdminAccountID: item.serverAdminAccountID,
                previousAdminSigningPublicKey: item.previousAdminSigningPublicKey,
                previousAdminKeyChain: item.previousAdminKeyChain ?? []
            )
            check(decision.rawValue == item.decision, "decisions: \(item.name) (\(decision.rawValue))")
        }
        for item in vectors.handOvers {
            check(TaoGroups.verifyHandOver(
                item.document, previous: item.previous, previousAdminSigningPublicKey: item.signingPublicKey,
                keyChain: item.keyChain ?? []
            ) == item.valid, "hand-overs: \(item.name)")
        }
        for chain in vectors.weMemberAt {
            for item in chain.cases {
                let member = TaoGroups.isWeMember(item.accountID, atServerSequence: item.serverSequence, revisions: chain.revisions)
                check(member == item.member, "We member at: \(chain.name): \(item.name)")
            }
        }
        for item in vectors.effective {
            let membership = TaoGroups.effectiveMembership(item.document, leaves: item.leaves, deleted: item.deleted)
            check(membership == TaoGroupMembership(members: item.members, botAccountID: item.botAccountID),
                  "effective: \(item.name)")
        }
        for item in vectors.routes {
            let route: (String, String?) = switch TaoChatRoute.of(envelopeChatID: item.envelopeChatID, payloadChat: item.payloadChat) {
            case .direct: ("direct", nil)
            case .we: ("we", nil)
            case .group(let id): ("group", id)
            case .drop: ("drop", nil)
            }
            check(route.0 == item.route && route.1 == item.groupID,
                  "routes: \(item.envelopeChatID ?? "nil") / \(item.payloadChat ?? "nil")")
        }
        for chain in vectors.memberAt {
            for item in chain.cases {
                let member = TaoGroups.isMember(
                    item.accountID, atServerSequence: item.serverSequence, revisions: chain.revisions, leaves: chain.leaves
                )
                check(member == item.member, "member at: \(chain.name): \(item.name)")
            }
        }
        check(!vectors.chatRevision.isEmpty, "chat revision: the section is there")
        for chain in vectors.chatRevision {
            for item in chain.cases {
                let verdict = TaoGroups.chatRevisionVerdict(
                    author: item.authorAccountID, named: item.chatRevision, revisions: chain.revisions,
                    leaves: chain.leaves, sentAt: item.sentAt, requiredFrom: item.requiredFrom
                )
                check(verdict.rawValue == item.verdict, "chat revision: \(chain.name): \(item.name)")
            }
        }
        for item in vectors.sealsForBot {
            let seals = TaoGroups.sealsForBot(
                kind: item.kind, addressedTo: item.addressedTo, botAccountID: item.botAccountID, target: item.target
            )
            check(seals == item.seals, "seals for bot: \(item.name)")
        }
        for item in vectors.recipients {
            let recipients = TaoGroups.recipients(item.membership, ownAccountID: item.ownAccountID, sealForBot: item.sealForBot)
            check(recipients == item.recipients, "recipients: \(item.name)")
        }
        for item in vectors.addressedTo {
            let addressed = TaoGroups.addressedTo(
                sender: item.senderAccountID, mentioned: item.mentioned, botAccountID: item.botAccountID,
                threadRoot: item.threadRoot
            )
            check(addressed == item.addressedTo, "addressed to: \(item.name)")
        }
        for item in vectors.botHistory {
            let history = TaoGroups.botHistory(item.timeline, botAccountID: item.botAccountID)
            check(history == item.history, "bot history: \(item.name)")
            let roundTrip = (try? JSONEncoder().encode(history))
                .flatMap { try? JSONDecoder().decode([TaoGroupHistoryEntry].self, from: $0) }
            check(roundTrip == history, "bot history JSON round trip: \(item.name)")
        }
        for title in vectors.titles.valid {
            check(TaoGroups.isValidTitle(title), "titles: \(title.debugDescription) is valid")
        }
        for title in vectors.titles.invalid {
            check(!TaoGroups.isValidTitle(title), "titles: \(title.debugDescription) is invalid")
        }
        for id in vectors.groupIDs.valid {
            check(TaoGroups.isGroupID(id), "group ids: \(id) is valid")
        }
        for id in vectors.groupIDs.invalid {
            check(!TaoGroups.isGroupID(id), "group ids: \(id.debugDescription) is invalid")
        }
        return failures
    }

    private struct Vectors: Decodable {
        struct Canon: Decodable {
            let name: String, document: TaoGroupDocument, canonical: String, hash: String
        }
        struct LeaveCanon: Decodable {
            let groupID: String, statement: TaoGroupLeave, canonical: String
            enum CodingKeys: String, CodingKey { case statement, canonical, groupID = "group_id" }
        }
        struct LeaveInput: Decodable {
            let groupID: String, revision: Int, issuedAt: Int
            enum CodingKeys: String, CodingKey { case revision, groupID = "group_id", issuedAt = "issued_at" }
        }
        struct HandOverInput: Decodable {
            let previous: TaoGroupDocument, newAdminAccountID: String, issuedAt: Int
            enum CodingKeys: String, CodingKey {
                case previous
                case newAdminAccountID = "new_admin_account_id"
                case issuedAt = "issued_at"
            }
        }
        struct Sign: Decodable {
            let signingPrivateKey: String, encryptionPrivateKey: String
            let document: TaoGroupDocument, signed: TaoGroupDocument
            let leave: LeaveInput, signedLeave: TaoGroupLeave
            let handOver: HandOverInput, signedHandOver: TaoGroupDocument
            enum CodingKeys: String, CodingKey {
                case document, signed, leave
                case signingPrivateKey = "signing_private_key"
                case encryptionPrivateKey = "encryption_private_key"
                case signedLeave = "signed_leave"
                case handOver = "hand_over"
                case signedHandOver = "signed_hand_over"
            }
        }
        struct HandOverCase: Decodable {
            let name: String, document: TaoGroupDocument, previous: TaoGroupDocument, signingPublicKey: String, valid: Bool
            let keyChain: [TaoKeyRotationRecord]?
            enum CodingKeys: String, CodingKey {
                case name, document, previous, valid
                case signingPublicKey = "signing_public_key"
                case keyChain = "key_chain"
            }
        }
        struct WeMemberAtChain: Decodable {
            let name: String, revisions: [TaoGroupRevisionRecord], cases: [MemberAtCase]
        }
        struct DocumentCase: Decodable {
            let name: String, document: TaoGroupDocument, signingPublicKey: String, valid: Bool
            let keyChain: [TaoKeyRotationRecord]?
            enum CodingKeys: String, CodingKey {
                case name, document, valid
                case signingPublicKey = "signing_public_key"
                case keyChain = "key_chain"
            }
        }
        struct LeaveCase: Decodable {
            let name: String, groupID: String, statement: TaoGroupLeave, signingPublicKey: String, valid: Bool
            /// docs/protocol.md "Retired keys": what the check of a statement not stored yet says.
            let current: Bool
            let keyChain: [TaoKeyRotationRecord]?
            enum CodingKeys: String, CodingKey {
                case name, statement, valid, current
                case groupID = "group_id"
                case signingPublicKey = "signing_public_key"
                case keyChain = "key_chain"
            }
        }
        struct DecisionCase: Decodable {
            let name: String, document: TaoGroupDocument, signingPublicKey: String
            let applied: TaoGroupDocument?, serverAdminAccountID: String?, decision: String
            let adminKeyChain: [TaoKeyRotationRecord]?
            let previousAdminSigningPublicKey: String?, previousAdminKeyChain: [TaoKeyRotationRecord]?
            enum CodingKeys: String, CodingKey {
                case name, document, applied, decision
                case signingPublicKey = "signing_public_key"
                case serverAdminAccountID = "server_admin_account_id"
                case adminKeyChain = "admin_key_chain"
                case previousAdminSigningPublicKey = "previous_admin_signing_public_key"
                case previousAdminKeyChain = "previous_admin_key_chain"
            }
        }
        struct EffectiveCase: Decodable {
            let name: String, document: TaoGroupDocument, leaves: [TaoGroupLeave], deleted: [String]
            let members: [String], botAccountID: String?
            enum CodingKeys: String, CodingKey {
                case name, document, leaves, deleted, members
                case botAccountID = "bot_account_id"
            }
        }
        struct RouteCase: Decodable {
            let envelopeChatID: String?, payloadChat: String?, route: String, groupID: String?
            enum CodingKeys: String, CodingKey {
                case route
                case envelopeChatID = "envelope_chat_id"
                case payloadChat = "payload_chat"
                case groupID = "group_id"
            }
        }
        struct MemberAtCase: Decodable {
            let name: String, accountID: String, serverSequence: Int, member: Bool
            enum CodingKeys: String, CodingKey {
                case name, member
                case accountID = "account_id"
                case serverSequence = "server_sequence"
            }
        }
        struct MemberAtChain: Decodable {
            let name: String, revisions: [TaoGroupRevisionRecord], leaves: [TaoGroupLeaveRecord], cases: [MemberAtCase]
        }
        struct ChatRevisionCase: Decodable {
            let name: String, authorAccountID: String, chatRevision: TaoChatRevision?, sentAt: Int, requiredFrom: Int
            let verdict: String
            enum CodingKeys: String, CodingKey {
                case name, verdict
                case authorAccountID = "author_account_id"
                case chatRevision = "chat_revision"
                case sentAt = "sent_at"
                case requiredFrom = "required_from"
            }
        }
        struct ChatRevisionChain: Decodable {
            let name: String, revisions: [TaoGroupRevisionRecord], leaves: [TaoGroupLeaveRecord], cases: [ChatRevisionCase]
        }
        struct SealCase: Decodable {
            let name: String, kind: String, addressedTo: [String], botAccountID: String?
            let target: TaoGroupMessageRef?, seals: Bool
            enum CodingKeys: String, CodingKey {
                case name, kind, target, seals
                case addressedTo = "addressed_to"
                case botAccountID = "bot_account_id"
            }
        }
        struct RecipientsCase: Decodable {
            let name: String, membership: TaoGroupMembership, ownAccountID: String, sealForBot: Bool, recipients: [String]
            enum CodingKeys: String, CodingKey {
                case name, membership, recipients
                case ownAccountID = "own_account_id"
                case sealForBot = "seal_for_bot"
            }
        }
        struct AddressedCase: Decodable {
            let name: String, senderAccountID: String, mentioned: [String], botAccountID: String?
            let threadRoot: TaoGroupMessageRef?, addressedTo: [String]
            enum CodingKeys: String, CodingKey {
                case name, mentioned
                case senderAccountID = "sender_account_id"
                case botAccountID = "bot_account_id"
                case threadRoot = "thread_root"
                case addressedTo = "addressed_to"
            }
        }
        struct HistoryCase: Decodable {
            let name: String, botAccountID: String?, timeline: [TaoGroupTimelineItem], history: [TaoGroupHistoryEntry]
            enum CodingKeys: String, CodingKey {
                case name, timeline, history
                case botAccountID = "bot_account_id"
            }
        }
        struct Strings: Decodable {
            let valid: [String], invalid: [String]
        }

        let canon: [Canon]
        let leaveCanon: [LeaveCanon]
        let sign: Sign
        let documents: [DocumentCase]
        let leaves: [LeaveCase]
        let decisions: [DecisionCase]
        let handOvers: [HandOverCase]
        let weMemberAt: [WeMemberAtChain]
        let effective: [EffectiveCase]
        let routes: [RouteCase]
        let memberAt: [MemberAtChain]
        let chatRevision: [ChatRevisionChain]
        let sealsForBot: [SealCase]
        let recipients: [RecipientsCase]
        let addressedTo: [AddressedCase]
        let botHistory: [HistoryCase]
        let titles: Strings
        let groupIDs: Strings

        enum CodingKeys: String, CodingKey {
            case canon, sign, documents, leaves, decisions, effective, routes, recipients, titles
            case leaveCanon = "leave_canon"
            case memberAt = "member_at"
            case chatRevision = "chat_revision"
            case handOvers = "hand_overs"
            case weMemberAt = "we_member_at"
            case sealsForBot = "seals_for_bot"
            case addressedTo = "addressed_to"
            case botHistory = "bot_history"
            case groupIDs = "group_ids"
        }
    }

    /// `Bot/tests/group_vectors.json` without its last newline.
    static let json = #"""
{
  "about": "docs/group-chats.md \u00a76.1: the shared vectors of the group code, run by the bot library (Bot/tests/test_groups.py), tao-core (cargo test) and the Apple clients (TaoGroupTests, the iOS self-test). Written by Bot/tests/make_group_vectors.py; expectations by hand.",
  "accounts": {
    "admin": {
      "account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "encryption_public_key": "MiJwUEx6It-Sm_qhshlXmsB-_eTaWrI-ITDJtBPCeA4",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    "anna": {
      "account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
      "encryption_public_key": "eWIAeY2CVyngZOSvj1d7iEYGz0sS9iKVV1H16OAIoHA",
      "signing_public_key": "GI3PtY76-HbLnGdNokkiCWw10OtB-AJ7vT3FsQbn4kc"
    },
    "boris": {
      "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
      "encryption_public_key": "u3kCPPWAYlJ31pGI5AN-7ObTWBrqYgm1_sgOtRWLeAo",
      "signing_public_key": "ID3H22QKDgSb6yG2_NwpQNFM0knG-kFQZIGpESJpih8"
    },
    "other_admin": {
      "account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
      "encryption_public_key": "NcdFnYIrvl7230U0vTCuuY5k4hrjM8V_F_bLR4x02VU",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    "vera": {
      "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
      "encryption_public_key": "8tITdaL2B7zloY0mjC2X15bXPEfMqr88Xdh6F0JiPyg",
      "signing_public_key": "__auP0iUe-w0AygNqgCIutelUzst3PlVDNBHO_XG6Cw"
    },
    "wika": {
      "account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "encryption_public_key": "SzbkO38Xuwmjqg-UnPDndUU4QEgEXlPI-heELnSP4SU",
      "signing_public_key": "ug756F-ZPDfGW3yULFXFo8fPCvSo7DQpQrwXt-MHVro"
    }
  },
  "addressed_to": [
    {
      "addressed_to": [
        "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      ],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "mentioned": [
        "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      ],
      "name": "@ the bot",
      "sender_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
      "thread_root": null
    },
    {
      "addressed_to": [
        "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      ],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "mentioned": [],
      "name": "a reply in the bot's thread",
      "sender_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
      "thread_root": {
        "addressed_to": [],
        "author_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      }
    },
    {
      "addressed_to": [
        "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      ],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "mentioned": [],
      "name": "a reply in a thread whose root was addressed to the bot",
      "sender_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
      "thread_root": {
        "addressed_to": [
          "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
        ],
        "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      }
    },
    {
      "addressed_to": [
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "mentioned": [
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "name": "a reply in a person's thread",
      "sender_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
      "thread_root": {
        "addressed_to": [],
        "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      }
    },
    {
      "addressed_to": [
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "mentioned": [
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "name": "two people, sorted by id, once each",
      "sender_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
      "thread_root": null
    },
    {
      "addressed_to": [
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "mentioned": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "name": "never the sender",
      "sender_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
      "thread_root": null
    },
    {
      "addressed_to": [],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "mentioned": [],
      "name": "the bot answering in its own thread",
      "sender_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "thread_root": {
        "addressed_to": [],
        "author_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      }
    },
    {
      "addressed_to": [],
      "bot_account_id": null,
      "mentioned": [],
      "name": "no bot in the group",
      "sender_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
      "thread_root": {
        "addressed_to": [],
        "author_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      }
    }
  ],
  "bot_history": [
    {
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "history": [
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "client_message_id": "m1",
          "sent_at": 1794000001000,
          "text": "Hi all"
        },
        {
          "attachments": [
            {
              "blob": {
                "file_id": "f_beach",
                "key_b64": "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "size_bytes": 482133
              },
              "file_name": "beach.jpg",
              "mime_type": "image/jpeg",
              "type": "image"
            }
          ],
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "client_message_id": "m3",
          "sent_at": 1794000003000,
          "text": ""
        },
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "client_message_id": "m4",
          "sent_at": 1794000004000,
          "text": "Who is coming on Sunday?",
          "thread_root_id": "m1"
        }
      ],
      "name": "the first time anyone addresses the bot: everything, deleted ones left out",
      "timeline": [
        {
          "addressed_to": [],
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "client_message_id": "m1",
          "deleted": false,
          "sent_at": 1794000001000,
          "text": "Hi all"
        },
        {
          "addressed_to": [],
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "client_message_id": "m2",
          "deleted": true,
          "sent_at": 1794000002000,
          "text": "typo"
        },
        {
          "addressed_to": [],
          "attachments": [
            {
              "blob": {
                "file_id": "f_beach",
                "key_b64": "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "size_bytes": 482133
              },
              "file_name": "beach.jpg",
              "mime_type": "image/jpeg",
              "type": "image"
            }
          ],
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "client_message_id": "m3",
          "deleted": false,
          "sent_at": 1794000003000,
          "text": ""
        },
        {
          "addressed_to": [],
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "client_message_id": "m4",
          "deleted": false,
          "sent_at": 1794000004000,
          "text": "Who is coming on Sunday?",
          "thread_root_id": "m1"
        }
      ]
    },
    {
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "history": [
        {
          "author_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "client_message_id": "m3",
          "sent_at": 1794000003000,
          "text": "Sunny, 24 \u00b0C.",
          "thread_root_id": "m2"
        },
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "client_message_id": "m4",
          "sent_at": 1794000004000,
          "text": "Thanks! (edited)"
        },
        {
          "attachments": [
            {
              "blob": {
                "file_id": "f_beach",
                "key_b64": "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "size_bytes": 482133
              },
              "file_name": "beach.jpg",
              "mime_type": "image/jpeg",
              "type": "image"
            }
          ],
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "client_message_id": "m6",
          "sent_at": 1794000006000,
          "text": "Then the beach.",
          "thread_root_id": "m2"
        }
      ],
      "name": "after an earlier question: what came since, the bot's own answer included",
      "timeline": [
        {
          "addressed_to": [],
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "client_message_id": "m1",
          "deleted": false,
          "sent_at": 1794000001000,
          "text": "Hi"
        },
        {
          "addressed_to": [
            "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
          ],
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "client_message_id": "m2",
          "deleted": false,
          "sent_at": 1794000002000,
          "text": "@Wika what is the weather on Sunday?"
        },
        {
          "addressed_to": [],
          "author_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "client_message_id": "m3",
          "deleted": false,
          "sent_at": 1794000003000,
          "text": "Sunny, 24 \u00b0C.",
          "thread_root_id": "m2"
        },
        {
          "addressed_to": [],
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "client_message_id": "m4",
          "deleted": false,
          "sent_at": 1794000004000,
          "text": "Thanks! (edited)"
        },
        {
          "addressed_to": [],
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "client_message_id": "m5",
          "deleted": true,
          "sent_at": 1794000005000,
          "text": "gone"
        },
        {
          "addressed_to": [],
          "attachments": [
            {
              "blob": {
                "file_id": "f_beach",
                "key_b64": "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "size_bytes": 482133
              },
              "file_name": "beach.jpg",
              "mime_type": "image/jpeg",
              "type": "image"
            }
          ],
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "client_message_id": "m6",
          "deleted": false,
          "sent_at": 1794000006000,
          "text": "Then the beach.",
          "thread_root_id": "m2"
        }
      ]
    },
    {
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "history": [
        {
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "client_message_id": "m3",
          "sent_at": 1794000003000,
          "text": "Hello"
        }
      ],
      "name": "a deleted question is still where the bot last read",
      "timeline": [
        {
          "addressed_to": [],
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "client_message_id": "m1",
          "deleted": false,
          "sent_at": 1794000001000,
          "text": "Hi"
        },
        {
          "addressed_to": [
            "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
          ],
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "client_message_id": "m2",
          "deleted": true,
          "sent_at": 1794000002000,
          "text": "@Wika hello"
        },
        {
          "addressed_to": [],
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "client_message_id": "m3",
          "deleted": false,
          "sent_at": 1794000003000,
          "text": "Hello"
        }
      ]
    },
    {
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "history": [
        {
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "client_message_id": "m2",
          "sent_at": 1794000002000,
          "text": "Meanwhile"
        },
        {
          "author_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "client_message_id": "m3",
          "sent_at": 1794000003000,
          "text": "Hello!"
        },
        {
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "client_message_id": "m4",
          "sent_at": 1794000004000,
          "text": "Nice"
        }
      ],
      "name": "the bot addressing itself is no boundary",
      "timeline": [
        {
          "addressed_to": [
            "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
          ],
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "client_message_id": "m1",
          "deleted": false,
          "sent_at": 1794000001000,
          "text": "@Wika hi"
        },
        {
          "addressed_to": [],
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "client_message_id": "m2",
          "deleted": false,
          "sent_at": 1794000002000,
          "text": "Meanwhile"
        },
        {
          "addressed_to": [
            "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
          ],
          "author_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "client_message_id": "m3",
          "deleted": false,
          "sent_at": 1794000003000,
          "text": "Hello!"
        },
        {
          "addressed_to": [],
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "client_message_id": "m4",
          "deleted": false,
          "sent_at": 1794000004000,
          "text": "Nice"
        }
      ]
    },
    {
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "history": [
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "client_message_id": "m1",
          "sent_at": 1794000001000,
          "text": "@Boris hi"
        },
        {
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "client_message_id": "m2",
          "sent_at": 1794000002000,
          "text": "Hi Anna"
        }
      ],
      "name": "a message to a person is no boundary",
      "timeline": [
        {
          "addressed_to": [
            "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
          ],
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "client_message_id": "m1",
          "deleted": false,
          "sent_at": 1794000001000,
          "text": "@Boris hi"
        },
        {
          "addressed_to": [],
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "client_message_id": "m2",
          "deleted": false,
          "sent_at": 1794000002000,
          "text": "Hi Anna"
        }
      ]
    },
    {
      "bot_account_id": null,
      "history": [],
      "name": "a group without a bot",
      "timeline": [
        {
          "addressed_to": [],
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "client_message_id": "m1",
          "deleted": false,
          "sent_at": 1794000001000,
          "text": "Hi"
        },
        {
          "addressed_to": [
            "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
          ],
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "client_message_id": "m2",
          "deleted": false,
          "sent_at": 1794000002000,
          "text": "@Wika what is the weather on Sunday?"
        },
        {
          "addressed_to": [],
          "author_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "client_message_id": "m3",
          "deleted": false,
          "sent_at": 1794000003000,
          "text": "Sunny, 24 \u00b0C.",
          "thread_root_id": "m2"
        },
        {
          "addressed_to": [],
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "client_message_id": "m4",
          "deleted": false,
          "sent_at": 1794000004000,
          "text": "Thanks! (edited)"
        },
        {
          "addressed_to": [],
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "client_message_id": "m5",
          "deleted": true,
          "sent_at": 1794000005000,
          "text": "gone"
        },
        {
          "addressed_to": [],
          "attachments": [
            {
              "blob": {
                "file_id": "f_beach",
                "key_b64": "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "size_bytes": 482133
              },
              "file_name": "beach.jpg",
              "mime_type": "image/jpeg",
              "type": "image"
            }
          ],
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "client_message_id": "m6",
          "deleted": false,
          "sent_at": 1794000006000,
          "text": "Then the beach.",
          "thread_root_id": "m2"
        }
      ]
    },
    {
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "history": [],
      "name": "nothing yet",
      "timeline": []
    }
  ],
  "canon": [
    {
      "canonical": "tao-silence:group:v1\ngroup-id:grp_wLDoO06R0EAgYgg9S449cR\nrevision:1\nprevious:\nadmin-account-id:eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV\ntitle:Family\narchived:false\nmembers:I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ,eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV,uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx\nbot-account-id:S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg\nissued-at:1794000000000",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
        "title": "Family"
      },
      "hash": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
      "name": "revision 1"
    },
    {
      "canonical": "tao-silence:group:v1\ngroup-id:grp_wLDoO06R0EAgYgg9S449cR\nrevision:2\nprevious:e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff\nadmin-account-id:eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV\ntitle:\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1\narchived:false\nmembers:I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ,ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1,eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV,uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx\nbot-account-id:S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg\nissued-at:1794000060000",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "hash": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
      "name": "revision 2"
    },
    {
      "canonical": "tao-silence:group:v1\ngroup-id:grp_wLDoO06R0EAgYgg9S449cR\nrevision:4\nprevious:fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7\nadmin-account-id:eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV\ntitle:\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1\narchived:true\nmembers:\nbot-account-id:\nissued-at:1794000180000",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": true,
        "bot_account_id": null,
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000180000,
        "members": [],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "Dz05E9bdSCg5DxliBw1_8Sao9Qhg1Ri8_aJukHoasLIbcL0mJAxikDk4vcpjN2gY4-bUXGJ0_H81yYt7vytDCg",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "hash": "2cbb07b07c25ec4efcfe7f74690ca4f1953f9bdc468d39458f0c8a398e90046f",
      "name": "revision 4, archived"
    }
  ],
  "chat_revision": [
    {
      "cases": [
        {
          "author_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "chat_revision": {
            "hash": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
            "revision": 3
          },
          "name": "the admin naming the applied revision",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "accept"
        },
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "chat_revision": {
            "hash": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
            "revision": 3
          },
          "name": "anna naming the applied revision",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "accept"
        },
        {
          "author_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "chat_revision": {
            "hash": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
            "revision": 3
          },
          "name": "the bot naming the applied revision",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "accept"
        },
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "chat_revision": {
            "hash": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
            "revision": 2
          },
          "name": "anna naming revision 2, still in the applied one",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "accept"
        },
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "chat_revision": {
            "hash": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
            "revision": 1
          },
          "name": "anna naming revision 1, which she left",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "removed"
        },
        {
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "chat_revision": {
            "hash": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
            "revision": 2
          },
          "name": "boris naming revision 2, removed by revision 3",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "removed"
        },
        {
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "chat_revision": {
            "hash": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
            "revision": 1
          },
          "name": "boris naming revision 1, removed since",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "removed"
        },
        {
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "chat_revision": {
            "hash": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
            "revision": 3
          },
          "name": "boris naming revision 3, which does not list him",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "not_member"
        },
        {
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "chat_revision": {
            "hash": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
            "revision": 3
          },
          "name": "vera naming revision 3, which she left",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "removed"
        },
        {
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "chat_revision": {
            "hash": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
            "revision": 2
          },
          "name": "vera naming revision 2, gone since",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "removed"
        },
        {
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "chat_revision": {
            "hash": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
            "revision": 1
          },
          "name": "vera naming revision 1, which did not list her",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "not_member"
        },
        {
          "author_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
          "chat_revision": {
            "hash": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
            "revision": 3
          },
          "name": "somebody never in the group",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "not_member"
        },
        {
          "author_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "chat_revision": {
            "hash": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
            "revision": 3
          },
          "name": "revision 3 with revision 2's hash",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "mismatch"
        },
        {
          "author_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "chat_revision": {
            "hash": "68d28601f14873f962deb216088454b6279e3a589f38c69e1ec79ac96c22dce3",
            "revision": 2
          },
          "name": "revision 2 with another revision 2's hash",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "mismatch"
        },
        {
          "author_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "chat_revision": {
            "hash": "FA23E06B945129E6FB3DF3D3F492BB29E566877552266C7B5B48EFB4F390AAA7",
            "revision": 3
          },
          "name": "a hash in capitals",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "mismatch"
        },
        {
          "author_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "chat_revision": {
            "hash": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
            "revision": 0
          },
          "name": "revision 0",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "mismatch"
        },
        {
          "author_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "chat_revision": {
            "hash": "47cc9c4e267fffbf9e59c4e1de6f4eb9e50f77157a1a1da1d8757452f3f3d353",
            "revision": 4
          },
          "name": "a revision above the applied one",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "hold"
        },
        {
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "chat_revision": {
            "hash": "47cc9c4e267fffbf9e59c4e1de6f4eb9e50f77157a1a1da1d8757452f3f3d353",
            "revision": 5
          },
          "name": "a removed member naming a revision above the applied one",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "hold"
        },
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "chat_revision": null,
          "name": "no chat_revision, signed before the date",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "legacy"
        },
        {
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "chat_revision": null,
          "name": "no chat_revision from a removed member, signed before the date",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "legacy"
        },
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "chat_revision": null,
          "name": "no chat_revision, signed at the date",
          "required_from": 1794001000000,
          "sent_at": 1794001000000,
          "verdict": "outdated"
        },
        {
          "author_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "chat_revision": null,
          "name": "no chat_revision, signed after the date",
          "required_from": 1794001000000,
          "sent_at": 1794001000001,
          "verdict": "outdated"
        }
      ],
      "leaves": [
        {
          "account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "after_sequence": 150,
          "issued_at": 1794000020000,
          "revision": 1,
          "signature": "YsnodTJCNMjjCmcME6XfEXhZY7li_AV3kzHt70DvGiW7egXMdH9CF5kF2n0V-usXhmZQ3GumKYbJpyDTxsGwBA"
        },
        {
          "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "after_sequence": 350,
          "issued_at": 1794000150000,
          "revision": 3,
          "signature": "wvCO9Tv3AqGlw9Lk9zqgYbrmLI9PhtMARskHhzY0gXfO_1L5x5_0xGURIAHUSs1WWYS4-8Gks-zgotCP9RfuCw"
        }
      ],
      "name": "the whole chain, anna left against revision 1, vera against revision 3",
      "revisions": [
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 100,
          "archived": false,
          "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
          "issued_at": 1794000000000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
            "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
          ],
          "previous": "",
          "revision": 1,
          "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
          "title": "Family"
        },
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 200,
          "archived": false,
          "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
          "issued_at": 1794000060000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
            "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
          ],
          "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
          "revision": 2,
          "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
          "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
        },
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 300,
          "archived": false,
          "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
          "issued_at": 1794000120000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
          ],
          "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
          "revision": 3,
          "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
          "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
        }
      ]
    },
    {
      "cases": [
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "chat_revision": {
            "hash": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
            "revision": 1
          },
          "name": "anna naming revision 1, older than the chain, in the applied one",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "accept"
        },
        {
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "chat_revision": {
            "hash": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
            "revision": 1
          },
          "name": "boris naming revision 1, older than the chain, not in the applied one",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "removed"
        },
        {
          "author_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "chat_revision": {
            "hash": "47cc9c4e267fffbf9e59c4e1de6f4eb9e50f77157a1a1da1d8757452f3f3d353",
            "revision": 9
          },
          "name": "a revision far above the applied one",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "hold"
        }
      ],
      "leaves": [],
      "name": "a chain known from revision 2 on",
      "revisions": [
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 200,
          "archived": false,
          "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
          "issued_at": 1794000060000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
            "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
          ],
          "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
          "revision": 2,
          "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
          "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
        },
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 300,
          "archived": false,
          "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
          "issued_at": 1794000120000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
          ],
          "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
          "revision": 3,
          "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
          "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
        }
      ]
    },
    {
      "cases": [
        {
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "chat_revision": {
            "hash": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
            "revision": 2
          },
          "name": "vera naming the missing revision 2, in the applied one",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "accept"
        },
        {
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "chat_revision": {
            "hash": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
            "revision": 2
          },
          "name": "boris naming the missing revision 2, not in the applied one",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "removed"
        }
      ],
      "leaves": [],
      "name": "a chain with a gap at revision 2",
      "revisions": [
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 100,
          "archived": false,
          "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
          "issued_at": 1794000000000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
            "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
          ],
          "previous": "",
          "revision": 1,
          "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
          "title": "Family"
        },
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 300,
          "archived": false,
          "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
          "issued_at": 1794000120000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
          ],
          "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
          "revision": 3,
          "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
          "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
        }
      ]
    },
    {
      "cases": [
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "chat_revision": {
            "hash": "f7d19049fcb9176e402b335097d8d43065936a3650f4820131f5ebba4be54e2d",
            "revision": 3
          },
          "name": "anna naming the empty revision",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "not_member"
        },
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "chat_revision": {
            "hash": "68951bc5969967f87024d765ab6b19ac2519589a13ae062a80305310900a4c24",
            "revision": 2
          },
          "name": "anna naming revision 2, taken off since",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "removed"
        }
      ],
      "leaves": [],
      "name": "We's lists up to the empty revision 3",
      "revisions": [
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 100,
          "archived": false,
          "bot_account_id": null,
          "group_id": "we",
          "issued_at": 1794000005000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
            "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
          ],
          "previous": "",
          "revision": 1,
          "signature": "hopyJ-5mmL-Fj75zeHKEyeBL4PljLkJBGKAzKGfdeTbP5HTRcXNXuNGJzNJnNvyXnlTia5Rlu1O02PokjkR-AA",
          "title": "We"
        },
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 200,
          "archived": false,
          "bot_account_id": null,
          "group_id": "we",
          "issued_at": 1794000065000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
          ],
          "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
          "revision": 2,
          "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
          "title": "We"
        },
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 300,
          "archived": false,
          "bot_account_id": null,
          "group_id": "we",
          "issued_at": 1794000125000,
          "members": [],
          "previous": "68951bc5969967f87024d765ab6b19ac2519589a13ae062a80305310900a4c24",
          "revision": 3,
          "signature": "fNbqL0g2bI3_qjWaM7FXXlwisqmWbhIJbUSH-fcLHLD0YG1sjh7JyaF8gnfnWqeG2GLTuYyKxvGrbJn3qLMxBQ",
          "title": "We"
        }
      ]
    },
    {
      "cases": [
        {
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "chat_revision": {
            "hash": "68951bc5969967f87024d765ab6b19ac2519589a13ae062a80305310900a4c24",
            "revision": 2
          },
          "name": "vera naming the applied list",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "accept"
        },
        {
          "author_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "chat_revision": {
            "hash": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
            "revision": 1
          },
          "name": "boris naming revision 1, taken off by revision 2",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "removed"
        },
        {
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "chat_revision": {
            "hash": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
            "revision": 1
          },
          "name": "vera naming revision 1, which did not list her",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "not_member"
        },
        {
          "author_account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "chat_revision": {
            "hash": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
            "revision": 2
          },
          "name": "a group's revision under We's number",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "mismatch"
        }
      ],
      "leaves": [],
      "name": "We's lists up to revision 2",
      "revisions": [
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 100,
          "archived": false,
          "bot_account_id": null,
          "group_id": "we",
          "issued_at": 1794000005000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
            "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
          ],
          "previous": "",
          "revision": 1,
          "signature": "hopyJ-5mmL-Fj75zeHKEyeBL4PljLkJBGKAzKGfdeTbP5HTRcXNXuNGJzNJnNvyXnlTia5Rlu1O02PokjkR-AA",
          "title": "We"
        },
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 200,
          "archived": false,
          "bot_account_id": null,
          "group_id": "we",
          "issued_at": 1794000065000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
          ],
          "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
          "revision": 2,
          "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
          "title": "We"
        }
      ]
    },
    {
      "cases": [
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "chat_revision": null,
          "name": "no chat_revision, even after the date: the broker's word",
          "required_from": 1794001000000,
          "sent_at": 1794001000001,
          "verdict": "legacy"
        },
        {
          "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "chat_revision": {
            "hash": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
            "revision": 1
          },
          "name": "a list this device has not seen",
          "required_from": 1794001000000,
          "sent_at": 1794000500000,
          "verdict": "hold"
        }
      ],
      "leaves": [],
      "name": "no list held (We before its first signed list)",
      "revisions": []
    }
  ],
  "decisions": [
    {
      "applied": null,
      "decision": "apply",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
        "title": "Family"
      },
      "name": "a first group on a server with no pin yet",
      "server_admin_account_id": null,
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": null,
      "decision": "apply",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
        "title": "Family"
      },
      "name": "a new group from the pinned server admin",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": null,
      "decision": "foreign_admin",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_ZhQvfmbVVTYJ7IlWTfUxWk",
        "issued_at": 1794000030000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo"
        ],
        "previous": "",
        "revision": 1,
        "signature": "EvwX3aWzG66ugH-axyYHj6B_0QZ_l_vQuwMRAnC9nrVx35kaH_kgRK-dIqW4z2djLVskhjXcc1l9DBGryISqBg",
        "title": "Not the admin's"
      },
      "name": "a new group from another admin",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": null,
      "decision": "apply",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_ZhQvfmbVVTYJ7IlWTfUxWk",
        "issued_at": 1794000030000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo"
        ],
        "previous": "",
        "revision": 1,
        "signature": "EvwX3aWzG66ugH-axyYHj6B_0QZ_l_vQuwMRAnC9nrVx35kaH_kgRK-dIqW4z2djLVskhjXcc1l9DBGryISqBg",
        "title": "Not the admin's"
      },
      "name": "another admin's group with no pin yet",
      "server_admin_account_id": null,
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
        "title": "Family"
      },
      "decision": "apply",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "the next revision",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
        "title": "Family"
      },
      "decision": "apply",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a revision skipped: no chain asked",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "same",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "the applied revision again",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "rollback",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
        "title": "Family"
      },
      "name": "an older revision",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "rollback",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "5D5E3SJKMHVvVe5AGQ7lKnpX2gJUDSaEooiEoYzrlPs8dPCx3tWJ1GYYLTSEr7hdWP0LPKTP-Mm7WdKoURJdAw",
        "title": "Family 2"
      },
      "name": "the applied revision number, other content",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
        "title": "Family"
      },
      "decision": "previous_mismatch",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "2795506b33daee2a732e4402686a6cf556fd92887e923f6794dad953d5450513",
        "revision": 2,
        "signature": "qbrv2dn40_1luNZNy3okxyh1LEmLuK6Enx9loelX-rg2LBIY4tQrrBOTYrvzpmDF0rK2criJE8F6-mHr4yCMDw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "the next revision on another previous",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": null,
      "decision": "apply",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "2795506b33daee2a732e4402686a6cf556fd92887e923f6794dad953d5450513",
        "revision": 2,
        "signature": "qbrv2dn40_1luNZNy3okxyh1LEmLuK6Enx9loelX-rg2LBIY4tQrrBOTYrvzpmDF0rK2criJE8F6-mHr4yCMDw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a broken previous with nothing applied",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "other_group_admin",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000200000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "x7orIINKJzJRWDmwnMrUadTj4V5fxdvslku_lihBQQX53jvtvOtL6T4UGrPdjgrvARCAxweNnYTMk5dJLdJQCg",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "the group signed over by another admin",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
        "title": "Family"
      },
      "decision": "invalid",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "Family (changed after signing)"
      },
      "name": "a forged title",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
        "title": "Family"
      },
      "decision": "invalid",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "-updLI5GQq7f2gggy-nEz6qE-WCtSU7-8H7AWe9XBUZKYH8Qs_6Ao2oSJP0l4q4iNHhDu_ip9yO9nl2SXCz9Cw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "an impostor's signature",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "apply",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": true,
        "bot_account_id": null,
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000180000,
        "members": [],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "Dz05E9bdSCg5DxliBw1_8Sao9Qhg1Ri8_aJukHoasLIbcL0mJAxikDk4vcpjN2gY4-bUXGJ0_H81yYt7vytDCg",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "archived by its admin",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": null,
      "decision": "apply",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000005000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "hopyJ-5mmL-Fj75zeHKEyeBL4PljLkJBGKAzKGfdeTbP5HTRcXNXuNGJzNJnNvyXnlTia5Rlu1O02PokjkR-AA",
        "title": "We"
      },
      "name": "We's first list on a server with no pin yet",
      "server_admin_account_id": null,
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": null,
      "decision": "apply",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000005000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "hopyJ-5mmL-Fj75zeHKEyeBL4PljLkJBGKAzKGfdeTbP5HTRcXNXuNGJzNJnNvyXnlTia5Rlu1O02PokjkR-AA",
        "title": "We"
      },
      "name": "We's first list from the pinned server admin",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": null,
      "decision": "foreign_admin",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000005000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo"
        ],
        "previous": "",
        "revision": 1,
        "signature": "08hT45GuEk5EBN6y9EyGCXzACncRQ4K158MacoZxsKefebQBUcGPIwj78JnuDAAL-cq1yCn5cPLVfsh_lLZZAg",
        "title": "We"
      },
      "name": "We's first list from another admin",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000005000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "hopyJ-5mmL-Fj75zeHKEyeBL4PljLkJBGKAzKGfdeTbP5HTRcXNXuNGJzNJnNvyXnlTia5Rlu1O02PokjkR-AA",
        "title": "We"
      },
      "decision": "apply",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
        "title": "We"
      },
      "name": "We's next list",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
        "title": "We"
      },
      "decision": "same",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
        "title": "We"
      },
      "name": "We's list again",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
        "title": "We"
      },
      "decision": "rollback",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000005000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "hopyJ-5mmL-Fj75zeHKEyeBL4PljLkJBGKAzKGfdeTbP5HTRcXNXuNGJzNJnNvyXnlTia5Rlu1O02PokjkR-AA",
        "title": "We"
      },
      "name": "We's older list",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000005000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "hopyJ-5mmL-Fj75zeHKEyeBL4PljLkJBGKAzKGfdeTbP5HTRcXNXuNGJzNJnNvyXnlTia5Rlu1O02PokjkR-AA",
        "title": "We"
      },
      "decision": "other_group_admin",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "Br1OXPShLZJ078PicSioD8XMRdcNWuONmpcrAsi5_lWHLZUUcnS0IGX7eC4KlWqFB4yWPwi51K92jB747W6sDg",
        "title": "We"
      },
      "name": "We's list signed over by another admin",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
        "title": "Family"
      },
      "decision": "invalid",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
        "title": "We"
      },
      "name": "We's list against a group's revision",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000005000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "hopyJ-5mmL-Fj75zeHKEyeBL4PljLkJBGKAzKGfdeTbP5HTRcXNXuNGJzNJnNvyXnlTia5Rlu1O02PokjkR-AA",
        "title": "We"
      },
      "decision": "invalid",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a group's revision against We's list",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "admin_key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "applied": null,
      "decision": "apply",
      "document": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000501000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "CG2oywOQJa3bXzrkZhORFMapSwQSPYQLoEzSg1ViVkS6RCBuHrxpAEWKjYjUU9D58BBzH6f8WWrZYSx8LY9zBQ",
        "title": "Rotated"
      },
      "name": "a rotated admin's new group, checked with its chain",
      "server_admin_account_id": null,
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
    },
    {
      "admin_key_chain": [],
      "applied": null,
      "decision": "invalid",
      "document": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000501000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "CG2oywOQJa3bXzrkZhORFMapSwQSPYQLoEzSg1ViVkS6RCBuHrxpAEWKjYjUU9D58BBzH6f8WWrZYSx8LY9zBQ",
        "title": "Rotated"
      },
      "name": "a rotated admin's new group without its chain",
      "server_admin_account_id": null,
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "hand_over",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a hand-over from the group's admin",
      "previous_admin_signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "hand_over",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a hand-over from the group's admin, the server pinned to the new one",
      "previous_admin_signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "server_admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "other_group_admin",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a hand-over without the previous admin's key",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "other_group_admin",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a hand-over checked with the new admin's key as the previous one's",
      "previous_admin_signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "other_group_admin",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "do1ST0UPdNKjl8q4KCKc73oB7eZPxm3sE2bIi_g1MWNdVtr7kK_a0MP0LxN-VhOqkO0LsdgEk62DDoxQaIOICA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a hand-over signed by the new admin",
      "previous_admin_signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "other_group_admin",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "qgaPZqiQ5c0vEn_I_X0uCUNFYUUZwB-QoL_4Agq5EVq8pzog8LLjdMQqKsof2y0_f-aywpM1VQlc1ScOJwUrAA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a hand-over that adds a member",
      "previous_admin_signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "other_group_admin",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "tc0RgulvIJ_yjdrtOqoHUaDgGPrvv4tiI6m17FQLqAET-kiqU4aIMWG-M4OG6PRuB4cFpARjW7K6hPyg77OQDQ",
        "title": "Family, new admin"
      },
      "name": "a hand-over that renames",
      "previous_admin_signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "other_group_admin",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a hand-over over a skipped revision",
      "previous_admin_signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": null,
      "decision": "invalid",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a hand-over with nothing applied",
      "previous_admin_signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "same",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "the hand-over again once applied",
      "previous_admin_signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "server_admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "apply",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000210000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "70a9eea2c0057c8e691105a6a40cbc6a01e30e75e423eca9a25aa06ab532efd2",
        "revision": 5,
        "signature": "I-ypF4WjtAVaTpzQ54SPrUogW9jco32wJ4oSwau3MEEX7w7bNv6z_R6te0NlC0Sj90uzKQ89QlEA4F3Dzdj5Dw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "the new admin's next revision",
      "server_admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "other_group_admin",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000210000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "70a9eea2c0057c8e691105a6a40cbc6a01e30e75e423eca9a25aa06ab532efd2",
        "revision": 5,
        "signature": "E5O0UI_ayGtxdc9nY6uHNDTCSGQolO9STjE1POHC4PWq00uV4k7u_gBi_9RDLL3Le3NMFBTgGRYZZigXVX-kDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "the previous admin's revision after the hand-over",
      "previous_admin_signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "decision": "other_group_admin",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "an older revision after the hand-over",
      "previous_admin_signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk",
      "server_admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
        "title": "We"
      },
      "decision": "hand_over",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000095000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "68951bc5969967f87024d765ab6b19ac2519589a13ae062a80305310900a4c24",
        "revision": 3,
        "signature": "F0WbTF2YM_nxUR7nARSnAJA0uSxeKPq7x8kvSGQelneHc7uUKthuzHiADg-zfwtEy2CgjUleDyDfBxE8QDptCQ",
        "title": "We"
      },
      "name": "We handed over",
      "previous_admin_signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
        "title": "We"
      },
      "decision": "other_group_admin",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000095000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "68951bc5969967f87024d765ab6b19ac2519589a13ae062a80305310900a4c24",
        "revision": 3,
        "signature": "1V3K_noe3RElh902wp4sm93xkU6I8P4joJVGvIkYyzvRZfD1LOuj0VQdRE-jj7-1rTw0k6SQ3z4VmI-IwvOxCQ",
        "title": "We"
      },
      "name": "We handed over with a member added",
      "previous_admin_signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "server_admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000095000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "68951bc5969967f87024d765ab6b19ac2519589a13ae062a80305310900a4c24",
        "revision": 3,
        "signature": "F0WbTF2YM_nxUR7nARSnAJA0uSxeKPq7x8kvSGQelneHc7uUKthuzHiADg-zfwtEy2CgjUleDyDfBxE8QDptCQ",
        "title": "We"
      },
      "decision": "apply",
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000095001,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "5c200688d13df1359b2a64ddc367074f541bf153649f028695b567afb3eff938",
        "revision": 4,
        "signature": "WQiVtnxhY2UP0EnRQYoNYYf4nGnAN6vQ1zePvG0n8WIg2_OsmOzYQPe0-xkkHwZg_i0Ts-aL72CGv94dDfgeCQ",
        "title": "We"
      },
      "name": "We's next list from the new admin",
      "server_admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk"
    },
    {
      "applied": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000501000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "CG2oywOQJa3bXzrkZhORFMapSwQSPYQLoEzSg1ViVkS6RCBuHrxpAEWKjYjUU9D58BBzH6f8WWrZYSx8LY9zBQ",
        "title": "Rotated"
      },
      "decision": "hand_over",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000505000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "2a43dbe4c30d2c0f79c86242556e7b3688f58b2e820213f5eb3f36a1d017a6eb",
        "revision": 2,
        "signature": "Npt9K2SCUFFKsX3LS7dWprlsCeOaRMXSU7N6Hae13j9CkClUPm7lR6IdpmecQOkduiWpa5TCnloQMvhNmGAuCw",
        "title": "Rotated"
      },
      "name": "a rotated admin hands over",
      "previous_admin_key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "previous_admin_signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U",
      "server_admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    },
    {
      "admin_key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "applied": null,
      "decision": "invalid",
      "document": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000499000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "MBeydBLDcFRTcebsr5vl_Takj3v88027F3xup-D1DDHnRIWs1iv8gSSgJmhclk8mRMVxtvCvG958SjiGNNhzCQ",
        "title": "Rotated"
      },
      "name": "a rotated admin's new group under its old key, dated before the rotation",
      "server_admin_account_id": null,
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
    },
    {
      "admin_key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "applied": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000499000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "MBeydBLDcFRTcebsr5vl_Takj3v88027F3xup-D1DDHnRIWs1iv8gSSgJmhclk8mRMVxtvCvG958SjiGNNhzCQ",
        "title": "Rotated"
      },
      "decision": "same",
      "document": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000499000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "MBeydBLDcFRTcebsr5vl_Takj3v88027F3xup-D1DDHnRIWs1iv8gSSgJmhclk8mRMVxtvCvG958SjiGNNhzCQ",
        "title": "Rotated"
      },
      "name": "a rotated admin's revision under its old key, already applied",
      "server_admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
    },
    {
      "admin_key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "applied": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000499000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "MBeydBLDcFRTcebsr5vl_Takj3v88027F3xup-D1DDHnRIWs1iv8gSSgJmhclk8mRMVxtvCvG958SjiGNNhzCQ",
        "title": "Rotated"
      },
      "decision": "invalid",
      "document": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000499500,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "902086f1e5dd48093eaf08cc4ca69185a8b07afab750a5ef06653f9658a3e6aa",
        "revision": 2,
        "signature": "ykNAq6tqJNljvjmsX2hP84GhclAbQK9nrL5JFqekuAOm5ABbVOWYl6vH1ecrvMe_XMm6hMaeo1pHlgIsK0QjDg",
        "title": "Rotated"
      },
      "name": "a rotated admin's next revision under its old key, dated before the rotation",
      "server_admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
    },
    {
      "admin_key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "applied": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000499000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "MBeydBLDcFRTcebsr5vl_Takj3v88027F3xup-D1DDHnRIWs1iv8gSSgJmhclk8mRMVxtvCvG958SjiGNNhzCQ",
        "title": "Rotated"
      },
      "decision": "apply",
      "document": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000503000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "902086f1e5dd48093eaf08cc4ca69185a8b07afab750a5ef06653f9658a3e6aa",
        "revision": 2,
        "signature": "U8Zn9Zfqh7juU8VtwNUezFlW_tpd7FtOmgndcejLNSaKpALZQIAOLX1FOu0jbAD-yOEu7v0CTMBYEhMapwjJBQ",
        "title": "Rotated"
      },
      "name": "a rotated admin's revision signed again under its new key",
      "server_admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
    },
    {
      "applied": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000499000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "MBeydBLDcFRTcebsr5vl_Takj3v88027F3xup-D1DDHnRIWs1iv8gSSgJmhclk8mRMVxtvCvG958SjiGNNhzCQ",
        "title": "Rotated"
      },
      "decision": "other_group_admin",
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000499500,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "902086f1e5dd48093eaf08cc4ca69185a8b07afab750a5ef06653f9658a3e6aa",
        "revision": 2,
        "signature": "uzkeOVZZ1a9kRMz1-4PNjAZFXcVUpqZyaCr3H7khl4X1p17RgaKW3sfWdYBDoC1P1VSDWrP7A6FUNluVlKQiAg",
        "title": "Rotated"
      },
      "name": "a rotated admin hands over under its old key, dated before the rotation",
      "previous_admin_key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "previous_admin_signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U",
      "server_admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY"
    }
  ],
  "documents": [
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
        "title": "Family"
      },
      "name": "revision 1",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "revision 2, a title in Cyrillic with an emoji",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "revision 3, boris removed",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": true,
        "bot_account_id": null,
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000180000,
        "members": [],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "Dz05E9bdSCg5DxliBw1_8Sao9Qhg1Ri8_aJukHoasLIbcL0mJAxikDk4vcpjN2gY4-bUXGJ0_H81yYt7vytDCg",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "revision 4, archived, nobody left",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_ZhQvfmbVVTYJ7IlWTfUxWk",
        "issued_at": 1794000030000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo"
        ],
        "previous": "",
        "revision": 1,
        "signature": "EvwX3aWzG66ugH-axyYHj6B_0QZ_l_vQuwMRAnC9nrVx35kaH_kgRK-dIqW4z2djLVskhjXcc1l9DBGryISqBg",
        "title": "Not the admin's"
      },
      "name": "another admin's own group",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "EvzsqrNQtedV24iwYWBXdH8CcXeyNNVtCt7vsx9to8rkjru0Jv2NoQjHNszJbryQn9XW7herKECmUEoF3exKCA",
        "title": "\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5"
      },
      "name": "a 120-scalar title",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "kAna95OOJlDaAlr4wyOUeGynjtGtJOpu3tl3dXDW7QozdjsGzw4WH2cc9I6W9wF2bjjFervs54WP9clRgcZAAQ",
        "title": "\ud83d\udc68\u200d\ud83d\udc69\u200d\ud83d\udc67 Family"
      },
      "name": "a title with a joiner sequence",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
        "title": "Family"
      },
      "name": "checked with a key that is not the admin's",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "Family (changed after signing)"
      },
      "name": "the title changed after signing",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "-updLI5GQq7f2gggy-nEz6qE-WCtSU7-8H7AWe9XBUZKYH8Qs_6Ao2oSJP0l4q4iNHhDu_ip9yO9nl2SXCz9Cw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "signed by another account in the admin's name",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "-updLI5GQq7f2gggy-nEz6qE-WCtSU7-8H7AWe9XBUZKYH8Qs_6Ao2oSJP0l4q4iNHhDu_ip9yO9nl2SXCz9Cw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "signed by another account, checked with its key",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "",
        "title": "Family"
      },
      "name": "no signature",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "***",
        "title": "Family"
      },
      "name": "a signature that is not base64url",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "uP4igm2aBYFrKh7A_3Vh9czy8ERd0bDaVgsn-Ckt7OcY6kiyH-5NkD42BnxrJY4gdQE3ZNgoD5qSRLuCVSWbCA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "members not sorted",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "8SFrnMJf4ASOpG7g84z3VXYh7e6YVNz-wqJs9ZblhLF0mdlAAE8zWAIeILcxunT7SCi1RGYUnaxpXcimZIIyDw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a member twice",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "ozBBA6Q5hfIpOuZUJCaq4KXgXmcyZxQ6iCAebLK_rUKMKKPSl-3ReYf9KpcjlN0QZMKWHxwYrw_VFY86nKgbCw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "the bot among the people",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "anna!",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "wza8uIVCkmZ4-o0JpHl3l8bnm-H5c8tjFki0_U-cRg387LMufF-0Rqq14HA5m_7_Z2i8QnnhFYh6YQh23vzuCQ",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a member id that is not base62",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "3KVThpGaOCyWKsOzr9-xNhujdJrLIeaJLwf6D0ihKEvrCVbjTpb94_6pmAJwIdN1dQ0ymUDuZkZjfQXE-gCUCQ",
        "title": ""
      },
      "name": "an empty title",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "6ej6LZptHrOnk87B4i3sair5O1zjj-JNl1Ma5wHUJtSeRtBFbSIb175Z2i8OZ05YNv0gpaDmwq00lLVWiXVbBw",
        "title": "   "
      },
      "name": "a title of white space",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "BJ9BDv-_vHBqdId_hmEbrz30dzOAlLP7qvAHUjL0p42BTau_lflbIczggfXHwNiEORHF86J4L9thrGh2cjRdDg",
        "title": "Fam\nily"
      },
      "name": "a title with a line break",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "VnpBEezj3WGfJ2x7IY7bSdv6985v47st8ZmOB72Y5W1RpCAJdBgMdmtvN7Se5IwPZJTQlKJ9cDV94AvZYAeJAg",
        "title": " Family "
      },
      "name": "a title with white space at its ends (the broker trims to count)",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "LmwWw-WhEaNNa5NKMv-9dOIlZReBPge7BCKpIMWD32949WjPtc2Jsu1kOJz8nF-MjhBjgiV2OdyWJJFj6TAHBw",
        "title": "Fam\tily"
      },
      "name": "a title with a tab",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "BqlyevBt2NVctWpsZ8TXuTO5-TiTBj5i6PsJq94HHPOmUjcb6BX1ZEHN5UvXn1M2RqTmF5zy4KtY4DUo2_hABA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a member id of 201 characters",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "D5u-fBDJl9kL9mAE9LRAe6o5toGzK89zCL1R7iaYJ05klRSr00xQRgGGF5Y2ZXxTrv_48pxyJoOXlypkXC09Dg",
        "title": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      },
      "name": "a title of 121 scalars",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 1,
        "signature": "ZWD4auPXHTT4EHetDXDY7jWkVKhg20W3bZ3DXm4X577Wv2RxxQVFRNmuU8j8iCtWu8aYdszqoGJrDGXgkByEAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "revision 1 with a previous",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 2,
        "signature": "eEErLANon7pZulRJ7ODsqauk9S3OXJs19XeQ5uE1JpDDr0KnK-wd-CGWP6ghLXDd-Oq5mQETrOdju1EPN3wWDQ",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "revision 2 without a previous",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "E7F788992F05DC37F9EF5309B0D62D1F21AE759180B3425D1EF6B59D37B33BFF",
        "revision": 2,
        "signature": "65JlhPuxtPyg-Lvrd-LWnpifHakl9cAti7MSJd5lDLPg_vFzeK1oO2f72EbyTsca2m5EVw-IHSjIXuiEBCdDAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "previous in uppercase hex",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 0,
        "signature": "6Q-RRIwvNgDfTRi5e1ZFnlfBdsQ4281W2k5xtQ9WD2l_hYOyCFEm1Z9aJN776NropkRO6t1cKBsG-dUIWKtAAg",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "revision 0",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 0,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "KBWye4QMAN4mlwWwMyPcqzICbrgxV4xsKGvd1VZz8snUoqykuvUb_hJpnR4f9ohXt6lncAM_nRDbHDWb9R30Bg",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "issued_at 0",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449c",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "dqxwW05IyePBb3Y3C_D2mAhrYTRF16zp-fRGTg2yAEUiwawGTElfcwLek0UvcufolT-6OL7LN7YSfrpFEzw9Bg",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a group id one character short",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "aVdayNbKzIP1Z6xFiCDBJYMO9Ei--TE7PjKUt8uyhaJ7VQ7h7lLN7Cb4OVpRUS2d5GyDcb9CsWlDiiUGAWXAAg",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "nobody in a group that is not archived",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000005000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "hopyJ-5mmL-Fj75zeHKEyeBL4PljLkJBGKAzKGfdeTbP5HTRcXNXuNGJzNJnNvyXnlTia5Rlu1O02PokjkR-AA",
        "title": "We"
      },
      "name": "We, revision 1",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
        "title": "We"
      },
      "name": "We, revision 2, boris out and vera in",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000125000,
        "members": [],
        "previous": "68951bc5969967f87024d765ab6b19ac2519589a13ae062a80305310900a4c24",
        "revision": 3,
        "signature": "fNbqL0g2bI3_qjWaM7FXXlwisqmWbhIJbUSH-fcLHLD0YG1sjh7JyaF8gnfnWqeG2GLTuYyKxvGrbJn3qLMxBQ",
        "title": "We"
      },
      "name": "We with nobody in it",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000005000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "hopyJ-5mmL-Fj75zeHKEyeBL4PljLkJBGKAzKGfdeTbP5HTRcXNXuNGJzNJnNvyXnlTia5Rlu1O02PokjkR-AA",
        "title": "We"
      },
      "name": "We checked with a key that is not the admin's",
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "ym-iHY8ujAVduJodAOAwOXYbbFT1ln_WXF4JPmQe8L5C8hWqwEj3Ia8oj7iRtKRj2-XOiD0SlmjXabZpGjhlBQ",
        "title": "Family"
      },
      "name": "We under another title",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "YHdA4M0oEQ6kllO_CWpu_rYbL5Gz9FHpHjylfmFgv7LiwG4bJa3u9Y0-G9Z4JlWpxxf-lZtKB4qeYznlgLqvAQ",
        "title": "we"
      },
      "name": "We titled in lowercase",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "nL-je41Jmw3va1GFg9907zCd_EZT2RwsiK1gYm-YQvwl6UsPa7o02SJwkBFi5EaaGDauXZXZb0_-Q-xVBa8BAQ",
        "title": " We "
      },
      "name": "We with white space around its title",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": true,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "RuomwhuZL591CdaNd31tnzyJmGSkJizlwIdknwPblsZFMSdql5qxoLAoc10zZC_UW8k4zQy02-_Q4acWFmiGBA",
        "title": "We"
      },
      "name": "We archived",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "R7sLBRUYsRyvnlcWteAzGU_TlHMgPpbzl1J3FmLRjitLpkMZu9UforqtFlOrCg0noI5z9PcMzWJO4eG8iVF6Ag",
        "title": "We"
      },
      "name": "We with a bot",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "DRuixBt93B52WGB1Wu5j8E4a0drwAEsAS_Tcg4-T9-xU5Ku24o5r8QZJvXuHGEEOKAdaT92zgq4PssQwdJFGCA",
        "title": "We"
      },
      "name": "We with members not sorted",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "WE",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "VDS8Jq1TYDptMihyF56HXBtYi3PPElIb-k5kl3n6jBdTphDaeK-rDXp1NzNTuADFpzlN_W3p2SGgQw2FPNvwCQ",
        "title": "We"
      },
      "name": "an id of WE",
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000501000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "CG2oywOQJa3bXzrkZhORFMapSwQSPYQLoEzSg1ViVkS6RCBuHrxpAEWKjYjUU9D58BBzH6f8WWrZYSx8LY9zBQ",
        "title": "Rotated"
      },
      "key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "name": "a rotated admin, its new key",
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000499000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "MBeydBLDcFRTcebsr5vl_Takj3v88027F3xup-D1DDHnRIWs1iv8gSSgJmhclk8mRMVxtvCvG958SjiGNNhzCQ",
        "title": "Rotated"
      },
      "key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "name": "a rotated admin, its old key before the rotation",
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000500000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "l5t-soxH0NT69gQOYJuBW-mOWyuxF_fXtxscx46TAXJSbU4PPLZuFv1-kljtDPN_Wv2YaCbToIM2RbmhEiVbCA",
        "title": "Rotated"
      },
      "key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "name": "a rotated admin, its old key at the rotation",
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000501000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "2OjagBojtdkCJMYCWwUHv6IR0cYn0N8WjQ4cvxjBkfwDmSjlW5hCuc_3g6hokbk4Tl4dv0_MGQKN6gr-ivkiBA",
        "title": "Rotated"
      },
      "key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "name": "a rotated admin, its old key after the rotation",
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000501000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "CG2oywOQJa3bXzrkZhORFMapSwQSPYQLoEzSg1ViVkS6RCBuHrxpAEWKjYjUU9D58BBzH6f8WWrZYSx8LY9zBQ",
        "title": "Rotated"
      },
      "key_chain": [],
      "name": "a rotated admin's new key without its chain",
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000501000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "CG2oywOQJa3bXzrkZhORFMapSwQSPYQLoEzSg1ViVkS6RCBuHrxpAEWKjYjUU9D58BBzH6f8WWrZYSx8LY9zBQ",
        "title": "Rotated"
      },
      "key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "name": "a rotated admin with a chain that does not hold",
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000501000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "CG2oywOQJa3bXzrkZhORFMapSwQSPYQLoEzSg1ViVkS6RCBuHrxpAEWKjYjUU9D58BBzH6f8WWrZYSx8LY9zBQ",
        "title": "Rotated"
      },
      "key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "name": "a chain offered with a key it does not end at",
      "signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
      "valid": false
    }
  ],
  "effective": [
    {
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "deleted": [],
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "leaves": [],
      "members": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "name": "revision 2 as signed"
    },
    {
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "deleted": [],
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "leaves": [
        {
          "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "issued_at": 1794000090000,
          "revision": 2,
          "signature": "5eiPQWfIIBei92t7glSiw_qVZtzjFfBxbYhbpCLZn7RIzchxxMUSiPIdAe6lW6qXmamE54dBhvWSGq6yDoEOCg"
        }
      ],
      "members": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
      ],
      "name": "boris left revision 2"
    },
    {
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "deleted": [],
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "leaves": [
        {
          "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "issued_at": 1794000010000,
          "revision": 1,
          "signature": "usEQtYfBsHCRG1dxOiCsYdzMSMQjms0TOBHwORW8xP6T7t2UFqp8y58wNzeFTpVfsD5G7WzgkNx6DiGGiWhCAg"
        }
      ],
      "members": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "name": "a leave against revision 1 does not touch revision 2"
    },
    {
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "deleted": [],
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "leaves": [
        {
          "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "group_id": "grp_ZhQvfmbVVTYJ7IlWTfUxWk",
          "issued_at": 1794000092000,
          "revision": 2,
          "signature": "QN8h-DzVma2pLfQyaNlZV71jeXkEIwnz1yaY8WR0O0EuU7k-qj5Uxolj13s-qVufRnbS914eC-msNFPmRQBSCQ"
        }
      ],
      "members": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "name": "a leave of another group does not count"
    },
    {
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "deleted": [
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1"
      ],
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "leaves": [],
      "members": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
      ],
      "name": "vera's account was deleted"
    },
    {
      "bot_account_id": null,
      "deleted": [],
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "leaves": [
        {
          "account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "issued_at": 1794000095000,
          "revision": 2,
          "signature": "4jgtElW6abjEeMYs45aa0EcRDsdVwuW4ryGMAObCZ8HiorCmxTSuefQi2WKmDJU_ENJCMFhOwG5LqJ96yJXMAQ"
        }
      ],
      "members": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "name": "the bot left"
    },
    {
      "bot_account_id": null,
      "deleted": [
        "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      ],
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "leaves": [],
      "members": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "name": "the bot's account was deleted"
    },
    {
      "bot_account_id": null,
      "deleted": [],
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": true,
        "bot_account_id": null,
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000180000,
        "members": [],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "Dz05E9bdSCg5DxliBw1_8Sao9Qhg1Ri8_aJukHoasLIbcL0mJAxikDk4vcpjN2gY4-bUXGJ0_H81yYt7vytDCg",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "leaves": [],
      "members": [],
      "name": "archived"
    },
    {
      "bot_account_id": null,
      "deleted": [],
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
        "title": "We"
      },
      "leaves": [],
      "members": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
      ],
      "name": "We as signed"
    },
    {
      "bot_account_id": null,
      "deleted": [
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1"
      ],
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
        "title": "We"
      },
      "leaves": [],
      "members": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
      ],
      "name": "We with vera's account deleted"
    },
    {
      "bot_account_id": null,
      "deleted": [],
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000125000,
        "members": [],
        "previous": "68951bc5969967f87024d765ab6b19ac2519589a13ae062a80305310900a4c24",
        "revision": 3,
        "signature": "fNbqL0g2bI3_qjWaM7FXXlwisqmWbhIJbUSH-fcLHLD0YG1sjh7JyaF8gnfnWqeG2GLTuYyKxvGrbJn3qLMxBQ",
        "title": "We"
      },
      "leaves": [],
      "members": [],
      "name": "We with nobody in it"
    }
  ],
  "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
  "group_ids": {
    "invalid": [
      "",
      "we",
      "grp_",
      "grp_wLDoO06R0EAgYgg9S449c",
      "grp_wLDoO06R0EAgYgg9S449cRA",
      "grp-wLDoO06R0EAgYgg9S449cR",
      "GRP_wLDoO06R0EAgYgg9S449cR",
      "grp_wLDoO06R0EAgYgg9S449c_",
      "grp_wLDoO06R0EAgYgg9S449c\u00e9",
      "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
    ],
    "valid": [
      "grp_wLDoO06R0EAgYgg9S449cR",
      "grp_ZhQvfmbVVTYJ7IlWTfUxWk",
      "grp_0000000000000000000000",
      "grp_zzzzzzzzzzzzzzzzzzzzzz"
    ]
  },
  "hand_overs": [
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "revision 3 handed to another admin",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "XuOOF1idlQiteeLmSiuL2dSMuLMRuh4YnVSZJmXE3kElPKynTkbDkOwhjozjGcZzT3wKK6DS0v6a-UU5k8nXCg",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "handed over without vera, who left",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "mmnMTTP9aJ7BLr6EFjAmbtqoatPCBNWruVdGCCOtl4fGzfo-rrPf57T8EAdLItLTGfwqx-4CsWuycwiPzA_QCQ",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "handed over without the bot",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000095000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "68951bc5969967f87024d765ab6b19ac2519589a13ae062a80305310900a4c24",
        "revision": 3,
        "signature": "F0WbTF2YM_nxUR7nARSnAJA0uSxeKPq7x8kvSGQelneHc7uUKthuzHiADg-zfwtEy2CgjUleDyDfBxE8QDptCQ",
        "title": "We"
      },
      "name": "We handed over",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
        "title": "We"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "checked with the new admin's key",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "do1ST0UPdNKjl8q4KCKc73oB7eZPxm3sE2bIi_g1MWNdVtr7kK_a0MP0LxN-VhOqkO0LsdgEk62DDoxQaIOICA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "signed by the new admin",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "SrxBBPmhWogxQo6hl1O5p4PNwHq52Kd7Xk7WQditSYk",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "do1ST0UPdNKjl8q4KCKc73oB7eZPxm3sE2bIi_g1MWNdVtr7kK_a0MP0LxN-VhOqkO0LsdgEk62DDoxQaIOICA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "signed by the new admin, checked with the previous one's key",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "qgaPZqiQ5c0vEn_I_X0uCUNFYUUZwB-QoL_4Agq5EVq8pzog8LLjdMQqKsof2y0_f-aywpM1VQlc1ScOJwUrAA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "a member added on the way",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "tc0RgulvIJ_yjdrtOqoHUaDgGPrvv4tiI6m17FQLqAET-kiqU4aIMWG-M4OG6PRuB4cFpARjW7K6hPyg77OQDQ",
        "title": "Family, new admin"
      },
      "name": "renamed on the way",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": true,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "5cUrpoi6oHMmrHzaNXnzNGmcKB8UQqXf9PYdv_s7_58pIVDEm6joATrnLjyrlIxXzr5cqzNldFI4FANCBxk0Dw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "archived on the way",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "7Lg1pZ-pr5zWcHanYXgNgHD7bcb9y-4E8MdWagMiDMhk3clhZTswx2wjwTv5iB2MYp1DhIC00bO0n7_OIoDRDQ",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "another bot on the way",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "0dD8LG3T3DtHMoUCen3y66Px0GwPsACi__K0DtlaZFg1rHqJ7WapQYkZK4N1i6aCbcpy9DC2n7HSQCQugxUvAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "the same admin again",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2795506b33daee2a732e4402686a6cf556fd92887e923f6794dad953d5450513",
        "revision": 4,
        "signature": "BWQBK2iZw9QwoAtjF9Td6hmBzHqHhGyFYMFXGGLM3dVCGTONEw_h7giah8qlsSO5-Qbv0IC91eeH9QUpYxc6DA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "not chained to the previous revision",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000030000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "LXXUpomx0eKamutSPRx-oBwqlw_1qDeL2JFp28AuphEoB7FVYwDQx6M__YBl0NN-XtAiEy4Weu7tQoFsMDajAw",
        "title": "Family"
      },
      "name": "a revision skipped",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000000000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "",
        "revision": 1,
        "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
        "title": "Family"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "name": "against another revision than its previous",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000060000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
        "revision": 2,
        "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000095000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "previous": "68951bc5969967f87024d765ab6b19ac2519589a13ae062a80305310900a4c24",
        "revision": 3,
        "signature": "1V3K_noe3RElh902wp4sm93xkU6I8P4joJVGvIkYyzvRZfD1LOuj0VQdRE-jj7-1rTw0k6SQ3z4VmI-IwvOxCQ",
        "title": "We"
      },
      "name": "We with a member added on the way",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "we",
        "issued_at": 1794000065000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
        "revision": 2,
        "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
        "title": "We"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
        "revision": 4,
        "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
        "title": "Changed"
      },
      "name": "the title changed after signing",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      },
      "signing_public_key": "gh9rNtlgomYXrEYxNdJYCf2eHyXu5lQayBBcfF23mnY",
      "valid": false
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000505000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "2a43dbe4c30d2c0f79c86242556e7b3688f58b2e820213f5eb3f36a1d017a6eb",
        "revision": 2,
        "signature": "Npt9K2SCUFFKsX3LS7dWprlsCeOaRMXSU7N6Hae13j9CkClUPm7lR6IdpmecQOkduiWpa5TCnloQMvhNmGAuCw",
        "title": "Rotated"
      },
      "key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "name": "a rotated admin hands over, its new key",
      "previous": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000501000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "CG2oywOQJa3bXzrkZhORFMapSwQSPYQLoEzSg1ViVkS6RCBuHrxpAEWKjYjUU9D58BBzH6f8WWrZYSx8LY9zBQ",
        "title": "Rotated"
      },
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U",
      "valid": true
    },
    {
      "document": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000505000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "2a43dbe4c30d2c0f79c86242556e7b3688f58b2e820213f5eb3f36a1d017a6eb",
        "revision": 2,
        "signature": "Npt9K2SCUFFKsX3LS7dWprlsCeOaRMXSU7N6Hae13j9CkClUPm7lR6IdpmecQOkduiWpa5TCnloQMvhNmGAuCw",
        "title": "Rotated"
      },
      "key_chain": [],
      "name": "a rotated admin's hand-over without its chain",
      "previous": {
        "admin_account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "archived": false,
        "bot_account_id": null,
        "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
        "issued_at": 1794000501000,
        "members": [
          "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
        ],
        "previous": "",
        "revision": 1,
        "signature": "CG2oywOQJa3bXzrkZhORFMapSwQSPYQLoEzSg1ViVkS6RCBuHrxpAEWKjYjUU9D58BBzH6f8WWrZYSx8LY9zBQ",
        "title": "Rotated"
      },
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U",
      "valid": false
    }
  ],
  "leave_canon": [
    {
      "canonical": "tao-silence:group-leave:v1\ngroup-id:grp_wLDoO06R0EAgYgg9S449cR\naccount-id:uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx\nrevision:2\nissued-at:1794000090000",
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "statement": {
        "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
        "issued_at": 1794000090000,
        "revision": 2,
        "signature": "5eiPQWfIIBei92t7glSiw_qVZtzjFfBxbYhbpCLZn7RIzchxxMUSiPIdAe6lW6qXmamE54dBhvWSGq6yDoEOCg"
      }
    }
  ],
  "leaves": [
    {
      "current": true,
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "name": "boris leaves revision 2",
      "signing_public_key": "ID3H22QKDgSb6yG2_NwpQNFM0knG-kFQZIGpESJpih8",
      "statement": {
        "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
        "issued_at": 1794000090000,
        "revision": 2,
        "signature": "5eiPQWfIIBei92t7glSiw_qVZtzjFfBxbYhbpCLZn7RIzchxxMUSiPIdAe6lW6qXmamE54dBhvWSGq6yDoEOCg"
      },
      "valid": true
    },
    {
      "current": true,
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "name": "vera leaves revision 3, the group named inside",
      "signing_public_key": "__auP0iUe-w0AygNqgCIutelUzst3PlVDNBHO_XG6Cw",
      "statement": {
        "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000150000,
        "revision": 3,
        "signature": "wvCO9Tv3AqGlw9Lk9zqgYbrmLI9PhtMARskHhzY0gXfO_1L5x5_0xGURIAHUSs1WWYS4-8Gks-zgotCP9RfuCw"
      },
      "valid": true
    },
    {
      "current": false,
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "name": "anna's leave signed by boris, checked with anna's key",
      "signing_public_key": "GI3PtY76-HbLnGdNokkiCWw10OtB-AJ7vT3FsQbn4kc",
      "statement": {
        "account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "issued_at": 1794000091000,
        "revision": 2,
        "signature": "VpLpKLfkUsJh2ofCjx70Imvzsq3H1n9aGVYwrdGkk_wUlYA_Jl7nbfF_Ap7zLDVSg08YOHIgy90PU__jTjTNAQ"
      },
      "valid": false
    },
    {
      "current": false,
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "name": "anna's leave signed by boris, checked with boris's key",
      "signing_public_key": "ID3H22QKDgSb6yG2_NwpQNFM0knG-kFQZIGpESJpih8",
      "statement": {
        "account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "issued_at": 1794000091000,
        "revision": 2,
        "signature": "VpLpKLfkUsJh2ofCjx70Imvzsq3H1n9aGVYwrdGkk_wUlYA_Jl7nbfF_Ap7zLDVSg08YOHIgy90PU__jTjTNAQ"
      },
      "valid": false
    },
    {
      "current": false,
      "group_id": "grp_ZhQvfmbVVTYJ7IlWTfUxWk",
      "name": "boris's leave checked for another group",
      "signing_public_key": "ID3H22QKDgSb6yG2_NwpQNFM0knG-kFQZIGpESJpih8",
      "statement": {
        "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
        "issued_at": 1794000090000,
        "revision": 2,
        "signature": "5eiPQWfIIBei92t7glSiw_qVZtzjFfBxbYhbpCLZn7RIzchxxMUSiPIdAe6lW6qXmamE54dBhvWSGq6yDoEOCg"
      },
      "valid": false
    },
    {
      "current": false,
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "name": "a statement naming another group",
      "signing_public_key": "ID3H22QKDgSb6yG2_NwpQNFM0knG-kFQZIGpESJpih8",
      "statement": {
        "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
        "group_id": "grp_ZhQvfmbVVTYJ7IlWTfUxWk",
        "issued_at": 1794000092000,
        "revision": 2,
        "signature": "QN8h-DzVma2pLfQyaNlZV71jeXkEIwnz1yaY8WR0O0EuU7k-qj5Uxolj13s-qVufRnbS914eC-msNFPmRQBSCQ"
      },
      "valid": false
    },
    {
      "current": false,
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "name": "the revision changed after signing",
      "signing_public_key": "ID3H22QKDgSb6yG2_NwpQNFM0knG-kFQZIGpESJpih8",
      "statement": {
        "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
        "issued_at": 1794000090000,
        "revision": 3,
        "signature": "5eiPQWfIIBei92t7glSiw_qVZtzjFfBxbYhbpCLZn7RIzchxxMUSiPIdAe6lW6qXmamE54dBhvWSGq6yDoEOCg"
      },
      "valid": false
    },
    {
      "current": false,
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "name": "no signature",
      "signing_public_key": "ID3H22QKDgSb6yG2_NwpQNFM0knG-kFQZIGpESJpih8",
      "statement": {
        "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
        "issued_at": 1794000090000,
        "revision": 2,
        "signature": ""
      },
      "valid": false
    },
    {
      "current": true,
      "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
      "key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "name": "a rotated member, its new key",
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U",
      "statement": {
        "account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "issued_at": 1794000502000,
        "revision": 1,
        "signature": "fmyPhTkn-j5RqYXgEzqAAxRVMHkAFUd3GftzZGY-JRNoORIhMHD8nAU-Zj4Ale2ZfmVV87upon_vcpYsvOFMCg"
      },
      "valid": true
    },
    {
      "current": false,
      "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
      "key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "name": "a rotated member, its old key after the rotation",
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U",
      "statement": {
        "account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "issued_at": 1794000502000,
        "revision": 1,
        "signature": "Fyiu0jKNdb3BG8TTyqbBb3YwTBpbi6XrA7vnm6DtlCpdOyfXCBLoadea5bNYETU8Vq1ilGZ-FwK8ANCH27uzDw"
      },
      "valid": false
    },
    {
      "current": false,
      "group_id": "grp_3fw34mSgZjJxht1UGG6MZ2",
      "key_chain": [
        {
          "encryption_public_key": "AR6ov1G9uccaIl7xuydgKqzb2PIJZSJy0RhzVrytFFs",
          "generation": 1,
          "issued_at": 1794000500000,
          "previous_signature": "3k9LknGlbbNq8CNcbXp6jZw6SQgydJV53igc8z9Z4tuBfcJREKTyWl6xSkhjvXTACLD5lbsXVEhjTbxCywAADw",
          "previous_signing_public_key": "R0emdTzsaeREjEYiiV_ExRrfSVfkhut2qy9uwwFuseg",
          "signature": "duTXrJDseRe2b4Z6swiXMSzCktuywUeCQcmNAUPy993vlnt1W3lpd3LtRcFzGfa9QDrO_om22Dsll5nWfeDfDw",
          "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U"
        }
      ],
      "name": "a rotated member, its old key before the rotation",
      "signing_public_key": "AlKj4pWRuG8F8Op55Hy2jOBzu2daYj9e6M3Bw-7rQ4U",
      "statement": {
        "account_id": "5JXkAuInq8tvVvZ3rnYYfHXRPrTWAyUr1hD0j7qMdlq",
        "issued_at": 1794000498000,
        "revision": 1,
        "signature": "oa41jyPIa9VP2JxwKnBkIfkUWAwRkCNBG5URS51cqFCg8n1XnyO-5PCmGreF4BiWhj6b7iu3cIr4kQoaD08iDQ"
      },
      "valid": true
    }
  ],
  "member_at": [
    {
      "cases": [
        {
          "account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "member": true,
          "name": "the admin, a member throughout",
          "server_sequence": 150
        },
        {
          "account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "member": true,
          "name": "anna before her leave",
          "server_sequence": 120
        },
        {
          "account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "member": true,
          "name": "anna at her leave's after_sequence",
          "server_sequence": 150
        },
        {
          "account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "member": false,
          "name": "anna after her leave",
          "server_sequence": 151
        },
        {
          "account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "member": true,
          "name": "anna in revision 2, which lists her again",
          "server_sequence": 250
        },
        {
          "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "member": true,
          "name": "boris in revision 1",
          "server_sequence": 150
        },
        {
          "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "member": true,
          "name": "boris at revision 3's after_sequence, still revision 2",
          "server_sequence": 300
        },
        {
          "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "member": false,
          "name": "boris after revision 3 removed him",
          "server_sequence": 301
        },
        {
          "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "member": false,
          "name": "vera before revision 2 added her",
          "server_sequence": 150
        },
        {
          "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "member": true,
          "name": "vera in revision 2",
          "server_sequence": 250
        },
        {
          "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "member": true,
          "name": "vera at her leave's after_sequence",
          "server_sequence": 350
        },
        {
          "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "member": false,
          "name": "vera after her leave",
          "server_sequence": 351
        },
        {
          "account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "member": true,
          "name": "the bot in revision 1",
          "server_sequence": 120
        },
        {
          "account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "member": true,
          "name": "the bot in revision 3",
          "server_sequence": 400
        },
        {
          "account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
          "member": false,
          "name": "somebody never in the group",
          "server_sequence": 250
        },
        {
          "account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "member": false,
          "name": "a copy older than revision 1",
          "server_sequence": 50
        }
      ],
      "leaves": [
        {
          "account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "after_sequence": 150,
          "issued_at": 1794000020000,
          "revision": 1,
          "signature": "YsnodTJCNMjjCmcME6XfEXhZY7li_AV3kzHt70DvGiW7egXMdH9CF5kF2n0V-usXhmZQ3GumKYbJpyDTxsGwBA"
        },
        {
          "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "after_sequence": 350,
          "issued_at": 1794000150000,
          "revision": 3,
          "signature": "wvCO9Tv3AqGlw9Lk9zqgYbrmLI9PhtMARskHhzY0gXfO_1L5x5_0xGURIAHUSs1WWYS4-8Gks-zgotCP9RfuCw"
        }
      ],
      "name": "the whole chain",
      "revisions": [
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 100,
          "archived": false,
          "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
          "issued_at": 1794000000000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
            "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
          ],
          "previous": "",
          "revision": 1,
          "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
          "title": "Family"
        },
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 200,
          "archived": false,
          "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
          "issued_at": 1794000060000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
            "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
          ],
          "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
          "revision": 2,
          "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
          "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
        },
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 300,
          "archived": false,
          "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
          "issued_at": 1794000120000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
          ],
          "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
          "revision": 3,
          "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
          "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
        }
      ]
    },
    {
      "cases": [
        {
          "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "member": true,
          "name": "a copy older than the oldest known revision, judged by it",
          "server_sequence": 150
        },
        {
          "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "member": true,
          "name": "vera, in the oldest known revision",
          "server_sequence": 150
        },
        {
          "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "member": false,
          "name": "boris after revision 3",
          "server_sequence": 301
        }
      ],
      "leaves": [],
      "name": "a chain known from revision 2 on",
      "revisions": [
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 200,
          "archived": false,
          "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
          "issued_at": 1794000060000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
            "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
          ],
          "previous": "e7f788992f05dc37f9ef5309b0d62d1f21ae759180b3425d1ef6b59d37b33bff",
          "revision": 2,
          "signature": "z0HecU8hnI3Tw10VnXNjRCJuUleg4dqBS4Z4FRzC4nOD1NDCaeS8sxQm6CdHU-4q6y8XelOc9A4XL9MrjfcxDA",
          "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
        },
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 300,
          "archived": false,
          "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
          "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
          "issued_at": 1794000120000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
          ],
          "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
          "revision": 3,
          "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
          "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
        }
      ]
    },
    {
      "cases": [
        {
          "account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "member": false,
          "name": "nobody is a member of nothing",
          "server_sequence": 150
        }
      ],
      "leaves": [],
      "name": "no revisions known",
      "revisions": []
    }
  ],
  "recipients": [
    {
      "membership": {
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ]
      },
      "name": "a person, nothing for the bot",
      "own_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
      "recipients": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "seal_for_bot": false
    },
    {
      "membership": {
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ]
      },
      "name": "a person, addressed to the bot",
      "own_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
      "recipients": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "seal_for_bot": true
    },
    {
      "membership": {
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ]
      },
      "name": "the bot itself never seals for itself",
      "own_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "recipients": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "seal_for_bot": true
    },
    {
      "membership": {
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ]
      },
      "name": "somebody outside the group seals nothing",
      "own_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
      "recipients": [],
      "seal_for_bot": false
    },
    {
      "membership": {
        "bot_account_id": null,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ]
      },
      "name": "a group without a bot",
      "own_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
      "recipients": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "seal_for_bot": true
    },
    {
      "membership": {
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ]
      },
      "name": "boris after his leave",
      "own_account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
      "recipients": [],
      "seal_for_bot": false
    }
  ],
  "routes": [
    {
      "envelope_chat_id": null,
      "group_id": null,
      "payload_chat": null,
      "route": "direct"
    },
    {
      "envelope_chat_id": "",
      "group_id": null,
      "payload_chat": null,
      "route": "direct"
    },
    {
      "envelope_chat_id": null,
      "group_id": null,
      "payload_chat": "",
      "route": "direct"
    },
    {
      "envelope_chat_id": "we",
      "group_id": null,
      "payload_chat": "we",
      "route": "we"
    },
    {
      "envelope_chat_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "payload_chat": "grp_wLDoO06R0EAgYgg9S449cR",
      "route": "group"
    },
    {
      "envelope_chat_id": "we",
      "group_id": null,
      "payload_chat": null,
      "route": "drop"
    },
    {
      "envelope_chat_id": null,
      "group_id": null,
      "payload_chat": "we",
      "route": "drop"
    },
    {
      "envelope_chat_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "group_id": null,
      "payload_chat": null,
      "route": "drop"
    },
    {
      "envelope_chat_id": null,
      "group_id": null,
      "payload_chat": "grp_wLDoO06R0EAgYgg9S449cR",
      "route": "drop"
    },
    {
      "envelope_chat_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "group_id": null,
      "payload_chat": "grp_ZhQvfmbVVTYJ7IlWTfUxWk",
      "route": "drop"
    },
    {
      "envelope_chat_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "group_id": null,
      "payload_chat": "we",
      "route": "drop"
    },
    {
      "envelope_chat_id": "we",
      "group_id": null,
      "payload_chat": "grp_wLDoO06R0EAgYgg9S449cR",
      "route": "drop"
    },
    {
      "envelope_chat_id": "grp_wLDoO06R0EAgYgg9S449c",
      "group_id": null,
      "payload_chat": "grp_wLDoO06R0EAgYgg9S449c",
      "route": "drop"
    },
    {
      "envelope_chat_id": "group",
      "group_id": null,
      "payload_chat": "group",
      "route": "drop"
    },
    {
      "envelope_chat_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
      "group_id": null,
      "payload_chat": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
      "route": "drop"
    },
    {
      "envelope_chat_id": "WE",
      "group_id": null,
      "payload_chat": "WE",
      "route": "drop"
    }
  ],
  "seals_for_bot": [
    {
      "addressed_to": [
        "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      ],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-message",
      "name": "a message addressed to the bot",
      "seals": true,
      "target": null
    },
    {
      "addressed_to": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      ],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-message",
      "name": "a message addressed to the bot and a person",
      "seals": true,
      "target": null
    },
    {
      "addressed_to": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
      ],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-message",
      "name": "a message addressed to a person",
      "seals": false,
      "target": null
    },
    {
      "addressed_to": [],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-message",
      "name": "a message addressed to nobody",
      "seals": false,
      "target": null
    },
    {
      "addressed_to": [
        "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      ],
      "bot_account_id": null,
      "kind": "tao-silence-message",
      "name": "a message addressed to a bot the group does not have",
      "seals": false,
      "target": null
    },
    {
      "addressed_to": [],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-reaction",
      "name": "a reaction to the bot's message",
      "seals": true,
      "target": {
        "addressed_to": [],
        "author_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      }
    },
    {
      "addressed_to": [],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-reaction",
      "name": "a reaction to a message addressed to the bot",
      "seals": true,
      "target": {
        "addressed_to": [
          "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
        ],
        "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
      }
    },
    {
      "addressed_to": [],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-reaction",
      "name": "a reaction to a message addressed to a person",
      "seals": false,
      "target": {
        "addressed_to": [
          "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
        ],
        "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
      }
    },
    {
      "addressed_to": [],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-reaction",
      "name": "a reaction to a message the sender does not have",
      "seals": false,
      "target": null
    },
    {
      "addressed_to": [],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-edit",
      "name": "an edit of a message addressed to the bot",
      "seals": true,
      "target": {
        "addressed_to": [
          "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
        ],
        "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
      }
    },
    {
      "addressed_to": [],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-edit",
      "name": "an edit of the bot's own message",
      "seals": false,
      "target": {
        "addressed_to": [],
        "author_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      }
    },
    {
      "addressed_to": [],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-edit",
      "name": "an edit of a message to nobody",
      "seals": false,
      "target": {
        "addressed_to": [],
        "author_account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ"
      }
    },
    {
      "addressed_to": [],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-delete",
      "name": "a delete",
      "seals": true,
      "target": null
    },
    {
      "addressed_to": [],
      "bot_account_id": null,
      "kind": "tao-silence-delete",
      "name": "a delete in a group without a bot",
      "seals": false,
      "target": null
    },
    {
      "addressed_to": [
        "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      ],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-read",
      "name": "a read receipt",
      "seals": false,
      "target": {
        "addressed_to": [],
        "author_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      }
    },
    {
      "addressed_to": [
        "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      ],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-stream",
      "name": "a stream chunk",
      "seals": false,
      "target": {
        "addressed_to": [],
        "author_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      }
    },
    {
      "addressed_to": [
        "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg"
      ],
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "kind": "tao-silence-secret-request",
      "name": "a secret request",
      "seals": false,
      "target": null
    }
  ],
  "sign": {
    "document": {
      "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "archived": false,
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "issued_at": 1794000000000,
      "members": [
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "previous": "",
      "revision": 1,
      "signature": "",
      "title": "  Family "
    },
    "encryption_private_key": "7nqYtsMwoXCDmefAEhCptLsk3T-1zoLszsUk9F1_5bQ",
    "hand_over": {
      "issued_at": 1794000150000,
      "new_admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
      "previous": {
        "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "archived": false,
        "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
        "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
        "issued_at": 1794000120000,
        "members": [
          "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
        ],
        "previous": "e0d9883664bcfd6af7b213c44946b484823b56d5d39d19747d1143d394cd5498",
        "revision": 3,
        "signature": "0dVO3ZiA9PhH0lcYyonJY0_Dg--4NnblK1LF0u1Wj-xomCrpTGRnk5wS-7SmwlsXrQNqp1-tSZP9LRROlQ-BAw",
        "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
      }
    },
    "leave": {
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "issued_at": 1794000090000,
      "revision": 2
    },
    "signed": {
      "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "archived": false,
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "issued_at": 1794000000000,
      "members": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
        "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
      ],
      "previous": "",
      "revision": 1,
      "signature": "xgktEV62g9TTXiRHwwK44_Sb7OeZbcyGzCggVAld7sXZbFeoPPIbN1ls1-OdpG2Hb0vjcgNNhR3cDFHYSEvvDA",
      "title": "Family"
    },
    "signed_hand_over": {
      "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
      "archived": false,
      "bot_account_id": "S6yuVyzbeaFenozUJpN2WWOFjaZaiIVBYvK5ClscbQg",
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "issued_at": 1794000150000,
      "members": [
        "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
        "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
        "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
      ],
      "previous": "fa23e06b945129e6fb3df3d3f492bb29e566877552266c7b5b48efb4f390aaa7",
      "revision": 4,
      "signature": "UH6f3ntAWK0qTvXfiqtds20yXa-T7MAViZGymMBRiDb9RFNUr_gy5lc2UhQ_518cavngmMAtf7FG-cowXhASAw",
      "title": "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1"
    },
    "signed_leave": {
      "account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
      "group_id": "grp_wLDoO06R0EAgYgg9S449cR",
      "issued_at": 1794000090000,
      "revision": 2,
      "signature": "8BLzr2tt2onC1qcmzCA3K33xB9gqlxASCS_hO1U_i3owe03-un23WPemBNgQ6swh-1tlID9AA9YGPgAqTpgADw"
    },
    "signing_private_key": "_svSCFIvT8yLOHQdHj9sVtQBNI7rAQRBFMVIPa4eFg0"
  },
  "titles": {
    "invalid": [
      "",
      " ",
      "\u3000",
      "\tFamily",
      "Family\n",
      "Fam\nily",
      "Fam\rily",
      "Fam\u0085ily",
      "Fam\u0000ily",
      "Fam\u007fily",
      "Fam\u009fily",
      "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    ],
    "valid": [
      "Family",
      "\u0421\u0435\u043c\u044c\u044f \ud83c\udfe1",
      "\ud83d\udc68\u200d\ud83d\udc69\u200d\ud83d\udc67 Family",
      "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5\u65e5",
      "Mum & Dad",
      "x y",
      " Family",
      "Family ",
      "\u00a0Family",
      "Family\u3000",
      " aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ",
      "Fam\u2028ily"
    ]
  },
  "we_member_at": [
    {
      "cases": [
        {
          "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "member": true,
          "name": "vera before any signed list: the broker's word",
          "server_sequence": 50
        },
        {
          "account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
          "member": true,
          "name": "somebody else before any signed list",
          "server_sequence": 100
        },
        {
          "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "member": true,
          "name": "boris under revision 1",
          "server_sequence": 150
        },
        {
          "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "member": false,
          "name": "vera under revision 1",
          "server_sequence": 150
        },
        {
          "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "member": true,
          "name": "boris at revision 2's after_sequence",
          "server_sequence": 200
        },
        {
          "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "member": false,
          "name": "boris after revision 2 took him off",
          "server_sequence": 201
        },
        {
          "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "member": true,
          "name": "vera under revision 2",
          "server_sequence": 250
        },
        {
          "account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "member": true,
          "name": "the admin under revision 2",
          "server_sequence": 250
        },
        {
          "account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "member": false,
          "name": "anybody under the empty revision 3",
          "server_sequence": 301
        }
      ],
      "name": "We's lists from revision 1",
      "revisions": [
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 100,
          "archived": false,
          "bot_account_id": null,
          "group_id": "we",
          "issued_at": 1794000005000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
            "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
          ],
          "previous": "",
          "revision": 1,
          "signature": "hopyJ-5mmL-Fj75zeHKEyeBL4PljLkJBGKAzKGfdeTbP5HTRcXNXuNGJzNJnNvyXnlTia5Rlu1O02PokjkR-AA",
          "title": "We"
        },
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 200,
          "archived": false,
          "bot_account_id": null,
          "group_id": "we",
          "issued_at": 1794000065000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
          ],
          "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
          "revision": 2,
          "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
          "title": "We"
        },
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 300,
          "archived": false,
          "bot_account_id": null,
          "group_id": "we",
          "issued_at": 1794000125000,
          "members": [],
          "previous": "68951bc5969967f87024d765ab6b19ac2519589a13ae062a80305310900a4c24",
          "revision": 3,
          "signature": "fNbqL0g2bI3_qjWaM7FXXlwisqmWbhIJbUSH-fcLHLD0YG1sjh7JyaF8gnfnWqeG2GLTuYyKxvGrbJn3qLMxBQ",
          "title": "We"
        }
      ]
    },
    {
      "cases": [
        {
          "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "member": true,
          "name": "a copy older than every known list, judged by the oldest",
          "server_sequence": 150
        },
        {
          "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "member": false,
          "name": "boris, not in the oldest known list",
          "server_sequence": 150
        }
      ],
      "name": "We known from revision 2 on",
      "revisions": [
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 200,
          "archived": false,
          "bot_account_id": null,
          "group_id": "we",
          "issued_at": 1794000065000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
          ],
          "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
          "revision": 2,
          "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
          "title": "We"
        },
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 300,
          "archived": false,
          "bot_account_id": null,
          "group_id": "we",
          "issued_at": 1794000125000,
          "members": [],
          "previous": "68951bc5969967f87024d765ab6b19ac2519589a13ae062a80305310900a4c24",
          "revision": 3,
          "signature": "fNbqL0g2bI3_qjWaM7FXXlwisqmWbhIJbUSH-fcLHLD0YG1sjh7JyaF8gnfnWqeG2GLTuYyKxvGrbJn3qLMxBQ",
          "title": "We"
        }
      ]
    },
    {
      "cases": [
        {
          "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "member": true,
          "name": "vera under the hand-over",
          "server_sequence": 350
        },
        {
          "account_id": "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
          "member": false,
          "name": "vera after the new admin took her off",
          "server_sequence": 401
        },
        {
          "account_id": "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx",
          "member": true,
          "name": "boris after the new admin added him",
          "server_sequence": 401
        }
      ],
      "name": "We handed over",
      "revisions": [
        {
          "admin_account_id": "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV",
          "after_sequence": 200,
          "archived": false,
          "bot_account_id": null,
          "group_id": "we",
          "issued_at": 1794000065000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
          ],
          "previous": "2e1c691a8fdc1fe58e854b55d1d80d17da2e5085b44c799a34590adfc8d6d9ed",
          "revision": 2,
          "signature": "okJOwN25ObltNptpgnlCOgORlruxBkBEr2dyt_mu7ALnlW2xQh1qHcUVTAGWFLFClD8q1qWzVytxaNdIK9XoCQ",
          "title": "We"
        },
        {
          "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
          "after_sequence": 300,
          "archived": false,
          "bot_account_id": null,
          "group_id": "we",
          "issued_at": 1794000095000,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "ZIHsgP4YtE21JoqWnWmj8mQIh9QjMm40XzvF4rVf9V1",
            "eymc39y9VYsgCD6JzH2do9oEQkRQjCZS2dXhoOguNOV"
          ],
          "previous": "68951bc5969967f87024d765ab6b19ac2519589a13ae062a80305310900a4c24",
          "revision": 3,
          "signature": "F0WbTF2YM_nxUR7nARSnAJA0uSxeKPq7x8kvSGQelneHc7uUKthuzHiADg-zfwtEy2CgjUleDyDfBxE8QDptCQ",
          "title": "We"
        },
        {
          "admin_account_id": "QS25WkPw6IJHAzyiskN8LtMqOzRMF0YEVdkpC2rpQjo",
          "after_sequence": 400,
          "archived": false,
          "bot_account_id": null,
          "group_id": "we",
          "issued_at": 1794000095001,
          "members": [
            "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
            "uz3q9RZ29KTnERxpJqYGkHv7R89W1aJpKLQmYXWRLXx"
          ],
          "previous": "5c200688d13df1359b2a64ddc367074f541bf153649f028695b567afb3eff938",
          "revision": 4,
          "signature": "WQiVtnxhY2UP0EnRQYoNYYf4nGnAN6vQ1zePvG0n8WIg2_OsmOzYQPe0-xkkHwZg_i0Ts-aL72CGv94dDfgeCQ",
          "title": "We"
        }
      ]
    },
    {
      "cases": [
        {
          "account_id": "I0o5jTrq9taSGSk1x0xOl18dGwCubItQKwREj6VKnqZ",
          "member": true,
          "name": "anybody: the broker's word",
          "server_sequence": 150
        }
      ],
      "name": "no signed list known",
      "revisions": []
    }
  ]
}
"""#
}
#endif

// MARK: - The order of updates to one message (docs/protocol.md)

#if DEBUG
/// The shared vectors of the order of edits, reactions and stream updates
/// (`Bot/tests/update_order_vectors.json`, written by hand; also run by the bot library's reference
/// implementation and Android) and the one runner both Apple clients use — the Mac's
/// TaoUpdateOrderTests and the iOS self-test. The JSON at the end is a byte-for-byte copy of the
/// file, which `Bot/tests/test_update_order.py` checks.
nonisolated enum TaoUpdateOrderVectors {
    /// Every case `TaoMessageUpdateOrder` gets wrong, as "section: case"; empty when all pass.
    static func failures() -> [String] {
        let vectors: Vectors
        do {
            vectors = try JSONDecoder().decode(Vectors.self, from: Data(json.utf8))
        } catch {
            return ["the update-order vectors do not decode: \(error)"]
        }
        var failures: [String] = []
        if vectors.edits.isEmpty || vectors.reactions.isEmpty || vectors.streams.isEmpty {
            failures.append("a section of the update-order vectors is empty")
        }
        for item in vectors.edits {
            var order = TaoMessageUpdateOrder()
            var text = "original", edited = false
            for update in item.updates {
                let stamp = TaoUpdateStamp(time: update.editedAt, sentAt: update.sentAt, messageID: update.messageID)
                guard order.admitsEdit(stamp.key) else { continue }
                text = update.text
                edited = true
            }
            if text != item.text || edited != item.edited { failures.append("edits: \(item.name)") }
        }
        for item in vectors.reactions {
            var order = TaoMessageUpdateOrder()
            var reactions: [String: Set<String>] = [:]
            for update in item.updates {
                let stamp = TaoUpdateStamp(time: update.reactedAt, sentAt: update.sentAt, messageID: update.messageID)
                let add = update.action != "remove"
                guard order.admitsReaction(reactor: update.reactor, emoji: update.emoji, added: add, key: stamp.key) else { continue }
                var reactors = reactions[update.emoji] ?? []
                if add { reactors.insert(update.reactor) } else { reactors.remove(update.reactor) }
                reactions[update.emoji] = reactors.isEmpty ? nil : reactors
            }
            if reactions != item.reactions.mapValues(Set.init) { failures.append("reactions: \(item.name)") }
        }
        for item in vectors.streams {
            var order = TaoMessageUpdateOrder()
            var text = "", streaming = true
            for update in item.updates {
                if update.state == "done" {
                    guard order.admitDone() else { continue }
                    if let final = update.text { text = final }
                    streaming = false
                } else if let added = order.admitDelta(update.delta ?? "", seq: update.seq, messageID: update.messageID) {
                    text += added
                }
            }
            if text != item.text || streaming != item.streaming { failures.append("streams: \(item.name)") }
        }
        return failures
    }

    private struct Vectors: Decodable {
        var edits: [EditCase]
        var reactions: [ReactionCase]
        var streams: [StreamCase]
    }

    private struct EditCase: Decodable {
        struct Update: Decodable {
            var text: String
            var editedAt: Int?
            var sentAt: Int
            var messageID: String
            enum CodingKeys: String, CodingKey {
                case text
                case editedAt = "edited_at"
                case sentAt = "sent_at"
                case messageID = "message_id"
            }
        }
        var name: String
        var updates: [Update]
        var text: String
        var edited: Bool
    }

    private struct ReactionCase: Decodable {
        struct Update: Decodable {
            var reactor: String
            var emoji: String
            var action: String
            var reactedAt: Int?
            var sentAt: Int
            var messageID: String
            enum CodingKeys: String, CodingKey {
                case reactor
                case emoji
                case action
                case reactedAt = "reacted_at"
                case sentAt = "sent_at"
                case messageID = "message_id"
            }
        }
        var name: String
        var updates: [Update]
        var reactions: [String: [String]]
    }

    private struct StreamCase: Decodable {
        struct Update: Decodable {
            var state: String
            var delta: String?
            var text: String?
            var seq: Int?
            var messageID: String
            enum CodingKeys: String, CodingKey {
                case state
                case delta
                case text
                case seq
                case messageID = "message_id"
            }
        }
        var name: String
        var updates: [Update]
        var text: String
        var streaming: Bool
    }

    static let json = #"""
{
  "about": "docs/protocol.md \"Reactions, Edits, Read Receipts, and Streaming\": the order of updates to one message. An update's key is (t, message_id): t is the payload's edited_at or reacted_at, else the envelope's signed sent_at; message_id is the envelope's transport id; keys compare t first, then message_id byte for byte. An edit applies only above the message's stored key; a reaction keeps, per reactor and emoji, the latest add or remove (a remove is a tombstone). Stream deltas with seq apply in seq order from 1, a repeat (by seq or message_id) is dropped and a gap waits; nothing applies after done, done itself once. Each case starts from a message with text \"original\" (streams: an empty streaming anchor) and applies the updates in the order listed. Run by Bot/tests/test_update_order.py (a reference implementation), the Mac's TaoUpdateOrderTests (an embedded copy) and Android's TaoUpdateOrderTest; written by hand.",
  "edits": [
    {
      "name": "edits in order",
      "updates": [
        {"text": "one", "edited_at": 1000, "sent_at": 1000, "message_id": "e-1"},
        {"text": "two", "edited_at": 2000, "sent_at": 2000, "message_id": "e-2"}
      ],
      "text": "two",
      "edited": true
    },
    {
      "name": "an older edit delivered again does not roll the text back",
      "updates": [
        {"text": "one", "edited_at": 1000, "sent_at": 1000, "message_id": "e-1"},
        {"text": "two", "edited_at": 2000, "sent_at": 2000, "message_id": "e-2"},
        {"text": "one", "edited_at": 1000, "sent_at": 1000, "message_id": "e-1"}
      ],
      "text": "two",
      "edited": true
    },
    {
      "name": "edits out of order: the newest wins",
      "updates": [
        {"text": "two", "edited_at": 2000, "sent_at": 2000, "message_id": "e-2"},
        {"text": "one", "edited_at": 1000, "sent_at": 1000, "message_id": "e-1"}
      ],
      "text": "two",
      "edited": true
    },
    {
      "name": "the same time: the bigger transport id wins, whatever arrives last",
      "updates": [
        {"text": "from b", "edited_at": 1000, "sent_at": 1000, "message_id": "b"},
        {"text": "from a", "edited_at": 1000, "sent_at": 1000, "message_id": "a"}
      ],
      "text": "from b",
      "edited": true
    },
    {
      "name": "the same key again is nothing",
      "updates": [
        {"text": "one", "edited_at": 1000, "sent_at": 1000, "message_id": "e-1"},
        {"text": "forged twin", "edited_at": 1000, "sent_at": 1000, "message_id": "e-1"}
      ],
      "text": "one",
      "edited": true
    },
    {
      "name": "edited_at decides, not the envelope's sent_at",
      "updates": [
        {"text": "later edit", "edited_at": 3000, "sent_at": 1000, "message_id": "e-1"},
        {"text": "earlier edit", "edited_at": 2000, "sent_at": 9000, "message_id": "e-2"}
      ],
      "text": "later edit",
      "edited": true
    },
    {
      "name": "an older sender without edited_at: sent_at stands in",
      "updates": [
        {"text": "two", "edited_at": null, "sent_at": 2000, "message_id": "e-2"},
        {"text": "one", "edited_at": null, "sent_at": 1000, "message_id": "e-1"}
      ],
      "text": "two",
      "edited": true
    },
    {
      "name": "no update: the message stays as sent",
      "updates": [],
      "text": "original",
      "edited": false
    }
  ],
  "reactions": [
    {
      "name": "add, then remove",
      "updates": [
        {"reactor": "anna", "emoji": "👍", "action": "add", "reacted_at": 1000, "sent_at": 1000, "message_id": "r-1"},
        {"reactor": "anna", "emoji": "👍", "action": "remove", "reacted_at": 2000, "sent_at": 2000, "message_id": "r-2"}
      ],
      "reactions": {}
    },
    {
      "name": "a replayed add after the remove changes nothing (the remove is a tombstone)",
      "updates": [
        {"reactor": "anna", "emoji": "👍", "action": "add", "reacted_at": 1000, "sent_at": 1000, "message_id": "r-1"},
        {"reactor": "anna", "emoji": "👍", "action": "remove", "reacted_at": 2000, "sent_at": 2000, "message_id": "r-2"},
        {"reactor": "anna", "emoji": "👍", "action": "add", "reacted_at": 1000, "sent_at": 1000, "message_id": "r-1"}
      ],
      "reactions": {}
    },
    {
      "name": "a remove that comes before its add",
      "updates": [
        {"reactor": "anna", "emoji": "👍", "action": "remove", "reacted_at": 2000, "sent_at": 2000, "message_id": "r-2"},
        {"reactor": "anna", "emoji": "👍", "action": "add", "reacted_at": 1000, "sent_at": 1000, "message_id": "r-1"}
      ],
      "reactions": {}
    },
    {
      "name": "add again later",
      "updates": [
        {"reactor": "anna", "emoji": "👍", "action": "add", "reacted_at": 1000, "sent_at": 1000, "message_id": "r-1"},
        {"reactor": "anna", "emoji": "👍", "action": "remove", "reacted_at": 2000, "sent_at": 2000, "message_id": "r-2"},
        {"reactor": "anna", "emoji": "👍", "action": "add", "reacted_at": 3000, "sent_at": 3000, "message_id": "r-3"}
      ],
      "reactions": {"👍": ["anna"]}
    },
    {
      "name": "each reactor and each emoji apart",
      "updates": [
        {"reactor": "anna", "emoji": "👍", "action": "add", "reacted_at": 1000, "sent_at": 1000, "message_id": "r-1"},
        {"reactor": "boris", "emoji": "👍", "action": "add", "reacted_at": 1500, "sent_at": 1500, "message_id": "r-2"},
        {"reactor": "anna", "emoji": "🎉", "action": "add", "reacted_at": 1200, "sent_at": 1200, "message_id": "r-3"},
        {"reactor": "boris", "emoji": "👍", "action": "remove", "reacted_at": 1400, "sent_at": 1400, "message_id": "r-4"},
        {"reactor": "anna", "emoji": "🎉", "action": "remove", "reacted_at": 1300, "sent_at": 1300, "message_id": "r-5"}
      ],
      "reactions": {"👍": ["anna", "boris"]}
    },
    {
      "name": "the same time: the bigger transport id wins",
      "updates": [
        {"reactor": "anna", "emoji": "👍", "action": "remove", "reacted_at": 1000, "sent_at": 1000, "message_id": "b"},
        {"reactor": "anna", "emoji": "👍", "action": "add", "reacted_at": 1000, "sent_at": 1000, "message_id": "a"}
      ],
      "reactions": {}
    },
    {
      "name": "an older sender without reacted_at: sent_at stands in",
      "updates": [
        {"reactor": "anna", "emoji": "👍", "action": "add", "reacted_at": null, "sent_at": 3000, "message_id": "r-3"},
        {"reactor": "anna", "emoji": "👍", "action": "remove", "reacted_at": null, "sent_at": 2000, "message_id": "r-2"}
      ],
      "reactions": {"👍": ["anna"]}
    }
  ],
  "streams": [
    {
      "name": "numbered deltas in order, then done",
      "updates": [
        {"state": "append", "delta": "Hel", "seq": 1, "message_id": "s-1"},
        {"state": "append", "delta": "lo", "seq": 2, "message_id": "s-2"},
        {"state": "done", "text": "Hello", "message_id": "s-3"}
      ],
      "text": "Hello",
      "streaming": false
    },
    {
      "name": "a repeated delta is dropped",
      "updates": [
        {"state": "append", "delta": "Hel", "seq": 1, "message_id": "s-1"},
        {"state": "append", "delta": "Hel", "seq": 1, "message_id": "s-1"},
        {"state": "append", "delta": "lo", "seq": 2, "message_id": "s-2"}
      ],
      "text": "Hello",
      "streaming": true
    },
    {
      "name": "the same seq under another transport id is still a repeat",
      "updates": [
        {"state": "append", "delta": "Hel", "seq": 1, "message_id": "s-1"},
        {"state": "append", "delta": "XX", "seq": 1, "message_id": "s-9"}
      ],
      "text": "Hel",
      "streaming": true
    },
    {
      "name": "a gap waits for the missing delta",
      "updates": [
        {"state": "append", "delta": "A", "seq": 1, "message_id": "s-1"},
        {"state": "append", "delta": "C", "seq": 3, "message_id": "s-3"},
        {"state": "append", "delta": "D", "seq": 4, "message_id": "s-4"}
      ],
      "text": "A",
      "streaming": true
    },
    {
      "name": "the missing delta arrives and the waiting ones follow",
      "updates": [
        {"state": "append", "delta": "A", "seq": 1, "message_id": "s-1"},
        {"state": "append", "delta": "C", "seq": 3, "message_id": "s-3"},
        {"state": "append", "delta": "B", "seq": 2, "message_id": "s-2"},
        {"state": "append", "delta": "D", "seq": 4, "message_id": "s-4"}
      ],
      "text": "ABCD",
      "streaming": true
    },
    {
      "name": "done fills the gap with the whole text",
      "updates": [
        {"state": "append", "delta": "A", "seq": 1, "message_id": "s-1"},
        {"state": "append", "delta": "C", "seq": 3, "message_id": "s-3"},
        {"state": "done", "text": "ABC", "message_id": "s-4"}
      ],
      "text": "ABC",
      "streaming": false
    },
    {
      "name": "nothing after done",
      "updates": [
        {"state": "append", "delta": "Hi", "seq": 1, "message_id": "s-1"},
        {"state": "done", "text": "Hi", "message_id": "s-2"},
        {"state": "append", "delta": " again", "seq": 2, "message_id": "s-3"},
        {"state": "append", "delta": " and again", "message_id": "s-4"},
        {"state": "done", "text": "Something else", "message_id": "s-5"}
      ],
      "text": "Hi",
      "streaming": false
    },
    {
      "name": "a replayed done changes nothing",
      "updates": [
        {"state": "done", "text": "Final", "message_id": "s-2"},
        {"state": "done", "text": "Final", "message_id": "s-2"}
      ],
      "text": "Final",
      "streaming": false
    },
    {
      "name": "an older sender's deltas without seq go by arrival, a repeat by transport id dropped",
      "updates": [
        {"state": "append", "delta": "Hel", "message_id": "s-1"},
        {"state": "append", "delta": "lo", "message_id": "s-2"},
        {"state": "append", "delta": "lo", "message_id": "s-2"}
      ],
      "text": "Hello",
      "streaming": true
    },
    {
      "name": "done without text keeps what was streamed",
      "updates": [
        {"state": "append", "delta": "Hey", "seq": 1, "message_id": "s-1"},
        {"state": "done", "message_id": "s-2"}
      ],
      "text": "Hey",
      "streaming": false
    }
  ]
}
"""#
}
/// docs/protocol.md "Account transfer v2": the shared vectors (`Bot/tests/transfer_v2_vectors.json`,
/// written by `Bot/tests/make_transfer_v2_vectors.py`; also run by tao-core and the bot library) and the
/// one runner both Apple clients use — the Mac's TaoTransferV2Tests and the iOS self-test. The JSON at
/// the end is a byte-for-byte copy of the file, which TaoTransferV2Tests checks.
nonisolated enum TaoTransferV2Vectors {
    struct LinkCase: Decodable { var link: String; var why: String }
    struct Links: Decodable { var valid: [LinkCase]; var invalid: [LinkCase] }
    struct BadProof: Decodable { var public_key: String; var label: String; var proof: String; var why: String }
    struct BadSealed: Decodable { var transfer_id: String; var sealed: String; var why: String }
    struct Vectors: Decodable {
        var server: String; var transfer_id: String; var secret: String
        var offer_private_key: String; var offer_public_key: String
        var join_private_key: String; var join_public_key: String
        var link: String; var label: String; var join_canon: String; var proof: String
        var fetch_token: String; var fetch_token_hash: String; var shared_secret: String
        var code: String; var payload_key: String; var nonce: String; var aad: String
        var plaintext: String; var sealed: String; var check_at: Int
        var links: Links; var bad_proofs: [BadProof]; var bad_sealed: [BadSealed]
    }

    static func decoded() throws -> Vectors { try JSONDecoder().decode(Vectors.self, from: Data(json.utf8)) }

    /// Every case the transfer v2 code gets wrong; empty when all pass.
    static func failures() -> [String] {
        do {
            return try check(decoded())
        } catch {
            return ["the transfer v2 vectors do not hold: \(error)"]
        }
    }

    private static func check(_ v: Vectors) throws -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ name: String) { if !condition { failures.append(name) } }
        let secret = try Data(base64URL: v.secret)
        let offer = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64URL: v.offer_private_key))
        let join = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64URL: v.join_private_key))
        let offerPublic = offer.publicKey.rawRepresentation, joinPublic = join.publicKey.rawRepresentation
        expect(offerPublic.base64URLString() == v.offer_public_key, "offer public key")
        expect(joinPublic.base64URLString() == v.join_public_key, "join public key")

        let link = TaoTransferV2.Link(server: v.server, transferID: v.transfer_id, secret: secret, offerPublicKey: offerPublic)
        expect(link.url == v.link, "the link as written")
        for item in v.links.valid { expect(TaoTransferV2.Link.parse(item.link) == link, "valid link: \(item.why)") }
        for item in v.links.invalid { expect(TaoTransferV2.Link.parse(item.link) == nil, "invalid link: \(item.why)") }

        expect(TaoTransferV2.joinCanon(transferID: v.transfer_id, publicKey: v.join_public_key, label: v.label) == v.join_canon, "join canon")
        expect(TaoTransferV2.proof(secret: secret, transferID: v.transfer_id, publicKey: v.join_public_key, label: v.label) == v.proof, "proof")
        expect(TaoTransferV2.proofHolds(v.proof, secret: secret, transferID: v.transfer_id, publicKey: v.join_public_key, label: v.label), "proof holds")
        for item in v.bad_proofs {
            expect(!TaoTransferV2.proofHolds(item.proof, secret: secret, transferID: v.transfer_id, publicKey: item.public_key, label: item.label),
                   "bad proof: \(item.why)")
        }
        expect(TaoTransferV2.fetchTokenHash(v.fetch_token) == v.fetch_token_hash, "fetch token hash")

        let sharedA = try TaoTransferV2.sharedSecret(privateKey: offer, publicKey: joinPublic)
        let sharedN = try TaoTransferV2.sharedSecret(privateKey: join, publicKey: offerPublic)
        expect(sharedA == sharedN && sharedA.base64URLString() == v.shared_secret, "shared secret")
        expect(TaoTransferV2.code(shared: sharedA, secret: secret, offerPublicKey: offerPublic, joinPublicKey: joinPublic) == v.code, "code")
        let key = TaoTransferV2.payloadKey(shared: sharedN, secret: secret, offerPublicKey: offerPublic, joinPublicKey: joinPublic)
        expect(key.withUnsafeBytes { Data($0) }.base64URLString() == v.payload_key, "payload key")
        expect(String(decoding: TaoTransferV2.aad(transferID: v.transfer_id), as: UTF8.self) == v.aad, "aad")

        let plaintext = try Data(base64URL: v.plaintext)
        expect(try TaoTransferV2.seal(plaintext, key: key, transferID: v.transfer_id, nonce: Data(base64URL: v.nonce)) == v.sealed, "sealed")
        expect((try? TaoTransferV2.open(v.sealed, key: key, transferID: v.transfer_id)) == plaintext, "opens")
        for item in v.bad_sealed {
            expect((try? TaoTransferV2.open(item.sealed, key: key, transferID: item.transfer_id)) == nil, "bad sealed: \(item.why)")
        }

        let payload = try TaoTransferV2.importablePayload(plaintext, link: link)
        let imported = try TaoAccount.importTransferPayload(payload, now: Date(timeIntervalSince1970: TimeInterval(v.check_at)))
        expect(imported.serverURL == v.server, "the payload's server")
        var elsewhere = link
        elsewhere.server = "https://other.example.org"
        expect((try? TaoTransferV2.importablePayload(plaintext, link: elsewhere)) == nil, "a payload from another server than the link's")
        return failures
    }

    static let json = #"""
{
  "derivation": "docs/protocol.md \"Account transfer v2\". X25519 private keys are raw 32-byte scalars (seed(s) = bytes (s+i) mod 256); base64url without padding everywhere. open `sealed` with the join key and read the payload at check_at as a transfer payload",
  "server": "https://chat.example.org",
  "transfer_id": "dHJhbnNmZXItaWQtMDE",
  "secret": "oKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr8",
  "offer_private_key": "QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8",
  "offer_public_key": "eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo",
  "join_private_key": "YGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn8",
  "join_public_key": "Z13VdO13iTELPS52gfN5C0ZsdzsVIf7PNld5WDcepS8",
  "link": "taos://link-device?v=2&server=https%3A%2F%2Fchat.example.org&t=dHJhbnNmZXItaWQtMDE&s=oKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr8&k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo",
  "label": "MacBook Алисы",
  "join_canon": "tao-silence:transfer-join:v2\ntransfer-id:dHJhbnNmZXItaWQtMDE\npublic-key:Z13VdO13iTELPS52gfN5C0ZsdzsVIf7PNld5WDcepS8\nlabel:MacBook Алисы",
  "proof": "BE6pdMcVH0vLEkFe_LkcARA_QJfFfqNTdGvijabb8gg",
  "fetch_token": "wMHCw8TFxsfIycrLzM3Oz9DR0tPU1dbX2Nna29zd3t8",
  "fetch_token_hash": "81171c18266142622b330b901decbf2c78270252338bc9e10634d84ea84650f5",
  "shared_secret": "1vuTlRGyOBvIWZtLjtxZaIKUUN_XqHrr54pwPNBM1U4",
  "code": "090718",
  "payload_key": "GXpR7DAlpw8V8I0vuqRCNVsNXuH-uEj7sqbYSC285TQ",
  "nonce": "4OHi4-Tl5ufo6err",
  "aad": "tao-silence:transfer:v2\ntransfer-id:dHJhbnNmZXItaWQtMDE",
  "plaintext": "eyJhY2NvdW50Ijp7ImVuY3J5cHRpb25fcHJpdmF0ZV9rZXkiOiJaV1puYUdscWEyeHRibTl3Y1hKemRIVjJkM2g1ZW50OGZYNV9nSUdDZzRRIiwic2lnbmluZ19wcml2YXRlX2tleSI6IkFRSURCQVVHQndnSkNnc01EUTRQRUJFU0V4UVZGaGNZR1JvYkhCMGVIeUEiLCJ2ZXJzaW9uIjoidjEifSwiYWNjb3VudF9pZCI6Ik83TWp4ZzNzRUNtQ2hQM1JCeUxOSjdrVDhRbGdJZ096WWpScXcxZmFUTVciLCJjcmVhdGVkX2F0IjoxNzkzMDAwMDAwLCJkZXZpY2VfaWQiOiJhbGljZS1uZXctcGhvbmUiLCJraW5kIjoidGFvLWFjY291bnQtdHJhbnNmZXIiLCJsYWJlbCI6IkFsaWNlJ3MgaVBob25lIiwic2VydmVyX3VybCI6Imh0dHBzOi8vY2hhdC5leGFtcGxlLm9yZyIsInZlcnNpb24iOiJ2MSJ9",
  "sealed": "4OHi4-Tl5ufo6erre0TOKou7U1oqvOfXm1_RT-pkqcAaF_gYJ5fmKfAyewYLA-46BICSGu-CC7SY01nYIdmWuDjEMDRVB1ZTnu9MOKXtP4BrSl9jAXoGEglEfqZNpRa7uA3wpOCgHrL3DLyrfYLPhvLcfLg4RAtFI5NnJU8wwnjpBXjMwYQ0uKLkAudiKpvFKcBWZIYrAxJ3pKbksZq_g-x1YajvgYCYS66fR9BRcqwAbi1skt5HmRMjm1tJ8QXhi1OHqhJ13JQTRQy9ND4DwmtFFxYEj0qGGywF0llCDgMjPebiyPDjCTztZr1f9iKPK-sHtG_fdLraaZEnZoAcIVggdUvKJolz5Rw0u2TEN13J9QWjgEoAYQz9AX62T7LMmqnuWPfd96JYwrUDDCjC8OtkIRZkPIBJEkFx72Az1cdcelyZa1FfJ-DCeawTRhp4-B23t7gM6zHyQ8jiU2OBcGZdd-mslkJoU86erKglo0mdkubtBbAyolI8_HrTY8IKBh2K3njILScnyvACTNXZ1X6SoV9mRxlB7xvVH5sK2wTC8Q",
  "check_at": 1793000000,
  "links": {
    "valid": [
      {
        "link": "taos://link-device?v=2&server=https%3A%2F%2Fchat.example.org&t=dHJhbnNmZXItaWQtMDE&s=oKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr8&k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo",
        "why": "as written"
      },
      {
        "link": "taos://link-device?k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo&s=oKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr8&t=dHJhbnNmZXItaWQtMDE&server=https://chat.example.org&v=2&x=ignored",
        "why": "another order, the server not percent-encoded, an unknown parameter"
      }
    ],
    "invalid": [
      {
        "link": "taos://link-device?v=1&server=https%3A%2F%2Fchat.example.org&t=dHJhbnNmZXItaWQtMDE&s=oKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr8&k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo",
        "why": "not version 2"
      },
      {
        "link": "taos://link-device?server=https%3A%2F%2Fchat.example.org&t=dHJhbnNmZXItaWQtMDE&s=oKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr8&k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo",
        "why": "no version"
      },
      {
        "link": "taos://link-device?v=2&server=https%3A%2F%2Fchat.example.org&t=dHJhbnNmZXItaWQtMDE&k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo",
        "why": "no secret"
      },
      {
        "link": "taos://link-device?v=2&server=https%3A%2F%2Fchat.example.org&t=dHJhbnNmZXItaWQtMDE&s=oKGio6SlpqeoqaqrrK2urw&k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo",
        "why": "the secret is not 32 bytes"
      },
      {
        "link": "taos://link-device?v=2&server=https%3A%2F%2Fchat.example.org&t=dHJhbnNmZXItaWQtMDE&s=oKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr8&k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpQ",
        "why": "the offer key is not 32 bytes"
      },
      {
        "link": "taos://link-device?v=2&server=https%3A%2F%2Fchat.example.org&t=&s=oKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr8&k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo",
        "why": "an empty transfer id"
      },
      {
        "link": "taos://link-device?v=2&server=https%3A%2F%2Fchat.example.org&t=has+space&s=oKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr8&k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo",
        "why": "the transfer id is not base64url"
      },
      {
        "link": "taos://link-device?v=2&t=dHJhbnNmZXItaWQtMDE&s=oKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr8&k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo",
        "why": "no server"
      },
      {
        "link": "taos://link-device?v=2&server=https%3A%2F%2Fchat.example.org%2Ftaos&t=dHJhbnNmZXItaWQtMDE&s=oKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr8&k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo",
        "why": "the server has a path"
      },
      {
        "link": "taos://link-device?v=2&server=http%3A%2F%2Fchat.example.org&t=dHJhbnNmZXItaWQtMDE&s=oKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr8&k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo",
        "why": "http:// on a host that is not local"
      },
      {
        "link": "taos://transfer-account?v=2&server=https%3A%2F%2Fchat.example.org&t=dHJhbnNmZXItaWQtMDE&s=oKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr8&k=eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo",
        "why": "another link"
      }
    ]
  },
  "bad_proofs": [
    {
      "public_key": "Z13VdO13iTELPS52gfN5C0ZsdzsVIf7PNld5WDcepS8",
      "label": "MacBook",
      "proof": "BE6pdMcVH0vLEkFe_LkcARA_QJfFfqNTdGvijabb8gg",
      "why": "the label was changed on the way"
    },
    {
      "public_key": "ST6C_HRGSlkmiBdiPSBTxeuOLMSpiLT-4XnsawENUx0",
      "label": "MacBook Алисы",
      "proof": "BE6pdMcVH0vLEkFe_LkcARA_QJfFfqNTdGvijabb8gg",
      "why": "the public key was swapped on the way"
    },
    {
      "public_key": "Z13VdO13iTELPS52gfN5C0ZsdzsVIf7PNld5WDcepS8",
      "label": "MacBook Алисы",
      "proof": "w_3lRUY6rWc4EkkY_mps5HwmAg1Fa7rWxR1HCcc6s9s",
      "why": "made without the secret"
    }
  ],
  "bad_sealed": [
    {
      "transfer_id": "dHJhbnNmZXItaWQtMDE",
      "sealed": "4OHi4-Tl5ufo6erre0TOKou7U1oqvOfXm1_RT-pkqcAaF_gYJ5fmKfAyewYLA-46BICSGu-CC7SY01nYIdmWuDjEMDRVB1ZTnu9MOKXtP4BrSl9jAXoGEglEfqZNpRa7uA3wpOCgHrL3DLyrfYLPhvLcfLg4RAtFI5NnJU8wwnjpBXjMwYQ0uKLkAudiKpvFKcBWZIYrAxJ3pKbksZq_g-x1YajvgYCYS66fR9BRcqwAbi1skt5HmRMjm1tJ8QXhi1OHqhJ13JQTRQy9ND4DwmtFFxYEj0qGGywF0llCDgMjPebiyPDjCTztZr1f9iKPK-sHtG_fdLraaZEnZoAcIVggdUvKJolz5Rw0u2TEN13J9QWjgEoAYQz9AX62T7LMmqnuWPfd96JYwrUDDCjC8OtkIRZkPIBJEkFx72Az1cdcelyZa1FfJ-DCeawTRhp4-B23t7gM6zHyQ8jiU2OBcGZdd-mslkJoU86erKglo0mdkubtBbAyolI8_HrTY8IKBh2K3njILScnyvACTNXZ1X6SoV9mRxlB7xvVH5sK2wTC8A",
      "why": "one bit changed"
    },
    {
      "transfer_id": "b3RoZXItdHJhbnNmZXI",
      "sealed": "4OHi4-Tl5ufo6erre0TOKou7U1oqvOfXm1_RT-pkqcAaF_gYJ5fmKfAyewYLA-46BICSGu-CC7SY01nYIdmWuDjEMDRVB1ZTnu9MOKXtP4BrSl9jAXoGEglEfqZNpRa7uA3wpOCgHrL3DLyrfYLPhvLcfLg4RAtFI5NnJU8wwnjpBXjMwYQ0uKLkAudiKpvFKcBWZIYrAxJ3pKbksZq_g-x1YajvgYCYS66fR9BRcqwAbi1skt5HmRMjm1tJ8QXhi1OHqhJ13JQTRQy9ND4DwmtFFxYEj0qGGywF0llCDgMjPebiyPDjCTztZr1f9iKPK-sHtG_fdLraaZEnZoAcIVggdUvKJolz5Rw0u2TEN13J9QWjgEoAYQz9AX62T7LMmqnuWPfd96JYwrUDDCjC8OtkIRZkPIBJEkFx72Az1cdcelyZa1FfJ-DCeawTRhp4-B23t7gM6zHyQ8jiU2OBcGZdd-mslkJoU86erKglo0mdkubtBbAyolI8_HrTY8IKBh2K3njILScnyvACTNXZ1X6SoV9mRxlB7xvVH5sK2wTC8Q",
      "why": "another transfer's id in the AAD"
    },
    {
      "transfer_id": "dHJhbnNmZXItaWQtMDE",
      "sealed": "4OHi4-Tl5ufo6errjcDl8ldstrWnWa-V3BAawjSFSVKQQXd1Ra224F4IaUfEIzHo-ftYt8Pj6oB5ddcLUuernKZ5LX382FOiWyfCKZcbEbqba6Xl2y9sOyLAhiAScdjbA-gfG0elFvT2zBSLsO4qkjadRNgJ3_EZO8wPo3q9Buw6I1L1EzGAwXuCWdf0iTnVCVHzb0evfClcN018ZiDwuk5Gu7pbPqdKTfEpL_v9Y_eLh_Am5ErGuYlySyVpx9tEROw63uD_k7DEzYu1Opxo9AKiAevviy6IdZqxjal3Qpy7glhrJSckuzb0J-LszxudiLrdHgirx7bSbcYS3vKzuNYYrxASoEQioAIsJ6tnTqJo2j-GvIV6SL8rCF9Wj-YqwrjZufg_PunY7EK6PJO3dDZLbTc5XU0Ppq1oMZCrlvB4PiA4b2fnJoZkLLXp2YfTB2XocRod9Prpjo5VbcmqIHKEKn89HktdEFD974VgX6x6_mUUvvmMGnfPb1drWzMbRtzSOGUUYZuvxx9a26qn19eWIpMi0T9n2r6j9E0HeXSXVQ",
      "why": "sealed to another join key"
    },
    {
      "transfer_id": "dHJhbnNmZXItaWQtMDE",
      "sealed": "4OHi4-Tl5uc",
      "why": "shorter than a nonce and a tag"
    }
  ]
}
"""#
}
#endif
