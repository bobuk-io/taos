using Microsoft.Data.Sqlite;

namespace TaoWindows;

internal sealed partial class TaoLocalStore
{
    /**
     * docs/client.md "Inbox And Outgoing Messages": the server refused this message for good. It leaves the outbox and is
     * shown as not sent; its envelope stays with it, so Retry sends the same message under the same ids.
     */
    internal async Task MarkMessageFailedAsync(string messageId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = """
            UPDATE messages SET status = $failed WHERE message_id = $messageId AND direction = 'outgoing';
            DELETE FROM outbox WHERE message_id = $messageId;
            """;
        command.Parameters.AddWithValue("$messageId", messageId);
        command.Parameters.AddWithValue("$failed", TaoOutbox.FailedStatus);
        await command.ExecuteNonQueryAsync(cancellationToken);
        await transaction.CommitAsync(cancellationToken);
    }

    /** Queues a refused message again, behind whatever its chat queued since. False when it is not one (or was deleted). */
    internal async Task<bool> RetryMessageAsync(string messageId, long queuedAt, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = """
            INSERT OR IGNORE INTO outbox(message_id, contact_id, envelope_json, created_at, is_self_sync)
            SELECT message_id, contact_id, tsl_seal('outbox.envelope_json', tsl_open('messages.envelope_json', envelope_json)), $queuedAt, 0
            FROM messages WHERE message_id = $messageId AND status = $failed AND envelope_json IS NOT NULL;
            """;
        command.Parameters.AddWithValue("$messageId", messageId);
        command.Parameters.AddWithValue("$failed", TaoOutbox.FailedStatus);
        command.Parameters.AddWithValue("$queuedAt", queuedAt);
        if (await command.ExecuteNonQueryAsync(cancellationToken) == 0) return false;
        command.CommandText = "UPDATE messages SET status = 'pending' WHERE message_id = $messageId;";
        await command.ExecuteNonQueryAsync(cancellationToken);
        await transaction.CommitAsync(cancellationToken);
        return true;
    }
}
