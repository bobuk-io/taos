//
//  TaoLocalSafetyTests.swift
//  TaoSTests
//
//  Device-local half: the owner check before the
//  transfer QR, Erase, Reissue Keys and Delete Account (an injected authenticator — the real
//  LocalAuthentication is never reached here); the decrypted temporary files going when the last
//  viewer closes; the API session that never redirects a signed request and keeps no cache; a
//  damaged identity item that is an error, not "no account"; secrets on the Mac's pasteboard.
//

import AppKit
import Foundation
import LocalAuthentication
import Testing
@testable import TaoS

// MARK: - The owner check

@MainActor
private final class RecordingAuthenticator {
    var asked: [TaoOwnerAction] = []
    var answer: TaoOwnerCheckOutcome

    init(_ answer: TaoOwnerCheckOutcome) {
        self.answer = answer
    }

    func install(on check: TaoOwnerCheck) {
        check.authenticator = { [self] action in
            asked.append(action)
            return answer
        }
    }
}

@MainActor
@Suite(.serialized)
struct TaoOwnerCheckTests {
    private func model(answer: TaoOwnerCheckOutcome) -> (TaoClientModel, RecordingAuthenticator) {
        let model = TaoClientModel()
        let recorder = RecordingAuthenticator(answer)
        recorder.install(on: model.ownerCheck)
        return (model, recorder)
    }

    /// The hermetic model never puts up a system prompt on its own.
    @Test func aHermeticModelConfirmsWithoutLocalAuthentication() async {
        let model = TaoClientModel()
        #expect(await model.ownerCheck.confirm(.deleteAccount))
    }

    @Test func theTransferQRAsksFirstAndARefusalShowsNothing() async {
        let (model, recorder) = model(answer: .refused)
        _ = model.debugInstallOwnAccount()
        model.status = "before"

        await model.createTransferQR()

        #expect(recorder.asked == [.showTransferQR])
        #expect(model.transferQRPayload.isEmpty)
        #expect(model.status == "before", "a refused check went on: \(model.status)")

        recorder.answer = .confirmed
        await model.createTransferQR()
        #expect(recorder.asked == [.showTransferQR, .showTransferQR])
        // A hermetic model makes no key export: past the check it says so.
        #expect(model.status != "before")
    }

    @Test func deleteAccountAsksFirstAndARefusalSendsNothing() async {
        let (model, recorder) = model(answer: .refused)
        let own = model.debugInstallOwnAccount()
        var calls: [String] = []
        model.debugSetRequestHandler { method, path, _ in
            calls.append("\(method) \(path)")
            return Data(#"{"account_id":"\#(own)","deleted":true}"#.utf8)
        }

        await model.deleteAccount()
        #expect(recorder.asked == [.deleteAccount])
        #expect(calls.isEmpty)
        #expect(model.account?.accountID == own)
        #expect(!model.isDeletingAccount)

        recorder.answer = .confirmed
        await model.deleteAccount()
        #expect(recorder.asked == [.deleteAccount, .deleteAccount])
        #expect(calls == ["DELETE /v1/accounts/me"])
        #expect(model.account == nil)
    }

    @Test func eraseAndReissueAskFirst() async {
        let (model, recorder) = model(answer: .refused)
        _ = model.debugInstallOwnAccount()
        let other = TaoDeviceEntry(deviceID: "other-device", label: "Old iPhone", thisDevice: false)

        #expect(await model.eraseDevice(other) == nil)
        #expect(await model.reissueKeysByOwner() == nil)
        #expect(recorder.asked == [.eraseDevice, .reissueKeys])

        // This device is never erased from here, and nothing asks for it.
        let this = TaoDeviceEntry(deviceID: model.deviceID, label: "This Mac", thisDevice: true)
        #expect(await model.eraseDevice(this) == nil)
        #expect(recorder.asked == [.eraseDevice, .reissueKeys])
    }

    /// Without a passcode the warning comes up; the action goes on only on "… Anyway".
    @Test func noPasscodeWarnsAndGoesOnOnlyWhenTold() async {
        let check = TaoOwnerCheck { _ in .noPasscode }

        async let first = check.confirm(.showTransferQR)
        while check.warning == nil { await Task.yield() }
        #expect(check.warning?.action == .showTransferQR)
        #expect(check.warning?.action.proceedAnywayTitle == "Show Anyway")
        check.answerWarning(proceed: true)
        #expect(await first)
        #expect(check.warning == nil)

        async let second = check.confirm(.deleteAccount)
        while check.warning == nil { await Task.yield() }
        #expect(check.warning?.action.proceedAnywayTitle == "Continue Anyway")
        check.answerWarning(proceed: false)
        #expect(await second == false)
    }

    /// Only `passcodeNotSet` means "cannot ask"; any other error is a refusal.
    @Test func onlyPasscodeNotSetIsNoPasscode() {
        #expect(TaoOwnerCheck.isNoPasscode(LAError(.passcodeNotSet)))
        #expect(!TaoOwnerCheck.isNoPasscode(LAError(.biometryLockout)))
        #expect(!TaoOwnerCheck.isNoPasscode(LAError(.notInteractive)))
        #expect(!TaoOwnerCheck.isNoPasscode(nil))
        #expect(!TaoOwnerCheck.isNoPasscode(CocoaError(.fileNoSuchFile)))
    }
}

// MARK: - Temporary files

@MainActor
@Suite(.serialized)
struct TaoTemporaryFileTests {
    @Test func theDecryptedCopiesGoWhenTheLastViewerCloses() {
        defer { TaoTemporaryFileViewers.resetForTesting() }
        var purges = 0
        TaoTemporaryFileViewers.resetForTesting()
        TaoTemporaryFileViewers.purge = { purges += 1 }

        TaoTemporaryFileViewers.begin()
        TaoTemporaryFileViewers.begin()
        TaoTemporaryFileViewers.appDidEnterBackground()
        #expect(purges == 0, "a viewer is still open")
        TaoTemporaryFileViewers.end()
        #expect(purges == 0)
        TaoTemporaryFileViewers.end()
        #expect(purges == 1)
        TaoTemporaryFileViewers.end()
        #expect(purges == 1, "an extra close changes nothing")
        TaoTemporaryFileViewers.appDidEnterBackground()
        #expect(purges == 2)
    }

