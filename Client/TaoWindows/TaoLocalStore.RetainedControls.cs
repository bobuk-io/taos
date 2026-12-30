using Microsoft.Data.Sqlite;

namespace TaoWindows;

internal sealed partial class TaoLocalStore
{
    private static async Task InitializeRetainedControlsAsync(SqliteConnection connection, CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.CommandText = """
            CREATE TABLE IF NOT EXISTS retained_message_controls (
                control_id TEXT PRIMARY KEY, contact_id TEXT NOT NULL, target_id TEXT NOT NULL,
                kind TEXT NOT NULL, direction TEXT NOT NULL, reactor TEXT NOT NULL, emoji TEXT NOT NULL,
                text TEXT NOT NULL, active INTEGER NOT NULL, server_sequence INTEGER,
                sequence_floor INTEGER NOT NULL, sent_at INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS retained_controls_by_contact ON retained_message_controls(contact_id);
            """;
        // The retained control of every older stored reaction is carried forward with the local store's sealing
        // (TaoLocalStore.Sealing.cs, CarryLegacyRowsAsync).
        await command.ExecuteNonQueryAsync(cancellationToken);
        // docs/protocol.md "The order of updates": each control's key, and a stream's progress.
        await InitializeUpdateOrderAsync(connection, cancellationToken);
    }

