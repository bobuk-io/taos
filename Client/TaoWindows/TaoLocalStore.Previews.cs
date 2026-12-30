using System.Text;

namespace TaoWindows;

/** docs/client.md "Link previews": what this PC keeps of them, sealed, and the messages whose sender asked for none. */
internal sealed partial class TaoLocalStore
{
    internal const long PreviewsLimit = 50L * 1024 * 1024;

    private const string PreviewTables = """
        CREATE TABLE IF NOT EXISTS link_previews(key TEXT PRIMARY KEY, value TEXT NOT NULL, bytes INTEGER NOT NULL, used_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS no_link_preview(message_id TEXT PRIMARY KEY);
        """;

    /** A kept preview, noted as used now. */
    internal async Task<string?> GetPreviewAsync(string key, long nowMs, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            UPDATE link_previews SET used_at = $now WHERE key = $key;
            SELECT tsl_open('link_previews.value', value) FROM link_previews WHERE key = $key;
            """;
        command.Parameters.AddWithValue("$key", key);
        command.Parameters.AddWithValue("$now", nowMs);
        return await command.ExecuteScalarAsync(cancellationToken) as string;
    }

    /** Keeps one; the least recently used go once all take more than <paramref name="limit"/> bytes. */
    internal async Task SavePreviewAsync(string key, string value, long nowMs, long limit = PreviewsLimit, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            INSERT OR REPLACE INTO link_previews(key, value, bytes, used_at) VALUES($key, tsl_seal('link_previews.value', $value), $bytes, $now);
            DELETE FROM link_previews WHERE key IN (
                SELECT key FROM (SELECT key, SUM(bytes) OVER (ORDER BY used_at DESC, key) AS total FROM link_previews) WHERE total > $limit);
            """;
        command.Parameters.AddWithValue("$key", key);
        command.Parameters.AddWithValue("$value", value);
        command.Parameters.AddWithValue("$bytes", (long)Encoding.UTF8.GetByteCount(value));
        command.Parameters.AddWithValue("$now", nowMs);
        command.Parameters.AddWithValue("$limit", limit);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    internal async Task ClearPreviewsAsync(CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "DELETE FROM link_previews;";
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    internal async Task SaveNoPreviewAsync(string messageId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "INSERT OR IGNORE INTO no_link_preview(message_id) VALUES($id);";
        command.Parameters.AddWithValue("$id", messageId);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    internal async Task<HashSet<string>> GetNoPreviewAsync(CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT message_id FROM no_link_preview;";
        var ids = new HashSet<string>(StringComparer.Ordinal);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        while (await reader.ReadAsync(cancellationToken)) ids.Add(reader.GetString(0));
        return ids;
    }
}
