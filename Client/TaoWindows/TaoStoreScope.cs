using System.Text;

namespace TaoWindows;

/** Keep legacy history in place and bind it once to the known identity before any account/server switch. */
internal static class TaoStoreScope
{
    internal static string Key(string serverUrl, string accountId)
    {
        if (string.IsNullOrWhiteSpace(serverUrl) || string.IsNullOrWhiteSpace(accountId) || serverUrl.IndexOfAny(['\r', '\n']) >= 0 || accountId.IndexOfAny(['\r', '\n']) >= 0)
            throw new ArgumentException("Invalid local account scope.");
        return TaoBlobCrypto.Hash(Encoding.UTF8.GetBytes(serverUrl.Trim().TrimEnd('/') + "\n" + accountId));
    }
    internal static void ClaimLegacy(string legacy, string serverUrl, string accountId)
        => MarkLegacy(legacy, Key(serverUrl, accountId));
    internal static void PreserveUnclaimedLegacy(string legacy) => MarkLegacy(legacy, "unclaimed");
    private static void MarkLegacy(string legacy, string value)
    {
        if (!File.Exists(legacy)) return;
        try
        {
            using var owner = new FileStream(legacy + ".owner", FileMode.CreateNew, FileAccess.Write, FileShare.None);
            owner.Write(Encoding.UTF8.GetBytes(value));
            owner.Flush(true);
        }
        catch (IOException) when (File.Exists(legacy + ".owner")) { /* A claim is immutable across imports. */ }
    }
    internal static string Database(string legacy, string serverUrl, string accountId)
    {
        var key = Key(serverUrl, accountId);
        var owner = File.Exists(legacy + ".owner") ? File.ReadAllText(legacy + ".owner") : null;
        if (owner is not null && owner != "unclaimed" && !System.Text.RegularExpressions.Regex.IsMatch(owner, "\\A[0-9a-f]{64}\\z"))
            throw new InvalidDataException("Legacy database owner marker is incomplete; retained history has not been removed.");
        return owner == key ? legacy : Path.Combine(Path.GetDirectoryName(legacy)!, "tao-" + key + ".db");
    }
}
