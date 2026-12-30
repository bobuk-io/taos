namespace TaoWindows;

/// <summary>
/// docs/client.md "Device request keys" (docs/protocol.md "Device request keys", "Request canon v3"): each device signs
/// with an Ed25519 request key of its own once the broker holds its certificate v2 ("bound"). The request key lives in the
/// identity (the Credential Vault entry, with the device key; never in a transfer); what is kept here is where it is bound.
/// </summary>
internal static class TaoDeviceKeys
{
    /** The broker takes canon v3. */
    internal const string RequestV3Capability = "request-v3";

    /** The broker takes certificates v2 and binds devices. */
    internal const string DeviceKeysV2Capability = "device-keys-v2";

    /** Canon v3's other two headers: who signed, and for which broker. */
    internal const string SignerHeader = "x-tao-signer";
    internal const string HostHeader = "x-tao-host";

    /** Whether this identity holds both of this device's own keys: its package (device) key and its request key. */
    internal static bool HasOwnKeys(TaoIdentityHandle identity) =>
        TaoCore.ReadPublicIdentity(identity).HasDeviceKey && TaoCore.RequestKey(identity).HasRequestKey;

    /**
     * The identity with this device's own keys — its device key and its request key — made where missing: itself when it
     * has both, otherwise a new handle (the one given is disposed). A new or moved account gets them before it is stored.
     */
    internal static TaoIdentityHandle Equip(TaoIdentityHandle identity)
    {
        if (HasOwnKeys(identity)) return identity;
        try { return TaoCore.WithRequestKey(identity); }
        finally { identity.Dispose(); }
    }

    /** Whether <paramref name="method"/> and <paramref name="path"/> (no query) are POST /v1/devices, which the account's key always signs. */
    internal static bool AccountSignedRoute(string method, string path) => method == "POST" && path == "/v1/devices";
}

/// <summary>
/// How one try of a request is signed (docs/protocol.md "Request canon v3"): its canon (1, 2 or 3) and, for v3, who signs
/// it — this device's request key or the account's key. v1 and v2 are always the account's.
/// </summary>
internal readonly record struct TaoRequestSigning(int Canon, string Signer = TaoCore.RequestSignerAccount)
{
    internal bool ByDevice => Canon == 3 && Signer == TaoCore.RequestSignerDevice;

    /**
     * How a request is signed now: canon v3 where the broker takes it — by the request key once this device is bound (and
     * the route is not POST /v1/devices), by the account's key before that — else v2 where it takes that, else v1. A forced
     * signer (the claim) means canon v3 with that signer.
     */
    internal static TaoRequestSigning Choose(bool signsV3, bool signsV2, bool bound, bool canSignAsDevice, string? forcedSigner = null) =>
        forcedSigner is not null ? new(3, forcedSigner)
        : signsV3 ? new(3, bound && canSignAsDevice ? TaoCore.RequestSignerDevice : TaoCore.RequestSignerAccount)
        : signsV2 ? new(2)
        : new(1);
}

/// <summary>Why a refused request is signed again and sent once more.</summary>
internal enum TaoSigningRetry
{
    /** 400 clock_skew with the broker's time: the clock is corrected. */
    Clock,
    /** 400 request_v2_required to one signed v1. */
    V2,
    /** 401 device_key_required: the device is bound after all — signed again by its request key. */
    Device,
    /** 401 device_key_unknown: the broker does not know the binding — signed again by the account. */
    Account,
}

internal static class TaoSigningRetries
{
    /**
     * Whether a refused request goes once more (docs/client.md "Device request keys", docs/protocol.md "The device's clock",
     * "Request canon v2"): each kind at most once per request, and the two signer changes share one go, so they never
     * ping-pong. Anything else, or the second try's answer, is an ordinary error.
     */
    internal static TaoSigningRetry? For(int status, string? code, long? serverTime, TaoRequestSigning signing, bool canSignAsDevice) => (status, code) switch
    {
        (400, "clock_skew") when serverTime is not null => TaoSigningRetry.Clock,
        (400, "request_v2_required") when signing.Canon < 2 => TaoSigningRetry.V2,
        (401, "device_key_required") when !signing.ByDevice && canSignAsDevice => TaoSigningRetry.Device,
        (401, "device_key_unknown") when signing.ByDevice => TaoSigningRetry.Account,
        _ => null,
    };

    /** The budget a retry draws on: one go per kind, the two signer changes sharing one. */
    internal static string Budget(TaoSigningRetry retry) => retry is TaoSigningRetry.Device or TaoSigningRetry.Account ? "signer" : retry.ToString();
}

/// <summary>What the start-up claim of PUT /v1/devices/{own}/key came to (docs/client.md "Device request keys").</summary>
internal enum TaoDeviceClaim
{
    /** The broker holds this device's certificate v2: its requests are signed with the request key. */
    Bound,
    /** A broker without device-keys-v2 (or an identity without a request key): the v1 certificate went, as before. */
    Legacy,
    /** Another installation bound this device's id first: the device stops and asks. */
    Taken,
}

