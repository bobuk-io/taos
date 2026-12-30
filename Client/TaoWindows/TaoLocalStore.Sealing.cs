using Microsoft.Data.Sqlite;

namespace TaoWindows;

/// <summary>
/// This database's sealed data does not open with the store key (the key was lost or replaced, or a sealed value
/// failed its tag): the database is deleted and rebuilt from the server (docs/client.md "When a key is missing").
/// </summary>
internal sealed class TaoLocalStoreUnreadableException(string message) : Exception(message);

/**
 * docs/client.md "Local store encryption", Windows. Every column that holds message content is sealed under the
 * store key ("TSL1." column form, purpose db/&lt;table&gt;.&lt;column&gt;) by two SQL functions registered on every
 * connection: tsl_seal('table.column', value) and tsl_open('table.column', value). Names, ids, times and states stay
 * plain; no statement filters, orders or searches by a sealed column. user_version 1 is the sealed schema step: the
 * first open converts the plaintext rows in one transaction and checks them back.
 */
internal sealed partial class TaoLocalStore
{
    internal static readonly (string Table, string Column)[] SealedColumns =
    [
        ("messages", "text"),
        ("messages", "envelope_json"),
        ("message_attachments", "filename"),
        ("message_attachments", "data"),
        ("message_attachments", "description"),
        ("message_attachments", "blob_json"),
        ("message_attachments", "media_json"),
        ("message_contact_cards", "account_id"),
        ("message_contact_cards", "display_name"),
        ("message_contact_cards", "kind"),
        ("message_contact_cards", "signing_public_key"),
        ("message_contact_cards", "encryption_public_key"),
        ("message_locations", "location_json"),
        ("message_forwards", "author_json"),
        ("message_calls", "call_json"),
        ("message_call_summaries", "summary_json"),
        ("message_replies", "reply_to_json"),
        ("message_secret_requests", "prompt"),
        ("message_secret_requests", "placeholder"),
        ("message_button_replies", "title"),
        ("message_button_replies", "chat_text"),
        ("message_button_replies", "message_text"),
        ("outbox", "envelope_json"),
        ("retained_message_controls", "text"),
        ("chat_drafts", "payload_json"),
        ("thread_drafts", "text"),
        ("we_state", "value"),
        ("account_state", "value"),
        ("link_previews", "value"),
        // docs/protocol.md "The order of updates": a numbered stream's deltas waiting for a gap.
        ("stream_order", "waiting_json"),
    ];

    internal const long SealedSchemaVersion = 1;
    private const string CheckPurpose = "local_store.check";
    private const string CheckPlaintext = "taos-local-store";

    /** A sealed value failed to open while the app ran; the next open rebuilds this database. */
    private string UnreadableMarker => _databasePath + ".unreadable";

    private void RegisterSealing(SqliteConnection connection)
    {
        var seal = _seal;
        connection.CreateFunction<string, string?, string?>("tsl_seal",
            (column, value) => seal.SealColumn("db/" + column, value), isDeterministic: false);
        connection.CreateFunction<string, string?, string?>("tsl_open", (column, value) =>
        {
            try { return seal.OpenColumn("db/" + column, value); }
            catch (TaoLocalSealException)
            {
                MarkUnreadable();
                throw;
            }
        }, isDeterministic: true);
    }