    private async Task RetainControlAsync(string controlId, string contactId, string targetId, string kind,
        string direction, string reactor, string emoji, string text, bool active, long? sequence, long? sentAt, long? orderAt,
        CancellationToken cancellationToken)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        // A reaction or edit for a deleted message is dropped, not kept for a target that never comes back.
        if (await IsDeletedAsync(connection, transaction, contactId, [targetId], cancellationToken))
        {
            await transaction.CommitAsync(cancellationToken);
            return;
        }
        long floor = sequence ?? 0;
        if (sequence is null && controlId.StartsWith("local-", StringComparison.Ordinal))
        {
            // An optimistic local action is newer than already observed acceptance sequences, not future ones.
            await using var highWater = connection.CreateCommand();
            highWater.Transaction = transaction;
            highWater.CommandText = "SELECT MAX(n) FROM (SELECT MAX(server_sequence) n FROM messages UNION ALL SELECT MAX(sequence_floor) n FROM retained_message_controls);";
            var value = await highWater.ExecuteScalarAsync(cancellationToken);
            floor = value is null or DBNull ? 0 : Convert.ToInt64(value);
        }
        // docs/protocol.md "The order of updates": the key is (edited_at or reacted_at, else the envelope's sent_at; its
        // transport id), and "" for a change made on this PC.
        var time = sentAt.HasValue ? TaoTimestamp.Milliseconds(sentAt.Value) : DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var key = (At: orderAt.HasValue ? TaoTimestamp.Milliseconds(orderAt.Value) : time,
            Id: controlId.StartsWith("local-", StringComparison.Ordinal) ? "" : controlId);
        await using var insert = connection.CreateCommand();
        insert.Transaction = transaction;
        insert.CommandText = """
            INSERT INTO retained_message_controls(control_id, contact_id, target_id, kind, direction, reactor, emoji, text, active, server_sequence, sequence_floor, sent_at, order_at, order_id)
            VALUES($id, $contact, $target, $kind, $direction, $reactor, $emoji, tsl_seal('retained_message_controls.text', $text),
                $active, $sequence, $floor, $time, $orderAt, $orderId)
            ON CONFLICT(control_id) DO UPDATE SET server_sequence = excluded.server_sequence,
                sequence_floor = excluded.sequence_floor
            WHERE retained_message_controls.server_sequence IS NULL AND excluded.server_sequence IS NOT NULL;
            """;
        insert.Parameters.AddWithValue("$id", controlId); insert.Parameters.AddWithValue("$contact", contactId);
        insert.Parameters.AddWithValue("$target", targetId); insert.Parameters.AddWithValue("$kind", kind);
        insert.Parameters.AddWithValue("$direction", direction); insert.Parameters.AddWithValue("$reactor", reactor);
        insert.Parameters.AddWithValue("$emoji", emoji); insert.Parameters.AddWithValue("$text", text);
        insert.Parameters.AddWithValue("$active", active ? 1 : 0);
        insert.Parameters.AddWithValue("$sequence", (object?)sequence ?? DBNull.Value);
        insert.Parameters.AddWithValue("$floor", floor);
        insert.Parameters.AddWithValue("$time", time);
        insert.Parameters.AddWithValue("$orderAt", key.At);
        insert.Parameters.AddWithValue("$orderId", key.Id);
        await insert.ExecuteNonQueryAsync(cancellationToken);
        await ProjectRetainedControlsAsync(connection, transaction, contactId, cancellationToken);
        await transaction.CommitAsync(cancellationToken);
    }

    private sealed record RetainedControl(string Target, string Kind, string Direction, string Reactor, string Emoji, string Text, bool Active,
        long OrderAt, string OrderId);
    private static async Task ProjectRetainedControlsAsync(SqliteConnection connection, SqliteTransaction transaction,
        string contactId, CancellationToken cancellationToken)
    {
        await using var query = connection.CreateCommand();
        query.Transaction = transaction;
        // docs/protocol.md "The order of updates": by key — (t, transport id), the id compared byte for byte (SQLite's
        // BINARY collation on UTF-8) — then as stored. A row kept before the keys is keyed by its time and its id ("" for a
        // change made here).
        query.CommandText = """
            SELECT target_id, kind, direction, reactor, emoji,
                CASE WHEN kind = 'edit' THEN tsl_open('retained_message_controls.text', text) ELSE '' END, active,
                COALESCE(order_at, sent_at) AS key_at,
                COALESCE(order_id, CASE WHEN control_id LIKE 'local-%' THEN '' ELSE control_id END) AS key_id
            FROM retained_message_controls
            WHERE contact_id = $contact
            ORDER BY key_at, key_id, rowid;
            """;
        query.Parameters.AddWithValue("$contact", contactId);
        var controls = new List<RetainedControl>();
        await using (var reader = await query.ExecuteReaderAsync(cancellationToken))
            while (await reader.ReadAsync(cancellationToken)) controls.Add(new(reader.GetString(0), reader.GetString(1), reader.GetString(2), reader.GetString(3),
                reader.GetString(4), reader.GetString(5), reader.GetBoolean(6), reader.GetInt64(7), reader.GetString(8)));
        // Replayed in key order, each one over what is before it: the edit with the greatest key stands, and per reactor and
        // emoji the latest add or remove (a remove a tombstone an older add never undoes). An equal key is the same update
        // again and changes nothing. Missing targets remain durable.
        var applied = new Dictionary<string, (long At, string Id)>(StringComparer.Ordinal);
        foreach (var control in controls)
        {
            var messageId = await ResolveTargetMessageIdAsync(connection, transaction, contactId, control.Target, cancellationToken);
            if (messageId is null) continue;
            var slot = control.Kind == "edit" ? $"edit\n{messageId}\n{control.Direction}" : $"reaction\n{messageId}\n{control.Reactor}\n{control.Emoji}";
            if (applied.TryGetValue(slot, out var last) && last.At == control.OrderAt && last.Id == control.OrderId) continue;
            applied[slot] = (control.OrderAt, control.OrderId);
            await using var update = connection.CreateCommand();
            update.Transaction = transaction;
            if (control.Kind == "edit")
            {
                update.CommandText = """
                    UPDATE messages SET text = tsl_seal('messages.text', $text)
                        WHERE message_id = $message AND contact_id = $contact AND direction = $direction;
                    INSERT OR IGNORE INTO message_edits(message_id) SELECT message_id FROM messages
                        WHERE message_id = $message AND contact_id = $contact AND direction = $direction;
                    """;
                update.Parameters.AddWithValue("$text", control.Text); update.Parameters.AddWithValue("$direction", control.Direction);
                update.Parameters.AddWithValue("$contact", contactId);
            }
            else
            {
                update.CommandText = control.Active
                    ? "INSERT OR IGNORE INTO message_reactions(message_id, reactor_account_id, emoji) VALUES($message, $reactor, $emoji);"
                    : "DELETE FROM message_reactions WHERE message_id = $message AND reactor_account_id = $reactor AND emoji = $emoji;";
                update.Parameters.AddWithValue("$reactor", control.Reactor); update.Parameters.AddWithValue("$emoji", control.Emoji);
            }
            update.Parameters.AddWithValue("$message", messageId);
            await update.ExecuteNonQueryAsync(cancellationToken);
        }
    }
}
