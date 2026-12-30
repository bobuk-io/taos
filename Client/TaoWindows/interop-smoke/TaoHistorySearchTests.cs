using TaoWindows;

internal static class TaoHistorySearchTests
{
    internal static async Task RunAsync()
    {
        var first = new TaoStoredMessage("first", "saved", "outgoing", "КИЇВ résumé", 1_782_730_113, 1, "sent");
        var second = first with { MessageId = "second", ContactId = "other", SentAt = 1_782_730_113_123, ServerSequence = 2 };
        var pending = second with { MessageId = "pending", ServerSequence = null, SentAt = 1_782_730_114_123 };
        var messages = new[] { pending, second, first };
        Check(TaoHistorySearch.Results(messages, " \n ").Count == 0, "Empty queries must not dump history");
        Check(TaoHistorySearch.Results(messages, "київ").Select(message => message.MessageId)
            .SequenceEqual(new[] { "pending", "second", "first" }), "Search must reuse normalized causal ordering");
        Check(TaoHistorySearch.Results(messages, " RESUME ", "saved").Single().MessageId == "first", "Unicode matching and chat scope");
        var attachment = new TaoMessageAttachmentPayload("audio", "Voice.m4a", "audio/mp4", "not-base64-do-not-read", Description: "Зустріч завтра");
        var file = first with { Text = "caption", Attachments = [attachment] };
        Check(TaoHistorySearch.Results([file], "voice.m4a").Count == 1, "Filename search without decoding bytes");
        Check(TaoHistorySearch.Results([file], "зустріч").Count == 1, "Transcript search without decoding bytes");
        Check(TaoHistorySearch.Results([file], "not-base64").Count == 0, "Attachment bytes never enter search text");
        Check(TaoHistorySearch.Results([file with { Text = "edited" }], "caption").Count == 0, "Edits replace old matches");
        var path = Path.Combine(Path.GetTempPath(), $"taos-search-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            await store.SaveOutgoingAsync("metadata", "saved", "caption", first.SentAt, "not-a-searchable-envelope",
                threadRootMessageId: "root", attachments: [attachment]);
            var metadata = (await store.GetHistorySearchMetadataAsync("saved")).Single();
            Check(metadata.Attachments!.Single().Data == "", "Search snapshot excludes attachment bodies");
            Check(metadata.ThreadRootMessageId == "root", "Thread navigation target survives metadata projection");
            Check(TaoHistorySearch.Results([metadata], "зустріч").Count == 1, "Stored transcript metadata is searchable");
            await store.ApplyEditAsync("edit-envelope", "saved", "metadata", "outgoing", "replacement-current");
            var current = await store.GetHistorySearchMetadataAsync("saved");
            Check(TaoHistorySearch.RetainedMatch(current, "metadata", "caption", "saved") is null, "Stale pre-edit dialog match is rejected");
            Check(TaoHistorySearch.RetainedMatch(current, "metadata", "replacement-current", "saved") is not null, "Replacement edit is revalidated from current provider state");
            Check(TaoHistorySearch.RetainedMatch([], "metadata", "replacement-current", "saved") is null, "Deleted result is rejected before navigation");
            Check((await store.GetMessagesAsync("saved")).Single().Attachments!.Single().Data == attachment.Data,
                "Search must not alter stored attachment bodies");
        }
        finally
        {
            Microsoft.Data.Sqlite.SqliteConnection.ClearAllPools();
            File.Delete(path);
        }
        Console.WriteLine("Local history search tests passed.");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
