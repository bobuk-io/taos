using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/// <summary>
/// docs/protocol.md "The chat's revision in a payload" on Windows: the shared `chat_revision` vectors
/// (group_vectors.json) through tao-core's C ABI as the app calls it, the field written and read, what each verdict does to a
/// copy, the held copies judged again and dropped after a week, the lines a chat draws, and the hold kept sealed in the store.
/// </summary>
internal static class TaoChatRevisionTests
{
    internal static async Task RunAsync()
    {
        var cases = RunVectors();
        RunField();
        RunJudge();
        RunRecheckAndLines();
        await RunStoreAsync();
        Console.WriteLine($"Chat revision: {cases} shared verdict vectors, the field, the verdicts' effects, holding, release, expiry, lines and the sealed hold passed.");
    }

    private static int RunVectors()
    {
        using var stream = typeof(TaoChatRevisionTests).Assembly.GetManifestResourceStream("group_vectors.json")
            ?? throw new InvalidOperationException("group_vectors.json is not embedded");
        using var vectors = JsonDocument.Parse(stream);
        var count = 0;
        foreach (var chain in vectors.RootElement.GetProperty("chat_revision").EnumerateArray())
        {
            var revisions = chain.GetProperty("revisions").EnumerateArray().Select(TaoGroups.ReadRevision).ToList();
            var leaves = chain.GetProperty("leaves").EnumerateArray().Select(TaoGroups.ReadLeave).ToList();
            foreach (var item in chain.GetProperty("cases").EnumerateArray())
            {
                TaoChatRevision? named = item.GetProperty("chat_revision").ValueKind == JsonValueKind.Null ? null
                    : new(item.GetProperty("chat_revision").GetProperty("revision").GetInt64(), item.GetProperty("chat_revision").GetProperty("hash").GetString()!);
                // As the app reads it: the field inside a payload.
                var payload = TaoChatRevisions.Stamped("""{"version":"v1","kind":"tao-silence-message"}""", named);
                var read = TaoChatRevisions.Read(payload);
                Check(read == named, $"{item.GetProperty("name").GetString()}: the field reads back as written");
                var verdict = TaoChatRevisions.Verdict(item.GetProperty("author_account_id").GetString()!, read, revisions, leaves,
                    item.GetProperty("sent_at").GetInt64(), item.GetProperty("required_from").GetInt64());
                Check(verdict == item.GetProperty("verdict").GetString(),
                    $"{chain.GetProperty("name").GetString()}: {item.GetProperty("name").GetString()}: {verdict} instead of {item.GetProperty("verdict").GetString()}");
                count++;
            }
        }
        // The applied revision of a chain, through the helpers the app uses for a group and for We.
        var first = vectors.RootElement.GetProperty("chat_revision")[0];
        var chainRevisions = first.GetProperty("revisions").EnumerateArray().Select(TaoGroups.ReadRevision).ToList();
        var applied = chainRevisions.MaxBy(record => record.Document.Revision)!;
        var group = new TaoStoredGroup(applied.Document.GroupId, applied.Document, [], chainRevisions,
            first.GetProperty("leaves").EnumerateArray().Select(TaoGroups.ReadLeave).ToList(), [], [], [], true);
        Check(TaoChatRevisions.Verdict(group, applied.Document.AdminAccountId, TaoChatRevisions.Of(applied.Document), 1_794_000_500_000) == TaoChatRevisions.Accept,
            "the admin naming the applied revision, through the group helper");
        Check(TaoChatRevisions.Of(applied.Document)!.Hash == TaoGroups.Hash(applied.Document) && TaoChatRevisions.Of(null) is null, "what a payload names");
        Check(TaoChatRevisions.WeVerdict([], null, "anyone", null, TaoChatRevisions.RequiredFromMs + 1) == TaoChatRevisions.Legacy,
            "We before its first signed list: the broker's word");
        Check(TaoChatRevisions.WeVerdict([], null, "anyone", TaoChatRevisions.Of(applied.Document), 1) == TaoChatRevisions.Hold, "a list this PC has not seen waits");
        Check(TaoChatRevisions.Verdict(group, applied.Document.AdminAccountId, null, TaoChatRevisions.RequiredFromMs) == TaoChatRevisions.Outdated
            && TaoChatRevisions.Verdict(group, applied.Document.AdminAccountId, null, TaoChatRevisions.RequiredFromMs - 1) == TaoChatRevisions.Legacy,
            "no field: the old rule until 2026-12-28, then outdated (the core's default date)");
        return count;
    }

