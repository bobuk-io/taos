using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/// <summary>
/// docs/protocol.md "The order of updates" on Windows: the shared vectors (vectors/update_order_vectors.json, a copy of
/// Bot/tests/update_order_vectors.json — the build host gets only Client/TaoWindows and Client/tao-core) run through the local
/// store as the app applies them (edits, reactions, streams), a local change keyed by its own time, and a store kept before
/// the keys migrated.
/// </summary>
internal static class TaoUpdateOrderTests
{
    internal static async Task RunAsync()
    {
        using var stream = typeof(TaoUpdateOrderTests).Assembly.GetManifestResourceStream("update_order_vectors.json")
            ?? throw new InvalidOperationException("update_order_vectors.json is not embedded");
        using var vectors = JsonDocument.Parse(stream);
        var root = Path.Combine(Path.GetTempPath(), "tao-update-order-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            var store = new TaoLocalStore(Path.Combine(root, "vectors.db"));
            await store.InitializeAsync();
            var counts = (Edits: 0, Reactions: 0, Streams: 0);
            var index = 0;
            foreach (var item in vectors.RootElement.GetProperty("edits").EnumerateArray())
            {
                var chat = $"edits-{index}"; var prefix = $"c{index++:D2}-";
                await store.SaveIncomingAsync(new TaoStoredMessage(prefix + "m", chat, "incoming", "original", 500, 1, "received"));
                foreach (var update in item.GetProperty("updates").EnumerateArray())
                    await store.ApplyEditAsync(prefix + update.GetProperty("message_id").GetString(), chat, prefix + "m", "incoming",
                        update.GetProperty("text").GetString()!, sentAt: update.GetProperty("sent_at").GetInt64(), orderAt: Long(update, "edited_at"));
                var message = (await store.GetMessagesAsync(chat)).Single();
                Check(message.Text == item.GetProperty("text").GetString() && message.IsEdited == item.GetProperty("edited").GetBoolean(),
                    $"edits: {item.GetProperty("name").GetString()} ({message.Text})");
                counts.Edits++;
            }
            foreach (var item in vectors.RootElement.GetProperty("reactions").EnumerateArray())
            {
                var chat = $"reactions-{index}"; var prefix = $"c{index++:D2}-";
                await store.SaveIncomingAsync(new TaoStoredMessage(prefix + "m", chat, "incoming", "original", 500, 1, "received"));
                foreach (var update in item.GetProperty("updates").EnumerateArray())
                    await store.ApplyReactionAsync(prefix + update.GetProperty("message_id").GetString(), chat, prefix + "m",
                        update.GetProperty("reactor").GetString()!, update.GetProperty("emoji").GetString()!, update.GetProperty("action").GetString() == "add",
                        sentAt: update.GetProperty("sent_at").GetInt64(), orderAt: Long(update, "reacted_at"));
                var message = (await store.GetMessagesAsync(chat)).Single();
                var expected = item.GetProperty("reactions").EnumerateObject()
                    .SelectMany(emoji => emoji.Value.EnumerateArray().Select(reactor => $"{emoji.Name}:{reactor.GetString()}")).Order(StringComparer.Ordinal);
                var actual = (message.Reactions ?? []).Select(reaction => $"{reaction.Emoji}:{reaction.ReactorAccountId}").Order(StringComparer.Ordinal);
                Check(actual.SequenceEqual(expected), $"reactions: {item.GetProperty("name").GetString()}");
                counts.Reactions++;
            }
            foreach (var item in vectors.RootElement.GetProperty("streams").EnumerateArray())
            {
                var chat = $"streams-{index}"; var prefix = $"c{index++:D2}-";
                await store.SaveIncomingAsync(new TaoStoredMessage(prefix + "m", chat, "incoming", "", 500, 1, "received"));
                foreach (var update in item.GetProperty("updates").EnumerateArray())
                {
                    var done = update.GetProperty("state").GetString() == "done";
                    var text = done ? (update.TryGetProperty("text", out var whole) ? whole.GetString() : null) : update.GetProperty("delta").GetString();
                    await store.ApplyStreamUpdateAsync(prefix + update.GetProperty("message_id").GetString(), prefix + "m", chat, "incoming",
                        done ? "done" : "append", text, 1000, 2, done ? null : Long(update, "seq"));
                }
                var message = (await store.GetMessagesAsync(chat)).Single();
                Check(message.Text == item.GetProperty("text").GetString() && await store.IsStreamDoneAsync(prefix + "m") == !item.GetProperty("streaming").GetBoolean(),
                    $"streams: {item.GetProperty("name").GetString()} ({message.Text})");
                counts.Streams++;
            }

            // The seq a payload carries, as the app reads it: a whole number from 1, anything else none.
            Check(TaoUpdateOrder.Seq("""{"seq":3}""") == 3 && TaoUpdateOrder.Seq("""{"seq":0}""") is null && TaoUpdateOrder.Seq("""{"seq":1.5}""") is null
                && TaoUpdateOrder.Seq("""{"seq":"2"}""") is null && TaoUpdateOrder.Number("""{"edited_at":1790000000000}""", "edited_at") == 1_790_000_000_000,
                "payload numbers");
            Check(TaoUpdateOrder.CompareIds("b", "a") > 0 && TaoUpdateOrder.CompareIds("", "a") < 0 && TaoUpdateOrder.CompareIds("é", "z") > 0, "ids compare byte for byte");

            // A change made here is keyed by the time its payload carries, before any copy of it: its echo is not older, a
            // copy older than it delivered late is.
            await store.SaveOutgoingAsync("own", "local-chat", "first", 1_790_000_000_000, "{}");
            await store.ApplyEditAsync("local-edit-1", "local-chat", "own", "outgoing", "mine", sentAt: 1_790_000_002_000, orderAt: 1_790_000_002_000);
            await store.ApplyEditAsync("older-copy", "local-chat", "own", "outgoing", "older", sentAt: 1_790_000_009_000, orderAt: 1_790_000_001_000);
            Check((await store.GetMessagesAsync("local-chat")).Single().Text == "mine", "a late older edit does not undo the one made here");
            await store.ApplyEditAsync("echo", "local-chat", "own", "outgoing", "mine", sentAt: 1_790_000_003_000, orderAt: 1_790_000_002_000);
            await store.ApplyReactionAsync("local-reaction-1", "local-chat", "own", "me", "👍", true, sentAt: 1_790_000_004_000, orderAt: 1_790_000_004_000);
            await store.ApplyReactionAsync("late-remove", "local-chat", "own", "me", "👍", false, sentAt: 1_790_000_005_000, orderAt: 1_790_000_003_000);
            var own = (await store.GetMessagesAsync("local-chat")).Single();
            Check(own.Text == "mine" && own.Reactions?.Count == 1, "the own reaction stands over an older remove");

            await RunMigrationAsync(root);
            Console.WriteLine($"Update order: {counts.Edits} edit, {counts.Reactions} reaction and {counts.Streams} stream vectors through the store, local keys and the store migration passed.");
        }
        finally { SqliteConnection.ClearAllPools(); Directory.Delete(root, true); }
    }

