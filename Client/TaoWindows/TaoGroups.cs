using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;

namespace TaoWindows;

/** docs/group-chats.md §4.1: one revision of a group as its admin signed it, in its wire JSON. */
internal sealed record TaoGroupDocument(
    [property: JsonPropertyName("group_id")] string GroupId,
    [property: JsonPropertyName("revision")] long Revision,
    [property: JsonPropertyName("previous")] string? Previous,
    [property: JsonPropertyName("admin_account_id")] string AdminAccountId,
    [property: JsonPropertyName("title")] string Title,
    [property: JsonPropertyName("archived")] bool Archived,
    [property: JsonPropertyName("members")] List<string>? Members,
    [property: JsonPropertyName("bot_account_id")] string? BotAccountId,
    [property: JsonPropertyName("issued_at")] long IssuedAt,
    [property: JsonPropertyName("signature")] string? Signature)
{
    /** The people the revision lists, sorted by bytes; the bot is apart. */
    [JsonIgnore] internal IReadOnlyList<string> People => Members ?? [];
    [JsonIgnore] internal string? Bot => string.IsNullOrEmpty(BotAccountId) ? null : BotAccountId;
    internal bool Lists(string accountId) => People.Contains(accountId, StringComparer.Ordinal) || Bot == accountId;
}

/** A member's signed statement that it leaves the revision it names (docs/group-chats.md §4.1). */
internal sealed record TaoGroupLeave(
    [property: JsonPropertyName("group_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? GroupId,
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("revision")] long Revision,
    [property: JsonPropertyName("issued_at")] long IssuedAt,
    [property: JsonPropertyName("signature")] string? Signature);

/** A checked revision with the broker's after_sequence: copies after it are judged by it. */
internal sealed record TaoGroupRevision(TaoGroupDocument Document, long AfterSequence);

/** A checked leave statement with the broker's after_sequence. */
internal sealed record TaoGroupLeaveRecord(TaoGroupLeave Statement, long AfterSequence);

/** One account the broker names for a group (`members` of `Group`, or `admin` of GET /v1/groups): a hint for names and keys. */
internal sealed record TaoGroupMember(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("display_name")] string? DisplayName = null,
    [property: JsonPropertyName("kind")] string? Kind = null,
    [property: JsonPropertyName("signing_public_key")] string? SigningPublicKey = null,
    [property: JsonPropertyName("encryption_public_key")] string? EncryptionPublicKey = null,
    [property: JsonPropertyName("key_bundle")] KeyBundle? KeyBundle = null,
    [property: JsonPropertyName("frozen")] bool? Frozen = null,
    [property: JsonPropertyName("key_chain")] JsonElement? KeyChain = null);

/** `Group` of docs/protocol.md "Reading groups". */
internal sealed record TaoGroupWire(
    [property: JsonPropertyName("group_id")] string GroupId,
    [property: JsonPropertyName("member")] bool Member,
    [property: JsonPropertyName("archived")] bool Archived,
    [property: JsonPropertyName("document")] TaoGroupDocument Document,
    [property: JsonPropertyName("leaves")] List<TaoGroupLeave>? Leaves,
    [property: JsonPropertyName("members")] List<TaoGroupMember>? Members,
    [property: JsonPropertyName("after_sequence")] long AfterSequence);

/** GET /v1/groups. */
internal sealed record TaoGroupsAnswer(
    [property: JsonPropertyName("revision")] long Revision,
    [property: JsonPropertyName("admin")] TaoGroupMember? Admin,
    [property: JsonPropertyName("manager")] bool Manager,
    [property: JsonPropertyName("groups")] List<TaoGroupWire>? Groups,
    [property: JsonPropertyName("hand_over")] List<string>? HandOver = null);

/** GET /v1/groups/{id}/revisions, as checked records. */
internal sealed record TaoGroupChain(IReadOnlyList<TaoGroupRevision> Revisions, IReadOnlyList<TaoGroupLeaveRecord> Leaves);

/** The effective membership of a revision: the people a copy goes to, and the bot. */
internal sealed record TaoGroupMembership(
    [property: JsonPropertyName("members")] List<string> Members,
    [property: JsonPropertyName("bot_account_id")] string? BotAccountId);

/** What a sender knows of a message another one refers to: its author and whom it was addressed to. */
internal sealed record TaoGroupMessageRef(
    [property: JsonPropertyName("author_account_id")] string AuthorAccountId,
    [property: JsonPropertyName("addressed_to")] List<string> AddressedTo);

/** A signing key and the account's key chain JSON (null when it never reissued its keys). */
internal sealed record TaoGroupSigner(string SigningPublicKey, string? KeyChainJson);

/** A recipient a copy can be sealed for: its pinned encryption key. */
internal sealed record TaoGroupRecipient(string AccountId, string EncryptionPublicKey);

/**
 * A group as this device holds it (docs/group-chats.md §6.2): the latest checked revision, the checked leaves against it,
 * the known chain with after_sequence (for the system lines and for whether an author was a member), names, and the marks.
 */
internal sealed record TaoStoredGroup(
    string GroupId,
    TaoGroupDocument Document,
    List<TaoGroupLeave> Leaves,
    List<TaoGroupRevision> Revisions,
    List<TaoGroupLeaveRecord> LeaveRecords,
    Dictionary<string, string> Names,
    List<string> Deleted,
    List<string> Frozen,
    bool Member,
    /// Rule 3: a group whose admin is not the pinned server admin; sending waits for Accept Admin.
    bool ForeignAdmin = false,
    /// This account left it by statement: the chat is gone from every device of the account.
    bool Left = false,
    long AfterSequence = 0,
    /// Accounts listed in the document whose keys are not this device's to seal for (refused by the pin check).
    List<string>? Unsealable = null,
    /// The account names whose kind is bot (the group's bot, and an admin hint).
    Dictionary<string, string>? Kinds = null)
{
    [JsonIgnore] internal string Title => Document.Title;
    [JsonIgnore] internal bool Archived => Document.Archived;
    [JsonIgnore] internal string? Bot => Document.Bot;
    [JsonIgnore] internal TaoGroupMembership Membership => TaoGroups.Effective(Document, Leaves, Deleted);
    /** Read-only: a former member, or an archived group (docs/group-chats.md §6.3). */
    [JsonIgnore] internal bool ReadOnly => !Member || Archived;
    internal string NameOf(string accountId) => Names.TryGetValue(accountId, out var name) && !string.IsNullOrWhiteSpace(name) ? name : accountId;
}

