using System.Text;

namespace TaoWindows;

/**
 * The previews of one account (docs/client.md "Link previews"): held in memory, kept sealed in its database, at most three
 * fetches at a time, one per link however many rows show it. Used from the UI thread; the delegates do their work off it.
 */
internal sealed class TaoLinkPreviewCenter(
    Func<string, Task<string?>> read,
    Func<string, string, Task> write,
    Func<Task> forget,
    Func<string, Action, CancellationToken, Task<TaoLinkPreview>> fetch,
    Func<string, Task<byte[]?>> picture,
    Func<long> now)
{
    private const int MostHeld = 200;
    private const int MostPictures = 40;

    private sealed class Running
    {
        internal readonly CancellationTokenSource Cancel = new();
        internal volatile bool PictureComing;
        internal int Watchers;
        internal Task Done = Task.CompletedTask;
    }

    private readonly Dictionary<string, TaoLinkPreview> _held = new(StringComparer.Ordinal);
    private readonly Queue<string> _heldOrder = new();
    private readonly Dictionary<string, byte[]> _pictures = new(StringComparer.Ordinal);
    private readonly Queue<string> _pictureOrder = new();
    private readonly Dictionary<string, Running> _running = new(StringComparer.Ordinal);
    private readonly SemaphoreSlim _slots = new(3, 3);
    private int _generation;

    /** A link's preview came. */
    internal event Action<string>? Changed;

    /** The account's switch is on and its history was read here once; nothing is fetched otherwise. */
    internal bool Allowed { get; private set; }

    internal TaoLinkPreview? Get(string url) => _held.GetValueOrDefault(url);

    /** Turning previews off empties what was kept. <paramref name="on"/> is the switch alone. */
    internal async Task SetAllowedAsync(bool on, bool historyRead)
    {
        Allowed = on && historyRead;
        if (!on) await ClearAsync();
    }

    internal static string Key(string url) => TaoBlobCrypto.Hash(Encoding.UTF8.GetBytes(url));

    /** Loads <paramref name="url"/> once, from what is kept or from the site; the row says it left with <paramref name="leaving"/>. */
    internal async Task LoadAsync(string url, CancellationToken leaving)
    {
        if (!Allowed || leaving.IsCancellationRequested || (_held.TryGetValue(url, out var held) && held.IsFresh(now()))) return;
        if (!_running.TryGetValue(url, out var running))
        {
            running = new Running();
            _running[url] = running;
            running.Done = RunAsync(url, running, _generation);
        }
        running.Watchers++;
        using var left = leaving.Register(() => Leave(url, running));
        await running.Done;
    }

    /** The last row that waited is gone: the fetch stops, unless the picture is already on its way. */
    private void Leave(string url, Running running)
    {
        if (--running.Watchers > 0 || running.PictureComing) return;
        if (ReferenceEquals(_running.GetValueOrDefault(url), running)) _running.Remove(url);
        running.Cancel.Cancel();
    }

    private async Task RunAsync(string url, Running running, int generation)
    {
        try
        {
            var key = Key(url);
            var preview = TaoLinkPreview.Decode(await read(key));
            if (preview is null || preview.Url != url || !preview.IsFresh(now()))
            {
                await _slots.WaitAsync(running.Cancel.Token);
                try { preview = await fetch(url, () => running.PictureComing = true, running.Cancel.Token); }
                finally { _slots.Release(); }
                if (generation != _generation) return;
                await write(key, preview.Encode());
            }
            if (generation != _generation) return;
            if (!_held.ContainsKey(url))
            {
                _heldOrder.Enqueue(url);
                while (_heldOrder.Count > MostHeld) _held.Remove(_heldOrder.Dequeue());
            }
            _held[url] = preview;
            Changed?.Invoke(url);
        }
        catch (OperationCanceledException) { }
        catch (Exception) { /* No card: the store or the site; asked again when the row is shown again. */ }
        finally { if (ReferenceEquals(_running.GetValueOrDefault(url), running)) _running.Remove(url); }
    }

    /** A remote picture of a message that was tapped in this run. */
    internal byte[]? TappedPicture(string address) => _pictures.GetValueOrDefault(address);

    /** Fetches a tapped picture under the previews' rules; null when it is refused. */
    internal async Task<byte[]?> TapPictureAsync(string address)
    {
        if (!Allowed) return null;
        var generation = _generation;
        var bytes = await picture(address);
        if (bytes is null || generation != _generation) return null;
        if (!_pictures.ContainsKey(address)) _pictureOrder.Enqueue(address);
        _pictures[address] = bytes;
        while (_pictureOrder.Count > MostPictures) _pictures.Remove(_pictureOrder.Dequeue());
        return bytes;
    }

    /** Clear Local History, previews switched off, or another account. */
    internal async Task ClearAsync()
    {
        _generation++;
        foreach (var running in _running.Values) running.Cancel.Cancel();
        _running.Clear();
        _held.Clear(); _heldOrder.Clear();
        _pictures.Clear(); _pictureOrder.Clear();
        await forget();
    }
}
