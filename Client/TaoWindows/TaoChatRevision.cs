using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;

namespace TaoWindows;

/**
 * `chat_revision` of a group or We payload (docs/protocol.md "The chat's revision in a payload"): the revision of
 * the member list the sender had applied when it sealed the copy, and the lowercase hex SHA-256 of that revision's canon.
 */
internal sealed record TaoChatRevision(
    [property: JsonPropertyName("revision")] long Revision,
    [property: JsonPropertyName("hash")] string Hash);

/**
 * A group or We copy whose `chat_revision` names a member list this device has not applied yet: kept aside, acknowledged
 * and unseen, judged again whenever the groups or We are read, for at most <see cref="TaoSharedHold.KeptForMs"/>.
 * <c>IsMessage</c>: a `tao-silence-message` (only a message draws a line); reactions, edits and tombstones wait silently.
 */
internal sealed record TaoHeldCopy(
    [property: JsonPropertyName("chat_id")] string ChatId,
    [property: JsonPropertyName("envelope")] MessageEnvelope Envelope,
    [property: JsonPropertyName("plaintext")] string Plaintext,
    [property: JsonPropertyName("sequence")] long? Sequence,
    [property: JsonPropertyName("held_at")] long HeldAt,
    [property: JsonPropertyName("message")] bool IsMessage)
{
    [JsonIgnore] internal string MessageId => Envelope.MessageId;
}

/**
 * A line a group or We draws for a copy it did not show (docs/protocol.md "The chat's revision in a payload"): its author
 * was removed since (`removed`), its TaoS sends no `chat_revision` (`outdated`), or the member list it named never came
 * (`expired`). One per copy (<c>Id</c> is its transport id), drawn before the first message stored after it, never unread.
 */
internal sealed record TaoSharedNotice(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("chat_id")] string ChatId,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("author_account_id")] string AuthorAccountId,
    [property: JsonPropertyName("after_sequence")] long AfterSequence,
    /// The copy's signed `sent_at`, in milliseconds: the day the line falls on.
    [property: JsonPropertyName("at")] long At)
{
    internal const string Removed = "removed";
    internal const string Outdated = "outdated";
    internal const string Expired = "expired";
}

/** One line of <see cref="TaoSharedHold.Lines"/>: its id, where it stands, when, and its text. */
internal sealed record TaoSharedLine(string Id, long AfterSequence, long At, string Text);

/**
 * The copies held aside and the lines noted for copies not shown, across the account's groups and We; kept sealed with the
 * groups (group_state, <see cref="StoreKey"/>), as the other clients keep them with theirs.
 */