/** What a member's copy of a group message said about itself, kept per message: its author and `addressed_to`. */
internal sealed record TaoGroupAuthor(
    [property: JsonPropertyName("author")] string Author,
    [property: JsonPropertyName("addressed_to")] List<string>? AddressedTo = null)
{
    [JsonIgnore] internal IReadOnlyList<string> Addressed => AddressedTo ?? [];
}

/**
 * A group send, durable before any network I/O (as TaoWePending): the payload every person's copy carries, the bot's own
 * payload (the history package rides only in its copy), whether the bot gets one at all, the exact sealed copies and what
 * the broker accepted.
 */
internal sealed record TaoGroupPending(
    string GroupId,
    string Payload,
    string? BotPayload,
    bool SealForBot,
    List<JsonElement> Copies,
    List<TaoWeAccepted> Accepted,
    bool Notify);

/** One system line drawn in the chat from the signed revisions and leaves (docs/group-chats.md §6.2). */
internal sealed record TaoGroupSystemLine(string Id, long AfterSequence, long IssuedAt, string Text);

/** One message of the group as this device holds it, for the bot's history package (docs/group-chats.md §7.1). */
internal sealed record TaoGroupTimelineItem(
    string ClientMessageId, string AuthorAccountId, long SentAt, string Text, string? ThreadRootId, string? AttachmentsJson,
    IReadOnlyList<string> AddressedTo, bool Deleted = false);

/**
 * Groups on Windows (docs/group-chats.md §6): the shared code of tao-core through its C ABI (`tao_group_*_json`), and the
 * parts of the client model that do no I/O — the route of a copy, checking what the broker hands over, the copies of a
 * send, the system lines — so the interop tests run them as the app does.
 */
internal static class TaoGroups
{
    internal const string Capability = "groups";
    internal const string IdPrefix = "grp_";
    internal const string MessageKind = "tao-silence-message";
    internal const string ReactionKind = "tao-silence-reaction";
    internal const string EditKind = "tao-silence-edit";
    internal const string DeleteKind = "tao-silence-delete";

    private static readonly JsonSerializerOptions Json = new() { DefaultIgnoreCondition = JsonIgnoreCondition.Never };

    /** `grp_` and 22 base62 characters: never an account id (no `_` in base62) nor `we`. */
    internal static bool IsGroupId(string? value) =>
        value is { Length: 26 } && value.StartsWith(IdPrefix, StringComparison.Ordinal) && value.Skip(4).All(char.IsAsciiLetterOrDigit);

    /** We or a group: a chat whose copies go one per member through one request. */
    internal static bool IsSharedChat(string? chatId) => chatId == TaoWe.ChatId || IsGroupId(chatId);

    // ---- tao-core, docs/group-chats.md §6.1 ----

    internal static string NewId()
    {
        ThrowIfError(TaoGroupsNative.NewId(out var output, out var error), error);
        return ReadAndFree(output);
    }

    internal static bool IsValidTitle(string title)
    {
        // A C string ends at NUL, which is a control character the title may not hold anywhere.
        if (title.Contains('\0')) return false;
        ThrowIfError(TaoGroupsNative.TitleValid(title, out var valid, out var error), error);
        return valid == 1;
    }

    internal static string Canonical(TaoGroupDocument document)
    {
        ThrowIfError(TaoGroupsNative.DocumentCanonical(JsonSerializer.Serialize(document, Json), out var output, out var error), error);
        return ReadAndFree(output);
    }

    /** The hex SHA-256 of the canon: the next revision's `previous`. */
    internal static string Hash(TaoGroupDocument document)
    {
        ThrowIfError(TaoGroupsNative.DocumentHash(JsonSerializer.Serialize(document, Json), out var output, out var error), error);
        return ReadAndFree(output);
    }

    /** Rule 1: well formed and signed by its admin (the key its id names, or its chain). */
    internal static bool VerifyDocument(TaoGroupDocument document, TaoGroupSigner admin) => Flag(TaoGroupsNative.DocumentVerify, new JsonObject
    {
        ["document"] = JsonSerializer.SerializeToNode(document, Json),
        ["signing_public_key"] = admin.SigningPublicKey,
        ["key_chain"] = Chain(admin.KeyChainJson),
    });

    /** Rule 5: the leaver itself signed the statement, for this group. */
    internal static bool VerifyLeave(string groupId, TaoGroupLeave leave, TaoGroupSigner leaver) => Flag(TaoGroupsNative.LeaveVerify, new JsonObject
    {
        ["group_id"] = groupId,
        ["statement"] = JsonSerializer.SerializeToNode(leave, Json),
        ["signing_public_key"] = leaver.SigningPublicKey,
        ["key_chain"] = Chain(leaver.KeyChainJson),
    });

    /** docs/protocol.md "Retired keys": a statement not applied yet holds only under the leaver's current key. */
    internal static bool VerifyLeaveCurrent(string groupId, TaoGroupLeave leave, TaoGroupSigner leaver) => Flag(TaoGroupsNative.LeaveVerifyCurrent, new JsonObject
    {
        ["group_id"] = groupId,
        ["statement"] = JsonSerializer.SerializeToNode(leave, Json),
        ["signing_public_key"] = leaver.SigningPublicKey,
        ["key_chain"] = Chain(leaver.KeyChainJson),
    });

    /**
     * docs/protocol.md "Retired keys": this identity, <paramref name="previous"/>'s admin, signs its group (or We) again
     * under its current key after its keys changed — the next revision with the same content; <paramref name="members"/>
     * are <paramref name="previous"/>'s or fewer (null: the same).
     */
    internal static TaoGroupDocument SignAgain(TaoIdentityHandle identity, TaoGroupDocument previous, long issuedAt, IReadOnlyList<string>? members = null)
    {
        var input = new JsonObject
        {
            ["previous"] = JsonSerializer.SerializeToNode(previous, Json),
            ["issued_at"] = issuedAt,
            ["members"] = members is null ? null : JsonSerializer.SerializeToNode(members.ToList(), Json),
        };
        ThrowIfError(TaoGroupsNative.SignAgain(identity, input.ToJsonString(), out var output, out var error), error);
        return JsonSerializer.Deserialize<TaoGroupDocument>(ReadAndFree(output)) ?? throw new InvalidOperationException("The Rust core returned an empty group document.");
    }

