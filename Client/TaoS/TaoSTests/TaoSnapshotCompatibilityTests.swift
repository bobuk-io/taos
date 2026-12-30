//
//  TaoSnapshotCompatibilityTests.swift
//  TaoSTests
//
//  The redesign keeps reading the `client-state.json` the pre-redesign client wrote. These fixtures
//  were captured in step 0b with **today's** snapshot encoders (`TaoClientModel
//  .debugEncodeLegacySnapshot()` over a fixture model) and then frozen as literals: every field a
//  later step adds to `TaoClientSnapshot` / `TaoClientStartupSnapshot` / `TaoChatMessageSnapshot`
//  must be Optional, or one of these stops decoding and this file goes red.
//
//  `TaoClientModel.debugDecodeLegacySnapshot(_:)` (DEBUG, internal) runs the same three decodes
//  `loadSnapshot()` does and converts every row into its model value, so a changed coding key or a
//  newly required field is caught here and not on the owner's machine.
//

import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoSnapshotCompatibilityTests {

    // MARK: - Fixtures

    /// A full snapshot as today's encoder writes it: contacts, reactions, a thread reply, a used
    /// keyboard with its presentation cache, a read receipt, an edit, and a pending message.
    /// Captured 2026-09-12; the message ids and timestamps were frozen by hand afterwards.
    private static let capturedSnapshot = #"""
    {
      "contacts": [
        {
          "account_id": "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw",
          "display_name": "Mom",
          "encryption_public_key": "gIuWoay3ws3Y4-75CRQfKjVAS1ZhbHeCjZijrrnEz9o",
          "kind": "person"
        },
        {
          "account_id": "6qXLrdJv5WZg2U4EvWEljaCBSAGeFUxMUFyAXGd7buG",
          "display_name": "Weather",
          "encryption_public_key": "pbC7xtHc5_ICDRgjLjlET1plcHuGkZynsr3I097p9AQ",
          "kind": "bot"
        }
      ],
      "device_id": "6F1D2C3B-0DE0-4A11-9A55-0A11A0DE3000",
      "device_label": "Anna's MacBook Pro",
      "display_name": "Anna",
      "messages": [
        {
          "are_buttons_disabled": false,
          "client_message_id": "demo-msg-001",
          "contact_id": "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw",
          "delivery_state": "sent",
          "id": "4C9B1F02-0001-4E11-9A55-0A11A0DE3001",
          "is_outgoing": false,
          "presentation_cache": {
            "buttons": [],
            "source_text": "Dinner on Sunday? 🍲",
            "visible_text": "Dinner on Sunday? 🍲"
          },
          "reactions": {
            "❤️": [
              "me",
              "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"
            ]
          },
          "sort_sequence": 1,
          "text": "Dinner on Sunday? 🍲",
          "timestamp": 780000000.0,
          "transport_message_id": "demo-tx-001"
        },
        {
          "are_buttons_disabled": false,
          "client_message_id": "demo-msg-002",
          "contact_id": "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw",
          "delivery_state": "sent",
          "id": "4C9B1F02-0002-4E11-9A55-0A11A0DE3002",
          "is_edited": true,
          "is_outgoing": true,
          "presentation_cache": {
            "buttons": [],
            "source_text": "Bring the pie 🥧",
            "visible_text": "Bring the pie 🥧"
          },
          "read_by": [
            "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"
          ],
          "sort_sequence": 2,
          "text": "Bring the pie 🥧",
          "thread_root_message_id": "demo-msg-001",
          "timestamp": 780000060.0,
          "transport_message_id": "demo-tx-002"
        },
        {
          "are_buttons_disabled": true,
          "client_message_id": "demo-msg-003",
          "contact_id": "6qXLrdJv5WZg2U4EvWEljaCBSAGeFUxMUFyAXGd7buG",
          "delivery_state": "sent",
          "id": "4C9B1F02-0003-4E11-9A55-0A11A0DE3003",
          "is_outgoing": false,
          "presentation_cache": {
            "buttons": [
              {
                "chat_text": "Today",
                "message_text": "Today",
                "title": "Today"
              },
              {
                "chat_text": "Tomorrow",
                "message_text": "Tomorrow",
                "title": "Tomorrow"
              }
            ],
            "source_text": "Which day would you like?\n:::[Today] [Tomorrow]",
            "visible_text": "Which day would you like?"
          },
          "sort_sequence": 3,
          "text": "Which day would you like?\n:::[Today] [Tomorrow]",
          "timestamp": 780000300.0,
          "transport_message_id": "demo-tx-003"
        },
        {
          "are_buttons_disabled": false,
          "client_message_id": "demo-msg-004",
          "contact_id": "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw",
          "delivery_state": "pending",
          "id": "4C9B1F02-0004-4E11-9A55-0A11A0DE3004",
          "is_outgoing": true,
          "outbound_text": "On my way",
          "presentation_cache": {
            "buttons": [],
            "source_text": "On my way",
            "visible_text": "On my way"
          },
          "sort_sequence": 4,
          "text": "On my way",
          "timestamp": 780000540.0,
          "transport_message_id": "demo-tx-004"
        }
      ],
      "selected_contact_id": "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw",
      "sent_iam_account_ids": [],
      "server_url": "https://chat.example.org",
      "speech_recognition_locale_identifier": "en_US",
      "unread_counts_by_contact": {
        "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw": 2
      }
    }
    """#

    /// The oldest shape: only the fields that were never Optional. No messages, no unread counts,
    /// no profile avatar, no audio devices, no speech locale.
    private static let minimalSnapshot = #"""
    {
      "contacts": [],
      "device_id": "6F1D2C3B-0DE0-4A11-9A55-0A11A0DE3000",
      "device_label": "Anna's MacBook Pro",
      "display_name": "Anna",
      "sent_iam_account_ids": [],
      "server_url": "https://chat.example.org"
    }
    """#

    /// A snapshot from before the identity moved into the Keychain: the private keys are still
    /// inline, the profile and the contact carry avatars, and the single message has an image
    /// attachment and none of the optional message fields.
    private static let legacyInlineAccountSnapshot = #"""
    {
      "account": {
        "encryption_private_key": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "signing_private_key": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "version": "v1"
      },
      "contacts": [
        {
          "account_id": "jE71LNowTdz9mYHgsCkU5zbLCrHXcT1xfMQqNQlWhgE",
          "avatar": {
            "data": "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPQj-0BAAHXARn7GtKJAAAAAElFTkSuQmCC",
            "filename": "avatar.png",
            "kind": "image",
            "mime_type": "image/png"
          },
          "display_name": "Grandma Lena",
          "encryption_public_key": "gIuWoay3ws3Y4-75CRQfKjVAS1ZhbHeCjZijrrnEz9o",
          "kind": "person"
        }
      ],
      "device_id": "6F1D2C3B-0DE0-4A11-9A55-0A11A0DE3000",
      "device_label": "Anna's MacBook Pro",
      "display_name": "Anna",
      "messages": [
        {
          "contact_id": "jE71LNowTdz9mYHgsCkU5zbLCrHXcT1xfMQqNQlWhgE",
          "id": "4C9B1F02-0005-4E11-9A55-0A11A0DE3005",
          "image": {
            "data": "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPQj-0BAAHXARn7GtKJAAAAAElFTkSuQmCC",
            "filename": "Garden.jpg",
            "kind": "image",
            "mime_type": "image/png"
          },
          "is_outgoing": false,
          "text": "Look at my tomatoes!",
          "timestamp": 780000000.0
        }
      ],
      "profile_avatar": {
        "data": "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPQj-0BAAHXARn7GtKJAAAAAElFTkSuQmCC",
        "filename": "anna.png",
        "kind": "image",
        "mime_type": "image/png"
      },
      "selected_contact_id": "jE71LNowTdz9mYHgsCkU5zbLCrHXcT1xfMQqNQlWhgE",
      "sent_iam_account_ids": [
        "jE71LNowTdz9mYHgsCkU5zbLCrHXcT1xfMQqNQlWhgE"
      ],
      "server_url": "https://chat.example.org"
    }
    """#

    // MARK: - Tests

    @Test func capturedSnapshotDecodes() throws {
        let decoded = try TaoClientModel.debugDecodeLegacySnapshot(Data(Self.capturedSnapshot.utf8))

        #expect(decoded.contacts == 2)
        #expect(decoded.messages == 4)
    }

    @Test func snapshotWithoutAnyOptionalSectionDecodes() throws {
        let decoded = try TaoClientModel.debugDecodeLegacySnapshot(Data(Self.minimalSnapshot.utf8))

        #expect(decoded.contacts == 0)
        #expect(decoded.messages == 0)
    }

    @Test func snapshotWithInlineAccountAndAttachmentsDecodes() throws {
        let decoded = try TaoClientModel.debugDecodeLegacySnapshot(Data(Self.legacyInlineAccountSnapshot.utf8))

        #expect(decoded.contacts == 1)
        #expect(decoded.messages == 1)
    }

    /// The fixtures must keep the wire spellings: a renamed coding key would otherwise pass by
    /// silently decoding into a defaulted Optional.
    @Test func capturedSnapshotStillCarriesTheWireKeys() throws {
        let raw = try JSONSerialization.jsonObject(with: Data(Self.capturedSnapshot.utf8))
        let object = try #require(raw as? [String: Any])
        let messages = try #require(object["messages"] as? [[String: Any]])

        #expect(object["display_name"] as? String == "Anna")
        #expect(object["unread_counts_by_contact"] != nil)
        #expect(messages.contains { $0["thread_root_message_id"] as? String == "demo-msg-001" })
        #expect(messages.contains { $0["reactions"] != nil })
        #expect(messages.contains { $0["read_by"] != nil })
        #expect(messages.contains { $0["is_edited"] as? Bool == true })
        #expect(messages.contains { $0["are_buttons_disabled"] as? Bool == true })
        #expect(messages.contains { $0["delivery_state"] as? String == "pending" })
        #expect(messages.allSatisfy { $0["presentation_cache"] != nil })
    }

    /// The two directions have to agree: what today's encoder writes must read back through the
    /// same decode path the pre-redesign fixtures take. This is also the command that captures a
    /// fresh `capturedSnapshot` when a later step deliberately changes the shape.
    @Test func todaysEncoderRoundTripsThroughTheLegacyDecoder() throws {
        let momID = "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"
        let weatherID = "6qXLrdJv5WZg2U4EvWEljaCBSAGeFUxMUFyAXGd7buG"
        // The XCTest host is a hermetic launch, so this model starts empty and stays in memory.
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Mom", momID), .init("Weather", weatherID, isBot: true)],
            messages: [
                .init(contactID: momID, text: "Dinner on Sunday?", secondsAgo: 600),
                .init(contactID: momID, text: "Bring the pie", isOutgoing: true, secondsAgo: 540, readBy: [momID]),
                .init(contactID: weatherID, text: "Rain after 18:00", secondsAgo: 60),
            ],
            unread: [momID: 2]
        )

        let decoded = try TaoClientModel.debugDecodeLegacySnapshot(model.debugEncodeLegacySnapshot())

        #expect(decoded.contacts == 2)
        #expect(decoded.messages == 3)
    }

    /// G-21: a forwarded copy must survive a restart with its attribution, and the frozen fixtures
    /// above — written before `forwarded_from` existed — must keep decoding beside it (§7.1 rule 2).
    @Test func aForwardedCopyKeepsItsAttributionThroughTheSnapshot() throws {
        let momID = "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"
        let dadID = "P2SH5ScqLBawmij6Gp7B4o31sQRwz0WV6WyYDahiNug"
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Mom", momID), .init("Dad", dadID)],
            messages: [.init(contactID: momID, text: "Dinner on Sunday?", secondsAgo: 600)],
            unread: [:]
        )
        let original = try #require(model.messages(for: momID).last)
        model.forwardMessage(original, to: dadID)

        let json = try model.debugEncodeLegacySnapshot()
        let raw = try JSONSerialization.jsonObject(with: json)
        let object = try #require(raw as? [String: Any])
        let messages = try #require(object["messages"] as? [[String: Any]])
        let forwarded = try #require(messages.first { $0["forwarded_from"] != nil })
        let origin = try #require(forwarded["forwarded_from"] as? [String: Any])
        #expect(origin["account_id"] as? String == momID)
        #expect(origin["display_name"] as? String == "Mom")
        // The original message carries no attribution at all, so the key is absent there.
        #expect(messages.filter { $0["forwarded_from"] != nil }.count == 1)

        let decoded = try TaoClientModel.debugDecodeLegacySnapshot(json)
        #expect(decoded.messages == 2)
    }

    /// Proves the hook really decodes: a snapshot missing a field that was never Optional throws.
    @Test func snapshotWithoutARequiredFieldThrows() {
        let json = #"{"display_name": "Anna", "server_url": "https://chat.example.org"}"#

        #expect(throws: (any Error).self) {
            try TaoClientModel.debugDecodeLegacySnapshot(Data(json.utf8))
        }
    }

    /// The thread-reply notices (§4.7.6 banner) are Optional like every added key (§7.1 rule 2):
    /// the frozen fixtures above carry no `thread_reply_notices_by_contact` and still decode, and
    /// today's encoder writes the notices under their wire key.
    @Test func threadReplyNoticesRoundTripThroughTheSnapshot() throws {
        let momID = "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Mom", momID)],
            messages: [
                .init(contactID: momID, text: "Dinner on Sunday?", secondsAgo: 600, clientMessageID: "root-1"),
            ]
        )
        // The chat is open, so the reply's unread is suppressed and only the notice records it.
        model.selectedContactID = momID
        model.debugReceiveMessage(
            contactID: momID,
            text: "What should I bring?",
            clientMessageID: "reply-1",
            threadRootMessageID: "root-1"
        )
        #expect(model.threadReplyNoticeCount(for: momID) == 1)

        let json = try model.debugEncodeLegacySnapshot()
        let raw = try JSONSerialization.jsonObject(with: json)
        let object = try #require(raw as? [String: Any])
        let notices = try #require(object["thread_reply_notices_by_contact"] as? [String: [String: [String: Any]]])
        #expect(notices[momID]?["root-1"]?["count"] as? Int == 1)
        #expect(notices[momID]?["root-1"]?["latest_reply_id"] != nil)

        let decoded = try TaoClientModel.debugDecodeLegacySnapshot(json)
        #expect(decoded.contacts == 1)
        #expect(decoded.messages == 2)
    }
}
