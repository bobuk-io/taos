using Microsoft.Data.Sqlite;
using TaoWindows;

internal static class TaoChatListTests
{
    internal static async Task RunAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), "tao-chat-list-" + Guid.NewGuid().ToString("N") + ".db");
        try
        {
            var store = new TaoLocalStore(path); await store.InitializeAsync();
            var peer = TaoTestIdentity.Contact("chat-list-peer", "Peer");
            await store.ReplaceRosterAsync([peer], []);
            await store.SaveIncomingAsync(new("first", peer.AccountId, "incoming", "first message", 1000, 1, "received", "client-first", "transport-first"));
            await store.SaveIncomingAsync(new("latest", peer.AccountId, "incoming", "latest message", 2000, 2, "received"));
            await store.SetChatPinnedAsync(peer.AccountId, true);
            await store.SetChatPinnedAsync("other", true);
            Check((await new TaoLocalStore(path).GetPinnedChatsAsync()).SetEquals([peer.AccountId, "other"]), "Chat pin survives restart independently of message pins");
            Check((await store.GetChatPreviewsAsync())[peer.AccountId].Text == "latest message", "Sidebar preview follows latest message");
            Check(await store.IsMessageKnownAsync(peer.AccountId, "client-first", "new-transport"), "A second copy's stable id is already delivered");
            Check(await store.IsMessageKnownAsync(peer.AccountId, "legacy-id", "transport-first"), "A retried transport is already delivered");
            await store.ApplyDeletionAsync(peer.AccountId, ["latest"]);
            Check(await store.IsMessageKnownAsync(peer.AccountId, "latest", "replay"), "Deleted replays never notify again");
            Check((await store.GetChatPreviewsAsync())[peer.AccountId].Text == "first message", "Deleting the latest message refreshes the sidebar preview");
            await store.SaveDraftAsync(peer.AccountId, new("draft", []));
            await store.SaveThreadDraftAsync(peer.AccountId, "first", "thread draft");
            await store.SaveThreadDraftAsync(peer.AccountId, "second", "typed, then sent");
            await store.SaveThreadDraftAsync(peer.AccountId, "second", "");
            store = new TaoLocalStore(path);
            Check(await store.GetThreadDraftAsync(peer.AccountId, "first") == "thread draft" && await store.GetThreadDraftAsync(peer.AccountId, "second") == ""
                && await store.GetThreadDraftAsync("other", "first") == "", "A thread's draft survives a restart; a sent one is gone");
            await store.SaveForwardAsync("first", new("source", "Source"));
            await store.ReplaceRosterAsync([], [peer.AccountId]);
            Check((await store.GetContactsAsync()).Count == 0 && (await store.GetMessagesAsync(peer.AccountId)).Count == 0, "Server roster removal purges local chat");
            Check((await store.GetDraftAsync(peer.AccountId)).Text == "" && await store.GetForwardAsync("first") is null, "Removed chat leaves no draft or forwarded metadata");
            Check(await store.GetThreadDraftAsync(peer.AccountId, "first") == "", "Removed chat leaves no thread draft");
            Check((await store.GetPinnedChatsAsync()).SetEquals(["other"]), "Removal clears only this chat's pin");
        }
        finally { SqliteConnection.ClearAllPools(); File.Delete(path); }
        Console.WriteLine("Chat pins, sidebar previews, replay-notification suppression and account-scoped contact removal passed.");
    }
    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
