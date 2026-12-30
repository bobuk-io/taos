using TaoWindows;

/** docs/client.md "Muted chats" and "Reply and Mark as Read in a notification": the rules without UI or network. */
internal static class TaoMuteAndToastTests
{
    internal static async Task RunAsync()
    {
        Times();
        Center();
        Toasts();
        await StoreAsync();
        Console.WriteLine("Muted chats and notification actions: ends, revisions, roll-back, buttons, one reply once passed.");
    }

    private static long At(TimeZoneInfo zone, int year, int month, int day, int hour, int minute)
    {
        var local = new DateTime(year, month, day, hour, minute, 0, DateTimeKind.Unspecified);
        return new DateTimeOffset(local, zone.GetUtcOffset(local)).ToUnixTimeMilliseconds();
    }

    private static void Times()
    {
        var kyiv = TimeZoneInfo.FindSystemTimeZoneById("Europe/Kiev");
        void Morning(long now, long expected, string what) => Check(TaoMuteTimes.End(TaoMuteChoice.Morning, now, kyiv) == expected, what);
        Morning(At(kyiv, 2026, 12, 23, 7, 59), At(kyiv, 2026, 12, 23, 8, 0), "Before eight: today's");
        Morning(At(kyiv, 2026, 12, 23, 8, 0), At(kyiv, 2026, 12, 24, 8, 0), "At eight: tomorrow's");
        Morning(At(kyiv, 2026, 12, 23, 23, 59), At(kyiv, 2026, 12, 24, 8, 0), "At night: tomorrow's");
        // The clocks go forward in the night to 28 March 2027 and back in the night to 31 October 2027.
        Morning(At(kyiv, 2027, 3, 27, 22, 0), At(kyiv, 2027, 3, 28, 8, 0), "An hour shorter night");
        Check(At(kyiv, 2027, 3, 28, 8, 0) - At(kyiv, 2027, 3, 27, 22, 0) == 9 * 3_600_000L, "Nine hours pass in it");
        Morning(At(kyiv, 2027, 10, 30, 22, 0), At(kyiv, 2027, 10, 31, 8, 0), "An hour longer night");
        Check(TaoMuteTimes.End(TaoMuteChoice.Hour, 1_000) == 3_601_000 && TaoMuteTimes.End(TaoMuteChoice.Forever, 1_000) is null, "An hour, and forever");
        Check(new TaoChatMute("a", 1_000).InForce(999) && !new TaoChatMute("a", 1_000).InForce(1_000) && new TaoChatMute("a", null, true).InForce(long.MaxValue), "The end itself is over");
    }

    private static void Center()
    {
        var list = TaoChatMuteList.FromJson("""
            {"revision":5,"mutes":[{"chat_id":"a","until_ms":2000,"forever":false,"set_by":"account","set_at_ms":1},
              {"chat_id":"b","forever":true,"set_by":"admin","set_at_ms":1},{"broken":1},{"chat_id":"c","forever":false}]}
            """);
        Check(list.Mutes.Count == 2 && list.Mutes[1].SetByAdmin, "A row that cannot be read costs that row");
        var mutes = new TaoChatMuteCenter();
        Check(!mutes.NeedsFetch(5), "Nothing is asked of a broker without mutes");
        mutes.SetSupported(true);
        Check(mutes.NeedsFetch(null), "Read once a run");
        Check(mutes.Apply(list, mutes.Answers) && !mutes.NeedsFetch(5) && mutes.NeedsFetch(6) && mutes.NeedsFetch(null), "Another revision, an absent one too, is read");
        Check(mutes.Of("a", 1_999) is not null && mutes.Of("a", 2_000) is null && mutes.Of("b", long.MaxValue) is not null, "In force at the moment of use");
        Check(mutes.NextEnd(1_000) == 2_000 && mutes.NextEnd(3_000) is null, "The nearest end");

        var change = mutes.Begin("b", null);
        Check(mutes.Of("b", 0) is null, "A change shows at once");
        mutes.RollBack("b", change);
        Check(mutes.Of("b", 0) is not null, "And is taken back when it failed");
        var first = mutes.Begin("d", new TaoChatMute("d", null, true));
        var second = mutes.Begin("d", null);
        mutes.RollBack("d", first);
        Check(mutes.Of("d", 0) is null, "An older change does not take back a later one");
        var before = mutes.Answers;
        mutes.Finish("d", second, TaoChatMuteAnswer.FromJson("""{"revision":6,"mute":null}"""));
        Check(mutes.Revision == 6 && !mutes.NeedsFetch(6), "The next revision needs no reading");
        Check(!mutes.Apply(list, before) && mutes.Revision == 6, "A list asked for before the answer, and older, is not taken");
        var gap = mutes.Begin("a", null);
        mutes.Finish("a", gap, TaoChatMuteAnswer.FromJson("""{"revision":9,"mute":null}"""));
        Check(mutes.NeedsFetch(9), "A gap is read again");

        var kept = new TaoChatMuteCenter();
        kept.Load(mutes.Encode());
        Check(kept.Supported && kept.Revision == 9 && kept.Of("b", 0) is not null && kept.NeedsFetch(9), "Kept across a restart, and read once then");
        kept.SetSupported(false);
        Check(kept.Of("b", 0) is null, "A kept list is not applied on a broker without mutes");
    }

