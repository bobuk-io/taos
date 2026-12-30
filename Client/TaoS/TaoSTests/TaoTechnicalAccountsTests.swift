//
//  TaoTechnicalAccountsTests.swift
//  TaoSTests
//
//  docs/client.md "Technical accounts" and docs/protocol.md "Technical accounts (schema 36)": the
//  roster and the account lookup carry `"technical": true`, a contact keeps it across a snapshot,
//  and a technical contact is never listed as a contact; its chat is in the chat list only while
//  it holds a message.
//

import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoTechnicalAccountsTests {
    private static let personID = "aPersonAccount0000000000000000000000000000"
    private static let technicalID = "aTechnicalAccount00000000000000000000000000"
    private static let talkativeID = "aTalkativeTechnicalAccount0000000000000000"

    private func roster(_ extra: String) throws -> RosterContactPayload {
        try JSONDecoder().decode(RosterContactPayload.self, from: Data(#"""
        {"account_id":"bot","display_name":"Apps","signing_public_key":"s","encryption_public_key":"e",
         "active_device_ids":[],"kind":"bot","created_at":1,"updated_at":2\#(extra)}
        """#.utf8))
    }

    @Test func theRosterAndTheAccountLookupCarryTheMark() throws {
        #expect(try roster(#","technical":true"#).technical == true)
        #expect(try roster("").technical == nil, "absent is not technical")
        #expect(TaoClientModel.debugContact(fromRoster: try roster(#","technical":true"#)).isTechnical)
        // Every pull sets it again: an entry that lost the mark makes an ordinary contact.
        let ordinary = TaoClientModel.debugContact(fromRoster: try roster(""))
        #expect(ordinary.technical == false && !ordinary.isTechnical)

        let account = try JSONDecoder().decode(AccountPublicPayload.self, from: Data(#"""
        {"account_id":"bot","signing_public_key":"s","encryption_public_key":"e","active_device_ids":[],"technical":true}
        """#.utf8))
        #expect(account.technical == true)

        let people = try JSONDecoder().decode(TaoServerAdminPeoplePayload.self, from: Data(#"""
        {"people":[{"account_id":"a","display_name":"Anna","circle":"member","technical":false},
                   {"account_id":"t","display_name":"Apps","circle":"member","technical":true},
                   {"account_id":"o","display_name":"Old"}]}
        """#.utf8))
        #expect(people.people.map(\.isTechnical) == [false, true, false])
    }

    @Test func aSnapshotKeepsTheMarkAndAnOlderOneReadsAsOrdinary() throws {
        func snapshot(_ extra: String) -> Data {
            Data(#"""
            {"contacts": [{"account_id": "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw", "display_name": "Apps",
              "encryption_public_key": "pbC7xtHc5_ICDRgjLjlET1plcHuGkZynsr3I097p9AQ", "kind": "bot"\#(extra)}],
             "device_id": "6F1D2C3B-0DE0-4A11-9A55-0A11A0DE3000", "device_label": "Mac", "display_name": "Anna",
             "server_url": "http://127.0.0.1:1", "sent_iam_account_ids": []}
            """#.utf8)
        }
        let marked = try #require(try TaoClientModel.debugDecodeSnapshotContacts(snapshot(#", "technical": true"#)).first)
        #expect(marked.isTechnical)
        let legacy = try #require(try TaoClientModel.debugDecodeSnapshotContacts(snapshot("")).first)
        #expect(legacy.technical == nil && !legacy.isTechnical)
    }

    @Test func aTechnicalContactIsNeverListedAndItsChatOnlyWhileItHoldsMessages() {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [
                .init("Mom", Self.personID),
                .init("Apps", Self.technicalID, isBot: true, isTechnical: true),
                .init("Server Notes", Self.talkativeID, isBot: true, isTechnical: true),
            ],
            messages: [
                .init(contactID: Self.talkativeID, text: "Backup finished", secondsAgo: 60),
            ]
        )

        // Kept as contacts (keys, subscription, Mini Apps) …
        #expect(model.contacts.contains { $0.id == Self.technicalID })
        // … but never listed as one.
        #expect(model.listedContacts.map(\.id) == [Self.personID])
        #expect(model.isTechnicalContact(Self.technicalID))
        #expect(!model.isTechnicalContact(Self.personID))
        // The chat list: the person, and the technical chat that holds a message — not the empty one.
        #expect(model.chatListContacts.map(\.id) == [Self.talkativeID, Self.personID])
    }
}
