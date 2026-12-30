using System.Text.Json;
using TaoWindows;

internal static class TaoPortableSettingsTests
{
    internal static async Task RunAsync()
    {
        var root = Path.Combine(Path.GetTempPath(), "taos-portable-settings-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            var path = Path.Combine(root, "settings.json");
            var first = new TaoSettingValues(path);
            var second = new TaoSettingValues(path);
            Require(first["missing"] is null, "Fresh settings must not throw for absent keys");
            first["account-id"] = "account-A";
            second["device-id"] = "windows-device";
            first["device-registered"] = true;
            Require(second["account-id"] as string == "account-A", "Per-key writes must merge other instances' values");
            Require(new TaoSettingValues(path)["device-registered"] is true, "Boolean type must survive restart");
            await Task.WhenAll(Enumerable.Range(0, 16).Select(index => Task.Run(() =>
                new TaoSettingValues(path)["writer-" + index] = index)));
            for (var index = 0; index < 16; index++)
                Require((long)first["writer-" + index]! == index, "Concurrent writes must not discard unrelated keys");
            second.Remove("device-registered");
            Require(first["device-registered"] is null && first["account-id"] as string == "account-A", "Remove must preserve other preferences");
            var native = new Dictionary<string, object> { ["account-id"] = "packaged-A" };
            var bridge = new TaoAppSettings(native);
            bridge.Values["device-id"] = "packaged-device";
            Require((string)native["device-id"] == "packaged-device" && bridge.Values["account-id"] as string == "packaged-A", "Packaged storage must remain the same backing store");
            File.WriteAllText(path, "{broken-json");
            try { first["account-id"] = "B"; throw new Exception("Corrupt preferences were silently overwritten"); }
            catch (JsonException) { }
            Require(File.ReadAllText(path) == "{broken-json", "Unparseable settings must be preserved, never claimed/overwritten");
        }
        finally { Directory.Delete(root, recursive: true); }
        Console.WriteLine("Portable settings typed restart/concurrent merge/native bridge/corruption preservation tests passed.");
    }

    private static void Require(bool value, string message)
    {
        if (!value) throw new Exception(message);
    }
}
