using Microsoft.Data.Sqlite;

namespace TaoWindows;

/** Where the identities of this PC's accounts are kept: the Credential Vault, or a test's. */
internal interface ITaoKeyVault
{
    /** The export kept for the account; an exception whose HResult is ERROR_NOT_FOUND when the vault says there is none. */
    string Read(string slot, string accountId);
    void Save(string slot, string accountId, string export);
    /** Nothing there is no error. */
    void Remove(string slot, string accountId);
    void RemoveAll(string slot);
    /** The slots that hold an identity; null when the vault did not answer, which rules nothing out. */
    IReadOnlySet<string>? Slots();
}

/**
 * docs/client.md "Account spaces": everything one account keeps on this PC — its folder, settings, keys, and what the
 * client knows of its server. The primary space is the account of every earlier build, where it always was; another
 * lies in spaces\slot with the same names inside.
 */
internal sealed class TaoSpace
{
    internal TaoSpace(string slot, string localRoot, string temporaryRoot, TaoSettingValues primarySettings, ITaoKeyVault vault, TaoAccountRegistryFile registry)
    {
        Slot = slot;
        LocalRoot = localRoot;
        Folder = TaoAccountSlot.Folder(localRoot, slot);
        TemporaryFolder = TaoAccountSlot.Folder(temporaryRoot, slot);
        Vault = vault;
        Registry = registry;
        if (IsPrimary)
        {
            Settings = primarySettings;
            Facts = TaoServerFacts.Shared;
        }
        else
        {
            Directory.CreateDirectory(Folder);
            Settings = new TaoSettingValues(Path.Combine(Folder, "settings.json"));
            Facts = new TaoServerFacts();
        }
        Directory.CreateDirectory(TemporaryFolder);
    }

    internal string Slot { get; }
    internal bool IsPrimary => Slot == TaoAccountSlot.Primary;
    /** LocalState itself; Folder is this account's part of it. */
    internal string LocalRoot { get; }
    internal string Folder { get; }
    /** Its decrypted copies for other apps. */
    internal string TemporaryFolder { get; }
    /** The account's settings; the primary space's lie among the PC's own preferences, in the document of every earlier build. */
    internal TaoSettingValues Settings { get; }
    internal TaoServerFacts Facts { get; }
    internal ITaoKeyVault Vault { get; }
    internal TaoAccountRegistryFile Registry { get; }

    internal long ClockOffsetSeconds
    {
        get => Settings["clock-offset-seconds"] is long value ? value : 0L;
        set => Settings["clock-offset-seconds"] = value;
    }

    /** The account's own line in a notification and over the composer, while others are here too. */
    internal string? TitleAmongSeveral => Registry.Read().Registry is { Spaces.Count: > 1 } known ? known.Of(Slot)?.Title : null;

    /**
     * Whether another account is on this PC, or cannot be ruled out. Asked ONCE, before an erase deletes anything, and
     * its answer handed to every step: each step takes away what this is read from. The registry answers when it opens;
     * one that is missing or does not open leaves it to the vault and
     * the folders (every space has one from its first moment), and a vault that does not answer rules nothing out.
     */
    internal bool MayHaveOthers()
    {
        var identities = Vault.Slots();
        if (identities is null || identities.Any(slot => slot != Slot)) return true;
        var known = Registry.Read().Registry;
        if (known is not null) return known.Spaces.Any(space => space.Slot != Slot);
        return TaoAccountSlot.Folders(LocalRoot).Any(slot => slot != Slot);
    }

    /** What a launch that found no identity in this space does (docs/client.md "When an identity is missing"). */
    internal enum Launch
    {
        /** There is no account here: what is left goes, and the first run follows. */
        FirstRun,
        /** An account was here and its keys do not answer: nothing is erased, saved, sent or made. */
        Damaged,
    }

    /**
     * <paramref name="recorded"/>: the settings name an account whose vault entry is not there; false when they name none.
     */
    internal Launch WithoutIdentity(bool recorded)
    {
        var (state, known) = Registry.Read();
        if (state == TaoRegistryState.Unreadable || Vault.Slots() is not { } identities) return Launch.Damaged;
        if (!IsPrimary && identities.Contains(Slot)) return Launch.Damaged; // Its keys are here and its settings are not.
        if (known is not null)
        {
            if (known.Of(Slot) is null) return recorded ? Launch.Damaged : Launch.FirstRun;
            // A build without spaces that let the account go took its record and left the device id. Settings that lost
            // both, or a record without its keys, are damage.
            return !recorded && Settings["device-id"] is string ? Launch.FirstRun : Launch.Damaged;
        }
        return identities.Any(slot => slot != Slot) ? Launch.Damaged : Launch.FirstRun;
    }