internal sealed record TaoSharedHold(
    [property: JsonPropertyName("held")] List<TaoHeldCopy> Held,
    [property: JsonPropertyName("notices")] List<TaoSharedNotice> Notices)
{
    internal const string StoreKey = "s:shared-hold";
    /** A held copy whose revision never came is dropped after a week. */
    internal const long KeptForMs = 7L * 24 * 60 * 60 * 1000;
    /** At most this many copies are held, the oldest dropped first. */
    internal const int MaxHeld = 200;
    /** At most this many lines per chat, the latest kept. */
    internal const int MaxNotices = 100;

    internal static readonly TaoSharedHold Empty = new([], []);

    /** With <paramref name="copy"/> held, once per transport id; past <see cref="MaxHeld"/> the oldest go. */
    internal TaoSharedHold Holding(TaoHeldCopy copy)
    {
        if (Held.Any(held => held.MessageId == copy.MessageId)) return this;
        return this with { Held = Held.Append(copy).TakeLast(MaxHeld).ToList() };
    }

    /** With a line for a copy not shown, once per transport id; past <see cref="MaxNotices"/> in its chat the earliest go. */
    internal TaoSharedHold Noting(TaoSharedNotice notice)
    {
        if (Notices.Any(existing => existing.Id == notice.Id)) return this;
        var next = Notices.Append(notice).ToList();
        var inChat = next.Where(existing => existing.ChatId == notice.ChatId).ToList();
        if (inChat.Count <= MaxNotices) return this with { Notices = next };
        var dropped = inChat.OrderBy(existing => existing.AfterSequence).Take(inChat.Count - MaxNotices).Select(existing => existing.Id).ToHashSet(StringComparer.Ordinal);
        return this with { Notices = next.Where(existing => existing.ChatId != notice.ChatId || !dropped.Contains(existing.Id)).ToList() };
    }

    /**
     * The held copies judged again by <paramref name="verdictOf"/> (null: the chat is not known any more): one no longer
     * `hold` is released to be ingested again (which judges it for good); one still waiting stays until
     * <see cref="KeptForMs"/> after it came, then goes — a message with an `expired` line.
     */
    internal (TaoSharedHold Hold, IReadOnlyList<TaoHeldCopy> Released) Recheck(Func<TaoHeldCopy, string?> verdictOf, long now)
    {
        if (Held.Count == 0) return (this, []);
        var keep = new List<TaoHeldCopy>();
        var released = new List<TaoHeldCopy>();
        var expired = new List<TaoHeldCopy>();
        foreach (var copy in Held)
        {
            var verdict = verdictOf(copy);
            if (verdict != TaoChatRevisions.Hold) released.Add(copy);
            else if (now - copy.HeldAt >= KeptForMs) expired.Add(copy);
            else keep.Add(copy);
        }
        if (keep.Count == Held.Count) return (this, []);
        var next = this with { Held = keep };
        foreach (var copy in expired.Where(copy => copy.IsMessage))
            next = next.Noting(new(copy.MessageId, copy.ChatId, TaoSharedNotice.Expired, copy.Envelope.SenderAccountId,
                AfterSequence(copy.Sequence), TaoTimestamp.Milliseconds(copy.Envelope.SentAt)));
        return (next, released);
    }

    /** The copies and lines of a chat this device no longer holds go with it. */
    internal TaoSharedHold Without(string chatId) =>
        Held.Any(copy => copy.ChatId == chatId) || Notices.Any(notice => notice.ChatId == chatId)
            ? new(Held.Where(copy => copy.ChatId != chatId).ToList(), Notices.Where(notice => notice.ChatId != chatId).ToList())
            : this;

    /**
     * The lines of <paramref name="chatId"/>: one per copy not shown, and — while a message of the chat is held — one
     * where the first of them sits. <paramref name="nameOf"/> names an author.
     */
    internal IReadOnlyList<TaoSharedLine> Lines(string chatId, Func<string, string> nameOf)
    {
        var we = chatId == TaoWe.ChatId;
        var lines = Notices.Where(notice => notice.ChatId == chatId).Select(notice => new TaoSharedLine("sys:shared:" + notice.Id, notice.AfterSequence, notice.At,
            notice.Kind switch
            {
                TaoSharedNotice.Removed => TaoText.Get(we ? "shared_message_removed_from_we" : "shared_message_removed_from_group", nameOf(notice.AuthorAccountId)),
                TaoSharedNotice.Outdated => TaoText.Get("shared_message_outdated", nameOf(notice.AuthorAccountId)),
                _ => TaoText.Get("shared_message_expired"),
            })).ToList();
        if (Held.FirstOrDefault(copy => copy.ChatId == chatId && copy.IsMessage) is { } waiting)
            lines.Add(new("sys:shared:waiting:" + chatId, AfterSequence(waiting.Sequence), TaoTimestamp.Milliseconds(waiting.Envelope.SentAt),
                TaoText.Get("shared_message_waiting")));
        return lines.OrderBy(line => line.AfterSequence).ThenBy(line => line.At).ToList();
    }

    /** A line's place for a copy stored at <paramref name="sequence"/>: right before it; at the end without one. */
    internal static long AfterSequence(long? sequence) => sequence is { } value ? value - 1 : long.MaxValue - 1;

    internal string ToJson() => JsonSerializer.Serialize(this);

    internal static TaoSharedHold FromJson(string? json)
    {
        if (string.IsNullOrEmpty(json)) return Empty;
        try
        {
            var hold = JsonSerializer.Deserialize<TaoSharedHold>(json);
            return hold is null ? Empty : new(hold.Held ?? [], hold.Notices ?? []);
        }
        catch (JsonException) { return Empty; }
    }

    // Records compare their lists by reference; a hold is the same when it holds the same copies and lines.
    internal bool SameAs(TaoSharedHold other) =>
        Held.Select(copy => copy.MessageId).SequenceEqual(other.Held.Select(copy => copy.MessageId), StringComparer.Ordinal)
        && Notices.Select(notice => notice.Id).SequenceEqual(other.Notices.Select(notice => notice.Id), StringComparer.Ordinal);
}

