//
//  TaoInviteTests.swift
//  TaoSTests
//
//  docs/client.md "Registration by invitation" (docs/protocol.md "Invites"): the links and the bare
//  code a person brings, the `invite_code` that goes with `POST /v1/accounts` outside the signature,
//  the two `403` refusals, the lookup that checks a code before it is spent, and what the Mac model
//  does with a refusal. Driven through pure functions, a URL protocol on an `.invalid` host and the
//  DEBUG request handler of a hermetic `TaoClientModel()`.
//

import Foundation
import Testing
@testable import TaoS

struct TaoInviteLinkTests {
    private static let code = "7Gx2kQ9mPz4LwT1vRb8N"

    @Test func theAppLinkNamesItsServer() {
        let link = TaoInviteLink.parse("taos://invite?server=https%3A%2F%2Fchat.example.org&code=\(Self.code)")
        #expect(link == TaoInviteLink(serverURL: "https://chat.example.org", code: Self.code))
        // Unencoded, with a trailing slash, as a hand-typed link would be.
        #expect(TaoInviteLink.parse("taos://invite?code=\(Self.code)&server=https://example.org/")?.serverURL == "https://example.org")
        // Without a server it is a code for the server already set.
        #expect(TaoInviteLink.parse("taos://invite?code=\(Self.code)") == TaoInviteLink(serverURL: nil, code: Self.code))
    }

    @Test func theLandingPageLinkIsItsServer() {
        #expect(TaoInviteLink.parse("https://chat.example.org/invite/\(Self.code)")
            == TaoInviteLink(serverURL: "https://chat.example.org", code: Self.code))
        #expect(TaoInviteLink.parse("  https://host.example:8443/invite/\(Self.code)\n")
            == TaoInviteLink(serverURL: "https://host.example:8443", code: Self.code))
        // A broker runs at the root of its host (docs/protocol.md "The broker's public address").
        #expect(TaoInviteLink.parseLink("https://host.example/tao/invite/\(Self.code)") == nil)
        // The development stack on this machine may be plain http; nothing else may.
        #expect(TaoInviteLink.parse("http://127.0.0.1:8080/invite/\(Self.code)")?.serverURL == "http://127.0.0.1:8080")
        #expect(TaoInviteLink.parse("http://evil.example/invite/\(Self.code)") == nil)
        #expect(TaoInviteLink.parse("taos://invite?server=http%3A%2F%2Fevil.example&code=\(Self.code)")?.serverURL == nil)
    }

    @Test func aBareCodeIsBase62() {
        #expect(TaoInviteLink.parse(" \(Self.code) ") == TaoInviteLink(serverURL: nil, code: Self.code))
        #expect(TaoInviteLink.parse("") == nil)
        #expect(TaoInviteLink.parse("not a code") == nil)
        #expect(TaoInviteLink.parse("short") == nil)
        #expect(TaoInviteLink.parse("abc-def_ghi-jkl") == nil)
    }

    @Test func otherLinksAreNoInvitations() {
        #expect(TaoInviteLink.parseLink("taos://contact-bundle/AbCdEfGh12345678") == nil)
        #expect(TaoInviteLink.parseLink("https://chat.example.org/contact-bundle/AbCdEfGh12345678") == nil)
        #expect(TaoInviteLink.parseLink("taos://invite?server=https%3A%2F%2Fchat.example.org") == nil)
        #expect(TaoInviteLink.parseLink(Self.code) == nil)
        // A contact field given an invitation says what it is instead of looking for a bundle.
        #expect(throws: TaoClientError.self) {
            try TaoQRCodePayload.parse("taos://invite?server=https%3A%2F%2Fchat.example.org&code=\(Self.code)")
        }
        if case .contactBundle(let code) = try? TaoQRCodePayload.parse("taos://contact-bundle/AbCdEfGh12345678") {
            #expect(code == "AbCdEfGh12345678")
        } else {
            Issue.record("A contact link stays a contact link")
        }
    }

    @Test func serversCompareWithoutTheirTrailingSlash() {
        #expect(TaoInviteLink.sameServer("https://Chat.Example.org/", "https://chat.example.org"))
        #expect(!TaoInviteLink.sameServer("https://chat.example.org", "https://other.example"))
        #expect(TaoInviteLink.displayHost("https://chat.example.org:8443/x") == "chat.example.org")
    }

    @Test func sealedInviteTokenDecryptsServerAndCode() {
        // Cross-platform vector produced by Rust server (nonce 1..=12, server https://demo.taos.example, code 7Gx2kQ9mPz4LwT1vRb8N).
        let token = "taos1:AQIDBAUGBwgJCgsM2EDHALUTDNleBXeIQIjnbtkrYdfyTaN30BO4GJZI0PaBllITaWB5OnCrYYqEMrCaf9sF_NuhGbdsm_Ml8UhPBTdOlRk0LSZM44d9Ng"
        #expect(TaoInviteLink.parse(token) == TaoInviteLink(serverURL: "https://demo.taos.example", code: Self.code))
        #expect(TaoInviteLink.parseLink(token) == TaoInviteLink(serverURL: "https://demo.taos.example", code: Self.code))
        #expect(TaoInviteLink.parse("taos://invite?token=\(token)") == TaoInviteLink(serverURL: "https://demo.taos.example", code: Self.code))
        #expect(!TaoInviteLink.namesRefusedServer(token))
        // A sealed token is recognized as an invitation QR, never a contact bundle.
        #expect(throws: TaoClientError.self) {
            try TaoQRCodePayload.parse(token)
        }
        // A sealed token pointing to plain http:// is refused as httpsOnly.
        let httpToken = "taos1:AQIDBAUGBwgJCgsM2EDXALUTU-pSRyb2VoDBfYFJc_uiVoF5jX-2FtcZyO6UuV5VckJ6eA-1MKucSPWNQsoT14G98CV0XdfVtLHvYOhq-qpL7g"
        #expect(TaoInviteLink.parseLink(httpToken) == nil)
        #expect(TaoInviteLink.namesRefusedServer(httpToken))
        #expect(TaoInviteLink.namesRefusedServer("taos://invite?token=\(httpToken)"))
        // Tampered ciphertext is rejected.
        #expect(TaoInviteLink.parseLink(String(token.dropLast()) + "A") == nil)
    }
}

