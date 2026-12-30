//
//  TaoCallAgent.swift
//  TaoS
//
//  Calls to bots that talk, shared by the Mac and the iPhone:
//  the sealed call data packets on topic `tao.call` (docs/protocol.md "Call data packets"), the
//  agent's state and captions they carry, the messages a bot shows during a call (`in_call`, "Messages
//  in a call") with the tiles the call screen draws for them, and the summary after the call
//  (`call_summary`, "The call summary").
//
//  Nothing here knows a model or a view: each model turns its own chat message into
//  `TaoCallTiles.Input`, and each platform draws the tiles its own way.
//

import CryptoKit
import Foundation
import SwiftUI

// MARK: - Call data packets

/// docs/protocol.md "Call data packets": small JSON objects next to the audio, sealed with a key both
/// parties derive from the call key, so LiveKit relays them without being able to read them.
nonisolated enum TaoCallData {
    static let topic = "tao.call"
    static let version: UInt8 = 0x01
    static let label = "tao-silence:call-data:v1"
    /// A sealed packet is at most 4 KiB.
    static let maxPacketBytes = 4096
    private static let nonceBytes = 12
    private static let tagBytes = 16

    /// HKDF-SHA256 of the call key, salted with the call id.
    static func dataKey(callKey: String, callID: String) throws -> SymmetricKey {
        let ikm = try Data(base64URL: callKey)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: Data(callID.utf8),
            info: Data(label.utf8),
            outputByteCount: 32
        )
    }

    /// The sender's room identity is authenticated, so a packet cannot pass as another participant's.
    static func additionalData(callID: String, senderIdentity: String) -> Data {
        Data("\(label)\n\(callID)\n\(senderIdentity)".utf8)
    }

    /// `0x01 || nonce || AES-256-GCM(plaintext) || tag`. `nonce` is for the test vector only.
    static func seal(_ plaintext: Data, callKey: String, callID: String, senderIdentity: String,
                     nonce: Data? = nil) throws -> Data {
        let key = try dataKey(callKey: callKey, callID: callID)
        let sealed = try AES.GCM.seal(
            plaintext, using: key,
            nonce: AES.GCM.Nonce(data: nonce ?? Data.secureRandom(count: nonceBytes)),
            authenticating: additionalData(callID: callID, senderIdentity: senderIdentity)
        )
        var packet = Data([version])
        packet.append(contentsOf: sealed.nonce)
        packet.append(sealed.ciphertext)
        packet.append(sealed.tag)
        return packet
    }

    /// The plaintext of a packet from `senderIdentity`, or nil: another version, another call,
    /// another sender, a wrong key or a damaged packet all fail the same way.
    static func open(_ packet: Data, callKey: String, callID: String, senderIdentity: String) -> Data? {
        let bytes = [UInt8](packet)
        guard bytes.count >= 1 + nonceBytes + tagBytes, bytes.count <= maxPacketBytes,
              bytes[0] == version,
              let key = try? dataKey(callKey: callKey, callID: callID),
              let nonce = try? AES.GCM.Nonce(data: bytes[1..<(1 + nonceBytes)]),
              let box = try? AES.GCM.SealedBox(
                  nonce: nonce,
                  ciphertext: bytes[(1 + nonceBytes)..<(bytes.count - tagBytes)],
                  tag: bytes[(bytes.count - tagBytes)...]
              ) else { return nil }
        return try? AES.GCM.open(box, using: key,
                                 authenticating: additionalData(callID: callID, senderIdentity: senderIdentity))
    }
}

