using System.Collections.Concurrent;

namespace TaoWindows;

/**
 * Video avatars (docs/protocol.md "Video avatars") on disk, one file per SHA-256 for an account+server.
 * A file is fetched once per digest, checked against it, and dropped when no contact refers to it.
 */
internal sealed class TaoAvatarVideoCache
{
    private readonly string _directory;
    private readonly Func<string, TaoAvatarVideo, CancellationToken, Task<byte[]>> _download;
    private readonly ConcurrentDictionary<string, Lazy<Task<string>>> _loads = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, bool> _verified = new(StringComparer.Ordinal);

    internal TaoAvatarVideoCache(string root, string serverUrl, string accountId,
        Func<string, TaoAvatarVideo, CancellationToken, Task<byte[]>> download)
    {
        _directory = Path.Combine(root, TaoStoreScope.Key(serverUrl, accountId));
        _download = download;
        Directory.CreateDirectory(_directory);
    }

    private string FilePath(TaoAvatarVideo video) => Path.Combine(_directory, video.Sha256 + ".mp4");

    /** The path of the verified file, downloading it from the account's public avatar-video endpoint when needed. */
    internal Task<string> GetAsync(string accountId, TaoAvatarVideo video, CancellationToken cancellationToken = default)
    {
        if (!video.IsValid) throw new InvalidDataException("Invalid video avatar descriptor.");
        var load = _loads.GetOrAdd(video.Sha256, _ => new Lazy<Task<string>>(() => LoadAsync(accountId, video, cancellationToken)));
        return AwaitAsync(video.Sha256, load);
    }

    private async Task<string> AwaitAsync(string digest, Lazy<Task<string>> load)
    {
        try { return await load.Value; }
        finally { _loads.TryRemove(new KeyValuePair<string, Lazy<Task<string>>>(digest, load)); }
    }

    private async Task<string> LoadAsync(string accountId, TaoAvatarVideo video, CancellationToken cancellationToken)
    {
        var path = FilePath(video);
        if (File.Exists(path))
        {
            if (_verified.ContainsKey(video.Sha256)) return path;
            var cached = await File.ReadAllBytesAsync(path, cancellationToken);
            if (cached.LongLength == video.SizeBytes && TaoBlobCrypto.Hash(cached) == video.Sha256)
            {
                _verified[video.Sha256] = true;
                return path;
            }
            File.Delete(path); // A torn or altered file becomes an ordinary miss.
        }
        var bytes = await _download(accountId, video, cancellationToken);
        if (bytes.LongLength != video.SizeBytes || TaoBlobCrypto.Hash(bytes) != video.Sha256)
            throw new InvalidDataException("The video avatar does not match its digest.");
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            await File.WriteAllBytesAsync(temporary, bytes, cancellationToken);
            File.Move(temporary, path, overwrite: true);
        }
        finally { if (File.Exists(temporary)) File.Delete(temporary); }
        _verified[video.Sha256] = true;
        return path;
    }

    /** Deletes the cached videos none of <paramref name="referenced"/> points at. A file in use stays until next time. */
    internal void Prune(IEnumerable<TaoAvatarVideo?> referenced)
    {
        var keep = referenced.Where(video => video is { IsValid: true }).Select(video => video!.Sha256 + ".mp4")
            .ToHashSet(StringComparer.Ordinal);
        foreach (var file in Directory.EnumerateFiles(_directory))
        {
            var name = Path.GetFileName(file);
            if (keep.Contains(name)) continue;
            try { File.Delete(file); _verified.TryRemove(Path.GetFileNameWithoutExtension(name), out _); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }
}
