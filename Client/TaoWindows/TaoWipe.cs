using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Data.Sqlite;

namespace TaoWindows;

/**
 * docs/client.md "Remote wipe" on Windows: on the live frame or a 403 device_wiped, everything TaoS keeps on this PC
 * goes — the Credential Vault entries (the caller's part), the store key, the databases and every other LocalState file,
 * the decrypted temporary files, the WebView2 user-data folder of the Mini Apps, and LocalSettings with the device id and
 * the server address — and then the wipe marker alone is written. Something still held open (a player, the Mini Apps'
 * browser on its way out) stays for the next launch, which finds the marker and erases again before anything else.
 */
internal static class TaoWipe
{
    internal const string MarkerKey = "tao-wipe";
    /** docs/client.md "Key rotation": this PC was left out when the keys were reissued (wiped_body_keys). */
    internal const string ByKeys = "keys";

    internal sealed record Marker([property: JsonPropertyName("by")] string By, [property: JsonPropertyName("at")] long At);

    /** Erases what is on disk and in the settings; returns whether all of it went (false: the next launch finishes it). */
    internal static bool Erase(string localFolder, string temporaryFolder, string? webViewFolder, TaoSettingValues settings)
    {
        SqliteConnection.ClearAllPools();
        var complete = true;
        TaoLocalStoreKey.Erase(localFolder);
        foreach (var entry in Directory.Exists(localFolder) ? new DirectoryInfo(localFolder).EnumerateFileSystemInfos().ToList() : [])
        {
            // The settings document (unpackaged builds) is emptied below rather than deleted, so the marker has a home.
            if (entry.Name.StartsWith("settings.json", StringComparison.OrdinalIgnoreCase)) continue;
            complete &= TryDelete(entry);
        }
        TaoTemporaryFiles.Sweep(temporaryFolder, TimeSpan.Zero);
        complete &= !Directory.Exists(temporaryFolder) || !Directory.EnumerateFileSystemEntries(temporaryFolder).Any();
        if (!string.IsNullOrEmpty(webViewFolder) && Directory.Exists(webViewFolder)) complete &= TryDelete(new DirectoryInfo(webViewFolder));
        settings.Clear();
        return complete;
    }

    /** {"by": "admin|account|keys", "at": ms}: the only thing left once the rest is gone. */
    internal static void WriteMarker(TaoSettingValues settings, string by, long at) =>
        settings[MarkerKey] = JsonSerializer.Serialize(new Marker(by is "account" or ByKeys ? by : "admin", at));

    internal static Marker? ReadMarker(TaoSettingValues settings)
    {
        if (settings[MarkerKey] is not string json) return null;
        try { return JsonSerializer.Deserialize<Marker>(json) is { By.Length: > 0 } marker ? marker : new Marker("admin", 0); }
        catch (JsonException) { return new Marker("admin", 0); }
    }

    /** Continue on the erased screen, or an account coming here by any way: the screen shows once. */
    internal static void ClearMarker(TaoSettingValues settings) => settings.Remove(MarkerKey);

    /** The WebView2 user-data folder the Mini Apps use (TaoPortableRuntime sets it for portable builds). */
    internal static string? WebViewFolder() => Environment.GetEnvironmentVariable("WEBVIEW2_USER_DATA_FOLDER");

    private static bool TryDelete(FileSystemInfo entry)
    {
        try
        {
            if (entry is DirectoryInfo directory) directory.Delete(recursive: true); else entry.Delete();
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
    }
}
