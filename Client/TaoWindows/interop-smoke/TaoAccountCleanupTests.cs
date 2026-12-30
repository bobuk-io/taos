using TaoWindows;

internal static class TaoAccountCleanupTests
{
    internal static void Run()
    {
        var root = Path.Combine(Path.GetTempPath(), "tao-cleanup-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        var own = Path.Combine(root, "own.db");
        var another = Path.Combine(root, "other-account.db");
        var device = Path.Combine(root, "settings.json");
        var directory = Path.Combine(root, "own-files");
        Directory.CreateDirectory(directory);
        File.WriteAllText(own, "own history"); File.WriteAllText(another, "other history"); File.WriteAllText(device, "device preferences");
        File.WriteAllText(Path.Combine(directory, "pinned.enc"), "encrypted cache");
        try
        {
            try { TaoAccountCleanup.TryDelete(root, [own, Path.Combine(root, "..", "outside")]); throw new Exception("Cleanup escaped its data root."); }
            catch (InvalidDataException) { }
            if (!File.Exists(own)) throw new Exception("Cleanup did not validate the entire plan before deleting.");
            if (!TaoAccountCleanup.TryDelete(root, [own, directory]) || File.Exists(own) || Directory.Exists(directory)
                || !File.Exists(another) || !File.Exists(device)) throw new Exception("Account deletion damaged another scope or device settings.");
            if (!TaoAccountCleanup.TryDelete(root, [own, directory])) throw new Exception("Cleanup retry is not idempotent.");
        }
        finally { Directory.Delete(root, true); }
        Console.WriteLine("Account cleanup confines paths, preserves other accounts/device settings and retries idempotently.");
    }
}
