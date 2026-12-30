namespace TaoWindows;

internal sealed record TaoChatPreview(string MessageId, string Text, long SentAt);
internal sealed partial class TaoLocalStore
{
    internal async Task<bool> IsMessageKnownAsync(string chatId, string clientId, string transportId)
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT EXISTS(SELECT 1 FROM messages m LEFT JOIN message_aliases a ON a.message_id=m.message_id
                WHERE m.contact_id=$chat AND (m.message_id=$client OR m.message_id=$transport OR a.transport_message_id=$transport OR a.client_message_id=$client))
                OR EXISTS(SELECT 1 FROM deleted_messages WHERE contact_id=$chat AND target_id IN ($client,$transport));
            """;
        command.Parameters.AddWithValue("$chat", chatId); command.Parameters.AddWithValue("$client", clientId); command.Parameters.AddWithValue("$transport", transportId);
        return Convert.ToInt64(await command.ExecuteScalarAsync()) != 0;
    }

    internal async Task<HashSet<string>> GetPinnedChatsAsync()
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT chat_id FROM chat_preferences WHERE pinned=1";
        var result = new HashSet<string>(StringComparer.Ordinal);
        await using var reader = await command.ExecuteReaderAsync();
        while (await reader.ReadAsync()) result.Add(reader.GetString(0));
        return result;
    }

    internal async Task SetChatPinnedAsync(string chatId, bool pinned)
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "INSERT OR REPLACE INTO chat_preferences(chat_id,pinned) VALUES($id,$pinned)";
        command.Parameters.AddWithValue("$id", chatId); command.Parameters.AddWithValue("$pinned", pinned);
        await command.ExecuteNonQueryAsync();
    }

    internal async Task<Dictionary<string, TaoChatPreview>> GetChatPreviewsAsync()
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        // Only the latest message of each chat is opened: its text is sealed, so what it shows is decided here.
        command.CommandText = """
            SELECT contact_id,message_id,tsl_open('messages.text',text),
                EXISTS(SELECT 1 FROM message_contact_cards c WHERE c.message_id=latest.message_id),
                EXISTS(SELECT 1 FROM message_locations l WHERE l.message_id=latest.message_id),
                sent_at FROM (
                SELECT m.contact_id,m.message_id,m.text,
                  CASE WHEN m.sent_at<100000000000 THEN m.sent_at*1000 ELSE m.sent_at END AS sent_at,
                  ROW_NUMBER() OVER(PARTITION BY contact_id ORDER BY CASE WHEN m.sent_at<100000000000 THEN m.sent_at*1000 ELSE m.sent_at END DESC,m.message_id DESC) AS n
                FROM messages m
            ) AS latest WHERE n=1
            """;
        var result = new Dictionary<string, TaoChatPreview>(StringComparer.Ordinal);
        await using var reader = await command.ExecuteReaderAsync();
        while (await reader.ReadAsync())
        {
            var text = reader.GetString(2);
            if (text.Length == 0) text = reader.GetBoolean(3) ? TaoText.Get("kind_contact") : reader.GetBoolean(4) ? TaoText.Get("location") : TaoText.Get("attachment");
            result[reader.GetString(0)] = new(reader.GetString(1), text, reader.GetInt64(5));
        }
        return result;
    }
}
