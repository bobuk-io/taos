//
//  TaoSharedCalls.swift
//  TaoS
//
//  Shared call-host, call-record, call-artifact, and call-summary logic for both
//  macOS (`TaoClientModel`) and iOS (`TaoIOSModel`).
//

import Foundation

/// Shared call host surface that both `TaoClientModel` and `TaoIOSModel` conform to.
@MainActor
protocol TaoSharedCallModel: TaoCallHost {
    associatedtype Contact: TaoSharedContact
    associatedtype Message: TaoSharedMessage

    var isHermeticLaunch: Bool { get }
    var account: TaoAccount? { get }
    var deviceID: String { get }
    var supportsCalls: Bool { get }
    var calls: TaoCallEngine { get }
    var contacts: [Contact] { get }
    var messagesByContact: [String: [Message]] { get }
    var status: String { get set }

    func isFrozenContact(_ accountID: String) -> Bool
    func isBlocked(_ accountID: String) -> Bool
    func signingKey(for accountID: String) async -> String?
    func lookUpSigner(_ accountID: String) async -> TaoSignerLookup
    func signedRequest<T: Decodable>(method: String, path: String, body: Data, query: String) async throws -> T
    @discardableResult func appendMessage(_ message: Message) -> Bool
    func sendMessage(_ plaintext: Data, to contact: Contact, pushBehavior: String?) async throws -> SendMessageResponsePayload
    func markMessageSent(messageID: UUID, transportMessageID: String, serverSequence: Int?)
    func sendSelfSyncMessage(_ plaintext: Data) async throws -> SendMessageResponsePayload
}

extension TaoSharedCallModel {
    var callAccount: TaoAccount? {
        isHermeticLaunch ? nil : account
    }

    var callDeviceID: String { deviceID }

    func callRequest<T: Decodable>(method: String, path: String, body: Data) async throws -> T {
        try await signedRequest(method: method, path: path, body: body, query: "")
    }

    func callPeer(accountID: String) -> TaoCallPeer? {
        guard let contact = contacts.first(where: { $0.accountID == accountID && !$0.isSharedChat }),
              !contact.encryptionPublicKey.isEmpty else { return nil }
        // docs/client.md "Several accounts": the call screen, CallKit and the Mac's card say whose call it is.
        let name = scope.titleAmongSeveral.map { contact.displayName + " · " + $0 } ?? contact.displayName
        return TaoCallPeer(accountID: contact.accountID, name: name,
                           encryptionPublicKey: contact.encryptionPublicKey,
                           signingPublicKey: contact.signingPublicKey)
    }

    /// Asked when the invite failed under the caller's pinned key: the broker first, for a caller that
    /// reissued its keys since (docs/client.md "Key rotation", Contacts).
    func callSigningKey(for accountID: String) async -> String? {
        if await lookUpSigner(accountID) == .unreachable { return nil }
        return await signingKey(for: accountID)
    }

    func callIsBlocked(_ accountID: String) -> Bool { isBlocked(accountID) }

    /// Every status line is also an Activity-log entry.
    func callNote(_ line: String) { status = line }

    /// Whether the chat offers a call to this contact: a person, or a bot that takes calls
    /// (`accepts_calls`), not Saved Messages, We, or a group, on a broker that has calls.
    func canCall(_ contact: Contact) -> Bool {
        supportsCalls && !contact.isSharedChat && contact.accountID != account?.accountID
            && !contact.encryptionPublicKey.isEmpty
            // docs/client.md "Frozen accounts": no call button for a switched-off contact.
            && !isFrozenContact(contact.accountID)
            && TaoCalls.offersCall(isBot: contact.isBot, acceptsCalls: contact.acceptsCalls)
    }

    /// Whether the chat offers a video call: the broker lists `calls-video`, and the contact is a
    /// person. Bots are voice only.
    func canVideoCall(_ contact: Contact) -> Bool {
        canCall(contact) && !contact.isBot && calls.serverSupportsVideo
    }

    func startCall(to contact: Contact, video: Bool = false) {
        guard video ? canVideoCall(contact) : canCall(contact) else { return }
        Task { await calls.call(accountID: contact.accountID, video: video) }
    }

