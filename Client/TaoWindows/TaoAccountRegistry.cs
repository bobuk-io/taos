using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TaoWindows;

/**
 * docs/client.md "Account spaces": the name of an account's space. It names folders, settings and Credential Vault
 * entries, so none of them shows a server or an account. "primary" is the account of the builds before spaces.
 */
internal static class TaoAccountSlot
{
    internal const string Primary = "primary";
    internal const string SpacesFolder = "spaces";
    private const string Alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";

    internal static string New() => RandomNumberGenerator.GetString(Alphabet, 16);

    /** A slot goes into paths: nothing but "primary" or sixteen of our own characters. */
    internal static bool IsValid(string? slot) => slot == Primary || (slot is { Length: 16 } && slot.All(Alphabet.Contains));

    /** The root itself for the primary space, root\spaces\slot for any other. */
    internal static string Folder(string root, string slot)
    {
        if (!IsValid(slot)) throw new ArgumentException("Not an account slot.", nameof(slot));
        return slot == Primary ? root : Path.Combine(root, SpacesFolder, slot);
    }

    /** The folders under root\spaces, by slot; anything else there is not ours to read or delete. */
    internal static IReadOnlyList<string> Folders(string root)
    {
        var spaces = Path.Combine(root, SpacesFolder);
        return Directory.Exists(spaces)
            ? Directory.EnumerateDirectories(spaces).Select(folder => Path.GetFileName(folder)).Where(slot => slot != Primary && IsValid(slot)).ToList()
            : [];
    }
}

