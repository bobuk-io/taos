using System.Text.Json;
using System.Text.Json.Serialization;

namespace TaoWindows;

/** One muted chat as the broker keeps it for the account (docs/protocol.md "Muted chats"). */
internal sealed record TaoChatMute(
    [property: JsonPropertyName("chat_id")] string ChatId,
    [property: JsonPropertyName("until_ms")] long? UntilMs = null,
    [property: JsonPropertyName("forever")] bool Forever = false,
    [property: JsonPropertyName("set_by")] string? SetBy = null)
{
    [JsonIgnore] internal bool SetByAdmin => SetBy == "admin";

    /** Asked at the moment of use, with the clock requests are signed with. The end itself is over. */
    internal bool InForce(long nowMs) => Forever || UntilMs > nowMs;
}

/** GET /v1/mutes. */
internal sealed record TaoChatMuteList(long Revision, IReadOnlyList<TaoChatMute> Mutes)
{
    /** A row this client cannot read costs that row, never the list. */
    internal static TaoChatMuteList FromJson(string json)
    {
        using var document = JsonDocument.Parse(json);
        var root = document.RootElement;
        if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("revision", out var revision) || !revision.TryGetInt64(out var number)
            || !root.TryGetProperty("mutes", out var rows) || rows.ValueKind != JsonValueKind.Array)
            throw new InvalidDataException("The list of muted chats is malformed.");
        var mutes = new List<TaoChatMute>();
        foreach (var row in rows.EnumerateArray())
            if (Row(row) is { } mute) mutes.Add(mute);
        return new(number, mutes);
    }

    internal static TaoChatMute? Row(JsonElement row)
    {
        if (row.ValueKind != JsonValueKind.Object || !row.TryGetProperty("chat_id", out var chat) || chat.ValueKind != JsonValueKind.String
            || chat.GetString() is not { Length: > 0 } id) return null;
        long? until = row.TryGetProperty("until_ms", out var end) && end.ValueKind == JsonValueKind.Number && end.TryGetInt64(out var at) ? at : null;
        var forever = row.TryGetProperty("forever", out var always) && always.ValueKind == JsonValueKind.True;
        if (!forever && until is null) return null;
        var by = row.TryGetProperty("set_by", out var setBy) && setBy.ValueKind == JsonValueKind.String ? setBy.GetString() : null;
        return new(id, until, forever, by);
    }
}

/** The answer of PUT and DELETE /v1/chats/{chat_id}/mute; the mute is null after DELETE. */
internal sealed record TaoChatMuteAnswer(long Revision, TaoChatMute? Mute)
{
    internal static TaoChatMuteAnswer FromJson(string json)
    {
        using var document = JsonDocument.Parse(json);
        var root = document.RootElement;
        if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("revision", out var revision) || !revision.TryGetInt64(out var number))
            throw new InvalidDataException("The answer to a mute is malformed.");
        return new(number, root.TryGetProperty("mute", out var mute) ? TaoChatMuteList.Row(mute) : null);
    }
}

internal enum TaoMuteChoice { Hour, Morning, Forever }

internal static class TaoMuteTimes
{
    internal const int MorningHour = 8;

    /** When the mute ends (Unix ms), null for "forever". <paramref name="nowMs"/> is the corrected clock. */
    internal static long? End(TaoMuteChoice choice, long nowMs, TimeZoneInfo? zone = null) => choice switch
    {
        TaoMuteChoice.Hour => nowMs + 3_600_000,
        TaoMuteChoice.Morning => NextMorning(nowMs, zone ?? TimeZoneInfo.Local),
        _ => null,
    };

    /** The next 08:00 of the PC's own zone, by calendar parts: a night the clocks change is an hour shorter or longer. */
    private static long NextMorning(long nowMs, TimeZoneInfo zone)
    {
        var local = TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeMilliseconds(nowMs), zone);
        var day = local.Hour < MorningHour ? local.Date : local.Date.AddDays(1);
        var morning = DateTime.SpecifyKind(day.AddHours(MorningHour), DateTimeKind.Unspecified);
        return new DateTimeOffset(morning, zone.GetUtcOffset(morning)).ToUnixTimeMilliseconds();
    }

    /** The end in words: the time when it is today or tomorrow before noon, else the date and the time. */
    internal static string Words(long endMs, long nowMs, TimeZoneInfo? zone = null)
    {
        var end = TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeMilliseconds(endMs), zone ?? TimeZoneInfo.Local);
        var now = TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeMilliseconds(nowMs), zone ?? TimeZoneInfo.Local);
        var near = end.Date == now.Date || (end.Date == now.Date.AddDays(1) && end.Hour < 12);
        return end.ToString(near ? "t" : "g");
    }
}