/** What one copy's verdict makes of it: whether it goes on into the chat, whether the members should be read again, the hold after it. */
internal sealed record TaoSharedJudgement(bool Admit, bool MembersDue, TaoSharedHold Hold);

/**
 * docs/protocol.md "The chat's revision in a payload" on Windows: the field every group and We payload carries, read
 * and written here, and the verdict of tao-core (`tao_chat_revision_verdict_json`, the shared vectors in group_vectors.json)
 * with what this client does with it.
 */
internal static class TaoChatRevisions
{
    internal const string Field = "chat_revision";
    /**
     * When a group or We payload without `chat_revision` stops counting: 2026-12-28T00:00:00Z, tao-core's
     * `CHAT_REVISION_REQUIRED_FROM_MS` (its default when the input names none).
     */
    internal const long RequiredFromMs = 1_798_416_000_000;

    internal const string Accept = "accept";
    internal const string Legacy = "legacy";
    internal const string Hold = "hold";
    internal const string Mismatch = "mismatch";
    internal const string NotMember = "not_member";
    internal const string Removed = "removed";
    internal const string Outdated = "outdated";

    private static readonly JsonSerializerOptions Json = new() { DefaultIgnoreCondition = JsonIgnoreCondition.Never };

    /** What a payload sealed under <paramref name="document"/> names; null before any list (We before its first signed one). */
    internal static TaoChatRevision? Of(TaoGroupDocument? document) => document is null ? null : new(document.Revision, TaoGroups.Hash(document));

    /** The payload as sealed now: naming <paramref name="revision"/>, or naming none while there is none. */
    internal static string Stamped(string payload, TaoChatRevision? revision)
    {
        var root = JsonNode.Parse(payload)?.AsObject() ?? throw new InvalidDataException("Invalid group payload.");
        if (revision is null) root.Remove(Field);
        else root[Field] = new JsonObject { ["revision"] = revision.Revision, ["hash"] = revision.Hash };
        return root.ToJsonString();
    }

    /** A group send stamped again for the round it is sealed in (docs/protocol.md: "each round of a send … stamps the revision it now seals under"). */
    internal static TaoGroupPending Stamp(TaoGroupPending plan, TaoChatRevision? revision) => plan with
    {
        Payload = Stamped(plan.Payload, revision),
        BotPayload = plan.BotPayload is null ? null : Stamped(plan.BotPayload, revision),
    };

    internal static TaoWePending Stamp(TaoWePending plan, TaoChatRevision? revision) => plan with { Payload = Stamped(plan.Payload, revision) };

    /**
     * `chat_revision` as it came: null when absent (or null); otherwise a revision — one the core calls a mismatch when it
     * is not an object of a whole `revision` and a string `hash`.
     */
    internal static TaoChatRevision? Read(string plaintext)
    {
        try
        {
            using var json = JsonDocument.Parse(plaintext);
            if (json.RootElement.ValueKind != JsonValueKind.Object || !json.RootElement.TryGetProperty(Field, out var field)
                || field.ValueKind == JsonValueKind.Null) return null;
            if (field.ValueKind != JsonValueKind.Object) return new(0, "");
            var revision = field.TryGetProperty("revision", out var number) && number.ValueKind == JsonValueKind.Number && number.TryGetInt64(out var value) ? value : 0;
            var hash = field.TryGetProperty("hash", out var text) && text.ValueKind == JsonValueKind.String ? text.GetString() ?? "" : "";
            return new(revision, hash);
        }
        catch (JsonException) { return new(0, ""); }
    }

