using System.Net.Http;
using System.Security.Cryptography;
using System.Text.Json;

namespace TaoWindows;

/** docs/client-ui.md §4.15: sixteen bytes of the key's SHA-256 as eight groups in two lines, for comparing by eye. */
internal static class TaoKeyFingerprint
{
    internal static string? Of(string encryptionPublicKey)
    {
        byte[] key;
        try { key = TaoCore.DecodeBase64Url(encryptionPublicKey); }
        catch (FormatException) { return null; }
        if (key.Length == 0) return null;
        var hex = Convert.ToHexString(SHA256.HashData(key).AsSpan(0, 16));
        var groups = Enumerable.Range(0, 8).Select(index => hex.Substring(index * 4, 4)).ToList();
        return string.Join(' ', groups.Take(4)) + "\n" + string.Join(' ', groups.Skip(4));
    }
}

/** docs/client-ui.md §4.17: what the server says of itself; a count nobody told is null and shows as "—". */
internal sealed record TaoServerDetails(string Name, string Version, string Protocol, long? ServerTime, IReadOnlyDictionary<string, long?> Counts)
{
    internal static readonly string[] AccountCounts =
        ["account_count", "device_count", "active_device_count", "online_account_count", "online_device_count", "push_token_count"];
    internal static readonly string[] BrokerCounts =
        ["subscription_count", "requested_subscription_count", "accepted_subscription_count", "revoked_subscription_count", "message_count", "pending_delivery_count", "contact_bundle_count"];

    /** <paramref name="stats"/>: the signed counts; null when the broker lists them and they could not be read. */
    internal static TaoServerDetails From(JsonElement info, JsonElement? stats)
    {
        string Text(string name) => info.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString()! : "";
        long? Number(JsonElement source, string name) =>
            source.ValueKind == JsonValueKind.Object && source.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetInt64(out var number) ? number : null;
        return new(Text("name"), Text("version"), Text("protocol_version"), Number(info, "server_time"),
            AccountCounts.Concat(BrokerCounts).ToDictionary(name => name, name => stats is { } counts ? Number(counts, name) : null, StringComparer.Ordinal));
    }
}

internal sealed partial class TaoServerClient
{
    /** docs/protocol.md "Delegated Self-Sync": the bots this account lets write its own side of their chat. */
    internal async Task<HashSet<string>> GetDelegationsAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/delegations", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var json = JsonDocument.Parse(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken));
        var delegates = new HashSet<string>(StringComparer.Ordinal);
        if (!json.RootElement.TryGetProperty("delegations", out var rows) || rows.ValueKind != JsonValueKind.Array) throw new InvalidDataException(TaoText.Get("server_empty"));
        foreach (var row in rows.EnumerateArray())
            if (row.TryGetProperty("scope", out var scope) && scope.ValueKind == JsonValueKind.String && scope.GetString() == "self-sync"
                && row.TryGetProperty("delegate_account_id", out var id) && id.ValueKind == JsonValueKind.String) delegates.Add(id.GetString()!);
        return delegates;
    }

    internal async Task SetDelegationAsync(string accountId, bool granted, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(granted ? HttpMethod.Put : HttpMethod.Delete, "/v1/delegations/" + Uri.EscapeDataString(accountId),
            System.Text.Encoding.UTF8.GetBytes(granted ? "{\"scope\":\"self-sync\"}" : ""), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    internal async Task<TaoServerDetails> GetServerDetailsAsync(CancellationToken cancellationToken = default)
    {
        using var response = await _httpClient.GetAsync(new Uri(_baseUri, "v1/server-info"), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var info = JsonDocument.Parse(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken));
        var root = info.RootElement;
        var signed = root.TryGetProperty("capabilities", out var listed) && listed.ValueKind == JsonValueKind.Array
            && listed.EnumerateArray().Any(value => value.ValueKind == JsonValueKind.String && value.GetString() == "signed-stats");
        if (!signed) return TaoServerDetails.From(root, root.TryGetProperty("stats", out var stats) ? stats : null);
        try
        {
            using var counts = JsonDocument.Parse(await GetServerStatsJsonAsync(cancellationToken));
            return TaoServerDetails.From(root, counts.RootElement);
        }
        catch (Exception error) when (error is not OperationCanceledException) { return TaoServerDetails.From(root, null); }
    }
}
