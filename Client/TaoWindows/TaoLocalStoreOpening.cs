using System.Globalization;
using Microsoft.Data.Sqlite;

namespace TaoWindows;

/**
 * docs/client.md "Local store encryption" on Windows: opening an account's database under the store key, and
 * what happens when a key is missing.
 */
internal static class TaoLocalStoreOpening
{
    /**
     * Opens the database at <paramref name="databasePath"/>, converting a plaintext one the first time. A database
     * whose sealed data does not open with this key (the key was lost and made again, or a sealed value failed its
     * tag) is deleted and made again empty: the sync rebuilds it from the server as Clear Local History would, and
     * pending messages and drafts, which were only here, are lost. <c>Rebuilt</c> says so.
     */
    internal static async Task<(TaoLocalStore Store, bool Rebuilt)> OpenAsync(string databasePath, TaoLocalSeal seal,
        CancellationToken cancellationToken = default, TaoServerFacts? facts = null)
    {
        facts ??= TaoServerFacts.Shared;
        var store = new TaoLocalStore(databasePath, seal) { Facts = facts };
        try
        {
            await store.InitializeAsync(cancellationToken);
            return (store, false);
        }
        catch (TaoLocalStoreUnreadableException)
        {
            DeleteDatabase(databasePath);
            store = new TaoLocalStore(databasePath, seal) { Facts = facts };
            await store.InitializeAsync(cancellationToken);
            return (store, true);
        }
    }

    /** The database and every file SQLite or the store keeps beside it; an ownership marker (.owner) stays. */
    internal static void DeleteDatabase(string databasePath)
    {
        SqliteConnection.ClearAllPools();
        foreach (var suffix in new[] { "", "-journal", "-wal", "-shm", ".unreadable" })
            if (File.Exists(databasePath + suffix)) File.Delete(databasePath + suffix);
    }

    /**
     * No account keys (docs/client.md "When a key is missing", third row): nothing here can be used any more, so the
     * account databases, the sealed and cached files, the store key and the decrypted temporary files go. Device
     * preferences (settings.json) stay; the first run follows. Returns whether anything was there.
     */
    internal static bool EraseWithoutAccount(string localFolder, string temporaryFolder)
    {
        var erased = false;
        SqliteConnection.ClearAllPools();
        foreach (var file in Directory.EnumerateFiles(localFolder))
        {
            var name = Path.GetFileName(file);
            if (!IsAccountData(name)) continue;
            File.Delete(file);
            erased = true;
        }
        foreach (var name in AccountFolders)
        {
            var directory = Path.Combine(localFolder, name);
            if (!Directory.Exists(directory)) continue;
            Directory.Delete(directory, recursive: true);
            erased = true;
        }
        TaoLocalStoreKey.Erase(localFolder);
        erased |= TaoTemporaryFiles.Sweep(temporaryFolder, TimeSpan.Zero, skipSpaces: true) > 0;
        return erased;
    }

    /** The folders an account keeps beside its databases. */
    internal static readonly string[] AccountFolders = ["account-profiles", "encrypted-files", "avatar-videos", "file-vault"];

    internal static bool IsAccountData(string name) =>
        name == TaoLocalStoreKey.FileName
        || name.StartsWith("tao.db", StringComparison.OrdinalIgnoreCase)
        || (name.StartsWith("tao-", StringComparison.OrdinalIgnoreCase) && name.Contains(".db", StringComparison.OrdinalIgnoreCase))
        || name.StartsWith("profile-avatar.", StringComparison.OrdinalIgnoreCase);
}

/**
 * Decrypted copies the client hands to other apps — Open, Copy, voice playback — must be plain, so they live only
 * in the temporary folder, which is emptied at every start and swept of files older than an hour while the client
 * runs (docs/client.md "Local store encryption", Windows).
 */
internal static class TaoTemporaryFiles
{
    internal static readonly TimeSpan MaxAge = TimeSpan.FromHours(1);
    private static readonly TimeSpan SweepInterval = TimeSpan.FromMinutes(10);
    private static DateTimeOffset _lastSweep = DateTimeOffset.MinValue;

    /** Deletes what is older than <paramref name="maxAge"/> (everything with zero), with <paramref name="skipSpaces"/> not the other accounts' copies; a file another app holds open stays for the next sweep. */
    internal static int Sweep(string folder, TimeSpan maxAge, DateTimeOffset? now = null, bool skipSpaces = false)
    {
        if (!Directory.Exists(folder)) return 0;
        var cutoff = (now ?? DateTimeOffset.UtcNow) - maxAge;
        var deleted = 0;
        foreach (var entry in new DirectoryInfo(folder).EnumerateFileSystemInfos())
        {
            try
            {
                if (skipSpaces && entry.Name == TaoAccountSlot.SpacesFolder) continue;
                entry.Refresh();
                if (maxAge > TimeSpan.Zero && entry.LastWriteTimeUtc > cutoff.UtcDateTime) continue;
                if (entry is DirectoryInfo directory) directory.Delete(recursive: true); else entry.Delete();
                deleted++;
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
        return deleted;
    }

    /** Empties one account's own folder; false while another app still holds something open there. */
    internal static bool SweepSpace(string folder)
    {
        Sweep(folder, TimeSpan.Zero, skipSpaces: true);
        return !Directory.Exists(folder) || Directory.EnumerateFileSystemEntries(folder).All(entry => Path.GetFileName(entry) == TaoAccountSlot.SpacesFolder);
    }

    /** Deletes one decrypted copy; true when it is gone (or never was), false while something still holds it open. */
    internal static bool TryDelete(string path)
    {
        try { File.Delete(path); return true; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return !File.Exists(path); }
    }

    /** At most every ten minutes, from any account's inbox timer: every account's folder under the temporary one. */
    internal static void SweepIfDue(string folder)
    {
        var now = DateTimeOffset.UtcNow;
        if (now - _lastSweep < SweepInterval) return;
        _lastSweep = now;
        Sweep(folder, MaxAge, now, skipSpaces: true);
        foreach (var slot in TaoAccountSlot.Folders(folder)) Sweep(TaoAccountSlot.Folder(folder, slot), MaxAge, now);
    }
}

/** docs/client.md "Strings": the local store's two lines, by id, in English, Russian and Ukrainian. */
internal static class TaoLocalStoreText
{
    internal static string Get(string id) => (id, CultureInfo.CurrentUICulture.TwoLetterISOLanguageName) switch
    {
        ("local_store_rebuilt", "ru") => "Локальные данные не открылись и заново загружены с сервера.",
        ("local_store_rebuilt", "uk") => "Локальні дані не відкрилися й наново завантажені з сервера.",
        ("local_store_rebuilt", _) => "Local data couldn't be opened and was loaded again from the server.",
        ("local_store_migrating", "ru") => "Шифруем локальные данные…",
        ("local_store_migrating", "uk") => "Шифруємо локальні дані…",
        ("local_store_migrating", _) => "Encrypting local data…",
        _ => throw new ArgumentOutOfRangeException(nameof(id)),
    };
}
