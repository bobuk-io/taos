using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text.Json;

namespace TaoWindows;

/**
 * Big files in parts (docs/protocol.md "Big files in parts", `blob.parts`): the descriptor on the wire, its checks,
 * the `file_ids` hint, and a 200 MiB file going up in parts to an in-memory broker — a part whose upload breaks
 * off is sent again on its own, a send that failed half way uploads only the missing parts when tried again — and
 * coming back part by part through the cache, pinned offline.
 */
internal static class TaoFilePartsTests
{
    private static string Id(char c) => new(c, 32);

    internal static async Task RunAsync(TaoIdentityHandle identity)
    {
        RunDescriptor();
        await RunTransferAsync(identity);
        Console.WriteLine("Big files in parts passed.");
    }

    private static void RunDescriptor()
    {
        var key = TaoBlobCrypto.Encode(new byte[32]);
        var digest = new string('a', 64);
        var json = $$"""
            {"key_b64":"{{key}}","size_bytes":67108846,"file_id":"{{Id('f')}}","sha256":"{{new string('b', 64)}}",
             "parts":[{"file_id":"{{Id('1')}}","sha256":"{{digest}}","size_bytes":67108864},
                      {"file_id":"{{Id('2')}}","sha256":"{{digest}}","size_bytes":38}]}
            """;
        var blob = JsonSerializer.Deserialize<TaoBlobDescriptor>(json)!;
        blob.Validate();
        Check(blob.FileId == Id('1') && blob.Sha256 == digest, "The parts decide: the first one names the file");
        Check(blob.FileIds.SequenceEqual([Id('1'), Id('2')]), "Every part's id, in order");
        Check(blob.CiphertextBytes == 67108864 + 38, "All the ciphertext");
        Check(blob.PartDescriptors().Select(part => part.SizeBytes).SequenceEqual([(long)TaoBlobCrypto.PartPlaintextBytes, 10L]), "Each part as a one-file descriptor");
        using (var written = JsonDocument.Parse(JsonSerializer.Serialize(blob)))
        {
            var root = written.RootElement;
            Check(root.GetProperty("file_id").GetString() == Id('1') && root.GetProperty("parts").GetArrayLength() == 2, "Written with the first part on top and the parts");
        }
        Check(JsonSerializer.Deserialize<TaoBlobDescriptor>(JsonSerializer.Serialize(blob)) == blob, "Read back the same");
        var bare = $$"""{"key_b64":"{{key}}","size_bytes":10,"parts":[{"file_id":"{{Id('3')}}","sha256":"{{digest}}","size_bytes":38}]}""";
        Check(JsonSerializer.Deserialize<TaoBlobDescriptor>(bare)!.FileId == Id('3'), "A descriptor without the top ids reads the same");
        var small = new TaoBlobDescriptor(Id('c'), key, digest, 1);
        Check(!JsonSerializer.Serialize(small).Contains("parts"), "A small file has no parts");
        Check(small.FileIds.SequenceEqual([Id('c')]) && small.PartDescriptors().Single() == small, "A small file is its own only part");

        var part = new TaoBlobPart(Id('1'), digest, 38);
        TaoBlobDescriptor With(IReadOnlyList<TaoBlobPart> parts, long size, string? top = null) =>
            new(top ?? (parts.Count > 0 ? parts[0].FileId : Id('1')), key, digest, size, parts);
        With([part], 10).Validate();
        foreach (var bad in new[]
        {
            With([], 0), With([part], 11), With([part, part], 20), With([part], 10, Id('9')),
            With([new TaoBlobPart(Id('1'), digest, 27)], -1),
            With([new TaoBlobPart(Id('1'), digest, 64L * 1024 * 1024 + 1)], 64L * 1024 * 1024 - 27),
            With([new TaoBlobPart("ABC", digest, 38)], 10),
        }) Fails(() => bad.Validate());
        Fails(() => (small with { SizeBytes = TaoBlobCrypto.PartPlaintextBytes + 1L }).Validate());

        var payload = JsonSerializer.Serialize(new
        {
            version = "v1", kind = "tao-silence-message",
            attachments = new object[]
            {
                new { kind = "file", data = "", blob = With([part, new TaoBlobPart(Id('2'), digest, 38)], 20) },
                new { kind = "image", data = "", blob = small },
            },
        });
        Check(TaoDeletionKeys.FileIds(payload).SequenceEqual([Id('1'), Id('2'), Id('c')]), "file_ids names every part in order");
    }

