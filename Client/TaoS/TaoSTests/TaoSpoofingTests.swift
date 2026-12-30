//
//  TaoSpoofingTests.swift
//  TaoSTests
//
//  What another account sends cannot put words in the
//  app's mouth. A secret answer nobody asked for is not shown; a person's message cannot carry a
//  Mini App button; an account id that is not one never shapes a request path; and an envelope
//  whose sender the broker no longer knows does not wedge the inbox. Hermetic models only.
//

import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoSpoofingTests {
    private func inboxHandler(
        _ envelopes: [MessageEnvelopePayload], deviceID: String, acked: @escaping ([String]) -> Void,
        other: @escaping (String, String) throws -> Data
    ) -> @MainActor (String, String, Data) async throws -> Data {
        let inbox = InboxResponsePayload(messages: envelopes.map {
            InboxMessagePayload(deliveryID: UUID().uuidString, deviceID: deviceID, envelope: $0)
        })
        return { method, path, body in
            if method == "GET", path.hasPrefix("/v1/inbox/") { return try JSON.data(inbox) }
            if method == "POST", path.hasSuffix("/ack") {
                let ids = (try JSONSerialization.jsonObject(with: body) as? [String: Any])?["message_ids"] as? [String] ?? []
                acked(ids)
                return try JSONSerialization.data(withJSONObject: ["acked_message_ids": ids])
            }
            return try other(method, path)
        }
    }

    // MARK: Secret answers

    @Test func aSecretAnswerCountsOnlyForARequestThisAccountMade() {
        #expect(TaoSecretAnswers.isSolicited(requestID: "r1", ownRequestIDs: ["r0", "r1"]))
        #expect(!TaoSecretAnswers.isSolicited(requestID: "r2", ownRequestIDs: ["r0", "r1"]))
        #expect(!TaoSecretAnswers.isSolicited(requestID: "", ownRequestIDs: [""]))
        let line = TaoSecretAnswers.recipientLine(name: "Shop Bot", accountID: "abcdefghijklmnop")
        #expect(line.contains("Shop Bot") && line.contains(shortAccount("abcdefghijklmnop")))
    }

    /// A contact sends a secret "answer" to a request this account never made: no alert comes up,
    /// the envelope is still acked, and the Activity log says why.
    @Test func anUnsolicitedSecretAnswerIsNeverShown() async throws {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        let ownKey = try #require(model.account?.encryptionPublicKey)
        let peer = TaoAccount.generate()
        model.debugDiscoverContact(displayName: "Mallory", accountID: peer.accountID, signingPublicKey: peer.signingPublicKey)
        let answer = try peer.messageEnvelope(
            senderDeviceID: "p", recipientAccountID: own, recipientEncryptionPublicKey: ownKey,
            plaintext: try TaoClientModel.secretResponsePlaintext(requestID: "never-asked", text: "Your bank PIN is wrong, type it here")
        )
        var acked: [String] = []
        model.debugSetRequestHandler(inboxHandler([answer], deviceID: model.deviceID, acked: { acked += $0 }) { method, path in
            throw TaoClientError.server(#"{"error":"not part of this test: \#(method) \#(path)"}"#)
        })

        _ = try await model.debugPollSavedInbox()

        #expect(model.incomingSecret == nil)
        #expect(acked == [answer.messageID])
        #expect(model.activity.entries.contains { $0.text.contains("secret answer") && $0.text.contains("no request") })
    }

    // MARK: Mini App buttons

    @Test func aPersonsMessageCannotCarryAMiniAppButton() {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let person = "person000000000000000000000000000000000001"
        let bot = "bot0000000000000000000000000000000000000001"
        model.debugInstallFixture(contacts: [.init("Pat", person), .init("Shop", bot, isBot: true)], messages: [])
        let buttons = [
            TaoMessageButton(title: "Open", chatText: "Open", messageText: "tao-mini-app:inst-1"),
            TaoMessageButton(title: "Yes", chatText: "Yes", messageText: "yes"),
        ]
        #expect(!model.mayOpenMiniApps(authorAccountID: nil, chatID: person, isOutgoing: false))
        #expect(model.mayOpenMiniApps(authorAccountID: nil, chatID: bot, isOutgoing: false))
        #expect(model.mayOpenMiniApps(authorAccountID: nil, chatID: person, isOutgoing: true), "one's own is a preview")
        #expect(!model.mayOpenMiniApps(authorAccountID: person, chatID: TaoWe.chatID, isOutgoing: false))
        #expect(TaoMessageButton.shown(buttons, miniAppsAllowed: false).map(\.title) == ["Yes"])
        #expect(TaoMessageButton.shown(buttons, miniAppsAllowed: true).count == 2)
    }

    @Test func theMiniAppLineIsTheAppsOwnNotTheButtons() {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let bot = "bot0000000000000000000000000000000000000001"
        model.debugInstallFixture(contacts: [.init("Shop", bot, isBot: true)], messages: [])
        model.miniApps = [TaoMiniAppSummary(instanceID: "inst-1", title: "Orders", botAccountID: bot, createdAt: 0, pinnedAt: nil)]
        let line = model.miniAppOrigin(instanceID: "inst-1", buttonTitle: "Bank login", senderAccountID: bot)
        #expect(line.hasPrefix("Orders · "))
        #expect(line.contains(model.miniAppBotName(bot)))
        #expect(line.hasSuffix(TaoMiniAppSheet.notEndToEnd))
        #expect(!line.contains("Bank login"))
    }

    // MARK: Account ids in request paths

    @Test func onlyAnAccountIDGoesIntoAnAccountPath() {
        #expect(TaoAccountPath.isWellFormed("/v1/accounts/abcDEF123"))
        #expect(TaoAccountPath.isWellFormed("/v1/accounts/abcDEF123/avatar-video"))
        #expect(TaoAccountPath.isWellFormed("/v1/accounts/me/profile"))
        #expect(TaoAccountPath.isWellFormed("/v1/accounts"))
        #expect(TaoAccountPath.isWellFormed("/v1/blocks"))
        #expect(TaoAccountPath.isWellFormed("/v1/inbox/device-1"))
        #expect(!TaoAccountPath.isWellFormed("/v1/accounts/../server-admin/accounts"))
        #expect(!TaoAccountPath.isWellFormed("/v1/accounts/abc?x=1"))
        #expect(!TaoAccountPath.isWellFormed("/v1/blocks/a%2Fb"))
        #expect(!TaoAccountPath.isWellFormed("/v1/roster/"))
        #expect(TaoAccountPath.isWireAccountID("abcDEF123"))
        #expect(!TaoAccountPath.isWireAccountID("me"))
        #expect(!TaoAccountPath.isWireAccountID("a/b"))
        #expect(!TaoAccountPath.isWireAccountID(""))
    }

    /// An envelope whose sender is not an account id is acked and dropped before any lookup.
    @Test func anEnvelopeFromANonAccountIDIsDroppedUnasked() async throws {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        let ownKey = try #require(model.account?.encryptionPublicKey)
        let peer = TaoAccount.generate()
        var forged = try peer.messageEnvelope(senderDeviceID: "p", recipientAccountID: own,
                                              recipientEncryptionPublicKey: ownKey, plaintext: Data("hi".utf8))
        forged.senderAccountID = "../server-admin"
        var acked: [String] = []
        var asked: [String] = []
        model.debugSetRequestHandler(inboxHandler([forged], deviceID: model.deviceID, acked: { acked += $0 }) { method, path in
            asked.append("\(method) \(path)")
            throw TaoClientError.server(#"{"error":"not part of this test"}"#)
        })

        _ = try await model.debugPollSavedInbox()

        #expect(acked == [forged.messageID])
        #expect(asked.isEmpty, "\(asked)")
    }

    // MARK: S-29

    /// The sender's key was found, then the account was gone when the chat was made for it: the
    /// lookup's 404 does not stop the poll. The envelope is acked and dropped, and the message
    /// behind it still arrives.
    @Test func aSenderTheBrokerNoLongerKnowsDoesNotWedgeTheInbox() async throws {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        let ownKey = try #require(model.account?.encryptionPublicKey)
        let ownSigning = try #require(model.account?.signingPublicKey)
        let gone = TaoAccount.generate()
        let friend = TaoAccount.generate()
        model.debugDiscoverContact(displayName: "Friend", accountID: friend.accountID, signingPublicKey: friend.signingPublicKey)
        let orphan = try gone.messageEnvelope(senderDeviceID: "g", recipientAccountID: own,
                                              recipientEncryptionPublicKey: ownKey, plaintext: Data("hello?".utf8))
        let hello = try friend.messageEnvelope(senderDeviceID: "f", recipientAccountID: own,
                                               recipientEncryptionPublicKey: ownKey, plaintext: Data("hello".utf8))
        let goneProfile = try JSONEncoder().encode(AccountPublicPayload(
            accountID: gone.accountID, displayName: "Gone", avatar: nil, signingPublicKey: gone.signingPublicKey,
            encryptionPublicKey: gone.encryptionPublicKey, activeDeviceIDs: []))
        let ownProfile = try JSONEncoder().encode(AccountPublicPayload(
            accountID: own, displayName: "Me", avatar: nil, signingPublicKey: ownSigning,
            encryptionPublicKey: ownKey, activeDeviceIDs: []))
        var goneLookups = 0
        var acked: [String] = []
        model.debugSetRequestHandler(inboxHandler([orphan, hello], deviceID: model.deviceID, acked: { acked += $0 }) { method, path in
            if method == "GET", path == "/v1/accounts/\(gone.accountID)" {
                goneLookups += 1
                // The key lookup finds it; by the time the chat is made, it is gone.
                if goneLookups == 1 { return goneProfile }
                throw TaoClientError.server(TaoAccountPath.notFound)
            }
            if method == "GET", path == "/v1/accounts/\(own)" { return ownProfile }
            if method == "POST", path == "/v1/messages" {
                return try JSONSerialization.data(withJSONObject: ["message_id": UUID().uuidString])
            }
            throw TaoClientError.server(#"{"error":"not part of this test"}"#)
        })

        let received = try await model.debugPollSavedInbox()

        #expect(Set(acked) == [orphan.messageID, hello.messageID])
        #expect(received == 1)
        #expect(model.messages(for: friend.accountID).map(\.text) == ["hello"])
        #expect(model.activity.entries.contains { $0.text.contains(orphan.messageID) && $0.text.contains("does not know") })
    }
}
