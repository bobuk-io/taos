using System.Net;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TaoWindows;

/**
 * The unsigned deletion keys (docs/protocol.md "Messages"): beside the encrypted payload, so the broker can find
 * every copy of a message, and every reaction, edit and stream chunk for it, when someone deletes it. Beside them
 * `file_ids` (schema 27): the encrypted files a message's attachments point at, so the broker knows which files are
 * still used (docs/protocol.md "Orphan files").
 */
internal static class TaoDeletionKeys
{
    /** At most this many `file_ids` per envelope; the broker refuses more. */
    internal const int MaxFileIds = 32;

    internal static bool IsValid(string? id) => id is { Length: >= 1 and <= 128 }
        && id.All(character => char.IsAsciiLetterOrDigit(character) || character is '.' or '_' or ':' or '-');

    /** An encrypted file's id: exactly 32 lowercase hex digits. */
    internal static bool IsFileId(string? id) => id is { Length: 32 } && id.All(character => char.IsAsciiDigit(character) || character is >= 'a' and <= 'f');

    /**
     * A message names itself (a thread reply its root too), a reaction, edit or stream chunk its target; nothing
     * else carries a key. A message whose attachments point at encrypted files names them in `file_ids` — the real
     * message, its self-sync copy, a Saved message and every We copy alike; nothing else carries them.
     */
    internal static string Attach(string envelopeJson, string plaintext)
    {
        var (keys, fileIds) = Hints(plaintext);
        if (keys.Count == 0 && fileIds.Count == 0) return envelopeJson;
        // docs/protocol.md "Messages", `supersede`: a live location's update replaces the earlier ones of its share.
        var supersedes = keys.Any(key => key.Field == "target_client_message_id") && TaoLocationUpdate.Read(plaintext) is { Stopped: false };
        // Ids hold only JSON-safe characters, so they are spliced in instead of reparsing an envelope that may
        // carry megabytes of inline attachment.
        var start = envelopeJson.IndexOf('{');
        if (start < 0) throw new InvalidDataException("The Rust core returned an invalid message envelope.");
        var empty = envelopeJson.AsSpan(start + 1).TrimStart().StartsWith("}");
        var fields = keys.Select(key => $"\"{key.Field}\":\"{key.Id}\"").ToList();
        if (fileIds.Count > 0) fields.Add("\"file_ids\":[" + string.Join(",", fileIds.Select(id => $"\"{id}\"")) + "]");
        if (supersedes) fields.Add("\"supersede\":\"location\"");
        return envelopeJson.Insert(start + 1, string.Join(",", fields) + (empty ? "" : ","));
    }

    /** The `blob.file_id`s a message payload's attachments point at, in order, without repeats, at most 32. */
    internal static IReadOnlyList<string> FileIds(string plaintext) => Hints(plaintext).FileIds;

    private static (IReadOnlyList<(string Field, string Id)> Keys, IReadOnlyList<string> FileIds) Hints(string plaintext)
    {
        if (!plaintext.StartsWith('{')) return ([], []);
        try
        {
            using var json = JsonDocument.Parse(plaintext);
            var root = json.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return ([], []);
            string? Text(string field) => root.TryGetProperty(field, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
            var kind = Text("kind");
            var fields = kind switch
            {
                "tao-silence-message" => new[] { "client_message_id", "thread_root_id" },
                "tao-silence-reaction" or "tao-silence-edit" or "tao-silence-stream" or TaoLocationUpdate.Kind => new[] { "target_client_message_id" },
                _ => Array.Empty<string>()
            };
            var keys = fields.Select(field => (Field: field, Id: Text(field))).Where(key => IsValid(key.Id))
                .Select(key => (key.Field, key.Id!)).ToList();
            // A file in parts (docs/protocol.md "Big files in parts") names every part, in order.
            static string? Id(JsonElement element) => element.ValueKind == JsonValueKind.Object && element.TryGetProperty("file_id", out var id)
                && id.ValueKind == JsonValueKind.String ? id.GetString() : null;
            var fileIds = kind == "tao-silence-message" && root.TryGetProperty("attachments", out var attachments)
                && attachments.ValueKind == JsonValueKind.Array
                ? attachments.EnumerateArray()
                    .SelectMany(attachment => attachment.ValueKind == JsonValueKind.Object && attachment.TryGetProperty("blob", out var blob)
                        && blob.ValueKind == JsonValueKind.Object
                        ? blob.TryGetProperty("parts", out var parts) && parts.ValueKind == JsonValueKind.Array && parts.GetArrayLength() > 0
                            ? parts.EnumerateArray().Select(Id).ToList()
                            : new List<string?> { Id(blob) }
                        : new List<string?>())
                    .Where(IsFileId).Select(id => id!).Distinct(StringComparer.Ordinal).Take(MaxFileIds).ToList()
                : [];
            return (keys, fileIds);
        }
        catch (JsonException) { return ([], []); }
    }
}

/** One message a deletion removed from the store, with what the broker needs to find its copies. */
internal sealed record TaoDeletedMessage(
    string MessageId,
    string? ClientMessageId,
    string? TransportMessageId,
    bool WasPending,
    IReadOnlyList<TaoBlobDescriptor> Files)
{
    /** A tombstone names a message by the id reactions and edits target. */
    internal IEnumerable<string> TargetIds => new[] { MessageId, ClientMessageId }.OfType<string>().Distinct(StringComparer.Ordinal);
}

/** What a deletion did in one chat; NewlyDeleted is false when every id was already remembered (a replayed tombstone). */
internal sealed record TaoDeletionResult(string ContactId, IReadOnlyList<TaoDeletedMessage> Removed, bool NewlyDeleted);

/** A deletion the outbox still owes the broker: each column is cleared once the broker has accepted that step. */
internal sealed record TaoPendingDeletion(
    string DeletionId,
    string ContactId,
    string? PeerEnvelopeJson,
    string? SyncEnvelopeJson,
    string? RouteJson,
    long CreatedAt);

/** A direct-chat or Saved tombstone this client applies: the chat it belongs to and the ids it names. */
internal sealed record TaoTombstone(string ContactId, IReadOnlyList<string> TargetIds);

/** Deleting messages, always for both sides (docs/protocol.md "Deleting Messages"). */
internal static class TaoMessageDeletion
{
    internal const string Capability = "message-delete";
    internal const int MaxIds = 500;