    private static async Task RunTransferAsync(TaoIdentityHandle identity)
    {
        var broker = new MemoryBroker();
        using var client = new TaoServerClient("http://127.0.0.1:9", identity, "parts-device", broker) { FileRetryPause = TimeSpan.Zero };
        var plaintext = new byte[200 * 1024 * 1024];
        RandomNumberGenerator.Fill(plaintext.AsSpan(0, 1 << 20));
        for (var offset = 1 << 20; offset < plaintext.Length; offset += 1 << 20) plaintext.AsSpan(0, 1 << 20).CopyTo(plaintext.AsSpan(offset));
        plaintext[^1] ^= 0x5a;
        var full = 64L * 1024 * 1024;

        // The second part's first upload breaks off: it alone is sent again.
        broker.BreakUploads = new Queue<bool>([false, true]);
        var blob = await client.UploadFileAsync("recipient", plaintext, raw: true);
        Check(blob.Parts?.Select(part => part.SizeBytes).SequenceEqual([full, full, full, plaintext.Length - 3 * (full - 28) + 28]) == true,
            "200 MiB goes as three full parts and the rest");
        Check(broker.Uploads == 5 && broker.Files.Count == 4, "Only the broken part went again");
        Check(broker.Paths.All(path => path == "/v1/files/raw/recipient"), "Every part goes as a raw upload to the recipient");
        Check(blob.Parts!.Select(part => broker.Files[part.FileId].AsSpan(0, 12).ToArray()).Select(Convert.ToHexString).Distinct().Count() == 4,
            "Each part has its own nonce");

        // A send that fails on its third part, for good, keeps the first two; sending the same file again uploads the rest.
        var second = (byte[])plaintext.Clone(); second[0] ^= 1;
        broker.Uploads = 0;
        broker.BreakUploads = new Queue<bool>([false, false, true, true, true, true]);
        try { await client.UploadFileAsync("recipient", second, raw: true); throw new Exception("Expected the third part to fail"); }
        catch (Exception error) when (error is IOException or HttpRequestException) { }
        Check(broker.Uploads == 6, "The third part was tried four times");
        broker.Uploads = 0;
        var resumed = await client.UploadFileAsync("recipient", second, raw: true);
        Check(broker.Uploads == 2 && resumed.Parts!.Count == 4, "Sending it again uploads only the two missing parts");

        // Another device opens it part by part, through its cache, and pins it.
        var cacheRoot = Path.Combine(Path.GetTempPath(), "tao-parts-" + Guid.NewGuid().ToString("N"));
        try
        {
            var files = new TaoAttachmentFiles(client, cacheRoot, "http://127.0.0.1:9", "account");
            var attachment = new TaoMessageAttachmentPayload("file", "big.bin", "application/octet-stream", "", Blob: blob);
            Check(!files.IsCached(attachment), "Nothing is cached yet");
            broker.Fetches = 0;
            Check((await files.FetchAsync(attachment)).AsSpan().SequenceEqual(plaintext), "The file in parts opens");
            Check(broker.Fetches == 4 && files.IsCached(attachment), "Each part fetched once, all of them kept");
            broker.Fetches = 0;
            Check((await files.FetchAsync(attachment)).AsSpan().SequenceEqual(plaintext) && broker.Fetches == 0, "A cached file in parts opens without the broker");
            await files.SetPinnedAsync(attachment, true);
            Check(files.IsPinned(attachment), "Every part pinned");
            await files.SetPinnedAsync(attachment, false);
            Check(!files.IsPinned(attachment), "Every part unpinned");
            var resumedAttachment = attachment with { Blob = resumed };
            Check((await files.FetchAsync(resumedAttachment)).AsSpan().SequenceEqual(second), "The resumed upload opens as the file sent");
            // A part the broker changed fails the file.
            files.Forget(resumed);
            broker.Files[resumed.Parts![2].FileId][^1] ^= 1;
            try { await files.FetchAsync(resumedAttachment); throw new Exception("Expected a changed part to fail"); }
            catch (InvalidDataException) { }
            catch (CryptographicException) { }
        }
        finally { if (Directory.Exists(cacheRoot)) Directory.Delete(cacheRoot, true); }
    }

    /** Raw uploads and whole downloads of encrypted files, kept in memory; an upload can be made to break off. */
    private sealed class MemoryBroker : HttpMessageHandler
    {
        internal readonly Dictionary<string, byte[]> Files = new();
        internal readonly List<string> Paths = [];
        internal Queue<bool> BreakUploads = new();
        internal int Uploads;
        internal int Fetches;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath;
            if (request.Method == HttpMethod.Post && path.StartsWith("/v1/files/raw/"))
            {
                Uploads++;
                Paths.Add(path);
                var body = await request.Content!.ReadAsByteArrayAsync(cancellationToken);
                if (BreakUploads.Count > 0 && BreakUploads.Dequeue()) throw new IOException("Connection reset");
                var id = Convert.ToHexString(RandomNumberGenerator.GetBytes(16)).ToLowerInvariant();
                Files[id] = body;
                var receipt = JsonSerializer.Serialize(new { file_id = id, sha256 = TaoBlobCrypto.Hash(body), size_bytes = body.LongLength, created_at = 1 });
                var answer = new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(receipt) };
                answer.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
                return answer;
            }
            if (request.Method == HttpMethod.Get && path.StartsWith("/v1/files/") && Files.TryGetValue(path["/v1/files/".Length..], out var file))
            {
                Fetches++;
                var answer = new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(file.ToArray()) };
                answer.Content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
                return answer;
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound) { Content = new StringContent("{\"error\":\"not found\"}") };
        }
    }

    private static void Fails(Action action)
    {
        try { action(); }
        catch (Exception error) when (error is InvalidDataException or JsonException) { return; }
        throw new Exception("Expected an invalid descriptor to be refused");
    }

    private static void Check(bool value, string label)
    {
        if (!value) throw new Exception(label);
    }
}
