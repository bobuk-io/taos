using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using TaoWindows;

/// <summary>
/// docs/client.md "Device request keys" and docs/protocol.md "Envelope v1, read only" (3.7) in this client,
/// against stub brokers: which canon and signer each request goes with, the retries with the other signer (once, never a
/// ping-pong), registering with a certificate v2, the claim and its three outcomes, a stale certificate told apart from a
/// rotation, a device off the network, and the v1 rule at the intake.
/// </summary>
internal static class TaoDeviceKeysTests
{
    internal static async Task RunAsync()
    {
        SigningChoices();
        EnvelopeV1Intake();
        await V3TransportAsync();
        await ClaimAsync();
        await OlderBrokerAsync();
        Console.WriteLine("Device request keys: canon and signer choice, signer retries once, certificate v2 registration, the claim (bound, taken, legacy), stale certificates, a stopped device and envelope v1 at the intake passed.");
    }

    private static void SigningChoices()
    {
        Check(TaoRequestSigning.Choose(signsV3: true, signsV2: true, bound: true, canSignAsDevice: true) == new TaoRequestSigning(3, "device"), "bound with request-v3: v3 by the device");
        Check(TaoRequestSigning.Choose(true, true, bound: false, canSignAsDevice: true) == new TaoRequestSigning(3, "account"), "not bound: v3 by the account");
        Check(TaoRequestSigning.Choose(true, true, bound: true, canSignAsDevice: false) == new TaoRequestSigning(3, "account"), "POST /v1/devices: always the account");
        Check(TaoRequestSigning.Choose(false, true, bound: true, canSignAsDevice: true) == new TaoRequestSigning(2), "request-v2 only: v2");
        Check(TaoRequestSigning.Choose(false, false, bound: true, canSignAsDevice: true) == new TaoRequestSigning(1), "an old broker: v1");
        Check(TaoRequestSigning.Choose(false, false, false, false, forcedSigner: "account") == new TaoRequestSigning(3, "account"), "a forced signer is v3");
        Check(TaoDeviceKeys.AccountSignedRoute("POST", "/v1/devices") && !TaoDeviceKeys.AccountSignedRoute("PUT", "/v1/devices/x/key"), "the account's own route");

        var byDevice = new TaoRequestSigning(3, "device");
        var byAccount = new TaoRequestSigning(3, "account");
        Check(TaoSigningRetries.For(401, "device_key_required", null, byAccount, canSignAsDevice: true) == TaoSigningRetry.Device, "device_key_required: the device signs again");
        Check(TaoSigningRetries.For(401, "device_key_required", null, byAccount, canSignAsDevice: false) is null, "device_key_required without a request key: an error");
        Check(TaoSigningRetries.For(401, "device_key_required", null, byDevice, true) is null, "device_key_required to the device: an error");
        Check(TaoSigningRetries.For(401, "device_key_unknown", null, byDevice, true) == TaoSigningRetry.Account, "device_key_unknown: the account signs again");
        Check(TaoSigningRetries.For(401, "device_key_unknown", null, byAccount, true) is null, "device_key_unknown to the account: an error");
        Check(TaoSigningRetries.For(401, "wrong_host", null, byDevice, true) is null, "wrong_host is never signed again");
        Check(TaoSigningRetries.For(400, "clock_skew", 1_790_000_000, byDevice, true) == TaoSigningRetry.Clock, "clock_skew with the time");
        Check(TaoSigningRetries.For(400, "request_v2_required", null, new TaoRequestSigning(1), true) == TaoSigningRetry.V2, "request_v2_required to v1");
        Check(TaoSigningRetries.For(400, "request_v2_required", null, byAccount, true) is null, "request_v2_required to v3: an error");
        Check(TaoSigningRetries.Budget(TaoSigningRetry.Device) == TaoSigningRetries.Budget(TaoSigningRetry.Account), "the two signer changes share one go");
    }

    private static void EnvelopeV1Intake()
    {
        using var sender = TaoCore.Generate();
        using var recipient = TaoCore.Generate();
        var to = TaoCore.ReadPublicIdentity(recipient);
        var v2 = JsonSerializer.Deserialize<MessageEnvelope>(TaoCore.CreateMessageEnvelopeJson(sender, "win-1", to.AccountId, to.EncryptionPublicKey, "hello"))!;
        Check(v2.Version == "v2" && TaoEnvelopeVerification.V1Problem(v2, fromHistory: false) is null, "a v2 envelope is taken from the inbox");
        var old = v2 with { Version = null, SentAt = 1_700_000_000_000 };
        Check(TaoEnvelopeVerification.V1Problem(old, fromHistory: true) is null, "a v1 envelope from before the flag day is taken from history");
        Check(TaoEnvelopeVerification.V1Problem(old, fromHistory: false) == "a v1 envelope is read from history only", "a v1 envelope from the inbox is refused");
        Check(TaoEnvelopeVerification.V1Problem(old with { SentAt = 1_700_000_000 }, fromHistory: true) is null, "an old client's seconds are scaled");
        Check(TaoEnvelopeVerification.V1Problem(old with { SentAt = 1_794_355_200_000 }, fromHistory: true) == "a v1 envelope sent after the flag day (2026-11-11)",
            "a v1 envelope from the flag day on is refused, even from history");
    }

