//
//  TaoGroupTests.swift
//  TaoSTests
//
//  docs/group-chats.md §6.1: the group code on the shared vectors (`Bot/tests/group_vectors.json`,
//  embedded as `TaoGroupVectors`; also run by the bot library, tao-core and the iOS self-test) — the
//  canon, signing and checking, what a device does with a document, the effective membership, the
//  route of a copy, the author at the time of the copy, who a copy is sealed for and the bot's
//  history package — and that the embedded copy is the bot library's file.
//

import Foundation
import Testing
@testable import TaoS

struct TaoGroupTests {
    @Test func theSharedVectorsPass() {
        let failures = TaoGroupVectors.failures()
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
    }

    @Test func theEmbeddedVectorsAreTheBotLibrarys() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = try String(contentsOf: repository.appendingPathComponent("Bot/tests/group_vectors.json"), encoding: .utf8)
        #expect(TaoGroupVectors.json + "\n" == file, "run Bot/tests/make_group_vectors.py")
    }

    @Test func anAdminSignsAGroupItsMembersCheck() throws {
        let admin = TaoAccount.generate(), anna = TaoAccount.generate()
        let groupID = TaoGroups.newGroupID()
        #expect(TaoGroups.isGroupID(groupID))
        let first = try admin.signGroupDocument(TaoGroupDocument(
            groupID: groupID, revision: 1, previous: "", adminAccountID: admin.accountID, title: "Family",
            archived: false, members: [anna.accountID, admin.accountID, anna.accountID], botAccountID: nil,
            issuedAt: 1_794_000_000_000
        ))
        #expect(first.members == [admin.accountID, anna.accountID].sorted(by: TaoGroups.precedes))
        #expect(TaoGroups.decision(for: first, adminSigningPublicKey: admin.signingPublicKey, applied: nil,
                                   serverAdminAccountID: nil) == .apply)

        var next = first
        next.revision = 2
        next.previous = TaoGroups.documentHash(first)
        next.title = "Семья"
        next = try admin.signGroupDocument(next)
        #expect(TaoGroups.decision(for: next, adminSigningPublicKey: admin.signingPublicKey, applied: first,
                                   serverAdminAccountID: admin.accountID) == .apply)
        #expect(TaoGroups.decision(for: first, adminSigningPublicKey: admin.signingPublicKey, applied: next,
                                   serverAdminAccountID: admin.accountID) == .rollback)

        // Anna can neither sign the group nor leave somebody else.
        #expect(throws: TaoGroupSigningError.notTheAdmin) { try anna.signGroupDocument(next) }
        let leave = try anna.signGroupLeave(groupID: groupID, revision: 2, issuedAt: 1_794_000_100_000)
        #expect(TaoGroups.verifyLeave(groupID: groupID, leave, signingPublicKey: anna.signingPublicKey))
        #expect(!TaoGroups.verifyLeave(groupID: groupID, leave, signingPublicKey: admin.signingPublicKey))
        let membership = TaoGroups.effectiveMembership(next, leaves: [leave])
        #expect(membership.members == [admin.accountID])
        #expect(TaoGroups.recipients(membership, ownAccountID: anna.accountID, sealForBot: false).isEmpty)
    }

    @Test func documentsTravelAsTheirJSON() throws {
        let document = TaoGroupDocument(
            groupID: "grp_" + String(repeating: "a", count: 22), revision: 1, previous: "", adminAccountID: "admin",
            title: "Family", archived: false, members: ["anna"], botAccountID: nil, issuedAt: 1, signature: "sig"
        )
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(document)) as? [String: Any]
        #expect(object?["bot_account_id"] is NSNull)
        #expect(object?["previous"] as? String == "")
        let wire = #"{"group_id":"grp_aaaaaaaaaaaaaaaaaaaaaa","revision":1,"previous":null,"admin_account_id":"admin","title":"Family","archived":false,"members":["anna"],"bot_account_id":"","issued_at":1,"signature":"sig"}"#
        #expect(try JSONDecoder().decode(TaoGroupDocument.self, from: Data(wire.utf8)) == document)
    }

    @Test func weRoutesThroughTheSharedChatRoute() {
        let group = "grp_" + String(repeating: "Z", count: 22)
        #expect(TaoChatRoute.of(envelopeChatID: group, payloadChat: group) == .group(group))
        #expect(TaoChatRoute.of(envelopeChatID: "", payloadChat: nil) == .direct)
        #expect(TaoWe.route(envelopeChatID: "", payloadChat: nil) == .direct)
        #expect(TaoWe.route(envelopeChatID: "we", payloadChat: "we") == .we)
        // Until the clients have groups, a group's copy is dropped as before.
        #expect(TaoWe.route(envelopeChatID: group, payloadChat: group) == .drop)
        // The markers agree byte for byte: a look-alike (KELVIN SIGN for K) is not the same chat.
        let lookAlike = "grp_" + String(repeating: "Z", count: 21) + "\u{212A}"
        #expect(TaoChatRoute.of(envelopeChatID: "grp_" + String(repeating: "Z", count: 21) + "K", payloadChat: lookAlike) == .drop)
    }
}
