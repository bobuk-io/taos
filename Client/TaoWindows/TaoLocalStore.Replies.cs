using System.Text.Json;

namespace TaoWindows;

internal sealed partial class TaoLocalStore
{
    internal async Task SaveReplyAsync(string messageId, TaoReplyTo? replyTo, CancellationToken cancellationToken = default)
    {
        if (replyTo is null) return;
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "CREATE TABLE IF NOT EXISTS message_replies(message_id TEXT PRIMARY KEY, reply_to_json TEXT NOT NULL);";
        await command.ExecuteNonQueryAsync(cancellationToken);
        command.CommandText = "INSERT OR IGNORE INTO message_replies(message_id, reply_to_json) VALUES($id, tsl_seal('message_replies.reply_to_json', $reply));";
        command.Parameters.AddWithValue("$id", messageId);
        command.Parameters.AddWithValue("$reply", JsonSerializer.Serialize(replyTo));
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    internal async Task<TaoReplyTo?> GetReplyAsync(string messageId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "CREATE TABLE IF NOT EXISTS message_replies(message_id TEXT PRIMARY KEY, reply_to_json TEXT NOT NULL);";
        await command.ExecuteNonQueryAsync(cancellationToken);
        command.CommandText = "SELECT tsl_open('message_replies.reply_to_json', reply_to_json) FROM message_replies WHERE message_id = $id;";
        command.Parameters.AddWithValue("$id", messageId);
        return await command.ExecuteScalarAsync(cancellationToken) is string json ? JsonSerializer.Deserialize<TaoReplyTo>(json) : null;
    }

    internal async Task<Dictionary<string, TaoReplyTo>> GetRepliesAsync(string contactId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "CREATE TABLE IF NOT EXISTS message_replies(message_id TEXT PRIMARY KEY, reply_to_json TEXT NOT NULL);";
        await command.ExecuteNonQueryAsync(cancellationToken);
        command.CommandText = """
            SELECT r.message_id, tsl_open('message_replies.reply_to_json', r.reply_to_json)
            FROM message_replies r
            JOIN messages m ON m.message_id = r.message_id
            WHERE m.contact_id = $contactId;
            """;
        command.Parameters.AddWithValue("$contactId", contactId);
        var map = new Dictionary<string, TaoReplyTo>(StringComparer.Ordinal);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        while (await reader.ReadAsync(cancellationToken))
        {
            if (!reader.IsDBNull(1) && JsonSerializer.Deserialize<TaoReplyTo>(reader.GetString(1)) is { } reply)
                map[reader.GetString(0)] = reply;
        }
        return map;
    }

    /** Returns true if <paramref name="targetId"/> exists in another chat than <paramref name="contactId"/>. */
    internal async Task<bool> IsMessageInOtherChatAsync(string contactId, string targetId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT EXISTS(
                SELECT 1 FROM messages m
                LEFT JOIN message_aliases a ON a.message_id = m.message_id
                WHERE m.contact_id != $contactId
                  AND (m.message_id = $targetId OR a.client_message_id = $targetId OR a.transport_message_id = $targetId)
            );
            """;
        command.Parameters.AddWithValue("$contactId", contactId);
        command.Parameters.AddWithValue("$targetId", targetId);
        return Convert.ToInt64(await command.ExecuteScalarAsync(cancellationToken)) != 0;
    }
}
