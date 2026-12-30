using Microsoft.Data.Sqlite;
using TaoWindows;

internal static class TaoReadStateTests
{
    internal static async Task RunAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), $"tao-unread-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            await store.SaveIncomingAsync(new("one", "chat", "incoming", "one", 1000, 1, "received"));
            await store.SaveIncomingAsync(new("quiet", "chat", "incoming", "quiet", 1001, 2, "received"));
            await store.TrackUnreadAsync("quiet", true);
            await store.SaveIncomingAsync(new("thread", "chat", "incoming", "reply", 1002, 3, "received", ThreadRootMessageId: "one"));
            await store.SaveIncomingAsync(new("own", "chat", "outgoing", "own", 1003, 4, "sent"));
            await store.SaveIncomingAsync(new("legacy", "chat", "incoming", "unsequenced", 1004, null, "received"));
            Check(await store.GetUnreadAsync("chat") == (2, "one"), "Quiet, own and unsequenced messages never count unread; replies do");
            await store.ApplyReadPositionAsync("chat", 1);
            Check(await store.GetUnreadAsync("chat") == (1, "thread"), "Read on another device advances anchor");
            await store.ApplyReadPositionAsync("chat", 4);
            await store.ApplyReadPositionAsync("chat", 1);
            Check(await store.GetUnreadAsync("chat") == (0, null), "Position never moves backwards");
            await store.ApplyReadPositionAsync("chat", 4, unread: true);
            Check((await new TaoLocalStore(path).GetUnreadAsync("chat")).Count == 1, "Manual unread survives restart");
            await store.ApplyReadPositionAsync("chat", 4);
            Check((await store.GetUnreadAsync("chat")).Count == 0, "Reopening clears manual unread at same position");
            Check((await store.GetUnreadAsync("another")).Count == 0, "State belongs to its chat");
            var attachment = new TaoMessageAttachmentPayload("file", "draft.txt", "text/plain", "AQID");
            await store.SaveDraftAsync("chat", new("unsent", [attachment]));
            await store.SaveDraftAsync("another", new("other draft", []));
            var reopenedDraft = await new TaoLocalStore(path).GetDraftAsync("chat");
            Check(reopenedDraft.Text == "unsent" && reopenedDraft.Attachments.Single() == attachment, "Draft text and staged attachment survive restart without leaking to another chat");
            Check((await store.GetDraftAsync("another")).Text == "other draft", "Switching chats preserves independent draft");
            var firstAuthor = new TaoForwardedFrom("first-author", "First author");
            await store.SaveForwardAsync("copy", firstAuthor);
            await store.SaveForwardAsync("copy", new("forwarder", "Not the author"));
            Check(await new TaoLocalStore(path).GetForwardAsync("copy") == firstAuthor, "Forward retains the original author, even when forwarded again");
        }
        finally { SqliteConnection.ClearAllPools(); File.Delete(path); }
        Console.WriteLine("Unread counts, quiet/reply filtering, anchors, monotonic read positions and manual unread persistence passed.");
    }
    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