    private static void Toasts()
    {
        Check(TaoToastRules.ActionsFor(true, true, false, true) == TaoToastActions.ReplyAndRead, "Reply and Mark as Read");
        Check(TaoToastRules.ActionsFor(true, true, false, false) == TaoToastActions.ReadOnly, "A chat one cannot write to");
        Check(TaoToastRules.ActionsFor(true, true, true, true) == TaoToastActions.None, "A secret has neither");
        Check(TaoToastRules.ActionsFor(true, false, false, true) == TaoToastActions.None, "Nor has an unknown sender");
        Check(TaoToastRules.ActionsFor(false, true, false, true) == TaoToastActions.None, "Nor a broker without chat-mute");

        var toast = new TaoToast("primary", "chat-1", "Anna", MessageId: "m1", Sequence: 42);
        var fields = TaoToastAnswer.Arguments(toast, TaoToastAnswer.Reply).ToDictionary(pair => pair.Key, pair => pair.Value);
        var answer = TaoToastAnswer.Parse(fields, " hello ") ?? throw new InvalidOperationException("The arguments come back");
        Check(answer == new TaoToastAnswer("primary", "chat-1", "reply", " hello ", "m1", 42), "The arguments come back as they were");
        Check(TaoToastAnswer.Parse(new Dictionary<string, string> { ["chat"] = "old" }, "text") == new TaoToastAnswer("primary", "old", null, null, null, null), "A notification from before");
        Check(TaoToastAnswer.Parse(new Dictionary<string, string> { ["slot"] = "x" }, null) is null, "No chat, nothing");
        Check(TaoToastRules.ReplyMessageId(answer, "hello") == TaoToastRules.ReplyMessageId(answer, "hello")
            && TaoToastRules.ReplyMessageId(answer, "hello") != TaoToastRules.ReplyMessageId(answer with { MessageId = "m2" }, "hello")
            && TaoToastRules.ReplyMessageId(answer, "hello").Length == 32, "The same answer is the same message");
        Check(TaoToastRules.JoinDraft("  ", "b") == "b" && TaoToastRules.JoinDraft("a", "b") == "a\nb", "A reply waits after what was there");
        Check(TaoToastRules.Tag("primary", "chat-1") == TaoBlobCrypto.Hash(System.Text.Encoding.UTF8.GetBytes("chat-1"))[..16], "The first account's tags are as they were");
        Check(TaoToastRules.Tag("other", "chat-1") != TaoToastRules.Tag("primary", "chat-1") && TaoToastRules.Group("other") != TaoToastRules.Group("primary"), "Another account's are its own");
    }

    private static async Task StoreAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), $"taos-mutes-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            Check(await store.GetStateAsync("chat-mutes") is null, "Nothing is kept at first");
            await store.SetStateAsync("chat-mutes", "{}");
            Check(await store.GetStateAsync("chat-mutes") == "{}", "What is kept comes back");
            await store.SetStateAsync("chat-mutes", null);
            Check(await store.GetStateAsync("chat-mutes") is null, "And is forgotten");
            Check(!await store.HasUnreadSecretAsync("a", null), "No secret waits in an empty chat");
        }
        finally
        {
            Microsoft.Data.Sqlite.SqliteConnection.ClearAllPools();
            File.Delete(path);
        }
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
