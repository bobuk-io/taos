using Microsoft.Data.Sqlite;

namespace TaoWindows;

/**
 * docs/client.md "Key rotation" (Contacts): a contact whose keys were reissued along its chain is taken, but
 * not silently — its verified mark goes and the chat shows key_reissued_footnote until OK or until the contact is marked
 * verified again. The note's time is kept here, by account id.
 */
internal sealed partial class TaoLocalStore
{
    private const string KeyReissueTable = "CREATE TABLE IF NOT EXISTS key_reissue_notes(account_id TEXT PRIMARY KEY, reissued_at INTEGER NOT NULL)";

    /** Inside the roster's write: the contact's signing key moved on along its chain. */
    private static async Task NoteKeyReissueAsync(SqliteConnection connection, SqliteTransaction transaction, string accountId, long at,
        CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = KeyReissueTable + "; INSERT INTO key_reissue_notes(account_id, reissued_at) VALUES($id, $at) "
            + "ON CONFLICT(account_id) DO UPDATE SET reissued_at = excluded.reissued_at;";
        command.Parameters.AddWithValue("$id", accountId);
        command.Parameters.AddWithValue("$at", at);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    /** Whether the signing key a roster row offers is a reissue of the one pinned (both known, and different). */
    internal static bool IsKeyReissue(TaoContact? pinned, string appliedSigningKey) =>
        pinned is { SigningPublicKey.Length: > 0 } && appliedSigningKey.Length > 0 && pinned.SigningPublicKey != appliedSigningKey;

    /** When the contact's keys were reissued, while the note stands; null otherwise. */
    internal async Task<long?> GetKeyReissueNoteAsync(string accountId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = KeyReissueTable;
        await command.ExecuteNonQueryAsync(cancellationToken);
        command.CommandText = "SELECT reissued_at FROM key_reissue_notes WHERE account_id = $id";
        command.Parameters.AddWithValue("$id", accountId);
        return await command.ExecuteScalarAsync(cancellationToken) is long at ? at : null;
    }

    /** OK, or the contact marked verified again: the note goes. */
    internal async Task DismissKeyReissueNoteAsync(string accountId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = KeyReissueTable + "; DELETE FROM key_reissue_notes WHERE account_id = $id;";
        command.Parameters.AddWithValue("$id", accountId);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }
}
