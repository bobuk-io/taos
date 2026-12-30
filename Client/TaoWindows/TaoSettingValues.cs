using System.Text.Json;

namespace TaoWindows;

internal sealed class TaoAppSettings
{
    internal TaoSettingValues Values { get; }
    internal TaoAppSettings(IDictionary<string, object> native) => Values = new(native);
    internal TaoAppSettings(string path) => Values = new(path);
}

/// <summary>Only public account/device IDs and preferences. Private keys stay in PasswordVault.</summary>
internal sealed class TaoSettingValues
{
    private readonly IDictionary<string, object>? _native;
    private readonly string? _path;
    internal TaoSettingValues(IDictionary<string, object> native) => _native = native;
    internal TaoSettingValues(string path) => _path = path;

    internal object? this[string key]
    {
        get
        {
            if (_native is not null) return _native.TryGetValue(key, out var value) ? value : null;
            using var gate = AcquireFileLock();
            var values = Read();
            if (!values.TryGetValue(key, out var item)) return null;
            return item.ValueKind switch
            {
                JsonValueKind.String => item.GetString(),
                JsonValueKind.True => true,
                JsonValueKind.False => false,
                JsonValueKind.Number => item.TryGetInt64(out var integer) ? (object)integer : item.GetDouble(),
                JsonValueKind.Null => null,
                _ => throw new InvalidDataException("Invalid preference type.")
            };
        }
        set
        {
            if (_native is not null) { if (value is null) _native.Remove(key); else _native[key] = value; return; }
            using var gate = AcquireFileLock();
            var values = Read();
            if (value is null) values.Remove(key); else values[key] = JsonSerializer.SerializeToElement(value);
            Write(values);
        }
    }

    /** The names kept here, for an erase that takes one account's values and leaves the PC's. */
    internal IReadOnlyList<string> Keys()
    {
        if (_native is not null) return _native.Keys.ToList();
        using var gate = AcquireFileLock();
        return Read().Keys.ToList();
    }

    /** Every value goes — device id, server address and preferences alike (docs/client.md "Remote wipe"). */
    internal void Clear()
    {
        if (_native is not null) { _native.Clear(); return; }
        using var gate = AcquireFileLock();
        Write(new Dictionary<string, JsonElement>());
    }

    internal bool Remove(string key)
    {
        if (_native is not null) return _native.Remove(key);
        using var gate = AcquireFileLock();
        var values = Read();
        var removed = values.Remove(key);
        if (removed) Write(values);
        return removed;
    }

    private Dictionary<string, JsonElement> Read() => File.Exists(_path)
        ? JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(File.ReadAllText(_path!)) ?? throw new InvalidDataException("Invalid settings document.")
        : new();

    private FileStream AcquireFileLock()
    {
        // Merge each field under a cross-process/session lock; two copies must not lose keys.
        for (var attempt = 0; ; attempt++)
        {
            try { return new FileStream(_path + ".lock", FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None); }
            catch (IOException) when (attempt < 100) { Thread.Sleep(10); }
        }
    }

    private void Write(Dictionary<string, JsonElement> values)
    {
        var temporary = _path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            using (var stream = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                JsonSerializer.Serialize(stream, values);
                stream.Flush(flushToDisk: true);
            }
            File.Move(temporary, _path!, overwrite: true);
        }
        finally { if (File.Exists(temporary)) File.Delete(temporary); }
    }
}