    /**
     * Erases this space only: the registry's entry first, then the keys, then the files and settings. With another
     * account here, or one that cannot be ruled out, nothing of the others, of the registry or of the PC is touched.
     * With <paramref name="keepingOthers"/> false it is the last one, and the caller takes the rest of LocalState as well.
     * False when a file is still held open: the next launch's sweep takes it.
     */
    internal bool Erase(bool keepingOthers)
    {
        Registry.Remove(Slot, keepingOthers);
        // The store key makes ciphertext of every sealed file that is still held open.
        TaoLocalStoreKey.Erase(Folder);
        SqliteConnection.ClearAllPools();
        var complete = EraseFiles(Folder, IsPrimary);
        if (Settings["account-id"] is string accountId) TaoDeviceBindings.Detach(accountId);
        // The identity and its request key go last: a sign-out whose answer was lost is asked again with them.
        Vault.RemoveAll(Slot);
        if (IsPrimary)
        {
            foreach (var name in Settings.Keys()) if (IsAccountSetting(name)) Settings.Remove(name);
        }
        else complete &= DeleteFolder(Folder);
        complete &= IsPrimary ? TaoTemporaryFiles.SweepSpace(TemporaryFolder) : DeleteFolder(TemporaryFolder);
        return complete;
    }

    /** The primary space lies in LocalState among the registry, the other spaces and the PC's settings: its files go by name. */
    private static bool EraseFiles(string folder, bool primary)
    {
        if (!Directory.Exists(folder)) return true;
        var complete = true;
        foreach (var file in Directory.EnumerateFiles(folder).ToList())
            if (primary ? TaoLocalStoreOpening.IsAccountData(Path.GetFileName(file)) : !Path.GetFileName(file).StartsWith("settings.json", StringComparison.OrdinalIgnoreCase))
                complete &= TaoTemporaryFiles.TryDelete(file);
        foreach (var name in TaoLocalStoreOpening.AccountFolders) complete &= DeleteFolder(Path.Combine(folder, name));
        return complete;
    }

    private static bool DeleteFolder(string folder)
    {
        if (!Directory.Exists(folder)) return true;
        try { Directory.Delete(folder, recursive: true); return true; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
    }

    private static readonly string[] AccountSettings =
    [
        "account-id", "device-id", "server-url", "display-name", "avatar-file-name", "avatar-mime-type", "device-registered",
        "clock-offset-seconds", "deleted-account-cleanup", TaoSignOut.FlagKey,
    ];
    private static readonly string[] AccountSettingPrefixes = ["device-key-bound:", "device-key-taken:", "frozen:", "account-stopped:"];

    /** The primary space's settings lie among the PC's preferences and are told apart by name only. */
    internal static bool IsAccountSetting(string name) =>
        AccountSettings.Contains(name) || AccountSettingPrefixes.Any(prefix => name.StartsWith(prefix, StringComparison.Ordinal));
}

/** The accounts of this PC at launch: which spaces to open, and what an interrupted Add Account or erase left. */
internal static class TaoSpaces
{
    /**
     * The registry's spaces in the switcher's order, then those whose identity is here without an entry (an earlier build
     * made it, or the registry does not open). Never empty: with nobody here the first run is the primary space's.
     */
    internal static IReadOnlyList<string> AtLaunch(TaoAccountRegistry? known, IReadOnlySet<string>? identities, bool primaryRecorded)
    {
        var slots = known?.Ordered.Select(space => space.Slot).ToList() ?? [];
        if (primaryRecorded && !slots.Contains(TaoAccountSlot.Primary)) slots.Insert(0, TaoAccountSlot.Primary);
        foreach (var slot in (identities ?? new HashSet<string>()).Order(StringComparer.Ordinal))
            if (slot != TaoAccountSlot.Primary && TaoAccountSlot.IsValid(slot) && !slots.Contains(slot)) slots.Add(slot);
        if (slots.Count == 0) slots.Add(TaoAccountSlot.Primary);
        return slots;
    }

    /**
     * Folders of spaces that no entry and no identity owns. Only with a registry that opens and a vault that answers: while
     * either is silent, any folder may be somebody's.
     */
    internal static IReadOnlyList<string> Leftovers(string localRoot, TaoAccountRegistry? known, IReadOnlySet<string>? identities, IReadOnlyCollection<string> open) =>
        known is null || identities is null ? []
            : TaoAccountSlot.Folders(localRoot).Where(slot => known.Of(slot) is null && !identities.Contains(slot) && !open.Contains(slot)).ToList();
}
