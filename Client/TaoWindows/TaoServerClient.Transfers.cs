using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;

namespace TaoWindows;

/**
 * docs/protocol.md "Account transfer v2": the signed routes of the device that offers its account (A). A 410 on these
 * routes is the rendezvous's own (transfer_expired, transfer_cancelled, transfer_delivered), never "this account was
 * deleted", so they do not go through the account-state observer's 410 (docs/client.md "Moving the account with a code").
 */
internal sealed partial class TaoServerClient : ITaoTransferOfferApi
{
    /** POST /v1/transfers: a new rendezvous of this device (the broker cancels its earlier one that was not delivered). */
    internal async Task<TaoTransferOpened> OpenTransferAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendTransferRouteAsync(HttpMethod.Post, "/v1/transfers", "{}"u8.ToArray(), cancellationToken);
        await TaoTransferRoutes.EnsureAsync(response, cancellationToken);
        using var json = JsonDocument.Parse(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken));
        var root = json.RootElement;
        var id = root.TryGetProperty("transfer_id", out var idValue) && idValue.ValueKind == JsonValueKind.String ? idValue.GetString() : null;
        if (string.IsNullOrEmpty(id) || !root.TryGetProperty("expires_at", out var expires) || !expires.TryGetInt64(out var expiresAt))
            throw new InvalidDataException("The server's transfer answer is incomplete.");
        return new TaoTransferOpened(id, expiresAt);
    }

    public async Task<TaoTransferStatus> GetTransferAsync(string transferId, CancellationToken cancellationToken = default)
    {
        using var response = await SendTransferRouteAsync(HttpMethod.Get, TransferPath(transferId), [], cancellationToken);
        await TaoTransferRoutes.EnsureAsync(response, cancellationToken);
        return TaoTransferStatus.FromJson(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken));
    }

    public async Task PutTransferPayloadAsync(string transferId, string @sealed, CancellationToken cancellationToken = default)
    {
        var body = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(new Dictionary<string, string> { ["sealed"] = @sealed }));
        using var response = await SendTransferRouteAsync(HttpMethod.Put, TransferPath(transferId) + "/payload", body, cancellationToken);
        await TaoTransferRoutes.EnsureAsync(response, cancellationToken);
    }

    public async Task CancelTransferAsync(string transferId, CancellationToken cancellationToken = default)
    {
        using var response = await SendTransferRouteAsync(HttpMethod.Delete, TransferPath(transferId), [], cancellationToken);
        await TaoTransferRoutes.EnsureAsync(response, cancellationToken);
    }

    private static string TransferPath(string transferId) => "/v1/transfers/" + Uri.EscapeDataString(transferId);

    /** <see cref="SendAsync"/> for the rendezvous: the same signing and retries, and a 410 left to the caller. */
    private async Task<HttpResponseMessage> SendTransferRouteAsync(HttpMethod method, string path, byte[] body, CancellationToken cancellationToken)
    {
        var used = new HashSet<string>(StringComparer.Ordinal);
        while (true)
        {
            var signing = SigningFor(method.Method, path);
            HttpResponseMessage response;
            using (var request = CreateSignedRequest(method, path, body, "", signing))
            {
                if (method != HttpMethod.Get && method != HttpMethod.Delete)
                {
                    request.Content = new ByteArrayContent(body);
                    request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
                }
                response = await _httpClient.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellationToken);
            }
            if (response.StatusCode != System.Net.HttpStatusCode.Gone) response = await ObserveAccountStateAsync(response, cancellationToken);
            if (response.StatusCode is not (System.Net.HttpStatusCode.BadRequest or System.Net.HttpStatusCode.Unauthorized)) return response;
            var refusal = await RefusalAsync(response, cancellationToken);
            if (refusal is null
                || TaoSigningRetries.For((int)response.StatusCode, refusal.Code, refusal.ServerTime, signing, CanSignAsDevice(method.Method, path)) is not { } retry
                || !used.Add(TaoSigningRetries.Budget(retry)))
                return response;
            Prepare(retry, refusal.ServerTime);
            response.Dispose();
        }
    }
}