    /**
     * tao-core's verdict on a copy <paramref name="author"/> wrote naming <paramref name="named"/>, against the checked chain
     * (the applied revision the highest) and its leaves (none for We); <paramref name="sentAt"/> is the envelope's signed time.
     */
    internal static string Verdict(string author, TaoChatRevision? named, IEnumerable<TaoGroupRevision> revisions, IEnumerable<TaoGroupLeaveRecord> leaves,
        long sentAt, long requiredFrom = RequiredFromMs)
    {
        var input = new JsonObject
        {
            ["author_account_id"] = author,
            ["chat_revision"] = named is null ? null : new JsonObject { ["revision"] = named.Revision, ["hash"] = named.Hash },
            ["revisions"] = new JsonArray(revisions.Select(record => (JsonNode)Flatten(JsonSerializer.SerializeToNode(record.Document, Json)!, record.AfterSequence)).ToArray()),
            ["leaves"] = new JsonArray(leaves.Select(record => (JsonNode)Flatten(JsonSerializer.SerializeToNode(record.Statement, Json)!, record.AfterSequence)).ToArray()),
            ["sent_at"] = TaoTimestamp.Milliseconds(sentAt),
            ["required_from"] = requiredFrom,
        };
        var status = TaoChatRevisionNative.Verdict(input.ToJsonString(), out var output, out var error);
        var message = error == IntPtr.Zero ? null : Marshal.PtrToStringUTF8(error);
        if (error != IntPtr.Zero) TaoCoreNative.FreeString(error);
        if (status != 0) throw new InvalidOperationException(message ?? "Unknown Rust core error.");
        try { return JsonSerializer.Deserialize<string>(Marshal.PtrToStringUTF8(output) ?? "null") ?? throw new InvalidOperationException("The Rust core returned no verdict."); }
        finally { TaoCoreNative.FreeString(output); }
    }

    /** The verdict on a group copy against the group as this device holds it. */
    internal static string Verdict(TaoStoredGroup group, string author, TaoChatRevision? named, long sentAt) =>
        Verdict(author, named, group.Revisions.Count > 0 ? group.Revisions : [new TaoGroupRevision(group.Document, group.AfterSequence)], group.LeaveRecords, sentAt);

    /** The verdict on a We copy against We's signed lists (no leaves; none held: the core's first rule). */
    internal static string WeVerdict(IReadOnlyList<TaoGroupRevision> revisions, TaoGroupDocument? applied, string author, TaoChatRevision? named, long sentAt) =>
        Verdict(author, named, revisions.Count > 0 ? revisions : applied is null ? [] : [new TaoGroupRevision(applied, 0)], [], sentAt);

    /**
     * What another author's copy in a group or We comes to by <paramref name="verdict"/>: `accept` and `legacy` go on (a
     * `legacy` only when the old rule, <paramref name="legacyHolds"/>, lets its author in; an `accept` the old rule would
     * not have let in makes the members be read again); `hold` keeps the copy aside and reads the members; `mismatch`
     * drops it and reads them; `not_member` drops it; `removed` and `outdated` drop it with a line for a message.
     */
    internal static TaoSharedJudgement Judge(TaoSharedHold hold, string chatId, string verdict, Func<bool> legacyHolds,
        MessageEnvelope envelope, string plaintext, long? sequence, long now)
    {
        var isMessage = IsMessage(plaintext);
        TaoSharedHold Note(string kind) => !isMessage ? hold : hold.Noting(new(envelope.MessageId, chatId, kind, envelope.SenderAccountId,
            TaoSharedHold.AfterSequence(sequence), TaoTimestamp.Milliseconds(envelope.SentAt)));
        switch (verdict)
        {
            case Accept: return new(true, !legacyHolds(), hold);
            case Legacy:
                var holds = legacyHolds();
                return new(holds, !holds, hold);
            case Hold: return new(false, true, hold.Holding(new(chatId, envelope, plaintext, sequence, now, isMessage)));
            case Mismatch: return new(false, true, hold);
            case Removed: return new(false, false, Note(TaoSharedNotice.Removed));
            case Outdated: return new(false, false, Note(TaoSharedNotice.Outdated));
            default: return new(false, false, hold); // not_member, or a verdict this client does not know.
        }
    }

    internal static bool IsMessage(string plaintext)
    {
        try
        {
            using var json = JsonDocument.Parse(plaintext);
            return json.RootElement.ValueKind == JsonValueKind.Object && json.RootElement.TryGetProperty("kind", out var kind)
                && kind.ValueKind == JsonValueKind.String && kind.GetString() == TaoGroups.MessageKind;
        }
        catch (JsonException) { return false; }
    }

    private static JsonObject Flatten(JsonNode node, long afterSequence)
    {
        var record = node.AsObject();
        record["after_sequence"] = afterSequence;
        return record;
    }
}

/** tao-core's `tao_chat_revision_verdict_json` (include/tao_core.h). */
internal static class TaoChatRevisionNative
{
    [DllImport("tao_core", EntryPoint = "tao_chat_revision_verdict_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int Verdict([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);
}
