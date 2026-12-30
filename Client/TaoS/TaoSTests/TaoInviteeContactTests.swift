//
//  TaoInviteeContactTests.swift
//  TaoSTests
//
//  docs/client.md "Registration by invitation", "The inviter is already a contact" (docs/protocol.md
//  "The invitation's creator", schema 47): the broker makes the invitation's creator and the new
//  account each other's contacts at registration. The creator's client pulls the roster on
//  `account.joined`; a contact's stand-in name ("Contact 3fA9xQ...7LmP2z") never becomes the
//  account's override and gives way to a real name; and the inviter alone does not make an account
//  one "with chats" that an invitation link must not move. The iOS twins are the self-test's
//  `onboarding-after-invite` and `roster-placeholder-names`.
//

import Foundation
import Testing
@testable import TaoS

struct TaoPlaceholderNameTests {
    private static let id = "3fA9xQabcdefghijklmnopqrstuvwxyz0123457LmP2z"

    @Test func standInsAreRecognised() {
        let id = Self.id
        #expect(TaoPlaceholderName.contact(id) == "Contact 3fA9xQ...7LmP2z")
        #expect(TaoPlaceholderName.isPlaceholder("Contact 3fA9xQ...7LmP2z", accountID: id))
        #expect(TaoPlaceholderName.isPlaceholder(" Bot 3fA9xQ...7LmP2z ", accountID: id))
        // Android's stand-in: "Contact " and the id's first eight.
        #expect(TaoPlaceholderName.isPlaceholder("Contact 3fA9xQab", accountID: id))
        #expect(TaoPlaceholderName.isPlaceholder("", accountID: id))
        #expect(TaoPlaceholderName.isPlaceholder(nil, accountID: id))
        #expect(!TaoPlaceholderName.isPlaceholder("Grandpa", accountID: id))
        // Another account's stand-in is a name somebody typed here.
        #expect(!TaoPlaceholderName.isPlaceholder("Contact 3fA9xQ...7LmP2z", accountID: "another-account-id-0000000000"))
        #expect(TaoPlaceholderName.override("Contact 3fA9xQ...7LmP2z", accountID: id) == nil)
        #expect(TaoPlaceholderName.override(" Grandpa ", accountID: id) == "Grandpa")
    }

    @Test func aRealNameWinsOverAStandInOverride() throws {
        let stand = TaoPlaceholderName.contact(Self.id)
        let stale = try roster(Self.id, ["display_name": stand, "roster_display_name": stand, "profile_display_name": "Robert"])
        #expect(stale.hasPlaceholderOverride)
        #expect(stale.shownDisplayName == "Robert")
        // A typed override still wins over the profile name.
        let typed = try roster(Self.id, ["display_name": "Grandpa", "roster_display_name": "Grandpa", "profile_display_name": "Robert"])
        #expect(!typed.hasPlaceholderOverride)
        #expect(typed.shownDisplayName == "Grandpa")
        // A nameless newcomer shows the stand-in, unless this device already learned a name (an IAM).
        let nameless = try roster(Self.id, [:])
        #expect(nameless.shownDisplayName == stand)
        #expect(nameless.shownDisplayName(keeping: "Bob") == "Bob")
        #expect(nameless.shownDisplayName(keeping: stand) == stand)
        #expect(stale.shownDisplayName(keeping: "Bob") == "Robert")
        // An older broker sends only `display_name`.
        #expect(try roster(Self.id, ["display_name": "Anna"]).shownDisplayName == "Anna")
    }

    @Test func thePushSkipsWhatThePullListedAndNeverSendsAStandIn() throws {
        let listed = "ListedAccount000000000000000000000000000001"
        let staleOverride = "StaleOverride00000000000000000000000000001"
        let removed = "RemovedAccount0000000000000000000000000001"
        let local = "LocalOnlyAccount00000000000000000000000001"
        let nameless = "NamelessLocal000000000000000000000000000001"
        let stand = TaoPlaceholderName.contact(staleOverride)
        let pull = TaoRosterPull(RosterResponsePayload(
            contacts: [
                try roster(listed, [:]),
                try roster(staleOverride, ["display_name": stand, "roster_display_name": stand]),
            ],
            removed: [try JSONDecoder().decode(RosterRemovalPayload.self, from: Data(#"{"account_id":"\#(removed)","removed_at":1}"#.utf8))]
        ))
        let pushes = pull.pushes(for: [
            (listed, TaoPlaceholderName.contact(listed)),
            (staleOverride, stand),
            (removed, "Gone"),
            (local, "Bob"),
            (nameless, TaoPlaceholderName.contact(nameless)),
        ])
        #expect(pushes == [
            TaoRosterPull.Push(accountID: staleOverride, displayNameOverride: nil),
            TaoRosterPull.Push(accountID: local, displayNameOverride: "Bob"),
            TaoRosterPull.Push(accountID: nameless, displayNameOverride: nil),
        ])
    }

    @Test func onlyAccountJoinedAsksForARosterPull() {
        func message(_ code: String, _ params: [String: TaoJSONValue] = [:]) -> TaoSystemMessage {
            TaoSystemMessage(id: 1, code: code, severity: "info", params: params, text: "", createdAtMs: 1)
        }
        #expect(message("account.joined", ["account_id": .string("x"), "contact_added": .bool(true)]).asksForRosterPull)
        // Without the flag (an invitation of another admin) a pull costs nothing and finds nothing new.
        #expect(message("account.joined", ["account_id": .string("x")]).asksForRosterPull)
        #expect(!message("device.added").asksForRosterPull)
        #expect(!message("announcement").asksForRosterPull)
    }

    @Test func contactsAloneAreNoConversation() {
        #expect(!TaoInviteMoveGuard.hasConversations(messageCounts: [0, 0], groupCount: 0, unhydratedHistory: false))
        #expect(TaoInviteMoveGuard.hasConversations(messageCounts: [0, 1], groupCount: 0, unhydratedHistory: false))
        #expect(TaoInviteMoveGuard.hasConversations(messageCounts: [], groupCount: 1, unhydratedHistory: false))
        // History still on disk counts: it is not known to be empty.
        #expect(TaoInviteMoveGuard.hasConversations(messageCounts: [], groupCount: 0, unhydratedHistory: true))
    }
}

@MainActor
struct TaoInviteeContactModelTests {
    /// What the handler saw and answers; a class, so the closure and the test share it.
    private final class Broker {
        var calls: [String] = []
        var puts: [String: [String: Any]] = [:]
        var rosterAnswer: Data?
    }

