using System.Security.Cryptography;

namespace TaoWindows;

/** UI owns opening/exporting returned plaintext; no file is fetched during descriptor decoding. */
internal sealed class TaoAttachmentFiles
{
    private readonly TaoServerClient _server;
    private readonly TaoBlobCache _cache;
    // One download per file at a time: a video tile fetching its file as it shows and the player
    // opened on it a moment later share the transfer. Different files download side by side.
    private readonly Dictionary<string, Task<byte[]>> _downloads = new();
    internal TaoAttachmentFiles(TaoServerClient server, string cacheRoot, string serverUrl, string accountId)
    {
        _server = server;
        _cache = new TaoBlobCache(cacheRoot, serverUrl, accountId);
        _cache.Cleanup();
    }
    internal TaoCacheSettings Settings => _cache.Settings;
    internal void SetSettings(TaoCacheSettings settings) => _cache.SetSettings(settings);
    internal bool IsPinned(TaoMessageAttachmentPayload attachment) => attachment.Blob is { } blob && _cache.IsPinned(blob);

    internal async Task<TaoMessageAttachmentPayload> PrepareAsync(string recipientAccountId, TaoMessageAttachmentPayload attachment, CancellationToken cancellationToken = default)
    {
        if (attachment.Blob is { } existing) { existing.Validate(); return attachment; }
        HashSet<string> capabilities;
        try { capabilities = await _server.GetCapabilitiesAsync(cancellationToken); }
        catch (HttpRequestException) { return attachment; } // Older/offline brokers retain the inline outbox path.
        if (!capabilities.Contains("encrypted-files")) return attachment;
        var raw = capabilities.Contains("raw-file-upload");
        // Decoding, encrypting, hashing and signing — 64 MiB at a time, a bigger file in parts — and the upload
        // itself run on the thread pool: on the UI thread they froze the window for as long as the file took
        // (docs/client.md "File transfer").
        var blob = await Task.Run(async () =>
        {
            var plaintext = TaoBlobCrypto.Decode(attachment.Data);
            try { return await _server.UploadFileAsync(recipientAccountId, plaintext, raw, cancellationToken); }
            finally { CryptographicOperations.ZeroMemory(plaintext); }
        }, cancellationToken);
        return attachment with { Data = "", Blob = blob };
    }

    /**
     * The plaintext, from the cache or the broker. The download, the cache and the decryption run on the thread
     * pool; a cached file is decrypted once, by the check that opens it, not read, checked and opened again.
     */
    internal async Task<byte[]> FetchAsync(TaoMessageAttachmentPayload attachment, bool pin = false, CancellationToken cancellationToken = default)
    {
        if (attachment.Blob is not { } blob) return await Task.Run(() => TaoBlobCrypto.Decode(attachment.Data), cancellationToken);
        // The descriptor is the sender's: its parts are counted and added up before anything is read.
        blob.Validate();
        // Off the UI thread: a cached video is tens of megabytes to read and decrypt. A cached file is opened by
        // the one decryption that checks it (docs/client.md "File transfer").
        if (await Task.Run(() => { _cache.Cleanup(); return _cache.Open(blob, pin); }, cancellationToken) is { } cached) return cached;
        if (blob.Parts is null)
        {
            var encrypted = await DownloadAsync(blob).WaitAsync(cancellationToken);
            var plaintext = await Task.Run(() => TaoBlobCrypto.Decrypt(blob, encrypted), cancellationToken);
            if (pin) _cache.PinCached(blob, true);
            return plaintext;
        }
        // A file in parts (docs/protocol.md "Big files in parts"): part by part, each from the cache or the broker,
        // checked and opened on its own and joined in order. A part already cached is not fetched again, so a
        // download that stopped goes on from the part where it stopped.
        // Room for the parts as they come, not for what the descriptor claims.
        var whole = new TaoPartsJoiner(blob.SizeBytes);
        try
        {
            foreach (var part in blob.PartDescriptors())
            {
                var bytes = await Task.Run(() => _cache.Open(part, pin), cancellationToken);
                if (bytes is null)
                {
                    var encrypted = await DownloadAsync(part).WaitAsync(cancellationToken);
                    bytes = await Task.Run(() => TaoBlobCrypto.Decrypt(part, encrypted), cancellationToken);
                    if (pin) _cache.PinCached(part, true);
                }
                try { whole.Append(bytes); }
                finally { CryptographicOperations.ZeroMemory(bytes); }
            }
            return whole.Result();
        }
        catch { whole.Discard(); throw; }
    }

    /** Whether a server file is already cached on this device (an inline one always is); reads and decrypts nothing. */
    internal bool IsCached(TaoMessageAttachmentPayload attachment) => attachment.Blob is not { } blob || _cache.Contains(blob);

    /**
     * A video on screen (docs/client.md "Attachments"): its file into the cache unless it is there,
     * so Play starts at once. Nothing is decrypted into memory here.
     */
    internal async Task PrefetchAsync(TaoMessageAttachmentPayload attachment)
    {
        if (attachment.Blob is not { } blob) return;
        foreach (var part in blob.PartDescriptors())
            if (!await Task.Run(() => _cache.Contains(part))) await DownloadAsync(part);
    }

    /** Downloads running now, for tests. */
    internal int RunningDownloads { get { lock (_downloads) return _downloads.Count; } }

    private Task<byte[]> DownloadAsync(TaoBlobDescriptor blob)
    {
        lock (_downloads)
        {
            if (_downloads.TryGetValue(blob.FileId, out var running)) return running;
            var download = Task.Run(async () =>
            {
                try
                {
                    var encrypted = await _server.FetchFileAsync(blob);
                    _cache.Put(blob, encrypted);
                    return encrypted;
                }
                finally { lock (_downloads) _downloads.Remove(blob.FileId); }
            });
            _downloads[blob.FileId] = download;
            return download;
        }
    }

    internal void Forget(TaoBlobDescriptor blob) => _cache.Remove(blob);

    internal async Task SetPinnedAsync(TaoMessageAttachmentPayload attachment, bool pinned, CancellationToken cancellationToken = default)
    {
        if (pinned && attachment.Blob is { Parts: not null } parted)
        {
            // Each part pinned as it lands: the parts of a big file must not push each other out of the cache.
            foreach (var part in parted.PartDescriptors())
            {
                if (!await Task.Run(() => _cache.Contains(part), cancellationToken)) await DownloadAsync(part).WaitAsync(cancellationToken);
                _cache.PinCached(part, true);
            }
        }
        else if (pinned) CryptographicOperations.ZeroMemory(await FetchAsync(attachment, pin: true, cancellationToken));
        else if (attachment.Blob is { } blob) _cache.PinCached(blob, false);
    }
}
