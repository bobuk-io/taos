//
//  TaoServerRequests.swift
//  TaoS, TaoSiOS, TaoSiOSShare
//
//  One request to the broker, signed for one account: the canons, the clock's correction, the second
//  signer, the broker's own errors. The apps make them through `TaoServerClient`; the iPhone's Share
//  extension, which has no app around it, makes them here.
//

import Foundation

nonisolated struct TaoSignedRequests: Sendable {
    var serverURL: String
    let clock: TaoRequestClock
    let keyChains: TaoKeyChains
    /// Answers instead of the network (tests).
    var load: (@Sendable (URLRequest) async throws -> (Data, URLResponse))?

    init(serverURL: String, clock: TaoRequestClock, keyChains: TaoKeyChains,
         load: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil) {
        self.serverURL = serverURL.hasSuffix("/") ? String(serverURL.dropLast()) : serverURL
        self.clock = clock
        self.keyChains = keyChains
        self.load = load
    }

    func signedJSON<T: Decodable, U: Encodable>(
        method: String,
        path: String,
        payload: U,
        account: TaoAccount,
        deviceID: String,
        signer: TaoRequestSigner? = nil
    ) async throws -> T {
        try await signedRequest(
            method: method,
            path: path,
            body: try Self.jsonData(payload),
            account: account,
            deviceID: deviceID,
            signer: signer
        )
    }

    func signedRequest<T: Decodable>(
        method: String,
        path: String,
        body: Data,
        account: TaoAccount,
        deviceID: String,
        query: String = "",
        contentType: String = "application/json",
        signer: TaoRequestSigner? = nil
    ) async throws -> T {
        // An account id that is not one never reaches the broker (`TaoAccountPath`): said as the
        // broker would, so callers treat it as an account that is not there.
        guard TaoAccountPath.isWellFormed(path) else { throw TaoClientError.server(TaoAccountPath.notFound) }
        // The final URL first: the v2 canon signs its query as it stands there (docs/protocol.md
        // "Request canon v2"); v1 signs the path without it.
        guard let url = URL(string: serverURL + path + query) else {
            throw TaoClientError.invalidURL
        }
        func send(_ signer: TaoRequestSigner?) async throws -> T {
            try await perform(
                method: method, path: path, url: url, body: body,
                headers: account.signedHeaders(
                    method: method, path: path, body: body, deviceID: deviceID, url: url, clock: clock, signer: signer
                ),
                contentType: contentType
            )
        }
        func sendCorrectingClock(_ signer: TaoRequestSigner?) async throws -> T {
            do {
                return try await send(signer)
            } catch is TaoClockSkewRefusal {
                // docs/protocol.md "The device's clock": the offset is taken (in `perform`), and the
                // request signed again — new timestamp, new nonce — and sent once more. A second
                // `clock_skew` is an ordinary error, never a loop.
                do {
                    return try await send(signer)
                } catch let again as TaoClockSkewRefusal {
                    throw TaoClientError.server(again.body)
                }
            }
        }
        // docs/client.md "Device request keys": an explicit signer is the caller's (the claim); with
        // the chosen one, the other signer once more when the broker says the binding is otherwise.
        guard signer == nil, clock.signsV3(url) else { return try await sendCorrectingClock(signer) }
        do {
            return try await sendCorrectingClock(nil)
        } catch TaoClientError.deviceKeyRequired where account.requestKey != nil {
            clock.setBound(true, serverURL: serverURL, accountID: account.accountID, deviceID: deviceID)
            return try await sendCorrectingClock(.device)
        } catch TaoClientError.deviceKeyUnknown {
            clock.setBound(false, serverURL: serverURL, accountID: account.accountID, deviceID: deviceID)
            return try await sendCorrectingClock(.account)
        }
    }

    func request<T: Decodable>(
        method: String,
        path: String,
        body: Data,
        headers: [String: String],
        query: String = "",
        contentType: String = "application/json"
    ) async throws -> T {
        guard let url = URL(string: serverURL + path + query) else {
            throw TaoClientError.invalidURL
        }
        do {
            return try await perform(method: method, path: path, url: url, body: body, headers: headers, contentType: contentType)
        } catch let skew as TaoClockSkewRefusal {
            throw TaoClientError.server(skew.body)
        }
    }

    /// One request as given. A `400 clock_skew` sets the clock's offset and throws
    /// `TaoClockSkewRefusal`, which `signedRequest` answers by signing again.
    private func perform<T: Decodable>(
        method: String,
        path: String,
        url: URL,
        body: Data,
        headers: [String: String],
        contentType: String
    ) async throws -> T {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(contentType, forHTTPHeaderField: "content-type")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if !body.isEmpty {
            request.httpBody = body
        }

        let (data, response): (Data, URLResponse)
        if let load {
            (data, response) = try await load(request)
        } else if TaoRemoteFileTransport.isUploadPath(path) {
            (data, response) = try await TaoRemoteFileTransport.uploadResponse(for: request)
        } else {
            // One ephemeral session for the API: no URL cache, no cookies, no redirect of a signed
            // request (TaoAPISession).
            (data, response) = try await TaoAPISession.shared.data(for: request)
        }
        guard let http = response as? HTTPURLResponse else {
            throw TaoClientError.invalidResponse
        }
        // docs/protocol.md "Account transfer v2": the transfer routes' own refusals, before the 410
        // below — a rendezvous that expired is not an account that was deleted.
        if let refusal = TaoTransferV2Error.refusal(status: http.statusCode, body: data) {
            throw refusal
        }
        // docs/protocol.md "Deleting an account": 410 only ever means that the account signing (or
        // registering) was deleted, so the models leave it (docs/client.md "Deleting the account").
        // docs/protocol.md "Signed orders": with the signed statement, once there is one.
        if http.statusCode == 410 {
            throw TaoClientError.accountDeleted(TaoDeletionProof.parse(data))
        }
        // docs/protocol.md "Invites": the two fixed refusals of `POST /v1/accounts`.
        if http.statusCode == 403, let refusal = TaoInvite.refusal(inResponseBody: data) {
            throw TaoClientError.invite(refusal)
        }
        // docs/protocol.md "Remote wipe" and "Blocking"; "Calls" for the one ringing call per pair.
        if let error = Self.securityError(status: http.statusCode, body: data) {
            throw error
        }
        if let serverTime = TaoRequestClock.clockSkewServerTime(status: http.statusCode, body: data) {
            clock.adopt(serverTime: serverTime)
            throw TaoClockSkewRefusal(serverTime: serverTime, body: String(decoding: data, as: UTF8.self))
        }
        guard 200..<300 ~= http.statusCode else {
            throw TaoClientError.server(String(decoding: data, as: UTF8.self))
        }
        // `204 No Content` (a `DELETE /v1/delegations/…`) has no body to decode.
        if data.isEmpty, let empty = TaoEmptyResponse() as? T {
            return empty
        }
        let decoded = try JSONDecoder().decode(T.self, from: data)
        // docs/client.md "Key rotation": every chain an answer carries is kept, once it holds.
        (decoded as? TaoCarriesKeyChains)?.registerKeyChains(in: keyChains)
        return decoded
    }

    /// `403 device_wiped` (with `by`), `403 blocked`, `403 account_frozen` (with `account_id`) and
    /// `409 call_already_ringing` as their own errors; nil for any other answer.
    static func securityError(status: Int, body: Data) -> TaoClientError? {
        guard status == 401 || status == 403 || status == 409,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = object["error"] as? String else { return nil }
        switch (status, error) {
        // docs/protocol.md "Signed orders": the chain, the order and its signer when the broker gives them.
        case (401, "key_rotated"):
            return .keyRotated(TaoKeyRotatedRefusal(generation: (object["key_generation"] as? Int) ?? 0,
                                                    keyChain: TaoSignedOrders.decode(object["key_chain"])))
        // docs/protocol.md "Device request keys".
        case (401, "device_key_required"): return .deviceKeyRequired
        case (401, "device_key_unknown"): return .deviceKeyUnknown
        case (409, "device_key_bound"): return .deviceKeyBound
        case (403, "device_wiped"):
            return .deviceWiped(TaoWipeRefusal(by: (object["by"] as? String) ?? "admin",
                                               order: TaoSignedOrders.decode(object["order"]),
                                               signer: TaoSignedOrders.decode(object["signer"])))
        // docs/protocol.md "Signing out".
        case (403, "device_signed_out"): return .deviceSignedOut
        case (409, "last_device"): return .lastDevice
        case (403, "blocked"): return .blocked
        case (403, "account_frozen"): return .accountFrozen((object["account_id"] as? String) ?? "")
        case (409, "call_already_ringing"): return .callAlreadyRinging
        default: return nil
        }
    }

    static func jsonData<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}

/// `400 {"error": "clock_skew", "server_time": N}` (docs/protocol.md "The device's clock").
nonisolated struct TaoClockSkewRefusal: Error {
    var serverTime: Int
    var body: String
}
