namespace TaoWindows;

/**
 * docs/client.md "Blocking and reporting": the account's block list as this PC last read it (GET /v1/blocks after the
 * roster and when Contact info opens), and the messages a blocker refused. The list holds account ids and times only.
 */
internal sealed partial class TaoLocalStore
{
    private const string BlocksTable = "CREATE TABLE IF NOT EXISTS blocked_accounts(account_id TEXT PRIMARY KEY, blocked_at INTEGER NOT NULL)";

    internal async Task<IReadOnlyDictionary<string, long>> GetBlocksAsync(CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = BlocksTable;
        await command.ExecuteNonQueryAsync(cancellationToken);
        command.CommandText = "SELECT account_id, blocked_at FROM blocked_accounts";
        var blocks = new Dictionary<string, long>(StringComparer.Ordinal);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        while (await reader.ReadAsync(cancellationToken)) blocks[reader.GetString(0)] = reader.GetInt64(1);
        return blocks;
    }

    /** The broker's whole list replaces what was kept. */
    internal async Task ReplaceBlocksAsync(IEnumerable<(string AccountId, long BlockedAt)> blocks, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = BlocksTable + "; DELETE FROM blocked_accounts;";
        await command.ExecuteNonQueryAsync(cancellationToken);
        foreach (var (accountId, blockedAt) in blocks)
        {
            await using var insert = connection.CreateCommand();
            insert.Transaction = transaction;
            insert.CommandText = "INSERT OR REPLACE INTO blocked_accounts(account_id, blocked_at) VALUES($id, $at)";
            insert.Parameters.AddWithValue("$id", accountId);
            insert.Parameters.AddWithValue("$at", blockedAt);
            await insert.ExecuteNonQueryAsync(cancellationToken);
        }
        await transaction.CommitAsync(cancellationToken);
    }

    internal async Task SetBlockedAsync(string accountId, long? blockedAt, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = BlocksTable;
        await command.ExecuteNonQueryAsync(cancellationToken);
        command.CommandText = blockedAt is null
            ? "DELETE FROM blocked_accounts WHERE account_id = $id"
            : "INSERT INTO blocked_accounts(account_id, blocked_at) VALUES($id, $at) ON CONFLICT(account_id) DO NOTHING";
        command.Parameters.AddWithValue("$id", accountId);
        if (blockedAt is not null) command.Parameters.AddWithValue("$at", blockedAt.Value);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    /**
     * "Being blocked": a send refused with 403 blocked leaves the outbox for good — status blocked, shown as not sent,
     * never retried — and no self-sync copy follows it, since nothing was delivered.
     */
    internal async Task MarkMessageBlockedAsync(string messageId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = """
            UPDATE messages SET status = 'blocked', envelope_json = NULL WHERE message_id = $messageId;
            DELETE FROM outbox WHERE message_id = $messageId;
            """;
        command.Parameters.AddWithValue("$messageId", messageId);
        await command.ExecuteNonQueryAsync(cancellationToken);
        await transaction.CommitAsync(cancellationToken);
    }

    /** docs/client.md "Frozen accounts": refused because the recipient is frozen — out of the outbox, never retried. */
    internal async Task MarkMessageFrozenAsync(string messageId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = """
            UPDATE messages SET status = 'frozen', envelope_json = NULL WHERE message_id = $messageId;
            DELETE FROM outbox WHERE message_id = $messageId;
            """;
        command.Parameters.AddWithValue("$messageId", messageId);
        await command.ExecuteNonQueryAsync(cancellationToken);
        await transaction.CommitAsync(cancellationToken);
    }
}