    @Test func aPurgeKeepsOnlyTheFilesHandedOver() throws {
        defer { TaoTemporaryFileHandOver.clear() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TaoTemporaryFileTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let viewed = root.appendingPathComponent("aa/photo.jpg")
        let handed = root.appendingPathComponent("bb/report.pdf")
        for file in [viewed, handed] {
            try TaoTemporaryFiles.makeDirectory(file.deletingLastPathComponent())
            try Data([1, 2, 3]).write(to: file, options: TaoTemporaryFiles.writeOptions)
        }
        TaoTemporaryFileHandOver.keep([handed])

        TaoTemporaryFiles.remove(root, keeping: TaoTemporaryFileHandOver.paths())
        #expect(!FileManager.default.fileExists(atPath: viewed.path))
        #expect(FileManager.default.fileExists(atPath: handed.path))

        TaoTemporaryFiles.remove(root, keeping: [])
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func theFolderNamesAndTheMacsRoot() {
        #expect(TaoTemporaryFiles.groupFolderName == "TaoSTemp")
        #expect(TaoTemporaryFiles.Folder.allCases.map(\.rawValue)
                == ["TaoSAttachments", "TaoSVideoPlayback", "TaoSPickedMovies", "TaoSDroppedItems", "TaoSPasted"])
        #expect(TaoTemporaryFiles.Folder.allCases.filter(\.holdsDecryptedContent) == [.attachments, .videoPlayback])
        #expect(TaoVideoPlaybackFiles.directory == TaoTemporaryFiles.directory(.videoPlayback))
        #expect(TaoTemporaryFiles.root.standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL)
    }
}

// MARK: - The API session

/// A broker that redirects `/v1/redirect/…` to `/v1/landed`, and answers `/v1/moved/…` with a final
/// `302` — what a session hands back once its delegate refuses a redirect (a stub protocol whose
/// redirect is refused never finishes, so the refusal itself is tested on the delegate).
private final class RedirectingBroker: URLProtocol, @unchecked Sendable {
    static let host = "api-session.invalid"
    nonisolated(unsafe) static var landed: [String] = []
    static var target: URL { URL(string: "https://\(host)/v1/landed")! }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let found = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil,
                                    headerFields: ["Location": Self.target.absoluteString])!
        if url.path.hasPrefix("/v1/redirect") {
            var next = URLRequest(url: Self.target)
            next.allHTTPHeaderFields = request.allHTTPHeaderFields
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: found)
            return
        }
        if url.path.hasPrefix("/v1/moved") {
            client?.urlProtocol(self, didReceive: found, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        Self.landed.append(url.path)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                               headerFields: ["Content-Type": "application/json",
                                                                              "Cache-Control": "max-age=3600"])!,
                            cacheStoragePolicy: .allowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct TaoAPISessionTests {
    @Test func theSessionKeepsNothing() {
        let configuration = TaoAPISession.shared.configuration
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(TaoAPISession.shared.delegate is TaoAPISessionDelegate)
    }

    /// The session's delegate refuses every redirect of a signed request and lets an unsigned one go.
    @Test func aSignedRequestIsNeverRedirected() async throws {
        let delegate = TaoAPISessionDelegate()
        let found = try #require(HTTPURLResponse(url: RedirectingBroker.target, statusCode: 302, httpVersion: nil,
                                                 headerFields: ["Location": "https://elsewhere.invalid/x"]))
        let next = URLRequest(url: URL(string: "https://elsewhere.invalid/x")!)

        var signed = URLRequest(url: URL(string: "https://\(RedirectingBroker.host)/v1/redirect/signed")!)
        signed.setValue("signature", forHTTPHeaderField: "x-tao-signature")
        let signedTask = TaoAPISession.shared.dataTask(with: signed)
        defer { signedTask.cancel() }
        let signedNext = await withCheckedContinuation { continuation in
            delegate.urlSession(TaoAPISession.shared, task: signedTask, willPerformHTTPRedirection: found,
                                newRequest: next) { continuation.resume(returning: $0) }
        }
        #expect(signedNext == nil)

        let unsignedTask = TaoAPISession.shared.dataTask(with: URLRequest(url: URL(string: "https://\(RedirectingBroker.host)/v1/redirect/info")!))
        defer { unsignedTask.cancel() }
        let unsignedNext = await withCheckedContinuation { continuation in
            delegate.urlSession(TaoAPISession.shared, task: unsignedTask, willPerformHTTPRedirection: found,
                                newRequest: next) { continuation.resume(returning: $0) }
        }
        #expect(unsignedNext?.url == next.url)
    }

