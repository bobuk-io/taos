using System.Globalization;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;

namespace TaoWindows;

/**
 * docs/protocol.md "Account transfer v2": a transfer through the broker's rendezvous. The QR is an
 * invitation with no keys (<c>taos://link-device</c>); the new device joins with a one-time key, both show the same
 * six-digit code, and the account's payload goes through the broker sealed to the new device's key. The crypto is
 * tao-core's (<see cref="TaoCore.TransferOffer"/>, <see cref="TaoCore.TransferJoin"/>); the rounds through the broker are
 * here, and the screens in MainPage.TransferV2.cs.
 */
internal static class TaoTransferV2
{
    internal const string Capability = "transfer-v2";

    /** How often each side asks the broker while a rendezvous is open (about every 2 s). */
    internal static readonly TimeSpan Poll = TimeSpan.FromSeconds(2);

    /** "123456" as the devices show it: "123 456". */
    internal static string CodeShown(string code) => code.Length == 6 ? code[..3] + " " + code[3..] : code;

    /** A device's name as a join carries it: 1–64 Unicode code points, none of them a control character (Cc). */
    internal static string Label(string? label)
    {
        var kept = new StringBuilder();
        foreach (var rune in (label ?? "").EnumerateRunes())
            if (Rune.GetUnicodeCategory(rune) != UnicodeCategory.Control) kept.Append(rune.ToString());
        var trimmed = kept.ToString().Trim();
        var runes = trimmed.EnumerateRunes().ToList();
        if (runes.Count > 64) trimmed = string.Concat(runes.Take(64).Select(rune => rune.ToString())).Trim();
        return trimmed.Length == 0 ? "Windows" : trimmed;
    }
}

/** Why a v2 transfer stopped, as each side says it. */
internal enum TaoTransferV2Failure { NotLink, Taken, Expired, Cancelled, NotOpened, BadProof }

internal static class TaoTransferV2Failures
{
    internal static string Message(this TaoTransferV2Failure failure) => TaoText.Get(failure switch
    {
        TaoTransferV2Failure.NotLink => "transfer_v2_not_a_link",
        TaoTransferV2Failure.Taken => "transfer_v2_taken",
        TaoTransferV2Failure.Expired => "transfer_v2_expired",
        TaoTransferV2Failure.Cancelled => "transfer_v2_cancelled",
        TaoTransferV2Failure.NotOpened => "transfer_v2_unreadable",
        _ => "transfer_v2_wrong_answer",
    });

    /** The broker's refusal of a rendezvous route, or null when it is not one of the rendezvous's own (the network, say). */
    internal static TaoTransferV2Failure? Of(Exception error) =>
        error is TaoTransferV2Exception own ? own.Failure
        : error is HttpRequestException { Data: var data } && data["tao-error"] is string code ? code switch
        {
            "transfer_taken" => TaoTransferV2Failure.Taken,
            "transfer_expired" or "transfer_not_found" => TaoTransferV2Failure.Expired,
            "transfer_cancelled" => TaoTransferV2Failure.Cancelled,
            "transfer_delivered" or "transfer_token_invalid" => TaoTransferV2Failure.NotOpened,
            _ => null,
        }
        : null;
}

internal sealed class TaoTransferV2Exception(TaoTransferV2Failure failure) : Exception(failure.Message())
{
    internal TaoTransferV2Failure Failure { get; } = failure;
}

/** <c>POST /v1/transfers</c>: the rendezvous the broker opened, and its end (Unix ms). */
internal sealed record TaoTransferOpened(string TransferId, long ExpiresAt);

/** <c>GET /v1/transfers/{t}</c> as the device that offered it reads it. */
internal sealed record TaoTransferStatus(string State, string? Label = null, string? PublicKey = null, string? Proof = null)
{
    internal static TaoTransferStatus FromJson(ReadOnlySpan<byte> json)
    {
        var reader = new Utf8JsonReader(json);
        using var document = JsonDocument.ParseValue(ref reader);
        var root = document.RootElement;
        static string? Text(JsonElement owner, string name) =>
            owner.ValueKind == JsonValueKind.Object && owner.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String
            && value.GetString() is { Length: > 0 } text ? text : null;
        var joiner = root.TryGetProperty("joiner", out var found) ? found : default;
        return new TaoTransferStatus(Text(root, "state") ?? "", Text(joiner, "label"), Text(joiner, "public_key"), Text(joiner, "proof"));
    }
}

