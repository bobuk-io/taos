using System.Text;
using System.Text.Json;

namespace TaoWindows;

/** docs/protocol.md "Muted chats". */
internal sealed partial class TaoServerClient
{
    /** Whether the live socket asks for the mutes frame: the broker lists "chat-mute". */
    internal bool LiveMutes { get; set; }

    internal async Task<TaoChatMuteList> GetMutesAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/mutes", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return TaoChatMuteList.FromJson(Encoding.UTF8.GetString(await TaoResponseBytes.ReadAsync(response.Content, 4 * 1024 * 1024, cancellationToken)));
    }

    /** Until <paramref name="untilMs"/>, or forever when it is null. */
    internal async Task<TaoChatMuteAnswer> MuteChatAsync(string chatId, long? untilMs, CancellationToken cancellationToken = default)
    {
        var body = untilMs is { } until
            ? JsonSerializer.SerializeToUtf8Bytes(new { until_ms = until })
            : JsonSerializer.SerializeToUtf8Bytes(new { forever = true });
        using var response = await SendAsync(HttpMethod.Put, MutePath(chatId), body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await MuteAnswerAsync(response, cancellationToken);
    }

    internal async Task<TaoChatMuteAnswer> UnmuteChatAsync(string chatId, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Delete, MutePath(chatId), [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await MuteAnswerAsync(response, cancellationToken);
    }

    private static string MutePath(string chatId) => $"/v1/chats/{Uri.EscapeDataString(chatId)}/mute";

    private static async Task<TaoChatMuteAnswer> MuteAnswerAsync(HttpResponseMessage response, CancellationToken cancellationToken) =>
        TaoChatMuteAnswer.FromJson(Encoding.UTF8.GetString(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken)));
}
