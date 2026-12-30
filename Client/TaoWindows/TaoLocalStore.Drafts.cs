using System.Text.Json;

namespace TaoWindows;

internal sealed record TaoChatDraft(string Text, IReadOnlyList<TaoMessageAttachmentPayload> Attachments);
internal sealed partial class TaoLocalStore
{
    internal async Task SaveDraftAsync(string chatId, TaoChatDraft draft)
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "CREATE TABLE IF NOT EXISTS chat_drafts(chat_id TEXT PRIMARY KEY,payload_json TEXT NOT NULL)";
        await command.ExecuteNonQueryAsync();
        command.CommandText = "INSERT OR REPLACE INTO chat_drafts(chat_id,payload_json) VALUES($chat,tsl_seal('chat_drafts.payload_json',$json))";
        command.Parameters.AddWithValue("$chat", chatId);
        command.Parameters.AddWithValue("$json", JsonSerializer.Serialize(draft));
        await command.ExecuteNonQueryAsync();
    }

    internal async Task<TaoChatDraft> GetDraftAsync(string chatId)
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "CREATE TABLE IF NOT EXISTS chat_drafts(chat_id TEXT PRIMARY KEY,payload_json TEXT NOT NULL)";
        await command.ExecuteNonQueryAsync();
        command.CommandText = "SELECT tsl_open('chat_drafts.payload_json',payload_json) FROM chat_drafts WHERE chat_id=$chat";
        command.Parameters.AddWithValue("$chat", chatId);
        return await command.ExecuteScalarAsync() is string json ? JsonSerializer.Deserialize<TaoChatDraft>(json) ?? new("", []) : new("", []);
    }

    /** A thread's unsent text; an empty one leaves nothing behind. */
    internal async Task SaveThreadDraftAsync(string chatId, string rootMessageId, string text)
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = text.Length == 0
            ? "DELETE FROM thread_drafts WHERE chat_id=$chat AND thread_root_id=$root"
            : "INSERT OR REPLACE INTO thread_drafts(chat_id,thread_root_id,text) VALUES($chat,$root,tsl_seal('thread_drafts.text',$text))";
        command.Parameters.AddWithValue("$chat", chatId);
        command.Parameters.AddWithValue("$root", rootMessageId);
        if (text.Length > 0) command.Parameters.AddWithValue("$text", text);
        await command.ExecuteNonQueryAsync();
    }

    internal async Task<string> GetThreadDraftAsync(string chatId, string rootMessageId)
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT tsl_open('thread_drafts.text',text) FROM thread_drafts WHERE chat_id=$chat AND thread_root_id=$root";
        command.Parameters.AddWithValue("$chat", chatId);
        command.Parameters.AddWithValue("$root", rootMessageId);
        return await command.ExecuteScalarAsync() as string ?? "";
    }
}