/// <summary>POST /v1/devices answered 409 device_key_bound: another installation holds this device's id.</summary>
internal sealed class TaoDeviceKeyBoundException() : InvalidOperationException(TaoText.Get("device_id_taken"));

/// <summary>A signed request of a device that is off the network (its id taken by another installation): never sent.</summary>
internal sealed class TaoDeviceStoppedException() : InvalidOperationException(TaoText.Get("device_id_offline"));

/// <summary>
/// Where this installation's request key is bound — per server origin, account and device id — and whether a device's id
/// was taken by another installation. Kept in LocalSettings (the identity store attaches them; a wipe clears them with the
/// rest) and in memory for this process; with no store attached (tests) in memory only. A cached entry outliving a wipe or
/// a deletion never matches again: the device id is new after a wipe, and a deleted account does not come back.
/// </summary>
internal static class TaoDeviceBindings
{
    private const string BoundPrefix = "device-key-bound:";
    private const string TakenPrefix = "device-key-taken:";
    private static readonly object Gate = new();
    private static readonly Dictionary<string, HashSet<string>> Cache = new(StringComparer.Ordinal);
    private static readonly HashSet<string> Stopped = new(StringComparer.Ordinal);
    private static TaoSettingValues? _store;
    /** docs/client.md "Account spaces": an account's bindings lie with its space's settings; one not named here uses <see cref="Store"/>. */
    private static readonly Dictionary<string, TaoSettingValues> Spaces = new(StringComparer.Ordinal);

    internal static void Attach(string accountId, TaoSettingValues settings)
    {
        lock (Gate)
        {
            if (Spaces.TryGetValue(accountId, out var known) && ReferenceEquals(known, settings)) return;
            Spaces[accountId] = settings;
            Cache.Remove(accountId);
        }
    }

    /** The account left this PC: nothing is written back to its settings. */
    internal static void Detach(string accountId)
    {
        lock (Gate) { Spaces.Remove(accountId); Cache.Remove(accountId); }
    }

    private static TaoSettingValues? StoreOf(string accountId) => Spaces.GetValueOrDefault(accountId) ?? _store;

    internal static TaoSettingValues? Store
    {
        get { lock (Gate) return _store; }
        set { lock (Gate) { _store = value; Cache.Clear(); } }
    }

    private static string Entry(string origin, string deviceId) => origin + " " + deviceId;

    private static HashSet<string> Loaded(string accountId)
    {
        if (Cache.TryGetValue(accountId, out var entries)) return entries;
        entries = new HashSet<string>(StringComparer.Ordinal);
        try
        {
            if (StoreOf(accountId)?[BoundPrefix + accountId] is string stored)
                entries.UnionWith(stored.Split('\n', StringSplitOptions.RemoveEmptyEntries));
        }
        catch (Exception) { /* Unreadable settings: nothing is known bound, and the claim finds out again. */ }
        Cache[accountId] = entries;
        return entries;
    }

    internal static bool IsBound(string origin, string accountId, string deviceId)
    {
        lock (Gate) return Loaded(accountId).Contains(Entry(origin, deviceId));
    }

    /** Remembers (or forgets) the binding; a change goes to the settings at once. */
    internal static void SetBound(string origin, string accountId, string deviceId, bool bound)
    {
        lock (Gate)
        {
            var entries = Loaded(accountId);
            var changed = bound ? entries.Add(Entry(origin, deviceId)) : entries.Remove(Entry(origin, deviceId));
            if (!changed || StoreOf(accountId) is not { } store) return;
            try
            {
                if (entries.Count == 0) store.Remove(BoundPrefix + accountId);
                else store[BoundPrefix + accountId] = string.Join('\n', entries.Order(StringComparer.Ordinal));
            }
            catch (Exception) { /* Kept in memory; the next start's claim binds it again. */ }
        }
    }

    /** Since when (Unix ms) another installation holds this account's device id here, as kept across launches; null when not. */
    internal static long? Taken(string accountId)
    {
        lock (Gate)
        {
            try { return StoreOf(accountId)?[TakenPrefix + accountId] switch { long at => at, double at => (long)at, string text when long.TryParse(text, out var at) => at, _ => null }; }
            catch (Exception) { return null; }
        }
    }

    internal static void SetTaken(string accountId, long? at)
    {
        lock (Gate)
        {
            if (StoreOf(accountId) is not { } store) return;
            if (at is { } value) store[TakenPrefix + accountId] = value;
            else store.Remove(TakenPrefix + accountId);
        }
    }

    /** A device off the network: every signed request of it fails before it is sent. */
    internal static void Stop(string accountId, string deviceId, bool stopped)
    {
        lock (Gate)
        {
            if (stopped) Stopped.Add(accountId + " " + deviceId);
            else Stopped.Remove(accountId + " " + deviceId);
        }
    }

    internal static bool IsStopped(string accountId, string deviceId)
    {
        lock (Gate) return Stopped.Contains(accountId + " " + deviceId);
    }
}
