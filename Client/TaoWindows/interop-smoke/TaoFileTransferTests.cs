using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text.Json;

namespace TaoWindows;

/** Encrypted-file transfer (docs/client.md "File transfer"): resume, idle timeouts and raw uploads, against scripted answers. */
internal static class TaoFileTransferTests
{
    /** The resume rules alone, with no client and no network. */
    internal static void RunDecisions()
    {
        Check(TaoFileResume.RangeHeader(0) is null, "A first attempt asks for the whole file");
        Check(TaoFileResume.RangeHeader(4096) == "bytes=4096-", "A resumed attempt asks from the bytes received");
        Check(Decide(0, HttpStatusCode.OK, null) == TaoFileResumeStep.Restart, "A first attempt reads a 200");
        Check(Decide(500, HttpStatusCode.OK, null) == TaoFileResumeStep.Restart, "A 200 to a resumed request starts over");
        Check(Decide(500, HttpStatusCode.PartialContent, new ContentRangeHeaderValue(500, 999, 1000)) == TaoFileResumeStep.Append, "A 206 from the bytes received is appended");
        Check(Decide(500, HttpStatusCode.PartialContent, new ContentRangeHeaderValue(500, 799)) == TaoFileResumeStep.Append, "A shorter 206 without a size is appended and resumed again");
        Check(Decide(500, HttpStatusCode.PartialContent, new ContentRangeHeaderValue(499, 999, 1000)) == TaoFileResumeStep.Fail, "A 206 that starts earlier fails");
        Check(Decide(500, HttpStatusCode.PartialContent, new ContentRangeHeaderValue(501, 999, 1000)) == TaoFileResumeStep.Fail, "A 206 that starts later fails");
        Check(Decide(500, HttpStatusCode.PartialContent, new ContentRangeHeaderValue(500, 1999, 2000)) == TaoFileResumeStep.Fail, "A 206 of another file size fails");
        Check(Decide(500, HttpStatusCode.PartialContent, new ContentRangeHeaderValue(500, 1000)) == TaoFileResumeStep.Fail, "A 206 past the file's end fails");
        Check(Decide(500, HttpStatusCode.PartialContent, new ContentRangeHeaderValue(1000)) == TaoFileResumeStep.Fail, "A 206 without a range fails");
        Check(Decide(500, HttpStatusCode.PartialContent, null) == TaoFileResumeStep.Fail, "A 206 without Content-Range fails");
        Check(Decide(500, HttpStatusCode.PartialContent, new ContentRangeHeaderValue(500, 999, 1000) { Unit = "items" }) == TaoFileResumeStep.Fail, "A 206 in another unit fails");
        Check(Decide(0, HttpStatusCode.PartialContent, new ContentRangeHeaderValue(0, 999, 1000)) == TaoFileResumeStep.Fail, "A 206 nobody asked for fails");
        Check(Decide(500, HttpStatusCode.RequestedRangeNotSatisfiable, new ContentRangeHeaderValue(1000)) == TaoFileResumeStep.Fail, "A 416 fails");
        Check(Decide(500, HttpStatusCode.NotFound, null) == TaoFileResumeStep.Fail, "A 404 fails");

        Check(TaoFileResume.IsBreak(new IOException("reset"), false, false), "A reset connection is a break");
        Check(TaoFileResume.IsBreak(new HttpRequestException("refused"), false, false), "A failed connection is a break");
        Check(TaoFileResume.IsBreak(new TaskCanceledException(), true, false), "An idle timeout is a break");
        Check(!TaoFileResume.IsBreak(new HttpRequestException("gone", null, HttpStatusCode.NotFound), false, false), "An HTTP answer is final");
        Check(!TaoFileResume.IsBreak(new InvalidDataException(), false, false), "Bytes that fail the checks are final");
        Check(!TaoFileResume.IsBreak(new InvalidDataException(), true, false), "Bytes that fail the checks are final even as the watchdog fires");
        Check(!TaoFileResume.IsBreak(new IOException("reset"), false, true), "The caller's cancellation is final");
        Check(!TaoFileResume.IsBreak(new TaskCanceledException(), false, false), "A cancellation that is not the watchdog's is final");
        Console.WriteLine("File resume decisions passed.");
    }