    /** Rules 1–4 + hand-over: apply, foreign_admin, same, invalid, other_group_admin, rollback, previous_mismatch or hand_over. */
    internal static string Decision(TaoGroupDocument document, TaoGroupSigner admin, TaoGroupDocument? applied, string? serverAdminAccountId,
        TaoGroupSigner? previousAdmin = null)
    {
        var input = new JsonObject
        {
            ["document"] = JsonSerializer.SerializeToNode(document, Json),
            ["signing_public_key"] = admin.SigningPublicKey,
            ["admin_key_chain"] = Chain(admin.KeyChainJson),
            ["applied"] = applied is null ? null : JsonSerializer.SerializeToNode(applied, Json),
            ["server_admin_account_id"] = serverAdminAccountId,
            ["previous_admin_signing_public_key"] = previousAdmin?.SigningPublicKey,
            ["previous_admin_key_chain"] = Chain(previousAdmin?.KeyChainJson),
        };
        ThrowIfError(TaoGroupsNative.DocumentDecision(input.ToJsonString(), out var output, out var error), error);
        return ReadAndFree(output);
    }

    /** docs/protocol.md "We's signed member list": whether the author of a We copy was in We by the signed lists. */
    internal static bool WeMemberAt(string accountId, long serverSequence, IEnumerable<TaoGroupRevision> revisions) => Flag(TaoGroupsNative.WeMemberAt, new JsonObject
    {
        ["account_id"] = accountId,
        ["server_sequence"] = serverSequence,
        ["revisions"] = new JsonArray(revisions.Select(record => (JsonNode)Flatten(JsonSerializer.SerializeToNode(record.Document, Json)!, record.AfterSequence)).ToArray()),
    });

    /** docs/protocol.md "Handing over to a new admin": whether <paramref name="document"/> structurally hands <paramref name="previous"/> over. */
    internal static bool IsHandOver(TaoGroupDocument document, TaoGroupDocument previous) => Flag(TaoGroupsNative.IsHandOver, new JsonObject
    {
        ["document"] = JsonSerializer.SerializeToNode(document, Json),
        ["previous"] = JsonSerializer.SerializeToNode(previous, Json),
    });

    /** docs/protocol.md "Handing over to a new admin": <paramref name="document"/> hands <paramref name="previous"/> over, signed by <paramref name="previous"/>'s admin. */
    internal static bool VerifyHandOver(TaoGroupDocument document, TaoGroupDocument previous, TaoGroupSigner previousAdmin) => Flag(TaoGroupsNative.HandOverVerify, new JsonObject
    {
        ["document"] = JsonSerializer.SerializeToNode(document, Json),
        ["previous"] = JsonSerializer.SerializeToNode(previous, Json),
        ["signing_public_key"] = previousAdmin.SigningPublicKey,
        ["key_chain"] = Chain(previousAdmin.KeyChainJson),
    });

    /** The previous admin's identity signs a prepared hand-over document (checked by tao-core). */
    internal static TaoGroupDocument SignHandOver(TaoIdentityHandle identity, TaoGroupDocument document, TaoGroupDocument previous)
    {
        var input = new JsonObject
        {
            ["document"] = JsonSerializer.SerializeToNode(document with { Signature = null }, Json),
            ["previous"] = JsonSerializer.SerializeToNode(previous, Json),
        };
        ThrowIfError(TaoGroupsNative.SignHandOver(identity, input.ToJsonString(), out var output, out var error), error);
        return JsonSerializer.Deserialize<TaoGroupDocument>(ReadAndFree(output)) ?? throw new InvalidOperationException("The Rust core returned an empty hand-over document.");
    }

    internal static TaoGroupMembership Effective(TaoGroupDocument document, IEnumerable<TaoGroupLeave> leaves, IEnumerable<string> deleted)
    {
        var input = new JsonObject
        {
            ["document"] = JsonSerializer.SerializeToNode(document, Json),
            ["leaves"] = JsonSerializer.SerializeToNode(leaves.ToList(), Json),
            ["deleted"] = JsonSerializer.SerializeToNode(deleted.ToList(), Json),
        };
        ThrowIfError(TaoGroupsNative.EffectiveMembership(input.ToJsonString(), out var output, out var error), error);
        return JsonSerializer.Deserialize<TaoGroupMembership>(ReadAndFree(output)) ?? new([], null);
    }

    /** The route of a copy: "direct", "we", "group" (with its id) or "drop" — both marks must agree. */
    internal static (string Route, string? GroupId) Route(string? envelopeChatId, string? payloadChat)
    {
        var input = new JsonObject { ["envelope_chat_id"] = envelopeChatId, ["payload_chat"] = payloadChat };
        ThrowIfError(TaoGroupsNative.ChatRoute(input.ToJsonString(), out var output, out var error), error);
        using var route = JsonDocument.Parse(ReadAndFree(output));
        var groupId = route.RootElement.TryGetProperty("group_id", out var id) && id.ValueKind == JsonValueKind.String ? id.GetString() : null;
        return (route.RootElement.GetProperty("route").GetString() ?? "drop", groupId);
    }

    /** The route of a decrypted copy by the envelope's chat_id and the payload's `chat`. */
    internal static (string Route, string? GroupId) RouteOf(string? envelopeChatId, string plaintext) => Route(envelopeChatId, PayloadChat(plaintext));

    /** Whether the author was in the effective membership when the broker stored the copy at <paramref name="serverSequence"/>. */
    internal static bool MemberAt(string accountId, long serverSequence, IEnumerable<TaoGroupRevision> revisions, IEnumerable<TaoGroupLeaveRecord> leaves)
    {
        var input = new JsonObject
        {
            ["account_id"] = accountId,
            ["server_sequence"] = serverSequence,
            ["revisions"] = new JsonArray(revisions.Select(record => (JsonNode)Flatten(JsonSerializer.SerializeToNode(record.Document, Json)!, record.AfterSequence)).ToArray()),
            ["leaves"] = new JsonArray(leaves.Select(record => (JsonNode)Flatten(JsonSerializer.SerializeToNode(record.Statement, Json)!, record.AfterSequence)).ToArray()),
        };
        return Flag(TaoGroupsNative.MemberAt, input);
    }

