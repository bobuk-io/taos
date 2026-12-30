using System.Text.Json;
using TaoWindows;

/** Contact Info, Server Info and Clear Local History (docs/client-ui.md §4.15–§4.17). */
internal static class TaoDetailsTests
{
    internal static async Task RunAsync()
    {
        Check(TaoKeyFingerprint.Of(TaoCore.EncodeBase64Url(Enumerable.Range(0, 32).Select(value => (byte)value).ToArray()))
            == "630D CD29 66C4 3366\n9112 5448 BBB2 5B4F", "The fingerprint is the other clients' one");
        Check(TaoKeyFingerprint.Of("not a key!") is null && TaoKeyFingerprint.Of("") is null, "No key, no fingerprint");

        using var info = JsonDocument.Parse("""{"name":"TaoS","version":"1.2","protocol_version":"v1","server_time":1792562866}""");
        using var stats = JsonDocument.Parse("""{"account_count":7}""");
        var known = TaoServerDetails.From(info.RootElement, stats.RootElement);
        Check(known.Name == "TaoS" && known.ServerTime == 1792562866 && known.Counts["account_count"] == 7 && known.Counts["message_count"] is null, "What is told is read");
        Check(TaoServerDetails.From(info.RootElement, null).Counts.Values.All(count => count is null), "Counts that could not be read are not zeros");

        Check(TaoSharedFile.KindOf("audio", "audio/mp4") == TaoSharedKind.Voice && TaoSharedFile.KindOf("video", "video/mp4") == TaoSharedKind.Media
            && TaoSharedFile.KindOf("document", "application/pdf") == TaoSharedKind.File, "Media, files and voice");
        var culture = System.Globalization.CultureInfo.InvariantCulture;
        var today = new DateTime(2026, 12, 23);
        Check(TaoDayLabel.Of(today, today, culture) == TaoText.Get("day_today") && TaoDayLabel.Of(today.AddDays(-1), today, culture) == TaoText.Get("day_yesterday"), "The last two days have words");
        Check(TaoDayLabel.Of(today.AddYears(-1), today, culture).Contains("2025", StringComparison.Ordinal), "Another year is said");

        var path = Path.Combine(Path.GetTempPath(), $"taos-details-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            const long start = 1_800_000_000_000;
            await store.SaveIncomingAsync(new TaoStoredMessage("in", "a", "incoming", "hello", start, 1, "received",
                Attachments: [new TaoMessageAttachmentPayload("document", "plan.pdf", "application/pdf", "")]));
            await store.SaveOutgoingAsync("waiting", "a", "not sent yet", start + 1, "{}");
            Check((await store.GetSharedFilesAsync("a")).Single() is { MessageId: "in", Name: "plan.pdf", Kind: TaoSharedKind.File }, "A chat's files are listed");
            Check((await store.GetSharedFilesAsync("b")).Count == 0, "Another chat has none of them");
            Check(await store.CountMessagesAsync() == 2, "Both messages are kept here");
            await store.ClearHistoryAsync();
            Check(await store.GetMessageAsync("a", "in") is null && await store.GetMessageAsync("a", "waiting") is not null, "The history goes, an unsent message stays");
            Check((await store.GetSharedFilesAsync("a")).Count == 0, "The files of the history go with it");
        }
        finally
        {
            Microsoft.Data.Sqlite.SqliteConnection.ClearAllPools();
            File.Delete(path);
        }
        Console.WriteLine("Fingerprints, server info, shared items, days and Clear Local History passed.");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
