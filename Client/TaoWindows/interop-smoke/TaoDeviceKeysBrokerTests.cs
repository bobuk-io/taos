using System.Net;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using TaoWindows;

/// <summary>
/// docs/client.md "Device request keys" against a real broker, when TAO_GROUP_E2E_URL names one (scripts/windows-broker-e2e.sh):
/// a Windows device registers with a certificate v2 and is bound; its requests go v3 by its request key and are taken; the
/// account's key signing in its name (v3 or v2) is refused with device_key_required, a request for another host with
/// wrong_host; a second device claims its id, a third installation with the same id is taken (claim and registration);
/// the bound device reissues the keys and goes on, and its sibling takes its package and recertifies. Skipped otherwise.
/// </summary>
internal static class TaoDeviceKeysBrokerTests
{
    internal static async Task RunAsync()
    {
        var url = Environment.GetEnvironmentVariable("TAO_GROUP_E2E_URL");
        if (string.IsNullOrEmpty(url))
        {
            Console.WriteLine("Device request keys against a real broker: skipped (TAO_GROUP_E2E_URL is not set).");
            return;
        }
        var invite = Environment.GetEnvironmentVariable("TAO_GROUP_E2E_INVITE");
        // The account, as its keys are stored without this device's own keys: each installation adds its own.
        string bareExport;
        using (var generated = TaoCore.Generate()) bareExport = TaoCore.ExportRaw(generated);
        TaoIdentityHandle Installation() => TaoDeviceKeys.Equip(TaoCore.ImportRaw(bareExport));

        using var pc = Installation();
        var own = TaoCore.ReadPublicIdentity(pc);
        var watch = new Recorder();
        using var pcServer = new TaoServerClient(url, pc, "dk-pc", watch);
        var info = await pcServer.GetServerInfoAsync();
        Check(info.Capabilities.Contains(TaoDeviceKeys.DeviceKeysV2Capability) && info.Capabilities.Contains(TaoDeviceKeys.RequestV3Capability),
            "the broker lists device-keys-v2 and request-v3");
        await pcServer.RegisterAccountAsync("Device Keys", invite);
        await pcServer.RegisterDeviceAsync("Windows PC");
        Check(pcServer.IsBound, "a device registered with a certificate v2 is bound");
        Check(watch.Last is { Version: "v3", Signer: "account" } && watch.LastStatus == HttpStatusCode.OK, "POST /v1/devices goes v3 by the account");

        var devices = JsonNode.Parse(await pcServer.GetDevicesJsonAsync())!["devices"]!.AsArray();
        Check(watch.Last is { Version: "v3", Signer: "device" } && watch.LastStatus == HttpStatusCode.OK, "the bound device's v3 request by its request key is taken");
        var listed = devices.Single(device => device!["device_id"]!.GetValue<string>() == "dk-pc")!["device_key"]!;
        Check(listed["version"]!.GetValue<int>() == 2 && TaoCore.VerifyDeviceKeyV2(own.AccountId, "dk-pc", listed.ToJsonString(), own.SigningPublicKey, 0),
            "the broker holds this device's certificate v2");
        await pcServer.GetRosterAsync();
        Check(watch.Last.Signer == "device" && watch.LastStatus == HttpStatusCode.OK, "the roster, by the request key");
        // The live handshake and the file routes sign the same way.
        using (var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(20)))
        using (var socket = await pcServer.OpenLiveSocketAsync(timeout.Token))
            Check(socket.State == System.Net.WebSockets.WebSocketState.Open, "the live handshake by the request key is taken");
        var bytes = RandomNumberGenerator.GetBytes(2048);
        var blob = await pcServer.UploadFileAsync(own.AccountId, bytes, raw: true);
        Check(watch.Last is { Version: "v3", Signer: "device" }, "a file upload by the request key");
        Check(TaoBlobCrypto.Decrypt(blob, await pcServer.FetchFileAsync(blob)).SequenceEqual(bytes) && watch.Last.Signer == "device",
            "a file download by the request key");

        // The account's key in the bound device's name: refused, whichever canon.
        var origin = pcServer.RequestOrigin;
        Check(await RawAsync(url, pc, origin, "account", "dk-pc", version: "v3") == (HttpStatusCode.Unauthorized, "device_key_required"),
            "v3 by the account for a bound device: device_key_required");
        Check(await RawAsync(url, pc, origin, "account", "dk-pc", version: "v2") == (HttpStatusCode.Unauthorized, "device_key_required"),
            "v2 for a bound device: device_key_required");
        Check((await RawAsync(url, pc, "https://elsewhere.example.org", "device", "dk-pc", version: "v3")).Code == "wrong_host",
            "a request signed for another host: wrong_host");
        Check(await RawAsync(url, pc, origin, "device", "dk-pc", version: "v3") == (HttpStatusCode.OK, null), "the same request by the request key is taken");

        // A second device of the account registers without a certificate (an older build), then claims its id at start.
        using var older = TaoCore.ImportRaw(bareExport);
        using (var olderServer = new TaoServerClient(url, older, "dk-laptop"))
        {
            await olderServer.RegisterDeviceAsync("Old laptop");
            Check(!olderServer.IsBound, "a device without a request key registers unbound");
        }
        using var laptop = Installation();
        var laptopServer = new TaoServerClient(url, laptop, "dk-laptop");
        Check(await laptopServer.ClaimDeviceKeyAsync() == TaoDeviceClaim.Bound && laptopServer.IsBound, "the updated device claims its id");
        await laptopServer.GetRosterAsync();

