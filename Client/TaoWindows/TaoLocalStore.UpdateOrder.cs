using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace TaoWindows;

/**
 * docs/protocol.md "The order of updates" in the store: every retained edit and reaction keeps its key
 * (`order_at`, `order_id`), and a stream its progress (`stream_order`: the next `seq`, the deltas waiting for a gap, and
 * whether `done` came). A row kept before them has none: an edit or reaction is keyed by its envelope's time and transport
 * id, and a stream goes on as before.
 */
internal sealed partial class TaoLocalStore
{
    private static async Task InitializeUpdateOrderAsync(SqliteConnection connection, CancellationToken cancellationToken)
    {
        await AddColumnIfMissingAsync(connection, "retained_message_controls", "order_at", cancellationToken, "INTEGER");
        await AddColumnIfMissingAsync(connection, "retained_message_controls", "order_id", cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            CREATE TABLE IF NOT EXISTS stream_order (
                message_id TEXT PRIMARY KEY,
                next_seq INTEGER NOT NULL DEFAULT 1,
                waiting_json TEXT,
                done INTEGER NOT NULL DEFAULT 0
            );
            """;
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    /**
     * One stream envelope (docs/protocol.md "Streaming", "The order of updates"): a repeat of its transport id is dropped;
     * a delta with <paramref name="seq"/> applies in order from 1 — an early one waits for the gap, a repeated number is
     * dropped — and one without applies as it arrives; `done` applies once, with its whole text when it carries one
     * (<paramref name="text"/> null keeps what was streamed), and nothing of the stream applies after it. A stream into a
     * message of another chat or author is ignored.
     */
    internal async Task ApplyStreamUpdateAsync(
        string transportMessageId,
        string targetMessageId,
        string contactId,
        string direction,
        string state,
        string? text,
        long sentAt,
        long? serverSequence,
        long? seq = null,
        CancellationToken cancellationToken = default)
    {
        if (direction is not ("incoming" or "outgoing")) throw new ArgumentOutOfRangeException(nameof(direction));
        if (state is not ("append" or "done")) throw new ArgumentOutOfRangeException(nameof(state));

        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        await using (var markProcessed = connection.CreateCommand())
        {
            markProcessed.Transaction = transaction;
            markProcessed.CommandText = "INSERT OR IGNORE INTO processed_stream_updates(message_id) VALUES($messageId);";
            markProcessed.Parameters.AddWithValue("$messageId", transportMessageId);
            if (await markProcessed.ExecuteNonQueryAsync(cancellationToken) == 0
                || await IsDeletedAsync(connection, transaction, contactId, [targetMessageId], cancellationToken))
            {
                await transaction.CommitAsync(cancellationToken);
                return;
            }
        }

        // The message the stream writes into, when there is one: only its own chat and author write into it.
        var foreign = false;
        await using (var owner = connection.CreateCommand())
        {
            owner.Transaction = transaction;
            owner.CommandText = "SELECT contact_id, direction FROM messages WHERE message_id = $messageId;";
            owner.Parameters.AddWithValue("$messageId", targetMessageId);
            await using var reader = await owner.ExecuteReaderAsync(cancellationToken);
            if (await reader.ReadAsync(cancellationToken))
                foreign = reader.GetString(0) != contactId || reader.GetString(1) != direction;
        }
        if (foreign)
        {
            await transaction.CommitAsync(cancellationToken);
            return;
        }

        long nextSeq = 1;
        var waiting = new Dictionary<long, string>();
        var done = false;
        await using (var progress = connection.CreateCommand())
        {
            progress.Transaction = transaction;
            progress.CommandText = "SELECT next_seq, tsl_open('stream_order.waiting_json', waiting_json), done FROM stream_order WHERE message_id = $messageId;";
            progress.Parameters.AddWithValue("$messageId", targetMessageId);
            await using var reader = await progress.ExecuteReaderAsync(cancellationToken);
            if (await reader.ReadAsync(cancellationToken))
            {
                nextSeq = Math.Max(1, reader.GetInt64(0));
                if (!reader.IsDBNull(1))
                {
                    try { waiting = JsonSerializer.Deserialize<Dictionary<long, string>>(reader.GetString(1)) ?? []; }
                    catch (JsonException) { waiting = []; }
                }
                done = reader.GetInt64(2) != 0;
            }
        }
        // Nothing of a finished stream applies: neither a late delta nor another done.
        if (done)
        {
            await transaction.CommitAsync(cancellationToken);
            return;
        }

        string? appended;
        if (state == "done")
        {
            appended = null;
            await SaveStreamOrderAsync(connection, transaction, targetMessageId, nextSeq, null, true, cancellationToken);
        }
        else if (seq is { } number)
        {
            if (TaoUpdateOrder.Delta(nextSeq, waiting, number, text ?? "") is not { } step)
            {
                await transaction.CommitAsync(cancellationToken);
                return;
            }
            await SaveStreamOrderAsync(connection, transaction, targetMessageId, step.NextSeq,
                step.Waiting.Count == 0 ? null : JsonSerializer.Serialize(step.Waiting), false, cancellationToken);
            appended = step.Appended;
            // A delta that only waits for the gap before it writes nothing yet.
            if (appended.Length == 0)
            {
                await transaction.CommitAsync(cancellationToken);
                return;
            }
        }
        else appended = text ?? "";

        await using (var update = connection.CreateCommand())
        {
            update.Transaction = transaction;
            update.CommandText = """
                INSERT INTO messages(message_id, contact_id, direction, text, sent_at, server_sequence, status)
                VALUES($messageId, $contactId, $direction, tsl_seal('messages.text', $text), $sentAt, $serverSequence, $status)
                ON CONFLICT(message_id) DO UPDATE SET
                    text = CASE WHEN $state = 'done' THEN
                            CASE WHEN $hasText THEN excluded.text ELSE messages.text END
                        ELSE tsl_seal('messages.text', tsl_open('messages.text', messages.text) || $text) END,
                    server_sequence = COALESCE(messages.server_sequence, excluded.server_sequence)
                WHERE messages.contact_id = excluded.contact_id
                    AND messages.direction = excluded.direction;
                """;
            update.Parameters.AddWithValue("$messageId", targetMessageId);
            update.Parameters.AddWithValue("$contactId", contactId);
            update.Parameters.AddWithValue("$direction", direction);
            update.Parameters.AddWithValue("$text", state == "done" ? text ?? "" : appended ?? "");
            update.Parameters.AddWithValue("$hasText", state == "done" && text is not null ? 1 : 0);
            update.Parameters.AddWithValue("$sentAt", TaoTimestamp.Milliseconds(sentAt));
            update.Parameters.AddWithValue("$serverSequence", (object?)serverSequence ?? DBNull.Value);
            update.Parameters.AddWithValue("$status", direction == "outgoing" ? "sent" : "received");
            update.Parameters.AddWithValue("$state", state);
            await update.ExecuteNonQueryAsync(cancellationToken);
        }
        await ProjectRetainedControlsAsync(connection, transaction, contactId, cancellationToken);
        await transaction.CommitAsync(cancellationToken);
    }

    private static async Task SaveStreamOrderAsync(SqliteConnection connection, SqliteTransaction transaction, string messageId,
        long nextSeq, string? waitingJson, bool done, CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = """
            INSERT INTO stream_order(message_id, next_seq, waiting_json, done)
            VALUES($messageId, $nextSeq, tsl_seal('stream_order.waiting_json', $waiting), $done)
            ON CONFLICT(message_id) DO UPDATE SET next_seq = excluded.next_seq, waiting_json = excluded.waiting_json, done = excluded.done;
            """;
        command.Parameters.AddWithValue("$messageId", messageId);
        command.Parameters.AddWithValue("$nextSeq", nextSeq);
        command.Parameters.AddWithValue("$waiting", (object?)waitingJson ?? DBNull.Value);
        command.Parameters.AddWithValue("$done", done ? 1 : 0);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    /** Whether a stream into <paramref name="messageId"/> has finished (its `done` came): nothing of it applies any more. */
    internal async Task<bool> IsStreamDoneAsync(string messageId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT done FROM stream_order WHERE message_id = $messageId;";
        command.Parameters.AddWithValue("$messageId", messageId);
        return await command.ExecuteScalarAsync(cancellationToken) is long value && value != 0;
    }
}