    /** A bound device signs v3 by its request key; the retries go once with the other signer; a stopped device sends nothing. */
    private static async Task V3TransportAsync()
    {
        using var identity = TaoDeviceKeys.Equip(TaoCore.Generate());
        var own = TaoCore.ReadPublicIdentity(identity);
        var broker = new StubBroker(identity, "win-v3", ["request-v2", "request-v3", "device-keys-v2", "key-rotation"]);
        using var server = new TaoServerClient("https://V3.example.test", identity, "win-v3", broker);
        Check(server.RequestOrigin == "https://v3.example.test", "the origin is normalized");
        Check(!server.IsBound, "nothing is bound before the broker said so");

        await server.RegisterDeviceAsync("Windows PC");
        var info = broker.Requests[0];
        Check(info.Path == "/v1/server-info" && info.Signer is null && info.Signature is null, "the capabilities are learned unsigned before the first signed request");
        var register = broker.Requests[1];
        Check(register is { Path: "/v1/devices", Version: "v3", Signer: "account", Host: "https://v3.example.test" } && register.SignatureVerified,
            "POST /v1/devices goes v3 by the account, for this broker");
        var certificate = JsonNode.Parse(register.Body)!["device_key"]!;
        Check(certificate["version"]!.GetValue<int>() == 2 && TaoCore.VerifyDeviceKeyV2(own.AccountId, "win-v3", certificate.ToJsonString(), own.SigningPublicKey, 0),
            "the registration carries this device's certificate v2");
        Check(server.IsBound, "a registration with a certificate v2 binds the device");

        await server.GetDevicesJsonAsync();
        Check(broker.Requests[^1] is { Version: "v3", Signer: "device", SignatureVerified: true }, "a bound device signs with its request key");

        // 401 device_key_unknown: the broker does not know the binding — forgotten, the account signs again, once.
        broker.Refuse = request => request.Signer == "device" ? (HttpStatusCode.Unauthorized, "device_key_unknown") : null;
        var before = broker.Requests.Count;
        await server.GetDevicesJsonAsync();
        Check(broker.Requests.Count == before + 2 && broker.Requests[^1].Signer == "account" && !server.IsBound, "device_key_unknown: once more by the account, the binding forgotten");

        // 401 device_key_required: bound after all — remembered, the device signs again, once.
        broker.Refuse = request => request.Signer == "account" ? (HttpStatusCode.Unauthorized, "device_key_required") : null;
        before = broker.Requests.Count;
        await server.GetDevicesJsonAsync();
        Check(broker.Requests.Count == before + 2 && broker.Requests[^1].Signer == "device" && server.IsBound, "device_key_required: once more by the device, the binding kept");

        // A file goes the same way over its own connection: refused as the account's, sent once more by the device.
        TaoDeviceBindings.SetBound(server.RequestOrigin, own.AccountId, "win-v3", false);
        before = broker.Requests.Count;
        try { await server.UploadFileAsync(own.AccountId, Encoding.UTF8.GetBytes("file"), raw: true); throw new InvalidOperationException("The stub's empty receipt was taken."); }
        catch (KeyNotFoundException) { /* the stub answers {} instead of a receipt */ }
        Check(broker.Requests.Count == before + 2 && broker.Requests[^2].Signer == "account"
            && broker.Requests[^1] is { Signer: "device", SignatureVerified: true } && broker.Requests[^1].Path.StartsWith("/v1/files/raw/") && server.IsBound,
            "device_key_required to an upload: once more by the device");

        // Never a ping-pong: each signer refused, two tries and an error.
        broker.Refuse = request => request.Signer == "device" ? (HttpStatusCode.Unauthorized, "device_key_unknown") : (HttpStatusCode.Unauthorized, "device_key_required");
        before = broker.Requests.Count;
        try { await server.GetDevicesJsonAsync(); throw new InvalidOperationException("A refused signer was not an error."); }
        catch (HttpRequestException error) when (error.StatusCode == HttpStatusCode.Unauthorized) { }
        Check(broker.Requests.Count == before + 2, "the two signer changes share one retry");

        // wrong_host: no other host is signed for.
        broker.Refuse = _ => (HttpStatusCode.Unauthorized, "wrong_host");
        before = broker.Requests.Count;
        try { await server.GetDevicesJsonAsync(); throw new InvalidOperationException("wrong_host was not an error."); }
        catch (HttpRequestException error) when (TaoBrokerError.Of(error) == "wrong_host") { }
        Check(broker.Requests.Count == before + 1, "wrong_host is not signed again");

        // A 401 key_rotated naming the generation held here: only the certificate is stale; a newer one is a rotation.
        TaoDeviceBindings.SetBound(server.RequestOrigin, own.AccountId, "win-v3", true);
        var stale = 0; var rotated = 0;
        server.CertificateStale += () => stale++;
        server.KeyRotated += _ => rotated++;
        broker.Refuse = _ => (HttpStatusCode.Unauthorized, "key_rotated\",\"key_generation\":0,\"key_chain\":[],\"x\":\"");
        try { await server.GetDevicesJsonAsync(); } catch (HttpRequestException) { }
        Check(stale == 1 && rotated == 0, "key_rotated at the held generation: recertify only");
        broker.Refuse = _ => (HttpStatusCode.Unauthorized, "key_rotated\",\"key_generation\":1,\"key_chain\":[],\"x\":\"");
        try { await server.GetDevicesJsonAsync(); } catch (HttpRequestException) { }
        Check(stale == 1 && rotated == 1, "key_rotated at a newer generation: the package");
        broker.Refuse = null;

        // A device whose id another installation took sends nothing.
        TaoDeviceBindings.Stop(own.AccountId, "win-v3", stopped: true);
        before = broker.Requests.Count;
        try { await server.GetDevicesJsonAsync(); throw new InvalidOperationException("A stopped device sent a request."); }
        catch (TaoDeviceStoppedException) { }
        Check(broker.Requests.Count == before, "nothing went out");
        TaoDeviceBindings.Stop(own.AccountId, "win-v3", stopped: false);
        await server.GetDevicesJsonAsync();

        // POST /v1/devices: 409 "device already exists" is done; 409 device_key_bound is another installation.
        broker.Refuse = request => request.Path == "/v1/devices" && request.Method == "POST" ? (HttpStatusCode.Conflict, "device already exists") : null;
        await server.RegisterDeviceAsync("Windows PC");
        broker.Refuse = request => request.Path == "/v1/devices" && request.Method == "POST" ? (HttpStatusCode.Conflict, "device_key_bound") : null;
        try { await server.RegisterDeviceAsync("Windows PC"); throw new InvalidOperationException("device_key_bound was taken for done."); }
        catch (TaoDeviceKeyBoundException) { }
        broker.Refuse = null;
    }

