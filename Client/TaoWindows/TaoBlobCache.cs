using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace TaoWindows;

internal sealed record TaoCacheSettings(long MaxAgeDays = 30, long MaxBytes = 1024L * 1024 * 1024)
{
    internal void Validate()
    {
        if (MaxAgeDays < 0 || MaxAgeDays > 36500 || MaxBytes < 0) throw new ArgumentOutOfRangeException(nameof(MaxAgeDays));
    }
}

/** Only remotely retrievable ciphertext is evictable; inline/unsent bytes never enter this cache. */
internal sealed class TaoBlobCache
{
    private readonly string _directory;
    private readonly Func<long> _now;
    private readonly object _gate = new();
    private CacheIndex _index;
    internal sealed record Entry(long AccessedAt, bool Pinned);
    internal sealed record CacheIndex(TaoCacheSettings Settings, Dictionary<string, Entry> Entries);
    internal TaoBlobCache(string root, string serverUrl, string accountId, Func<long>? now = null)
    {
        _now = now ?? (() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        _directory = Path.Combine(root, TaoBlobCrypto.Hash(Encoding.UTF8.GetBytes(serverUrl.Trim().TrimEnd('/') + "\n" + accountId)));
        Directory.CreateDirectory(_directory);
        var path = Path.Combine(_directory, "cache.json");
        _index = File.Exists(path) ? JsonSerializer.Deserialize<CacheIndex>(File.ReadAllBytes(path)) ?? throw new InvalidDataException("Invalid cache index")
            : new CacheIndex(new TaoCacheSettings(), []);
        _index.Settings.Validate();
    }
    private static string Id(TaoBlobDescriptor blob) { blob.Validate(); return blob.FileId + "-" + blob.Sha256; }
    private string BlobPath(string id) => Path.Combine(_directory, id + ".enc");
    internal TaoCacheSettings Settings { get { lock (_gate) return _index.Settings; } }
    internal void SetSettings(TaoCacheSettings settings)
    {
        settings.Validate();
        lock (_gate) { _index = _index with { Settings = settings }; Save(); Cleanup(); }
    }
    // A file in parts (docs/protocol.md "Big files in parts") is kept part by part, each under its own id: what asks
    // about the whole file asks about every part.
    internal bool IsPinned(TaoBlobDescriptor blob)
    {
        if (blob.Parts is not null) return blob.PartDescriptors().All(IsPinned);
        lock (_gate) return _index.Entries.GetValueOrDefault(Id(blob))?.Pinned == true && File.Exists(BlobPath(Id(blob)));
    }
    /** Whether the file (every part of it) is here at its full ciphertext size, without reading or decrypting it. */
    internal bool Contains(TaoBlobDescriptor blob)
    {
        if (blob.Parts is not null) return blob.PartDescriptors().All(Contains);
        lock (_gate)
        {
            var path = BlobPath(Id(blob));
            return File.Exists(path) && new FileInfo(path).Length == blob.SizeBytes + 28;
        }
    }
    /** The cached ciphertext once it has been verified, or null on a miss. */
    internal byte[]? Read(TaoBlobDescriptor blob)
    {
        if (blob.Parts is not null) throw new InvalidDataException("A file in parts is read part by part.");
        if (Load(blob, pin: false) is not { } loaded) return null;
        CryptographicOperations.ZeroMemory(loaded.Plaintext);
        return loaded.Ciphertext;
    }
    /**
     * The plaintext of a cached file, decrypted once (which verifies it), or null on a miss; <paramref name="pin"/> also
     * pins it. A file in parts opens when every part is here, each checked on its own.
     */
    internal byte[]? Open(TaoBlobDescriptor blob, bool pin = false)
    {
        if (blob.Parts is null) return Load(blob, pin)?.Plaintext;
        // Every part is on disk at its full size and the descriptor adds up, so `SizeBytes` is bytes that are here.
        if (!Contains(blob)) return null;
        try { blob.Validate(); } catch (InvalidDataException) { return null; }
        var whole = new TaoPartsJoiner(blob.SizeBytes);
        try
        {
            foreach (var part in blob.PartDescriptors())
            {
                if (Load(part, pin)?.Plaintext is not { } bytes) { whole.Discard(); return null; }
                try { whole.Append(bytes); }
                finally { CryptographicOperations.ZeroMemory(bytes); }
            }
            return whole.Result();
        }
        catch { whole.Discard(); throw; }
    }
    /**
     * Reads under the lock but decrypts outside it, so the UI thread asking IsPinned is not held up for as long as
     * 64 MiB takes to hash and open. A torn or altered file becomes an ordinary miss.
     */
    private (byte[] Ciphertext, byte[] Plaintext)? Load(TaoBlobDescriptor blob, bool pin)
    {
        var id = Id(blob);
        var path = BlobPath(id);
        byte[] bytes;
        lock (_gate)
        {
            if (!File.Exists(path)) return null;
            if (new FileInfo(path).Length != blob.SizeBytes + 28) { Drop(id); return null; }
            bytes = File.ReadAllBytes(path);
        }
        byte[] plaintext;
        try { plaintext = TaoBlobCrypto.Decrypt(blob, bytes); }
        catch (Exception error) when (error is CryptographicException or InvalidDataException)
        {
            lock (_gate) Drop(id);
            return null;
        }
        lock (_gate)
        {
            _index.Entries[id] = new Entry(_now(), pin || (_index.Entries.GetValueOrDefault(id)?.Pinned ?? false));
            Save();
        }
        return (bytes, plaintext);
    }
    private void Drop(string id)
    {
        var path = BlobPath(id);
        if (File.Exists(path)) File.Delete(path);
        _index.Entries.Remove(id);
        Save();
    }
    internal void Put(TaoBlobDescriptor blob, byte[] bytes, bool pin = false)
    {
        CryptographicOperations.ZeroMemory(TaoBlobCrypto.Decrypt(blob, bytes));
        PutVerified(blob, bytes, pin);
    }
    /** Ciphertext the caller has just decrypted with this descriptor (which checked its digest, size and tag), so it is not opened a second time. */
    internal void PutVerified(TaoBlobDescriptor blob, byte[] bytes, bool pin = false)
    {
        if (blob.Parts is not null) throw new InvalidDataException("A file in parts is cached part by part.");
        lock (_gate)
        {
            var id = Id(blob);
            AtomicWrite(BlobPath(id), bytes);
            _index.Entries[id] = new Entry(_now(), pin || (_index.Entries.GetValueOrDefault(id)?.Pinned ?? false));
            Save(); Cleanup();
        }
    }
    /** A deleted message's file: its bytes leave the cache, pinned or not. */
    internal void Remove(TaoBlobDescriptor blob)
    {
        if (blob.Parts is not null) { foreach (var part in blob.PartDescriptors()) Remove(part); return; }
        lock (_gate)
        {
            var id = Id(blob);
            if (File.Exists(BlobPath(id))) File.Delete(BlobPath(id));
            if (_index.Entries.Remove(id)) Save();
        }
    }
    internal void PinCached(TaoBlobDescriptor blob, bool pinned)
    {
        if (blob.Parts is not null)
        {
            if (pinned && !Contains(blob)) throw new InvalidOperationException("Fetch the file before pinning.");
            foreach (var part in blob.PartDescriptors()) PinCached(part, pinned);
            return;
        }
        lock (_gate)
        {
            if (pinned && Read(blob) is null) throw new InvalidOperationException("Fetch the file before pinning.");
            _index.Entries[Id(blob)] = new Entry(_now(), pinned);
            Save(); Cleanup();
        }
    }
    internal void Cleanup()
    {
        lock (_gate)
        {
            var files = Directory.GetFiles(_directory, "*.enc").Select(path => new FileInfo(path))
                .Where(file => _index.Entries.GetValueOrDefault(Path.GetFileNameWithoutExtension(file.Name))?.Pinned != true)
                .OrderBy(file => _index.Entries.GetValueOrDefault(Path.GetFileNameWithoutExtension(file.Name))?.AccessedAt ?? 0).ToList();
            var size = files.Sum(file => file.Length);
            foreach (var file in files)
            {
                var id = Path.GetFileNameWithoutExtension(file.Name);
                var accessed = _index.Entries.GetValueOrDefault(id)?.AccessedAt ?? 0;
                if (size > _index.Settings.MaxBytes || _now() - accessed >= _index.Settings.MaxAgeDays * 86400000L)
                {
                    var length = file.Length;
                    file.Delete(); size -= length; _index.Entries.Remove(id);
                }
            }
            Save();
        }
    }
    private void Save() => AtomicWrite(Path.Combine(_directory, "cache.json"), JsonSerializer.SerializeToUtf8Bytes(_index));
    private static void AtomicWrite(string path, byte[] bytes)
    {
        var temp = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try { File.WriteAllBytes(temp, bytes); File.Move(temp, path, true); }
        finally { if (File.Exists(temp)) File.Delete(temp); }
    }
}
