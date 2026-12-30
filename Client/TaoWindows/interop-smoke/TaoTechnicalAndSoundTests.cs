using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/// <summary>
/// docs/client.md "Technical accounts" and "Notification sounds": technical flag round-trips through
/// roster/account JSON and SQLite (decided again on every roster pull), technical accounts are omitted
/// from directories/pickers/counts/empty chat lists, and notification sound catalog resolves per sender.
/// </summary>
internal static class TaoTechnicalAndSoundTests
{
    internal static async Task RunAsync()
    {
        var me = "me-account";
        var peer = TaoTestIdentity.Contact("tech-peer", "Peer") with { NotificationSound = "friends" };
        var apps = TaoTestIdentity.Contact("tech-apps", "Apps") with { Kind = "bot", Technical = true, NotificationSound = "ladder" };
        var saved = new TaoContact(me, "Saved Messages", "e-me", "s-me", "system");
        var all = new List<TaoContact> { peer, apps, saved };

        Check(TaoTechnical.ListedContacts(all).Select(c => c.AccountId).SequenceEqual([peer.AccountId, me]),
            "ListedContacts omits technical accounts");
        Check(TaoTechnical.ContactCount(all, me) == 1, "ContactCount counts only non-technical peers");
        Check(TaoTechnical.TechnicalIds(all).SetEquals([apps.AccountId]), "TechnicalIds collects technical ids");
        Check(TaoTechnical.ChatListed(peer, holdsMessages: false), "Ordinary chat is always listed");
        Check(!TaoTechnical.ChatListed(apps, holdsMessages: false), "Empty technical chat is hidden");
        Check(TaoTechnical.ChatListed(apps, holdsMessages: true), "Technical chat with messages is listed");

        using (var rowDoc = JsonDocument.Parse("""{"account_id":"m1","technical":true}"""))
            Check(TaoTechnical.IsTechnicalRow(rowDoc.RootElement), "IsTechnicalRow detects technical:true");
        using (var rowDoc = JsonDocument.Parse("""{"account_id":"m2","technical":false}"""))
            Check(!TaoTechnical.IsTechnicalRow(rowDoc.RootElement), "IsTechnicalRow ignores technical:false");
        using (var rowDoc = JsonDocument.Parse("""{"account_id":"m3"}"""))
            Check(!TaoTechnical.IsTechnicalRow(rowDoc.RootElement), "IsTechnicalRow ignores absent technical");

        // Notification sound catalog (docs/notification-sounds.json: 18 sounds).
        Check(TaoNotificationSounds.All.Count == 18, "Catalog has 18 sounds");
        Check(TaoNotificationSounds.Parse("high-ladder") == "high-ladder", "Known sound parses");
        Check(TaoNotificationSounds.Parse("unknown-sound") is null, "Unknown sound drops to null");
        Check(TaoNotificationSounds.Choose("ladder", isBot: true).Id == "ladder", "Bot uses its chosen sound");
        Check(TaoNotificationSounds.Choose(null, isBot: true).Id == TaoNotificationSounds.BotDefault, "Bot without sound falls back to rise");
        Check(TaoNotificationSounds.Choose("unknown", isBot: false).Id == TaoNotificationSounds.Family, "Person with unknown sound falls back to family");
        Check(TaoNotificationSounds.Choose("friends", isBot: false).Id == "friends", "Outer person uses friends");
        Check(TaoNotificationSounds.FileName("high-ladder") == "tao_high_ladder.wav", "File name maps hyphens to underscores");

        // SQLite persistence: technical & notification_sound round-trip and reset on next roster pull.
        var path = Path.Combine(Path.GetTempPath(), $"tao-tech-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            await store.ReplaceRosterAsync([peer, apps], []);
            var loaded = (await new TaoLocalStore(path).GetContactsAsync()).ToDictionary(c => c.AccountId);
            Check(loaded[apps.AccountId].Technical && !loaded[peer.AccountId].Technical, "Technical flag persists");
            Check(loaded[apps.AccountId].NotificationSound == "ladder" && loaded[peer.AccountId].NotificationSound == "friends", "NotificationSound persists");

            // Next roster pull clears technical and resets sound to null (or unknown -> null).
            await store.ReplaceRosterAsync([apps with { Technical = false, NotificationSound = "nonexistent" }], []);
            var refreshed = (await new TaoLocalStore(path).GetContactsAsync()).ToDictionary(c => c.AccountId);
            Check(!refreshed[apps.AccountId].Technical && refreshed[apps.AccountId].NotificationSound is null,
                "Subsequent roster pull clears technical and drops unknown notification sound");
        }
        finally
        {
            SqliteConnection.ClearAllPools();
            foreach (var suffix in new[] { "", "-shm", "-wal" })
            {
                if (File.Exists(path + suffix)) File.Delete(path + suffix);
            }
        }
        Console.WriteLine("Technical accounts and notification sounds catalog passed.");
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Technical/Sounds: " + message); }
}
