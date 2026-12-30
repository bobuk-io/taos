using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

internal static class TaoHistoryHydratorTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        // docs/protocol.md "Envelope v2" binds the id and time to the ciphertext, so the relabelled fixtures open
        // through the envelope as it was sealed.
        var sealedAs = new Dictionary<string, MessageEnvelope>();
        MessageEnvelope Envelope(string id, string kind, string text, long time, string? action = null)
        {
            var payload = JsonSerializer.Serialize(new { version = "v1", kind, text, client_message_id = id,
                target_client_message_id = "original", sync_recipient_account_id = own.AccountId, emoji = "❤", action });
            var encrypted = TaoSavedMessages.CreateEnvelope(identity, "skewed-sibling", payload);
            sealedAs[id] = JsonSerializer.Deserialize<MessageEnvelope>(encrypted)!;
            // Client-history metadata fixture: broker authentication is outside this local replay test.
            return sealedAs[id] with { MessageId = id, SentAt = time, ServerSequence = null };
        }
        var original = Envelope("original", "tao-silence-message", "old-caption", 3000);
        var edit = Envelope("edit", "tao-silence-edit", "replacement-caption", 2000);
        var reaction = Envelope("reaction", "tao-silence-reaction", "", 1000, "add");
        var other = Envelope("other", "tao-silence-message", "other message", 4000);
        var root = Path.Combine(Path.GetTempPath(), "tao-hydration-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            var store = new TaoLocalStore(Path.Combine(root, "history.db"));
            await store.InitializeAsync();
            async Task Apply(MessageEnvelope envelope, long? sequence)
            {
                var plaintext = TaoCore.DecryptText(identity, sealedAs[envelope.MessageId]);
                using var json = JsonDocument.Parse(plaintext);
                var p = json.RootElement;
                if (p.GetProperty("kind").GetString() != "tao-silence-message")
                    await TaoRetainedControlIngestion.ApplyAsync(store, envelope, plaintext, true, own.AccountId, new HashSet<string> { own.AccountId }, sequence);
                else await store.SaveIncomingAsync(new TaoStoredMessage(p.GetProperty("client_message_id").GetString()!, own.AccountId,
                    "outgoing", p.GetProperty("text").GetString()!, envelope.SentAt, sequence, "sent", TransportMessageId: envelope.MessageId));
            }
            Task<HistoryPage> Page(long cursor) => Task.FromResult(cursor == long.MaxValue
                ? new HistoryPage([other, reaction], true, new() { ["other"] = 4, ["reaction"] = 3 }, 3)
                : cursor == 3 ? new HistoryPage([original, edit], false, new() { ["original"] = 1, ["edit"] = 2 }, 1)
                : throw new InvalidOperationException("Invalid page cursor"));
            var order = new List<long?>();
            await TaoHistoryHydrator.ReplayAsync(Page, async (envelope, sequence) => { order.Add(sequence); await Apply(envelope, sequence); });
            Check(order.SequenceEqual(new long?[] { 1, 2, 3, 4 }), "Hydration must use acceptance sequence across clock-ordered pages");
            await TaoHistoryHydrator.ReplayAsync(Page, Apply);
            var message = (await store.GetMessagesAsync(own.AccountId)).Single(m => m.MessageId == "original");
            Check(message.Text == "replacement-caption" && message.Reactions!.Count == 1, "Repeated skewed Saved hydration lost edits/reactions");
            Check(TaoHistorySearch.Results(await store.GetHistorySearchMetadataAsync(own.AccountId), "old-caption").Count == 0, "Old caption remains searchable");

            // Live/out-of-order controls must survive before the target, even with a legacy processed-ID tombstone.
            store = new TaoLocalStore(Path.Combine(root, "pending.db")); await store.InitializeAsync();
            await using (var db = new SqliteConnection($"Data Source={Path.Combine(root, "pending.db")}"))
            {
                await db.OpenAsync(); await using var cmd = db.CreateCommand();
                cmd.CommandText = "INSERT INTO processed_message_controls VALUES ('edit'), ('reaction');"; await cmd.ExecuteNonQueryAsync();
            }
            await Apply(edit, 2); await Apply(reaction, 3);
            store = new TaoLocalStore(Path.Combine(root, "pending.db")); await store.InitializeAsync();
            await TaoHistoryHydrator.ReplayAsync(Page, Apply);
            message = (await store.GetMessagesAsync(own.AccountId)).Single(m => m.MessageId == "original");
            Check(message.Text == "replacement-caption" && message.Reactions!.Count == 1, "Pending controls were irreversibly discarded");
            // docs/protocol.md "The order of updates": a change made here is keyed by the time it carries, not by when the
            // broker stored anything; the newest local edit stands over an older replayed one.
            await store.ApplyEditAsync("local-edit-first", own.AccountId, "original", "outgoing", "first-local", sentAt: 9000);
            await store.ApplyEditAsync("local-edit-pending", own.AccountId, "original", "outgoing", "optimistic-local", sentAt: 9500);
            await TaoHistoryHydrator.ReplayAsync(Page, Apply);
            Check((await store.GetMessagesAsync(own.AccountId)).Single(m => m.MessageId == "original").Text == "optimistic-local", "Old accepted replay overwrote a newer local action");
            await Apply(Envelope("new-edit", "tao-silence-edit", "newest-caption", 10000), 5);
            await Apply(Envelope("remove", "tao-silence-reaction", "", 1500, "remove"), 6);
            await TaoHistoryHydrator.ReplayAsync(Page, Apply);
            message = (await store.GetMessagesAsync(own.AccountId)).Single(m => m.MessageId == "original");
            Check(message.Text == "newest-caption" && message.Reactions!.Count == 0, "Older replay resurrected text/reaction over current state/tombstone");
            // Original seq1/time3000, edit seq2/time2000, reaction seq3/time1000 on one page too.
            await TaoHistoryHydrator.ReplayAsync(_ => Task.FromResult(new HistoryPage([original, edit, reaction], false,
                new() { ["original"] = 1, ["edit"] = 2, ["reaction"] = 3 }, 1)), Apply);
            Check((await store.GetMessagesAsync(own.AccountId)).Single(m => m.MessageId == "original").Text == "newest-caption", "Single-page skew replay regressed current edit");
            store = new TaoLocalStore(Path.Combine(root, "fresh-single-page.db")); await store.InitializeAsync();
            Task<HistoryPage> SinglePage(long _) => Task.FromResult(new HistoryPage([original, edit, reaction], false,
                new() { ["original"] = 1, ["edit"] = 2, ["reaction"] = 3 }, 1));
            await TaoHistoryHydrator.ReplayAsync(SinglePage, Apply);
            await TaoHistoryHydrator.ReplayAsync(SinglePage, Apply);
            message = (await store.GetMessagesAsync(own.AccountId)).Single();
            Check(message.Text == "replacement-caption" && message.Reactions!.Count == 1, "Fresh repeated single-page seq1/time3000 seq2/time2000 seq3/time1000 hydration lost controls");
        }
        finally { SqliteConnection.ClearAllPools(); Directory.Delete(root, true); }
        Console.WriteLine("Causal multi-page Saved hydration, pending controls and replay tombstones tests passed.");
    }
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