/** The signed routes of the device that offers (A): TaoServerClient.Transfers.cs. */
internal interface ITaoTransferOfferApi
{
    Task<TaoTransferStatus> GetTransferAsync(string transferId, CancellationToken cancellationToken = default);
    Task PutTransferPayloadAsync(string transferId, string @sealed, CancellationToken cancellationToken = default);
    Task CancelTransferAsync(string transferId, CancellationToken cancellationToken = default);
}

/** The unsigned routes of the device that joins (N). */
internal interface ITaoTransferJoinApi
{
    Task JoinTransferAsync(string transferId, string bodyJson, CancellationToken cancellationToken = default);
    /** <c>{"state": "joined"}</c> while A has not sealed, then the sealed payload (once). */
    Task<string?> FetchTransferPayloadAsync(string transferId, string fetchToken, CancellationToken cancellationToken = default);
}

/** What A's screen shows of its rendezvous. */
internal abstract record TaoTransferOfferPhase
{
    internal sealed record Waiting : TaoTransferOfferPhase;
    internal sealed record Asking(string Label, string Code, string JoinPublicKey) : TaoTransferOfferPhase;
    internal sealed record Sending(string Label) : TaoTransferOfferPhase;
    internal sealed record Delivered(string Label) : TaoTransferOfferPhase;
    /** It stopped: <c>Failure</c> says why, or null when this side closed it. */
    internal sealed record Ended(TaoTransferV2Failure? Failure) : TaoTransferOfferPhase;
}

/**
 * A's side of one rendezvous: shows <see cref="Link"/>, waits for the join, asks with the code (Asking), seals the payload
 * <c>payload</c> makes on Add, and waits until the new device has it. The offer key and the secret live only here.
 */
