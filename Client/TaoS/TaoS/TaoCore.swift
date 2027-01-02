//
//  TaoCore.swift
//  TaoS
//
//  Shared account, signing, wire payload, and encoding primitives.
//

import CryptoKit
import Foundation
import UniformTypeIdentifiers
import Security
import os

enum TaoClientError: LocalizedError {
    /// HTTP 410: the account that signed the request (or is registering) was deleted, here or
    /// elsewhere (docs/protocol.md "Deleting an account"). Never a contact that is gone, which is 404.
    /// The proof is the signed statement the broker gives with it, if any (docs/protocol.md "Signed orders").
    case accountDeleted(TaoDeletionProof)
    case invalidBase64
    case invalidAudio
    case invalidCiphertext
    case invalidExport
    case invalidFile
    case invalidImage
    case invalidResponse
    case invalidURL
    case imageTooLarge(Int)
    /// 403 `invite_required` / `invite_invalid` on `POST /v1/accounts` (docs/protocol.md "Invites").
    case invite(TaoInviteRefusal)
    /// An invitation link given where a contact link was expected (docs/client.md "Registration by invitation").
    case inviteLinkNotContact
    case missingAccount
    /// docs/client.md "Key pinning and the safety code": the contact's offered key is held aside, so
    /// nothing is sealed to it.
    case contactKeyChanged(String)
    case server(String)
    case speechRecognitionDenied
    case speechRecognitionUnavailable
    /// docs/protocol.md "Account Transfer QR": the payload is past its ten minutes (or dated ahead
    /// of this device's clock by more than the leeway).
    case transferExpired
    /// docs/protocol.md "Account Transfer QR": a payload without a usable `server_url`, made by an older TaoS.
    case transferNoServer
    /// docs/protocol.md "Account Transfer QR": the payload of a reissued account without its
    /// `key_chain`, made by an older TaoS. Said as `transferNoServer` is: update the other device.
    case transferNoKeyChain
    /// A reissued account's transfer QR cannot be made before this device holds the account's own
    /// chain (`GET /v1/accounts/{id}`): every importer would refuse it.
    case transferKeyChainUnknown
    /// docs/protocol.md "Remote wipe": `403 {"error": "device_wiped", "by": …}` — this device was
    /// ordered to erase itself (`by` is `admin` or `account`), with the signed order once there is one
    /// (docs/protocol.md "Signed orders").
    case deviceWiped(TaoWipeRefusal)
    /// docs/protocol.md "Blocking": `403 {"error": "blocked"}` — the recipient blocks this account.
    /// Final: the message is not delivered and never retried.
    case blocked
    /// docs/protocol.md "Calls": `409 call_already_ringing` — a call between the two is ringing.
    case callAlreadyRinging
    /// docs/protocol.md "Frozen accounts": `403 {"error": "account_frozen", "account_id": …}` — the
    /// server admin switched that account off. Final, never retried; this account's own id means the
    /// frozen notice (`TaoFreeze.subject`), any other id that the account it reached is frozen.
    case accountFrozen(String)
    /// docs/protocol.md "Key rotation and device keys": `401 {"error": "key_rotated", "key_generation": N}`
    /// — another device reissued the account's keys; this one fetches its package. A broker with
    /// `signed-orders` adds the account's `key_chain`, which must prove it (docs/protocol.md "Signed orders").
    case keyRotated(TaoKeyRotatedRefusal)
    /// The last rotation left no package for this device, or the package does not check: the device
    /// was left out and no longer has the account.
    case keysLeftOut
    /// docs/client.md "Key rotation": a rotation that cannot be made (the own chain does not hold).
    case keyRotation(String)
    /// docs/protocol.md "Device request keys": `401 {"error": "device_key_required"}` — this device
    /// is bound, so the broker takes only what its request key signs in its name.
    case deviceKeyRequired
    /// `401 {"error": "device_key_unknown"}` — a request signed by a request key the broker has not
    /// bound for this device.
    case deviceKeyUnknown
    /// `409 {"error": "device_key_bound"}`, or a claim this device's own request key cannot answer:
    /// another installation bound this device's id first (docs/client.md "Device request keys").
    case deviceKeyBound
    /// docs/protocol.md "Signing out": `403 {"error": "device_signed_out"}` — this device took itself
    /// off the account; its id is spent.
    case deviceSignedOut
    /// `409 {"error": "last_device"}`: no other device would be left, and the request did not say that
    /// the person knows.
    case lastDevice

    var errorDescription: String? {
        switch self {
        case .accountDeleted:
            String(localized: "This account was deleted.", comment: "Error; may follow the name of the action that failed")
        case .contactKeyChanged(let name):
            String(localized: "\(name)'s security key has changed. Compare the safety code or accept the new key before sending.", comment: "Error; may follow the name of the action that failed")
        case .invalidBase64:
            String(localized: "Invalid base64 payload.", comment: "Error; may follow the name of the action that failed")
        case .invalidAudio:
            String(localized: "Invalid audio payload.", comment: "Error; may follow the name of the action that failed")
        case .invalidCiphertext:
            String(localized: "Invalid ciphertext payload.", comment: "Error; may follow the name of the action that failed")
        case .invalidExport:
            String(localized: "Invalid key export payload.", comment: "Error; may follow the name of the action that failed")
        case .invalidFile:
            String(localized: "Invalid file payload.", comment: "Error; may follow the name of the action that failed")
        case .invalidImage:
            String(localized: "Invalid image payload.", comment: "Error; may follow the name of the action that failed")
        case .invalidResponse:
            String(localized: "Invalid server response.", comment: "Error; may follow the name of the action that failed")
        case .invalidURL:
            String(localized: "Invalid server URL.", comment: "Error; may follow the name of the action that failed")
        case .imageTooLarge(let maxBytes):
            String(localized: "Image is larger than \(ByteCountFormatter.string(fromByteCount: Int64(maxBytes), countStyle: .file)).", comment: "Error; may follow the name of the action that failed")
        case .invite(let refusal):
            refusal.message
        case .inviteLinkNotContact:
            String(localized: "This is an invitation to create an account, not a contact link.", comment: "A pasted or scanned invitation link where a contact link was expected")
        case .missingAccount:
            String(localized: "Local account is not ready.", comment: "Error; may follow the name of the action that failed")
        case .server(let message):
            String(localized: "Server error: \(message)", comment: "Error; may follow the name of the action that failed")
        case .speechRecognitionDenied:
            String(localized: "Speech recognition permission is denied.", comment: "Error; may follow the name of the action that failed")
        case .speechRecognitionUnavailable:
            String(localized: "Speech recognition is unavailable.", comment: "Error; may follow the name of the action that failed")
        case .transferExpired:
            String(localized: "This transfer code has expired. Show a new one on the other device.", comment: "A scanned or opened account transfer QR older than its ten minutes")
        case .transferNoServer, .transferNoKeyChain:
            String(localized: "This transfer code is from an older TaoS. Update TaoS on the other device and show a new code.", comment: "transfer_no_server: a transfer payload without server_url")
        case .transferKeyChainUnknown:
            String(localized: "This account's key chain has not come from the server yet. Connect to the server and try again.", comment: "transfer_key_chain_unknown: a reissued account's transfer QR cannot be made before its key chain is known")
        case .deviceWiped:
            String(localized: "This device was erased", comment: "wiped_title")
        case .deviceSignedOut:
            String(localized: "This device was signed out of the account.", comment: "403 device_signed_out: an error; may follow the name of the action that failed")
        case .lastDevice:
            String(localized: "This is the account's only device.", comment: "409 last_device: an error; may follow the name of the action that failed")
        case .blocked:
            String(localized: "Not delivered: this person has blocked you.", comment: "403 blocked without a name at hand")
        case .callAlreadyRinging:
            String(localized: "A call between you is already ringing.", comment: "409 call_already_ringing without a name at hand")
        case .accountFrozen:
            String(localized: "Not delivered: this account is switched off.", comment: "frozen_peer")
        case .keyRotated:
            String(localized: "This account's keys were reissued on another device.", comment: "Error; may follow the name of the action that failed")
        case .keysLeftOut:
            String(localized: "The account's keys were reissued on another device, and this device did not get the new ones. The account, its messages and files are no longer here.", comment: "wiped_body_keys")
        case .keyRotation(let reason):
            reason
        case .deviceKeyRequired:
            String(localized: "The server takes only what this device's own request key signs.", comment: "Error; may follow the name of the action that failed")
        case .deviceKeyUnknown:
            String(localized: "The server does not know this device's request key.", comment: "Error; may follow the name of the action that failed")
        case .deviceKeyBound:
            String(localized: "This device's ID is taken by another installation", comment: "device_key_bound_title")
        }
    }
}

/// docs/client.md "Deleting the account": why a device holds no account any more. The Mac keeps it in
/// its snapshot (`left_account`) so that a relaunch does not create an identity silently (M-APP-03);
/// both platforms show its notice where they land (design-spec §4.18.1).
nonisolated enum TaoLeftAccount: String, Codable, Sendable {
    /// Settings › Account › Delete Account, on this device.
    case deleted
    /// A 410: deleted from another device of the account, or by the server admin.
    case deletedElsewhere = "deleted_elsewhere"
    /// docs/client.md "Signing out": this device left it.
    case signedOut = "signed_out"

    var notice: String {
        switch self {
        case .deleted:
            String(localized: "Your account was deleted.", comment: "Shown where the app lands after Delete Account")
        case .deletedElsewhere:
            String(localized: "This account was deleted.", comment: "Shown where the app lands after a 410")
        case .signedOut:
            String(localized: "You signed out of the account on this device.", comment: "Shown where the app lands after Sign Out")
        }
    }
}

// MARK: - Registration by invitation (docs/protocol.md "Invites", docs/client.md "Registration by invitation")

nonisolated enum TaoInvite {
    /// `GET /v1/server-info` `registration` of a broker that registers only by invitation.
    static let inviteMode = "invite"
    static let requiredError = "invite_required"
    static let invalidError = "invite_invalid"

    /// The refusal a `403` body names, if it names one.
    static func refusal(inResponseBody body: Data) -> TaoInviteRefusal? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = object["error"] as? String else { return nil }
        switch error {
        case requiredError: return .required
        case invalidError: return .invalid
        default: return nil
        }
    }
}

/// Why the broker would not register this account (docs/protocol.md "Invites").
nonisolated enum TaoInviteRefusal: String, Codable, Equatable, Sendable {
    /// `invite_required`: the broker registers only by invitation and none was sent.
    case required
    /// `invite_invalid`: the code is unknown, expired, revoked or used up (the broker never says which).
    case invalid

    var message: String {
        switch self {
        case .required:
            String(localized: "This server creates accounts by invitation only. Enter the code from your invitation.", comment: "invite_required from the broker")
        case .invalid:
            String(localized: "This invitation doesn’t work: it may have expired, been used up or been revoked. Ask for a new one.", comment: "invite_invalid from the broker, or a lookup that says valid: false")
        }
    }
}

/// An invitation as a person brings it: `taos://invite?server=<url>&code=<code>`, the landing page's
/// `<server>/invite/<code>`, or the bare code. A link names its server; a bare code is for the one
/// already set.
nonisolated struct TaoInviteLink: Equatable, Sendable {
    /// `scheme://host[:port][/prefix]` without a trailing `/`; nil for a bare code.
    var serverURL: String?
    var code: String

    /// A link or a bare code; nil for anything else (an empty field, a contact link, prose).
    static func parse(_ text: String) -> TaoInviteLink? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let link = parseLink(trimmed) { return link }
        return isCode(trimmed) ? TaoInviteLink(serverURL: nil, code: trimmed) : nil
    }

    private static let sealedTokenPrefix = "taos1:"
    private static let sealedTokenContext = Data("taos:invite-token:v1".utf8)

    private struct SealedInvitePayload: Decodable {
        let s: String
        let c: String
    }

    private enum SealedTokenDecode {
        case valid(TaoInviteLink)
        case refusedServer(code: String)
        case none
    }

    /// Decrypts a `taos1:<base64url>` invite token (AES-256-GCM, key = SHA-256("taos:invite-token:v1"),
    /// AAD = "taos:invite-token:v1", wire = nonce(12) || ciphertext || tag(16), plaintext JSON `{"s","c"}`).
    private static func decodeSealedToken(_ raw: String) -> SealedTokenDecode {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(sealedTokenPrefix) else { return .none }
        let encoded = String(trimmed.dropFirst(sealedTokenPrefix.count))
        guard !encoded.isEmpty else { return .none }
        var base64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 { return .none }
        if remainder > 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        guard let wire = Data(base64Encoded: base64), wire.count >= 12 + 16 else { return .none }
        let key = SymmetricKey(data: SHA256.hash(data: sealedTokenContext))
        guard let box = try? AES.GCM.SealedBox(combined: wire),
              let plaintext = try? AES.GCM.open(box, using: key, authenticating: sealedTokenContext),
              let payload = try? JSONDecoder().decode(SealedInvitePayload.self, from: plaintext),
              isCode(payload.c) else { return .none }
        if let server = normalizedServerURL(payload.s) {
            return .valid(TaoInviteLink(serverURL: server, code: payload.c))
        }
        return .refusedServer(code: payload.c)
    }

    /// Only the link and sealed-token forms, never a bare code.
    static func parseLink(_ text: String) -> TaoInviteLink? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .valid(let link) = decodeSealedToken(trimmed) {
            return link
        }
        guard let components = URLComponents(string: trimmed), let scheme = components.scheme?.lowercased() else { return nil }
        if scheme == "taos" {
            guard components.host?.lowercased() == "invite" else { return nil }
            if let token = components.queryItems?.first(where: { $0.name == "token" || $0.name == "t" })?.value {
                if case .valid(let link) = decodeSealedToken(token) {
                    return link
                }
                return nil
            }
            guard let code = components.queryItems?.first(where: { $0.name == "code" })?.value, isCode(code) else { return nil }
            let server = components.queryItems?.first(where: { $0.name == "server" })?.value.flatMap(normalizedServerURL)
            return TaoInviteLink(serverURL: server, code: code)
        }
        guard let (base, code) = landingPage(components) else { return nil }
        guard let server = normalizedServerURL(base) else { return nil }
        return TaoInviteLink(serverURL: server, code: code)
    }

    /// `<origin>/invite/<code>`: the origin as written and the code. A broker runs at the root of its
    /// host (docs/protocol.md "The broker's public address"), so a path before `/invite` is no link.
    private static func landingPage(_ components: URLComponents) -> (String, String)? {
        guard let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty else { return nil }
        let parts = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 2, parts[0] == "invite", isCode(parts[1]) else { return nil }
        var base = "\(scheme)://\(host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host)"
        if let port = components.port { base += ":\(port)" }
        return (base, parts[1])
    }

    /// An invitation link whose server TaoS will not use: plain `http` on a host that is not this
    /// machine, or not an origin — `invite_https_only` (docs/client.md "The server's address").
    static func namesRefusedServer(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .refusedServer = decodeSealedToken(trimmed) {
            return true
        }
        guard let components = URLComponents(string: trimmed), let scheme = components.scheme?.lowercased() else { return false }
        if scheme == "taos" {
            guard components.host?.lowercased() == "invite" else { return false }
            if let token = components.queryItems?.first(where: { $0.name == "token" || $0.name == "t" })?.value {
                if case .refusedServer = decodeSealedToken(token) { return true }
                return false
            }
            guard let server = components.queryItems?.first(where: { $0.name == "server" })?.value else { return false }
            return normalizedServerURL(server) == nil
        }
        guard let (base, _) = landingPage(components) else { return false }
        return normalizedServerURL(base) == nil
    }

    /// A code is base62 (20 characters from this broker; anything from 8 to 128 is let through and
    /// left to the lookup to judge).
    static func isCode(_ value: String) -> Bool {
        (8...128).contains(value.utf8.count)
            && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    /// The server's address as `TaoServerAddress` takes it; nil for anything else. A link must not
    /// point the app at a server in the clear.
    static func normalizedServerURL(_ value: String) -> String? {
        TaoServerAddress.normalized(value)
    }

    /// The host a person reads to know where the account will live.
    static func displayHost(_ serverURL: String) -> String {
        TaoServerAddress.displayHost(serverURL)
    }

    /// `serverURL` and another server's URL name the same broker.
    static func sameServer(_ lhs: String, _ rhs: String) -> Bool {
        TaoServerAddress.same(lhs, rhs)
    }
}

// MARK: - The server's address (docs/client.md "The server's address")

/// Where an account lives. No client has a built-in server: the address comes from an invitation, a
/// transfer QR's `server_url`, and afterwards the broker's own `public_url` (docs/protocol.md "The
/// broker's public address").
nonisolated enum TaoServerAddress {
    /// The one address an install with an account but no stored address takes, once, at the first
    /// launch of this version ("Existing installs"): the default server of the publisher's own early
    /// builds, `TAO_LEGACY_SERVER_HOST` of Config/TaoS.xcconfig. nil in a build without one.
    static let legacyDefault: String? = {
        guard let host = Bundle.main.object(forInfoDictionaryKey: "TaoLegacyServerHost") as? String,
              !host.isEmpty else { return nil }
        return "https://\(host)"
    }()

    /// Hosts that may be reached over plain `http` — this machine, the development stack (and in a
    /// debug build the Android emulator's host, so addresses compare alike on every client).
    private static var plainHTTPHosts: Set<String> {
        #if DEBUG
        ["localhost", "127.0.0.1", "::1", "10.0.2.2"]
        #else
        ["localhost", "127.0.0.1", "::1"]
        #endif
    }

    /// An `https://` origin — scheme, host and an optional port, nothing else — lowercased, without a
    /// default port or a trailing `/`; nil for anything else (a path, a query, credentials, `http` on
    /// a host that is not local).
    static func normalized(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              var host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/" else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        switch scheme {
        case "https": break
        case "http": guard plainHTTPHosts.contains(host) else { return nil }
        default: return nil
        }
        var origin = "\(scheme)://\(host.contains(":") ? "[\(host)]" : host)"
        if let port = components.port, !(scheme == "https" && port == 443), !(scheme == "http" && port == 80) {
            origin += ":\(port)"
        }
        return origin
    }

    /// Whether two addresses name the same broker once normalized.
    static func same(_ lhs: String, _ rhs: String) -> Bool {
        guard let left = normalized(lhs) else { return false }
        return left == normalized(rhs)
    }

    /// The host a person reads, without scheme and port.
    static func displayHost(_ serverURL: String) -> String {
        guard let host = URLComponents(string: serverURL)?.host, !host.isEmpty else { return serverURL }
        return host
    }
}

/// A refusal and the account it was for: a model keeps it only while that account is the one here.
nonisolated struct TaoAccountInviteRefusal: Equatable, Sendable {
    var accountID: String
    var refusal: TaoInviteRefusal
}

/// An invitation that `GET /v1/invites/{code}` called good: what the account registers with.
nonisolated struct TaoAcceptedInvite: Equatable, Sendable {
    var serverURL: String
    var code: String
    /// The broker's host name, as it says it.
    var serverName: String?
}

/// Why an invitation was not taken; its description is the line the person reads.
nonisolated struct TaoInviteProblem: LocalizedError, Equatable {
    var message: String
    var errorDescription: String? { message }

    static var unreadable: TaoInviteProblem {
        TaoInviteProblem(message: String(localized: "Enter the invitation code, or paste the invitation link.", comment: "Invitation field holds no code or link"))
    }

    /// `invite_need_link`: a bare code where no server is set.
    static var needLink: TaoInviteProblem {
        TaoInviteProblem(message: String(localized: "Paste the whole invitation link or scan its Baukode: the code alone doesn't say which server it is for.", comment: "invite_need_link"))
    }

    /// `invite_https_only`: a link to a server in the clear.
    static var httpsOnly: TaoInviteProblem {
        TaoInviteProblem(message: String(localized: "This link points to a server without HTTPS. TaoS connects only over HTTPS.", comment: "invite_https_only"))
    }

    static func otherServer(_ invited: String, current: String) -> TaoInviteProblem {
        TaoInviteProblem(message: String(
            localized: "This invitation is for \(TaoInviteLink.displayHost(invited)), but the account here already uses \(TaoInviteLink.displayHost(current)).",
            comment: "An invitation link for another server, opened where an account already lives"
        ))
    }
}

nonisolated extension TaoInviteLink {
    /// Reads what the person typed, pasted or opened and asks the broker whether the code is good
    /// (docs/client.md "Registration by invitation"). `canChangeServer` is false once the account here
    /// lives somewhere: a link for another server is then refused instead of moving it.
    /// `linkServer` is the server of a link opened earlier whose code is what `text` holds now.
    static func check(
        _ text: String,
        linkServer: String? = nil,
        currentServer: String,
        canChangeServer: Bool,
        lookUp: (String, String) async throws -> TaoInviteLookupPayload
    ) async throws -> TaoAcceptedInvite {
        if namesRefusedServer(text) { throw TaoInviteProblem.httpsOnly }
        guard let link = parse(text) else { throw TaoInviteProblem.unreadable }
        // A bare code is for the server already set; with none set it says nothing about where.
        guard link.serverURL != nil || linkServer != nil || normalizedServerURL(currentServer) != nil else {
            throw TaoInviteProblem.needLink
        }
        var server = normalizedServerURL(currentServer) ?? currentServer
        if let invited = link.serverURL ?? linkServer, !sameServer(invited, currentServer) {
            guard canChangeServer else { throw TaoInviteProblem.otherServer(invited, current: currentServer) }
            server = invited
        }
        let lookup: TaoInviteLookupPayload
        do {
            lookup = try await lookUp(server, link.code)
        } catch TaoClientError.server(let body) where body.contains("too many invite lookups") {
            throw TaoInviteProblem(message: String(localized: "Too many invitation checks right now. Try again in a minute.", comment: "429 from GET /v1/invites"))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TaoInviteProblem(message: String(
                localized: "Couldn’t check the invitation with \(displayHost(server)): \(taoServerErrorText(error))",
                comment: "GET /v1/invites failed: the server's host, then the reason"
            ))
        }
        guard lookup.valid else { throw TaoInviteProblem(message: TaoInviteRefusal.invalid.message) }
        return TaoAcceptedInvite(serverURL: server, code: link.code, serverName: lookup.serverName?.nilIfEmpty)
    }
}

/// `GET /v1/invites/{code}` (public): whether a code is good, before it is spent on a registration.
nonisolated struct TaoInviteLookupPayload: Decodable, Equatable, Sendable {
    var valid: Bool
    var serverName: String?
    var server: String?
    var expiresAt: Int64?

    enum CodingKeys: String, CodingKey {
        case valid
        case serverName = "server_name"
        case server
        case expiresAt = "expires_at"
    }
}

/// The text of a failed request for a toast: the broker's own `{"error": …}` message when it sent
/// one, any other server text as it came, and the error's description otherwise.
nonisolated func taoServerErrorText(_ error: Error) -> String {
    guard case TaoClientError.server(let body) = error else { return error.localizedDescription }
    if let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
       let message = object["error"] as? String, !message.isEmpty {
        return message
    }
    let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? error.localizedDescription : text
}

nonisolated enum TaoQRCodePayload {
    case accountTransfer(String)
    case contactBundle(String)
    case keyExport(String)
    case safetyCode(accountA: String, accountB: String, digits: String)
    /// docs/protocol.md "Account transfer v2": an invitation to a transfer, with no keys in it.
    case transferInvitation(TaoTransferV2.Link)

    static func parse(_ value: String) throws -> TaoQRCodePayload {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TaoClientError.invalidURL }

        if let safety = safetyCodePayload(from: trimmed) {
            return .safetyCode(accountA: safety.accountA, accountB: safety.accountB, digits: safety.digits)
        }
        if TaoTransferV2.Link.isLinkDevice(trimmed) {
            guard let link = TaoTransferV2.Link.parse(trimmed) else { throw TaoTransferV2Error.notTransferCode }
            return .transferInvitation(link)
        }
        if let payload = accountTransferPayload(from: trimmed) {
            return .accountTransfer(payload)
        }
        if let payload = keyExportPayload(from: trimmed) {
            return .keyExport(payload)
        }
        // Its `code` query item would otherwise be read as a bundle code (docs/client.md
        // "Registration by invitation"): the URL handlers take invitation links before this.
        if TaoInviteLink.parseLink(trimmed) != nil {
            throw TaoClientError.inviteLinkNotContact
        }
        return .contactBundle(try contactBundleCode(from: trimmed))
    }

    private static func safetyCodePayload(from value: String) -> (accountA: String, accountB: String, digits: String)? {
        guard let url = URL(string: value),
              url.scheme?.lowercased() == "taos",
              url.host?.lowercased() == "safety-code" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 3 else { return nil }
        let (a, b, digits) = (parts[0], parts[1], parts[2])
        guard !a.isEmpty, !b.isEmpty,
              digits.utf8.count == 60,
              digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return (a, b, digits)
    }

    /// A bare account id — what a person copies from another person's settings — typed or pasted
    /// into Add Contact's link field, which then adds that one person instead of opening a bundle
    /// (docs/client.md "Contact Requests"). An id is 40–64 ASCII letters and digits (a base62
    /// SHA-256: 43 today); a bundle code is 16 base64url characters and a link has a scheme, so
    /// neither of those is mistaken for one. `parse` (the QR path) is unaffected.
    static func accountID(from value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (40...64).contains(trimmed.utf8.count),
              trimmed.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) })
        else { return nil }
        return trimmed
    }

    static func contactBundleCode(from value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TaoClientError.invalidURL }

        if let url = URL(string: trimmed), url.scheme != nil {
            if url.scheme?.lowercased() == "taos",
               let code = contactBundleCode(from: url) {
                return code
            }
            if let code = contactBundleCode(fromPathComponents: url.pathComponents) {
                return code
            }
            if let code = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first(where: { $0.name == "code" })?
                .value?
                .nilIfEmpty {
                return code
            }
        }

        if trimmed.hasPrefix("/") {
            let components = trimmed.split(separator: "/").map(String.init)
            if let code = contactBundleCode(fromPathComponents: components) {
                return code
            }
        }

        return trimmed
    }

    private static func accountTransferPayload(from value: String) -> String? {
        if let url = URL(string: value),
           url.scheme?.lowercased() == "taos",
           url.host == "transfer-account" {
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first { $0.name == "payload" }?
                .value?
                .nilIfEmpty
        }

        guard let data = try? Data(base64URL: value),
              let wrapper = try? JSONDecoder().decode(AccountTransferPayload.self, from: data),
              wrapper.version == "v1",
              wrapper.kind == "tao-account-transfer" else {
            return nil
        }
        return value
    }

    private static func keyExportPayload(from value: String) -> String? {
        if let url = URL(string: value),
           url.scheme?.lowercased() == "taos",
           url.host == "key-export" {
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first { $0.name == "payload" }?
                .value?
                .nilIfEmpty
        }

        guard let data = try? Data(base64URL: value),
              let wrapper = try? JSONDecoder().decode(QRExportPayload.self, from: data),
              wrapper.version == "v1",
              wrapper.kind == "tao-silence-key-export" else {
            return nil
        }
        return value
    }

    private static func contactBundleCode(from url: URL) -> String? {
        if url.host == "contact-bundle" {
            return url.pathComponents.dropFirst().first?.nilIfEmpty
        }
        if url.host == "bundle" {
            return url.pathComponents.dropFirst().first?.nilIfEmpty
        }
        if url.pathComponents.dropFirst().first == "contact-bundle" {
            return url.pathComponents.dropFirst(2).first?.nilIfEmpty
        }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "code" }?
            .value?
            .nilIfEmpty
    }

    private static func contactBundleCode(fromPathComponents components: [String]) -> String? {
        let parts = components.filter { $0 != "/" && !$0.isEmpty }
        guard let index = parts.firstIndex(of: "contact-bundles"),
              parts.indices.contains(index + 1) else {
            return nil
        }
        return parts[index + 1].nilIfEmpty
    }
}

nonisolated struct TaoAccount {
    private let signingKey: Curve25519.Signing.PrivateKey
    private let encryptionKey: Curve25519.KeyAgreement.PrivateKey
    /// Derived once from the keys, which never change: as computed properties these hashed and
    /// encoded the public keys on every read, and the models read `accountID` per message, per
    /// contact and per request — a few hundred milliseconds of every launch.
    let signingPublicKey: String
    let encryptionPublicKey: String
    /// The hash of the signing key — or, once the account reissued its keys (docs/protocol.md "Key
    /// rotation and device keys"), the id it kept: the hash of its first signing key.
    let accountID: String
    /// How many times the account reissued its keys.
    let keyGeneration: Int
    /// The account's earlier encryption keys, oldest first: what was sealed to them still opens.
    let previousEncryptionKeys: [Curve25519.KeyAgreement.PrivateKey]
    /// This device's own X25519 key, which packages are sealed to; never in a transfer.
    let deviceKey: Curve25519.KeyAgreement.PrivateKey?
    /// docs/protocol.md "Device request keys": this device's own Ed25519 key, which signs its
    /// requests once the broker bound it; never in a transfer.
    let requestKey: Curve25519.Signing.PrivateKey?
    /// docs/protocol.md "Late devices": whom the rotation that made these keys gave a package, and the key
    /// each was sealed to; never in a transfer.
    let packagedDevices: [TaoPackagedDevice]

    init(
        signingKey: Curve25519.Signing.PrivateKey,
        encryptionKey: Curve25519.KeyAgreement.PrivateKey,
        accountID: String? = nil,
        keyGeneration: Int = 0,
        previousEncryptionKeys: [Curve25519.KeyAgreement.PrivateKey] = [],
        deviceKey: Curve25519.KeyAgreement.PrivateKey? = nil,
        requestKey: Curve25519.Signing.PrivateKey? = nil,
        packagedDevices: [TaoPackagedDevice] = []
    ) {
        self.signingKey = signingKey
        self.encryptionKey = encryptionKey
        signingPublicKey = signingKey.publicKey.rawRepresentation.base64URLString()
        encryptionPublicKey = encryptionKey.publicKey.rawRepresentation.base64URLString()
        self.accountID = (keyGeneration > 0 ? accountID : nil)
            ?? SHA256.hash(data: signingKey.publicKey.rawRepresentation).base62String
        self.keyGeneration = keyGeneration
        self.previousEncryptionKeys = previousEncryptionKeys
        self.deviceKey = deviceKey
        self.requestKey = requestKey
        self.packagedDevices = packagedDevices
    }

    /// This identity with a device key and a request key: itself when it has both, with fresh ones
    /// for what it lacks otherwise (docs/client.md "Key rotation", "Device request keys"). Store
    /// what comes back.
    func withDeviceKey() -> TaoAccount {
        guard deviceKey == nil || requestKey == nil else { return self }
        return TaoAccount(
            signingKey: signingKey, encryptionKey: encryptionKey, accountID: accountID,
            keyGeneration: keyGeneration, previousEncryptionKeys: previousEncryptionKeys,
            deviceKey: deviceKey ?? Curve25519.KeyAgreement.PrivateKey(),
            requestKey: requestKey ?? Curve25519.Signing.PrivateKey(),
            packagedDevices: packagedDevices
        )
    }

    /// This device's request key, base64url; nil before it has one.
    var requestPublicKey: String? { requestKey?.publicKey.rawRepresentation.base64URLString() }

    /// docs/protocol.md "Device request keys": this device's certificate v2 — both public keys,
    /// signed by the account's current signing key (as `key_generation`) and by the request key.
    func deviceKeyCertificateV2(deviceID: String, issuedAt: Int) throws -> TaoDeviceKeyPayload {
        guard let deviceKey, let requestKey else {
            throw TaoClientError.keyRotation("this device has no device key or request key")
        }
        let packageKey = deviceKey.publicKey.rawRepresentation.base64URLString()
        let requestPublic = requestKey.publicKey.rawRepresentation.base64URLString()
        let canon = TaoKeyRotation.canonicalDeviceKeyV2(
            accountID: accountID, deviceID: deviceID, requestPublicKey: requestPublic,
            packagePublicKey: packageKey, keyGeneration: keyGeneration, issuedAt: issuedAt
        )
        return TaoDeviceKeyPayload(
            publicKey: packageKey, signature: try sign(canon), version: 2,
            requestPublicKey: requestPublic, packagePublicKey: packageKey,
            keyGeneration: keyGeneration, issuedAt: issuedAt,
            requestSignature: try requestKey.signature(for: Data(canon.utf8)).base64URLString()
        )
    }

    /// `{"public_key", "signature"}` for `PUT /v1/devices/{deviceID}/key`: this device's key,
    /// certified by the account's current signing key.
    func deviceKeyCertificate(deviceID: String) throws -> TaoDeviceKeyPayload {
        guard let deviceKey else { throw TaoClientError.keyRotation("this device has no device key") }
        let publicKey = deviceKey.publicKey.rawRepresentation.base64URLString()
        return TaoDeviceKeyPayload(
            publicKey: publicKey,
            signature: try sign(TaoKeyRotation.canonicalDeviceKey(accountID: accountID, deviceID: deviceID, publicKey: publicKey))
        )
    }

    /// The private keys a package carries (docs/protocol.md "Key rotation"): what `TaoKeyRotation`
    /// seals for the other devices.
    var signingPrivateKeyData: Data { signingKey.rawRepresentation }
    var encryptionPrivateKeyData: Data { encryptionKey.rawRepresentation }

    static func generate() -> TaoAccount {
        TaoAccount(
            signingKey: Curve25519.Signing.PrivateKey(),
            encryptionKey: Curve25519.KeyAgreement.PrivateKey()
        )
    }

    /// Everything this identity holds, for the Keychain: the keys, the account id and generation once
    /// the account reissued its keys, the earlier encryption keys and the device key.
    func rawExport() -> RawKeyExport {
        var export = transferExport()
        export.devicePrivateKey = deviceKey?.rawRepresentation.base64URLString()
        export.requestPrivateKey = requestKey?.rawRepresentation.base64URLString()
        export.packagedDevices = packagedDevices.isEmpty ? nil : packagedDevices
        return export
    }

    /// What a transfer carries: `rawExport()` without the device key, the request key and the devices
    /// packaged last
    /// (docs/protocol.md "Account Transfer QR").
    func transferExport() -> RawKeyExport {
        RawKeyExport(
            version: "v1",
            signingPrivateKey: signingKey.rawRepresentation.base64URLString(),
            encryptionPrivateKey: encryptionKey.rawRepresentation.base64URLString(),
            accountID: keyGeneration > 0 ? accountID : nil,
            keyGeneration: keyGeneration > 0 ? keyGeneration : nil,
            previousEncryptionPrivateKeys: previousEncryptionKeys.isEmpty
                ? nil : previousEncryptionKeys.map { $0.rawRepresentation.base64URLString() }
        )
    }

    static func importRaw(_ export: RawKeyExport) throws -> TaoAccount {
        guard export.version == "v1" else {
            throw TaoClientError.invalidExport
        }
        return try TaoAccount(
            signingKey: Curve25519.Signing.PrivateKey(
                rawRepresentation: Data(base64URL: export.signingPrivateKey)
            ),
            encryptionKey: Curve25519.KeyAgreement.PrivateKey(
                rawRepresentation: Data(base64URL: export.encryptionPrivateKey)
            ),
            accountID: export.accountID,
            keyGeneration: export.keyGeneration ?? 0,
            previousEncryptionKeys: (export.previousEncryptionPrivateKeys ?? []).map {
                try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64URL: $0))
            },
            deviceKey: try export.devicePrivateKey.map {
                try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64URL: $0))
            },
            requestKey: try export.requestPrivateKey.map {
                try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64URL: $0))
            },
            packagedDevices: export.packagedDevices ?? []
        )
    }

    func registration(displayName: String?) throws -> AccountRegistrationPayload {
        var payload = AccountRegistrationPayload(
            displayName: displayName?.isEmpty == true ? nil : displayName,
            signingPublicKey: signingPublicKey,
            encryptionPublicKey: encryptionPublicKey,
            keyBundleSignature: ""
        )
        payload.keyBundleSignature = try sign(canonicalKeyBundle(payload))
        payload.keyBundle = try keyBundle()
        return payload
    }

    /// docs/protocol.md "Key bundle v2" over this account's keys, issued now or at `issuedAt` ms:
    /// what a registration carries, and what `PUT /v1/accounts/me/keys` sends for an account
    /// registered before the bundle existed.
    func keyBundle(issuedAt: Int = Int(Date().timeIntervalSince1970 * 1000)) throws -> TaoKeyBundlePayload {
        TaoKeyBundlePayload(
            version: TaoKeyBundlePayload.currentVersion,
            issuedAt: issuedAt,
            signature: try sign(canonicalKeyBundleV2(
                signingPublicKey: signingPublicKey, encryptionPublicKey: encryptionPublicKey, issuedAt: issuedAt
            ))
        )
    }

    func exportForQR(passphrase: String, deviceID: String, label: String) throws -> String {
        // Never export this device's private key in a QR transfer/backup payload.
        let rawKeys = transferExport()
        let salt = Data.secureRandom(count: 16)
        let nonceData = Data.secureRandom(count: 12)
        let key = SymmetricKey(
            data: PBKDF2.sha256(
                password: Data(passphrase.utf8),
                salt: salt,
                iterations: 120_000,
                keyByteCount: 32
            )
        )
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let sealed = try AES.GCM.seal(try JSON.data(rawKeys), using: key, nonce: nonce)
        let encryptedExport = sealed.ciphertext + sealed.tag

        let wrapper = QRExportPayload(
            version: "v1",
            kind: "tao-silence-key-export",
            kdf: "pbkdf2-sha256",
            iterations: 120_000,
            salt: salt.base64URLString(),
            nonce: nonceData.base64URLString(),
            ciphertext: encryptedExport.base64URLString(),
            deviceID: deviceID,
            label: label,
            accountID: accountID
        )
        return try JSON.data(wrapper).base64URLString()
    }

    /// `now` is when the QR is made: its ten minutes start there (`TaoAccountTransfer`). `serverURL` is
    /// this device's server, which the importer takes with the account (docs/protocol.md "Account
    /// Transfer QR"); one that is not an origin makes no QR. `keyChain` is the account's own chain
    /// (`TaoKeyChains`), which a reissued account's payload carries so the importer can tie its id to
    /// these keys; without one that holds for them (`transferKeyChainUnknown`) there is no QR.
    func transferQRPayload(
        deviceID: String, label: String, serverURL: String, keyChain: [TaoKeyRotationRecord] = [],
        now: Date
    ) throws -> String {
        let payload = try transferPayloadJSON(deviceID: deviceID, label: label, serverURL: serverURL, keyChain: keyChain, now: now)
        return "taos://transfer-account?payload=\(payload.base64URLString())"
    }

    /// The transfer payload's JSON: what the v1 QR base64url-encodes and what a v2 transfer seals
    /// (docs/protocol.md "Account transfer v2"). The same checks as `transferQRPayload`.
    func transferPayloadJSON(
        deviceID: String, label: String, serverURL: String, keyChain: [TaoKeyRotationRecord] = [],
        now: Date
    ) throws -> Data {
        guard let server = TaoServerAddress.normalized(serverURL) else { throw TaoClientError.invalidURL }
        if keyGeneration > 0 {
            guard keyChain.count == keyGeneration, TaoKeyRotation.chainProblem(
                accountID: accountID, chain: keyChain, signingPublicKey: signingPublicKey, encryptionPublicKey: encryptionPublicKey
            ) == nil else { throw TaoClientError.transferKeyChainUnknown }
        }
        let wrapper = AccountTransferPayload(
            version: "v1",
            kind: "tao-account-transfer",
            createdAt: Int(now.timeIntervalSince1970),
            deviceID: deviceID,
            label: label,
            accountID: accountID,
            serverURL: server,
            keyChain: keyGeneration > 0 ? keyChain : nil,
            account: transferExport()
        )
        return try JSON.data(wrapper)
    }

    /// The account a transfer payload moves and the server it lives on, refused once its ten minutes
    /// are up (`TaoAccountTransfer.isFresh`) or without a `server_url` that is an origin
    /// (`transferNoServer`). Pure: nothing is stored.
    static func importTransferPayload(_ payload: String, now: Date) throws -> TaoTransferredAccount {
        let wrapper = try JSONDecoder().decode(AccountTransferPayload.self, from: Data(base64URL: payload))
        guard wrapper.version == "v1", wrapper.kind == "tao-account-transfer" else {
            throw TaoClientError.invalidExport
        }
        guard TaoAccountTransfer.isFresh(createdAt: wrapper.createdAt, now: now) else {
            throw TaoClientError.transferExpired
        }
        guard let server = wrapper.serverURL.flatMap(TaoServerAddress.normalized) else {
            throw TaoClientError.transferNoServer
        }

        // docs/protocol.md "Account Transfer QR": an account that reissued its keys carries its
        // generation and its key chain, and its id is the payload's only when that chain runs from
        // the key the id names to the keys carried (the id alone is anyone's to write); the
        // device key never travels.
        var export = wrapper.account
        export.devicePrivateKey = nil
        let generation = export.keyGeneration ?? 0
        guard generation >= 0 else { throw TaoClientError.invalidExport }
        let chain = wrapper.keyChain ?? []
        if generation > 0 {
            if let id = export.accountID, id != wrapper.accountID { throw TaoClientError.invalidExport }
            guard !chain.isEmpty else { throw TaoClientError.transferNoKeyChain }
            export.accountID = wrapper.accountID
        } else if !chain.isEmpty {
            throw TaoClientError.invalidExport
        }
        let account = try importRaw(export)
        guard account.accountID == wrapper.accountID, chain.count == generation, TaoKeyRotation.chainProblem(
            accountID: wrapper.accountID, chain: chain,
            signingPublicKey: account.signingPublicKey, encryptionPublicKey: generation > 0 ? account.encryptionPublicKey : nil
        ) == nil else {
            throw TaoClientError.invalidExport
        }
        return TaoTransferredAccount(account: account, serverURL: server)
    }

    static let qrImportIterationBounds = 10_000...2_000_000

    static func importQRPayload(_ payload: String, passphrase: String) throws -> TaoAccount {
        let wrapper = try JSONDecoder().decode(QRExportPayload.self, from: Data(base64URL: payload))
        guard wrapper.version == "v1",
              wrapper.kind == "tao-silence-key-export",
              wrapper.kdf == "pbkdf2-sha256",
              Self.qrImportIterationBounds.contains(wrapper.iterations) else {
            throw TaoClientError.invalidExport
        }

        let salt = try Data(base64URL: wrapper.salt)
        let key = SymmetricKey(
            data: PBKDF2.sha256(
                password: Data(passphrase.utf8),
                salt: salt,
                iterations: wrapper.iterations,
                keyByteCount: 32
            )
        )
        let combined = try Data(base64URL: wrapper.ciphertext)
        guard combined.count > 16 else {
            throw TaoClientError.invalidExport
        }
        let ciphertext = combined.dropLast(16)
        let tag = combined.suffix(16)
        let sealed = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: Data(base64URL: wrapper.nonce)),
            ciphertext: ciphertext,
            tag: tag
        )
        let raw = try AES.GCM.open(sealed, using: key)
        var export = try JSONDecoder().decode(RawKeyExport.self, from: raw)
        export.devicePrivateKey = nil
        if (export.keyGeneration ?? 0) > 0 {
            if let id = export.accountID, id != wrapper.accountID { throw TaoClientError.invalidExport }
            export.accountID = wrapper.accountID
        }

        let account = try importRaw(export)
        guard account.accountID == wrapper.accountID else {
            throw TaoClientError.invalidExport
        }
        return account
    }

    func messageEnvelope(
        senderDeviceID: String,
        recipientAccountID: String,
        recipientEncryptionPublicKey: String,
        plaintext: Data,
        pushBehavior: String? = nil,
        chatID: String? = nil,
        clock: TaoRequestClock
    ) throws -> MessageEnvelopePayload {
        // docs/protocol.md "Envelope v2": the header first, since the ciphertext is bound to it —
        // the chat with it ("we" for a copy in We, nil for a direct message).
        var envelope = MessageEnvelopePayload(
            messageID: UUID().uuidString,
            senderAccountID: accountID,
            senderDeviceID: senderDeviceID,
            recipientAccountID: recipientAccountID,
            sentAt: clock.sentAtNow(),
            nonce: Data.secureRandom(count: 12).base64URLString(),
            ciphertext: "",
            envelopeSignature: "",
            pushBehavior: pushBehavior,
            chatID: chatID?.isEmpty == false ? chatID : nil,
            version: TaoEnvelopeV2.version
        )
        envelope.ciphertext = try TaoEnvelopeV2.sealCiphertext(
            envelope,
            recipientEncryptionPublicKey: recipientEncryptionPublicKey,
            plaintext: plaintext
        )
        // The deletion keys come from the plaintext itself, so no send path can leave them out
        // (docs/protocol.md "Messages"). They are unsigned, like the push hints.
        let keys = TaoMessageDeletion.keys(for: TaoPlaintextProbe(plaintext))
        envelope.clientMessageID = keys.clientMessageID
        envelope.targetClientMessageID = keys.targetClientMessageID
        envelope.threadRootID = keys.threadRootID
        envelope.supersede = keys.supersede
        // docs/protocol.md "Messages", `file_ids` (schema 27): the encrypted files the attachments
        // point at, unsigned like the deletion keys, so the broker knows which files are still used.
        envelope.fileIDs = TaoEnvelopeFileIDs.of(plaintext)
        envelope.envelopeSignature = try sign(canonicalMessage(envelope))
        return envelope
    }

    /// The key that opens this one envelope (docs/protocol.md "Reports", `message_key`): HKDF-SHA256
    /// of the X25519 secret of the envelope's ephemeral key and this account's encryption key, empty
    /// salt, 32 bytes — info `tao-silence:message:v2` || epk || rpk for v2, `tao-silence-message-v1`
    /// for a stored v1 envelope. Each envelope has its own ephemeral key, so the key opens nothing
    /// else; a report proves a message with it.
    func messageKey(for envelope: MessageEnvelopePayload) throws -> SymmetricKey {
        // docs/client.md "Key rotation": the key that opens it, under the current encryption key or an
        // earlier one, newest first.
        if previousEncryptionKeys.isEmpty { return try messageKey(for: envelope, with: encryptionKey) }
        for key in [encryptionKey] + previousEncryptionKeys.reversed() {
            let candidate = try messageKey(for: envelope, with: key)
            if (try? open(envelope, with: candidate)) != nil { return candidate }
        }
        return try messageKey(for: envelope, with: encryptionKey)
    }

    private func messageKey(for envelope: MessageEnvelopePayload, with encryptionKey: Curve25519.KeyAgreement.PrivateKey) throws -> SymmetricKey {
        guard TaoEnvelopeV2.isKnown(envelope.version) else { throw TaoClientError.invalidCiphertext }
        let payload = try JSONDecoder().decode(
            MessageCiphertextPayload.self,
            from: Data(base64URL: envelope.ciphertext)
        )
        let ephemeralKeyData = try Data(base64URL: payload.ephemeralPublicKey)
        let ephemeralPublicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephemeralKeyData)
        let sharedSecret = try encryptionKey.sharedSecretFromKeyAgreement(with: ephemeralPublicKey)
        let info = envelope.version == nil
            ? TaoEnvelopeV2.legacyKeyInfo
            : TaoEnvelopeV2.keyInfo + ephemeralKeyData + encryptionKey.publicKey.rawRepresentation
        return sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data(),
            sharedInfo: info,
            outputByteCount: 32
        )
    }

    func decrypt(envelope: MessageEnvelopePayload) throws -> Data {
        if previousEncryptionKeys.isEmpty { return try open(envelope, with: try messageKey(for: envelope, with: encryptionKey)) }
        var lastError: Error = TaoClientError.invalidCiphertext
        for key in [encryptionKey] + previousEncryptionKeys.reversed() {
            do { return try open(envelope, with: try messageKey(for: envelope, with: key)) } catch { lastError = error }
        }
        throw lastError
    }

    private func open(_ envelope: MessageEnvelopePayload, with messageKey: SymmetricKey) throws -> Data {
        let payload = try JSONDecoder().decode(
            MessageCiphertextPayload.self,
            from: Data(base64URL: envelope.ciphertext)
        )
        let combined = try Data(base64URL: payload.ciphertext)
        guard combined.count > 16 else {
            throw TaoClientError.invalidCiphertext
        }
        let ciphertext = combined.dropLast(16)
        let tag = combined.suffix(16)
        let sealed = try ChaChaPoly.SealedBox(
            nonce: ChaChaPoly.Nonce(data: Data(base64URL: envelope.nonce)),
            ciphertext: ciphertext,
            tag: tag
        )
        // A stored v1 envelope: no AAD, no padding (docs/protocol.md "Envelope v1, read only").
        guard envelope.version != nil else { return try ChaChaPoly.open(sealed, using: messageKey) }
        let padded = try ChaChaPoly.open(
            sealed,
            using: messageKey,
            authenticating: Data(taoEnvelopeHeader(envelope).utf8)
        )
        guard let plaintext = TaoEnvelopeV2.unpad(padded) else { throw TaoClientError.invalidCiphertext }
        return plaintext
    }

    /// The signed-request headers (docs/protocol.md "Signed Requests"). `url` is the final URL the
    /// request goes to: when its broker lists `request-v2` the v2 canon signs its query as it stands
    /// there ("Request canon v2"); without it, or for a broker that does not list it, the v1 canon.
    /// The timestamp is the corrected clock ("The device's clock"), the nonce new every call.
    ///
    /// With a broker that lists `request-v3` (docs/protocol.md "Request canon v3") the v3 canon names
    /// the origin and the signer: this device's request key once the clock knows it is bound there
    /// (`signer` overrides that), the account's key before — and for `POST /v1/devices`, always.
    func signedHeaders(
        method: String, path: String, body: Data, deviceID: String,
        url: URL? = nil, clock: TaoRequestClock, signer: TaoRequestSigner? = nil
    ) throws -> [String: String] {
        let timestamp = Int(clock.now().timeIntervalSince1970)
        let nonce = Data.secureRandom(count: 18).base64URLString()
        if let url, clock.signsV3(url), let origin = TaoRequestClock.origin(of: url) {
            let registers = method == "POST" && path == "/v1/devices"
            var chosen = signer ?? (clock.isBound(origin: origin, accountID: accountID, deviceID: deviceID) ? .device : .account)
            if registers || requestKey == nil { chosen = .account }
            let canonical = canonicalRequestV3(
                host: origin, signer: chosen.rawValue, method: method, path: path,
                query: TaoRequestClock.rawQuery(of: url), timestamp: timestamp, nonce: nonce,
                body: body, accountID: accountID, deviceID: deviceID
            )
            let signature: String = switch chosen {
            case .device:
                try requestKey!.signature(for: Data(canonical.utf8)).base64URLString()
            case .account:
                try sign(canonical)
            }
            return [
                "x-tao-account-id": accountID,
                "x-tao-device-id": deviceID,
                "x-tao-timestamp": String(timestamp),
                "x-tao-nonce": nonce,
                "x-tao-signature": signature,
                TaoRequestClock.versionHeader: "v3",
                TaoRequestClock.signerHeader: chosen.rawValue,
                TaoRequestClock.hostHeader: origin,
            ]
        }
        let query = url.flatMap { clock.signsV2($0) ? TaoRequestClock.rawQuery(of: $0) : nil }
        let canonical = if let query {
            canonicalRequestV2(
                method: method, path: path, query: query, timestamp: timestamp, nonce: nonce,
                body: body, accountID: accountID, deviceID: deviceID
            )
        } else {
            canonicalRequest(
                method: method, path: path, timestamp: timestamp, nonce: nonce,
                body: body, accountID: accountID, deviceID: deviceID
            )
        }
        var headers = [
            "x-tao-account-id": accountID,
            "x-tao-device-id": deviceID,
            "x-tao-timestamp": String(timestamp),
            "x-tao-nonce": nonce,
            "x-tao-signature": try sign(canonical),
        ]
        if query != nil { headers[TaoRequestClock.versionHeader] = "v2" }
        return headers
    }

    /// This account's Ed25519 signature over `message`, base64url; what every signed payload uses.
    func sign(_ message: String) throws -> String {
        try signingKey.signature(for: Data(message.utf8)).base64URLString()
    }
}

nonisolated struct AccountResponsePayload: Codable {
    var accountID: String

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
    }
}

/// `DELETE /v1/accounts/me` (docs/protocol.md "Deleting an account").
nonisolated struct AccountDeletedPayload: Codable {
    var accountID: String
    var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case deleted
    }
}

/// docs/protocol.md "Account trust": whether the server reads what is sent to an account. `server` is
/// one of the broker's own server-trusted bots — the broker decrypts and encrypts for it, so the
/// server's operator can read everything sent to it; `e2e` is everyone else. An older broker sends
/// nothing, which reads as `e2e`; so does a value this client does not know.
nonisolated enum TaoAccountTrust: String, Codable, Hashable, Sendable {
    case server
    case e2e

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = TaoAccountTrust(rawValue: value) ?? .e2e
    }
}

/// docs/protocol.md "Account trust": how both Apple clients mark a server-trusted bot — 🤖 before
/// "Bot" in the chat header and Contact Info, the words VoiceOver says for it, why, and the question
/// before a secret.
nonisolated enum TaoServerTrustText {
    static let mark = "🤖"

    /// "🤖 Bot · online": the mark before the words that say it is a bot.
    static func marked(_ words: String) -> String {
        "\(mark) \(words)"
    }

    /// What VoiceOver says for the mark.
    static var spoken: String {
        String(localized: "Server bot", comment: "VoiceOver: the 🤖 mark of a server-trusted bot, whose chat the server reads")
    }

    static var explanation: String {
        String(localized: "This bot runs on the server, so the server's operator can read what you send it.", comment: "Contact Info: why the server reads a server-trusted bot's chat")
    }

    static var secretTitle: String {
        String(localized: "Send the secret?", comment: "Title of the question before a secret answer goes to a server-trusted bot")
    }

    static var secretQuestion: String {
        String(localized: "This bot runs on the server, and the server's operator can read the secret. Send it anyway?", comment: "Asked before a secret answer goes to a server-trusted bot")
    }
}

nonisolated struct AccountPublicPayload: Codable {
    var accountID: String
    var displayName: String?
    var avatar: AccountAvatarPayload?
    var signingPublicKey: String
    var encryptionPublicKey: String
    var activeDeviceIDs: [String]
    /// docs/protocol.md "Video avatars": what to fetch, never the bytes. Absent on older brokers.
    var avatarVideo: TaoAvatarVideoReference? = nil
    /// "bot" or "person" as the broker knows the account; absent on older brokers.
    var kind: String? = nil
    /// docs/protocol.md "Key bundle v2"; nil on older brokers and for an account without one.
    var keyBundle: TaoKeyBundlePayload? = nil
    /// docs/protocol.md "Account trust"; nil on older brokers. Read it through `accountTrust`.
    var trust: TaoAccountTrust? = nil
    /// docs/protocol.md "Frozen accounts": true while the server admin has switched the account
    /// off; absent otherwise (and on older brokers).
    var frozen: Bool? = nil
    /// docs/protocol.md `accepts_calls`: present, and true, only for an account that takes calls.
    var acceptsCalls: Bool? = nil
    /// docs/protocol.md "Technical accounts (schema 36)": present, and true, only for one of the
    /// server's own accounts, which clients never list as a contact; absent otherwise (and on older brokers).
    var technical: Bool? = nil
    /// docs/protocol.md "Notification sounds": the catalog sound the account knocks with now;
    /// absent on older brokers (read it through `TaoNotificationSound.id(for:isBot:)`).
    var notificationSound: String? = nil
    /// docs/protocol.md "Key rotation": the account's records; nil or empty when it never reissued its keys.
    var keyChain: [TaoKeyRotationRecord]? = nil

    /// Who reads what is sent to this account, as the broker says; an older broker's silence is `e2e`.
    var accountTrust: TaoAccountTrust { trust ?? .e2e }

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case displayName = "display_name"
        case avatar
        case avatarVideo = "avatar_video"
        case signingPublicKey = "signing_public_key"
        case encryptionPublicKey = "encryption_public_key"
        case activeDeviceIDs = "active_device_ids"
        case kind
        case keyBundle = "key_bundle"
        case trust
        case frozen
        case acceptsCalls = "accepts_calls"
        case technical
        case notificationSound = "notification_sound"
        case keyChain = "key_chain"
    }
}

nonisolated struct AccountAvatarPayload: Codable, Hashable {
    var kind: String
    var filename: String
    var mimeType: String
    var data: String

    enum CodingKeys: String, CodingKey {
        case kind
        case filename
        case mimeType = "mime_type"
        case data
    }
}

/// What tells one roster avatar from another between syncs: a digest of the payload exactly as the
/// server sent it. Both clients keep it next to the shrunk copy they made (`avatarSized`) and reuse
/// that copy for as long as the roster keeps sending the same picture.
nonisolated func taoRosterAvatarSource(_ avatar: AccountAvatarPayload) -> String {
    var digest = SHA256()
    for field in [avatar.kind, avatar.filename, avatar.mimeType, avatar.data] {
        digest.update(data: Data(field.utf8))
        digest.update(data: Data([0]))
    }
    return digest.finalize().base62String
}

nonisolated struct AccountProfileUpdatePayload: Encodable {
    var displayName: String?
    var avatar: AccountAvatarPayload?
    var clearAvatar = false

    enum CodingKeys: String, CodingKey {
        case displayName = "display_name"
        case avatar
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(displayName, forKey: .displayName)
        if let avatar {
            try container.encode(avatar, forKey: .avatar)
        } else if clearAvatar {
            try container.encodeNil(forKey: .avatar)
        }
    }
}

nonisolated struct AccountRegistrationPayload: Codable {
    var displayName: String?
    var signingPublicKey: String
    var encryptionPublicKey: String
    var keyBundleSignature: String
    /// docs/protocol.md "Key bundle v2": the checkable signature over the keys; an older broker
    /// ignores it.
    var keyBundle: TaoKeyBundlePayload? = nil
    /// docs/protocol.md "Invites": outside the signature, left out when nil.
    var inviteCode: String? = nil

    enum CodingKeys: String, CodingKey {
        case displayName = "display_name"
        case signingPublicKey = "signing_public_key"
        case encryptionPublicKey = "encryption_public_key"
        case keyBundleSignature = "key_bundle_signature"
        case keyBundle = "key_bundle"
        case inviteCode = "invite_code"
    }
}

/// docs/protocol.md "Key bundle v2": an account's Ed25519 signature over its signing and
/// encryption keys and when it was made (ms), with no display name in the canon — what lets a
/// client check that the encryption key the broker hands out for an account is the account's.
/// `nil` on the wire for an account that has none yet.
nonisolated struct TaoKeyBundlePayload: Codable, Hashable, Sendable {
    static let currentVersion = 2

    var version: Int
    var issuedAt: Int
    var signature: String

    enum CodingKeys: String, CodingKey {
        case version
        case issuedAt = "issued_at"
        case signature
    }
}

/// `PUT /v1/accounts/me/keys`.
nonisolated struct TaoKeyBundleUpdatePayload: Codable {
    var keyBundle: TaoKeyBundlePayload

    enum CodingKeys: String, CodingKey {
        case keyBundle = "key_bundle"
    }
}

nonisolated struct DeviceRegistrationRequest: Codable {
    var deviceID: String
    var label: String
    /// docs/protocol.md "Key rotation": this device's own key, certified by the account.
    var deviceKey: TaoDeviceKeyPayload? = nil

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case label
        case deviceKey = "device_key"
    }
}

nonisolated struct DeviceResponsePayload: Codable {
    var accountID: String
    var deviceID: String

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case deviceID = "device_id"
    }
}

nonisolated struct PushTokenRegistrationRequest: Codable, Equatable {
    var platform: String
    var environment: String
    var token: String
    var bundleID: String
    /// docs/protocol.md "Push tags and extra pushes": only for a broker that lists `push-tags`.
    var pushTag: String? = nil

    enum CodingKeys: String, CodingKey {
        case platform
        case environment
        case token
        case bundleID = "bundle_id"
        case pushTag = "push_tag"
    }
}

nonisolated struct PushTokenResponsePayload: Codable {
    var accountID: String
    var deviceID: String
    var platform: String
    var environment: String

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case deviceID = "device_id"
        case platform
        case environment
    }
}

nonisolated struct ServerInfoPayload: Codable, Hashable {
    var name: String
    var version: String
    var protocolVersion: String
    var serverTime: Int
    var stats: ServerStatsPayload
    var capabilities: [String]? = nil
    var fileVault: TaoFileVaultConfiguration? = nil
    /// docs/protocol.md "Invites": `open` or `invite`; absent (an older broker) is `open`.
    var registration: String? = nil
    /// docs/protocol.md "The broker's public address": where people reach this broker; absent when
    /// the operator set none. Clients follow it when it changes (docs/client.md "The server's address").
    var publicURL: String? = nil
    /// docs/protocol.md "App lock interval": how long a phone's app lock waits after an unlock
    /// before it asks again; absent from an older broker (the phone keeps what it read last).
    var appLock: TaoServerAppLock? = nil
    /// docs/protocol.md "The group bot": the one bot the admin may put in a group, while it counts.
    var groupBot: TaoGroupBotInfo? = nil

    /// Whether `POST /v1/accounts` needs an `invite_code` here.
    var registersByInvite: Bool { registration == TaoInvite.inviteMode }

    enum CodingKeys: String, CodingKey {
        case name
        case version
        case protocolVersion = "protocol_version"
        case serverTime = "server_time"
        case stats
        case capabilities
        case fileVault = "file_vault"
        case registration
        case publicURL = "public_url"
        case appLock = "app_lock"
        case groupBot = "group_bot"
    }
}

/// `group_bot` of `GET /v1/server-info`: the one bot the admin may put in a group.
nonisolated struct TaoGroupBotInfo: Codable, Hashable, Sendable {
    var accountID: String
    var displayName: String?

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case displayName = "display_name"
    }
}

/// `app_lock` of `GET /v1/server-info`.
nonisolated struct TaoServerAppLock: Codable, Hashable {
    var minIntervalSeconds: Int

    enum CodingKeys: String, CodingKey {
        case minIntervalSeconds = "min_interval_seconds"
    }
}

nonisolated struct ServerStatsPayload: Codable, Hashable {
    var accountCount: Int
    var deviceCount: Int
    var activeDeviceCount: Int
    var pushTokenCount: Int
    var subscriptionCount: Int
    var requestedSubscriptionCount: Int
    var acceptedSubscriptionCount: Int
    var revokedSubscriptionCount: Int
    var messageCount: Int
    var pendingDeliveryCount: Int
    var contactBundleCount: Int
    var onlineAccountCount: Int
    var onlineDeviceCount: Int

    enum CodingKeys: String, CodingKey {
        case accountCount = "account_count"
        case deviceCount = "device_count"
        case activeDeviceCount = "active_device_count"
        case pushTokenCount = "push_token_count"
        case subscriptionCount = "subscription_count"
        case requestedSubscriptionCount = "requested_subscription_count"
        case acceptedSubscriptionCount = "accepted_subscription_count"
        case revokedSubscriptionCount = "revoked_subscription_count"
        case messageCount = "message_count"
        case pendingDeliveryCount = "pending_delivery_count"
        case contactBundleCount = "contact_bundle_count"
        case onlineAccountCount = "online_account_count"
        case onlineDeviceCount = "online_device_count"
    }
}

nonisolated struct SubscriptionRequestPayload: Codable {
    var targetAccountID: String
    /// docs/protocol.md "Contact Bundle Invites": the code of the bundle that was scanned; the
    /// broker accepts the request at once when its target issued that bundle. Left out when nil.
    var bundleCode: String? = nil

    enum CodingKeys: String, CodingKey {
        case targetAccountID = "target_account_id"
        case bundleCode = "bundle_code"
    }
}

nonisolated struct SubscriptionResponsePayload: Codable {
    var accountA: String
    var accountB: String
    var state: String

    enum CodingKeys: String, CodingKey {
        case accountA = "account_a"
        case accountB = "account_b"
        case state
    }
}

nonisolated struct SubscriptionRevokePayload: Codable {
    var otherAccountID: String

    enum CodingKeys: String, CodingKey {
        case otherAccountID = "other_account_id"
    }
}

/// `GET /v1/subscriptions/pending`: only the requests other accounts made to this one.
nonisolated struct PendingSubscriptionsResponsePayload: Codable {
    var requests: [PendingSubscriptionRequestPayload]
}

nonisolated struct PendingSubscriptionRequestPayload: Codable {
    var requesterAccountID: String

    enum CodingKeys: String, CodingKey {
        case requesterAccountID = "requester_account_id"
    }
}

/// docs/client.md "Contact Requests", the part both models share: which pending requesters the
/// list shows. One that is already a contact is accepted silently instead — the person chose that
/// contact already — and is never shown. Broker order, each account once, never this account.
nonisolated enum TaoContactRequestTriage {
    static func split(
        pending: [String],
        contactIDs: Set<String>,
        ownAccountID: String?
    ) -> (silentlyAccepted: [String], listed: [String]) {
        var seen: Set<String> = []
        var silentlyAccepted: [String] = []
        var listed: [String] = []
        for accountID in pending where accountID != ownAccountID && seen.insert(accountID).inserted {
            if contactIDs.contains(accountID) {
                silentlyAccepted.append(accountID)
            } else {
                listed.append(accountID)
            }
        }
        return (silentlyAccepted, listed)
    }
}

nonisolated struct RosterEntryUpsertPayload: Encodable {
    var displayName: String?
    var kind: String?

    enum CodingKeys: String, CodingKey {
        case displayName = "display_name"
        case kind
    }
}

nonisolated struct RosterContactPayload: Codable {
    var accountID: String
    var displayName: String?
    var profileDisplayName: String?
    var rosterDisplayName: String?
    var avatar: AccountAvatarPayload?
    var signingPublicKey: String
    var encryptionPublicKey: String
    var activeDeviceIDs: [String]
    var kind: String
    var createdAt: Int
    var updatedAt: Int
    var avatarVideo: TaoAvatarVideoReference? = nil
    /// docs/protocol.md "Key bundle v2"; nil on older brokers and for an account without one.
    var keyBundle: TaoKeyBundlePayload? = nil
    /// docs/protocol.md "Account trust"; nil on older brokers. Read it through `accountTrust`.
    var trust: TaoAccountTrust? = nil
    /// docs/protocol.md "Frozen accounts": true while the server admin has switched the contact off.
    var frozen: Bool? = nil
    /// docs/protocol.md `accepts_calls`: present, and true, only for a contact that takes calls; a
    /// broker that does not send it reads as false.
    var acceptsCalls: Bool? = nil
    /// docs/protocol.md "Technical accounts (schema 36)": present, and true, only for one of the
    /// server's own accounts, which clients never list as a contact; absent otherwise (and on older brokers).
    var technical: Bool? = nil
    /// docs/protocol.md "Notification sounds": the catalog sound the contact knocks with now;
    /// absent on older brokers (read it through `TaoNotificationSound.id(for:isBot:)`).
    var notificationSound: String? = nil
    /// docs/protocol.md "Key rotation": the contact's records; nil or empty when it never reissued its keys.
    var keyChain: [TaoKeyRotationRecord]? = nil

    /// Who reads what is sent to this contact, as the broker says; an older broker's silence is `e2e`.
    var accountTrust: TaoAccountTrust { trust ?? .e2e }

    /// The name to show: the override this account gave the contact, then the contact's own name, then
    /// the stand-in. An override that is only a stand-in (`TaoPlaceholderName`) gives way to the
    /// contact's own name, so a name the person sets later wins over it (docs/client.md "Roster Sync").
    var shownDisplayName: String {
        func named(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty,
                  !TaoPlaceholderName.isPlaceholder(value, accountID: accountID) else { return nil }
            return value
        }
        // An older broker sends only `display_name`; a newer one also says where it came from.
        return named(rosterDisplayName) ?? named(profileDisplayName) ?? named(displayName)
            ?? TaoPlaceholderName.contact(accountID)
    }

    /// `shownDisplayName`, except that while the roster knows no name for the contact a real one this
    /// device already has (an IAM's) is kept rather than replaced with the stand-in.
    func shownDisplayName(keeping existing: String?) -> String {
        let shown = shownDisplayName
        guard TaoPlaceholderName.isPlaceholder(shown, accountID: accountID),
              let existing, !TaoPlaceholderName.isPlaceholder(existing, accountID: accountID) else { return shown }
        return existing
    }

    /// The entry holds a stand-in as its override, which the startup push clears.
    var hasPlaceholderOverride: Bool {
        guard let override = rosterDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !override.isEmpty else { return false }
        return TaoPlaceholderName.isPlaceholder(override, accountID: accountID)
    }

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case displayName = "display_name"
        case profileDisplayName = "profile_display_name"
        case rosterDisplayName = "roster_display_name"
        case avatar
        case avatarVideo = "avatar_video"
        case signingPublicKey = "signing_public_key"
        case encryptionPublicKey = "encryption_public_key"
        case activeDeviceIDs = "active_device_ids"
        case kind
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case keyBundle = "key_bundle"
        case trust
        case frozen
        case acceptsCalls = "accepts_calls"
        case technical
        case notificationSound = "notification_sound"
        case keyChain = "key_chain"
    }
}

nonisolated struct RosterRemovalPayload: Codable {
    var accountID: String
    var removedAt: Int

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case removedAt = "removed_at"
    }
}

nonisolated struct RosterResponsePayload: Codable {
    var contacts: [RosterContactPayload]
    /// Contacts this account deleted on some device. Optional so an older broker still decodes.
    var removed: [RosterRemovalPayload]?
}

/// What one `GET /v1/roster` tells the push that follows it (docs/client.md "Startup Sequence",
/// step 5). Only contacts the pull did not list are local-only and pushed; a listed one is already on
/// the broker, and pushing it again would freeze whatever this device shows for it — a stand-in
/// included — as the account's override for good.
nonisolated struct TaoRosterPull: Sendable, Equatable {
    /// On the broker already.
    var listed: Set<String>
    /// Removed on some device: never pushed, since a `PUT` clears the tombstone.
    var removed: Set<String>
    /// Listed with a stand-in as the override (older Apple clients wrote them): pushed once without
    /// one, which clears it.
    var placeholderOverrides: Set<String>

    init(listed: Set<String> = [], removed: Set<String> = [], placeholderOverrides: Set<String> = []) {
        self.listed = listed
        self.removed = removed
        self.placeholderOverrides = placeholderOverrides
    }

    init(_ response: RosterResponsePayload) {
        listed = Set(response.contacts.map(\.accountID))
        removed = Set((response.removed ?? []).map(\.accountID))
        placeholderOverrides = Set(response.contacts.filter(\.hasPlaceholderOverride).map(\.accountID))
    }

    /// One push: the contact and the `display_name` it carries (nil: none, the contact's own name).
    struct Push: Equatable, Sendable {
        var accountID: String
        var displayNameOverride: String?
    }

    /// The pushes for this device's contacts (self, We and groups already left out), in their order.
    func pushes(for contacts: [(accountID: String, displayName: String)]) -> [Push] {
        contacts.compactMap { contact in
            if removed.contains(contact.accountID) { return nil }
            if listed.contains(contact.accountID) {
                return placeholderOverrides.contains(contact.accountID)
                    ? Push(accountID: contact.accountID, displayNameOverride: nil) : nil
            }
            return Push(accountID: contact.accountID,
                        displayNameOverride: TaoPlaceholderName.override(contact.displayName, accountID: contact.accountID))
        }
    }
}

nonisolated struct RosterDeleteResponsePayload: Codable {
    var accountID: String
    var removed: Bool
    var removedAt: Int?

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case removed
        case removedAt = "removed_at"
    }
}

nonisolated struct ContactBundleCreateRequestPayload: Codable {
    var title: String?
    var accountIDs: [String]
    var expiresAt: Int?

    enum CodingKeys: String, CodingKey {
        case title
        case accountIDs = "account_ids"
        case expiresAt = "expires_at"
    }
}

nonisolated struct ContactBundleAccountPayload: Codable {
    var accountID: String
    var displayName: String?
    var avatar: AccountAvatarPayload?
    var signingPublicKey: String
    var encryptionPublicKey: String
    var avatarVideo: TaoAvatarVideoReference? = nil
    /// docs/protocol.md "Key bundle v2"; nil on older brokers and for an account without one.
    var keyBundle: TaoKeyBundlePayload? = nil
    /// docs/protocol.md "Key rotation".
    var keyChain: [TaoKeyRotationRecord]? = nil

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case displayName = "display_name"
        case avatar
        case avatarVideo = "avatar_video"
        case signingPublicKey = "signing_public_key"
        case encryptionPublicKey = "encryption_public_key"
        case keyBundle = "key_bundle"
        case keyChain = "key_chain"
    }
}

nonisolated struct ContactBundleResponsePayload: Codable {
    var code: String
    var title: String?
    var issuerAccountID: String
    var createdAt: Int
    var expiresAt: Int?
    var contacts: [ContactBundleAccountPayload]
    var shortPath: String
    var bundleURL: String
    var qrPayload: String

    enum CodingKeys: String, CodingKey {
        case code
        case title
        case issuerAccountID = "issuer_account_id"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
        case contacts
        case shortPath = "short_path"
        case bundleURL = "bundle_url"
        case qrPayload = "qr_payload"
    }
}

nonisolated struct PresenceResponsePayload: Codable {
    var accountID: String
    var online: Bool
    var onlineDeviceIDs: [String]

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case online
        case onlineDeviceIDs = "online_device_ids"
    }
}

nonisolated struct SendMessageResponsePayload: Codable {
    var messageID: String
    var deliveredDeviceIDs: [String]
    var serverSequence: Int?

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case deliveredDeviceIDs = "delivered_device_ids"
        case serverSequence = "server_sequence"
    }
}

nonisolated struct InboxResponsePayload: Codable {
    var messages: [InboxMessagePayload]
    /// The account's current calls, when the broker has any (docs/protocol.md "Calls"). Read
    /// leniently: a call this client cannot read costs the calls, never the messages of the poll.
    var calls: [TaoCallPayload]? = nil
    /// The account's read-state revision (docs/protocol.md "Read State"), when it has one: another
    /// value than the one applied means `GET /v1/read-state` has news.
    var readStateRevision: Int? = nil
    /// docs/protocol.md "Key rotation": the account's keys are due to be reissued.
    var keyRotationDue: Bool? = nil
    /// docs/protocol.md "When groups change": the account's groups revision, once above 0; another
    /// value than the one applied means `GET /v1/groups` has news.
    var groupsRevision: Int? = nil
    /// docs/protocol.md "System messages": the account's newest system message id, once above 0.
    var systemRevision: Int? = nil
    /// docs/protocol.md "Muted chats": the revision of the account's mutes, once above 0.
    var mutesRevision: Int? = nil

    enum CodingKeys: String, CodingKey {
        case messages, calls
        case readStateRevision = "read_state_revision"
        case keyRotationDue = "key_rotation_due"
        case groupsRevision = "groups_revision"
        case systemRevision = "system_revision"
        case mutesRevision = "mutes_revision"
    }

    init(messages: [InboxMessagePayload], calls: [TaoCallPayload]? = nil, readStateRevision: Int? = nil) {
        self.messages = messages
        self.calls = calls
        self.readStateRevision = readStateRevision
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        messages = try container.decode([InboxMessagePayload].self, forKey: .messages)
        calls = try? container.decodeIfPresent([TaoCallPayload].self, forKey: .calls)
        readStateRevision = try? container.decodeIfPresent(Int.self, forKey: .readStateRevision)
        keyRotationDue = try? container.decodeIfPresent(Bool.self, forKey: .keyRotationDue)
        groupsRevision = try? container.decodeIfPresent(Int.self, forKey: .groupsRevision)
        systemRevision = try? container.decodeIfPresent(Int.self, forKey: .systemRevision)
        mutesRevision = try? container.decodeIfPresent(Int.self, forKey: .mutesRevision)
    }
}

// MARK: - Read state (docs/protocol.md "Read State", docs/client.md "Unread across devices")

/// One chat's read position as the broker keeps it for the account.
nonisolated struct TaoReadStateRow: Codable, Equatable, Sendable {
    var peerAccountID: String
    var serverSequence: Int
    var unread: Bool
    var revision: Int?

    enum CodingKeys: String, CodingKey {
        case peerAccountID = "peer_account_id"
        case serverSequence = "server_sequence"
        case unread, revision
    }
}

nonisolated struct TaoReadStateListPayload: Codable, Sendable {
    var revision: Int
    var chats: [TaoReadStateRow]
}

/// The body of `PUT /v1/chats/{peer}/read`: a read position, the manual unread mark, or both.
nonisolated struct TaoReadReportPayload: Encodable, Equatable, Sendable {
    var serverSequence: Int?
    var unread: Bool?

    enum CodingKeys: String, CodingKey {
        case serverSequence = "server_sequence"
        case unread
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(serverSequence, forKey: .serverSequence)
        if unread == true { try container.encode(true, forKey: .unread) }
    }
}

/// What a device knows of the account's read state and what it still has to tell the broker. Both
/// Apple models hold one; the chat id is the peer id (`TaoWe.chatID` for We), as on the broker.
nonisolated struct TaoReadStateTracker: Equatable, Sendable {
    static let capability = "read-state"

    /// The revision last fetched and applied; -1 until the first `GET /v1/read-state`.
    private(set) var appliedRevision = -1
    /// The position the broker holds for each chat, as far as this device knows.
    private(set) var known: [String: Int] = [:]
    /// The chats the broker has marked unread.
    private(set) var markedUnread: Set<String> = []
    /// Reports not yet accepted by the broker, one per chat.
    private(set) var pending: [String: TaoReadReportPayload] = [:]

    /// Whether `GET /v1/read-state` has something to say: never fetched yet, or the inbox shows another
    /// revision than the one applied (an absent field is revision 0).
    func needsFetch(inboxRevision: Int?) -> Bool {
        appliedRevision < 0 || (inboxRevision ?? 0) != appliedRevision
    }

    /// The chat was read up to `sequence` (the highest `server_sequence` it holds). Queues a report
    /// when that moves the broker's position, or when the broker still has the chat marked unread.
    mutating func noteRead(_ chat: String, upTo sequence: Int?) {
        var report = pending[chat] ?? TaoReadReportPayload()
        let held = max(known[chat] ?? -1, report.serverSequence ?? -1)
        if let sequence, sequence > held {
            report.serverSequence = sequence
        } else if markedUnread.contains(chat) || report.unread == true {
            report.serverSequence = max(held, sequence ?? 0, 0)
        } else {
            return
        }
        report.unread = nil
        pending[chat] = report
    }

    /// Mark as Unread on this device.
    mutating func noteMarkedUnread(_ chat: String) {
        var report = pending[chat] ?? TaoReadReportPayload()
        report.unread = true
        pending[chat] = report
    }

    /// The broker accepted `report` and answered with `row`.
    mutating func noteReported(_ chat: String, report: TaoReadReportPayload, row: TaoReadStateRow) {
        record(row, for: chat)
        if pending[chat] == report { pending[chat] = nil }
    }

    /// A fetched list: records every row and returns the ones to apply to the unread counts. A chat
    /// with a report still on its way keeps its own word on the unread mark (`ignoresUnreadMark`).
    mutating func noteFetched(_ list: TaoReadStateListPayload) -> [TaoReadStateRow] {
        appliedRevision = list.revision
        for row in list.chats { record(row, for: row.peerAccountID) }
        return list.chats
    }

    /// The broker refused `report`: it is dropped, unless something newer replaced it meanwhile.
    mutating func dropReport(_ chat: String, _ report: TaoReadReportPayload) {
        if pending[chat] == report { pending[chat] = nil }
    }

    func ignoresUnreadMark(_ chat: String) -> Bool {
        pending[chat] != nil
    }

    /// A new account or server: nothing known, nothing owed.
    mutating func reset() {
        self = TaoReadStateTracker()
    }

    private mutating func record(_ row: TaoReadStateRow, for chat: String) {
        known[chat] = max(known[chat] ?? -1, row.serverSequence)
        if row.unread { markedUnread.insert(chat) } else { markedUnread.remove(chat) }
        if let report = pending[chat], report.unread != true,
           (report.serverSequence ?? Int.max) <= row.serverSequence, !row.unread {
            pending[chat] = nil
        }
    }

    /// How many of a chat's messages stay unread after a row: the countable ones (incoming, not
    /// quiet) whose `server_sequence` is above the row's. One without a sequence counts as read.
    static func remainingUnread(countableSequences: [Int?], above position: Int) -> Int {
        countableSequences.reduce(0) { count, sequence in
            guard let sequence, sequence > position else { return count }
            return count + 1
        }
    }

    /// A row only ever lowers a device's count; the unread mark keeps the chat at one at least.
    static func appliedCount(local: Int, remaining: Int, markedUnread: Bool) -> Int {
        let lowered = min(local, remaining)
        return markedUnread ? max(lowered, 1) : lowered
    }
}

nonisolated struct HistoryResponsePayload: Codable {
    var messages: [MessageEnvelopePayload]
    var hasMore: Bool
    var serverSequences: [String: Int]?
    var nextBeforeSequence: Int?

    enum CodingKeys: String, CodingKey {
        case messages
        case hasMore = "has_more"
        case serverSequences = "server_sequences"
        case nextBeforeSequence = "next_before_sequence"
    }
}

nonisolated struct HistoryAroundResponsePayload: Codable {
    var targetMessageID: String
    var messages: [MessageEnvelopePayload]
    var hasMoreBefore: Bool
    var hasMoreAfter: Bool
    var serverSequences: [String: Int]?

    enum CodingKeys: String, CodingKey {
        case targetMessageID = "target_message_id"
        case messages
        case hasMoreBefore = "has_more_before"
        case hasMoreAfter = "has_more_after"
        case serverSequences = "server_sequences"
    }
}

nonisolated struct TaoHistoryReplayItem {
    var envelope: MessageEnvelopePayload
    var serverSequence: Int?
}

/// What a decoder needs to know about a plaintext before it decodes it: its `version` and `kind`,
/// which name the one payload type it can be, and the two fields a stream's position is made of
/// (`taoStreamPosition`). Every field is optional, and one of another type reads as missing, so the
/// probe answers for any plaintext — not JSON at all included — and stands in for the separate
/// probes and trial decodes that used to read every plaintext three to five times.
nonisolated struct TaoPlaintextProbe: Decodable, Sendable {
    var version: String?
    var kind: String?
    var syncRecipientAccountID: String?
    var syncServerSequence: Int?
    /// "we" in a message of We, the server's shared chat (`TaoWe.route`).
    var chat: String?
    /// A message's own id, and the message a reaction, edit or stream chunk is for: what the deletion
    /// keys are made of and what the deleted-id memory drops (`TaoMessageDeletion`).
    var clientMessageID: String?
    var targetClientMessageID: String?
    /// The root a thread reply belongs to: the third deletion key, and what drops a reply to a
    /// deleted root.
    var threadRootID: String?
    /// A stream's or a live location update's `state`: whether an update supersedes.
    var state: String?

    /// `kind` when `version` is "v1", the only version any payload type accepts.
    var v1Kind: String? { version == "v1" ? kind : nil }

    /// Whether an envelope carrying this may announce itself with a push: a message may; a reaction,
    /// edit, read receipt, profile update or delete never does (docs/protocol.md "push_behavior").
    /// A notifying one would alert as "New message" and spend the sender's push window.
    var mayNotify: Bool { v1Kind == "tao-silence-message" }

    init(_ plaintext: Data) {
        self = (try? JSONDecoder().decode(Self.self, from: plaintext)) ?? Self()
    }

    private init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try? container.decodeIfPresent(String.self, forKey: .version)
        kind = try? container.decodeIfPresent(String.self, forKey: .kind)
        syncRecipientAccountID = try? container.decodeIfPresent(String.self, forKey: .syncRecipientAccountID)
        syncServerSequence = try? container.decodeIfPresent(Int.self, forKey: .syncServerSequence)
        chat = try? container.decodeIfPresent(String.self, forKey: .chat)
        clientMessageID = try? container.decodeIfPresent(String.self, forKey: .clientMessageID)
        targetClientMessageID = try? container.decodeIfPresent(String.self, forKey: .targetClientMessageID)
        threadRootID = try? container.decodeIfPresent(String.self, forKey: .threadRootID)
        state = try? container.decodeIfPresent(String.self, forKey: .state)
    }

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case syncRecipientAccountID = "sync_recipient_account_id"
        case syncServerSequence = "sync_server_sequence"
        case chat
        case clientMessageID = "client_message_id"
        case targetClientMessageID = "target_client_message_id"
        case threadRootID = "thread_root_id"
        case state
    }
}

/// An envelope's plaintext and its probe (`TaoHistoryDecryption`).
nonisolated struct TaoOpenedEnvelope: Sendable {
    let plaintext: Data
    let probe: TaoPlaintextProbe
    /// What the signature check found (docs/client.md "Message authenticity"); `.unknownKey` until
    /// a check ran.
    var verification: TaoEnvelopeVerification.Outcome = .unknownKey

    init(_ plaintext: Data, verification: TaoEnvelopeVerification.Outcome = .unknownKey) {
        self.plaintext = plaintext
        probe = TaoPlaintextProbe(plaintext)
        self.verification = verification
    }

    /// `taoIsFileGrant`, without reading the plaintext a second time.
    var isFileGrant: Bool { probe.kind == "tao-silence-file-grant" }
}

/// A launch's history replay opens every envelope before it applies the first one. Decryption and
/// the probe are most of what a replay costs and need nothing but the keys, so they run off the main
/// actor, one slice of the envelopes per core, instead of on the main thread between the applies.
nonisolated enum TaoHistoryDecryption {
    /// The opened envelopes in the order of `envelopes`; nil for an envelope that does not open with
    /// these keys and for a file grant, which is the file vault's business (`TaoFileVault`). Each
    /// one's signature is checked against `signingKeys` — the signer's key by account id (docs/client.md
    /// "Message authenticity") — and the outcome rides along in `verification`.
    static func open(
        _ envelopes: [MessageEnvelopePayload], account: TaoAccount, signingKeys: [String: String] = [:],
        chains: TaoKeyChains
    ) async -> [TaoOpenedEnvelope?] {
        guard !envelopes.isEmpty else { return [] }
        let slices = min(max(1, ProcessInfo.processInfo.activeProcessorCount), (envelopes.count + 63) / 64)
        let size = (envelopes.count + slices - 1) / slices
        return await withTaskGroup(of: (start: Int, opened: [TaoOpenedEnvelope?]).self) { group in
            for start in stride(from: 0, to: envelopes.count, by: size) {
                let slice = envelopes[start..<min(start + size, envelopes.count)]
                group.addTask {
                    (start, slice.map { envelope in
                        guard let plaintext = try? account.decrypt(envelope: envelope) else { return nil }
                        let verification = TaoEnvelopeVerification.check(
                            envelope, signingPublicKey: signingKeys[TaoEnvelopeVerification.signerAccountID(envelope)],
                            chains: chains, fromHistory: true
                        )
                        let opened = TaoOpenedEnvelope(plaintext, verification: verification)
                        return opened.isFileGrant ? nil : opened
                    })
                }
            }
            var opened = [TaoOpenedEnvelope?](repeating: nil, count: envelopes.count)
            for await slice in group {
                opened.replaceSubrange(slice.start..<slice.start + slice.opened.count, with: slice.opened)
            }
            return opened
        }
    }
}

nonisolated enum TaoHistoryReplayFallbackOrder {
    case newestFirst
    case oldestFirst
}

/// Self-sync envelopes are accepted after the original outbound message and can even arrive after a
/// fast bot reply. Their encrypted causal sequence must therefore win over the sync envelope's own
/// transport sequence. Other messages use the broker-attested sequence directly.
nonisolated func taoEffectiveMessageSortSequence(
    isSelfSync: Bool,
    syncServerSequence: Int?,
    envelopeServerSequence: Int?,
    legacyServerSequence: Int? = nil
) -> Int? {
    if isSelfSync {
        // Legacy self-sync has no causal sequence. Its own later envelope sequence is actively
        // misleading (S+2 after a reply at S+1), so fall back to timestamp ordering instead.
        return syncServerSequence
    }
    return envelopeServerSequence ?? legacyServerSequence
}

/// Sequence to keep when history replay revisits a message the client already holds.
///
/// History is authoritative when it carries a causal sequence, but a legacy self-sync copy carries
/// none, and a message sent from this device already stored the authoritative outbound sequence
/// from its send response. Letting a nil from history win erased that and dropped the message to
/// timestamp ordering, which is what reordered chats about a second after launch.
/// Earliest retained stream envelope when the message anchor was pruned. This is real broker
/// metadata, not a local insertion rank; keep it so replay can repair pre-fix cached orphans.
nonisolated struct TaoStreamPosition: Codable, Hashable, Sendable {
    var timestamp: Date
    var sortSequence: Int?

    func earliest(_ other: Self) -> Self {
        Self(timestamp: min(timestamp, other.timestamp),
             sortSequence: [sortSequence, other.sortSequence].compactMap { $0 }.min())
    }
}

nonisolated func taoStreamPosition(envelope: MessageEnvelopePayload, plaintext: Data,
                                   isSelfSync: Bool, legacyServerSequence: Int? = nil) -> TaoStreamPosition {
    taoStreamPosition(envelope: envelope, probe: TaoPlaintextProbe(plaintext),
                      isSelfSync: isSelfSync, legacyServerSequence: legacyServerSequence)
}

nonisolated func taoStreamPosition(envelope: MessageEnvelopePayload, probe: TaoPlaintextProbe,
                                   isSelfSync: Bool, legacyServerSequence: Int? = nil) -> TaoStreamPosition {
    // Saved notes/controls have one authoritative self envelope, unlike the later copy of a
    // message to a peer. Its own acceptance sequence is therefore the causal sequence.
    let isSaved = isSelfSync && probe.syncRecipientAccountID == envelope.senderAccountID
    return TaoStreamPosition(timestamp: taoSentAtDate(envelope.sentAt),
        sortSequence: taoEffectiveMessageSortSequence(isSelfSync: isSelfSync && !isSaved,
            syncServerSequence: probe.syncServerSequence,
            envelopeServerSequence: envelope.serverSequence, legacyServerSequence: legacyServerSequence))
}

nonisolated func taoMergedSortSequence(existing: Int?, incoming: Int?) -> Int? {
    incoming ?? existing
}

/// Total order for a chat timeline that mixes messages carrying a broker causal sequence with
/// messages that have none (pending local sends, and legacy self-sync copies from before the
/// broker exposed `sync_server_sequence`).
///
/// Comparing "by sequence when both have one, by timestamp otherwise" is NOT a strict weak
/// ordering — with A(seq 1, t=10), B(seq nil, t=5), C(seq 2, t=1) it yields A<C, C<B and B<A, a
/// cycle — so `sorted(by:)` returns an arbitrary permutation. Instead every element is resolved to
/// one concrete key first: a sequenced message keeps its sequence, and an unsequenced one is
/// slotted just after the newest sequenced message that precedes it in time. Sorting the resolved
/// keys is then a genuine total order, and causal ordering still wins over sender clock skew.
nonisolated func taoOrderedByCausalSequence<Element>(
    _ elements: [Element],
    sequence: (Element) -> Int?,
    timestamp: (Element) -> Date,
    identifier: (Element) -> String
) -> [Element] {
    guard elements.count > 1 else { return elements }

    // Time order is the base: it is already a total order, and it is what decides where an
    // unsequenced message belongs relative to the sequenced ones around it.
    let byTime = elements.enumerated().sorted { left, right in
        let leftTime = timestamp(left.element)
        let rightTime = timestamp(right.element)
        if leftTime != rightTime { return leftTime < rightTime }
        return identifier(left.element) < identifier(right.element)
    }

    // resolved[originalIndex] = (sequence, tieBreak). `tieBreak` keeps unsequenced messages after
    // the sequenced message they were carried from, in their own time order.
    var resolved = [(sequence: Int, tieBreak: Int)](
        repeating: (0, 0),
        count: elements.count
    )
    var carriedSequence = sequence(byTime.first!.element) ?? 0
    var carriedTieBreak = 0
    for entry in byTime {
        if let ownSequence = sequence(entry.element) {
            carriedSequence = ownSequence
            carriedTieBreak = 0
        } else {
            carriedTieBreak += 1
        }
        resolved[entry.offset] = (carriedSequence, carriedTieBreak)
    }

    return elements.indices
        .sorted { left, right in
            let leftKey = resolved[left]
            let rightKey = resolved[right]
            if leftKey.sequence != rightKey.sequence { return leftKey.sequence < rightKey.sequence }
            if leftKey.tieBreak != rightKey.tieBreak { return leftKey.tieBreak < rightKey.tieBreak }
            let leftTime = timestamp(elements[left])
            let rightTime = timestamp(elements[right])
            if leftTime != rightTime { return leftTime < rightTime }
            return identifier(elements[left]) < identifier(elements[right])
        }
        .map { elements[$0] }
}

/// One thread of a chat header's Threads list (docs/client-ui.md §4.7.2): its root as stored, its
/// newest reply and how many replies it has.
nonisolated struct TaoThreadActivity<Message> {
    let root: Message
    let latestReply: Message
    let replyCount: Int
}

/// The Threads list of a chat (docs/client-ui.md §4.7.2): the threads whose newest reply comes
/// latest in `ordered` — the whole chat in causal order, thread replies included — newest first and
/// at most `limit` of them. A reply names its root by `threadRoot`, and a root answers to
/// `threadIdentifier`. The place in the causal order ranks a thread, not the sender's clock, so the
/// list agrees with the thread views. A reply whose root is not in `ordered` lists nothing: there
/// would be no thread to open.
nonisolated func taoRecentThreads<Message>(
    _ ordered: [Message],
    limit: Int,
    threadRoot: (Message) -> String?,
    threadIdentifier: (Message) -> String?
) -> [TaoThreadActivity<Message>] {
    guard limit > 0 else { return [] }
    var roots: [String: Message] = [:]
    var newest: [String: (index: Int, reply: Message, count: Int)] = [:]
    for (index, message) in ordered.enumerated() {
        if let rootID = threadRoot(message) {
            newest[rootID] = (index, message, (newest[rootID]?.count ?? 0) + 1)
        } else if let identifier = threadIdentifier(message), roots[identifier] == nil {
            roots[identifier] = message
        }
    }
    return newest
        .compactMap { rootID, entry -> (index: Int, activity: TaoThreadActivity<Message>)? in
            guard let root = roots[rootID] else { return nil }
            return (entry.index, TaoThreadActivity(root: root, latestReply: entry.reply, replyCount: entry.count))
        }
        .sorted { $0.index > $1.index }
        .prefix(limit)
        .map(\.activity)
}

nonisolated func taoHistoryReplayItems(
    messages: [MessageEnvelopePayload],
    serverSequences: [String: Int]?
) -> [TaoHistoryReplayItem] {
    messages.map { envelope in
        TaoHistoryReplayItem(
            envelope: envelope,
            serverSequence: envelope.serverSequence ?? serverSequences?[envelope.messageID]
        )
    }
}

nonisolated func taoHistoryReplayOrder(
    _ items: [TaoHistoryReplayItem],
    fallbackOrder: TaoHistoryReplayFallbackOrder
) -> [TaoHistoryReplayItem] {
    guard items.contains(where: { $0.serverSequence != nil }) else {
        switch fallbackOrder {
        case .newestFirst:
            return Array(items.reversed())
        case .oldestFirst:
            return items
        }
    }

    let count = items.count
    return items
        .enumerated()
        .sorted { left, right in
            let leftSequence = left.element.serverSequence ?? fallbackSequence(
                offset: left.offset,
                count: count,
                fallbackOrder: fallbackOrder
            )
            let rightSequence = right.element.serverSequence ?? fallbackSequence(
                offset: right.offset,
                count: count,
                fallbackOrder: fallbackOrder
            )
            if leftSequence != rightSequence {
                return leftSequence < rightSequence
            }
            return left.offset < right.offset
        }
        .map(\.element)
}

private nonisolated func fallbackSequence(
    offset: Int,
    count: Int,
    fallbackOrder: TaoHistoryReplayFallbackOrder
) -> Int {
    switch fallbackOrder {
    case .newestFirst:
        count - offset
    case .oldestFirst:
        offset
    }
}

nonisolated struct ChatMessageRefPayload: Codable, Hashable {
    var clientMessageID: String?
    var transportMessageID: String?

    enum CodingKeys: String, CodingKey {
        case clientMessageID = "client_message_id"
        case transportMessageID = "transport_message_id"
    }
}

nonisolated struct PinMessageRequestPayload: Encodable {
    var messageRef: ChatMessageRefPayload

    enum CodingKeys: String, CodingKey {
        case messageRef = "message_ref"
    }
}

nonisolated struct PinnedMessagePayload: Codable, Hashable {
    var pinID: String
    var messageRef: ChatMessageRefPayload
    var pinnedAt: Int

    enum CodingKeys: String, CodingKey {
        case pinID = "pin_id"
        case messageRef = "message_ref"
        case pinnedAt = "pinned_at"
    }
}

nonisolated struct PinnedMessagesResponsePayload: Codable {
    var pins: [PinnedMessagePayload]
}

nonisolated struct ChatBannerPayload: Codable {
    var envelope: MessageEnvelopePayload
    var updatedAt: Int

    enum CodingKeys: String, CodingKey {
        case envelope
        case updatedAt = "updated_at"
    }
}

nonisolated struct ChatBannerResponsePayload: Codable {
    var banner: ChatBannerPayload?
}

nonisolated struct ThreadSummaryUpdatePayload: Encodable {
    var summary: String
}

nonisolated struct ThreadSummaryPayload: Codable {
    var threadRootID: String
    var summary: String
    var updatedAt: Int

    enum CodingKeys: String, CodingKey {
        case threadRootID = "thread_root_id"
        case summary
        case updatedAt = "updated_at"
    }
}

nonisolated struct ThreadSummaryResponsePayload: Codable {
    var summary: ThreadSummaryPayload?
}

nonisolated struct InboxMessagePayload: Codable {
    var deliveryID: String
    var deviceID: String
    var envelope: MessageEnvelopePayload

    enum CodingKeys: String, CodingKey {
        case deliveryID = "delivery_id"
        case deviceID = "device_id"
        case envelope
    }
}

nonisolated struct AckRequestPayload: Codable {
    var messageIDs: [String]

    enum CodingKeys: String, CodingKey {
        case messageIDs = "message_ids"
    }
}

nonisolated struct AckResponsePayload: Codable {
    var ackedMessageIDs: [String]

    enum CodingKeys: String, CodingKey {
        case ackedMessageIDs = "acked_message_ids"
    }
}

/// docs/protocol.md "Late devices": a device the last rotation gave a package, and the key it was sealed
/// to. Kept with the account's keys and carried inside every package, so whoever reissues next knows,
/// without the broker's word, whose package key that is.
nonisolated struct TaoPackagedDevice: Codable, Equatable, Sendable {
    var deviceID: String
    var packagePublicKey: String

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case packagePublicKey = "package_public_key"
    }
}

nonisolated struct RawKeyExport: Codable {
    var version: String
    var signingPrivateKey: String
    var encryptionPrivateKey: String
    /// docs/protocol.md "Key rotation and device keys": the account id once the account reissued its
    /// keys, its generation and earlier encryption keys (oldest first); the device key only in the
    /// device's own Keychain item, never in a transfer.
    var accountID: String? = nil
    var keyGeneration: Int? = nil
    var previousEncryptionPrivateKeys: [String]? = nil
    var devicePrivateKey: String? = nil
    /// docs/protocol.md "Device request keys": this device's Ed25519 request key (the 32-byte seed),
    /// only in the device's own Keychain item, never in a transfer.
    var requestPrivateKey: String? = nil
    /// docs/protocol.md "Late devices": whom the last rotation gave a package; never in a transfer.
    var packagedDevices: [TaoPackagedDevice]? = nil

    enum CodingKeys: String, CodingKey {
        case version
        case signingPrivateKey = "signing_private_key"
        case encryptionPrivateKey = "encryption_private_key"
        case accountID = "account_id"
        case keyGeneration = "key_generation"
        case previousEncryptionPrivateKeys = "previous_encryption_private_keys"
        case devicePrivateKey = "device_private_key"
        case requestPrivateKey = "request_private_key"
        case packagedDevices = "packaged_devices"
    }
}

/// One space's identity. The account's private keys are the device's whole identity, so they live in the Keychain rather
/// than alongside the rest of the settings. The item is device-only (never iCloud-synced) and survives
/// an app reinstall, which is what lets the client recognise a returning user and skip onboarding.
/// On iOS it lives in the access group the app shares with its extensions (docs/client.md "Local
/// store encryption"), so the notification extension can erase it; an item an earlier build kept in
/// the app's own group is moved there the first time it is read.
nonisolated final class TaoIdentityStore: Sendable {
    private let keys: any TaoKeyStore
    private let slot: String

    init(keys: any TaoKeyStore, slot: String) {
        self.keys = keys
        self.slot = slot
    }

    /// The identity this process last wrote or read. Both models call `save` from every snapshot save —
    /// i.e. on each chat click — and a delete + add is a synchronous round-trip to securityd (plus an
    /// ACL rewrite on the Mac's file keychain), so an unchanged identity is not written again.
    /// Compared by its key strings: `JSONEncoder` does not promise a key order, so the encoded
    /// bytes of one identity differ between calls.
    private let lastSynced = OSAllocatedUnfairLock<String?>(initialState: nil)

    private static func syncKey(_ export: RawKeyExport) -> String {
        var fields = [
            export.version, export.signingPrivateKey, export.encryptionPrivateKey, export.accountID ?? "",
            String(export.keyGeneration ?? 0), export.devicePrivateKey ?? "", export.requestPrivateKey ?? "",
        ]
        fields += export.previousEncryptionPrivateKeys ?? []
        for device in export.packagedDevices ?? [] { fields += [device.deviceID, device.packagePublicKey] }
        return fields.joined(separator: "\n")
    }

    func save(_ identity: TaoAccount) {
        let export = identity.rawExport()
        guard let data = try? JSONEncoder().encode(export) else { return }
        let key = Self.syncKey(export)
        guard lastSynced.withLock({ $0 }) != key else { return }
        if keys.write(data, .identity, slot: slot) == errSecSuccess {
            lastSynced.withLock { $0 = key }
        }
    }

    /// What the Keychain says about the identity: there, not there, cannot say now (before the
    /// first unlock), or there but unreadable. The last two are never taken for "not there": an item
    /// that does not decode is an error to show, never a reason to erase the local data or to make
    /// a new account over it (docs/client.md "Local store encryption").
    enum Lookup {
        case found(TaoAccount)
        case missing
        /// Not there, in a build that cannot ask the keychain it would be in (`TaoKeychainItem.Lookup`).
        case unanswered
        case unavailable
        case damaged
    }

    func lookup() -> Lookup {
        switch keys.read(.identity, slot: slot) {
        case .found(let data):
            return decode(data)
        case .missing:
            return .missing
        case .unanswered:
            return .unanswered
        case .unavailable:
            return .unavailable
        }
    }

    /// The identity item's bytes: `.found`, or `.damaged` when they do not decode or import.
    func decode(_ data: Data) -> Lookup {
        guard let export = try? JSONDecoder().decode(RawKeyExport.self, from: data),
              let identity = try? TaoAccount.importRaw(export) else { return .damaged }
        lastSynced.withLock { $0 = Self.syncKey(export) }
        return .found(identity)
    }

    func load() -> TaoAccount? {
        if case .found(let identity) = lookup() { return identity }
        return nil
    }

    func clear() {
        keys.delete(.identity, slot: slot)
        lastSynced.withLock { $0 = nil }
    }
}

nonisolated struct QRExportPayload: Codable {
    var version: String
    var kind: String
    var kdf: String
    var iterations: Int
    var salt: String
    var nonce: String
    var ciphertext: String
    var deviceID: String
    var label: String
    var accountID: String

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case kdf
        case iterations
        case salt
        case nonce
        case ciphertext
        case deviceID = "device_id"
        case label
        case accountID = "account_id"
    }
}

/// docs/protocol.md "Account Transfer QR" ("Ten minutes"): a transfer payload moves the account for
/// ten minutes after its `created_at` (Unix seconds, the showing device's clock). The importer allows
/// two minutes either way for the two devices' clocks; the device that shows the QR hides it once its
/// own ten minutes are up.
nonisolated enum TaoAccountTransfer {
    static let lifetime: TimeInterval = 600
    static let clockLeeway: TimeInterval = 120

    /// Made no more than `lifetime + clockLeeway` before `now`, and no more than `clockLeeway` after.
    static func isFresh(createdAt: Int, now: Date) -> Bool {
        let age = now.timeIntervalSince1970 - TimeInterval(createdAt)
        return age <= lifetime + clockLeeway && age >= -clockLeeway
    }

    /// "Confirmation": why a transfer asks before it is imported, or nil when it imports at once.
    enum Confirmation: Equatable, Sendable {
        /// Another account is on this device: the transfer replaces it.
        case anotherAccount
        /// This account, with a signing key other than the one held here: a reissue made elsewhere, or
        /// someone else's keys under this account's id.
        case otherKeys
        /// This account and keys, on another server than this device's.
        case otherServer
        /// No account here, and the payload came through a link rather than the in-app scanner.
        case openedLink
    }

    /// What a transfer payload, read and checked, asks before it is imported: anything that would change
    /// the account, its keys or its server here, and on a device with no account any payload that came
    /// through a link (`viaLink`: `onOpenURL`, a `taos://` link) instead of the in-app scanner. The same
    /// keys on the same server change nothing and import at once.
    static func confirmation(current: TaoAccount?, currentServer: String, incoming: TaoTransferredAccount, viaLink: Bool) -> Confirmation? {
        guard let current else { return viaLink ? .openedLink : nil }
        if current.accountID != incoming.account.accountID { return .anotherAccount }
        if current.signingPublicKey != incoming.account.signingPublicKey { return .otherKeys }
        if !currentServer.isEmpty, !TaoServerAddress.same(currentServer, incoming.serverURL) { return .otherServer }
        return nil
    }

    /// The question a transfer asks (docs/client-ui.md §4.18): it names the account — by its name here,
    /// or the incoming one's short id — and the host of the server the transfer brings.
    struct Question: Equatable, Sendable {
        var confirmation: Confirmation
        /// The account here: its name, or its short id when it has none; nil on a device with no account.
        var currentAccountName: String?
        var incomingAccountID: String
        var serverURL: String
        var currentServerURL: String

        /// Replace (destructive) for another account or other keys; Continue otherwise.
        var isReplacement: Bool { confirmation == .anotherAccount || confirmation == .otherKeys }

        var title: String {
            switch confirmation {
            case .anotherAccount:
                String(localized: "Replace this account?", comment: "Asked before a transfer link or QR replaces the account on this device")
            case .otherKeys:
                String(localized: "Replace this account's keys?", comment: "Asked before a transfer brings other keys for the account on this device")
            case .otherServer:
                String(localized: "Move this account to another server?", comment: "Asked before a transfer moves the account on this device to another server")
            case .openedLink:
                String(localized: "Use this account?", comment: "Asked before a transfer link opened on a device with no account sets that account up")
            }
        }

        var message: String {
            let incoming = shortAccount(incomingAccountID)
            let host = TaoServerAddress.displayHost(serverURL)
            let here = currentAccountName ?? incoming
            switch confirmation {
            case .anotherAccount:
                return String(
                    localized: "This transfer moves account \(incoming) on \(host) to this device and replaces “\(here)” here: its keys leave this device. Messages you sent from the old account stay on the server.",
                    comment: "Asked before a transfer replaces the account on this device; the incoming account's short id, the server's host, the name of the account here"
                )
            case .otherKeys:
                return String(
                    localized: "This transfer brings other keys for “\(here)” on \(host). Replace the keys here only if you reissued them yourself on your other device.",
                    comment: "Asked before a transfer brings other keys for the account on this device; the account's name, the server's host"
                )
            case .otherServer:
                let currentHost = TaoServerAddress.displayHost(currentServerURL)
                return String(
                    localized: "This transfer moves “\(here)” to \(host); it is on \(currentHost) now. Continue only if you moved the account yourself.",
                    comment: "Asked before a transfer moves the account on this device to another server; the account's name, the new server's host, the current server's host"
                )
            case .openedLink:
                return String(
                    localized: "This link sets up account \(incoming) on \(host) on this device. Continue only if you made it yourself on your own device: whoever made it holds the account's keys.",
                    comment: "Asked before a transfer link opened on a device with no account sets it up; the account's short id, the server's host"
                )
            }
        }
    }
}

nonisolated struct AccountTransferPayload: Codable {
    var version: String
    var kind: String
    var createdAt: Int
    var deviceID: String
    var label: String
    var accountID: String
    /// Required since schema 27's clients; optional here only so that a payload without it is read
    /// and refused with `transferNoServer` instead of failing to decode.
    var serverURL: String?
    /// docs/protocol.md "Account Transfer QR": the account's key chain, as the broker serves it — required
    /// when `account.key_generation` is above 0, absent otherwise.
    var keyChain: [TaoKeyRotationRecord]? = nil
    var account: RawKeyExport

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case createdAt = "created_at"
        case deviceID = "device_id"
        case label
        case accountID = "account_id"
        case serverURL = "server_url"
        case keyChain = "key_chain"
        case account
    }
}

/// What a transfer payload brings: the account and the server it lives on.
nonisolated struct TaoTransferredAccount {
    var account: TaoAccount
    var serverURL: String
}

/// docs/protocol.md "Account transfer v2 (schema 46)": the QR is an invitation with no keys in it; the
/// new device (N) answers it through the broker with a one-time key, both devices show the same six-digit
/// code, and the device with the account (A) sends the transfer payload sealed to N's key. This is the
/// crypto and the wire forms of both sides, shared by macOS and iOS; the vectors are
/// `Bot/tests/transfer_v2_vectors.json`.
nonisolated enum TaoTransferV2 {
    /// A broker with this capability carries transfers through a rendezvous; a client shows no v1 QR there.
    static let capability = "transfer-v2"
    /// How often each side asks the broker while a transfer is open.
    static let pollInterval: Duration = .seconds(2)
    static let joinCanonDomain = "tao-silence:transfer-join:v2"
    static let codeInfo = Data("tao-silence:transfer-code:v2".utf8)
    static let payloadInfo = Data("tao-silence:transfer:v2".utf8)
    /// The longest `label` the broker takes.
    static let maxLabelLength = 64

    /// Whether a device with these server capabilities offers v2 (and never the v1 QR).
    static func offersV2(capabilities: Set<String>) -> Bool { capabilities.contains(capability) }

    /// `taos://link-device?v=2&server=…&t=…&s=…&k=…`.
    struct Link: Equatable, Sendable {
        var server: String
        var transferID: String
        var secret: Data
        var offerPublicKey: Data

        /// Written with every value percent-encoded as a form would (`:` and `/` too), in the order v,
        /// server, t, s, k.
        var url: String {
            var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)...Unicode.Scalar(127)))
            allowed.insert(charactersIn: "-._~")
            func encode(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value }
            return "taos://link-device?v=2&server=\(encode(server))&t=\(encode(transferID))"
                + "&s=\(secret.base64URLString())&k=\(offerPublicKey.base64URLString())"
        }

        /// Whether `value` is a `taos://link-device` link at all, good or not.
        static func isLinkDevice(_ value: String) -> Bool {
            guard let components = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
            return components.scheme?.lowercased() == "taos" && components.host?.lowercased() == "link-device"
        }

        /// The link, or nil when any of the five is missing or malformed (docs/protocol.md "The link").
        static func parse(_ value: String) -> Link? {
            guard isLinkDevice(value),
                  let components = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
            let items = components.queryItems ?? []
            func first(_ name: String) -> String? { items.first { $0.name == name }?.value }
            guard first("v") == "2",
                  let server = first("server").flatMap(TaoServerAddress.normalized),
                  let transferID = first("t"), isTransferID(transferID),
                  let secret = first("s").flatMap({ try? Data(base64URL: $0) }), secret.count == 32,
                  let offer = first("k").flatMap({ try? Data(base64URL: $0) }), offer.count == 32 else { return nil }
            return Link(server: server, transferID: transferID, secret: secret, offerPublicKey: offer)
        }
    }

    /// 1–64 base64url characters.
    static func isTransferID(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_")
        }
    }

    /// N's device name as the broker takes it: control characters (Cc) dropped, trimmed, at most 64
    /// Unicode code points.
    static func joinLabel(_ value: String) -> String {
        let cleaned = String(String.UnicodeScalarView(value.unicodeScalars.filter { $0.properties.generalCategory != .control }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let label = String(String.UnicodeScalarView(cleaned.unicodeScalars.prefix(maxLabelLength)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? "TaoS" : label
    }

    static func joinCanon(transferID: String, publicKey: String, label: String) -> String {
        [joinCanonDomain, "transfer-id:\(transferID)", "public-key:\(publicKey)", "label:\(label)"].joined(separator: "\n")
    }

    /// base64url of HMAC-SHA256 keyed with the secret over the join canon.
    static func proof(secret: Data, transferID: String, publicKey: String, label: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(
            for: Data(joinCanon(transferID: transferID, publicKey: publicKey, label: label).utf8),
            using: SymmetricKey(data: secret)
        )).base64URLString()
    }

    /// Whether `proof` was made with the secret over this key and label (constant time).
    static func proofHolds(_ proof: String, secret: Data, transferID: String, publicKey: String, label: String) -> Bool {
        guard let mac = try? Data(base64URL: proof), mac.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            mac, authenticating: Data(joinCanon(transferID: transferID, publicKey: publicKey, label: label).utf8),
            using: SymmetricKey(data: secret)
        )
    }

    /// A fresh fetch token: 32 random bytes, base64url.
    static func newFetchToken() -> String { Data.secureRandom(count: 32).base64URLString() }

    /// The lowercase hex SHA-256 of the token's text.
    static func fetchTokenHash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// X25519 of one side's private key and the other side's public key; an all-zero result is refused.
    static func sharedSecret(privateKey: Curve25519.KeyAgreement.PrivateKey, publicKey: Data) throws -> Data {
        let other = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: other).withUnsafeBytes { Data($0) }
        guard shared.contains(where: { $0 != 0 }) else { throw TaoTransferV2Error.didNotComeThrough }
        return shared
    }

    private static func derive(_ shared: Data, secret: Data, info: Data, offerPublicKey: Data, joinPublicKey: Data, count: Int) -> Data {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: shared), salt: secret,
            info: info + offerPublicKey + joinPublicKey, outputByteCount: count
        ).withUnsafeBytes { Data($0) }
    }

    /// The six digits both devices show: HKDF's 8 bytes as a big-endian number, mod 1 000 000.
    static func code(shared: Data, secret: Data, offerPublicKey: Data, joinPublicKey: Data) -> String {
        let bytes = derive(shared, secret: secret, info: codeInfo, offerPublicKey: offerPublicKey, joinPublicKey: joinPublicKey, count: 8)
        let number = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return String(format: "%06llu", number % 1_000_000)
    }

    /// "090718" as "090 718".
    static func displayCode(_ code: String) -> String {
        code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code
    }

    static func payloadKey(shared: Data, secret: Data, offerPublicKey: Data, joinPublicKey: Data) -> SymmetricKey {
        SymmetricKey(data: derive(shared, secret: secret, info: payloadInfo, offerPublicKey: offerPublicKey, joinPublicKey: joinPublicKey, count: 32))
    }

    static func aad(transferID: String) -> Data { Data("tao-silence:transfer:v2\ntransfer-id:\(transferID)".utf8) }

    /// base64url of nonce || ChaCha20-Poly1305 ciphertext || tag. `nonce` is for the vectors; leave it out.
    static func seal(_ plaintext: Data, key: SymmetricKey, transferID: String, nonce: Data? = nil) throws -> String {
        let nonce = try ChaChaPoly.Nonce(data: nonce ?? Data.secureRandom(count: 12))
        return try ChaChaPoly.seal(plaintext, using: key, nonce: nonce, authenticating: aad(transferID: transferID))
            .combined.base64URLString()
    }

    /// The payload JSON `sealed` holds; `didNotComeThrough` when it does not open.
    static func open(_ sealed: String, key: SymmetricKey, transferID: String) throws -> Data {
        do {
            let combined = try Data(base64URL: sealed)
            guard combined.count >= 28 else { throw TaoTransferV2Error.didNotComeThrough }
            return try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: combined), using: key, authenticating: aad(transferID: transferID))
        } catch {
            throw TaoTransferV2Error.didNotComeThrough
        }
    }

    /// The opened payload as the v1 import reads it (base64url of its JSON), once its `server_url` is
    /// the link's server; a payload from another server is invalid.
    static func importablePayload(_ plaintext: Data, link: Link) throws -> String {
        let wrapper = try JSONDecoder().decode(AccountTransferPayload.self, from: plaintext)
        if let server = wrapper.serverURL, let normalized = TaoServerAddress.normalized(server), normalized != link.server {
            throw TaoClientError.invalidExport
        }
        return plaintext.base64URLString()
    }

    // MARK: Wire

    struct Created: Decodable, Sendable {
        var transferID: String
        var expiresAt: Int64
        enum CodingKeys: String, CodingKey { case transferID = "transfer_id", expiresAt = "expires_at" }
    }

    struct Joiner: Decodable, Equatable, Sendable {
        var publicKey: String?
        var label: String
        var proof: String?
        var joinedAt: Int64?
        enum CodingKeys: String, CodingKey { case publicKey = "public_key", label, proof, joinedAt = "joined_at" }
    }

    struct Status: Decodable, Sendable {
        var transferID: String?
        var expiresAt: Int64?
        var state: String
        var joiner: Joiner?
        enum CodingKeys: String, CodingKey { case transferID = "transfer_id", expiresAt = "expires_at", state, joiner }
    }

    struct JoinRequest: Encodable, Sendable {
        var publicKey: String
        var label: String
        var fetchTokenHash: String
        var proof: String
        enum CodingKeys: String, CodingKey { case publicKey = "public_key", label, fetchTokenHash = "fetch_token_hash", proof }
    }

    struct SealRequest: Encodable, Sendable { var sealed: String }

    struct Fetched: Decodable, Sendable {
        var state: String
        var sealed: String?
    }
}

/// What goes wrong in a v2 transfer, in the words docs/protocol.md "Account transfer v2" gives.
nonisolated enum TaoTransferV2Error: LocalizedError, Equatable {
    /// A `taos://link-device` link that does not hold.
    case notTransferCode
    /// The sealed payload does not open, or the fetch token was refused.
    case didNotComeThrough
    /// A's check of the join's proof failed: someone else answered.
    case someoneElseAnswered
    /// One of the broker's `transfer_*` refusals, or `too_many_attempts`.
    case broker(String)

    /// The broker's refusal in `body`, when it is one of the transfer routes' own.
    static func refusal(status: Int, body: Data) -> TaoTransferV2Error? {
        guard !(200..<300).contains(status),
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = object["error"] as? String,
              error.hasPrefix("transfer_") || error == "too_many_attempts" else { return nil }
        return .broker(error)
    }

    var errorDescription: String? {
        switch self {
        case .notTransferCode:
            String(localized: "This is not a TaoS transfer code.", comment: "transfer_v2_not_code: a taos://link-device link that does not hold")
        case .didNotComeThrough, .broker("transfer_token_invalid"), .broker("transfer_not_joined"), .broker("transfer_sealed"):
            String(localized: "This transfer did not come through. Show a new code on the other device.", comment: "transfer_v2_failed: the sealed payload did not open")
        case .someoneElseAnswered:
            String(localized: "Somebody else answered this transfer code. Nothing was sent. Show a new code.", comment: "transfer_v2_someone_else: the join's proof does not verify")
        case .broker("transfer_taken"), .broker("transfer_delivered"):
            String(localized: "This transfer code was already used. Show a new one on the other device.", comment: "transfer_v2_taken: 409 transfer_taken")
        case .broker("transfer_cancelled"):
            String(localized: "The other device cancelled the transfer.", comment: "transfer_v2_cancelled: 410 transfer_cancelled")
        case .broker("too_many_attempts"):
            String(localized: "Too many attempts. Wait a minute and try again.", comment: "transfer_v2_too_many: 429 too_many_attempts")
        case .broker:
            String(localized: "This transfer code has expired. Show a new one on the other device.", comment: "transfer_v2_expired: 410 transfer_expired")
        }
    }
}

nonisolated struct MessageCiphertextPayload: Codable {
    var ephemeralPublicKey: String
    var ciphertext: String

    enum CodingKeys: String, CodingKey {
        case ephemeralPublicKey = "ephemeral_public_key"
        case ciphertext
    }
}

/// Where attachment bytes live (G-37).
///
/// The local cache used to carry every photo, voice note and file inline: `UserDefaults` held one
/// ~20 MB value, every save re-encoded all of it as base64 on the main actor, and iOS logs a value
/// of 4 MB or more as invalid in the first place. The bytes now sit in one file each, under
/// Application Support so the system never evicts them, and the cache keeps only the reference.
/// Each file is sealed under the store key (docs/client.md "Local store encryption"):
/// `attachments/<id>.tsl`, purpose `attachment/<id>`. The plaintext `attachments/<id>` of earlier
/// builds is converted on first use and by `convertPlaintextFiles()` in the background.
nonisolated final class TaoAttachmentStore: Sendable {
    private let directoryURL: URL?
    private let store: TaoLocalStore

    /// Off (`directory` nil) for a hermetic launch — an XCTest host, a self-test, demo mode: those must
    /// leave no trace in the container, so their snapshots keep the old inline bytes instead. The same
    /// when the folder cannot be made.
    init(directory: URL?, store: TaoLocalStore) {
        self.store = store
        directoryURL = directory.flatMap { directory in
            (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)).map { directory }
        }
    }

    private var isEnabled: Bool { directoryURL != nil }

    static func purpose(_ id: String) -> String { "attachment/\(id)" }

    /// The identifier is a UUID the attachment carries, so the same bytes are written once however
    /// many messages (or forwarded copies) share them.
    func save(_ data: Data, id: String) -> Bool {
        guard isEnabled else { return false }
        // Every snapshot save passes every cached attachment through here; a file this process has
        // already seen on disk needs no `stat` again.
        if written.withLock({ $0.contains(id) }) { return true }
        guard let url = fileURL(for: id) else { return false }
        if !FileManager.default.fileExists(atPath: url.path) {
            do {
                try store.write(data, to: url, purpose: Self.purpose(id))
            } catch {
                return false
            }
        }
        if let plain = plaintextURL(for: id) { try? FileManager.default.removeItem(at: plain) }
        written.withLock { _ = $0.insert(id) }
        return true
    }

    private let written = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    /// The bytes, or nil — a file that is not there, or one whose seal does not open (damaged, or
    /// sealed under a key that is gone), which is as good as not there.
    func load(_ id: String) -> Data? {
        guard isEnabled, let url = fileURL(for: id) else { return nil }
        if FileManager.default.fileExists(atPath: url.path) {
            return try? store.read(url, purpose: Self.purpose(id))
        }
        guard let plain = plaintextURL(for: id), FileManager.default.fileExists(atPath: plain.path) else { return nil }
        try? store.convert(plain: plain, to: url, purpose: Self.purpose(id))
        if FileManager.default.fileExists(atPath: plain.path) { return try? Data(contentsOf: plain) }
        return try? store.read(url, purpose: Self.purpose(id))
    }

    /// One file, now: its message was deleted (docs/client.md "Deleting Messages").
    func remove(_ id: String) {
        guard isEnabled, let url = fileURL(for: id) else { return }
        try? FileManager.default.removeItem(at: url)
        if let plain = plaintextURL(for: id) { try? FileManager.default.removeItem(at: plain) }
        written.withLock { _ = $0.remove(id) }
    }

    /// Drops the files no cached message references any more — a message ages out of the snapshot
    /// window and its bytes would otherwise stay for ever.
    func purge(keeping referenced: Set<String>) {
        guard isEnabled, let directory = directoryURL,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return
        }
        for name in names where !referenced.contains(Self.identifier(ofFile: name)) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            written.withLock { _ = $0.remove(Self.identifier(ofFile: name)) }
        }
    }

    /// Migration step 3 for attachments: every plaintext file an earlier build left is sealed, read
    /// back and only then deleted. Runs off the main actor at launch; returns how many it sealed.
    @discardableResult
    func convertPlaintextFiles() -> Int {
        guard let directory = directoryURL else { return 0 }
        return Self.convertPlaintextFiles(in: directory, store: store)
    }

    /// `<id>` → `<id>.tsl` for every plaintext attachment file in `directory`.
    @discardableResult
    static func convertPlaintextFiles(in directory: URL, store: TaoLocalStore) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var converted = 0
        for name in names where UUID(uuidString: name) != nil {
            do {
                try store.convert(plain: directory.appendingPathComponent(name),
                                  to: directory.appendingPathComponent(name + "." + TaoLocalSeal.fileExtension),
                                  purpose: purpose(name))
                converted += 1
            } catch {
                continue
            }
        }
        return converted
    }

    /// Converts the plaintext files off the main actor; `onSlow` runs on the main actor when the
    /// conversion is still going after a second (`local_store_migrating`).
    func convertInBackground(onSlow: @escaping @MainActor () -> Void) {
        guard isEnabled else { return }
        let work = Task.detached(priority: .utility) { [self] () -> Int in
            guard hasPlaintextFiles else { return 0 }
            return convertPlaintextFiles()
        }
        let notice = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            onSlow()
        }
        Task.detached(priority: .utility) {
            _ = await work.value
            notice.cancel()
        }
    }

    /// Whether an earlier build's plaintext attachment is still on disk.
    var hasPlaintextFiles: Bool {
        guard isEnabled, let directory = directoryURL,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return false }
        return names.contains { UUID(uuidString: $0) != nil }
    }

    private static func identifier(ofFile name: String) -> String {
        name.hasSuffix("." + TaoLocalSeal.fileExtension) ? String(name.dropLast(TaoLocalSeal.fileExtension.count + 1)) : name
    }

    /// Rejects anything that is not one of our identifiers, so a crafted snapshot cannot point at
    /// another file in the container.
    private func fileURL(for id: String) -> URL? {
        guard let directory = directoryURL, UUID(uuidString: id) != nil else { return nil }
        return directory.appendingPathComponent(id + "." + TaoLocalSeal.fileExtension, isDirectory: false)
    }

    private func plaintextURL(for id: String) -> URL? {
        guard let directory = directoryURL, UUID(uuidString: id) != nil else { return nil }
        return directory.appendingPathComponent(id, isDirectory: false)
    }
}

/// The attachment files of the space a snapshot belongs to, handed to its rows through the coder: a
/// row keeps its bytes in one of them (docs/client.md "Local store encryption").
nonisolated extension CodingUserInfoKey {
    static let taoAttachments = CodingUserInfoKey(rawValue: "taos.attachments")!
}

nonisolated extension Decoder {
    /// The bytes of the row's file; nil when the file is gone. A snapshot decoded without its space
    /// is a mistake that would lose the bytes at the next save, so it fails instead.
    func taoAttachmentBytes(_ id: String) throws -> Data? {
        guard let files = userInfo[.taoAttachments] as? TaoAttachmentStore else {
            throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "a snapshot row read without its account's attachment files"))
        }
        return files.load(id)
    }
}

nonisolated extension Encoder {
    /// False when there is no such store: the row keeps its bytes inline.
    func taoStoreAttachment(_ data: Data, id: String) -> Bool {
        (userInfo[.taoAttachments] as? TaoAttachmentStore)?.save(data, id: id) ?? false
    }
}

nonisolated extension TaoAttachmentStore {
    var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[.taoAttachments] = self
        return decoder
    }

    var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.userInfo[.taoAttachments] = self
        return encoder
    }
}

/// Serialises snapshot writes (G-37).
///
/// Both clients moved the write off the main actor, which introduces an order problem: a flush (the
/// app is quitting) can overtake a coalesced write already in flight, and the older bytes must not
/// land last. One serial queue for every write, synchronous when the caller cannot outlive it, makes
/// the newest enqueued write the last one on disk.
nonisolated enum TaoSnapshotWriter {
    private static let queue = DispatchQueue(label: "TaoS.snapshot-write", qos: .utility)

    /// Encoding runs on the writer queue too: the JSON of a few hundred messages is the expensive
    /// half of a save, and the caller only hands over a value snapshot of its state.
    /// Seals what `encode` returns into `url` under the store key (`purpose`, docs/client.md "Local
    /// store encryption").
    static func write(
        sealedFile url: URL,
        purpose: String,
        store: TaoLocalStore,
        synchronously: Bool,
        encode: @escaping @Sendable () throws -> Data,
        didWrite: @escaping @Sendable (Data) -> Void = { _ in },
        onFailure: @escaping @Sendable (any Error) -> Void = { _ in }
    ) {
        perform(synchronously: synchronously) {
            do {
                let data = try encode()
                try store.write(data, to: url, purpose: purpose)
                didWrite(data)
            } catch {
                onFailure(error)
            }
        }
    }

    private static func perform(synchronously: Bool, _ body: @escaping @Sendable () -> Void) {
        if synchronously {
            queue.sync(execute: body)
        } else {
            queue.async(execute: body)
        }
    }
}

/// Who wrote a forwarded message first (`forwarded_from` in the message payload, docs/protocol.md).
///
/// Both clients keep it on the local row, so a forwarded copy carries its attribution to every
/// device, and a copy of a copy keeps naming the **first** author rather than the last forwarder.
/// The name is the forwarder's own roster label: a receiver that knows the account shows its own.
nonisolated struct TaoForwardOrigin: Codable, Hashable {
    var accountID: String
    var displayName: String

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case displayName = "display_name"
    }
}

/// Where a message was written when that was not this messenger (`origin` in the message payload,
/// docs/protocol.md): `surface` is a short token (`browser`, `web`, …) and `label` an optional human
/// description such as "Chrome · macOS". Both members are optional here, so an origin a sender got
/// slightly wrong costs only its caption, never the whole message (which would then render as raw
/// JSON). The caption itself is `TaoUIMessageOrigin` (TaoUI.swift).
nonisolated struct TaoMessageOrigin: Codable, Hashable {
    var surface: String?
    var label: String?
}

/// Delegated self-sync (docs/protocol.md "Delegated Self-Sync"): an account may let one bot post the
/// account's own side of their chat. The broker marks such an envelope with the unsigned, attested
/// `delegated_by`, and a delegate may write **only** into the account's chat with itself.
nonisolated enum TaoDelegatedSelfSync {
    /// The one wire scope there is.
    static let scope = "self-sync"

    /// The `sync_recipient_account_id` of any payload kind (message, stream, edit, reaction).
    private struct SyncRecipientProbe: Decodable {
        var syncRecipientAccountID: String?

        enum CodingKeys: String, CodingKey {
            case syncRecipientAccountID = "sync_recipient_account_id"
        }
    }

    /// The payload kinds a delegate may write: a message and the updates of its own messages. Never
    /// the account's settings, a tombstone, a read receipt or anything else.
    static let allowedKinds: Set<String> = [
        "tao-silence-message", "tao-silence-stream", "tao-silence-edit", "tao-silence-reaction",
    ]

    /// Whether a decrypted envelope may be ingested at all. An envelope without `delegated_by` is
    /// not affected. One with it counts as a self-sync copy only when (docs/client.md "Delegated
    /// Self-Sync"):
    /// - it is a same-account envelope outside any shared chat (no `chat_id`),
    /// - its payload is a v1 message, stream, edit or reaction,
    /// - its plaintext names the delegate itself as the sync recipient,
    /// - and the delegate is one this account granted, as this device keeps the list (`delegates`,
    ///   the account settings' `self_sync_delegate:` entries) — not the broker's word.
    /// Anything else is a delegate writing somewhere it was never allowed to (or a broker making one
    /// up), and the caller acknowledges and drops it.
    static func accepts(
        _ envelope: MessageEnvelopePayload, plaintext: Data, ownAccountID: String, delegates: Set<String>
    ) -> Bool {
        guard let delegate = envelope.delegatedBy else { return true }
        guard !delegate.isEmpty,
              delegates.contains(delegate),
              envelope.senderAccountID == ownAccountID,
              envelope.recipientAccountID == ownAccountID,
              envelope.chatID?.isEmpty ?? true,
              let probe = try? JSONDecoder().decode(SyncRecipientProbe.self, from: plaintext) else {
            return false
        }
        let kind = TaoPlaintextProbe(plaintext)
        guard kind.chat?.isEmpty ?? true, let v1Kind = kind.v1Kind, allowedKinds.contains(v1Kind) else { return false }
        return probe.syncRecipientAccountID == delegate
    }
}

nonisolated struct DelegationGrantRequestPayload: Encodable {
    var scope: String
}

nonisolated struct DelegationPayload: Codable {
    var delegateAccountID: String
    var scope: String?
    var createdAt: Int?

    enum CodingKeys: String, CodingKey {
        case delegateAccountID = "delegate_account_id"
        case scope
        case createdAt = "created_at"
    }
}

nonisolated struct DelegationsResponsePayload: Codable {
    var delegations: [DelegationPayload]
}

/// A response whose body does not matter: any JSON object, or no body at all (`204 No Content`,
/// which `TaoServerClient.request` maps to this type).
nonisolated struct TaoEmptyResponse: Decodable {}

// Message `sent_at` is milliseconds since epoch. Whole-second resolution used to let a reply tie with
// — or, after truncation to the start of the second, precede — the message it answered, so a chat
// sorted by `sent_at` showed them out of order. The threshold tolerates messages stamped by older
// builds (whole seconds): those were signed over the seconds value and can't be re-stamped, so any
// value below 1e11 is read as seconds, consistently with brokers and the other clients.
nonisolated let taoSentAtMillisThreshold = 100_000_000_000

nonisolated func taoTimestampMillis(_ value: Int) -> Int {
    value < taoSentAtMillisThreshold ? value * 1000 : value
}

nonisolated func taoSentAtDate(_ sentAt: Int) -> Date {
    Date(timeIntervalSince1970: Double(taoTimestampMillis(sentAt)) / 1000.0)
}

nonisolated struct MessageEnvelopePayload: Codable {
    var messageID: String
    var senderAccountID: String
    var senderDeviceID: String
    var recipientAccountID: String
    var sentAt: Int
    var nonce: String
    var ciphertext: String
    var envelopeSignature: String
    var pushBehavior: String? = nil
    var pushImageURL: String? = nil
    // Broker-attested transport order. It is metadata, not part of the sender signature.
    var serverSequence: Int? = nil
    // Broker-attested and unsigned like `serverSequence`: the bot that posted this self-sync copy on
    // the account's behalf (`TaoDelegatedSelfSync`). The broker drops it from anything a client sends.
    var delegatedBy: String? = nil
    // Broker-attested and unsigned too: "we" on a copy of a message in We, the server's shared chat
    // (`TaoWe`); absent on a direct message. The broker drops it from anything a client sends.
    var chatID: String? = nil
    // The unsigned deletion keys a client sends and the broker never echoes (`TaoMessageDeletion`):
    // set by `TaoAccount.messageEnvelope` from the plaintext.
    var clientMessageID: String? = nil
    var targetClientMessageID: String? = nil
    var threadRootID: String? = nil
    /// `file_ids` (schema 27): the `blob.file_id`s of the payload's attachments, set by
    /// `TaoAccount.messageEnvelope`; unsigned, never echoed.
    var fileIDs: [String]? = nil
    /// `supersede` (schema 31): "location" on a live location's update, so the broker keeps only the
    /// newest of a share; set by `TaoAccount.messageEnvelope`, unsigned, never echoed.
    var supersede: String? = nil
    /// docs/protocol.md "Envelope v2": "v2" on every envelope sent; nil on a stored v1 envelope from
    /// before the flag day, which is read and never sent. Signed through the canon's first line.
    var version: String? = nil

    enum CodingKeys: String, CodingKey {
        case version
        case messageID = "message_id"
        case senderAccountID = "sender_account_id"
        case senderDeviceID = "sender_device_id"
        case recipientAccountID = "recipient_account_id"
        case sentAt = "sent_at"
        case nonce
        case ciphertext
        case envelopeSignature = "envelope_signature"
        case pushBehavior = "push_behavior"
        case pushImageURL = "push_image_url"
        case serverSequence = "server_sequence"
        case delegatedBy = "delegated_by"
        case chatID = "chat_id"
        case clientMessageID = "client_message_id"
        case targetClientMessageID = "target_client_message_id"
        case threadRootID = "thread_root_id"
        case fileIDs = "file_ids"
        case supersede
    }
}

/// docs/protocol.md "Messages", `file_ids`: 1 to 32 ids of exactly 32 lowercase hex digits, those of
/// the payload's attachments' `blob.file_id` — every part's, in order, for a file in `blob.parts`
/// ("Big files in parts") — in order and without repeats; nil when there are none.
nonisolated enum TaoEnvelopeFileIDs {
    static let limit = 32

    static func of(_ plaintext: Data) -> [String]? {
        struct Part: Decodable { var file_id: String? }
        struct Blob: Decodable { var file_id: String?; var parts: [Part]? }
        struct Attachment: Decodable { var blob: Blob? }
        struct Payload: Decodable { var attachments: [Attachment]? }
        guard plaintext.first == UInt8(ascii: "{"),
              let attachments = (try? JSONDecoder().decode(Payload.self, from: plaintext))?.attachments else { return nil }
        var ids: [String] = []
        for blob in attachments.compactMap(\.blob) {
            let named = blob.parts.flatMap { $0.isEmpty ? nil : $0.map(\.file_id) } ?? [blob.file_id]
            for id in named.compactMap({ $0 }) where isFileID(id) && !ids.contains(id) {
                ids.append(id)
            }
        }
        return ids.isEmpty ? nil : Array(ids.prefix(limit))
    }

    static func isFileID(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

nonisolated enum JSON {
    static func data<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}

nonisolated enum PBKDF2 {
    static func sha256(password: Data, salt: Data, iterations: Int, keyByteCount: Int) -> Data {
        var derived = Data()
        var blockIndex: UInt32 = 1

        while derived.count < keyByteCount {
            var block = salt
            block.append(contentsOf: [
                UInt8((blockIndex >> 24) & 0xff),
                UInt8((blockIndex >> 16) & 0xff),
                UInt8((blockIndex >> 8) & 0xff),
                UInt8(blockIndex & 0xff),
            ])

            var u = Data(HMAC<SHA256>.authenticationCode(for: block, using: SymmetricKey(data: password)))
            var t = u

            if iterations > 1 {
                for _ in 1..<iterations {
                    u = Data(HMAC<SHA256>.authenticationCode(for: u, using: SymmetricKey(data: password)))
                    for index in t.indices {
                        t[index] ^= u[index]
                    }
                }
            }

            derived.append(t)
            blockIndex += 1
        }

        return derived.prefix(keyByteCount)
    }
}

nonisolated func canonicalKeyBundle(_ payload: AccountRegistrationPayload) -> String {
    [
        "tao-silence:key-bundle:v1",
        "signing-public-key:\(payload.signingPublicKey)",
        "encryption-public-key:\(payload.encryptionPublicKey)",
        "display-name:\(payload.displayName ?? "")",
    ].joined(separator: "\n")
}

nonisolated func canonicalKeyBundleV2(signingPublicKey: String, encryptionPublicKey: String, issuedAt: Int) -> String {
    [
        "tao-silence:key-bundle:v2",
        "signing-public-key:\(signingPublicKey)",
        "encryption-public-key:\(encryptionPublicKey)",
        "issued-at:\(issuedAt)",
    ].joined(separator: "\n")
}

/// docs/client.md "Key pinning and the safety code", step 1: what a client checks about the keys a
/// payload carries for an account before it stores them.
/// docs/protocol.md "Key rotation and device keys": one record of an account's `key_chain`, signed by
/// the signing key it replaces and by the new one.
nonisolated struct TaoKeyRotationRecord: Codable, Hashable, Sendable {
    var generation: Int
    var previousSigningPublicKey: String
    var signingPublicKey: String
    var encryptionPublicKey: String
    var issuedAt: Int
    var previousSignature: String
    var signature: String

    enum CodingKeys: String, CodingKey {
        case generation
        case previousSigningPublicKey = "previous_signing_public_key"
        case signingPublicKey = "signing_public_key"
        case encryptionPublicKey = "encryption_public_key"
        case issuedAt = "issued_at"
        case previousSignature = "previous_signature"
        case signature
    }
}

/// A device's certificate (`PUT /v1/devices/{id}/key`, `POST /v1/devices`, `GET /v1/devices`): v1 —
/// its X25519 key certified by the account — or, with `version` 2 (docs/protocol.md "Device request
/// keys"), its package key and request key, signed by the account and by the request key.
/// `publicKey` is the package key either way: a v2 certificate the broker gives out carries it as
/// `public_key` too, and decoding falls back to `package_public_key`.
nonisolated struct TaoDeviceKeyPayload: Codable, Hashable, Sendable {
    var publicKey: String
    var signature: String
    var version: Int? = nil
    var requestPublicKey: String? = nil
    var packagePublicKey: String? = nil
    var keyGeneration: Int? = nil
    var issuedAt: Int? = nil
    var requestSignature: String? = nil

    var isV2: Bool { version == 2 }

    enum CodingKeys: String, CodingKey {
        case publicKey = "public_key"
        case signature
        case version
        case requestPublicKey = "request_public_key"
        case packagePublicKey = "package_public_key"
        case keyGeneration = "key_generation"
        case issuedAt = "issued_at"
        case requestSignature = "request_signature"
    }

    init(
        publicKey: String, signature: String, version: Int? = nil, requestPublicKey: String? = nil,
        packagePublicKey: String? = nil, keyGeneration: Int? = nil, issuedAt: Int? = nil, requestSignature: String? = nil
    ) {
        self.publicKey = publicKey
        self.signature = signature
        self.version = version
        self.requestPublicKey = requestPublicKey
        self.packagePublicKey = packagePublicKey
        self.keyGeneration = keyGeneration
        self.issuedAt = issuedAt
        self.requestSignature = requestSignature
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        signature = try container.decode(String.self, forKey: .signature)
        version = try container.decodeIfPresent(Int.self, forKey: .version)
        requestPublicKey = try container.decodeIfPresent(String.self, forKey: .requestPublicKey)
        packagePublicKey = try container.decodeIfPresent(String.self, forKey: .packagePublicKey)
        keyGeneration = try container.decodeIfPresent(Int.self, forKey: .keyGeneration)
        issuedAt = try container.decodeIfPresent(Int.self, forKey: .issuedAt)
        requestSignature = try container.decodeIfPresent(String.self, forKey: .requestSignature)
        publicKey = try container.decodeIfPresent(String.self, forKey: .publicKey) ?? packagePublicKey ?? ""
    }

    /// v1 sends `{"public_key", "signature"}`; v2 its own fields, without the `public_key` alias.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        guard isV2 else {
            try container.encode(publicKey, forKey: .publicKey)
            try container.encode(signature, forKey: .signature)
            return
        }
        try container.encode(2, forKey: .version)
        try container.encodeIfPresent(requestPublicKey, forKey: .requestPublicKey)
        try container.encode(packagePublicKey ?? publicKey, forKey: .packagePublicKey)
        try container.encodeIfPresent(keyGeneration, forKey: .keyGeneration)
        try container.encodeIfPresent(issuedAt, forKey: .issuedAt)
        try container.encode(signature, forKey: .signature)
        try container.encodeIfPresent(requestSignature, forKey: .requestSignature)
    }
}

nonisolated struct TaoDeviceKeyUpdatePayload: Codable, Sendable {
    var deviceKey: TaoDeviceKeyPayload
    enum CodingKeys: String, CodingKey { case deviceKey = "device_key" }
}

/// `GET /v1/devices/{device_id}/key-package`.
nonisolated struct TaoKeyPackagePayload: Codable, Hashable, Sendable {
    var keyGeneration: Int
    var package: String
    var keyChain: [TaoKeyRotationRecord]

    enum CodingKeys: String, CodingKey {
        case keyGeneration = "key_generation"
        case package
        case keyChain = "key_chain"
    }
}

/// The key chains this process has seen, by account id (docs/client.md "Key rotation"): what the
/// envelope check and the pin read when a caller has no chain at hand. Only chains that hold for
/// their account are kept, so nothing in it is the broker's word alone. Public data, kept in memory:
/// after a launch a contact whose stored key does not name its account is looked up again
/// (`needsLookup`), which brings its chain back.
nonisolated final class TaoKeyChains: Sendable {
    private let chains = OSAllocatedUnfairLock<[String: [TaoKeyRotationRecord]]>(initialState: [:])
    /// docs/client.md "Retired keys": `learned_at` by `markKey`, as far as this process read or set it.
    private let marks = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])
    /// Accounts for which a second chain was offered (`ChainReplacement.conflict`) since the last
    /// `drainConflicts`.
    private let conflicts = OSAllocatedUnfairLock<[String]>(initialState: [])

    private let clock: TaoRequestClock
    /// Where the `learned_at` marks persist: the space's settings the notification extension shares.
    /// Without any (a hermetic launch, a test) they are held in memory only.
    private let learnedStore: TaoScopedDefaults
    static let learnedKey = "taos.key-chain-learned-at"

    init(clock: TaoRequestClock, learnedStore: TaoScopedDefaults) {
        self.clock = clock
        self.learnedStore = learnedStore
    }

    /// Keeps `chain` for `accountID` when it holds for its own last key and continues the one held
    /// (docs/protocol.md "Retired keys": `chain_replacement` is `replace`); an empty one changes
    /// nothing. A chain that holds but is no continuation (`conflict`) leaves the held one and is
    /// noted for `drainConflicts`. Every record of the chain held afterwards gets its `learned_at`
    /// mark, when it has none, at `now`.
    @discardableResult
    func register(
        _ accountID: String, _ chain: [TaoKeyRotationRecord]?, now: Int? = nil
    ) -> TaoKeyRotation.ChainReplacement {
        guard let chain, let last = chain.last,
              TaoKeyRotation.chainProblem(accountID: accountID, chain: chain, signingPublicKey: last.signingPublicKey, encryptionPublicKey: nil) == nil
        else { return .keep }
        let (outcome, held) = chains.withLock { known -> (TaoKeyRotation.ChainReplacement, [TaoKeyRotationRecord]) in
            let outcome = TaoKeyRotation.chainReplacement(held: known[accountID] ?? [], offered: chain)
            if outcome == .replace { known[accountID] = chain }
            return (outcome, known[accountID] ?? [])
        }
        if outcome == .conflict {
            conflicts.withLock { $0.append(accountID) }
            setAside.withLock { $0[accountID] = chain }
        }
        for record in held { _ = learnedAt(accountID: accountID, record: record, now: now) }
        return outcome
    }

    /// The last chain offered for `accountID` that was no continuation of the held one: what a pin
    /// holds aside with the changed key, and what accepting that key takes (`acceptSetAside`).
    private let setAside = OSAllocatedUnfairLock<[String: [TaoKeyRotationRecord]]>(initialState: [:])

    func setAsideChain(for accountID: String) -> [TaoKeyRotationRecord]? {
        setAside.withLock { $0[accountID] }
    }

    /// The person accepted `signingPublicKey` for `accountID` (docs/client.md "Retired keys",
    /// Chains): a chain set aside that ends at it replaces the held one.
    func acceptSetAside(_ accountID: String, signingPublicKey: String?) {
        guard let signingPublicKey,
              let aside = setAside.withLock({ $0[accountID] }), aside.last?.signingPublicKey == signingPublicKey
        else { return }
        replace(accountID, aside)
        setAside.withLock { $0[accountID] = nil }
    }

    /// Takes `chain` for `accountID` whatever was held: the person accepted a changed key that came
    /// with it (docs/client.md "Retired keys", Chains). It must hold, as for `register`.
    func replace(_ accountID: String, _ chain: [TaoKeyRotationRecord], now: Int? = nil) {
        guard let last = chain.last,
              TaoKeyRotation.chainProblem(accountID: accountID, chain: chain, signingPublicKey: last.signingPublicKey, encryptionPublicKey: nil) == nil
        else { return }
        chains.withLock { $0[accountID] = chain }
        for record in chain { _ = learnedAt(accountID: accountID, record: record, now: now) }
    }

    /// The accounts offered a second chain since the last call (each once), for an Activity line.
    func drainConflicts() -> [String] {
        conflicts.withLock { pending in
            var seen = Set<String>()
            let drained = pending.filter { seen.insert($0).inserted }
            pending.removeAll()
            return drained
        }
    }

    private func markKey(_ accountID: String, _ record: TaoKeyRotationRecord) -> String {
        "\(accountID) \(record.generation) \(record.signingPublicKey)"
    }

    /// When this device first learned of `record` of `accountID`'s chain (Unix ms); a record without a
    /// mark gets `now`, kept from then on.
    func learnedAt(
        accountID: String, record: TaoKeyRotationRecord, now: Int? = nil
    ) -> Int {
        let key = markKey(accountID, record)
        if let known = marks.withLock({ $0[key] }) { return known }
        var stored = learnedStore.dictionary(forKey: Self.learnedKey) as? [String: Int] ?? [:]
        if let persisted = stored[key] {
            marks.withLock { $0[key] = persisted }
            return persisted
        }
        let learned = now ?? clock.sentAtNow()
        let mark = marks.withLock { known -> Int in
            if let raced = known[key] { return raced }
            known[key] = learned
            return learned
        }
        stored[key] = mark
        learnedStore.set(stored, forKey: Self.learnedKey)
        return mark
    }

    /// The corrected clock of the space these chains belong to.
    func now() -> Int { clock.sentAtNow() }

    func chain(for accountID: String) -> [TaoKeyRotationRecord] {
        chains.withLock { $0[accountID] } ?? []
    }

    /// Whether `signingKey` cannot be checked for `accountID` without asking the broker: it does not
    /// hash to the id and no chain here names it.
    func needsLookup(accountID: String, signingKey: String) -> Bool {
        guard TaoEnvelopeVerification.accountID(forSigningPublicKey: signingKey) != accountID else { return false }
        let chain = chain(for: accountID)
        guard let last = chain.last else { return true }
        return !TaoKeyRotation.signingKeys(chain: chain, current: last.signingPublicKey).contains { $0.key == signingKey }
    }

    func reset() {
        chains.withLock { $0 = [:] }
        marks.withLock { $0 = [:] }
        conflicts.withLock { $0 = [] }
        setAside.withLock { $0 = [:] }
    }

    /// Leaving the account (or a wipe): the marks go with the chains, here and in the settings.
    func forgetAll() {
        reset()
        learnedStore.removeObject(forKey: Self.learnedKey)
    }
}

/// A broker answer that carries accounts' key chains: `TaoServerClient` registers them as it decodes.
/// A conformance to it is `nonisolated`: `TaoSignedRequests.perform` finds it with `as?`, which quietly
/// answers nil for a conformance that belongs to the main actor (the default of an extension here).
nonisolated protocol TaoCarriesKeyChains {
    func registerKeyChains(in chains: TaoKeyChains)
}

nonisolated extension AccountPublicPayload: TaoCarriesKeyChains {
    func registerKeyChains(in chains: TaoKeyChains) { chains.register(accountID, keyChain) }
}

nonisolated extension RosterResponsePayload: TaoCarriesKeyChains {
    func registerKeyChains(in chains: TaoKeyChains) { for contact in contacts { chains.register(contact.accountID, contact.keyChain) } }
}

nonisolated extension ContactBundleResponsePayload: TaoCarriesKeyChains {
    func registerKeyChains(in chains: TaoKeyChains) { for contact in contacts { chains.register(contact.accountID, contact.keyChain) } }
}

nonisolated extension TaoWeChatPayload: TaoCarriesKeyChains {
    func registerKeyChains(in chains: TaoKeyChains) { for member in members { chains.register(member.accountID, member.keyChain) } }
}

/// docs/protocol.md "Key rotation and device keys", docs/client.md "Key rotation": the chain, the
/// retired keys and the envelopes they still verify, device key certificates, the packages, and the
/// two steps a device takes — reissuing the keys and taking a package. Pure; the shared vectors
/// (`key_rotation`) run against it in `TaoKeyRotationTests`.
nonisolated enum TaoKeyRotation {
    static let packageInfo = Data("tao-silence:key-package:v1".utf8)

    static func canonical(accountID: String, record: TaoKeyRotationRecord) -> String {
        "tao-silence:key-rotation:v1\naccount-id:\(accountID)\ngeneration:\(record.generation)\nprevious-signing-public-key:\(record.previousSigningPublicKey)\nsigning-public-key:\(record.signingPublicKey)\nencryption-public-key:\(record.encryptionPublicKey)\nissued-at:\(record.issuedAt)"
    }

    static func canonicalDeviceKey(accountID: String, deviceID: String, publicKey: String) -> String {
        "tao-silence:device-key:v1\naccount-id:\(accountID)\ndevice-id:\(deviceID)\npublic-key:\(publicKey)"
    }

    /// docs/protocol.md "Device request keys": the canon of a device certificate v2.
    static func canonicalDeviceKeyV2(
        accountID: String, deviceID: String, requestPublicKey: String, packagePublicKey: String,
        keyGeneration: Int, issuedAt: Int
    ) -> String {
        [
            "tao-silence:device-key:v2",
            "account-id:\(accountID)",
            "device-id:\(deviceID)",
            "request-public-key:\(requestPublicKey)",
            "package-public-key:\(packagePublicKey)",
            "key-generation:\(keyGeneration)",
            "issued-at:\(issuedAt)",
        ].joined(separator: "\n")
    }

    /// Whether `key` is a certificate v2 the account made for `deviceID` with `signingKey` at
    /// `keyGeneration`, and its request key agrees: both keys 32 bytes, `issued_at` positive, both
    /// signatures over the canon of its own fields.
    static func deviceKeyV2Verifies(
        accountID: String, deviceID: String, key: TaoDeviceKeyPayload, signingKey: String, keyGeneration: Int
    ) -> Bool {
        guard key.isV2, key.keyGeneration == keyGeneration, let issuedAt = key.issuedAt, issuedAt > 0,
              let requestKey = key.requestPublicKey, let packageKey = key.packagePublicKey,
              let requestSignature = key.requestSignature,
              (try? Data(base64URL: packageKey))?.count == 32 else { return false }
        let canon = canonicalDeviceKeyV2(
            accountID: accountID, deviceID: deviceID, requestPublicKey: requestKey, packagePublicKey: packageKey,
            keyGeneration: keyGeneration, issuedAt: issuedAt
        )
        return verifies(signingKey, canon, key.signature) && verifies(requestKey, canon, requestSignature)
    }

    static func verifies(_ publicKey: String, _ message: String, _ signature: String) -> Bool {
        guard let keyData = try? Data(base64URL: publicKey), keyData.count == 32,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let signatureData = try? Data(base64URL: signature), !signatureData.isEmpty else { return false }
        return key.isValidSignature(signatureData, for: Data(message.utf8))
    }

    /// Why `chain` does not hold for `accountID` and these keys, or nil when it does. An empty chain
    /// holds when the signing key hashes to the id; `encryptionPublicKey` nil skips its comparison.
    static func chainProblem(
        accountID: String, chain: [TaoKeyRotationRecord], signingPublicKey: String, encryptionPublicKey: String?
    ) -> String? {
        guard let first = chain.first else {
            return TaoEnvelopeVerification.accountID(forSigningPublicKey: signingPublicKey) == accountID
                ? nil : "the signing key is not the one the account id names"
        }
        guard TaoEnvelopeVerification.accountID(forSigningPublicKey: first.previousSigningPublicKey) == accountID else {
            return "the key chain does not start at the key the account id names"
        }
        var previousKey = first.previousSigningPublicKey
        var previousIssuedAt = 0
        for (index, record) in chain.enumerated() {
            guard record.generation == index + 1 else { return "the key chain's generations are out of order" }
            guard record.previousSigningPublicKey == previousKey else {
                return "a record of the key chain does not follow the one before it"
            }
            guard record.issuedAt > previousIssuedAt else { return "the key chain's records are not in time order" }
            let canon = canonical(accountID: accountID, record: record)
            guard verifies(record.previousSigningPublicKey, canon, record.previousSignature) else {
                return "a record of the key chain is not signed by the key it replaces"
            }
            guard verifies(record.signingPublicKey, canon, record.signature) else {
                return "a record of the key chain is not signed by its new key"
            }
            previousKey = record.signingPublicKey
            previousIssuedAt = record.issuedAt
        }
        let last = chain[chain.count - 1]
        guard last.signingPublicKey == signingPublicKey else { return "the key chain does not end at the signing key offered" }
        if let encryptionPublicKey, last.encryptionPublicKey != encryptionPublicKey {
            return "the key chain does not end at the encryption key offered"
        }
        return nil
    }

    /// Every signing key of a chain, oldest first, with when it was retired; the current one's is nil.
    static func signingKeys(chain: [TaoKeyRotationRecord], current: String) -> [(key: String, retiredAt: Int?)] {
        guard let first = chain.first else { return [(current, nil)] }
        var keys: [(key: String, retiredAt: Int?)] = [(first.previousSigningPublicKey, first.issuedAt)]
        for (index, record) in chain.enumerated() {
            keys.append((record.signingPublicKey, index + 1 < chain.count ? chain[index + 1].issuedAt : nil))
        }
        return keys
    }

    /// docs/client.md "Message authenticity" with the signer's chain: it holds for the signer and its
    /// current key, and the signature verifies under that key or a retired one sent before retirement.
    static func envelopeVerifies(
        _ envelope: MessageEnvelopePayload, signerAccountID: String, signingPublicKey: String, chain: [TaoKeyRotationRecord]
    ) -> Bool {
        guard chainProblem(accountID: signerAccountID, chain: chain, signingPublicKey: signingPublicKey, encryptionPublicKey: nil) == nil
        else { return false }
        let canon = canonicalMessage(envelope)
        let sentAtMs = taoTimestampMillis(envelope.sentAt)
        return signingKeys(chain: chain, current: signingPublicKey).reversed().contains { key, retiredAt in
            (retiredAt.map { sentAtMs <= taoTimestampMillis($0) } ?? true) && verifies(key, canon, envelope.envelopeSignature)
        }
    }

    /// `envelopeVerifies` for a signer whose `pinnedKey` may be older than the chain's last key (the
    /// pin catches up at the next roster sync): the pinned key must be one of the chain's.
    static func envelopeVerifies(
        _ envelope: MessageEnvelopePayload, signerAccountID: String, pinnedKey: String, chain: [TaoKeyRotationRecord]
    ) -> Bool {
        guard let last = chain.last?.signingPublicKey,
              signingKeys(chain: chain, current: last).contains(where: { $0.key == pinnedKey }) else { return false }
        return envelopeVerifies(envelope, signerAccountID: signerAccountID, signingPublicKey: last, chain: chain)
    }

    static func deviceKeyVerifies(accountID: String, deviceID: String, key: TaoDeviceKeyPayload, signingKeys: [String]) -> Bool {
        guard let data = try? Data(base64URL: key.publicKey), data.count == 32 else { return false }
        let canon = canonicalDeviceKey(accountID: accountID, deviceID: deviceID, publicKey: key.publicKey)
        return signingKeys.contains { verifies($0, canon, key.signature) }
    }

    static func packageAAD(accountID: String, deviceID: String, generation: Int) -> Data {
        Data("tao-silence:key-package:v1\naccount-id:\(accountID)\ndevice-id:\(deviceID)\nkey-generation:\(generation)".utf8)
    }

    private static func packageKey(
        _ secret: SharedSecret, ephemeral: Data, device: Data
    ) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: packageInfo + ephemeral + device, outputByteCount: 32)
    }

    /// `plaintext` sealed to one device's key; `ephemeral` and `nonce` are for the shared vectors.
    static func sealPackage(
        devicePublicKey: String, accountID: String, deviceID: String, generation: Int, plaintext: Data,
        ephemeral: Curve25519.KeyAgreement.PrivateKey = .init(), nonce: Data = .secureRandom(count: 12)
    ) throws -> String {
        let deviceKeyData = try Data(base64URL: devicePublicKey)
        let device = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: deviceKeyData)
        let ephemeralPublic = ephemeral.publicKey.rawRepresentation
        let key = packageKey(try ephemeral.sharedSecretFromKeyAgreement(with: device), ephemeral: ephemeralPublic, device: deviceKeyData)
        let sealed = try ChaChaPoly.seal(
            plaintext, using: key, nonce: ChaChaPoly.Nonce(data: nonce),
            authenticating: packageAAD(accountID: accountID, deviceID: deviceID, generation: generation)
        )
        let wrapper = [
            "ciphertext": (sealed.ciphertext + sealed.tag).base64URLString(),
            "ephemeral_public_key": ephemeralPublic.base64URLString(),
            "nonce": nonce.base64URLString(),
        ]
        return try JSON.data(wrapper).base64URLString()
    }

    /// The plaintext of a package sealed to `deviceKey` for this account, device and generation.
    static func openPackage(
        deviceKey: Curve25519.KeyAgreement.PrivateKey, package: String, accountID: String, deviceID: String, generation: Int
    ) throws -> Data {
        guard let wrapper = try JSONSerialization.jsonObject(with: Data(base64URL: package)) as? [String: String],
              let ephemeralText = wrapper["ephemeral_public_key"], let nonceText = wrapper["nonce"],
              let sealedText = wrapper["ciphertext"] else { throw TaoClientError.keysLeftOut }
        let ephemeralData = try Data(base64URL: ephemeralText)
        let ephemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephemeralData)
        let key = packageKey(
            try deviceKey.sharedSecretFromKeyAgreement(with: ephemeral),
            ephemeral: ephemeralData, device: deviceKey.publicKey.rawRepresentation
        )
        let combined = try Data(base64URL: sealedText)
        guard combined.count > 16 else { throw TaoClientError.keysLeftOut }
        let box = try ChaChaPoly.SealedBox(
            nonce: ChaChaPoly.Nonce(data: try Data(base64URL: nonceText)), ciphertext: combined.dropLast(16), tag: combined.suffix(16)
        )
        return try ChaChaPoly.open(box, using: key, authenticating: packageAAD(accountID: accountID, deviceID: deviceID, generation: generation))
    }

    private struct PackageContent: Codable {
        var version: Int
        var accountID: String
        var keyGeneration: Int
        var signingPrivateKey: String
        var encryptionPrivateKey: String
        var previousEncryptionPrivateKeys: [String]
        /// docs/protocol.md "Late devices"; nil from a client that did not say.
        var packagedDevices: [TaoPackagedDevice]?

        enum CodingKeys: String, CodingKey {
            case version
            case accountID = "account_id"
            case keyGeneration = "key_generation"
            case signingPrivateKey = "signing_private_key"
            case encryptionPrivateKey = "encryption_private_key"
            case previousEncryptionPrivateKeys = "previous_encryption_private_keys"
            case packagedDevices = "packaged_devices"
        }
    }

    /// At most this many devices are named inside a package, which the broker takes up to 16 KiB.
    static let packagedDevicesMax = 40

    /// The account's other devices a rotation from `ownDeviceID` has to account for, each with the key
    /// its package goes to; nil when it is left out. docs/protocol.md "Retired keys": a certificate
    /// counts only under the current signing key — v2 at the current generation ("Device request keys"),
    /// and v1 too (its devices certify again at every start and after taking a package). "Late devices":
    /// one that has not taken the last keys yet has no such certificate; it gets a package when the
    /// broker still holds the last one for it and `account` knows, from the rotation itself, that it was
    /// sealed to the very key listed. A retired key alone certifies nothing.
    static func packageKeys(
        _ account: TaoAccount, devices: TaoDevicesPayload, ownDeviceID: String
    ) -> [(device: TaoDeviceEntry, packageKey: String?)] {
        devices.devices.filter { $0.deviceID != ownDeviceID && $0.wipe == nil }.map { device in
            guard let key = device.deviceKey else { return (device, nil) }
            let packageKey = key.packagePublicKey ?? key.publicKey
            let certified = key.isV2
                ? deviceKeyV2Verifies(
                    accountID: account.accountID, deviceID: device.deviceID, key: key,
                    signingKey: account.signingPublicKey, keyGeneration: account.keyGeneration)
                : deviceKeyVerifies(
                    accountID: account.accountID, deviceID: device.deviceID, key: key,
                    signingKeys: [account.signingPublicKey])
            let late = device.keyPackageWaiting == true && account.packagedDevices.contains(
                TaoPackagedDevice(deviceID: device.deviceID, packagePublicKey: packageKey))
            return (device, certified || late ? packageKey : nil)
        }
    }

    struct Outcome {
        var account: TaoAccount
        /// The body of `POST /v1/accounts/me/keys/rotate`.
        var body: Data
        /// The devices left out: no device key, or one this device cannot trust (`packageKeys`).
        var leftOut: [String]
    }

    /// docs/client.md "Key rotation", reissuing: new keys, the record signed by the current key and
    /// the new one, the new bundle, a package for every other active device that is not being erased
    /// and whose key it can trust. Store `account` only once the broker took `body`.
    static func rotate(
        _ account: TaoAccount, devices: TaoDevicesPayload, ownDeviceID: String,
        now: Date = Date(), fresh: TaoAccount = .generate()
    ) throws -> Outcome {
        let chain = devices.keyChain ?? []
        if let problem = chainProblem(
            accountID: account.accountID, chain: chain,
            signingPublicKey: account.signingPublicKey, encryptionPublicKey: account.encryptionPublicKey
        ) {
            throw TaoClientError.keyRotation("this account's own key chain does not hold: \(problem)")
        }
        let issuedAt = max(Int(now.timeIntervalSince1970 * 1000), (chain.last?.issuedAt ?? 0) + 1)
        let generation = account.keyGeneration + 1
        var record = TaoKeyRotationRecord(
            generation: generation, previousSigningPublicKey: account.signingPublicKey,
            signingPublicKey: fresh.signingPublicKey, encryptionPublicKey: fresh.encryptionPublicKey,
            issuedAt: issuedAt, previousSignature: "", signature: ""
        )
        let canon = canonical(accountID: account.accountID, record: record)
        record.previousSignature = try account.sign(canon)
        record.signature = try fresh.sign(canon)
        let bundle = try fresh.keyBundle(issuedAt: issuedAt)
        let previous = account.previousEncryptionKeys + [try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: account.encryptionPrivateKeyData)]
        let recipients = packageKeys(account, devices: devices, ownDeviceID: ownDeviceID)
        let packaged = recipients.compactMap { entry in
            entry.packageKey.map { TaoPackagedDevice(deviceID: entry.device.deviceID, packagePublicKey: $0) }
        }
        let leftOut = recipients.filter { $0.packageKey == nil }.map(\.device.deviceID)
        let plaintext = try JSON.data(PackageContent(
            version: 1, accountID: account.accountID, keyGeneration: generation,
            signingPrivateKey: fresh.signingPrivateKeyData.base64URLString(),
            encryptionPrivateKey: fresh.encryptionPrivateKeyData.base64URLString(),
            previousEncryptionPrivateKeys: previous.map { $0.rawRepresentation.base64URLString() },
            packagedDevices: Array(packaged.prefix(packagedDevicesMax))
        ))
        let packages = try packaged.map { device in
            [
                "device_id": device.deviceID,
                "package": try sealPackage(
                    devicePublicKey: device.packagePublicKey, accountID: account.accountID, deviceID: device.deviceID,
                    generation: generation, plaintext: plaintext
                ),
            ]
        }
        // docs/protocol.md "Key rotation and device keys": every other active device that is not
        // being erased is either in `packages` or named in `leave_out`; the broker refuses a
        // rotation that skips one silently.
        struct Body: Encodable {
            var rotation: TaoKeyRotationRecord
            var keyBundle: TaoKeyBundlePayload
            var packages: [[String: String]]
            var leaveOut: [String]
            /// docs/protocol.md "Device request keys": this device's certificate under the new keys.
            var deviceKey: TaoDeviceKeyPayload?
            enum CodingKeys: String, CodingKey {
                case rotation, keyBundle = "key_bundle", packages, leaveOut = "leave_out", deviceKey = "device_key"
            }
        }
        let rotated = TaoAccount(
            signingKey: try Curve25519.Signing.PrivateKey(rawRepresentation: fresh.signingPrivateKeyData),
            encryptionKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: fresh.encryptionPrivateKeyData),
            accountID: account.accountID, keyGeneration: generation,
            previousEncryptionKeys: previous, deviceKey: account.deviceKey, requestKey: account.requestKey,
            packagedDevices: packaged
        )
        let ownCertificate = rotated.requestKey != nil && rotated.deviceKey != nil
            ? try rotated.deviceKeyCertificateV2(deviceID: ownDeviceID, issuedAt: issuedAt) : nil
        return Outcome(
            account: rotated,
            body: try JSON.data(Body(
                rotation: record, keyBundle: bundle, packages: packages, leaveOut: leftOut, deviceKey: ownCertificate
            )),
            leftOut: leftOut
        )
    }

    /// The identity a package hands `account` on `deviceID`, checked as the protocol says;
    /// `keysLeftOut` when it does not check.
    static func install(_ account: TaoAccount, response: TaoKeyPackagePayload, deviceID: String) throws -> TaoAccount {
        guard let deviceKey = account.deviceKey,
              response.keyGeneration == response.keyChain.count, response.keyGeneration > account.keyGeneration
        else { throw TaoClientError.keysLeftOut }
        guard let opened = try? openPackage(
            deviceKey: deviceKey, package: response.package, accountID: account.accountID,
            deviceID: deviceID, generation: response.keyGeneration
        ), let content = try? JSONDecoder().decode(PackageContent.self, from: opened) else { throw TaoClientError.keysLeftOut }
        guard content.version == 1, content.accountID == account.accountID, content.keyGeneration == response.keyGeneration
        else { throw TaoClientError.keysLeftOut }
        let signing = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64URL: content.signingPrivateKey))
        let encryption = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64URL: content.encryptionPrivateKey))
        let signingPublic = signing.publicKey.rawRepresentation.base64URLString()
        guard chainProblem(
            accountID: account.accountID, chain: response.keyChain, signingPublicKey: signingPublic,
            encryptionPublicKey: encryption.publicKey.rawRepresentation.base64URLString()
        ) == nil, signingKeys(chain: response.keyChain, current: signingPublic).contains(where: { $0.key == account.signingPublicKey })
        else { throw TaoClientError.keysLeftOut }
        var previous = try content.previousEncryptionPrivateKeys.map {
            try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64URL: $0))
        }
        let own = account.previousEncryptionKeys + [try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: account.encryptionPrivateKeyData)]
        for key in own where !previous.contains(where: { $0.rawRepresentation == key.rawRepresentation }) {
            previous.append(key)
        }
        return TaoAccount(
            signingKey: signing, encryptionKey: encryption, accountID: account.accountID,
            keyGeneration: response.keyGeneration, previousEncryptionKeys: previous, deviceKey: deviceKey,
            requestKey: account.requestKey, packagedDevices: content.packagedDevices ?? []
        )
    }
}

// MARK: - Replacing a key chain (docs/protocol.md "Signed orders", rule 3.3)

nonisolated extension TaoKeyRotation {
    /// The one rule for replacing a key chain a device holds: `offered` is `held`, or `held` with
    /// records added at the end — at least as long, its first `held.count` records equal, field for
    /// field. `key_rotated` and the signed orders use it; so do the chains of rule 3.3.
    static func chainExtends(held: [TaoKeyRotationRecord], offered: [TaoKeyRotationRecord]) -> Bool {
        offered.count >= held.count && zip(held, offered).allSatisfy { $0 == $1 }
    }

    /// docs/protocol.md "Retired keys": what a device holding `held` for an account does with another
    /// chain that holds for it.
    enum ChainReplacement: String, Equatable, Sendable {
        /// The same chain, or a shorter one `held` continues (a stale answer): nothing changes.
        case keep
        /// `held` with records added at the end: take it.
        case replace
        /// Two chains for one account (the same length with other records, or a fork earlier): keep
        /// `held` and treat the offered one as a changed key.
        case conflict = "conflict"
    }

    /// `chain_replacement(held, offered)`: replace only by a continuation (`chainExtends`).
    static func chainReplacement(held: [TaoKeyRotationRecord], offered: [TaoKeyRotationRecord]) -> ChainReplacement {
        if chainExtends(held: held, offered: offered) { return offered.count > held.count ? .replace : .keep }
        return chainExtends(held: offered, offered: held) ? .keep : .conflict
    }

    /// docs/protocol.md "Retired keys": a client takes an envelope from the inbox under a retired key
    /// only while it learned of the rotation that retired it less than this long ago (7 days, ms).
    static let retiredKeyClientWindowMs = 604_800_000

    /// The verdict on an envelope's signing key (docs/client.md "Retired keys").
    enum EnvelopeKeyVerdict: String, Equatable, Sendable {
        /// The signer's current key signed it.
        case current
        /// A retired key signed it before its retirement, and it comes from a stored page or the
        /// device learned of the retiring record less than 7 days ago: taken.
        case retired
        /// The same, from the inbox, the live socket, a push or a call's invite, learned of longer
        /// ago: failed.
        case retiredWindowClosed = "retired_window_closed"
        /// Anything else: failed.
        case invalid
    }

    /// `envelope_key_verdict`: whether `chain` holds for the signer and its current
    /// `signingPublicKey`, and which of its keys signed the envelope. A retired key counts when the
    /// envelope's `sent_at` is not later than the `issued_at` of the record that retired it and —
    /// unless `fromHistory` — `now` minus `learnedAt(record)` (nil: learned now) is under 7 days.
    static func envelopeKeyVerdict(
        _ envelope: MessageEnvelopePayload, signerAccountID: String, signingPublicKey: String,
        chain: [TaoKeyRotationRecord], fromHistory: Bool, now: Int, learnedAt: (TaoKeyRotationRecord) -> Int?
    ) -> EnvelopeKeyVerdict {
        guard chainProblem(accountID: signerAccountID, chain: chain, signingPublicKey: signingPublicKey, encryptionPublicKey: nil) == nil
        else { return .invalid }
        let canon = canonicalMessage(envelope)
        if verifies(signingPublicKey, canon, envelope.envelopeSignature) { return .current }
        let sentAtMs = taoTimestampMillis(envelope.sentAt)
        for record in chain.reversed()
        where sentAtMs <= taoTimestampMillis(record.issuedAt)
            && verifies(record.previousSigningPublicKey, canon, envelope.envelopeSignature) {
            if fromHistory { return .retired }
            return now - (learnedAt(record) ?? now) < retiredKeyClientWindowMs ? .retired : .retiredWindowClosed
        }
        return .invalid
    }

    /// Whether `chain` goes past `keyGeneration` and its key at that generation is
    /// `signingPublicKey`: the device's own key, from which the newer ones follow.
    static func passesThrough(_ chain: [TaoKeyRotationRecord], keyGeneration: Int, signingPublicKey: String) -> Bool {
        guard keyGeneration >= 0, chain.count > keyGeneration else { return false }
        return keyGeneration == 0
            ? chain[0].previousSigningPublicKey == signingPublicKey
            : chain[keyGeneration - 1].signingPublicKey == signingPublicKey
    }
}

// MARK: - Signed orders (docs/protocol.md "Signed orders", docs/client.md "Signed orders")

/// A wipe order: `tao-silence:device-wipe:v1`, signed by the account or by the server admin.
nonisolated struct TaoWipeOrder: Codable, Equatable, Sendable {
    var accountID: String
    var deviceID: String
    var orderedBy: String
    var signerAccountID: String
    var orderedAt: Int
    var signature: String

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case deviceID = "device_id"
        case orderedBy = "ordered_by"
        case signerAccountID = "signer_account_id"
        case orderedAt = "ordered_at"
        case signature
    }
}

/// A deletion statement: `tao-silence:account-delete:v1`, signed by the account or by the server admin.
nonisolated struct TaoDeletionStatement: Codable, Equatable, Sendable {
    var accountID: String
    var deletedBy: String
    var signerAccountID: String
    var issuedAt: Int
    var signature: String

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case deletedBy = "deleted_by"
        case signerAccountID = "signer_account_id"
        case issuedAt = "issued_at"
        case signature
    }
}

/// What the broker puts beside an order: the key that signed and that account's chain then.
nonisolated struct TaoOrderSigner: Codable, Equatable, Sendable {
    var accountID: String
    var signingPublicKey: String
    var keyChain: [TaoKeyRotationRecord]

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case signingPublicKey = "signing_public_key"
        case keyChain = "key_chain"
    }

    init(accountID: String, signingPublicKey: String, keyChain: [TaoKeyRotationRecord]) {
        self.accountID = accountID
        self.signingPublicKey = signingPublicKey
        self.keyChain = keyChain
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accountID = try container.decode(String.self, forKey: .accountID)
        signingPublicKey = try container.decode(String.self, forKey: .signingPublicKey)
        keyChain = try container.decodeIfPresent([TaoKeyRotationRecord].self, forKey: .keyChain) ?? []
    }
}

/// `403 device_wiped`: who the broker says ordered it, and the order with its signer once there is one.
nonisolated struct TaoWipeRefusal: Equatable, Sendable {
    var by: String
    var order: TaoWipeOrder? = nil
    var signer: TaoOrderSigner? = nil
}

/// `410 account deleted`: the statement with its signer, once there is one.
nonisolated struct TaoDeletionProof: Equatable, Sendable {
    var statement: TaoDeletionStatement? = nil
    var signer: TaoOrderSigner? = nil

    /// The statement and signer a `410` body carries; empty for anything else.
    static func parse(_ body: Data) -> TaoDeletionProof {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return TaoDeletionProof() }
        return TaoDeletionProof(statement: TaoSignedOrders.decode(object["statement"]),
                                signer: TaoSignedOrders.decode(object["signer"]))
    }
}

/// `401 key_rotated`: the account's generation and, from a broker with `signed-orders`, its chain.
nonisolated struct TaoKeyRotatedRefusal: Equatable, Sendable {
    var generation: Int
    var keyChain: [TaoKeyRotationRecord]? = nil
}

/// docs/protocol.md "Signed orders": a device erases itself, or leaves a deleted account, only on an
/// order signed by its own account or by the server admin it pinned. Pure; the shared vectors
/// (`signed_orders`) run against it in `TaoSignedOrdersTests`, as against `tao-core` `orders` and
/// `tao_bot.orders`.
nonisolated enum TaoSignedOrders {
    static let capability = "signed-orders"
    /// While an unconfirmed order stands, the device asks again once a day.
    static let recheckInterval: TimeInterval = 86_400
    /// Why an order was not followed: the device's own log, never shown.
    static let log = Logger(subsystem: "TaoS", category: "signed-orders")
    static let wipeCanon = "tao-silence:device-wipe:v1"
    static let deleteCanon = "tao-silence:account-delete:v1"
    static let orderedBy: Set<String> = ["account", "admin"]

    /// What the device holds that an order is checked against: its own account, device and key
    /// (`keyGeneration` and `heldChain`, its own chain up to that generation, `[]` when it does not
    /// know it), and the server admin it pinned with the admin's chain as far as it knows it.
    struct Holder: Equatable, Sendable {
        var accountID: String
        var deviceID: String
        var signingPublicKey: String
        var keyGeneration: Int
        var heldChain: [TaoKeyRotationRecord] = []
        var pinnedAdmin: String? = nil
        var adminHeldChain: [TaoKeyRotationRecord] = []
    }

    static func canonical(_ order: TaoWipeOrder) -> String {
        "\(wipeCanon)\naccount-id:\(order.accountID)\ndevice-id:\(order.deviceID)\nordered-by:\(order.orderedBy)\nsigner-account-id:\(order.signerAccountID)\nordered-at:\(order.orderedAt)"
    }

    static func canonical(_ statement: TaoDeletionStatement) -> String {
        "\(deleteCanon)\naccount-id:\(statement.accountID)\ndeleted-by:\(statement.deletedBy)\nsigner-account-id:\(statement.signerAccountID)\nissued-at:\(statement.issuedAt)"
    }

    /// A JSON value (from `JSONSerialization`) decoded as `T`; nil when absent or malformed.
    static func decode<T: Decodable>(_ value: Any?) -> T? {
        guard let value, !(value is NSNull), JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// The wipe order of `deviceID` of `accountID`, signed by `account` (`account` for its own device,
    /// `admin` when it is the server admin signing its order).
    static func wipeOrder(account: TaoAccount, accountID: String, deviceID: String, orderedBy: String, orderedAt: Int) throws -> TaoWipeOrder {
        var order = TaoWipeOrder(accountID: accountID, deviceID: deviceID, orderedBy: orderedBy,
                                 signerAccountID: account.accountID, orderedAt: orderedAt, signature: "")
        order.signature = try account.sign(canonical(order))
        return order
    }

    /// The deletion statement of `accountID`, signed by `account`.
    static func deletionStatement(account: TaoAccount, accountID: String, deletedBy: String, issuedAt: Int) throws -> TaoDeletionStatement {
        var statement = TaoDeletionStatement(accountID: accountID, deletedBy: deletedBy,
                                             signerAccountID: account.accountID, issuedAt: issuedAt, signature: "")
        statement.signature = try account.sign(canonical(statement))
        return statement
    }

    private struct OrderBody: Encodable { var order: TaoWipeOrder }
    private struct StatementBody: Encodable { var statement: TaoDeletionStatement }

    static func body(order: TaoWipeOrder) throws -> Data { try JSONEncoder().encode(OrderBody(order: order)) }
    static func body(statement: TaoDeletionStatement) throws -> Data { try JSONEncoder().encode(StatementBody(statement: statement)) }

    /// Now, in milliseconds: the time a new order or statement names.
    static var nowMillis: Int { Int(Date().timeIntervalSince1970 * 1000) }

    /// Why the wipe order does not let this device erase itself, or nil when it does.
    static func wipeOrderProblem(_ order: TaoWipeOrder?, signer: TaoOrderSigner?, holder: Holder) -> String? {
        guard let order else { return "there is no order" }
        guard order.accountID == holder.accountID else { return "the order names another account" }
        guard order.deviceID == holder.deviceID else { return "the order names another device" }
        guard orderedBy.contains(order.orderedBy) else { return "the order's ordered_by is unknown" }
        return signerProblem(by: order.orderedBy, signer: signer, signerAccountID: order.signerAccountID,
                             canon: canonical(order), signature: order.signature, holder: holder)
    }

    /// Why the deletion statement does not let this device leave the account, or nil when it does.
    static func deletionStatementProblem(_ statement: TaoDeletionStatement?, signer: TaoOrderSigner?, holder: Holder) -> String? {
        guard let statement else { return "there is no statement" }
        guard statement.accountID == holder.accountID else { return "the statement names another account" }
        guard orderedBy.contains(statement.deletedBy) else { return "the statement's deleted_by is unknown" }
        return signerProblem(by: statement.deletedBy, signer: signer, signerAccountID: statement.signerAccountID,
                             canon: canonical(statement), signature: statement.signature, holder: holder)
    }

    private static func signerProblem(
        by: String, signer: TaoOrderSigner?, signerAccountID: String, canon: String, signature: String, holder: Holder
    ) -> String? {
        guard let signer else { return "the order has no signer" }
        guard signer.accountID == signerAccountID else { return "the signer is not the one the order names" }
        guard TaoKeyRotation.chainProblem(accountID: signer.accountID, chain: signer.keyChain,
                                          signingPublicKey: signer.signingPublicKey, encryptionPublicKey: nil) == nil else {
            return "the signer's key chain does not hold"
        }
        guard TaoKeyRotation.verifies(signer.signingPublicKey, canon, signature) else {
            return "the order's signature does not verify"
        }
        if by == "account" {
            guard signer.accountID == holder.accountID else { return "an account order signed by another account" }
            if signer.signingPublicKey == holder.signingPublicKey { return nil }
            guard TaoKeyRotation.passesThrough(signer.keyChain, keyGeneration: holder.keyGeneration,
                                               signingPublicKey: holder.signingPublicKey) else {
                return "the signer's key chain does not go on from this device's key"
            }
            guard TaoKeyRotation.chainExtends(held: holder.heldChain, offered: signer.keyChain) else {
                return "the signer's key chain does not extend the one this device holds"
            }
            return nil
        }
        guard let pinned = holder.pinnedAdmin else { return "this device has no pinned server admin" }
        guard signer.accountID == pinned else { return "an admin order not signed by the pinned server admin" }
        guard TaoKeyRotation.chainExtends(held: holder.adminHeldChain, offered: signer.keyChain) else {
            return "the admin's key chain does not extend the one this device holds"
        }
        return nil
    }

    /// Whether a `401 key_rotated`'s `key_chain` proves a rotation past what the device holds: it holds
    /// for the account (ending at its own last key), goes on from the device's own key past its
    /// generation, and extends the held chain.
    static func keyRotatedProven(
        accountID: String, signingPublicKey: String, keyGeneration: Int,
        heldChain: [TaoKeyRotationRecord], keyChain: [TaoKeyRotationRecord]
    ) -> Bool {
        guard let last = keyChain.last,
              TaoKeyRotation.passesThrough(keyChain, keyGeneration: keyGeneration, signingPublicKey: signingPublicKey),
              TaoKeyRotation.chainProblem(accountID: accountID, chain: keyChain, signingPublicKey: last.signingPublicKey,
                                          encryptionPublicKey: nil) == nil else { return false }
        return TaoKeyRotation.chainExtends(held: heldChain, offered: keyChain)
    }

    /// The chain a device holds for its own account: the first `keyGeneration` records of the chain
    /// known here when they end at its key, else `[]` (unknown; `passesThrough` then decides).
    static func heldChain(known: [TaoKeyRotationRecord], keyGeneration: Int, signingPublicKey: String) -> [TaoKeyRotationRecord] {
        guard keyGeneration > 0, known.count >= keyGeneration,
              known[keyGeneration - 1].signingPublicKey == signingPublicKey else { return [] }
        return Array(known.prefix(keyGeneration))
    }

    /// The holder of `account` on `deviceID`, with the chains its space knows.
    static func holder(account: TaoAccount, deviceID: String, pinnedAdmin: String?, chains: TaoKeyChains) -> Holder {
        Holder(
            accountID: account.accountID, deviceID: deviceID, signingPublicKey: account.signingPublicKey,
            keyGeneration: account.keyGeneration,
            heldChain: heldChain(known: chains.chain(for: account.accountID), keyGeneration: account.keyGeneration,
                                 signingPublicKey: account.signingPublicKey),
            pinnedAdmin: pinnedAdmin?.nilIfEmpty,
            adminHeldChain: pinnedAdmin.map { chains.chain(for: $0) } ?? []
        )
    }

    /// The iOS notification extension's check of a wipe push, which carries the order and only the
    /// signer's key (no chain): an account order signed by the key this device holds, or an admin
    /// order signed by a key that names the pinned admin (an admin that never reissued its keys).
    static func pushOrderProblem(_ order: TaoWipeOrder?, signingPublicKey: String?, holder: Holder) -> String? {
        guard let order, let signingPublicKey else { return "the push carries no order" }
        // The key this device holds needs no chain: it is the account's by the device's own word.
        if order.orderedBy == "account", order.signerAccountID == holder.accountID,
           signingPublicKey == holder.signingPublicKey {
            guard order.accountID == holder.accountID else { return "the order names another account" }
            guard order.deviceID == holder.deviceID else { return "the order names another device" }
            return TaoKeyRotation.verifies(signingPublicKey, canonical(order), order.signature)
                ? nil : "the order's signature does not verify"
        }
        let signer = TaoOrderSigner(accountID: order.signerAccountID, signingPublicKey: signingPublicKey, keyChain: [])
        return wipeOrderProblem(order, signer: signer, holder: holder)
    }
}

nonisolated enum TaoKeyBundleVerification {
    enum Outcome: Equatable, Sendable {
        /// The signing key names the account and the bundle verifies under it: the encryption key is
        /// the account's own.
        case verified
        /// The signing key names the account; there is no bundle to bind the encryption key (an
        /// account from before the bundle existed, or an older broker).
        case unbound
        /// Nobody's keys: the signing key names another account, or the bundle is malformed or does
        /// not verify.
        case failed(String)
    }

    static let keyNamesAnotherAccount = "the signing key is not the one the account id names"
    static let bundleMalformed = "the key bundle is malformed"
    static let bundleDoesNotVerify = "the key bundle does not verify under the signing key"

    static let chainDoesNotHold = "the key chain does not hold for the keys offered"

    static func check(
        accountID: String, signingPublicKey: String, encryptionPublicKey: String, bundle: TaoKeyBundlePayload?,
        keyChain: [TaoKeyRotationRecord] = []
    ) -> Outcome {
        // docs/client.md "Key rotation": an account that reissued its keys is named by its chain.
        if !keyChain.isEmpty {
            guard TaoKeyRotation.chainProblem(
                accountID: accountID, chain: keyChain, signingPublicKey: signingPublicKey, encryptionPublicKey: encryptionPublicKey
            ) == nil else { return .failed(chainDoesNotHold) }
        } else if TaoEnvelopeVerification.accountID(forSigningPublicKey: signingPublicKey) != accountID {
            return .failed(keyNamesAnotherAccount)
        }
        guard let bundle else { return .unbound }
        guard bundle.version == TaoKeyBundlePayload.currentVersion, bundle.issuedAt > 0, !bundle.signature.isEmpty else {
            return .failed(bundleMalformed)
        }
        let canon = canonicalKeyBundleV2(
            signingPublicKey: signingPublicKey, encryptionPublicKey: encryptionPublicKey, issuedAt: bundle.issuedAt
        )
        guard let keyData = try? Data(base64URL: signingPublicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let signature = try? Data(base64URL: bundle.signature),
              key.isValidSignature(signature, for: Data(canon.utf8)) else {
            return .failed(bundleDoesNotVerify)
        }
        return .verified
    }
}

/// docs/client.md "Key pinning and the safety code", step 2: what a client does with the keys a
/// payload offers for a contact, given what it pinned before. Pure, so every client's one write of
/// a contact can ask it and the tests can too.
nonisolated enum TaoKeyPinning {
    /// docs/protocol.md "Key bundle v2": a broker that lists it keeps every account's bundle, so a
    /// first sight without one is held (`Decision.unsigned`).
    static let bundleCapability = "key-bundle-v2"

    /// Keys the broker offered that differ from the pinned ones, held aside with when they came.
    nonisolated struct Pending: Codable, Hashable, Sendable {
        var signingPublicKey: String?
        var encryptionPublicKey: String
        var keyBundle: TaoKeyBundlePayload?
        var seenAt: Date
        /// docs/client.md "Key pinning and the safety code", step 2: the first keys of an account
        /// with no signed bundle, on a broker that lists `key-bundle-v2`. They are stored with the
        /// contact (the signing key names the account, so receiving works) but nobody vouched for
        /// the encryption key: sending waits as for any held key.
        var unsigned: Bool? = nil

        enum CodingKeys: String, CodingKey {
            case signingPublicKey = "signing_public_key"
            case encryptionPublicKey = "encryption_public_key"
            case keyBundle = "key_bundle"
            case seenAt = "seen_at"
            case unsigned
        }

        var isUnsigned: Bool { unsigned == true }
    }

    /// What is pinned for a contact: the signing key may be missing from a snapshot written before
    /// contacts kept it.
    nonisolated struct Pinned: Hashable, Sendable {
        var signingPublicKey: String?
        var encryptionPublicKey: String
        var keyBundle: TaoKeyBundlePayload?
        /// Stored with an unsigned hold (`Pending.unsigned`): such keys are no pin.
        var unsigned: Bool = false
    }

    /// What a payload offers: a signing key nobody sent (an IAM, a demo contact) is nil, and then
    /// only the encryption key can be compared. `keyChain` is the account's chain (docs/client.md
    /// "Key rotation"); empty for one that never reissued its keys.
    nonisolated struct Offered: Hashable, Sendable {
        var accountID: String
        var signingPublicKey: String?
        var encryptionPublicKey: String
        var keyBundle: TaoKeyBundlePayload?
        /// nil: the chain this process has seen for the account (`TaoKeyChains`).
        var keyChain: [TaoKeyRotationRecord]? = nil
    }

    enum Decision: Equatable, Sendable {
        /// Store these: the first keys, the same keys (with a bundle not held before), or a rotation
        /// the account signed — a newer bundle, or a chain through the pinned signing key.
        case apply(signingPublicKey: String?, encryptionPublicKey: String, keyBundle: TaoKeyBundlePayload?)
        /// Keep the pinned keys, hold these aside and tell the person.
        case hold(Pending)
        /// No pin yet and no signed bundle on a broker that lists `key-bundle-v2`: store the keys
        /// with an unsigned hold (`Pending.unsigned`) — receiving works, sending waits.
        case unsigned(signingPublicKey: String, encryptionPublicKey: String)
        /// Nobody's keys: store nothing of them; the reason is for the Activity log.
        case refuse(String)
    }

    /// `bundleRequired`: the broker lists `key-bundle-v2`, so an account's first keys must come with
    /// a bundle that verifies (or a chain); without one they are stored with an unsigned hold.
    static func decide(pinned: Pinned?, offered: Offered, chains: TaoKeyChains, bundleRequired: Bool = false, now: Date = Date()) -> Decision {
        let keyChain = offered.keyChain ?? chains.chain(for: offered.accountID)
        // docs/protocol.md "Retired keys": a second chain for the account (no continuation of the
        // held one, `TaoKeyChains` set it aside) that names the offered key is a changed key — held
        // aside with the blocking notice, like any other, until the person compares or accepts.
        if offered.keyChain == nil, let pinned, !pinned.unsigned, let signing = offered.signingPublicKey,
           keyChain.last?.signingPublicKey != signing,
           let aside = chains.setAsideChain(for: offered.accountID), aside.last?.signingPublicKey == signing,
           TaoKeyRotation.chainProblem(accountID: offered.accountID, chain: aside, signingPublicKey: signing,
                                       encryptionPublicKey: offered.encryptionPublicKey) == nil {
            if pinned.signingPublicKey == signing, pinned.encryptionPublicKey == offered.encryptionPublicKey {
                return .apply(signingPublicKey: signing, encryptionPublicKey: offered.encryptionPublicKey, keyBundle: pinned.keyBundle)
            }
            return .hold(Pending(
                signingPublicKey: signing, encryptionPublicKey: offered.encryptionPublicKey,
                keyBundle: offered.keyBundle, seenAt: now
            ))
        }
        var bundleVerified = false
        var unbound = false
        if let signing = offered.signingPublicKey {
            switch TaoKeyBundleVerification.check(
                accountID: offered.accountID, signingPublicKey: signing,
                encryptionPublicKey: offered.encryptionPublicKey, bundle: offered.keyBundle,
                keyChain: keyChain
            ) {
            case .failed(let reason): return .refuse(reason)
            case .verified: bundleVerified = true
            case .unbound: unbound = true
            }
        }
        let signing = offered.signingPublicKey ?? pinned?.signingPublicKey
        // Keys stored with an unsigned hold were never pinned: they are decided as first keys again.
        guard let pinned, !pinned.unsigned else {
            // docs/client.md "Key pinning and the safety code", step 2: on a broker with
            // `key-bundle-v2` a first sight's encryption key must be bound by a bundle or a chain;
            // otherwise the broker alone could hand out its own X25519 key for the account.
            // An unsigned hold stays until a bound offer (or the person) ends it, whatever the
            // broker lists at this moment.
            if bundleRequired || pinned?.unsigned == true, unbound, keyChain.isEmpty,
               let offeredSigning = offered.signingPublicKey {
                return .unsigned(signingPublicKey: offeredSigning, encryptionPublicKey: offered.encryptionPublicKey)
            }
            return .apply(signingPublicKey: signing, encryptionPublicKey: offered.encryptionPublicKey,
                          keyBundle: bundleVerified ? offered.keyBundle : nil)
        }
        // docs/client.md "Key rotation": another signing key, along a chain that holds (checked
        // above) and runs through the pinned one, is a rotation the account signed: taken silently,
        // with its encryption key. Any other new signing key waits for the person.
        if let offeredSigning = offered.signingPublicKey, let pinnedSigning = pinned.signingPublicKey,
           offeredSigning != pinnedSigning {
            let chainKeys = TaoKeyRotation.signingKeys(chain: keyChain, current: offeredSigning).map(\.key)
            if !keyChain.isEmpty, chainKeys.contains(pinnedSigning) {
                return .apply(signingPublicKey: offeredSigning, encryptionPublicKey: offered.encryptionPublicKey,
                              keyBundle: bundleVerified ? offered.keyBundle : nil)
            }
            return .hold(Pending(
                signingPublicKey: offeredSigning, encryptionPublicKey: offered.encryptionPublicKey,
                keyBundle: offered.keyBundle, seenAt: now
            ))
        }
        if pinned.encryptionPublicKey == offered.encryptionPublicKey {
            // The same keys; a verified bundle that is newer than the one held is worth keeping.
            let bundle = bundleVerified && (pinned.keyBundle?.issuedAt ?? 0) < (offered.keyBundle?.issuedAt ?? 0)
                ? offered.keyBundle : pinned.keyBundle
            return .apply(signingPublicKey: signing, encryptionPublicKey: offered.encryptionPublicKey, keyBundle: bundle)
        }
        // Another encryption key. Signed by the account itself and newer than what is pinned, it is
        // a rotation; anything else waits for the person.
        if bundleVerified, let bundle = offered.keyBundle, (pinned.keyBundle?.issuedAt ?? 0) < bundle.issuedAt {
            return .apply(signingPublicKey: signing, encryptionPublicKey: offered.encryptionPublicKey, keyBundle: bundle)
        }
        return .hold(Pending(
            signingPublicKey: offered.signingPublicKey, encryptionPublicKey: offered.encryptionPublicKey,
            keyBundle: offered.keyBundle, seenAt: now
        ))
    }

    /// `taos://safety-code/{own account id}/{contact account id}/{60 digits}`: the QR of Contact Info.
    static func link(ownAccountID: String, contactAccountID: String, digits: String) -> String {
        "taos://safety-code/\(ownAccountID)/\(contactAccountID)/\(digits)"
    }
}

/// docs/protocol.md "Safety code": the 60 digits two people compare, the same from either side.
nonisolated enum TaoSafetyCode {
    /// nil when a key is not 32 bytes of base64url.
    static func digits(
        signingA: String, encryptionA: String, signingB: String, encryptionB: String
    ) -> String? {
        func blob(_ signing: String, _ encryption: String) -> Data? {
            guard let signing = try? Data(base64URL: signing), signing.count == 32,
                  let encryption = try? Data(base64URL: encryption), encryption.count == 32 else { return nil }
            return signing + encryption
        }
        guard let a = blob(signingA, encryptionA), let b = blob(signingB, encryptionB) else { return nil }
        let ordered = a.lexicographicallyPrecedes(b) ? a + b : b + a
        let digest = Array(SHA512.hash(data: ordered))
        return (0..<12).map { group in
            let value = digest[5 * group..<5 * group + 5].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            return String(format: "%05llu", value % 100_000)
        }.joined()
    }

    /// The 60 digits as three lines of four groups of five.
    static func formatted(_ digits: String) -> String {
        let groups = stride(from: 0, to: digits.count, by: 5).map { start -> String in
            let from = digits.index(digits.startIndex, offsetBy: start)
            let to = digits.index(from, offsetBy: min(5, digits.count - start))
            return String(digits[from..<to])
        }
        return stride(from: 0, to: groups.count, by: 4)
            .map { groups[$0..<min($0 + 4, groups.count)].joined(separator: " ") }
            .joined(separator: "\n")
    }
}

/// The canon of `envelope` up to and including its nonce line (docs/protocol.md "Envelope v2"): what
/// a v2 envelope's ciphertext is bound to as AAD. Its first line names the version — v1 for a stored
/// envelope without one.
nonisolated func taoEnvelopeHeader(_ envelope: MessageEnvelopePayload) -> String {
    var lines = [
        "tao-silence:message:\(envelope.version ?? "v1")",
        "message-id:\(envelope.messageID)",
        "sender-account-id:\(envelope.senderAccountID)",
        "sender-device-id:\(envelope.senderDeviceID)",
        "recipient-account-id:\(envelope.recipientAccountID)",
    ]
    // v2 signs the chat (empty for a direct message, "we" for We); a stored v1 envelope has no such
    // line, its chat_id was the broker's.
    if envelope.version != nil { lines.append("chat-id:\(envelope.chatID ?? "")") }
    lines += ["sent-at:\(envelope.sentAt)", "nonce:\(envelope.nonce)"]
    return lines.joined(separator: "\n")
}

/// What `envelope_signature` signs (docs/protocol.md "Messages"): `tao-silence:message:v2` for a v2
/// envelope, the v1 canon for a stored one. `TaoEnvelopeVerification` refuses any other version
/// before it gets here.
nonisolated func canonicalMessage(_ envelope: MessageEnvelopePayload) -> String {
    taoEnvelopeHeader(envelope) + "\nciphertext:\(envelope.ciphertext)"
}

/// docs/client.md "Retired keys", "The outbox is signed again": an envelope of this account that
/// does not verify under its current signing key (sealed before the keys changed, or a refused send
/// tried again after taking a package) gets a new `envelope_signature` before it goes — the same
/// envelope, the same `message_id`. Applied where every send goes out, so direct, self-sync, Saved
/// Messages, We and group copies all pass through it.
nonisolated enum TaoOutboxResign {
    /// The paths whose body is an envelope (`/v1/messages`, `/v1/saved-messages`) or a batch of
    /// copies (`/v1/we/messages`, `/v1/groups/{id}/messages`).
    static func carriesEnvelope(_ path: String) -> Bool { path == "/v1/messages" || path == "/v1/saved-messages" }
    static func carriesCopies(_ path: String) -> Bool {
        path == "/v1/we/messages" || (path.hasPrefix("/v1/groups/") && path.hasSuffix("/messages"))
    }

    /// `envelope`, signed again with `account`'s current key when it is this account's and does not
    /// verify under it; nil when nothing changes.
    static func resigned(_ envelope: MessageEnvelopePayload, account: TaoAccount) -> MessageEnvelopePayload? {
        guard envelope.senderAccountID == account.accountID, envelope.delegatedBy == nil,
              !TaoKeyRotation.verifies(account.signingPublicKey, canonicalMessage(envelope), envelope.envelopeSignature)
        else { return nil }
        var signed = envelope
        guard let signature = try? account.sign(canonicalMessage(envelope)) else { return nil }
        signed.envelopeSignature = signature
        return signed
    }

    /// The request body for `path`, its envelopes signed again where needed; `body` itself, byte
    /// for byte, when none was.
    static func body(_ body: Data, path: String, account: TaoAccount) -> Data {
        if carriesEnvelope(path) {
            guard let envelope = try? JSONDecoder().decode(MessageEnvelopePayload.self, from: body),
                  let signed = resigned(envelope, account: account),
                  let data = try? JSON.data(signed) else { return body }
            return data
        }
        if carriesCopies(path) {
            guard var request = try? JSONDecoder().decode(TaoWeSendRequestPayload.self, from: body) else { return body }
            var changed = false
            for index in request.copies.indices {
                if let signed = resigned(request.copies[index], account: account) {
                    request.copies[index] = signed
                    changed = true
                }
            }
            guard changed, let data = try? JSON.data(request) else { return body }
            return data
        }
        return body
    }
}

/// docs/protocol.md "Envelope v2": the version every envelope is sealed with, its key's HKDF info
/// (followed by epk and rpk), the padding; and what a stored v1 envelope opens with.
nonisolated enum TaoEnvelopeV2 {
    static let version = "v2"
    static let keyInfo = Data("tao-silence:message:v2".utf8)
    static let legacyKeyInfo = Data("tao-silence-message-v1".utf8)

    /// Whether this client can read an envelope of `version` at all: v2, or a stored v1 (nil).
    static func isKnown(_ version: String?) -> Bool {
        version == nil || version == Self.version
    }

    /// How long a `length`-byte plaintext is once padded: the smallest of 256, 1024 and 4096 bytes
    /// that holds it and the 0x80 marker, past that the next multiple of 4096.
    static func paddedLength(_ length: Int) -> Int {
        let need = length + 1
        for bucket in [256, 1024, 4096] where need <= bucket { return bucket }
        return (need + 4095) / 4096 * 4096
    }

    /// `plaintext` || 0x80 || 0x00.. to `paddedLength`.
    static func pad(_ plaintext: Data) -> Data {
        var padded = Data(capacity: paddedLength(plaintext.count))
        padded.append(plaintext)
        padded.append(0x80)
        padded.append(Data(count: paddedLength(plaintext.count) - plaintext.count - 1))
        return padded
    }

    /// `padded` without its trailing zeros and its 0x80 marker; nil without a marker.
    static func unpad(_ padded: Data) -> Data? {
        guard let last = padded.lastIndex(where: { $0 != 0 }), padded[last] == 0x80 else { return nil }
        return Data(padded[padded.startIndex..<last])
    }

    /// The `ciphertext` field of the v2 `envelope` (version, ids, `sent_at` and `nonce` already set):
    /// `plaintext` padded and sealed for the recipient's key with `ephemeralKey`, bound to the
    /// envelope's header as AAD. Sign the envelope after. The shared vectors pass their own
    /// ephemeral key; everything else a new one.
    static func sealCiphertext(
        _ envelope: MessageEnvelopePayload,
        recipientEncryptionPublicKey: String,
        plaintext: Data,
        ephemeralKey: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey()
    ) throws -> String {
        guard envelope.version == version else { throw TaoClientError.invalidCiphertext }
        let recipientKeyData = try Data(base64URL: recipientEncryptionPublicKey)
        let recipientPublicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipientKeyData)
        let ephemeralPublicKey = ephemeralKey.publicKey.rawRepresentation
        let sharedSecret = try ephemeralKey.sharedSecretFromKeyAgreement(with: recipientPublicKey)
        let messageKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data(),
            sharedInfo: keyInfo + ephemeralPublicKey + recipientPublicKey.rawRepresentation,
            outputByteCount: 32
        )
        let sealed = try ChaChaPoly.seal(
            pad(plaintext),
            using: messageKey,
            nonce: try ChaChaPoly.Nonce(data: Data(base64URL: envelope.nonce)),
            authenticating: Data(taoEnvelopeHeader(envelope).utf8)
        )
        let wrapper = MessageCiphertextPayload(
            ephemeralPublicKey: ephemeralPublicKey.base64URLString(),
            ciphertext: (sealed.ciphertext + sealed.tag).base64URLString()
        )
        return try JSON.data(wrapper).base64URLString()
    }
}

/// Who signed an envelope (docs/client.md "Message authenticity"). Sealing an envelope needs only
/// the recipient's public key, so the Ed25519 signature over `canonicalMessage` is all that ties an
/// envelope to its sender; the broker checks it when it accepts a message, and the client checks it
/// again with the signer's key from its own roster or the account lookup — so a broker that is wrong
/// or hostile cannot put words in a contact's mouth. The key must name the signer: an account id is
/// the base62 SHA-256 of its signing key, so a key the broker hands out for an account is checked
/// against that id before anything is verified under it.
nonisolated enum TaoEnvelopeVerification {
    enum Policy: Sendable {
        /// An envelope that fails is taken all the same, and said: a status line, an Activity log
        /// entry and one toast per sender. How the check shipped (2026-11-09), so a slip in the canon
        /// on one client would have shown up as warnings, not as lost messages.
        case warn
        /// An envelope that fails is said the same way, acknowledged and dropped: never shown, never
        /// stored. One whose signer's key nobody has is left in the inbox for a later poll and
        /// skipped in history.
        case drop
    }

    /// Drop since 2026-11-10 (docs/client.md "Message authenticity"); warn was the first day.
    static let policy: Policy = .drop

    enum Outcome: Equatable, Sendable {
        /// The envelope is its signer's.
        case verified
        /// Nobody's envelope: the signature does not verify under the signer's key, or the key is not
        /// the one the signer's account id names.
        case failed(String)
        /// The signer's key is not known here (yet): nothing could be checked.
        case unknownKey
    }

    enum Disposition: Equatable, Sendable {
        /// Taken like any envelope.
        case take
        /// Acknowledged, so the inbox moves on, and dropped.
        case dropAcked
        /// Left in the inbox for the next poll: the signer's key could not be had this time.
        case retryLater
    }

    /// What a policy (`policy` unless told otherwise) makes of an outcome: under `.warn` everything is
    /// taken (the model says what failed); under `.drop` a failed envelope goes and one whose key is
    /// unknown waits.
    static func disposition(for outcome: Outcome, under policy: Policy = Self.policy) -> Disposition {
        switch (policy, outcome) {
        case (_, .verified), (.warn, _): return .take
        case (.drop, .failed): return .dropAcked
        case (.drop, .unknownKey): return .retryLater
        }
    }

    /// The account that signed `envelope`: the delegate of a delegated self-sync copy (`delegated_by`
    /// is broker-attested, docs/protocol.md "Delegated Self-Sync"), else the sender.
    static func signerAccountID(_ envelope: MessageEnvelopePayload) -> String {
        envelope.delegatedBy ?? envelope.senderAccountID
    }

    /// The account id a signing public key names (docs/protocol.md "Identity"); nil for a key that is
    /// not 32 bytes of base64url.
    static func accountID(forSigningPublicKey key: String) -> String? {
        guard let data = try? Data(base64URL: key), data.count == 32 else { return nil }
        return SHA256.hash(data: data).base62String
    }

    /// docs/protocol.md "Envelope v1, read only": 2026-11-11T00:00Z in Unix ms.
    static let envelopeV1CutoffMs: Int64 = 1_794_355_200_000
    static let v1NotFromHistory = "a v1 envelope is read from history only"
    static let v1AfterFlagDay = "a v1 envelope sent after the flag day (2026-11-11)"
    /// docs/client.md "Retired keys": the reason of `retired_window_closed`.
    static let retiredWindowClosed = "a retired key, learned of more than 7 days ago"

    /// Why a v1 envelope (no `version`) is not taken here, or nil: it is read from history alone (a
    /// history page, `history/around`, Saved Messages, a report, a bot's banner) and only with its
    /// signed `sent_at` before the flag day; the inbox, the live socket, a push and a call's invite
    /// never take one. v2 is not this rule's business.
    static func v1Problem(_ envelope: MessageEnvelopePayload, fromHistory: Bool) -> String? {
        guard envelope.version == nil else { return nil }
        guard fromHistory else { return v1NotFromHistory }
        let sentAt = Int64(envelope.sentAt)
        let sentAtMs = sentAt < 100_000_000_000 ? sentAt * 1000 : sentAt
        return sentAtMs >= envelopeV1CutoffMs ? v1AfterFlagDay : nil
    }

    /// Whether a failed check may only mean that the signer reissued its keys since this device last
    /// heard of them, so that the broker is asked again before the envelope is given up (docs/client.md
    /// "Key rotation", Contacts). Not for a v1 envelope out of place or a retired key past its window:
    /// no newer key changes those. Nor for the own account, whose new keys a `401 key_rotated` brings.
    static func mayBeNewerKey(
        _ envelope: MessageEnvelopePayload, outcome: Outcome, ownAccountID: String?, fromHistory: Bool = false
    ) -> Bool {
        guard case .failed(let reason) = outcome, reason != retiredWindowClosed else { return false }
        return v1Problem(envelope, fromHistory: fromHistory) == nil && signerAccountID(envelope) != ownAccountID
    }

    /// `fromHistory`: the envelope came from a stored page (history, `history/around`, a report, a
    /// banner), not the inbox, the live socket, a push or an invite; before anything else, a v1
    /// envelope fails where `v1Problem` says so. Under a retired key (docs/client.md "Retired keys")
    /// an envelope that is not `fromHistory` is taken only while the device learned of the retiring
    /// record less than 7 days before `now` (Unix ms; the marks of `scope.keyChains.learnedAt`, or
    /// `learnedAt` when given).
    static func check(
        _ envelope: MessageEnvelopePayload, signingPublicKey: String?, chains: TaoKeyChains, keyChain explicitChain: [TaoKeyRotationRecord]? = nil,
        fromHistory: Bool = false, now: Int? = nil, learnedAt: ((TaoKeyRotationRecord) -> Int?)? = nil
    ) -> Outcome {
        if let problem = v1Problem(envelope, fromHistory: fromHistory) { return .failed(problem) }
        let keyChain = explicitChain ?? chains.chain(for: signerAccountID(envelope))
        // docs/protocol.md "Envelope v2": v2, or a stored v1 without a version; anything else has no
        // canon here and never verifies.
        guard TaoEnvelopeV2.isKnown(envelope.version) else {
            return .failed("the envelope's version is unknown")
        }
        guard let signingPublicKey, !signingPublicKey.isEmpty else { return .unknownKey }
        // docs/client.md "Key rotation": a signer that reissued its keys is named by its chain, and a
        // retired key verifies what was sent before it was retired.
        if let last = keyChain.last?.signingPublicKey {
            guard TaoKeyRotation.chainProblem(
                accountID: signerAccountID(envelope), chain: keyChain, signingPublicKey: last, encryptionPublicKey: nil
            ) == nil else { return .failed("the signer's key chain does not hold") }
            guard TaoKeyRotation.signingKeys(chain: keyChain, current: last).contains(where: { $0.key == signingPublicKey }) else {
                return .failed("the signing key is not the one the account id names")
            }
            let signer = signerAccountID(envelope)
            let clock = now ?? chains.now()
            switch TaoKeyRotation.envelopeKeyVerdict(
                envelope, signerAccountID: signer, signingPublicKey: last, chain: keyChain, fromHistory: fromHistory,
                now: clock, learnedAt: learnedAt ?? { chains.learnedAt(accountID: signer, record: $0, now: clock) }
            ) {
            case .current, .retired: return .verified
            case .retiredWindowClosed: return .failed(retiredWindowClosed)
            case .invalid: return .failed("the signature does not verify under the signer's key")
            }
        }
        guard accountID(forSigningPublicKey: signingPublicKey) == signerAccountID(envelope) else {
            return .failed("the signing key is not the one the account id names")
        }
        guard let keyData = try? Data(base64URL: signingPublicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let signature = try? Data(base64URL: envelope.envelopeSignature), !signature.isEmpty,
              key.isValidSignature(signature, for: Data(canonicalMessage(envelope).utf8)) else {
            return .failed("the signature does not verify under the signer's key")
        }
        return .verified
    }
}

#if DEBUG
/// `Bot/tests/envelope_vectors.json`: envelopes the Python library signed, what every client must
/// accept and refuse. Read by `TaoSTests` and the iOS self-test.
nonisolated enum TaoEnvelopeVectors {
    static let json = #"""
{
  "alice": {
    "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
    "encryption_public_key": "VxR2nRFr92Q2rnS8eT0sMK0ZA8WaxSc4BcfiaYtBDDY",
    "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
  },
  "bob": {
    "account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
    "encryption_public_key": "zYQ5EHocz_7At2SeeKTXRIazlhITdQljr4nUewXK9HE",
    "signing_public_key": "SB7edy2hV4XJ5ZoIYgG4w_nDBxKeP8bX80qk3-1YFOU"
  },
  "canonical_of_good": "tao-silence:message:v1\nmessage-id:11111111-1111-4111-8111-111111111111\nsender-account-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\nsender-device-id:alice-mac\nrecipient-account-id:Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF\nsent-at:1793000000123\nnonce:AAECAwQFBgcICQoL\nciphertext:eyJlcGhlbWVyYWxfcHVibGljX2tleSI6ImVwayIsImNpcGhlcnRleHQiOiJjdCJ9",
  "device_key_v2": {
    "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
    "account_key_generation": 0,
    "account_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
    "derivation": "alice's account key is key_bundle_v2's (ed25519 seed bytes((s+i)%256), s=1), mallory s=7, bob s=3; request keys are ed25519 seeds alice-mac s=70, alice-phone s=80; package keys are key_rotation's x25519 device keys (alice-mac s=50, alice-phone s=60); issued_at fixed. A certificate is accepted for (account_id, device_id) when it is version 2, both keys are 32 bytes, key_generation is the account's (here 0), `signature` verifies under the account's signing key and `request_signature` under request_public_key, both over the canon built from the certificate's own fields and the given ids.",
    "invalid": [
      {
        "device_id": "alice-phone",
        "device_key": {
          "issued_at": 1795000000000,
          "key_generation": 0,
          "package_public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "request_public_key": "THoYYYSBzNU0yMgkM2X5NFiRxH2eOo4BztQpPuwvpVk",
          "request_signature": "9qMY2O1lKJ-eWhmrDBuiDLyrkjvy0iWRrXTJ5goupSanUPMXrwVsmGHCqoRREbgRxPof9gqZK6KSYhRCu-M_AA",
          "signature": "Dln1CAhUZmG5hNMkh_gvdv0dZq8r3eAFKZAFs53B48oqoGeGyB54lIFRKXqJxWFI_l7kMBaUsby1apgKZFkhCg",
          "version": 2
        },
        "why": "alice-mac's certificate presented for another device id"
      },
      {
        "device_id": "alice-mac",
        "device_key": {
          "issued_at": 1795000000000,
          "key_generation": 0,
          "package_public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "request_public_key": "THoYYYSBzNU0yMgkM2X5NFiRxH2eOo4BztQpPuwvpVk",
          "request_signature": "9qMY2O1lKJ-eWhmrDBuiDLyrkjvy0iWRrXTJ5goupSanUPMXrwVsmGHCqoRREbgRxPof9gqZK6KSYhRCu-M_AA",
          "signature": "bSX1P-1CO2uMt8blvtQsaay5oGYaqio1KOMab0JEV0-aMgqCN68S2LPuv-diCJbGj92tn44mt_6M01WMlrJgAA",
          "version": 2
        },
        "why": "the account signature is mallory's"
      },
      {
        "device_id": "alice-mac",
        "device_key": {
          "issued_at": 1795000000000,
          "key_generation": 0,
          "package_public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "request_public_key": "THoYYYSBzNU0yMgkM2X5NFiRxH2eOo4BztQpPuwvpVk",
          "request_signature": "M12f5SKerEkwh7F-YlqRZVl81953Co1bp_P2cVFGm5SFCe5CCJYNk8_Vm17IXwix_xnSGc-1WcejEn_SUwseCw",
          "signature": "FZbKdwu0tSBWoupuh9QSPIralFsW3SjX_C5X7_VQZqPEmhc5R82fw7A6a7C8k-MXEaP_xWKid_hUd2jjwTArDw",
          "version": 2
        },
        "why": "a certificate for bob's account id"
      },
      {
        "device_id": "alice-mac",
        "device_key": {
          "issued_at": 1795000000000,
          "key_generation": 0,
          "package_public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "request_public_key": "THoYYYSBzNU0yMgkM2X5NFiRxH2eOo4BztQpPuwvpVk",
          "signature": "Dln1CAhUZmG5hNMkh_gvdv0dZq8r3eAFKZAFs53B48oqoGeGyB54lIFRKXqJxWFI_l7kMBaUsby1apgKZFkhCg",
          "version": 2
        },
        "why": "no request_signature"
      },
      {
        "device_id": "alice-mac",
        "device_key": {
          "issued_at": 1795000000000,
          "key_generation": 0,
          "package_public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "request_public_key": "THoYYYSBzNU0yMgkM2X5NFiRxH2eOo4BztQpPuwvpVk",
          "request_signature": "8mkh9s7XVoWr9ORk12xpMjayv5iuaOQRv836UW5Fppn2miewz8PNeTkkihw-KfJkMh6WmhXQZPLGKltChXlOCQ",
          "signature": "Dln1CAhUZmG5hNMkh_gvdv0dZq8r3eAFKZAFs53B48oqoGeGyB54lIFRKXqJxWFI_l7kMBaUsby1apgKZFkhCg",
          "version": 2
        },
        "why": "request_signature by another request key"
      },
      {
        "device_id": "alice-mac",
        "device_key": {
          "issued_at": 1795000000000,
          "key_generation": 0,
          "package_public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "request_public_key": "P3cI1fXMK8YztZ0rOi7ZLnR5IgxvCK3iCL682FgKuTs",
          "request_signature": "9qMY2O1lKJ-eWhmrDBuiDLyrkjvy0iWRrXTJ5goupSanUPMXrwVsmGHCqoRREbgRxPof9gqZK6KSYhRCu-M_AA",
          "signature": "Dln1CAhUZmG5hNMkh_gvdv0dZq8r3eAFKZAFs53B48oqoGeGyB54lIFRKXqJxWFI_l7kMBaUsby1apgKZFkhCg",
          "version": 2
        },
        "why": "another request key under alice-mac's signatures"
      },
      {
        "device_id": "alice-mac",
        "device_key": {
          "issued_at": 1795000000000,
          "key_generation": 0,
          "package_public_key": "6wQT5KFn8Gg7yGrPxZ7MJ5kxrneeVcvl169vx-Ghw2g",
          "request_public_key": "THoYYYSBzNU0yMgkM2X5NFiRxH2eOo4BztQpPuwvpVk",
          "request_signature": "9qMY2O1lKJ-eWhmrDBuiDLyrkjvy0iWRrXTJ5goupSanUPMXrwVsmGHCqoRREbgRxPof9gqZK6KSYhRCu-M_AA",
          "signature": "Dln1CAhUZmG5hNMkh_gvdv0dZq8r3eAFKZAFs53B48oqoGeGyB54lIFRKXqJxWFI_l7kMBaUsby1apgKZFkhCg",
          "version": 2
        },
        "why": "another package key under alice-mac's signatures"
      },
      {
        "device_id": "alice-mac",
        "device_key": {
          "issued_at": 1795000000000,
          "key_generation": 1,
          "package_public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "request_public_key": "THoYYYSBzNU0yMgkM2X5NFiRxH2eOo4BztQpPuwvpVk",
          "request_signature": "9qMY2O1lKJ-eWhmrDBuiDLyrkjvy0iWRrXTJ5goupSanUPMXrwVsmGHCqoRREbgRxPof9gqZK6KSYhRCu-M_AA",
          "signature": "Dln1CAhUZmG5hNMkh_gvdv0dZq8r3eAFKZAFs53B48oqoGeGyB54lIFRKXqJxWFI_l7kMBaUsby1apgKZFkhCg",
          "version": 2
        },
        "why": "the generation changed after signing (signed at 0, says 1)"
      },
      {
        "device_id": "alice-mac",
        "device_key": {
          "issued_at": 1795000000000,
          "key_generation": 1,
          "package_public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "request_public_key": "THoYYYSBzNU0yMgkM2X5NFiRxH2eOo4BztQpPuwvpVk",
          "request_signature": "P_xB64e2xTPtAJA5b0J61tu07CyzKvi_JUPn9K500xEDVm1FOdUxpzamqMgqMglpWR7J454WfpZ35mWSM-pCCA",
          "signature": "DEbD4jheDCGsdvZBRCyXglhkS24xGhHpgBSnLM-cqcXaPAk5vVuSy2foK0woFLYOURe4jg4qacXDiTJxcPIsAw",
          "version": 2
        },
        "why": "certified at generation 1 while the account is at 0"
      },
      {
        "device_id": "alice-mac",
        "device_key": {
          "public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "signature": "Dln1CAhUZmG5hNMkh_gvdv0dZq8r3eAFKZAFs53B48oqoGeGyB54lIFRKXqJxWFI_l7kMBaUsby1apgKZFkhCg"
        },
        "why": "a version 1 certificate's fields"
      }
    ],
    "request_keys": {
      "alice-mac": "THoYYYSBzNU0yMgkM2X5NFiRxH2eOo4BztQpPuwvpVk",
      "alice-phone": "P3cI1fXMK8YztZ0rOi7ZLnR5IgxvCK3iCL682FgKuTs"
    },
    "valid": [
      {
        "canonical": "tao-silence:device-key:v2\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-mac\nrequest-public-key:THoYYYSBzNU0yMgkM2X5NFiRxH2eOo4BztQpPuwvpVk\npackage-public-key:4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo\nkey-generation:0\nissued-at:1795000000000",
        "device_id": "alice-mac",
        "device_key": {
          "issued_at": 1795000000000,
          "key_generation": 0,
          "package_public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "request_public_key": "THoYYYSBzNU0yMgkM2X5NFiRxH2eOo4BztQpPuwvpVk",
          "request_signature": "9qMY2O1lKJ-eWhmrDBuiDLyrkjvy0iWRrXTJ5goupSanUPMXrwVsmGHCqoRREbgRxPof9gqZK6KSYhRCu-M_AA",
          "signature": "Dln1CAhUZmG5hNMkh_gvdv0dZq8r3eAFKZAFs53B48oqoGeGyB54lIFRKXqJxWFI_l7kMBaUsby1apgKZFkhCg",
          "version": 2
        },
        "why": "alice-mac, certified by alice at generation 0"
      },
      {
        "canonical": "tao-silence:device-key:v2\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone\nrequest-public-key:P3cI1fXMK8YztZ0rOi7ZLnR5IgxvCK3iCL682FgKuTs\npackage-public-key:6wQT5KFn8Gg7yGrPxZ7MJ5kxrneeVcvl169vx-Ghw2g\nkey-generation:0\nissued-at:1795000000000",
        "device_id": "alice-phone",
        "device_key": {
          "issued_at": 1795000000000,
          "key_generation": 0,
          "package_public_key": "6wQT5KFn8Gg7yGrPxZ7MJ5kxrneeVcvl169vx-Ghw2g",
          "request_public_key": "P3cI1fXMK8YztZ0rOi7ZLnR5IgxvCK3iCL682FgKuTs",
          "request_signature": "yCC208yJQ_KRMeZ_anAdGeiNqeMmQK9wsKg7yuhveMBBq4Z8AjDs7nBuEEA0fp-TsnTx9j95fP983vo4Ck-JDg",
          "signature": "pDIcbIwJB-o8_KcLqj0hCtdK9yYn7DOsLIIurXJlSNHPDz2jim42xBC7BIm-1wpICHvE2ZNTrJnkGFmoL96gAQ",
          "version": 2
        },
        "why": "alice-phone, certified by alice at generation 0"
      }
    ]
  },
  "envelope_v2": {
    "canonical_of_first": "tao-silence:message:v2\nmessage-id:55555550-5555-4555-8555-555555555555\nsender-account-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\nsender-device-id:alice-mac\nrecipient-account-id:Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF\nchat-id:\nsent-at:1794000000000\nnonce:KCkqKywtLi8wMTIz\nciphertext:eyJjaXBoZXJ0ZXh0IjoiU0NqRkNHVHJHOEtnbS1DZks5NmpSVkVHQ1RJMC16LXNoeFBaeHNMM3lNelhBTzRoeEIxbEFpTllXZFlaS2FSdFNqbzRKSzZubklmeVRZOG50MjJ4bjNoczBOMk1Ea2c2RHh1dDJ5MHJmaHpYMHl1YmQzaGFzYW9oWGpVSzhsXzFIOWVEaEVOdUU2YXVPanp2RWNsZEpwaUZqVEF0ZGhkRzFieEdYZ3pxUEZzMkZqYVNRd2d6ODlMYnVRQldkandqRnN3V21aRm91a2VFWkhLZXVvWXNCdkhIdWtmRVFnOHJrZTVJb2ZWaGxzNnNkQWpBM0l1cUxXUXdYekZpSXM5OTFiZzl1YTZjcllWRHV1MDVYd3A0T0szU0N1WGtSTUhpb01scHFuX0pEVFBZUmxxVVp1cDNZM3VveFB4NG5pcVZFanZEdFZGTEFGOFdpaEszUE53ejM2WGpTSFp6REtGbkRlWmRvWkIwbFdvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI2d1FUNUtGbjhHZzd5R3JQeFo3TUo1a3hybmVlVmN2bDE2OXZ4LUdodzJnIn0",
    "cases": [
      {
        "aad": "tao-silence:message:v2\nmessage-id:55555550-5555-4555-8555-555555555555\nsender-account-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\nsender-device-id:alice-mac\nrecipient-account-id:Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF\nchat-id:\nsent-at:1794000000000\nnonce:KCkqKywtLi8wMTIz",
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiU0NqRkNHVHJHOEtnbS1DZks5NmpSVkVHQ1RJMC16LXNoeFBaeHNMM3lNelhBTzRoeEIxbEFpTllXZFlaS2FSdFNqbzRKSzZubklmeVRZOG50MjJ4bjNoczBOMk1Ea2c2RHh1dDJ5MHJmaHpYMHl1YmQzaGFzYW9oWGpVSzhsXzFIOWVEaEVOdUU2YXVPanp2RWNsZEpwaUZqVEF0ZGhkRzFieEdYZ3pxUEZzMkZqYVNRd2d6ODlMYnVRQldkandqRnN3V21aRm91a2VFWkhLZXVvWXNCdkhIdWtmRVFnOHJrZTVJb2ZWaGxzNnNkQWpBM0l1cUxXUXdYekZpSXM5OTFiZzl1YTZjcllWRHV1MDVYd3A0T0szU0N1WGtSTUhpb01scHFuX0pEVFBZUmxxVVp1cDNZM3VveFB4NG5pcVZFanZEdFZGTEFGOFdpaEszUE53ejM2WGpTSFp6REtGbkRlWmRvWkIwbFdvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI2d1FUNUtGbjhHZzd5R3JQeFo3TUo1a3hybmVlVmN2bDE2OXZ4LUdodzJnIn0",
          "envelope_signature": "Y-sd-YltajbrxiG64BuUajvG-f200SiqmtwAbZWOedyHc1Zle6J1-RkZrdabb651yqVtHEjilKBO-ikC9rbnCw",
          "message_id": "55555550-5555-4555-8555-555555555555",
          "nonce": "KCkqKywtLi8wMTIz",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000000,
          "version": "v2"
        },
        "ephemeral_private_key": "PD0-P0BBQkNERUZHSElKS0xNTk9QUVJTVFVWV1hZWls",
        "ephemeral_public_key": "6wQT5KFn8Gg7yGrPxZ7MJ5kxrneeVcvl169vx-Ghw2g",
        "hkdf_info": "dGFvLXNpbGVuY2U6bWVzc2FnZTp2MusEE-ShZ_BoO8hqz8WezCeZMa53nlXL5devb8fhocNozYQ5EHocz_7At2SeeKTXRIazlhITdQljr4nUewXK9HE",
        "message_key": "JMaECXLYt7gCf5qNJjEFhuB-CRMQYtVQVpmGGoKV_WM",
        "name": "a message payload",
        "padded_length": 256,
        "plaintext": "eyJjbGllbnRfbWVzc2FnZV9pZCI6IjY2NjY2NjY2LTY2NjYtNDY2Ni04NjY2LTY2NjY2NjY2NjY2NiIsImtpbmQiOiJ0YW8tc2lsZW5jZS1tZXNzYWdlIiwidGV4dCI6IkVudmVsb3BlIHYyOiB0aGUgaGVhZGVyIGlzIHRoZSBBQUQuIiwidmVyc2lvbiI6InYxIn0",
        "sealed": "SCjFCGTrG8Kgm-CfK96jRVEGCTI0-z-shxPZxsL3yMzXAO4hxB1lAiNYWdYZKaRtSjo4JK6nnIfyTY8nt22xn3hs0N2MDkg6Dxut2y0rfhzX0yubd3hasaohXjUK8l_1H9eDhENuE6auOjzvEcldJpiFjTAtdhdG1bxGXgzqPFs2FjaSQwgz89LbuQBWdjwjFswWmZFoukeEZHKeuoYsBvHHukfEQg8rke5IofVhls6sdAjA3IuqLWQwXzFiIs991bg9ua6crYVDuu05Xwp4OK3SCuXkRMHioMlpqn_JDTPYRlqUZup3Y3uoxPx4niqVEjvDtVFLAF8WihK3PNwz36XjSHZzDKFnDeZdoZB0lWo"
      },
      {
        "aad": "tao-silence:message:v2\nmessage-id:55555551-5555-4555-8555-555555555555\nsender-account-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\nsender-device-id:alice-mac\nrecipient-account-id:Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF\nchat-id:\nsent-at:1794000000001\nnonce:KSorLC0uLzAxMjM0",
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiV0FMM0hZODNzZTRPbGhHenNoUmtMOHlBX0VYMkwzdEp5OXZIbTQtdHZRc3VZV0xXYktYcERqVVYyWmtlU25XVk9WUkE3M3FmWDRNMFZIdHhzZ0EyWW1YUlBwcHFycUJ3dG1XZnJOeFY2VG14OU04ckpBYUdxMmhKem5fZnVWSjA3N1lQU2wzS0Z0a0gtS2pYNm5GQ3RuQlppZmNVUHhmSGVOVWxvSUU0a19MVG1lU3lrRng2ZG5rT05aLUVGRzA4d21kQXh1NGd0N2tMZFpPLWRsbmphVGRPMTBBeUp1RUVWZVVpd1N6OHpuT2pHNFVCYTZRZm1ieHJJdXljYUhtWTN5eTdhYlFOQm9yOE4tZnJVNEp6OW5uU0ZFaUFrb1ZZeUtJNmFLQ2xHZjRnLWRGVHp1QjZ5UllPY0o1WUJ6V3VkckNud2RuVVRZVDJINjdSTHh1QlhKNUdYSnVPTWxZQl9GalVsQkVQRHRVIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJGRF9jV2dlMWN0SmpuWjBVQnVIU3hjYkVvQms3RXdJLXhZbEhqUUN4WmpzIn0",
          "envelope_signature": "a4y_zPi_bemGcc-PIiT-s99TqZuBdl5vWqPPpHRh2Ay1jv9ciyrG3OHUjj43-4gBXecxYi7uBBcFrtwfitsjCQ",
          "message_id": "55555551-5555-4555-8555-555555555555",
          "nonce": "KSorLC0uLzAxMjM0",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000001,
          "version": "v2"
        },
        "ephemeral_private_key": "RkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl9gYWJjZGU",
        "ephemeral_public_key": "FD_cWge1ctJjnZ0UBuHSxcbEoBk7EwI-xYlHjQCxZjs",
        "hkdf_info": "dGFvLXNpbGVuY2U6bWVzc2FnZTp2MhQ_3FoHtXLSY52dFAbh0sXGxKAZOxMCPsWJR40AsWY7zYQ5EHocz_7At2SeeKTXRIazlhITdQljr4nUewXK9HE",
        "message_key": "6C8q71PcLFN1NvQQh3wSho1lwB3jYzzwR68_O4lkCCY",
        "name": "255 bytes: the 256-byte bucket exactly",
        "padded_length": 256,
        "plaintext": "VGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2Uu",
        "sealed": "WAL3HY83se4OlhGzshRkL8yA_EX2L3tJy9vHm4-tvQsuYWLWbKXpDjUV2ZkeSnWVOVRA73qfX4M0VHtxsgA2YmXRPppqrqBwtmWfrNxV6Tmx9M8rJAaGq2hJzn_fuVJ077YPSl3KFtkH-KjX6nFCtnBZifcUPxfHeNUloIE4k_LTmeSykFx6dnkONZ-EFG08wmdAxu4gt7kLdZO-dlnjaTdO10AyJuEEVeUiwSz8znOjG4UBa6QfmbxrIuycaHmY3yy7abQNBor8N-frU4Jz9nnSFEiAkoVYyKI6aKClGf4g-dFTzuB6yRYOcJ5YBzWudrCnwdnUTYT2H67RLxuBXJ5GXJuOMlYB_FjUlBEPDtU"
      },
      {
        "aad": "tao-silence:message:v2\nmessage-id:55555552-5555-4555-8555-555555555555\nsender-account-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\nsender-device-id:alice-mac\nrecipient-account-id:Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF\nchat-id:\nsent-at:1794000000002\nnonce:KissLS4vMDEyMzQ1",
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiY1JfSHJ3RHotODhlWVFGbW9mYlpJN1RoMnBmcGpOZkRiM0NMVGlFelcyY3kzMnBQZVh6NERyaHB2b2M2eHdPMDJfVkkteEVyM3dYQkJfbmhud0FkNzdKcVBOeXhjd0kxVXh5ckhGY3FHUTJyU185VjNxc25JbjkxRjVTRVhuaEtGa2NOWE05RWlGLTdROXYtaWF4ZmhpNHIzSEFJM2dhWFloRDI0blJfaVdRSTRnQmNZNHRTV3UyR0VmSWFSM3JXSmxpZG5zTzVWNXZHR0pXSjVuMXZZVWJKN3JkOW9LdXlPcWMzdm5UREtQZE1Ka284V3A4ZjduQ1d2OEhjUmVOS09OcFRUVnU1dkxtQktFUlo1Ri10WV9DMDJraHNGNXRGNFd2dWc5WDQwVEc3SUxEaGVJV3g4T091ekZROTA5TUIwTDZ0UGw2dHl5b3VQTzd6dmRKNzJnOFp5Q3VqejF5Q1h6dEk3SmxOMnFLNDMxOTVhWkEwbUg5aW9la1Nzbmdjb04xMGUzQ25JRUMyZGdRMnJXVTVucU5zb09FaS1rRmFHLXVOSUY2OHhRQTJpUXpvOVB6aVlLRm9nTU42Q1NMTnVzQ2R6U0dabnhwSndaS0w2U3BHVnZGX0VGMV9lSjZoU1k2VHBldWl5dGlsTjJ1cWpMME5uYW5MZWJDWjY5Mll1RnN5RFpSUUVjQmhEZ19pNDI0TU12S1NNdXdlZXhMVWZiSlVSTHE4bWpZTnd0NUdVbFQ3VUN6QldvVzFfdm1ublBXaXZ5RmtMZ0huVWdPMWtoRjZVWC1YR0x5NXBJYUV6UmdxQWlkNVVwRnVveTNWa0pqY3Z2TzlDeVhzNUFLdWczc3M4Ui1QU1ZKWE10cm1aazhGeUpGVjVCTTNhcEkwOU9xWHNPSm9YT3VqM0ktcmV4amNXRzEydjJFdHNQam93MHpic3QwUzByeTNXVHExLWFQWDRodnIzNFEydXIwNDZ3RVBqaGx2VkprV3F3T1hQbVpCd3JMQ3hxWkw5dlZRQ3g3VWdXMFpwUjNQQ0EzTEJJRUdwU1dHT0xPNmVpWXdTSThUQzU4VkFlQWgxOWJNRk56Rzd2ODNvcml5bGdpSnVhUDhPWmlDdmd0TW1qZnFEZC1PSWlwMms2eVFGM0FDc3BnOEhfVnAtdnRadTJnVno5LU1BTm9iXy1MZU9sWDZvYjgybDRWSXdKWFRFZ0RxZ0ZmRWR1ZEdSeEthdUFmMDFsZmpSVlBrX0xreElmbHpvX2R1T21nZy1uSU1hSDgzYnNqMUlMOVJKX3dUZ09sS2Q3M01mMHlOX0NoZEN6TXdScDJuVWx0N1NBTXRNNVJyZXhNM1ZidW53eVBQcGJtZE5WREVYMXdMekRNQ0NGd3BqTEVuY0hEeWs5WGNLLXMwblk2RHVBRFJHemt2RGVSaER3cjgxeXI0RlkxRGx3WFhEXzNoREN2dGduMUlSS3IwbFVvLVZBMXVCTldqQUliLWcxbXdBVnpRNnJDYzBIQXY4N0ZNSU9TSUoxLVpZSVphOVNvd09UU1hqNkFJRmdDRlpyMVd0eHJKRGFVNEtwVExmZEZTcHBsODlPQk9sZDUtR0NrX0hGbFUwTEg0d0JSclhhSDFfMEdscTg1LW1vWDNXcVZZTFY0X0ZTTmpyOEM0eVlWVi16aGU2UG1STU1vbEJGTFQtdXR0bUowdng4WjFBcmE1dUFWRklqc2NLQW1NM1luTEpRZlRjSDdBTVZrTEZwS0RrMnZ5djdmdkptM2hFMElqOGE5OXN0VGR3bDZNQkNTclBsc2d6SGxKS1Rwd3V3YjBrVm5NN3V2RDlkaUo3aThRS2JycU5TQSIsImVwaGVtZXJhbF9wdWJsaWNfa2V5IjoiT1MwWFNqaXpzYjZ2cnhfb0pJY0lRY1g2VXh2RzZ2MjJRQ3dTUm1SSWpCdyJ9",
          "envelope_signature": "2SxHPniEo7rzDHsmtZPRtnSHtjeX4OCcbVVTpTYvRZ3H4v9tpgO3KlWSM9pke0zKNKw0JDPhBFTj9lVRyNN2Cg",
          "message_id": "55555552-5555-4555-8555-555555555555",
          "nonce": "KissLS4vMDEyMzQ1",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000002,
          "version": "v2"
        },
        "ephemeral_private_key": "UFFSU1RVVldYWVpbXF1eX2BhYmNkZWZnaGlqa2xtbm8",
        "ephemeral_public_key": "OS0XSjizsb6vrx_oJIcIQcX6UxvG6v22QCwSRmRIjBw",
        "hkdf_info": "dGFvLXNpbGVuY2U6bWVzc2FnZTp2MjktF0o4s7G-r68f6CSHCEHF-lMbxur9tkAsEkZkSIwczYQ5EHocz_7At2SeeKTXRIazlhITdQljr4nUewXK9HE",
        "message_key": "EmyNM3fWMejt0ZMXjHQ8Fzb-7vZARUH95215_kcpbdE",
        "name": "256 bytes: the marker moves it to 1 KiB",
        "padded_length": 1024,
        "plaintext": "VGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIA",
        "sealed": "cR_HrwDz-88eYQFmofbZI7Th2pfpjNfDb3CLTiEzW2cy32pPeXz4Drhpvoc6xwO02_VI-xEr3wXBB_nhnwAd77JqPNyxcwI1UxyrHFcqGQ2rS_9V3qsnIn91F5SEXnhKFkcNXM9EiF-7Q9v-iaxfhi4r3HAI3gaXYhD24nR_iWQI4gBcY4tSWu2GEfIaR3rWJlidnsO5V5vGGJWJ5n1vYUbJ7rd9oKuyOqc3vnTDKPdMJko8Wp8f7nCWv8HcReNKONpTTVu5vLmBKERZ5F-tY_C02khsF5tF4Wvug9X40TG7ILDheIWx8OOuzFQ909MB0L6tPl6tyyouPO7zvdJ72g8ZyCujz1yCXztI7JlN2qK43195aZA0mH9ioekSsngcoN10e3CnIEC2dgQ2rWU5nqNsoOEi-kFaG-uNIF68xQA2iQzo9PziYKFogMN6CSLNusCdzSGZnxpJwZKL6SpGVvF_EF1_eJ6hSY6TpeuiytilN2uqjL0NnanLebCZ692YuFsyDZRQEcBhDg_i424MMvKSMuweexLUfbJURLq8mjYNwt5GUlT7UCzBWoW1_vmnnPWivyFkLgHnUgO1khF6UX-XGLy5pIaEzRgqAid5UpFuoy3VkJjcvvO9CyXs5AKug3ss8R-PSVJXMtrmZk8FyJFV5BM3apI09OqXsOJoXOuj3I-rexjcWG12v2EtsPjow0zbst0S0ry3WTq1-aPX4hvr34Q2ur046wEPjhlvVJkWqwOXPmZBwrLCxqZL9vVQCx7UgW0ZpR3PCA3LBIEGpSWGOLO6eiYwSI8TC58VAeAh19bMFNzG7v83oriylgiJuaP8OZiCvgtMmjfqDd-OIip2k6yQF3ACspg8H_Vp-vtZu2gVz9-MANob_-LeOlX6ob82l4VIwJXTEgDqgFfEdudGRxKauAf01lfjRVPk_LkxIflzo_duOmgg-nIMaH83bsj1IL9RJ_wTgOlKd73Mf0yN_ChdCzMwRp2nUlt7SAMtM5RrexM3VbunwyPPpbmdNVDEX1wLzDMCCFwpjLEncHDyk9XcK-s0nY6DuADRGzkvDeRhDwr81yr4FY1DlwXXD_3hDCvtgn1IRKr0lUo-VA1uBNWjAIb-g1mwAVzQ6rCc0HAv87FMIOSIJ1-ZYIZa9SowOTSXj6AIFgCFZr1WtxrJDaU4KpTLfdFSppl89OBOld5-GCk_HFlU0LH4wBRrXaH1_0Glq85-moX3WqVYLV4_FSNjr8C4yYVV-zhe6PmRMMolBFLT-uttmJ0vx8Z1Ara5uAVFIjscKAmM3YnLJQfTcH7AMVkLFpKDk2vyv7fvJm3hE0Ij8a99stTdwl6MBCSrPlsgzHlJKTpwuwb0kVnM7uvD9diJ7i8QKbrqNSA"
      },
      {
        "aad": "tao-silence:message:v2\nmessage-id:55555553-5555-4555-8555-555555555555\nsender-account-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\nsender-device-id:alice-mac\nrecipient-account-id:Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF\nchat-id:\nsent-at:1794000000003\nnonce:KywtLi8wMTIzNDU2",
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiUkpNcHBvakFDeVFORVVKZ056SHI3Z2NQUktpV21HcnFCekhJNWl5VTM1eWhzbTVnNTF1ZFhDRTZXdnF5TVVaaXF2al9RakVvSVhFTTU1aGFsdzkwTTlSOVoyUkxvclRYV2tDSEw1cFg5b0JhUHI2bFpwdXNPUE4zVjlyODJoZzUwcnNLYXk1QjZxX1JyN0hsSFFaaUh4Vmc1YkFuUTZEejljemlTNTM0RUdaeTFSRFhtUVZMRENlOGN4ZENveUtUT2NPU1dtYy1HdVpFUzIxTldlUzNIdDlBQjd1UEFZZjllR2ZtaTdHaUtsaGxDNEJwXzhTSDhjcll3MjZKUm9Gam9RX2x5THp1YUdQN1ExUXFFR1UxanVFTlJkUUtOU19GcGlYOTcwekZ2ckVjME1LZlN0MWlUazZfWlhkeXpLZ1JseGZ0XzJ3U1h5am51ZlJ1ZTBlWUhoZFk0cTBHTU5pSU5Lc3l2bmlONGwxaXZzS0pibThjWTVlWm5zZThWSjVxMm1oV3lkNW5HS3hJSFQzUFdKMnVnc2U4VXBFTUR0RHlrZlR6S0ZaOUM3dks2b0d0Rm5LOEdUdjVFeFhzRXlCckNvUkJqTjBsZFpSc3NUYU1MY21xdDJvUFhMQ1dFMTJkV21FUTUtR0pBNV9kcm5QcWVTTE5UNEl6a3JHeDAxQWpaR0FWejNnQ29ycXl5TnIxMkJTQVp1SHp0VFVIZHhaYW80Q2pnaW91Zm43UzZ4RlozdnpHYUR3TUQ1LUFsVUNfOW15T0kxVmxNV2xDQ3NfNXoyeDVBVzNxZVZac3Yxb2dhTlhLZ3U4WndxN0lzTlE3OTdKUm9YekpySXZ6YnZVTGt3TU5aLUNkc3pyMXpBdm1Kck9KaWJHelFhWUhBWjE5S0xxUG9JWWkwS0I4aS1TRHpHaDB6Uk1ZTHNJU2xNWnNYd3F0cldneEJicWhXUzBxVFB3N0dmanEwWlBKRnlhRm1DRUNUX1NuVW14akhVNDVVeWJFQUtmZk1mUjE5LXVBb2Rkdm8xNjI4Rm51OHdXSmcxa181N2l0X25GWFZMMTBjSHp4bm5aYWlmOGFFcWlkUmU2X2oyUDd3Q2dzWDgwck8xZ0xCSnhYNWlxck90bTR2N0JmMGkwNVlxWjI1QjJqU3pfcmJlX01sTWw3YlRBUkNzVmQyMzJqU0dIV1Q2ODZJSWtkRjlRcG5Gd2l5ZmV6TFk0bkxpZndOOUJLRGxlcVlVZmZIeGJtWWN0dUpNeWFOcmpTTTR5Sk9CRUNjdGNGTDBXelp4bWJHT1lLODJkOG9TbkE3Vk1lQ0FWdzBLSXhJNU5lakFUZmhmeTY2WmV1VGljZF84Tkx3YU9YckdhaFJUMXVOemRlak9LTFJsNmhtSUltaHVRTlNXN21qM2Z4T2NHNUFjRWpocjMxWDUxVjM2Rmk4c2xnMEx3WjRBWTQtZ0t2bEJjRWNfUEtqLXlnYUxKcFlGV0lQd2xFQm5CZ012SF9iSjVYWlI0WVhQMXcwdDBTbDNaVzhUbTNQaFpxYmQwRno5WGpzWHhvTW1VNnNMVkxDT2V5Sm5RaG1ydDJyNnl3TE1EM3NoeUphQXExa3BoS0s3TlBsTmJYVVhFZTFsdXdtVDgtSHJYY2NjLWtZVEVDTVZJZ0Roc2dkOFROc1ktUEFZT1p4ZTdnS2g5Sm4xQV9DeDc2elA1SmVYSjJwTldTZzVNSnlsRVhaaGNmcnZhWWYyNXN2dU5Sc0w5X2FkNDEzY0VMRFB6MS1TNG14c1J2RDN1ZnE2UGo5Skk4SWs4ci10Vy1za3NTV3BLMjlxa0piak9sajQ4SzVJMDVvSEJDS3RaTUVTUE9HQ0swZktrcVdlWHdHM2Zaa25JWXV5Q21lbU84UUxib29ObTZmY0JGOTBfZ0lZTDBsdHg1YU94Vl9sM2lPREZnZ2lXZFNjektnTGIwZnNXd0wyZnBJSWIxVG5uMl91TVAzRXhVOGpsMmZTSU16dGhwRUlCel9JdFZRWXlGRUUtYnY1SjlvVVlJa0djNlhHWE5vRnZrVE1YMGYwTUN0U0trMmh0dHYwc0U4RXJ5OUFEZ3d0VlZ2aTZ2enpwTnYxLXdkYTVTdW9JLWxCWjlyVnh1eUtXLWgtY0ZrVmdxckMzSF9NcERRcUFFRGJQSTEzREt6MjcwaGtjNFB4aVktZ0ZwMUZlYXFQVkdMSGl3OW5rNlYwR3RXbmNCYnBpa1h6YkVacE1HcVJUb3BRazlpTmFsZUFVZFpmSjBWeGVFODN1eVEycDZfT0xXNEQzMk9DUE8zelVBa19fRmluQ0VIbXpvemRwc19sT1JudnhiRmN6RlNOQVhEeEtKVlVJOXRHcVgtbFVDMmZDOG9NdTdTTzRDU3lNUHZWQlpVWkpLTHBrNV82T19ZS01hZzZuZU5UbGk4cmhnT1VPYjNQOG9HRWV4bTZNR3ZWOFktTWdGeHdCSmkzcDBUcGtCb2tsSlJ1cjNfWWlvV1JUajl0S19fdHNaY1prRjdkSGNqRU5XeHNEMjdTcUJzYzZ6dUppZ05KV0toRkMya21XZ3RIQ1VRV0lQSnF6eV9uamh5SzYteEp0OHJOazE3UnRaaWdIb29wRGFaaUdxbldoTDRSXzB5QUJBbjRGRjE2R0JIczJNdElQTGk2S2lBM0N2X0RfRVNDVUV6UHVzUmJDRGR0bGU5Nld3RnNlMC04QkdpcnZVYktqY01xZW1ZckJaR2dwUDJkWVlTRzJCSmlaRGVvTHRNX2hSZGliVG9fWXRnMmhzUl93djRndjdfSUJsdENDWUNQMDJfaTJSdjR3c1dMOVd4aWFQbjJLa1Z2NFRjY2RkUHJYMkdmZjNBaWNyeDdrZERTZFVLd1NTQ290M3ZSdHJNSGpEZmx6MmpsNXM5bGdnaktOQzh2NzdlVXU0aXU0aUhfRktWczBrQkJQUGt4d1hxajlMV181M0VZNDRnZVFNMUxsekI4YWRXclZQR1lrVURqQXJYZWVGNE1UdFp2eEI5TkJOdktVWDNTeTVJWTNDLTN6UVc1cWVDcXdNbXd6ai1Fc1FWQTQ0TldJRHp5NUpPcE9YMUZtbUFseWlNOV9RejBYMl9UdHJ1b3UxQlFoLUF5cTlLdFU4SWpDY0xDa0VOcFZNSnpMbXBmX1UxVnZPQ0lUUHROR0kxSFc1Y0N4NDFuWTZ1S25tQk1MTmdGczhadlg5bWdlTW5ySTUtZmx2ZzRVYXRFVjNBeHJYLVB5YzQtZklaei1PY19VNWw0UVg2NTZVOG1VaTdDeGtzRGtFZUFIaWNieWdVSDItemlrbGZGR25laVpibXh6aHQzVVY3S0tVZTFtdEVBeERYVmdLVnRXYWwyLVhGOFBUSGY5SVJZUUFINmVHeWpkOW9zQ0pHZW13eHBWdmp0SlRyUF94cHRJbGQ0aE9OY1E2YnZDdkZjb2xZVGprQmhXd0xYTE5aUXZsOUlvUzJheV9abFl1NFJGYVFwdi1XaGlWRkRwT2lqLXBoZ20zdzhweVFiZURQUXZVc0dNcjNfaGlmVFRIOXlNd2pwMkFtUDFoYWstS1ZOSFBVQzd3VXFTOHpvbk9kVk1YTzRkbzVXQU50TFVZYzlvekJYZlRnQmJvQnlVbGZ1WHZIOTRfN3FyM0k2ZFZqT1Q4NkVNQXh4WDl2Wm9Kaml2QkZYM3VnWXE3V1Z2UmZBWDZja0xjUjBCajZDbWxmU3c3dkhyNEdOUVVtS0xRR0F5amtTZ0M2ajNiSlo1ZjBTQ0tYbGc3QWthZnBTOG80Mzh3ZTltUGpoTXh6NHIzV19jbVFjbTEtVjJtWnNHczVuY0djdEVvQkFwbm5NVnBxMFNENDR3T1BCWFVjZEhhU2hOaEg4Q21xQlExQkRreTF1eXBkYXp5ano1OUw4bGxndFpBOVRqbW1YZXFOZzhEaDREVEY5UWpVNkhwVFJnUW83aDJzSVlTY2hWVXZ0OE5zSzZRZ181ZlkwYVBIeVlxSjcwZ29SbWhGLU1ocklHd3k3REhNd2pNVkxtV3RON1RLekNBSEhYUWVpX2dVN0kxQlFiYWE5bWtkZjlXREZQeFp0OG4wamdMNjFKd0ZSMTVQeTBPZXlvdk9DUUtsRTBORDMzdzRGQlQyVTZMN3dhSnA3dFZrY0Q5SFAyUTAtTUJkNUtKb3BfYjJsTi0xeExaaDJiUmhiTEV1VFdvZ3lOVUJ4WEhwanlFbXRrZ1pOa05HcmNEZVlWVHlJYWtwX3FpUzROaW9qTXZnWWdDU0RvWk9BdjJZZzhxSHpDX3FvMEs5N0JqMndscEx2QnBIZXluaTAwSVpGMExWRDJhWU0zU2FRUnNtblIxSmlQbUhOaS0zT3NHaF81WTY3c2JUU0R0VWJxMjBDN1NkeVdUZWc2bFM1SjQzdkhrZE03UFRINk5EQ0tSTGFpTmJGZ2E0SU11b25zNHk0elV4MXVwYmxxaHVQSERqaHNUTlBWU3pzM254UWp3dHpuOExEZ293T0xzdVdrNUtVLWxHUUtWei15ZWJZRW9lV3BabUJqRlZEeWJPVURRNUMwQmQzNGJESUZsZ0JOWkxueVVrSHlmcDZiVTl4cERBcDNSSi1td1h3bDU0VGNwVkQ4eUFSQXBlM1NFZkxFVkVhT3l5alhlNm9od2kzcXNpWmhwOHF6Rm1LTkdiNzhZbW1tYXlnZDVIZTBhT0dLbVVjaF8tdmFKa1kxakNmMEpoTkhNaTEzam8zQXp5NXp1clo3Sm5vTTRxZUxxWDhTbXd4WndpaFBxMUJmMGw0c2NxalNmemFLYlhsX2p5QU9rVWJ2Mi1oeXUyRHNKU3VmRDB6T2FRMllMSThZeko5VVVOdXRLSkMyS2o0aVc2eGFoaUF3Z3pfRFNXZll0cVE3WVBrV0t2Zjd0SWZRZF9GN1FKUlkxQzQyYTFSNk5aNElMM2Z2QlZQT19pbEkyZ0p1QXRZdk9MWGExVThJanFzMzdFeWQwTGFscU9rSWdDQWpWbnlyb2xOanNzb1gzWTl6N2tlUHJRSEdxQjB0ckVjY0tPY1pwSjc1Z1VaVi1HREVfb0ZXZjRuZDc0cWxzT2dtWkxVSkg5YXBQVzNOSl9PNzJtc29MMG5xZER6Q2RhbHhSOTgtTjBBQW9sVzVSRmFoX0lWcUNPUmZmYXF6cGJOZG1vWlJJTlp0SXNoZFRnX2FkbWFlRnc0aVY3a3czTmJDSkdHX091eXhSYU5tTTIxT2VGSWtxQWFnUXFnNVRha1VSdktjQmpGcEJjWEs0bWR0MS1oZ1pENjBPSFdSalZyZjJnYXloandRV2VTWUotemtsclNFSHdIa09TQ2puUFBfNFBFMzgySzl1N0JZMHhiVXpMQ0NEOFEzNFplRkl1S0RoeEJPVFBEbVhkYXZzeWJHYlR3RThxNFAyZ1Z2M3lQWWpBak9GV0Q5bV9CcEc0UTM4TElDSEpxT2hlNkhQRWlMM1VDa2VQdGVWcmVjaTFhUmM1dms5T3lidkRKZU1iMkNKTk9ja2hjYTZoT1dfWXc4NXNfOEZOT1BHNFBjUFBwbGhoVFFwNUJZZjhvZG5aeTNEbHhEYm9maGxCS2pGUEN1ZE5namJhbEJmaGtscmlhUlVTUFdVcVBiRzBzVThySm00enJ1Vmw0a21paGdsY2RHTEoxbEtNd2p3WkJIX2RJak1aLXJNVjhiN0FVNXYwMlZTNkxqOFp4OU5lTnVBbWUtUk5oQjZhbjdBZ0N1NWJSdkhsOWlpbEFDNWRqSE5mS1ctbVhZWWNqbmh2N3FZMmQzWmNSQTNyWmItTVMwR29LRmxaZmhSWGFBZ3VpVmgwMFdOa2pic24xVHMtWjJDVzdhVmlKUmxJb19mblU5NVdZNk5GM1dXSEkwNFRGVVZqQ2JPdEpSR3p6T2xsb2QzYTVBMUxwTmlpUlhzOHJtRHhRaHZocEZFUHNkb0s5QWd4ZllUUnZTTUdYbjliX0kwNjBmOHFWNmhfRVZNVlNTZ3ByV2d4a2NkVXRVWXhlQzFianQtR2xFazI0NHNKeWFCWVdhMk16MllwTmdhQ2FlOHd1WVFidElZUmwzeURLNXpPc2dBcURQb0ltNWtKNEpyb2ZnWUk5OG1zT1lITDVJQVUyR1d6OVRYNk1faGZTTjdCUllsdm1VRHgzZ21xZDlkLW1YcTdpUmhHY2tWS3hFbnVnYVlIV182RTZHRzZCMWxTMjM1XzdyZGdHb2JsTjE3WlJtMFJBdEVTajFuMjJyQTBWbFRleVlERHVxNDBVVDZvSnYzcjhDSS1rMzNEUmp5aFNQbHdBa0lwU1BjMkVneWxQa25nbGlVZDFQZTVGei1hT1hfVjBYUzhyeHc1SDJjN2pXN0QxUFl0VHduMnhfYlhkNGl0T3VuMnoyX0NHb01RR3JUMTQzLWNFN0o1eXh1OXdLZjNIdHUzWnFSclRkLVJ0VFowSFhTNjgxbDdGZjFIUlR0dU44WGhvX29uRmJobTQ0TkZXaWxvTzg3emVJMFF6OFVZckV5ZWtEUmdpTWVvVkExX292MVJtODhETEJMSXd4NHRieXU4Y01fMGxEdkNMOF9Pd245ZjRJUlltNHdxczAwVm4yd1UwMWMyVktub25CWkZTVnh1bHFVR2ZBZzZfdnNtQ0dROUNrOWQzWFJXdmZqSFVNZ3FzRDZoUXFxaUw0M2NzUWhsYUJ5ODhpZm1lZVVBbHdLVEtpQ3lIamN0djVoZXpjLVI2aDZLRTZZTHV3OUFRSmpiSDJuTVpScFdmYVVDdG1KdlRSVHBmRmFWUGRtMV9WRWdNcVZUUWN3VE56LXgxZWRXMDdsd1FuOEZWcVRjcUN0MzdyMmRDSE1WMHpqaWNPYnhyVkFQaGpQVlY1VTBDZWtSS250OVM2bXZGWC05UUJrcFN1Mk96Z0l0ak52bkh4cTdqQXQzekwzN0JLVXhhNk5GV1ZpMWp0eWFidGhQeF9SYlFfYmUyZ25yVlhqLVZoVnJDekhfTklWN0J5Zzk2M3pOa0tvejBMb1hod2xIbC1nbmlJUXRvbnhXc1lhS0gyZ04tblhFa09La085LW9mSjA1bEdMdDJXRHUtLVZMNlhmT08wVU5DY2tDZG1qWUlxZl9WV0RNYVJaSmlhWmVBbjVwakJ2bjM0elJ6VXNSdnh2VllZVjQ0REhMZzVyTEtMZjhLcC1yME1mMEN5WExTN1k1VEtycnByYi0tZDNPM0U3azhyWlBES0lWM09HMS0wQWVmWXQwRG8wUjBUWGlKLVFRMmlQQ2E0aDVEV2pHdTIxUTZDYjhLRmJ6X2VBMmtucXZrTFJ6Tk1Wam5qTWtWalFJZ0NhRnpMSEdRamxLWVJSamljSmkweGRVVHYyQldndHQwNXRqUzZCRVp0NVhhYXVVZGhHcmNBaUpYMGVIUmo5U2RqVXFxMEVzMkdINjRvbHFjVkhzZEgzeS0yeWVuNGh3MXpaOWJQLVhwZk9RODN6b3E0clNuZTdPaENBUXlwamIwVGhiSTZwVWVndmR0NEFLSHMzNUtmTUpFUVlqRDJVaVhuQXctY2liRlc1RDZlYndXX0haVzdGU1ZFaE9PVWlSOGtIb3NyN2xZWlRhNzQyWm40R3M4TnpCQk5ZaG02MXBXUTZUQ3l2MzVtVld5MXU2eDNta01wckpSQUJxdVNFTVN3NEdpNlVHTE85aWNjWHF5LWJ5Z3ZKYlJaN0psNTFSS0RZYk1fRjhsMk9SRU1Kakl3LS1QRUstVTlFM3ZleUVnYjVURG5zOFVnUnhUZWVsOWpFenlhYndLTDV4VWlpMnNfMkxRenNiOWdmaTNIT0d2RlF3RjJnTnlqZDF2YTE3eXBzTlQ5RFZWTHdQbnI3U2J6WTBCVFdXSE8tT1lWdzZfLU9VUFc0Yl9nNlNPRk9UYndXdEtjV2JYOE1icG42MnBXZTBkeXdiQjVmb3BwWm1STlBqNGcweUZsTUVIejlYUmFUdDdYNVpqa1RRS0k1NjROLXRVU19XTjdMd2NneWtFMExDbkRheXZ2NjhESW9uR3E2eGdIR1VkOWJWdUMxS25DY0FTb1hYaUh5bkpSLW9FRzFSeVdtcWpBdzhkYURXTW1UWnQ4TUxWa2JEOTM3cUZZbjA4ZVR1RDF2SkVrSFBIOGN6OXJHMGFWSzMtbm1iRS1QZkRjMVh6QndZSDlRN0sxYThGbk5MVFFDOXF5ek8wSDFLMlBKcHVUOE43Yl9nQTMxaUFNRjl4dUFEeW40MFBwZVE1QXZ0Umx6VmFfZFBpcHVOaFFINUFxUW5yR2pFTU4yQVptS2JZQThsN0M0VmhZU0p2RDFpVDdDUzNkMk92WUlkMGxLcGs3UlVYUlQ0Vnpsc3Y4b1lCZEtpSlJuZWlEVkdLQXl4NGctVmQ5QmR0N2VCVHBjMk85aGI4QjZLcWlNY3NpdlFIclBGYTNoNG1ublJoaTBqSjA1djMzVXpiUGlOMDR3MHZtaDJFa0xycGxzWGRoT0ZaRWRPaF94UjFpeGpMQ1RhZWlIeWxubW1NTW9wYy1NamJCdXQ1MlNMZFFiSkc2UDNacUpUN3MzdUVTdkNwZ2drZXFQekhUWkpqektGVllZYkY5WUZBdWtidzhTQTJuYWJpdmFIUWZEVm1xNnkzeDlKNWRMQ0p0REl5REpxWjU1TWs2WnlKVFhGdmpNWXRjc3FubG5pR2UxTzJHbjF6c3pWZEVCMkVrR2NDOGtUOXo5TnpodGtiOHEtR1lDaEswMmRYUXVCek5oTVFYdVd2ZktIYU1wRUozNG95azFwbWdUaUtJWU9mUklSRVFfX0lkSVQ1M1Z3eUFKbkZ1X0U3N2lsMFlsR2h3T0NlOHhxVy1LWVBNMFRJQjRIWjFxTl9qV0hKT29PaG1UZjNoRldjOEh3bVFuYklaM0xabi1HNnFUTm5md3lueFkwMW1Md0FBRl80c3ZwbjllbGRyUU5XSkc4SzFMX1poQ3M1eGdqUFdDWXgyb0lJenJUNzBmNXZRa0tIT1BzRDEzTzhvVVZGdUJ0cXRJbk1UcW40MzZ2b3E0alA1LUZvbzhiekVGMFFhMHhwUWV2RVIxQ3ZuOENzY1ZnV1RDS1F1NXJYU3BRVUdKcjR1OEoyWkR3c0diWl9WajlwTHA5a3psZmx5c1FQNkI1VS1pTUhJTVk2WnhuTlZBTFFOTlMxLVBvQUhjR0xoV2VONXF2YUNWVmRfdkozMnZMMmJBZEZNVEZ3UmhkblF3UlJNRGd3ZFdacDVaY3B4bS1mSEl5WG5lNzZFTEJLbDFETXNkdWdhTFpCU0FENDRZcEs5TlVhbnZQekNibUNXYmJIaUNJRTE4dXhHTUI4ajlfVzZ3Wm1sRl9kSkRsN19KZVNKQVhkbFJKaEhoSHF0aWh1cnZUZkw0T3RxLV9IWTlJM1NucG1tTkJleHEtUjZRS2YxM1FEeWlPeWY3NzE4M2swcXJzWjFqNXhYaHY2QjB5eU1GeWdBVFBYc0lnV3RKc29abTlhOTBUUnFLTzZaRjNpTjhMeUMtMFN0MUxBREFLaFRNS3VFQzNOUjVZS2FYZ3FrdFlaMDc3REp1MVF6VHdYSXBQT2pKa3pBaEtDVXlRdkQyUWtVZHVJa3J0UnJENXNwZThuTFZGRGZnblZPRnMyeDJPNUtUV090TTJGMndkVFlsQVk5MW1DUWJyWU55NVlNY2lXWTg3ODJKMk00OWJZU2FTNGNqNHRZM0RFTUVocVNxOXZhR21QTF96bVBOV2pweHZXbHRadEE5NzRQSVdIeTVDVE5ZckRwa0dyeWZlYVJNU1IzczFVZFJPR1RRbnVocEJNWkNOLXlMSnBMbF9EX1NRQ0s0dXI1bE5RS1pzRE81X3YyNURwNVNrNEF5R1o5WDh0NmZidDVYNnJqWUhRUUd5Sjd6bXdXQkNZWjJocGRBbnJuLVhUa1RJcklzb1RaSlNJa1ItaXNKSE9DOWJ5WmxCbHRmZHUzZEJGaUF2Z2xKWERpYk1Fa0p1VUpvekhPREMtVnc0WHNvdU15ZFg0SEExdE5VSEdOSnkyRzNEUmlqNTYxT3prb09YQmIyZGVTOHdFT3hHXzJ0bzNVX252dUszMTFxRTN3TUhtSU1sajFXTF8wU3daclN5a2Y2ZU43c3RnT0JkYlFuWmtTZnZQRkptRHhsSnY4cjVlRGg4Qm9lZ1kwTHBmNGx3NE9iTjN1cE02cWhWZlhKYjlnTnlITkV2UVJjcGU5S3JfMl96aU1SOExTVzJ1OFVBZm94TDItcklJNU5uNWNmbEpFYVk5TnloU1p4XzRLTVJTZVFoR3ZWR2VjZ1BjRVRta1l4WU5uZWgxVF9JOE9hYm1DRnNIN2lPQ1A1UlE4dHBzYTBYckpBWF9qLWlvcjZ6MTNHeVMtVDZib3hzUm1hdHVhRDBESUxsYVNXTERfTnl0MzdHNlcxQTVPM2IxdnRLeVFiNFprbGtITUpmblYtWjZSc1RkbkR4U0p3LTRsRE1CREVKRDA0cG9WVDNUYTZMOTBsRnZTXzhsdGxFenJ0dTZTUTZXQk5rRVhkZlR4dUhjNGplNWE2SFdXX0hJQVZNV2VhUkNMMURmekkzbWt4YmpNelIzdkVyTzNiUFN4NExUdTNLcFUyazN6Y1ZqMWxFUUFZQ2lQVXRpSE1oNkZWaHA2TW1qNk03RXFnTFRMcHFKSlV2Vi0yYTd3ZVZKc2VRbnBWRFBIUDAxS1o3NFRpNjNnX05vbThXUWFJeVhvVnNWcWxNVlpzVGZSb1k5dDVqQ0xUZkFVMjhuQlE5ZlJNdE54Tk5rSVZCdWRCUEN4UHRXdFd6Ui1JS1NXWFZaSXByRnljWXotb21FYmhjeERpMVIxYjRMLVVyeVhZLVlyNTk5ZGFtTGF5RFBmeW5Rdjkwc2ExTjVvMERkdlVaNG0xc2FGbmRoR3ZPcDJzLXVUemVUVTdzdkZuak5oNFA4eEhkc3l1RE1MSTZGdXNhS2xaV2NoM3VYM0FVMjFmWEp4NXdRQ3VaaE5hNE9vN0RveDAydEkyT09QcW12bkdtZkowMG82S3ZweldJdFdzU2M2ZEM4UGx6YWJQT0MxNGlzNlRwTE9VTERhVmtQMUd1ZFdrMUVmb2NiWHFBSThlQ1RWSTFVcEdOYk9HQ1ZTVFNvVl9yamg3akVQY3VScmswWVlBWVRXd1hha1d2NzFMQ1BZdGJITWF2M0ZvSnZGSS1zZkhQQmRaM1hHNngxNUtYLTVrbnpmOEt5cXprQUdadDV6NVQxZkF4aFdtU1FiRGRXakxSNjZaY0dQaUR0NmRmT3BkakV3eGwzVkdCZFl2SGU1MktGOFhkSkpLR0pCbnR5MDRfaGJ1dkQyNnRQX0MwSFpfQU9GLVF2TlNYYkIyV2IzRXEycFBVckgxenpsRjJnZmd0a3VGbGZJUi1sYTNFOUJiM0NranZLMnJGbmgwdEJlTy1TX3dYelRPaGNuNWtNalJMcDd2WTlRcHJxeExiLURpUUYzMlZLMS1ubzFCT2lrWV9qZXNDbWdxVUUxTTJkaklPT0J4TmZzRkJYZ1dfbm5SdzdCRFdfMVJoU0FkSGluenNQeHNuY3pKcnk4SEVIc2c0OVo3ZmJ3d25Ud2Vmd3g5X0pfRERmakZhcVd6QVdpT1BRYkkwZTNYMzk0REFrdnk0TUlhYWFvd21JU3llYWpKY2poZHFZaUU1XzMydU4ySlB6eHQ0a2c3N3VmUFZZTDJPQlhCZFltb0xaTzN3R0hITjlQQktEalhIWFV0N2hMRmRsVjhhcW14QjdHVGJJYkF5Uk1BS2p2LTdzUGt1ZWlyTXMzaV9KNXBsNGN6TkNEZEFDY0lONG41TkVZX29NN1ctaUlibUIyWFZBczZuMl93X1IyUDJpd3I1eW5FYlpMT3ViQVlOeGUyQjh0b3dsRjhHNXlVdTlYMk50SVJBbUVIX0NPSzRXYjdWOEN4ejRTREZwZTY3ZXRzZjdtQ2MtcHA0YkNTYl9qb1F6aWx5S3ZqX1p5R0tEdExWWnhVZVpqQk9KX0lyc3JGcTFQOXhsTmNqYTdqS2MxWVZfd0VMblVIcUdKajN3OWh1b1ZpM3pPN3RyYThhdmVQUlBNeXBrZXZ0RGZISW9LbHo3UWtRWElqR181VlZqU0p5a0wta1NvVHZFMmlhYjQ3bVNLRkZXMVZ0VlN1SzZEV3F1QkxrQVJ6S2U3aWRvaGpLTE1BdkcxcE9OM3ozRGlueGNKWE11V180aklVWkxKT0YwQWp2RnRvQUVKWm9YQWtaVmh2TmNqVW9JSVo3NW9meWlWNlNPczh5enZ6VW04QV9TeEROMkZZeDV2d195bV9TdElPYk8ydGFDRlJZOS00Y3NOcXJINzRMS0xHaDNjUTZZMmtzVE1rMTBvUzNJNWJMOTF2RWxQV2ZzWkI3QWdPbnpkWERxX1p6WUx4a0l4Z3NGVGV5eEFBMElHSVdsdW5xZzFoMGd6N0x5Y0MxZHJBcmFqVXUwNkhhOVI4VTRkTlhhR3lsbjRrV090OXY1eGxlZFltbk5yaFY5NVpkdnpPRmxnYTFVRVBVNVBLc0MwYXdXbU9JU3pSX3RhMkZjRmtnQUo0eW5ybXNKU1BPWlNBVUZlMGRvc2Y3YXpIdWozcXJBbC1jTm1IOVlRX25BWlR1SHQxOE8wMG9admRJLWpFblc1NzVUYld4d1hZN0hIQ3l1bVAzZC1pRWlrTktjd01FOVo0OWpUdVZjNDZrV1o5WWlScVAzSHpXV3R1NGN6RXR3aUtNbGMzTEFScElIQ1hISlhIbHh0V0UtMlBnLWJ3YzNuVldTSmlNNFUzOFY4YXRFM3VWdnZBU1lfU2hwM3p0RVBuNHhSQnVVWG5YVE9HZHBhMXJiQlhoTzI2U3RvOXNPWThnNVE4b1laaVloTllHdTJfdHdsUkY0U191SExCUzlwQnlTVHNXQ3RBaVdoWm85Vk80UzdnLVVBSjBVOWhEd0FpY0NyZ2x4RDJQbGlIMC1Ra3o2LTFETFRXSWFqZl9pSkVyQy1vQ0VPOUJOODZXd0NvUC1RdnpkNTdrRkxlUkdXV2RLdUlXbFAzVVNUekpFc0F6UTN0bkFIMVR6WUh3QXJyMEJPcFRPLUtWa0NjakkxYmtDeHAyVTdJSEZ1WmVjd0NDaWMtcVVfc3BQM3lWbXprd0FlblB2R1B0ZkpxM2xNaU9FcTFJTGZUdVFDYXFpbnQ4dDdselNEd3l1aWtfTGVwZ19PdmJXNGVMUk92aVhCLU9qbEpnUmhSVFNIVFF0Q3N4XzJiTTdZbm9XLXFYak85MTFTV2tVWXh1NnhOUlloZXNCWHo0ZHR4ODVoNnJ5QTNZVUs0YmF0bnF5eVVjX2Y1NUN4UE9iUlhWTXphXzNSV01uRk9WaEpYTWdiamdVQkVaUkhGVHBxcEVMUWNaVjd3TjNNODNWVFB0NlJfNVowMHdWQUVIVno1eV9mcEFRc3NlV1dCUDZ4MmdUYVhFbVF0MmZVcWJkTzJkRk5sQVhHX1Q4aEFSaDZTMTh2cnpwNURHSU00RVlLdXg3RVdQQVpfRk52STlNTF9mU2xoMS1rSU1aS0xYSEo1em1BWWprQmtBbjlwYUZpS21hUXVIakVDOVB5V0lSVXhSMGlrNllPaGlfWS1QbWI4Vzk1Zjk5dE5XY0FweGs0YW52R1dUanBmNWpzUXByWXZSZi1uRG1qSloyc19NNlFMWFNWT3lWWkcwNEpqNENpZm9tc0E3dDEzMFJQZHp5ZWw3ZjBJUFdjZTF6RnZCcnQ3VXZndDNsVEZuN2FQLVBVN2pnaFZNSUN1SXZLV1BTdUpKekZBRW1PNVdSYkozWWRZaGFQb3prbGpCTmpXbFVkX1lHcXIwTTZlRVc4S2FLX2x0a2tOR1JyWHpTakJIbEYzcTE1MEdyTEJxX1djeFJYRk44dmFOOVhLQ2V0Y3gzYklhR2JKUVN6LVVGc1FTQWc5ZEpuYWR0cE1qWnNaOUdXV2tWbWgyQzhpYjFWWHZhOERhTzJTa1gxV3hvcGkxQUNZcDZnNzA0SjF3ZDc4SHFnUmNKcHF4YnBLNllleVpXT1o1SGJEdmc5eHpVT0I4VFoxQlM5TGpONHg1cWFGanh5X0ZFdzUxVVF3R1dJNncwZHU1dGhJWV92VUtCQzZESWgwYTdGQ2ExQlgwQlRBN2tteUJXaHFZN3RIalQyNktzNDBOYk5ncTdGRHlWQWlNTGo1TGQwV2dzU3g1NkJ1ZGNmM0hKdzByRkxyVmY4UjNNSFN5TDNPSDB5ME5mUWhnMlhkNG9qUENoSDh4bUhWdTl0d2dtY2d4VWFuMnhTRXJzdGRlRU85QUptR0dvc29xZ0JMQXBxTGxnRk5ITEFyaDBFbk9PV3RBMVU2QjFnUUwtZE0xRXRhdnAzNkNEVmlrUDZwaFhmSUNQV0R1NGRTVjF1NGFsR0VqSnNpZkJLTWxTRENRbDZVbER3d2hqbllUY285bXpHSEdEb1Zyc1pkQTgwdENURmRheUY3VnphM2FlM0M0MlVlSmM4UmRqTVJNMnBvOVB0a1c3ZmZXQUZXbFJ2U3g3QmZEX25OIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJGZGUzVUdUOTBjbzdhSWZYV3pmV3I4SDlKWFB0bmRfdk9OWjl3ODNLLVJzIn0",
          "envelope_signature": "qC_p1CsPSN799XKSsgm0IipZ5J0KZqUBkRr6XOTyTQk467O8trWJIELP2sOXJqNCE2ar3VEXA0t2gw-EwAjgCw",
          "message_id": "55555553-5555-4555-8555-555555555555",
          "nonce": "KywtLi8wMTIzNDU2",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000003,
          "version": "v2"
        },
        "ephemeral_private_key": "WltcXV5fYGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHk",
        "ephemeral_public_key": "Fde3UGT90co7aIfXWzfWr8H9JXPtnd_vONZ9w83K-Rs",
        "hkdf_info": "dGFvLXNpbGVuY2U6bWVzc2FnZTp2MhXXt1Bk_dHKO2iH11s31q_B_SVz7Z3f7zjWfcPNyvkbzYQ5EHocz_7At2SeeKTXRIazlhITdQljr4nUewXK9HE",
        "message_key": "_uk9MW-P6uO_SsEtOJv3YtqJcPAXTGd86DNeJQ0wLB0",
        "name": "4096 bytes: past 4 KiB, a multiple of 4 KiB",
        "padded_length": 8192,
        "plaintext": "VGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIFRhbyBTaWxlbmNlIHBhZHMgZXZlcnkgbWVzc2FnZS4gVGFvIFNpbGVuY2UgcGFkcyBldmVyeSBtZXNzYWdlLiBUYW8gU2lsZW5jZSBwYWRzIGV2ZXJ5IG1lc3NhZ2UuIA",
        "sealed": "RJMppojACyQNEUJgNzHr7gcPRKiWmGrqBzHI5iyU35yhsm5g51udXCE6WvqyMUZiqvj_QjEoIXEM55halw90M9R9Z2RLorTXWkCHL5pX9oBaPr6lZpusOPN3V9r82hg50rsKay5B6q_Rr7HlHQZiHxVg5bAnQ6Dz9cziS534EGZy1RDXmQVLDCe8cxdCoyKTOcOSWmc-GuZES21NWeS3Ht9AB7uPAYf9eGfmi7GiKlhlC4Bp_8SH8crYw26JRoFjoQ_lyLzuaGP7Q1QqEGU1juENRdQKNS_FpiX970zFvrEc0MKfSt1iTk6_ZXdyzKgRlxft_2wSXyjnufRue0eYHhdY4q0GMNiINKsyvniN4l1ivsKJbm8cY5eZnse8VJ5q2mhWyd5nGKxIHT3PWJ2ugse8UpEMDtDykfTzKFZ9C7vK6oGtFnK8GTv5ExXsEyBrCoRBjN0ldZRssTaMLcmqt2oPXLCWE12dWmEQ5-GJA5_drnPqeSLNT4IzkrGx01AjZGAVz3gCorqyyNr12BSAZuHztTUHdxZao4Cjgioufn7S6xFZ3vzGaDwMD5-AlUC_9myOI1VlMWlCCs_5z2x5AW3qeVZsv1ogaNXKgu8Zwq7IsNQ797JRoXzJrIvzbvULkwMNZ-Cdszr1zAvmJrOJibGzQaYHAZ19KLqPoIYi0KB8i-SDzGh0zRMYLsISlMZsXwqtrWgxBbqhWS0qTPw7Gfjq0ZPJFyaFmCECT_SnUmxjHU45UybEAKffMfR19-uAoddvo1628Fnu8wWJg1k_57it_nFXVL10cHzxnnZaif8aEqidRe6_j2P7wCgsX80rO1gLBJxX5iqrOtm4v7Bf0i05YqZ25B2jSz_rbe_MlMl7bTARCsVd232jSGHWT686IIkdF9QpnFwiyfezLY4nLifwN9BKDleqYUffHxbmYctuJMyaNrjSM4yJOBECctcFL0WzZxmbGOYK82d8oSnA7VMeCAVw0KIxI5NejATfhfy66ZeuTicd_8NLwaOXrGahRT1uNzdejOKLRl6hmIImhuQNSW7mj3fxOcG5AcEjhr31X51V36Fi8slg0LwZ4AY4-gKvlBcEc_PKj-ygaLJpYFWIPwlEBnBgMvH_bJ5XZR4YXP1w0t0Sl3ZW8Tm3PhZqbd0Fz9XjsXxoMmU6sLVLCOeyJnQhmrt2r6ywLMD3shyJaAq1kphKK7NPlNbXUXEe1luwmT8-HrXccc-kYTECMVIgDhsgd8TNsY-PAYOZxe7gKh9Jn1A_Cx76zP5JeXJ2pNWSg5MJylEXZhcfrvaYf25svuNRsL9_ad413cELDPz1-S4mxsRvD3ufq6Pj9JI8Ik8r-tW-sksSWpK29qkJbjOlj48K5I05oHBCKtZMESPOGCK0fKkqWeXwG3fZknIYuyCmemO8QLbooNm6fcBF90_gIYL0ltx5aOxV_l3iODFggiWdSczKgLb0fsWwL2fpIIb1Tnn2_uMP3ExU8jl2fSIMzthpEIBz_ItVQYyFEE-bv5J9oUYIkGc6XGXNoFvkTMX0f0MCtSKk2httv0sE8Ery9ADgwtVVvi6vzzpNv1-wda5SuoI-lBZ9rVxuyKW-h-cFkVgqrC3H_MpDQqAEDbPI13DKz270hkc4PxiY-gFp1FeaqPVGLHiw9nk6V0GtWncBbpikXzbEZpMGqRTopQk9iNaleAUdZfJ0VxeE83uyQ2p6_OLW4D32OCPO3zUAk__FinCEHmzozdps_lORnvxbFczFSNAXDxKJVUI9tGqX-lUC2fC8oMu7SO4CSyMPvVBZUZJKLpk5_6O_YKMag6neNTli8rhgOUOb3P8oGEexm6MGvV8Y-MgFxwBJi3p0TpkBoklJRur3_YioWRTj9tK__tsZcZkF7dHcjENWxsD27SqBsc6zuJigNJWKhFC2kmWgtHCUQWIPJqzy_njhyK6-xJt8rNk17RtZigHoopDaZiGqnWhL4R_0yABAn4FF16GBHs2MtIPLi6KiA3Cv_D_ESCUEzPusRbCDdtle96WwFse0-8BGirvUbKjcMqemYrBZGgpP2dYYSG2BJiZDeoLtM_hRdibTo_Ytg2hsR_wv4gv7_IBltCCYCP02_i2Rv4wsWL9WxiaPn2KkVv4TccddPrX2Gff3Aicrx7kdDSdUKwSSCot3vRtrMHjDflz2jl5s9lggjKNC8v77eUu4iu4iH_FKVs0kBBPPkxwXqj9LW_53EY44geQM1LlzB8adWrVPGYkUDjArXeeF4MTtZvxB9NBNvKUX3Sy5IY3C-3zQW5qeCqwMmwzj-EsQVA44NWIDzy5JOpOX1FmmAlyiM9_Qz0X2_Ttruou1BQh-Ayq9KtU8IjCcLCkENpVMJzLmpf_U1VvOCITPtNGI1HW5cCx41nY6uKnmBMLNgFs8ZvX9mgeMnrI5-flvg4UatEV3AxrX-Pyc4-fIZz-Oc_U5l4QX656U8mUi7CxksDkEeAHicbygUH2-ziklfFGneiZbmxzht3UV7KKUe1mtEAxDXVgKVtWal2-XF8PTHf9IRYQAH6eGyjd9osCJGemwxpVvjtJTrP_xptIld4hONcQ6bvCvFcolYTjkBhWwLXLNZQvl9IoS2ay_ZlYu4RFaQpv-WhiVFDpOij-phgm3w8pyQbeDPQvUsGMr3_hifTTH9yMwjp2AmP1hak-KVNHPUC7wUqS8zonOdVMXO4do5WANtLUYc9ozBXfTgBboByUlfuXvH94_7qr3I6dVjOT86EMAxxX9vZoJjivBFX3ugYq7WVvRfAX6ckLcR0Bj6CmlfSw7vHr4GNQUmKLQGAyjkSgC6j3bJZ5f0SCKXlg7AkafpS8o438we9mPjhMxz4r3W_cmQcm1-V2mZsGs5ncGctEoBApnnMVpq0SD44wOPBXUcdHaShNhH8CmqBQ1BDky1uypdazyjz59L8llgtZA9TjmmXeqNg8Dh4DTF9QjU6HpTRgQo7h2sIYSchVUvt8NsK6Qg_5fY0aPHyYqJ70goRmhF-MhrIGwy7DHMwjMVLmWtN7TKzCAHHXQei_gU7I1BQbaa9mkdf9WDFPxZt8n0jgL61JwFR15Py0OeyovOCQKlE0ND33w4FBT2U6L7waJp7tVkcD9HP2Q0-MBd5KJop_b2lN-1xLZh2bRhbLEuTWogyNUBxXHpjyEmtkgZNkNGrcDeYVTyIakp_qiS4NiojMvgYgCSDoZOAv2Yg8qHzC_qo0K97Bj2wlpLvBpHeyni00IZF0LVD2aYM3SaQRsmnR1JiPmHNi-3OsGh_5Y67sbTSDtUbq20C7SdyWTeg6lS5J43vHkdM7PTH6NDCKRLaiNbFga4IMuons4y4zUx1upblqhuPHDjhsTNPVSzs3nxQjwtzn8LDgowOLsuWk5KU-lGQKVz-yebYEoeWpZmBjFVDybOUDQ5C0Bd34bDIFlgBNZLnyUkHyfp6bU9xpDAp3RJ-mwXwl54TcpVD8yARApe3SEfLEVEaOyyjXe6ohwi3qsiZhp8qzFmKNGb78Ymmmaygd5He0aOGKmUch_-vaJkY1jCf0JhNHMi13jo3Azy5zurZ7JnoM4qeLqX8SmwxZwihPq1Bf0l4scqjSfzaKbXl_jyAOkUbv2-hyu2DsJSufD0zOaQ2YLI8YzJ9UUNutKJC2Kj4iW6xahiAwgz_DSWfYtqQ7YPkWKvf7tIfQd_F7QJRY1C42a1R6NZ4IL3fvBVPO_ilI2gJuAtYvOLXa1U8Ijqs37Eyd0LalqOkIgCAjVnyrolNjssoX3Y9z7kePrQHGqB0trEccKOcZpJ75gUZV-GDE_oFWf4nd74qlsOgmZLUJH9apPW3NJ_O72msoL0nqdDzCdalxR98-N0AAolW5RFah_IVqCORffaqzpbNdmoZRINZtIshdTg_admaeFw4iV7kw3NbCJGG_OuyxRaNmM21OeFIkqAagQqg5TakURvKcBjFpBcXK4mdt1-hgZD60OHWRjVrf2gayhjwQWeSYJ-zklrSEHwHkOSCjnPP_4PE382K9u7BY0xbUzLCCD8Q34ZeFIuKDhxBOTPDmXdavsybGbTwE8q4P2gVv3yPYjAjOFWD9m_BpG4Q38LICHJqOhe6HPEiL3UCkePteVreci1aRc5vk9OybvDJeMb2CJNOckhca6hOW_Yw85s_8FNOPG4PcPPplhhTQp5BYf8odnZy3DlxDbofhlBKjFPCudNgjbalBfhklriaRUSPWUqPbG0sU8rJm4zruVl4kmihglcdGLJ1lKMwjwZBH_dIjMZ-rMV8b7AU5v02VS6Lj8Zx9NeNuAme-RNhB6an7AgCu5bRvHl9iilAC5djHNfKW-mXYYcjnhv7qY2d3ZcRA3rZb-MS0GoKFlZfhRXaAguiVh00WNkjbsn1Ts-Z2CW7aViJRlIo_fnU95WY6NF3WWHI04TFUVjCbOtJRGzzOllod3a5A1LpNiiRXs8rmDxQhvhpFEPsdoK9AgxfYTRvSMGXn9b_I060f8qV6h_EVMVSSgprWgxkcdUtUYxeC1bjt-GlEk244sJyaBYWa2Mz2YpNgaCae8wuYQbtIYRl3yDK5zOsgAqDPoIm5kJ4JrofgYI98msOYHL5IAU2GWz9TX6M_hfSN7BRYlvmUDx3gmqd9d-mXq7iRhGckVKxEnugaYHW_6E6GG6B1lS235_7rdgGoblN17ZRm0RAtESj1n22rA0VlTeyYDDuq40UT6oJv3r8CI-k33DRjyhSPlwAkIpSPc2EgylPkngliUd1Pe5Fz-aOX_V0XS8rxw5H2c7jW7D1PYtTwn2x_bXd4itOun2z2_CGoMQGrT143-cE7J5yxu9wKf3Htu3ZqRrTd-RtTZ0HXS681l7Ff1HRTtuN8Xho_onFbhm44NFWiloO87zeI0Qz8UYrEyekDRgiMeoVA1_ov1Rm88DLBLIwx4tbyu8cM_0lDvCL8_Own9f4IRYm4wqs00Vn2wU01c2VKnonBZFSVxulqUGfAg6_vsmCGQ9Ck9d3XRWvfjHUMgqsD6hQqqiL43csQhlaBy88ifmeeUAlwKTKiCyHjctv5hezc-R6h6KE6YLuw9AQJjbH2nMZRpWfaUCtmJvTRTpfFaVPdm1_VEgMqVTQcwTNz-x1edW07lwQn8FVqTcqCt37r2dCHMV0zjicObxrVAPhjPVV5U0CekRKnt9S6mvFX-9QBkpSu2OzgItjNvnHxq7jAt3zL37BKUxa6NFWVi1jtyabthPx_RbQ_be2gnrVXj-VhVrCzH_NIV7Byg963zNkKoz0LoXhwlHl-gniIQtonxWsYaKH2gN-nXEkOKkO9-ofJ05lGLt2WDu--VL6XfOO0UNCckCdmjYIqf_VWDMaRZJiaZeAn5pjBvn34zRzUsRvxvVYYV44DHLg5rLKLf8Kp-r0Mf0CyXLS7Y5TKrrprb--d3O3E7k8rZPDKIV3OG1-0AefYt0Do0R0TXiJ-QQ2iPCa4h5DWjGu21Q6Cb8KFbz_eA2knqvkLRzNMVjnjMkVjQIgCaFzLHGQjlKYRRjicJi0xdUTv2BWgtt05tjS6BEZt5XaauUdhGrcAiJX0eHRj9SdjUqq0Es2GH64olqcVHsdH3y-2yen4hw1zZ9bP-XpfOQ83zoq4rSne7OhCAQypjb0ThbI6pUegvdt4AKHs35KfMJEQYjD2UiXnAw-cibFW5D6ebwW_HZW7FSVEhOOUiR8kHosr7lYZTa742Zn4Gs8NzBBNYhm61pWQ6TCyv35mVWy1u6x3mkMprJRABquSEMSw4Gi6UGLO9iccXqy-bygvJbRZ7Jl51RKDYbM_F8l2OREMJjIw--PEK-U9E3veyEgb5TDns8UgRxTeel9jEzyabwKL5xUii2s_2LQzsb9gfi3HOGvFQwF2gNyjd1va17ypsNT9DVVLwPnr7SbzY0BTWWHO-OYVw6_-OUPW4b_g6SOFOTbwWtKcWbX8Mbpn62pWe0dywbB5foppZmRNPj4g0yFlMEHz9XRaTt7X5ZjkTQKI564N-tUS_WN7LwcgykE0LCnDayvv68DIonGq6xgHGUd9bVuC1KnCcASoXXiHynJR-oEG1RyWmqjAw8daDWMmTZt8MLVkbD937qFYn08eTuD1vJEkHPH8cz9rG0aVK3-nmbE-PfDc1XzBwYH9Q7K1a8FnNLTQC9qyzO0H1K2PJpuT8N7b_gA31iAMF9xuADyn40PpeQ5AvtRlzVa_dPipuNhQH5AqQnrGjEMN2AZmKbYA8l7C4VhYSJvD1iT7CS3d2OvYId0lKpk7RUXRT4Vzlsv8oYBdKiJRneiDVGKAyx4g-Vd9Bdt7eBTpc2O9hb8B6KqiMcsivQHrPFa3h4mnnRhi0jJ05v33UzbPiN04w0vmh2EkLrplsXdhOFZEdOh_xR1ixjLCTaeiHylnmmMMopc-MjbBut52SLdQbJG6P3ZqJT7s3uESvCpggkeqPzHTZJjzKFVYYbF9YFAukbw8SA2nabivaHQfDVmq6y3x9J5dLCJtDIyDJqZ55Mk6ZyJTXFvjMYtcsqnlniGe1O2Gn1zszVdEB2EkGcC8kT9z9Nzhtkb8q-GYChK02dXQuBzNhMQXuWvfKHaMpEJ34oyk1pmgTiKIYOfRIREQ__IdIT53VwyAJnFu_E77il0YlGhwOCe8xqW-KYPM0TIB4HZ1qN_jWHJOoOhmTf3hFWc8HwmQnbIZ3LZn-G6qTNnfwynxY01mLwAAF_4svpn9eldrQNWJG8K1L_ZhCs5xgjPWCYx2oIIzrT70f5vQkKHOPsD13O8oUVFuBtqtInMTqn436voq4jP5-Foo8bzEF0Qa0xpQevER1Cvn8CscVgWTCKQu5rXSpQUGJr4u8J2ZDwsGbZ_Vj9pLp9kzlflysQP6B5U-iMHIMY6ZxnNVALQNNS1-PoAHcGLhWeN5qvaCVVd_vJ32vL2bAdFMTFwRhdnQwRRMDgwdWZp5Zcpxm-fHIyXne76ELBKl1DMsdugaLZBSAD44YpK9NUanvPzCbmCWbbHiCIE18uxGMB8j9_W6wZmlF_dJDl7_JeSJAXdlRJhHhHqtihurvTfL4Otq-_HY9I3SnpmmNBexq-R6QKf13QDyiOyf77183k0qrsZ1j5xXhv6B0yyMFygATPXsIgWtJsoZm9a90TRqKO6ZF3iN8LyC-0St1LADAKhTMKuEC3NR5YKaXgqktYZ077DJu1QzTwXIpPOjJkzAhKCUyQvD2QkUduIkrtRrD5spe8nLVFDfgnVOFs2x2O5KTWOtM2F2wdTYlAY91mCQbrYNy5YMciWY8782J2M49bYSaS4cj4tY3DEMEhqSq9vaGmPL_zmPNWjpxvWltZtA974PIWHy5CTNYrDpkGryfeaRMSR3s1UdROGTQnuhpBMZCN-yLJpLl_D_SQCK4ur5lNQKZsDO5_v25Dp5Sk4AyGZ9X8t6fbt5X6rjYHQQGyJ7zmwWBCYZ2hpdAnrn-XTkTIrIsoTZJSIkR-isJHOC9byZlBltfdu3dBFiAvglJXDibMEkJuUJozHODC-Vw4XsouMydX4HA1tNUHGNJy2G3DRij561OzkoOXBb2deS8wEOxG_2to3U_nvuK311qE3wMHmIMlj1WL_0SwZrSykf6eN7stgOBdbQnZkSfvPFJmDxlJv8r5eDh8BoegY0Lpf4lw4ObN3upM6qhVfXJb9gNyHNEvQRcpe9Kr_2_ziMR8LSW2u8UAfoxL2-rII5Nn5cflJEaY9NyhSZx_4KMRSeQhGvVGecgPcETmkYxYNneh1T_I8OabmCFsH7iOCP5RQ8tpsa0XrJAX_j-ior6z13GyS-T6boxsRmatuaD0DILlaSWLD_Nyt37G6W1A5O3b1vtKyQb4ZklkHMJfnV-Z6RsTdnDxSJw-4lDMBDEJD04poVT3Ta6L90lFvS_8ltlEzrtu6SQ6WBNkEXdfTxuHc4je5a6HWW_HIAVMWeaRCL1DfzI3mkxbjMzR3vErO3bPSx4LTu3KpU2k3zcVj1lEQAYCiPUtiHMh6FVhp6Mmj6M7EqgLTLpqJJUvV-2a7weVJseQnpVDPHP01KZ74Ti63g_Nom8WQaIyXoVsVqlMVZsTfRoY9t5jCLTfAU28nBQ9fRMtNxNNkIVBudBPCxPtWtWzR-IKSWXVZIprFycYz-omEbhcxDi1R1b4L-UryXY-Yr599damLayDPfynQv90sa1N5o0DdvUZ4m1saFndhGvOp2s-uTzeTU7svFnjNh4P8xHdsyuDMLI6FusaKlZWch3uX3AU21fXJx5wQCuZhNa4Oo7Dox02tI2OOPqmvnGmfJ00o6KvpzWItWsSc6dC8PlzabPOC14is6TpLOULDaVkP1GudWk1EfocbXqAI8eCTVI1UpGNbOGCVSTSoV_rjh7jEPcuRrk0YYAYTWwXakWv71LCPYtbHMav3FoJvFI-sfHPBdZ3XG6x15KX-5knzf8KyqzkAGZt5z5T1fAxhWmSQbDdWjLR66ZcGPiDt6dfOpdjEwxl3VGBdYvHe52KF8XdJJKGJBnty04_hbuvD26tP_C0HZ_AOF-QvNSXbB2Wb3Eq2pPUrH1zzlF2gfgtkuFlfIR-la3E9Bb3CkjvK2rFnh0tBeO-S_wXzTOhcn5kMjRLp7vY9QprqxLb-DiQF32VK1-no1BOikY_jesCmgqUE1M2djIOOBxNfsFBXgW_nnRw7BDW_1RhSAdHinzsPxsnczJry8HEHsg49Z7fbwwnTwefwx9_J_DDfjFaqWzAWiOPQbI0e3X394DAkvy4MIaaaowmISyeajJcjhdqYiE5_32uN2JPzxt4kg77ufPVYL2OBXBdYmoLZO3wGHHN9PBKDjXHXUt7hLFdlV8aqmxB7GTbIbAyRMAKjv-7sPkueirMs3i_J5pl4czNCDdACcIN4n5NEY_oM7W-iIbmB2XVAs6n2_w_R2P2iwr5ynEbZLOubAYNxe2B8towlF8G5yUu9X2NtIRAmEH_COK4Wb7V8Cxz4SDFpe67etsf7mCc-pp4bCSb_joQzilyKvj_ZyGKDtLVZxUeZjBOJ_IrsrFq1P9xlNcja7jKc1YV_wELnUHqGJj3w9huoVi3zO7tra8avePRPMypkevtDfHIoKlz7QkQXIjG_5VVjSJykL-kSoTvE2iab47mSKFFW1VtVSuK6DWquBLkARzKe7idohjKLMAvG1pON3z3DinxcJXMuW_4jIUZLJOF0AjvFtoAEJZoXAkZVhvNcjUoIIZ75ofyiV6SOs8yzvzUm8A_SxDN2FYx5vw_ym_StIObO2taCFRY9-4csNqrH74LKLGh3cQ6Y2ksTMk10oS3I5bL91vElPWfsZB7AgOnzdXDq_ZzYLxkIxgsFTeyxAA0IGIWlunqg1h0gz7LycC1drArajUu06Ha9R8U4dNXaGyln4kWOt9v5xledYmnNrhV95ZdvzOFlga1UEPU5PKsC0awWmOISzR_ta2FcFkgAJ4ynrmsJSPOZSAUFe0dosf7azHuj3qrAl-cNmH9YQ_nAZTuHt18O00oZvdI-jEnW575TbWxwXY7HHCyumP3d-iEikNKcwME9Z49jTuVc46kWZ9YiRqP3HzWWtu4czEtwiKMlc3LARpIHCXHJXHlxtWE-2Pg-bwc3nVWSJiM4U38V8atE3uVvvASY_Shp3ztEPn4xRBuUXnXTOGdpa1rbBXhO26Sto9sOY8g5Q8oYZiYhNYGu2_twlRF4S_uHLBS9pBySTsWCtAiWhZo9VO4S7g-UAJ0U9hDwAicCrglxD2PliH0-Qkz6-1DLTWIajf_iJErC-oCEO9BN86WwCoP-Qvzd57kFLeRGWWdKuIWlP3USTzJEsAzQ3tnAH1TzYHwArr0BOpTO-KVkCcjI1bkCxp2U7IHFuZecwCCic-qU_spP3yVmzkwAenPvGPtfJq3lMiOEq1ILfTuQCaqint8t7lzSDwyuik_Lepg_OvbW4eLROviXB-OjlJgRhRTSHTQtCsx_2bM7YnoW-qXjO911SWkUYxu6xNRYhesBXz4dtx85h6ryA3YUK4batnqyyUc_f55CxPObRXVMza_3RWMnFOVhJXMgbjgUBEZRHFTpqpELQcZV7wN3M83VTPt6R_5Z00wVAEHVz5y_fpAQsseWWBP6x2gTaXEmQt2fUqbdO2dFNlAXG_T8hARh6S18vrzp5DGIM4EYKux7EWPAZ_FNvI9ML_fSlh1-kIMZKLXHJ5zmAYjkBkAn9paFiKmaQuHjEC9PyWIRUxR0ik6YOhi_Y-Pmb8W95f99tNWcApxk4anvGWTjpf5jsQprYvRf-nDmjJZ2s_M6QLXSVOyVZG04Jj4CifomsA7t130RPdzyel7f0IPWce1zFvBrt7Uvgt3lTFn7aP-PU7jghVMICuIvKWPSuJJzFAEmO5WRbJ3YdYhaPozkljBNjWlUd_YGqr0M6eEW8KaK_ltkkNGRrXzSjBHlF3q150GrLBq_WcxRXFN8vaN9XKCetcx3bIaGbJQSz-UFsQSAg9dJnadtpMjZsZ9GWWkVmh2C8ib1VXva8DaO2SkX1Wxopi1ACYp6g704J1wd78HqgRcJpqxbpK6YeyZWOZ5HbDvg9xzUOB8TZ1BS9LjN4x5qaFjxy_FEw51UQwGWI6w0du5thIY_vUKBC6DIh0a7FCa1BX0BTA7kmyBWhqY7tHjT26Ks40NbNgq7FDyVAiMLj5Ld0WgsSx56Budcf3HJw0rFLrVf8R3MHSyL3OH0y0NfQhg2Xd4ojPChH8xmHVu9twgmcgxUan2xSErstdeEO9AJmGGosoqgBLApqLlgFNHLArh0EnOOWtA1U6B1gQL-dM1Etavp36CDVikP6phXfICPWDu4dSV1u4alGEjJsifBKMlSDCQl6UlDwwhjnYTco9mzGHGDoVrsZdA80tCTFdayF7Vza3ae3C42UeJc8RdjMRM2po9PtkW7ffWAFWlRvSx7BfD_nN"
      },
      {
        "aad": "tao-silence:message:v2\nmessage-id:55555554-5555-4555-8555-555555555555\nsender-account-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\nsender-device-id:alice-mac\nrecipient-account-id:Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF\nchat-id:\nsent-at:1794000000004\nnonce:LC0uLzAxMjM0NTY3",
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0Ijoid2pYbDFGYjF1am5Yb2pCaGlJM0s2MDlUcWF4bFR4NVRWUXp1OWY4dlR5bW5SZHZnSDhaQ2x1eGxsQ1ZTUDRMdUQxYUd6eW92bVVvRVllUnFDd09GUTR0SkJkTXVBc1lkOHhOZ085SFQ2Wll6dFRFaDJFX0VsYTJaUEhmaXBFbzRvbW81dHZsYXY4bTRzUmg5T2NZYUNmcmg1ekRuaENoYVpsemVITUtJVTJTMklRNmxxZFRtQ2JkbTkwVHlnYXpYQXh4LXFLTFR4UGF6YWc3VlkxVmNBSHJCTDhCeHc3dXFhcjYwR3puUXNxSHRSSHpnNzlrSjVuWXhfRGROWlpoNWRMSVlNb24wRjJsSUhXeHRZY0dQdy1TbFNSNnRuVThRVWl4eFU4ZzVEeWxXRU5JRXZjaldiOEVKb0pKSXZtVmdCaUhIczNuaWc4TUNlemZwV2dYcVJhUmNUNUFLVjg2RDRGbGUyLXpMeXo0IiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJmWndrTVdVNWdsd1lsdVZfS0JsM1Juazg1Z3ktNDYxSDJwMEh1Ri1sWGlvIn0",
          "envelope_signature": "AooeUBb2b2et5TBPB-A-z1xcMY2F5jv8-C_Jm6UmD98zASLBKsmFaYswv8fV20oHBIkJpf0Fkkr4Hywk3CriCw",
          "message_id": "55555554-5555-4555-8555-555555555555",
          "nonce": "LC0uLzAxMjM0NTY3",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000004,
          "version": "v2"
        },
        "ephemeral_private_key": "ZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXp7fH1-f4CBgoM",
        "ephemeral_public_key": "fZwkMWU5glwYluV_KBl3Rnk85gy-461H2p0HuF-lXio",
        "hkdf_info": "dGFvLXNpbGVuY2U6bWVzc2FnZTp2Mn2cJDFlOYJcGJblfygZd0Z5POYMvuOtR9qdB7hfpV4qzYQ5EHocz_7At2SeeKTXRIazlhITdQljr4nUewXK9HE",
        "message_key": "Y8taMfdcq6u7fSG12A98Ipr3gbobZFJsfbGpxIoNTPk",
        "name": "empty",
        "padded_length": 256,
        "plaintext": "",
        "sealed": "wjXl1Fb1ujnXojBhiI3K609TqaxlTx5TVQzu9f8vTymnRdvgH8ZCluxllCVSP4LuD1aGzyovmUoEYeRqCwOFQ4tJBdMuAsYd8xNgO9HT6ZYztTEh2E_Ela2ZPHfipEo4omo5tvlav8m4sRh9OcYaCfrh5zDnhChaZlzeHMKIU2S2IQ6lqdTmCbdm90TygazXAxx-qKLTxPazag7VY1VcAHrBL8Bxw7uqar60GznQsqHtRHzg79kJ5nYx_DdNZZh5dLIYMon0F2lIHWxtYcGPw-SlSR6tnU8QUixxU8g5DylWENIEvcjWb8EJoJJIvmVgBiHHs3nig8MCezfpWgXqRaRcT5AKV86D4Fle2-zLyz4"
      },
      {
        "aad": "tao-silence:message:v2\nmessage-id:55555555-5555-4555-8555-555555555555\nsender-account-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\nsender-device-id:alice-mac\nrecipient-account-id:Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF\nchat-id:we\nsent-at:1794000000005\nnonce:LS4vMDEyMzQ1Njc4",
        "envelope": {
          "chat_id": "we",
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiRG1sZkhEY292bDdBcDNrR2djbGtZX205bk5VM2hpUEhvZi1KTGNwY3ZYQjF0akVvYm1lLTFtWFg0T3JNWDlWT1F6enMtYVBaSlZGdGNYQTlhMjRtekhfaEZlVG52aVVnSGJkWVhrem01cHcwdlQ2WnRSLWtlWUxWc3dTNFA1cUNoY0xpeVhibkJnTmVZaWI2dzRHSkVLcXNjVWVTdHBaRWhpZEplaVREelo4ZXdHRjlGZjFwQW9rU1R3OHJVSG5sQnhyUkpEdVNXZktkTm1DbkpNOUhUbmp6QWZZNkRRR1FpM3l1S3M3ODBpOGd2Y3FTR3JOclNBbWJjLURwWU5zUElLVTJXWTZIbzNfZ1hkZUxJcFZDWjZ0MzVlalU4U0t0QUFiZkliRjNpWjBSTVBHdy1zY3hoWk9XaVRXSGFwN1VGbGQwM0laR09lSGRCOWR2YVB4cERfanlqTGdTUWRDM0Q4YzJCMTdLRkdJIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJCMGZxOVgwZTFkRnA4VGVjNE8wNE1DbDBkM2ItU3g4T2YtUWhIcjJCWGw4In0",
          "envelope_signature": "_AwEpLY8uFHXmQASfCoa3WesMDt-War1f5XrP-PYk1IrngcBJM5KiNL-Gr2vnSeAbmWV6Zpf547tCBwm2uZhBA",
          "message_id": "55555555-5555-4555-8555-555555555555",
          "nonce": "LS4vMDEyMzQ1Njc4",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000005,
          "version": "v2"
        },
        "ephemeral_private_key": "bm9wcXJzdHV2d3h5ent8fX5_gIGCg4SFhoeIiYqLjI0",
        "ephemeral_public_key": "B0fq9X0e1dFp8Tec4O04MCl0d3b-Sx8Of-QhHr2BXl8",
        "hkdf_info": "dGFvLXNpbGVuY2U6bWVzc2FnZTp2MgdH6vV9HtXRafE3nODtODApdHd2_ksfDn_kIR69gV5fzYQ5EHocz_7At2SeeKTXRIazlhITdQljr4nUewXK9HE",
        "message_key": "VkQ3pPSAVHHh_PZ44XByheKQJ5EWYLEePiAR0YeslGA",
        "name": "a copy in We: chat_id we, signed and in the AAD",
        "padded_length": 256,
        "plaintext": "eyJjaGF0Ijoid2UiLCJjbGllbnRfbWVzc2FnZV9pZCI6Ijg4ODg4ODg4LTg4ODgtNDg4OC04ODg4LTg4ODg4ODg4ODg4OCIsImtpbmQiOiJ0YW8tc2lsZW5jZS1tZXNzYWdlIiwidGV4dCI6IkEgY29weSBpbiBXZTogdGhlIGNoYXQgaXMgc2lnbmVkLiIsInZlcnNpb24iOiJ2MSJ9",
        "sealed": "DmlfHDcovl7Ap3kGgclkY_m9nNU3hiPHof-JLcpcvXB1tjEobme-1mXX4OrMX9VOQzzs-aPZJVFtcXA9a24mzH_hFeTnviUgHbdYXkzm5pw0vT6ZtR-keYLVswS4P5qChcLiyXbnBgNeYib6w4GJEKqscUeStpZEhidJeiTDzZ8ewGF9Ff1pAokSTw8rUHnlBxrRJDuSWfKdNmCnJM9HTnjzAfY6DQGQi3yuKs780i8gvcqSGrNrSAmbc-DpYNsPIKU2WY6Ho3_gXdeLIpVCZ6t35ejU8SKtAAbfIbF3iZ0RMPGw-scxhZOWiTWHap7UFld03IZGOeHdB9dvaPxpD_jyjLgSQdC3D8c2B17KFGI"
      }
    ],
    "derivation": "docs/protocol.md 'Sealing an envelope (v2)'. alice -> bob (key_bundle_v2.derivation), signed by alice under the v2 canon; case c: message_id 5555555{c}-5555-4555-8555-555555555555, sent_at 1794000000000+c, nonce bytes((40+c+i)%256) i<12, chat_id only on the We case, ephemeral x25519 private key bytes((60+10c+i)%256) i<32. padded = plaintext || 0x80 || 0x00.. up to 256, 1024 or 4096 bytes, past that up to a multiple of 4096 (padded_length counts the marker). The v2 canon has chat-id:{chat_id or empty} after recipient-account-id. aad = UTF-8 of the canon up to and including its nonce line (no trailing newline). message_key = HKDF-SHA256(X25519(e, bob), salt empty, info 'tao-silence:message:v2' || epk || rpk, 32). sealed = ChaCha20-Poly1305(message_key, nonce, padded, aad) = ciphertext || tag; the envelope's ciphertext field is base64url of compact sorted-key JSON {ciphertext: sealed, ephemeral_public_key: epk}. Every value is base64url without padding.",
    "invalid": [
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiU0NqRkNHVHJHOEtnbS1DZks5NmpSVkVHQ1RJMC16LXNoeFBaeHNMM3lNelhBTzRoeEIxbEFpTllXZFlaS2FSdFNqbzRKSzZubklmeVRZOG50MjJ4bjNoczBOMk1Ea2c2RHh1dDJ5MHJmaHpYMHl1YmQzaGFzYW9oWGpVSzhsXzFIOWVEaEVOdUU2YXVPanp2RWNsZEpwaUZqVEF0ZGhkRzFieEdYZ3pxUEZzMkZqYVNRd2d6ODlMYnVRQldkandqRnN3V21aRm91a2VFWkhLZXVvWXNCdkhIdWtmRVFnOHJrZTVJb2ZWaGxzNnNkQWpBM0l1cUxXUXdYekZpSXM5OTFiZzl1YTZjcllWRHV1MDVYd3A0T0szU0N1WGtSTUhpb01scHFuX0pEVFBZUmxxVVp1cDNZM3VveFB4NG5pcVZFanZEdFZGTEFGOFdpaEszUE53ejM2WGpTSFp6REtGbkRlWmRvWkIwbFdvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI2d1FUNUtGbjhHZzd5R3JQeFo3TUo1a3hybmVlVmN2bDE2OXZ4LUdodzJnIn0",
          "envelope_signature": "Y-sd-YltajbrxiG64BuUajvG-f200SiqmtwAbZWOedyHc1Zle6J1-RkZrdabb651yqVtHEjilKBO-ikC9rbnCw",
          "message_id": "55555550-5555-4555-8555-555555555555",
          "nonce": "KCkqKywtLi8wMTIz",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000000
        },
        "why": "version removed: the v1 canon does not match the v2 signature"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiU0NqRkNHVHJHOEtnbS1DZks5NmpSVkVHQ1RJMC16LXNoeFBaeHNMM3lNelhBTzRoeEIxbEFpTllXZFlaS2FSdFNqbzRKSzZubklmeVRZOG50MjJ4bjNoczBOMk1Ea2c2RHh1dDJ5MHJmaHpYMHl1YmQzaGFzYW9oWGpVSzhsXzFIOWVEaEVOdUU2YXVPanp2RWNsZEpwaUZqVEF0ZGhkRzFieEdYZ3pxUEZzMkZqYVNRd2d6ODlMYnVRQldkandqRnN3V21aRm91a2VFWkhLZXVvWXNCdkhIdWtmRVFnOHJrZTVJb2ZWaGxzNnNkQWpBM0l1cUxXUXdYekZpSXM5OTFiZzl1YTZjcllWRHV1MDVYd3A0T0szU0N1WGtSTUhpb01scHFuX0pEVFBZUmxxVVp1cDNZM3VveFB4NG5pcVZFanZEdFZGTEFGOFdpaEszUE53ejM2WGpTSFp6REtGbkRlWmRvWkIwbFdvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI2d1FUNUtGbjhHZzd5R3JQeFo3TUo1a3hybmVlVmN2bDE2OXZ4LUdodzJnIn0",
          "envelope_signature": "Y-sd-YltajbrxiG64BuUajvG-f200SiqmtwAbZWOedyHc1Zle6J1-RkZrdabb651yqVtHEjilKBO-ikC9rbnCw",
          "message_id": "55555550-5555-4555-8555-555555555555",
          "nonce": "KCkqKywtLi8wMTIz",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000000,
          "version": "v3"
        },
        "why": "an unknown version"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiU0NqRkNHVHJHOEtnbS1DZks5NmpSVkVHQ1RJMC16LXNoeFBaeHNMM3lNelhBTzRoeEIxbEFpTllXZFlaS2FSdFNqbzRKSzZubklmeVRZOG50MjJ4bjNoczBOMk1Ea2c2RHh1dDJ5MHJmaHpYMHl1YmQzaGFzYW9oWGpVSzhsXzFIOWVEaEVOdUU2YXVPanp2RWNsZEpwaUZqVEF0ZGhkRzFieEdYZ3pxUEZzMkZqYVNRd2d6ODlMYnVRQldkandqRnN3V21aRm91a2VFWkhLZXVvWXNCdkhIdWtmRVFnOHJrZTVJb2ZWaGxzNnNkQWpBM0l1cUxXUXdYekZpSXM5OTFiZzl1YTZjcllWRHV1MDVYd3A0T0szU0N1WGtSTUhpb01scHFuX0pEVFBZUmxxVVp1cDNZM3VveFB4NG5pcVZFanZEdFZGTEFGOFdpaEszUE53ejM2WGpTSFp6REtGbkRlWmRvWkIwbFdvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI2d1FUNUtGbjhHZzd5R3JQeFo3TUo1a3hybmVlVmN2bDE2OXZ4LUdodzJnIn0",
          "envelope_signature": "3h7Za611RQW-LYdbsuXQAaVIzVw63hBMc3U5XgfsEMWQwL43Tx0t6zDAwENup0_6jKQBNZlu4x9QLimzCrlYAw",
          "message_id": "55555550-5555-4555-8555-555555555555",
          "nonce": "KCkqKywtLi8wMTIz",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000000,
          "version": "v2"
        },
        "why": "signed under the v1 canon but labelled v2"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiU0NqRkNHVHJHOEtnbS1DZks5NmpSVkVHQ1RJMC16LXNoeFBaeHNMM3lNelhBTzRoeEIxbEFpTllXZFlaS2FSdFNqbzRKSzZubklmeVRZOG50MjJ4bjNoczBOMk1Ea2c2RHh1dDJ5MHJmaHpYMHl1YmQzaGFzYW9oWGpVSzhsXzFIOWVEaEVOdUU2YXVPanp2RWNsZEpwaUZqVEF0ZGhkRzFieEdYZ3pxUEZzMkZqYVNRd2d6ODlMYnVRQldkandqRnN3V21aRm91a2VFWkhLZXVvWXNCdkhIdWtmRVFnOHJrZTVJb2ZWaGxzNnNkQWpBM0l1cUxXUXdYekZpSXM5OTFiZzl1YTZjcllWRHV1MDVYd3A0T0szU0N1WGtSTUhpb01scHFuX0pEVFBZUmxxVVp1cDNZM3VveFB4NG5pcVZFanZEdFZGTEFGOFdpaEszUE53ejM2WGpTSFp6REtGbkRlWmRvWkIwbFdvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI2d1FUNUtGbjhHZzd5R3JQeFo3TUo1a3hybmVlVmN2bDE2OXZ4LUdodzJnIn0",
          "envelope_signature": "USBZdj3SselY7O7RHa-fBIp2zVEMejVnQ5IeY7WdR4J1ZR3l4sulKNMTXk9E07lkdN7IJv5y1BmhesNjnLWlCA",
          "message_id": "55555550-5555-4555-8555-555555555555",
          "nonce": "KCkqKywtLi8wMTIz",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000000,
          "version": "v2"
        },
        "why": "signed by mallory"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiRG1sZkhEY292bDdBcDNrR2djbGtZX205bk5VM2hpUEhvZi1KTGNwY3ZYQjF0akVvYm1lLTFtWFg0T3JNWDlWT1F6enMtYVBaSlZGdGNYQTlhMjRtekhfaEZlVG52aVVnSGJkWVhrem01cHcwdlQ2WnRSLWtlWUxWc3dTNFA1cUNoY0xpeVhibkJnTmVZaWI2dzRHSkVLcXNjVWVTdHBaRWhpZEplaVREelo4ZXdHRjlGZjFwQW9rU1R3OHJVSG5sQnhyUkpEdVNXZktkTm1DbkpNOUhUbmp6QWZZNkRRR1FpM3l1S3M3ODBpOGd2Y3FTR3JOclNBbWJjLURwWU5zUElLVTJXWTZIbzNfZ1hkZUxJcFZDWjZ0MzVlalU4U0t0QUFiZkliRjNpWjBSTVBHdy1zY3hoWk9XaVRXSGFwN1VGbGQwM0laR09lSGRCOWR2YVB4cERfanlqTGdTUWRDM0Q4YzJCMTdLRkdJIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJCMGZxOVgwZTFkRnA4VGVjNE8wNE1DbDBkM2ItU3g4T2YtUWhIcjJCWGw4In0",
          "envelope_signature": "_AwEpLY8uFHXmQASfCoa3WesMDt-War1f5XrP-PYk1IrngcBJM5KiNL-Gr2vnSeAbmWV6Zpf547tCBwm2uZhBA",
          "message_id": "55555555-5555-4555-8555-555555555555",
          "nonce": "LS4vMDEyMzQ1Njc4",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000005,
          "version": "v2"
        },
        "why": "a We copy whose chat_id was taken off"
      },
      {
        "envelope": {
          "chat_id": "we",
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiU0NqRkNHVHJHOEtnbS1DZks5NmpSVkVHQ1RJMC16LXNoeFBaeHNMM3lNelhBTzRoeEIxbEFpTllXZFlaS2FSdFNqbzRKSzZubklmeVRZOG50MjJ4bjNoczBOMk1Ea2c2RHh1dDJ5MHJmaHpYMHl1YmQzaGFzYW9oWGpVSzhsXzFIOWVEaEVOdUU2YXVPanp2RWNsZEpwaUZqVEF0ZGhkRzFieEdYZ3pxUEZzMkZqYVNRd2d6ODlMYnVRQldkandqRnN3V21aRm91a2VFWkhLZXVvWXNCdkhIdWtmRVFnOHJrZTVJb2ZWaGxzNnNkQWpBM0l1cUxXUXdYekZpSXM5OTFiZzl1YTZjcllWRHV1MDVYd3A0T0szU0N1WGtSTUhpb01scHFuX0pEVFBZUmxxVVp1cDNZM3VveFB4NG5pcVZFanZEdFZGTEFGOFdpaEszUE53ejM2WGpTSFp6REtGbkRlWmRvWkIwbFdvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI2d1FUNUtGbjhHZzd5R3JQeFo3TUo1a3hybmVlVmN2bDE2OXZ4LUdodzJnIn0",
          "envelope_signature": "Y-sd-YltajbrxiG64BuUajvG-f200SiqmtwAbZWOedyHc1Zle6J1-RkZrdabb651yqVtHEjilKBO-ikC9rbnCw",
          "message_id": "55555550-5555-4555-8555-555555555555",
          "nonce": "KCkqKywtLi8wMTIz",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000000,
          "version": "v2"
        },
        "why": "a direct message relabelled as a We copy"
      }
    ],
    "must_not_open": [
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiU0NqRkNHVHJHOEtnbS1DZks5NmpSVkVHQ1RJMC16LXNoeFBaeHNMM3lNelhBTzRoeEIxbEFpTllXZFlaS2FSdFNqbzRKSzZubklmeVRZOG50MjJ4bjNoczBOMk1Ea2c2RHh1dDJ5MHJmaHpYMHl1YmQzaGFzYW9oWGpVSzhsXzFIOWVEaEVOdUU2YXVPanp2RWNsZEpwaUZqVEF0ZGhkRzFieEdYZ3pxUEZzMkZqYVNRd2d6ODlMYnVRQldkandqRnN3V21aRm91a2VFWkhLZXVvWXNCdkhIdWtmRVFnOHJrZTVJb2ZWaGxzNnNkQWpBM0l1cUxXUXdYekZpSXM5OTFiZzl1YTZjcllWRHV1MDVYd3A0T0szU0N1WGtSTUhpb01scHFuX0pEVFBZUmxxVVp1cDNZM3VveFB4NG5pcVZFanZEdFZGTEFGOFdpaEszUE53ejM2WGpTSFp6REtGbkRlWmRvWkIwbFdvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI2d1FUNUtGbjhHZzd5R3JQeFo3TUo1a3hybmVlVmN2bDE2OXZ4LUdodzJnIn0",
          "envelope_signature": "xd7-IyRVTp4YSZflPPVTqdYPMgnTY9Q_AXj9hB6XoZDtVd4O7AoPBnnjTI2ZLVd-BTEn8liNwti1YevL2OR7Aw",
          "message_id": "77777777-7777-4777-8777-777777777777",
          "nonce": "KCkqKywtLi8wMTIz",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000000,
          "version": "v2"
        },
        "why": "message_id changed and signed again: the AAD no longer matches"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiU0NqRkNHVHJHOEtnbS1DZks5NmpSVkVHQ1RJMC16LXNoeFBaeHNMM3lNelhBTzRoeEIxbEFpTllXZFlaS2FSdFNqbzRKSzZubklmeVRZOG50MjJ4bjNoczBOMk1Ea2c2RHh1dDJ5MHJmaHpYMHl1YmQzaGFzYW9oWGpVSzhsXzFIOWVEaEVOdUU2YXVPanp2RWNsZEpwaUZqVEF0ZGhkRzFieEdYZ3pxUEZzMkZqYVNRd2d6ODlMYnVRQldkandqRnN3V21aRm91a2VFWkhLZXVvWXNCdkhIdWtmRVFnOHJrZTVJb2ZWaGxzNnNkQWpBM0l1cUxXUXdYekZpSXM5OTFiZzl1YTZjcllWRHV1MDVYd3A0T0szU0N1WGtSTUhpb01scHFuX0pEVFBZUmxxVVp1cDNZM3VveFB4NG5pcVZFanZEdFZGTEFGOFdpaEszUE53ejM2WGpTSFp6REtGbkRlWmRvWkIwbFdvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI2d1FUNUtGbjhHZzd5R3JQeFo3TUo1a3hybmVlVmN2bDE2OXZ4LUdodzJnIn0",
          "envelope_signature": "51ZWlBBDTDm_sH1tGRpP_7Spl4c4aPmDY1PKXoUXxHycFN7yEWtQI0fjW4Ljb7H1yMM1qPTOCcOtMh4CtNepDA",
          "message_id": "55555550-5555-4555-8555-555555555555",
          "nonce": "KCkqKywtLi8wMTIz",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-phone",
          "sent_at": 1794000000000,
          "version": "v2"
        },
        "why": "sender_device_id changed and signed again"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiU0NqRkNHVHJHOEtnbS1DZks5NmpSVkVHQ1RJMC16LXNoeFBaeHNMM3lNelhBTzRoeEIxbEFpTllXZFlaS2FSdFNqbzRKSzZubklmeVRZOG50MjJ4bjNoczBOMk1Ea2c2RHh1dDJ5MHJmaHpYMHl1YmQzaGFzYW9oWGpVSzhsXzFIOWVEaEVOdUU2YXVPanp2RWNsZEpwaUZqVEF0ZGhkRzFieEdYZ3pxUEZzMkZqYVNRd2d6ODlMYnVRQldkandqRnN3V21aRm91a2VFWkhLZXVvWXNCdkhIdWtmRVFnOHJrZTVJb2ZWaGxzNnNkQWpBM0l1cUxXUXdYekZpSXM5OTFiZzl1YTZjcllWRHV1MDVYd3A0T0szU0N1WGtSTUhpb01scHFuX0pEVFBZUmxxVVp1cDNZM3VveFB4NG5pcVZFanZEdFZGTEFGOFdpaEszUE53ejM2WGpTSFp6REtGbkRlWmRvWkIwbFdvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI2d1FUNUtGbjhHZzd5R3JQeFo3TUo1a3hybmVlVmN2bDE2OXZ4LUdodzJnIn0",
          "envelope_signature": "Hmlh7jAvGxSEbtI_yvZrATK-83CHW7mFi9V0bGW8Gz36fzxTd0K09JQ2lue3x3yyOzvlfiR72TeqtlXEq-oqAg",
          "message_id": "55555550-5555-4555-8555-555555555555",
          "nonce": "KCkqKywtLi8wMTIz",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000999,
          "version": "v2"
        },
        "why": "sent_at changed and signed again"
      },
      {
        "envelope": {
          "chat_id": "we",
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiU0NqRkNHVHJHOEtnbS1DZks5NmpSVkVHQ1RJMC16LXNoeFBaeHNMM3lNelhBTzRoeEIxbEFpTllXZFlaS2FSdFNqbzRKSzZubklmeVRZOG50MjJ4bjNoczBOMk1Ea2c2RHh1dDJ5MHJmaHpYMHl1YmQzaGFzYW9oWGpVSzhsXzFIOWVEaEVOdUU2YXVPanp2RWNsZEpwaUZqVEF0ZGhkRzFieEdYZ3pxUEZzMkZqYVNRd2d6ODlMYnVRQldkandqRnN3V21aRm91a2VFWkhLZXVvWXNCdkhIdWtmRVFnOHJrZTVJb2ZWaGxzNnNkQWpBM0l1cUxXUXdYekZpSXM5OTFiZzl1YTZjcllWRHV1MDVYd3A0T0szU0N1WGtSTUhpb01scHFuX0pEVFBZUmxxVVp1cDNZM3VveFB4NG5pcVZFanZEdFZGTEFGOFdpaEszUE53ejM2WGpTSFp6REtGbkRlWmRvWkIwbFdvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI2d1FUNUtGbjhHZzd5R3JQeFo3TUo1a3hybmVlVmN2bDE2OXZ4LUdodzJnIn0",
          "envelope_signature": "nIvN6kWsoqjP9fNQaCHtq0JJjJJ_OjaMJdAzjtIJDFXc2tCw51TEgwvE4UEilThLIHqXPmmSWtoeHn3iuFnmDQ",
          "message_id": "55555550-5555-4555-8555-555555555555",
          "nonce": "KCkqKywtLi8wMTIz",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000000,
          "version": "v2"
        },
        "why": "a direct message moved into We and signed again"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiXzhBM3JTWXJsTHZWZkp4RzlTcVEwVGxRUzRJSlA1bms0LUtIM2R3S3FHeE5JUFVaTDV3eWEtdmZsV094MGd5ZDVabkhfNmJraEl1TFlBU25uSmNudWNlY20yVUNzSlJYOWRfQmtreTBGSjhya1lDZXpmQnpZVlVPWU54Zl9aOW5OUV9zYkNHN2lvZ0gwXzZhX3cxMkpaTUN0WVRrUnYzeGNXRXM2TzVOcWEwZ0tWUW03ZlJiQ2tuTlhiSEs2aHo5bEFMWE1Lazd1RFlBdFJXeG9KU0xhaGpMVnQ3SGFGRTZhTk9VZjhELVc2N1I0ck8yR25wa2R1U2plbmZoNU1QQkFRTG82dm0xOEtxU3JBX0hjTGxyMXF6aFFROExWUWlTQmkzQzZPWGRMbzV4LUlfQWJjSTlBWjZtcDA1VXQxb01wYlFITHc4aHVLNDBNTXdkanlhNS1FM19PX0JoWVppWkM3ZWlsQ3ZMa01VIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJZRnB5WFNwSzMtNnhvcDRYN2RZaHdiZFpQdWpOdkVTc2JFcTI0dmdGMGp3In0",
          "envelope_signature": "rjMiqRJtyh-LflPWvV0r-xsXzoURmaSvVXYVHl-QarHH3IHNO6fp14czeqeCZDmN00mq8zsFFtJQwYpszpdLBw",
          "message_id": "555555510-5555-4555-8555-555555555555",
          "nonce": "MjM0NTY3ODk6Ozw9",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000010,
          "version": "v2"
        },
        "why": "no 0x80 marker: the AEAD opens, the padding does not"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiZzVidEFEdm9xcjlNUEYxdzk2WDRMNUdEVThYNEoyUHVtdDh0d0hmU25aTWhjc25pUmVjMnJDN0I5aG90aXo3WWNSS0twbE5aMi1QaHRnMG5OdW1MekI4UmN4ZWd6SGNuejJTcFl5QkJHQlZNMHRUMzZjUGlVWEdhMzZ0VDFQc0wxVlBrcjRvSldOTXE5a0R0dWhfRm9DVXkwVG1ITno1SDhIc1o2ekw1VWdQWTRGWjF4d1k5dE0tSnN2Vkd5Q1I5eEdibnpWT1lQOUpyOXI2NkZlWURnTDZJcFJWZlU4akR0R25EZ3F0LXF6WU9aLTBHdlBaR0YxekF1QnVQZE5MQU9JOUJhdFZneFJ0S3hEYkYxdUtwN1duSzI2ZDUtM2RhT0xwLWRhXzRvZ2ZXTkVJWkRqNlNrWUNLR3FLMEZxODBGazlhMjZ5U2o4dWI5VW1faEN4V3U3Sy1DNE9DTnBzT0F2ZnliMFF4UlVjIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJscjcwZER1bzQtMFowbVhuUGcwc2NSTnF0YlM1bEstb2d0SDRMOU9LU3dFIn0",
          "envelope_signature": "gsHYlSLSNBwun8QE8CtvpkysDQXivzs7jay1mjymnVEHgbqnj9pgkuNeI7YONGZev3g8v-ovbkYJlT1ldvx3Ag",
          "message_id": "555555511-5555-4555-8555-555555555555",
          "nonce": "MzQ1Njc4OTo7PD0-",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1794000000011,
          "version": "v2"
        },
        "why": "sealed the v1 way (no AAD, v1 info) inside a v2 envelope"
      }
    ],
    "padding": [
      [
        0,
        256
      ],
      [
        1,
        256
      ],
      [
        255,
        256
      ],
      [
        256,
        1024
      ],
      [
        1023,
        1024
      ],
      [
        1024,
        4096
      ],
      [
        4095,
        4096
      ],
      [
        4096,
        8192
      ],
      [
        8191,
        8192
      ],
      [
        8192,
        12288
      ],
      [
        100000,
        102400
      ]
    ],
    "recipient_encryption_private_key": "Z2hpamtsbW5vcHFyc3R1dnd4eXp7fH1-f4CBgoOEhYY",
    "recipient_encryption_public_key": "zYQ5EHocz_7At2SeeKTXRIazlhITdQljr4nUewXK9HE"
  },
  "invalid": [
    {
      "envelope": {
        "ciphertext": "eyJlcGhlbWVyYWxfcHVibGljX2tleSI6ImVwayIsImNpcGhlcnRleHQiOiJjdCJ9",
        "envelope_signature": "vNlxU4Cj9u4CNc2tydSz_WuqtEYLgu3GpJ5FzX7FJHS2udvqptgD62u0KBMQUaYSUBpgatltcqUjsag8eG3nCQ",
        "message_id": "11111111-1111-4111-8111-111111111111",
        "nonce": "AAECAwQFBgcICQoL",
        "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
        "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "sender_device_id": "alice-mac",
        "sent_at": 1793000000124
      },
      "why": "sent_at changed after signing"
    },
    {
      "envelope": {
        "ciphertext": "eyJ4IjoieSJ9",
        "envelope_signature": "vNlxU4Cj9u4CNc2tydSz_WuqtEYLgu3GpJ5FzX7FJHS2udvqptgD62u0KBMQUaYSUBpgatltcqUjsag8eG3nCQ",
        "message_id": "11111111-1111-4111-8111-111111111111",
        "nonce": "AAECAwQFBgcICQoL",
        "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
        "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "sender_device_id": "alice-mac",
        "sent_at": 1793000000123
      },
      "why": "ciphertext changed after signing"
    },
    {
      "envelope": {
        "ciphertext": "eyJlcGhlbWVyYWxfcHVibGljX2tleSI6ImVwayIsImNpcGhlcnRleHQiOiJjdCJ9",
        "envelope_signature": "3ZvZ1nhs0V0QkF-QDZNGe3RsQfCG7s5rRK5EZ4k74ot8bMj9GrnpeXXFvjU4Q8hXiEZSmC1-bFwxXDFL85uiDA",
        "message_id": "44444444-4444-4444-8444-444444444444",
        "nonce": "AAECAwQFBgcICQoL",
        "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
        "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "sender_device_id": "alice-mac",
        "sent_at": 1793000000789
      },
      "why": "relabelled sender (signed by mallory)"
    },
    {
      "envelope": {
        "ciphertext": "eyJlcGhlbWVyYWxfcHVibGljX2tleSI6ImVwayIsImNpcGhlcnRleHQiOiJjdCJ9",
        "envelope_signature": "2NiQDuiI7hH2zRIr5fA0WBoPSxouEyP0nOUnMjsgKdmw50DP0i9KcnMvRTG6wD3nfkb5L2dYnUmLYxHBkS6_Cw",
        "message_id": "11111111-1111-4111-8111-111111111111",
        "nonce": "AAECAwQFBgcICQoL",
        "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
        "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "sender_device_id": "alice-mac",
        "sent_at": 1793000000123
      },
      "why": "signature of another envelope"
    },
    {
      "envelope": {
        "ciphertext": "eyJlcGhlbWVyYWxfcHVibGljX2tleSI6ImVwayIsImNpcGhlcnRleHQiOiJjdCJ9",
        "envelope_signature": "",
        "message_id": "11111111-1111-4111-8111-111111111111",
        "nonce": "AAECAwQFBgcICQoL",
        "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
        "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "sender_device_id": "alice-mac",
        "sent_at": 1793000000123
      },
      "why": "empty signature"
    }
  ],
  "key_bundle_v2": {
    "canonical": "tao-silence:key-bundle:v2\\nsigning-public-key:{spk}\\nencryption-public-key:{epk}\\nissued-at:{issued_at}",
    "canonical_of_good": "tao-silence:key-bundle:v2\nsigning-public-key:ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ\nencryption-public-key:VxR2nRFr92Q2rnS8eT0sMK0ZA8WaxSc4BcfiaYtBDDY\nissued-at:1790000000000",
    "derivation": "ed25519 seed = bytes((s+i)%256), x25519 seed = bytes((s+100+i)%256), i in 0..32; alice s=1, bob s=3, mallory s=7",
    "invalid": [
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "VxR2nRFr92Q2rnS8eT0sMK0ZA8WaxSc4BcfiaYtBDDY",
        "key_bundle": {
          "issued_at": 1790000000000,
          "signature": "kGZMH44RJTqqijyTuP4z5lkcJd2-U_2NCtITbbRXhFG2CJxppSWVUdoI9QLdoocKh14kWIaEcr4q95wgH61cAg",
          "version": 2
        },
        "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
        "why": "signed by mallory, not by the signing key the account id names"
      },
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "VxR2nRFr92Q2rnS8eT0sMK0ZA8WaxSc4BcfiaYtBDDY",
        "key_bundle": {
          "issued_at": 1790000000001,
          "signature": "EAuzbxbzNZ_h3vOVZJ1X_P2JeKRXhEIdxgwEDN3SEhDnq8kEQHEi_gSyfideao-1SVb0ixJlvqSfZs6qTPLcAg",
          "version": 2
        },
        "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
        "why": "issued_at changed after signing"
      },
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "wOTL-9PiFKjPefnd6wiUNTCD-wzY_WKMssPMpLJRsEE",
        "key_bundle": {
          "issued_at": 1790000000000,
          "signature": "EAuzbxbzNZ_h3vOVZJ1X_P2JeKRXhEIdxgwEDN3SEhDnq8kEQHEi_gSyfideao-1SVb0ixJlvqSfZs6qTPLcAg",
          "version": 2
        },
        "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
        "why": "another encryption key (mallory's) under alice's signature"
      },
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "VxR2nRFr92Q2rnS8eT0sMK0ZA8WaxSc4BcfiaYtBDDY",
        "key_bundle": {
          "issued_at": 1790000000000,
          "signature": "AERlo2ed5bUUfI2djQaZLlS0v_XGq3se94ikfFm6EEYnAWc3yCL4i2qj7uqvrrvFHzxf1tScv4uvHBvilTlWAg",
          "version": 2
        },
        "signing_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po",
        "why": "the signing key does not hash to the account id (mallory's key, alice's id)"
      },
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "VxR2nRFr92Q2rnS8eT0sMK0ZA8WaxSc4BcfiaYtBDDY",
        "key_bundle": {
          "issued_at": 1790000000000,
          "signature": "",
          "version": 2
        },
        "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
        "why": "empty signature"
      }
    ],
    "valid": [
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "VxR2nRFr92Q2rnS8eT0sMK0ZA8WaxSc4BcfiaYtBDDY",
        "key_bundle": {
          "issued_at": 1790000000000,
          "signature": "EAuzbxbzNZ_h3vOVZJ1X_P2JeKRXhEIdxgwEDN3SEhDnq8kEQHEi_gSyfideao-1SVb0ixJlvqSfZs6qTPLcAg",
          "version": 2
        },
        "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
      }
    ]
  },
  "key_rotation": {
    "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
    "canonical": "tao-silence:key-rotation:v1\\naccount-id:{account_id}\\ngeneration:{generation}\\nprevious-signing-public-key:{previous}\\nsigning-public-key:{spk}\\nencryption-public-key:{epk}\\nissued-at:{issued_at}",
    "canonical_of_first": "tao-silence:key-rotation:v1\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ngeneration:1\nprevious-signing-public-key:ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ\nsigning-public-key:VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM\nencryption-public-key:V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4\nissued-at:1793000000000",
    "derivation": "keys as key_bundle_v2.derivation: alice s=1 (the account's first keys), gen1 s=11, gen2 s=21, mallory s=7, bob s=3; device keys are x25519 seeds bytes((s+i)%256): alice-mac s=50, alice-phone s=60; the package's ephemeral key s=90 and nonce bytes((200+i)%256) for 12 bytes; envelope n's nonce bytes(range(n, n+12)) and ephemeral key s=120+n",
    "device_key": {
      "canonical_of_first": "tao-silence:device-key:v1\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-mac\npublic-key:4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
      "invalid": [
        {
          "device_id": "alice-ipad",
          "public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "signature": "uE5AV5xVql5NG62eJ1HnV_dSTT2vdIE2ezUTrEg51YBQYi8pBnWdZNYQ6FWPIFHoI-i1WbqH3fFkdt43yUmfAg",
          "why": "alice-mac's certificate presented for another device id"
        },
        {
          "device_id": "alice-mac",
          "public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "signature": "r6CmBCOsVk0swYls0sX1aBoMe7xg9kOPs_cTmfwsoT2LxD7rRKHpNsM2skBi6h1CmmWiTqzS91UbSvaqysgLBw",
          "why": "a certificate mallory signed"
        },
        {
          "device_id": "alice-mac",
          "public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "signature": "5YAC8nRKysMRfwB_KWwqI-Mmlb2Df7t3jsSd8fwC83xBfKDZHR51KXBiBL2q3-voaWP3uoiROit_M1D0pR-tBA",
          "why": "a certificate for bob's account id"
        },
        {
          "device_id": "alice-mac",
          "public_key": "6wQT5KFn8Gg7yGrPxZ7MJ5kxrneeVcvl169vx-Ghw2g",
          "signature": "uE5AV5xVql5NG62eJ1HnV_dSTT2vdIE2ezUTrEg51YBQYi8pBnWdZNYQ6FWPIFHoI-i1WbqH3fFkdt43yUmfAg",
          "why": "another device key under alice-mac's certificate"
        }
      ],
      "valid": [
        {
          "device_id": "alice-mac",
          "public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
          "signature": "uE5AV5xVql5NG62eJ1HnV_dSTT2vdIE2ezUTrEg51YBQYi8pBnWdZNYQ6FWPIFHoI-i1WbqH3fFkdt43yUmfAg",
          "why": "alice-mac, certified by gen1 before the second rotation"
        },
        {
          "device_id": "alice-phone",
          "public_key": "6wQT5KFn8Gg7yGrPxZ7MJ5kxrneeVcvl169vx-Ghw2g",
          "signature": "8IdIHGWmfJ29gPjJ3uX2Qkb5hs2MFLz2hiQo7U4JxQdIMq33Wcgl7dXEBHJUHcEbD03iudH8zmq4jGLD8mNeDQ",
          "why": "alice-phone, certified by the first key"
        }
      ]
    },
    "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
    "envelopes": [
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoidHV1b1o3QWNhdnNXSzFrZU80VjdYU194V0VRQk5rMnA0a2xSOGlZUTNJRkNrSHBwQXlJMzQyYUhLcmhZcWpEd3Q5Q216bWxzdlV2UTVXN3U3bTA5c0c5S1VCXzBHUjJUNklyQWRicElhTHB6eGFNNThEaGJzMUoxSDhxWWhSNHh3a2VjSXJ5cV8tbzB1TEgtYnpZaVZrZ3ZxUVJYWlB2Q0EyaGhNMFpZcXdCeVN5N1pBWXFaZnlrV21SekY5cTFmWlNLMi1xUnp6cU50TXVGRU9DZTNLb3k0eDR3ODlrYzhiRjgtVWpTMVZjQi02Qm0wWlUtNWM4T3p5cUV6bzlIaEh2UWRzZ2hFNUhqaERCenRucmtVSHZVY1dXdThRdDV2UVk3OExCa1ZHM2c0TExmYXdWZlIyMF9Tb2NQZDNNLWREM0NYZ1dwT0JUTE1FY2tpeHpRMFVaVmUyR3VTeWl5R2lxVVBWNUNUZ2NnIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJfekxCVUJsWmlHY2Z6OWhQckdTUU1aQzNESzA0NnlwekFRYWlCcDFmM25zIn0",
          "envelope_signature": "XVQJr5p4hftCgSKIMbI00ZcLNLaxqYSXWhjMv7qS9TTOFhT0s3t9SCKOz7InwC-b5G59kA4vraVMsvW3BdDFAA",
          "message_id": "rotation-vector-1",
          "nonce": "AQIDBAUGBwgJCgsM",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1792999999000,
          "version": "v2"
        },
        "valid": true,
        "why": "the first key, a second before it was retired"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiR2x4UjhPbXY1Rnh4aERTSkR5MURRcF9sTEpodEtwZWRScTFOSTAxbWRXZXQyMEthalJ6aFVodHpEbzVDMGhCU3VUTVg1bndUZmU4NXM5aUJScmJMMDE1SkRpeng2Q3ZjMnNBZUVRWjZVcFREWnd3WWs2VWRJTGZrWnBpQ2xJXzhzQW5FUmZQeEIxT21CUnRNR3JuNHR4WW5weUFoTWZrRGFpeEpXYlcyWV9YMEZScUdsYXZReUpGSC1xX05BcTk4LWN6dUJyd3JZd1NPbC1BUlJVLU5zT1hjSkc3RG13YWxhRUhsaFNPbmduWXlGZXlGcFdBX1lzV0YwX1MxVGhoRE84LTVtR3Q1cjR5aUtPNDE3aU1POUIxR1JZc0hfVjhlLTZpNXBVS2Z3WDEyZVRFTUZodnBXVEtYdmlicDhRanBpUUlfZlVoa2M3QmVOejB4b1dRTWxYTlVRMkE5emlTTExpa0FQeUVVV3p3IiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJQU1ZWcmVkdFk4ekdBMGstY2pxRjN5bVZ0Nzg5bE55dXM5bnFweE1HWlVFIn0",
          "envelope_signature": "lxm90kjkZuLPB7KStFyeDa2bcbwmhpGsvjmzxVKz-W05VZRuoSQifuuJ8z4UQ2_OwooEKvQ8ph5jOtV1hRYaBQ",
          "message_id": "rotation-vector-2",
          "nonce": "AgMEBQYHCAkKCwwN",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793000000000,
          "version": "v2"
        },
        "valid": true,
        "why": "the first key, at the moment it was retired"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0Ijoib0F6bW9oLU1TNjdKMG1ndFhPY3UzT1JMVXNiWTVTODBHbDEtelVoVFlRYkxJZE54VTAzc0ppdnpORjRqMHA0bFNZRC16TnJfNXE4a0JMN3ZaTmp4cl9PUVkzUzVOUVlQY2N2SGVoZ2tzdnVYRGczOUpVLXFoaWIwbzFZZGQ4eGc1VjFYSzFfZ2pBTUQxbHVES1FjU2kyRWlFNThvVWJSd0JZMDU0OTJmeWNxVzRUZU55Q01aY0RFUXhXdHhLeENxYjF3QVhuaTNkbHNCdWQyMGRhS0JLMWx4NW50c1ZhYVhvNWNXb1g1RG1ieDRGOFFhWEVNX19Ha2xjYkpKazBMWFVxYk1JcXhQOVBJLVpsbGhGZ203RmdCdERueHgtNjdRUUNGN0o2aTNIeVdjY0Z6bVpvQWtvZVYyQVRNWFF5RUNOd0sxcm9UcUlEbF9Bby00ZXNwV3ZZYy15eUN5cWk2aGcycGk0MXhjU1pZIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJXTDY0RURHZmx2MGdYd0N2andEM1JHdjFuS1YzQ0c4WXpZS0ZMUVpPZEhFIn0",
          "envelope_signature": "D2HkiHe2kRJOhevQ-CyocGZgE9qEouHyVtQndc-tAkpHKApk1E618o6iwIljCASIPjONGhXKymr1zJCH7VTfDg",
          "message_id": "rotation-vector-3",
          "nonce": "AwQFBgcICQoLDA0O",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793000000001,
          "version": "v2"
        },
        "valid": false,
        "why": "the first key, a millisecond after it was retired"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiV0EzMDFlUlhGazBYWWU4OWZLcVdqYVg5QncxZm5FcDV1b29CM3FNSzVXYjZNNEpJODc3WlQ3TEE4cHphMGdDeWZFMWg2UlF1UGt2S0M5bVQyM2hZZGYybVR1UHc2LVVLUXA5OEQzelJ2OHV1YnV6Q2hlS1REbzhWVzhxVHA3NGU3bFdNWVhTaWJWOVFzLV9xSFN4WTIwMUxsZWx3aE9GUm16cjFFeHg3b1VyaFp6ZF81RUdDZnJ1RGRTNURnM1JzWlg2N242TWhvNW4ybzltbHlrMVpRZUNuNnBLbEd3R05waUMyZjRLV2liUjExMlI3YURHNTF1dUw0SVJiYmM5a25qYklrVTZQeEt0MDkwb0U0QkhJc0JZN1NCU0RndW9BMUtpNkdBMUlaTjM5Z3JSNHl1RzhsR2tyMDBobjVWcFd3SHR0dnhDbXQ1eUJaM3gwMTNSOU5kNmtFcUVyWE52MGNDVkZmWWhrX1FNIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI5LXZfbm9LTjJfTUc4STlzUkNhTHlZaUNiTkRjV0luWllrS1B0RFNXbzFZIn0",
          "envelope_signature": "TVo1JTqdD_PvB2vHK8GOd0yf0zV9dxLP53WveeWsr_IzpjQcZM3jMLJmznHxi3OJmzDG4bTXn5EWn16Bc1WdBw",
          "message_id": "rotation-vector-4",
          "nonce": "BAUGBwgJCgsMDQ4P",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793000005000,
          "version": "v2"
        },
        "valid": true,
        "why": "gen1, between its issue and its retirement"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiaUlXbndITGs5eXQ3WV9fRFVHZlRsNnhvVHVFM1pPcjNmWnpsdDZkbU5hTGJrWHdsdFZFVUlIckFyVW9xMlZmYlpUc1ZGNzIydkN6XzUyZ3dPamZhSlhZR1ozSklZbnZabS00RFo1T213eEtGV3A4VWJoQWwyVVZqaVkzSkVzTFNROEZ4dkkzdXppcGtETWU4MHJnZ08weW56TlQySERkZktmVHRhVVFKYkxaRUhPUVl6YTZ6VDF0T0JpN25FZ1lUeW4xUUs0T21kUWZ0M3BkSHZRTk15dGx2QmloaEdvUmpxeTZIS0Uwa0RFeXhGSWZjRmxIbnRUTmFNOHQ4TzNDWEdIeE1lYzhyR0FQNlpjRUhQLVdfVHpxNzRkczVma29WRjBOeEE2UTR6VzJ1Y0ZSNGVvQkR2cEdOajlqR0pRR2syMEdBQU50VlVqcnZRTGJnUnhPbEZjRUpxbDdsSWlnTzllcEpsaXl3SDZvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJHZlFTS0lHdEoycWtpUmZFVVk2a2ItM0xSSzhkZEZTejlFdXNacVRTTm1JIn0",
          "envelope_signature": "15LhKXUG-rsolvCwMenJL_JFzjBS3hWpU7WoN67PhfhxhNHQgq8kooiI5-K829-5DWgpJOXL7Pe8tj9DVyfeAw",
          "message_id": "rotation-vector-5",
          "nonce": "BQYHCAkKCwwNDg8Q",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793100060000,
          "version": "v2"
        },
        "valid": false,
        "why": "gen1, after gen2 retired it"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiMnlLMFZ4SUxuaVBZUUV0T093Njl2cGRReWFON2c2WkpVclkyMlFqSjdESEw3YU1KdHNSYXhjaWhyWDJWZWVrSmVGNDNBXzdJRGdVSFNvZzBya2JBVjdRd2lhVnpnSTBLNWxUYUtTOTlBckxtMlo3VmgyVlVVQ29jSmthZkJNWDNTXzB5TWpienpUUkdIOXNuVnN3RDBMODNrV1Zva29ULXdGSEdvT3ZhN3NJbmJFeFpnS2tnYUFDQUxXb19kMEJKNWZvVDQ4MmFuQmJkaDd2U1VQeEhDVHd6Y1VCOE92X0I0a1NRSXNEMUtkNDZoSDBRc3pleXFpVzhlaV9hQnFQS3JGUWtnWm14MkdUZEFCMVpnQ1VkUWdDSEtkRTh0cDdodkR2RnpVTTRuZkUyRUJKWkJrMk9oX1RCRUF3VkY0ZUFLZVBUaEJmQXVON1IzbEVUZF8xVllBRDVtRTZhR0tGa0N2dlpseU9ieDUwIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJaQ2FGYnFSN3hzRzJweEx2LVg0elcyNnFXbmx2Wm1HUEl3dU9kYXNpNVdNIn0",
          "envelope_signature": "wsNxbdZm4bQG3X4jJqVEQGA4WSg9t-H6Wgp-ZYU5EJfo3HrMivXWbhLpredv-NJDk8FN9n0csy8Q0fQtLCOlBg",
          "message_id": "rotation-vector-6",
          "nonce": "BgcICQoLDA0ODxAR",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793186400000,
          "version": "v2"
        },
        "valid": true,
        "why": "the current key, long after the last rotation"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiV2VjYlZpMVE4YVpyV2pTRzRSTHhOTWFtQVlHSzk0SXRhUkhJUEdBNV9pOVdIZ0pvNnZRY1RJV3BMcjVGdUtOTHNSMkhITWdNUERZblRUc2I5WkxMYkZZUDVwMmpyMFNMZ1I1LTB4c1hxVTRNR1prcDJ3MmRhaExaVjJTYUdpazlkQ2labFZBanZxRnJjNnlNTUNyRDVuemhLMlFHV0FRcG9HaUUwMlh5OUhGRDNpekYybHU0RThyLUR3S0RjMWc1NFhPTFBsUjVvakpmeFYzN3dOaEU5eFVoOThOU0lheGZWWWhQenFPSzF0cnhQQkxZZWd4b0t2b1RkRVgtbjV5SGFRdjV3Si1pTnlOWUNxaktZdUpWUUxmRkdoaXNpT0JHeXVSXzFJbG9md0VRT3IzU2JMT1RabDRiQVZmakVkSm5STkMxTW54UnF3VUpPR2p0d2xsenFSbWlPX1dKS1pYUnI1Y3VFX2xXbThvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJEUHNTMEhYY1gza0ZZR0dzQWtmaWNic1I0Q3RGUVdiUVZaNWJkd3ltSlM0In0",
          "envelope_signature": "KI6ttt9fH2755fSo0rQbUzimjfGSSIiAMNTITKE9xm2FCSAqkvCc94xDp0DG-V5cY2wdL88ea-_3p3OBE6NLAw",
          "message_id": "rotation-vector-7",
          "nonce": "BwgJCgsMDQ4PEBES",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1792913600000,
          "version": "v2"
        },
        "valid": true,
        "why": "the current key with a sent_at from before the rotations"
      },
      {
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoidEctOGtpX1pRVUY0aFUwQWttUkNDN21TMUxaNk1iWENtUXg5cWcwajhhWlNZRHVmM3prVTFHb2FhZ1lQRloycjlCbVdhbXl6cmx0V1BrRmRSYW9UWVlPaGdvNWdwYldGemtzVC0xRXcwZXVKZWJSSXVCM21JbUtvcEd3RzRGRU5nbWdub2lrSEt5ZDl4TXNURFVrOGtNenFLUTFlX0o3c0x5R3NPUHQ1SEZzamQzaGFRS2tJNGRKbGwwb3VmZ3BYVUZxNlFyTXB4c3otRnlTb2RpemZWNlROLXRwX2xrMThwUnlpdHlnNW9ZSlRUTk9xajJBeWF4RkZJUW5tMnptNWlFenQzV2tiNzdTRDZTSlZCVlhZTTMydmIyRVdKUENwZFJ2clR6NEF2VHIxejR5a0Qwa0tJVUY2NWNzajhUWUJIdDhCeGRQc0djMXVLSThHQUEyZ085RU43ZFRwSjNpM2xxUFJIQlhmbW1JIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJTVDZDX0hSR1Nsa21pQmRpUFNCVHhldU9MTVNwaUxULTRYbnNhd0VOVXgwIn0",
          "envelope_signature": "iLbaPxZ-w1vAJxgdCFy7sVCa4dCJz6OwbiCqmBHLkUr16OGCFokojtVA6CcdrfvFGJ-I_69uM1HUvST_lw2dBg",
          "message_id": "rotation-vector-8",
          "nonce": "CAkKCwwNDg8QERIT",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793100001000,
          "version": "v2"
        },
        "valid": false,
        "why": "mallory's key"
      }
    ],
    "invalid_chains": [
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
        "key_chain": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "KVKRKKQKVxpyQ7_LHlFtZmj0ywzFI8oqdBF6TJaSRbSKjQtE5hrUzsZ11g-degWawkgODwtIoKF545Tru_ObDA",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "problem": "a record of the key chain is not signed by the key it replaces",
        "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc",
        "why": "the first record's previous signature is mallory's, not the replaced key's"
      },
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
        "key_chain": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "problem": "a record of the key chain is not signed by its new key",
        "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc",
        "why": "the first record is signed twice by the old key, never by the new one"
      },
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
        "key_chain": [
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "problem": "the key chain does not start at the key the account id names",
        "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc",
        "why": "the second record alone: generation 2 first, not starting at the account's key"
      },
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
        "key_chain": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "lA4nILvYA1z8UgcL_HrYfriXjahmTD7DGAs_9JxSeRlreME4U6mffWUjJbqvLHi6e0z9os18QvmU22_5hwBKDg",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "2L4Kx-8VLZEBrkhPony5vrhNyyOkKg1Ae41CUinUC2QLi6Co50Fi_QbKHRA_WzVSVhLS2Eh5l3J7DnWksVOEBA",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "problem": "a record of the key chain does not follow the one before it",
        "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc",
        "why": "the second link skips gen1: it names the first key as the one it replaces"
      },
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
        "key_chain": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "XfhsHHnftr-irZHjmal2bDz2bh9OE3RKcAxJf_fQZDQqsadDhWqUDXokZ85VFVc_8r5zYxPN-4YAsM88tlVzBA",
            "previous_signing_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po",
            "signature": "kH-gUyJf60DqhpzTJb1iQYEIx3ahCF6pmnNo4I1DXTXDCUP71N0ae_977_scCcJp-0UOH_0PFezhpSZhWexFDw",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "problem": "the key chain does not start at the key the account id names",
        "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc",
        "why": "a chain mallory signed from her own key, offered for alice's id"
      },
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
        "key_chain": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "problem": "the key chain does not end at the signing key offered",
        "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
        "why": "a chain that holds, offered with gen1's signing key, which it retired"
      },
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "wOTL-9PiFKjPefnd6wiUNTCD-wzY_WKMssPMpLJRsEE",
        "key_chain": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "problem": "the key chain does not end at the encryption key offered",
        "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc",
        "why": "a chain that holds, offered with mallory's encryption key"
      },
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
        "key_chain": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1792999999999,
            "previous_signature": "gu4BmgZc6bzDrNNUM4ScTdxpGxudYyW6CwnZp6pGPn5drFnZt6_4DkdIIqKk4SUKMGSQnZIAQ3dvW8BHeGYaBQ",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "75cCh11jbo5mtditQDuMNp3CCSkixX7gHWV0_TwWS0xy-5Ogk1flH6O80UpRS6LWwY6tOeT2q7Z36kCJy-waCg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "problem": "the key chain's records are not in time order",
        "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc",
        "why": "the second record is older than the first (re-signed)"
      },
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
        "key_chain": [],
        "problem": "the signing key is not the one the account id names",
        "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc",
        "why": "no chain, and the current key does not hash to the id"
      },
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
        "key_chain": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "rdZ7cSLmZnVQ-BacOn0n56R6kms84-xXp3ISVWnLAUXM-binJShcVVHIhambfR3t0LpnJQu4tLtM9Vj4XPORAQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "HBTAisbuIfTV1zEFSOfbgYUWhBxDqSKwW1tnfNpCCM3ajOmaHnhbUZG6PpJ-cMZape8J31nXuS_NRW3qJjgWAA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "e4tZRkCaA_4rdMLkDzG-Nh6Qn6eq1EUwtwh5lc0c6i4V_3DekTqhCnGV8GjPO0r1vtOYZPqm1gVaDhJdSu56AA",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "ClDV_Ev3DJ-ZJ3UKBT65Nygi3Pnlqnp3LQ_Mk0D5DPcuBe7zJaHta5OaeiSYBQs2l001u0FSoT2uu0RzKLWsCA",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "problem": "a record of the key chain is not signed by the key it replaces",
        "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc",
        "why": "the records signed for another account id"
      }
    ],
    "key_bundle": {
      "issued_at": 1793100000000,
      "signature": "SN9XYn9LCvTUKCMzEXfJxXjepVVA-qMSet7pe0VfgTRI9onj4FjE856rrvJbjMEtXmp_J-7saKV1fGIMH0pVBw",
      "version": 2
    },
    "key_chain": [
      {
        "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
        "generation": 1,
        "issued_at": 1793000000000,
        "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
        "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
        "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
        "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
      },
      {
        "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
        "generation": 2,
        "issued_at": 1793100000000,
        "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
        "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
        "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
        "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
      }
    ],
    "keys": {
      "first": {
        "encryption_private_key": "ZWZnaGlqa2xtbm9wcXJzdHV2d3h5ent8fX5_gIGCg4Q",
        "encryption_public_key": "VxR2nRFr92Q2rnS8eT0sMK0ZA8WaxSc4BcfiaYtBDDY",
        "signing_private_key": "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA",
        "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
      },
      "gen1": {
        "encryption_private_key": "b3BxcnN0dXZ3eHl6e3x9fn-AgYKDhIWGh4iJiouMjY4",
        "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
        "signing_private_key": "CwwNDg8QERITFBUWFxgZGhscHR4fICEiIyQlJicoKSo",
        "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
      },
      "gen2": {
        "encryption_private_key": "eXp7fH1-f4CBgoOEhYaHiImKi4yNjo-QkZKTlJWWl5g",
        "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
        "signing_private_key": "FRYXGBkaGxwdHh8gISIjJCUmJygpKissLS4vMDEyMzQ",
        "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
      }
    },
    "package": {
      "aad": "tao-silence:key-package:v1\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-mac\nkey-generation:2",
      "device_id": "alice-mac",
      "device_private_key": "MjM0NTY3ODk6Ozw9Pj9AQUJDREVGR0hJSktMTU5PUFE",
      "device_public_key": "4Fsa4yICSDgJX_3v2GVGjdt3sUst0nUXXqCrQpT6bXo",
      "ephemeral_private_key": "WltcXV5fYGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHk",
      "ephemeral_public_key": "Fde3UGT90co7aIfXWzfWr8H9JXPtnd_vONZ9w83K-Rs",
      "holder": {
        "encryption_private_key": "b3BxcnN0dXZ3eHl6e3x9fn-AgYKDhIWGh4iJiouMjY4",
        "key_generation": 1,
        "previous_encryption_private_keys": [
          "ZWZnaGlqa2xtbm9wcXJzdHV2d3h5ent8fX5_gIGCg4Q"
        ],
        "signing_private_key": "CwwNDg8QERITFBUWFxgZGhscHR4fICEiIyQlJicoKSo"
      },
      "installed_previous_encryption_private_keys": [
        "ZWZnaGlqa2xtbm9wcXJzdHV2d3h5ent8fX5_gIGCg4Q",
        "b3BxcnN0dXZ3eHl6e3x9fn-AgYKDhIWGh4iJiouMjY4"
      ],
      "key_generation": 2,
      "nonce": "yMnKy8zNzs_Q0dLT",
      "plaintext": "{\"account_id\":\"O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\",\"encryption_private_key\":\"eXp7fH1-f4CBgoOEhYaHiImKi4yNjo-QkZKTlJWWl5g\",\"key_generation\":2,\"previous_encryption_private_keys\":[\"ZWZnaGlqa2xtbm9wcXJzdHV2d3h5ent8fX5_gIGCg4Q\",\"b3BxcnN0dXZ3eHl6e3x9fn-AgYKDhIWGh4iJiouMjY4\"],\"signing_private_key\":\"FRYXGBkaGxwdHh8gISIjJCUmJygpKissLS4vMDEyMzQ\",\"version\":1}",
      "response": {
        "key_chain": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "key_generation": 2,
        "package": "eyJjaXBoZXJ0ZXh0IjoiVFdmc0xPWkFYM3ZQcUZlQ2VvWmZTZUFjS3N2ZkFtTkpKUXk3cV9mN3I5STlRUWFvbE9FZmc1cXdUdkhobVZqU2VaTHRteUJQQlNMb3pwTFUyM1NmbHlqVnJLb3RsaDFoYUlHY21WVnFBR2p3aUU3LVFqNW5YTFJhNlcxS1V3V1hSV3RmWnNHYmx2UHZ0ZEhncnpRdW1sd1d5VXBpUFF0SXNPNDJIWmdFdy14NXFhR2M5Rmo1eW11QTVQMjZfd2JydVFXeEx1eXRtT2RuTkc4WEIyZ0RfOVdKSzVReFZLM0ZEc053T2pHNDlWRHE1U192YkpUaGhpaGZOZGRYNnhqUDhtc3c0TmtnSDVJMlJ5MHBPS0pvbkYwMm9KbEM3T29KLVJTempKZ2FTSTFrOUtPYWdLeGFNMXNaQVdyWEI3MDZyS0Y0UWRpZnRNQXMwb1ZGVWJJeDloWXRYRW9ad0lfNEE2SXNjVnZkOFBBVU81cGpmMnp3N0JLTW1fblVVeTBHUHllQktLZFdLdkxTWVFSMHF5cV84YUFVdjEwSm5CSmlTWDF2eVp2ajdZZUZtV29yRklPdC1QYlJ5Sk9OYnNxQkh1RnY4UUs2VHhyT1I4bmczMnkwdFJPc0d0Um1SeE5qeUhBdUJ5bWRpTG9IMzMtMncyQmEiLCJlcGhlbWVyYWxfcHVibGljX2tleSI6IkZkZTNVR1Q5MGNvN2FJZlhXemZXcjhIOUpYUHRuZF92T05aOXc4M0stUnMiLCJub25jZSI6InlNbkt5OHpOenNfUTBkTFQifQ"
      },
      "sealed": "TWfsLOZAX3vPqFeCeoZfSeAcKsvfAmNJJQy7q_f7r9I9QQaolOEfg5qwTvHhmVjSeZLtmyBPBSLozpLU23SflyjVrKotlh1haIGcmVVqAGjwiE7-Qj5nXLRa6W1KUwWXRWtfZsGblvPvtdHgrzQumlwWyUpiPQtIsO42HZgEw-x5qaGc9Fj5ymuA5P26_wbruQWxLuytmOdnNG8XB2gD_9WJK5QxVK3FDsNwOjG49VDq5S_vbJThhihfNddX6xjP8msw4NkgH5I2Ry0pOKJonF02oJlC7OoJ-RSzjJgaSI1k9KOagKxaM1sZAWrXB706rKF4QdiftMAs0oVFUbIx9hYtXEoZwI_4A6IscVvd8PAUO5pjf2zw7BKMm_nUUy0GPyeBKKdWKvLSYQR0qyq_8aAUv10JnBJiSX1vyZvj7YeFmWorFIOt-PbRyJONbsqBHuFv8QK6TxrOR8ng32y0tROsGtRmRxNjyHAuBymdiLoH33-2w2Ba",
      "wrong_device_private_key": "PD0-P0BBQkNERUZHSElKS0xNTk9QUVJTVFVWV1hZWls"
    },
    "signing_keys": [
      {
        "key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
        "retired_at": 1793000000000
      },
      {
        "key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
        "retired_at": 1793100000000
      },
      {
        "key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc",
        "retired_at": null
      }
    ],
    "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
  },
  "local_store": {
    "cases": [
      {
        "column": "TSL1.AQIDBAUGBwgJCgsMbdHmWbH_8S-XVSsHgP798GPjwcTzeEOMcYvjxGI5NCTm5XsDe6eJpax8CilL9-8",
        "nonce": "AQIDBAUGBwgJCgsM",
        "plaintext": "{\"messages\":[{\"text\":\"hello\"}]}",
        "purpose": "snapshot/messages",
        "sealed": "VFNMMQECAwQFBgcICQoLDG3R5lmx__Evl1UrB4D-_fBj48HE83hDjHGL48RiOTQk5uV7A3uniaWsfAopS_fv"
      },
      {
        "column": "TSL1.DQ4PEBESExQVFhcYIAZwi5F8D8xVsZtKvYR73oJ-8V4MHoAKyA_k0dzDMeNdlN0SlyiDqa16B1EaIuNr1wCNNBGZR3fZxVZwqCo",
        "nonce": "DQ4PEBESExQVFhcY",
        "plaintext": "Привіт, як справи? Привет!",
        "purpose": "db/messages.text",
        "sealed": "VFNMMQ0ODxAREhMUFRYXGCAGcIuRfA_MVbGbSr2Ee96CfvFeDB6ACsgP5NHcwzHjXZTdEpcog6mtegdRGiLja9cAjTQRmUd32cVWcKgq"
      },
      {
        "column": "TSL1.GRobHB0eHyAhIiMkQHQZB2k_LoHSx-prfVX_dQ",
        "nonce": "GRobHB0eHyAhIiMk",
        "plaintext": "",
        "purpose": "attachment/0123456789abcdef0123456789abcdef",
        "sealed": "VFNMMRkaGxwdHh8gISIjJEB0GQdpPy6B0sfqa31V_3U"
      }
    ],
    "derivation": "key = bytes((200+i)%256), i in 0..32",
    "format": "sealed = 'TSL1' (4 ASCII bytes) || nonce (12) || AES-256-GCM ciphertext || tag (16), AAD = UTF-8 'taos-local:v1:<purpose>'; a file holds the sealed bytes (here base64url, no padding), a database column 'TSL1.' + base64url(nonce || ciphertext || tag), no padding; opening a case under any other purpose fails",
    "key": "yMnKy8zNzs_Q0dLT1NXW19jZ2tvc3d7f4OHi4-Tl5uc"
  },
  "mallory": {
    "account_id": "NRNDOBg7copPKt2vFMwhzgcDp4YverAwnNp0RIl504u",
    "encryption_public_key": "wOTL-9PiFKjPefnd6wiUNTCD-wzY_WKMssPMpLJRsEE",
    "signing_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po"
  },
  "message_key": {
    "attachments": [
      {
        "filename": "card.jpg",
        "kind": "image",
        "mime_type": "image/jpeg"
      }
    ],
    "derivation": "a legacy v1 envelope (no version; read only since envelope v2, docs/protocol.md 'Envelope v1, read only'). alice -> bob, signed by alice; ephemeral x25519 seed bytes((50+i)%256), nonce bytes(20..32); message_key = HKDF-SHA256(X25519(recipient private, ephemeral public), salt empty, info 'tao-silence-message-v1', 32 bytes); it opens the inner ciphertext (ciphertext || tag) of the JSON the envelope's ciphertext field encodes, with the envelope's nonce, as ChaCha20-Poly1305 with no AAD",
    "envelope": {
      "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiY01MVzVfV1NpbG50OTMzZ25aalR0QnFYQUp2S29xWmxDS1k2UWxUNWxNTHVQaTBrTHdIbTNXT0RRWFU5UkV2d19sNXNnVWw0dE5LUzh4ZzhSRVBjZnJFSzg0WThFbGpkRUxENUdraE5jSF9PM0ZaWExtaDZmSDlqUGZrWkFycTlUU080dG5KQmNyZ0dzYndicWMwdVRPWWk5ZlFzSks2Y2VzVlpmN2ZOUGktTjFLTlU4dTFvN1pheW0xb0ZDVFZQZHUzNEQ0Wm41cmZoa1cyclh5WVZPaGZoY2VYd1lTVHBURlhjamg1R21KZGphYkV0MGFhejV1Vk5zSGRkS2Frd3BUajVCWTY3N3A2SDljc2h0THZFY2w3Y2c4R2VGNW5hYnBiY3FCQjNwWDhQWDhISHhBU0xFU1dOeVJUclNSd0NHVEJEX2xjdlBGQUl5R01aZG9KYzE4Nmg5ZkVpNWJiUDlLWm9LRGxXbVVqZG9FbkhKWmZUTlRjbSIsImVwaGVtZXJhbF9wdWJsaWNfa2V5IjoiNEZzYTR5SUNTRGdKWF8zdjJHVkdqZHQzc1VzdDBuVVhYcUNyUXBUNmJYbyJ9",
      "envelope_signature": "mUM8MlcVS1J9NJGnBDRX1hnesT_VR5v1JL4jQ7WmG5-ok9zGclkW6kLkqLk_7hdPmxhgr7Q9cKcS0cxXKOZ_Ag",
      "message_id": "33333333-3333-4333-8333-333333333333",
      "nonce": "FBUWFxgZGhscHR4f",
      "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
      "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
      "sender_device_id": "alice-mac",
      "sent_at": 1793000001000
    },
    "message_key": "jjuN2VcPwR0gImmvMivCbJodkeKR9nCm3R_mOE9miJo",
    "plaintext": "{\"attachments\":[{\"data\":\"bm90IHJlYWxseSBhIGpwZWc\",\"filename\":\"card.jpg\",\"kind\":\"image\",\"mime_type\":\"image/jpeg\"}],\"client_message_id\":\"22222222-2222-4222-8222-222222222222\",\"kind\":\"tao-silence-message\",\"text\":\"The card is 4111 1111 1111 1111, 12/29.\",\"version\":\"v1\"}",
    "recipient_encryption_private_key": "Z2hpamtsbW5vcHFyc3R1dnd4eXp7fH1-f4CBgoOEhYY",
    "text": "The card is 4111 1111 1111 1111, 12/29."
  },
  "request_v2": {
    "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
    "derivation": "alice's signing key (key_bundle_v2.derivation), device alice-phone; the canon of docs/protocol.md 'Request canon v2' over the raw query as sent; body is UTF-8; signatures base64url without padding. valid: each verifies under alice's key. invalid: verify the request as it reached the broker — the v2 canon over `query` when signature_version is 'v2', else the v1 canon — and it must not verify.",
    "device_id": "alice-phone",
    "invalid": [
      {
        "body": "",
        "method": "GET",
        "name": "the query changed on the way",
        "nonce": "nonce-1ecf233a7c41",
        "path": "/v1/history/alice-phone",
        "query": "limit=500",
        "signature": "qMe9eHbTCVp0nj7H2AeRvNjXiBjsN6PJC11pP6VmP90pEA6EYa873-35eChq1GCtrS8Hq1_1q7yCMwIpK6DiCQ",
        "signature_version": "v2",
        "signed_canonical": "tao-silence:request:v2\nmethod:GET\npath:/v1/history/alice-phone\nquery:limit=200\ntimestamp:1790000000\nnonce:nonce-1ecf233a7c41\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "timestamp": 1790000000
      },
      {
        "body": "",
        "method": "GET",
        "name": "the query removed on the way",
        "nonce": "nonce-d50eca52b9ba",
        "path": "/v1/history/alice-phone",
        "query": "",
        "signature": "eg68nGVNKJgVdMXH7snM1MNTatbPcnroz1ayWmapBfv12W7GtCiAuWFcZKbFRIlvKYHEy-kpvj4THQs-teSPDg",
        "signature_version": "v2",
        "signed_canonical": "tao-silence:request:v2\nmethod:GET\npath:/v1/history/alice-phone\nquery:limit=200\ntimestamp:1790000000\nnonce:nonce-d50eca52b9ba\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "timestamp": 1790000000
      },
      {
        "body": "",
        "method": "GET",
        "name": "a v2 signature without the header",
        "nonce": "nonce-09f369882f6a",
        "path": "/v1/history/alice-phone",
        "query": "limit=200",
        "signature": "jp6If_3BdapNR6XZzntTAKLhb5-LZOquPu1LkaAK0stw0-5iGpZ44Nf9Gb5x9yycXsCP1-_V7Zsc0d9DiaK4BA",
        "signature_version": null,
        "signed_canonical": "tao-silence:request:v2\nmethod:GET\npath:/v1/history/alice-phone\nquery:limit=200\ntimestamp:1790000000\nnonce:nonce-09f369882f6a\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "timestamp": 1790000000
      },
      {
        "body": "",
        "method": "GET",
        "name": "a v1 signature with the v2 header",
        "nonce": "nonce-ed6c7ba17ce5",
        "path": "/v1/history/alice-phone",
        "query": "limit=200",
        "signature": "6uSWSIS86i-XbMnGyoo-LdlH3A3oODu0y0Liv7smCHVJsr1ongJQATs0w8vYC_rkuu_4jq3wtoeNfkRRWyFjDw",
        "signature_version": "v2",
        "signed_canonical": "tao-silence:request:v1\nmethod:GET\npath:/v1/history/alice-phone\ntimestamp:1790000000\nnonce:nonce-ed6c7ba17ce5\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "timestamp": 1790000000
      }
    ],
    "valid": [
      {
        "body": "",
        "canonical": "tao-silence:request:v2\nmethod:GET\npath:/v1/roster\nquery:\ntimestamp:1790000000\nnonce:nonce-eb84b707bf1f\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "method": "GET",
        "name": "no query",
        "nonce": "nonce-eb84b707bf1f",
        "path": "/v1/roster",
        "query": "",
        "signature": "-YYcehKT36vpKVbyCLdrfgZjCEdeze6AqOSykRG1rLPc6JvByYCvaEw5em9zRa4st8ZnaxbInWbcYuPUYaIUDg",
        "signature_version": "v2",
        "timestamp": 1790000000,
        "url": "/v1/roster"
      },
      {
        "body": "",
        "canonical": "tao-silence:request:v2\nmethod:GET\npath:/v1/history/alice-phone\nquery:limit=200&before_sequence=42\ntimestamp:1790000000\nnonce:nonce-d4f025f23ed9\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "method": "GET",
        "name": "a query",
        "nonce": "nonce-d4f025f23ed9",
        "path": "/v1/history/alice-phone",
        "query": "limit=200&before_sequence=42",
        "signature": "rKIMcOtlFTENf5LWZfnrfFIBLCNIyFqoEjdBPEmUsjhi5itr1FlKbciEiJWnvEpTA7RJuATypvO4FbzSbPMyCw",
        "signature_version": "v2",
        "timestamp": 1790000000,
        "url": "/v1/history/alice-phone?limit=200&before_sequence=42"
      },
      {
        "body": "",
        "canonical": "tao-silence:request:v2\nmethod:GET\npath:/v1/system-messages\nquery:after=0&note=caf%C3%A9%20au%20lait&x=%2B1\ntimestamp:1790000000\nnonce:nonce-ee2efa7f8543\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "method": "GET",
        "name": "a percent-encoded query, signed as it went",
        "nonce": "nonce-ee2efa7f8543",
        "path": "/v1/system-messages",
        "query": "after=0&note=caf%C3%A9%20au%20lait&x=%2B1",
        "signature": "GaaKhGocKRmCHc3hHjGp-k4aHjSZRumXIAIib-G3MlOzhUJ_zm_iPlSKZKITjv7nXLO6Ryl006_1n5DzVZqMCg",
        "signature_version": "v2",
        "timestamp": 1790000000,
        "url": "/v1/system-messages?after=0&note=caf%C3%A9%20au%20lait&x=%2B1"
      },
      {
        "body": "",
        "canonical": "tao-silence:request:v2\nmethod:GET\npath:/v1/live/alice-phone\nquery:calls=1&groups=1&system=1\ntimestamp:1790000000\nnonce:nonce-e335d26a6adc\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "method": "GET",
        "name": "the live socket handshake",
        "nonce": "nonce-e335d26a6adc",
        "path": "/v1/live/alice-phone",
        "query": "calls=1&groups=1&system=1",
        "signature": "hPr_y7f2Q_ZY5nu4R7DREEb2LSzlTd-Q9ijEgvsWY5eotkpFEW28TZrAuVsOjV5HztjnbsIDVZXtzZvJZllKDw",
        "signature_version": "v2",
        "timestamp": 1790000000,
        "url": "/v1/live/alice-phone?calls=1&groups=1&system=1"
      },
      {
        "body": "{\"up_to_id\":41}",
        "canonical": "tao-silence:request:v2\nmethod:PUT\npath:/v1/system-messages/read\nquery:\ntimestamp:1790000000\nnonce:nonce-771824de4228\nbody-sha256:be8a2c7bf6661bf1a589e2bd075ae8f7f794a88b7183b585f0d0bb72ea995ba1\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "method": "PUT",
        "name": "a body",
        "nonce": "nonce-771824de4228",
        "path": "/v1/system-messages/read",
        "query": "",
        "signature": "ImZGLOObTYX1qLeNONb_TbxeTPu8aDruCkob19zo7gpOULw7ImbiBWQ4F0mAuwD33DLClWHOlJiHQ8hC-x_qAw",
        "signature_version": "v2",
        "timestamp": 1790000000,
        "url": "/v1/system-messages/read"
      }
    ]
  },
  "request_v3": {
    "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
    "account_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
    "derivation": "alice's account key (key_bundle_v2.derivation, s=1) and alice-phone's request key (device_key_v2, s=80). The canon of docs/protocol.md 'Request canon v3' over the host and signer given; body is UTF-8; signatures base64url without padding. valid: each verifies under the key its signer names (`device`: alice-phone's request key, `account`: alice's signing key). invalid: rebuild the v3 canon from what reached the broker (host, signer and the rest) and verify under the key the signer names; it must not verify.",
    "device_id": "alice-phone",
    "device_request_public_key": "P3cI1fXMK8YztZ0rOi7ZLnR5IgxvCK3iCL682FgKuTs",
    "invalid": [
      {
        "body": "",
        "device_id": "alice-phone",
        "host": "https://chat.example.org",
        "method": "GET",
        "name": "signed for another host",
        "nonce": "nonce-ce83dd54bbf2",
        "path": "/v1/history/alice-phone",
        "query": "limit=200",
        "signature": "obV0Gv-FkPygDH6a9r9VZFiroViZQva_l03-b5zv0ddTT9D2rySd2GCckhBUotKXPnPD9f2TC4Exs3Qi4zpXCQ",
        "signed_canonical": "tao-silence:request:v3\nhost:https://other.example.org\nsigner:device\nmethod:GET\npath:/v1/history/alice-phone\nquery:limit=200\ntimestamp:1790000000\nnonce:nonce-ce83dd54bbf2\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "signer": "device",
        "timestamp": 1790000000
      },
      {
        "body": "",
        "device_id": "alice-phone",
        "host": "https://chat.example.org",
        "method": "GET",
        "name": "the signer changed on the way: a device signature presented as the account's",
        "nonce": "nonce-5428f02c2040",
        "path": "/v1/history/alice-phone",
        "query": "limit=200",
        "signature": "EiGA4KpfzUSvMe5nu4zV9BckNVprfev3J1bAkLHLLbiguRMgMk4a0aZxAw15RB7_gH1xIOlYCBY-oPt9mrL8AA",
        "signed_canonical": "tao-silence:request:v3\nhost:https://chat.example.org\nsigner:device\nmethod:GET\npath:/v1/history/alice-phone\nquery:limit=200\ntimestamp:1790000000\nnonce:nonce-5428f02c2040\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "signer": "account",
        "timestamp": 1790000000
      },
      {
        "body": "",
        "device_id": "alice-phone",
        "host": "https://chat.example.org",
        "method": "GET",
        "name": "the signer changed on the way: an account signature presented as the device's",
        "nonce": "nonce-2df07a5a1df2",
        "path": "/v1/history/alice-phone",
        "query": "limit=200",
        "signature": "xvB9d8Y_y7mdla3NHLvlmM4iXC9PuxN_TvW6TuCnutohvZFcuTsb4C3-1f-uYuGNWTUXJvqYuMSnBWC0OGPHCg",
        "signed_canonical": "tao-silence:request:v3\nhost:https://chat.example.org\nsigner:account\nmethod:GET\npath:/v1/history/alice-phone\nquery:limit=200\ntimestamp:1790000000\nnonce:nonce-2df07a5a1df2\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "signer": "device",
        "timestamp": 1790000000
      },
      {
        "body": "",
        "device_id": "alice-phone",
        "host": "https://chat.example.org",
        "method": "GET",
        "name": "another device's request key",
        "nonce": "nonce-8007086450cd",
        "path": "/v1/history/alice-phone",
        "query": "limit=200",
        "signature": "zB__cjH_Gkp3_gWc7llOBxPDUM9W31xGwLxfcAveRTbm9Z28P6n8kvq2cNsvGvV8c7ES6IJCXdmJzbIKl37gAQ",
        "signed_canonical": "tao-silence:request:v3\nhost:https://chat.example.org\nsigner:device\nmethod:GET\npath:/v1/history/alice-phone\nquery:limit=200\ntimestamp:1790000000\nnonce:nonce-8007086450cd\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "signer": "device",
        "timestamp": 1790000000
      },
      {
        "body": "",
        "device_id": "alice-phone",
        "host": "https://chat.example.org",
        "method": "GET",
        "name": "a v2 signature presented as v3",
        "nonce": "nonce-c53abf13d76e",
        "path": "/v1/history/alice-phone",
        "query": "limit=200",
        "signature": "0QTohwyOoxl-3M70i1hENOzLLY3-TM6x5rf-_w3o_J47Iba8CyWyH4sD1dwkiLUBmo7nAGQLeVSoKWKuwq9kBQ",
        "signed_canonical": "tao-silence:request:v2\nmethod:GET\npath:/v1/history/alice-phone\nquery:limit=200\ntimestamp:1790000000\nnonce:nonce-c53abf13d76e\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "signer": "account",
        "timestamp": 1790000000
      }
    ],
    "valid": [
      {
        "body": "",
        "canonical": "tao-silence:request:v3\nhost:https://chat.example.org\nsigner:device\nmethod:GET\npath:/v1/roster\nquery:\ntimestamp:1790000000\nnonce:nonce-75158df35733\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "device_id": "alice-phone",
        "host": "https://chat.example.org",
        "method": "GET",
        "name": "no query, signed by the device",
        "nonce": "nonce-75158df35733",
        "path": "/v1/roster",
        "query": "",
        "signature": "I6Ptf7AAHA1Vm8Fu9kFV9yerEFrKxGUgqdZnpqEr6ZFoF8fG2XXkUDrYTEn878Lw2QfTKV2vSZML6IHG6P7SBQ",
        "signer": "device",
        "timestamp": 1790000000,
        "url": "/v1/roster"
      },
      {
        "body": "",
        "canonical": "tao-silence:request:v3\nhost:https://chat.example.org\nsigner:device\nmethod:GET\npath:/v1/history/alice-phone\nquery:limit=200&before_sequence=42\ntimestamp:1790000000\nnonce:nonce-090aaebdcfd3\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "device_id": "alice-phone",
        "host": "https://chat.example.org",
        "method": "GET",
        "name": "a query, signed by the device",
        "nonce": "nonce-090aaebdcfd3",
        "path": "/v1/history/alice-phone",
        "query": "limit=200&before_sequence=42",
        "signature": "MEKhezR5j_1so03jK1WmHWBl6dihytoGnzWVxrDhoOz90bLQ229-V7vcSW53IjsdqbwKyohQcGNanTnJS4hADw",
        "signer": "device",
        "timestamp": 1790000000,
        "url": "/v1/history/alice-phone?limit=200&before_sequence=42"
      },
      {
        "body": "",
        "canonical": "tao-silence:request:v3\nhost:https://chat.example.org\nsigner:device\nmethod:GET\npath:/v1/live/alice-phone\nquery:calls=1&groups=1&system=1\ntimestamp:1790000000\nnonce:nonce-e335d26a6adc\nbody-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "device_id": "alice-phone",
        "host": "https://chat.example.org",
        "method": "GET",
        "name": "the live socket handshake",
        "nonce": "nonce-e335d26a6adc",
        "path": "/v1/live/alice-phone",
        "query": "calls=1&groups=1&system=1",
        "signature": "Fw3w6N6dHz92p2qrs-1d3BaB5VQ9vGZxTw3N2f7_EuSkgFHY-kETE_UYuZZqfgR5MePq5-e-X1zBcg9s4OedCw",
        "signer": "device",
        "timestamp": 1790000000,
        "url": "/v1/live/alice-phone?calls=1&groups=1&system=1"
      },
      {
        "body": "{\"up_to_id\":41}",
        "canonical": "tao-silence:request:v3\nhost:https://chat.example.org\nsigner:device\nmethod:PUT\npath:/v1/system-messages/read\nquery:\ntimestamp:1790000000\nnonce:nonce-f22bed0fc586\nbody-sha256:be8a2c7bf6661bf1a589e2bd075ae8f7f794a88b7183b585f0d0bb72ea995ba1\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "device_id": "alice-phone",
        "host": "https://chat.example.org",
        "method": "PUT",
        "name": "a body, signed by the device",
        "nonce": "nonce-f22bed0fc586",
        "path": "/v1/system-messages/read",
        "query": "",
        "signature": "TqIyBGOs-GuOaPHsPaRhWmHMRLmgMn48ub6pQmuSjdD0lw_lUa6va-WvSYCqGMFdXT-oszgdyW0K2Io-Ly_tCA",
        "signer": "device",
        "timestamp": 1790000000,
        "url": "/v1/system-messages/read"
      },
      {
        "body": "{\"device_id\":\"alice-phone\",\"label\":\"Phone\"}",
        "canonical": "tao-silence:request:v3\nhost:https://chat.example.org\nsigner:account\nmethod:POST\npath:/v1/devices\nquery:\ntimestamp:1790000000\nnonce:nonce-35f7238d728e\nbody-sha256:b61232520bb32ce42bfef812416fb066270885206dba7119fb4e998a1e047690\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone",
        "device_id": "alice-phone",
        "host": "https://chat.example.org",
        "method": "POST",
        "name": "a new device signs in with the account key",
        "nonce": "nonce-35f7238d728e",
        "path": "/v1/devices",
        "query": "",
        "signature": "JzkTJcKElinwafTCcpoIKENuQ3XJ-XSG-s24L61np3wvI76ibCbap6XcODoENuNF_8psPOrQMwGZgE3I0bnVBA",
        "signer": "account",
        "timestamp": 1790000000,
        "url": "/v1/devices"
      }
    ]
  },
  "retired_keys": {
    "about": "docs/protocol.md \"Retired keys\": the verdict on an envelope under alice's chain (key_rotation's) given where it came from (from_history), when the device learned of each record (learned_at, by generation; a record without one is learned now) and its clock (now, ms). current: the current key signed it; retired: a retired key signed it before its retirement and it came from history or the device learned of the retiring record less than client_window_ms ago; retired_window_closed: the same, from the inbox, learned of longer ago; invalid: anything else. accept is current or retired. chain_replacement: what a device holding `held` does with `offered` (both hold): replace when offered extends held and is longer, keep when it is held or a prefix of it, conflict otherwise. Forks: gen1's key retiring to ed25519 s=31 (x25519 s=32), the first key to s=41 (x25519 s=42) and on to s=43 (x25519 s=44).",
    "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
    "broker_window_ms": 86400000,
    "chain_replacement": [
      {
        "held": [],
        "name": "nothing held, nothing offered",
        "offered": [],
        "replacement": "keep"
      },
      {
        "held": [],
        "name": "nothing held, a chain offered",
        "offered": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "replacement": "replace"
      },
      {
        "held": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "name": "the same chain",
        "offered": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "replacement": "keep"
      },
      {
        "held": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          }
        ],
        "name": "the chain with a record more",
        "offered": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "replacement": "replace"
      },
      {
        "held": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "name": "a shorter chain the held one continues (a stale answer)",
        "offered": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          }
        ],
        "replacement": "keep"
      },
      {
        "held": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "name": "no chain offered for an account that holds one",
        "offered": [],
        "replacement": "keep"
      },
      {
        "held": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "name": "a fork at the last record, the same length",
        "offered": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "NYBy1jZYgNGu6jKa35EhODhR7SGijjt16WXQ0s0WYlQ",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "kObj8kzylARSjXyOu2tVclgtRbBcGH_TqjGGVOMBBRfNjpADi3-TvB5OYaCsZWy7lUSnm-g3lAymM2IFRCOTDA",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "Wl8gyVy4YfHtaak76vrrAHUWY8Wq0l5Gt5kUH0FRW3nNYNwhVpkNrKsJjqdt3bHywMVg86Gv5KeySPqg8MihCQ",
            "signing_public_key": "rz0gJk-cJu8IW1zlN_QX1CQDegljpjhv9tBQ5b93NxQ"
          }
        ],
        "replacement": "conflict"
      },
      {
        "held": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          }
        ],
        "name": "a fork at the last record, offered to a device holding one record",
        "offered": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "NYBy1jZYgNGu6jKa35EhODhR7SGijjt16WXQ0s0WYlQ",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "kObj8kzylARSjXyOu2tVclgtRbBcGH_TqjGGVOMBBRfNjpADi3-TvB5OYaCsZWy7lUSnm-g3lAymM2IFRCOTDA",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "Wl8gyVy4YfHtaak76vrrAHUWY8Wq0l5Gt5kUH0FRW3nNYNwhVpkNrKsJjqdt3bHywMVg86Gv5KeySPqg8MihCQ",
            "signing_public_key": "rz0gJk-cJu8IW1zlN_QX1CQDegljpjhv9tBQ5b93NxQ"
          }
        ],
        "replacement": "replace"
      },
      {
        "held": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          }
        ],
        "name": "a fork at the first record",
        "offered": [
          {
            "encryption_public_key": "f4iMlTOU1YOfovXWCeMMjeBsc6vVqqDE_7XQeHg2oVQ",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "804NqtPd02r2-MHhCXpiJRQVhI2pzfy4A6ptjcCn5FwiV6wtbN_QTWC-OycRZFTBbBAiPPfqHbB5tA-K-MWwBw",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "0qpWnnpX0eO8gxdFwuwTAavG3YiHI1fIn_lqx1JXNQzy0wnWO_eP6XiHtAScU7yDQ4KJ3SezLRe2dGiXV601BQ",
            "signing_public_key": "x6pKbOT15oQrPeyb950xibaASCpCLZ2oNf6b_6Z_LvE"
          }
        ],
        "replacement": "conflict"
      },
      {
        "held": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "name": "a fork at the first record, longer",
        "offered": [
          {
            "encryption_public_key": "f4iMlTOU1YOfovXWCeMMjeBsc6vVqqDE_7XQeHg2oVQ",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "804NqtPd02r2-MHhCXpiJRQVhI2pzfy4A6ptjcCn5FwiV6wtbN_QTWC-OycRZFTBbBAiPPfqHbB5tA-K-MWwBw",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "0qpWnnpX0eO8gxdFwuwTAavG3YiHI1fIn_lqx1JXNQzy0wnWO_eP6XiHtAScU7yDQ4KJ3SezLRe2dGiXV601BQ",
            "signing_public_key": "x6pKbOT15oQrPeyb950xibaASCpCLZ2oNf6b_6Z_LvE"
          },
          {
            "encryption_public_key": "BG5RTeURJei8QzEZVUDmULS6VoiF2Usc7LtFPTAuR2s",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "7BQEd3FKT2TP31uy7Sj7vqvtekAw5-nSXFBpKOWsO15nAoMbt5vI9SqPPkBNr47pqiDPtgwM7XEYroauir63CQ",
            "previous_signing_public_key": "x6pKbOT15oQrPeyb950xibaASCpCLZ2oNf6b_6Z_LvE",
            "signature": "hJNttYlb7KmkXOL4OYvSia9dRwtzaUzErk2RRr-OpAfTsXR5e8n17QNMO8UbzghOpeFec3s-yvBsAcqgJ0AnDA",
            "signing_public_key": "Ooh2ZvFKpVYB1PHzGSYzeEEGK-jznmuYS8ZDURskvuk"
          }
        ],
        "replacement": "conflict"
      },
      {
        "held": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "NYBy1jZYgNGu6jKa35EhODhR7SGijjt16WXQ0s0WYlQ",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "kObj8kzylARSjXyOu2tVclgtRbBcGH_TqjGGVOMBBRfNjpADi3-TvB5OYaCsZWy7lUSnm-g3lAymM2IFRCOTDA",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "Wl8gyVy4YfHtaak76vrrAHUWY8Wq0l5Gt5kUH0FRW3nNYNwhVpkNrKsJjqdt3bHywMVg86Gv5KeySPqg8MihCQ",
            "signing_public_key": "rz0gJk-cJu8IW1zlN_QX1CQDegljpjhv9tBQ5b93NxQ"
          }
        ],
        "name": "a fork at the first record against the last fork",
        "offered": [
          {
            "encryption_public_key": "f4iMlTOU1YOfovXWCeMMjeBsc6vVqqDE_7XQeHg2oVQ",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "804NqtPd02r2-MHhCXpiJRQVhI2pzfy4A6ptjcCn5FwiV6wtbN_QTWC-OycRZFTBbBAiPPfqHbB5tA-K-MWwBw",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "0qpWnnpX0eO8gxdFwuwTAavG3YiHI1fIn_lqx1JXNQzy0wnWO_eP6XiHtAScU7yDQ4KJ3SezLRe2dGiXV601BQ",
            "signing_public_key": "x6pKbOT15oQrPeyb950xibaASCpCLZ2oNf6b_6Z_LvE"
          },
          {
            "encryption_public_key": "BG5RTeURJei8QzEZVUDmULS6VoiF2Usc7LtFPTAuR2s",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "7BQEd3FKT2TP31uy7Sj7vqvtekAw5-nSXFBpKOWsO15nAoMbt5vI9SqPPkBNr47pqiDPtgwM7XEYroauir63CQ",
            "previous_signing_public_key": "x6pKbOT15oQrPeyb950xibaASCpCLZ2oNf6b_6Z_LvE",
            "signature": "hJNttYlb7KmkXOL4OYvSia9dRwtzaUzErk2RRr-OpAfTsXR5e8n17QNMO8UbzghOpeFec3s-yvBsAcqgJ0AnDA",
            "signing_public_key": "Ooh2ZvFKpVYB1PHzGSYzeEEGK-jznmuYS8ZDURskvuk"
          }
        ],
        "replacement": "conflict"
      }
    ],
    "client_window_ms": 604800000,
    "envelopes": [
      {
        "accept": true,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoidHV1b1o3QWNhdnNXSzFrZU80VjdYU194V0VRQk5rMnA0a2xSOGlZUTNJRkNrSHBwQXlJMzQyYUhLcmhZcWpEd3Q5Q216bWxzdlV2UTVXN3U3bTA5c0c5S1VCXzBHUjJUNklyQWRicElhTHB6eGFNNThEaGJzMUoxSDhxWWhSNHh3a2VjSXJ5cV8tbzB1TEgtYnpZaVZrZ3ZxUVJYWlB2Q0EyaGhNMFpZcXdCeVN5N1pBWXFaZnlrV21SekY5cTFmWlNLMi1xUnp6cU50TXVGRU9DZTNLb3k0eDR3ODlrYzhiRjgtVWpTMVZjQi02Qm0wWlUtNWM4T3p5cUV6bzlIaEh2UWRzZ2hFNUhqaERCenRucmtVSHZVY1dXdThRdDV2UVk3OExCa1ZHM2c0TExmYXdWZlIyMF9Tb2NQZDNNLWREM0NYZ1dwT0JUTE1FY2tpeHpRMFVaVmUyR3VTeWl5R2lxVVBWNUNUZ2NnIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJfekxCVUJsWmlHY2Z6OWhQckdTUU1aQzNESzA0NnlwekFRYWlCcDFmM25zIn0",
          "envelope_signature": "XVQJr5p4hftCgSKIMbI00ZcLNLaxqYSXWhjMv7qS9TTOFhT0s3t9SCKOz7InwC-b5G59kA4vraVMsvW3BdDFAA",
          "message_id": "rotation-vector-1",
          "nonce": "AQIDBAUGBwgJCgsM",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1792999999000,
          "version": "v2"
        },
        "from_history": false,
        "learned_at": {
          "1": 1795000000000,
          "2": 1795000000000
        },
        "name": "the first key, a day after the device learned of its retirement",
        "now": 1795086400000,
        "verdict": "retired"
      },
      {
        "accept": true,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoidHV1b1o3QWNhdnNXSzFrZU80VjdYU194V0VRQk5rMnA0a2xSOGlZUTNJRkNrSHBwQXlJMzQyYUhLcmhZcWpEd3Q5Q216bWxzdlV2UTVXN3U3bTA5c0c5S1VCXzBHUjJUNklyQWRicElhTHB6eGFNNThEaGJzMUoxSDhxWWhSNHh3a2VjSXJ5cV8tbzB1TEgtYnpZaVZrZ3ZxUVJYWlB2Q0EyaGhNMFpZcXdCeVN5N1pBWXFaZnlrV21SekY5cTFmWlNLMi1xUnp6cU50TXVGRU9DZTNLb3k0eDR3ODlrYzhiRjgtVWpTMVZjQi02Qm0wWlUtNWM4T3p5cUV6bzlIaEh2UWRzZ2hFNUhqaERCenRucmtVSHZVY1dXdThRdDV2UVk3OExCa1ZHM2c0TExmYXdWZlIyMF9Tb2NQZDNNLWREM0NYZ1dwT0JUTE1FY2tpeHpRMFVaVmUyR3VTeWl5R2lxVVBWNUNUZ2NnIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJfekxCVUJsWmlHY2Z6OWhQckdTUU1aQzNESzA0NnlwekFRYWlCcDFmM25zIn0",
          "envelope_signature": "XVQJr5p4hftCgSKIMbI00ZcLNLaxqYSXWhjMv7qS9TTOFhT0s3t9SCKOz7InwC-b5G59kA4vraVMsvW3BdDFAA",
          "message_id": "rotation-vector-1",
          "nonce": "AQIDBAUGBwgJCgsM",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1792999999000,
          "version": "v2"
        },
        "from_history": false,
        "learned_at": {
          "1": 1795000000000,
          "2": 1795000000000
        },
        "name": "the first key, the window's last millisecond",
        "now": 1795604799999,
        "verdict": "retired"
      },
      {
        "accept": false,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoidHV1b1o3QWNhdnNXSzFrZU80VjdYU194V0VRQk5rMnA0a2xSOGlZUTNJRkNrSHBwQXlJMzQyYUhLcmhZcWpEd3Q5Q216bWxzdlV2UTVXN3U3bTA5c0c5S1VCXzBHUjJUNklyQWRicElhTHB6eGFNNThEaGJzMUoxSDhxWWhSNHh3a2VjSXJ5cV8tbzB1TEgtYnpZaVZrZ3ZxUVJYWlB2Q0EyaGhNMFpZcXdCeVN5N1pBWXFaZnlrV21SekY5cTFmWlNLMi1xUnp6cU50TXVGRU9DZTNLb3k0eDR3ODlrYzhiRjgtVWpTMVZjQi02Qm0wWlUtNWM4T3p5cUV6bzlIaEh2UWRzZ2hFNUhqaERCenRucmtVSHZVY1dXdThRdDV2UVk3OExCa1ZHM2c0TExmYXdWZlIyMF9Tb2NQZDNNLWREM0NYZ1dwT0JUTE1FY2tpeHpRMFVaVmUyR3VTeWl5R2lxVVBWNUNUZ2NnIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJfekxCVUJsWmlHY2Z6OWhQckdTUU1aQzNESzA0NnlwekFRYWlCcDFmM25zIn0",
          "envelope_signature": "XVQJr5p4hftCgSKIMbI00ZcLNLaxqYSXWhjMv7qS9TTOFhT0s3t9SCKOz7InwC-b5G59kA4vraVMsvW3BdDFAA",
          "message_id": "rotation-vector-1",
          "nonce": "AQIDBAUGBwgJCgsM",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1792999999000,
          "version": "v2"
        },
        "from_history": false,
        "learned_at": {
          "1": 1795000000000,
          "2": 1795000000000
        },
        "name": "the first key, the window closed",
        "now": 1795604800000,
        "verdict": "retired_window_closed"
      },
      {
        "accept": true,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoidHV1b1o3QWNhdnNXSzFrZU80VjdYU194V0VRQk5rMnA0a2xSOGlZUTNJRkNrSHBwQXlJMzQyYUhLcmhZcWpEd3Q5Q216bWxzdlV2UTVXN3U3bTA5c0c5S1VCXzBHUjJUNklyQWRicElhTHB6eGFNNThEaGJzMUoxSDhxWWhSNHh3a2VjSXJ5cV8tbzB1TEgtYnpZaVZrZ3ZxUVJYWlB2Q0EyaGhNMFpZcXdCeVN5N1pBWXFaZnlrV21SekY5cTFmWlNLMi1xUnp6cU50TXVGRU9DZTNLb3k0eDR3ODlrYzhiRjgtVWpTMVZjQi02Qm0wWlUtNWM4T3p5cUV6bzlIaEh2UWRzZ2hFNUhqaERCenRucmtVSHZVY1dXdThRdDV2UVk3OExCa1ZHM2c0TExmYXdWZlIyMF9Tb2NQZDNNLWREM0NYZ1dwT0JUTE1FY2tpeHpRMFVaVmUyR3VTeWl5R2lxVVBWNUNUZ2NnIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJfekxCVUJsWmlHY2Z6OWhQckdTUU1aQzNESzA0NnlwekFRYWlCcDFmM25zIn0",
          "envelope_signature": "XVQJr5p4hftCgSKIMbI00ZcLNLaxqYSXWhjMv7qS9TTOFhT0s3t9SCKOz7InwC-b5G59kA4vraVMsvW3BdDFAA",
          "message_id": "rotation-vector-1",
          "nonce": "AQIDBAUGBwgJCgsM",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1792999999000,
          "version": "v2"
        },
        "from_history": true,
        "learned_at": {
          "1": 1795000000000,
          "2": 1795000000000
        },
        "name": "the first key from history, long after the window",
        "now": 1797592000000,
        "verdict": "retired"
      },
      {
        "accept": true,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoidHV1b1o3QWNhdnNXSzFrZU80VjdYU194V0VRQk5rMnA0a2xSOGlZUTNJRkNrSHBwQXlJMzQyYUhLcmhZcWpEd3Q5Q216bWxzdlV2UTVXN3U3bTA5c0c5S1VCXzBHUjJUNklyQWRicElhTHB6eGFNNThEaGJzMUoxSDhxWWhSNHh3a2VjSXJ5cV8tbzB1TEgtYnpZaVZrZ3ZxUVJYWlB2Q0EyaGhNMFpZcXdCeVN5N1pBWXFaZnlrV21SekY5cTFmWlNLMi1xUnp6cU50TXVGRU9DZTNLb3k0eDR3ODlrYzhiRjgtVWpTMVZjQi02Qm0wWlUtNWM4T3p5cUV6bzlIaEh2UWRzZ2hFNUhqaERCenRucmtVSHZVY1dXdThRdDV2UVk3OExCa1ZHM2c0TExmYXdWZlIyMF9Tb2NQZDNNLWREM0NYZ1dwT0JUTE1FY2tpeHpRMFVaVmUyR3VTeWl5R2lxVVBWNUNUZ2NnIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJfekxCVUJsWmlHY2Z6OWhQckdTUU1aQzNESzA0NnlwekFRYWlCcDFmM25zIn0",
          "envelope_signature": "XVQJr5p4hftCgSKIMbI00ZcLNLaxqYSXWhjMv7qS9TTOFhT0s3t9SCKOz7InwC-b5G59kA4vraVMsvW3BdDFAA",
          "message_id": "rotation-vector-1",
          "nonce": "AQIDBAUGBwgJCgsM",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1792999999000,
          "version": "v2"
        },
        "from_history": false,
        "learned_at": {},
        "name": "the first key, no mark yet: the window starts now",
        "now": 1797592000000,
        "verdict": "retired"
      },
      {
        "accept": true,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiR2x4UjhPbXY1Rnh4aERTSkR5MURRcF9sTEpodEtwZWRScTFOSTAxbWRXZXQyMEthalJ6aFVodHpEbzVDMGhCU3VUTVg1bndUZmU4NXM5aUJScmJMMDE1SkRpeng2Q3ZjMnNBZUVRWjZVcFREWnd3WWs2VWRJTGZrWnBpQ2xJXzhzQW5FUmZQeEIxT21CUnRNR3JuNHR4WW5weUFoTWZrRGFpeEpXYlcyWV9YMEZScUdsYXZReUpGSC1xX05BcTk4LWN6dUJyd3JZd1NPbC1BUlJVLU5zT1hjSkc3RG13YWxhRUhsaFNPbmduWXlGZXlGcFdBX1lzV0YwX1MxVGhoRE84LTVtR3Q1cjR5aUtPNDE3aU1POUIxR1JZc0hfVjhlLTZpNXBVS2Z3WDEyZVRFTUZodnBXVEtYdmlicDhRanBpUUlfZlVoa2M3QmVOejB4b1dRTWxYTlVRMkE5emlTTExpa0FQeUVVV3p3IiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJQU1ZWcmVkdFk4ekdBMGstY2pxRjN5bVZ0Nzg5bE55dXM5bnFweE1HWlVFIn0",
          "envelope_signature": "lxm90kjkZuLPB7KStFyeDa2bcbwmhpGsvjmzxVKz-W05VZRuoSQifuuJ8z4UQ2_OwooEKvQ8ph5jOtV1hRYaBQ",
          "message_id": "rotation-vector-2",
          "nonce": "AgMEBQYHCAkKCwwN",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793000000000,
          "version": "v2"
        },
        "from_history": false,
        "learned_at": {
          "1": 1795000000000,
          "2": 1795000000000
        },
        "name": "the first key at its retirement, the window open",
        "now": 1795086400000,
        "verdict": "retired"
      },
      {
        "accept": true,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiV0EzMDFlUlhGazBYWWU4OWZLcVdqYVg5QncxZm5FcDV1b29CM3FNSzVXYjZNNEpJODc3WlQ3TEE4cHphMGdDeWZFMWg2UlF1UGt2S0M5bVQyM2hZZGYybVR1UHc2LVVLUXA5OEQzelJ2OHV1YnV6Q2hlS1REbzhWVzhxVHA3NGU3bFdNWVhTaWJWOVFzLV9xSFN4WTIwMUxsZWx3aE9GUm16cjFFeHg3b1VyaFp6ZF81RUdDZnJ1RGRTNURnM1JzWlg2N242TWhvNW4ybzltbHlrMVpRZUNuNnBLbEd3R05waUMyZjRLV2liUjExMlI3YURHNTF1dUw0SVJiYmM5a25qYklrVTZQeEt0MDkwb0U0QkhJc0JZN1NCU0RndW9BMUtpNkdBMUlaTjM5Z3JSNHl1RzhsR2tyMDBobjVWcFd3SHR0dnhDbXQ1eUJaM3gwMTNSOU5kNmtFcUVyWE52MGNDVkZmWWhrX1FNIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI5LXZfbm9LTjJfTUc4STlzUkNhTHlZaUNiTkRjV0luWllrS1B0RFNXbzFZIn0",
          "envelope_signature": "TVo1JTqdD_PvB2vHK8GOd0yf0zV9dxLP53WveeWsr_IzpjQcZM3jMLJmznHxi3OJmzDG4bTXn5EWn16Bc1WdBw",
          "message_id": "rotation-vector-4",
          "nonce": "BAUGBwgJCgsMDQ4P",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793000005000,
          "version": "v2"
        },
        "from_history": false,
        "learned_at": {
          "1": 1792408000000,
          "2": 1795000000000
        },
        "name": "gen1's key, judged by the record that retired it (the second)",
        "now": 1795086400000,
        "verdict": "retired"
      },
      {
        "accept": false,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiV0EzMDFlUlhGazBYWWU4OWZLcVdqYVg5QncxZm5FcDV1b29CM3FNSzVXYjZNNEpJODc3WlQ3TEE4cHphMGdDeWZFMWg2UlF1UGt2S0M5bVQyM2hZZGYybVR1UHc2LVVLUXA5OEQzelJ2OHV1YnV6Q2hlS1REbzhWVzhxVHA3NGU3bFdNWVhTaWJWOVFzLV9xSFN4WTIwMUxsZWx3aE9GUm16cjFFeHg3b1VyaFp6ZF81RUdDZnJ1RGRTNURnM1JzWlg2N242TWhvNW4ybzltbHlrMVpRZUNuNnBLbEd3R05waUMyZjRLV2liUjExMlI3YURHNTF1dUw0SVJiYmM5a25qYklrVTZQeEt0MDkwb0U0QkhJc0JZN1NCU0RndW9BMUtpNkdBMUlaTjM5Z3JSNHl1RzhsR2tyMDBobjVWcFd3SHR0dnhDbXQ1eUJaM3gwMTNSOU5kNmtFcUVyWE52MGNDVkZmWWhrX1FNIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiI5LXZfbm9LTjJfTUc4STlzUkNhTHlZaUNiTkRjV0luWllrS1B0RFNXbzFZIn0",
          "envelope_signature": "TVo1JTqdD_PvB2vHK8GOd0yf0zV9dxLP53WveeWsr_IzpjQcZM3jMLJmznHxi3OJmzDG4bTXn5EWn16Bc1WdBw",
          "message_id": "rotation-vector-4",
          "nonce": "BAUGBwgJCgsMDQ4P",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793000005000,
          "version": "v2"
        },
        "from_history": false,
        "learned_at": {
          "1": 1795000000000,
          "2": 1792408000000
        },
        "name": "gen1's key, the second record learned long ago",
        "now": 1795086400000,
        "verdict": "retired_window_closed"
      },
      {
        "accept": true,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiMnlLMFZ4SUxuaVBZUUV0T093Njl2cGRReWFON2c2WkpVclkyMlFqSjdESEw3YU1KdHNSYXhjaWhyWDJWZWVrSmVGNDNBXzdJRGdVSFNvZzBya2JBVjdRd2lhVnpnSTBLNWxUYUtTOTlBckxtMlo3VmgyVlVVQ29jSmthZkJNWDNTXzB5TWpienpUUkdIOXNuVnN3RDBMODNrV1Zva29ULXdGSEdvT3ZhN3NJbmJFeFpnS2tnYUFDQUxXb19kMEJKNWZvVDQ4MmFuQmJkaDd2U1VQeEhDVHd6Y1VCOE92X0I0a1NRSXNEMUtkNDZoSDBRc3pleXFpVzhlaV9hQnFQS3JGUWtnWm14MkdUZEFCMVpnQ1VkUWdDSEtkRTh0cDdodkR2RnpVTTRuZkUyRUJKWkJrMk9oX1RCRUF3VkY0ZUFLZVBUaEJmQXVON1IzbEVUZF8xVllBRDVtRTZhR0tGa0N2dlpseU9ieDUwIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJaQ2FGYnFSN3hzRzJweEx2LVg0elcyNnFXbmx2Wm1HUEl3dU9kYXNpNVdNIn0",
          "envelope_signature": "wsNxbdZm4bQG3X4jJqVEQGA4WSg9t-H6Wgp-ZYU5EJfo3HrMivXWbhLpredv-NJDk8FN9n0csy8Q0fQtLCOlBg",
          "message_id": "rotation-vector-6",
          "nonce": "BgcICQoLDA0ODxAR",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793186400000,
          "version": "v2"
        },
        "from_history": false,
        "learned_at": {
          "1": 1792408000000,
          "2": 1792408000000
        },
        "name": "the current key, every window closed",
        "now": 1795000000000,
        "verdict": "current"
      },
      {
        "accept": true,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiV2VjYlZpMVE4YVpyV2pTRzRSTHhOTWFtQVlHSzk0SXRhUkhJUEdBNV9pOVdIZ0pvNnZRY1RJV3BMcjVGdUtOTHNSMkhITWdNUERZblRUc2I5WkxMYkZZUDVwMmpyMFNMZ1I1LTB4c1hxVTRNR1prcDJ3MmRhaExaVjJTYUdpazlkQ2labFZBanZxRnJjNnlNTUNyRDVuemhLMlFHV0FRcG9HaUUwMlh5OUhGRDNpekYybHU0RThyLUR3S0RjMWc1NFhPTFBsUjVvakpmeFYzN3dOaEU5eFVoOThOU0lheGZWWWhQenFPSzF0cnhQQkxZZWd4b0t2b1RkRVgtbjV5SGFRdjV3Si1pTnlOWUNxaktZdUpWUUxmRkdoaXNpT0JHeXVSXzFJbG9md0VRT3IzU2JMT1RabDRiQVZmakVkSm5STkMxTW54UnF3VUpPR2p0d2xsenFSbWlPX1dKS1pYUnI1Y3VFX2xXbThvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJEUHNTMEhYY1gza0ZZR0dzQWtmaWNic1I0Q3RGUVdiUVZaNWJkd3ltSlM0In0",
          "envelope_signature": "KI6ttt9fH2755fSo0rQbUzimjfGSSIiAMNTITKE9xm2FCSAqkvCc94xDp0DG-V5cY2wdL88ea-_3p3OBE6NLAw",
          "message_id": "rotation-vector-7",
          "nonce": "BwgJCgsMDQ4PEBES",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1792913600000,
          "version": "v2"
        },
        "from_history": true,
        "learned_at": {
          "1": 1795000000000,
          "2": 1795000000000
        },
        "name": "the current key from history",
        "now": 1795000000000,
        "verdict": "current"
      },
      {
        "accept": false,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0Ijoib0F6bW9oLU1TNjdKMG1ndFhPY3UzT1JMVXNiWTVTODBHbDEtelVoVFlRYkxJZE54VTAzc0ppdnpORjRqMHA0bFNZRC16TnJfNXE4a0JMN3ZaTmp4cl9PUVkzUzVOUVlQY2N2SGVoZ2tzdnVYRGczOUpVLXFoaWIwbzFZZGQ4eGc1VjFYSzFfZ2pBTUQxbHVES1FjU2kyRWlFNThvVWJSd0JZMDU0OTJmeWNxVzRUZU55Q01aY0RFUXhXdHhLeENxYjF3QVhuaTNkbHNCdWQyMGRhS0JLMWx4NW50c1ZhYVhvNWNXb1g1RG1ieDRGOFFhWEVNX19Ha2xjYkpKazBMWFVxYk1JcXhQOVBJLVpsbGhGZ203RmdCdERueHgtNjdRUUNGN0o2aTNIeVdjY0Z6bVpvQWtvZVYyQVRNWFF5RUNOd0sxcm9UcUlEbF9Bby00ZXNwV3ZZYy15eUN5cWk2aGcycGk0MXhjU1pZIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJXTDY0RURHZmx2MGdYd0N2andEM1JHdjFuS1YzQ0c4WXpZS0ZMUVpPZEhFIn0",
          "envelope_signature": "D2HkiHe2kRJOhevQ-CyocGZgE9qEouHyVtQndc-tAkpHKApk1E618o6iwIljCASIPjONGhXKymr1zJCH7VTfDg",
          "message_id": "rotation-vector-3",
          "nonce": "AwQFBgcICQoLDA0O",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793000000001,
          "version": "v2"
        },
        "from_history": true,
        "learned_at": {
          "1": 1795000000000,
          "2": 1795000000000
        },
        "name": "the first key after its retirement, from history",
        "now": 1795000000000,
        "verdict": "invalid"
      },
      {
        "accept": false,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0Ijoib0F6bW9oLU1TNjdKMG1ndFhPY3UzT1JMVXNiWTVTODBHbDEtelVoVFlRYkxJZE54VTAzc0ppdnpORjRqMHA0bFNZRC16TnJfNXE4a0JMN3ZaTmp4cl9PUVkzUzVOUVlQY2N2SGVoZ2tzdnVYRGczOUpVLXFoaWIwbzFZZGQ4eGc1VjFYSzFfZ2pBTUQxbHVES1FjU2kyRWlFNThvVWJSd0JZMDU0OTJmeWNxVzRUZU55Q01aY0RFUXhXdHhLeENxYjF3QVhuaTNkbHNCdWQyMGRhS0JLMWx4NW50c1ZhYVhvNWNXb1g1RG1ieDRGOFFhWEVNX19Ha2xjYkpKazBMWFVxYk1JcXhQOVBJLVpsbGhGZ203RmdCdERueHgtNjdRUUNGN0o2aTNIeVdjY0Z6bVpvQWtvZVYyQVRNWFF5RUNOd0sxcm9UcUlEbF9Bby00ZXNwV3ZZYy15eUN5cWk2aGcycGk0MXhjU1pZIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJXTDY0RURHZmx2MGdYd0N2andEM1JHdjFuS1YzQ0c4WXpZS0ZMUVpPZEhFIn0",
          "envelope_signature": "D2HkiHe2kRJOhevQ-CyocGZgE9qEouHyVtQndc-tAkpHKApk1E618o6iwIljCASIPjONGhXKymr1zJCH7VTfDg",
          "message_id": "rotation-vector-3",
          "nonce": "AwQFBgcICQoLDA0O",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793000000001,
          "version": "v2"
        },
        "from_history": false,
        "learned_at": {
          "1": 1795000000000,
          "2": 1795000000000
        },
        "name": "the first key after its retirement, the window open",
        "now": 1795086400000,
        "verdict": "invalid"
      },
      {
        "accept": false,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoiaUlXbndITGs5eXQ3WV9fRFVHZlRsNnhvVHVFM1pPcjNmWnpsdDZkbU5hTGJrWHdsdFZFVUlIckFyVW9xMlZmYlpUc1ZGNzIydkN6XzUyZ3dPamZhSlhZR1ozSklZbnZabS00RFo1T213eEtGV3A4VWJoQWwyVVZqaVkzSkVzTFNROEZ4dkkzdXppcGtETWU4MHJnZ08weW56TlQySERkZktmVHRhVVFKYkxaRUhPUVl6YTZ6VDF0T0JpN25FZ1lUeW4xUUs0T21kUWZ0M3BkSHZRTk15dGx2QmloaEdvUmpxeTZIS0Uwa0RFeXhGSWZjRmxIbnRUTmFNOHQ4TzNDWEdIeE1lYzhyR0FQNlpjRUhQLVdfVHpxNzRkczVma29WRjBOeEE2UTR6VzJ1Y0ZSNGVvQkR2cEdOajlqR0pRR2syMEdBQU50VlVqcnZRTGJnUnhPbEZjRUpxbDdsSWlnTzllcEpsaXl3SDZvIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJHZlFTS0lHdEoycWtpUmZFVVk2a2ItM0xSSzhkZEZTejlFdXNacVRTTm1JIn0",
          "envelope_signature": "15LhKXUG-rsolvCwMenJL_JFzjBS3hWpU7WoN67PhfhxhNHQgq8kooiI5-K829-5DWgpJOXL7Pe8tj9DVyfeAw",
          "message_id": "rotation-vector-5",
          "nonce": "BQYHCAkKCwwNDg8Q",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793100060000,
          "version": "v2"
        },
        "from_history": false,
        "learned_at": {
          "1": 1795000000000,
          "2": 1795000000000
        },
        "name": "gen1's key after gen2 retired it, the window open",
        "now": 1795086400000,
        "verdict": "invalid"
      },
      {
        "accept": false,
        "envelope": {
          "ciphertext": "eyJjaXBoZXJ0ZXh0IjoidEctOGtpX1pRVUY0aFUwQWttUkNDN21TMUxaNk1iWENtUXg5cWcwajhhWlNZRHVmM3prVTFHb2FhZ1lQRloycjlCbVdhbXl6cmx0V1BrRmRSYW9UWVlPaGdvNWdwYldGemtzVC0xRXcwZXVKZWJSSXVCM21JbUtvcEd3RzRGRU5nbWdub2lrSEt5ZDl4TXNURFVrOGtNenFLUTFlX0o3c0x5R3NPUHQ1SEZzamQzaGFRS2tJNGRKbGwwb3VmZ3BYVUZxNlFyTXB4c3otRnlTb2RpemZWNlROLXRwX2xrMThwUnlpdHlnNW9ZSlRUTk9xajJBeWF4RkZJUW5tMnptNWlFenQzV2tiNzdTRDZTSlZCVlhZTTMydmIyRVdKUENwZFJ2clR6NEF2VHIxejR5a0Qwa0tJVUY2NWNzajhUWUJIdDhCeGRQc0djMXVLSThHQUEyZ085RU43ZFRwSjNpM2xxUFJIQlhmbW1JIiwiZXBoZW1lcmFsX3B1YmxpY19rZXkiOiJTVDZDX0hSR1Nsa21pQmRpUFNCVHhldU9MTVNwaUxULTRYbnNhd0VOVXgwIn0",
          "envelope_signature": "iLbaPxZ-w1vAJxgdCFy7sVCa4dCJz6OwbiCqmBHLkUr16OGCFokojtVA6CcdrfvFGJ-I_69uM1HUvST_lw2dBg",
          "message_id": "rotation-vector-8",
          "nonce": "CAkKCwwNDg8QERIT",
          "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "sender_device_id": "alice-mac",
          "sent_at": 1793100001000,
          "version": "v2"
        },
        "from_history": false,
        "learned_at": {
          "1": 1795000000000,
          "2": 1795000000000
        },
        "name": "mallory's key",
        "now": 1795086400000,
        "verdict": "invalid"
      }
    ],
    "key_chain": [
      {
        "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
        "generation": 1,
        "issued_at": 1793000000000,
        "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
        "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
        "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
        "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
      },
      {
        "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
        "generation": 2,
        "issued_at": 1793100000000,
        "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
        "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
        "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
        "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
      }
    ],
    "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
  },
  "safety_code": {
    "algorithm": "blob(x) = raw signing key || raw encryption key (64 bytes); digest = SHA-512(min(blob_a, blob_b) || max(blob_a, blob_b)) with bytewise order; 12 groups: for i in 0..12, int.from_bytes(digest[5i:5i+5], big) % 100000 as 5 digits",
    "pairs": [
      {
        "a": "alice",
        "b": "bob",
        "code": "803980625326578984140489804850154215949988092315438762497538"
      },
      {
        "a": "alice",
        "b": "mallory",
        "code": "756774759678821171416948354498991771968258812958146090870777"
      },
      {
        "a": "alice",
        "b": "alice",
        "code": "757149165177478408622272469138419397326937133853250316570948"
      }
    ]
  },
  "signed_orders": {
    "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
    "admin_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
    "canonical_delete": "tao-silence:account-delete:v1\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndeleted-by:account\nsigner-account-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\nissued-at:1795000000000",
    "canonical_wipe": "tao-silence:device-wipe:v1\naccount-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\ndevice-id:alice-phone\nordered-by:account\nsigner-account-id:O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW\nordered-at:1795000000000",
    "chain_extends": [
      {
        "extends": true,
        "held": [],
        "name": "nothing held, nothing offered",
        "offered": []
      },
      {
        "extends": true,
        "held": [],
        "name": "nothing held",
        "offered": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          }
        ]
      },
      {
        "extends": true,
        "held": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          }
        ],
        "name": "the same chain",
        "offered": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          }
        ]
      },
      {
        "extends": true,
        "held": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          }
        ],
        "name": "one record more",
        "offered": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ]
      },
      {
        "extends": false,
        "held": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "name": "shorter than the held one",
        "offered": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          }
        ]
      },
      {
        "extends": false,
        "held": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          }
        ],
        "name": "a fork of the first record",
        "offered": [
          {
            "encryption_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "jCTb3UHG03Zzf5_izCEFkQv5LYMqxN2Sw9NtO2Zijg9e0VijooKFMEQI-OULL3Gh16vgfxWzW9Oxw80De9YHCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "hJGX5qTkqAPuuQIkoOYUf1qOyqSYnPddK8Ma0GaeqqJ-rNVJxqx4f5IarZQ4fLcGmU4GnukY3VK7jEw2nAoiAg",
            "signing_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po"
          }
        ]
      }
    ],
    "deletion_statements": [
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "from the account itself",
        "signer": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "key_chain": [],
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "statement": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "deleted_by": "account",
          "issued_at": 1795000000000,
          "signature": "8xtzNGI_Xtyuai1h4DCSMAujxLYU8qKjB0G4k-q_Vo-1APR4YMv_kPA3_TvTN9Q-iIvy3VM5cGV1bg1lgOVcCw",
          "signer_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW"
        },
        "valid": true
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "from the pinned server admin",
        "signer": {
          "account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "key_chain": [],
          "signing_public_key": "SB7edy2hV4XJ5ZoIYgG4w_nDBxKeP8bX80qk3-1YFOU"
        },
        "statement": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "deleted_by": "admin",
          "issued_at": 1795000000000,
          "signature": "Ld1tFOlwgyZof5Hd4muT3aj_fGNS4P7Df5w6jDe2oaVj_EMwXYORNzQZadF-9Rl8iyUXV-yQdNPunIMkosChBQ",
          "signer_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF"
        },
        "valid": true
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": null,
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "from the admin, but the device pinned no admin",
        "signer": {
          "account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "key_chain": [],
          "signing_public_key": "SB7edy2hV4XJ5ZoIYgG4w_nDBxKeP8bX80qk3-1YFOU"
        },
        "statement": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "deleted_by": "admin",
          "issued_at": 1795000000000,
          "signature": "Ld1tFOlwgyZof5Hd4muT3aj_fGNS4P7Df5w6jDe2oaVj_EMwXYORNzQZadF-9Rl8iyUXV-yQdNPunIMkosChBQ",
          "signer_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF"
        },
        "valid": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "for another account",
        "signer": {
          "account_id": "NRNDOBg7copPKt2vFMwhzgcDp4YverAwnNp0RIl504u",
          "key_chain": [],
          "signing_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po"
        },
        "statement": {
          "account_id": "NRNDOBg7copPKt2vFMwhzgcDp4YverAwnNp0RIl504u",
          "deleted_by": "account",
          "issued_at": 1795000000000,
          "signature": "k_POlYz6ZxmMyMxWJRj8DPurlufO6y136fpYSJ7kjgolCsbFL4wMMfstKqAyTZ4C-tgu2DeWm8uQx3wOutMlAw",
          "signer_account_id": "NRNDOBg7copPKt2vFMwhzgcDp4YverAwnNp0RIl504u"
        },
        "valid": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "signed by mallory for alice",
        "signer": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "key_chain": [],
          "signing_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po"
        },
        "statement": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "deleted_by": "account",
          "issued_at": 1795000000000,
          "signature": "POY495gDRAw8YnQEnbbdB0nCVjmtFLrChU85SlqOo3QOROoPsRqQQzEBiNNAEL4_Dh4nm4hgNiUn1fkFBcbMAQ",
          "signer_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW"
        },
        "valid": false
      }
    ],
    "device_id": "alice-phone",
    "key_rotated": [
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "key_chain": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          }
        ],
        "name": "the chain past the device's generation",
        "proven": true
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [
            {
              "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
              "generation": 1,
              "issued_at": 1793000000000,
              "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
              "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
              "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
              "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
            }
          ],
          "key_generation": 1,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
        },
        "key_chain": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          },
          {
            "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
            "generation": 2,
            "issued_at": 1793100000000,
            "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
            "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
            "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
            "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
          }
        ],
        "name": "two records past a device at generation 1",
        "proven": true
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "key_chain": [],
        "name": "no chain",
        "proven": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [
            {
              "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
              "generation": 1,
              "issued_at": 1793000000000,
              "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
              "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
              "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
              "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
            }
          ],
          "key_generation": 1,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
        },
        "key_chain": [
          {
            "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
            "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
          }
        ],
        "name": "not longer than the device's generation",
        "proven": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [
            {
              "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
              "generation": 1,
              "issued_at": 1793000000000,
              "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
              "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
              "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
              "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
            }
          ],
          "key_generation": 1,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
        },
        "key_chain": [
          {
            "encryption_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po",
            "generation": 1,
            "issued_at": 1793000000000,
            "previous_signature": "jCTb3UHG03Zzf5_izCEFkQv5LYMqxN2Sw9NtO2Zijg9e0VijooKFMEQI-OULL3Gh16vgfxWzW9Oxw80De9YHCQ",
            "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
            "signature": "hJGX5qTkqAPuuQIkoOYUf1qOyqSYnPddK8Ma0GaeqqJ-rNVJxqx4f5IarZQ4fLcGmU4GnukY3VK7jEw2nAoiAg",
            "signing_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po"
          }
        ],
        "name": "a fork",
        "proven": false
      }
    ],
    "note": "docs/protocol.md \"Signed orders\". keys as key_bundle_v2.derivation: alice s=1 (the account, key_rotation's account and chain), gen1 s=11, gen2 s=21, bob s=3 (the server admin), mallory s=7; the fork is alice's first key reissued to mallory's. Each case: the order or statement, its signer, the holder (the device: its account, device id, key, generation, own chain up to that generation, pinned admin and the admin chain it holds) and whether it must be accepted.",
    "wipe_orders": [
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "from the account, its first key, to a device at generation 0",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "account",
          "signature": "HT9S3MO3zeiEiyJEj6sEmN90CF29IKFwt41XoX3yYZPgxkAnW3arz3xfwn9Rtb1XkMnfGgPs8N-8YiiY5Kk_CQ",
          "signer_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW"
        },
        "signer": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "key_chain": [],
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "valid": true
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "from the account, a newer key along a chain from the device's key",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "account",
          "signature": "0FPBsOvmFPXqiIjuaUjOfr71ohGyCOxcpIl4rmB2af8Udbn5pAMfjvAEiYZf2aynnFq4Jojr1GjUP1J5ciAQBw",
          "signer_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW"
        },
        "signer": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "key_chain": [
            {
              "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
              "generation": 1,
              "issued_at": 1793000000000,
              "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
              "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
              "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
              "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
            }
          ],
          "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
        },
        "valid": true
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [
            {
              "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
              "generation": 1,
              "issued_at": 1793000000000,
              "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
              "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
              "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
              "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
            }
          ],
          "key_generation": 1,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
        },
        "name": "from the account, generation 2, to a device holding generation 1",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "account",
          "signature": "f0YmPFJMWxa0D2vBaTe_ew1itKtGeupcw8FeXNWtuTkAbqls08Ct_ZQ0rlC8dFCg182j3M0cig1mzxTxC5qfCg",
          "signer_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW"
        },
        "signer": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "key_chain": [
            {
              "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
              "generation": 1,
              "issued_at": 1793000000000,
              "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
              "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
              "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
              "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
            },
            {
              "encryption_public_key": "_zLBUBlZiGcfz9hPrGSQMZC3DK046ypzAQaiBp1f3ns",
              "generation": 2,
              "issued_at": 1793100000000,
              "previous_signature": "cEnebDutJETdj0nvKqaA07gXO4uhln39UWLvbOJ7yMq34HKb1kSWLZRNSJ2CiEQ7VpRyQhNxzsvUMlnLUqpUAw",
              "previous_signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM",
              "signature": "9tf0WW_UNPTgNoYcLRWZRw-dm57YfunFof36zz7xldC75Iip6xHT1ndO3u8yRDjWF39-ddynTO4xsw3YLM25Bg",
              "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
            }
          ],
          "signing_public_key": "bcadRy9_QPR2nq2xWbMu2uabBymjMneYDQdDZTEfTXc"
        },
        "valid": true
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "from the pinned server admin",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "admin",
          "signature": "68tyd04o-NiLBBsSonAn77FH2qDpvO1eER7RxRqVoUxtxPVovsWQCeuGxAmVY24GRnkTLpnreh6bPcXQHMhuAw",
          "signer_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF"
        },
        "signer": {
          "account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "key_chain": [],
          "signing_public_key": "SB7edy2hV4XJ5ZoIYgG4w_nDBxKeP8bX80qk3-1YFOU"
        },
        "valid": true
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": null,
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "from the admin, but the device pinned no admin",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "admin",
          "signature": "68tyd04o-NiLBBsSonAn77FH2qDpvO1eER7RxRqVoUxtxPVovsWQCeuGxAmVY24GRnkTLpnreh6bPcXQHMhuAw",
          "signer_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF"
        },
        "signer": {
          "account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "key_chain": [],
          "signing_public_key": "SB7edy2hV4XJ5ZoIYgG4w_nDBxKeP8bX80qk3-1YFOU"
        },
        "valid": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "from an admin that is not the pinned one",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "admin",
          "signature": "8nAoeIbV0EP7_mbA2nDpFkFC7jNqFYrSHiMIEaZZXVcrnMkcsezv4M6dF16ftBpV22b3RAJjA8yiCGgOlTydBg",
          "signer_account_id": "NRNDOBg7copPKt2vFMwhzgcDp4YverAwnNp0RIl504u"
        },
        "signer": {
          "account_id": "NRNDOBg7copPKt2vFMwhzgcDp4YverAwnNp0RIl504u",
          "key_chain": [],
          "signing_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po"
        },
        "valid": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "the account signs as the admin",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "admin",
          "signature": "Fh_uMilmsA11pL9rXaScePPM6gGMX10MIYuiVdvVfMnBgO39wmRzjvlNRzz1e1ZaW1Gc33oBT9-AdbrnuU4KBA",
          "signer_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW"
        },
        "signer": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "key_chain": [],
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "valid": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "for another device",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-mac",
          "ordered_at": 1795000000000,
          "ordered_by": "account",
          "signature": "Xh4wvnHdojHHJIAUAufox17vz3JptkUXoktoyMNhASpU-gnCXP9iBYQMVJ1gaeg7WtLb7DyRiUmeMI3d6DSeAg",
          "signer_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW"
        },
        "signer": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "key_chain": [],
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "valid": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "for another account",
        "order": {
          "account_id": "NRNDOBg7copPKt2vFMwhzgcDp4YverAwnNp0RIl504u",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "account",
          "signature": "XbbYpcGh_2OFrv4b-9DKCqgNuHjiMcLmYHs1soO9Mbxwv6e5d93kOWQ85coU5niyzWb_Dgj7nZbn5fgse6P6Ag",
          "signer_account_id": "NRNDOBg7copPKt2vFMwhzgcDp4YverAwnNp0RIl504u"
        },
        "signer": {
          "account_id": "NRNDOBg7copPKt2vFMwhzgcDp4YverAwnNp0RIl504u",
          "key_chain": [],
          "signing_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po"
        },
        "valid": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "signed by another key than the signer's",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "account",
          "signature": "t2H1bxnFMpCadKZaF6McOe8GkGS2yw-q_mDSm5MQea9c_jmZ9q3LKoL_p4zs2BvO2E4VzANShe-6q2P07Ky6Bw",
          "signer_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW"
        },
        "signer": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "key_chain": [],
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "valid": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "a signer whose chain does not hold for the account",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "account",
          "signature": "t2H1bxnFMpCadKZaF6McOe8GkGS2yw-q_mDSm5MQea9c_jmZ9q3LKoL_p4zs2BvO2E4VzANShe-6q2P07Ky6Bw",
          "signer_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW"
        },
        "signer": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "key_chain": [],
          "signing_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po"
        },
        "valid": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "a signature over another time",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000001,
          "ordered_by": "account",
          "signature": "HT9S3MO3zeiEiyJEj6sEmN90CF29IKFwt41XoX3yYZPgxkAnW3arz3xfwn9Rtb1XkMnfGgPs8N-8YiiY5Kk_CQ",
          "signer_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW"
        },
        "signer": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "key_chain": [],
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "valid": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [
            {
              "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
              "generation": 1,
              "issued_at": 1793000000000,
              "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
              "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
              "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
              "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
            }
          ],
          "key_generation": 1,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
        },
        "name": "a fork of the chain the device holds",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "account",
          "signature": "t2H1bxnFMpCadKZaF6McOe8GkGS2yw-q_mDSm5MQea9c_jmZ9q3LKoL_p4zs2BvO2E4VzANShe-6q2P07Ky6Bw",
          "signer_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW"
        },
        "signer": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "key_chain": [
            {
              "encryption_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po",
              "generation": 1,
              "issued_at": 1793000000000,
              "previous_signature": "jCTb3UHG03Zzf5_izCEFkQv5LYMqxN2Sw9NtO2Zijg9e0VijooKFMEQI-OULL3Gh16vgfxWzW9Oxw80De9YHCQ",
              "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
              "signature": "hJGX5qTkqAPuuQIkoOYUf1qOyqSYnPddK8Ma0GaeqqJ-rNVJxqx4f5IarZQ4fLcGmU4GnukY3VK7jEw2nAoiAg",
              "signing_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po"
            }
          ],
          "signing_public_key": "ANBaHR6iUTltVXr71FiLPG2Z2-uXL-0QoyVi6ibc3Po"
        },
        "valid": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [
            {
              "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
              "generation": 1,
              "issued_at": 1793000000000,
              "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
              "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
              "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
              "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
            }
          ],
          "key_generation": 1,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
        },
        "name": "the device's retired key, after the device took the new one",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "account",
          "signature": "HT9S3MO3zeiEiyJEj6sEmN90CF29IKFwt41XoX3yYZPgxkAnW3arz3xfwn9Rtb1XkMnfGgPs8N-8YiiY5Kk_CQ",
          "signer_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW"
        },
        "signer": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "key_chain": [],
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "valid": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [
            {
              "encryption_public_key": "V17seB38mWNeW7vEa0oX0i1a2y62EF0sIEHnD4txWF4",
              "generation": 1,
              "issued_at": 1793000000000,
              "previous_signature": "9R6BlMd5wa64B9ZOHG5Wm8QNJiKK62R84eN06nSqfaC5KzDDnGHelvSixSCkGgFIoE9nLrKkFd3cKUBxMHdcCQ",
              "previous_signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ",
              "signature": "-RRmdMLja03gjU3oHLd1A6qIAVOheR2jIP33cXAH_G1n4Nl2RuSEEfzpKkvZBHQmGfGlTa08XwrGfdEkmh4sDA",
              "signing_public_key": "VCgh6VKd0a0kO_3_XGQKZRlLSBaYemUN6GHXzp5BemM"
            }
          ],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "the admin's chain does not extend the one the device holds for the admin",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "admin",
          "signature": "68tyd04o-NiLBBsSonAn77FH2qDpvO1eER7RxRqVoUxtxPVovsWQCeuGxAmVY24GRnkTLpnreh6bPcXQHMhuAw",
          "signer_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF"
        },
        "signer": {
          "account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "key_chain": [],
          "signing_public_key": "SB7edy2hV4XJ5ZoIYgG4w_nDBxKeP8bX80qk3-1YFOU"
        },
        "valid": false
      },
      {
        "holder": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "admin_held_chain": [],
          "device_id": "alice-phone",
          "held_chain": [],
          "key_generation": 0,
          "pinned_admin": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "name": "an unknown ordered_by",
        "order": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "device_id": "alice-phone",
          "ordered_at": 1795000000000,
          "ordered_by": "server",
          "signature": "O3sRgBHyx_mnrnppQq8elz5-4U9gbQYU57eqARAavVTmooNToVqz8CJbKk4aMprPfGvBh63vX-D3HWcklSmbAw",
          "signer_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW"
        },
        "signer": {
          "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
          "key_chain": [],
          "signing_public_key": "ebVWLo_mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ"
        },
        "valid": false
      }
    ]
  },
  "transfer_payload": {
    "check_at": 1793000000,
    "derivation": "alice's keys (key_bundle_v2.derivation); the body is base64url (no padding) of compact JSON with sorted keys; read every case with now = the case's created_at (check_at)",
    "invalid": [
      {
        "error": "no_server_url",
        "payload": "eyJhY2NvdW50Ijp7ImVuY3J5cHRpb25fcHJpdmF0ZV9rZXkiOiJaV1puYUdscWEyeHRibTl3Y1hKemRIVjJkM2g1ZW50OGZYNV9nSUdDZzRRIiwic2lnbmluZ19wcml2YXRlX2tleSI6IkFRSURCQVVHQndnSkNnc01EUTRQRUJFU0V4UVZGaGNZR1JvYkhCMGVIeUEiLCJ2ZXJzaW9uIjoidjEifSwiYWNjb3VudF9pZCI6Ik83TWp4ZzNzRUNtQ2hQM1JCeUxOSjdrVDhRbGdJZ096WWpScXcxZmFUTVciLCJjcmVhdGVkX2F0IjoxNzkzMDAwMDAwLCJkZXZpY2VfaWQiOiJhbGljZS1uZXctcGhvbmUiLCJraW5kIjoidGFvLWFjY291bnQtdHJhbnNmZXIiLCJsYWJlbCI6IkFsaWNlJ3MgaVBob25lIiwidmVyc2lvbiI6InYxIn0",
        "why": "no server_url: made by an older TaoS"
      },
      {
        "error": "no_server_url",
        "payload": "eyJhY2NvdW50Ijp7ImVuY3J5cHRpb25fcHJpdmF0ZV9rZXkiOiJaV1puYUdscWEyeHRibTl3Y1hKemRIVjJkM2g1ZW50OGZYNV9nSUdDZzRRIiwic2lnbmluZ19wcml2YXRlX2tleSI6IkFRSURCQVVHQndnSkNnc01EUTRQRUJFU0V4UVZGaGNZR1JvYkhCMGVIeUEiLCJ2ZXJzaW9uIjoidjEifSwiYWNjb3VudF9pZCI6Ik83TWp4ZzNzRUNtQ2hQM1JCeUxOSjdrVDhRbGdJZ096WWpScXcxZmFUTVciLCJjcmVhdGVkX2F0IjoxNzkzMDAwMDAwLCJkZXZpY2VfaWQiOiJhbGljZS1uZXctcGhvbmUiLCJraW5kIjoidGFvLWFjY291bnQtdHJhbnNmZXIiLCJsYWJlbCI6IkFsaWNlJ3MgaVBob25lIiwic2VydmVyX3VybCI6Imh0dHBzOi8vY2hhdC5leGFtcGxlLm9yZy90YW9zIiwidmVyc2lvbiI6InYxIn0",
        "why": "server_url has a path, so it is not an origin"
      },
      {
        "error": "no_server_url",
        "payload": "eyJhY2NvdW50Ijp7ImVuY3J5cHRpb25fcHJpdmF0ZV9rZXkiOiJaV1puYUdscWEyeHRibTl3Y1hKemRIVjJkM2g1ZW50OGZYNV9nSUdDZzRRIiwic2lnbmluZ19wcml2YXRlX2tleSI6IkFRSURCQVVHQndnSkNnc01EUTRQRUJFU0V4UVZGaGNZR1JvYkhCMGVIeUEiLCJ2ZXJzaW9uIjoidjEifSwiYWNjb3VudF9pZCI6Ik83TWp4ZzNzRUNtQ2hQM1JCeUxOSjdrVDhRbGdJZ096WWpScXcxZmFUTVciLCJjcmVhdGVkX2F0IjoxNzkzMDAwMDAwLCJkZXZpY2VfaWQiOiJhbGljZS1uZXctcGhvbmUiLCJraW5kIjoidGFvLWFjY291bnQtdHJhbnNmZXIiLCJsYWJlbCI6IkFsaWNlJ3MgaVBob25lIiwic2VydmVyX3VybCI6Imh0dHA6Ly9jaGF0LmV4YW1wbGUub3JnIiwidmVyc2lvbiI6InYxIn0",
        "why": "server_url is http:// on a host that is not local"
      }
    ],
    "valid": [
      {
        "account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
        "created_at": 1793000000,
        "device_id": "alice-new-phone",
        "label": "Alice's iPhone",
        "payload": "eyJhY2NvdW50Ijp7ImVuY3J5cHRpb25fcHJpdmF0ZV9rZXkiOiJaV1puYUdscWEyeHRibTl3Y1hKemRIVjJkM2g1ZW50OGZYNV9nSUdDZzRRIiwic2lnbmluZ19wcml2YXRlX2tleSI6IkFRSURCQVVHQndnSkNnc01EUTRQRUJFU0V4UVZGaGNZR1JvYkhCMGVIeUEiLCJ2ZXJzaW9uIjoidjEifSwiYWNjb3VudF9pZCI6Ik83TWp4ZzNzRUNtQ2hQM1JCeUxOSjdrVDhRbGdJZ096WWpScXcxZmFUTVciLCJjcmVhdGVkX2F0IjoxNzkzMDAwMDAwLCJkZXZpY2VfaWQiOiJhbGljZS1uZXctcGhvbmUiLCJraW5kIjoidGFvLWFjY291bnQtdHJhbnNmZXIiLCJsYWJlbCI6IkFsaWNlJ3MgaVBob25lIiwic2VydmVyX3VybCI6Imh0dHBzOi8vY2hhdC5leGFtcGxlLm9yZyIsInZlcnNpb24iOiJ2MSJ9",
        "server_url": "https://chat.example.org",
        "url": "taos://transfer-account?payload=eyJhY2NvdW50Ijp7ImVuY3J5cHRpb25fcHJpdmF0ZV9rZXkiOiJaV1puYUdscWEyeHRibTl3Y1hKemRIVjJkM2g1ZW50OGZYNV9nSUdDZzRRIiwic2lnbmluZ19wcml2YXRlX2tleSI6IkFRSURCQVVHQndnSkNnc01EUTRQRUJFU0V4UVZGaGNZR1JvYkhCMGVIeUEiLCJ2ZXJzaW9uIjoidjEifSwiYWNjb3VudF9pZCI6Ik83TWp4ZzNzRUNtQ2hQM1JCeUxOSjdrVDhRbGdJZ096WWpScXcxZmFUTVciLCJjcmVhdGVkX2F0IjoxNzkzMDAwMDAwLCJkZXZpY2VfaWQiOiJhbGljZS1uZXctcGhvbmUiLCJraW5kIjoidGFvLWFjY291bnQtdHJhbnNmZXIiLCJsYWJlbCI6IkFsaWNlJ3MgaVBob25lIiwic2VydmVyX3VybCI6Imh0dHBzOi8vY2hhdC5leGFtcGxlLm9yZyIsInZlcnNpb24iOiJ2MSJ9"
      }
    ]
  },
  "valid": [
    {
      "ciphertext": "eyJlcGhlbWVyYWxfcHVibGljX2tleSI6ImVwayIsImNpcGhlcnRleHQiOiJjdCJ9",
      "envelope_signature": "vNlxU4Cj9u4CNc2tydSz_WuqtEYLgu3GpJ5FzX7FJHS2udvqptgD62u0KBMQUaYSUBpgatltcqUjsag8eG3nCQ",
      "message_id": "11111111-1111-4111-8111-111111111111",
      "nonce": "AAECAwQFBgcICQoL",
      "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
      "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
      "sender_device_id": "alice-mac",
      "sent_at": 1793000000123
    },
    {
      "ciphertext": "eyJlcGhlbWVyYWxfcHVibGljX2tleSI6ImVwayIsImNpcGhlcnRleHQiOiJjdCJ9",
      "envelope_signature": "2NiQDuiI7hH2zRIr5fA0WBoPSxouEyP0nOUnMjsgKdmw50DP0i9KcnMvRTG6wD3nfkb5L2dYnUmLYxHBkS6_Cw",
      "message_id": "22222222-2222-4222-8222-222222222222",
      "nonce": "AAECAwQFBgcICQoL",
      "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
      "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
      "sender_device_id": "alice-mac",
      "sent_at": 1718764800
    },
    {
      "ciphertext": "eyJlcGhlbWVyYWxfcHVibGljX2tleSI6ImVwayIsImNpcGhlcnRleHQiOiJjdCJ9",
      "client_message_id": "cm-1",
      "envelope_signature": "L_oi2a2_CXLQBHpq_1z0bLWFYUbpisynSdhrR59MKryKNyZVoV5WmMgw8DVtkORF88S7kqfDgf2t8UJKu-avBQ",
      "message_id": "33333333-3333-4333-8333-333333333333",
      "nonce": "AAECAwQFBgcICQoL",
      "push_behavior": "suppress",
      "push_preview": "hi",
      "recipient_account_id": "Os77cUmvTYfBv3SDpQnYNRjX4aa6mcEO1Di3woFNzzF",
      "sender_account_id": "O7Mjxg3sECmChP3RByLNJ7kT8QlgIgOzYjRqw1faTMW",
      "sender_device_id": "alice-mac",
      "sent_at": 1793000000456,
      "thread_root_id": "root-1"
    }
  ]
}
"""#
}
#endif

nonisolated func canonicalRequest(
    method: String,
    path: String,
    timestamp: Int,
    nonce: String,
    body: Data,
    accountID: String,
    deviceID: String
) -> String {
    [
        "tao-silence:request:v1",
        "method:\(method)",
        "path:\(path)",
        "timestamp:\(timestamp)",
        "nonce:\(nonce)",
        "body-sha256:\(SHA256.hash(data: body).hexString)",
        "account-id:\(accountID)",
        "device-id:\(deviceID)",
    ].joined(separator: "\n")
}

/// docs/protocol.md "Request canon v2": v1 with the raw query (without `?`, empty when none) after
/// the path.
nonisolated func canonicalRequestV2(
    method: String,
    path: String,
    query: String,
    timestamp: Int,
    nonce: String,
    body: Data,
    accountID: String,
    deviceID: String
) -> String {
    [
        "tao-silence:request:v2",
        "method:\(method)",
        "path:\(path)",
        "query:\(query)",
        "timestamp:\(timestamp)",
        "nonce:\(nonce)",
        "body-sha256:\(SHA256.hash(data: body).hexString)",
        "account-id:\(accountID)",
        "device-id:\(deviceID)",
    ].joined(separator: "\n")
}

/// docs/protocol.md "Request canon v3": the v2 canon with the broker's origin and the signer first.
nonisolated func canonicalRequestV3(
    host: String,
    signer: String,
    method: String,
    path: String,
    query: String,
    timestamp: Int,
    nonce: String,
    body: Data,
    accountID: String,
    deviceID: String
) -> String {
    [
        "tao-silence:request:v3",
        "host:\(host)",
        "signer:\(signer)",
        "method:\(method)",
        "path:\(path)",
        "query:\(query)",
        "timestamp:\(timestamp)",
        "nonce:\(nonce)",
        "body-sha256:\(SHA256.hash(data: body).hexString)",
        "account-id:\(accountID)",
        "device-id:\(deviceID)",
    ].joined(separator: "\n")
}

/// Who signs a v3 request (docs/protocol.md "Device request keys"): this device's request key, or
/// the account's signing key.
nonisolated enum TaoRequestSigner: String, Sendable {
    case device
    case account
}

/// What signing needs to know about the broker and this device's clock (docs/protocol.md "Request
/// canon v2", "Request canon v3", "The device's clock"):
///
/// - the brokers (by origin) whose `GET /v1/server-info` listed `request-v2`, which get the v2 canon
///   — every other broker keeps getting v1, as before;
/// - `offset = server_time − now`, from each successful `server-info` and each `400 clock_skew`, 0
///   under 30 seconds either way. Signatures, new envelopes' `sent_at` and the transfer QR use
///   `now()`, the corrected clock.
///
/// Kept in the settings (on iOS the App Group's defaults, which the notification extension reads
/// too); a wipe clears them with the rest.
nonisolated final class TaoRequestClock: @unchecked Sendable {
    static let requestV2Capability = "request-v2"
    static let clockSkewCapability = "clock-skew"
    static let versionHeader = "x-tao-signature-version"
    /// An offset under this many seconds either way is 0.
    static let ignoredOffset = 30
    /// From this many seconds either way the person is told (docs/client.md "System messages").
    static let noticeableOffset = 300
    /// A broker's clock before this (2020) is not a clock: a test fixture or a broken host.
    static let plausibleServerTime = 1_600_000_000

    private static let offsetKey = "taos.clock-offset"
    private static let v2OriginsKey = "taos.request-v2-origins"

    static let requestV3Capability = "request-v3"
    static let deviceKeysV2Capability = "device-keys-v2"
    static let signerHeader = "x-tao-signer"
    static let hostHeader = "x-tao-host"
    private static let v3OriginsKey = "taos.request-v3-origins"
    private static let boundKey = "taos.request-key-bound"

    private struct State {
        var offset: Int
        var v2Origins: Set<String>
        var v3Origins: Set<String>
        /// docs/client.md "Device request keys": `origin account device` of every binding this device
        /// knows the broker holds.
        var bound: Set<String>
    }

    private let defaults: TaoScopedDefaults
    private let state: OSAllocatedUnfairLock<State>

    /// One per space: two servers' clocks need not agree. Without a store behind `defaults` it keeps
    /// everything in memory (tests).
    init(defaults: TaoScopedDefaults) {
        self.defaults = defaults
        let offset = defaults.integer(forKey: Self.offsetKey)
        let origins = Set(defaults.stringArray(forKey: Self.v2OriginsKey) ?? [])
        let v3 = Set(defaults.stringArray(forKey: Self.v3OriginsKey) ?? [])
        let bound = Set(defaults.stringArray(forKey: Self.boundKey) ?? [])
        state = OSAllocatedUnfairLock(initialState: State(offset: offset, v2Origins: origins, v3Origins: v3, bound: bound))
    }

    /// Whether a request to `url` is signed with the v3 canon: its broker listed `request-v3`.
    func signsV3(_ url: URL) -> Bool {
        guard let origin = Self.origin(of: url) else { return false }
        return state.withLock { $0.v3Origins.contains(origin) }
    }

    private static func bindingKey(origin: String, accountID: String, deviceID: String) -> String {
        "\(origin) \(accountID) \(deviceID)"
    }

    /// Whether this device knows its request key is bound for `accountID`/`deviceID` at `origin`.
    func isBound(origin: String, accountID: String, deviceID: String) -> Bool {
        let key = Self.bindingKey(origin: origin, accountID: accountID, deviceID: deviceID)
        return state.withLock { $0.bound.contains(key) }
    }

    /// `isBound` for the server at `serverURL`.
    func isBound(serverURL: String, accountID: String, deviceID: String) -> Bool {
        guard let origin = URL(string: serverURL).flatMap(Self.origin(of:)) else { return false }
        return isBound(origin: origin, accountID: accountID, deviceID: deviceID)
    }

    /// Remembers (or forgets) that the broker at `serverURL` bound this device's request key.
    func setBound(_ bound: Bool, serverURL: String, accountID: String, deviceID: String) {
        guard let origin = URL(string: serverURL).flatMap(Self.origin(of:)) else { return }
        let key = Self.bindingKey(origin: origin, accountID: accountID, deviceID: deviceID)
        let all = state.withLock { current -> [String]? in
            guard current.bound.contains(key) != bound else { return nil }
            if bound { current.bound.insert(key) } else { current.bound.remove(key) }
            return current.bound.sorted()
        }
        if let all { defaults.set(all, forKey: Self.boundKey) }
    }

    /// Seconds to add to this device's clock.
    var offset: Int { state.withLock { $0.offset } }

    /// The corrected clock.
    func now() -> Date { Date().addingTimeInterval(TimeInterval(offset)) }

    /// Now in Unix milliseconds on the corrected clock (docs/protocol.md "The device's clock"): what
    /// an envelope's `sent_at` and every other signed time takes.
    func sentAtNow() -> Int { Int((now().timeIntervalSince1970 * 1000).rounded()) }

    /// `offset = serverTime − now`, 0 under 30 s either way. A `serverTime` before 2020 is ignored.
    func adopt(serverTime: Int, now: Date = Date()) {
        guard serverTime >= Self.plausibleServerTime else { return }
        let raw = serverTime - Int(now.timeIntervalSince1970.rounded())
        let offset = abs(raw) < Self.ignoredOffset ? 0 : raw
        let changed = state.withLock { current -> Bool in
            guard current.offset != offset else { return false }
            current.offset = offset
            return true
        }
        if changed { defaults.set(offset, forKey: Self.offsetKey) }
    }

    /// A successful `GET /v1/server-info` from `serverURL`: its clock and whether it takes v2.
    func noteServerInfo(_ info: ServerInfoPayload, serverURL: String, now: Date = Date()) {
        adopt(serverTime: info.serverTime, now: now)
        guard let origin = URL(string: serverURL).flatMap(Self.origin(of:)) else { return }
        let takesV2 = info.capabilities?.contains(Self.requestV2Capability) == true
        let takesV3 = info.capabilities?.contains(Self.requestV3Capability) == true
        let (origins, v3) = state.withLock { current -> ([String]?, [String]?) in
            var origins: [String]?, v3: [String]?
            if current.v2Origins.contains(origin) != takesV2 {
                if takesV2 { current.v2Origins.insert(origin) } else { current.v2Origins.remove(origin) }
                origins = current.v2Origins.sorted()
            }
            if current.v3Origins.contains(origin) != takesV3 {
                if takesV3 { current.v3Origins.insert(origin) } else { current.v3Origins.remove(origin) }
                v3 = current.v3Origins.sorted()
            }
            return (origins, v3)
        }
        if let origins { defaults.set(origins, forKey: Self.v2OriginsKey) }
        if let v3 { defaults.set(v3, forKey: Self.v3OriginsKey) }
    }

    /// Whether a request to `url` is signed with the v2 canon.
    func signsV2(_ url: URL) -> Bool {
        guard let origin = Self.origin(of: url) else { return false }
        return state.withLock { $0.v2Origins.contains(origin) }
    }

    /// `scheme://host[:port]`, lowercased, without the default port (443 for https, 80 for http):
    /// the broker's public address normalized (docs/protocol.md "Request canon v3").
    static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), var host = url.host(percentEncoded: false)?.lowercased(),
              !host.isEmpty else { return nil }
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        let defaultPort = scheme == "https" ? 443 : scheme == "http" ? 80 : nil
        guard let port = url.port, port != defaultPort else { return "\(scheme)://\(host)" }
        return "\(scheme)://\(host):\(port)"
    }

    /// The query string byte for byte as the URL sends it, without `?`; empty when there is none.
    static func rawQuery(of url: URL) -> String {
        url.query(percentEncoded: true) ?? ""
    }

    /// `400 {"error": "clock_skew", "server_time": N}`: the broker's clock, else nil.
    static func clockSkewServerTime(status: Int, body: Data) -> Int? {
        guard status == 400,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              object["error"] as? String == "clock_skew",
              let serverTime = (object["server_time"] as? NSNumber)?.intValue else { return nil }
        return serverTime
    }
}

// MARK: - System messages (docs/protocol.md "System messages", docs/client.md "System messages")

/// One message of `GET /v1/system-messages`: what the server itself says to the account. Neither
/// sealed nor signed — the broker says it about itself, like the roster.
nonisolated struct TaoSystemMessage: Codable, Hashable, Identifiable, Sendable {
    var id: Int
    var code: String
    var severity: String
    var params: [String: TaoJSONValue]
    /// English, the parameters filled in: what is shown for a `code` this client does not know.
    var text: String
    var createdAtMs: Int64

    static let securitySeverity = "security"

    var isSecurity: Bool { severity == Self.securitySeverity }
    var date: Date { Date(timeIntervalSince1970: Double(createdAtMs) / 1000) }

    enum CodingKeys: String, CodingKey {
        case id, code, severity, params, text
        case createdAtMs = "created_at_ms"
    }

    init(id: Int, code: String, severity: String, params: [String: TaoJSONValue] = [:], text: String, createdAtMs: Int64) {
        self.id = id
        self.code = code
        self.severity = severity
        self.params = params
        self.text = text
        self.createdAtMs = createdAtMs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        code = (try? container.decodeIfPresent(String.self, forKey: .code)) ?? ""
        severity = (try? container.decodeIfPresent(String.self, forKey: .severity)) ?? "info"
        params = (try? container.decodeIfPresent([String: TaoJSONValue].self, forKey: .params)) ?? [:]
        text = (try? container.decodeIfPresent(String.self, forKey: .text)) ?? ""
        createdAtMs = (try? container.decodeIfPresent(Int64.self, forKey: .createdAtMs)) ?? 0
    }

    /// A parameter as text: a string as it is, a whole number without its fraction.
    func param(_ key: String) -> String? {
        switch params[key] {
        case .string(let value): value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
        case .number(let value): value.rounded() == value && abs(value) < 1e15 ? String(Int64(value)) : String(value)
        case .bool(let value): String(value)
        default: nil
        }
    }

    /// The line in the device's language (docs/client.md "System messages", the words table).
    var words: String { TaoSystemMessageText.words(for: self) }

    /// docs/client.md "Registration by invitation": someone registered with an invitation — with
    /// `contact_added: true` they are this account's contact already. The roster is pulled at once,
    /// so the new contact shows without waiting for the daily pull; a pull is idempotent, so the flag
    /// is not needed to decide.
    var asksForRosterPull: Bool { code == TaoSystemMessageText.accountJoinedCode }
}

/// `GET /v1/system-messages?after=…&limit=…`. A message that does not decode is skipped, never the page.
nonisolated struct TaoSystemMessagesPage: Decodable, Sendable {
    var messages: [TaoSystemMessage]
    var hasMore: Bool
    var readUpToID: Int

    enum CodingKeys: String, CodingKey {
        case messages
        case hasMore = "has_more"
        case readUpToID = "read_up_to_id"
    }

    private struct Lenient: Decodable {
        var value: TaoSystemMessage?
        init(from decoder: Decoder) throws { value = try? TaoSystemMessage(from: decoder) }
    }

    init(messages: [TaoSystemMessage], hasMore: Bool, readUpToID: Int) {
        self.messages = messages
        self.hasMore = hasMore
        self.readUpToID = readUpToID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        messages = ((try? container.decode([Lenient].self, forKey: .messages)) ?? []).compactMap(\.value)
        hasMore = (try? container.decodeIfPresent(Bool.self, forKey: .hasMore)) ?? false
        readUpToID = (try? container.decodeIfPresent(Int.self, forKey: .readUpToID)) ?? 0
    }
}

/// `PUT /v1/system-messages/read`.
nonisolated struct TaoSystemMessagesReadRequest: Encodable, Sendable {
    var upToID: Int
    enum CodingKeys: String, CodingKey { case upToID = "up_to_id" }
}

nonisolated struct TaoSystemMessagesReadResponse: Decodable, Sendable {
    var readUpToID: Int
    enum CodingKeys: String, CodingKey { case readUpToID = "read_up_to_id" }
}

/// The words of the Server feed and of its pushes (docs/client.md "System messages"). Shared with
/// the iOS notification service extension, which words a `kind: system` push the same way.
nonisolated enum TaoSystemMessageText {
    static let capability = "system-messages"
    /// The live socket's frame and the push's `kind`.
    static let kind = "system"
    /// The local line the client writes itself while its clock is off.
    static let clockSkewCode = "clock.skew"
    /// Someone registered with an invitation (docs/protocol.md "The invitation's creator").
    static let accountJoinedCode = "account.joined"

    /// The feed row's subtitle (`system_feed_subtitle`).
    static var feedSubtitle: String {
        String(localized: "Server", comment: "system_feed_subtitle: the subtitle of the Server feed row in Chats")
    }

    /// The neutral body of a `kind: system` push until it is worded (`push.system`).
    static var pushFallback: String {
        String(localized: "push.system", comment: "docs/client.md \"System messages\"")
    }

    static let chatMutedCode = "chat.muted"
    static let chatUnmutedCode = "chat.unmuted"

    /// The chat a line is about, which a tap on it opens.
    static func chatID(of message: TaoSystemMessage) -> String? {
        guard [chatMutedCode, chatUnmutedCode].contains(message.code) else { return nil }
        return message.param("chat_id")
    }

    /// The line in this client's language. `chatName` is the name this device has for a chat.
    static func words(for message: TaoSystemMessage, chatName: (String) -> String? = { _ in nil }) -> String {
        let device = message.param("label") ?? message.param("device_id")
        switch message.code {
        case "device.added":
            if let device { return deviceAdded(device) }
        case "keys.rotated":
            if let device { return keysRotated(device) }
        case "device.wiped":
            if let device { return message.param("by") == "account" ? wipedByAccount(device) : wipedByAdmin(device) }
        case "device.signed_out":
            if let device { return deviceSignedOut(device) }
        case "device.removed":
            if let device { return deviceRemoved(device) }
        case "devices.forgotten":
            if let devices = message.param("devices") { return devicesForgotten(devices) }
        case "device.app_lock_off":
            if let device { return appLockOff(device) }
        case "device.app_lock_on":
            if let device { return appLockOn(device) }
        case accountJoinedCode:
            if let name = message.param("display_name") ?? message.param("account_id") { return accountJoined(name) }
        case chatMutedCode, chatUnmutedCode:
            guard let chatID = message.param("chat_id") else { break }
            let name = chatName(chatID) ?? message.param("name")
                ?? (chatID == TaoWe.chatID ? TaoWe.displayName : String(chatID.prefix(6)))
            if message.code == chatUnmutedCode { return chatUnmuted(name) }
            if let until = message.param("until_ms").flatMap(Double.init) {
                return chatMuted(name, until: TaoMuteEndText.text(Date(timeIntervalSince1970: until / 1000)))
            }
            if message.param("forever") == "true" { return chatMuted(name) }
        case "admin_token.failures":
            if let count = message.param("count") { return adminTokenFailures(count) }
        case clockSkewCode:
            if let seconds = message.param("offset_seconds").flatMap(Int.init) { return clockSkew(offsetSeconds: seconds) }
        default:
            break
        }
        // `announcement` and every code this client does not know: the broker's own text.
        return message.text
    }

    /// `system_clock_skew`, with the offset in whole minutes.
    static func clockSkew(offsetSeconds: Int) -> String {
        let minutes = String(max(1, Int((Double(abs(offsetSeconds)) / 60).rounded())))
        return String(localized: "This device's clock is off by \(minutes) minutes. TaoS corrected for it; set the time in the system settings.",
                      comment: "system_clock_skew")
    }

    private static func deviceAdded(_ device: String) -> String {
        String(localized: "A new device was connected to your account: \(device). If it wasn't you, erase it in Settings › Devices.",
               comment: "system_device_added")
    }

    private static func keysRotated(_ device: String) -> String {
        String(localized: "Your account's keys were reissued from \(device).", comment: "system_keys_rotated")
    }

    private static func wipedByAccount(_ device: String) -> String {
        String(localized: "\(device) is being erased, as ordered from another of your devices.", comment: "system_device_wiped_account")
    }

    private static func wipedByAdmin(_ device: String) -> String {
        String(localized: "\(device) is being erased, as ordered by the server admin.", comment: "system_device_wiped_admin")
    }

    private static func deviceRemoved(_ device: String) -> String {
        String(localized: "The server admin removed \(device) from your account.", comment: "system_device_removed")
    }

    private static func devicesForgotten(_ devices: String) -> String {
        String(localized: "Not used for a long time, so no longer among your devices: \(devices). A device comes back by itself when TaoS opens on it.",
               comment: "system_devices_forgotten")
    }

    private static func deviceSignedOut(_ device: String) -> String {
        String(localized: "\(device) signed out of the account.", comment: "system_device_signed_out")
    }

    private static func appLockOff(_ device: String) -> String {
        String(localized: "The server admin turned off the app lock on \(device).", comment: "system_app_lock_off")
    }

    private static func appLockOn(_ device: String) -> String {
        String(localized: "The server admin turned the app lock back on for \(device).", comment: "system_app_lock_on")
    }

    private static func accountJoined(_ name: String) -> String {
        String(localized: "\(name) joined the server by invitation.", comment: "system_account_joined")
    }

    private static func chatMuted(_ name: String, until end: String) -> String {
        String(localized: "The server admin muted the chat “\(name)” until \(end).", comment: "system_chat_muted_until; the last argument is a time")
    }

    private static func chatMuted(_ name: String) -> String {
        String(localized: "The server admin muted the chat “\(name)”.", comment: "system_chat_muted")
    }

    private static func chatUnmuted(_ name: String) -> String {
        String(localized: "The server admin unmuted the chat “\(name)”.", comment: "system_chat_unmuted")
    }

    private static func adminTokenFailures(_ count: String) -> String {
        String(localized: "The operator token was tried and refused \(count) times in a minute. Token requests wait a minute; check who has the token.",
               comment: "system_admin_token_failures")
    }
}

nonisolated func shortAccount(_ accountID: String) -> String {
    guard accountID.count > 12 else { return accountID }
    return "\(accountID.prefix(6))...\(accountID.suffix(6))"
}

/// The name a client shows for a contact that has none yet ("Contact 3fA9xQ...7LmP2z"). It is a
/// client's stand-in, never a name anybody chose: it is never sent as a roster override, and an
/// override that is one (older Apple clients wrote them) gives way to the contact's own name
/// (docs/client.md "Roster Sync").
nonisolated enum TaoPlaceholderName {
    static func contact(_ accountID: String) -> String { "Contact \(shortAccount(accountID))" }

    static func isPlaceholder(_ name: String?, accountID: String) -> Bool {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return true }
        let short = shortAccount(accountID)
        // The Apple clients' two stand-ins, and Android's ("Contact " and the id's first 8).
        return trimmed == "Contact \(short)" || trimmed == "Bot \(short)"
            || trimmed == "Contact \(accountID.prefix(8))"
    }

    /// What goes as `display_name` in `PUT /v1/roster/{id}`: the name, or nothing for a stand-in.
    static func override(_ name: String?, accountID: String) -> String? {
        isPlaceholder(name, accountID: accountID) ? nil : name?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// docs/client.md "Registration by invitation": "an account with chats", which an invitation link
/// must not move to another server. A chat is a message in it (Saved Messages included) or a group;
/// contacts alone are none — the broker makes the invitation's creator a contact at registration,
/// as it does the server's default contacts.
nonisolated enum TaoInviteMoveGuard {
    static func hasConversations(messageCounts: some Sequence<Int>, groupCount: Int, unhydratedHistory: Bool) -> Bool {
        unhydratedHistory || groupCount > 0 || messageCounts.contains { $0 > 0 }
    }
}

nonisolated extension Data {
    /// One pass over the ASCII bytes, like `base64URLString()`. The two `replacingOccurrences` calls
    /// went through `CFStringFindWithOptionsAndLocale`: an envelope decodes three of these, and at
    /// launch that was most of what decrypting the history replay cost.
    init(base64URL value: String) throws {
        var base64 = Data(value.utf8)
        base64.append(contentsOf: repeatElement(UInt8(ascii: "="), count: (4 - base64.count % 4) % 4))
        base64.withUnsafeMutableBytes { bytes in
            for index in bytes.indices {
                switch bytes[index] {
                case UInt8(ascii: "-"): bytes[index] = UInt8(ascii: "+")
                case UInt8(ascii: "_"): bytes[index] = UInt8(ascii: "/")
                default: break
                }
            }
        }

        guard let data = Data(base64Encoded: base64) else {
            throw TaoClientError.invalidBase64
        }
        self = data
    }

    static func secureRandom(count: Int) -> Data {
        var data = Data(count: count)
        _ = data.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, count, buffer.baseAddress!)
        }
        return data
    }

    /// One pass over the ASCII bytes. Three `replacingOccurrences` calls went through
    /// `CFStringFindWithOptionsAndLocale` and cost ~10 ms per avatar-sized image on every save.
    func base64URLString() -> String {
        var bytes = Array(base64EncodedData())
        var count = bytes.count
        while count > 0, bytes[count - 1] == UInt8(ascii: "=") {
            count -= 1
        }
        for index in 0..<count {
            switch bytes[index] {
            case UInt8(ascii: "+"): bytes[index] = UInt8(ascii: "-")
            case UInt8(ascii: "/"): bytes[index] = UInt8(ascii: "_")
            default: break
            }
        }
        bytes.removeLast(bytes.count - count)
        return String(decoding: bytes, as: UTF8.self)
    }
}

nonisolated extension SHA256.Digest {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    var base62String: String {
        Data(self).base62String()
    }
}

nonisolated extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

nonisolated extension Data {
    func base62String() -> String {
        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)
        if isEmpty || allSatisfy({ $0 == 0 }) {
            return "0"
        }

        var number = Array(self)
        var encoded: [UInt8] = []
        while number.contains(where: { $0 != 0 }) {
            var remainder = 0
            for index in number.indices {
                let value = remainder * 256 + Int(number[index])
                number[index] = UInt8(value / 62)
                remainder = value % 62
            }
            encoded.append(alphabet[remainder])
        }

        encoded.reverse()
        return String(decoding: encoded, as: UTF8.self)
    }

    static func + (lhs: Data, rhs: Data) -> Data {
        var data = lhs
        data.append(rhs)
        return data
    }
}

/// The human-comparable form of a contact's encryption key (design-spec §7.0 item 8, §4.15): the
/// SHA-256 of the **raw** public key, first 16 bytes, as 8 groups of 4 uppercase hex characters on
/// two lines — `"XXXX XXXX XXXX XXXX\nXXXX XXXX XXXX XXXX"`.
///
/// Contact Info shows it so two people can read it to each other; the app never claims that a match
/// proves anything beyond "we are looking at the same key".
nonisolated enum TaoKeyFingerprint {
    nonisolated static func format(_ keyData: Data) -> String {
        let digest = SHA256.hash(data: keyData)
        let groups = digest.prefix(16)
            .map { String(format: "%02X", $0) }
            .joined()
            .taoChunks(of: 4)
        return groups.prefix(4).joined(separator: " ")
            + "\n"
            + groups.dropFirst(4).joined(separator: " ")
    }
}

extension String {
    /// Splits into fixed-size chunks, left to right; the last chunk may be shorter.
    nonisolated fileprivate func taoChunks(of size: Int) -> [String] {
        guard size > 0 else { return [self] }
        var chunks: [String] = []
        var index = startIndex
        while index < endIndex {
            let next = self.index(index, offsetBy: size, limitedBy: endIndex) ?? endIndex
            chunks.append(String(self[index..<next]))
            index = next
        }
        return chunks
    }
}

// MARK: - We, the server's shared chat (docs/protocol.md "We", docs/client.md "We")

/// We is one chat for the people the server admin listed. A message is sealed once for every member,
/// the sender's own account included, and the broker delivers the copies without reading them. The
/// broker marks each copy `chat_id: "we"` and the payload says `"chat": "we"` as well: a copy is the
/// shared chat's only when **both** do, so neither the broker nor a member can move a message between
/// We and a direct chat.
nonisolated enum TaoWe {
    /// The chat's id on the wire, and the id of its conversation in both clients. An account id is a
    /// 43-character base62 digest, so it can never be "we".
    static let chatID = "we"
    /// The chat's fixed name: never translated, never edited.
    static let displayName = "We"
    /// `GET /v1/server-info` lists it when the broker has We.
    static let capability = "we-chat"
    /// One `POST /v1/we/messages` carries at most this many copies.
    static let copiesPerRequest = 1_000
    /// How many times one send reads the member list again after the broker named missing or
    /// refused recipients, before it waits for the next retry.
    static let membershipRounds = 3

    enum Route: Equatable, Sendable {
        /// An ordinary direct message: neither marker is set.
        case direct
        /// A message of We: both markers say "we".
        case we
        /// The markers disagree, or name a chat this client does not know: acknowledge and drop.
        case drop
    }

    /// `TaoChatRoute` without groups: an empty marker counts as none, a group's copy is `drop` here.
    /// The models route by `TaoChatRoute.of`, which names the group.
    static func route(envelopeChatID: String?, payloadChat: String?) -> Route {
        switch TaoChatRoute.of(envelopeChatID: envelopeChatID, payloadChat: payloadChat) {
        case .direct: .direct
        case .we: .we
        case .group, .drop: .drop
        }
    }

    static func route(_ envelope: MessageEnvelopePayload, probe: TaoPlaintextProbe) -> Route {
        route(envelopeChatID: envelope.chatID, payloadChat: probe.chat)
    }

    /// The recipients a send still owes a copy: every member the broker has not accepted one for.
    static func recipientsOwed(members: [TaoWeMember], accepted: Set<String>) -> [TaoWeMember] {
        // docs/client.md "Frozen accounts": a frozen member gets no copy — the broker would refuse it.
        members.filter { !accepted.contains($0.accountID) && !$0.isFrozen }
    }

    /// The members whose copy the broker refused because they are frozen: settled like accepted ones,
    /// so they are never sealed for again (docs/protocol.md "Frozen accounts").
    static func frozenRecipients(_ response: TaoWeSendResponsePayload) -> [String] {
        response.rejected.filter { $0.error == "account_frozen" }.map(\.recipientAccountID)
    }

    /// The copies of one message in requests of at most `copiesPerRequest`.
    static func batches(_ copies: [MessageEnvelopePayload]) -> [[MessageEnvelopePayload]] {
        stride(from: 0, to: copies.count, by: copiesPerRequest).map {
            Array(copies[$0..<min($0 + copiesPerRequest, copies.count)])
        }
    }

    /// The chat-list and notification line of a message: "Anna: hello".
    static func preview(author: String, text: String) -> String {
        "\(author): \(text)"
    }
}

/// A member of We as `GET /v1/we` lists it: what a sender seals for, and the name an author shows.
nonisolated struct TaoWeMember: Codable, Hashable, Sendable {
    var accountID: String
    var displayName: String?
    var signingPublicKey: String
    var encryptionPublicKey: String
    var addedAt: Int
    /// docs/protocol.md "Key bundle v2"; nil on older brokers and for an account without one.
    var keyBundle: TaoKeyBundlePayload? = nil
    /// docs/protocol.md "Frozen accounts": the member stays listed while switched off.
    var frozen: Bool? = nil
    /// docs/protocol.md "Key rotation".
    var keyChain: [TaoKeyRotationRecord]? = nil

    /// Whether the server admin has switched the member off.
    var isFrozen: Bool { frozen == true }

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case displayName = "display_name"
        case signingPublicKey = "signing_public_key"
        case encryptionPublicKey = "encryption_public_key"
        case addedAt = "added_at"
        case keyBundle = "key_bundle"
        case frozen
        case keyChain = "key_chain"
    }
}

/// `GET /v1/we`. Only a member sees the list; anyone else gets `member: false` and no members.
nonisolated struct TaoWeChatPayload: Codable, Hashable, Sendable {
    var chatID: String
    var member: Bool
    var members: [TaoWeMember]

    enum CodingKeys: String, CodingKey {
        case chatID = "chat_id"
        case member
        case members
    }
}

/// What a device keeps of We between launches: whether its account is in We and who is, as the
/// broker last said. Stored as one Optional field of each client's snapshot.
nonisolated struct TaoWeState: Codable, Hashable, Sendable {
    var member: Bool
    var members: [TaoWeMember]
    /// docs/protocol.md "We's signed member list": the latest We document this device checked and
    /// applied. Once there is one, copies are sealed only to the people it lists — never again to
    /// the broker's word alone.
    var document: TaoGroupDocument? = nil
    /// The broker named a signed list this device could not apply while it has none applied (another
    /// admin's, one that does not verify): We sends nothing until a list holds.
    var documentRefused: Bool? = nil
    /// The signed lists this device checked up to `document`, each with the broker's
    /// `after_sequence` (`GET /v1/we/revisions`): who was in We when, for the authors of its copies
    /// and the lines its chat draws.
    var revisions: [TaoGroupRevisionRecord]? = nil
    /// The server admin `GET /v1/we` named: We is frozen while another admin signed its list.
    var serverAdminAccountID: String? = nil
    /// docs/protocol.md "Handing over to a new admin": this account signed the latest list as an
    /// earlier server admin, and hands it over.
    var handOver: Bool? = nil
    /// The names of everyone the list ever named on this device: an author who left We, and the
    /// lines its chat draws, still show a name.
    var knownNames: [String: String]? = nil

    /// What an answer of `GET /v1/we` leaves. The broker names nobody to an account outside We,
    /// so the last list stays to name the authors of the history it keeps, read-only. The applied
    /// signed list stays until a checked one replaces it (`TaoWeSigned.check`).
    static func from(_ chat: TaoWeChatPayload, previous: TaoWeState?) -> TaoWeState {
        var names = previous?.knownNames ?? [:]
        for member in previous?.members ?? [] {
            if let name = member.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty { names[member.accountID] = name }
        }
        for member in chat.members {
            if let name = member.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty { names[member.accountID] = name }
        }
        return TaoWeState(member: chat.member, members: chat.member ? chat.members : previous?.members ?? [],
                          document: previous?.document, documentRefused: previous?.documentRefused,
                          revisions: previous?.revisions, serverAdminAccountID: previous?.serverAdminAccountID,
                          handOver: previous?.handOver, knownNames: names.isEmpty ? nil : names)
    }

    /// Whether We is frozen: the server admin `GET /v1/we` names did not sign the applied list.
    var isFrozen: Bool {
        guard let admin = serverAdminAccountID?.nilIfEmpty, let document else { return false }
        return document.adminAccountID != admin
    }

    /// The members a copy is sealed for: the broker's members that the applied signed list names,
    /// and none while a list was refused. Before this device applied a list: none on a broker that
    /// lists `we-signed` (`signedListRequired` — membership is unknown, the broker's word is not a
    /// list), all of the broker's members on an older one.
    func sealableMembers(signedListRequired: Bool) -> [TaoWeMember] {
        if documentRefused == true, document == nil { return [] }
        guard let document else { return signedListRequired ? [] : members }
        let signed = Set(document.members)
        return members.filter { signed.contains($0.accountID) }
    }

    /// The name an author shows, from the list, else the name the list gave before it took the
    /// author off; nil for somebody this device never saw on it.
    func name(of accountID: String) -> String? {
        members.first { $0.accountID == accountID }?.displayName?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? knownNames?[accountID]
    }
}

nonisolated struct TaoWeSendRequestPayload: Codable {
    var copies: [MessageEnvelopePayload]
}

nonisolated struct TaoWeCopyAcceptedPayload: Codable, Hashable {
    var messageID: String
    var recipientAccountID: String
    var serverSequence: Int
    var acceptedAtMS: Int?

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case recipientAccountID = "recipient_account_id"
        case serverSequence = "server_sequence"
        case acceptedAtMS = "accepted_at_ms"
    }
}

nonisolated struct TaoWeCopyRejectedPayload: Codable, Hashable {
    var messageID: String
    var recipientAccountID: String
    var error: String

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case recipientAccountID = "recipient_account_id"
        case error
    }
}

/// `POST /v1/we/messages`: the copies the broker stored, the ones it refused (a recipient outside
/// We), and the members that got none (the list changed under the sender).
nonisolated struct TaoWeSendResponsePayload: Codable, Hashable {
    var accepted: [TaoWeCopyAcceptedPayload]
    var rejected: [TaoWeCopyRejectedPayload]
    var missingAccountIDs: [String]

    enum CodingKeys: String, CodingKey {
        case accepted
        case rejected
        case missingAccountIDs = "missing_account_ids"
    }

    /// The list moved under the sender: read it again before sealing more copies. A copy refused
    /// because its member is frozen is not a change (the broker never names one as missing).
    var membershipChanged: Bool { rejected.contains { $0.error != "account_frozen" } || !missingAccountIDs.isEmpty }
}

extension TaoAccount {
    /// One sealed, signed copy of a We message for every given member, each under a transport id of
    /// its own. The own copy is quiet (it only reaches this account's other devices); every other copy
    /// of a message may notify, while a reaction, edit or delete never does (docs/protocol.md "Message
    /// features in We"). No copy carries a push preview (docs/client.md "We").
    func weCopies(plaintext: Data, deviceID: String, members: [TaoWeMember], clock: TaoRequestClock) throws -> [MessageEnvelopePayload] {
        try chatCopies(plaintext: plaintext, deviceID: deviceID, chatID: TaoWe.chatID, members: members, clock: clock)
    }
}

nonisolated extension TaoAccount {
    /// One sealed, signed copy of a shared chat's message per member (We's or a group's), each with
    /// its own transport id and the chat signed into the envelope. The own copy is quiet; a message
    /// may notify, a reaction, edit or delete never does. `botPlaintext` is the bot's own copy (with
    /// the history package) when it differs.
    func chatCopies(
        plaintext: Data, deviceID: String, chatID: String, members: [TaoWeMember],
        botAccountID: String? = nil, botPlaintext: Data? = nil, clock: TaoRequestClock
    ) throws -> [MessageEnvelopePayload] {
        let notifies = TaoPlaintextProbe(plaintext).mayNotify
        return try members.map { member in
            try messageEnvelope(
                senderDeviceID: deviceID,
                recipientAccountID: member.accountID,
                recipientEncryptionPublicKey: member.encryptionPublicKey,
                plaintext: member.accountID == botAccountID ? (botPlaintext ?? plaintext) : plaintext,
                pushBehavior: member.accountID == accountID || !notifies ? "suppress" : "notify",
                chatID: chatID, clock: clock
            )
        }
    }
}

extension TaoWe {
    /// `GET /v1/server-info` lists it when the broker takes We files (`POST /v1/files` with
    /// `chat_id: "we"`, `TaoServerClient.uploadEncryptedFile`).
    static let filesCapability = "we-files"
}

/// Any JSON value: Mini App state, and the attachments a group's history package carries as they
/// are (`TaoGroupHistoryEntry`). Here rather than in `TaoServerClient.swift` so the notification
/// extension, which builds `TaoCore.swift` alone, has it too.
nonisolated indirect enum TaoJSONValue: Codable, Hashable, Sendable {
    case object([String: TaoJSONValue])
    case array([TaoJSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    var foundationValue: Any {
        switch self {
        case .object(let value): value.mapValues(\.foundationValue)
        case .array(let value): value.map(\.foundationValue)
        case .string(let value): value
        case .number(let value): value
        case .bool(let value): value
        case .null: NSNull()
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([TaoJSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: TaoJSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

// MARK: - Groups (docs/group-chats.md §4.1, §5.4, §6.1, §7.1)

/// Groups, the shared code: the same functions as the bot library's `tao_bot/groups.py` and
/// tao-core's `group.rs`, pinned by `Bot/tests/group_vectors.json` (`TaoGroupVectors`, run by
/// `TaoGroupTests` and the iOS self-test). The canon of a group document and of a leave statement,
/// their signatures and checks; what a device does with a document it is handed (`decision`); the
/// effective membership; whether the author of a copy was a member when the broker stored it; who a
/// copy is sealed for (the bot only by `sealsForBot`), whom a message is addressed to, and which
/// messages the bot's history package carries. The route of a copy is `TaoChatRoute`.
///
/// Leaves and revisions handed to `effectiveMembership` and `isMember` must already be checked
/// (`verifyLeave`, `verifyDocument`): those two run per message and do no crypto. The shape rules are
/// the broker's, so a client never refuses what the broker took.
///
/// Signatures are checked as the key's hash names the account, or, for an account that reissued its
/// keys (docs/protocol.md "Key rotation and device keys"), by its `key_chain` as an envelope is: the
/// chain holds for the account and the key offered, and the signature verifies under that key or a
/// retired one when the document's or statement's `issued_at` is not later than its retirement.
nonisolated enum TaoGroups {
    /// `GET /v1/server-info` lists it when the broker has groups.
    static let capability = "groups"
    static let documentTag = "tao-silence:group:v1"
    static let leaveTag = "tao-silence:group-leave:v1"
    static let idPrefix = "grp_"
    static let idRandomLength = 22
    static let titleMaxLength = 120
    /// An account id is the base62 SHA-256 of a signing key (42 or 43 characters); as the broker, any
    /// 1–200 base62 characters pass.
    static let accountIDMaxLength = 200

    static let messageKind = "tao-silence-message"
    static let reactionKind = "tao-silence-reaction"
    static let editKind = "tao-silence-edit"
    static let deleteKind = "tao-silence-delete"

    private static let base62 = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")

    private static func isBase62<Bytes: Sequence>(_ bytes: Bytes) -> Bool where Bytes.Element == UInt8 {
        bytes.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    static func isAccountID(_ value: String) -> Bool {
        (1...accountIDMaxLength).contains(value.utf8.count) && isBase62(value.utf8)
    }

    /// `grp_` and 22 base62 characters: never an account id (no `_` in base62) nor "we".
    static func isGroupID(_ value: String) -> Bool {
        value.utf8.count == idPrefix.utf8.count + idRandomLength
            && value.utf8.starts(with: idPrefix.utf8)
            && isBase62(value.utf8.dropFirst(idPrefix.utf8.count))
    }

    /// Whether the document is We's member list (the group id "we"): the same canon, signature,
    /// checks and decision as a group's.
    static func isWeDocument(_ document: TaoGroupDocument) -> Bool {
        document.groupID == TaoWe.chatID
    }

    /// The unsigned next revision of the We document: revision 1 when nothing is applied, else the
    /// applied one's next, chained to its hash; `TaoAccount.signGroupDocument` sorts the people and
    /// signs it.
    static func nextWeDocument(
        adminAccountID: String, members: [String], issuedAt: Int, applied: TaoGroupDocument?
    ) -> TaoGroupDocument {
        TaoGroupDocument(
            groupID: TaoWe.chatID,
            revision: (applied?.revision ?? 0) + 1,
            previous: applied.map(documentHash) ?? "",
            adminAccountID: adminAccountID,
            title: TaoWe.displayName,
            archived: false,
            members: Set(members).sorted(by: precedes),
            botAccountID: nil,
            issuedAt: issuedAt
        )
    }

    /// A fresh group id from the system's CSPRNG; the admin's client picks it before the first
    /// signature.
    static func newGroupID() -> String {
        var generator = SystemRandomNumberGenerator()
        return idPrefix + String((0..<idRandomLength).map { _ in base62.randomElement(using: &generator)! })
    }

    /// Cc: line feeds, returns and NEL among them.
    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
    }

    /// `title` without the white space (Unicode White_Space) at its ends, as the broker trims it.
    static func trimmedTitle(_ title: String) -> String {
        let scalars = Array(title.unicodeScalars)
        guard let start = scalars.firstIndex(where: { !$0.properties.isWhitespace }),
              let end = scalars.lastIndex(where: { !$0.properties.isWhitespace }) else { return "" }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start...end])
        return String(view)
    }

    /// 1–120 Unicode scalars once trimmed of white space, no control characters anywhere
    /// (docs/group-chats.md §4.1, the broker's rule). Emoji, joiners and other format characters are
    /// fine. The admin's client signs the title trimmed (`signGroupDocument`).
    static func isValidTitle(_ title: String) -> Bool {
        !title.unicodeScalars.contains(where: isControl)
            && (1...titleMaxLength).contains(trimmedTitle(title).unicodeScalars.count)
    }

    /// What the admin signs: ten lines joined by "\n", no trailing newline.
    static func canonicalDocument(_ document: TaoGroupDocument) -> String {
        [
            documentTag,
            "group-id:\(document.groupID)",
            "revision:\(document.revision)",
            "previous:\(document.previous)",
            "admin-account-id:\(document.adminAccountID)",
            "title:\(document.title)",
            "archived:\(document.archived ? "true" : "false")",
            "members:\(document.members.joined(separator: ","))",
            "bot-account-id:\(document.bot ?? "")",
            "issued-at:\(document.issuedAt)",
        ].joined(separator: "\n")
    }

    /// The lowercase hex SHA-256 of the canon: the next revision's `previous`.
    static func documentHash(_ document: TaoGroupDocument) -> String {
        SHA256.hash(data: Data(canonicalDocument(document).utf8)).hexString
    }

    static func canonicalLeave(groupID: String, _ leave: TaoGroupLeave) -> String {
        [
            leaveTag,
            "group-id:\(groupID)",
            "account-id:\(leave.accountID)",
            "revision:\(leave.revision)",
            "issued-at:\(leave.issuedAt)",
        ].joined(separator: "\n")
    }

    /// Byte order: how the canon sorts people, and how every list here comes out.
    static func precedes(_ a: String, _ b: String) -> Bool {
        a.utf8.lexicographicallyPrecedes(b.utf8)
    }

    /// The rules of docs/group-chats.md §4.1 a signature cannot vouch for: the id, a revision from 1
    /// with `previous` empty exactly on revision 1, the title, people sorted by bytes without repeats
    /// (empty only in an archived group), the bot apart from them, a positive `issued_at`.
    ///
    /// The We document (`groupID` "we", docs/protocol.md "We's signed member list") is titled "We",
    /// never archived, has no bot, and may list nobody: We is there whether or not anyone is in it.
    static func isWellFormed(_ document: TaoGroupDocument) -> Bool {
        let we = isWeDocument(document)
        if we {
            guard document.title == TaoWe.displayName, !document.archived, document.bot == nil else { return false }
        } else {
            guard isGroupID(document.groupID) else { return false }
        }
        guard document.revision >= 1, document.issuedAt >= 1 else { return false }
        if document.revision == 1 {
            guard document.previous.isEmpty else { return false }
        } else {
            guard document.previous.utf8.count == 64,
                  document.previous.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                return false
            }
        }
        guard isAccountID(document.adminAccountID), isValidTitle(document.title) else { return false }
        let members = document.members
        guard !members.isEmpty || document.archived || we, members.allSatisfy(isAccountID) else { return false }
        for index in members.indices.dropLast() where !precedes(members[index], members[index + 1]) {
            return false
        }
        if let bot = document.bot {
            return isAccountID(bot) && !members.contains(bot)
        }
        return true
    }

    /// `signature` over `message` is `accountID`'s: its chain (empty for an account that never
    /// reissued its keys) holds for the account and `signingPublicKey`, and the signature verifies
    /// under that key or under a retired key of the chain when `issuedAt` is not later than that
    /// key's retirement. `currentOnly` (docs/protocol.md "Retired keys": what a device applies as the
    /// latest — a new revision, a hand-over, a leave statement it has not stored) takes the current
    /// key alone.
    private static func signedByAccount(
        _ accountID: String, signingPublicKey: String, keyChain: [TaoKeyRotationRecord],
        message: String, signature: String, issuedAt: Int, currentOnly: Bool = false
    ) -> Bool {
        guard TaoKeyRotation.chainProblem(
            accountID: accountID, chain: keyChain, signingPublicKey: signingPublicKey, encryptionPublicKey: nil
        ) == nil else { return false }
        if currentOnly { return TaoKeyRotation.verifies(signingPublicKey, message, signature) }
        return TaoKeyRotation.signingKeys(chain: keyChain, current: signingPublicKey).reversed().contains { key, retiredAt in
            (retiredAt.map { issuedAt <= $0 } ?? true) && TaoKeyRotation.verifies(key, message, signature)
        }
    }

    /// Rule 1: the document is well formed, the key is the one `admin_account_id` names (or its
    /// `keyChain` leads there), and the signature verifies over the canon.
    static func verifyDocument(
        _ document: TaoGroupDocument, adminSigningPublicKey: String, keyChain: [TaoKeyRotationRecord] = [],
        currentOnly: Bool = false
    ) -> Bool {
        !document.signature.isEmpty && isWellFormed(document)
            && signedByAccount(
                document.adminAccountID, signingPublicKey: adminSigningPublicKey, keyChain: keyChain,
                message: canonicalDocument(document), signature: document.signature, issuedAt: document.issuedAt,
                currentOnly: currentOnly
            )
    }

    /// Rule 5: the statement is the leaver's own — its key (or `keyChain`) is `account_id`'s and
    /// signs the canon — and belongs to `groupID`.
    static func verifyLeave(
        groupID: String, _ leave: TaoGroupLeave, signingPublicKey: String, keyChain: [TaoKeyRotationRecord] = [],
        currentOnly: Bool = false
    ) -> Bool {
        isGroupID(groupID) && (leave.groupID.isEmpty || leave.groupID == groupID) && !leave.signature.isEmpty
            && isAccountID(leave.accountID) && leave.revision >= 1 && leave.issuedAt >= 1
            && signedByAccount(
                leave.accountID, signingPublicKey: signingPublicKey, keyChain: keyChain,
                message: canonicalLeave(groupID: groupID, leave), signature: leave.signature, issuedAt: leave.issuedAt,
                currentOnly: currentOnly
            )
    }

    /// What a device does with a document it is handed (docs/group-chats.md §4.1, rules 1–4).
    enum Decision: String, Equatable, Sendable {
        /// The next revision of a known group, or a new group (whose admin becomes the server admin
        /// pin when the device has none yet).
        case apply
        /// Rule 3: a new group from an admin other than the pinned server admin — shown with the
        /// "another admin manages this group" banner, sending paused until the user checks the code
        /// and accepts.
        case foreignAdmin = "foreign_admin"
        /// The revision already applied, unchanged: nothing to do.
        case same
        /// Rule 1: malformed, or not signed by the key its admin's id names. Activity log.
        case invalid
        /// Rule 2: the group is pinned to another admin.
        case otherGroupAdmin = "other_group_admin"
        /// Rule 4: a revision at or below the applied one.
        case rollback
        /// Rule 4: exactly the next revision, but its `previous` is not the applied one's hash.
        case previousMismatch = "previous_mismatch"
        /// The applied revision's admin handed the group over to the admin this one names (rule 2
        /// lets it through): apply it, pin the group to the new admin, and move the server admin pin
        /// to it when the previous admin held that pin.
        case handOver = "hand_over"
    }

    /// Whether `document` hands `previous` over to a new admin (docs/group-chats.md §4.1, "Handing
    /// a group over"): exactly the next revision, chained to `previous`'s hash, of the same group or We,
    /// naming another admin, with the same title, archive and bot (or the bot dropped) and none but
    /// `previous`'s people. No crypto: see `verifyHandOver`.
    static func isHandOver(_ document: TaoGroupDocument, previous: TaoGroupDocument) -> Bool {
        document.groupID == previous.groupID
            && document.adminAccountID != previous.adminAccountID
            && previous.revision < Int.max && document.revision == previous.revision + 1
            && document.previous == documentHash(previous)
            && document.title == previous.title
            && document.archived == previous.archived
            && (document.bot == nil || document.bot == previous.bot)
            && Set(document.members).isSubset(of: Set(previous.members))
    }

    /// A hand-over holds: `document` is well formed, hands `previous` over, and `previous`'s admin
    /// signed it — the key is the one `previous.adminAccountID` names, or `keyChain` leads there.
    static func verifyHandOver(
        _ document: TaoGroupDocument, previous: TaoGroupDocument, previousAdminSigningPublicKey: String,
        keyChain: [TaoKeyRotationRecord] = [], currentOnly: Bool = false
    ) -> Bool {
        !document.signature.isEmpty && isWellFormed(document) && isHandOver(document, previous: previous)
            && signedByAccount(
                previous.adminAccountID, signingPublicKey: previousAdminSigningPublicKey, keyChain: keyChain,
                message: canonicalDocument(document), signature: document.signature, issuedAt: document.issuedAt,
                currentOnly: currentOnly
            )
    }

    /// The unsigned hand-over of `previous` to `newAdminAccountID`: the next revision with the same
    /// title, archive and bot, and `members` (`previous`'s when nil; fewer only — those who left
    /// against it, deleted accounts). `TaoAccount.signGroupHandOver` signs it.
    static func nextHandOver(
        _ previous: TaoGroupDocument, to newAdminAccountID: String, issuedAt: Int, members: [String]? = nil
    ) -> TaoGroupDocument {
        var document = previous
        document.revision = previous.revision + 1
        document.previous = documentHash(previous)
        document.adminAccountID = newAdminAccountID
        document.members = Set(members ?? previous.members).sorted(by: precedes)
        document.issuedAt = max(issuedAt, previous.issuedAt + 1)
        document.signature = ""
        return document
    }

    /// `applied` is the revision of this group the device holds (nil for a group it has not seen);
    /// `serverAdminAccountID` the admin of the first group it saw on this server; `adminKeyChain` the
    /// admin's key chain when it reissued its keys.
    ///
    /// A document naming another admin than `applied`'s is a hand-over only when `applied`'s admin
    /// signed it: `previousAdminSigningPublicKey` (and `previousAdminKeyChain`) are that admin's keys.
    /// Without them, or when it does not hold, it is `.otherGroupAdmin`. The revision already applied
    /// is `.same` before any signature is checked: a hand-over, once applied, is not signed by the
    /// admin it names.
    static func decision(
        for document: TaoGroupDocument, adminSigningPublicKey: String, adminKeyChain: [TaoKeyRotationRecord] = [],
        applied: TaoGroupDocument?, serverAdminAccountID: String?,
        previousAdminSigningPublicKey: String? = nil, previousAdminKeyChain: [TaoKeyRotationRecord] = []
    ) -> Decision {
        if let applied, applied.groupID == document.groupID {
            if applied.revision == document.revision, documentHash(applied) == documentHash(document) { return .same }
            if applied.adminAccountID != document.adminAccountID {
                guard let key = previousAdminSigningPublicKey?.nilIfEmpty,
                      verifyHandOver(document, previous: applied, previousAdminSigningPublicKey: key,
                                     keyChain: previousAdminKeyChain, currentOnly: true) else { return .otherGroupAdmin }
                return .handOver
            }
        }
        // docs/protocol.md "Retired keys": what is applied as the latest revision verifies under the
        // admin's current key only; a retired key is `.invalid` whatever its `issued_at`.
        guard verifyDocument(
            document, adminSigningPublicKey: adminSigningPublicKey, keyChain: adminKeyChain, currentOnly: true
        ) else { return .invalid }
        guard let applied else {
            if let admin = serverAdminAccountID?.nilIfEmpty, admin != document.adminAccountID {
                return .foreignAdmin
            }
            return .apply
        }
        guard applied.groupID == document.groupID else { return .invalid }
        guard applied.adminAccountID == document.adminAccountID else { return .otherGroupAdmin }
        let appliedHash = documentHash(applied)
        if document.revision <= applied.revision { return .rollback }
        if applied.revision < Int.max, document.revision == applied.revision + 1, document.previous != appliedHash {
            return .previousMismatch
        }
        return .apply
    }

    /// `members` of the revision minus the accounts with a (checked) leave against that very
    /// revision and minus deleted accounts; the bot likewise.
    static func effectiveMembership(
        _ document: TaoGroupDocument, leaves: [TaoGroupLeave], deleted: [String] = []
    ) -> TaoGroupMembership {
        var gone = Set(deleted)
        for leave in leaves where leave.revision == document.revision
            && (leave.groupID.isEmpty || leave.groupID == document.groupID) {
            gone.insert(leave.accountID)
        }
        return TaoGroupMembership(
            members: document.members.filter { !gone.contains($0) },
            botAccountID: document.bot.flatMap { gone.contains($0) ? nil : $0 }
        )
    }

    /// Whether `accountID` was in the effective membership when the broker stored a copy at
    /// `serverSequence` (docs/group-chats.md §4.3). A revision or leave the broker accepted with
    /// `after_sequence` A is in force for the copies after it (sequence > A). The revision in force is
    /// the highest one accepted before the copy; a copy older than every known revision is judged by
    /// the oldest known one, unless that is revision 1 — before it there was no group.
    static func isMember(
        _ accountID: String, atServerSequence serverSequence: Int,
        revisions: [TaoGroupRevisionRecord], leaves: [TaoGroupLeaveRecord]
    ) -> Bool {
        let ordered = revisions.sorted { $0.document.revision < $1.document.revision }
        guard let oldest = ordered.first else { return false }
        let inForce: TaoGroupRevisionRecord
        if let record = ordered.last(where: { $0.afterSequence < serverSequence }) {
            inForce = record
        } else if oldest.document.revision == 1 {
            return false
        } else {
            inForce = oldest
        }
        let document = inForce.document
        guard document.members.contains(accountID) || document.bot == accountID else { return false }
        return !leaves.contains { record in
            record.statement.accountID == accountID && record.statement.revision == document.revision
                && record.afterSequence < serverSequence
        }
    }

    /// `isMember` for We (docs/protocol.md "We's signed member list"): whether the author of a We copy
    /// stored at `serverSequence` was in We by the signed lists. We was there before its first signed
    /// list, and so was the broker's word: with no list known, or for a copy older than revision 1,
    /// the author counts. A copy older than every known revision but a later one is judged by the
    /// oldest known, as a group's; We has no leave statements.
    static func isWeMember(
        _ accountID: String, atServerSequence serverSequence: Int, revisions: [TaoGroupRevisionRecord]
    ) -> Bool {
        guard let oldest = revisions.min(by: { $0.document.revision < $1.document.revision }) else { return true }
        if oldest.document.revision == 1, revisions.allSatisfy({ $0.afterSequence >= serverSequence }) { return true }
        return isMember(accountID, atServerSequence: serverSequence, revisions: revisions, leaves: [])
    }

    /// docs/protocol.md "The chat's revision in a payload": a group or We payload without
    /// `chat_revision` that its author signed (`sent_at`) at or after this time is dropped;
    /// 2026-12-28T00:00:00Z, two weeks after the clients that send it.
    static let chatRevisionRequiredFrom = 1_798_416_000_000

    /// Another date for the code running under it — a test that drives copies without the field
    /// through the old rule whatever today is, or past the date before it comes.
    @TaskLocal static var chatRevisionRequiredFromOverride: Int?

    /// What a receiver does with a group or We copy by the `chat_revision` its payload names,
    /// as the bot library's `chat_revision_verdict` and tao-core's: the revision the sender sealed
    /// under decides, never the broker's `server_sequence`. `revisions` is the checked chain this
    /// device holds, the applied revision (`a`) the highest; `leaves` its checked statements.
    ///
    /// - No `chat_revision`: `.legacy` when no list is held (We before its first) or the copy was
    ///   signed before `requiredFrom`; `.outdated` after it.
    /// - A revision `r` that is held: `.mismatch` when the hash is not `r`'s; `.notMember` when `r`
    ///   does not list the author; `.removed` when the author left against `r`, or `r` is older than
    ///   `a` and the author is not in `a`'s effective membership; `.accept` otherwise.
    /// - A revision that is not held: `.hold` above `a`; below it `.accept` when the author is in
    ///   `a`'s effective membership, `.removed` when not.
    static func chatRevisionVerdict(
        author: String, named: TaoChatRevision?, revisions: [TaoGroupRevisionRecord], leaves: [TaoGroupLeaveRecord],
        sentAt: Int, requiredFrom: Int? = nil
    ) -> TaoChatRevisionVerdict {
        guard let applied = revisions.max(by: { $0.document.revision < $1.document.revision })?.document else {
            return named == nil ? .legacy : .hold
        }
        let requiredFrom = requiredFrom ?? chatRevisionRequiredFromOverride ?? chatRevisionRequiredFrom
        guard let named else { return taoTimestampMillis(sentAt) < requiredFrom ? .legacy : .outdated }
        let digest = named.hash.utf8
        guard named.revision >= 1, digest.count == 64,
              digest.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return .mismatch }
        let statements = leaves.map(\.statement)
        let membership = effectiveMembership(applied, leaves: statements)
        let inApplied = membership.members.contains(author) || membership.botAccountID == author
        guard let held = revisions.first(where: { $0.document.revision == named.revision })?.document else {
            if named.revision > applied.revision { return .hold }
            return inApplied ? .accept : .removed
        }
        guard documentHash(held) == named.hash else { return .mismatch }
        guard held.members.contains(author) || held.bot == author else { return .notMember }
        let leftAgainstNamed = statements.contains {
            $0.accountID == author && $0.revision == held.revision && ($0.groupID.isEmpty || $0.groupID == held.groupID)
        }
        return leftAgainstNamed || !inApplied ? .removed : .accept
    }

    /// docs/group-chats.md §7.1: whether the group's bot gets a copy. A message only when addressed
    /// to it; a reaction when its target is the bot's or was addressed to the bot; an edit when its
    /// target was addressed to the bot; a delete always; anything else never.
    static func sealsForBot(
        kind: String, addressedTo: [String], botAccountID: String?, target: TaoGroupMessageRef? = nil
    ) -> Bool {
        guard let bot = botAccountID?.nilIfEmpty else { return false }
        switch kind {
        case messageKind:
            return addressedTo.contains(bot)
        case reactionKind:
            guard let target else { return false }
            return target.authorAccountID == bot || target.addressedTo.contains(bot)
        case editKind:
            return target?.addressedTo.contains(bot) ?? false
        case deleteKind:
            return true
        default:
            return false
        }
    }

    /// The accounts a copy is sealed for, in byte order: every person of the effective membership
    /// (the sender's own account among them, for its other devices) and the bot when `sealForBot`.
    /// The bot sending seals for the people only. Empty when the sender is not a member.
    static func recipients(_ membership: TaoGroupMembership, ownAccountID: String, sealForBot: Bool) -> [String] {
        let bot = membership.botAccountID?.nilIfEmpty
        guard membership.members.contains(ownAccountID) || bot == ownAccountID else { return [] }
        var recipients = Set(membership.members)
        if sealForBot, let bot, bot != ownAccountID {
            recipients.insert(bot)
        }
        return recipients.sorted(by: precedes)
    }

    /// `addressed_to` of a message (docs/group-chats.md §5.4), in byte order: the members picked in
    /// the `@` suggestion, plus the bot when the message replies in a thread whose root the bot wrote
    /// or was addressed to the bot, plus the bot when the message quotes one of the bot's own
    /// (`reply_to`, rule 3: `replyToAuthor` is the quoted message's author). Never the sender itself.
    static func addressedTo(
        sender: String, mentioned: [String], botAccountID: String?, threadRoot: TaoGroupMessageRef? = nil,
        replyToAuthor: String? = nil
    ) -> [String] {
        var addressed = Set(mentioned.filter { !$0.isEmpty })
        if let bot = botAccountID?.nilIfEmpty, let threadRoot,
           threadRoot.authorAccountID == bot || threadRoot.addressedTo.contains(bot) {
            addressed.insert(bot)
        }
        if let bot = botAccountID?.nilIfEmpty, replyToAuthor == bot {
            addressed.insert(bot)
        }
        addressed.remove(sender)
        return addressed.sorted(by: precedes)
    }

    /// The history package of a message addressed to the bot (docs/group-chats.md §7.1): `timeline`
    /// is the group as the sender's device holds it, in order, up to but not including that message.
    /// The package is every message after the last one somebody (not the bot itself) addressed to the
    /// bot, deleted ones left out; the whole timeline when there is no such message.
    static func botHistory(_ timeline: [TaoGroupTimelineItem], botAccountID: String?) -> [TaoGroupHistoryEntry] {
        guard let bot = botAccountID?.nilIfEmpty else { return [] }
        let start = timeline.lastIndex { $0.addressedTo.contains(bot) && $0.entry.authorAccountID != bot }
            .map { $0 + 1 } ?? 0
        return timeline[start...].filter { !$0.deleted }.map(\.entry)
    }
}

/// `chat_revision` of a group or We payload (docs/protocol.md "The chat's revision in a payload"):
/// the revision of the member list the sender had applied when it sealed the copy, and the hex
/// SHA-256 of that revision's canon. Inside the ciphertext: the broker neither sees nor changes it.
nonisolated struct TaoChatRevision: Codable, Hashable, Sendable {
    var revision: Int
    var hash: String

    init(revision: Int, hash: String) {
        self.revision = revision
        self.hash = hash
    }

    init(_ document: TaoGroupDocument) {
        self.init(revision: document.revision, hash: TaoGroups.documentHash(document))
    }

    var payload: [String: Any] { ["revision": revision, "hash": hash] }

    /// The field a payload carries, nil when there is none or it is not one.
    static func named(in plaintext: Data) -> TaoChatRevision? {
        struct Probe: Decodable {
            var chatRevision: TaoChatRevision?
            enum CodingKeys: String, CodingKey { case chatRevision = "chat_revision" }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                chatRevision = try? container.decodeIfPresent(TaoChatRevision.self, forKey: .chatRevision)
            }
        }
        return (try? JSONDecoder().decode(Probe.self, from: plaintext))?.chatRevision
    }

    /// `plaintext` (a JSON object) with `chat_revision` set to `revision`, or taken out for nil.
    static func stamp(_ plaintext: Data, with revision: TaoChatRevision?) -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: plaintext)) as? [String: Any] else { return plaintext }
        if let revision { object["chat_revision"] = revision.payload } else { object["chat_revision"] = nil }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? plaintext
    }
}

/// What a receiver does with a group or We copy by its `chat_revision` (`TaoGroups.chatRevisionVerdict`).
nonisolated enum TaoChatRevisionVerdict: String, Hashable, Sendable {
    /// Show it.
    case accept
    /// No field from a sender that had none to give: judged by `server_sequence` as before.
    case legacy
    /// It names a revision newer than the applied one: kept aside until that revision is applied.
    case hold
    /// The named revision is held here with another hash (a forked member list): dropped.
    case mismatch
    /// The named revision does not list the author: dropped.
    case notMember = "not_member"
    /// The author is no longer in the chat: dropped, with a line.
    case removed
    /// No field after the date it became mandatory: dropped, with a line.
    case outdated
}

/// We and the groups: the chats whose messages go as one sealed copy per member, whose authors
/// are named above their bubbles, and where one deletes only one's own messages.
nonisolated enum TaoSharedChat {
    static func isShared(_ chatID: String) -> Bool {
        chatID == TaoWe.chatID || TaoGroups.isGroupID(chatID)
    }
}

/// Where a received copy belongs, the generalization of `TaoWe.route` (docs/group-chats.md §4.3):
/// the envelope's `chat_id` (on v2 the sender's, signed) and the payload's `chat` must agree, byte
/// for byte. Neither set (or empty) is a direct message; both "we" is We; both the same well-formed
/// group id is that group; anything else is acknowledged and dropped. Whether the group is known is
/// the caller's to check.
nonisolated enum TaoChatRoute: Equatable, Sendable {
    case direct
    case we
    case group(String)
    case drop

    static func of(envelopeChatID: String?, payloadChat: String?) -> TaoChatRoute {
        switch (envelopeChatID?.nilIfEmpty, payloadChat?.nilIfEmpty) {
        case (nil, nil):
            return .direct
        case let (envelope?, payload?) where envelope.utf8.elementsEqual(payload.utf8):
            if envelope == TaoWe.chatID { return .we }
            return TaoGroups.isGroupID(envelope) ? .group(envelope) : .drop
        default:
            return .drop
        }
    }
}

/// One revision of a group as its admin signed it (docs/group-chats.md §4.1), in its JSON form.
/// `members` are the people, sorted by bytes; the bot is apart in `botAccountID`. `previous` is the
/// hex SHA-256 of the previous revision's canon, empty for revision 1.
nonisolated struct TaoGroupDocument: Codable, Hashable, Sendable {
    var groupID: String
    var revision: Int
    var previous: String
    var adminAccountID: String
    var title: String
    var archived: Bool
    var members: [String]
    var botAccountID: String?
    var issuedAt: Int
    var signature: String = ""

    /// The bot, or nil (an empty id is none).
    var bot: String? { botAccountID?.nilIfEmpty }

    enum CodingKeys: String, CodingKey {
        case groupID = "group_id"
        case revision
        case previous
        case adminAccountID = "admin_account_id"
        case title
        case archived
        case members
        case botAccountID = "bot_account_id"
        case issuedAt = "issued_at"
        case signature
    }

    init(
        groupID: String, revision: Int, previous: String, adminAccountID: String, title: String,
        archived: Bool, members: [String], botAccountID: String?, issuedAt: Int, signature: String = ""
    ) {
        self.groupID = groupID
        self.revision = revision
        self.previous = previous
        self.adminAccountID = adminAccountID
        self.title = title
        self.archived = archived
        self.members = members
        self.botAccountID = botAccountID
        self.issuedAt = issuedAt
        self.signature = signature
    }

    /// Tolerant where the wire may say none in two ways: `previous` and `signature` null or absent,
    /// `bot_account_id` null, absent or empty.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        groupID = try container.decode(String.self, forKey: .groupID)
        revision = try container.decode(Int.self, forKey: .revision)
        previous = try container.decodeIfPresent(String.self, forKey: .previous) ?? ""
        adminAccountID = try container.decode(String.self, forKey: .adminAccountID)
        title = try container.decode(String.self, forKey: .title)
        archived = try container.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        members = try container.decodeIfPresent([String].self, forKey: .members) ?? []
        botAccountID = try container.decodeIfPresent(String.self, forKey: .botAccountID)?.nilIfEmpty
        issuedAt = try container.decode(Int.self, forKey: .issuedAt)
        signature = try container.decodeIfPresent(String.self, forKey: .signature) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(groupID, forKey: .groupID)
        try container.encode(revision, forKey: .revision)
        try container.encode(previous, forKey: .previous)
        try container.encode(adminAccountID, forKey: .adminAccountID)
        try container.encode(title, forKey: .title)
        try container.encode(archived, forKey: .archived)
        try container.encode(members, forKey: .members)
        try container.encode(bot, forKey: .botAccountID)
        try container.encode(issuedAt, forKey: .issuedAt)
        try container.encode(signature, forKey: .signature)
    }
}

/// A member's signed statement that it leaves, against the revision it names. `groupID` is empty
/// when the statement is listed under its group (`Group.leaves`), which then supplies it.
nonisolated struct TaoGroupLeave: Codable, Hashable, Sendable {
    var groupID: String = ""
    var accountID: String
    var revision: Int
    var issuedAt: Int
    var signature: String = ""

    enum CodingKeys: String, CodingKey {
        case groupID = "group_id"
        case accountID = "account_id"
        case revision
        case issuedAt = "issued_at"
        case signature
    }

    init(groupID: String = "", accountID: String, revision: Int, issuedAt: Int, signature: String = "") {
        self.groupID = groupID
        self.accountID = accountID
        self.revision = revision
        self.issuedAt = issuedAt
        self.signature = signature
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        groupID = try container.decodeIfPresent(String.self, forKey: .groupID) ?? ""
        accountID = try container.decode(String.self, forKey: .accountID)
        revision = try container.decode(Int.self, forKey: .revision)
        issuedAt = try container.decode(Int.self, forKey: .issuedAt)
        signature = try container.decodeIfPresent(String.self, forKey: .signature) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if !groupID.isEmpty { try container.encode(groupID, forKey: .groupID) }
        try container.encode(accountID, forKey: .accountID)
        try container.encode(revision, forKey: .revision)
        try container.encode(issuedAt, forKey: .issuedAt)
        try container.encode(signature, forKey: .signature)
    }
}

private nonisolated enum TaoGroupAfterSequenceKey: String, CodingKey {
    case afterSequence = "after_sequence"
}

/// A revision with the broker's `after_sequence` (`GET /v1/groups/{id}/revisions`: the document's
/// fields and `after_sequence` side by side).
nonisolated struct TaoGroupRevisionRecord: Codable, Hashable, Sendable {
    var document: TaoGroupDocument
    var afterSequence: Int

    init(document: TaoGroupDocument, afterSequence: Int) {
        self.document = document
        self.afterSequence = afterSequence
    }

    init(from decoder: Decoder) throws {
        document = try TaoGroupDocument(from: decoder)
        afterSequence = try decoder.container(keyedBy: TaoGroupAfterSequenceKey.self).decode(Int.self, forKey: .afterSequence)
    }

    func encode(to encoder: Encoder) throws {
        try document.encode(to: encoder)
        var container = encoder.container(keyedBy: TaoGroupAfterSequenceKey.self)
        try container.encode(afterSequence, forKey: .afterSequence)
    }
}

/// A leave statement with the broker's `after_sequence`.
nonisolated struct TaoGroupLeaveRecord: Codable, Hashable, Sendable {
    var statement: TaoGroupLeave
    var afterSequence: Int

    init(statement: TaoGroupLeave, afterSequence: Int) {
        self.statement = statement
        self.afterSequence = afterSequence
    }

    init(from decoder: Decoder) throws {
        statement = try TaoGroupLeave(from: decoder)
        afterSequence = try decoder.container(keyedBy: TaoGroupAfterSequenceKey.self).decode(Int.self, forKey: .afterSequence)
    }

    func encode(to encoder: Encoder) throws {
        try statement.encode(to: encoder)
        var container = encoder.container(keyedBy: TaoGroupAfterSequenceKey.self)
        try container.encode(afterSequence, forKey: .afterSequence)
    }
}

/// The effective membership of one revision: the people a copy goes to, and the bot.
nonisolated struct TaoGroupMembership: Codable, Hashable, Sendable {
    var members: [String]
    var botAccountID: String?

    enum CodingKeys: String, CodingKey {
        case members
        case botAccountID = "bot_account_id"
    }
}

/// What a sender knows of a message another one refers to (the target of a reaction or edit, the
/// root of a thread): its author and whom it was addressed to.
nonisolated struct TaoGroupMessageRef: Codable, Hashable, Sendable {
    var authorAccountID: String
    var addressedTo: [String] = []

    enum CodingKeys: String, CodingKey {
        case authorAccountID = "author_account_id"
        case addressedTo = "addressed_to"
    }
}

/// One message of the history package (`history`, docs/group-chats.md §5.4) in its current form:
/// edits applied. `attachments` are the message's own, as its payload carries them (lazy group files
/// with their keys).
nonisolated struct TaoGroupHistoryEntry: Codable, Hashable, Sendable {
    var clientMessageID: String
    var authorAccountID: String
    var sentAt: Int
    var text: String
    var threadRootID: String?
    var attachments: [TaoJSONValue]?

    enum CodingKeys: String, CodingKey {
        case clientMessageID = "client_message_id"
        case authorAccountID = "author_account_id"
        case sentAt = "sent_at"
        case text
        case threadRootID = "thread_root_id"
        case attachments
    }

    init(
        clientMessageID: String, authorAccountID: String, sentAt: Int, text: String,
        threadRootID: String? = nil, attachments: [TaoJSONValue]? = nil
    ) {
        self.clientMessageID = clientMessageID
        self.authorAccountID = authorAccountID
        self.sentAt = sentAt
        self.text = text
        self.threadRootID = threadRootID
        self.attachments = attachments
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clientMessageID = try container.decode(String.self, forKey: .clientMessageID)
        authorAccountID = try container.decode(String.self, forKey: .authorAccountID)
        sentAt = try container.decode(Int.self, forKey: .sentAt)
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        threadRootID = try container.decodeIfPresent(String.self, forKey: .threadRootID)?.nilIfEmpty
        attachments = try container.decodeIfPresent([TaoJSONValue].self, forKey: .attachments)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(clientMessageID, forKey: .clientMessageID)
        try container.encode(authorAccountID, forKey: .authorAccountID)
        try container.encode(sentAt, forKey: .sentAt)
        try container.encode(text, forKey: .text)
        try container.encodeIfPresent(threadRootID, forKey: .threadRootID)
        try container.encodeIfPresent(attachments, forKey: .attachments)
    }
}

/// A message of the group as the sender's device holds it, in order: the entry it would put in a
/// history package, whom it was addressed to, and whether it was deleted.
nonisolated struct TaoGroupTimelineItem: Codable, Hashable, Sendable {
    var entry: TaoGroupHistoryEntry
    var addressedTo: [String] = []
    var deleted: Bool = false

    enum CodingKeys: String, CodingKey {
        case addressedTo = "addressed_to"
        case deleted
    }

    init(entry: TaoGroupHistoryEntry, addressedTo: [String] = [], deleted: Bool = false) {
        self.entry = entry
        self.addressedTo = addressedTo
        self.deleted = deleted
    }

    init(from decoder: Decoder) throws {
        entry = try TaoGroupHistoryEntry(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        addressedTo = try container.decodeIfPresent([String].self, forKey: .addressedTo) ?? []
        deleted = try container.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
    }

    func encode(to encoder: Encoder) throws {
        try entry.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(addressedTo, forKey: .addressedTo)
        try container.encode(deleted, forKey: .deleted)
    }
}

nonisolated extension TaoAccount {
    /// docs/group-chats.md §4.1, the admin's client: `document` with its title trimmed and its people
    /// sorted (by bytes) and deduplicated, signed by this account. Refused when this account is not
    /// the document's admin or the document breaks a rule.
    func signGroupDocument(_ document: TaoGroupDocument) throws -> TaoGroupDocument {
        var unsigned = document
        unsigned.title = TaoGroups.trimmedTitle(document.title)
        unsigned.members = Set(document.members).sorted(by: TaoGroups.precedes)
        unsigned.botAccountID = document.bot
        unsigned.signature = ""
        guard unsigned.adminAccountID == accountID else { throw TaoGroupSigningError.notTheAdmin }
        guard TaoGroups.isWellFormed(unsigned) else { throw TaoGroupSigningError.brokenRule }
        unsigned.signature = try sign(TaoGroups.canonicalDocument(unsigned))
        return unsigned
    }

    /// docs/group-chats.md §4.1, "Handing a group over": this account, `previous`'s admin, hands the group
    /// (or We) over to `newAdminAccountID`; `members` are `previous`'s or fewer (nil: the same).
    func signGroupHandOver(
        _ previous: TaoGroupDocument, to newAdminAccountID: String, issuedAt: Int, members: [String]? = nil
    ) throws -> TaoGroupDocument {
        guard previous.adminAccountID == accountID else { throw TaoGroupSigningError.notThePreviousAdmin }
        var unsigned = TaoGroups.nextHandOver(previous, to: newAdminAccountID, issuedAt: issuedAt, members: members)
        guard TaoGroups.isWellFormed(unsigned), TaoGroups.isHandOver(unsigned, previous: previous) else {
            throw TaoGroupSigningError.brokenHandOver
        }
        unsigned.signature = try sign(TaoGroups.canonicalDocument(unsigned))
        return unsigned
    }

    /// A prepared hand-over (`TaoHandOver.groupDocument`, `weDocument`) signed by this account,
    /// `previous`'s admin, once it holds as one.
    func signHandOver(_ unsigned: TaoGroupDocument, of previous: TaoGroupDocument) throws -> TaoGroupDocument {
        guard previous.adminAccountID == accountID else { throw TaoGroupSigningError.notThePreviousAdmin }
        var document = unsigned
        document.signature = ""
        guard TaoGroups.isWellFormed(document), TaoGroups.isHandOver(document, previous: previous) else {
            throw TaoGroupSigningError.brokenHandOver
        }
        document.signature = try sign(TaoGroups.canonicalDocument(document))
        return document
    }

    /// docs/group-chats.md §4.1: this account's statement that it leaves `groupID` at `revision`.
    func signGroupLeave(groupID: String, revision: Int, issuedAt: Int) throws -> TaoGroupLeave {
        guard TaoGroups.isGroupID(groupID), revision >= 1, issuedAt >= 1 else { throw TaoGroupSigningError.invalidLeave }
        var leave = TaoGroupLeave(groupID: groupID, accountID: accountID, revision: revision, issuedAt: issuedAt)
        leave.signature = try sign(TaoGroups.canonicalLeave(groupID: groupID, leave))
        return leave
    }
}

nonisolated enum TaoGroupSigningError: Error, Equatable {
    /// Only the group's admin signs its documents.
    case notTheAdmin
    /// The document breaks a rule of docs/group-chats.md §4.1.
    case brokenRule
    /// A leave names a group id, a revision and issued_at.
    case invalidLeave
    /// Only the group's admin hands it over.
    case notThePreviousAdmin
    /// The hand-over breaks a rule of docs/group-chats.md §4.1 (it would move somebody in, or change
    /// more than the admin).
    case brokenHandOver
}

// MARK: - Deleting messages (docs/protocol.md "Deleting Messages", docs/client.md "Deleting Messages")

/// Deleting is always for both sides. The deleting device removes the messages at once, then sends a
/// `tao-silence-delete` tombstone every other device applies (live, from the inbox, from history) and
/// asks the broker to drop its stored copies, which it finds through the unsigned deletion keys every
/// envelope carries. There is no "delete for me". A thread goes with its root: the root and every
/// reply, whoever wrote it.
nonisolated enum TaoMessageDeletion {
    /// `GET /v1/server-info` lists it when the broker deletes messages; clients offer Delete only then.
    static let capability = "message-delete"
    /// The tombstone's payload kind.
    static let kind = "tao-silence-delete"
    /// A tombstone names, and each list of `POST /v1/messages/delete` holds, at most this many ids.
    static let maxIDs = 500

    /// A deletion key is 1 to 128 characters of `[A-Za-z0-9._:-]`; the broker answers anything else
    /// with 400, so such an id is simply not sent as a key.
    static func isValidKey(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "_") || byte == UInt8(ascii: ":")
                || byte == UInt8(ascii: "-")
        }
    }

    /// The deletion keys of an envelope with this plaintext (docs/protocol.md "Messages"): a message
    /// carries its `client_message_id`, and a thread reply its `thread_root_id` too; a reaction, edit
    /// or stream chunk the message it targets; nothing else (tombstones, read receipts, secret
    /// requests, legacy text) carries any.
    static func keys(for probe: TaoPlaintextProbe) -> TaoDeletionKeys {
        func valid(_ value: String?) -> String? { value.flatMap { isValidKey($0) ? $0 : nil } }
        switch probe.v1Kind {
        case "tao-silence-message":
            guard let clientMessageID = valid(probe.clientMessageID) else { return TaoDeletionKeys() }
            return TaoDeletionKeys(clientMessageID: clientMessageID, threadRootID: valid(probe.threadRootID))
        case "tao-silence-reaction", "tao-silence-edit", "tao-silence-stream":
            return TaoDeletionKeys(targetClientMessageID: valid(probe.targetClientMessageID))
        case TaoLiveLocationRules.kind:
            // docs/protocol.md "Live locations": an update replaces the earlier ones of its share on the
            // broker; the stop does not, so the last point stays beside it.
            let target = valid(probe.targetClientMessageID)
            let supersede = target != nil && probe.state == TaoLocationUpdatePayload.update ? TaoLiveLocationRules.supersede : nil
            return TaoDeletionKeys(targetClientMessageID: target, supersede: supersede)
        default:
            return TaoDeletionKeys()
        }
    }

    /// Who may delete a message: in a direct chat and in Saved Messages anyone in it (either side, any
    /// message); in We only the message's author (`isOwn`).
    static func mayDelete(chatID: String, isOwn: Bool) -> Bool {
        !TaoSharedChat.isShared(chatID) || isOwn
    }

    /// The chat a received tombstone belongs to, or nil when it belongs to none and is dropped. A
    /// direct tombstone is the sender's chat; one this account sent is the chat it went to, and on a
    /// self-sync copy (from another of its devices) the chat its `sync_recipient_account_id` names —
    /// the account's own id for Saved Messages. A We or group tombstone needs both markers
    /// (`TaoChatRoute`); which of its targets it may remove (only the sender's own) and whether the
    /// group is known are the caller's to check.
    static func chat(of envelope: MessageEnvelopePayload, tombstone: TaoDeletePayload, ownAccountID: String) -> String? {
        switch TaoChatRoute.of(envelopeChatID: envelope.chatID, payloadChat: tombstone.chat) {
        case .drop:
            return nil
        case .we:
            return TaoWe.chatID
        case .group(let groupID):
            return groupID
        case .direct:
            if envelope.senderAccountID != ownAccountID {
                // A peer speaks only for its own chat with this account, whatever it claims.
                return envelope.recipientAccountID == ownAccountID ? envelope.senderAccountID : nil
            }
            if envelope.recipientAccountID != ownAccountID {
                return envelope.recipientAccountID
            }
            return tombstone.syncRecipientAccountID?.nilIfEmpty
        }
    }
}

/// The unsigned deletion keys of one envelope (`TaoMessageDeletion.keys(for:)`).
nonisolated struct TaoDeletionKeys: Equatable, Sendable {
    var clientMessageID: String? = nil
    var targetClientMessageID: String? = nil
    var threadRootID: String? = nil
    /// Not a deletion key, but read the same way: `supersede` (docs/protocol.md "Messages").
    var supersede: String? = nil
}

/// The `tao-silence-delete` tombstone. `target_client_message_ids` name the messages the way
/// reactions do: the `client_message_id`, or the transport id of a message that has none — for a
/// thread root the root and the replies the deleting device knows. `chat` is set only in We,
/// `sync_recipient_account_id` only on a self-sync copy (Saved Messages: the owner).
nonisolated struct TaoDeletePayload: Codable, Hashable, Sendable {
    var version = "v1"
    var kind = TaoMessageDeletion.kind
    var targetClientMessageIDs: [String]
    var deletedAt: Int
    var chat: String? = nil
    var syncRecipientAccountID: String? = nil

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case targetClientMessageIDs = "target_client_message_ids"
        case deletedAt = "deleted_at"
        case chat
        case syncRecipientAccountID = "sync_recipient_account_id"
    }

    /// The tombstone in this plaintext, or nil when it is not one (or names no target).
    static func decode(_ plaintext: Data) -> TaoDeletePayload? {
        guard let payload = try? JSONDecoder().decode(Self.self, from: plaintext),
              payload.version == "v1", payload.kind == TaoMessageDeletion.kind,
              !payload.targetClientMessageIDs.isEmpty else { return nil }
        return payload
    }
}

/// `POST /v1/messages/delete`. The chat is `peer_account_id` (a direct chat; the own id for Saved
/// Messages) **or** `chat_id: "we"`. `client_message_ids` find every stored copy and everything that
/// targets them; `message_ids` are transport ids of messages that have no client id; `file_ids` the
/// encrypted files the messages referenced. Empty lists are left out.
nonisolated struct TaoDeleteMessagesRequestPayload: Codable, Hashable, Sendable {
    var peerAccountID: String? = nil
    var chatID: String? = nil
    var clientMessageIDs: [String] = []
    var messageIDs: [String] = []
    var fileIDs: [String] = []

    enum CodingKeys: String, CodingKey {
        case peerAccountID = "peer_account_id"
        case chatID = "chat_id"
        case clientMessageIDs = "client_message_ids"
        case messageIDs = "message_ids"
        case fileIDs = "file_ids"
    }

    /// The request for one chat: `chat` is a contact's account id, the own id, `TaoWe.chatID` or a
    /// group's id.
    init(chat: String, clientMessageIDs: [String], messageIDs: [String], fileIDs: [String]) {
        if TaoSharedChat.isShared(chat) {
            chatID = chat
        } else {
            peerAccountID = chat
        }
        self.clientMessageIDs = clientMessageIDs
        self.messageIDs = messageIDs
        self.fileIDs = fileIDs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        peerAccountID = try container.decodeIfPresent(String.self, forKey: .peerAccountID)
        chatID = try container.decodeIfPresent(String.self, forKey: .chatID)
        clientMessageIDs = try container.decodeIfPresent([String].self, forKey: .clientMessageIDs) ?? []
        messageIDs = try container.decodeIfPresent([String].self, forKey: .messageIDs) ?? []
        fileIDs = try container.decodeIfPresent([String].self, forKey: .fileIDs) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(peerAccountID, forKey: .peerAccountID)
        try container.encodeIfPresent(chatID, forKey: .chatID)
        if !clientMessageIDs.isEmpty { try container.encode(clientMessageIDs, forKey: .clientMessageIDs) }
        if !messageIDs.isEmpty { try container.encode(messageIDs, forKey: .messageIDs) }
        if !fileIDs.isEmpty { try container.encode(fileIDs, forKey: .fileIDs) }
    }

    /// Requests of at most `TaoMessageDeletion.maxIDs` ids per list; none when there is nothing to ask.
    var batches: [TaoDeleteMessagesRequestPayload] {
        let limit = TaoMessageDeletion.maxIDs
        let count = max(clientMessageIDs.count, messageIDs.count, fileIDs.count)
        func slice(_ ids: [String], _ start: Int) -> [String] {
            start < ids.count ? Array(ids[start..<min(start + limit, ids.count)]) : []
        }
        return stride(from: 0, to: count, by: limit).map { start in
            var batch = self
            batch.clientMessageIDs = slice(clientMessageIDs, start)
            batch.messageIDs = slice(messageIDs, start)
            batch.fileIDs = slice(fileIDs, start)
            return batch
        }
    }
}

nonisolated struct TaoDeleteMessagesResponsePayload: Codable, Hashable, Sendable {
    var deletedMessageIDs: [String]
    var deletedFileIDs: [String]
    var refusedClientMessageIDs: [String]

    enum CodingKeys: String, CodingKey {
        case deletedMessageIDs = "deleted_message_ids"
        case deletedFileIDs = "deleted_file_ids"
        case refusedClientMessageIDs = "refused_client_message_ids"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deletedMessageIDs = try container.decodeIfPresent([String].self, forKey: .deletedMessageIDs) ?? []
        deletedFileIDs = try container.decodeIfPresent([String].self, forKey: .deletedFileIDs) ?? []
        refusedClientMessageIDs = try container.decodeIfPresent([String].self, forKey: .refusedClientMessageIDs) ?? []
    }
}

/// What a device remembers of deletions, per chat (contact id, the own id, or `TaoWe.chatID`): every
/// target a tombstone named or this device deleted. A copy of such a message that arrives later, and a
/// reaction, edit or stream chunk for it, is acknowledged and dropped, so nothing comes back. Stored
/// as one Optional field of each client's snapshot.
nonisolated struct TaoDeletedMessageIDs: Codable, Hashable, Sendable {
    private(set) var idsByChat: [String: Set<String>] = [:]

    init() {}

    var isEmpty: Bool { idsByChat.values.allSatisfy(\.isEmpty) }

    func contains(_ id: String?, chat: String) -> Bool {
        guard let id else { return false }
        return idsByChat[chat]?.contains(id) == true
    }

    /// Whether any of a message's ids (client and transport) were deleted in this chat.
    func containsAny(_ ids: [String?], chat: String) -> Bool {
        ids.contains { contains($0, chat: chat) }
    }

    mutating func insert<S: Sequence>(_ ids: S, chat: String) where S.Element == String {
        let new = ids.filter { !$0.isEmpty }
        guard !new.isEmpty else { return }
        idsByChat[chat, default: []].formUnion(new)
    }

    /// A chat that is gone from this device (a removed contact) takes its memory with it.
    mutating func removeChat(_ chat: String) {
        idsByChat[chat] = nil
    }

    init(from decoder: Decoder) throws {
        idsByChat = try decoder.singleValueContainer().decode([String: Set<String>].self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(idsByChat.mapValues { $0.sorted() })
    }
}


// MARK: - Contact cards (docs/protocol.md "Contact Cards")

/// The `contact` object of a `tao-silence-message`: an account shared in a chat, added with one tap.
/// It carries no avatar; the recipient loads `GET /v1/accounts/{account_id}/avatar`.
nonisolated struct TaoContactCard: Codable, Hashable, Sendable {
    var accountID: String
    var displayName: String?
    /// "person" or "bot" when the sender knows it.
    var kind: String?
    var signingPublicKey: String
    var encryptionPublicKey: String

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case displayName = "display_name"
        case kind
        case signingPublicKey = "signing_public_key"
        case encryptionPublicKey = "encryption_public_key"
    }

    init(accountID: String, displayName: String?, kind: String?, signingPublicKey: String, encryptionPublicKey: String) {
        self.accountID = accountID
        self.displayName = displayName
        self.kind = kind
        self.signingPublicKey = signingPublicKey
        self.encryptionPublicKey = encryptionPublicKey
    }

    /// Lenient, so a card a sender got wrong costs only the card (`isValid` is false and the message
    /// shows without it), never the whole message.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func string(_ key: CodingKeys) -> String? { (try? container.decodeIfPresent(String.self, forKey: key)) ?? nil }
        accountID = string(.accountID) ?? ""
        displayName = string(.displayName)
        kind = string(.kind)
        signingPublicKey = string(.signingPublicKey) ?? ""
        encryptionPublicKey = string(.encryptionPublicKey) ?? ""
    }

    /// The name a card shows: the sender's, else the short account id.
    var name: String {
        displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? shortAccount(accountID)
    }

    var isBot: Bool { kind == "bot" }

    /// A card is usable only with all three required fields.
    var isValid: Bool {
        !accountID.isEmpty && !signingPublicKey.isEmpty && !encryptionPublicKey.isEmpty
    }

    /// **Add** adds nothing unless both keys equal the broker's (`GET /v1/accounts/{id}`).
    func keysMatch(_ account: AccountPublicPayload) -> Bool {
        account.accountID == accountID
            && account.signingPublicKey == signingPublicKey
            && account.encryptionPublicKey == encryptionPublicKey
    }

    /// The `push_preview` of a card: "Contact: Wika".
    var pushPreview: String {
        "Contact: \(name)"
    }
}

// MARK: - Locations (docs/protocol.md "Locations")

/// The `location` object of a `tao-silence-message`: one point on the map, shared once. A location
/// has no caption: the message's `text` is only the fallback line for a client that cannot draw it
/// (`fallbackText`), so a client that can draws the card and never shows that text.
nonisolated struct TaoLocation: Codable, Hashable, Sendable {
    /// −90…90 and −180…180, at most five decimals (about a metre).
    var latitude: Double
    var longitude: Double
    /// Metres, ≥ 0, when the fix said how good it was.
    var accuracyM: Double?
    /// Ms since the epoch: when the fix was taken.
    var capturedAt: Int?
    /// A named place a bot or the person chose, at most `maxPlaceLength` characters each.
    var title: String?
    var address: String?
    /// Where and how fast the device moved (0 ≤ heading < 360 degrees from north, metres per
    /// second), and that it stopped: what a live location's points carry (docs/protocol.md "Live
    /// locations"). Optional on any location.
    var headingDeg: Double?
    var speedMps: Double?
    var stationary: Bool?
    /// Set on a live location: when it ends, and — kept with the message on this device only — the
    /// last update applied and whether it was stopped.
    var live: TaoLiveLocation?

    static let maxPlaceLength = 200

    enum CodingKeys: String, CodingKey {
        case latitude
        case longitude
        case accuracyM = "accuracy_m"
        case capturedAt = "captured_at"
        case title
        case address
        case headingDeg = "heading_deg"
        case speedMps = "speed_mps"
        case stationary
        case live
    }

    /// A sender's point: the coordinates rounded to five decimals, as the protocol asks.
    init(latitude: Double, longitude: Double, accuracyM: Double? = nil, capturedAt: Int? = nil,
         title: String? = nil, address: String? = nil, headingDeg: Double? = nil, speedMps: Double? = nil,
         stationary: Bool? = nil, live: TaoLiveLocation? = nil) {
        self.latitude = Self.rounded(latitude)
        self.longitude = Self.rounded(longitude)
        self.accuracyM = accuracyM.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.capturedAt = capturedAt
        self.title = Self.place(title)
        self.address = Self.place(address)
        self.headingDeg = Self.heading(headingDeg)
        self.speedMps = Self.speed(speedMps)
        self.stationary = stationary
        self.live = live
    }

    /// Lenient, like `TaoContactCard`: a coordinate that is missing, not a number or out of range costs
    /// only the location (`isValid` is false and the message shows its fallback text), never the whole
    /// message — and neither does an optional field of the wrong type.
    init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            latitude = .infinity
            longitude = .infinity
            return
        }
        func number(_ key: CodingKeys) -> Double? { (try? container.decodeIfPresent(Double.self, forKey: key)) ?? nil }
        func string(_ key: CodingKeys) -> String? { (try? container.decodeIfPresent(String.self, forKey: key)) ?? nil }
        latitude = number(.latitude) ?? .infinity
        longitude = number(.longitude) ?? .infinity
        accuracyM = number(.accuracyM).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        capturedAt = number(.capturedAt).flatMap { $0.isFinite && $0 > 0 && $0 < 1e15 ? Int($0) : nil }
        title = Self.place(string(.title))
        address = Self.place(string(.address))
        headingDeg = Self.heading(number(.headingDeg))
        speedMps = Self.speed(number(.speedMps))
        stationary = (try? container.decodeIfPresent(Bool.self, forKey: .stationary)) ?? nil
        // Never live past a day after the start (docs/protocol.md "Live locations").
        live = ((try? container.decodeIfPresent(TaoLiveLocation.self, forKey: .live)) ?? nil).map { live in
            var live = live
            // A decoder knows no server's clock: this device's own is near enough for a day's bound.
            let started = capturedAt ?? Int(Date().timeIntervalSince1970 * 1000)
            live.until = min(live.until, started + TaoLiveLocationRules.maxDurationMs)
            return live
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.rounded(latitude), forKey: .latitude)
        try container.encode(Self.rounded(longitude), forKey: .longitude)
        try container.encodeIfPresent(accuracyM.map { Int($0.rounded()) }, forKey: .accuracyM)
        try container.encodeIfPresent(capturedAt, forKey: .capturedAt)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(address, forKey: .address)
        try container.encodeIfPresent(headingDeg.map { Int($0.rounded()) % 360 }, forKey: .headingDeg)
        try container.encodeIfPresent(speedMps.map { ($0 * 10).rounded() / 10 }, forKey: .speedMps)
        try container.encodeIfPresent(stationary, forKey: .stationary)
        try container.encodeIfPresent(live, forKey: .live)
    }

    /// Both coordinates present and in range; anything else is no location at all.
    var isValid: Bool {
        latitude.isFinite && longitude.isFinite && (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }

    /// "50.45010, 30.52410": five decimals and a point whatever the locale — what Copy Coordinates
    /// copies and what a card without a map shows.
    var coordinateText: String {
        String(format: "%.5f, %.5f", latitude, longitude)
    }

    /// The accuracy in whole metres, nil when the fix did not say.
    var accuracyMetres: Int? {
        accuracyM.map { Int($0.rounded()) }
    }

    /// The `text` a location goes out with, in this app's language: `📍 {lat}, {lon}`, the accuracy
    /// when it is known, then the title and the address on lines of their own. No link. A live
    /// location's reads `📍 Live location: {lat}, {lon}`.
    var fallbackText: String {
        var line = live == nil
            ? "📍 \(coordinateText)"
            : "📍 " + String(localized: "Live location", comment: "live_fallback") + ": " + coordinateText
        if let metres = accuracyMetres {
            line += " " + String(localized: "(±\(metres) m)", comment: "Location fallback text: the fix's accuracy in metres")
        }
        return ([line] + [title, address].compactMap { $0 }).joined(separator: "\n")
    }

    /// The `push_preview` and the chat-row line: "📍 Location", or the place's title — never the
    /// coordinates, which the broker, APNs and FCM would see.
    var previewText: String {
        if live != nil {
            return String(localized: "📍 Live location", comment: "notif_live_location")
        }
        if let title {
            return "📍 \(title)"
        }
        return String(localized: "📍 Location", comment: "Preview of a shared location with no place name")
    }

    var capturedDate: Date? {
        capturedAt.map(taoSentAtDate)
    }

    static func rounded(_ value: Double) -> Double {
        guard value.isFinite else { return value }
        return (value * 100_000).rounded() / 100_000
    }

    /// A live location that has neither reached its end nor been stopped.
    func isLive(at now: Date = Date()) -> Bool {
        guard let live, !live.stopped else { return false }
        return Int((now.timeIntervalSince1970 * 1000).rounded()) < live.until
    }

    /// A live location whose last point is older than `TaoLiveLocationRules.quietAfter` and did not
    /// say it stopped moving: its mark greys (docs/client.md "Live locations").
    func isQuiet(at now: Date = Date()) -> Bool {
        guard isLive(at: now), stationary != true, let captured = capturedDate else { return false }
        return now.timeIntervalSince(captured) > TaoLiveLocationRules.quietAfter
    }

    /// When a live location ends (or ended), nil for any other.
    var liveUntilDate: Date? {
        live.map { taoSentAtDate($0.until) }
    }

    /// What a forward sends: the point as an ordinary location, without the share.
    var forwarded: TaoLocation {
        var point = self
        point.live = nil
        point.stationary = nil
        point.headingDeg = nil
        point.speedMps = nil
        return point
    }

    /// This location moved to `point` (a live location's update): its coordinates, accuracy, time and
    /// motion; the place's name and the share stay.
    func moved(to point: TaoLocation) -> TaoLocation {
        var moved = self
        moved.latitude = point.latitude
        moved.longitude = point.longitude
        moved.accuracyM = point.accuracyM
        moved.capturedAt = point.capturedAt
        moved.headingDeg = point.headingDeg
        moved.speedMps = point.speedMps
        moved.stationary = point.stationary
        return moved
    }

    private static func heading(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && $0 >= 0 && $0 < 360 ? $0 : nil }
    }

    private static func speed(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }

    private static func place(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { String($0.prefix(maxPlaceLength)) }
    }
}


// MARK: - Live locations (docs/protocol.md "Live locations", docs/client.md "Live locations")

/// `location.live` of a live location's start: when it ends (ms since the epoch). `seq` and `stopped`
/// are this device's own record — the last update applied (the start is 0) and whether the share was
/// stopped — kept with the message in the local store; the start goes out with neither.
nonisolated struct TaoLiveLocation: Codable, Hashable, Sendable {
    var until: Int
    var seq: Int = 0
    var stopped: Bool = false

    enum CodingKeys: String, CodingKey {
        case until
        case seq
        case stopped
    }

    init(until: Int, seq: Int = 0, stopped: Bool = false) {
        self.until = until
        self.seq = seq
        self.stopped = stopped
    }

    /// `until` is required and a number; anything else makes the message an ordinary location.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let until = try container.decode(Double.self, forKey: .until)
        guard until.isFinite, until > 0, until < 1e15 else {
            throw DecodingError.dataCorruptedError(forKey: .until, in: container, debugDescription: "until")
        }
        self.until = Int(until)
        seq = max(0, (try? container.decodeIfPresent(Int.self, forKey: .seq)) ?? 0)
        stopped = ((try? container.decodeIfPresent(Bool.self, forKey: .stopped)) ?? nil) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(until, forKey: .until)
        if seq > 0 { try container.encode(seq, forKey: .seq) }
        if stopped { try container.encode(true, forKey: .stopped) }
    }
}

/// A `tao-silence-location` envelope: one move of a live location, or its stop.
nonisolated struct TaoLocationUpdatePayload: Codable, Hashable, Sendable {
    var version = "v1"
    var kind = TaoLiveLocationRules.kind
    var targetClientMessageID: String
    var seq: Int?
    var state: String
    var location: TaoLocation?
    var syncRecipientAccountID: String?

    enum CodingKeys: String, CodingKey {
        case version
        case kind
        case targetClientMessageID = "target_client_message_id"
        case seq
        case state
        case location
        case syncRecipientAccountID = "sync_recipient_account_id"
    }

    static let update = "update"
    static let stopped = "stopped"

    var isStop: Bool { state == Self.stopped }

    /// One a receiver can apply: a target, and an `update` with a valid point and a `seq`, or a
    /// `stopped`.
    var isApplicable: Bool {
        guard version == "v1", kind == TaoLiveLocationRules.kind, !targetClientMessageID.isEmpty else { return false }
        switch state {
        case Self.update:
            return (seq ?? -1) >= 0 && location?.isValid == true
        case Self.stopped:
            return true
        default:
            return false
        }
    }

    static func decode(_ plaintext: Data) -> TaoLocationUpdatePayload? {
        guard let payload = try? JSONDecoder().decode(Self.self, from: plaintext), payload.isApplicable else { return nil }
        return payload
    }
}

nonisolated enum TaoLiveLocationRules {
    static let kind = "tao-silence-location"
    /// The `supersede` hint every `update` carries (docs/protocol.md "Messages").
    static let supersede = "location"
    /// The periods a share is started for: 15 minutes, 1 hour, 8 hours, 24 hours.
    static let periods: [TimeInterval] = [15 * 60, 60 * 60, 8 * 60 * 60, 24 * 60 * 60]
    static let maxDurationMs = 24 * 60 * 60 * 1000
    /// An update goes when the device moved at least this far (or its accuracy, when larger)…
    static let minDistance: Double = 25
    /// …and this long after the last one; and at least this often while the share lasts.
    static let minInterval: TimeInterval = 15
    static let heartbeat: TimeInterval = 5 * 60
    /// A point older than this, not stationary, greys the live mark.
    static let quietAfter: TimeInterval = 15 * 60

    /// `location` after `update`, or nil when the update does not apply: the message is not a live
    /// location, it was stopped already, or the update's `seq` is not past the last one applied. A stop
    /// is final whatever its `seq`; the share's end time never changes. The author check is the
    /// caller's (`mutateMessage(authoredBy:)`).
    static func applying(_ update: TaoLocationUpdatePayload, to location: TaoLocation) -> TaoLocation? {
        guard update.isApplicable, var live = location.live, !live.stopped else { return nil }
        var result = location
        if update.isStop {
            live.stopped = true
            if let point = update.location, point.isValid {
                result = result.moved(to: point)
            }
        } else {
            guard let seq = update.seq, seq > live.seq, let point = update.location else { return nil }
            live.seq = seq
            result = result.moved(to: point)
        }
        result.live = live
        return result
    }

    /// Whether a sharing phone sends `fix` now, given the last point it sent and when.
    static func shouldSend(_ fix: TaoLocation, last: TaoLocation?, lastSentAt: Date?, now: Date = Date()) -> Bool {
        guard let last, let lastSentAt else { return true }
        let elapsed = now.timeIntervalSince(lastSentAt)
        if elapsed >= heartbeat { return true }
        guard elapsed >= minInterval else { return false }
        // Stopping (or starting) to move is news on its own.
        if (fix.stationary ?? false) != (last.stationary ?? false) { return true }
        let threshold = max(minDistance, fix.accuracyM ?? 0)
        return distance(from: last, to: fix) >= threshold
    }

    /// Metres between two points, on a sphere (haversine): enough for "has it moved 25 m".
    static func distance(from a: TaoLocation, to b: TaoLocation) -> Double {
        let radius = 6_371_000.0
        let lat1 = a.latitude * .pi / 180, lat2 = b.latitude * .pi / 180
        let dLat = lat2 - lat1, dLon = (b.longitude - a.longitude) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * radius * asin(min(1, sqrt(h)))
    }

    static func updatePlaintext(target: String, seq: Int, location: TaoLocation) throws -> Data {
        var point = location
        point.live = nil
        point.title = nil
        point.address = nil
        return try JSON.data(
            TaoLocationUpdatePayload(targetClientMessageID: target, seq: seq, state: TaoLocationUpdatePayload.update, location: point)
        )
    }

    static func stopPlaintext(target: String, seq: Int, location: TaoLocation?, syncRecipientAccountID: String? = nil) throws -> Data {
        var point = location
        point?.live = nil
        point?.title = nil
        point?.address = nil
        return try JSON.data(
            TaoLocationUpdatePayload(targetClientMessageID: target, seq: seq, state: TaoLocationUpdatePayload.stopped,
                                     location: point, syncRecipientAccountID: syncRecipientAccountID)
        )
    }
}

/// The words a live location's card and chat bar show, the same on the Mac and the iPhone
/// (docs/client.md "Strings").
nonisolated enum TaoLiveLocationText {
    /// "18:40", with the weekday when it is not today.
    static func time(_ date: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    static func until(_ date: Date, now: Date = Date()) -> String {
        let time = time(date, now: now)
        return String(localized: "Until \(time)", comment: "live_until: when a live location ends")
    }

    static func updated(_ date: Date, now: Date = Date()) -> String {
        guard now.timeIntervalSince(date) >= 60 else {
            return String(localized: "Updated just now", comment: "live_updated_now")
        }
        let relative = date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
        return String(localized: "Updated \(relative)", comment: "live_updated: how long ago a live location's point was taken")
    }

    /// The line under a live card's map: "Until 18:40 · Updated 2 min. ago", or "Live location ended".
    static func status(of location: TaoLocation, now: Date = Date()) -> String? {
        guard let until = location.liveUntilDate else { return nil }
        guard location.isLive(at: now) else { return ended }
        return [Self.until(until, now: now), location.capturedDate.map { updated($0, now: now) }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    static func bar(until date: Date, now: Date = Date()) -> String {
        let time = time(date, now: now)
        return String(localized: "Sharing your location · until \(time)", comment: "live_bar: over the chat while this phone shares its location")
    }

    static var mark: String { String(localized: "Live", comment: "live_mark: the badge on a live location") }
    static var ended: String { String(localized: "Live location ended", comment: "live_ended") }
    static var stop: String { String(localized: "Stop Sharing", comment: "live_stop") }
    static var share: String { String(localized: "Share Live Location", comment: "live_share") }
    static var periodTitle: String { String(localized: "Share your location for…", comment: "live_period_title") }

    /// "For 15 minutes", "For 1 hour", "For 8 hours", "For 24 hours" — `TaoLiveLocationRules.periods`.
    static func period(_ seconds: TimeInterval) -> String {
        switch Int(seconds) {
        case 15 * 60: String(localized: "For 15 minutes", comment: "live_15m")
        case 60 * 60: String(localized: "For 1 hour", comment: "live_1h")
        case 8 * 60 * 60: String(localized: "For 8 hours", comment: "live_8h")
        default: String(localized: "For 24 hours", comment: "live_24h")
        }
    }
}

// MARK: - Maps (docs/protocol.md "Maps")

/// How a client draws a map: the broker's MapLibre style URLs. They may carry the map provider's
/// key, so they are never logged (the descriptions below say nothing) and kept at most
/// `cacheLifetime`; a broker that does not list `capability` draws no map, and a location card then
/// shows its coordinates.
nonisolated struct TaoMapConfig: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var styleURL: String
    var darkStyleURL: String?

    static let capability = "maps"
    static let path = "/v1/maps/config"
    static let cacheLifetime: TimeInterval = 24 * 60 * 60

    enum CodingKeys: String, CodingKey {
        case styleURL = "style_url"
        case darkStyleURL = "dark_style_url"
    }

    /// The style for this appearance: the dark one in a dark appearance, when there is one. Only an
    /// `https` style with a host is drawn: a plain-`http` one could be swapped on the way, and
    /// its sprites, glyphs and tiles would follow; the card then shows its coordinates.
    func style(dark: Bool) -> URL? {
        let raw = dark ? (darkStyleURL?.nilIfEmpty ?? styleURL) : styleURL
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host?.isEmpty == false else { return nil }
        return url
    }

    var description: String { "TaoMapConfig(…)" }
    var debugDescription: String { description }
}

// MARK: - Pasting (docs/client.md "Copy and paste of photos and videos")

nonisolated enum TaoPasteRules {
    /// Image types sent as they are; any other image type becomes PNG.
    static let keptImageTypes: [UTType] = [.png, .jpeg, .gif, .heic, .webP]

    /// Spreadsheet cells and rich text carry a picture of themselves, after their text: they stay
    /// text (UX-29). A browser's Copy Image may add the picture's address as text, which does not
    /// count, and neither does HTML, which is not plain text.
    static func textWinsOverImage(typeIdentifiers: [String], text: (String) -> String?) -> Bool {
        let types = typeIdentifiers.map { UTType($0) }
        guard let image = types.firstIndex(where: { $0?.conforms(to: .image) ?? false }),
              let plain = types.firstIndex(where: { $0?.conforms(to: .plainText) ?? false }),
              plain < image else { return false }
        let string = (text(typeIdentifiers[plain]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !string.isEmpty && !isBareWebAddress(string)
    }

    static func isBareWebAddress(_ string: String) -> Bool {
        guard !string.contains(where: \.isWhitespace), let url = URL(string: string) else { return false }
        return url.scheme == "http" || url.scheme == "https"
    }
}

// MARK: - Wire types the notification extension compiles with this file

/// The broker's call object, as this account sees it.
nonisolated struct TaoCallPayload: Codable, Sendable {
    var callID: String
    var media: String
    var state: String
    var callerAccountID: String
    var callerDeviceID: String
    var calleeAccountID: String
    var createdAtMs: Int
    var ringExpiresAtMs: Int?
    var answeredAtMs: Int?
    var answeredDeviceID: String?
    var endedAtMs: Int?
    var endReason: String?
    var endedByAccountID: String?
    var revision: Int
    /// Only on the callee's side, and only until the call ends.
    var invite: MessageEnvelopePayload?
    /// Which sides said that they can show and send video (docs/protocol.md "Video"); absent otherwise.
    var callerVideo: Bool?
    var calleeVideo: Bool?

    var isRinging: Bool { state == "ringing" }
    var isActive: Bool { state == "active" }
    var isEnded: Bool { state == "ended" }

    enum CodingKeys: String, CodingKey {
        case callID = "call_id"
        case media
        case state
        case callerAccountID = "caller_account_id"
        case callerDeviceID = "caller_device_id"
        case calleeAccountID = "callee_account_id"
        case createdAtMs = "created_at_ms"
        case ringExpiresAtMs = "ring_expires_at_ms"
        case answeredAtMs = "answered_at_ms"
        case answeredDeviceID = "answered_device_id"
        case endedAtMs = "ended_at_ms"
        case endReason = "end_reason"
        case endedByAccountID = "ended_by_account_id"
        case revision
        case invite
        case callerVideo = "caller_video"
        case calleeVideo = "callee_video"
    }
}

nonisolated struct TaoFileVaultConfiguration: Codable, Hashable, Sendable {
    var accountID: String
    var label: String
    enum CodingKeys: String, CodingKey { case accountID = "account_id", label }
}

/// `avatar_video` of an account, a roster contact, a bundle contact or an IAM: never the bytes, only
/// what to fetch (`GET /v1/accounts/{id}/avatar-video`) and what to check it against.
nonisolated struct TaoAvatarVideoReference: Codable, Hashable, Sendable {
    var mimeType: String
    var sha256: String
    var sizeBytes: Int

    enum CodingKeys: String, CodingKey {
        case mimeType = "mime_type"
        case sha256
        case sizeBytes = "size_bytes"
    }

    /// The broker's own limit (docs/protocol.md "Video avatars").
    static let maxBytes = 4 * 1024 * 1024

    var isValid: Bool {
        mimeType == "video/mp4"
            && sha256.utf8.count == 64
            && sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && (1...Self.maxBytes).contains(sizeBytes)
    }

    /// Nil for a reference no client could have made, so a bad field never reaches the cache.
    var validated: Self? { isValid ? self : nil }
}

// MARK: - Notification text (docs/client.md "Notification text comes from the device")

/// What a notification says about a decrypted message. A push carries no text (schema 27): the
/// receiving device writes title and body from what it decrypted, by one table — the iPhone's
/// notification extension and the running apps alike.
nonisolated enum TaoNotificationText {
    /// The body's longest form: 177 characters and "..." past it.
    static let maxLength = 180
    /// The iPhone's extension reads at most this much of the fetched envelope (a legacy inline
    /// attachment can be larger), and attaches an inline image of at most `inlineImageByteLimit`.
    static let envelopeByteLimit = 4 * 1024 * 1024
    static let inlineImageByteLimit = 2 * 1024 * 1024

    /// Steps 3 and 4 for the pushed message: the envelope is the pushed one, its signature verifies
    /// under the signer's key, and it decrypts; then the body by the table. nil when any of that
    /// fails — the caller says `newMessage`. A notification never shows the text of an envelope
    /// that failed its check, whatever the check's policy.
    static func body(of envelope: MessageEnvelopePayload, pushedMessageID: String, signingPublicKey: String?,
                     account: TaoAccount, chains: TaoKeyChains) -> String? {
        plaintext(of: envelope, pushedMessageID: pushedMessageID, signingPublicKey: signingPublicKey, account: account, chains: chains)
            .flatMap(body(for:))
    }

    static func plaintext(of envelope: MessageEnvelopePayload, pushedMessageID: String, signingPublicKey: String?,
                          account: TaoAccount, chains: TaoKeyChains) -> Data? {
        guard envelope.messageID == pushedMessageID,
              TaoEnvelopeVerification.check(envelope, signingPublicKey: signingPublicKey, chains: chains) == .verified else { return nil }
        return try? account.decrypt(envelope: envelope)
    }

    /// The body for a decrypted plaintext by the table, or nil for "anything else" — the caller then
    /// says `newMessage`. Legacy UTF-8 text reads as a message.
    static func body(for plaintext: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any] else {
            guard plaintext.first != UInt8(ascii: "{"), let text = String(data: plaintext, encoding: .utf8) else { return nil }
            return compact(visibleText(text))
        }
        guard object["version"] as? String == "v1" else { return nil }
        switch object["kind"] as? String {
        case "tao-silence-secret-response":
            return secretReceived
        case "tao-silence-message":
            return messageBody(object)
        default:
            return nil
        }
    }

    /// A secret that was asked for: it is copied in the chat, not answered from a notification.
    static func isSecret(_ plaintext: Data) -> Bool {
        let object = try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any]
        return object?["kind"] as? String == "tao-silence-secret-response"
    }

    private static func messageBody(_ object: [String: Any]) -> String? {
        // The call line of a call nobody answered reads as the missed call, whatever its fallback.
        if let call = object["call"] as? [String: Any] {
            let outcome = call["outcome"] as? String
            if outcome == "missed" || outcome == "cancelled" { return missedCall }
        }
        // A location's text is only a fallback with the coordinates: the place's title or the word.
        if let location = object["location"] as? [String: Any], location["latitude"] is NSNumber, location["longitude"] is NSNumber {
            if (location["live"] as? [String: Any])?["until"] is NSNumber { return liveLocationWord }
            let title = (location["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            return compact(title.map { "📍 \($0)" } ?? locationWord)
        }
        if let text = object["text"] as? String, let body = compact(visibleText(text)) {
            return body
        }
        if let card = object["contact"] as? [String: Any] {
            let name = (card["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? (card["account_id"] as? String).map { String($0.prefix(8)) } ?? ""
            return compact(contact(name))
        }
        guard let attachments = object["attachments"] as? [[String: Any]], let first = attachments.first else { return nil }
        switch first["kind"] as? String {
        case "image": return photo
        case "audio": return voiceMessage
        case "video": return video
        default:
            let mime = (first["mime_type"] as? String) ?? ""
            if mime.hasPrefix("video/") { return video }
            if mime.hasPrefix("image/") { return photo }
            return file
        }
    }

    /// Whitespace collapsed, at most `maxLength` characters (177 + "..."); nil when nothing is left.
    static func compact(_ value: String) -> String? {
        let collapsed = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count <= maxLength ? collapsed : "\(collapsed.prefix(maxLength - 3))..."
    }

    /// The text a person reads: a bot's button runs (`:::[…]`) dropped and Markdown stripped.
    static func visibleText(_ text: String) -> String {
        var result = text
        if let marker = result.range(of: #":::\s*\["#, options: .regularExpression) {
            result = String(result[..<marker.lowerBound])
        }
        return strippingMarkdown(result)
    }

    /// Markdown's marks without what they mark: fences, inline code ticks, emphasis, strike-through,
    /// headings, quotes and list bullets; `[label](url)` and `![alt](url)` keep their words.
    static func strippingMarkdown(_ text: String) -> String {
        var result = text.replacingOccurrences(of: "```[A-Za-z0-9_+-]*", with: "", options: .regularExpression)
        let rules: [(String, String)] = [
            (#"!?\[([^\]]*)\]\([^)]*\)"#, "$1"),
            (#"(?m)^\s{0,3}#{1,6}\s+"#, ""),
            (#"(?m)^\s{0,3}>\s?"#, ""),
            (#"(?m)^\s*[-*+]\s+"#, ""),
            (#"(\*\*|__|~~)(.+?)\1"#, "$2"),
            (#"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])"#, "$1"),
            (#"(?<![\w_])_(?!\s)(.+?)(?<!\s)_(?![\w_])"#, "$1"),
            (#"`([^`]*)`"#, "$1"),
        ]
        for (pattern, template) in rules {
            result = result.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return result
    }

    // The table's words, in the target's own catalog (docs/client.md "Strings").
    static var newMessage: String { String(localized: "push.new_message", comment: "push.new_message: New message") }
    static var appTitle: String { String(localized: "push.title", comment: "push.title: TaoS") }
    static var photo: String { String(localized: "Photo", comment: "notif_photo") }
    static var video: String { String(localized: "Video", comment: "notif_video") }
    static var voiceMessage: String { String(localized: "Voice message", comment: "notif_voice") }
    static var file: String { String(localized: "File", comment: "notif_file") }
    static var locationWord: String { String(localized: "📍 Location", comment: "notif_location") }
    static var liveLocationWord: String { String(localized: "📍 Live location", comment: "notif_live_location") }
    static var secretReceived: String { String(localized: "Secret received", comment: "notif_secret") }
    static var missedCall: String { String(localized: "Missed call", comment: "notif_missed_call") }
    static func contact(_ name: String) -> String { String(localized: "Contact: \(name)", comment: "notif_contact") }
}

// MARK: - Replies (docs/protocol.md "replies", docs/client.md "Replies")

/// `reply_to` of a `tao-silence-message`: the message this one quotes, plus a snapshot of it for a
/// receiver that does not hold it. Only `message_id` and `author_account_id` are required.
///
/// Decoding never throws: a `reply_to` a sender got wrong (a missing id, a wrong type) must cost
/// only the quote, never the whole message (which would then render as raw JSON). Such a reference
/// decodes with empty ids and `isValid` false, and the decoders drop it.
nonisolated struct TaoReplyReference: Codable, Hashable, Sendable {
    var messageID: String
    var authorAccountID: String
    var text: String?
    var media: String?

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case authorAccountID = "author_account_id"
        case text
        case media
    }

    init(messageID: String, authorAccountID: String, text: String? = nil, media: String? = nil) {
        self.messageID = messageID
        self.authorAccountID = authorAccountID
        self.text = text
        self.media = media
    }

    init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            self.init(messageID: "", authorAccountID: "")
            return
        }
        func string(_ key: CodingKeys) -> String? {
            (try? container.decodeIfPresent(String.self, forKey: key))?.flatMap { $0 }
        }
        self.init(
            messageID: string(.messageID) ?? "",
            authorAccountID: string(.authorAccountID) ?? "",
            text: string(.text)?.nilIfEmpty,
            media: string(.media).flatMap { TaoReplies.mediaKinds.contains($0) ? $0 : nil }
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(messageID, forKey: .messageID)
        try container.encode(authorAccountID, forKey: .authorAccountID)
        try container.encodeIfPresent(text, forKey: .text)
        try container.encodeIfPresent(media, forKey: .media)
    }

    /// Both required members are there.
    var isValid: Bool {
        !messageID.isEmpty && !authorAccountID.isEmpty
    }

    /// Itself when valid, else nil: what a decoder keeps.
    var validated: TaoReplyReference? {
        isValid ? self : nil
    }
}

/// The rules of replies both Apple clients share (docs/client.md "Replies"): which reply a chat
/// does by default, the snapshot a sender fills, whether a received `reply_to` is honoured, and the
/// one line the quote shows.
nonisolated enum TaoReplies {
    /// `reply_to.text` is at most this many characters, `...` at the cut.
    static let textLimit = 200
    /// The `media` values docs/protocol.md names.
    static let mediaKinds: Set<String> = ["image", "video", "audio", "file", "location", "contact"]

    /// What the swipe, the Mac hover bar's reply button and the first reply item of the menu do.
    enum DefaultReply: Equatable, Sendable {
        /// **Reply**: a quote, with the reply bar over the composer.
        case quote
        /// **Reply in Thread**.
        case thread
    }

    /// Settings › **Quick reply** (docs/client.md "Replies", "Which comes first"): which reply the
    /// swipe, the Mac's double-click and hover-bar button and the menu's first item do. Kept on this
    /// device, like the theme.
    enum Mode: String, CaseIterable, Identifiable, Sendable {
        /// Quote with people, Saved Messages, We and groups; a thread in a direct chat with a bot.
        case auto
        /// Reply in Thread everywhere.
        case thread
        /// Quote everywhere, bots included.
        case chat

        var id: String { rawValue }

        /// The `UserDefaults` key it is kept under.
        static let defaultsKey = "taos.replyMode"

        static func load(from defaults: UserDefaults) -> Mode {
            defaults.string(forKey: defaultsKey).flatMap(Mode.init(rawValue:)) ?? .auto
        }

        func save(to defaults: UserDefaults) {
            if self == .auto {
                defaults.removeObject(forKey: Self.defaultsKey)
            } else {
                defaults.set(rawValue, forKey: Self.defaultsKey)
            }
        }

        /// The option's label (`reply_mode_auto`, `reply_mode_thread`, `reply_mode_chat`).
        var title: String {
            switch self {
            case .auto:
                String(localized: "Auto: in the chat with people, in a thread with bots", comment: "reply_mode_auto: Settings › Quick reply")
            case .thread:
                String(localized: "In a thread", comment: "reply_mode_thread: Settings › Quick reply")
            case .chat:
                String(localized: "In the chat, with a quote", comment: "reply_mode_chat: Settings › Quick reply")
            }
        }

        /// `reply_mode_title`.
        static var settingTitle: String { String(localized: "Quick reply", comment: "reply_mode_title: Settings › Quick reply") }
        /// `reply_mode_hint`.
        static var settingHint: String {
            String(localized: "What swiping a message does (on the Mac, double-clicking it).", comment: "reply_mode_hint: Settings › Quick reply")
        }
    }

    /// The default reply by `mode`: Auto threads in a direct chat with a bot and quotes elsewhere,
    /// the other two are the same everywhere. Reply in Thread needs a root that can start one —
    /// not a thread reply, not an id-less message, nothing inside a thread view (no nested
    /// threads) — and wherever it cannot, the default is Reply.
    static func defaultReply(
        mode: Mode = .auto, isDirectBotChat: Bool, inThread: Bool, canStartThread: Bool = true
    ) -> DefaultReply {
        guard !inThread, canStartThread else { return .quote }
        switch mode {
        case .auto: return isDirectBotChat ? .thread : .quote
        case .thread: return .thread
        case .chat: return .quote
        }
    }

    /// `reply_to.text`: the text as the notification text would show it — a bot's button runs
    /// dropped, Markdown stripped, whitespace collapsed — cut to `textLimit` characters; nil when
    /// nothing is left.
    static func snapshotText(_ text: String) -> String? {
        let collapsed = TaoNotificationText.visibleText(text)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count <= textLimit ? collapsed : "\(collapsed.prefix(textLimit - 3))..."
    }

    /// `reply_to.media`: the kind of the message's first attachment in payload order (the photos,
    /// then the voice note, then the files), else `location` / `contact`; nil for plain text.
    static func media(
        hasImage: Bool, hasAudio: Bool, firstFileIsVideo: Bool?, hasLocation: Bool, hasContact: Bool
    ) -> String? {
        if hasLocation { return "location" }
        if hasImage { return "image" }
        if hasAudio { return "audio" }
        if let firstFileIsVideo { return firstFileIsVideo ? "video" : "file" }
        if hasContact { return "contact" }
        return nil
    }

    /// The snapshot a reply carries, from the quoted message as this device holds it.
    static func reference(
        messageID: String, authorAccountID: String, text: String,
        hasImage: Bool = false, hasAudio: Bool = false, firstFileIsVideo: Bool? = nil,
        hasLocation: Bool = false, hasContact: Bool = false
    ) -> TaoReplyReference {
        let media = media(hasImage: hasImage, hasAudio: hasAudio, firstFileIsVideo: firstFileIsVideo,
                          hasLocation: hasLocation, hasContact: hasContact)
        // A location's text is its fallback line with the coordinates: the media word says it.
        return TaoReplyReference(
            messageID: messageID, authorAccountID: authorAccountID,
            text: hasLocation ? nil : snapshotText(text), media: media
        )
    }

    /// Where the quoted message is, as this device knows it: in this chat (with the thread it
    /// belongs to), in another chat only, or nowhere.
    enum QuotedPlace: Equatable, Sendable {
        /// In the reply's own chat; `threadRootID` is nil for a message of the main timeline, and
        /// `threadIdentifier` is its own id as a thread root.
        case thisChat(threadRootID: String?, threadIdentifier: String?)
        case otherChat
        case unknown
    }

    /// Whether a received reply's `reply_to` is honoured (docs/protocol.md "replies"): one naming a
    /// message of another chat, or — from inside a thread — one outside that thread, is ignored and
    /// the message shows as a plain one. A quoted message this device does not hold is taken on the
    /// snapshot.
    static func accepts(replyThreadRootID: String?, quoted: QuotedPlace) -> Bool {
        switch quoted {
        case .unknown:
            return true
        case .otherChat:
            return false
        case let .thisChat(threadRootID, threadIdentifier):
            guard let replyThreadRootID else { return true }
            return threadRootID == replyThreadRootID || (threadRootID == nil && threadIdentifier == replyThreadRootID)
        }
    }

    /// The word for a `media` kind: the notification words (docs/client.md "Strings").
    static func mediaWord(_ media: String?) -> String? {
        switch media {
        case "image": TaoNotificationText.photo
        case "video": TaoNotificationText.video
        case "audio": TaoNotificationText.voiceMessage
        case "file": TaoNotificationText.file
        case "location": TaoNotificationText.locationWord
        case "contact": contactWord
        default: nil
        }
    }

    /// The quote's one line: the quoted message's current text when this device holds it (so an
    /// edit shows), else the snapshot's `text`, else the word for its media, else "Message". One
    /// known to be deleted reads "Deleted message", whatever the snapshot says.
    ///
    /// `live` is the quoted message when this device holds it: its snapshot built now
    /// (`reference(…)`), so its current text and media.
    static func quoteLine(reference: TaoReplyReference, isDeleted: Bool, live: TaoReplyReference?) -> String {
        if isDeleted { return deletedMessage }
        let source = live ?? reference
        return source.text?.nilIfEmpty ?? mediaWord(source.media) ?? messageWord
    }

    /// Who a quote names (docs/client.md "Replies", "Whose words"): the quoted message's own author
    /// when this device holds it — never the snapshot's. A quote of a message this device does not
    /// hold names the snapshot's author only when that is another participant of the chat now (the
    /// peer of a direct chat, a current member of We or the group), never this account (nothing
    /// here vouches for words put in its mouth), and nobody otherwise.
    static func quotedAuthor(
        heldAuthor: String?, isHeld: Bool, snapshotAuthor: String, ownAccountID: String?,
        isParticipant: (String) -> Bool
    ) -> String? {
        if isHeld { return heldAuthor }
        guard snapshotAuthor != ownAccountID, isParticipant(snapshotAuthor) else { return nil }
        return snapshotAuthor
    }

    /// The name line of a quote this device cannot check: "<name> · Not found in this chat", or the
    /// mark alone.
    static func unheldHeader(_ name: String?) -> String {
        guard let name = name?.nilIfEmpty else { return notInThisChat }
        return "\(name) · \(notInThisChat)"
    }

    // The strings of docs/client.md "Strings" (`reply_*`).
    static var reply: String { String(localized: "Reply", comment: "reply: the message menu item and swipe action that quotes a message") }
    static func replyTo(_ name: String) -> String {
        String(localized: "Reply to \(name)", comment: "reply_to_name: the reply bar over the composer")
    }
    static var you: String { String(localized: "You", comment: "reply_you: the author of a quoted message of one's own") }
    static var messageWord: String {
        String(localized: "reply.message", defaultValue: "Message", comment: "reply_message: a quoted message with no text and no attachment")
    }
    static var deletedMessage: String { String(localized: "Deleted message", comment: "reply_deleted: the quote of a message that was deleted") }
    static var notFound: String {
        String(localized: "The message is not in this chat's history.", comment: "reply_not_found: a tap on a quote whose message this device does not hold")
    }
    static var notInThisChat: String {
        String(localized: "Not found in this chat", comment: "reply_not_in_chat: a quote of a message this device does not hold in that chat")
    }
    static var showOriginal: String { String(localized: "Show original", comment: "reply_show_original: the accessibility action of a quote") }
    static var cancelReply: String { String(localized: "Cancel reply", comment: "reply_cancel: the ✕ of the reply bar") }
    static var contactWord: String { String(localized: "Contact", comment: "A quoted contact card (docs/client.md \"Replies\")") }
}

// MARK: - Notification sounds (docs/protocol.md "Notification sounds")

/// Who knocks how (docs/client.md "Notifications"): a message knocks with its sender's sound, one of
/// the catalog's (`docs/notification-sounds.json`). Both Apple apps and the iPhone's notification
/// service extension ship every sound as `tao-<id>.caf` (`Client/TaoS/Sounds`).
nonisolated enum TaoNotificationSound {
    /// A member of the server (circle `member`).
    static let family = "family"
    /// An outer account (circle `outer`).
    static let friends = "friends"
    /// A bot that chose no sound of its own.
    static let botDefault = "rise"

    /// Every id of the catalog, in its order: the people's two, then the bots'.
    static let ids: [String] = [
        "family", "friends",
        "rise", "ladder", "high-ladder", "repeat-step", "question", "swing", "long-short", "short-long",
        "low-fish", "run", "down-to-d", "fifth-up", "woodpecker", "grace-up", "two-tones", "e-g-e",
    ]
    private static let idSet = Set(ids)

    static func isKnown(_ id: String) -> Bool { idSet.contains(id) }

    /// The file a sound ships as: `tao-<id>.caf`.
    static func fileName(for id: String) -> String { "tao-\(id).caf" }

    /// The catalog id a file name names, or nil for anything else (`tao.caf`, a system sound, a
    /// sound outside the catalog).
    static func id(fromFileName name: String) -> String? {
        guard name.hasPrefix("tao-"), name.hasSuffix(".caf") else { return nil }
        let id = String(name.dropFirst(4).dropLast(4))
        return isKnown(id) ? id : nil
    }

    /// The sound a contact knocks with: the roster's or the account lookup's `notification_sound`
    /// when it is one of the catalog's; without it, `rise` for a bot and `family` for anybody else.
    static func id(for notificationSound: String?, isBot: Bool) -> String {
        if let notificationSound, isKnown(notificationSound) { return notificationSound }
        return isBot ? botDefault : family
    }

    /// The file the iPhone's extension plays for a message push: the push's own `aps.sound` when it
    /// names a catalog sound (`tao-<id>.caf`), else `tao-family.caf` — a broker from before the
    /// catalog asks for `tao.caf`, which no app ships any more.
    static func fileName(forPush userInfo: [AnyHashable: Any]) -> String {
        let named = ((userInfo["aps"] as? [String: Any])?["sound"] as? String)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap(id(fromFileName:))
        return fileName(for: named ?? family)
    }
}

// MARK: - The notification directory (docs/client.md "Local store encryption", iOS)

/// The names this device shows and the signing keys it pinned, for the notification extension:
/// `TaoS/notification-directory.tsl` in the App Group, sealed under the store key (purpose
/// `notification-directory`), rewritten by the app when they change.
nonisolated struct TaoNotificationDirectory: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var name: String
        var signingPublicKey: String?
        var keyChain: [TaoKeyRotationRecord]? = nil
        /// A contact that is a bot: only a bot's `push_image_url` is fetched.
        var isBot: Bool? = nil

        enum CodingKeys: String, CodingKey {
            case name
            case signingPublicKey = "signing_public_key"
            case keyChain = "key_chain"
            case isBot = "bot"
        }
    }

    var contacts: [String: Entry] = [:]
    var weMembers: [String: Entry] = [:]
    /// docs/group-chats.md §5.5: a group's title by its id, for the notification's title.
    var groupTitles: [String: String]? = nil
    /// The members of this account's groups that are not contacts: names and pinned signing keys.
    var groupMembers: [String: Entry]? = nil
    /// The account's link-preview setting as the app last knew it: the extension cannot read the
    /// app's own settings file. nil (an older app wrote it) counts as off.
    var linkPreviews: Bool? = nil
    /// docs/client.md "Muted chats": the mutes in force when the app wrote this; each ends by its own time.
    var mutes: [String: TaoChatMute]? = nil
    /// The chats this account cannot write to: their notifications offer no Reply.
    var readOnlyChats: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case contacts, mutes
        case readOnlyChats = "read_only_chats"
        case weMembers = "we_members"
        case groupTitles = "group_titles"
        case groupMembers = "group_members"
        case linkPreviews = "link_previews"
    }

    /// Whether a message push's picture (`image_url`, the sender's `push_image_url`) is fetched: only
    /// a contact that is a bot sends one (docs/client.md), and only with
    /// link previews on — it goes through the guarded preview fetcher like a preview's picture.
    func takesPushImage(from senderAccountID: String?) -> Bool {
        guard linkPreviews == true, let senderAccountID else { return false }
        return contacts[senderAccountID]?.isBot == true
    }

    static let purpose = "notification-directory"
    /// `TAO_APP_GROUP` of Config/TaoS.xcconfig, in the Info.plist of the iOS app and its extensions;
    /// empty on the Mac, which has none.
    static let appGroup = (Bundle.main.object(forInfoDictionaryKey: "TaoAppGroup") as? String) ?? ""

    /// The name and the pinned signing key for `accountID`: a contact's, else a We member's, else a
    /// group member's.
    func entry(for accountID: String) -> Entry? {
        contacts[accountID] ?? weMembers[accountID] ?? groupMembers?[accountID]
    }

    /// The name of a chat of the list; nil for an unknown sender.
    func chatName(_ chatID: String) -> String? {
        if chatID == TaoWe.chatID { return TaoWe.displayName }
        return groupTitles?[chatID] ?? contacts[chatID]?.name
    }

    func isMuted(_ chatID: String, at now: Date) -> Bool {
        mutes?[chatID]?.isInForce(at: now) == true
    }

    /// The category of a message's notification: its actions, or none.
    func category(chatID: String?, isSecret: Bool) -> String {
        guard let chatID else { return TaoMessageNotification.plainCategory }
        return TaoMessageNotification.category(
            isKnownChat: chatName(chatID) != nil, canWrite: readOnlyChats?.contains(chatID) != true, isSecret: isSecret
        )
    }
}

/// `notification-directory.tsl` of one space, in the App Group; `url` nil without the group (the Mac,
/// a build signed without it).
nonisolated final class TaoNotificationDirectoryFile: Sendable {
    private let url: URL?
    private let store: TaoLocalStore
    private let lastWritten = OSAllocatedUnfairLock<TaoNotificationDirectory?>(initialState: nil)

    init(url: URL?, store: TaoLocalStore) {
        self.url = url
        self.store = store
    }

    func load() -> TaoNotificationDirectory? {
        guard let url, let data = try? store.read(url, purpose: TaoNotificationDirectory.purpose) else { return nil }
        return try? JSONDecoder().decode(TaoNotificationDirectory.self, from: data)
    }

    /// Writes it when it differs from what this process last wrote.
    func save(_ directory: TaoNotificationDirectory) {
        guard let url, lastWritten.withLock({ $0 }) != directory else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try store.write(encoder.encode(directory), to: url, purpose: TaoNotificationDirectory.purpose)
            lastWritten.withLock { $0 = directory }
        } catch {}
    }

    func clear() {
        if let url { try? FileManager.default.removeItem(at: url) }
        lastWritten.withLock { $0 = nil }
    }
}

// MARK: - The block list on this device (docs/client.md "Blocking and reporting")

/// The account's block list as this device last read it (`GET /v1/blocks`) or changed it, sealed
/// under the store key (purpose `block-list`): every incoming path — the inbox, history, calls and,
/// on the iPhone, the notification extension — drops a blocked signer from the first moment of a
/// launch, and a failed `GET /v1/blocks` keeps it. iOS: `<App Group>/TaoS/block-list.tsl`, which
/// the extension reads; the Mac: `Application Support/TaoS/block-list.tsl`.
nonisolated struct TaoBlockList: Codable, Equatable, Sendable {
    /// The account the list belongs to: another account's list reads as none.
    var accountID: String
    var blocked: [String]

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case blocked
    }

    static let purpose = "block-list"

    /// The ids `accountID` has blocked, as kept here; nil when nothing is kept for it (no file,
    /// another account's, or one that does not open).
    static func load(for accountID: String, at url: URL, store: TaoLocalStore) -> Set<String>? {
        guard let data = try? store.read(url, purpose: purpose),
              let list = try? JSONDecoder().decode(Self.self, from: data),
              list.accountID == accountID else { return nil }
        return Set(list.blocked)
    }

    static func save(_ blocked: Set<String>, for accountID: String, at url: URL, store: TaoLocalStore) {
        let list = Self(accountID: accountID, blocked: blocked.sorted())
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? store.write(data, to: url, purpose: purpose)
    }

    /// Whether `signer` is someone this account blocked (never the account itself).
    static func isBlocked(_ signer: String, ownAccountID: String?, blocked: Set<String>) -> Bool {
        signer != ownAccountID && blocked.contains(signer)
    }

    /// An envelope signed by a blocked account that is dropped (acked, never shown, never notified):
    /// every direct one — messages, reactions, edits, deletions, receipts, calls' records. In We and
    /// in groups a blocked member's copies are kept, so threads hold, and their messages are shown
    /// collapsed (`collapses`).
    static func drops(_ envelope: MessageEnvelopePayload, ownAccountID: String?, blocked: Set<String>) -> Bool {
        guard envelope.chatID?.isEmpty ?? true else { return false }
        return isBlocked(TaoEnvelopeVerification.signerAccountID(envelope), ownAccountID: ownAccountID, blocked: blocked)
    }

    /// A message in We or a group whose author is blocked: shown as "Message from a blocked person"
    /// until tapped, and never notified.
    static func collapses(authorAccountID: String?, chatID: String, ownAccountID: String?, blocked: Set<String>) -> Bool {
        guard let authorAccountID, TaoSharedChat.isShared(chatID) else { return false }
        return isBlocked(authorAccountID, ownAccountID: ownAccountID, blocked: blocked)
    }
}

// MARK: - Frozen accounts (docs/client.md "Frozen accounts", docs/protocol.md "Frozen accounts")

/// `GET /v1/accounts/me/freeze`: the one request a frozen account may sign.
nonisolated struct TaoFreezeStatePayload: Codable, Equatable, Sendable {
    var accountID: String
    var frozen: Bool
    var frozenAt: Int?

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case frozen
        case frozenAt = "frozen_at"
    }
}

/// What both apps (and the iPhone's notification extension) share about a frozen account: the flag
/// kept with the account, so a relaunch shows the notice before any network answer, and who a
/// `403 account_frozen` names.
nonisolated enum TaoFreeze {
    /// `{"account_id": …, "frozen_at": <ms>|null}`: iOS in the App Group's defaults, so the
    /// extension reads it too; the Mac in `UserDefaults`.
    struct Flag: Codable, Equatable, Sendable {
        var accountID: String
        var frozenAt: Int?

        enum CodingKeys: String, CodingKey {
            case accountID = "account_id"
            case frozenAt = "frozen_at"
        }
    }

    /// Who a `403 account_frozen` is about.
    enum Subject: Equatable, Sendable {
        /// This account: the frozen notice.
        case thisAccount
        /// The account the request reached: it is marked, the message not delivered.
        case contact(String)
    }

    static let capability = "account-freeze"
    static let flagKey = "taos.frozen-account"
    /// The check runs this often while the notice is up (and at launch, in the foreground and on
    /// Check Again).
    static let checkInterval: TimeInterval = 5 * 60

    static func subject(of frozenAccountID: String, ownAccountID: String?) -> Subject {
        if let ownAccountID, !ownAccountID.isEmpty, frozenAccountID == ownAccountID || frozenAccountID.isEmpty {
            return .thisAccount
        }
        return .contact(frozenAccountID)
    }

    /// The flag when it is this account's; another account's flag is stale and reads as none.
    static func readFlag(for accountID: String?, _ defaults: TaoScopedDefaults) -> Flag? {
        guard let accountID, let data = defaults.data(forKey: flagKey),
              let flag = try? JSONDecoder().decode(Flag.self, from: data), flag.accountID == accountID else { return nil }
        return flag
    }

    static func writeFlag(_ flag: Flag, _ defaults: TaoScopedDefaults) {
        if let data = try? JSONEncoder().encode(flag) { defaults.set(data, forKey: flagKey) }
    }

    static func clearFlag(_ defaults: TaoScopedDefaults) {
        defaults.removeObject(forKey: flagKey)
    }

    /// `frozen_since`'s date, in the short style the notice uses.
    static func sinceText(_ frozenAt: Int?) -> String? {
        guard let frozenAt, frozenAt > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(frozenAt) / 1000)
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    /// The account id a `403` body names when its error is `account_frozen`, else nil.
    static func frozenAccountID(status: Int, body: Data) -> String? {
        guard status == 403,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              object["error"] as? String == "account_frozen" else { return nil }
        return (object["account_id"] as? String) ?? ""
    }
}

// MARK: - Left out of a key rotation (docs/client.md "Key rotation", client-ui.md §4.22.8)

/// A device that another device left out of a key rotation (`404 key_package_not_found`, or a
/// package that does not check) no longer erases itself: it stops, keeps its data and old keys, and
/// asks the person. The flag keeps the question across launches until the person answers it.
nonisolated enum TaoKeysLeftOut {
    /// Why the account stopped on this device and asks: left out of a rotation, or an order the
    /// broker gave without a signature this device can check (docs/client.md "Signed orders").
    enum Kind: Equatable, Sendable {
        case leftOut
        /// `403 device_wiped` without a checked order; `by` is the broker's word.
        case unconfirmedWipe(by: String)
        /// `410` without a checked deletion statement.
        case unconfirmedDeletion

        var isUnconfirmedOrder: Bool { self != .leftOut }
    }

    /// `{"account_id": …, "at": <ms>, "kind": "left_out|wipe|deletion", "by": …}`, next to the frozen
    /// flag. A flag from before signed orders has no `kind` and is a left-out one.
    struct Flag: Codable, Equatable, Sendable {
        var accountID: String
        var at: Int
        var kind: Kind = .leftOut

        enum CodingKeys: String, CodingKey {
            case accountID = "account_id"
            case at
            case kind
            case by
        }

        init(accountID: String, at: Int, kind: Kind = .leftOut) {
            self.accountID = accountID
            self.at = at
            self.kind = kind
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            accountID = try container.decode(String.self, forKey: .accountID)
            at = try container.decode(Int.self, forKey: .at)
            switch try container.decodeIfPresent(String.self, forKey: .kind) {
            case "wipe": kind = .unconfirmedWipe(by: try container.decodeIfPresent(String.self, forKey: .by) ?? "admin")
            case "deletion": kind = .unconfirmedDeletion
            default: kind = .leftOut
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(accountID, forKey: .accountID)
            try container.encode(at, forKey: .at)
            switch kind {
            case .leftOut: try container.encode("left_out", forKey: .kind)
            case .unconfirmedWipe(let by):
                try container.encode("wipe", forKey: .kind)
                try container.encode(by, forKey: .by)
            case .unconfirmedDeletion: try container.encode("deletion", forKey: .kind)
            }
        }
    }

    static let flagKey = "taos.keys-left-out"
    /// docs/client.md "Signed orders": an unconfirmed order's flag (kind and `by`).
    static let orderFlagKey = "tao.order.unconfirmed"

    /// The flag when it is this account's; another account's flag is stale and reads as none. An
    /// unconfirmed order comes before a left-out question.
    static func readFlag(for accountID: String?, _ defaults: TaoScopedDefaults) -> Flag? {
        guard let accountID else { return nil }
        for key in [orderFlagKey, flagKey] {
            if let data = defaults.data(forKey: key),
               let flag = try? JSONDecoder().decode(Flag.self, from: data), flag.accountID == accountID {
                return flag
            }
        }
        return nil
    }

    static func writeFlag(_ flag: Flag, _ defaults: TaoScopedDefaults) {
        guard let data = try? JSONEncoder().encode(flag) else { return }
        defaults.set(data, forKey: flag.kind.isUnconfirmedOrder ? orderFlagKey : flagKey)
    }

    /// Both flags: the device is erased or left the account.
    static func clearFlag(_ defaults: TaoScopedDefaults) {
        defaults.removeObject(forKey: flagKey)
        defaults.removeObject(forKey: orderFlagKey)
    }

    /// The unconfirmed order's flag only.
    static func clearOrderFlag(_ defaults: TaoScopedDefaults) {
        defaults.removeObject(forKey: orderFlagKey)
    }
}

/// The screen of a device left out of a rotation: when it learned it, and whether "It wasn't me"
/// was chosen (its explanation then shows). The same screen asks about an order the broker gave
/// without a checked signature (`kind`, client-ui.md §4.22.13); **Keep** hides it for this launch
/// (`isKept`) while the account stays stopped.
struct TaoKeysLeftOutNotice: Equatable {
    var at: Int
    var showsNotMe = false
    var kind: TaoKeysLeftOut.Kind = .leftOut
    var isKept = false

    /// Whether the screen covers the app now.
    var isShown: Bool { !isKept }
}

/// docs/client.md "Device request keys": another installation bound this device's id first. Whether
/// the move to a new id runs now, and why the last one failed.
struct TaoDeviceKeyBoundNotice: Equatable {
    var isMoving = false
    var failure: String?
}

/// What sends this device's certificate after it took new keys (`takeReissuedKeys`); a struct, not a
/// bare closure, so a trailing closure there always means `fetchPackage`.
struct TaoRecertification {
    let send: @MainActor (TaoAccount, String) async throws -> Void
}

// MARK: - Remote wipe (docs/client.md "Remote wipe", docs/protocol.md "Remote wipe")

/// What every client does when its account or the server admin erases it: shred the keys, erase
/// what TaoS keeps, leave only the wipe marker, and acknowledge with the keys still in memory.
nonisolated enum TaoWipe {
    /// `{"by": "admin|account", "at": <ms>}`, the one thing a wipe leaves: iOS in the App Group's
    /// defaults (the notification extension writes it too), the Mac in `UserDefaults`.
    struct Marker: Codable, Equatable, Sendable {
        var by: String
        var at: Int

        /// Whether the account itself (another of its devices) ordered it, rather than the admin.
        var byAccount: Bool { by == "account" }
        /// docs/client.md "Key rotation": this device was left out when the keys were reissued.
        var byKeys: Bool { by == "keys" }
    }

    static let markerKey = "taos.wipe-marker"

    static func readMarker(_ defaults: TaoScopedDefaults) -> Marker? {
        defaults.data(forKey: markerKey).flatMap { try? JSONDecoder().decode(Marker.self, from: $0) }
    }

    static func writeMarker(by: String, at date: Date = Date(), _ defaults: TaoScopedDefaults) {
        let kind = (by == "account" || by == "keys") ? by : "admin"
        let marker = Marker(by: kind, at: Int(date.timeIntervalSince1970 * 1000))
        if let data = try? JSONEncoder().encode(marker) { defaults.set(data, forKey: markerKey) }
    }

    /// Continue on the wiped screen: it shows once.
    static func clearMarker(_ defaults: TaoScopedDefaults) {
        defaults.removeObject(forKey: markerKey)
    }

    /// A push acts only on its own device: a push token can outlive the install that registered it.
    static func isForThisDevice(pushDeviceID: String?, ownDeviceID: String) -> Bool {
        guard let pushDeviceID, !pushDeviceID.isEmpty, !ownDeviceID.isEmpty else { return false }
        return pushDeviceID == ownDeviceID
    }

    /// `POST /v1/devices/{device_id}/wiped`, body `{}`, signed now — before the keys go — and sent
    /// after, within the request's five-minute window. nil when the server or device id is unusable.
    static func acknowledgement(account: TaoAccount, deviceID: String, serverURL: String, clock: TaoRequestClock) -> URLRequest? {
        guard let server = TaoServerAddress.normalized(serverURL) ?? (serverURL.isEmpty ? nil : serverURL),
              let encoded = taoPathSegment(deviceID) else { return nil }
        let path = "/v1/devices/\(encoded)/wiped"
        let body = Data("{}".utf8)
        guard let url = URL(string: server + path),
              let headers = try? account.signedHeaders(method: "POST", path: path, body: body, deviceID: deviceID, url: url, clock: clock) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    /// Best-effort: the broker refuses the device anyway and drops its push tokens after 30 days.
    @discardableResult
    static func send(_ acknowledgement: URLRequest?) async -> Bool {
        guard let acknowledgement else { return false }
        guard let (_, response) = try? await TaoAPISession.shared.data(for: acknowledgement) else { return false }
        return (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
    }
}

// MARK: - Devices and wipes, blocks and reports (schema 27 wire)

/// `GET /v1/devices`: the account's devices for Settings › Devices (docs/protocol.md "Remote wipe").
nonisolated struct TaoDevicesPayload: Codable, Equatable, Sendable {
    var devices: [TaoDeviceEntry]
    var wiped: [TaoWipedDeviceEntry]?
    /// docs/protocol.md "Key rotation": the account's own chain, and whether its keys are due.
    var keyChain: [TaoKeyRotationRecord]? = nil
    var keyRotationDue: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case devices, wiped
        case keyChain = "key_chain"
        case keyRotationDue = "key_rotation_due"
    }
}

nonisolated struct TaoWipeOrderPayload: Codable, Equatable, Sendable {
    var state: String
    var orderedAt: Int?
    var by: String?
    /// docs/protocol.md "Signed orders": whether the order carries a signature (nil from an older broker).
    var signed: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case state
        case orderedAt = "ordered_at"
        case by
        case signed
    }
}

/// `GET /v1/server-admin/wipe-orders` (docs/protocol.md "Signed orders"): what waits for the server
/// admin's signature.
nonisolated struct TaoUnsignedOrdersPayload: Codable, Equatable, Sendable {
    struct Wipe: Codable, Equatable, Sendable {
        var accountID: String
        var displayName: String?
        var deviceID: String
        var label: String?
        var orderedAt: Int

        enum CodingKeys: String, CodingKey {
            case accountID = "account_id"
            case displayName = "display_name"
            case deviceID = "device_id"
            case label
            case orderedAt = "ordered_at"
        }
    }

    struct Deletion: Codable, Equatable, Sendable {
        var accountID: String
        var displayName: String?
        var deletedAt: Int

        enum CodingKeys: String, CodingKey {
            case accountID = "account_id"
            case displayName = "display_name"
            case deletedAt = "deleted_at"
        }
    }

    var unsigned: [Wipe]
    var unsignedDeletions: [Deletion]

    enum CodingKeys: String, CodingKey {
        case unsigned
        case unsignedDeletions = "unsigned_deletions"
    }

    init(unsigned: [Wipe] = [], unsignedDeletions: [Deletion] = []) {
        self.unsigned = unsigned
        self.unsignedDeletions = unsignedDeletions
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        unsigned = (try? container.decodeIfPresent([Wipe].self, forKey: .unsigned)) ?? []
        unsignedDeletions = (try? container.decodeIfPresent([Deletion].self, forKey: .unsignedDeletions)) ?? []
    }
}

/// One question of the server admin's client (client-ui.md §4.22.14): sign this wipe or this deletion.
nonisolated enum TaoOrderSigningRequest: Equatable, Identifiable, Sendable {
    case wipe(TaoUnsignedOrdersPayload.Wipe)
    case deletion(TaoUnsignedOrdersPayload.Deletion)

    var id: String {
        switch self {
        case .wipe(let item): "wipe:\(item.accountID)/\(item.deviceID)/\(item.orderedAt)"
        case .deletion(let item): "delete:\(item.accountID)/\(item.deletedAt)"
        }
    }

    var title: String {
        switch self {
        case .wipe: String(localized: "Sign the erase?", comment: "order_sign_wipe_title")
        case .deletion: String(localized: "Sign the deletion?", comment: "order_sign_delete_title")
        }
    }

    /// The names are the broker's word, so the short account id goes beside them.
    var message: String {
        switch self {
        case .wipe(let item):
            let label = item.label?.nilIfEmpty ?? item.deviceID
            let name = item.displayName?.nilIfEmpty ?? shortAccount(item.accountID)
            return String(
                format: String(localized: "Sign the order to erase “%1$@” of %2$@ (%3$@)? Until you sign, the device is only cut off from the server and keeps its data.",
                               comment: "order_sign_wipe_body"),
                label, name, shortAccount(item.accountID)
            )
        case .deletion(let item):
            let name = item.displayName?.nilIfEmpty ?? shortAccount(item.accountID)
            return String(
                format: String(localized: "Sign the deletion of %1$@ (%2$@)? Until you sign, their devices are only cut off from the server and keep their data.",
                               comment: "order_sign_delete_body"),
                name, shortAccount(item.accountID)
            )
        }
    }

    static var sign: String { String(localized: "Sign", comment: "order_sign_button") }
    static var notNow: String { String(localized: "Not Now", comment: "order_sign_later") }

    /// What waits, oldest first, without the ones already asked in this launch.
    static func pending(_ payload: TaoUnsignedOrdersPayload, asked: Set<String>) -> [TaoOrderSigningRequest] {
        let wipes = payload.unsigned.sorted { $0.orderedAt < $1.orderedAt }.map(Self.wipe)
        let deletions = payload.unsignedDeletions.sorted { $0.deletedAt < $1.deletedAt }.map(Self.deletion)
        return (wipes + deletions).filter { !asked.contains($0.id) }
    }
}

nonisolated struct TaoDeviceEntry: Codable, Equatable, Identifiable, Sendable {
    var deviceID: String
    var label: String?
    var createdAt: Int?
    var lastSeenAt: Int?
    var online: Bool?
    var thisDevice: Bool?
    var wipe: TaoWipeOrderPayload?
    /// docs/protocol.md "Key rotation": the device's certified key; nil before it registered one.
    var deviceKey: TaoDeviceKeyPayload? = nil
    /// docs/protocol.md "App lock interval": the server admin exempts this device from the app lock.
    var appLockExempt: Bool? = nil
    /// docs/protocol.md "Late devices": the broker still holds the last rotation's package for it.
    var keyPackageWaiting: Bool? = nil

    var id: String { deviceID }
    var isThisDevice: Bool { thisDevice == true }
    /// The label a person reads, else the device id.
    var name: String { label?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? deviceID }

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case label
        case createdAt = "created_at"
        case lastSeenAt = "last_seen_at"
        case online
        case thisDevice = "this_device"
        case wipe
        case deviceKey = "device_key"
        case appLockExempt = "app_lock_exempt"
        case keyPackageWaiting = "key_package_waiting"
    }
}

nonisolated struct TaoWipedDeviceEntry: Codable, Equatable, Identifiable, Sendable {
    var deviceID: String
    var label: String?
    var orderedAt: Int?
    var acknowledgedAt: Int?
    var by: String?

    var id: String { deviceID }
    var name: String { label?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? deviceID }

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case label
        case orderedAt = "ordered_at"
        case acknowledgedAt = "acknowledged_at"
        case by
    }
}

/// `POST /v1/devices/{device_id}/wipe`'s answer.
nonisolated struct TaoWipeOrderResponsePayload: Codable, Sendable {
    var accountID: String?
    var deviceID: String
    var wipe: TaoWipeOrderPayload

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case deviceID = "device_id"
        case wipe
    }
}

/// docs/protocol.md "Blocking".
nonisolated struct TaoBlockEntry: Codable, Equatable, Sendable {
    var accountID: String
    var blockedAt: Int?

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case blockedAt = "blocked_at"
    }
}

nonisolated struct TaoBlocksPayload: Codable, Sendable {
    var blocks: [TaoBlockEntry]
}

nonisolated struct TaoUnblockPayload: Codable, Sendable {
    var accountID: String
    var unblocked: Bool

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case unblocked
    }
}

/// docs/protocol.md "Reports": `reason` is one of these.
nonisolated enum TaoReportReason: String, Codable, CaseIterable, Identifiable, Sendable {
    case spam
    case abuse
    case illegal
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .spam: String(localized: "Spam", comment: "report_reason_spam")
        case .abuse: String(localized: "Abuse or harassment", comment: "report_reason_abuse")
        case .illegal: String(localized: "Illegal content", comment: "report_reason_illegal")
        case .other: String(localized: "Something else", comment: "report_reason_other")
        }
    }
}

nonisolated struct TaoReportAttachment: Codable, Equatable, Sendable {
    var kind: String
    var filename: String
    var mimeType: String

    enum CodingKeys: String, CodingKey {
        case kind
        case filename
        case mimeType = "mime_type"
    }
}

nonisolated struct TaoReportMessage: Codable, Equatable, Sendable {
    var messageID: String
    /// base64url of the envelope's 32-byte key (`TaoAccount.messageKey(for:)`), whenever the client
    /// could fetch the envelope and check its signature.
    var messageKey: String?
    var text: String
    var attachments: [TaoReportAttachment]

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case messageKey = "message_key"
        case text
        case attachments
    }

    /// The broker keeps at most this much of a message's text.
    static let maxText = 4000
}

nonisolated struct TaoReportRequestPayload: Codable, Equatable, Sendable {
    var reportID: String
    var reportedAccountID: String
    var reason: TaoReportReason
    var comment: String?
    var miniAppInstanceID: String?
    var messages: [TaoReportMessage]

    enum CodingKeys: String, CodingKey {
        case reportID = "report_id"
        case reportedAccountID = "reported_account_id"
        case reason
        case comment
        case miniAppInstanceID = "mini_app_instance_id"
        case messages
    }

    static let maxMessages = 20
    static let maxComment = 2000

    /// A new report: a lowercase UUID as its id, the comment trimmed (and left out when empty).
    init(reportedAccountID: String, reason: TaoReportReason, comment: String, miniAppInstanceID: String? = nil,
         messages: [TaoReportMessage], reportID: String = UUID().uuidString.lowercased()) {
        self.reportID = reportID
        self.reportedAccountID = reportedAccountID
        self.reason = reason
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        self.comment = trimmed.isEmpty ? nil : String(trimmed.prefix(Self.maxComment))
        self.miniAppInstanceID = miniAppInstanceID
        self.messages = Array(messages.prefix(Self.maxMessages))
    }
}

nonisolated struct TaoReportResponsePayload: Codable, Sendable {
    var reportID: String

    enum CodingKeys: String, CodingKey {
        case reportID = "report_id"
    }
}

nonisolated extension TaoReportMessage {
    /// One checked message as the report sends it: `text` is what the client shows (the text, else
    /// the notification body), the attachments name kind, file name and type, never bytes; and the
    /// message key when the envelope could be fetched and its signature checked.
    static func make(messageID: String, plaintext: Data?, shownText: String, attachments: [TaoReportAttachment],
                     envelope: MessageEnvelopePayload?, signingPublicKey: String?, account: TaoAccount?,
                     chains: TaoKeyChains) -> TaoReportMessage {
        var text = shownText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty, let plaintext, let body = TaoNotificationText.body(for: plaintext) { text = body }
        var key: String?
        if let envelope, let account, envelope.messageID == messageID,
           TaoEnvelopeVerification.check(envelope, signingPublicKey: signingPublicKey, chains: chains, fromHistory: true) == .verified,
           let derived = try? account.messageKey(for: envelope) {
            key = derived.withUnsafeBytes { Data($0) }.base64URLString()
        }
        return TaoReportMessage(messageID: messageID, messageKey: key, text: String(text.prefix(maxText)), attachments: attachments)
    }
}

/// A path segment as the broker's routes take it: no `/`, percent-encoded; nil for an empty one.
/// Account ids from the wire go into request paths only when they are account ids (docs/client.md
/// "Message authenticity"): `/v1/accounts/<id>`, `/v1/blocks/<id>` and `/v1/roster/<id>` take one
/// base62 segment, so an envelope naming `../admin` or `x?y` as its sender never shapes a request.
nonisolated enum TaoAccountPath {
    static let prefixes = ["/v1/accounts/", "/v1/blocks/", "/v1/roster/"]
    /// The broker's own 404 body for an account it does not hold.
    static let notFound = #"{"error":"account not found"}"#

    /// `me`: this account's own endpoints (`/v1/accounts/me/…`), never anybody's id.
    static let ownSegment = "me"

    static func isWellFormed(_ path: String) -> Bool {
        guard let prefix = prefixes.first(where: path.hasPrefix) else { return true }
        let segment = String(path.dropFirst(prefix.count).prefix { $0 != "/" })
        return segment == ownSegment || TaoGroups.isAccountID(segment)
    }

    /// An account id read off the wire (an envelope's sender or signer, a member, a card): base62
    /// and not the reserved `me`.
    static func isWireAccountID(_ value: String) -> Bool {
        value != ownSegment && TaoGroups.isAccountID(value)
    }
}

nonisolated func taoPathSegment(_ value: String) -> String? {
    guard !value.isEmpty, !value.contains("/") else { return nil }
    return value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
}
