using Microsoft.Data.Sqlite;

namespace TaoWindows;

internal sealed partial class TaoLocalStore
{
    private async Task EnsureReadStateAsync(SqliteConnection connection)
    {
        await using var command = connection.CreateCommand();
        command.CommandText = """
            CREATE TABLE IF NOT EXISTS local_read_state(chat_id TEXT PRIMARY KEY, position INTEGER NOT NULL DEFAULT 0, unread INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS unread_messages(message_id TEXT PRIMARY KEY, quiet INTEGER NOT NULL DEFAULT 0);
            """;
        await command.ExecuteNonQueryAsync();
    }

    internal async Task TrackUnreadAsync(string messageId, bool quiet)
    {
        await using var connection = await OpenAsync(default);
        await EnsureReadStateAsync(connection);
        await using var command = connection.CreateCommand();
        command.CommandText = "INSERT OR REPLACE INTO unread_messages(message_id,quiet) VALUES($id,$quiet)";
        command.Parameters.AddWithValue("$id", messageId);
        command.Parameters.AddWithValue("$quiet", quiet);
        await command.ExecuteNonQueryAsync();
    }

    internal async Task ApplyReadPositionAsync(string chatId, long position, bool unread = false)
    {
        await using var connection = await OpenAsync(default);
        await EnsureReadStateAsync(connection);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            INSERT INTO local_read_state(chat_id,position,unread) VALUES($chat,$position,$unread)
            ON CONFLICT(chat_id) DO UPDATE SET position=MAX(position,excluded.position),unread=excluded.unread;
            """;
        command.Parameters.AddWithValue("$chat", chatId);
        command.Parameters.AddWithValue("$position", position);
        command.Parameters.AddWithValue("$unread", unread);
        await command.ExecuteNonQueryAsync();
    }

    /** Whether the chat holds an unread request for a secret, up to <paramref name="upTo"/> (all of the chat when null). */
    internal async Task<bool> HasUnreadSecretAsync(string chatId, long? upTo)
    {
        await using var connection = await OpenAsync(default);
        await EnsureReadStateAsync(connection);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT EXISTS(SELECT 1 FROM messages m JOIN message_secret_requests s ON s.message_id=m.message_id
                WHERE m.contact_id=$chat AND m.direction='incoming'
                  AND NOT EXISTS(SELECT 1 FROM answered_secret_requests a WHERE a.request_id=s.request_id)
                  AND m.server_sequence > COALESCE((SELECT position FROM local_read_state WHERE chat_id=$chat),0)
                  AND ($upTo IS NULL OR m.server_sequence <= $upTo));
            """;
        command.Parameters.AddWithValue("$chat", chatId);
        command.Parameters.AddWithValue("$upTo", (object?)upTo ?? DBNull.Value);
        return Convert.ToInt64(await command.ExecuteScalarAsync()) != 0;
    }

    internal async Task<(int Count, string? Anchor)> GetUnreadAsync(string chatId)
    {
        await using var connection = await OpenAsync(default);
        await EnsureReadStateAsync(connection);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT m.message_id FROM messages m
            LEFT JOIN unread_messages u ON u.message_id=m.message_id
            WHERE m.contact_id=$chat AND m.direction='incoming' AND COALESCE(u.quiet,0)=0
              AND m.server_sequence > COALESCE((SELECT position FROM local_read_state WHERE chat_id=$chat),0)
            ORDER BY m.server_sequence;
            """;
        command.Parameters.AddWithValue("$chat", chatId);
        int count = 0; string? anchor = null;
        await using (var reader = await command.ExecuteReaderAsync())
            while (await reader.ReadAsync()) { anchor ??= reader.GetString(0); count++; }
        command.CommandText = "SELECT unread FROM local_read_state WHERE chat_id=$chat";
        var manual = Convert.ToInt32(await command.ExecuteScalarAsync() ?? 0) != 0;
        return (Math.Max(count, manual ? 1 : 0), anchor);
    }
}
