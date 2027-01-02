using System.Text.Json;
using System.Text.Json.Nodes;

namespace TaoWindows;

/// <summary>
/// One line of the Server feed (docs/client.md "System messages"): what the server itself said (with <c>Id</c>)
/// or a local client notice (<c>Id</c> null, e.g. clock skew).
/// </summary>
internal sealed record TaoSystemMessage(
    long? Id,
    string Code,
    string Severity,
    Dictionary<string, string> Params,
    string Text,
    long CreatedAtMs)
{
    internal bool Local => Id is null;
    internal bool Security => Severity == TaoSystemMessages.Security;
    internal string Key => Id?.ToString() ?? $"local:{Code}:{CreatedAtMs}";

    internal JsonObject ToJson()
    {
        var paramObj = new JsonObject();
        foreach (var pair in Params) paramObj[pair.Key] = pair.Value;
        return new JsonObject
        {
            ["id"] = Id is { } id ? id : null,
            ["code"] = Code,
            ["severity"] = Severity,
            ["params"] = paramObj,
            ["text"] = Text,
            ["created_at_ms"] = CreatedAtMs
        };
    }

    internal static TaoSystemMessage? FromJson(JsonElement element)
    {
        if (element.ValueKind != JsonValueKind.Object) return null;
        if (!element.TryGetProperty("code", out var codeEl) || codeEl.ValueKind != JsonValueKind.String) return null;
        var code = codeEl.GetString();
        if (string.IsNullOrWhiteSpace(code)) return null;
        if (!element.TryGetProperty("created_at_ms", out var atEl) || !atEl.TryGetInt64(out var at) || at <= 0) return null;
        long? id = element.TryGetProperty("id", out var idEl) && idEl.ValueKind == JsonValueKind.Number && idEl.TryGetInt64(out var parsedId) && parsedId > 0
            ? parsedId : null;
        var severity = element.TryGetProperty("severity", out var sevEl) && sevEl.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(sevEl.GetString())
            ? sevEl.GetString()! : TaoSystemMessages.Info;
        var text = element.TryGetProperty("text", out var textEl) && textEl.ValueKind == JsonValueKind.String
            ? textEl.GetString() ?? "" : "";
        var parameters = new Dictionary<string, string>(StringComparer.Ordinal);
        if (element.TryGetProperty("params", out var paramsEl) && paramsEl.ValueKind == JsonValueKind.Object)
        {
            foreach (var prop in paramsEl.EnumerateObject())
            {
                if (prop.Value.ValueKind == JsonValueKind.Null) continue;
                parameters[prop.Name] = prop.Value.ValueKind == JsonValueKind.String
                    ? prop.Value.GetString() ?? ""
                    : prop.Value.ToString();
            }
        }
        return new TaoSystemMessage(id, code, severity, parameters, text, at);
    }
}

internal sealed record TaoSystemPage(IReadOnlyList<TaoSystemMessage> Messages, bool HasMore, long ReadUpToId)
{
    internal static TaoSystemPage FromJson(string json)
    {
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;
        var list = new List<TaoSystemMessage>();
        if (root.TryGetProperty("messages", out var rows) && rows.ValueKind == JsonValueKind.Array)
        {
            foreach (var row in rows.EnumerateArray())
            {
                if (TaoSystemMessage.FromJson(row) is { Id: not null } msg) list.Add(msg);
            }
        }
        var hasMore = root.TryGetProperty("has_more", out var more) && more.ValueKind == JsonValueKind.True;
        var readUpTo = root.TryGetProperty("read_up_to_id", out var readEl) && readEl.TryGetInt64(out var parsedRead)
            ? Math.Max(0L, parsedRead) : 0L;
        return new TaoSystemPage(list, hasMore, readUpTo);
    }
}

internal static class TaoSystemMessages
{
    internal const string Capability = "system-messages";
    internal const string FeedId = "taos-system";
    internal const string Security = "security";
    internal const string Info = "info";
    internal const string ClockSkew = "clock.skew";
    internal const int Page = 100;
    internal const int Kept = 200;
    internal const long ClockLineIntervalMs = 24L * 60 * 60 * 1000;

    /**
     * docs/client.md "The inviter is already a contact" (broker schema 47): <c>account.joined</c> with
     * <c>"contact_added": true</c> means the newcomer is already this account's contact, so the roster is pulled now.
     */
    internal static bool AddsContact(IEnumerable<TaoSystemMessage> messages) =>
        messages.Any(message => message.Code == "account.joined"
            && message.Params.TryGetValue("contact_added", out var added) && string.Equals(added, "true", StringComparison.OrdinalIgnoreCase));

