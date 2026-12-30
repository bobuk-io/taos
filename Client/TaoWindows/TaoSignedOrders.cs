using System.Text.Json;
using System.Text.Json.Nodes;

namespace TaoWindows;

/**
 * docs/client.md "Signed orders" (docs/protocol.md "Signed orders (schema 43)") and "Key rotation" (Left out) on Windows.
 * The broker's word alone erases nothing here: a wipe is followed only with a wipe order, and a deleted account left only
 * with a deletion statement, signed by this account or by the server admin this PC pinned (the core checks them,
 * <see cref="TaoCore.WipeOrderProblem"/>). A device left out of a key reissue does not erase itself either. Anything unconfirmed stops the account here — no request leaves, nothing is erased — and asks the person
 * (docs/client-ui.md §4.22.8, §4.22.13). Nothing here touches the UI, so the interop tests read it as it is.
 */
internal static class TaoSignedOrders
{
    internal const string Capability = "signed-orders";
    internal const string ByAccount = "account";
    internal const string ByAdmin = "admin";
    /** A key_rotated without proof is said at most this often. */
    internal static readonly TimeSpan UnprovenNoteInterval = TimeSpan.FromMinutes(1);
    /** While an order waits unconfirmed, the broker is asked again this often (and at launch). */
    internal static readonly TimeSpan RecheckInterval = TimeSpan.FromDays(1);

    private const string FlagPrefix = "account-stopped:";

    // ---- the flag kept while the account stands stopped (next to the frozen flag) ----

    internal static TaoStopNotice? ReadFlag(TaoSettingValues settings, string accountId) =>
        settings[FlagPrefix + accountId] is string json ? TaoStopNotice.Decode(json) : null;

    internal static void WriteFlag(TaoSettingValues settings, string accountId, TaoStopNotice notice) =>
        settings[FlagPrefix + accountId] = notice.Encode();

    internal static void ClearFlag(TaoSettingValues settings, string accountId) => settings.Remove(FlagPrefix + accountId);

    // ---- what the device checks ----

    /**
     * This device's own chain up to its generation, as the checks take it: the records of <paramref name="chainJson"/> up
     * to <paramref name="generation"/> when the one at that generation is the key this device holds; <c>[]</c> otherwise —
     * the checks then ask only that a newer chain goes on from that key.
     */
    internal static string OwnHeldChain(string? chainJson, uint generation, string signingKey)
    {
        if (generation == 0 || string.IsNullOrEmpty(chainJson)) return "[]";
        try
        {
            if (JsonNode.Parse(chainJson) is not JsonArray chain) return "[]";
            var held = new JsonArray();
            foreach (var record in chain)
            {
                if (record is not JsonObject item) return "[]";
                if ((item["generation"]?.GetValue<long>() ?? 0) > generation) break;
                held.Add(item.DeepClone());
            }
            if (held.Count == 0 || held[^1] is not JsonObject last) return "[]";
            return (last["generation"]?.GetValue<long>() ?? -1) == generation && last["signing_public_key"]?.GetValue<string>() == signingKey
                ? held.ToJsonString() : "[]";
        }
        catch (Exception error) when (error is JsonException or InvalidOperationException or FormatException) { return "[]"; }
    }

    /** The holder of docs/protocol.md "Signed orders", "What the device checks". */
    internal static string HolderJson(string accountId, string deviceId, string signingKey, uint generation, string? ownChainJson,
        string? pinnedAdmin, string? adminChainJson)
    {
        JsonNode adminChain;
        try { adminChain = string.IsNullOrEmpty(adminChainJson) ? new JsonArray() : JsonNode.Parse(adminChainJson) as JsonArray ?? new JsonArray(); }
        catch (JsonException) { adminChain = new JsonArray(); }
        return new JsonObject
        {
            ["account_id"] = accountId, ["device_id"] = deviceId, ["signing_public_key"] = signingKey, ["key_generation"] = generation,
            ["held_chain"] = JsonNode.Parse(OwnHeldChain(ownChainJson, generation, signingKey)),
            ["pinned_admin"] = string.IsNullOrEmpty(pinnedAdmin) ? null : pinnedAdmin,
            ["admin_held_chain"] = adminChain,
        }.ToJsonString();
    }

    /** One check: why the order (with its signer) does not hold for the holder, or null when it does. */
    internal delegate string? Check(string orderJson, string? signerJson, string holderJson);