    /** docs/group-chats.md §7.1: whether the group's bot gets a copy of this kind. */
    internal static bool SealsForBot(string kind, IReadOnlyList<string> addressedTo, string? botAccountId, TaoGroupMessageRef? target) => Flag(TaoGroupsNative.SealsForBot, new JsonObject
    {
        ["kind"] = kind,
        ["addressed_to"] = JsonSerializer.SerializeToNode(addressedTo.ToList(), Json),
        ["bot_account_id"] = botAccountId,
        ["target"] = target is null ? null : JsonSerializer.SerializeToNode(target, Json),
    });

    /** The accounts a copy is sealed for: every person of the membership (this account among them) and the bot when asked. */
    internal static IReadOnlyList<string> Recipients(TaoGroupMembership membership, string ownAccountId, bool sealForBot)
    {
        var input = new JsonObject
        {
            ["membership"] = JsonSerializer.SerializeToNode(membership, Json),
            ["own_account_id"] = ownAccountId,
            ["seal_for_bot"] = sealForBot,
        };
        ThrowIfError(TaoGroupsNative.Recipients(input.ToJsonString(), out var output, out var error), error);
        return JsonSerializer.Deserialize<List<string>>(ReadAndFree(output)) ?? [];
    }

    /** `addressed_to` of a message: the members picked in the `@` suggestion, plus the bot in its thread; never the sender. */
    internal static IReadOnlyList<string> AddressedTo(string senderAccountId, IEnumerable<string> mentioned, string? botAccountId, TaoGroupMessageRef? threadRoot)
    {
        var input = new JsonObject
        {
            ["sender_account_id"] = senderAccountId,
            ["mentioned"] = JsonSerializer.SerializeToNode(mentioned.ToList(), Json),
            ["bot_account_id"] = botAccountId,
            ["thread_root"] = threadRoot is null ? null : JsonSerializer.SerializeToNode(threadRoot, Json),
        };
        ThrowIfError(TaoGroupsNative.AddressedTo(input.ToJsonString(), out var output, out var error), error);
        return JsonSerializer.Deserialize<List<string>>(ReadAndFree(output)) ?? [];
    }

    /** The `history` array of the bot's copy: the group after the last message somebody else addressed to the bot. */
    internal static JsonArray BotHistory(IEnumerable<TaoGroupTimelineItem> timeline, string? botAccountId)
    {
        var items = new JsonArray();
        foreach (var item in timeline)
        {
            var node = new JsonObject
            {
                ["client_message_id"] = item.ClientMessageId,
                ["author_account_id"] = item.AuthorAccountId,
                ["sent_at"] = item.SentAt,
                ["text"] = item.Text,
                ["addressed_to"] = JsonSerializer.SerializeToNode(item.AddressedTo.ToList(), Json),
                ["deleted"] = item.Deleted,
            };
            if (!string.IsNullOrEmpty(item.ThreadRootId)) node["thread_root_id"] = item.ThreadRootId;
            if (!string.IsNullOrEmpty(item.AttachmentsJson)) node["attachments"] = JsonNode.Parse(item.AttachmentsJson);
            items.Add(node);
        }
        var input = new JsonObject { ["timeline"] = items, ["bot_account_id"] = botAccountId };
        ThrowIfError(TaoGroupsNative.BotHistory(input.ToJsonString(), out var output, out var error), error);
        return JsonNode.Parse(ReadAndFree(output))?.AsArray() ?? [];
    }

    /** The admin signs a revision (title trimmed, people sorted and deduplicated by the core). */
    internal static TaoGroupDocument Sign(TaoIdentityHandle identity, TaoGroupDocument document)
    {
        ThrowIfError(TaoGroupsNative.SignDocument(identity, JsonSerializer.Serialize(document with { Signature = null }, Json), out var output, out var error), error);
        return JsonSerializer.Deserialize<TaoGroupDocument>(ReadAndFree(output)) ?? throw new InvalidOperationException("The Rust core returned an empty group document.");
    }

    /** This account's leave statement against <paramref name="revision"/>. */
    internal static TaoGroupLeave SignLeave(TaoIdentityHandle identity, string groupId, long revision, long issuedAt)
    {
        var input = new JsonObject { ["group_id"] = groupId, ["revision"] = revision, ["issued_at"] = issuedAt };
        ThrowIfError(TaoGroupsNative.SignLeave(identity, input.ToJsonString(), out var output, out var error), error);
        return JsonSerializer.Deserialize<TaoGroupLeave>(ReadAndFree(output)) ?? throw new InvalidOperationException("The Rust core returned an empty leave statement.");
    }

    // ---- the client model ----

    /** The payload's `chat`, or null. */
    internal static string? PayloadChat(string plaintext)
    {
        try
        {
            using var json = JsonDocument.Parse(plaintext);
            return json.RootElement.ValueKind == JsonValueKind.Object && json.RootElement.TryGetProperty("chat", out var chat)
                && chat.ValueKind == JsonValueKind.String ? chat.GetString() : null;
        }
        catch (JsonException) { return null; }
    }

    /**
     * A payload for <paramref name="groupId"/>: `chat` set, the 1:1 sync fields gone, and `addressed_to` on a message
     * (docs/group-chats.md §5.4) when it addresses anyone. A reaction, edit or delete is addressed by its target.
     */
    internal static string Payload(string json, string groupId, IReadOnlyList<string>? addressedTo = null)
    {
        var root = JsonNode.Parse(json)?.AsObject() ?? throw new InvalidDataException("Invalid group payload.");
        root["chat"] = groupId;
        root.Remove("sync_recipient_account_id");
        root.Remove("sync_server_sequence");
        root.Remove("history");
        root.Remove("addressed_to");
        if (root["kind"]?.GetValue<string>() == MessageKind && addressedTo is { Count: > 0 })
            root["addressed_to"] = new JsonArray(addressedTo.Select(id => (JsonNode)JsonValue.Create(id)!).ToArray());
        return root.ToJsonString();
    }

    /** The bot's copy of a message addressed to it: the same payload with the history package. */
    internal static string WithHistory(string payload, JsonArray history)
    {
        var root = JsonNode.Parse(payload)!.AsObject();
        root["history"] = history;
        return root.ToJsonString();
    }

