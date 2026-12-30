//
//  TaoLinkSafetyTests.swift
//  TaoSTests
//
//  What a link, a message or an attachment
//  descriptor may make this client do without the person's say-so.
//  - S-07: a safety code by link or picture never marks a contact verified; the camera does.
//  - S-20: a contact link asks before anybody reaches the roster.
//  - S-25 / S-07: `taos://` links tapped in text never go to the system; unsafe schemes never open.
//  - S-09: a YouTube start time cannot overflow.
//  - S-10: a remote markdown image is not fetched when its message is drawn.
//  - S-32: speech is recognised on the device or not at all.
//

import Foundation
import Speech
import SwiftUI
import Testing
@testable import TaoS

@MainActor
struct TaoLinkSafetyTests {
    private func modelWithPeer() -> (TaoClientModel, own: String, peer: TaoAccount) {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        let peer = TaoAccount.generate()
        model.debugDiscoverContact(
            displayName: "Bob", accountID: peer.accountID,
            signingPublicKey: peer.signingPublicKey, encryptionPublicKey: peer.encryptionPublicKey
        )
        return (model, own, peer)
    }

    // MARK: S-07

    @Test func aSafetyCodeLinkWithTheRightDigitsMarksNothingAndOpensTheCode() throws {
        let (model, own, peer) = modelWithPeer()
        let digits = try #require(model.safetyCode(for: peer.accountID))
        let link = try #require(model.safetyCodeLink(for: peer.accountID))
        guard case let .safetyCode(accountA, accountB, parsedDigits) = try TaoQRCodePayload.parse(link) else {
            Issue.record("Expected a safety-code payload"); return
        }
        #expect(parsedDigits == digits && accountA == own)

        #expect(model.openSafetyCodeLink(accountA: accountA, accountB: accountB) == peer.accountID)
        #expect(model.contacts.first { $0.id == peer.accountID }?.keysVerifiedAt == nil)
        // The main window opens Contact Info at the code.
        #expect(model.safetyCodeRequest == peer.accountID)

        // Only the camera's path marks it.
        model.verifyScannedSafetyCode(accountA: accountA, accountB: accountB, digits: digits)
        #expect(model.contacts.first { $0.id == peer.accountID }?.keysVerifiedAt != nil)
    }

    @Test func aSafetyCodeLinkForAnotherConversationOpensNothing() {
        let (model, _, peer) = modelWithPeer()
        #expect(model.openSafetyCodeLink(accountA: peer.accountID, accountB: TaoAccount.generate().accountID) == nil)
        #expect(model.safetyCodeRequest == nil)
    }

    // MARK: S-20

    private func bundle(_ accounts: [TaoAccount], names: [String?]) -> ContactBundleResponsePayload {
        ContactBundleResponsePayload(
            code: "AbCdEfGh12345678", title: nil, issuerAccountID: accounts[0].accountID, createdAt: 0, expiresAt: nil,
            contacts: zip(accounts, names).map { account, name in
                ContactBundleAccountPayload(
                    accountID: account.accountID, displayName: name, avatar: nil,
                    signingPublicKey: account.signingPublicKey, encryptionPublicKey: account.encryptionPublicKey
                )
            },
            shortPath: "/contact-bundles/AbCdEfGh12345678", bundleURL: "taos://contact-bundle/AbCdEfGh12345678",
            qrPayload: "taos://contact-bundle/AbCdEfGh12345678"
        )
    }

    @Test func aContactLinkAsksFirstAndWritesNothingUntilAdd() throws {
        let model = TaoClientModel()
        let ownID = model.debugInstallOwnAccount()
        let own = try #require(model.account)
        #expect(own.accountID == ownID)
        let olga = TaoAccount.generate()
        let before = model.contacts.map(\.id)

        model.presentContactBundleQuestion(code: "AbCdEfGh12345678", bundle: bundle([olga, own], names: ["Olga", "Me"]))
        let question = try #require(model.pendingContactBundle)
        // This account is not someone to add; the rest is named with a short id.
        #expect(question.people.map(\.accountID) == [olga.accountID])
        #expect(question.names == "Olga (\(shortAccount(olga.accountID)))")
        #expect(question.message.contains(shortAccount(olga.accountID)))
        #expect(model.contacts.map(\.id) == before)

        model.cancelContactBundle()
        #expect(model.pendingContactBundle == nil)
        #expect(model.contacts.map(\.id) == before)
        #expect(!model.contacts.contains { $0.id == olga.accountID })
    }

