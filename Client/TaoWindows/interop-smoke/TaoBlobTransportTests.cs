using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace TaoWindows;

internal static class TaoBlobTransportTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        using var reservation = new TcpListener(IPAddress.Loopback, 0);
        reservation.Start();
        var port = ((IPEndPoint)reservation.LocalEndpoint).Port;
        reservation.Stop();
        var url = $"http://127.0.0.1:{port}";
        using var listener = new HttpListener();
        listener.Prefixes.Add(url + "/");
        listener.Start();
        using var cancellation = new CancellationTokenSource(TimeSpan.FromSeconds(120)); // A guard against a hang; a slow build machine needs more than 20 s.
        var root = Path.Combine(Path.GetTempPath(), "tao-transport-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        byte[]? encrypted = null;
        int fetches = 0, savedSends = 0, regularSends = 0, jsonUploads = 0, rawUploads = 0;
        var retainedSaved = new List<string>();
        var rangeStarts = new List<int>();
        bool encryptedFiles = true, rawFiles = false, breakNextFetch = false;
        TaskCompletionSource? holdFetch = null;
        var loop = Task.Run(async () =>
        {
            while (!cancellation.IsCancellationRequested)
            {
                HttpListenerContext context;
                try { context = await listener.GetContextAsync().WaitAsync(cancellation.Token); }
                catch (OperationCanceledException) { break; }
                var request = context.Request;
                if (request.Headers["x-tao-account-id"] != own.AccountId || string.IsNullOrEmpty(request.Headers["x-tao-signature"]))
                    throw new InvalidOperationException("Attachment and Saved APIs must be signed.");
                using var response = context.Response;
                response.ContentType = "application/json";
                byte[] output;
                if (request.Url!.AbsolutePath == "/v1/server-info")
                {
                    var capabilities = new List<string> { "saved-messages" };
                    if (encryptedFiles) capabilities.Add("encrypted-files");
                    if (rawFiles) capabilities.Add("raw-file-upload");
                    output = JsonSerializer.SerializeToUtf8Bytes(new { capabilities });
                }
                else if (request.Url.AbsolutePath == "/v1/files" && request.HttpMethod == "POST")
                {
                    using var body = await JsonDocument.ParseAsync(request.InputStream);
                    if (body.RootElement.EnumerateObject().Count() != 2 || body.RootElement.GetProperty("recipient_account_id").GetString() != own.AccountId)
                        throw new InvalidOperationException("Upload leaked metadata/key or changed recipient.");
                    encrypted = TaoBlobCrypto.Decode(body.RootElement.GetProperty("ciphertext").GetString()!);
                    Interlocked.Increment(ref jsonUploads);
                    output = JsonSerializer.SerializeToUtf8Bytes(new { file_id = new string('a', 32), sha256 = TaoBlobCrypto.Hash(encrypted), size_bytes = encrypted.Length, created_at = 1000 });
                }
                else if (request.Url.AbsolutePath == "/v1/files/raw/" + own.AccountId && request.HttpMethod == "POST")
                {
                    if (request.ContentType != "application/octet-stream" || request.Url.Query.Length != 0)
                        throw new InvalidOperationException("A raw upload is the bare ciphertext, addressed in the path.");
                    using var body = new MemoryStream();
                    await request.InputStream.CopyToAsync(body);
                    encrypted = body.ToArray();
                    Interlocked.Increment(ref rawUploads);
                    output = JsonSerializer.SerializeToUtf8Bytes(new { file_id = new string('a', 32), sha256 = TaoBlobCrypto.Hash(encrypted), size_bytes = encrypted.Length, created_at = 1000 });
                }
                else if (request.Url.AbsolutePath == "/v1/files/" + new string('a', 32) && request.HttpMethod == "GET")
                {
                    Interlocked.Increment(ref fetches);
                    if (holdFetch is { } hold) await hold.Task.WaitAsync(cancellation.Token);
                    response.ContentType = "application/octet-stream";
                    var stored = encrypted ?? throw new InvalidOperationException("No uploaded file");
                    if (request.Headers["Range"] is { } range)
                    {
                        // Only the form a resuming client sends: bytes=<received>-.
                        var start = int.Parse(range["bytes=".Length..^1]);
                        rangeStarts.Add(start);
                        response.StatusCode = 206;
                        response.AddHeader("Content-Range", $"bytes {start}-{stored.Length - 1}/{stored.Length}");
                        output = stored[start..];
                    }
                    else if (breakNextFetch)
                    {
                        // Half the body, then the connection is torn down: the client must resume, not fail.
                        breakNextFetch = false;
                        response.ContentLength64 = stored.Length;
                        await response.OutputStream.WriteAsync(stored.AsMemory(0, stored.Length / 2), cancellation.Token);
                        response.Abort();
                        continue;
                    }
                    else output = stored;
                }
                else if (request.Url.AbsolutePath == "/v1/saved-messages" && request.HttpMethod == "POST")
                {
                    using var body = await JsonDocument.ParseAsync(request.InputStream);
                    if (body.RootElement.GetProperty("sender_account_id").GetString() != own.AccountId
                        || body.RootElement.GetProperty("recipient_account_id").GetString() != own.AccountId)
                        throw new InvalidOperationException("Saved envelope not self-addressed");
                    if (body.RootElement.GetProperty("push_behavior").GetString() != "suppress") throw new InvalidOperationException("Saved controls/messages must be quiet.");
                    retainedSaved.Add(body.RootElement.GetRawText());
                    Interlocked.Increment(ref savedSends);
                    output = "{\"server_sequence\":10}"u8.ToArray();
                }
                else if (request.Url.AbsolutePath == "/v1/messages" && request.HttpMethod == "POST")
                {
                    Interlocked.Increment(ref regularSends);
                    output = "{\"server_sequence\":11}"u8.ToArray();
                }
                else throw new InvalidOperationException("Unexpected endpoint (including subscription or duplicate self-copy): " + request.Url.AbsolutePath);
                response.ContentLength64 = output.Length;
                await response.OutputStream.WriteAsync(output, cancellation.Token);
            }
        }, cancellation.Token);
        try
        {
            using var server = new TaoServerClient(url, identity, "interop-smoke-device") { FileRetryPause = TimeSpan.Zero };
            var files = new TaoAttachmentFiles(server, root, url, own.AccountId);
            var inline = new TaoMessageAttachmentPayload("file", "private.txt", "text/plain", TaoBlobCrypto.Encode("private bytes"u8));
            var remote = await files.PrepareAsync(own.AccountId, inline, cancellation.Token);
            if (remote.Blob is null || remote.Data != "" || fetches != 0) throw new InvalidOperationException("Prepare must upload descriptor without fetching.");
            var decoded = JsonSerializer.Deserialize<TaoMessageAttachmentPayload>(JsonSerializer.Serialize(remote))!;
            if (fetches != 0) throw new InvalidOperationException("Decode must not fetch files.");
            if (!Encoding.UTF8.GetString(await files.FetchAsync(decoded, cancellationToken: cancellation.Token)).Equals("private bytes")) throw new InvalidOperationException("Remote open decrypt failed.");
            // A video tile's prefetch and the player opened on it share one download (docs/client.md "Attachments").
            var secondDevice = new TaoAttachmentFiles(server, Path.Combine(root, "second-device-cache"), url, own.AccountId);
            if (secondDevice.IsCached(decoded)) throw new InvalidOperationException("A fresh cache must not claim the file.");
            holdFetch = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var prefetchTask = secondDevice.PrefetchAsync(decoded);
            while (Volatile.Read(ref fetches) < 2) await Task.Delay(10, cancellation.Token);
            var openTask = secondDevice.FetchAsync(decoded, cancellationToken: cancellation.Token);
            await Task.Delay(200, cancellation.Token);
            if (secondDevice.RunningDownloads != 1) throw new InvalidOperationException("The open must join the running download.");
            holdFetch.SetResult();
            holdFetch = null;
            await prefetchTask;
            if (Encoding.UTF8.GetString(await openTask) != "private bytes" || fetches != 2 || !secondDevice.IsCached(decoded) || secondDevice.RunningDownloads != 0)
                throw new InvalidOperationException("Prefetch and open must share one download that lands in the cache.");
            await files.SetPinnedAsync(decoded, true, cancellation.Token);
            files.SetSettings(new TaoCacheSettings(0, 0));
            if (!files.IsPinned(decoded) || fetches != 2) throw new InvalidOperationException("Pin must reuse cache and survive eviction.");
            encryptedFiles = false;
            if (await files.PrepareAsync(own.AccountId, inline, cancellation.Token) != inline) throw new InvalidOperationException("Missing capability must preserve inline sending.");

            var store = new TaoLocalStore(Path.Combine(root, "messages.db"));
            await store.InitializeAsync();
            var payload = JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-message", text = "saved", attachments = new[] { remote } });
            var envelope = TaoSavedMessages.CreateEnvelope(identity, "interop-smoke-device", payload);
            using var envelopeJson = JsonDocument.Parse(envelope);
            var id = envelopeJson.RootElement.GetProperty("message_id").GetString()!;
            await store.SaveOutgoingAsync(id, own.AccountId, "saved", 1000, envelope, attachments: [remote]);
            if (!await TaoSavedMessages.TryFlushAsync((await store.GetPendingMessagesAsync()).Single(), own.AccountId, server, store, cancellation.Token)) throw new InvalidOperationException("Saved outbox was not handled.");
            if (savedSends != 1 || regularSends != 0 || (await store.GetPendingMessagesAsync()).Count != 0) throw new InvalidOperationException("Saved send duplicated self-copy.");
            var editPayload = JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-edit", target_client_message_id = id, text = "retained-edited-text" });
            await TaoSavedMessages.QueueControlAsync(identity, "interop-smoke-device", editPayload, store, cancellation.Token);
            var reactionPayload = JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-reaction", target_client_message_id = id, emoji = "❤", action = "add" });
            await TaoSavedMessages.QueueControlAsync(identity, "interop-smoke-device", reactionPayload, store, cancellation.Token);
            // Controls are durable before any network call, including across process/store restart.
            var restarted = new TaoLocalStore(Path.Combine(root, "messages.db"));
            await restarted.InitializeAsync();
            var queuedControls = await restarted.GetPendingMessagesAsync();
            if (queuedControls.Count != 2 || queuedControls.Any(pending => pending.IsSelfSync || pending.Text is not null))
                throw new InvalidOperationException("Saved controls must queue as Saved-only envelopes, not duplicate message rows or ordinary sync.");
            foreach (var control in queuedControls)
                if (!await TaoSavedMessages.TryFlushAsync(control, own.AccountId, server, restarted, cancellation.Token)) throw new InvalidOperationException("Queued Saved control route failed.");
            if ((await restarted.GetPendingMessagesAsync()).Count != 0) throw new InvalidOperationException("Sent Saved control left a duplicate pending envelope.");
            if (savedSends != 3 || regularSends != 0) throw new InvalidOperationException("Saved controls require one Saved request each, no subscription or ordinary duplicate.");
            // Replay only retained Saved envelopes into a fresh device store: ordinary copies are absent/pruned.
            var fresh = new TaoLocalStore(Path.Combine(root, "fresh-device.db"));
            await fresh.InitializeAsync();
            await fresh.SaveIncomingAsync(new TaoStoredMessage(id, own.AccountId, "outgoing", "saved", 1000, 10, "sent"));
            foreach (var retained in retainedSaved.Skip(1))
            {
                using var retainedEnvelope = JsonDocument.Parse(retained);
                var e = retainedEnvelope.RootElement;
                using var plaintext = JsonDocument.Parse(TaoCore.DecryptText(identity, e.GetRawText()));
                var p = plaintext.RootElement;
                if (p.GetProperty("sync_recipient_account_id").GetString() != own.AccountId) throw new InvalidOperationException("Saved control lost sibling route.");
                if (p.GetProperty("kind").GetString() == "tao-silence-edit")
                    await fresh.ApplyEditAsync(e.GetProperty("message_id").GetString()!, own.AccountId, id, "outgoing", p.GetProperty("text").GetString()!);
                else await fresh.ApplyReactionAsync(e.GetProperty("message_id").GetString()!, own.AccountId, id, own.AccountId, p.GetProperty("emoji").GetString()!, true);
            }
            var retainedMessage = (await fresh.GetMessagesAsync(own.AccountId)).Single();
            if (retainedMessage.Text != "retained-edited-text" || retainedMessage.Reactions!.Count != 1) throw new InvalidOperationException("Saved-only retained replay lost edit/reaction state.");
            // Explicit ordinary self-sync remains on the ordinary, quiet transport.
            await server.SendEnvelopeAsync(envelope, cancellation.Token);
            if (regularSends != 1 || savedSends != 3) throw new InvalidOperationException("Ordinary self-sync was rerouted.");
            encryptedFiles = true;
            var empty = await files.PrepareAsync(own.AccountId, new TaoMessageAttachmentPayload("file", "empty.txt", "text/plain", ""), cancellation.Token);
            if (empty.Blob?.SizeBytes != 0 || (await files.FetchAsync(empty, cancellationToken: cancellation.Token)).Length != 0)
                throw new InvalidOperationException("Empty-file upload/open must accept 28-byte GCM combined.");
            // With raw-file-upload the ciphertext itself is the body, with no JSON or base64 around it.
            rawFiles = true;
            var jsonBefore = jsonUploads;
            var large = RandomNumberGenerator.GetBytes(1024 * 1024);
            var rawRemote = await files.PrepareAsync(own.AccountId, new TaoMessageAttachmentPayload("file", "large.bin", "application/octet-stream", TaoBlobCrypto.Encode(large)), cancellation.Token);
            if (rawUploads != 1 || jsonUploads != jsonBefore || rawRemote.Blob?.SizeBytes != large.Length)
                throw new InvalidOperationException("A broker with raw-file-upload must get the raw form.");
            // A download torn down mid-body over a real connection resumes and still opens.
            breakNextFetch = true;
            var fetchesBefore = fetches;
            if (!(await files.FetchAsync(rawRemote, cancellationToken: cancellation.Token)).SequenceEqual(large))
                throw new InvalidOperationException("A resumed download must open to the uploaded bytes.");
            if (breakNextFetch || fetches != fetchesBefore + 2 || rangeStarts.Any(start => start <= 0 || start > (large.Length + 28) / 2))
                throw new InvalidOperationException("A broken download must be resumed once, from the bytes it received.");
            listener.Stop();
            if (Encoding.UTF8.GetString(await files.FetchAsync(decoded, cancellationToken: cancellation.Token)) != "private bytes") throw new InvalidOperationException("Pinned offline open failed.");
        }
        finally
        {
            cancellation.Cancel();
            listener.Stop();
            try { await loop; } catch (Exception error) when (error is HttpListenerException or ObjectDisposedException or OperationCanceledException) { }
            SqliteConnection.ClearAllPools();
            Directory.Delete(root, true);
        }
        Console.WriteLine("Signed Saved/encrypted-file transport, raw upload, resumed download, lazy open, capability fallback and pinned offline tests passed.");
    }
}
