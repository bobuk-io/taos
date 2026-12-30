using System.Text.Json;

namespace TaoWindows;

/** The call a chat line is about (docs/protocol.md "The call in the chat"): what makes the line a call, never edited. */
internal sealed partial class TaoLocalStore
{
    internal async Task SaveCallAsync(string messageId, TaoCallRecord? call)
    {
        if (call is null) return;
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "INSERT OR IGNORE INTO message_calls(message_id,call_json) VALUES($id,tsl_seal('message_calls.call_json',$call))";
        command.Parameters.AddWithValue("$id", messageId);
        command.Parameters.AddWithValue("$call", JsonSerializer.Serialize(call));
        await command.ExecuteNonQueryAsync();
    }

    internal async Task SaveCallSummaryAsync(string messageId, TaoCallSummary? summary)
    {
        if (summary is null) return;
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "INSERT OR IGNORE INTO message_call_summaries(message_id,summary_json) VALUES($id,tsl_seal('message_call_summaries.summary_json',$summary))";
        command.Parameters.AddWithValue("$id", messageId);
        command.Parameters.AddWithValue("$summary", JsonSerializer.Serialize(summary));
        await command.ExecuteNonQueryAsync();
    }

    internal async Task<TaoCallRecord?> GetCallAsync(string messageId)
    {
        await using var connection = await OpenAsync(default);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT tsl_open('message_calls.call_json',call_json) FROM message_calls WHERE message_id=$id";
        command.Parameters.AddWithValue("$id", messageId);
        return await command.ExecuteScalarAsync() is string json ? JsonSerializer.Deserialize<TaoCallRecord>(json) : null;
    }
}