    private static void RunField()
    {
        var revision = new TaoChatRevision(7, new string('a', 64));
        var stamped = TaoChatRevisions.Stamped("""{"version":"v1","kind":"tao-silence-reaction","chat":"we","chat_revision":{"revision":1,"hash":"x"}}""", revision);
        using (var json = JsonDocument.Parse(stamped))
        {
            var field = json.RootElement.GetProperty("chat_revision");
            Check(field.GetProperty("revision").GetInt64() == 7 && field.GetProperty("hash").GetString() == revision.Hash
                && json.RootElement.GetProperty("chat").GetString() == "we", "a payload is stamped again with the revision sealed under now");
        }
        Check(!TaoChatRevisions.Stamped(stamped, null).Contains("chat_revision"), "We before its first signed list names none");
        Check(TaoChatRevisions.Read("""{"kind":"tao-silence-message"}""") is null && TaoChatRevisions.Read("""{"chat_revision":null}""") is null, "an absent field is none");
        Check(TaoChatRevisions.Read("""{"chat_revision":"7"}""") == new TaoChatRevision(0, "")
            && TaoChatRevisions.Read("""{"chat_revision":{"revision":2.5,"hash":7}}""") == new TaoChatRevision(0, ""), "a malformed field is a mismatch");
        Check(TaoChatRevisions.Verdict("a", new(0, ""), [], [], 1) == TaoChatRevisions.Hold, "nothing held: a named list waits");
        var plan = TaoChatRevisions.Stamp(new TaoGroupPending("grp_x", """{"kind":"tao-silence-message"}""", """{"kind":"tao-silence-message","history":[]}""", true, [], [], true), revision);
        Check(plan.Payload.Contains("\"revision\":7") && plan.BotPayload!.Contains("\"revision\":7") && plan.BotPayload.Contains("history"),
            "a group send's people and bot payloads both name the revision");
        var wePlan = TaoChatRevisions.Stamp(new TaoWePending("""{"kind":"tao-silence-edit","chat":"we"}""", [], [], false), revision);
        Check(wePlan.Payload.Contains("\"revision\":7"), "a We send names its signed list");
    }

    private static MessageEnvelope Envelope(string id, string sender, long sentAt = 1_794_000_000_000) =>
        new(id, sender, "pc", "me", sentAt, "", "", "", null, ChatId: "grp_x");

    private const string Message = """{"version":"v1","kind":"tao-silence-message","client_message_id":"c1","text":"hi"}""";
    private const string Reaction = """{"version":"v1","kind":"tao-silence-reaction","target_client_message_id":"c1","emoji":"x","action":"add"}""";

