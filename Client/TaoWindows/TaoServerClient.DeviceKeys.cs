using System.Collections.Concurrent;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace TaoWindows;

/**
 * docs/client.md "Device request keys" in the server client: which canon and signer a request goes with, the claim of
 * this device's id (PUT /v1/devices/{own}/key with a certificate v2), POST /v1/devices with one, and recertifying after
 * a rotation. Which canons a broker takes is known per origin for the whole process, by every client of it.
 */
internal sealed partial class TaoServerClient
{
    private static readonly ConcurrentDictionary<string, bool> RequestV3Servers = new(StringComparer.OrdinalIgnoreCase);
    private static readonly ConcurrentDictionary<string, bool> DeviceKeysV2Servers = new(StringComparer.OrdinalIgnoreCase);
    /** The origins whose server-info was read in this process. */
    private static readonly ConcurrentDictionary<string, bool> CapabilitiesKnown = new(StringComparer.OrdinalIgnoreCase);

    private string? _requestOrigin;
    private string? _accountId;
    private bool? _hasRequestKey;

    /**
     * The certificate is stale and nothing else: a 401 key_rotated naming the generation this PC already holds (it took
     * the keys and did not recertify). It recertifies and fetches nothing (docs/client.md "Device request keys").
     */
    internal event Action? CertificateStale;

    /** The broker lists request-v3, as its last server-info said (or a 401 device_key_required showed). */
    internal bool SignsV3 => RequestV3Servers.TryGetValue(OriginKey, out var enabled) && enabled;

    /** The broker lists device-keys-v2, as its last server-info said. */
    internal bool SupportsDeviceKeysV2 => DeviceKeysV2Servers.TryGetValue(OriginKey, out var enabled) && enabled;

    /** The host: line of canon v3: this broker's origin (scheme and host lowercase, no default port). */
    internal string RequestOrigin => _requestOrigin ??= TaoCore.RequestOrigin(_baseUri.ToString()) ?? OriginKey.ToLowerInvariant();

    private string AccountIdOfIdentity => _accountId ??= TaoCore.ReadPublicIdentity(_identity).AccountId;

    private bool HasRequestKey => _hasRequestKey ??= TaoCore.RequestKey(_identity).HasRequestKey;

    /** This device's request key is bound at this broker, as far as this installation knows. */
    internal bool IsBound => TaoDeviceBindings.IsBound(RequestOrigin, AccountIdOfIdentity, _deviceId);

    private void SetBound(bool bound) => TaoDeviceBindings.SetBound(RequestOrigin, AccountIdOfIdentity, _deviceId, bound);

    /** What a server-info answer says about the canons and certificates this broker takes. */
    private void NoteCapabilities(IReadOnlySet<string> capabilities)
    {
        RequestV2Servers[OriginKey] = capabilities.Contains(RequestV2Capability);
        RequestV3Servers[OriginKey] = capabilities.Contains(TaoDeviceKeys.RequestV3Capability);
        DeviceKeysV2Servers[OriginKey] = capabilities.Contains(TaoDeviceKeys.DeviceKeysV2Capability);
        CapabilitiesKnown[OriginKey] = true;
    }

    private bool CanSignAsDevice(string method, string path) => !TaoDeviceKeys.AccountSignedRoute(method, path) && HasRequestKey;

    /** How a request to <paramref name="path"/> is signed now; <paramref name="forcedSigner"/> (the claim) means canon v3 by that signer. */
    internal TaoRequestSigning SigningFor(string method, string path, string? forcedSigner = null) =>
        TaoRequestSigning.Choose(SignsV3, SignsV2, SignsV3 && IsBound, CanSignAsDevice(method, path), forcedSigner);

    /** What a retry needs done before the request is signed again. */
    private void Prepare(TaoSigningRetry retry, long? serverTime)
    {
        switch (retry)
        {
            case TaoSigningRetry.Clock: Facts.Clock.Adopt(serverTime!.Value, persist: PersistClockOffset); break;
            case TaoSigningRetry.V2: RequestV2Servers[OriginKey] = true; break;
            // A broker that says so takes canon v3, whatever this device read of its capabilities.
            case TaoSigningRetry.Device: SetBound(true); RequestV3Servers[OriginKey] = true; break;
            case TaoSigningRetry.Account: SetBound(false); break;
        }
    }

    /**
     * The capabilities before this device's first signed request: the unsigned server-info, when no answer of this broker
     * was read yet in this process — so a new device registers with a certificate v2 where the broker takes one. One that
     * cannot say is asked again later.
     */
    private async Task LearnCapabilitiesAsync(CancellationToken cancellationToken)
    {
        if (CapabilitiesKnown.ContainsKey(OriginKey)) return;
        try { await GetServerInfoAsync(cancellationToken); }
        catch (Exception error) when (error is HttpRequestException or TaskCanceledException or JsonException or InvalidDataException) { }
    }

    /** This device's certificate v2 under the identity's keys, issued now. */
    private JsonNode DeviceKeyV2() => JsonNode.Parse(TaoCore.DeviceKeyV2Json(_identity, _deviceId, Facts.Clock.NowMillis()))!;

    /**
     * Registers this device; one registered already (another launch) is fine. With device-keys-v2 its certificate v2 goes
     * with it, signed by the account's key, and a new device is bound from the answer; 409 device_key_bound — another
     * installation bound this id first — is <see cref="TaoDeviceKeyBoundException"/>.
     */
    internal async Task RegisterDeviceAsync(string label, CancellationToken cancellationToken = default)
    {
        try { await RegisterNewDeviceAsync(label, cancellationToken); }
        catch (HttpRequestException error) when (error.StatusCode == System.Net.HttpStatusCode.Conflict)
        {
            if (TaoBrokerError.Of(error) == "device_key_bound") throw new TaoDeviceKeyBoundException();
        }
    }

