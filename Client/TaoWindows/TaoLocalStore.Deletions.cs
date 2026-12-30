using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace TaoWindows;

internal sealed partial class TaoLocalStore
{
    private static async Task InitializeDeletionsAsync(SqliteConnection connection, CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        // deleted_messages is the per-chat memory of deleted ids (every alias of a removed message too), so a
        // copy, reaction, edit, stream chunk or reply to a deleted root that arrives later is dropped. It is
        // never pruned: ids are random.
        command.CommandText = """
            CREATE TABLE IF NOT EXISTS deleted_messages (
                contact_id TEXT NOT NULL,
                target_id TEXT NOT NULL,
                PRIMARY KEY(contact_id, target_id)
            );
            CREATE TABLE IF NOT EXISTS pending_deletions (
                deletion_id TEXT PRIMARY KEY,
                contact_id TEXT NOT NULL,
                peer_envelope_json TEXT,
                sync_envelope_json TEXT,
                route_json TEXT,
                created_at INTEGER NOT NULL
            );
            """;
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    /**
     * Removes the targets from one chat, whoever wrote them, and remembers every id they had there. A thread goes
     * with its root: every message whose thread_root_id names a removed message (or a named id) goes too. With
     * <paramref name="plan"/> (a deletion made on this device) the tombstones and broker call it returns are
     * queued in the same transaction, so a deletion is never half-recorded.
     */
    internal async Task<TaoDeletionResult> ApplyDeletionAsync(
        string contactId,
        IReadOnlyCollection<string> targetIds,
        Func<IReadOnlyList<TaoDeletedMessage>, IReadOnlyList<TaoPendingDeletion>>? plan = null,
        CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        var forgotten = new HashSet<string>(targetIds.Where(id => id.Length > 0), StringComparer.Ordinal);
        var found = new Dictionary<string, (string? Client, string? Transport, bool Pending)>(StringComparer.Ordinal);
        var unresolved = new Queue<string>(forgotten);
        while (unresolved.TryDequeue(out var target))
        {
            await using var match = connection.CreateCommand();
            match.Transaction = transaction;
            // The message under any of its ids, and every reply whose root it is.
            match.CommandText = """
                SELECT m.message_id, a.client_message_id, a.transport_message_id, m.status FROM messages m
                LEFT JOIN message_aliases a ON a.message_id = m.message_id
                LEFT JOIN message_threads t ON t.message_id = m.message_id
                WHERE m.contact_id = $contactId
                    AND (m.message_id = $target OR a.client_message_id = $target OR a.transport_message_id = $target
                        OR t.thread_root_id = $target);
                """;
            match.Parameters.AddWithValue("$contactId", contactId);
            match.Parameters.AddWithValue("$target", target);
            await using var reader = await match.ExecuteReaderAsync(cancellationToken);
            while (await reader.ReadAsync(cancellationToken))
            {
                var client = reader.IsDBNull(1) ? null : reader.GetString(1);
                var transport = reader.IsDBNull(2) ? null : reader.GetString(2);
                found[reader.GetString(0)] = (client, transport, reader.GetString(3) is "pending" or TaoOutbox.FailedStatus);
                foreach (var id in new[] { reader.GetString(0), client, transport }.OfType<string>())
                    if (forgotten.Add(id)) unresolved.Enqueue(id);
            }
        }

        var removed = new List<TaoDeletedMessage>();
        foreach (var (messageId, ids) in found)
        {
            var files = new List<TaoBlobDescriptor>();
            await using (var attachments = connection.CreateCommand())
            {
                attachments.Transaction = transaction;
                attachments.CommandText = "SELECT tsl_open('message_attachments.blob_json', blob_json) FROM message_attachments WHERE message_id = $messageId AND blob_json IS NOT NULL;";
                attachments.Parameters.AddWithValue("$messageId", messageId);
                await using var reader = await attachments.ExecuteReaderAsync(cancellationToken);
                while (await reader.ReadAsync(cancellationToken))
                    if (JsonSerializer.Deserialize<TaoBlobDescriptor>(reader.GetString(0)) is { } blob) files.Add(blob);
            }
            removed.Add(new TaoDeletedMessage(messageId, ids.Client, ids.Transport, ids.Pending, files));
            await using var remove = connection.CreateCommand();
            remove.Transaction = transaction;
            remove.CommandText = """
                DELETE FROM message_reactions WHERE message_id = $messageId;
                DELETE FROM message_edits WHERE message_id = $messageId;
                DELETE FROM message_read_receipts WHERE message_id = $messageId;
                DELETE FROM sent_read_receipts WHERE message_id = $messageId;
                DELETE FROM message_aliases WHERE message_id = $messageId;
                DELETE FROM message_threads WHERE message_id = $messageId;
                DELETE FROM message_button_replies WHERE message_id = $messageId;
                DELETE FROM message_origins WHERE message_id = $messageId;
                DELETE FROM message_forwards WHERE message_id = $messageId;
                DELETE FROM message_calls WHERE message_id = $messageId;
                DELETE FROM message_call_summaries WHERE message_id = $messageId;
                DELETE FROM message_replies WHERE message_id = $messageId;
                DELETE FROM unread_messages WHERE message_id = $messageId;
                DELETE FROM message_attachments WHERE message_id = $messageId;
                DELETE FROM message_contact_cards WHERE message_id = $messageId;
                DELETE FROM message_locations WHERE message_id = $messageId;
                DELETE FROM answered_bot_messages WHERE message_id = $messageId;
                DELETE FROM answered_secret_requests WHERE request_id IN
                    (SELECT request_id FROM message_secret_requests WHERE message_id = $messageId);
                DELETE FROM message_secret_requests WHERE message_id = $messageId;
                DELETE FROM messages WHERE message_id = $messageId;
                DELETE FROM outbox WHERE message_id = $messageId;
                DELETE FROM thread_drafts WHERE chat_id = $contactId AND thread_root_id = $messageId;
                """;
            remove.Parameters.AddWithValue("$contactId", contactId);
            remove.Parameters.AddWithValue("$messageId", messageId);
            await remove.ExecuteNonQueryAsync(cancellationToken);
        }

        var newlyDeleted = false;
        foreach (var id in forgotten)
        {
            await using var remember = connection.CreateCommand();
            remember.Transaction = transaction;
            remember.CommandText = "INSERT OR IGNORE INTO deleted_messages(contact_id, target_id) VALUES($contactId, $id);";
            remember.Parameters.AddWithValue("$contactId", contactId);
            remember.Parameters.AddWithValue("$id", id);
            newlyDeleted |= await remember.ExecuteNonQueryAsync(cancellationToken) > 0;
            // Reactions and edits kept for it would otherwise be projected onto nothing forever.
            remember.CommandText = "DELETE FROM retained_message_controls WHERE contact_id = $contactId AND target_id = $id;";
            await remember.ExecuteNonQueryAsync(cancellationToken);
        }
        await DropQueuedCopiesAsync(connection, transaction, contactId, forgotten, cancellationToken);

        foreach (var pending in plan?.Invoke(removed) ?? [])
        {
            await using var queue = connection.CreateCommand();
            queue.Transaction = transaction;
            queue.CommandText = """
                INSERT INTO pending_deletions(deletion_id, contact_id, peer_envelope_json, sync_envelope_json, route_json, created_at)
                VALUES($id, $contactId, $peer, $sync, $route, $createdAt);
                """;
            queue.Parameters.AddWithValue("$id", pending.DeletionId);
            queue.Parameters.AddWithValue("$contactId", pending.ContactId);
            queue.Parameters.AddWithValue("$peer", (object?)pending.PeerEnvelopeJson ?? DBNull.Value);
            queue.Parameters.AddWithValue("$sync", (object?)pending.SyncEnvelopeJson ?? DBNull.Value);
            queue.Parameters.AddWithValue("$route", (object?)pending.RouteJson ?? DBNull.Value);
            queue.Parameters.AddWithValue("$createdAt", pending.CreatedAt);
            await queue.ExecuteNonQueryAsync(cancellationToken);
        }
        await transaction.CommitAsync(cancellationToken);
        return new TaoDeletionResult(contactId, removed, newlyDeleted);
    }

    /** A self-sync copy, Saved reaction or edit still queued for a deleted message (or a reply to it) would only bring it back. */
    private static async Task DropQueuedCopiesAsync(SqliteConnection connection, SqliteTransaction transaction,
        string contactId, IReadOnlySet<string> ids, CancellationToken cancellationToken)
    {
        var stale = new List<string>();
        await using (var queued = connection.CreateCommand())
        {
            queued.Transaction = transaction;
            queued.CommandText = "SELECT message_id, tsl_open('outbox.envelope_json', envelope_json) FROM outbox WHERE contact_id = $contactId;";
            queued.Parameters.AddWithValue("$contactId", contactId);
            await using var reader = await queued.ExecuteReaderAsync(cancellationToken);
            while (await reader.ReadAsync(cancellationToken))
            {
                try
                {
                    using var envelope = JsonDocument.Parse(reader.GetString(1));
                    if (envelope.RootElement.ValueKind != JsonValueKind.Object) continue;
                    foreach (var key in new[] { "client_message_id", "target_client_message_id", "thread_root_id" })
                        if (envelope.RootElement.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String
                            && ids.Contains(value.GetString()!)) stale.Add(reader.GetString(0));
                }
                catch (JsonException) { }
            }
        }
        foreach (var messageId in stale)
        {
            await using var remove = connection.CreateCommand();
            remove.Transaction = transaction;
            remove.CommandText = "DELETE FROM outbox WHERE message_id = $messageId;";
            remove.Parameters.AddWithValue("$messageId", messageId);
            await remove.ExecuteNonQueryAsync(cancellationToken);
        }
    }

    private static async Task<bool> IsDeletedAsync(SqliteConnection connection, SqliteTransaction transaction,
        string contactId, IEnumerable<string?> ids, CancellationToken cancellationToken)
    {
        foreach (var id in ids.OfType<string>().Distinct(StringComparer.Ordinal))
        {
            await using var command = connection.CreateCommand();
            command.Transaction = transaction;
            command.CommandText = "SELECT 1 FROM deleted_messages WHERE contact_id = $contactId AND target_id = $id;";
            command.Parameters.AddWithValue("$contactId", contactId);
            command.Parameters.AddWithValue("$id", id);
            if (await command.ExecuteScalarAsync(cancellationToken) is not null) return true;
        }
        return false;
    }

    internal async Task<IReadOnlySet<string>> GetDeletedMessageIdsAsync(string contactId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT target_id FROM deleted_messages WHERE contact_id = $contactId;";
        command.Parameters.AddWithValue("$contactId", contactId);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        var ids = new HashSet<string>(StringComparer.Ordinal);
        while (await reader.ReadAsync(cancellationToken)) ids.Add(reader.GetString(0));
        return ids;
    }

    internal async Task<IReadOnlyList<TaoPendingDeletion>> GetPendingDeletionsAsync(CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT deletion_id, contact_id, peer_envelope_json, sync_envelope_json, route_json, created_at
            FROM pending_deletions ORDER BY created_at, deletion_id;
            """;
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        var deletions = new List<TaoPendingDeletion>();
        while (await reader.ReadAsync(cancellationToken))
            deletions.Add(new TaoPendingDeletion(reader.GetString(0), reader.GetString(1),
                reader.IsDBNull(2) ? null : reader.GetString(2), reader.IsDBNull(3) ? null : reader.GetString(3),
                reader.IsDBNull(4) ? null : reader.GetString(4), reader.GetInt64(5)));
        return deletions;
    }

    internal async Task CompleteDeletionStepAsync(string deletionId, TaoDeletionStep step, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        var column = step switch
        {
            TaoDeletionStep.Peer => "peer_envelope_json",
            TaoDeletionStep.Sync => "sync_envelope_json",
            _ => "route_json"
        };
        command.CommandText = $"""
            UPDATE pending_deletions SET {column} = NULL WHERE deletion_id = $id;
            DELETE FROM pending_deletions WHERE deletion_id = $id
                AND peer_envelope_json IS NULL AND sync_envelope_json IS NULL AND route_json IS NULL;
            """;
        command.Parameters.AddWithValue("$id", deletionId);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }
}
