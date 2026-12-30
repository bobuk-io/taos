using Microsoft.Data.Sqlite;
using TaoWindows;

internal static class TaoStoreScopeTests
{
    internal static async Task RunAsync()
    {
        var root = Path.Combine(Path.GetTempPath(), "tao-scope-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        var legacy = Path.Combine(root, "tao.db");
        try
        {
            var old = new TaoLocalStore(legacy);
            await old.InitializeAsync();
            await old.ReplaceRosterAsync([new TaoContact("same-peer", "Peer", "enc", "sign", "person")], []);
            await old.SaveOutgoingAsync("private-A", "same-peer", "only account A sees this", 1000, "pending-A");
            TaoStoreScope.ClaimLegacy(legacy, "https://one/", "A");
            Check(TaoStoreScope.Database(legacy, "https://one", "A") == legacy, "Current user's legacy history stays in place");
            // Import B, which shares the same contact. The search SQL must read B's database, not A's rows.
            TaoStoreScope.ClaimLegacy(legacy, "https://one", "B");
            var b = new TaoLocalStore(TaoStoreScope.Database(legacy, "https://one", "B"));
            await b.InitializeAsync();
            await b.ReplaceRosterAsync([new TaoContact("same-peer", "Peer", "enc", "sign", "person")], []);
            await b.SaveOutgoingAsync("private-B", "same-peer", "only account B sees this", 1001, "pending-B");
            var bSnapshot = await b.GetHistorySearchMetadataAsync("same-peer");
            Check(TaoHistorySearch.Results(bSnapshot, "account A").Count == 0 && TaoHistorySearch.Results(bSnapshot, "account B").Count == 1, "Provider isolates A -> B with shared peer");
            var a = new TaoLocalStore(TaoStoreScope.Database(legacy, "https://one", "A"));
            Check(TaoHistorySearch.Results(await a.GetHistorySearchMetadataAsync("same-peer"), "account A").Count == 1, "Switching back preserves A's search history");
            Check((await a.GetPendingMessagesAsync()).Single().MessageId == "private-A", "A's unsent outbox is not deleted or given to B");
            var otherServer = new TaoLocalStore(TaoStoreScope.Database(legacy, "https://two", "A"));
            await otherServer.InitializeAsync();
            Check((await otherServer.GetHistorySearchMetadataAsync("same-peer")).Count == 0, "Server switching is isolated");
            var unknown = Path.Combine(root, "unclaimed.db");
            File.WriteAllText(unknown, "retained unknown owner");
            TaoStoreScope.PreserveUnclaimedLegacy(unknown);
            TaoStoreScope.ClaimLegacy(unknown, "https://one", "B"); // A later restart cannot claim quarantined history for the imported account.
            Check(TaoStoreScope.Database(unknown, "https://one", "B") != unknown && File.ReadAllText(unknown) == "retained unknown owner", "No identity means no unsafe legacy claim or deletion");
            File.WriteAllText(unknown + ".owner", "partial");
            try { TaoStoreScope.Database(unknown, "https://one", "B"); throw new Exception("Incomplete owner marker must fail closed"); }
            catch (InvalidDataException) { }
        }
        finally { SqliteConnection.ClearAllPools(); Directory.Delete(root, true); }
        Console.WriteLine("Account/server-scoped provider and legacy history preservation tests passed.");
    }
    private static void Check(bool condition, string message) { if (!condition) throw new InvalidOperationException(message); }
}