    /// A registered test broker reaches this session through the bridge, redirects included.
    @Test func anUnsignedRequestFollowsThroughTheBridge() async throws {
        TaoAPISession.register(RedirectingBroker.self)
        defer { TaoAPISession.unregister(RedirectingBroker.self) }
        RedirectingBroker.landed = []
        let unsigned = URLRequest(url: URL(string: "https://\(RedirectingBroker.host)/v1/redirect/info")!)
        let (_, response) = try await TaoAPISession.shared.data(for: unsigned)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(RedirectingBroker.landed == ["/v1/landed"])
    }

    /// A signed request through `TaoServerClient` takes a `3xx` for an error, not for an answer.
    @Test func theServerClientTakesARedirectForAnError() async throws {
        TaoAPISession.register(RedirectingBroker.self)
        defer { TaoAPISession.unregister(RedirectingBroker.self) }
        RedirectingBroker.landed = []
        let client = TaoServerClient(serverURL: "https://\(RedirectingBroker.host)")
        do {
            let _: RosterResponsePayload = try await client.signedRequest(
                method: "GET", path: "/v1/moved/roster", body: Data(), account: TaoAccount.generate(), deviceID: "mac"
            )
            Issue.record("a redirect was taken for an answer")
        } catch {}
        #expect(RedirectingBroker.landed.isEmpty)
    }
}

// MARK: - The identity item

struct TaoIdentityItemTests {
    /// An item that is there but does not decode is `damaged`, never `missing` (which would erase
    /// the local data at launch).
    @Test func anUndecodableIdentityIsDamagedNotMissing() throws {
        guard case .damaged = TaoTest.scope.identity.decode(Data("not an identity".utf8)) else {
            Issue.record("garbage decoded as something else")
            return
        }
        guard case .damaged = TaoTest.scope.identity.decode(Data(#"{"version":"x"}"#.utf8)) else {
            Issue.record("a partial export decoded as something else")
            return
        }
        let account = TaoAccount.generate()
        let data = try JSONEncoder().encode(account.rawExport())
        guard case .found(let decoded) = TaoTest.scope.identity.decode(data) else {
            Issue.record("a good identity did not decode")
            return
        }
        #expect(decoded.accountID == account.accountID)
    }
}

// MARK: - Notifications and the pasteboard

@MainActor
struct TaoLocalPrivacySettingsTests {
    @Test func hideNotificationTextIsOffUntilTurnedOn() throws {
        let defaults = try #require(UserDefaults(suiteName: "TaoLocalPrivacyTests-\(UUID().uuidString)"))
        #expect(!TaoNotificationPrivacy.hidesText(defaults))
        TaoNotificationPrivacy.setHidesText(true, defaults)
        #expect(TaoNotificationPrivacy.hidesText(defaults))
        #expect(defaults.bool(forKey: "TaoHideNotificationText"))
    }

    /// The Mac clears a copied secret only while the pasteboard still holds it.
    @Test func theMacClearsASecretOnlyIfNothingElseWasCopied() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("TaoLocalPrivacyTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("secret", forType: .string)
        let copied = pasteboard.changeCount
        TaoSecretPasteboard.clearIfUnchanged(pasteboard, since: copied)
        #expect(pasteboard.string(forType: .string) == nil)

        pasteboard.clearContents()
        pasteboard.setString("secret", forType: .string)
        let second = pasteboard.changeCount
        pasteboard.clearContents()
        pasteboard.setString("the person's own copy", forType: .string)
        TaoSecretPasteboard.clearIfUnchanged(pasteboard, since: second)
        #expect(pasteboard.string(forType: .string) == "the person's own copy")
        #expect(TaoSecretPasteboard.lifetime == 60)
    }
}
