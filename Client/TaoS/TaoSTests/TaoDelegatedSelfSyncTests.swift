//
//  TaoDelegatedSelfSyncTests.swift
//  TaoSTests
//
//  docs/protocol.md "Delegated Self-Sync" and the `quiet` / `origin` message fields: a bot the
//  account delegated to may post the account's own side of **its own** chat and nothing else; a
//  bot's quiet message is shown but never counted, announced or played; an origin becomes the
//  caption under the bubble. The iOS twins are the `delegated-self-sync` and `quiet-bot-messages`
//  self-test checks.
//

import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoDelegatedSelfSyncTests {

    private static let momID = "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"
    private static let botID = "6qXLrdJv5WZg2U4EvWEljaCBSAGeFUxMUFyAXGd7buG"

    private func makeModel() throws -> (TaoClientModel, TaoAccount) {
        let model = TaoClientModel()
        model.debugInstallOwnAccount()
        model.debugInstallFixture(
            contacts: [
                .init("Mom", Self.momID),
                .init("Browser Bot", Self.botID, isBot: true),
            ],
            messages: []
        )
        // The account granted the bot (docs/client.md "Delegated Self-Sync"), in memory only.
        let own = try #require(model.account)
        model.scope.settings.load(accountID: own.accountID)
        model.scope.settings.debugSetSelfSyncDelegates([Self.botID])
        return (model, own)
    }

    /// A self-sync copy as a delegate posts it: sealed to our own key, with no `attachments` key at
    /// all — the Mac payload used to require one and showed such a message as raw JSON.
    private func envelope(
        from account: TaoAccount,
        text: String,
        syncRecipient: String?,
        delegatedBy: String?,
        origin: [String: String]? = ["surface": "browser", "label": "Chrome · macOS"]
    ) throws -> MessageEnvelopePayload {
        var payload: [String: Any] = [
            "version": "v1",
            "kind": "tao-silence-message",
            "text": text,
            "client_message_id": UUID().uuidString,
        ]
        if let syncRecipient { payload["sync_recipient_account_id"] = syncRecipient }
        if let origin { payload["origin"] = origin }
        var envelope = try account.messageEnvelope(
            senderDeviceID: "delegate-device",
            recipientAccountID: account.accountID,
            recipientEncryptionPublicKey: account.encryptionPublicKey,
            plaintext: try JSONSerialization.data(withJSONObject: payload)
        )
        envelope.delegatedBy = delegatedBy
        return envelope
    }

    // MARK: - The acceptance rule

    @Test func onlyACopyIntoTheDelegatesOwnChatIsAccepted() throws {
        let (_, me) = try makeModel()
        let granted: Set<String> = [Self.botID]
        func accepts(_ envelope: MessageEnvelopePayload) throws -> Bool {
            TaoDelegatedSelfSync.accepts(
                envelope,
                plaintext: try me.decrypt(envelope: envelope),
                ownAccountID: me.accountID,
                delegates: granted
            )
        }

        #expect(try accepts(envelope(from: me, text: "a", syncRecipient: Self.botID, delegatedBy: Self.botID)))
        // Anything without `delegated_by` is not this rule's business.
        #expect(try accepts(envelope(from: me, text: "b", syncRecipient: Self.momID, delegatedBy: nil)))
        // A delegate writing into another chat, or into none.
        #expect(try !accepts(envelope(from: me, text: "c", syncRecipient: Self.momID, delegatedBy: Self.botID)))
        #expect(try !accepts(envelope(from: me, text: "d", syncRecipient: nil, delegatedBy: Self.botID)))
        #expect(try !accepts(envelope(from: me, text: "e", syncRecipient: "", delegatedBy: "")))
        // A plain-text plaintext names no recipient at all.
        let delegated = try envelope(from: me, text: "f", syncRecipient: Self.botID, delegatedBy: Self.botID)
        #expect(!TaoDelegatedSelfSync.accepts(delegated, plaintext: Data("f".utf8), ownAccountID: me.accountID, delegates: granted))
        // Only a same-account envelope can be a self-sync copy.
        var foreign = delegated
        foreign.senderAccountID = Self.botID
        #expect(!TaoDelegatedSelfSync.accepts(
            foreign,
            plaintext: try me.decrypt(envelope: delegated),
            ownAccountID: me.accountID,
            delegates: granted
        ))
    }

    /// docs/client.md "Delegated Self-Sync": the broker attests `delegated_by` but does not
    /// decide it. A copy counts only from a delegate this account recorded, outside any shared chat,
    /// as a message, stream, edit or reaction — never settings or a tombstone.
    @Test func aDelegateIsLimitedToItsOwnChatAndItsOwnKindsAndMustBeGrantedHere() throws {
        let (_, me) = try makeModel()
        let granted: Set<String> = [Self.botID]
        let good = try envelope(from: me, text: "ok", syncRecipient: Self.botID, delegatedBy: Self.botID)
        let plaintext = try me.decrypt(envelope: good)
        #expect(TaoDelegatedSelfSync.accepts(good, plaintext: plaintext, ownAccountID: me.accountID, delegates: granted))

        // A delegate the broker names but this account never recorded.
        #expect(!TaoDelegatedSelfSync.accepts(good, plaintext: plaintext, ownAccountID: me.accountID, delegates: []))
        #expect(!TaoDelegatedSelfSync.accepts(good, plaintext: plaintext, ownAccountID: me.accountID, delegates: ["someone-else"]))

        // A copy into We or a group (`chat_id` on the envelope, or `chat` in the payload).
        var inWe = good
        inWe.chatID = TaoWe.chatID
        #expect(!TaoDelegatedSelfSync.accepts(inWe, plaintext: plaintext, ownAccountID: me.accountID, delegates: granted))
        func payload(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        let weMessage = try payload(["version": "v1", "kind": "tao-silence-message", "text": "x", "chat": "we",
                                     "sync_recipient_account_id": Self.botID])
        #expect(!TaoDelegatedSelfSync.accepts(good, plaintext: weMessage, ownAccountID: me.accountID, delegates: granted))

        // Kinds a delegate may not write.
        for kind in ["tao-silence-settings", "tao-silence-delete", "tao-silence-read", "tao-silence-secret-response", "tao-silence-iam"] {
            let other = try payload(["version": "v1", "kind": kind, "sync_recipient_account_id": Self.botID])
            #expect(!TaoDelegatedSelfSync.accepts(good, plaintext: other, ownAccountID: me.accountID, delegates: granted), "\(kind)")
        }
        // The kinds it may.
        for kind in ["tao-silence-message", "tao-silence-stream", "tao-silence-edit", "tao-silence-reaction"] {
            let allowed = try payload(["version": "v1", "kind": kind, "sync_recipient_account_id": Self.botID])
            #expect(TaoDelegatedSelfSync.accepts(good, plaintext: allowed, ownAccountID: me.accountID, delegates: granted), "\(kind)")
        }
    }

    /// The account's own record of its grants: `self_sync_delegate:<id>` entries of the account
    /// settings, booleans merged like any other setting.
    @Test func theGrantsAreAccountSettings() {
        var entries: [String: TaoAccountSettingEntry] = [:]
        TaoAccountSettingsRules.merge(&entries, settings: [
            "self_sync_delegate:\(Self.botID)": ["value": true, "updated_at": 10],
            "self_sync_delegate:off": ["value": false, "updated_at": 10],
            "self_sync_delegate:bad": ["value": "yes", "updated_at": 10],
            "self_sync_delegate:": ["value": true, "updated_at": 10],
        ], device: "mac")
        #expect(TaoAccountSettingsRules.selfSyncDelegates(entries) == [Self.botID])
        #expect(entries["self_sync_delegate:bad"] == nil, "a non-boolean grant is malformed")
        // Revoked later on another device.
        TaoAccountSettingsRules.merge(&entries, settings: [
            "self_sync_delegate:\(Self.botID)": ["value": false, "updated_at": 11],
        ], device: "phone")
        #expect(TaoAccountSettingsRules.selfSyncDelegates(entries).isEmpty)
    }

    /// A delegated copy in history counts only once the grant is recorded on this device.
    @Test func anUngrantedDelegatesCopyIsDropped() throws {
        let (model, me) = try makeModel()
        model.scope.settings.debugSetSelfSyncDelegates([])
        model.debugIngestHistoryEnvelope(
            try envelope(from: me, text: "Not granted here", syncRecipient: Self.botID, delegatedBy: Self.botID)
        )
        #expect(model.messages(for: Self.botID).isEmpty)
    }

    @Test func theBrokerFieldDecodesAndIsNeverSentBack() throws {
        let json = Data("""
        {"message_id":"m","sender_account_id":"a","sender_device_id":"d","recipient_account_id":"a",
         "sent_at":1,"nonce":"n","ciphertext":"c","envelope_signature":"s","delegated_by":"bot"}
        """.utf8)
        let envelope = try JSONDecoder().decode(MessageEnvelopePayload.self, from: json)
        #expect(envelope.delegatedBy == "bot")

        var outgoing = envelope
        outgoing.delegatedBy = nil
        let sent = String(decoding: try JSON.data(outgoing), as: UTF8.self)
        #expect(!sent.contains("delegated_by"))
    }

    // MARK: - History and the bubble

    @Test func aValidDelegatedCopyIsOurOwnMessageInTheBotsChat() throws {
        let (model, me) = try makeModel()

        model.debugIngestHistoryEnvelope(
            try envelope(from: me, text: "Forecast for Paris?", syncRecipient: Self.botID, delegatedBy: Self.botID)
        )
        model.debugIngestHistoryEnvelope(
            try envelope(from: me, text: "Mom, call me", syncRecipient: Self.momID, delegatedBy: Self.botID)
        )

        let copies = model.messages(for: Self.botID)
        #expect(copies.count == 1)
        #expect(copies.first?.isOutgoing == true)
        #expect(copies.first?.text == "Forecast for Paris?")
        #expect(copies.first?.origin == TaoMessageOrigin(surface: "browser", label: "Chrome · macOS"))
        #expect(model.messages(for: Self.momID).isEmpty)
        #expect(model.unreadCount(for: Self.botID) == 0)
    }

    @Test func theOriginCaptionNamesKnownSurfacesAndFallsBackToTheLabel() {
        #expect(TaoUIMessageOrigin.caption(for: TaoMessageOrigin(surface: "browser", label: "Chrome")) == "from the browser")
        #expect(TaoUIMessageOrigin.caption(for: TaoMessageOrigin(surface: "web", label: nil)) == "from the web")
        #expect(TaoUIMessageOrigin.caption(for: TaoMessageOrigin(surface: "cli", label: "Terminal")) == "Terminal")
        #expect(TaoUIMessageOrigin.caption(for: TaoMessageOrigin(surface: "cli", label: "  ")) == nil)
        #expect(TaoUIMessageOrigin.caption(for: nil) == nil)
        #expect(TaoUIMessageOrigin.detail(for: TaoMessageOrigin(surface: "browser", label: "Chrome")) == "Chrome")
        #expect(TaoUIMessageOrigin.detail(for: TaoMessageOrigin(surface: "cli", label: "Terminal")) == nil)
        for origin in [
            TaoMessageOrigin(surface: "browser", label: nil),
            TaoMessageOrigin(surface: "cli", label: "Terminal"),
            TaoMessageOrigin(surface: "cli", label: nil),
            nil,
        ] {
            #expect(TaoUIMessageOrigin.hasCaption(origin) == (TaoUIMessageOrigin.caption(for: origin) != nil))
        }
    }

    @Test func aCaptionedBubbleEndsItsGroup() throws {
        let (model, me) = try makeModel()
        model.debugIngestHistoryEnvelope(
            try envelope(from: me, text: "From the browser", syncRecipient: Self.botID, delegatedBy: Self.botID)
        )
        model.debugIngestHistoryEnvelope(
            try envelope(from: me, text: "Also mine", syncRecipient: Self.botID, delegatedBy: Self.botID, origin: nil)
        )

        let messages = model.messages(for: Self.botID)
        #expect(messages.count == 2)
        let captioned = try #require(messages.first { $0.origin != nil })
        #expect(TaoTimelineLayout.breaksGroupAfter(captioned))
        let plain = try #require(messages.first { $0.origin == nil })
        #expect(!TaoTimelineLayout.breaksGroupAfter(plain))
    }

    // MARK: - Quiet

    @Test func aBotsQuietMessageIsShownButNeverCounted() throws {
        let (model, _) = try makeModel()

        let quiet = model.debugReceiveMessage(contactID: Self.botID, text: "Already read it", quiet: true)
        let shown = model.messages(for: Self.botID).first { $0.id == quiet }
        #expect(shown?.isQuiet == true)
        #expect(model.unreadCount(for: Self.botID) == 0)
        #expect(model.debugFirstUnreadAnchor(for: Self.botID) == nil)

        model.debugReceiveMessage(contactID: Self.botID, text: "Something new")
        #expect(model.unreadCount(for: Self.botID) == 1)
    }

    /// The flag is a bot's to set: a person's client cannot hide its own messages from us.
    @Test func aPersonsQuietFlagIsIgnored() throws {
        let (model, _) = try makeModel()

        let id = model.debugReceiveMessage(contactID: Self.momID, text: "Hi", quiet: true)
        #expect(model.messages(for: Self.momID).first { $0.id == id }?.isQuiet == false)
        #expect(model.unreadCount(for: Self.momID) == 1)
    }

    @Test func aQuietReplyRaisesNoThreadNotice() throws {
        let (model, _) = try makeModel()
        model.debugReceiveMessage(contactID: Self.botID, text: "Root", clientMessageID: "root", isOutgoing: true)

        model.debugReceiveMessage(contactID: Self.botID, text: "Seen", threadRootMessageID: "root", quiet: true)
        let root = try #require(model.messages(for: Self.botID).first { $0.clientMessageID == "root" })
        #expect(!model.hasThreadReplyNotice(for: root))

        model.debugReceiveMessage(contactID: Self.botID, text: "New", threadRootMessageID: "root")
        #expect(model.hasThreadReplyNotice(for: root))
    }

    // MARK: - The Contact Info switch

    /// A hermetic model has no server: the switch flips in memory, and only for bots.
    @Test func theSwitchFlipsForBotsOnly() throws {
        let (model, _) = try makeModel()

        #expect(!model.isSelfSyncDelegated(Self.botID))
        model.setSelfSyncDelegation(Self.botID, enabled: true)
        #expect(model.isSelfSyncDelegated(Self.botID))
        #expect(!model.isSelfSyncDelegationPending(Self.botID))
        model.setSelfSyncDelegation(Self.botID, enabled: false)
        #expect(!model.isSelfSyncDelegated(Self.botID))

        model.setSelfSyncDelegation(Self.momID, enabled: true)
        #expect(!model.isSelfSyncDelegated(Self.momID))
    }

    /// `PUT` answers with the grant, which the switch does not need: any object decodes as empty.
    @Test func theDelegationPayloadsDecode() throws {
        _ = try JSONDecoder().decode(TaoEmptyResponse.self, from: Data(#"{"delegate_account_id":"b"}"#.utf8))
        let list = try JSONDecoder().decode(
            DelegationsResponsePayload.self,
            from: Data(#"{"delegations":[{"delegate_account_id":"b","scope":"self-sync","created_at":1790000000}]}"#.utf8)
        )
        #expect(list.delegations.map(\.delegateAccountID) == ["b"])
    }
}
