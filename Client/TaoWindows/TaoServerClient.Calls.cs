using System.Net.Http;
using System.Text.Json;

namespace TaoWindows;

/** docs/protocol.md "Calls": the routes of one account's calls. */
internal sealed partial class TaoServerClient
{
    /** Whether the live socket asks for the call frames: the broker has calls and this build can take one. */
    internal bool LiveCalls { get; set; }

    internal Task<TaoCallJoin> StartCallAsync(string callId, string media, string inviteJson, CancellationToken cancellationToken = default)
    {
        using var invite = JsonDocument.Parse(inviteJson);
        return CallAsync<TaoCallJoin>("/v1/calls", JsonSerializer.SerializeToUtf8Bytes(new Dictionary<string, object>
        {
            ["call_id"] = callId, ["media"] = media, ["invite"] = invite.RootElement, ["video"] = true,
        }), cancellationToken);
    }

    internal Task<TaoCallJoin> AnswerCallAsync(string callId, CancellationToken cancellationToken = default) =>
        CallAsync<TaoCallJoin>($"/v1/calls/{Uri.EscapeDataString(callId)}/answer", "{\"video\":true}"u8.ToArray(), cancellationToken);

    /** Asks that this device may publish its camera: the call becomes a video call. */
    internal Task<TaoCallJoin> RequestCallVideoAsync(string callId, CancellationToken cancellationToken = default) =>
        CallAsync<TaoCallJoin>($"/v1/calls/{Uri.EscapeDataString(callId)}/video", "{}"u8.ToArray(), cancellationToken);

    internal async Task EndCallAsync(string callId, string reason, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Post, $"/v1/calls/{Uri.EscapeDataString(callId)}/end",
            JsonSerializer.SerializeToUtf8Bytes(new Dictionary<string, string> { ["reason"] = reason }), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    internal async Task<IReadOnlyList<TaoCallInfo>> GetCallsAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/calls", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var json = JsonDocument.Parse(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken));
        return TaoCallInfo.List(json.RootElement.TryGetProperty("calls", out var calls) ? calls : null);
    }

    private async Task<T> CallAsync<T>(string path, byte[] body, CancellationToken cancellationToken)
    {
        using var response = await SendAsync(HttpMethod.Post, path, body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<T>(response, cancellationToken);
    }
}