    /** A store from before the keys: its controls keep their order by time and id, the new columns and the stream table come. */
    private static async Task RunMigrationAsync(string root)
    {
        var path = Path.Combine(root, "old.db");
        var store = new TaoLocalStore(path);
        await store.InitializeAsync();
        await store.SaveIncomingAsync(new TaoStoredMessage("m", "peer", "incoming", "original", 500, 1, "received"));
        await store.ApplyEditAsync("edit-b", "peer", "m", "incoming", "from b", sentAt: 2000, orderAt: 9000);
        await store.ApplyEditAsync("edit-a", "peer", "m", "incoming", "from a", sentAt: 3000, orderAt: 1000);
        await store.ApplyReactionAsync("reaction-1", "peer", "m", "peer", "👍", true, sentAt: 4000);
        await store.SaveIncomingAsync(new TaoStoredMessage("s", "peer", "incoming", "", 600, 2, "received"));
        await store.ApplyStreamUpdateAsync("delta-1", "s", "peer", "incoming", "append", "Hel", 600, 3, 1);
        SqliteConnection.ClearAllPools();
        await using (var db = new SqliteConnection($"Data Source={path}"))
        {
            // The schema an older build left: no keys, no stream progress.
            await db.OpenAsync();
            await using var drop = db.CreateCommand();
            drop.CommandText = """
                ALTER TABLE retained_message_controls DROP COLUMN order_at;
                ALTER TABLE retained_message_controls DROP COLUMN order_id;
                DROP TABLE stream_order;
                """;
            await drop.ExecuteNonQueryAsync();
        }
        SqliteConnection.ClearAllPools();
        store = new TaoLocalStore(path);
        await store.InitializeAsync();
        await using (var db = new SqliteConnection($"Data Source={path}"))
        {
            await db.OpenAsync();
            await using var columns = db.CreateCommand();
            columns.CommandText = "SELECT count(*) FROM pragma_table_info('retained_message_controls') WHERE name IN ('order_at', 'order_id');";
            Check(Convert.ToInt64(await columns.ExecuteScalarAsync()) == 2, "the keys' columns are added");
            columns.CommandText = "SELECT count(*) FROM retained_message_controls WHERE order_at IS NULL;";
            Check(Convert.ToInt64(await columns.ExecuteScalarAsync()) >= 3, "rows kept before the keys have none");
        }
        // Kept rows go by their envelope's time now: edit-a (3000) over edit-b (2000), whatever edited_at they had; a new edit
        // older than a kept one changes nothing.
        await store.ApplyEditAsync("edit-c", "peer", "m", "incoming", "from c", sentAt: 2500, orderAt: 2500);
        var message = (await store.GetMessagesAsync("peer")).Single(item => item.MessageId == "m");
        Check(message.Text == "from a" && message.Reactions?.Count == 1, $"kept controls replay by their time ({message.Text})");
        await store.ApplyEditAsync("edit-d", "peer", "m", "incoming", "from d", sentAt: 2500, orderAt: 5000);
        Check((await store.GetMessagesAsync("peer")).Single(item => item.MessageId == "m").Text == "from d", "a newer one applies");
        // A stream begun before: no progress was kept, so its next numbered delta waits for a 1 that already came — and done,
        // whose text is the whole answer, finishes it; nothing applies after.
        await store.ApplyStreamUpdateAsync("delta-2", "s", "peer", "incoming", "append", "lo", 600, 4, 2);
        Check((await store.GetMessagesAsync("peer")).Single(item => item.MessageId == "s").Text == "Hel", "a numbered delta after the migration waits");
        await store.ApplyStreamUpdateAsync("done", "s", "peer", "incoming", "done", "Hello", 600, 5);
        await store.ApplyStreamUpdateAsync("late", "s", "peer", "incoming", "append", "!", 600, 6);
        Check((await store.GetMessagesAsync("peer")).Single(item => item.MessageId == "s").Text == "Hello" && await store.IsStreamDoneAsync("s"),
            "a stream from before the migration finishes, and nothing applies after done");
    }

    private static long? Long(JsonElement element, string field) =>
        element.TryGetProperty(field, out var value) && value.ValueKind == JsonValueKind.Number ? value.GetInt64() : null;

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Update order: " + message); }
}
