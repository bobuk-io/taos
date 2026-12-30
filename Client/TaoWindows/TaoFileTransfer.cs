using System.Net;
using System.Net.Http.Headers;

namespace TaoWindows;

/**
 * The idle watchdog of one encrypted-file request (docs/client.md "File transfer"). It cancels when no bytes have
 * moved for the idle period, not when the whole transfer runs longer than some fixed time: 64 MiB over a slow
 * uplink may take minutes, and the ordinary 30 s request timeout used to cut such uploads off mid-body.
 * Every chunk written or read calls <see cref="Progress"/>.
 */
internal sealed class TaoTransferIdle : IDisposable
{
    private readonly CancellationTokenSource _source;
    private readonly CancellationToken _caller;
    private readonly TimeSpan _idle;

    internal TaoTransferIdle(TimeSpan idle, CancellationToken caller)
    {
        _idle = idle;
        _caller = caller;
        _source = CancellationTokenSource.CreateLinkedTokenSource(caller);
        _source.CancelAfter(idle);
    }

    internal CancellationToken Token => _source.Token;

    /** The watchdog fired, not the caller: the transfer stalled rather than being abandoned. */
    internal bool TimedOut => _source.IsCancellationRequested && !_caller.IsCancellationRequested;

    internal void Progress()
    {
        // Rescheduling a source that already fired changes nothing; one that is gone has no request left to watch.
        try { _source.CancelAfter(_idle); }
        catch (ObjectDisposedException) { }
    }

    internal TimeoutException Stalled(Exception inner) =>
        new(TaoText.Get("transfer_stalled", _idle.TotalSeconds), inner);

    public void Dispose() => _source.Dispose();
}

/**
 * A request body written in chunks, each one reported to the idle watchdog, so a large upload over a slow link
 * counts as progressing for as long as bytes keep leaving. The length is known up front, so the request carries
 * Content-Length rather than chunked encoding.
 */
internal sealed class TaoUploadContent : HttpContent
{
    private const int ChunkBytes = 64 * 1024;
    private readonly byte[] _body;
    private readonly Action _progress;

    internal TaoUploadContent(byte[] body, string mediaType, Action progress)
    {
        _body = body;
        _progress = progress;
        Headers.ContentType = new MediaTypeHeaderValue(mediaType);
    }

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) =>
        SerializeToStreamAsync(stream, context, CancellationToken.None);

    protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken cancellationToken)
    {
        for (var offset = 0; offset < _body.Length; offset += ChunkBytes)
        {
            await stream.WriteAsync(_body.AsMemory(offset, Math.Min(ChunkBytes, _body.Length - offset)), cancellationToken).ConfigureAwait(false);
            _progress();
        }
    }

    protected override bool TryComputeLength(out long length)
    {
        length = _body.Length;
        return true;
    }
}

/** What a download does with the answer to one attempt. */
internal enum TaoFileResumeStep
{
    /** A 206 that starts exactly where the bytes received so far end: append it. */
    Append,
    /** A 200: the whole file, from its first byte (also the ordinary answer to a first attempt). */
    Restart,
    /** Anything else: the download fails. */
    Fail
}

/**
 * The resume rules of docs/client.md "File transfer", apart from the network so they can be tested without one.
 * A download that breaks off is retried up to <see cref="MaxRetries"/> times, each with a fresh signed request
 * (nonces are single-use) carrying <c>Range: bytes=&lt;received&gt;-</c>.
 */
internal static class TaoFileResume
{
    internal const int MaxRetries = 3;

    /**
     * The Range header of an attempt after <paramref name="received"/> bytes. A first attempt asks for the whole
     * file: the broker hashes only a whole-file response as it streams, so it never sends a complete body that
     * differs from the upload.
     */
    internal static string? RangeHeader(long received) => received > 0 ? $"bytes={received}-" : null;

    internal static TaoFileResumeStep Decide(long received, long expected, HttpStatusCode status, ContentRangeHeaderValue? range)
    {
        if (status == HttpStatusCode.OK) return TaoFileResumeStep.Restart;
        // A 206 is appended only when it answers the range this client asked for: it starts at the bytes received,
        // fits inside the file the descriptor names and, when it states the file's size, states the right one.
        if (status == HttpStatusCode.PartialContent && received > 0
            && range is { From: { } from } && string.Equals(range.Unit, "bytes", StringComparison.OrdinalIgnoreCase)
            && from == received
            && (range.To is not { } to || to >= from && to < expected)
            && (range.Length is not { } length || length == expected))
            return TaoFileResumeStep.Append;
        return TaoFileResumeStep.Fail;
    }

    /**
     * Whether a failed attempt broke off and is worth resuming: the connection was lost or reset, the body ended
     * early, or no bytes moved for the idle period. An answer the broker gave (an HTTP status), bytes that fail
     * the checks and the caller's own cancellation are final.
     */
    internal static bool IsBreak(Exception error, bool idleTimedOut, bool callerCancelled) =>
        !callerCancelled && (error is IOException || error is HttpRequestException { StatusCode: null }
            || idleTimedOut && error is OperationCanceledException);
}

/**
 * The parts of a big file already on the broker, kept while the app runs: a send that failed half way (the link
 * dropped on part 3 of 4) uploads only what is missing when it is tried again, under the same key
 * (docs/protocol.md "Big files in parts"). Keyed by the server, the account, the recipient and the plaintext's
 * digest; a finished upload takes its entry away.
 */
internal sealed class TaoFilePartUploads
{
    internal static readonly TaoFilePartUploads Shared = new();
    /** The file's key and the one-file descriptors of the parts uploaded so far, in order. */
    internal sealed record Upload(byte[] Key, IReadOnlyList<TaoBlobDescriptor> Parts);
    private readonly Dictionary<string, Upload> _uploads = new(StringComparer.Ordinal);

    internal static string Key(string server, string account, string recipient, byte[] plaintext) =>
        server + "\n" + account + "\n" + recipient + "\n" + TaoBlobCrypto.Hash(plaintext);
    internal Upload? Progress(string key) { lock (_uploads) return _uploads.GetValueOrDefault(key); }
    internal void Record(string key, Upload? upload)
    {
        lock (_uploads)
        {
            if (upload is null) _uploads.Remove(key);
            else _uploads[key] = upload;
        }
    }
}
