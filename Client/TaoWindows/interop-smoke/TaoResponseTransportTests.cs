using System.Net;
using TaoWindows;

internal static class TaoResponseTransportTests
{
    internal sealed class CountingStream(long length) : Stream
    {
        internal long Count;
        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => throw new NotSupportedException();
        public override long Position { get => Count; set => throw new NotSupportedException(); }
        public override int Read(byte[] buffer, int offset, int count)
        {
            var read = (int)Math.Min(count, length - Count); Array.Fill(buffer, (byte)'x', offset, read); Count += read; return read;
        }
        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            var read = (int)Math.Min(buffer.Length, length - Count); buffer.Span[..read].Fill((byte)'x'); Count += read; return ValueTask.FromResult(read);
        }
        public override void Flush() { }
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }
    internal sealed class Handler(HttpStatusCode status, CountingStream stream, string contentType = "application/json") : HttpMessageHandler
    {
        internal int Calls;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Calls++;
            if (!request.Headers.Contains("x-tao-signature")) throw new Exception("Missing transport signature");
            var response = new HttpResponseMessage(status) { Content = new StreamContent(stream) };
            response.Content.Headers.ContentType = new(contentType);
            response.Headers.TransferEncodingChunked = true;
            response.Headers.Location = new Uri("http://foreign.invalid/refused");
            return Task.FromResult(response);
        }
    }
    internal static async Task RunAsync(TaoIdentityHandle identity)
    {
        var descriptor = new TaoBlobDescriptor(new string('a', 32), TaoBlobCrypto.Encode(new byte[32]), new string('b', 64), 0);
        // The raw form (raw-file-upload) reads its receipt and errors under the same bounds as the JSON form.
        foreach (var raw in new[] { false, true })
        foreach (var status in new[] { HttpStatusCode.OK, HttpStatusCode.InternalServerError, HttpStatusCode.Redirect, HttpStatusCode.TemporaryRedirect })
        {
            var stream = new CountingStream(256 * 1024);
            var handler = new Handler(status, stream);
            using var client = new TaoServerClient("https://broker.invalid", identity, "bounded-test", handler);
            try { await client.UploadFileAsync("self", [], raw); throw new Exception("Expected receipt/error overflow"); }
            catch (InvalidDataException)
            {
                if (stream.Count != 65537 || handler.Calls != 1) throw new Exception("POST transport consumed an unbounded/chunked/refused-redirect body");
            }
        }
        foreach (var status in new[] { HttpStatusCode.BadRequest, HttpStatusCode.Redirect, HttpStatusCode.PermanentRedirect })
        {
            var stream = new CountingStream(256 * 1024); var handler = new Handler(status, stream);
            using var client = new TaoServerClient("https://broker.invalid", identity, "bounded-test", handler);
            try { await client.FetchFileAsync(descriptor); throw new Exception("Expected error overflow"); }
            catch (InvalidDataException) { if (stream.Count != 65537 || handler.Calls != 1) throw new Exception("GET error body/redirect exceeded its limit"); }
        }
        // A binary success is governed by the encrypted-file limit, not the JSON receipt/error limit.
        var binary = new CountingStream(TaoBlobCrypto.MaxEncryptedBytes);
        using (var client = new TaoServerClient("https://broker.invalid", identity, "bounded-test", new Handler(HttpStatusCode.OK, binary, "application/octet-stream")))
        {
            var bytes = await client.FetchFileAsync(descriptor with { SizeBytes = TaoBlobCrypto.MaxEncryptedBytes - 28 });
            if (bytes.Length != TaoBlobCrypto.MaxEncryptedBytes || binary.Count != bytes.Length) throw new Exception("64 MiB binary success was incorrectly receipt-capped");
        }
        var tooLong = new CountingStream(256 * 1024);
        using (var client = new TaoServerClient("https://broker.invalid", identity, "bounded-test", new Handler(HttpStatusCode.OK, tooLong, "application/octet-stream")))
        {
            try { await client.FetchFileAsync(descriptor); throw new Exception("Expected binary overflow"); }
            catch (InvalidDataException) { if (tooLong.Count != 29) throw new Exception("Binary response read beyond descriptor+1"); }
        }
        Console.WriteLine("Actual signed file transport bounded receipt/error/chunked/redirect and 64 MiB success tests passed.");
    }
}
