using System.Text.Json;

namespace TaoWindows;

internal sealed partial class TaoLocalStore
{
    internal async Task SaveForwardAsync(string messageId, TaoForwardedFrom? author)
    {
        if (author is null) return;
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "CREATE TABLE IF NOT EXISTS message_forwards(message_id TEXT PRIMARY KEY,author_json TEXT NOT NULL)";
        await command.ExecuteNonQueryAsync();
        command.CommandText = "INSERT OR IGNORE INTO message_forwards(message_id,author_json) VALUES($id,tsl_seal('message_forwards.author_json',$author))";
        command.Parameters.AddWithValue("$id", messageId);
        command.Parameters.AddWithValue("$author", JsonSerializer.Serialize(author));
        await command.ExecuteNonQueryAsync();
    }

    internal async Task<TaoForwardedFrom?> GetForwardAsync(string messageId)
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "CREATE TABLE IF NOT EXISTS message_forwards(message_id TEXT PRIMARY KEY,author_json TEXT NOT NULL)";
        await command.ExecuteNonQueryAsync();
        command.CommandText = "SELECT tsl_open('message_forwards.author_json',author_json) FROM message_forwards WHERE message_id=$id";
        command.Parameters.AddWithValue("$id", messageId);
        return await command.ExecuteScalarAsync() is string json ? JsonSerializer.Deserialize<TaoForwardedFrom>(json) : null;
    }
}