    /**
     * A signed order that passes the check is followed with its own <c>ordered_by</c>; anything else — no order, one that
     * fails, one the core cannot read — waits for the person, with the <c>by</c> the broker named.
     */
    internal static TaoOrderVerdict WipeVerdict(TaoWipeSignal signal, string holderJson, Check? check = null)
    {
        if (signal.OrderJson is not { } order) return new(false, signal.By);
        string? problem;
        try { problem = (check ?? new Check(TaoCore.WipeOrderProblem))(order, signal.SignerJson, holderJson); }
        catch (Exception error) when (error is InvalidOperationException or JsonException or DllNotFoundException or EntryPointNotFoundException)
        { problem = "the order could not be checked"; }
        if (problem is not null) return new(false, signal.By);
        string? orderedBy = null;
        try { orderedBy = JsonNode.Parse(order)?["ordered_by"]?.GetValue<string>(); } catch (Exception) { }
        return new(true, orderedBy == ByAccount ? ByAccount : ByAdmin);
    }

    /** Whether the deletion is signed as docs/protocol.md "Signed orders" asks, so the account leaves this device. */
    internal static bool DeletionFollows(TaoDeletionSignal signal, string holderJson, Check? check = null)
    {
        if (signal.StatementJson is not { } statement) return false;
        try { return (check ?? new Check(TaoCore.DeletionStatementProblem))(statement, signal.SignerJson, holderJson) is null; }
        catch (Exception error) when (error is InvalidOperationException or JsonException or DllNotFoundException or EntryPointNotFoundException) { return false; }
    }

    /** Who an unconfirmed deletion names: the statement's deleted_by when it says account or admin. */
    internal static string? DeletedBy(TaoDeletionSignal signal)
    {
        try
        {
            var by = signal.StatementJson is null ? null : JsonNode.Parse(signal.StatementJson)?["deleted_by"]?.GetValue<string>();
            return by is ByAccount or ByAdmin ? by : null;
        }
        catch (Exception) { return null; }
    }

    /**
     * A 401 key_rotated: on a broker that gives proof (it lists signed-orders, or the answer carries a chain) the package is
     * taken only when the chain proves a rotation past the keys this device holds; on an older broker, as before.
     */
    internal static bool TakesKeyRotation(bool proofRequired, string accountId, string signingKey, uint generation, string? ownChainJson,
        string? keyChainJson)
    {
        if (!proofRequired && string.IsNullOrEmpty(keyChainJson)) return true;
        if (string.IsNullOrEmpty(keyChainJson) || keyChainJson == "[]") return false;
        try { return TaoCore.KeyRotatedProven(accountId, signingKey, generation, OwnHeldChain(ownChainJson, generation, signingKey), keyChainJson); }
        catch (Exception error) when (error is InvalidOperationException or JsonException or DllNotFoundException or EntryPointNotFoundException) { return false; }
    }

    /** What a failed GET /v1/devices/{own}/key-package means: left out (404, another key_rotated, a package the core refuses), or nothing yet. */
    internal static bool LeftOut(Exception error) => error switch
    {
        TaoAccountStoppedException => false,
        HttpRequestException { StatusCode: System.Net.HttpStatusCode.NotFound } => true,
        HttpRequestException http => TaoBrokerError.Of(http) == "key_rotated",
        InvalidOperationException => true, // The core refused the package.
        _ => false,
    };

    // ---- the broker's words ----

    /** The order, statement, signer and chain a refusal or a frame carries, as raw JSON; null where absent. */
    internal static TaoOrderWords Read(ReadOnlySpan<byte> body)
    {
        try
        {
            var reader = new Utf8JsonReader(body);
            using var json = JsonDocument.ParseValue(ref reader);
            var root = json.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return TaoOrderWords.None;
            string? Raw(string name, JsonValueKind kind) => root.TryGetProperty(name, out var value) && value.ValueKind == kind ? value.GetRawText() : null;
            return new(Raw("order", JsonValueKind.Object), Raw("statement", JsonValueKind.Object), Raw("signer", JsonValueKind.Object),
                Raw("key_chain", JsonValueKind.Array));
        }
        catch (JsonException) { return TaoOrderWords.None; }
    }

    /** "admin" or "account" (anything else is the admin's, as before). */
    internal static string By(string? by) => by == ByAccount ? ByAccount : ByAdmin;
}

/** What the stop screen says (docs/client-ui.md §4.22.8, §4.22.13). */
internal enum TaoNoticeKind { LeftOut, UnconfirmedWipe, UnconfirmedDeletion }

/**
 * The account stands stopped on this PC: since when, why, and whom the broker named. <c>NotMe</c> ("It wasn't me" pressed)
 * and <c>Kept</c> (Keep hid the screen) last a launch and are not in the flag.
 */
