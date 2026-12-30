namespace TaoWindows;

internal sealed partial class TaoLocalStore
{
    // Account/server-scoped with the rest of the SQLite store. Pending copies are durable before any network I/O.
    internal async Task SetWeDataAsync(string key, string? value)
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "CREATE TABLE IF NOT EXISTS we_state(key TEXT PRIMARY KEY,value TEXT NOT NULL)";
        await command.ExecuteNonQueryAsync();
        command.CommandText = value is null ? "DELETE FROM we_state WHERE key=$key" : "INSERT OR REPLACE INTO we_state(key,value) VALUES($key,tsl_seal('we_state.value',$value))";
        command.Parameters.AddWithValue("$key", key);
        if (value is not null) command.Parameters.AddWithValue("$value", value);
        await command.ExecuteNonQueryAsync();
    }

    internal async Task<Dictionary<string, string>> GetWeDataAsync(string prefix)
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "CREATE TABLE IF NOT EXISTS we_state(key TEXT PRIMARY KEY,value TEXT NOT NULL)";
        await command.ExecuteNonQueryAsync();
        command.CommandText = "SELECT key,tsl_open('we_state.value',value) FROM we_state WHERE substr(key,1,length($prefix))=$prefix";
        command.Parameters.AddWithValue("$prefix", prefix);
        var result = new Dictionary<string, string>(StringComparer.Ordinal);
        await using var reader = await command.ExecuteReaderAsync();
        while (await reader.ReadAsync()) result[reader.GetString(0)] = reader.GetString(1);
        return result;
    }
}
