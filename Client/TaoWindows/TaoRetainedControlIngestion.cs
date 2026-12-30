using System.Text.Json;

namespace TaoWindows;

internal static class TaoRetainedControlIngestion
{
    /** Reactions, edits and tombstones, live or replayed; a tombstone returns what it removed. */
    internal static async Task<TaoDeletionResult?> ApplyAsync(TaoLocalStore store, MessageEnvelope envelope, string plaintext,
        bool isSelf, string ownAccountId, IReadOnlySet<string> contactIds, long? sequence)
    {
        using var json = JsonDocument.Parse(plaintext);
        var p = json.RootElement;
        string? Text(string field) => p.TryGetProperty(field, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
        if (Text("kind") == "tao-silence-delete")
        {
            // Only within the chat the tombstone belongs to; a delegate only ever writes into its own chat.
            return TaoMessageDeletion.Read(envelope, plaintext, isSelf) is { } tombstone && contactIds.Contains(tombstone.ContactId)
                && (envelope.DelegatedBy is null || (isSelf && tombstone.ContactId == envelope.DelegatedBy))
                    ? await store.ApplyDeletionAsync(tombstone.ContactId, tombstone.TargetIds)
                    : null;
        }
        if (Text("version") != "v1" || Text("target_client_message_id") is not { Length: > 0 } target) return null;
        var contact = isSelf ? Text("sync_recipient_account_id") : envelope.SenderAccountId;
        if (contact is null || !contactIds.Contains(contact) ||
            (envelope.DelegatedBy is not null && (!isSelf || contact != envelope.DelegatedBy))) return null;
        // docs/protocol.md "The order of updates": keyed by edited_at / reacted_at, else the envelope's sent_at.
        if (Text("kind") == "tao-silence-edit" && Text("text") is { } text)
            await store.ApplyEditAsync(envelope.MessageId, contact, target, isSelf ? "outgoing" : "incoming", text,
                serverSequence: sequence, sentAt: envelope.SentAt, orderAt: TaoUpdateOrder.Number(plaintext, "edited_at"));
        else if (Text("kind") == "tao-silence-reaction" && Text("emoji") is { Length: > 0 } emoji && Text("action") is "add" or "remove")
            await store.ApplyReactionAsync(envelope.MessageId, contact, target, isSelf ? ownAccountId : envelope.SenderAccountId,
                emoji, Text("action") == "add", serverSequence: sequence, sentAt: envelope.SentAt, orderAt: TaoUpdateOrder.Number(plaintext, "reacted_at"));
        return null;
    }
}