    /** What a payload names: its kind, `client_message_id`, `addressed_to`, a reaction's or edit's target, a thread root. */
    internal static (string? Kind, string? ClientMessageId, List<string> AddressedTo, string? Target, string? ThreadRoot) Describe(string plaintext)
    {
        try
        {
            using var json = JsonDocument.Parse(plaintext);
            var root = json.RootElement;
            string? Text(string field) => root.TryGetProperty(field, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
            var addressed = root.TryGetProperty("addressed_to", out var list) && list.ValueKind == JsonValueKind.Array
                ? list.EnumerateArray().Where(item => item.ValueKind == JsonValueKind.String).Select(item => item.GetString()!).Distinct(StringComparer.Ordinal).Take(1000).ToList()
                : [];
            return (Text("kind"), Text("client_message_id"), addressed, Text("target_client_message_id"), Text("thread_root_id"));
        }
        catch (JsonException) { return (null, null, [], null, null); }
    }

    /**
     * Seal only missing copies (as TaoWe.Prepare): every recipient without one gets the payload — the bot its own — sealed
     * with the group's chat_id; a copy for an account no longer among the recipients is dropped unless the broker took it.
     */
    internal static TaoGroupPending Prepare(TaoGroupPending pending, IReadOnlyList<TaoGroupRecipient> recipients, string? botAccountId,
        TaoIdentityHandle identity, string deviceId, string ownId)
    {
        var copies = pending.Copies.ToDictionary(copy => copy.GetProperty("recipient_account_id").GetString()!, StringComparer.Ordinal);
        foreach (var recipient in recipients)
        {
            if (copies.ContainsKey(recipient.AccountId) || pending.Accepted.Any(item => item.RecipientAccountId == recipient.AccountId)) continue;
            var payload = recipient.AccountId == botAccountId ? pending.BotPayload ?? pending.Payload : pending.Payload;
            var envelope = TaoCore.CreateMessageEnvelopeJson(identity, deviceId, recipient.AccountId, recipient.EncryptionPublicKey,
                payload, !pending.Notify || recipient.AccountId == ownId || recipient.AccountId == botAccountId ? "suppress" : "notify", pending.GroupId);
            using var json = JsonDocument.Parse(envelope);
            copies[recipient.AccountId] = json.RootElement.Clone();
        }
        var ids = recipients.Select(recipient => recipient.AccountId).ToHashSet(StringComparer.Ordinal);
        return pending with { Copies = copies.Where(pair => ids.Contains(pair.Key)).Select(pair => pair.Value).ToList() };
    }

    /**
     * Whether a copy from <paramref name="sender"/> at <paramref name="serverSequence"/> belongs in the group: this account's
     * own copy always (it is outgoing); anyone else only when it was a member when the broker stored the copy.
     */
    internal static bool Admits(TaoStoredGroup group, string sender, string ownId, long? serverSequence)
    {
        if (sender == ownId) return true;
        if (serverSequence is not { } sequence) return group.Member && (group.Membership.Members.Contains(sender) || group.Membership.BotAccountId == sender);
        var revisions = group.Revisions.Count > 0 ? group.Revisions : [new TaoGroupRevision(group.Document, group.AfterSequence)];
        return MemberAt(sender, sequence, revisions, group.LeaveRecords);
    }

    /**
     * Checks what the broker hands over for one group (docs/group-chats.md §4.1, §6.2; docs/protocol.md "Handing over to a
     * new admin") against what this device holds: the latest document by rules 1–4 and hand-over, the leaves against it and,
     * when given, the whole chain. Returns the group to store (null when nothing may be stored) and the decision on the latest document.
     */
    internal static (TaoStoredGroup? Group, string Decision) Check(TaoStoredGroup? stored, TaoGroupWire wire, TaoGroupChain? chain,
        Func<string, TaoGroupSigner?> signerOf, string? serverAdminPin, string ownId, long knownSequence = 0,
        IReadOnlySet<string>? formerServerAdmins = null)
    {
        var document = wire.Document;
        if (document.GroupId != wire.GroupId || (stored is not null && stored.GroupId != wire.GroupId)) return (stored, "invalid");
        if (signerOf(document.AdminAccountId) is not { } admin) return (stored, "invalid");
        var previousAdmin = stored is not null && stored.Document.AdminAccountId != document.AdminAccountId
            ? signerOf(stored.Document.AdminAccountId) : null;
        var pinFor = formerServerAdmins?.Contains(document.AdminAccountId) == true ? document.AdminAccountId : serverAdminPin;
        // A group accepted from another admin keeps that admin as its own: rule 3 is for new groups only.
        var decision = Decision(document, admin, stored?.Document, stored is null ? pinFor : null, previousAdmin);
        var proven = decision == "hand_over"
            || (decision is "other_group_admin" or "invalid" && chain is not null && ChainProves(wire.GroupId, document, chain.Revisions, stored?.Document, signerOf));
        if (!proven && decision is not ("apply" or "foreign_admin" or "same")) return (stored, decision);
        var checkedChain = chain is not null ? CheckedChain(wire.GroupId, document, chain.Revisions, signerOf) : [];
        bool KnownAdmin(string accountId)
        {
            if (string.IsNullOrEmpty(serverAdminPin)) return true;
            var (pin, former) = FollowPin(serverAdminPin, formerServerAdmins ?? new HashSet<string>(StringComparer.Ordinal), checkedChain);
            return pin == accountId || former.Contains(accountId);
        }
        var foreign = proven
            ? (stored is not null ? stored.ForeignAdmin && !KnownAdmin(document.AdminAccountId) : !KnownAdmin(document.AdminAccountId))
            : decision is "apply" or "same" ? stored?.ForeignAdmin ?? false
            : true;
        // docs/protocol.md "Retired keys": a leave applied here before stays without a check — its leaver may have reissued
        // its keys since; a new one holds only under the leaver's current key.
        var storedLeaves = new HashSet<TaoGroupLeave>((stored?.Leaves ?? []).Concat((stored?.LeaveRecords ?? []).Select(record => record.Statement)));
        var leaves = (wire.Leaves ?? []).Where(leave => leave.Revision == document.Revision && (leave.GroupId is null || leave.GroupId == wire.GroupId)
                && (storedLeaves.Contains(leave) || signerOf(leave.AccountId) is { } leaver && VerifyLeaveCurrent(wire.GroupId, leave, leaver)))
            .DistinctBy(leave => leave.AccountId).ToList();
        var revisions = stored?.Revisions.ToList() ?? [];
        var leaveRecords = stored?.LeaveRecords.ToList() ?? [];
        if (chain is not null)
        {
            revisions = checkedChain.Concat(revisions)
                .Where(record => record.Document.Revision <= document.Revision)
                .DistinctBy(record => record.Document.Revision)
                .OrderBy(record => record.Document.Revision)
                .ToList();
            leaveRecords = chain.Leaves.Where(record => (record.Statement.GroupId is null || record.Statement.GroupId == wire.GroupId)
                    && signerOf(record.Statement.AccountId) is { } leaver && VerifyLeave(wire.GroupId, record.Statement, leaver))
                .Concat(leaveRecords)
                .DistinctBy(record => (record.Statement.AccountId, record.Statement.Revision)).ToList();
        }
        revisions.RemoveAll(record => record.Document.Revision >= document.Revision);
        revisions.Add(new TaoGroupRevision(document, wire.AfterSequence));
        // A leave the chain did not bring (it could not be read): in force from what this device holds now, so no copy it
        // already took is judged again, until the chain says exactly.
        foreach (var leave in leaves.Where(leave => !leaveRecords.Any(record => record.Statement.AccountId == leave.AccountId && record.Statement.Revision == leave.Revision)))
            leaveRecords.Add(new TaoGroupLeaveRecord(leave, Math.Max(wire.AfterSequence, knownSequence)));
        var hints = (wire.Members ?? []).GroupBy(member => member.AccountId, StringComparer.Ordinal).ToDictionary(group => group.Key, group => group.First(), StringComparer.Ordinal);
        var names = new Dictionary<string, string>(stored?.Names ?? [], StringComparer.Ordinal);
        var kinds = new Dictionary<string, string>(stored?.Kinds ?? [], StringComparer.Ordinal);
        foreach (var (id, member) in hints)
        {
            if (!string.IsNullOrWhiteSpace(member.DisplayName)) names[id] = member.DisplayName!;
            if (!string.IsNullOrWhiteSpace(member.Kind)) kinds[id] = member.Kind!;
        }
        // docs/protocol.md "Reading groups": a deleted account has no keys and is left out of the hint.
        var deleted = document.People.Append(document.Bot).OfType<string>().Where(id => id != ownId && !hints.ContainsKey(id)).ToList();
        var frozen = hints.Values.Where(member => member.Frozen == true).Select(member => member.AccountId).ToList();
        var lastListing = revisions.Where(record => record.Document.People.Contains(ownId, StringComparer.Ordinal))
            .Select(record => record.Document.Revision).DefaultIfEmpty(0).Max();
        var left = !wire.Member && (stored?.Left == true
            || leaveRecords.Any(record => record.Statement.AccountId == ownId && record.Statement.Revision == lastListing)
            || leaves.Any(leave => leave.AccountId == ownId));
        var group = new TaoStoredGroup(wire.GroupId, document, leaves, revisions, leaveRecords, names, deleted, frozen, wire.Member,
            ForeignAdmin: foreign, Left: left, AfterSequence: wire.AfterSequence,
            Unsealable: stored?.Unsealable, Kinds: kinds);
        return (group, proven ? "hand_over" : decision);
    }

    /**
     * The revisions of a chain that hold, up to <paramref name="target"/> (docs/protocol.md "Handing over to a new admin"):
     * walking back from it, each one its own admin signed, and another admin's only right before its hand-over, which that
     * admin signed; <paramref name="target"/> is always in.
     */
    internal static List<TaoGroupRevision> CheckedChain(string groupId, TaoGroupDocument target, IEnumerable<TaoGroupRevision> revisions,
        Func<string, TaoGroupSigner?> signerOf)
    {
        var byNumber = new Dictionary<long, TaoGroupRevision>();
        foreach (var record in revisions)
        {
            if (record.Document.GroupId == groupId && record.Document.Revision <= target.Revision)
                byNumber[record.Document.Revision] = record;
        }
        var targetHash = Hash(target);
        if (!byNumber.TryGetValue(target.Revision, out var existing) || Hash(existing.Document) != targetHash)
            byNumber[target.Revision] = new TaoGroupRevision(target, existing?.AfterSequence ?? 0);
        var kept = new List<TaoGroupRevision>();
        foreach (var number in byNumber.Keys.OrderByDescending(n => n))
        {
            var record = byNumber[number];
            var later = kept.Count > 0 ? kept[^1].Document : null;
            bool holds;
            if (later is null)
            {
                holds = true;
            }
            else if (later.AdminAccountId == record.Document.AdminAccountId)
            {
                var key = signerOf(record.Document.AdminAccountId);
                holds = (later.Revision != number + 1 || later.Previous == Hash(record.Document))
                    && key is not null && VerifyDocument(record.Document, key);
            }
            else
            {
                var key = signerOf(record.Document.AdminAccountId);
                holds = key is not null && IsHandOver(later, record.Document)
                    && VerifyHandOver(later, record.Document, key)
                    && VerifyDocument(record.Document, key);
            }
            if (holds) kept.Add(record);
        }
        kept.Reverse();
        return kept;
    }

    /**
     * Whether a chain proves <paramref name="target"/>, which the device could not check alone (a hand-over, or the revisions
     * after one): the checked chain reaches the revision before it — and the one applied here, when there is one.
     */
    internal static bool ChainProves(string groupId, TaoGroupDocument target, IEnumerable<TaoGroupRevision> revisions,
        TaoGroupDocument? applied, Func<string, TaoGroupSigner?> signerOf)
    {
        var checkedChain = CheckedChain(groupId, target, revisions, signerOf);
        var before = checkedChain.FirstOrDefault(record => record.Document.Revision == target.Revision - 1)?.Document;
        if (before is null) return false;
        // docs/protocol.md "Retired keys": the chain's older revisions are checked as history (any key of the admin's chain);
        // the target, the latest, by the strict decision against the revision before it — under its signer's current key.
        // A hand-over is the previous admin's signature: the new admin's key is not asked for.
        var targetHolds = before.AdminAccountId != target.AdminAccountId
            ? signerOf(before.AdminAccountId) is { } prevKey
                && Decision(target, signerOf(target.AdminAccountId) ?? new TaoGroupSigner("", null), before, null, prevKey) == "hand_over"
            : signerOf(target.AdminAccountId) is { } ownKey && Decision(target, ownKey, before, null) == "apply";
        if (!targetHolds) return false;
        if (applied is null) return true;
        var appliedHash = Hash(applied);
        return checkedChain.Any(record => Hash(record.Document) == appliedHash);
    }

    /** The server admin pin moved along the hand-overs of a checked chain: a hand-over from the pinned admin pins the new one. */
    internal static (string? ServerAdmin, HashSet<string> FormerServerAdmins) FollowPin(
        string? serverAdminPin, IReadOnlySet<string> formerServerAdmins, IEnumerable<TaoGroupRevision> revisions)
    {
        var pin = serverAdminPin;
        var former = new HashSet<string>(formerServerAdmins, StringComparer.Ordinal);
        var ordered = revisions.OrderBy(record => record.Document.Revision).ToList();
        for (var i = 1; i < ordered.Count; i++)
        {
            var before = ordered[i - 1].Document;
            var after = ordered[i].Document;
            if (after.Revision == before.Revision + 1 && after.AdminAccountId != before.AdminAccountId && pin == before.AdminAccountId)
            {
                former.Add(before.AdminAccountId);
                pin = after.AdminAccountId;
                former.Remove(after.AdminAccountId);
            }
        }
        return (pin, former);
    }

    /**
     * The unsigned hand-over of a group (docs/protocol.md "Handing over to a new admin"): the next revision naming
     * <paramref name="newAdmin"/>, with its effective members (leavers and deleted out) and its bot unless gone; null when
     * nobody would be left in an unarchived group.
     */
    internal static TaoGroupDocument? PrepareGroupHandOver(TaoStoredGroup group, string newAdmin, long now)
    {
        var membership = group.Membership;
        if (membership.Members.Count == 0 && !group.Document.Archived) return null;
        var current = group.Document;
        return current with
        {
            Revision = current.Revision + 1,
            Previous = Hash(current),
            AdminAccountId = newAdmin,
            Members = membership.Members.OrderBy(id => id, StringComparer.Ordinal).ToList(),
            BotAccountId = membership.BotAccountId,
            IssuedAt = Math.Max(now, current.IssuedAt + 1),
            Signature = null,
        };
    }

    /** The unsigned hand-over of We: its people, less those the broker no longer names when this account is in We. */
    internal static TaoGroupDocument PrepareWeHandOver(TaoGroupDocument applied, TaoWeState state, string newAdmin, long now)
    {
        var named = state.Members.Select(member => member.AccountId).ToHashSet(StringComparer.Ordinal);
        var members = state.Member ? applied.People.Where(named.Contains).ToList() : applied.People.ToList();
        return applied with
        {
            Revision = applied.Revision + 1,
            Previous = Hash(applied),
            AdminAccountId = newAdmin,
            Members = members.OrderBy(id => id, StringComparer.Ordinal).ToList(),
            IssuedAt = Math.Max(now, applied.IssuedAt + 1),
            Signature = null,
        };
    }

    /**
     * We's system lines from its signed lists (docs/client.md "We's signed member list"): who came in and who went at each
     * revision after the first, and a hand-over. The first list draws nothing: it signed a We that was already there.
     */
    internal static IReadOnlyList<TaoGroupSystemLine> WeSystemLines(IEnumerable<TaoGroupRevision> revisions, Func<string, string> nameOf)
    {
        var lines = new List<TaoGroupSystemLine>();
        var ordered = revisions.OrderBy(record => record.Document.Revision).ToList();
        string Names(IEnumerable<string> ids) => string.Join(", ", ids.Select(nameOf).OrderBy(n => n, StringComparer.CurrentCultureIgnoreCase));
        for (var i = 1; i < ordered.Count; i++)
        {
            var before = ordered[i - 1].Document;
            var record = ordered[i];
            var document = record.Document;
            if (document.Revision != before.Revision + 1) continue;
            var id = $"sys:we:{document.Revision}";
            if (document.AdminAccountId != before.AdminAccountId)
                lines.Add(new(id + ":handover", record.AfterSequence, document.IssuedAt, TaoText.Get("we_sys_handed_over", nameOf(document.AdminAccountId))));
            var beforeSet = before.People.ToHashSet(StringComparer.Ordinal);
            var nowSet = document.People.ToHashSet(StringComparer.Ordinal);
            var added = document.People.Where(account => !beforeSet.Contains(account)).ToList();
            var removed = before.People.Where(account => !nowSet.Contains(account)).ToList();
            if (added.Count > 0) lines.Add(new(id + ":added", record.AfterSequence, document.IssuedAt, TaoText.Get("we_sys_joined", Names(added))));
            if (removed.Count > 0) lines.Add(new(id + ":removed", record.AfterSequence, document.IssuedAt, TaoText.Get("we_sys_removed", Names(removed))));
        }
        return lines.OrderBy(line => line.AfterSequence).ThenBy(line => line.IssuedAt).ToList();
    }

    /**
     * The system lines of a group (docs/group-chats.md §6.2): drawn by the client from the signed revisions and leaves at
     * their after_sequence — the group made, who came and went, a new title, archived and open again. Nobody's unread.
     */
    internal static IReadOnlyList<TaoGroupSystemLine> SystemLines(TaoStoredGroup group, Func<string, string> nameOf)
    {
        var lines = new List<TaoGroupSystemLine>();
        TaoGroupDocument? previous = null;
        string Names(IEnumerable<string> ids) => string.Join(", ", ids.Select(nameOf));
        foreach (var record in group.Revisions.OrderBy(record => record.Document.Revision))
        {
            var document = record.Document;
            var id = $"sys:{group.GroupId}:{document.Revision}";
            if (previous is null)
            {
                if (document.Revision == 1) lines.Add(new(id + ":created", record.AfterSequence, document.IssuedAt, TaoText.Get("group_sys_created")));
                previous = document;
                continue;
            }
            var before = previous.People.Append(previous.Bot).OfType<string>().ToHashSet(StringComparer.Ordinal);
            var now = document.People.Append(document.Bot).OfType<string>().ToHashSet(StringComparer.Ordinal);
            // A leaver already has its own line; the revision that drops it does not say it again.
            var leftBefore = group.LeaveRecords.Where(leave => leave.Statement.Revision == previous.Revision).Select(leave => leave.Statement.AccountId).ToHashSet(StringComparer.Ordinal);
            var added = now.Where(account => !before.Contains(account)).ToList();
            var removed = before.Where(account => !now.Contains(account) && !leftBefore.Contains(account)).ToList();
            if (document.AdminAccountId != previous.AdminAccountId)
                lines.Add(new(id + ":handover", record.AfterSequence, document.IssuedAt, TaoText.Get("group_sys_handed_over", nameOf(document.AdminAccountId))));
            if (added.Count > 0) lines.Add(new(id + ":added", record.AfterSequence, document.IssuedAt, TaoText.Get("group_sys_added", Names(added))));
            if (removed.Count > 0) lines.Add(new(id + ":removed", record.AfterSequence, document.IssuedAt, TaoText.Get("group_sys_removed", Names(removed))));
            if (document.Title != previous.Title) lines.Add(new(id + ":title", record.AfterSequence, document.IssuedAt, TaoText.Get("group_sys_renamed", document.Title)));
            if (document.Archived != previous.Archived)
                lines.Add(new(id + ":archive", record.AfterSequence, document.IssuedAt, TaoText.Get(document.Archived ? "group_sys_archived" : "group_sys_unarchived")));
            previous = document;
        }
        foreach (var leave in group.LeaveRecords)
            lines.Add(new($"sys:{group.GroupId}:leave:{leave.Statement.AccountId}:{leave.Statement.Revision}", leave.AfterSequence,
                leave.Statement.IssuedAt, TaoText.Get("group_sys_left", nameOf(leave.Statement.AccountId))));
        return lines.OrderBy(line => line.AfterSequence).ThenBy(line => line.IssuedAt).ToList();
    }

    /**
     * The revision the admin's client issues by itself (docs/group-chats.md §6.2): the next one without the accounts that
     * left against the latest revision and without deleted ones; null when there is nothing to drop.
     */
    internal static TaoGroupDocument? Cleanup(TaoStoredGroup group, long issuedAt)
    {
        var gone = group.Leaves.Where(leave => leave.Revision == group.Document.Revision).Select(leave => leave.AccountId)
            .Concat(group.Deleted).ToHashSet(StringComparer.Ordinal);
        if (!gone.Any(group.Document.Lists)) return null;
        var people = group.Document.People.Where(account => !gone.Contains(account)).ToList();
        var bot = group.Document.Bot is { } current && !gone.Contains(current) ? current : null;
        // A group that is not archived keeps at least one person: emptying one is the admin's own decision (archive).
        if (people.Count == 0 && !group.Document.Archived) return null;
        return Next(group.Document, issuedAt) with { Members = people, BotAccountId = bot };
    }

    /** The next revision of <paramref name="document"/>, unsigned: its revision + 1 and `previous` its hash. */
    internal static TaoGroupDocument Next(TaoGroupDocument document, long issuedAt) =>
        document with { Revision = document.Revision + 1, Previous = Hash(document), IssuedAt = issuedAt, Signature = null };

    /** Revision 1 of a new group, unsigned. */
    internal static TaoGroupDocument First(string adminAccountId, string title, IEnumerable<string> people, string? botAccountId, long issuedAt) =>
        new(NewId(), 1, "", adminAccountId, title.Trim(), false, people.Distinct(StringComparer.Ordinal).OrderBy(id => id, StringComparer.Ordinal).ToList(),
            string.IsNullOrEmpty(botAccountId) ? null : botAccountId, issuedAt, null);

    /** A revision record of GET …/revisions: the document's fields and after_sequence side by side. */
    internal static TaoGroupRevision ReadRevision(JsonElement element) =>
        new(element.Deserialize<TaoGroupDocument>() ?? throw new InvalidDataException("Invalid group revision."),
            element.TryGetProperty("after_sequence", out var after) && after.ValueKind == JsonValueKind.Number ? after.GetInt64() : 0);

    internal static TaoGroupLeaveRecord ReadLeave(JsonElement element) =>
        new(element.Deserialize<TaoGroupLeave>() ?? throw new InvalidDataException("Invalid group leave."),
            element.TryGetProperty("after_sequence", out var after) && after.ValueKind == JsonValueKind.Number ? after.GetInt64() : 0);

    private static JsonObject Flatten(JsonNode node, long afterSequence)
    {
        var record = node.AsObject();
        record["after_sequence"] = afterSequence;
        return record;
    }

    private static JsonNode? Chain(string? keyChainJson) => string.IsNullOrEmpty(keyChainJson) ? null : JsonNode.Parse(keyChainJson);

    private delegate int FlagCall(string input, out int result, out IntPtr error);

    private static bool Flag(FlagCall call, JsonObject input)
    {
        ThrowIfError(call(input.ToJsonString(), out var result, out var error), error);
        return result == 1;
    }

    private static string ReadAndFree(IntPtr value)
    {
        try { return Marshal.PtrToStringUTF8(value) ?? throw new InvalidOperationException("The Rust core returned a null string."); }
        finally { TaoCoreNative.FreeString(value); }
    }

    private static void ThrowIfError(int status, IntPtr error)
    {
        var message = error == IntPtr.Zero ? null : Marshal.PtrToStringUTF8(error);
        if (error != IntPtr.Zero) TaoCoreNative.FreeString(error);
        if (status != 0) throw new InvalidOperationException(message ?? "Unknown Rust core error.");
    }
}

/** tao-core's group functions (include/tao_core.h, docs/group-chats.md §6.1). */
internal static class TaoGroupsNative
{
    private const string Library = "tao_core";