/// One opened packet. Unknown types and fields are ignored; a field of the wrong type reads as absent.
nonisolated struct TaoCallDataEvent: Decodable, Equatable, Sendable {
    var seq: Int
    var type: String
    var state: String?
    var turn: Int?
    var role: String?
    var text: String?
    var interrupted: Bool?

    enum CodingKeys: String, CodingKey { case seq, type, state, turn, role, text, interrupted }

    init(seq: Int, type: String, state: String? = nil, turn: Int? = nil, role: String? = nil,
         text: String? = nil, interrupted: Bool? = nil) {
        self.seq = seq
        self.type = type
        self.state = state
        self.turn = turn
        self.role = role
        self.text = text
        self.interrupted = interrupted
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seq = try container.decode(Int.self, forKey: .seq)
        type = try container.decode(String.self, forKey: .type)
        state = (try? container.decodeIfPresent(String.self, forKey: .state)) ?? nil
        turn = (try? container.decodeIfPresent(Int.self, forKey: .turn)) ?? nil
        role = (try? container.decodeIfPresent(String.self, forKey: .role)) ?? nil
        text = (try? container.decodeIfPresent(String.self, forKey: .text)) ?? nil
        interrupted = (try? container.decodeIfPresent(Bool.self, forKey: .interrupted)) ?? nil
    }
}

/// What this side sends: only `interrupt`.
nonisolated struct TaoCallInterruptPacket: Encodable {
    var seq: Int
    var type = "interrupt"
    var turn: Int
}

/// Takes packets only from the call's peer (an identity `peer_account_id:…`), and from each sender
/// only a `seq` above the last one it took.
nonisolated struct TaoCallDataReceiver: Sendable {
    let callKey: String
    let callID: String
    let peerAccountID: String
    private(set) var lastSequence: [String: Int] = [:]

    init(callKey: String, callID: String, peerAccountID: String) {
        self.callKey = callKey
        self.callID = callID
        self.peerAccountID = peerAccountID
    }

    mutating func open(_ packet: Data, from senderIdentity: String) -> TaoCallDataEvent? {
        guard senderIdentity.hasPrefix(peerAccountID + ":"),
              let plaintext = TaoCallData.open(packet, callKey: callKey, callID: callID, senderIdentity: senderIdentity),
              let event = try? JSONDecoder().decode(TaoCallDataEvent.self, from: plaintext),
              event.seq > lastSequence[senderIdentity, default: 0] else { return nil }
        lastSequence[senderIdentity] = event.seq
        return event
    }
}

// MARK: - The agent

enum TaoCallAgentState: String, Equatable, Sendable {
    case listening, thinking, speaking
}

/// The peer is a call agent (a bot that talks): what it said it is doing, and the last lines heard
/// and spoken. nil on a session until the first `hello` or `state`: a call with a person never has one.
struct TaoCallAgent: Equatable, Sendable {
    var state: TaoCallAgentState = .listening
    /// The caller's utterances, from 1; the greeting is turn 0.
    var turn = 0
    /// The last `user` caption: what the agent heard.
    var heard: String?
    /// The agent's sentence being spoken, or the part heard of the one cut off.
    var saying: String?
    var wasInterrupted = false

    static let captionLimit = 500

    /// The person may cut it off while it thinks or speaks.
    var canInterrupt: Bool { state == .thinking || state == .speaking }

    var stateText: String { Self.text(of: state) }

    static func text(of state: TaoCallAgentState) -> String {
        switch state {
        case .listening:
            String(localized: "Listening", comment: "Call status of a bot that waits for the caller to talk")
        case .thinking:
            String(localized: "Thinking…", comment: "Call status of a bot that is working on its answer")
        case .speaking:
            String(localized: "Speaking", comment: "Call status of a bot that is talking")
        }
    }