internal sealed class TaoTransferOfferSession(
    TaoTransferOpened opened,
    TaoCore.TransferOffer offer,
    string server,
    ITaoTransferOfferApi api,
    Func<Task<string>> payload,
    TimeSpan? poll = null,
    Func<long>? nowMs = null)
{
    private readonly TimeSpan _poll = poll ?? TaoTransferV2.Poll;
    private readonly Func<long> _now = nowMs ?? TaoClock.NowMillis;

    internal string TransferId => opened.TransferId;
    internal long ExpiresAt => opened.ExpiresAt;
    internal string Link { get; } = TaoCore.TransferOfferLink(offer, server, opened.TransferId);

    internal TaoTransferOfferPhase Phase { get; private set; } = new TaoTransferOfferPhase.Waiting();

    /** Raised on every change of <see cref="Phase"/>, on the caller's context. */
    internal event Action<TaoTransferOfferPhase>? PhaseChanged;

    internal bool Finished => Phase is TaoTransferOfferPhase.Delivered or TaoTransferOfferPhase.Ended;

    private void Set(TaoTransferOfferPhase phase)
    {
        Phase = phase;
        PhaseChanged?.Invoke(phase);
    }

    private async Task EndAsync(TaoTransferV2Failure? failure, bool cancel)
    {
        if (Finished) return;
        Set(new TaoTransferOfferPhase.Ended(failure));
        if (cancel) try { await api.CancelTransferAsync(TransferId); } catch (Exception) { /* The broker ends it at its ten minutes. */ }
    }

    /** Polls the rendezvous until it is delivered, cancelled, refused or past its ten minutes. */
    internal async Task RunAsync(CancellationToken cancellationToken = default)
    {
        while (!Finished && !cancellationToken.IsCancellationRequested)
        {
            if (_now() >= ExpiresAt) { await EndAsync(TaoTransferV2Failure.Expired, cancel: true); return; }
            TaoTransferStatus? status = null;
            try { status = await api.GetTransferAsync(TransferId, cancellationToken); }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { return; }
            catch (Exception error)
            {
                // The rendezvous is gone or closed; anything else (the network) is asked again.
                if (TaoTransferV2Failures.Of(error) is { } failure) { await EndAsync(failure, cancel: false); return; }
            }
            if (Finished) return;
            switch (status?.State)
            {
                case "joined":
                    if (Joined(status) is { } failure) { await EndAsync(failure, cancel: true); return; }
                    break;
                case "delivered":
                    Set(new TaoTransferOfferPhase.Delivered(status.Label ?? (Phase as TaoTransferOfferPhase.Sending)?.Label ?? ""));
                    return;
                case "cancelled":
                    await EndAsync(TaoTransferV2Failure.Cancelled, cancel: false);
                    return;
            }
            try { await Task.Delay(_poll, cancellationToken); }
            catch (OperationCanceledException) { return; }
        }
    }

    /** A join seen while waiting: its proof is checked with the secret; one that fails is somebody else's. */
    private TaoTransferV2Failure? Joined(TaoTransferStatus status)
    {
        if (Phase is not TaoTransferOfferPhase.Waiting) return null;
        if (status.PublicKey is not { } key || status.Label is not { } label) return TaoTransferV2Failure.BadProof;
        try
        {
            if (!TaoCore.TransferOfferVerifyJoin(offer, TransferId, key, label, status.Proof ?? "")) return TaoTransferV2Failure.BadProof;
            Set(new TaoTransferOfferPhase.Asking(label, TaoCore.TransferOfferCode(offer, key), key));
            return null;
        }
        catch (InvalidOperationException) { return TaoTransferV2Failure.BadProof; }
    }

    /** The question's Add: the payload goes, sealed to the joined key. */
    internal async Task AddAsync()
    {
        if (Phase is not TaoTransferOfferPhase.Asking asking) return;
        Set(new TaoTransferOfferPhase.Sending(asking.Label));
        try
        {
            var @sealed = TaoCore.TransferOfferSeal(offer, TransferId, asking.JoinPublicKey, await payload());
            await api.PutTransferPayloadAsync(TransferId, @sealed);
        }
        catch (Exception error)
        {
            await EndAsync(TaoTransferV2Failures.Of(error) ?? TaoTransferV2Failure.NotOpened, cancel: true);
        }
    }

    /** Cancel, the dialog closed, or the screen left: the rendezvous is cancelled unless it is over. */
    internal Task CancelAsync() => EndAsync(null, cancel: true);
}

/**
 * N's side: joins the rendezvous of a link with this device's label and shows the code, then waits for the sealed payload
 * and opens it: the base64url body any transfer import reads, checked to name the link's server.
 */
internal sealed class TaoTransferReceiveSession(TaoCore.TransferJoin join, ITaoTransferJoinApi api, TimeSpan? poll = null)
{
    private readonly TimeSpan _poll = poll ?? TaoTransferV2.Poll;

    internal string Server => join.Server;

    /** Joins once (no retry after a network failure); the code to show, "123456". */
    internal async Task<string> JoinAsync(string label, CancellationToken cancellationToken = default)
    {
        try { await api.JoinTransferAsync(join.TransferId, TaoCore.TransferJoinBody(join, TaoTransferV2.Label(label)), cancellationToken); }
        catch (Exception error) when (TaoTransferV2Failures.Of(error) is { } failure) { throw new TaoTransferV2Exception(failure); }
        return TaoCore.TransferJoinCode(join);
    }

