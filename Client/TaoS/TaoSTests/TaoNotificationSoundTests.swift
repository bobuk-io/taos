//
//  TaoNotificationSoundTests.swift
//  TaoSTests
//
//  docs/protocol.md "Notification sounds" and docs/client.md "Who knocks how": the Swift list of
//  sound ids is the catalog's (`docs/notification-sounds.json`), the app ships every `tao-<id>.caf`,
//  the iPhone's extension picks the sound its push names (else Family), and a contact keeps the
//  roster's `notification_sound` with the rise / family fallback.
//

import Foundation
import Testing
@testable import TaoS

struct TaoNotificationSoundTests {
    private static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test func theIDsAreTheCatalogs() throws {
        let data = try Data(contentsOf: Self.repository.appendingPathComponent("docs/notification-sounds.json"))
        let catalog = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let sounds = try #require(catalog["sounds"] as? [[String: Any]])
        #expect(sounds.compactMap { $0["id"] as? String } == TaoNotificationSound.ids)
        #expect(catalog["bot_default"] as? String == TaoNotificationSound.botDefault)
        let circles = try #require(catalog["circles"] as? [String: String])
        #expect(circles["member"] == TaoNotificationSound.family)
        #expect(circles["outer"] == TaoNotificationSound.friends)
    }

    @Test func everySoundShipsInTheSourcesAndTheApp() throws {
        let sounds = Self.repository.appendingPathComponent("Client/TaoS/Sounds")
        for id in TaoNotificationSound.ids {
            let name = TaoNotificationSound.fileName(for: id)
            #expect(FileManager.default.fileExists(atPath: sounds.appendingPathComponent(name).path), "\(name) is missing")
            #expect(Bundle.main.url(forResource: "tao-\(id)", withExtension: "caf") != nil, "\(name) is not in the app")
        }
        #expect(Bundle.main.url(forResource: "tao", withExtension: "caf") == nil, "the old tao.caf is still shipped")
    }

    @Test func aPushKnocksWithTheSoundItNames() {
        func push(_ sound: Any?) -> [AnyHashable: Any] {
            var aps: [String: Any] = ["mutable-content": 1]
            if let sound { aps["sound"] = sound }
            return ["aps": aps, "kind": "message"]
        }
        #expect(TaoNotificationSound.fileName(forPush: push("tao-rise.caf")) == "tao-rise.caf")
        #expect(TaoNotificationSound.fileName(forPush: push("tao-friends.caf")) == "tao-friends.caf")
        #expect(TaoNotificationSound.fileName(forPush: push("tao-high-ladder.caf")) == "tao-high-ladder.caf")
        #expect(TaoNotificationSound.fileName(forPush: push("tao-e-g-e.caf")) == "tao-e-g-e.caf")
        // Anything else knocks as Family: an older broker's tao.caf, a sound outside the catalog,
        // the system's default, a critical-alert dictionary, no sound at all, no aps.
        #expect(TaoNotificationSound.fileName(forPush: push("tao.caf")) == "tao-family.caf")
        #expect(TaoNotificationSound.fileName(forPush: push("tao-ringback.caf")) == "tao-family.caf")
        #expect(TaoNotificationSound.fileName(forPush: push("tao-../x.caf")) == "tao-family.caf")
        #expect(TaoNotificationSound.fileName(forPush: push("default")) == "tao-family.caf")
        #expect(TaoNotificationSound.fileName(forPush: push(["name": "tao-rise.caf", "critical": 1])) == "tao-family.caf")
        #expect(TaoNotificationSound.fileName(forPush: push(nil)) == "tao-family.caf")
        #expect(TaoNotificationSound.fileName(forPush: [:]) == "tao-family.caf")
    }

    @Test func aContactKnocksWithItsSoundOrTheDefault() {
        #expect(TaoNotificationSound.id(for: "woodpecker", isBot: true) == "woodpecker")
        #expect(TaoNotificationSound.id(for: "friends", isBot: false) == "friends")
        #expect(TaoNotificationSound.id(for: nil, isBot: true) == "rise")
        #expect(TaoNotificationSound.id(for: nil, isBot: false) == "family")
        #expect(TaoNotificationSound.id(for: "muyu", isBot: true) == "rise", "a sound outside the catalog")
        #expect(TaoNotificationSound.id(for: "", isBot: false) == "family")
    }

    @MainActor
    @Test func theRosterAndTheAccountLookupCarryTheSound() throws {
        func roster(_ extra: String) throws -> RosterContactPayload {
            try JSONDecoder().decode(RosterContactPayload.self, from: Data(#"""
            {"account_id":"bot","display_name":"Wika","signing_public_key":"s","encryption_public_key":"e",
             "active_device_ids":[],"kind":"bot","created_at":1,"updated_at":2\#(extra)}
            """#.utf8))
        }
        #expect(try roster(#","notification_sound":"swing""#).notificationSound == "swing")
        #expect(try roster("").notificationSound == nil)
        let contact = TaoClientModel.debugContact(fromRoster: try roster(#","notification_sound":"swing""#))
        #expect(contact.notificationSound == "swing")
        #expect(contact.notificationSoundID == "swing")
        #expect(TaoClientModel.debugContact(fromRoster: try roster("")).notificationSoundID == "rise")
        let account = try JSONDecoder().decode(AccountPublicPayload.self, from: Data(#"""
        {"account_id":"p","signing_public_key":"s","encryption_public_key":"e","active_device_ids":[],"kind":"person","notification_sound":"friends"}
        """#.utf8))
        #expect(account.notificationSound == "friends")
    }
}