    /// The caller's line in the chat: shown here at once, then sent to the callee (the missed-call
    /// notification when they did not answer) and to this account's other devices.
    func recordCall(_ record: TaoCallRecord, peerAccountID: String) async {
        guard let contact = contacts.first(where: { $0.accountID == peerAccountID }) else { return }
        let clientMessageID = UUID().uuidString
        // Not `.pending`: the outbox would resend a pending row as the plain text of its label.
        let local = Message.makeCallRecordMessage(
            contactID: contact.id,
            text: record.label(isOutgoing: true),
            clientMessageID: clientMessageID
        )
        _ = appendMessage(local)
        do {
            let missed = record.isMissedByCallee
            let response = try await sendMessage(
                record.messagePlaintext(clientMessageID: clientMessageID),
                to: contact,
                pushBehavior: missed ? "notify" : "suppress"
            )
            markMessageSent(messageID: local.id, transportMessageID: response.messageID,
                            serverSequence: response.serverSequence)
            _ = try await sendSelfSyncMessage(
                record.messagePlaintext(clientMessageID: clientMessageID, syncRecipientAccountID: contact.accountID)
            )
        } catch {
            status = String(localized: "Call message failed: \(error.localizedDescription)", comment: "Status line; the last argument is the reason")
        }
    }

    // MARK: Calls with an agent

    /// The tiles the call screen draws of a message the peer showed during the call.
    func callArtifact(for message: Message) -> TaoCallArtifact? {
        guard let clientMessageID = message.clientMessageID else { return nil }
        let derived = TaoCallTiles.derive(callTilesInput(message), id: clientMessageID)
        guard !derived.tiles.isEmpty else { return nil }
        return TaoCallArtifact(clientMessageID: clientMessageID, messageID: message.id, contactID: message.contactID,
                               tiles: derived.tiles, hiddenTileCount: derived.hidden)
    }

    /// A message as the tiles see it: the voice note first among the files, then the other files.
    func callTilesInput(_ message: Message) -> TaoCallTiles.Input {
        var files: [TaoCallTiles.File] = []
        if let audio = message.audio {
            files.append(.init(name: audio.filename, detail: audio.callTileDetail, symbol: "waveform", isVoiceNote: true))
        }
        for file in message.files {
            files.append(.init(name: file.filename, detail: file.sizeDescription, symbol: file.systemImageName))
        }
        return .init(imageNames: message.images.map(\.filename), files: files, text: message.parsedVisibleText,
                     buttons: message.parsedButtons.filter { !$0.opensMiniApp }.map(\.title))
    }

    /// The chat message behind a tile, while it is still in the chat: by its local id, or by its
    /// `client_message_id` when the copy the tile was made of is not the one the chat kept.
    func callArtifactMessage(_ artifact: TaoCallArtifact) -> Message? {
        let messages = messagesByContact[artifact.contactID, default: []]
        return messages.first { $0.id == artifact.messageID }
            ?? messages.first { $0.clientMessageID == artifact.clientMessageID }
    }

    /// The attachment a file tile stands for: the voice note, or one of the files.
    func callTileAttachment(_ message: Message, fileIndex: Int)
        -> (audio: Message.AudioAttachment?, file: Message.FileAttachment?) {
        if let audio = message.audio {
            if fileIndex == 0 { return (audio, nil) }
            return (nil, message.files.indices.contains(fileIndex - 1) ? message.files[fileIndex - 1] : nil)
        }
        return (nil, message.files.indices.contains(fileIndex) ? message.files[fileIndex] : nil)
    }

    /// The summary's chips: one for each of the call's messages this chat still has, labelled like its
    /// first tile (docs/protocol.md "The call summary"). Ids it does not have are left out.
    func callSummaryChips(_ summary: TaoCallSummary, contactID: String) -> [TaoCallSummaryChip] {
        let messages = messagesByContact[contactID, default: []]
        return summary.artifacts.compactMap { id in
            guard let message = messages.first(where: { $0.clientMessageID == id }),
                  let tile = TaoCallTiles.derive(callTilesInput(message), id: id).tiles.first else { return nil }
            return TaoCallSummaryChip(messageID: message.id, label: tile.label, symbol: tile.iconName)
        }
    }
}