    private static void RunJudge()
    {
        var hold = TaoSharedHold.Empty;
        var calls = 0;
        bool Old(bool value) { calls++; return value; }
        var judged = TaoChatRevisions.Judge(hold, "grp_x", TaoChatRevisions.Accept, () => Old(true), Envelope("e1", "anna"), Message, 10, 5);
        Check(judged.Admit && !judged.MembersDue && judged.Hold.SameAs(hold), "accept goes on");
        judged = TaoChatRevisions.Judge(hold, "grp_x", TaoChatRevisions.Accept, () => Old(false), Envelope("e1", "anna"), Message, 10, 5);
        Check(judged.Admit && judged.MembersDue, "an accept the old rule would refuse reads the members again");
        judged = TaoChatRevisions.Judge(hold, "grp_x", TaoChatRevisions.Legacy, () => Old(false), Envelope("e1", "anna"), Message, 10, 5);
        Check(!judged.Admit && judged.MembersDue, "legacy goes by the old rule");
        judged = TaoChatRevisions.Judge(hold, "grp_x", TaoChatRevisions.Legacy, () => Old(true), Envelope("e1", "anna"), Message, 10, 5);
        Check(judged.Admit && !judged.MembersDue && calls == 4, "legacy in by the old rule");
        judged = TaoChatRevisions.Judge(hold, "grp_x", TaoChatRevisions.Hold, () => throw new InvalidOperationException(), Envelope("e1", "anna"), Message, 10, 5);
        Check(!judged.Admit && judged.MembersDue && judged.Hold.Held.Single() is { ChatId: "grp_x", IsMessage: true, HeldAt: 5, Sequence: 10 }, "hold keeps the copy aside and reads the members");
        Check(TaoChatRevisions.Judge(judged.Hold, "grp_x", TaoChatRevisions.Hold, () => true, Envelope("e1", "anna"), Message, 10, 6).Hold.Held.Count == 1,
            "a copy is held once per transport id");
        judged = TaoChatRevisions.Judge(hold, "grp_x", TaoChatRevisions.Mismatch, () => true, Envelope("e1", "anna"), Message, 10, 5);
        Check(!judged.Admit && judged.MembersDue && judged.Hold.Notices.Count == 0, "mismatch: dropped silently, the members read again");
        judged = TaoChatRevisions.Judge(hold, "grp_x", TaoChatRevisions.NotMember, () => true, Envelope("e1", "anna"), Message, 10, 5);
        Check(!judged.Admit && !judged.MembersDue && judged.Hold.Notices.Count == 0, "not_member: dropped silently");
        judged = TaoChatRevisions.Judge(hold, "grp_x", TaoChatRevisions.Removed, () => true, Envelope("e1", "anna"), Message, 10, 5);
        Check(!judged.Admit && judged.Hold.Notices.Single() is { Kind: TaoSharedNotice.Removed, AuthorAccountId: "anna", AfterSequence: 9, Id: "e1" },
            "removed: a line where the message would have stood");
        Check(TaoChatRevisions.Judge(hold, "grp_x", TaoChatRevisions.Removed, () => true, Envelope("e2", "anna"), Reaction, 10, 5).Hold.Notices.Count == 0,
            "a reaction draws no line");
        judged = TaoChatRevisions.Judge(hold, "we", TaoChatRevisions.Outdated, () => true, Envelope("e3", "boris"), Message, null, 5);
        Check(!judged.Admit && judged.Hold.Notices.Single() is { Kind: TaoSharedNotice.Outdated, AfterSequence: long.MaxValue - 1 }, "outdated: a line asking for an update");
    }