    /// Applies one event; caption texts are trimmed and capped.
    mutating func apply(_ event: TaoCallDataEvent) {
        switch event.type {
        case "state":
            if let state = event.state.flatMap(TaoCallAgentState.init(rawValue:)) {
                self.state = state
            }
            if let turn = event.turn { self.turn = turn }
        case "caption":
            let text = String((event.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(Self.captionLimit))
            guard !text.isEmpty else { return }
            switch event.role {
            case "user":
                // A new utterance: what the agent said before it is over.
                heard = text
                saying = nil
                wasInterrupted = false
                if let turn = event.turn { self.turn = max(self.turn, turn) }
            case "agent":
                saying = text
                wasInterrupted = event.interrupted == true
            default:
                break
            }
        default:
            break
        }
    }

    /// A session learns the peer is an agent from the first valid `hello` or `state`; anything else
    /// before that changes nothing.
    static func applying(_ event: TaoCallDataEvent, to agent: TaoCallAgent?) -> TaoCallAgent? {
        guard var agent = agent ?? (event.type == "hello" || event.type == "state" ? TaoCallAgent() : nil) else {
            return nil
        }
        agent.apply(event)
        return agent
    }
}

// MARK: - Messages in a call, and the summary

/// The `in_call` and `call_summary` objects of a decrypted `tao-silence-message`, read leniently:
/// a malformed one costs only itself, never the message. `in_call` never counts next to a call
/// record or a summary.
nonisolated struct TaoCallMessageFields: Equatable, Sendable {
    var inCallID: String?
    var summary: TaoCallSummary?

    static func from(plaintext: Data) -> TaoCallMessageFields {
        guard let probe = try? JSONDecoder().decode(Probe.self, from: plaintext) else {
            return TaoCallMessageFields()
        }
        let inCall = probe.hasCall || probe.summary != nil ? nil : probe.inCallID
        return TaoCallMessageFields(inCallID: inCall?.nilIfEmpty, summary: probe.summary)
    }

    private struct Probe: Decodable {
        var inCallID: String?
        var summary: TaoCallSummary?
        var hasCall = false

        enum CodingKeys: String, CodingKey {
            case inCall = "in_call"
            case summary = "call_summary"
            case call
        }

        struct InCall: Decodable {
            var callID: String
            enum CodingKeys: String, CodingKey { case callID = "call_id" }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            inCallID = ((try? container.decodeIfPresent(InCall.self, forKey: .inCall)) ?? nil)?.callID
            summary = (try? container.decodeIfPresent(TaoCallSummary.self, forKey: .summary)) ?? nil
            hasCall = container.contains(.call)
        }
    }
}

/// docs/protocol.md "The call summary": sent once by the bot after a call it answered.
nonisolated struct TaoCallSummary: Codable, Hashable, Sendable {
    var callID: String
    var durationMs: Int?
    /// The `client_message_id`s of the call's `in_call` messages, in the order they were sent.
    var artifacts: [String]

    static let artifactLimit = 50

    enum CodingKeys: String, CodingKey {
        case callID = "call_id"
        case durationMs = "duration_ms"
        case artifacts
    }

    init(callID: String, durationMs: Int? = nil, artifacts: [String] = []) {
        self.callID = callID
        self.durationMs = durationMs
        self.artifacts = artifacts
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        callID = (try? container.decodeIfPresent(String.self, forKey: .callID)) ?? ""
        durationMs = (try? container.decodeIfPresent(Int.self, forKey: .durationMs)) ?? nil
        let ids = (try? container.decodeIfPresent([String].self, forKey: .artifacts)) ?? nil
        artifacts = Array((ids ?? []).filter { !$0.isEmpty }.prefix(Self.artifactLimit))
    }

    /// "Call summary · 3:24", or "Call summary" without a length.
    var title: String {
        guard let durationMs else {
            return String(localized: "Call summary", comment: "Header of a bot's summary of a call")
        }
        let duration = TaoCallRecord.durationText(milliseconds: durationMs)
        return String(localized: "Call summary · \(duration)", comment: "Header of a bot's summary of a call, with the call's length")
    }
}

/// The strings the call screen and the summary card share.
enum TaoCallAgentStrings {
    static var interrupt: String {
        String(localized: "Interrupt", comment: "Button, help and accessibility action: cut a talking bot off in a call")
    }
    static var interrupted: String {
        String(localized: "Interrupted", comment: "Shown after a bot's sentence that the caller cut off")
    }
    static func heard(_ text: String) -> String {
        String(localized: "You: \(text)", comment: "Call screen: what the bot heard the caller say")
    }
    static var sharedDuringCall: String {
        String(localized: "Shared during the call", comment: "Label of what a bot showed during a call: the call screen's strip and the summary's chips")
    }
    static func sharedDuringCall(count: Int) -> String {
        String(localized: "Shared during the call: \(count)", comment: "Accessibility label of the call screen's strip of what a bot showed, with how many")
    }
    static func more(_ count: Int) -> String {
        String(localized: "+\(count) more", comment: "Call screen: tiles of a message that are not shown")
    }
    static var showInChat: String {
        String(localized: "Show in Chat", comment: "Menu item: open the chat at this message")
    }
    static var copyLink: String {
        String(localized: "Copy Link", comment: "Menu item: copy a link")
    }
}

// MARK: - Tiles

/// One thing the call screen shows of a message.
nonisolated struct TaoCallTile: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        /// The message's photo at this index (its first photo is 0).
        case image(index: Int)
        /// An inline markdown image from an https address.
        case remoteImage(URL)
        /// An attachment that is not a photo: `index` into the input's files.
        case file(index: Int)
        case link(URL)
        /// The text, as a card: its first line is the title.
        case card(body: [String], isTruncated: Bool, buttons: [String])
    }

    let id: String
    let kind: Kind
    /// The tile's name: a file name, a link's text or host, a card's title.
    let label: String
    /// Under the label: a file's size, a link's host.
    var detail: String? = nil
    /// The SF Symbol of a file or a link.
    var symbol: String? = nil

    /// The symbol a chip or a small tile shows for it.
    var iconName: String {
        switch kind {
        case .image, .remoteImage: "photo"
        case .file: symbol ?? "doc"
        case .link: "link"
        case .card: "text.alignleft"
        }
    }

    var isImage: Bool {
        switch kind {
        case .image, .remoteImage: true
        default: false
        }
    }
}