    internal static async Task RunAsync(TaoIdentityHandle identity)
    {
        RunDecisions();
        var plaintext = RandomNumberGenerator.GetBytes(300_000);
        var (encrypted, key) = TaoBlobCrypto.Encrypt(plaintext);
        var blob = new TaoBlobDescriptor(new string('c', 32), key, TaoBlobCrypto.Hash(encrypted), plaintext.Length);
        var size = encrypted.Length;

        // A body that breaks off resumes from the bytes received, in a freshly signed request, and is appended.
        var resumed = new ScriptedHandler(
            (_, _) => Whole(encrypted, 100_000, Ending.Reset),
            (request, _) => Partial(encrypted, request));
        Check(TaoBlobCrypto.Decrypt(blob, await FetchAsync(identity, resumed, blob)).SequenceEqual(plaintext), "A resumed download opens");
        Check(resumed.Ranges.SequenceEqual([null, "bytes=100000-"]), "The resumed request asks from the bytes received");
        Check(resumed.Nonces.Distinct().Count() == 2, "Every attempt is signed afresh");
        Check(resumed.Paths.All(path => path == "/v1/files/" + blob.FileId), "Every attempt asks for the same file");

        // A 200 to the resumed request starts the file over.
        var restarted = new ScriptedHandler(
            (_, _) => Whole(encrypted, 100_000, Ending.Reset),
            (_, _) => Whole(encrypted, size, Ending.Finish));
        Check((await FetchAsync(identity, restarted, blob)).SequenceEqual(encrypted), "A 200 restarts the file");

        // A body that simply ends short of its length broke off too.
        var shortBody = new ScriptedHandler(
            (_, _) => Whole(encrypted, 100_000, Ending.Finish),
            (request, _) => Partial(encrypted, request));
        Check((await FetchAsync(identity, shortBody, blob)).SequenceEqual(encrypted), "A short body is resumed");

        // A 206 that starts anywhere but the bytes received fails rather than splicing the wrong bytes.
        var misplaced = new ScriptedHandler(
            (_, _) => Whole(encrypted, 100_000, Ending.Reset),
            (_, _) => Task.FromResult(Answer(HttpStatusCode.PartialContent, new ScriptedStream(encrypted, 99_999, size, Ending.Finish), new ContentRangeHeaderValue(99_999, size - 1, size))));
        await FailsAsync<InvalidDataException>(() => FetchAsync(identity, misplaced, blob), "A misplaced 206 fails");
        Check(misplaced.Ranges.Count == 2, "A misplaced 206 is not retried");

        // Anything but 200 or a matching 206 fails: here a 416.
        var unsatisfiable = new ScriptedHandler(
            (_, _) => Whole(encrypted, 100_000, Ending.Reset),
            (_, _) => Task.FromResult(Answer(HttpStatusCode.RequestedRangeNotSatisfiable, new MemoryStream(), new ContentRangeHeaderValue(size))));
        var refused = await FailsAsync<HttpRequestException>(() => FetchAsync(identity, unsatisfiable, blob), "A 416 fails");
        Check(refused.StatusCode == HttpStatusCode.RequestedRangeNotSatisfiable && unsatisfiable.Ranges.Count == 2, "A 416 is final");

        // Three retries at most, each resuming where the last one stopped.
        var breaking = new ScriptedHandler(Enumerable.Range(0, 4).Select(attempt =>
            (Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>>)((request, _) => attempt == 0
                ? Whole(encrypted, 50_000, Ending.Reset)
                : Partial(encrypted, request, 50_000, Ending.Reset))).ToArray());
        await FailsAsync<IOException>(() => FetchAsync(identity, breaking, blob), "A download that keeps breaking fails");
        Check(breaking.Ranges.SequenceEqual([null, "bytes=50000-", "bytes=100000-", "bytes=150000-"]), "Each retry resumes from the bytes received");

        // No bytes for the idle period counts as a break: in the body, and while waiting for the headers.
        var idle = TimeSpan.FromMilliseconds(300);
        var stalledBody = new ScriptedHandler(
            (_, _) => Whole(encrypted, 100_000, Ending.Stall),
            (request, _) => Partial(encrypted, request));
        Check((await FetchAsync(identity, stalledBody, blob, idle)).SequenceEqual(encrypted), "A stalled body is resumed");
        Check(stalledBody.Ranges.SequenceEqual([null, "bytes=100000-"]), "A stalled body resumes from the bytes received");
        var stalledHeaders = new ScriptedHandler(
            async (_, cancellationToken) => { await Task.Delay(Timeout.Infinite, cancellationToken); throw new InvalidOperationException(); },
            (_, _) => Whole(encrypted, size, Ending.Finish));
        Check((await FetchAsync(identity, stalledHeaders, blob, idle)).SequenceEqual(encrypted), "A request with no answer is retried");
        var neverMoves = new ScriptedHandler(Enumerable.Repeat(
            (Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>>)((_, _) => Whole(encrypted, 0, Ending.Stall)), 4).ToArray());
        await FailsAsync<TimeoutException>(() => FetchAsync(identity, neverMoves, blob, idle), "A download that never moves times out");
        Check(neverMoves.Ranges.Count == 4, "A stalled download is retried three times");

        // Raw uploads: the ciphertext itself, in a signed POST to /v1/files/raw/{recipient}.
        var rawBody = Array.Empty<byte>();
        var raw = new ScriptedHandler(async (request, cancellationToken) =>
        {
            Check(request.Method == HttpMethod.Post && request.RequestUri!.AbsolutePath == "/v1/files/raw/peer-account_1", "Raw upload route");
            Check(request.Content!.Headers.ContentType?.MediaType == "application/octet-stream", "Raw upload content type");
            rawBody = await request.Content.ReadAsByteArrayAsync(cancellationToken);
            Check(request.Content.Headers.ContentLength == rawBody.Length, "Raw upload declares its length");
            return Receipt(rawBody);
        });
        var rawBlob = await UploadAsync(identity, raw, plaintext, true);
        Check(rawBody.Length == plaintext.Length + 28 && TaoBlobCrypto.Decrypt(rawBlob, rawBody).SequenceEqual(plaintext), "The raw body is the ciphertext of the file");

        // Without the capability, the JSON form, exactly as before.
        var jsonBody = Array.Empty<byte>();
        var json = new ScriptedHandler(async (request, cancellationToken) =>
        {
            Check(request.RequestUri!.AbsolutePath == "/v1/files" && request.Content!.Headers.ContentType?.MediaType == "application/json", "JSON upload route");
            using var document = JsonDocument.Parse(await request.Content!.ReadAsByteArrayAsync(cancellationToken));
            Check(document.RootElement.EnumerateObject().Count() == 2 && document.RootElement.GetProperty("recipient_account_id").GetString() == "peer-account_1", "JSON upload carries only the recipient and the ciphertext");
            jsonBody = TaoBlobCrypto.Decode(document.RootElement.GetProperty("ciphertext").GetString()!);
            return Receipt(jsonBody);
        });
        var jsonBlob = await UploadAsync(identity, json, plaintext, false);
        Check(TaoBlobCrypto.Decrypt(jsonBlob, jsonBody).SequenceEqual(plaintext), "The JSON body carries the ciphertext of the file");

        // An upload that keeps moving may take longer than the idle period; one that stops moving times out.
        var large = RandomNumberGenerator.GetBytes(2 * 1024 * 1024);
        var slowIdle = TimeSpan.FromMilliseconds(400);
        var slow = new ScriptedHandler(async (request, cancellationToken) =>
        {
            var sink = new SlowSink(TimeSpan.FromMilliseconds(40));
            await request.Content!.CopyToAsync(sink, cancellationToken);
            return Receipt(sink.Received.ToArray());
        });
        var clock = Stopwatch.StartNew();
        await UploadAsync(identity, slow, large, true, slowIdle);
        Check(clock.Elapsed > slowIdle, "The slow upload outlasted the idle period, so the test means something");
        // A stalled upload is a break too: sent again, as a fresh signed request, three more times (docs/protocol.md
        // "Big files in parts" — every part, and a whole small file, alike).
        var stalledUpload = new ScriptedHandler(Enumerable.Repeat(
            (Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>>)(async (_, cancellationToken) =>
            {
                await Task.Delay(Timeout.Infinite, cancellationToken);
                throw new InvalidOperationException();
            }), 4).ToArray());
        await FailsAsync<TimeoutException>(() => UploadAsync(identity, stalledUpload, plaintext, true, idle), "An upload with no answer times out");
        Check(stalledUpload.Nonces.Count == 4 && stalledUpload.Nonces.Distinct().Count() == 4, "A stalled upload is sent again three times, signed afresh");
        Console.WriteLine("Resumable downloads, idle timeouts and raw/JSON uploads passed.");
    }

