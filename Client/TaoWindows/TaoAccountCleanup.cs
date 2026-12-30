namespace TaoWindows;

internal static class TaoAccountCleanup
{
    internal const string SettingsKey = "deleted-account-cleanup";

    /** What a deletion could not delete because it was held open; false when it still is. */
    internal static bool Retry(string root, TaoSettingValues settings)
    {
        if (settings[SettingsKey] is not string json) return true;
        if (!TryDelete(root, System.Text.Json.JsonSerializer.Deserialize<string[]>(json) ?? [])) return false;
        settings.Remove(SettingsKey);
        return true;
    }

    internal static void Validate(string root, IEnumerable<string> paths)
    {
        var prefix = Path.GetFullPath(root).TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
        foreach (var path in paths)
            if (!Path.GetFullPath(path).StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Invalid account cleanup path.");
    }

    internal static bool TryDelete(string root, IReadOnlyCollection<string> paths)
    {
        Validate(root, paths); // Validate ALL paths before deleting anything.
        var complete = true;
        foreach (var path in paths)
        {
            try { if (Directory.Exists(path)) Directory.Delete(path, true); else File.Delete(path); }
            catch (IOException) { complete = false; }
            catch (UnauthorizedAccessException) { complete = false; }
        }
        return complete;
    }
}