        // A third installation with the laptop's id: its claim is taken, and so is its registration.
        using var intruder = Installation();
        TaoDeviceBindings.SetBound(origin, own.AccountId, "dk-laptop", false);
        using (var intruderServer = new TaoServerClient(url, intruder, "dk-laptop"))
        {
            Check(await intruderServer.ClaimDeviceKeyAsync() == TaoDeviceClaim.Taken, "another installation's claim of a bound id is taken");
            try { await intruderServer.RegisterDeviceAsync("Intruder"); throw new InvalidOperationException("A bound id registered again."); }
            catch (TaoDeviceKeyBoundException) { }
            // Move to a New ID: a new id with its own certificate.
            using var moved = new TaoServerClient(url, intruder, "dk-moved");
            await moved.RegisterNewDeviceAsync("Moved");
            Check(moved.IsBound, "a new id registers bound");
            await moved.GetRosterAsync();
        }
        TaoDeviceBindings.SetBound(origin, own.AccountId, "dk-laptop", true);

        // The PC reissues the keys: its certificate under the new keys goes with them, and it goes on by its request key.
        var (rotated, body, leftOut) = TaoCore.Rotate(pc, await pcServer.GetDevicesJsonAsync(), "dk-pc");
        using (rotated)
        {
            Check(JsonNode.Parse(body)!["device_key"] is not null, "the rotation carries this device's certificate v2");
            Check(!leftOut.Contains("dk-laptop"), "the claimed sibling gets a package");
            Check(await pcServer.RotateKeysAsync(body), "the broker takes the rotation");
            using var after = new TaoServerClient(url, rotated, "dk-pc");
            await after.GetRosterAsync();

            // The laptop is told key_rotated (its certificate is at generation 0), takes its package, and recertifies.
            var told = 0;
            laptopServer.KeyRotated += _ => told++;
            try { await laptopServer.GetRosterAsync(); throw new InvalidOperationException("A stale certificate was taken."); }
            catch (HttpRequestException error) when (error.StatusCode == HttpStatusCode.Unauthorized) { }
            Check(told == 1, "a stale certificate at an older generation is a rotation");
            var package = await laptopServer.GetKeyPackageJsonAsync() ?? throw new InvalidOperationException("The laptop has no package.");
            using var installed = TaoCore.InstallKeyPackage(laptop, package, "dk-laptop");
            using var renewed = new TaoServerClient(url, installed, "dk-laptop");
            Check(await renewed.ClaimDeviceKeyAsync() == TaoDeviceClaim.Bound, "the laptop recertifies under the new generation");
            await renewed.GetRosterAsync();
        }
        laptopServer.Dispose();
        Console.WriteLine("Device request keys against a real broker: certificate v2 registration and binding, v3 by the request key, device_key_required and wrong_host, the claim, a taken id, Move to a New ID, rotation and recertifying passed.");
    }

    /** GET /v1/devices signed by hand: the canon, the signer and the host as given; the status and the broker's error code. */
    private static async Task<(HttpStatusCode Status, string? Code)> RawAsync(string url, TaoIdentityHandle identity, string host, string signer, string deviceId, string version)
    {
        var nonce = TaoCore.EncodeBase64Url(RandomNumberGenerator.GetBytes(18));
        var now = TaoClock.NowSeconds();
        var signed = version == "v3"
            ? TaoCore.SignRequestV3(identity, host, signer, "GET", "/v1/devices", "", now, nonce, [], deviceId)
            : TaoCore.SignRequestV2(identity, "GET", "/v1/devices", "", now, nonce, [], deviceId);
        using var request = new HttpRequestMessage(HttpMethod.Get, new Uri(new Uri(url.TrimEnd('/') + "/"), "v1/devices"));
        request.Headers.TryAddWithoutValidation("x-tao-account-id", signed.AccountId);
        request.Headers.TryAddWithoutValidation("x-tao-device-id", signed.DeviceId);
        request.Headers.TryAddWithoutValidation("x-tao-timestamp", signed.Timestamp.ToString());
        request.Headers.TryAddWithoutValidation("x-tao-nonce", signed.Nonce);
        request.Headers.TryAddWithoutValidation("x-tao-signature", signed.Signature);
        request.Headers.TryAddWithoutValidation("x-tao-signature-version", version);
        if (version == "v3")
        {
            request.Headers.TryAddWithoutValidation("x-tao-signer", signer);
            request.Headers.TryAddWithoutValidation("x-tao-host", host);
        }
        using var client = new HttpClient();
        using var response = await client.SendAsync(request);
        var code = TaoBrokerError.Read(await response.Content.ReadAsByteArrayAsync())?.Code;
        return (response.StatusCode, response.IsSuccessStatusCode ? null : code);
    }

    internal sealed record Signed(string? Version, string? Signer);

    /** Watches what goes out: the canon and signer of the last signed request, and its answer. */
    private sealed class Recorder() : DelegatingHandler(new HttpClientHandler { AllowAutoRedirect = false })
    {
        internal Signed Last = new(null, null);
        internal HttpStatusCode LastStatus;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            string? Header(string name) => request.Headers.TryGetValues(name, out var values) ? values.Single() : null;
            var response = await base.SendAsync(request, cancellationToken);
            if (Header("x-tao-signature") is not null)
            {
                Last = new(Header("x-tao-signature-version"), Header("x-tao-signer"));
                LastStatus = response.StatusCode;
            }
            return response;
        }
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Device request keys against a real broker: " + message); }
}
