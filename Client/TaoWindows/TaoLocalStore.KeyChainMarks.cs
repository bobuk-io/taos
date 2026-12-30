namespace TaoWindows;

/**
 * docs/client.md "Retired keys": when this PC first learned of each key chain record it holds, by
 * "account generation signing-key" (TaoKeyChains.MarkKey), in Unix ms. A mark is set once and never moved; a record
 * without one (a store from before 3.3) is marked when it is first seen again.
 */
internal sealed partial class TaoLocalStore
{
    private const string KeyChainMarksTable =
        "CREATE TABLE IF NOT EXISTS key_chain_marks(mark TEXT PRIMARY KEY, learned_at INTEGER NOT NULL)";

    internal async Task<IReadOnlyDictionary<string, long>> GetKeyChainMarksAsync(CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = KeyChainMarksTable;
        await command.ExecuteNonQueryAsync(cancellationToken);
        command.CommandText = "SELECT mark, learned_at FROM key_chain_marks";
        var marks = new Dictionary<string, long>(StringComparer.Ordinal);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        while (await reader.ReadAsync(cancellationToken)) marks[reader.GetString(0)] = reader.GetInt64(1);
        return marks;
    }

    /** Keeps the marks not kept yet; an earlier mark for the same record stays. */
    internal async Task AddKeyChainMarksAsync(IReadOnlyDictionary<string, long> marks, CancellationToken cancellationToken = default)
    {
        if (marks.Count == 0) return;
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = KeyChainMarksTable;
        await command.ExecuteNonQueryAsync(cancellationToken);
        command.CommandText = "INSERT INTO key_chain_marks(mark, learned_at) VALUES($mark, $at) "
            + "ON CONFLICT(mark) DO UPDATE SET learned_at = MIN(learned_at, excluded.learned_at)";
        var mark = command.Parameters.Add("$mark", Microsoft.Data.Sqlite.SqliteType.Text);
        var at = command.Parameters.Add("$at", Microsoft.Data.Sqlite.SqliteType.Integer);
        foreach (var (key, learnedAt) in marks)
        {
            mark.Value = key;
            at.Value = learnedAt;
            await command.ExecuteNonQueryAsync(cancellationToken);
        }
        await transaction.CommitAsync(cancellationToken);
    }
}
