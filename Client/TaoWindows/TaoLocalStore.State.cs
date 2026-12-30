namespace TaoWindows;

/** Small lists of the account kept whole, one sealed JSON document per name (the mutes, the link previews' answers). */
internal sealed partial class TaoLocalStore
{
    private const string AccountStateTable = "CREATE TABLE IF NOT EXISTS account_state(name TEXT PRIMARY KEY, value TEXT NOT NULL);";

    internal async Task<string?> GetStateAsync(string name, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT tsl_open('account_state.value', value) FROM account_state WHERE name = $name;";
        command.Parameters.AddWithValue("$name", name);
        return await command.ExecuteScalarAsync(cancellationToken) as string;
    }

    /** Null forgets it. */
    internal async Task SetStateAsync(string name, string? value, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = value is null
            ? "DELETE FROM account_state WHERE name = $name;"
            : "INSERT OR REPLACE INTO account_state(name, value) VALUES($name, tsl_seal('account_state.value', $value));";
        command.Parameters.AddWithValue("$name", name);
        if (value is not null) command.Parameters.AddWithValue("$value", value);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }
}
