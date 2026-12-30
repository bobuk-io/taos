using System.Text.Json;

namespace TaoWindows;

internal sealed partial class TaoLocalStore
{
    // Explicit-ON backfill only. Never select Data, message text, or signed/encrypted envelopes.
    internal async Task<IReadOnlyList<TaoStoredMessage>> GetFileVaultCandidatesAsync(
        string ownAccountId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT m.message_id, m.sent_at, ids.client_message_id, ids.transport_message_id,
                   a.kind, tsl_open('message_attachments.filename', a.filename), a.mime_type, a.document_type,
                   tsl_open('message_attachments.description', a.description), tsl_open('message_attachments.blob_json', a.blob_json),
                   tsl_open('message_attachments.media_json', a.media_json)
            FROM messages m
            JOIN message_attachments a ON a.message_id = m.message_id
            LEFT JOIN message_aliases ids ON ids.message_id = m.message_id
            WHERE m.contact_id = $own AND m.direction = 'outgoing' AND m.status NOT IN ('pending', 'failed')
                  AND a.blob_json IS NOT NULL
            ORDER BY m.sent_at, m.message_id, a.position;
            """;
        command.Parameters.AddWithValue("$own", ownAccountId);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        var result = new List<TaoStoredMessage>();
        while (await reader.ReadAsync(cancellationToken))
        {
            var blob = JsonSerializer.Deserialize<TaoBlobDescriptor>(reader.GetString(9))
                ?? throw new InvalidDataException("Invalid file descriptor in Saved history.");
            result.Add(new TaoStoredMessage(reader.GetString(0), ownAccountId, "outgoing", "",
                TaoTimestamp.Milliseconds(reader.GetInt64(1)), null, "sent",
                ClientMessageId: reader.IsDBNull(2) ? null : reader.GetString(2),
                TransportMessageId: reader.IsDBNull(3) ? null : reader.GetString(3),
                Attachments: [WithMedia(new TaoMessageAttachmentPayload(reader.GetString(4), reader.GetString(5),
                    reader.GetString(6), "", DocumentType: reader.IsDBNull(7) ? null : reader.GetString(7),
                    Description: reader.IsDBNull(8) ? null : reader.GetString(8), Blob: blob),
                    reader.IsDBNull(10) ? null : reader.GetString(10))]));
        }
        return result;
    }
}
