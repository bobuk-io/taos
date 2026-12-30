using System.Net;
using System.Text;
using System.Text.Json;

namespace TaoWindows;

/** An id from the wire that is no account id: refused before any request is made for it. */
internal sealed class TaoInvalidAccountIdException(string value)
    : ArgumentException("Not an account id: " + TaoWe.Short(value.Length > 64 ? value[..64] : value));

/**
 * docs/protocol.md "Identity": an account id is the base62 SHA-256 of the signing key — 1 to 200 base62 characters here, as
 * the other clients accept. An id from the wire (`sender_account_id`, `delegated_by`, a contact card's) goes into a request
 * path only when it has that form.
 */
internal static class TaoAccountIds
{
    internal const int MaxLength = 200;

    internal static bool IsValid(string? value) => value is { Length: >= 1 and <= MaxLength } && value.All(char.IsAsciiLetterOrDigit);

    internal static void Require(string? value)
    {
        if (!IsValid(value)) throw new TaoInvalidAccountIdException(value ?? "");
    }
}

/**
 * Whether looking up a live sender failed for good — the broker does not know the account (`404 account not found`),
 * or the id is no account id. Its envelopes are then acknowledged and dropped; any other failure (offline, a broker error) is
 * retried at the next poll.
 */
internal static class TaoSenderGone
{
    internal static bool Is(Exception error) => error switch
    {
        TaoInvalidAccountIdException => true,
        HttpRequestException { StatusCode: HttpStatusCode.NotFound } => TaoBrokerError.Of(error) is "account not found" or "account_not_found",
        _ => false,
    };
}

/** What server-info says about the rules for keys and We, kept where the pins are decided. */
internal static class TaoContentRules
{
    internal static void Learn(IReadOnlySet<string> capabilities, TaoServerFacts? facts = null)
    {
        facts ??= TaoServerFacts.Shared;
        facts.BundleRequired = capabilities.Contains(TaoKeyPinning.BundleV2Capability);
        facts.SignedRequired = capabilities.Contains(TaoWe.SignedCapability);
    }
}

/**
 * docs/client.md "Blocking and reporting" on Windows: a direct envelope a blocked account signed
 * is acknowledged and dropped unopened — on the inbox, the history and a banner alike, never looked up, shown or notified. In
 * We and groups a blocked member's copies are kept, so threads hold; their messages show collapsed. No read receipt and no
 * reaction goes to a blocked account — nor any copy of one sealed for a blocked member of We or a group.
 */
internal static class TaoBlockRules
{
    /** Whether <paramref name="accountId"/> is someone this account blocked — never the account itself. */
    internal static bool IsBlocked(string? accountId, string? ownAccountId, IEnumerable<string> blocked) =>
        accountId is not null && accountId != ownAccountId && blocked.Contains(accountId, StringComparer.Ordinal);

    /** A direct envelope (no `chat_id`) a blocked account signed: dropped before it is opened. */
    internal static bool Drops(MessageEnvelope envelope, string? ownAccountId, IEnumerable<string> blocked) =>
        string.IsNullOrEmpty(envelope.ChatId) && IsBlocked(TaoEnvelopeVerification.Signer(envelope), ownAccountId, blocked);

    /** A message of We or a group whose author is blocked: collapsed until shown, and never notified. */
    internal static bool Collapses(string chatId, string? authorAccountId, bool outgoing, string? ownAccountId, IEnumerable<string> blocked) =>
        !outgoing && TaoGroups.IsSharedChat(chatId) && IsBlocked(authorAccountId, ownAccountId, blocked);

    /** The payload kinds that go to nobody blocked: a reaction and a read receipt. */
    internal static bool SkipsBlocked(string payload)
    {
        if (!payload.StartsWith('{')) return false;
        try
        {
            using var document = JsonDocument.Parse(payload);
            return document.RootElement.ValueKind == JsonValueKind.Object
                && document.RootElement.TryGetProperty("kind", out var kind) && kind.ValueKind == JsonValueKind.String
                && kind.GetString() is "tao-silence-reaction" or "tao-silence-read";
        }
        catch (JsonException) { return false; }
    }

    /** The recipients of a shared-chat copy of <paramref name="payload"/>, less the blocked when it is a reaction or a receipt. */
    internal static IReadOnlyList<T> WithoutBlocked<T>(IReadOnlyList<T> recipients, Func<T, string> accountId, string payload,
        string ownAccountId, IEnumerable<string> blocked)
    {
        var list = blocked as ICollection<string> ?? blocked.ToList();
        if (list.Count == 0 || !SkipsBlocked(payload)) return recipients;
        return recipients.Where(recipient => !IsBlocked(accountId(recipient), ownAccountId, list)).ToList();
    }
}