    internal static string TombstonePayload(IReadOnlyList<string> targetIds, long deletedAt, string? syncRecipientAccountId) =>
        JsonSerializer.Serialize(new TaoDeletePayload("v1", "tao-silence-delete", targetIds, deletedAt, syncRecipientAccountId));

    /**
     * The chat a tombstone removes from: its sender's, or on a self-sync copy the chat it names. A We tombstone
     * (payload `chat`) belongs to We, which this client does not have.
     */
    internal static TaoTombstone? Read(MessageEnvelope envelope, string plaintext, bool isSelf)
    {
        if (!plaintext.StartsWith('{')) return null;
        try
        {
            using var json = JsonDocument.Parse(plaintext);
            var root = json.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return null;
            string? Text(string field) => root.TryGetProperty(field, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
            if (Text("version") != "v1" || Text("kind") != "tao-silence-delete" || root.TryGetProperty("chat", out _)
                || !root.TryGetProperty("target_client_message_ids", out var targets) || targets.ValueKind != JsonValueKind.Array) return null;
            var ids = targets.EnumerateArray().Where(target => target.ValueKind == JsonValueKind.String)
                .Select(target => target.GetString()!).Where(id => id.Length is > 0 and <= 128)
                .Distinct(StringComparer.Ordinal).Take(MaxIds).ToList();
            var contactId = isSelf ? Text("sync_recipient_account_id") : envelope.SenderAccountId;
            return ids.Count == 0 || string.IsNullOrEmpty(contactId) ? null : new TaoTombstone(contactId, ids);
        }
        catch (JsonException) { return null; }
    }

    /**
     * The tombstones and the broker call for removed messages the broker had accepted; a pending one is only
     * dropped. A direct chat tells the peer and this account's other devices; Saved Messages only the latter.
     */
    internal static IReadOnlyList<TaoPendingDeletion> Plan(TaoIdentityHandle identity, string deviceId, PublicIdentity own,
        string contactId, string contactEncryptionPublicKey, IReadOnlyList<TaoDeletedMessage> removed, long deletedAt)
    {
        var saved = contactId == own.AccountId;
        // We and a group (docs/group-chats.md §5.6): the tombstone goes to every member through the chat's own send.
        if (TaoGroups.IsSharedChat(contactId))
        {
            return removed.Where(message => !message.WasPending).Chunk(MaxIds / 2).Select(batch =>
            {
                var targets = batch.SelectMany(message => message.TargetIds).Distinct(StringComparer.Ordinal).ToList();
                var payload = contactId == TaoWe.ChatId ? TaoWe.Payload(TombstonePayload(targets, deletedAt, null))
                    : TaoGroups.Payload(TombstonePayload(targets, deletedAt, null), contactId);
                var envelope = TaoCore.CreateMessageEnvelopeJson(identity, deviceId, own.AccountId, own.EncryptionPublicKey, payload, "suppress");
                var route = JsonSerializer.Serialize(new { chat_id = contactId, client_message_ids = targets,
                    message_ids = batch.Select(message => message.TransportMessageId).OfType<string>().ToList(),
                    file_ids = batch.SelectMany(message => message.Files).SelectMany(file => file.FileIds).Distinct().ToList() });
                return new TaoPendingDeletion(Guid.NewGuid().ToString("N"), contactId, null, envelope, route, deletedAt);
            }).ToList();
        }
        var plans = new List<TaoPendingDeletion>();
        // A message has at most two target ids, so a batch stays within the broker's 500 per list.
        foreach (var batch in removed.Where(message => !message.WasPending).Chunk(MaxIds / 2))
        {
            var targets = batch.SelectMany(message => message.TargetIds).Distinct(StringComparer.Ordinal).ToList();
            var peer = saved ? null : TaoCore.CreateMessageEnvelopeJson(identity, deviceId, contactId, contactEncryptionPublicKey,
                TombstonePayload(targets, deletedAt, null), "suppress");
            var sync = saved
                ? TaoSavedMessages.CreateEnvelope(identity, deviceId, TombstonePayload(targets, deletedAt, null))
                : TaoCore.CreateMessageEnvelopeJson(identity, deviceId, own.AccountId, own.EncryptionPublicKey,
                    TombstonePayload(targets, deletedAt, contactId), "suppress");
            plans.Add(new TaoPendingDeletion(Guid.NewGuid().ToString("N"), contactId, peer, sync, RouteBody(contactId, batch), deletedAt));
        }
        return plans;
    }

    /**
     * POST /v1/messages/delete: every target id (a transport id too, so reactions keyed by it go as well) and the
     * transport ids this device knows, which are all that find a copy sent before deletion keys existed.
     */
    internal static string RouteBody(string peerAccountId, IReadOnlyCollection<TaoDeletedMessage> messages) =>
        JsonSerializer.Serialize(new TaoDeleteRequest(
            peerAccountId,
            messages.SelectMany(message => message.TargetIds).Where(TaoDeletionKeys.IsValid).Distinct(StringComparer.Ordinal).Take(MaxIds).ToList(),
            messages.SelectMany(message => new[] { message.TransportMessageId, message.ClientMessageId is null ? message.MessageId : null })
                .Where(TaoDeletionKeys.IsValid).Select(id => id!).Distinct(StringComparer.Ordinal).Take(MaxIds).ToList(),
            messages.SelectMany(message => message.Files).SelectMany(file => file.FileIds).Distinct(StringComparer.Ordinal).Take(MaxIds).ToList()));

    /**
     * Sends what each queued deletion still owes. Every step retries on its own until the broker accepts it; one
     * the broker refuses for good (a 4xx other than 401/408/425/429) is dropped, since resending cannot change it.
     * Returns the first failure, after trying everything else.
     */
    internal static async Task<Exception?> FlushAsync(TaoLocalStore store, TaoServerClient server, string ownAccountId,
        CancellationToken cancellationToken = default, Func<string, Task>? queueWe = null, Func<string, string, Task>? queueGroup = null)
    {
        Exception? failure = null;
        foreach (var deletion in await store.GetPendingDeletionsAsync(cancellationToken))
        {
            async Task StepAsync(TaoDeletionStep step, string? body, Func<string, Task> send)
            {
                if (body is null) return;
                try { await send(body); }
                catch (HttpRequestException error) when (IsPermanent(error.StatusCode)) { }
                catch (Exception error) { failure ??= error; return; }
                await store.CompleteDeletionStepAsync(deletion.DeletionId, step, cancellationToken);
            }

            await StepAsync(TaoDeletionStep.Peer, deletion.PeerEnvelopeJson, async envelope =>
            {
                await server.RequestSubscriptionAsync(deletion.ContactId, cancellationToken: cancellationToken);
                await server.SendEnvelopeAsync(envelope, cancellationToken);
            });
            await StepAsync(TaoDeletionStep.Sync, deletion.SyncEnvelopeJson, async envelope =>
            {
                if (deletion.ContactId == TaoWe.ChatId)
                {
                    if (queueWe is null) throw new InvalidOperationException("We deletion sender is not configured.");
                    await queueWe(envelope);
                }
                else if (TaoGroups.IsGroupId(deletion.ContactId))
                {
                    if (queueGroup is null) throw new InvalidOperationException("Group deletion sender is not configured.");
                    await queueGroup(deletion.ContactId, envelope);
                }
                else if (deletion.ContactId == ownAccountId) await server.SendSavedEnvelopeAsync(envelope, cancellationToken);
                else await server.SendEnvelopeAsync(envelope, cancellationToken);
            });
            await StepAsync(TaoDeletionStep.Route, deletion.RouteJson, body => server.DeleteMessagesAsync(body, cancellationToken));
        }
        return failure;
    }

    private static bool IsPermanent(HttpStatusCode? status) => (int?)status is >= 400 and < 500 and not (401 or 408 or 425 or 429);

    private sealed record TaoDeletePayload(
        [property: JsonPropertyName("version")] string Version,
        [property: JsonPropertyName("kind")] string Kind,
        [property: JsonPropertyName("target_client_message_ids")] IReadOnlyList<string> TargetClientMessageIds,
        [property: JsonPropertyName("deleted_at")] long DeletedAt,
        [property: JsonPropertyName("sync_recipient_account_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
        string? SyncRecipientAccountId);

    private sealed record TaoDeleteRequest(
        [property: JsonPropertyName("peer_account_id")] string PeerAccountId,
        [property: JsonPropertyName("client_message_ids")] IReadOnlyList<string> ClientMessageIds,
        [property: JsonPropertyName("message_ids")] IReadOnlyList<string> MessageIds,
        [property: JsonPropertyName("file_ids")] IReadOnlyList<string> FileIds);
}

internal enum TaoDeletionStep { Peer, Sync, Route }