    /// A roster that lists `identity` without any name, as the broker lists a newcomer.
    private static func rosterAnswer(_ identity: TaoAccount) -> Data {
        let entry = rosterJSON(identity.accountID, [
            "signing_public_key": identity.signingPublicKey, "encryption_public_key": identity.encryptionPublicKey,
        ])
        return Data(#"{"contacts":[\#(entry)],"removed":[]}"#.utf8)
    }

    @Test func anAccountJoinedMessagePullsTheRosterAtOnce() async throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let newcomer = TaoAccount.generate()
        let broker = Broker()
        model.debugSetRequestHandler { method, path, _ in
            broker.calls.append("\(method) \(path)")
            return Self.rosterAnswer(newcomer)
        }

        model.systemFeedDidChange(fresh: [
            TaoSystemMessage(id: 4, code: "device.added", severity: "security", params: [:], text: "", createdAtMs: 1),
        ])
        #expect(model.systemRosterPull == nil)

        model.systemFeedDidChange(fresh: [
            TaoSystemMessage(id: 5, code: "account.joined", severity: "info",
                             params: ["account_id": .string(newcomer.accountID), "contact_added": .bool(true)],
                             text: "", createdAtMs: 1),
        ])
        await model.systemRosterPull?.value

        #expect(broker.calls == ["GET /v1/roster"])
        let added = try #require(model.listedContacts.first { $0.accountID == newcomer.accountID })
        #expect(added.displayName == TaoPlaceholderName.contact(newcomer.accountID))
    }

    @Test func noStandInIsPushedAsAnOverride() async throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let newcomer = TaoAccount.generate()
        let local = "LocalOnlyAccount000000000000000000000000001"
        let nameless = "NamelessLocal0000000000000000000000000000001"
        model.debugDiscoverContact(displayName: "Bob", accountID: local)
        model.debugDiscoverContact(displayName: TaoPlaceholderName.contact(nameless), accountID: nameless)
        let broker = Broker()
        broker.rosterAnswer = Self.rosterAnswer(newcomer)
        model.debugSetRequestHandler { method, path, body in
            if method == "GET", path == "/v1/roster" {
                guard let answer = broker.rosterAnswer else { throw TaoClientError.server("roster unavailable") }
                return answer
            }
            #expect(method == "PUT")
            let id = String(path.dropFirst("/v1/roster/".count))
            broker.puts[id] = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            return Data(rosterJSON(id, [:]).utf8)
        }

        await model.debugPullThenPushRoster()

        // The newcomer the pull listed is on the broker already: its stand-in is never written back.
        #expect(model.listedContacts.contains { $0.accountID == newcomer.accountID })
        #expect(broker.puts[newcomer.accountID] == nil)
        #expect(broker.puts[local]?["display_name"] as? String == "Bob")
        #expect(broker.puts[nameless] != nil)
        #expect(broker.puts[nameless]?["display_name"] as? String == nil)

        // Without a pull nothing is pushed: tombstones and the broker's list are unknown.
        broker.puts = [:]
        broker.rosterAnswer = nil
        await model.debugPullThenPushRoster()
        #expect(broker.puts.isEmpty)
    }

    @Test func theInviterAloneDoesNotKeepAnInvitationFromMovingTheAccount() {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        model.debugDiscoverContact(displayName: "Admin", accountID: "InviterAdminAccount000000000000000000000001")
        #expect(model.listedContacts.contains { $0.accountID != own })
        #expect(model.accountCanMoveForInvite)

        _ = model.debugReceiveMessage(contactID: "InviterAdminAccount000000000000000000000001", text: "Welcome")
        #expect(!model.accountCanMoveForInvite)
    }
}

private func rosterJSON(_ id: String, _ extra: [String: Any]) -> String {
    let object = [
        "account_id": id, "signing_public_key": "s", "encryption_public_key": "e", "active_device_ids": [],
        "kind": "person", "created_at": 1, "updated_at": 2,
    ].merging(extra) { _, new in new } as [String: Any]
    return String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
}

private func roster(_ id: String, _ extra: [String: Any]) throws -> RosterContactPayload {
    try JSONDecoder().decode(RosterContactPayload.self, from: Data(rosterJSON(id, extra).utf8))
}