    private static TaoFileResumeStep Decide(long received, HttpStatusCode status, ContentRangeHeaderValue? range) =>
        TaoFileResume.Decide(received, 1000, status, range);

    private static async Task<byte[]> FetchAsync(TaoIdentityHandle identity, ScriptedHandler handler, TaoBlobDescriptor blob, TimeSpan? idle = null)
    {
        using var client = Client(identity, handler, idle);
        return await client.FetchFileAsync(blob);
    }

    private static async Task<TaoBlobDescriptor> UploadAsync(TaoIdentityHandle identity, ScriptedHandler handler, byte[] plaintext, bool raw, TimeSpan? idle = null)
    {
        using var client = Client(identity, handler, idle);
        return await client.UploadFileAsync("peer-account_1", plaintext, raw);
    }

    private static TaoServerClient Client(TaoIdentityHandle identity, ScriptedHandler handler, TimeSpan? idle) =>
        new("https://broker.invalid", identity, "transfer-test", handler)
        {
            FileIdleTimeout = idle ?? TimeSpan.FromSeconds(60),
            FileRetryPause = TimeSpan.Zero
        };

    private static Task<HttpResponseMessage> Whole(byte[] bytes, int until, Ending ending) =>
        Task.FromResult(Answer(HttpStatusCode.OK, new ScriptedStream(bytes, 0, until, ending)));

