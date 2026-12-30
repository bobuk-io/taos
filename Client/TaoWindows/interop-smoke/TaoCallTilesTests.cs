using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/** docs/client-ui.md §4.19 "Tiles" and docs/protocol.md "Messages in a call", "The call summary". */
internal static class TaoCallTilesTests
{
    internal static async Task RunAsync()
    {
        Tiles();
        Wire();
        Screen();
        await StoreAsync();
        Console.WriteLine("Call tiles, summaries and the call window's rules passed.");
    }

    private static TaoMessageAttachmentPayload File(string kind, string name) => new(kind, name, "application/octet-stream", new string('A', 4096));

    private static void Tiles()
    {
        var (tiles, hidden) = TaoCallTiles.Of("", [File("file", "a.pdf"), File("audio", "note.m4a"), File("image", "")]);
        Check(hidden == 0 && tiles.Select(tile => tile.Attachment).SequenceEqual([2, 1, 0]), "Photos, then the voice note, then files");
        Check(tiles[0].Label == TaoText.Get("notif_photo") && tiles[2].Detail == TaoText.Get("size_kilobytes", 3.0), "Names and sizes");

        (tiles, _) = TaoCallTiles.Of("# The **route**\n![map](https://a.example/m.png) [Site](https://b.example/x)\nSee https://c.example/y.\nmore", null);
        Check(tiles.Select(tile => tile.Kind).SequenceEqual([TaoCallTileKind.RemoteImage, TaoCallTileKind.Link, TaoCallTileKind.Link, TaoCallTileKind.Card]), "Picture, links, card");
        Check(tiles[1] is { Label: "Site", Detail: "b.example" } && tiles[2] is { Label: "c.example", Address: "https://c.example/y" }, "Link names");
        Check(tiles[3] is { Label: "The route", Detail: "Site" }, "The card's lines");

        Check(TaoCallTiles.Of("https://a.example/ [b](https://a.example/)", null).Tiles is [{ Kind: TaoCallTileKind.Link, Label: "b" }], "Only links: no card, and one address once");
        Check(TaoCallTiles.Of("![p](http://a.example/p.png)", null).Tiles is [{ Kind: TaoCallTileKind.Link }], "A plain http picture is a link");
        Check(TaoCallTiles.Of("  ", null).Tiles.Count == 0 && TaoCallTiles.Artifact("m", "c", "", null) is null, "Nothing to show");
        var many = string.Join(" ", Enumerable.Range(1, 9).Select(number => "https://a.example/" + number));
        Check(TaoCallTiles.Of(many, null) is { Tiles.Count: TaoCallTiles.PerMessage, Hidden: 3 }, "Six, the rest counted");
    }

    private static void Wire()
    {
        static JsonElement Json(string text) => JsonDocument.Parse(text).RootElement.Clone();
        var into = Json("""{"call_id":"c1"}""");
        Check(TaoInCall.CallId(into, null, null) == "c1" && TaoInCall.CallId(into, into, null) is null && TaoInCall.CallId(into, null, into) is null, "Never next to a line or a summary");
        Check(TaoInCall.CallId(Json("""{"call_id":3}"""), null, null) is null && TaoInCall.CallId(null, null, null) is null, "No call");
        Check(TaoCallSummary.Read(Json("\"x\"")) is null, "Not a summary");
        var summary = TaoCallSummary.Read(Json("""{"call_id":"c1","duration_ms":204000,"artifacts":["a","",7,"b"]}"""));
        Check(summary is { CallId: "c1", DurationMs: 204000 } && summary.Artifacts.SequenceEqual(["a", "b"]) && summary.Title == TaoText.Get("call_summary_length", "3:24"), "Read");
        var odd = TaoCallSummary.Read(Json("""{"duration_ms":"long","artifacts":{}}"""));
        Check(odd is { DurationMs: null, Artifacts.Count: 0 } && odd.Title == TaoText.Get("call_summary"), "Wrong fields cost only themselves");
        var long_ = TaoCallSummary.Read(Json(JsonSerializer.Serialize(new { artifacts = Enumerable.Range(0, 80).Select(number => "m" + number) })));
        Check(long_ is { Artifacts.Count: TaoCallSummary.ArtifactLimit }, "At most fifty");
    }

    private static void Screen()
    {
        Check(TaoCallScreen.MayHideControls(true, true, false, false), "Over a moving picture");
        Check(!TaoCallScreen.MayHideControls(true, true, true, false) && !TaoCallScreen.MayHideControls(true, true, false, true)
            && !TaoCallScreen.MayHideControls(true, false, false, false) && !TaoCallScreen.MayHideControls(false, true, false, false), "Otherwise they stay");
        Check(TaoCallScreen.Corner(10, 10, 100, 100) == (true, true) && TaoCallScreen.Corner(90, 60, 100, 100) == (false, false), "Corners");
    }

    private static async Task StoreAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), "taos-tiles-" + Guid.NewGuid().ToString("N") + ".db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            await store.SaveIncomingAsync(new TaoStoredMessage("a1", "bot", "incoming", "**Route** to the sea", 1_700_000_000_000, 1, "received", "a1", "t1"));
            await store.SaveIncomingAsync(new TaoStoredMessage("s1", "bot", "incoming", "We talked", 1_700_000_001_000, 2, "received", "s1", "t2"));
            await store.SaveCallSummaryAsync("s1", new TaoCallSummary("c1", 5000, ["gone", "a1"]));
            var page = await store.GetChatPageAsync("bot", 50);
            Check(page is not null && page.Summaries.Count == 1 && page.Summaries["s1"].Chips is [{ MessageId: "a1", Label: "Route to the sea" }], "Chips for what the chat still has");
        }
        finally
        {
            SqliteConnection.ClearAllPools();
            foreach (var file in new[] { path, path + "-wal", path + "-shm" }) if (System.IO.File.Exists(file)) System.IO.File.Delete(file);
        }
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