    [DllImport(Library, EntryPoint = "tao_group_new_id", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int NewId(out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_title_valid", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TitleValid([MarshalAs(UnmanagedType.LPUTF8Str)] string title, out int result, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_document_canonical_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DocumentCanonical([MarshalAs(UnmanagedType.LPUTF8Str)] string documentJson, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_document_hash_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DocumentHash([MarshalAs(UnmanagedType.LPUTF8Str)] string documentJson, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_document_verify_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DocumentVerify([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out int result, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_leave_verify_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int LeaveVerify([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out int result, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_leave_verify_current_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int LeaveVerifyCurrent([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out int result, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_document_decision_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DocumentDecision([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_effective_membership_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int EffectiveMembership([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_chat_route_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ChatRoute([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_member_at_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int MemberAt([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out int result, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_we_member_at_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int WeMemberAt([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out int result, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_hand_over_verify_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int HandOverVerify([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out int result, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_is_hand_over_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int IsHandOver([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out int result, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_seals_for_bot_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int SealsForBot([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out int result, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_recipients_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int Recipients([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_addressed_to_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int AddressedTo([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_group_bot_history_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int BotHistory([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_sign_group_document_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int SignDocument(TaoIdentityHandle identity, [MarshalAs(UnmanagedType.LPUTF8Str)] string documentJson, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_sign_group_leave_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int SignLeave(TaoIdentityHandle identity, [MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_sign_group_again_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int SignAgain(TaoIdentityHandle identity, [MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_sign_group_hand_over_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int SignHandOver(TaoIdentityHandle identity, [MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);
}
