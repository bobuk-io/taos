using Microsoft.Data.Sqlite;

namespace TaoWindows;

/**
 * docs/client.md "The server's address", "Following public_url", step 3: everything this PC keeps for an account is
 * keyed by its server address (TaoStoreScope), so when the broker names a new address the account's database, its
 * profile, the encrypted-file and avatar-video caches and the file-vault folder move to the new address's names before
 * anything uses them — nothing downloads again and no history is lost. The file vault's sealed files are bound to their
 * folder's name, so they are opened and sealed anew there. A move that fails puts back what it had moved.
 */
internal static class TaoServerMove
{
    internal static void MoveScope(string localFolder, string legacyDatabase, string oldServer, string newServer,
        string accountId, string deviceId, TaoLocalSeal seal)
    {
        var oldKey = TaoStoreScope.Key(oldServer, accountId);
        var newKey = TaoStoreScope.Key(newServer, accountId);
        if (oldKey == newKey) return;
        var undo = new Stack<Action>();
        string? newVault = null;
        try
        {
            SqliteConnection.ClearAllPools();
            var database = TaoStoreScope.Database(legacyDatabase, oldServer, accountId);
            var target = Path.Combine(localFolder, "tao-" + newKey + ".db");
            foreach (var suffix in new[] { "", "-wal", "-shm", "-journal" })
            {
                // What the old address kept is current: a database left under the new name from an earlier visit gives way.
                if (File.Exists(target + suffix)) File.Delete(target + suffix);
                MoveFile(database + suffix, target + suffix, undo);
            }
            MoveFile(Path.Combine(localFolder, "account-profiles", oldKey + ".json"), Path.Combine(localFolder, "account-profiles", newKey + ".json"), undo);
            foreach (var cache in new[] { "encrypted-files", "avatar-videos" })
                MoveDirectory(Path.Combine(localFolder, cache, oldKey), Path.Combine(localFolder, cache, newKey), undo);
            var oldVault = Path.Combine(localFolder, "file-vault", TaoStoreScope.Key(oldServer, accountId + "|" + deviceId));
            if (Directory.Exists(oldVault))
            {
                newVault = Path.Combine(localFolder, "file-vault", TaoStoreScope.Key(newServer, accountId + "|" + deviceId));
                if (Directory.Exists(newVault)) Directory.Delete(newVault, recursive: true);
                ResealFileVault(oldVault, newVault, seal);
            }
        }
        catch
        {
            if (newVault is not null && Directory.Exists(newVault)) try { Directory.Delete(newVault, recursive: true); } catch (IOException) { }
            while (undo.TryPop(out var back)) try { back(); } catch (Exception) { /* Best effort: the rest still goes back. */ }
            throw;
        }
        if (newVault is not null)
        {
            var oldVault = Path.Combine(localFolder, "file-vault", TaoStoreScope.Key(oldServer, accountId + "|" + deviceId));
            try { Directory.Delete(oldVault, recursive: true); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        }
    }

    /** The folder name is part of each sealed file's purpose (TaoFileVaultSession.Purpose): open there, seal here. */
    private static void ResealFileVault(string from, string to, TaoLocalSeal seal)
    {
        Directory.CreateDirectory(to);
        var oldName = Path.GetFileName(from);
        var newName = Path.GetFileName(to);
        foreach (var file in Directory.EnumerateFiles(from))
        {
            var name = Path.GetFileName(file);
            if (name.EndsWith(".tmp", StringComparison.OrdinalIgnoreCase)) continue;
            if (name.EndsWith(".tsl", StringComparison.OrdinalIgnoreCase))
            {
                var stem = Path.GetFileNameWithoutExtension(name);
                var plaintext = TaoSealedFile.Read(seal, file, "file-vault/" + oldName + "/" + stem);
                try { TaoSealedFile.Write(seal, Path.Combine(to, name), "file-vault/" + newName + "/" + stem, plaintext); }
                finally { System.Security.Cryptography.CryptographicOperations.ZeroMemory(plaintext); }
            }
            else File.Copy(file, Path.Combine(to, name));
        }
    }

    private static void MoveFile(string from, string to, Stack<Action> undo)
    {
        if (!File.Exists(from)) return;
        Directory.CreateDirectory(Path.GetDirectoryName(to)!);
        File.Move(from, to, overwrite: true);
        undo.Push(() => File.Move(to, from, overwrite: true));
    }

    private static void MoveDirectory(string from, string to, Stack<Action> undo)
    {
        if (!Directory.Exists(from)) return;
        if (Directory.Exists(to)) Directory.Delete(to, recursive: true);
        Directory.CreateDirectory(Path.GetDirectoryName(to)!);
        Directory.Move(from, to);
        undo.Push(() => Directory.Move(to, from));
    }
}