    /** POST /v1/devices for this device id, every refusal an error — Move to a New ID: with device-keys-v2 its certificate v2 binds it. */
    internal async Task RegisterNewDeviceAsync(string label, CancellationToken cancellationToken = default)
    {
        await LearnCapabilitiesAsync(cancellationToken);
        var withKey = SupportsDeviceKeysV2 && HasRequestKey;
        var body = new JsonObject { ["device_id"] = _deviceId, ["label"] = label };
        if (withKey) body["device_key"] = DeviceKeyV2();
        using var response = await SendAsync(HttpMethod.Post, "/v1/devices", System.Text.Encoding.UTF8.GetBytes(body.ToJsonString()), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        if (withKey) SetBound(true);
    }

    /**
     * docs/client.md "Device request keys", at every start and after taking a package: the claim. With device-keys-v2 this
     * device's certificate v2 (at the identity's generation) goes in PUT /v1/devices/{own}/key — signed by the request key
     * once bound, by the account's key before (the claim) — and 200 binds it; 401 device_key_required means it is bound: the
     * request key signs again, and a refusal of that (401 invalid signature) means another installation bound this id
     * first (<see cref="TaoDeviceClaim.Taken"/>). 401 device_key_unknown to the request key: the broker does not know the
     * binding — forgotten, and the account claims again. Without device-keys-v2: the v1 certificate, as before.
     */
    internal async Task<TaoDeviceClaim> ClaimDeviceKeyAsync(CancellationToken cancellationToken = default)
    {
        if (!SupportsDeviceKeysV2 || !HasRequestKey)
        {
            await RegisterDeviceKeyAsync(cancellationToken);
            return TaoDeviceClaim.Legacy;
        }
        var path = $"/v1/devices/{Uri.EscapeDataString(_deviceId)}/key";
        var signer = IsBound && SignsV3 ? TaoCore.RequestSignerDevice : TaoCore.RequestSignerAccount;
        for (var again = true; ; again = false)
        {
            var body = System.Text.Encoding.UTF8.GetBytes(new JsonObject { ["device_key"] = DeviceKeyV2() }.ToJsonString());
            using var response = await SendAsync(HttpMethod.Put, path, body, cancellationToken, signer: signer);
            if (response.IsSuccessStatusCode)
            {
                SetBound(true);
                return TaoDeviceClaim.Bound;
            }
            var refusal = response.StatusCode == System.Net.HttpStatusCode.Unauthorized ? await RefusalAsync(response, cancellationToken) : null;
            if (again && signer == TaoCore.RequestSignerAccount && refusal?.Code == "device_key_required")
            {
                SetBound(true); RequestV3Servers[OriginKey] = true; signer = TaoCore.RequestSignerDevice;
                continue;
            }
            if (again && signer == TaoCore.RequestSignerDevice && refusal?.Code == "device_key_unknown")
            {
                SetBound(false); signer = TaoCore.RequestSignerAccount;
                continue;
            }
            // The broker holds a request key for this id, and it is not this device's.
            if (signer == TaoCore.RequestSignerDevice && refusal?.Code == "invalid signature") return TaoDeviceClaim.Taken;
            await EnsureSuccessAsync(response, cancellationToken);
        }
    }

    private static async Task<TaoBrokerError?> RefusalAsync(HttpResponseMessage response, CancellationToken cancellationToken)
    {
        // Read once, within the limit (more is InvalidDataException), and put back for the caller.
        var bytes = await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken);
        var read = new ByteArrayContent(bytes);
        read.Headers.ContentType = response.Content.Headers.ContentType;
        response.Content.Dispose();
        response.Content = read;
        return TaoBrokerError.Read(bytes);
    }

    /**
     * A 401 key_rotated whose key_generation is the one this PC holds, from a broker that binds devices: only the
     * certificate is stale (the keys were taken, the recertifying did not go through). Nothing is fetched for it.
     */
    private bool StaleCertificateOnly(ReadOnlySpan<byte> body)
    {
        if (!SupportsDeviceKeysV2 || !HasRequestKey) return false;
        try
        {
            var reader = new Utf8JsonReader(body);
            using var json = JsonDocument.ParseValue(ref reader);
            return json.RootElement.TryGetProperty("key_generation", out var generation) && generation.TryGetUInt32(out var named)
                && named == TaoCore.ReadPublicIdentity(_identity).KeyGeneration;
        }
        catch (JsonException) { return false; }
    }

    /** A 401 key_rotated: only a stale certificate, or keys reissued elsewhere (the package to take). */
    private void NoteKeyRotated(byte[] body)
    {
        if (StaleCertificateOnly(body)) CertificateStale?.Invoke();
        // docs/client.md "Signed orders": the chain in the refusal is what proves the reissue (TaoSignedOrders).
        else KeyRotated?.Invoke(TaoSignedOrders.Read(body).KeyChainJson);
    }

    /** The signature headers of canon v3: x-tao-signature-version, x-tao-signer and x-tao-host. */
    private void AddCanonHeaders(HttpRequestMessage request, TaoRequestSigning signing)
    {
        switch (signing.Canon)
        {
            case 2:
                request.Headers.TryAddWithoutValidation(SignatureVersionHeader, "v2");
                break;
            case 3:
                request.Headers.TryAddWithoutValidation(SignatureVersionHeader, "v3");
                request.Headers.TryAddWithoutValidation(TaoDeviceKeys.SignerHeader, signing.Signer);
                request.Headers.TryAddWithoutValidation(TaoDeviceKeys.HostHeader, RequestOrigin);
                break;
        }
    }
}