/** One account of this PC, as the registry keeps it. */
internal sealed record TaoAccountSpace(
    [property: JsonPropertyName("slot")] string Slot,
    [property: JsonPropertyName("server_url")] string ServerUrl,
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("device_id")] string DeviceId,
    [property: JsonPropertyName("push_tag")] string PushTag,
    [property: JsonPropertyName("order")] int Order,
    // The name its server knows, and the person's own name for it, which stays on this PC.
    [property: JsonPropertyName("name"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Name = null,
    [property: JsonPropertyName("local_name"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? LocalName = null)
{
    internal const int LocalNameLimit = 40;

    /** What the switcher and a notification call the account. */
    [JsonIgnore]
    public string Title => !string.IsNullOrWhiteSpace(LocalName) ? LocalName.Trim()
        : !string.IsNullOrWhiteSpace(Name) ? Name.Trim() : AccountId.Length <= 8 ? AccountId : AccountId[..8];
}

/** The accounts of this PC: values only, every change makes a new one. */
internal sealed record TaoAccountRegistry(
    [property: JsonPropertyName("version")] int Version,
    [property: JsonPropertyName("active")] string Active,
    [property: JsonPropertyName("spaces")] IReadOnlyList<TaoAccountSpace> Spaces,
    // The names of accounts an order erased here while others stayed, until the person was told.
    [property: JsonPropertyName("erased"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<string>? Erased = null)
{
    /** docs/client.md "Several accounts": the one place that says how many. */
    internal const int Limit = 5;

    internal static TaoAccountRegistry Empty { get; } = new(1, TaoAccountSlot.Primary, []);

    [JsonIgnore]
    public IReadOnlyList<TaoAccountSpace> Ordered => Spaces.OrderBy(space => space.Order).ThenBy(space => space.Slot, StringComparer.Ordinal).ToList();

    internal TaoAccountSpace? Of(string slot) => Spaces.FirstOrDefault(space => space.Slot == slot);

    internal TaoAccountRegistry With(string slot, Func<TaoAccountSpace, TaoAccountSpace> change) =>
        this with { Spaces = Spaces.Select(space => space.Slot == slot ? change(space) : space).ToList() };

    /** The tag stays while the account does; another account in the slot is another entry. */
    internal TaoAccountRegistry Recording(string slot, string serverUrl, string accountId, string deviceId, string? name = null)
    {
        TaoAccountRegistry next;
        if (Of(slot) is { } known)
            next = known.AccountId == accountId
                ? With(slot, space => space with { ServerUrl = serverUrl, DeviceId = deviceId, Name = name ?? space.Name })
                : With(slot, space => new TaoAccountSpace(slot, serverUrl, accountId, deviceId, NewPushTag(), space.Order, name));
        else
            next = this with
            {
                Spaces = [.. Spaces, new TaoAccountSpace(slot, serverUrl, accountId, deviceId, NewPushTag(), Spaces.Count == 0 ? 0 : Spaces.Max(space => space.Order) + 1, name)],
            };
        return next.Of(next.Active) is null ? next with { Active = slot } : next;
    }

    internal TaoAccountRegistry Removing(string slot)
    {
        var next = this with { Spaces = Spaces.Where(space => space.Slot != slot).ToList() };
        return next.Of(next.Active) is null && next.Ordered.Count > 0 ? next with { Active = next.Ordered[0].Slot } : next;
    }

    internal TaoAccountRegistry Reordering(IReadOnlyList<string> slots) => this with
    {
        Spaces = Spaces.Select(space => space with { Order = slots.Contains(space.Slot) ? slots.ToList().IndexOf(space.Slot) : slots.Count }).ToList(),
    };

    /** Sixteen random bytes, base64url (docs/protocol.md "Push tags"); Windows has no push and sends it nowhere. */
    private static string NewPushTag() =>
        Convert.ToBase64String(RandomNumberGenerator.GetBytes(16)).Replace('+', '-').Replace('/', '_').TrimEnd('=');
}

/** What the registry's file says. An unreadable one is still a sign that accounts are here. */
internal enum TaoRegistryState { None, Read, Unreadable }

/**
 * accounts.tsl in LocalState, sealed under a DPAPI key of its own (accounts.key), so it opens whichever space is erased.
 * A file or a key that does not open is left as it is: nothing here ever replaces it.
 */
internal sealed class TaoAccountRegistryFile(string root)
{
    internal const string FileName = "accounts.tsl";
    internal const string KeyName = "accounts.key";
    private const string Purpose = "accounts";
    private readonly object _gate = new();
    private string FilePath => Path.Combine(root, FileName);

    internal (TaoRegistryState State, TaoAccountRegistry? Registry) Read()
    {
        lock (_gate) return ReadHeld();
    }

    private (TaoRegistryState, TaoAccountRegistry?) ReadHeld()
    {
        if (!File.Exists(FilePath)) return (TaoRegistryState.None, null);
        try
        {
            if (TaoLocalStoreKey.Open(root, KeyName) is not { } seal) return (TaoRegistryState.Unreadable, null);
            var registry = JsonSerializer.Deserialize<TaoAccountRegistry>(seal.Open(Purpose, File.ReadAllBytes(FilePath)));
            return registry?.Spaces is { } spaces && spaces.All(space => space is not null && TaoAccountSlot.IsValid(space.Slot) && space.AccountId is not null)
                && spaces.Select(space => space.Slot).Distinct(StringComparer.Ordinal).Count() == spaces.Count
                ? (TaoRegistryState.Read, registry) : (TaoRegistryState.Unreadable, null);
        }
        catch (Exception error) when (error is CryptographicException or JsonException or IOException or UnauthorizedAccessException)
        {
            return (TaoRegistryState.Unreadable, null);
        }
    }

    /**
     * Changes the registry, starting one when there is none. False, with nothing written, when the one here does not
     * open or the disk refuses: the caller goes on as a build without spaces does.
     */
    internal bool Update(Func<TaoAccountRegistry, TaoAccountRegistry> change, bool create = false)
    {
        lock (_gate)
        {
            var (state, known) = ReadHeld();
            if (state == TaoRegistryState.Unreadable || (state == TaoRegistryState.None && !create)) return false;
            try
            {
                var before = known ?? TaoAccountRegistry.Empty;
                var bytes = JsonSerializer.SerializeToUtf8Bytes(change(before));
                if (known is not null && bytes.AsSpan().SequenceEqual(JsonSerializer.SerializeToUtf8Bytes(known))) return true;
                Write(bytes);
                return true;
            }
            catch (Exception error) when (error is CryptographicException or IOException or UnauthorizedAccessException) { return false; }
        }
    }

    /**
     * The space of <paramref name="slot"/> is gone. <paramref name="keepingOthers"/> was decided before anything was
     * deleted (TaoSpaces.MayHaveOthers): then the file stays, also when it does not open or names nobody else.
     */
    internal void Remove(string slot, bool keepingOthers)
    {
        lock (_gate)
        {
            var (state, known) = ReadHeld();
            try
            {
                if (known is not null && (keepingOthers || known.Removing(slot).Spaces.Count > 0))
                {
                    if (known.Of(slot) is not null) Write(JsonSerializer.SerializeToUtf8Bytes(known.Removing(slot)));
                    return;
                }
                if (keepingOthers || state == TaoRegistryState.None) return;
                File.Delete(FilePath);
                TaoLocalStoreKey.Erase(root, KeyName);
            }
            catch (Exception error) when (error is CryptographicException or IOException or UnauthorizedAccessException)
            {
                // The erase goes on: an entry left without its keys is asked about at the next launch.
            }
        }
    }

    private void Write(byte[] json)
    {
        // Only an existing file proves the key matters; without the file a key that does not open may be made again.
        var seal = File.Exists(FilePath)
            ? TaoLocalStoreKey.Open(root, KeyName) ?? throw new CryptographicException("The registry's key is gone.")
            : TaoLocalStoreKey.LoadOrCreate(root, KeyName).Seal;
        var temporary = FilePath + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            using (var stream = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                stream.Write(seal.Seal(Purpose, json));
                stream.Flush(flushToDisk: true);
            }
            File.Move(temporary, FilePath, overwrite: true);
        }
        finally { if (File.Exists(temporary)) File.Delete(temporary); }
    }
}
