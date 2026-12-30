namespace TaoWindows;

internal sealed partial class TaoLocalStore
{
    // docs/group-chats.md §6.2: the groups this device holds, their queued copies and the authors of their messages,
    // account/server-scoped with the rest of the store and sealed like We's. Pending copies are durable before any I/O.
    internal async Task SetGroupDataAsync(string key, string? value)
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "CREATE TABLE IF NOT EXISTS group_state(key TEXT PRIMARY KEY,value TEXT NOT NULL)";
        await command.ExecuteNonQueryAsync();
        command.CommandText = value is null ? "DELETE FROM group_state WHERE key=$key" : "INSERT OR REPLACE INTO group_state(key,value) VALUES($key,tsl_seal('group_state.value',$value))";
        command.Parameters.AddWithValue("$key", key);
        if (value is not null) command.Parameters.AddWithValue("$value", value);
        await command.ExecuteNonQueryAsync();
    }

    internal async Task<Dictionary<string, string>> GetGroupDataAsync(string prefix)
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "CREATE TABLE IF NOT EXISTS group_state(key TEXT PRIMARY KEY,value TEXT NOT NULL)";
        await command.ExecuteNonQueryAsync();
        command.CommandText = "SELECT key,tsl_open('group_state.value',value) FROM group_state WHERE substr(key,1,length($prefix))=$prefix";
        command.Parameters.AddWithValue("$prefix", prefix);
        var result = new Dictionary<string, string>(StringComparer.Ordinal);
        await using var reader = await command.ExecuteReaderAsync();
        while (await reader.ReadAsync()) result[reader.GetString(0)] = reader.GetString(1);
        return result;
    }

    /** Everything this device keeps of one group, its messages and its draft included (docs/group-chats.md §6.2, leaving). */
    internal async Task RemoveGroupChatAsync(string groupId)
    {
        await using (var connection = await OpenAsync(default))
        {
            await using var command = connection.CreateCommand();
            command.CommandText = "CREATE TABLE IF NOT EXISTS group_state(key TEXT PRIMARY KEY,value TEXT NOT NULL)";
            await command.ExecuteNonQueryAsync();
            foreach (var prefix in new[] { "author:", "control:", "outbox:", "message:", "held:" })
            {
                command.CommandText = "DELETE FROM group_state WHERE substr(key,1,length($prefix))=$prefix";
                command.Parameters.Clear();
                command.Parameters.AddWithValue("$prefix", $"{prefix}{groupId}:");
                await command.ExecuteNonQueryAsync();
            }
        }
        // The roster's removal takes every table a chat touches; a group has no contacts row, so only its chat goes.
        await ReplaceRosterAsync([], [groupId]);
    }
}
