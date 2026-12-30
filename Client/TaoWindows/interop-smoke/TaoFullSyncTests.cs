using TaoWindows;

/** The launch's full sync stays owed until it has been through, with backoff, and is due at once when the network is back. */
internal static class TaoFullSyncTests
{
    internal static void Run()
    {
        var now = DateTimeOffset.FromUnixTimeSeconds(1_793_000_000);
        var sync = new TaoFullSync();
        Check(sync.IsDue(now) && !sync.Done, "A new launch owes the sync");

        sync.Failed(now, unreachable: true);
        Check(!sync.IsDue(now.AddSeconds(14)) && sync.IsDue(now.AddSeconds(15)), "The first retry comes after 15 seconds");
        sync.Failed(now, unreachable: true);
        Check(!sync.IsDue(now.AddSeconds(29)) && sync.IsDue(now.AddSeconds(30)), "Then 30");
        for (var index = 0; index < 10; index++) sync.Failed(now, unreachable: true);
        Check(!sync.IsDue(now.AddMinutes(4)) && sync.IsDue(now.AddMinutes(5)), "Never more than five minutes apart");

        sync.InboxPolled(reached: false);
        Check(!sync.IsDue(now), "Still offline: it waits");
        sync.InboxPolled(reached: true);
        Check(sync.IsDue(now), "The connection is back: due at once");

        // The inbox answers but the sync itself fails: that is not a returning connection, so the backoff holds.
        sync.Failed(now, unreachable: false);
        sync.InboxPolled(reached: true);
        Check(!sync.IsDue(now), "A working inbox does not cancel the backoff");

        sync.Completed();
        sync.Failed(now, unreachable: true);
        sync.InboxPolled(reached: true);
        Check(sync.Done && !sync.IsDue(now.AddDays(1)), "Once through, it is not owed again");
        sync.Reset();
        Check(sync.IsDue(now), "Another account owes its own");
        Console.WriteLine("The full sync after a start without the network passed.");
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Full sync: " + message); }
}