/// One chip of a call summary: the message it leads to and how it is labelled.
nonisolated struct TaoCallSummaryChip: Identifiable, Hashable, Sendable {
    let messageID: UUID
    let label: String
    let symbol: String

    var id: UUID { messageID }
}

/// The tiles of one message on the call screen.
struct TaoCallArtifact: Identifiable, Equatable, Sendable {
    let clientMessageID: String
    /// The chat message's local id, for its photos and files and for Show in Chat.
    let messageID: UUID
    let contactID: String
    var tiles: [TaoCallTile]
    /// Tiles past the cap, shown as "+N more".
    var hiddenTileCount = 0

    var id: String { clientMessageID }
}

nonisolated enum TaoCallTiles {
    static let perMessage = 6
    static let cardLines = 3

    struct File: Sendable {
        var name: String
        var detail: String
        var symbol: String
        /// The message's voice note, which the Walkie-Talkie plays rather than shows.
        var isVoiceNote = false
    }

    /// What a model hands over of a chat message: its photos' names, its other attachments, the text
    /// with the button markup taken out, and the buttons' titles.
    struct Input: Sendable {
        var imageNames: [String] = []
        var files: [File] = []
        var text: String = ""
        var buttons: [String] = []
    }

    /// §6.2: each attachment, each inline https image, each link, then the rest of the text as a
    /// card — at most `perMessage`, the rest counted.
    static func derive(_ input: Input, id: String) -> (tiles: [TaoCallTile], hidden: Int) {
        var tiles: [TaoCallTile] = []
        func add(_ kind: TaoCallTile.Kind, label: String, detail: String? = nil, symbol: String? = nil) {
            tiles.append(TaoCallTile(id: "\(id)#\(tiles.count)", kind: kind, label: label, detail: detail, symbol: symbol))
        }
        for (index, name) in input.imageNames.enumerated() {
            add(.image(index: index), label: name.nilIfEmpty ?? photoWord)
        }
        for (index, file) in input.files.enumerated() {
            add(.file(index: index), label: file.name, detail: file.detail, symbol: file.symbol)
        }
        let markdown = TaoCallMarkdown(input.text)
        for image in markdown.images {
            add(.remoteImage(image.url), label: image.alt.nilIfEmpty ?? image.url.host() ?? image.url.absoluteString)
        }
        for link in markdown.links {
            let host = link.url.host() ?? link.url.absoluteString
            add(.link(link.url), label: link.text.nilIfEmpty ?? host, detail: host, symbol: "link")
        }
        if let card = markdown.card {
            let body = Array(card.lines.dropFirst().prefix(cardLines))
            add(.card(body: body, isTruncated: card.lines.count > cardLines + 1, buttons: input.buttons),
                label: card.lines[0], symbol: "text.alignleft")
        } else if !input.buttons.isEmpty {
            // Buttons with nothing else to hang on: a card titled by the first one.
            add(.card(body: [], isTruncated: false, buttons: input.buttons), label: input.buttons[0], symbol: "text.alignleft")
        }
        let hidden = max(0, tiles.count - perMessage)
        return (Array(tiles.prefix(perMessage)), hidden)
    }

    private static var photoWord: String {
        String(localized: "Photo", comment: "Preview of an image message with no text")
    }
}