    private static void RunRecheckAndLines()
    {
        const long day = 24 * 60 * 60 * 1000;
        var hold = TaoSharedHold.Empty
            .Holding(new("grp_x", Envelope("m1", "anna"), Message, 20, 0, true))
            .Holding(new("grp_x", Envelope("r1", "anna"), Reaction, 21, 0, false))
            .Holding(new("we", Envelope("m2", "boris"), Message, 30, 3 * day, true));
        var (same, none) = hold.Recheck(_ => TaoChatRevisions.Hold, day);
        Check(none.Count == 0 && ReferenceEquals(same, hold), "still waiting: kept");
        var (afterWeek, released) = hold.Recheck(copy => copy.ChatId == "we" ? TaoChatRevisions.Accept : TaoChatRevisions.Hold, 7 * day);
        Check(released.Single().MessageId == "m2" && afterWeek.Held.Count == 0, "the revision came: released; a week passed: dropped");
        Check(afterWeek.Notices.Single() is { Kind: TaoSharedNotice.Expired, Id: "m1", AfterSequence: 19 }, "an expired message draws a line, a reaction none");
        var (gone, unknown) = hold.Recheck(copy => copy.ChatId == "we" ? TaoChatRevisions.Hold : null, day);
        Check(unknown.Count == 2 && gone.Held.Single().MessageId == "m2", "a group no longer held releases its copies (which the chat then drops)");

        var lines = hold.Noting(new("x1", "grp_x", TaoSharedNotice.Removed, "anna", 4, 100)).Lines("grp_x", id => id.ToUpperInvariant());
        Check(lines.Count == 2 && lines[0].Text == TaoText.Get("shared_message_removed_from_group", "ANNA") && lines[0].AfterSequence == 4
            && lines[1].Text == TaoText.Get("shared_message_waiting") && lines[1].AfterSequence == 19, "a group's lines: removed, then one while a message waits");
        var weLines = TaoSharedHold.Empty.Noting(new("x2", "we", TaoSharedNotice.Removed, "vera", 1, 1)).Noting(new("x3", "we", TaoSharedNotice.Outdated, "vera", 2, 2))
            .Noting(new("x4", "we", TaoSharedNotice.Expired, "vera", 3, 3)).Lines("we", id => id);
        Check(weLines.Select(line => line.Text).SequenceEqual([TaoText.Get("shared_message_removed_from_we", "vera"), TaoText.Get("shared_message_outdated", "vera"),
            TaoText.Get("shared_message_expired")]), "We's lines");
        Check(hold.Without("grp_x").Held.Single().ChatId == "we" && hold.Without("nothing").SameAs(hold), "a chat that goes takes its copies");

        var many = TaoSharedHold.Empty;
        for (var i = 0; i < TaoSharedHold.MaxNotices + 5; i++) many = many.Noting(new($"n{i}", "grp_x", TaoSharedNotice.Removed, "a", i, i));
        Check(many.Notices.Count == TaoSharedHold.MaxNotices && many.Notices.Min(notice => notice.AfterSequence) == 5, "at most 100 lines a chat, the latest kept");
        for (var i = 0; i < TaoSharedHold.MaxHeld + 3; i++) many = many.Holding(new("grp_x", Envelope($"h{i}", "a"), Message, i, 0, true));
        Check(many.Held.Count == TaoSharedHold.MaxHeld && many.Held[0].MessageId == "h3", "at most 200 copies held, the oldest dropped");
        var back = TaoSharedHold.FromJson(many.ToJson());
        Check(back.SameAs(many) && back.Held[0].Envelope == many.Held[0].Envelope && back.Held[0].Plaintext == Message, "the hold keeps through JSON");
        Check(TaoSharedHold.FromJson("not json").Held.Count == 0 && TaoSharedHold.FromJson(null).Notices.Count == 0, "a broken hold reads as none");
    }

    private static async Task RunStoreAsync()
    {
        var root = Path.Combine(Path.GetTempPath(), "tao-chat-revision-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            var path = Path.Combine(root, "store.db");
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            var hold = TaoSharedHold.Empty.Holding(new("grp_x", Envelope("m1", "anna"), Message, 20, 0, true));
            await store.SetGroupDataAsync(TaoSharedHold.StoreKey, hold.ToJson());
            store = new TaoLocalStore(path);
            await store.InitializeAsync();
            var read = TaoSharedHold.FromJson((await store.GetGroupDataAsync(TaoSharedHold.StoreKey)).GetValueOrDefault(TaoSharedHold.StoreKey));
            Check(read.SameAs(hold) && read.Held[0].Plaintext == Message, "the hold is kept with the groups");
            SqliteConnection.ClearAllPools();
            Check(!File.ReadAllText(path, System.Text.Encoding.Latin1).Contains("tao-silence-message"), "the held plaintext is sealed on disk");
        }
        finally { SqliteConnection.ClearAllPools(); Directory.Delete(root, true); }
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Chat revision: " + message); }
}