    /** Waits for A's Add; the opened payload. */
    internal async Task<string> PayloadAsync(CancellationToken cancellationToken = default)
    {
        while (true)
        {
            cancellationToken.ThrowIfCancellationRequested();
            string? @sealed = null;
            try { @sealed = await api.FetchTransferPayloadAsync(join.TransferId, join.FetchToken, cancellationToken); }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { throw; }
            catch (Exception error) when (TaoTransferV2Failures.Of(error) is { } failure) { throw new TaoTransferV2Exception(failure); }
            catch (HttpRequestException) { /* The network: asked again. */ }
            catch (TaskCanceledException) { /* A request timeout: asked again. */ }
            if (@sealed is not null)
            {
                string opened;
                try { opened = TaoCore.TransferJoinOpen(join, @sealed); }
                catch (InvalidOperationException) { throw new TaoTransferV2Exception(TaoTransferV2Failure.NotOpened); }
                // The payload's server_url must be the link's server (normalized origins compared).
                try
                {
                    var info = TaoCore.ReadTransferInfo(opened);
                    if (!TaoServerAddress.Same(info.ServerUrl, join.Server)) throw new TaoTransferV2Exception(TaoTransferV2Failure.NotOpened);
                }
                catch (InvalidOperationException) { /* An expired or broken payload: the import says why. */ }
                return opened;
            }
            await Task.Delay(_poll, cancellationToken);
        }
    }
}

/** The two unsigned routes of the rendezvous, at the link's server: N has no account yet. */
internal sealed class TaoTransferJoinClient : ITaoTransferJoinApi, IDisposable
{
    private readonly HttpClient _http;
    private readonly Uri _base;

    internal TaoTransferJoinClient(string server, HttpMessageHandler? handler = null)
    {
        if (!Uri.TryCreate(server.TrimEnd('/') + "/", UriKind.Absolute, out var baseUri)
            || (baseUri.Scheme != Uri.UriSchemeHttps && !baseUri.IsLoopback))
            throw new TaoTransferV2Exception(TaoTransferV2Failure.NotLink);
        _base = baseUri;
        _http = new HttpClient(handler ?? TaoApiHttp.NewHandler(), disposeHandler: handler is null) { Timeout = TimeSpan.FromSeconds(30) };
    }

    public async Task JoinTransferAsync(string transferId, string bodyJson, CancellationToken cancellationToken = default)
    {
        using var content = new StringContent(bodyJson, Encoding.UTF8);
        content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
        using var response = await _http.PostAsync(new Uri(_base, $"v1/transfers/{Uri.EscapeDataString(transferId)}/join"), content, cancellationToken);
        await TaoTransferRoutes.EnsureAsync(response, cancellationToken);
    }

    public async Task<string?> FetchTransferPayloadAsync(string transferId, string fetchToken, CancellationToken cancellationToken = default)
    {
        using var response = await _http.GetAsync(
            new Uri(_base, $"v1/transfers/{Uri.EscapeDataString(transferId)}/payload?token={Uri.EscapeDataString(fetchToken)}"), cancellationToken);
        await TaoTransferRoutes.EnsureAsync(response, cancellationToken);
        var bytes = await TaoResponseBytes.ReadAsync(response.Content, TaoTransferRoutes.PayloadResponseLimit, cancellationToken);
        using var json = JsonDocument.Parse(bytes);
        var root = json.RootElement;
        return root.TryGetProperty("state", out var state) && state.ValueKind == JsonValueKind.String && state.GetString() == "sealed"
            && root.TryGetProperty("sealed", out var sealedValue) && sealedValue.ValueKind == JsonValueKind.String
            ? sealedValue.GetString() : null;
    }

    public void Dispose() => _http.Dispose();
}

internal static class TaoTransferRoutes
{
    /** The sealed payload is at most 256 KiB decoded; its base64url and the JSON around it stay well under 512 KiB. */
    internal const int PayloadResponseLimit = 512 * 1024;

    /** A refusal as an HttpRequestException carrying the broker's code (Data["tao-error"]), as TaoServerClient's are. */
    internal static async Task EnsureAsync(HttpResponseMessage response, CancellationToken cancellationToken)
    {
        if (response.IsSuccessStatusCode) return;
        byte[] bytes = [];
        try { bytes = await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken); }
        catch (Exception unread) when (unread is HttpRequestException or InvalidDataException) { }
        var failure = new HttpRequestException(
            TaoText.Get("server_status", (int)response.StatusCode, response.ReasonPhrase, Encoding.UTF8.GetString(bytes)), null, response.StatusCode);
        if (TaoBrokerError.Read(bytes) is { } error) failure.Data["tao-error"] = error.Code;
        throw failure;
    }
}
