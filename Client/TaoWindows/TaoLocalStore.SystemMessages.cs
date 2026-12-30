using System.Text.Json;
using System.Text.Json.Nodes;

namespace TaoWindows;

/// <summary>Persists the Server system-messages feed in the sealed <c>we_state</c> key/value table.</summary>
internal sealed partial class TaoLocalStore
{
    private const string SystemMessagesKey = "system:messages";
    private const string SystemReadUpToKey = "system:read_up_to";
    private const string SystemRevisionKey = "system:revision";

    internal async Task<List<TaoSystemMessage>> GetSystemMessagesAsync()
    {
        var values = await GetWeDataAsync(SystemMessagesKey);
        if (!values.TryGetValue(SystemMessagesKey, out var raw) || string.IsNullOrWhiteSpace(raw)) return [];
        try
        {
            using var doc = JsonDocument.Parse(raw);
            if (doc.RootElement.ValueKind != JsonValueKind.Array) return [];
            var result = new List<TaoSystemMessage>();
            foreach (var item in doc.RootElement.EnumerateArray())
            {
                if (TaoSystemMessage.FromJson(item) is { } msg) result.Add(msg);
            }
            return result;
        }
        catch (JsonException) { return []; }
    }

    internal async Task SaveSystemMessagesAsync(IReadOnlyList<TaoSystemMessage> messages)
    {
        var array = new JsonArray();
        foreach (var message in messages) array.Add(message.ToJson());
        await SetWeDataAsync(SystemMessagesKey, array.ToJsonString());
    }

    internal async Task<long> GetSystemReadUpToAsync()
    {
        var values = await GetWeDataAsync(SystemReadUpToKey);
        return values.TryGetValue(SystemReadUpToKey, out var raw) && long.TryParse(raw, out var value) ? Math.Max(0L, value) : 0L;
    }

    internal async Task SetSystemReadUpToAsync(long readUpToId) =>
        await SetWeDataAsync(SystemReadUpToKey, Math.Max(0L, readUpToId).ToString());

    internal async Task<long> GetSystemRevisionAsync()
    {
        var values = await GetWeDataAsync(SystemRevisionKey);
        return values.TryGetValue(SystemRevisionKey, out var raw) && long.TryParse(raw, out var value) ? Math.Max(0L, value) : 0L;
    }

    internal async Task SetSystemRevisionAsync(long revision) =>
        await SetWeDataAsync(SystemRevisionKey, Math.Max(0L, revision).ToString());
}