// MARK: - The Walkie-Talkie's tiles (docs/client-ui.md §4.19 "Tiles")

/// What the Walkie-Talkie shows of the messages that arrive while it is open: the call screen's
/// tiles, the newest message on top, for the last few messages.
enum TaoWalkieTiles {
    /// How many messages keep their tiles; an older one leaves the screen (it stays in the chat).
    static let messageLimit = 8

    /// The walkie already plays a voice note and reads text aloud, so a message goes on its screen
    /// only with something to look at or press: a photo, a file that is not its voice note, an
    /// inline picture, a link, or buttons. Its tiles are then all of it, the text's card included.
    static func shows(_ input: TaoCallTiles.Input) -> Bool {
        if !input.imageNames.isEmpty || input.files.contains(where: { !$0.isVoiceNote }) || !input.buttons.isEmpty {
            return true
        }
        let markdown = TaoCallMarkdown(input.text)
        return !markdown.images.isEmpty || !markdown.links.isEmpty
    }

    /// `list` with `artifact` on top and at most `messageLimit` messages; a message already there is
    /// updated where it is (a second copy, or a stream that finished).
    static func adding(_ artifact: TaoCallArtifact, to list: [TaoCallArtifact]) -> [TaoCallArtifact] {
        var list = list
        if let index = list.firstIndex(where: { $0.clientMessageID == artifact.clientMessageID }) {
            list[index] = artifact
            return list
        }
        list.insert(artifact, at: 0)
        return Array(list.prefix(messageLimit))
    }

    static func sharedCount(_ count: Int) -> String {
        String(localized: "Shared in Walkie-Talkie: \(count)",
               comment: "Accessibility label of the Walkie-Talkie's list of what arrived while it is open, with how many")
    }
}

