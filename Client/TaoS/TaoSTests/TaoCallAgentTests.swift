//
//  TaoCallAgentTests.swift
//  TaoSTests
//
//  The call data packets against the protocol's vector and
//  their refusals; the agent a session learns from them; the tiles a message becomes on the call
//  screen; `in_call` honoured only for the current call and its peer, through the real inbox path;
//  `accepts_calls` and the call button; and `call_summary` with its chips and the missing-id case.
//

import CryptoKit
import Foundation
import Testing
@testable import TaoS

/// docs/protocol.md "Call data packets", the test vector.
private enum Vector {
    static let callKey = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
    static let callID = "0b9a6f2e-4f7c-4d1a-9a57-2f1d3c4b5a69"
    static let sender = "BotAccountId:bot-device"
    static let dataKeyHex = "6d7c5f29e9d61892d294f6ffc94de0806747f2815dad1e8ecce83210b003f653"
    static let nonce = Data((0x10...0x1b).map { UInt8($0) })
    static let plaintext = #"{"seq":1,"type":"state","state":"listening","turn":0}"#
    static let packet = "ARAREhMUFRYXGBkaG9tn37JclpTFBf_XEUfE15JIqq0vm4GbGi2NHhP2EfYkdYtEJB6I95lZSYDC_HaYcFHnrxzEZGryXWUvJGRxWwx9cl9WXA"
}

struct TaoCallDataTests {
    @Test func theVectorSealsAndOpensByteForByte() throws {
        let key = try TaoCallData.dataKey(callKey: Vector.callKey, callID: Vector.callID)
        #expect(key.withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined() == Vector.dataKeyHex)

        let packet = try TaoCallData.seal(Data(Vector.plaintext.utf8), callKey: Vector.callKey, callID: Vector.callID,
                                          senderIdentity: Vector.sender, nonce: Vector.nonce)
        #expect(packet.count == 82)
        #expect(packet.base64URLString() == Vector.packet)

        let opened = TaoCallData.open(try Data(base64URL: Vector.packet), callKey: Vector.callKey,
                                      callID: Vector.callID, senderIdentity: Vector.sender)
        #expect(opened.map { String(decoding: $0, as: UTF8.self) } == Vector.plaintext)
    }

    @Test func aPacketOpensOnlyForItsCallItsSenderAndOnce() throws {
        let packet = try Data(base64URL: Vector.packet)
        #expect(TaoCallData.open(packet, callKey: Vector.callKey, callID: "another-call", senderIdentity: Vector.sender) == nil)
        #expect(TaoCallData.open(packet, callKey: Vector.callKey, callID: Vector.callID,
                                 senderIdentity: "BotAccountId:other-device") == nil)
        var otherVersion = packet
        otherVersion[otherVersion.startIndex] = 0x02
        #expect(TaoCallData.open(otherVersion, callKey: Vector.callKey, callID: Vector.callID,
                                 senderIdentity: Vector.sender) == nil)
        #expect(TaoCallData.open(Data(packet.prefix(20)), callKey: Vector.callKey, callID: Vector.callID,
                                 senderIdentity: Vector.sender) == nil)

        var receiver = TaoCallDataReceiver(callKey: Vector.callKey, callID: Vector.callID, peerAccountID: "BotAccountId")
        #expect(receiver.open(packet, from: Vector.sender)?.state == "listening")
        #expect(receiver.open(packet, from: Vector.sender) == nil, "a replayed seq is dropped")
        // Only the call's peer: a participant of another account is refused before anything opens.
        var stranger = TaoCallDataReceiver(callKey: Vector.callKey, callID: Vector.callID, peerAccountID: "Someone")
        #expect(stranger.open(packet, from: Vector.sender) == nil)
        // A higher seq from the same sender passes.
        let next = try TaoCallData.seal(Data(#"{"seq":2,"type":"state","state":"thinking","turn":1,"extra":[1]}"#.utf8),
                                        callKey: Vector.callKey, callID: Vector.callID, senderIdentity: Vector.sender)
        #expect(receiver.open(next, from: Vector.sender) == TaoCallDataEvent(seq: 2, type: "state", state: "thinking", turn: 1))
    }

    @Test func anInterruptGoesOutAsTheProtocolSays() throws {
        let plaintext = try JSON.data(TaoCallInterruptPacket(seq: 3, turn: 2))
        let object = try #require(try JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
        #expect(object["type"] as? String == "interrupt" && object["seq"] as? Int == 3 && object["turn"] as? Int == 2)
        let packet = try TaoCallData.seal(plaintext, callKey: Vector.callKey, callID: Vector.callID,
                                          senderIdentity: "Me:mac")
        #expect(packet.first == TaoCallData.version && packet.count <= TaoCallData.maxPacketBytes)
        #expect(TaoCallData.open(packet, callKey: Vector.callKey, callID: Vector.callID, senderIdentity: "Me:mac") == plaintext)
    }
}

