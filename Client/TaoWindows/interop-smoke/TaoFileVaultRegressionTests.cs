using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

internal static class TaoFileVaultRegressionTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        var root = Path.Combine(Path.GetTempPath(), "taos-vault-regression-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            await IntakeBackfillAndCadenceAsync(Path.Combine(root, "intake"));
            await DurableDesiredAsync(Path.Combine(root, "desired"));
            await SerializationAndImmediateOffAsync(Path.Combine(root, "serial"));
            await BatchFailureAsync(Path.Combine(root, "batch"));
            await TransportErrorsAsync(identity);
            await MetadataAndCallbackAsync(Path.Combine(root, "metadata.db"), identity, own);
            await DialogAsync();
        }
        finally { SqliteConnection.ClearAllPools(); Directory.Delete(root, true); }
        Console.WriteLine("File vault regressions: local-only intake, explicit-ON backfill, durable OFF/ON, serialized PUT/GET, cadence, metadata-only I/O, 404/403, timeout retry, immediate dialog passed.");
    }
    private static TaoMessageAttachmentPayload Attachment(char id = 'a') => new("file", "secret.pdf", "application/pdf", "",
        Blob: new TaoBlobDescriptor(new string(id, 32), TaoBlobCrypto.Encode(new byte[32]), new string('f', 64), 3));
    private static TaoStoredMessage Message(char id = 'a') => new("saved-" + id, "own", "outgoing", "NEVER SCAN CHAT TEXT", 1792562866670,
        1, "sent", ClientMessageId: "saved-" + id, Attachments: [Attachment(id)]);
    private static PendingMessage Pending(char id = 'a', string device = "device") => new("saved-" + id, "own",
        JsonSerializer.Serialize(new { sender_account_id = "own", recipient_account_id = "own", sender_device_id = device, sent_at = 1792562866670 }),
        false, "private note", null, null, [Attachment(id)]);
    private sealed class Harness
    {
        internal long Now;
        internal int Discoveries, Gets, Puts, Scans, Adds;
        internal bool Enabled = true, FailPut;
        internal string Vault = "vault";
        internal List<string> Sent = new();
        internal Func<string, Task<bool>>? Reader;
        internal Func<bool, Task<bool>>? Put;
        internal TaoFileVaultSession Session;
        internal Harness(string root)
        {
            var operations = new TaoFileVaultOperations(
                _ => { Pool(); Discoveries++; return Task.FromResult<TaoFileVaultConfiguration?>(new(Vault, "server")); },
                _ => { Pool(); Gets++; return Task.FromResult(Enabled); },
                async (enabled, _) =>
                {
                    Pool(); Puts++;
                    if (FailPut) throw new HttpRequestException("offline", null, HttpStatusCode.ServiceUnavailable);
                    Enabled = Put is null ? enabled : await Put(enabled);
                    return Enabled;
                },
                _ => { Pool(); Scans++; return Task.FromResult<IReadOnlyList<TaoStoredMessage>>([Message('b')]); },
                async (id, _, _) => { Pool(); Adds++; return Reader is null || await Reader(id); },
                (_, _) => Task.FromResult("public-key"),
                (vault, _, payload) => vault + ":" + payload,
                (envelope, _) => { Pool(); Sent.Add(envelope); return Task.CompletedTask; });
            Session = new TaoFileVaultSession(root, "own", "device", operations, clock: () => Now);
        }
        private static void Pool() => Require(Thread.CurrentThread.IsThreadPoolThread && SynchronizationContext.Current is null,
            "Vault I/O/delegate ran on a UI synchronization context");
    }
    private static async Task IntakeBackfillAndCadenceAsync(string path)
    {
        var h = new Harness(path);
        await h.Session.RefreshAsync();
        Require(h.Scans == 0 && h.Sent.Count == 0, "Connect performed an implicit history backfill");
        await h.Session.LocalSavedAsync(Pending(device: "sibling-device"));
        Require(h.Sent.Count == 0, "Sibling Saved copy entered ongoing intake");
        await h.Session.LocalSavedAsync(Pending());
        Require(h.Sent.Count == 1 && h.Scans == 0, "Local Saved callback did not enqueue exactly its file");
        foreach (var time in new long[] { 15_000, 30_000, 45_000 }) { h.Now = time; await h.Session.RefreshAsync(); }
        Require(h.Discoveries == 1 && h.Gets == 1, "Vault discovery/switch used the inbox cadence");
        h.Now = 60_000; await h.Session.RefreshAsync();
        Require(h.Discoveries == 1 && h.Gets == 2, "Switch is not on a one-minute cadence");
        h.Vault = "new-vault"; h.Now = 300_000; await h.Session.RefreshAsync();
        Require(h.Discoveries == 2 && h.Scans == 0 && h.Sent.Count == 1, "Vault change scanned or re-shared history");
        await h.Session.LocalSavedAsync(Pending('c'));
        Require(h.Sent.Count == 2 && h.Sent[^1].StartsWith("new-vault:"), "New local save did not follow the new vault");
        await h.Session.ChangeAsync(true);
        Require(h.Scans == 1 && h.Sent.Count == 3, "Explicit ON must backfill exactly once");
        h.Now += 300_000; await h.Session.RefreshAsync();
        Require(h.Scans == 1 && h.Sent.Count == 3, "Refresh repeated explicit backfill");
        await h.Session.ChangeAsync(false); await h.Session.ChangeAsync(true);
        Require(h.Scans == 2 && h.Sent.Count == 3, "Each explicit ON should scan once, while file journal dedupes");
        var journalPath = Path.Combine(path, TaoStoreScope.Key("vault", "new-vault") + ".json");
        var oldTime = new DateTime(2020, 1, 1, 0, 0, 0, DateTimeKind.Utc);
        File.SetLastWriteTimeUtc(journalPath, oldTime);
        // The same local callback must not rewrite an unchanged durable journal.
        await h.Session.LocalSavedAsync(Pending('c'));
        Require(File.GetLastWriteTimeUtc(journalPath) == oldTime, "Unchanged enqueue rewrote the journal");
    }
    private static async Task DurableDesiredAsync(string path)
    {
        var h = new Harness(path); await h.Session.RefreshAsync();
        h.FailPut = true; await h.Session.ChangeAsync(false);
        Require(h.Session.Status is { Enabled: false, Desired: false, Retrying: true }, "Failed OFF lost desired value/status");
        await h.Session.LocalSavedAsync(Pending());
        h.Now = 60_000; await h.Session.RefreshAsync();
        Require(h.Puts == 2 && h.Gets == 1 && h.Sent.Count == 0, "Pending OFF read old switch or sent a grant");
        var restarted = new Harness(path);
        await restarted.Session.RefreshAsync();
        Require(restarted.Puts == 1 && restarted.Gets == 0 && !restarted.Enabled && restarted.Scans == 0,
            "Restart did not retry durable desired OFF before reading server state");
        restarted.FailPut = true; await restarted.Session.ChangeAsync(true);
        Require(restarted.Session.Status is { Enabled: true, Desired: true, Retrying: true }, "Failed ON lost desired value");
        var again = new Harness(path) { Enabled = false };
        await again.Session.RefreshAsync();
        Require(again.Puts == 1 && again.Scans == 1 && again.Sent.Count == 1, "Durable ON/backfill did not survive restart");
        await again.Session.RefreshAsync();
        Require(again.Scans == 1, "Recovered ON backfill repeated");
    }
    private static async Task SerializationAndImmediateOffAsync(string path)
    {
        var h = new Harness(path); await h.Session.RefreshAsync();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        h.Put = async enabled => { entered.SetResult(); await release.Task; return enabled; };
        var change = h.Session.ChangeAsync(false); await entered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var refresh = h.Session.RefreshAsync(forceSwitch: true);
        var local = h.Session.LocalSavedAsync(Pending());
        await Task.Delay(40);
        Require(h.Gets == 1 && h.Sent.Count == 0, "Refresh raced an in-flight switch PUT");
        release.SetResult(); await Task.WhenAll(change, refresh, local);
        Require(!h.Session.Status.Enabled && h.Sent.Count == 0, "Refresh restored old ON over desired OFF");

        var active = new Harness(path + "-active"); await active.Session.RefreshAsync();
        var readerEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var readerRelease = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        active.Reader = async _ => { readerEntered.SetResult(); await readerRelease.Task; return true; };
        var save = active.Session.LocalSavedAsync(Pending());
        await readerEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var off = active.Session.ChangeAsync(false);
        // OFF must reach durable storage before the blocked network operation completes.
        var durable = Path.Combine(path + "-active", "desired.json");
        await WaitUntilAsync(() => File.Exists(durable) && File.ReadAllText(durable) == "false");
        readerRelease.SetResult(); await Task.WhenAll(save, off);
        Require(active.Sent.Count == 0 && !active.Session.Status.Enabled, "Desired OFF did not stop an active grant before send");

        var superseded = new Harness(path + "-superseded") { Enabled = false };
        await superseded.Session.RefreshAsync();
        var putEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var putRelease = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        superseded.Put = async enabled => { if (enabled) { putEntered.SetResult(); await putRelease.Task; } return enabled; };
        var on = superseded.Session.ChangeAsync(true); await putEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var latestOff = superseded.Session.ChangeAsync(false);
        await WaitUntilAsync(() => File.ReadAllText(Path.Combine(path + "-superseded", "desired.json")) == "false");
        putRelease.SetResult(); await Task.WhenAll(on, latestOff);
        Require(!superseded.Session.Status.Enabled && superseded.Scans == 0 && superseded.Sent.Count == 0,
            "Acknowledgment of an older ON overwrote a newer desired OFF");
    }
    private static async Task BatchFailureAsync(string path)
    {
        var h = new Harness(path);
        h.Reader = _ => throw new HttpRequestException("switch/config changed", null, HttpStatusCode.Forbidden);
        await h.Session.ChangeAsync(true); // Backfill b is pending, first readers POST returns 403.
        await h.Session.LocalSavedAsync(Pending('c'));
        Require(h.Adds == 1 && h.Sent.Count == 0 && h.Session.Status.Retrying, "403 did not stop the entire batch");
        h.Reader = null; h.Now = 60_000; await h.Session.RefreshAsync();
        Require(h.Sent.Count == 2, "403 incorrectly skipped pending files instead of retrying batch");
        var device = new Harness(path + "-device") { Reader = _ => throw new HttpRequestException("device_not_found", null, HttpStatusCode.NotFound) };
        await device.Session.ChangeAsync(true);
        Require(device.Session.Status.Retrying && device.Sent.Count == 0, "device_not_found was not retryable");
        device.Reader = null; device.Now = 60_000; await device.Session.RefreshAsync();
        Require(device.Sent.Count == 1, "404 device_not_found permanently skipped file");
        var missing = new Harness(path + "-missing") { Reader = _ => Task.FromResult(false) };
        await missing.Session.ChangeAsync(true); missing.Reader = null;
        await missing.Session.LocalSavedAsync(Pending('c'));
        Require(missing.Sent.Count == 1, "Terminal file 404 must skip only that file, not stop next file");
        var timeout = new Harness(path + "-timeout") { Reader = _ => throw new TimeoutException("HttpClient timeout") };
        await timeout.Session.ChangeAsync(true);
        Require(timeout.Session.Status.Retrying, "Timeout was silently swallowed as cancellation");
        timeout.Reader = null; timeout.Now = 60_000; await timeout.Session.RefreshAsync();
        Require(timeout.Sent.Count == 1, "Timeout lost pending grant");
    }
    private sealed class ErrorHandler(HttpStatusCode status, string body, bool timeout = false) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            if (timeout) throw new TaskCanceledException("HTTP timeout", new TimeoutException());
            return Task.FromResult(new HttpResponseMessage(status) { Content = new StringContent(body, Encoding.UTF8, "application/json") });
        }
    }
    private static async Task TransportErrorsAsync(TaoIdentityHandle identity)
    {
        foreach (var body in new[] { "{\"error\":\"file not found\"}", "{\"error\":\"file_not_found\"}", "{\"code\":\"file_not_found\"}" })
        {
            using var client = new TaoServerClient("https://vault.invalid", identity, "device", new ErrorHandler(HttpStatusCode.NotFound, body));
            Require(!await client.AddFileReaderAsync(new string('a', 32), "vault"), "File-not-found 404 did not become terminal");
        }
        foreach (var body in new[] { "{\"error\":\"device not found\"}", "{\"code\":\"device_not_found\"}", "{}", "[]", "not JSON" })
        {
            using var client = new TaoServerClient("https://vault.invalid", identity, "device", new ErrorHandler(HttpStatusCode.NotFound, body));
            await ThrowsAsync<HttpRequestException>(() => client.AddFileReaderAsync(new string('a', 32), "vault"));
        }
        using var denied = new TaoServerClient("https://vault.invalid", identity, "device", new ErrorHandler(HttpStatusCode.Forbidden, "{}"));
        await ThrowsAsync<HttpRequestException>(() => denied.AddFileReaderAsync(new string('a', 32), "vault"));
        using var timed = new TaoServerClient("https://vault.invalid", identity, "device", new ErrorHandler(HttpStatusCode.OK, "{}", timeout: true));
        await ThrowsAsync<TimeoutException>(() => timed.SetFileVaultEnabledAsync(false));
    }
    private sealed class SavedHandler : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            Require(request.RequestUri!.AbsolutePath == "/v1/saved-messages", "Local Saved callback changed send route");
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("{\"server_sequence\":1,\"delivered_device_ids\":[]}") });
        }
    }
    private static async Task MetadataAndCallbackAsync(string path, TaoIdentityHandle identity, PublicIdentity own)
    {
        var store = new TaoLocalStore(path); await store.InitializeAsync();
        var attachment = Attachment();
        var envelope = TaoSavedMessages.CreateEnvelope(identity, "device", JsonSerializer.Serialize(new
        { version = "v1", kind = "tao-silence-message", text = "private note", client_message_id = "saved-client", attachments = new[] { attachment } }));
        await store.SaveOutgoingAsync("saved-client", own.AccountId, "PRIVATE NOTE", 1792562866670, envelope,
            clientMessageId: "saved-client", attachments: [attachment, new("file", "inline.txt", "text/plain", new string('x', 1024 * 1024))]);
        var pending = (await store.GetPendingMessagesAsync()).Single();
        var callbacks = 0;
        using var client = new TaoServerClient("https://vault.invalid", identity, "device", new SavedHandler());
        Require(await TaoSavedMessages.TryFlushAsync(pending, own.AccountId, client, store, onSaved: sent =>
        { Require(sent == pending, "Local send callback did not preserve source"); callbacks++; }), "Local Saved send not handled");
        Require(callbacks == 1, "Successful local Saved send did not invoke intake callback");
        Require(!await TaoSavedMessages.TryFlushAsync(pending with { IsSelfSync = true }, own.AccountId, client, store, onSaved: _ => callbacks++), "Self-sync counted as local Saved");
        Require(callbacks == 1, "Sibling/self-sync triggered local callback");
        // Projection deliberately omits text, inline bytes and envelope; it returns blob metadata only.
        var candidates = await Task.Run(() => store.GetFileVaultCandidatesAsync(own.AccountId));
        Require(candidates.Count == 1 && candidates[0].Text == "" && candidates[0].ClientMessageId == "saved-client"
            && candidates[0].Attachments is { Count: 1 } list && list[0].Data == "" && list[0].Blob == attachment.Blob,
            "Backfill read bodies/text or lost exact descriptor/source metadata");
    }
    private static async Task DialogAsync()
    {
        var show = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var fill = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var shown = false; var started = false;
        var dialog = TaoFileVaultSettingsDialog.ShowAsync(() => { shown = true; return show.Task; }, () =>
        { Require(shown, "Network started before dialog showed"); started = true; return fill.Task; });
        Require(shown && started && !dialog.IsCompleted, "Dialog waited for optional network to start showing");
        show.SetResult(); await dialog.WaitAsync(TimeSpan.FromSeconds(1));
        Require(!fill.Task.IsCompleted, "Dialog close waited on offline network");
        fill.SetResult();
    }
    private static async Task WaitUntilAsync(Func<bool> condition)
    {
        var until = DateTime.UtcNow.AddSeconds(5);
        while (!condition())
        {
            if (DateTime.UtcNow > until) throw new Exception("Timed out waiting for durable preference");
            await Task.Delay(10);
        }
    }
    private static async Task ThrowsAsync<T>(Func<Task> action) where T : Exception
    {
        try { await action(); } catch (T) { return; }
        throw new Exception("Expected " + typeof(T).Name);
    }
    private static void Require(bool condition, string message) { if (!condition) throw new Exception(message); }
}