    private void MarkUnreadable()
    {
        try { File.WriteAllText(UnreadableMarker, ""); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    /** Whether this database already holds sealed data (its schema step), without opening any of it. */
    internal static async Task<bool> IsSealedAsync(string databasePath)
    {
        if (!File.Exists(databasePath)) return false;
        await using var connection = new SqliteConnection(new SqliteConnectionStringBuilder
        {
            DataSource = databasePath, Mode = SqliteOpenMode.ReadOnly, Pooling = false
        }.ToString());
        await connection.OpenAsync();
        return await UserVersionAsync(connection, default) >= SealedSchemaVersion;
    }

    private static async Task<long> UserVersionAsync(SqliteConnection connection, CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.CommandText = "PRAGMA user_version;";
        return Convert.ToInt64(await command.ExecuteScalarAsync(cancellationToken));
    }

    /**
     * After the schema: a plaintext database is sealed (docs/client.md "Migration", step 3); a sealed one must open,
     * which its check value proves for the whole database at once (another key fails it). Then the statements that
     * carry older rows forward, in the form this database now takes.
     */
    private async Task SealOrCheckAsync(SqliteConnection connection, CancellationToken cancellationToken)
    {
        await using (var check = connection.CreateCommand())
        {
            check.CommandText = "CREATE TABLE IF NOT EXISTS local_store(name TEXT PRIMARY KEY, value TEXT NOT NULL);";
            await check.ExecuteNonQueryAsync(cancellationToken);
        }
        if (await UserVersionAsync(connection, cancellationToken) < SealedSchemaVersion)
        {
            await CarryLegacyRowsAsync(connection, sealedRows: false, cancellationToken);
            if (await SealAllAsync(connection, cancellationToken) > 0)
            {
                // The plaintext the rows held must not stay behind in free pages.
                await using var vacuum = connection.CreateCommand();
                vacuum.CommandText = "VACUUM;";
                await vacuum.ExecuteNonQueryAsync(cancellationToken);
            }
            return;
        }
        if (File.Exists(UnreadableMarker)) throw new TaoLocalStoreUnreadableException("A sealed value of the local store did not open.");
        await using (var check = connection.CreateCommand())
        {
            check.CommandText = "SELECT value FROM local_store WHERE name = 'check';";
            var value = await check.ExecuteScalarAsync(cancellationToken) as string;
            try
            {
                if (_seal.OpenColumn("db/" + CheckPurpose, value) != CheckPlaintext) throw new TaoLocalSealException("No check value.");
            }
            catch (TaoLocalSealException)
            {
                throw new TaoLocalStoreUnreadableException("The local store does not open with this device's store key.");
            }
        }
        await CarryLegacyRowsAsync(connection, sealedRows: true, cancellationToken);
    }

    /** Seals every plaintext value, opens each sealed one again, then writes the check value and the schema step: all in one transaction. */
    private async Task<long> SealAllAsync(SqliteConnection connection, CancellationToken cancellationToken)
    {
        await using var transaction = connection.BeginTransaction();
        long sealedValues = 0;
        foreach (var (table, column) in SealedColumns)
        {
            await using var seal = connection.CreateCommand();
            seal.Transaction = transaction;
            seal.CommandText = $"UPDATE {table} SET {column} = tsl_seal('{table}.{column}', {column}) WHERE {column} IS NOT NULL;";
            sealedValues += await seal.ExecuteNonQueryAsync(cancellationToken);
            await using var readBack = connection.CreateCommand();
            readBack.Transaction = transaction;
            readBack.CommandText = $"SELECT count(*) FROM {table} WHERE {column} IS NOT NULL AND tsl_open('{table}.{column}', {column}) IS NULL;";
            if (Convert.ToInt64(await readBack.ExecuteScalarAsync(cancellationToken)) != 0)
                throw new InvalidDataException("A sealed copy did not read back; the plaintext was kept.");
        }
        await using (var finish = connection.CreateCommand())
        {
            finish.Transaction = transaction;
            finish.CommandText = $"""
                INSERT OR REPLACE INTO local_store(name, value) VALUES('check', tsl_seal('{CheckPurpose}', '{CheckPlaintext}'));
                PRAGMA user_version = {SealedSchemaVersion};
                """;
            await finish.ExecuteNonQueryAsync(cancellationToken);
        }
        await transaction.CommitAsync(cancellationToken);
        return sealedValues;
    }

    /**
     * Rows older schemas left for every start to carry forward: the outbox entries of pending messages from before
     * the outbox table, and a retained control for every stored reaction. Before sealing they are copied as they
     * are (and sealed with the rest); after, each new row is sealed for its own column.
     */
    private static async Task CarryLegacyRowsAsync(SqliteConnection connection, bool sealedRows, CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.CommandText = $"""
            INSERT OR IGNORE INTO outbox(message_id, contact_id, envelope_json, created_at, is_self_sync)
            SELECT message_id, contact_id,
                {(sealedRows ? "tsl_seal('outbox.envelope_json', tsl_open('messages.envelope_json', envelope_json))" : "envelope_json")},
                sent_at, 0
            FROM messages
            WHERE direction = 'outgoing' AND status = 'pending' AND envelope_json IS NOT NULL
                AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.message_id = messages.message_id);
            INSERT OR IGNORE INTO retained_message_controls(control_id, contact_id, target_id, kind, direction, reactor, emoji, text,
                    active, server_sequence, sequence_floor, sent_at)
                SELECT 'legacy-reaction:' || hex(r.message_id) || ':' || hex(r.reactor_account_id) || ':' || hex(r.emoji),
                    m.contact_id, m.message_id, 'reaction', '', r.reactor_account_id, r.emoji,
                    {(sealedRows ? "tsl_seal('retained_message_controls.text', '')" : "''")}, 1, NULL, 0, 0
                FROM message_reactions r JOIN messages m ON m.message_id = r.message_id
                WHERE NOT EXISTS (SELECT 1 FROM retained_message_controls c WHERE c.control_id =
                    'legacy-reaction:' || hex(r.message_id) || ':' || hex(r.reactor_account_id) || ':' || hex(r.emoji));
            """;
        await command.ExecuteNonQueryAsync(cancellationToken);
    }
}