/// Just enough markdown for the tiles: inline images, links and bare URLs, and the text left over as
/// plain lines.
nonisolated struct TaoCallMarkdown {
    struct Image { var alt: String; var url: URL }
    struct Link { var text: String; var url: URL }
    struct Card { var lines: [String] }

    private(set) var images: [Image] = []
    private(set) var links: [Link] = []
    private(set) var card: Card?

    // `![alt](http(s)://…)`, `[text](http(s)://…)` with an optional title, and a bare http(s) URL.
    private static let imagePattern = try! NSRegularExpression(
        pattern: #"!\[([^\]]*)\]\(\s*<?(https?://[^\s)>]+)>?(?:\s+"[^"]*")?\s*\)"#)
    private static let linkPattern = try! NSRegularExpression(
        pattern: #"\[([^\]]+)\]\(\s*<?(https?://[^\s)>]+)>?(?:\s+"[^"]*")?\s*\)"#)
    private static let barePattern = try! NSRegularExpression(pattern: #"https?://[^\s<>()\[\]"]+"#)

    init(_ source: String) {
        var text = source
        var seen: Set<URL> = []
        for match in Self.matches(Self.imagePattern, in: text) {
            guard let url = URL(string: match[2]) else { continue }
            // Only an https picture is shown; one from a plain http address is a link to it.
            if url.scheme?.lowercased() == "https" {
                images.append(Image(alt: match[1], url: url))
            } else if seen.insert(url).inserted {
                links.append(Link(text: Self.plain(match[1]), url: url))
            }
        }
        text = Self.replacing(Self.imagePattern, in: text, with: "")
        for match in Self.matches(Self.linkPattern, in: text) {
            if let url = URL(string: match[2]), seen.insert(url).inserted {
                links.append(Link(text: Self.plain(match[1]), url: url))
            }
        }
        // The card keeps a markdown link's text and drops its address.
        let withoutLinkTargets = Self.replacing(Self.linkPattern, in: text, with: "$1")
        for match in Self.matches(Self.barePattern, in: Self.replacing(Self.linkPattern, in: text, with: "")) {
            let trimmed = match[0].trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?'”’»"))
            if let url = URL(string: trimmed), url.host() != nil, seen.insert(url).inserted {
                links.append(Link(text: "", url: url))
            }
        }
        // A text that is nothing but its links has no card.
        let remainder = Self.replacing(Self.barePattern, in: Self.replacing(Self.linkPattern, in: text, with: ""), with: "")
        let hasWords = remainder.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        let lines = withoutLinkTargets
            .components(separatedBy: .newlines)
            .map(Self.plain)
            .filter { !$0.isEmpty }
        if hasWords, !lines.isEmpty {
            card = Card(lines: lines)
        }
    }

    /// One line without its markdown marks: headings, emphasis, inline code, quotes.
    static func plain(_ line: String) -> String {
        var text = line.trimmingCharacters(in: .whitespaces)
        while text.hasPrefix("#") { text.removeFirst() }
        if text.hasPrefix(">") { text.removeFirst() }
        if text.hasPrefix("```") { return "" }
        for mark in ["**", "__", "`", "~~"] {
            text = text.replacingOccurrences(of: mark, with: "")
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private static func matches(_ pattern: NSRegularExpression, in text: String) -> [[String]] {
        let range = NSRange(text.startIndex..., in: text)
        return pattern.matches(in: text, range: range).map { match in
            (0..<match.numberOfRanges).map { index in
                Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
            }
        }
    }

    private static func replacing(_ pattern: NSRegularExpression, in text: String, with template: String) -> String {
        pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}

// MARK: - The summary card

/// "📞 Call summary · 3:24" over a summary's text.
struct TaoCallSummaryHeader: View {
    let summary: TaoCallSummary

    var body: some View {
        Text(verbatim: "📞 " + summary.title)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }
}

/// "Shared during the call" and a chip for each message the chat still has; a tap shows it in the chat.
struct TaoCallSummaryChips: View {
    let chips: [TaoCallSummaryChip]
    let tint: Color
    let open: (UUID) -> Void

    var body: some View {
        if !chips.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(TaoCallAgentStrings.sharedDuringCall)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(chips) { chip in
                            Button {
                                open(chip.messageID)
                            } label: {
                                Label(chip.label, systemImage: chip.symbol)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: 180)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(tint.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint(Text(TaoCallAgentStrings.showInChat))
                        }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(TaoCallAgentStrings.sharedDuringCall(count: chips.count)))
        }
    }
}