    /** The claim: bound; bound already (the device signs again); another installation's (taken). */
    private static async Task ClaimAsync()
    {
        using var identity = TaoDeviceKeys.Equip(TaoCore.Generate());
        var own = TaoCore.ReadPublicIdentity(identity);
        var broker = new StubBroker(identity, "win-claim", ["request-v2", "request-v3", "device-keys-v2", "key-rotation"]);
        using var server = new TaoServerClient("https://claim.example.test", identity, "win-claim", broker);
        await server.GetServerInfoAsync();
        Check(await server.ClaimDeviceKeyAsync() == TaoDeviceClaim.Bound, "a claim that goes through binds");
        var claim = broker.Requests[^1];
        Check(claim is { Method: "PUT", Path: "/v1/devices/win-claim/key", Version: "v3", Signer: "account", SignatureVerified: true }
            && TaoCore.VerifyDeviceKeyV2(own.AccountId, "win-claim", JsonNode.Parse(claim.Body)!["device_key"]!.ToJsonString(), own.SigningPublicKey, 0),
            "the claim is the account's PUT with a certificate v2");
        Check(server.IsBound, "the claim is remembered");
        Check(await server.ClaimDeviceKeyAsync() == TaoDeviceClaim.Bound && broker.Requests[^1].Signer == "device", "a bound device recertifies with its request key");

        TaoDeviceBindings.SetBound(server.RequestOrigin, own.AccountId, "win-claim", false);
        broker.Refuse = request => request.Signer == "account" ? (HttpStatusCode.Unauthorized, "device_key_required") : null;
        Check(await server.ClaimDeviceKeyAsync() == TaoDeviceClaim.Bound && broker.Requests[^1].Signer == "device" && server.IsBound,
            "device_key_required to the claim: bound already, the device signs again");

        broker.Refuse = request => request.Signer == "account" ? (HttpStatusCode.Unauthorized, "device_key_required") : (HttpStatusCode.Unauthorized, "invalid signature");
        TaoDeviceBindings.SetBound(server.RequestOrigin, own.AccountId, "win-claim", false);
        Check(await server.ClaimDeviceKeyAsync() == TaoDeviceClaim.Taken, "a claim this device's request key cannot answer: taken");

        broker.Refuse = request => request.Signer == "device" ? (HttpStatusCode.Unauthorized, "device_key_unknown") : null;
        TaoDeviceBindings.SetBound(server.RequestOrigin, own.AccountId, "win-claim", true);
        Check(await server.ClaimDeviceKeyAsync() == TaoDeviceClaim.Bound && broker.Requests[^1].Signer == "account", "device_key_unknown to the claim: the account claims again");
        broker.Refuse = null;
    }