/** One account setting as this device holds it (docs/protocol.md "Account Settings"): its JSON value, when, and by which device. */
internal sealed record TaoSettingEntry(string ValueJson, long UpdatedAt, string Device);

/**
 * docs/protocol.md "Account Settings", docs/client.md "Account settings": the settings that belong to the account, sent to its
 * own devices as `tao-silence-settings` in a self-sync envelope and merged entry by entry (the shared vectors'
 * `settings_merge`). Windows uses link previews, YouTube in the app and the self-sync
 * delegations this account granted (`self_sync_delegate:<id>`), and keeps every other entry, unknown ones included.
 */
internal static class TaoAccountSettings
{
    internal const string Kind = "tao-silence-settings";
    internal const string LinkPreviews = "link_previews";
    internal const string YouTubeInApp = "youtube_in_app";
    /** `self_sync_delegate:<delegate account id>`: true while this account lets that bot write its own side of their chat. */
    internal const string DelegatePrefix = "self_sync_delegate:";

    /** A key whose value must be a boolean; an entry with another type is malformed and skipped. */
    internal static bool IsBooleanKey(string key) => key is LinkPreviews or YouTubeInApp || key.StartsWith(DelegatePrefix, StringComparison.Ordinal);

    /** The delegates this account granted, as the entries say now. */
    internal static HashSet<string> Delegates(IReadOnlyDictionary<string, TaoSettingEntry> entries) => entries
        .Where(pair => pair.Key.StartsWith(DelegatePrefix, StringComparison.Ordinal) && pair.Value.ValueJson == "true")
        .Select(pair => pair.Key[DelegatePrefix.Length..]).Where(id => id.Length > 0).ToHashSet(StringComparer.Ordinal);

    /** The `settings` object of a `tao-silence-settings` payload, or null when the plaintext is not one. */
    internal static bool TryRead(string plaintext, out JsonElement settings)
    {
        settings = default;
        if (!plaintext.StartsWith('{')) return false;
        try
        {
            using var document = JsonDocument.Parse(plaintext);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("kind", out var kind)
                || kind.ValueKind != JsonValueKind.String || kind.GetString() != Kind) return false;
            settings = root.TryGetProperty("settings", out var value) ? value.Clone() : default;
            return true;
        }
        catch (JsonException) { return false; }
    }

    /** One envelope's `settings` merged into <paramref name="entries"/>; the caller checks the envelope is the account's own. */
    internal static Dictionary<string, TaoSettingEntry> Merge(IReadOnlyDictionary<string, TaoSettingEntry> entries, JsonElement settings, string device)
    {
        var merged = new Dictionary<string, TaoSettingEntry>(entries, StringComparer.Ordinal);
        if (settings.ValueKind != JsonValueKind.Object) return merged;
        foreach (var property in settings.EnumerateObject())
        {
            var entry = property.Value;
            if (entry.ValueKind != JsonValueKind.Object || !entry.TryGetProperty("value", out var value)) continue;
            if (!entry.TryGetProperty("updated_at", out var at) || at.ValueKind != JsonValueKind.Number
                || !at.TryGetInt64(out var updatedAt) || updatedAt < 0) continue;
            if (IsBooleanKey(property.Name) && value.ValueKind is not (JsonValueKind.True or JsonValueKind.False)) continue;
            if (merged.TryGetValue(property.Name, out var held)
                && !(updatedAt > held.UpdatedAt || (updatedAt == held.UpdatedAt && SortsAfter(device, held.Device)))) continue;
            merged[property.Name] = new TaoSettingEntry(JsonSerializer.Serialize(value), updatedAt, device);
        }
        return merged;
    }

    /** Whether <paramref name="device"/> sorts after <paramref name="held"/> byte by byte in UTF-8. */
    private static bool SortsAfter(string device, string held) =>
        Encoding.UTF8.GetBytes(device).AsSpan().SequenceCompareTo(Encoding.UTF8.GetBytes(held)) > 0;

    /** The switch as the entries say; both of a person's switches are on until someone turns one off. */
    internal static bool IsOn(IReadOnlyDictionary<string, TaoSettingEntry> entries, string key) =>
        entries.TryGetValue(key, out var entry) ? entry.ValueJson == "true" : key is LinkPreviews or YouTubeInApp;

    /** A person's change on this device: later than the entry it replaces, whatever the clock says. */
    internal static TaoSettingEntry Changed(IReadOnlyDictionary<string, TaoSettingEntry> entries, string key, bool value, long nowMs, string device) =>
        new(value ? "true" : "false", Math.Max(nowMs, (entries.GetValueOrDefault(key)?.UpdatedAt ?? 0) + 1), device);

    /** The payload with every entry held, unknown ones included. */
    internal static string Payload(IReadOnlyDictionary<string, TaoSettingEntry> entries) => JsonSerializer.Serialize(new
    {
        version = "v1",
        kind = Kind,
        settings = entries.ToDictionary(pair => pair.Key, pair => new { value = JsonDocument.Parse(pair.Value.ValueJson).RootElement, updated_at = pair.Value.UpdatedAt }),
    });

    internal static string Encode(IReadOnlyDictionary<string, TaoSettingEntry> entries) => JsonSerializer.Serialize(
        entries.ToDictionary(pair => pair.Key, pair => new { value = JsonDocument.Parse(pair.Value.ValueJson).RootElement, updated_at = pair.Value.UpdatedAt, device = pair.Value.Device }));

    internal static Dictionary<string, TaoSettingEntry> Decode(string? json)
    {
        var entries = new Dictionary<string, TaoSettingEntry>(StringComparer.Ordinal);
        if (string.IsNullOrEmpty(json)) return entries;
        try
        {
            using var document = JsonDocument.Parse(json);
            if (document.RootElement.ValueKind != JsonValueKind.Object) return entries;
            foreach (var property in document.RootElement.EnumerateObject())
            {
                var row = property.Value;
                if (row.ValueKind != JsonValueKind.Object || !row.TryGetProperty("value", out var value)
                    || !row.TryGetProperty("updated_at", out var at) || !at.TryGetInt64(out var updatedAt)) continue;
                var device = row.TryGetProperty("device", out var by) && by.ValueKind == JsonValueKind.String ? by.GetString()! : "";
                entries[property.Name] = new TaoSettingEntry(JsonSerializer.Serialize(value), updatedAt, device);
            }
        }
        catch (JsonException) { }
        return entries;
    }
}

