using System.Text.Json;
using TaoWindows;

/** docs/protocol.md "Account trust" and "Account Transfer QR" on Windows: the 🤖 mark, the stored trust, the ten minutes and the one check. */
internal static class TaoTrustAndTransferTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        // The broker's word: "server" or "e2e"; anything else reads as e2e, silence as "not said".
        Check(TaoServerTrust.Normalize(null) is null, "A source that does not say leaves trust unknown");
        Check(TaoServerTrust.Normalize("server") == "server" && TaoServerTrust.Normalize("e2e") == "e2e", "Known trust values are kept");
        Check(TaoServerTrust.Normalize("operator") == "e2e", "An unknown trust value reads as e2e");
        Check(TaoServerTrust.Marked("Bot · online", serverReads: true) == "🤖 Bot · online", "A server-trusted bot's words wear 🤖");
        Check(TaoServerTrust.Marked("Bot · online", serverReads: false) == "Bot · online", "Other bots stay bare");
        Check(TaoServerTrust.SpokenMarked("Bot", serverReads: true) == "Server bot, Bot", "Screen readers hear the mark as Server bot");

        var roster = JsonSerializer.Deserialize<RosterResponse>(
            """{"contacts":[{"account_id":"a","signing_public_key":"s","encryption_public_key":"e","kind":"bot","trust":"server"},{"account_id":"b","signing_public_key":"s","encryption_public_key":"e","kind":"bot"}],"removed":[]}""")!;
        Check(roster.Contacts[0].Trust == "server" && roster.Contacts[1].Trust is null, "The roster's trust is read, and an older broker's silence is null");
        var profile = JsonSerializer.Deserialize<AccountProfile>(
            """{"account_id":"a","signing_public_key":"s","encryption_public_key":"e","kind":"bot","trust":"e2e"}""")!;
        Check(profile.Trust == "e2e", "GET /v1/accounts/{id} carries trust");

        var path = Path.Combine(Path.GetTempPath(), "tao-trust-" + Guid.NewGuid().ToString("N") + ".db");
        try
        {
            var store = new TaoLocalStore(path); await store.InitializeAsync();
            var bot = new TaoContact(own.AccountId, "Weather", own.EncryptionPublicKey, own.SigningPublicKey, "bot", Trust: "server");
            await store.ReplaceRosterAsync([bot], []);
            Check((await store.GetContactsAsync()).Single().ServerReads, "A server-trusted bot is stored as one");
            await store.ReplaceRosterAsync([bot with { Trust = null }], []);
            Check((await store.GetContactsAsync()).Single().ServerReads, "A source that does not say keeps what the roster said");
            await store.ReplaceRosterAsync([bot with { Trust = "e2e" }], []);
            Check(!(await store.GetContactsAsync()).Single().ServerReads, "The roster saying e2e takes the mark away");
        }
        finally { Microsoft.Data.Sqlite.SqliteConnection.ClearAllPools(); File.Delete(path); }

        // Ten minutes on the showing PC; a clock set back past the importers' leeway hides it too.
        var made = DateTimeOffset.FromUnixTimeSeconds(1_800_000_000);
        Check(!TaoAccountTransfer.IsHidden(made, made + TimeSpan.FromSeconds(599)), "The QR shows for its ten minutes");
        Check(TaoAccountTransfer.IsHidden(made, made + TimeSpan.FromMinutes(10)), "The QR is hidden once ten minutes are up");
        Check(!TaoAccountTransfer.IsHidden(made, made - TimeSpan.FromSeconds(119)), "A clock a little behind keeps the QR");
        Check(TaoAccountTransfer.IsHidden(made, made - TimeSpan.FromSeconds(121)), "A clock set back past the leeway hides the QR");

        // "Confirmation": TaoTransferConfirmationTests.
        // tao-core refuses a payload past 600 s + 120 s of leeway; Windows says so in the person's words.
        using (var fresh = TaoCore.ImportTransfer(TaoCore.TransferLink(identity, "test-device", "Windows", "https://chat.example.org", DateTimeOffset.UtcNow - TimeSpan.FromSeconds(600))))
            Check(TaoCore.ReadPublicIdentity(fresh).AccountId == own.AccountId, "A transfer QR within its ten minutes (and the leeway) imports");
        try
        {
            using var stale = TaoCore.ImportTransfer(TaoCore.TransferLink(identity, "test-device", "Windows", "https://chat.example.org", DateTimeOffset.UtcNow - TimeSpan.FromSeconds(723)));
            throw new InvalidOperationException("An expired transfer QR was imported");
        }
        catch (InvalidOperationException error) when (error.Message != "An expired transfer QR was imported")
        {
            Check(TaoAccountTransfer.Describe(error) == TaoAccountTransfer.Expired, "An expired transfer QR says it has expired: " + error.Message);
        }
        Check(TaoAccountTransfer.Describe(new InvalidOperationException("invalid transfer payload")) == "invalid transfer payload", "Other failures are said as they are");
        Console.WriteLine("Account trust (🤖, stored trust, the secret question's source) and the transfer QR's ten minutes and one check passed.");
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