    internal static long NewestId(IEnumerable<TaoSystemMessage> messages) =>
        messages.Select(message => message.Id ?? 0L).DefaultIfEmpty(0L).Max();

    internal static int Unread(IEnumerable<TaoSystemMessage> messages, long readUpToId) =>
        messages.Count(message => (message.Id ?? 0L) > readUpToId);

    internal static List<TaoSystemMessage> Merge(IEnumerable<TaoSystemMessage> kept, IEnumerable<TaoSystemMessage> incoming)
    {
        var byKey = new Dictionary<string, TaoSystemMessage>(StringComparer.Ordinal);
        foreach (var item in kept) byKey[item.Key] = item;
        foreach (var item in incoming) byKey[item.Key] = item;
        var server = byKey.Values.Where(m => m.Id is not null).OrderBy(m => m.Id!.Value).TakeLast(Kept);
        var local = byKey.Values.Where(m => m.Id is null).OrderBy(m => m.CreatedAtMs).TakeLast(Kept);
        return server.Concat(local)
            .OrderBy(m => m.CreatedAtMs)
            .ThenBy(m => m.Id ?? long.MaxValue)
            .ToList();
    }

    internal static bool ClockLineDue(long offsetSeconds, IEnumerable<TaoSystemMessage> messages, long nowMs)
    {
        if (Math.Abs(offsetSeconds) < TaoClock.TellSeconds) return false;
        var last = messages.Where(m => m.Local && m.Code == ClockSkew).Select(m => m.CreatedAtMs).DefaultIfEmpty(0L).Max();
        return last == 0L || nowMs - last >= ClockLineIntervalMs || nowMs < last;
    }

    internal static TaoSystemMessage ClockLine(long offsetSeconds, long nowMs)
    {
        var minutes = Math.Max(1L, (long)Math.Round(Math.Abs(offsetSeconds) / 60.0, MidpointRounding.AwayFromZero));
        return new TaoSystemMessage(
            null,
            ClockSkew,
            Security,
            new Dictionary<string, string>(StringComparer.Ordinal) { ["minutes"] = minutes.ToString() },
            $"This device's clock is off by {minutes} minutes. TaoS corrected for it; set the time in the system settings.",
            nowMs);
    }

    /** <paramref name="chatName"/>: the name this device has for a chat id, for the lines about a muted chat. */
    internal static string Words(TaoSystemMessage message, string? language = null, Func<string, string?>? chatName = null)
    {
        string? Param(string name) =>
            message.Params.TryGetValue(name, out var value) && !string.IsNullOrWhiteSpace(value) ? value.Trim() : null;
        string T(string id, params object[] values) =>
            language is null ? TaoText.Get(id, values) : TaoText.In(language, id, values);

        string? Chat() => Param("chat_id") is not { } id ? Param("name") : chatName?.Invoke(id) ?? Param("name") ?? id[..Math.Min(6, id.Length)];

        var device = Param("label") ?? Param("device_id");
        string? formatted = message.Code switch
        {
            "device.added" => device is null ? null : T("system_device_added", device),
            "keys.rotated" => device is null ? null : T("system_keys_rotated", device),
            "device.wiped" => device is null ? null : Param("by") switch
            {
                "admin" => T("system_device_wiped_admin", device),
                "account" => T("system_device_wiped_account", device),
                _ => null
            },
            "device.removed" => device is null ? null : T("system_device_removed", device),
            "devices.forgotten" => Param("devices") is { } forgotten ? T("system_devices_forgotten", forgotten) : null,
            // docs/client.md "App lock": a device the server admin exempts; Windows has no app lock, the line is told as it is.
            "device.app_lock_off" => device is null ? null : T("system_app_lock_off", device),
            "device.app_lock_on" => device is null ? null : T("system_app_lock_on", device),
            "account.joined" => (Param("display_name") ?? Param("account_id")) is { } who ? T("system_account_joined", who) : null,
            "admin_token.failures" => Param("count") is { } count ? T("system_admin_token_failures", count) : null,
            // docs/client.md "Muted chats": what the server admin did with a chat's notifications.
            "chat.muted" => Chat() is not { } muted ? null
                : Param("until_ms") is { } until && long.TryParse(until, out var end) ? T("system_chat_muted_until", muted, TaoMuteTimes.Words(end, message.CreatedAtMs))
                : T("system_chat_muted", muted),
            "chat.unmuted" => Chat() is { } unmuted ? T("system_chat_unmuted", unmuted) : null,
            ClockSkew => Param("minutes") is { } mins ? T("system_clock_skew", mins) : null,
            _ => null
        };
        return formatted ?? message.Text;
    }
}