    /** A broker with request-v2 alone gets v2 and the v1 certificate, as before. */
    private static async Task OlderBrokerAsync()
    {
        using var identity = TaoDeviceKeys.Equip(TaoCore.Generate());
        var broker = new StubBroker(identity, "win-old", ["request-v2", "key-rotation"]);
        using var server = new TaoServerClient("https://old.example.test", identity, "win-old", broker);
        await server.RegisterDeviceAsync("Windows PC");
        var register = broker.Requests[^1];
        Check(register is { Version: "v2", Signer: null, Host: null } && JsonNode.Parse(register.Body)!["device_key"] is null, "an older broker: v2, no certificate");
        Check(await server.ClaimDeviceKeyAsync() == TaoDeviceClaim.Legacy, "an older broker gets the v1 certificate");
        var v1 = JsonNode.Parse(broker.Requests[^1].Body)!["device_key"]!;
        Check(v1["public_key"] is not null && v1["version"] is null && broker.Requests[^1].Version == "v2", "the v1 certificate, signed v2");
    }

    internal sealed record Seen(string Method, string Path, string Query, string? Version, string? Signer, string? Host, string? Signature, string Body, bool SignatureVerified);

    /** A broker that answers 200 to what it is asked, checks the signatures against the core, and refuses what Refuse says. */
    private sealed class StubBroker(TaoIdentityHandle identity, string deviceId, string[] capabilities) : HttpMessageHandler
    {
        internal readonly List<Seen> Requests = [];
        internal Func<Seen, (HttpStatusCode Status, string Code)?>? Refuse;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            string? Header(string name) => request.Headers.TryGetValues(name, out var values) ? values.Single() : null;
            var body = request.Content is null ? [] : await request.Content.ReadAsByteArrayAsync(cancellationToken);
            var uri = request.RequestUri!;
            var query = uri.Query.StartsWith('?') ? uri.Query[1..] : uri.Query;
            var version = Header("x-tao-signature-version");
            var signer = Header("x-tao-signer");
            var host = Header("x-tao-host");
            var signature = Header("x-tao-signature");
            var verified = false;
            if (signature is not null)
            {
                var timestamp = long.Parse(Header("x-tao-timestamp")!);
                var nonce = Header("x-tao-nonce")!;
                var expected = version switch
                {
                    "v3" => TaoCore.SignRequestV3(identity, host!, signer!, request.Method.Method, uri.AbsolutePath, query, timestamp, nonce, body, deviceId),
                    "v2" => TaoCore.SignRequestV2(identity, request.Method.Method, uri.AbsolutePath, query, timestamp, nonce, body, deviceId),
                    _ => TaoCore.SignRequest(identity, request.Method.Method, uri.AbsolutePath, timestamp, nonce, body, deviceId),
                };
                verified = expected.Signature == signature && Header("x-tao-device-id") == deviceId;
            }
            var seen = new Seen(request.Method.Method, uri.AbsolutePath, query, version, signer, host, signature, Encoding.UTF8.GetString(body), verified);
            Requests.Add(seen);
            if (uri.AbsolutePath == "/v1/server-info")
                return Answer(HttpStatusCode.OK, JsonSerializer.Serialize(new { capabilities, registration = "invite" }));
            if (Refuse?.Invoke(seen) is { } refusal) return Answer(refusal.Status, "{\"error\":\"" + refusal.Code + "\"}");
            return Answer(HttpStatusCode.OK, uri.AbsolutePath == "/v1/devices" && request.Method == HttpMethod.Get ? "{\"devices\":[]}" : "{}");
        }

        private static HttpResponseMessage Answer(HttpStatusCode status, string json) =>
            new(status) { Content = new StringContent(json, Encoding.UTF8, "application/json") };
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Device request keys: " + message); }
}