    /** A 206 for the range the request asked for, optionally breaking off after <paramref name="length"/> bytes of it. */
    private static Task<HttpResponseMessage> Partial(byte[] bytes, HttpRequestMessage request, int? length = null, Ending ending = Ending.Finish)
    {
        var range = request.Headers.GetValues("Range").Single();
        Check(range.StartsWith("bytes=", StringComparison.Ordinal) && range.EndsWith('-'), "A resumed request asks for bytes=<received>-");
        var start = int.Parse(range["bytes=".Length..^1]);
        var end = length is { } part ? Math.Min(bytes.Length, start + part) : bytes.Length;
        return Task.FromResult(Answer(HttpStatusCode.PartialContent, new ScriptedStream(bytes, start, end, ending),
            new ContentRangeHeaderValue(start, bytes.Length - 1, bytes.Length)));
    }

    private static HttpResponseMessage Answer(HttpStatusCode status, Stream body, ContentRangeHeaderValue? range = null)
    {
        var response = new HttpResponseMessage(status) { Content = new StreamContent(body) };
        response.Content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
        if (range is not null) response.Content.Headers.ContentRange = range;
        return response;
    }

    private static HttpResponseMessage Receipt(byte[] body)
    {
        var response = new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new ByteArrayContent(JsonSerializer.SerializeToUtf8Bytes(new
            {
                file_id = new string('d', 32), sha256 = TaoBlobCrypto.Hash(body), size_bytes = body.Length, created_at = 1
            }))
        };
        response.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
        return response;
    }

    private static async Task<T> FailsAsync<T>(Func<Task> action, string label) where T : Exception
    {
        try { await action(); }
        catch (T error) { return error; }
        throw new InvalidOperationException(label);
    }

    private static void Check(bool value, string label)
    {
        if (!value) throw new InvalidOperationException(label);
    }

    /** Answers each signed file request with the next scripted step and records what it asked for. */
    private sealed class ScriptedHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>>[] _steps;
        internal readonly List<string?> Ranges = [];
        internal readonly List<string> Nonces = [];
        internal readonly List<string> Paths = [];

        internal ScriptedHandler(params Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>>[] steps) => _steps = steps;

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            if (!request.Headers.Contains("x-tao-signature")) throw new InvalidOperationException("File requests must be signed.");
            Ranges.Add(request.Headers.TryGetValues("Range", out var range) ? range.Single() : null);
            Nonces.Add(request.Headers.GetValues("x-tao-nonce").Single());
            Paths.Add(request.RequestUri!.AbsolutePath);
            if (Ranges.Count > _steps.Length) throw new InvalidOperationException("More file requests than the script expects.");
            return _steps[Ranges.Count - 1](request, cancellationToken);
        }
    }

    private enum Ending { Finish, Reset, Stall }

    /** Bytes <paramref name="from"/>..<paramref name="to"/> of a file, in network-sized chunks, then an end, a reset or silence. */
    private sealed class ScriptedStream(byte[] bytes, int from, int to, Ending ending) : Stream
    {
        private int _position = from;
        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => throw new NotSupportedException();
        public override long Position { get => _position; set => throw new NotSupportedException(); }
        public override int Read(byte[] buffer, int offset, int count) => ReadAsync(buffer.AsMemory(offset, count)).AsTask().GetAwaiter().GetResult();
        public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) =>
            ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();
        public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            if (_position >= to)
            {
                if (ending == Ending.Reset) throw new IOException("The connection was reset (scripted).");
                if (ending == Ending.Stall) await Task.Delay(Timeout.Infinite, cancellationToken);
                return 0;
            }
            var count = Math.Min(Math.Min(buffer.Length, 16 * 1024), to - _position);
            bytes.AsMemory(_position, count).CopyTo(buffer);
            _position += count;
            return count;
        }
        public override void Flush() { }
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }

    /** A receiving end that takes a while over every chunk, like a slow uplink. */
    private sealed class SlowSink(TimeSpan pause) : Stream
    {
        internal readonly MemoryStream Received = new();
        public override bool CanRead => false;
        public override bool CanSeek => false;
        public override bool CanWrite => true;
        public override long Length => Received.Length;
        public override long Position { get => Received.Length; set => throw new NotSupportedException(); }
        public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default)
        {
            await Task.Delay(pause, cancellationToken);
            Received.Write(buffer.Span);
        }
        public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) =>
            WriteAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();
        public override void Write(byte[] buffer, int offset, int count) => WriteAsync(buffer, offset, count).GetAwaiter().GetResult();
        public override void Flush() { }
        public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
    }
}