/**
 * docs/client.md "Delegated Self-Sync": a delegate this account granted (its settings'
 * `self_sync_delegate:<id>`) writes its own chat with this account and nothing else — a message, a stream, an edit or a
 * reaction, in no shared chat (no `chat_id`, no `chat`); never the account's settings, a tombstone, a read receipt, a
 * location, a secret request or a secret answer.
 */
internal static class TaoDelegatedSelfSync
{
    private static readonly HashSet<string> Kinds = new(StringComparer.Ordinal)
    {
        "tao-silence-message", "tao-silence-stream", "tao-silence-edit", "tao-silence-reaction",
    };

    internal static bool Accepts(MessageEnvelope envelope, string plaintext, string ownAccountId, IReadOnlySet<string> delegates)
    {
        if (envelope.DelegatedBy is not { } delegate_) return true;
        if (delegate_.Length == 0 || envelope.SenderAccountId != ownAccountId || !string.IsNullOrEmpty(envelope.ChatId)
            || !delegates.Contains(delegate_) || !plaintext.StartsWith('{')) return false;
        try
        {
            using var document = JsonDocument.Parse(plaintext);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return false;
            if (!root.TryGetProperty("kind", out var kind) || kind.ValueKind != JsonValueKind.String || !Kinds.Contains(kind.GetString()!)) return false;
            if (root.TryGetProperty("chat", out var chat) && chat.ValueKind != JsonValueKind.Null) return false;
            if (root.TryGetProperty("chat_id", out var chatId) && chatId.ValueKind != JsonValueKind.Null) return false;
            return root.TryGetProperty("sync_recipient_account_id", out var recipient) && recipient.ValueKind == JsonValueKind.String
                && recipient.GetString() == delegate_;
        }
        catch (JsonException) { return false; }
    }
}

/** What a Mini App's header says, and who may offer one. */
internal static class TaoMiniAppRules
{
    /** The header's second line: "<bot name> · not end-to-end encrypted", the bot left out when unknown. */
    internal static string Subtitle(string? botName, string notEncrypted) =>
        string.IsNullOrWhiteSpace(botName) ? notEncrypted : $"{botName} · {notEncrypted}";

    /** The whole header as one line, for screen readers: "<app> · <bot> · not end-to-end encrypted". */
    internal static string Header(string appTitle, string? botName, string notEncrypted) => $"{appTitle} · {Subtitle(botName, notEncrypted)}";

    /**
     * The bot that wrote a message offering a `tao-mini-app:` button, or null when no bot did — a person's message never
     * opens a Mini App: the bot of a direct chat, or the group's bot as the message's author. We has no bot.
     */
    internal static string? AuthorBot(string chatId, bool outgoing, bool chatIsBot, string? groupBot, string? author)
    {
        if (outgoing) return null;
        if (TaoGroups.IsSharedChat(chatId)) return groupBot is not null && author == groupBot ? groupBot : null;
        return chatIsBot ? chatId : null;
    }
}