    @Test func aContactLinkWithOnlyThisAccountAsksNothing() throws {
        let model = TaoClientModel()
        _ = model.debugInstallOwnAccount()
        let own = try #require(model.account)
        model.presentContactBundleQuestion(code: "AbCdEfGh12345678", bundle: bundle([own], names: [nil]))
        #expect(model.pendingContactBundle == nil)
        #expect(TaoContactBundleQuestion(code: "x", bundle: bundle([own], names: [nil]), ownAccountID: own.accountID) == nil)
    }

    // MARK: S-25, and `taos://` from message text

    @Test func taosLinksInTextGoToTheAppNeverToTheSystem() throws {
        let contactLink = try #require(URL(string: "taos://contact-bundle/AbCdEfGh12345678"))
        #expect(!TaoYouTubeWebView.isSafeTapURL(contactLink))
        #expect(TaoAppLinkRouter.isAppLink(contactLink))

        var routed: [URL] = []
        let previous = TaoAppLinkRouter.handler
        TaoAppLinkRouter.handler = { routed.append($0) }
        defer { TaoAppLinkRouter.handler = previous }

        _ = TaoYouTubePresenter.shared.handle(contactLink, playerHosted: false)
        _ = TaoYouTubePresenter.shared.handle(try #require(URL(string: "smb://evil.example/share")), playerHosted: false)
        _ = TaoYouTubePresenter.shared.handle(try #require(URL(string: "file:///etc/passwd")), playerHosted: false)
        #expect(routed == [contactLink])
        #expect(!TaoYouTubeWebView.isSafeTapURL(try #require(URL(string: "smb://evil.example/share"))))
    }

    // MARK: S-09

    @Test func aHugeYouTubeStartIsNoStart() {
        #expect(TaoYouTubeLink.startSeconds("9999999999999999h") == nil)
        #expect(TaoYouTubeLink.startSeconds("9223372036854775807s") == nil)
        #expect(TaoYouTubeLink.startSeconds("99999999999999999999") == nil)
        #expect(TaoYouTubeLink.startSeconds("86401") == nil)
        #expect(TaoYouTubeLink.startSeconds("24h") == 86400)
        #expect(TaoYouTubeLink.parse("https://youtu.be/aqz-KE-bpKQ?t=9999999999999999h")?.start == nil)
    }

    // MARK: S-10

    @Test func aRemoteMarkdownImageWaitsForATap() async {
        #expect(TaoMarkdownImagePolicy.of("http://192.168.1.1/a") == .onTap(host: "192.168.1.1"))
        #expect(TaoMarkdownImagePolicy.of("https://example.com/cat.png") == .onTap(host: "example.com"))
        #expect(TaoMarkdownImagePolicy.of("data:image/png;base64,iVBORw0KGgo=") == .inline)
        #expect(TaoMarkdownImagePolicy.of("file:///etc/passwd") == .unsupported)
        #expect(TaoMarkdownImagePolicy.tap(linkPreviews: true, hermetic: false) == .fetch)
        #expect(TaoMarkdownImagePolicy.tap(linkPreviews: false, hermetic: false) == .openInBrowser)
        #expect(TaoMarkdownImagePolicy.tap(linkPreviews: true, hermetic: true) == .unavailable)

        // The render path reads `data:` only: a remote source is refused without a request.
        let remote = TaoMarkdownImageReference(altText: "x", source: "http://192.168.1.1/a")
        await #expect(throws: TaoMarkdownImageError.self) { _ = try await remote.loadAttachment() }
        #expect(remote.tappedAttachment(in: TaoTest.scope.tappedImages) == nil)
    }

    @Test func aTappedImageOnAPrivateAddressIsRefused() async {
        // `TaoLinkPreviewFetcher.image` refuses these before any socket: not https, an IP literal,
        // a local name.
        for source in ["http://192.168.1.1/a", "https://192.168.1.1/a", "https://10.0.0.1/a", "https://[::1]/a",
                       "https://localhost/a", "https://printer.local/a", "https://user@example.com/a"] {
            #expect(await TaoLinkPreviewFetcher.image(source) == nil, "\(source)")
        }
    }

    // MARK: S-32

    @Test func speechIsRecognisedOnTheDeviceOrNotAtAll() throws {
        let url = URL(fileURLWithPath: "/tmp/voice.m4a")
        #expect(TaoSpeechAudioTranscriber.recognitionRequest(url: url, supportsOnDeviceRecognition: false) == nil)
        let request = try #require(TaoSpeechAudioTranscriber.recognitionRequest(url: url, supportsOnDeviceRecognition: true))
        #expect(request.requiresOnDeviceRecognition)
        #expect(!request.shouldReportPartialResults)
    }
}
