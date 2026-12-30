using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/// <summary>
/// docs/protocol.md "Replies" and docs/client.md "Replies": reply_to parsing & clipping,
/// snapshot construction, Quick reply default ordering, quote resolution (live edit, deleted,
/// self/other-chat/thread boundaries), group bot addressing, and sealed local store persistence.
/// </summary>
internal static class TaoReplyTests
{
    internal static async Task RunAsync()
    {
        // Clip & lenient parsing
        var longText = new string('a', 220);
        var clipped = TaoReplies.Clip(longText);
        Check(clipped.Length == 200 && clipped.EndsWith("...", StringComparison.Ordinal), "Clip truncates to 197 + '...'");
        using (var doc = JsonDocument.Parse(JsonSerializer.Serialize(new { message_id = "m1", author_account_id = "alice", text = "  hi\n  there  ", media = "image" })))
        {
            var parsed = TaoReplyTo.Read(doc.RootElement);
            Check(parsed == new TaoReplyTo("m1", "alice", "hi there", "image"), "Valid reply_to compacts text and keeps media");
        }
        using (var doc = JsonDocument.Parse("""{"message_id":"m1","author_account_id":"alice","media":"hologram"}"""))
            Check(TaoReplyTo.Read(doc.RootElement) == new TaoReplyTo("m1", "alice", null, null), "Unknown media kind is dropped");
        using (var doc = JsonDocument.Parse("""{"message_id":"m1"}"""))
            Check(TaoReplyTo.Read(doc.RootElement) is null, "Missing author_account_id drops reply_to");

        // Snapshot construction
        var locMsg = new TaoStoredMessage("m-loc", "peer", "incoming", "", 1000, 1, "received",
            Location: new TaoLocation(50.0, 30.0, Title: "Kyiv"));
        var locSnap = TaoReplies.Snapshot(locMsg, "peer");
        Check(locSnap.Media == "location" && locSnap.Text == "Kyiv", "Location snapshot uses title and location media");

        var videoMsg = new TaoStoredMessage("m-vid", "peer", "incoming", "", 1000, 2, "received",
            Attachments: [new TaoMessageAttachmentPayload("file", "clip.mp4", "video/mp4", "")]);
        Check(TaoReplies.Snapshot(videoMsg, "peer").Media == "video", "video/* file attachment maps to video media");

        // Quick reply defaults
        Check(TaoReplies.DefaultReply("person", canThread: true, TaoQuickReply.Auto) == TaoReplyMode.Quote, "Auto defaults to Quote for people");
        Check(TaoReplies.DefaultReply("bot", canThread: true, TaoQuickReply.Auto) == TaoReplyMode.Thread, "Auto defaults to Thread for bots");
        Check(TaoReplies.DefaultReply("person", canThread: true, TaoQuickReply.Thread) == TaoReplyMode.Thread, "Thread setting forces Thread");
        Check(TaoReplies.DefaultReply("bot", canThread: true, TaoQuickReply.Chat) == TaoReplyMode.Quote, "Chat setting forces Quote even for bots");
        Check(TaoReplies.DefaultReply("bot", canThread: false, TaoQuickReply.Thread) == TaoReplyMode.Quote, "Cannot thread falls back to Quote");

        // Group bot addressing on quote reply
        Check(TaoReplies.GroupReplyMentions(["alice"], new TaoReplyTo("m1", "bot-1", "hi"), "bot-1").Contains("bot-1"),
            "Quoting the group's bot adds bot to mentions");
        Check(!TaoReplies.GroupReplyMentions(["alice"], new TaoReplyTo("m1", "bob", "hi"), "bot-1").Contains("bot-1"),
            "Quoting a person does not add bot");

        // Quote resolution: live edit beats snapshot, deleted shows deleted, self & cross-chat & cross-thread dropped
        var original = new TaoStoredMessage("orig-1", "peer", "incoming", "Updated text", 1000, 1, "received", "orig-1");
        var reply = new TaoStoredMessage("rep-1", "peer", "outgoing", "Yes", 2000, 2, "sent", "rep-1");
        var chat = new List<TaoStoredMessage> { original, reply };

        var liveQuote = TaoReplies.ResolveQuote(reply, new TaoReplyTo("orig-1", "peer", "Old text"), chat, "me", _ => false, _ => false);
        Check(liveQuote is not null && TaoReplies.QuoteLine(liveQuote) == "Updated text", "Live original text overrides snapshot");

        var deletedQuote = TaoReplies.ResolveQuote(reply, new TaoReplyTo("gone-1", "peer", "Secret"), chat, "me", id => id == "gone-1", _ => false);
        Check(deletedQuote is { Deleted: true } && TaoReplies.QuoteLine(deletedQuote) == TaoText.Get("reply_deleted"), "Deleted original shows deleted label");

        Check(TaoReplies.ResolveQuote(reply, new TaoReplyTo("rep-1", "me", "Self"), chat, "me", _ => false, _ => false) is null, "Self-quote is ignored");
        Check(TaoReplies.ResolveQuote(reply, new TaoReplyTo("other-1", "stranger", "Leak"), chat, "me", _ => false, id => id == "other-1") is null, "Cross-chat quote is ignored");

        var root = new TaoStoredMessage("root-1", "peer", "incoming", "Root", 1000, 1, "received", "root-1");
        var outside = new TaoStoredMessage("out-1", "peer", "incoming", "Outside", 1100, 2, "received", "out-1");
        var threadReply = new TaoStoredMessage("tr-1", "peer", "outgoing", "In thread", 1200, 3, "sent", "tr-1", ThreadRootMessageId: "root-1");
        var threadChat = new List<TaoStoredMessage> { root, outside, threadReply };
        Check(TaoReplies.ResolveQuote(threadReply, new TaoReplyTo("root-1", "peer", "Root"), threadChat, "me", _ => false, _ => false) is not null, "Thread reply can quote its root");
        Check(TaoReplies.ResolveQuote(threadReply, new TaoReplyTo("out-1", "peer", "Outside"), threadChat, "me", _ => false, _ => false) is null, "Thread reply cannot quote outside thread");

        // Sealed local store persistence + cross-chat detection
        var path = Path.Combine(Path.GetTempPath(), $"tao-replies-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            await store.SaveIncomingAsync(original);
            await store.SaveOutgoingAsync("rep-1", "peer", "Yes", 2000, "{}", "rep-1");
            await store.SaveIncomingAsync(new TaoStoredMessage("other-msg", "other-peer", "incoming", "Other", 1000, 1, "received", "other-msg"));
            var savedReply = new TaoReplyTo("orig-1", "peer", "Old text", "image");
            await store.SaveReplyAsync("rep-1", savedReply);

            var reopened = new TaoLocalStore(path);
            var loaded = await reopened.GetReplyAsync("rep-1");
            Check(loaded == savedReply, "ReplyTo survives sealed local store round-trip");
            var byChat = await reopened.GetRepliesAsync("peer");
            Check(byChat.Count == 1 && byChat["rep-1"] == savedReply, "GetRepliesAsync returns replies for chat");
            Check(await reopened.IsMessageInOtherChatAsync("peer", "other-msg"), "Detects message in another chat");
            Check(!await reopened.IsMessageInOtherChatAsync("peer", "orig-1"), "Does not flag message in same chat");
        }
        finally
        {
            SqliteConnection.ClearAllPools();
            foreach (var suffix in new[] { "", "-shm", "-wal" })
            {
                if (File.Exists(path + suffix)) File.Delete(path + suffix);
            }
        }
        Console.WriteLine("Quote replies (reply_to, snapshots, Quick reply, thread/chat bounds, group bot, sealed store) passed.");
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Replies: " + message); }
}
