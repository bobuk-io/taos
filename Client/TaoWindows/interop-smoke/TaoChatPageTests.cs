using TaoWindows;

/** Chats read in pages (docs/client.md "Windows"): the newest first, nothing while unchanged, a page grown to what is asked for. */
internal static class TaoChatPageTests
{
    internal static async Task RunAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), $"taos-pages-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            Check(await store.GetChatVersionAsync("a") == 0 && !await store.HasMessagesAsync("a"), "An empty chat has no version and no messages");
            const long start = 1_800_000_000_000;
            for (var index = 0; index < 30; index++)
                await store.SaveOutgoingAsync($"m{index:00}", "a", $"text {index}", start + index, "{}", $"c{index:00}", $"t{index:00}");
            await store.SaveOutgoingAsync("other", "b", "elsewhere", start, "{}");
            await store.SaveOutgoingAsync("reply", "a", "in the thread", start + 100, "{}", threadRootMessageId: "c03");
            await store.SaveReplyAsync("m29", new TaoReplyTo("c02", "a", "text 2"));
            await store.SaveForwardAsync("m28", new TaoForwardedFrom("someone", "Someone"));

            var page = await store.GetChatPageAsync("a", 10) ?? throw new InvalidOperationException("A first page is always read");
            Check(page.Messages.Select(message => message.MessageId).SequenceEqual(Enumerable.Range(20, 10).Select(index => $"m{index:00}")),
                "The newest top-level messages, oldest first; a thread reply is not one of them");
            Check(page.HasOlder, "Older messages are said to be there");
            Check(page.Quoted.Single().MessageId == "m02" && page.Replies["m29"].MessageId == "c02", "A quote's original comes with the page");
            Check(page.Forwards["m28"].DisplayName == "Someone", "Forwards come with the page");

            Check(await store.GetChatPageAsync("a", 10, known: page.Version) is null, "An unchanged chat is not read again");
            await store.SaveOutgoingAsync("other-2", "b", "elsewhere", start + 1, "{}");
            Check(await store.GetChatPageAsync("a", 10, known: page.Version) is null, "Another chat's message changes nothing here");
            await store.ApplyEditAsync("edit", "a", "m25", "outgoing", "edited");
            var edited = await store.GetChatPageAsync("a", 10, known: page.Version) ?? throw new InvalidOperationException("An edit is a change");
            Check(edited.Messages.Single(message => message.MessageId == "m25").Text == "edited", "The edit is on the page");

            var reached = await store.GetChatPageAsync("a", 10, reach: "t05") ?? throw new InvalidOperationException("A page is read");
            Check(reached.Messages.Any(message => message.MessageId == "m05"), "The page grows to the message asked for by any of its ids");
            var all = await store.GetChatPageAsync("a", 100) ?? throw new InvalidOperationException("A page is read");
            Check(all.Messages.Count == 30 && !all.HasOlder, "The whole chat has nothing older");

            // An unread message keeps its place; an unread reply stands at its thread's root and says so.
            Check(all.UnreadRootId is null && !all.UnreadIsReply, "Nothing incoming, nothing unread");
            await store.SaveIncomingAsync(new TaoStoredMessage("in-1", "a", "incoming", "answer", start + 200, 41, "received", ThreadRootMessageId: "m04"));
            var replied = await store.GetChatPageAsync("a", 10, toUnread: true) ?? throw new InvalidOperationException("A page is read");
            Check(replied.UnreadRootId == "m04" && replied.UnreadIsReply && replied.Messages.Any(message => message.MessageId == "m04"),
                "An unread reply is marked at its root, and the opening page reaches it");
            await store.ApplyReadPositionAsync("a", 41);
            await store.SaveIncomingAsync(new TaoStoredMessage("in-2", "a", "incoming", "news", start + 300, 42, "received"));
            var unread = await store.GetChatPageAsync("a", 10, toUnread: true) ?? throw new InvalidOperationException("A page is read");
            Check(unread.UnreadRootId == "in-2" && !unread.UnreadIsReply, "An unread message is marked at itself");

            var thread = await store.GetThreadPageAsync("a", "t03");
            Check(thread.Messages.Select(message => message.MessageId).SequenceEqual(["m03", "reply"]), "A thread is its root and its replies");
            Check((await store.GetThreadPageAsync("a", "gone")).Messages.Count == 0, "No root, no thread");
            Check((await store.GetMessageAsync("a", "c07"))?.MessageId == "m07" && await store.GetMessageAsync("b", "c07") is null, "A message is found in its own chat only");
        }
        finally
        {
            Microsoft.Data.Sqlite.SqliteConnection.ClearAllPools();
            File.Delete(path);
        }
        Console.WriteLine("Chats in pages: newest first, unchanged chats left alone, quotes, threads and reach passed.");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
