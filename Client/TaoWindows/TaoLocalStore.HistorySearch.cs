namespace TaoWindows;

internal sealed partial class TaoLocalStore
{
    /// <summary>
    /// A metadata-only projection for search, not rendering: attachment Data is intentionally empty.
    /// Do not use GetMessagesAsync here: that reads attachment bodies and signed envelope JSON.
    /// </summary>
    internal async Task<IReadOnlyList<TaoStoredMessage>> GetHistorySearchMetadataAsync(
        string contactId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT m.message_id, m.contact_id, m.direction, tsl_open('messages.text', m.text), m.sent_at, m.server_sequence, m.status,
                   t.thread_root_id, a.position, a.kind, tsl_open('message_attachments.filename', a.filename), a.mime_type,
                   a.document_type, tsl_open('message_attachments.description', a.description)
            FROM messages m
            LEFT JOIN message_threads t ON t.message_id = m.message_id
            LEFT JOIN message_attachments a ON a.message_id = m.message_id
            WHERE m.contact_id = $contactId
            ORDER BY m.message_id, a.position;
            """;
        command.Parameters.AddWithValue("$contactId", contactId);
        var messages = new Dictionary<string, TaoStoredMessage>(StringComparer.Ordinal);
        var attachments = new Dictionary<string, List<TaoMessageAttachmentPayload>>(StringComparer.Ordinal);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        while (await reader.ReadAsync(cancellationToken))
        {
            var id = reader.GetString(0);
            if (!messages.ContainsKey(id))
            {
                attachments[id] = [];
                messages[id] = new TaoStoredMessage(id, reader.GetString(1), reader.GetString(2), reader.GetString(3),
                    TaoTimestamp.Milliseconds(reader.GetInt64(4)), reader.IsDBNull(5) ? null : reader.GetInt64(5),
                    reader.GetString(6), ThreadRootMessageId: reader.IsDBNull(7) ? null : reader.GetString(7),
                    Attachments: attachments[id]);
            }
            if (!reader.IsDBNull(8))
            {
                attachments[id].Add(new TaoMessageAttachmentPayload(reader.GetString(9), reader.GetString(10), reader.GetString(11),
                    Data: string.Empty, DocumentType: reader.IsDBNull(12) ? null : reader.GetString(12),
                    Description: reader.IsDBNull(13) ? null : reader.GetString(13)));
            }
        }
        return TaoTimestamp.Order(messages.Values).ToList();
    }
}
