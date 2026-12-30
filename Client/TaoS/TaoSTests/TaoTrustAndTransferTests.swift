//
//  TaoTrustAndTransferTests.swift
//  TaoSTests
//
//  docs/protocol.md "Account trust": `trust` decoded from the roster and the account lookup, kept on
//  the contact and in its snapshot (an older broker or snapshot reads as e2e), and the chat header's
//  status. docs/protocol.md "Account Transfer QR": a transfer payload moves the account for ten
//  minutes (two minutes of leeway either way for the clocks), the QR shown is hidden after its ten
//  minutes, and a transfer that would replace another account here asks first.
//

import CryptoKit
import Foundation
import Testing
@testable import TaoS

struct TaoAccountTrustDecodingTests {
    private static func rosterJSON(trust: String?) -> Data {
        let trustField = trust.map { #", "trust": "\#($0)""# } ?? ""
        return Data(#"""
        {"account_id": "bot", "display_name": "Echo", "signing_public_key": "s", "encryption_public_key": "e",
         "active_device_ids": [], "kind": "bot", "created_at": 1, "updated_at": 2\#(trustField)}
        """#.utf8)
    }

    private static func accountJSON(trust: String?) -> Data {
        let trustField = trust.map { #", "trust": "\#($0)""# } ?? ""
        return Data(#"""
        {"account_id": "bot", "display_name": "Echo", "signing_public_key": "s", "encryption_public_key": "e",
         "active_device_ids": []\#(trustField)}
        """#.utf8)
    }

    @Test func rosterContactsCarryTrust() throws {
        let server = try JSONDecoder().decode(RosterContactPayload.self, from: Self.rosterJSON(trust: "server"))
        #expect(server.trust == .server && server.accountTrust == .server)
        let e2e = try JSONDecoder().decode(RosterContactPayload.self, from: Self.rosterJSON(trust: "e2e"))
        #expect(e2e.accountTrust == .e2e)
        // An older broker says nothing: e2e, no badge.
        let older = try JSONDecoder().decode(RosterContactPayload.self, from: Self.rosterJSON(trust: nil))
        #expect(older.trust == nil && older.accountTrust == .e2e)
        // A value this client does not know never fails the roster: it reads as e2e.
        let unknown = try JSONDecoder().decode(RosterContactPayload.self, from: Self.rosterJSON(trust: "operator"))
        #expect(unknown.accountTrust == .e2e)
    }

    @Test func accountLookupsCarryTrust() throws {
        #expect(try JSONDecoder().decode(AccountPublicPayload.self, from: Self.accountJSON(trust: "server")).accountTrust == .server)
        #expect(try JSONDecoder().decode(AccountPublicPayload.self, from: Self.accountJSON(trust: "e2e")).accountTrust == .e2e)
        let older = try JSONDecoder().decode(AccountPublicPayload.self, from: Self.accountJSON(trust: nil))
        #expect(older.trust == nil && older.accountTrust == .e2e)
    }

    @Test func theHeaderPutsTheRobotBeforeTheBotWords() {
        func resolve(isOnline: Bool = true, isTyping: Bool = false, isBotOnline: Bool = true, isServerTrusted: Bool) -> TaoChatStatus? {
            TaoChatStatus.resolve(
                isOnline: isOnline, isSyncing: false, reconnectIn: nil, isTyping: isTyping,
                isBot: true, isBotOnline: isBotOnline, isServerTrusted: isServerTrusted
            )
        }
        #expect(resolve(isServerTrusted: true) == .serverBot(online: true))
        #expect(resolve(isServerTrusted: true)?.text == "🤖 " + TaoChatStatus.botOnline.text)
        #expect(resolve(isBotOnline: false, isServerTrusted: true)?.text == "🤖 " + TaoChatStatus.bot.text)
        #expect(resolve(isServerTrusted: false) == .botOnline)
        // Connection states and typing still come first.
        #expect(resolve(isOnline: false, isServerTrusted: true) == .offline)
        #expect(resolve(isTyping: true, isServerTrusted: true) == .typing)
    }
}

@MainActor
struct TaoAccountTrustModelTests {
    private static func rosterEntry(_ identity: TaoAccount, trust: TaoAccountTrust?) -> RosterContactPayload {
        RosterContactPayload(
            accountID: identity.accountID, displayName: "Echo", profileDisplayName: nil, rosterDisplayName: nil,
            avatar: nil, signingPublicKey: identity.signingPublicKey, encryptionPublicKey: identity.encryptionPublicKey,
            activeDeviceIDs: [], kind: "bot", createdAt: 1, updatedAt: 2, trust: trust
        )
    }

    @Test func theRosterSetsTrustOnTheContact() {
        let bot = TaoAccount.generate()
        #expect(TaoClientModel.debugContact(fromRoster: Self.rosterEntry(bot, trust: .server)).isServerTrusted)
        #expect(TaoClientModel.debugContact(fromRoster: Self.rosterEntry(bot, trust: .e2e)).trust == .e2e)
        // An older broker's roster: known to be e2e.
        let older = TaoClientModel.debugContact(fromRoster: Self.rosterEntry(bot, trust: nil))
        #expect(older.trust == .e2e && !older.isServerTrusted)
    }

    @Test func aSourceThatDoesNotSayKeepsWhatWasKnown() throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let bot = TaoAccount.generate()
        model.debugDiscoverContact(
            displayName: "Echo", accountID: bot.accountID, isBot: true,
            signingPublicKey: bot.signingPublicKey, encryptionPublicKey: bot.encryptionPublicKey, trust: .server
        )
        #expect(model.contacts.first { $0.id == bot.accountID }?.isServerTrusted == true)
        #expect(model.secretAnswerIsReadByServer(contactID: bot.accountID))
        // An IAM, a bundle or a card says nothing about trust: the roster's word stands.
        model.debugDiscoverContact(
            displayName: "Echo 2", accountID: bot.accountID, isBot: true,
            signingPublicKey: bot.signingPublicKey, encryptionPublicKey: bot.encryptionPublicKey
        )
        let kept = try #require(model.contacts.first { $0.id == bot.accountID })
        #expect(kept.displayName == "Echo 2" && kept.isServerTrusted)
        // The broker saying e2e does change it.
        model.debugDiscoverContact(
            displayName: "Echo", accountID: bot.accountID, isBot: true,
            signingPublicKey: bot.signingPublicKey, encryptionPublicKey: bot.encryptionPublicKey, trust: .e2e
        )
        #expect(model.contacts.first { $0.id == bot.accountID }?.isServerTrusted == false)
        #expect(!model.secretAnswerIsReadByServer(contactID: bot.accountID))
    }

    @Test func trustSurvivesTheSnapshotAndAnOldSnapshotReadsAsE2E() throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let serverBot = TaoAccount.generate()
        let person = TaoAccount.generate()
        model.debugDiscoverContact(
            displayName: "Echo", accountID: serverBot.accountID, isBot: true,
            signingPublicKey: serverBot.signingPublicKey, encryptionPublicKey: serverBot.encryptionPublicKey, trust: .server
        )
        model.debugDiscoverContact(
            displayName: "Anna", accountID: person.accountID,
            signingPublicKey: person.signingPublicKey, encryptionPublicKey: person.encryptionPublicKey, trust: .e2e
        )
        let json = try model.debugEncodeLegacySnapshot()
        let stored = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let rows = try #require(stored["contacts"] as? [[String: Any]])
        #expect(rows.first { $0["account_id"] as? String == serverBot.accountID }?["trust"] as? String == "server")

        let restored = try TaoClientModel.debugDecodeSnapshotContacts(json)
        #expect(restored.first { $0.id == serverBot.accountID }?.isServerTrusted == true)
        #expect(restored.first { $0.id == person.accountID }?.trust == .e2e)

        // A snapshot written before `trust` existed: the contact restores, as e2e.
        let old = Data(#"""
        {"contacts": [{"account_id": "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw", "display_name": "Weather",
          "encryption_public_key": "pbC7xtHc5_ICDRgjLjlET1plcHuGkZynsr3I097p9AQ", "kind": "bot"}],
         "device_id": "6F1D2C3B-0DE0-4A11-9A55-0A11A0DE3000", "device_label": "Mac", "display_name": "Anna",
         "server_url": "http://127.0.0.1:1", "sent_iam_account_ids": []}
        """#.utf8)
        let legacy = try #require(try TaoClientModel.debugDecodeSnapshotContacts(old).first)
        #expect(legacy.trust == nil && !legacy.isServerTrusted)
    }
}

struct TaoAccountTransferExpiryTests {
    private let account = TaoAccount.generate()

    private func payload(madeAt: Date) throws -> String {
        let link = try account.transferQRPayload(deviceID: "device", label: "Mac", serverURL: "https://chat.example.org", now: madeAt)
        guard case .accountTransfer(let payload) = try TaoQRCodePayload.parse(link) else {
            throw TaoClientError.invalidExport
        }
        return payload
    }

    private func isExpired(_ error: Error) -> Bool {
        if case TaoClientError.transferExpired = error { return true }
        return false
    }

    @Test func aPayloadMadeNowMovesTheAccount() throws {
        let now = Date()
        let imported = try TaoAccount.importTransferPayload(try payload(madeAt: now), now: now)
        #expect(imported.account.accountID == account.accountID)
        #expect(imported.serverURL == "https://chat.example.org", "the server comes with the account")
    }

    @Test func aPayloadMovesTheAccountForTenMinutesGiveOrTakeTheClocks() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        // Eleven minutes old is past the ten minutes but inside the two minutes' leeway for the
        // other device's clock: still accepted (docs/protocol.md "Ten minutes").
        let elevenMinutes = try payload(madeAt: now.addingTimeInterval(-11 * 60))
        #expect(try TaoAccount.importTransferPayload(elevenMinutes, now: now).account.accountID == account.accountID)
        // Exactly ten minutes plus the leeway is the last second it works.
        let edge = try payload(madeAt: now.addingTimeInterval(-720))
        #expect(try TaoAccount.importTransferPayload(edge, now: now).account.accountID == account.accountID)
        // A second later it has expired, with words that say what to do.
        let stale = try payload(madeAt: now.addingTimeInterval(-721))
        #expect { try TaoAccount.importTransferPayload(stale, now: now) } throws: { isExpired($0) }
        #expect(TaoClientError.transferExpired.errorDescription == "This transfer code has expired. Show a new one on the other device.")
        // From the other device's future: two minutes are the clocks' leeway, more is refused.
        let ahead = try payload(madeAt: now.addingTimeInterval(120))
        #expect(try TaoAccount.importTransferPayload(ahead, now: now).account.accountID == account.accountID)
        let tooFarAhead = try payload(madeAt: now.addingTimeInterval(121))
        #expect { try TaoAccount.importTransferPayload(tooFarAhead, now: now) } throws: { isExpired($0) }
    }

    /// docs/protocol.md "Account Transfer QR" ("Confirmation"): another account, other keys
    /// for this one, another server, or a link on a device with no account all ask; only the same keys on
    /// the same server, or the in-app scanner on an empty device, import at once.
    @Test func aTransferAsksUnlessItChangesNothingOrWasScannedOnAnEmptyDevice() throws {
        let server = "https://chat.example.org"
        let incoming = TaoTransferredAccount(account: account, serverURL: server)
        func ask(_ current: TaoAccount?, _ currentServer: String = server, link: Bool) -> TaoAccountTransfer.Confirmation? {
            TaoAccountTransfer.confirmation(current: current, currentServer: currentServer, incoming: incoming, viaLink: link)
        }
        // An empty device: the scanner imports, a link asks.
        #expect(ask(nil, "", link: false) == nil)
        #expect(ask(nil, "", link: true) == .openedLink)
        // The same keys on the same server: nothing changes, nothing to ask.
        #expect(ask(account, link: true) == nil)
        #expect(ask(account, "HTTPS://Chat.Example.org:443/", link: false) == nil)
        // Another account here.
        #expect(ask(TaoAccount.generate(), link: false) == .anotherAccount)
        // The same id with another signing key (a reissued account, or someone else's keys).
        let other = TaoAccount.generate()
        let sameIDOtherKeys = TaoAccount(
            signingKey: try Curve25519.Signing.PrivateKey(rawRepresentation: other.signingPrivateKeyData),
            encryptionKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: other.encryptionPrivateKeyData),
            accountID: account.accountID, keyGeneration: 1
        )
        #expect(sameIDOtherKeys.accountID == account.accountID)
        #expect(ask(sameIDOtherKeys, link: false) == .otherKeys)
        // The same account moving to another server.
        #expect(ask(account, "https://other.example.org", link: false) == .otherServer)
        // The question names the account and the server's host.
        let question = TaoAccountTransfer.Question(
            confirmation: .otherServer, currentAccountName: "Anna", incomingAccountID: account.accountID,
            serverURL: "https://evil.example.net", currentServerURL: server
        )
        #expect(question.message.contains("Anna") && question.message.contains("evil.example.net") && question.message.contains("chat.example.org"))
        let link = TaoAccountTransfer.Question(
            confirmation: .openedLink, currentAccountName: nil, incomingAccountID: account.accountID,
            serverURL: "https://evil.example.net", currentServerURL: ""
        )
        #expect(link.message.contains(shortAccount(account.accountID)) && link.message.contains("evil.example.net"))
        #expect(!link.isReplacement && question.title != link.title)
    }

    @MainActor
    @Test func theQRShownIsHiddenAfterItsTenMinutes() {
        let model = TaoClientModel()
        let now = Date()
        model.debugShowTransferQR(madeAt: now)
        #expect(!model.hideExpiredTransferQR(now: now.addingTimeInterval(9 * 60)))
        #expect(!model.transferQRPayload.isEmpty)
        // Made eleven minutes ago: hidden, even though an importer would still take it.
        model.debugShowTransferQR(madeAt: now.addingTimeInterval(-11 * 60))
        #expect(model.hideExpiredTransferQR(now: now))
        #expect(model.transferQRPayload.isEmpty && model.transferQRCreatedAt == nil)
        // Nothing on screen: nothing to hide.
        #expect(!model.hideExpiredTransferQR(now: now))
    }

    @Test func qrExportExcludesDeviceKeyAndImportRejectsBadKDFOrIterations() throws {
        let exported = try account.exportForQR(passphrase: "secret-pass", deviceID: "mac-1", label: "Mac")
        let imported = try TaoAccount.importQRPayload(exported, passphrase: "secret-pass")
        #expect(imported.accountID == account.accountID)
        #expect(imported.deviceKey == nil, "QR export must never carry this device's private key")

        var wrapper = try JSONDecoder().decode(QRExportPayload.self, from: Data(base64URL: exported))
        // Reject unknown KDF
        var badKDF = wrapper
        badKDF.kdf = "scrypt"
        let badKDFEncoded = try JSON.data(badKDF).base64URLString()
        #expect(throws: TaoClientError.self) {
            _ = try TaoAccount.importQRPayload(badKDFEncoded, passphrase: "secret-pass")
        }
        // Reject out-of-bounds iteration counts (both low and DoS-high)
        for badIterations in [0, 1, 9_999, 10_000_000] {
            wrapper.iterations = badIterations
            let encoded = try JSON.data(wrapper).base64URLString()
            #expect(throws: TaoClientError.self) {
                _ = try TaoAccount.importQRPayload(encoded, passphrase: "secret-pass")
            }
        }
    }

    @Test func youtubeOriginAndExternalURLValidation() throws {
        let own = try #require(URL(string: TaoYouTubeWebView.appOrigin + "/player"))
        let spoofed = try #require(URL(string: TaoYouTubeWebView.appOrigin + ".evil.example/"))
        #expect(TaoYouTubeWebView.isAppOrigin(own))
        #expect(!TaoYouTubeWebView.isAppOrigin(spoofed))
        #expect(TaoYouTubeWebView.isSafeExternalURL(try #require(URL(string: "https://example.com/a"))))
        #expect(TaoYouTubeWebView.isSafeExternalURL(try #require(URL(string: "http://example.com/a"))))
        #expect(!TaoYouTubeWebView.isSafeExternalURL(try #require(URL(string: "file:///etc/passwd"))))
        #expect(!TaoYouTubeWebView.isSafeExternalURL(try #require(URL(string: "javascript:alert(1)"))))
        #expect(!TaoYouTubeWebView.isSafeExternalURL(try #require(URL(string: "tel:+123456"))))
        #expect(TaoYouTubeWebView.isSafeTapURL(try #require(URL(string: "https://example.com/a"))))
        #expect(TaoYouTubeWebView.isSafeTapURL(try #require(URL(string: "mailto:a@example.com"))))
        // `taos://` goes to the app's own link handling, never to the system.
        #expect(!TaoYouTubeWebView.isSafeTapURL(try #require(URL(string: "taos://contact-bundle/12345678"))))
        #expect(!TaoYouTubeWebView.isSafeTapURL(try #require(URL(string: "ssh://evil.example"))))
        #expect(!TaoYouTubeWebView.isSafeTapURL(try #require(URL(string: "file:///etc/passwd"))))
    }

    @MainActor
    @Test func safetyCodeQRParsesAndVerifiesMatchingContact() throws {
        let model = TaoClientModel()
        let ownID = model.debugInstallOwnAccount()
        let peer = TaoAccount.generate()
        model.debugDiscoverContact(
            displayName: "Bob", accountID: peer.accountID,
            signingPublicKey: peer.signingPublicKey, encryptionPublicKey: peer.encryptionPublicKey
        )
        let link = try #require(model.safetyCodeLink(for: peer.accountID))
        guard case let .safetyCode(accountA, accountB, digits) = try TaoQRCodePayload.parse(link) else {
            Issue.record("Expected safetyCode QR payload"); return
        }
        #expect(accountA == ownID && accountB == peer.accountID && digits.count == 60)

        // Mismatch does not mark verified.
        let wrongDigits = String(repeating: "0", count: 60)
        model.verifyScannedSafetyCode(accountA: accountA, accountB: accountB, digits: wrongDigits)
        #expect(model.contacts.first(where: { $0.id == peer.accountID })?.keysVerifiedAt == nil)

        // Matching digits mark the contact verified (order of accounts does not matter).
        model.verifyScannedSafetyCode(accountA: accountB, accountB: accountA, digits: digits)
        #expect(model.contacts.first(where: { $0.id == peer.accountID })?.keysVerifiedAt != nil)
    }

    @MainActor
    @Test func executableAttachmentExtensionsAreDetected() {
        #expect(TaoClientModel.isExecutableOrLauncherFile(URL(fileURLWithPath: "/tmp/evil.command")))
        #expect(TaoClientModel.isExecutableOrLauncherFile(URL(fileURLWithPath: "/tmp/run.SH")))
        #expect(TaoClientModel.isExecutableOrLauncherFile(URL(fileURLWithPath: "/tmp/link.webloc")))
        #expect(TaoClientModel.isExecutableOrLauncherFile(URL(fileURLWithPath: "/tmp/app.dmg")))
        #expect(!TaoClientModel.isExecutableOrLauncherFile(URL(fileURLWithPath: "/tmp/report.pdf")))
        #expect(!TaoClientModel.isExecutableOrLauncherFile(URL(fileURLWithPath: "/tmp/photo.jpg")))
    }

    /// Open is an allow-list — pictures, sound, film, PDF and plain text; the rest is revealed.
    @MainActor
    @Test func onlyAllowListedKindsOpenInTheirDefaultApp() {
        for name in ["photo.jpg", "shot.PNG", "clip.mov", "film.mp4", "note.m4a", "song.mp3", "report.pdf", "readme.txt"] {
            #expect(TaoClientModel.opensInDefaultApp(URL(fileURLWithPath: "/tmp/\(name)")), "\(name)")
        }
        for name in ["page.html", "page.htm", "logo.svg", "saved.webarchive", "profile.mobileconfig", "bundle.zip",
                     "evil.command", "run.sh", "script.py", "data.xml", "noext", "app.dmg", "doc.docx"] {
            #expect(!TaoClientModel.opensInDefaultApp(URL(fileURLWithPath: "/tmp/\(name)")), "\(name)")
        }
    }
}
