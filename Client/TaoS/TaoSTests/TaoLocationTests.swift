//
//  TaoLocationTests.swift
//  TaoSTests
//
//  docs/protocol.md "Locations", "Maps" and "Payload kinds a client does not know": a location is
//  lenient (a bad coordinate costs the card, never the message) and rounded to five decimals; it goes
//  out with its fallback text and a push that never names the point; it arrives as a card without
//  that text, cannot be edited and survives a relaunch; a map configuration never prints its URLs;
//  and a v1 payload of a kind this client does not handle is acknowledged and dropped instead of
//  showing its JSON. Driven through the DEBUG hooks of a hermetic `TaoClientModel()`.
//

import Foundation
import Testing
@testable import TaoS

struct TaoLocationWireTests {
    private func location(_ json: String) throws -> TaoLocation {
        try JSONDecoder().decode(TaoLocation.self, from: Data(json.utf8))
    }

    @Test func aLocationIsLenientAndRangeChecked() throws {
        let full = try location(#"""
        {"latitude":50.4501,"longitude":30.5241,"accuracy_m":12,"captured_at":1793280000000,
         "title":"Maidan Nezalezhnosti","address":"Khreshchatyk St, Kyiv"}
        """#)
        #expect(full.isValid)
        #expect(full.latitude == 50.4501 && full.longitude == 30.5241)
        #expect(full.accuracyMetres == 12 && full.capturedAt == 1_793_280_000_000)
        #expect(full.title == "Maidan Nezalezhnosti" && full.address == "Khreshchatyk St, Kyiv")

        // A missing, non-numeric or out-of-range coordinate is no location at all.
        #expect(try location(#"{"longitude":30}"#).isValid == false)
        #expect(try location(#"{"latitude":"50","longitude":30}"#).isValid == false)
        #expect(try location(#"{"latitude":90.5,"longitude":30}"#).isValid == false)
        #expect(try location(#"{"latitude":50,"longitude":-180.01}"#).isValid == false)
        #expect(try location(#""a string""#).isValid == false)
        #expect(try location(#"{"latitude":-90,"longitude":180}"#).isValid)

        // An optional field of the wrong type costs only that field.
        let odd = try location(#"{"latitude":1,"longitude":2,"accuracy_m":"good","captured_at":-5,"title":7,"address":"  "}"#)
        #expect(odd.isValid)
        #expect(odd.accuracyM == nil && odd.capturedAt == nil && odd.title == nil && odd.address == nil)
    }

    @Test func aSenderRoundsToFiveDecimalsAndClipsThePlace() throws {
        let point = TaoLocation(latitude: 50.450_123_456, longitude: 30.524_149, accuracyM: 11.6,
                                title: String(repeating: "a", count: 250))
        #expect(point.latitude == 50.45012 && point.longitude == 30.52415)
        #expect(point.title?.count == TaoLocation.maxPlaceLength)
        let wire = try #require(try JSONSerialization.jsonObject(with: JSON.data(point)) as? [String: Any])
        #expect(wire["latitude"] as? Double == 50.45012)
        #expect(wire["longitude"] as? Double == 30.52415)
        #expect(wire["accuracy_m"] as? Int == 12)
        #expect(wire["captured_at"] == nil && wire["address"] == nil, "an absent field is left out")
    }

    @Test func theFallbackTextCarriesThePointAndThePushDoesNot() {
        let place = TaoLocation(latitude: 50.4501, longitude: 30.5241, accuracyM: 12,
                                title: "Maidan Nezalezhnosti", address: "Khreshchatyk St, Kyiv")
        let lines = place.fallbackText.components(separatedBy: "\n")
        #expect(lines.count == 3)
        #expect(lines[0].hasPrefix("📍 50.45010, 30.52410 (±12"), "five decimals, then the accuracy: \(lines[0])")
        #expect(lines[1] == "Maidan Nezalezhnosti" && lines[2] == "Khreshchatyk St, Kyiv")
        #expect(!place.fallbackText.contains("http"), "no link")
        #expect(place.previewText == "📍 Maidan Nezalezhnosti")

        let bare = TaoLocation(latitude: -33.8688, longitude: 151.2093)
        #expect(bare.fallbackText == "📍 -33.86880, 151.20930")
        #expect(bare.previewText.hasPrefix("📍 ") && !bare.previewText.contains("33.8"))
        #expect(bare.coordinateText == "-33.86880, 151.20930")
    }

    @Test func aMapConfigPicksItsStyleAndNeverPrintsIt() throws {
        let config = try JSONDecoder().decode(TaoMapConfig.self, from: Data(#"""
        {"style_url":"https://tiles.example/light.json?api_key=SECRET",
         "dark_style_url":"https://tiles.example/dark.json?api_key=SECRET"}
        """#.utf8))
        #expect(config.style(dark: false)?.path == "/light.json")
        #expect(config.style(dark: true)?.path == "/dark.json")
        #expect(!"\(config)".contains("SECRET") && !String(reflecting: config).contains("SECRET"))

        let lightOnly = try JSONDecoder().decode(TaoMapConfig.self, from: Data(#"{"style_url":"https://tiles.example/light.json"}"#.utf8))
        #expect(lightOnly.style(dark: true)?.path == "/light.json", "the dark one defaults to the light one")
        #expect(TaoMapConfig(styleURL: "file:///etc/passwd", darkStyleURL: nil).style(dark: false) == nil)
        // Plain http is not drawn, nor is a dark style that drops to it.
        #expect(TaoMapConfig(styleURL: "http://tiles.example/light.json", darkStyleURL: nil).style(dark: false) == nil)
        #expect(TaoMapConfig(styleURL: "https://tiles.example/light.json", darkStyleURL: "http://tiles.example/dark.json")
            .style(dark: true) == nil)
        #expect(TaoMapConfig(styleURL: "https:///light.json", darkStyleURL: nil).style(dark: false) == nil)
    }

    @MainActor @Test func aLocationGoesOutWithItsFallbackTextAndANamelessPush() throws {
        let point = TaoLocation(latitude: 52.52191, longitude: 13.41321, accuracyM: 8, capturedAt: 1_793_280_000_000)
        let (plaintext, push) = try TaoClientModel.debugPlaintext(location: point)
        let payload = try #require(try JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
        #expect(payload["kind"] as? String == "tao-silence-message")
        #expect(payload["text"] as? String == point.fallbackText)
        let wire = try #require(payload["location"] as? [String: Any])
        #expect(wire["latitude"] as? Double == 52.52191 && wire["longitude"] as? Double == 13.41321)
        #expect(wire["captured_at"] as? Int == 1_793_280_000_000)
        let preview = try #require(push)
        #expect(preview.hasPrefix("📍 ") && !preview.contains("52.5") && !preview.contains("13.4"))
    }

    @MainActor @Test func aLocationSurvivesARelaunch() throws {
        let point = TaoLocation(latitude: 52.52191, longitude: 13.41321, accuracyM: 8, title: "Alexanderplatz")
        #expect(try TaoClientModel.debugSnapshotRoundTrip(location: point) == point)
    }
}

@MainActor
struct TaoLocationModelTests {
    private func envelope(_ plaintext: Data, from sender: TaoAccount, to recipient: TaoAccount, sequence: Int) throws -> MessageEnvelopePayload {
        var envelope = try sender.messageEnvelope(
            senderDeviceID: "elsewhere",
            recipientAccountID: recipient.accountID,
            recipientEncryptionPublicKey: recipient.encryptionPublicKey,
            plaintext: plaintext
        )
        envelope.serverSequence = sequence
        return envelope
    }

    private func envelope(_ payload: [String: Any], from sender: TaoAccount, to recipient: TaoAccount, sequence: Int) throws -> MessageEnvelopePayload {
        try envelope(JSONSerialization.data(withJSONObject: payload), from: sender, to: recipient, sequence: sequence)
    }

    private func locationMessage(id: String, location: [String: Any], text: String = "📍 52.52191, 13.41321") -> [String: Any] {
        ["version": "v1", "kind": "tao-silence-message", "client_message_id": id, "text": text, "location": location]
    }

    /// A hermetic model signed in as `me`, with Anna as a contact.
    private func model(anna: TaoAccount) throws -> (TaoClientModel, TaoAccount) {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [.init("Anna", anna.accountID, signingPublicKey: anna.signingPublicKey)], messages: [])
        return (model, try #require(model.account))
    }

    @Test func aLocationArrivesAsACardWithoutItsFallbackText() throws {
        let anna = TaoAccount.generate()
        let (model, me) = try model(anna: anna)
        model.debugIngestHistoryEnvelope(try envelope(locationMessage(
            id: "l1",
            location: ["latitude": 52.52191, "longitude": 13.41321, "accuracy_m": 8, "title": "Alexanderplatz"]
        ), from: anna, to: me, sequence: 1))

        let row = try #require(model.messages(for: anna.accountID).first)
        #expect(row.location?.title == "Alexanderplatz")
        #expect(row.location?.latitude == 52.52191)
        #expect(row.text.isEmpty, "the fallback line is not shown under the card")
        #expect(row.previewText == "📍 Alexanderplatz")
        #expect(row.rosterPreviewText == "📍 Alexanderplatz")
        #expect(model.canForward(row))
    }

    @Test func aLocationWithABadCoordinateShowsItsFallbackText() throws {
        let anna = TaoAccount.generate()
        let (model, me) = try model(anna: anna)
        model.debugIngestHistoryEnvelope(try envelope(locationMessage(
            id: "l1", location: ["latitude": 123.0, "longitude": 13.4], text: "📍 123.00000, 13.40000"
        ), from: anna, to: me, sequence: 1))
        model.debugIngestHistoryEnvelope(try envelope(locationMessage(
            id: "l2", location: ["latitude": "north", "longitude": 13.4], text: "📍 somewhere"
        ), from: anna, to: me, sequence: 2))

        let rows = model.messages(for: anna.accountID)
        #expect(rows.map(\.text) == ["📍 123.00000, 13.40000", "📍 somewhere"])
        #expect(rows.allSatisfy { $0.location == nil })
    }

    @Test func aLocationIsNotEdited() throws {
        let anna = TaoAccount.generate()
        let (model, me) = try model(anna: anna)
        model.debugIngestHistoryEnvelope(try envelope(locationMessage(
            id: "l1", location: ["latitude": 52.52191, "longitude": 13.41321]
        ), from: anna, to: me, sequence: 1))
        model.debugApplyEdit(contactID: anna.accountID, target: "l1", text: "Somewhere else", actorAccountID: anna.accountID)

        let row = try #require(model.messages(for: anna.accountID).first)
        #expect(row.text.isEmpty && !row.isEdited && row.location != nil)
    }

    @Test func aPayloadKindThisClientDoesNotKnowIsSkippedFromHistory() throws {
        let anna = TaoAccount.generate()
        let (model, me) = try model(anna: anna)
        model.debugIngestHistoryEnvelope(try envelope(
            ["version": "v1", "kind": "tao-silence-later", "target_client_message_id": "l1",
             "location": ["latitude": 52.5, "longitude": 13.4]],
            from: anna, to: me, sequence: 1))
        // A known kind this client cannot read is no better shown as JSON.
        model.debugIngestHistoryEnvelope(try envelope(
            ["version": "v1", "kind": "tao-silence-message", "client_message_id": "x1"],
            from: anna, to: me, sequence: 2))
        #expect(model.messages(for: anna.accountID).isEmpty)

        // Plaintext that is no v1 object still shows as text.
        model.debugIngestHistoryEnvelope(try envelope(Data("Plain hello".utf8), from: anna, to: me, sequence: 3))
        model.debugIngestHistoryEnvelope(try envelope(Data(#"{"version":"v2","kind":"later"}"#.utf8), from: anna, to: me, sequence: 4))
        #expect(model.messages(for: anna.accountID).map(\.text) == ["Plain hello", #"{"version":"v2","kind":"later"}"#])
    }

    @Test func theInboxAcknowledgesASkippedKindAndShowsOnlyWhatItKnows() async throws {
        let anna = TaoAccount.generate()
        let (model, me) = try model(anna: anna)
        let envelopes = [
            try envelope(["version": "v1", "kind": "tao-silence-later", "target_client_message_id": "l1"],
                         from: anna, to: me, sequence: 1),
            try envelope(locationMessage(id: "l2", location: ["latitude": 52.52191, "longitude": 13.41321]),
                         from: anna, to: me, sequence: 2),
        ]
        let inbox = try JSON.data(InboxResponsePayload(messages: envelopes.enumerated().map {
            InboxMessagePayload(deliveryID: "delivery-\($0.offset)", deviceID: model.deviceID, envelope: $0.element)
        }))
        var acked: [String] = []
        model.debugSetRequestHandler { method, path, body in
            if method == "GET", path.hasPrefix("/v1/inbox/") { return inbox }
            if path.hasSuffix("/ack") {
                acked = try JSONDecoder().decode(AckRequestPayload.self, from: body).messageIDs
                return try JSON.data(AckResponsePayload(ackedMessageIDs: acked))
            }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }

        let received = try await model.debugPollSavedInbox()

        #expect(Set(acked) == Set(envelopes.map(\.messageID)), "the skipped kind is acknowledged too")
        #expect(received == 1, "only the location counts as an arrival")
        let rows = model.messages(for: anna.accountID)
        #expect(rows.count == 1 && rows.first?.location != nil)
        #expect(model.unreadCount(for: anna.accountID) == 1)
    }
}

// MARK: - Live locations (docs/protocol.md "Live locations")

struct TaoLiveLocationWireTests {
    private func location(_ json: String) throws -> TaoLocation {
        try JSONDecoder().decode(TaoLocation.self, from: Data(json.utf8))
    }

    private func update(_ json: String) -> TaoLocationUpdatePayload? {
        TaoLocationUpdatePayload.decode(Data(json.utf8))
    }

    @Test func theStartCarriesItsEndAndMotionAndNeverLastsADay() throws {
        let start = try location(#"""
        {"latitude":50.4501,"longitude":30.5241,"accuracy_m":8,"captured_at":1793280000000,
         "heading_deg":270,"speed_mps":1.3,"live":{"until":1793283600000}}
        """#)
        #expect(start.live == TaoLiveLocation(until: 1_793_283_600_000))
        #expect(start.headingDeg == 270 && start.speedMps == 1.3)
        #expect(start.liveUntilDate == taoSentAtDate(1_793_283_600_000))
        #expect(start.isLive(at: taoSentAtDate(1_793_280_000_000)))
        #expect(!start.isLive(at: taoSentAtDate(1_793_283_600_000)))

        let tooLong = try location(#"{"latitude":1,"longitude":2,"captured_at":1793280000000,"live":{"until":1793600000000}}"#)
        #expect(tooLong.live?.until == 1_793_280_000_000 + 24 * 60 * 60 * 1000)
        // A `live` that is not {until: number} is an ordinary location; bad motion reads as absent.
        for broken in [#"true"#, #"{"until":"soon"}"#, #"{}"#] {
            #expect(try location(#"{"latitude":1,"longitude":2,"live":\#(broken)}"#).live == nil)
        }
        let odd = try location(#"{"latitude":1,"longitude":2,"heading_deg":360,"speed_mps":-1,"stationary":"yes"}"#)
        #expect(odd.headingDeg == nil && odd.speedMps == nil && odd.stationary == nil)
    }

    @Test func theStartGoesOutWithoutTheDevicesOwnRecord() throws {
        var start = TaoLocation(latitude: 50.4501, longitude: 30.5241, accuracyM: 8, capturedAt: 1_793_280_000_000,
                                headingDeg: 269.6, speedMps: 1.26, live: TaoLiveLocation(until: 1_793_283_600_000))
        let wire = try #require(try JSONSerialization.jsonObject(with: JSON.data(start)) as? [String: Any])
        #expect(wire["live"] as? [String: Int] == ["until": 1_793_283_600_000])
        #expect(wire["heading_deg"] as? Int == 270 && wire["speed_mps"] as? Double == 1.3)
        // seq and stopped are this device's record: kept with the message, read back after a relaunch.
        start.live = TaoLiveLocation(until: 1_793_283_600_000, seq: 4, stopped: true)
        #expect(try JSONDecoder().decode(TaoLocation.self, from: JSON.data(start)).live == start.live)
        #expect(start.fallbackText.hasPrefix("📍 ") && start.fallbackText.contains("50.45010, 30.52410"))
        #expect(!start.previewText.contains("50.4"))
        // Forwarded, it is the point alone.
        let forwarded = start.forwarded
        #expect(forwarded.live == nil && forwarded.headingDeg == nil && forwarded.latitude == 50.4501)
    }

    @Test func anUpdateAppliesInOrderAndTheStopIsFinal() throws {
        let start = TaoLocation(latitude: 50.4501, longitude: 30.5241, capturedAt: 1_793_280_000_000,
                                live: TaoLiveLocation(until: 1_793_283_600_000))
        let second = try #require(update(#"""
        {"version":"v1","kind":"tao-silence-location","target_client_message_id":"live-1","seq":2,"state":"update",
         "location":{"latitude":50.4512,"longitude":30.5226,"accuracy_m":10,"stationary":false,"captured_at":1793280960000}}
        """#))
        let moved = try #require(TaoLiveLocationRules.applying(second, to: start))
        #expect(moved.latitude == 50.4512 && moved.live?.seq == 2 && moved.live?.until == 1_793_283_600_000)
        let first = try #require(update(#"""
        {"version":"v1","kind":"tao-silence-location","target_client_message_id":"live-1","seq":1,"state":"update",
         "location":{"latitude":50.0,"longitude":30.0}}
        """#))
        #expect(TaoLiveLocationRules.applying(first, to: moved) == nil, "older than the last one applied")
        let stop = try #require(update(#"{"version":"v1","kind":"tao-silence-location","target_client_message_id":"live-1","state":"stopped"}"#))
        let stopped = try #require(TaoLiveLocationRules.applying(stop, to: moved))
        #expect(stopped.live?.stopped == true && stopped.latitude == 50.4512 && !stopped.isLive(at: taoSentAtDate(1_793_280_000_000)))
        #expect(TaoLiveLocationRules.applying(second, to: stopped) == nil, "nothing after the stop")
        #expect(TaoLiveLocationRules.applying(second, to: start.forwarded) == nil, "an ordinary location never moves")
        // What a receiver cannot apply is not an update at all.
        #expect(update(#"{"version":"v1","kind":"tao-silence-location","target_client_message_id":"live-1","seq":3,"state":"update"}"#) == nil)
        #expect(update(#"{"version":"v1","kind":"tao-silence-location","target_client_message_id":"live-1","state":"update","location":{"latitude":1,"longitude":2}}"#) == nil)
        #expect(update(#"{"version":"v1","kind":"tao-silence-location","target_client_message_id":"live-1","seq":3,"state":"paused","location":{"latitude":1,"longitude":2}}"#) == nil)
    }

    @Test func aPhoneSendsWhenItMovedOrWaitedLongEnough() {
        let now = Date(timeIntervalSince1970: 1_793_280_000)
        let here = TaoLocation(latitude: 50.4501, longitude: 30.5241, accuracyM: 10)
        let near = TaoLocation(latitude: 50.4502, longitude: 30.5241, accuracyM: 10)   // ~11 m
        let far = TaoLocation(latitude: 50.4505, longitude: 30.5241, accuracyM: 10)    // ~44 m
        var still = near
        still.stationary = true
        #expect(TaoLiveLocationRules.shouldSend(here, last: nil, lastSentAt: nil, now: now))
        #expect(!TaoLiveLocationRules.shouldSend(far, last: here, lastSentAt: now.addingTimeInterval(-10), now: now), "not within 15 s")
        #expect(TaoLiveLocationRules.shouldSend(far, last: here, lastSentAt: now.addingTimeInterval(-20), now: now))
        #expect(!TaoLiveLocationRules.shouldSend(near, last: here, lastSentAt: now.addingTimeInterval(-60), now: now))
        #expect(TaoLiveLocationRules.shouldSend(still, last: here, lastSentAt: now.addingTimeInterval(-60), now: now), "it stopped")
        #expect(TaoLiveLocationRules.shouldSend(near, last: here, lastSentAt: now.addingTimeInterval(-301), now: now), "the heartbeat")
        let coarse = TaoLocation(latitude: 50.4505, longitude: 30.5241, accuracyM: 100)
        #expect(!TaoLiveLocationRules.shouldSend(coarse, last: here, lastSentAt: now.addingTimeInterval(-60), now: now), "within its accuracy")
    }

    @Test func anUpdateSupersedesOnTheBrokerAndTheStopDoesNot() throws {
        let anna = TaoAccount.generate(), boris = TaoAccount.generate()
        func envelope(_ plaintext: Data) throws -> MessageEnvelopePayload {
            try anna.messageEnvelope(senderDeviceID: "phone", recipientAccountID: boris.accountID,
                                     recipientEncryptionPublicKey: boris.encryptionPublicKey, plaintext: plaintext)
        }
        let point = TaoLocation(latitude: 1, longitude: 2, live: TaoLiveLocation(until: 5))
        let moved = try envelope(TaoLiveLocationRules.updatePlaintext(target: "live-1", seq: 1, location: point))
        #expect(moved.targetClientMessageID == "live-1" && moved.supersede == "location" && moved.clientMessageID == nil)
        let wire = try #require(try JSONSerialization.jsonObject(with: JSON.data(moved)) as? [String: Any])
        #expect(wire["supersede"] as? String == "location")
        let stop = try envelope(TaoLiveLocationRules.stopPlaintext(target: "live-1", seq: 2, location: nil))
        #expect(stop.targetClientMessageID == "live-1" && stop.supersede == nil)
        // The update itself carries the point, never the share.
        let payload = try #require(TaoLocationUpdatePayload.decode(try TaoLiveLocationRules.updatePlaintext(target: "live-1", seq: 1, location: point)))
        #expect(payload.location?.live == nil && payload.seq == 1)
        let probe = TaoPlaintextProbe(try TaoLiveLocationRules.updatePlaintext(target: "live-1", seq: 1, location: point))
        #expect(probe.mayNotify == false)
    }
}

@MainActor
struct TaoLiveLocationModelTests {
    private func envelope(_ payload: [String: Any], from sender: TaoAccount, to recipient: TaoAccount, sequence: Int) throws -> MessageEnvelopePayload {
        var envelope = try sender.messageEnvelope(
            senderDeviceID: "phone",
            recipientAccountID: recipient.accountID,
            recipientEncryptionPublicKey: recipient.encryptionPublicKey,
            plaintext: JSONSerialization.data(withJSONObject: payload)
        )
        envelope.serverSequence = sequence
        return envelope
    }

    private func start(id: String, until: Int, syncRecipient: String? = nil) -> [String: Any] {
        var payload: [String: Any] = [
            "version": "v1", "kind": "tao-silence-message", "client_message_id": id,
            "text": "📍 Live location: 50.45010, 30.52410",
            "location": ["latitude": 50.4501, "longitude": 30.5241, "captured_at": taoSentAtNow(), "live": ["until": until]],
        ]
        payload["sync_recipient_account_id"] = syncRecipient
        return payload
    }

    private func move(_ target: String, seq: Int?, state: String = "update", latitude: Double = 50.46, syncRecipient: String? = nil) -> [String: Any] {
        var payload: [String: Any] = ["version": "v1", "kind": "tao-silence-location", "target_client_message_id": target, "state": state]
        payload["seq"] = seq
        if state == "update" {
            payload["location"] = ["latitude": latitude, "longitude": 30.53, "captured_at": taoSentAtNow()]
        }
        payload["sync_recipient_account_id"] = syncRecipient
        return payload
    }

    private func model(anna: TaoAccount) throws -> (TaoClientModel, TaoAccount) {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [.init("Anna", anna.accountID, signingPublicKey: anna.signingPublicKey)], messages: [])
        return (model, try #require(model.account))
    }

    @Test func aLiveLocationMovesWithItsAuthorsUpdatesInOrder() throws {
        let anna = TaoAccount.generate()
        let (model, me) = try model(anna: anna)
        let until = taoSentAtNow() + 60 * 60 * 1000
        model.debugIngestHistoryEnvelope(try envelope(start(id: "live-1", until: until), from: anna, to: me, sequence: 1))
        model.debugIngestHistoryEnvelope(try envelope(move("live-1", seq: 2, latitude: 50.47), from: anna, to: me, sequence: 3))
        model.debugIngestHistoryEnvelope(try envelope(move("live-1", seq: 1, latitude: 50.46), from: anna, to: me, sequence: 2))

        var row = try #require(model.messages(for: anna.accountID).first)
        #expect(model.messages(for: anna.accountID).count == 1, "an update is no message of its own")
        #expect(row.location?.latitude == 50.47 && row.location?.live?.seq == 2 && row.location?.isLive() == true)
        #expect(row.text.isEmpty)
        #expect(row.previewText == "📍 Live location")

        model.debugIngestHistoryEnvelope(try envelope(move("live-1", seq: nil, state: "stopped"), from: anna, to: me, sequence: 4))
        row = try #require(model.messages(for: anna.accountID).first)
        #expect(row.location?.live?.stopped == true && row.location?.isLive() == false && row.location?.latitude == 50.47)
    }

    @Test func nobodyButTheAuthorMovesALiveLocation() throws {
        let anna = TaoAccount.generate()
        let (model, me) = try model(anna: anna)
        let until = taoSentAtNow() + 60 * 60 * 1000
        // My own live location, started on my phone (its self-sync copy), in the chat with Anna.
        model.debugIngestHistoryEnvelope(try envelope(start(id: "mine", until: until, syncRecipient: anna.accountID), from: me, to: me, sequence: 1))
        // Anna names my message: neither her move nor her stop counts.
        model.debugIngestHistoryEnvelope(try envelope(move("mine", seq: 5), from: anna, to: me, sequence: 2))
        model.debugIngestHistoryEnvelope(try envelope(move("mine", seq: nil, state: "stopped"), from: anna, to: me, sequence: 3))
        var row = try #require(model.messages(for: anna.accountID).first)
        #expect(row.isOutgoing && row.location?.latitude == 50.4501 && row.location?.isLive() == true)

        // My phone's stop, self-synced, ends it here.
        model.debugIngestHistoryEnvelope(try envelope(move("mine", seq: nil, state: "stopped", syncRecipient: anna.accountID), from: me, to: me, sequence: 4))
        row = try #require(model.messages(for: anna.accountID).first)
        #expect(row.location?.live?.stopped == true)
    }

    @Test func aForwardedLiveLocationIsItsPointAlone() throws {
        let anna = TaoAccount.generate()
        let (model, me) = try model(anna: anna)
        model.debugIngestHistoryEnvelope(try envelope(start(id: "live-1", until: taoSentAtNow() + 60_000), from: anna, to: me, sequence: 1))
        let row = try #require(model.messages(for: anna.accountID).first)
        #expect(model.canForward(row))
        #expect(row.location?.forwarded.live == nil)
    }

    @Test func theMacStopsItsAccountsShareForThePeerAndItsOtherDevices() async throws {
        let anna = TaoAccount.generate()
        let (model, me) = try model(anna: anna)
        model.debugIngestHistoryEnvelope(try envelope(start(id: "mine", until: taoSentAtNow() + 60 * 60 * 1000, syncRecipient: anna.accountID),
                                                      from: me, to: me, sequence: 1))
        var sent: [MessageEnvelopePayload] = []
        model.debugSetRequestHandler { method, path, body in
            if method == "POST", path == "/v1/messages" {
                let envelope = try JSONDecoder().decode(MessageEnvelopePayload.self, from: body)
                sent.append(envelope)
                return try JSON.data(SendMessageResponsePayload(messageID: envelope.messageID, deliveredDeviceIDs: []))
            }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        let row = try #require(model.messages(for: anna.accountID).first)
        model.stopLiveLocation(row)
        for _ in 0..<200 where sent.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }

        #expect(sent.map(\.recipientAccountID) == [anna.accountID, me.accountID])
        #expect(sent.allSatisfy { $0.targetClientMessageID == "mine" && $0.supersede == nil && $0.pushBehavior == "suppress" })
        let stopped = try #require(model.messages(for: anna.accountID).first)
        #expect(stopped.location?.live?.stopped == true)
    }
}