/**
 * docs/client.md "Muted chats": the account's mutes on this PC — the broker's list as last read, and the person's changes
 * on top of it until the broker answers. No UI, no network and no store of its own: <see cref="Encode"/> is what is kept.
 * Used from the UI thread only.
 */
internal sealed class TaoChatMuteCenter
{
    /** Without it nothing is muted and nothing is asked. */
    internal const string Capability = "chat-mute";

    private sealed record Change(int Id, TaoChatMute? Mute);
    private sealed record Kept(
        [property: JsonPropertyName("supported")] bool Supported,
        [property: JsonPropertyName("revision")] long? Revision,
        [property: JsonPropertyName("mutes")] List<TaoChatMute>? Mutes);

    private Dictionary<string, TaoChatMute> _rows = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Change> _changes = new(StringComparer.Ordinal);
    private bool _current;
    private int _nextChange;

    internal bool Supported { get; private set; }
    /** The revision of the list kept here; null before the first read. */
    internal long? Revision { get; private set; }
    /** Counts the broker's answers to changes: a list asked for before one may be older than it. */
    internal int Answers { get; private set; }

    /** Another account, or the same one opened again: what was kept for it, or nothing. */
    internal void Load(string? kept)
    {
        _rows = new(StringComparer.Ordinal);
        _changes.Clear();
        _current = false;
        Supported = false;
        Revision = null;
        Answers++;
        if (string.IsNullOrEmpty(kept)) return;
        try
        {
            if (JsonSerializer.Deserialize<Kept>(kept) is not { } stored) return;
            Supported = stored.Supported;
            Revision = stored.Revision;
            foreach (var mute in stored.Mutes ?? []) if (!string.IsNullOrEmpty(mute.ChatId)) _rows[mute.ChatId] = mute;
        }
        catch (JsonException) { /* Read again with the next poll. */ }
    }

    internal string Encode() => JsonSerializer.Serialize(new Kept(Supported, Revision, _rows.Values.OrderBy(mute => mute.ChatId, StringComparer.Ordinal).ToList()));

    /** Whether the broker has mutes, as server-info says; true when that changed. */
    internal bool SetSupported(bool supported)
    {
        if (Supported == supported) return false;
        Supported = supported;
        return true;
    }

    /** The chat's mute when one is in force at <paramref name="nowMs"/>. */
    internal TaoChatMute? Of(string? chatId, long nowMs)
    {
        if (!Supported || chatId is null) return null;
        var mute = _changes.TryGetValue(chatId, out var change) ? change.Mute : _rows.GetValueOrDefault(chatId);
        return mute is not null && mute.InForce(nowMs) ? mute : null;
    }

    /** The nearest end among the mutes in force: when the bells are looked at again. */
    internal long? NextEnd(long nowMs) => _rows.Keys.Concat(_changes.Keys).Distinct(StringComparer.Ordinal)
        .Select(chat => Of(chat, nowMs)).Where(mute => mute is { Forever: false, UntilMs: not null }).Min(mute => mute!.UntilMs);

    /** Once a run, and whenever the inbox names another revision (an absent one is 0). */
    internal bool NeedsFetch(long? inboxRevision) => Supported && (!_current || (inboxRevision ?? 0) != Revision);

    /** The broker's whole list. One asked for before a change was answered, and older than that answer, is not taken. */
    internal bool Apply(TaoChatMuteList list, int answersBefore)
    {
        if (answersBefore != Answers && Revision is { } known && list.Revision < known) return false;
        _rows = new(StringComparer.Ordinal);
        foreach (var mute in list.Mutes) _rows[mute.ChatId] = mute;
        Revision = list.Revision;
        _current = true;
        return true;
    }

    /** Shows the person's change at once (null: unmuted); the id takes it back or replaces it with the broker's answer. */
    internal int Begin(string chatId, TaoChatMute? mute)
    {
        var id = ++_nextChange;
        _changes[chatId] = new(id, mute);
        return id;
    }

    /** The broker refused or did not answer: the chat is as it was, unless a later change stands. */
    internal void RollBack(string chatId, int id)
    {
        if (_changes.TryGetValue(chatId, out var change) && change.Id == id) _changes.Remove(chatId);
    }

    /** The broker's answer. More than one revision ahead means another device's change is missing: the list is read again. */
    internal void Finish(string chatId, int id, TaoChatMuteAnswer answer)
    {
        RollBack(chatId, id);
        Answers++;
        var known = Revision ?? 0;
        if (answer.Revision < known) return; // A list newer than this answer was taken already.
        if (answer.Mute is { } mute) _rows[chatId] = mute; else _rows.Remove(chatId);
        if (Revision is null || answer.Revision > known + 1) _current = false;
        Revision = answer.Revision;
    }
}