internal sealed record TaoStopNotice(long At, TaoNoticeKind Kind = TaoNoticeKind.LeftOut, string? By = null, bool NotMe = false, bool Kept = false)
{
    internal bool Unconfirmed => Kind != TaoNoticeKind.LeftOut;

    internal string Encode() => new JsonObject
    {
        ["at"] = At,
        ["kind"] = Kind switch { TaoNoticeKind.UnconfirmedWipe => "wipe", TaoNoticeKind.UnconfirmedDeletion => "deletion", _ => "left_out" },
        ["by"] = By,
    }.ToJsonString();

    internal static TaoStopNotice? Decode(string json)
    {
        try
        {
            if (JsonNode.Parse(json) is not JsonObject root) return null;
            var kind = root["kind"]?.GetValue<string>() switch
            {
                "wipe" => TaoNoticeKind.UnconfirmedWipe,
                "deletion" => TaoNoticeKind.UnconfirmedDeletion,
                _ => TaoNoticeKind.LeftOut,
            };
            var by = root["by"] is JsonValue value && value.TryGetValue<string>(out var text) && text is TaoSignedOrders.ByAccount or TaoSignedOrders.ByAdmin ? text : null;
            return new(root["at"]?.GetValue<long>() ?? 0, kind, by);
        }
        catch (Exception error) when (error is JsonException or InvalidOperationException or FormatException) { return null; }
    }
}

/** What a refusal or a frame carries for signed orders (raw JSON, null where absent). */
internal sealed record TaoOrderWords(string? OrderJson, string? StatementJson, string? SignerJson, string? KeyChainJson)
{
    internal static readonly TaoOrderWords None = new(null, null, null, null);
}

/** A 403 device_wiped or the wipe frame: who the broker names, and the signed order with its signer when there is one. */
internal sealed record TaoWipeSignal(string By, string? OrderJson = null, string? SignerJson = null);

/** A 410 for this account: the deletion statement with its signer when there is one. */
internal sealed record TaoDeletionSignal(string? StatementJson = null, string? SignerJson = null);

/** Follow the order (<c>By</c> from the order itself), or ask the person (<c>By</c> as the broker said it). */
internal sealed record TaoOrderVerdict(bool Follow, string By);

/** One admin wipe waiting for the admin's signature (GET /v1/server-admin/wipe-orders). */
internal sealed record TaoUnsignedWipe(string AccountId, string? DisplayName, string DeviceId, string? Label, long OrderedAt)
{
    /** Asked about once a launch: the same order keeps its key. */
    internal string Key => $"wipe:{AccountId}/{DeviceId}/{OrderedAt}";
}

/** One admin deletion waiting for the admin's signature. */
internal sealed record TaoUnsignedDeletion(string AccountId, string? DisplayName, long DeletedAt)
{
    internal string Key => $"delete:{AccountId}/{DeletedAt}";
}

/** What GET /v1/server-admin/wipe-orders answers, oldest first; malformed items are skipped. */
internal sealed record TaoUnsignedOrders(IReadOnlyList<TaoUnsignedWipe> Wipes, IReadOnlyList<TaoUnsignedDeletion> Deletions)
{
    internal static TaoUnsignedOrders Parse(string json)
    {
        using var document = JsonDocument.Parse(json);
        var root = document.RootElement;
        static string? Text(JsonElement item, string name) =>
            item.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(value.GetString()) ? value.GetString() : null;
        static long Time(JsonElement item, string name) => item.TryGetProperty(name, out var value) && value.TryGetInt64(out var at) ? at : 0;
        IEnumerable<JsonElement> Items(string name) => root.ValueKind == JsonValueKind.Object && root.TryGetProperty(name, out var list)
            && list.ValueKind == JsonValueKind.Array ? list.EnumerateArray().Where(item => item.ValueKind == JsonValueKind.Object) : [];
        var wipes = Items("unsigned")
            .Select(item => (Account: Text(item, "account_id"), Device: Text(item, "device_id"), At: Time(item, "ordered_at"), Item: item))
            .Where(entry => entry.Account is not null && entry.Device is not null && entry.At > 0)
            .Select(entry => new TaoUnsignedWipe(entry.Account!, Text(entry.Item, "display_name"), entry.Device!, Text(entry.Item, "label"), entry.At)).ToList();
        var deletions = Items("unsigned_deletions")
            .Select(item => (Account: Text(item, "account_id"), At: Time(item, "deleted_at"), Item: item))
            .Where(entry => entry.Account is not null && entry.At > 0)
            .Select(entry => new TaoUnsignedDeletion(entry.Account!, Text(entry.Item, "display_name"), entry.At)).ToList();
        return new(wipes, deletions);
    }
}
