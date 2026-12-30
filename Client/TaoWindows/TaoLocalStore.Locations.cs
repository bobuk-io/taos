using Microsoft.Data.Sqlite;

namespace TaoWindows;

/** A message's location (docs/protocol.md "Locations"), kept as the validated protocol object. */
internal sealed partial class TaoLocalStore
{
    private static async Task InitializeLocationsAsync(SqliteConnection connection, CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.CommandText = """
            CREATE TABLE IF NOT EXISTS message_locations (
                message_id TEXT PRIMARY KEY,
                location_json TEXT NOT NULL
            );
            """;
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    private static async Task SaveLocationAsync(
        SqliteConnection connection,
        SqliteTransaction transaction,
        string messageId,
        TaoLocation location,
        CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = """
            INSERT INTO message_locations(message_id, location_json)
            VALUES($messageId, tsl_seal('message_locations.location_json', $location))
            ON CONFLICT(message_id) DO UPDATE SET location_json = excluded.location_json;
            """;
        command.Parameters.AddWithValue("$messageId", messageId);
        command.Parameters.AddWithValue("$location", location.ToJson());
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    /**
     * A live location's move or stop (docs/protocol.md "Live locations") on the message it names in this chat, when the
     * message was written in <paramref name="direction"/> — incoming for the peer's update, outgoing for this account's
     * own. False when nothing changed: no such live message, a seq not past the last one, a stopped share, a deleted one.
     */
    internal async Task<bool> ApplyLiveLocationAsync(string contactId, string direction, TaoLocationUpdate update,
        CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        if (await IsDeletedAsync(connection, transaction, contactId, [update.Target], cancellationToken)
            || await ResolveTargetMessageIdAsync(connection, transaction, contactId, update.Target, cancellationToken) is not { } messageId)
        {
            await transaction.CommitAsync(cancellationToken);
            return false;
        }
        await using var read = connection.CreateCommand();
        read.Transaction = transaction;
        read.CommandText = """
            SELECT tsl_open('message_locations.location_json', l.location_json)
            FROM message_locations l JOIN messages m ON m.message_id = l.message_id
            WHERE l.message_id = $messageId AND m.contact_id = $contactId AND m.direction = $direction;
            """;
        read.Parameters.AddWithValue("$messageId", messageId);
        read.Parameters.AddWithValue("$contactId", contactId);
        read.Parameters.AddWithValue("$direction", direction);
        if (await read.ExecuteScalarAsync(cancellationToken) is not string json
            || TaoLocation.FromJson(json) is not { } location
            || TaoLiveLocation.Applying(update, location) is not { } moved)
        {
            await transaction.CommitAsync(cancellationToken);
            return false;
        }
        await SaveLocationAsync(connection, transaction, messageId, moved, cancellationToken);
        await transaction.CommitAsync(cancellationToken);
        return true;
    }

    /** The location_json column at <paramref name="ordinal"/>; null when the message has no location. */
    private static TaoLocation? ReadLocation(SqliteDataReader reader, int ordinal) =>
        reader.IsDBNull(ordinal) ? null : TaoLocation.FromJson(reader.GetString(ordinal));
}