struct TaoInviteWireTests {
    @Test func theCodeGoesAlongOutsideTheSignature() throws {
        let account = TaoAccount.generate()
        let plain = try account.registration(displayName: "Anna")
        #expect(!String(decoding: try JSON.data(plain), as: UTF8.self).contains("invite_code"))

        var invited = plain
        invited.inviteCode = "7Gx2kQ9mPz4LwT1vRb8N"
        let object = try #require(try JSONSerialization.jsonObject(with: JSON.data(invited)) as? [String: Any])
        #expect(object["invite_code"] as? String == "7Gx2kQ9mPz4LwT1vRb8N")
        #expect(canonicalKeyBundle(invited) == canonicalKeyBundle(plain))
        #expect(invited.keyBundleSignature == plain.keyBundleSignature)
    }

    @Test func serverInfoNamesTheMode() throws {
        func info(_ registration: String?) throws -> ServerInfoPayload {
            let field = registration.map { #","registration":"\#($0)""# } ?? ""
            return try JSONDecoder().decode(ServerInfoPayload.self, from: Data("""
            {"name":"t","version":"1","protocol_version":"v1","server_time":1,
             "stats":{"account_count":1,"device_count":1,"active_device_count":1,"push_token_count":0,
              "subscription_count":0,"requested_subscription_count":0,"accepted_subscription_count":0,
              "revoked_subscription_count":0,"message_count":0,"pending_delivery_count":0,
              "contact_bundle_count":0,"online_account_count":0,"online_device_count":0}\(field)}
            """.utf8))
        }
        #expect(try info("invite").registersByInvite)
        #expect(try !info("open").registersByInvite)
        // An older broker says nothing: open, as it always was.
        #expect(try !info(nil).registersByInvite)
    }

    @Test func refusalsAreReadFromTheBody() {
        #expect(TaoInvite.refusal(inResponseBody: Data(#"{"error":"invite_required"}"#.utf8)) == .required)
        #expect(TaoInvite.refusal(inResponseBody: Data(#"{"error":"invite_invalid"}"#.utf8)) == .invalid)
        #expect(TaoInvite.refusal(inResponseBody: Data(#"{"error":"forbidden"}"#.utf8)) == nil)
        #expect(TaoInvite.refusal(inResponseBody: Data("<html>".utf8)) == nil)
    }
}

/// A broker on an `.invalid` host that refuses registrations and answers invitation lookups.
private final class InviteBrokerProtocol: URLProtocol, @unchecked Sendable {
    static let host = "invite-broker.invalid"
    nonisolated(unsafe) static var refusal = "invite_required"

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        let (status, body): (Int, String)
        switch path {
        case "/v1/accounts": (status, body) = (403, #"{"error":"\#(Self.refusal)"}"#)
        case "/v1/invites/7Gx2kQ9mPz4LwT1vRb8N":
            (status, body) = (200, #"{"valid":true,"server_name":"invite-broker.invalid","server":"https://invite-broker.invalid","expires_at":1793167666670}"#)
        case "/v1/invites/SpentSpentSpent12345": (status, body) = (200, #"{"valid":false,"server_name":"invite-broker.invalid","server":"https://invite-broker.invalid","expires_at":null}"#)
        default: (status, body) = (429, #"{"error":"too many invite lookups"}"#)
        }
        client?.urlProtocol(
            self,
            didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct TaoInviteBrokerTests {
    private let client = TaoServerClient(serverURL: "https://\(InviteBrokerProtocol.host)")

    @Test func theTwoRefusalsAreTheirOwnErrors() async throws {
        #expect(URLProtocol.registerClass(InviteBrokerProtocol.self))
        TaoAPISession.register(InviteBrokerProtocol.self)
        defer { URLProtocol.unregisterClass(InviteBrokerProtocol.self); TaoAPISession.unregister(InviteBrokerProtocol.self) }
        let registration = try TaoAccount.generate().registration(displayName: nil)
        for (wire, refusal) in [("invite_required", TaoInviteRefusal.required), ("invite_invalid", .invalid)] {
            InviteBrokerProtocol.refusal = wire
            do {
                let _: AccountResponsePayload = try await client.unsignedJSON(method: "POST", path: "/v1/accounts", payload: registration)
                Issue.record("A 403 registration was not an error")
            } catch TaoClientError.invite(let got) {
                #expect(got == refusal)
            } catch {
                Issue.record("\(wire) must be TaoClientError.invite, not \(error)")
            }
        }
    }

    @Test func aCodeIsCheckedBeforeItIsSpent() async throws {
        #expect(URLProtocol.registerClass(InviteBrokerProtocol.self))
        TaoAPISession.register(InviteBrokerProtocol.self)
        defer { URLProtocol.unregisterClass(InviteBrokerProtocol.self); TaoAPISession.unregister(InviteBrokerProtocol.self) }
        let lookUp: (String, String) async throws -> TaoInviteLookupPayload = { server, code in
            try await TaoServerClient(serverURL: server).lookUpInvite(code: code)
        }
        let accepted = try await TaoInviteLink.check(
            "taos://invite?server=https%3A%2F%2Finvite-broker.invalid&code=7Gx2kQ9mPz4LwT1vRb8N",
            currentServer: "https://chat.example.org", canChangeServer: true, lookUp: lookUp
        )
        #expect(accepted == TaoAcceptedInvite(serverURL: "https://invite-broker.invalid", code: "7Gx2kQ9mPz4LwT1vRb8N", serverName: "invite-broker.invalid"))

        // A code typed after a link was opened goes to that link's server.
        let typed = try await TaoInviteLink.check(
            "7Gx2kQ9mPz4LwT1vRb8N", linkServer: "https://invite-broker.invalid",
            currentServer: "https://chat.example.org", canChangeServer: true, lookUp: lookUp
        )
        #expect(typed.serverURL == "https://invite-broker.invalid")

        await #expect(throws: TaoInviteProblem(message: TaoInviteRefusal.invalid.message)) {
            try await TaoInviteLink.check("SpentSpentSpent12345", currentServer: "https://invite-broker.invalid", canChangeServer: false, lookUp: lookUp)
        }
        await #expect(throws: TaoInviteProblem.unreadable) {
            try await TaoInviteLink.check("hello there", currentServer: "https://invite-broker.invalid", canChangeServer: false, lookUp: lookUp)
        }
        // An account with chats on one server is not moved by a link for another.
        await #expect(throws: TaoInviteProblem.otherServer("https://invite-broker.invalid", current: "https://chat.example.org")) {
            try await TaoInviteLink.check(
                "https://invite-broker.invalid/invite/7Gx2kQ9mPz4LwT1vRb8N",
                currentServer: "https://chat.example.org", canChangeServer: false, lookUp: lookUp
            )
        }
        do {
            _ = try await TaoInviteLink.check("RateLimitedCode12345", currentServer: "https://invite-broker.invalid", canChangeServer: false, lookUp: lookUp)
            Issue.record("A 429 lookup was not an error")
        } catch let problem as TaoInviteProblem {
            #expect(problem.message.contains("Try again in a minute"))
        }
    }
}

@MainActor
struct TaoInviteModelTests {
    @Test func aRefusalOpensTheSheetOnceAndA409EndsIt() async throws {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        model.debugSetPendingInviteCode("7Gx2kQ9mPz4LwT1vRb8N")
        var sent: [String: Any] = [:]
        var calls: [String] = []
        model.debugSetRequestHandler { method, path, body in
            calls.append("\(method) \(path)")
            if path == "/v1/accounts" {
                sent = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                throw TaoClientError.invite(.invalid)
            }
            throw TaoClientError.server(#"{"error":"account not found"}"#)
        }

        await model.registerAccountOnServer()

        #expect(sent["invite_code"] as? String == "7Gx2kQ9mPz4LwT1vRb8N")
        // The broker is asked whether it knows the account before the refusal is believed.
        #expect(calls == ["POST /v1/accounts", "GET /v1/accounts/\(own)"])
        #expect(model.inviteRefusal == .invalid)
        #expect(model.isInviteSheetPresented)
        // An invalid code is dropped: the next try asks for another instead of sending it again.
        #expect(model.pendingInviteCode == nil)

        // The person closes the sheet; the same refusal again does not reopen it.
        model.isInviteSheetPresented = false
        await model.registerAccountOnServer()
        #expect(!model.isInviteSheetPresented)

        // A 409 is "registered", whatever came before.
        model.debugSetRequestHandler { _, _, _ in throw TaoClientError.server(#"{"error":"account already exists"}"#) }
        await model.registerAccountOnServer()
        #expect(model.inviteRefusal == nil)
    }

    @Test func aRefusedKnownAccountIsRegistered() async {
        let model = TaoClientModel()
        let own = model.debugInstallOwnAccount()
        model.debugSetRequestHandler { method, path, _ in
            if path == "/v1/accounts" { throw TaoClientError.invite(.required) }
            #expect(method == "GET" && path == "/v1/accounts/\(own)")
            return Data(#"{"account_id":"\#(own)","signing_public_key":"s","encryption_public_key":"e","active_device_ids":[]}"#.utf8)
        }

        await model.registerAccountOnServer()

        #expect(model.inviteRefusal == nil)
        #expect(!model.isInviteSheetPresented)
    }
}
