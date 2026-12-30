namespace TaoWindows;

/**
 * On Windows: the account settings this PC merged (docs/client.md "Account settings" — the self-sync
 * delegations the account granted) and whether a secret request is this account's own.
 */
internal sealed partial class TaoLocalStore
{
    private const string AccountSettingsTable = "CREATE TABLE IF NOT EXISTS account_settings(name TEXT PRIMARY KEY, value TEXT NOT NULL)";

    /** The merged settings entries (TaoAccountSettings.Encode), or none. */
    internal async Task<Dictionary<string, TaoSettingEntry>> GetAccountSettingsAsync(CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = AccountSettingsTable;
        await command.ExecuteNonQueryAsync(cancellationToken);
        command.CommandText = "SELECT value FROM account_settings WHERE name = 'entries'";
        return TaoAccountSettings.Decode(await command.ExecuteScalarAsync(cancellationToken) as string);
    }

    internal async Task SetAccountSettingsAsync(IReadOnlyDictionary<string, TaoSettingEntry> entries, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = AccountSettingsTable;
        await command.ExecuteNonQueryAsync(cancellationToken);
        command.CommandText = "INSERT INTO account_settings(name, value) VALUES('entries', $value) ON CONFLICT(name) DO UPDATE SET value = excluded.value";
        command.Parameters.AddWithValue("$value", TaoAccountSettings.Encode(entries));
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    /**
     * docs/protocol.md "Secret Requests": whether <paramref name="requestId"/> is a request this account sent in its
     * chat with <paramref name="contactId"/> — one this PC holds as outgoing, written here or synced from another device.
     */
    internal async Task<bool> IsOwnSecretRequestAsync(string contactId, string requestId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT EXISTS(SELECT 1 FROM message_secret_requests s JOIN messages m ON m.message_id = s.message_id
                          WHERE s.request_id = $requestId AND m.contact_id = $contactId AND m.direction = 'outgoing')
            """;
        command.Parameters.AddWithValue("$requestId", requestId);
        command.Parameters.AddWithValue("$contactId", contactId);
        return Convert.ToInt64(await command.ExecuteScalarAsync(cancellationToken)) == 1;
    }
}