@MainActor
struct TaoCallAgentEngineTests {
    private func engine() -> TaoCallEngine {
        let engine = TaoCallEngine()
        engine.debugPresent(TaoCallSession(id: Vector.callID, uuid: UUID(), peerAccountID: "BotAccountId",
                                           peerName: "Wika", isOutgoing: true, phase: .talking,
                                           talkingSince: Date(), key: Vector.callKey))
        return engine
    }

    private func send(_ json: String, to engine: TaoCallEngine, from sender: String = Vector.sender) throws {
        let packet = try TaoCallData.seal(Data(json.utf8), callKey: Vector.callKey, callID: Vector.callID,
                                          senderIdentity: sender)
        engine.receiveCallData(packet, from: sender, callID: Vector.callID)
    }

    @Test func aCallIsWithAnAgentOnlyOnceItSaysHelloOrState() throws {
        let engine = engine()
        #expect(engine.session?.agent == nil && engine.session?.showsAgentLayout == false)
        try send(#"{"seq":1,"type":"caption","role":"agent","turn":0,"text":"Hi"}"#, to: engine)
        #expect(engine.session?.agent == nil, "a caption before hello or state is no agent")

        try send(#"{"seq":2,"type":"hello","agent":"tao_bot/call_agent v1","features":["state","caption","interrupt"]}"#, to: engine)
        #expect(engine.session?.agent == TaoCallAgent())
        #expect(engine.session?.showsAgentLayout == true)

        try send(#"{"seq":3,"type":"state","state":"speaking","turn":0}"#, to: engine)
        try send(#"{"seq":4,"type":"caption","role":"agent","turn":0,"text":"  Hi, it's Wika.  "}"#, to: engine)
        #expect(engine.session?.agent?.state == .speaking && engine.session?.agent?.saying == "Hi, it's Wika.")
        #expect(engine.session?.agent?.canInterrupt == true)

        try send(#"{"seq":5,"type":"caption","role":"agent","turn":0,"text":"I can tell you…","interrupted":true}"#, to: engine)
        #expect(engine.session?.agent?.wasInterrupted == true)
        try send(#"{"seq":6,"type":"state","state":"listening","turn":0}"#, to: engine)
        #expect(engine.session?.agent?.canInterrupt == false)

        try send(#"{"seq":7,"type":"caption","role":"user","turn":1,"text":"What's the weather tomorrow?"}"#, to: engine)
        let agent = try #require(engine.session?.agent)
        #expect(agent.heard == "What's the weather tomorrow?" && agent.turn == 1)
        #expect(agent.saying == nil && !agent.wasInterrupted, "a new utterance clears what was said before")

        // An unknown type, and a packet from someone else, change nothing.
        try send(#"{"seq":8,"type":"mood","mood":"cheerful"}"#, to: engine)
        try send(#"{"seq":9,"type":"state","state":"thinking","turn":1}"#, to: engine, from: "Eve:phone")
        #expect(engine.session?.agent == agent)
    }

    @Test func aLongCaptionIsCappedAndAnEndedCallTakesNothing() throws {
        let engine = engine()
        try send(#"{"seq":1,"type":"state","state":"thinking","turn":1}"#, to: engine)
        let long = String(repeating: "a", count: 700)
        try send(#"{"seq":2,"type":"caption","role":"user","turn":1,"text":"\#(long)"}"#, to: engine)
        #expect(engine.session?.agent?.heard?.count == TaoCallAgent.captionLimit)

        engine.hangUp()
        try send(#"{"seq":3,"type":"state","state":"speaking","turn":1}"#, to: engine)
        #expect(engine.session?.agent?.state == .thinking)
        // No room: an interrupt goes nowhere and breaks nothing.
        engine.interrupt()
    }

    @Test func inCallIsHonouredOnlyForTheCurrentCallAndItsPeer() {
        let engine = engine()
        #expect(engine.acceptsArtifact(callID: Vector.callID, from: "BotAccountId"))
        #expect(!engine.acceptsArtifact(callID: "another-call", from: "BotAccountId"))
        #expect(!engine.acceptsArtifact(callID: Vector.callID, from: "Anna"))
        #expect(!engine.acceptsArtifact(callID: nil, from: "BotAccountId"))
        #expect(!TaoCallEngine().acceptsArtifact(callID: Vector.callID, from: "BotAccountId"), "no call, no tiles")

        let tiles = [TaoCallTile(id: "m1#0", kind: .link(URL(string: "https://a.test")!), label: "a.test")]
        engine.addArtifact(TaoCallArtifact(clientMessageID: "m1", messageID: UUID(), contactID: "BotAccountId", tiles: tiles))
        engine.addArtifact(TaoCallArtifact(clientMessageID: "m1", messageID: UUID(), contactID: "BotAccountId", tiles: tiles))
        engine.addArtifact(TaoCallArtifact(clientMessageID: "m2", messageID: UUID(), contactID: "BotAccountId", tiles: []))
        #expect(engine.session?.artifacts.map(\.clientMessageID) == ["m1"], "a copy adds nothing, and nothing to show is no tile")
        #expect(engine.showsArtifact(clientMessageID: "m1") && !engine.showsArtifact(clientMessageID: "m2"))
        #expect(engine.session?.showsAgentLayout == true)
    }
}

struct TaoCallTilesTests {
    private func tiles(_ input: TaoCallTiles.Input) -> [TaoCallTile] {
        TaoCallTiles.derive(input, id: "m").tiles
    }

    @Test func attachmentsComeFirstThenImagesLinksAndTheCard() throws {
        let derived = tiles(.init(
            imageNames: ["route.png"],
            files: [.init(name: "route.pdf", detail: "1.2 MB", symbol: "doc")],
            text: "Here it is ![the map](https://maps.test/r.png)\nSee [the route](https://maps.apple.com/?q=1) or https://example.com/a.",
            buttons: []
        ))
        #expect(derived.map(\.label) == ["route.png", "route.pdf", "the map", "the route", "example.com", "Here it is"])
        #expect(derived[0].kind == .image(index: 0))
        #expect(derived[1].kind == .file(index: 0) && derived[1].detail == "1.2 MB")
        #expect(derived[2].kind == .remoteImage(URL(string: "https://maps.test/r.png")!))
        #expect(derived[3].kind == .link(URL(string: "https://maps.apple.com/?q=1")!) && derived[3].detail == "maps.apple.com")
        #expect(derived[4].kind == .link(URL(string: "https://example.com/a")!), "trailing punctuation is not the link's")
        guard case .card(let body, let isTruncated, let buttons) = derived[5].kind else {
            Issue.record("no card")
            return
        }
        #expect(body == ["See the route or https://example.com/a."] && !isTruncated && buttons.isEmpty)
        #expect(Set(derived.map(\.id)).count == derived.count)
    }

    @Test func aMessageThatIsOnlyALinkIsALinkTile() {
        let derived = tiles(.init(text: "[Deutsche Bahn](https://www.bahn.de/)"))
        #expect(derived.count == 1)
        #expect(derived.first?.label == "Deutsche Bahn" && derived.first?.iconName == "link")
        #expect(tiles(.init(text: "https://example.com/a")).map(\.label) == ["example.com"])
        // An inline image from a plain http address is a link, never a picture.
        let plain = tiles(.init(text: "![chart](http://charts.test/c.png)"))
        #expect(plain.map(\.kind) == [.link(URL(string: "http://charts.test/c.png")!)])
        #expect(plain.first?.label == "chart")
    }

    @Test func aCardHasATitleThreeLinesAndItsButtons() {
        let derived = tiles(.init(text: "## **Tomorrow**\nSunny\n\nWarm\nDry\nWindy", buttons: ["Hourly", "Weekend"]))
        #expect(derived.count == 1)
        #expect(derived.first?.label == "Tomorrow")
        #expect(derived.first?.kind == .card(body: ["Sunny", "Warm", "Dry"], isTruncated: true, buttons: ["Hourly", "Weekend"]))
        // Buttons alone still make a card.
        #expect(tiles(.init(buttons: ["Yes", "No"])).first?.kind == .card(body: [], isTruncated: false, buttons: ["Yes", "No"]))
        #expect(tiles(.init()).isEmpty)
    }

    @Test func aMessageShowsAtMostSixTiles() {
        let derived = TaoCallTiles.derive(.init(
            imageNames: ["1.jpg", "2.jpg", "3.jpg", "4.jpg"],
            files: [.init(name: "a.pdf", detail: "", symbol: "doc"), .init(name: "b.pdf", detail: "", symbol: "doc"),
                    .init(name: "c.pdf", detail: "", symbol: "doc")],
            text: "And a note"
        ), id: "m")
        #expect(derived.tiles.count == TaoCallTiles.perMessage)
        #expect(derived.hidden == 2)
        #expect(derived.tiles.map(\.label) == ["1.jpg", "2.jpg", "3.jpg", "4.jpg", "a.pdf", "b.pdf"])
    }
}

@MainActor
struct TaoCallSummaryWireTests {
    private func fields(_ json: String) -> TaoCallMessageFields {
        TaoCallMessageFields.from(plaintext: Data(json.utf8))
    }

    @Test func inCallAndTheSummaryAreReadLeniently() {
        #expect(fields(#"{"version":"v1","kind":"tao-silence-message","text":"x","in_call":{"call_id":"c1"}}"#).inCallID == "c1")
        #expect(fields(#"{"text":"x","in_call":{"call_id":7}}"#) == TaoCallMessageFields())
        #expect(fields(#"{"text":"x","in_call":{"call_id":""}}"#).inCallID == nil)
        // Never together with a call record or a summary.
        #expect(fields(#"{"text":"x","in_call":{"call_id":"c1"},"call":{"call_id":"c1","media":"audio","outcome":"answered"}}"#).inCallID == nil)

        let summary = fields(#"""
        {"text":"**What we covered**","in_call":{"call_id":"c1"},
         "call_summary":{"call_id":"c1","duration_ms":204000,"artifacts":["a1","",7,"a2"]}}
        """#)
        #expect(summary.inCallID == nil)
        #expect(summary.summary == TaoCallSummary(callID: "c1", durationMs: 204_000, artifacts: []),
                "a list with a non-string is no list")
        let clean = fields(#"{"text":"x","call_summary":{"call_id":"c1","duration_ms":"long","artifacts":["a1","","a2"]}}"#)
        #expect(clean.summary == TaoCallSummary(callID: "c1", durationMs: nil, artifacts: ["a1", "a2"]))
        let many = (0..<60).map { "\"id\($0)\"" }.joined(separator: ",")
        #expect(fields(#"{"text":"x","call_summary":{"call_id":"c1","artifacts":[\#(many)]}}"#).summary?.artifacts.count == 50)
    }

    @Test func theHeaderSaysTheLengthWhenItIsKnown() {
        #expect(TaoCallSummary(callID: "c", durationMs: 204_000).title == "Call summary · 3:24")
        #expect(TaoCallSummary(callID: "c").title == "Call summary")
    }

    @Test func onlyABotThatTakesCallsOffersACall() throws {
        #expect(TaoCalls.offersCall(isBot: false, acceptsCalls: nil))
        #expect(TaoCalls.offersCall(isBot: true, acceptsCalls: true))
        #expect(!TaoCalls.offersCall(isBot: true, acceptsCalls: false))
        #expect(!TaoCalls.offersCall(isBot: true, acceptsCalls: nil), "a broker that does not say reads as no")

        func roster(_ extra: String) throws -> RosterContactPayload {
            try JSONDecoder().decode(RosterContactPayload.self, from: Data(#"""
            {"account_id":"bot","display_name":"Wika","signing_public_key":"s","encryption_public_key":"e",
             "active_device_ids":[],"kind":"bot","created_at":1,"updated_at":2\#(extra)}
            """#.utf8))
        }
        #expect(try roster(#","accepts_calls":true"#).acceptsCalls == true)
        #expect(try roster("").acceptsCalls == nil)
        #expect(TaoClientModel.debugContact(fromRoster: try roster(#","accepts_calls":true"#)).acceptsCalls == true)
        #expect(TaoClientModel.debugContact(fromRoster: try roster("")).acceptsCalls == false)
        let account = try JSONDecoder().decode(AccountPublicPayload.self, from: Data(#"""
        {"account_id":"bot","signing_public_key":"s","encryption_public_key":"e","active_device_ids":[],"accepts_calls":true}
        """#.utf8))
        #expect(account.acceptsCalls == true)
    }
}

@MainActor
struct TaoCallAgentModelTests {
    private func envelope(_ payload: [String: Any], from sender: TaoAccount, to recipient: TaoAccount,
                          sequence: Int) throws -> MessageEnvelopePayload {
        var envelope = try sender.messageEnvelope(
            senderDeviceID: "elsewhere",
            recipientAccountID: recipient.accountID,
            recipientEncryptionPublicKey: recipient.encryptionPublicKey,
            plaintext: JSONSerialization.data(withJSONObject: payload)
        )
        envelope.serverSequence = sequence
        return envelope
    }

    private func message(_ id: String, _ text: String, inCall callID: String? = nil,
                         summary: [String: Any]? = nil) -> [String: Any] {
        var payload: [String: Any] = ["version": "v1", "kind": "tao-silence-message", "client_message_id": id, "text": text]
        if let callID { payload["in_call"] = ["call_id": callID] }
        if let summary { payload["call_summary"] = summary }
        return payload
    }

    /// A hermetic model signed in, with Wika (a bot) and Anna, on a call with Wika.
    private func model(wika: TaoAccount, anna: TaoAccount) throws -> (TaoClientModel, TaoAccount) {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [
            .init("Wika", wika.accountID, isBot: true, signingPublicKey: wika.signingPublicKey),
            .init("Anna", anna.accountID, signingPublicKey: anna.signingPublicKey),
        ], messages: [])
        model.calls.debugPresent(TaoCallSession(id: "call-1", uuid: UUID(), peerAccountID: wika.accountID,
                                                peerName: "Wika", isOutgoing: true, phase: .talking,
                                                talkingSince: Date(), key: Vector.callKey))
        return (model, try #require(model.account))
    }

    @Test func aMessageInTheCallBecomesTilesAndStaysInTheChatRead() async throws {
        let wika = TaoAccount.generate()
        let anna = TaoAccount.generate()
        let (model, me) = try model(wika: wika, anna: anna)
        let envelopes = [
            try envelope(message("a1", "[The route](https://maps.apple.com/?q=1)", inCall: "call-1"), from: wika, to: me, sequence: 1),
            try envelope(message("a2", "From another call", inCall: "call-0"), from: wika, to: me, sequence: 2),
            try envelope(message("a3", "Just a message"), from: wika, to: me, sequence: 3),
            try envelope(message("a4", "Not the peer", inCall: "call-1"), from: anna, to: me, sequence: 4),
        ]
        let inbox = try JSON.data(InboxResponsePayload(messages: envelopes.enumerated().map {
            InboxMessagePayload(deliveryID: "delivery-\($0.offset)", deviceID: model.deviceID, envelope: $0.element)
        }))
        model.debugSetRequestHandler { method, path, body in
            if method == "GET", path.hasPrefix("/v1/inbox/") { return inbox }
            if path.hasSuffix("/ack") {
                let acked = try JSONDecoder().decode(AckRequestPayload.self, from: body).messageIDs
                return try JSON.data(AckResponsePayload(ackedMessageIDs: acked))
            }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }

        _ = try await model.debugPollSavedInbox()

        let artifacts = try #require(model.calls.session?.artifacts)
        #expect(artifacts.map(\.clientMessageID) == ["a1"])
        #expect(artifacts.first?.tiles.map(\.label) == ["The route"])
        let chat = model.messages(for: wika.accountID)
        #expect(chat.map(\.clientMessageID) == ["a1", "a2", "a3"], "the artifact is an ordinary message too")
        #expect(model.callArtifactMessage(artifacts[0])?.clientMessageID == "a1")
        #expect(model.unreadCount(for: wika.accountID) == 2, "what the call screen showed is read")
        #expect(model.messages(for: anna.accountID).map(\.clientMessageID) == ["a4"])
        #expect(model.unreadCount(for: anna.accountID) == 1)
    }

    @Test func theSummaryKeepsItsChipsAndSurvivesARelaunch() throws {
        let wika = TaoAccount.generate()
        let anna = TaoAccount.generate()
        let (model, me) = try model(wika: wika, anna: anna)
        model.debugIngestHistoryEnvelope(try envelope(message("a1", "", inCall: "call-1").merging(
            ["attachments": [["kind": "file", "filename": "Timetable.pdf", "mime_type": "application/pdf",
                              "data": Data("%PDF".utf8).base64URLString()]]]) { $1 },
            from: wika, to: me, sequence: 1))
        model.debugIngestHistoryEnvelope(try envelope(message("a2", "**Tomorrow**\nSunny"), from: wika, to: me, sequence: 2))
        model.debugIngestHistoryEnvelope(try envelope(message(
            "s1", "**What we covered**\n- The weather",
            summary: ["call_id": "call-1", "duration_ms": 204_000, "artifacts": ["a1", "missing", "a2"]]
        ), from: wika, to: me, sequence: 3))

        let row = try #require(model.messages(for: wika.accountID).last)
        let summary = try #require(row.callSummary)
        #expect(summary.callID == "call-1" && summary.durationMs == 204_000)
        #expect(row.text == "**What we covered**\n- The weather", "the text is the summary itself")
        let chips = model.callSummaryChips(summary, contactID: wika.accountID)
        #expect(chips.map(\.label) == ["Timetable.pdf", "Tomorrow"], "an id the chat does not have is left out")
        #expect(chips.map(\.symbol) == ["doc", "text.alignleft"])
        #expect(try TaoClientModel.debugSnapshotRoundTrip(row).callSummary == summary)
        // A history message is never a tile: only the live inbox feeds the call screen.
        #expect(model.calls.session?.artifacts.isEmpty == true)
    }
}
