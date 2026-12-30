namespace TaoWindows;

internal enum TaoSharedKind { Media, File, Voice }

/** One attachment of a chat, by what it is and where it is; its content stays where it was. */
internal sealed record TaoSharedFile(string MessageId, string? ThreadRootId, TaoSharedKind Kind, string Name, long SentAt)
{
    internal static TaoSharedKind KindOf(string kind, string mimeType) =>
        kind == "voice" || mimeType.StartsWith("audio/", StringComparison.OrdinalIgnoreCase) ? TaoSharedKind.Voice
        : kind is "image" or "photo" or "video" || mimeType.StartsWith("image/", StringComparison.OrdinalIgnoreCase) || mimeType.StartsWith("video/", StringComparison.OrdinalIgnoreCase)
            ? TaoSharedKind.Media : TaoSharedKind.File;
}

/** The words over the first message of a day. */
internal static class TaoDayLabel
{
    internal static string Of(DateTime day, DateTime today, System.Globalization.CultureInfo culture) =>
        day == today ? TaoText.Get("day_today")
        : day == today.AddDays(-1) ? TaoText.Get("day_yesterday")
        : day.Year == today.Year ? day.ToString("M", culture) : day.ToString("D", culture);
}

internal sealed partial class TaoLocalStore
{
    /** Tables whose rows belong to one message. */
    private static readonly string[] MessageTables =
    [
        "message_reactions", "message_edits", "message_read_receipts", "sent_read_receipts", "message_aliases", "message_threads", "message_button_replies",
        "message_origins", "message_attachments", "message_contact_cards", "message_locations", "answered_bot_messages", "message_secret_requests",
        "message_forwards", "message_calls", "message_call_summaries", "message_replies", "unread_messages",
    ];

    /** What a Clear Local History takes: everything but what has not gone out yet or was refused. */
    private const string ClearedMessages =
        "SELECT message_id FROM messages WHERE status NOT IN ('pending', 'failed', 'blocked', 'frozen') AND message_id NOT IN (SELECT message_id FROM outbox)";

    /** Settings › Clear Local History…: contacts, drafts, keys and unsent messages stay; the server's history is not touched. */
    internal async Task ClearHistoryAsync(CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = $"DELETE FROM answered_secret_requests WHERE request_id IN (SELECT request_id FROM message_secret_requests WHERE message_id IN ({ClearedMessages}));\n"
            + string.Join("\n", MessageTables.Select(table => $"DELETE FROM {table} WHERE message_id IN ({ClearedMessages});"))
            + $"\nDELETE FROM messages WHERE message_id IN ({ClearedMessages});\nDELETE FROM link_previews;\nUPDATE local_read_state SET unread = 0;";
        await command.ExecuteNonQueryAsync(cancellationToken);
        transaction.Commit();
    }

    internal async Task<long> CountMessagesAsync(CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT COUNT(*) FROM messages;";
        return Convert.ToInt64(await command.ExecuteScalarAsync(cancellationToken));
    }

    /** Every attachment of the chat, newest first, without what is in it. */
    internal async Task<IReadOnlyList<TaoSharedFile>> GetSharedFilesAsync(string contactId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT a.message_id, t.thread_root_id, a.kind, a.mime_type, tsl_open('message_attachments.filename', a.filename), m.sent_at
            FROM message_attachments a
            JOIN messages m ON m.message_id = a.message_id
            LEFT JOIN message_threads t ON t.message_id = a.message_id
            WHERE m.contact_id = $chat
            """;
        command.Parameters.AddWithValue("$chat", contactId);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        var files = new List<TaoSharedFile>();
        while (await reader.ReadAsync(cancellationToken))
            files.Add(new(reader.GetString(0), reader.IsDBNull(1) ? null : reader.GetString(1), TaoSharedFile.KindOf(reader.GetString(2), reader.GetString(3)), reader.GetString(4), reader.GetInt64(5)));
        // An old row's time may be in seconds: ordered here, not by SQLite.
        return files.OrderByDescending(file => TaoTimestamp.Milliseconds(file.SentAt)).ToList();
    }
}
