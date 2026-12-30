using TaoWindows;

/** The window opens where it was, only where a monitor still is; the unread mark says no more than fits it. */
internal static class TaoWindowTests
{
    internal static void Run()
    {
        var desk = new TaoScreenRect(0, 0, 1920, 1040);
        var left = new TaoScreenRect(-2560, 0, 2560, 1400);
        var kept = new TaoWindowPlacement(new(-2000, 100, 1120, 780), true);
        Check(TaoWindowPlacement.Parse(kept.ToString()) == kept, "A placement reads back");
        foreach (var text in new[] { null, "", "1,2,3", "1,2,0,4,0", "1,2,x,4,0", "1,2,3,4,0,9", "1,2,99999999,4,0", "99999999999,2,3,4,0", "-2147483648,2,3,4,0" })
            Check(TaoWindowPlacement.Parse(text) is null, $"{text} is not a placement");

        Check(kept.Fit([desk, left], 860, 560) == kept.Bounds, "The second monitor is there");
        Check(kept.Fit([desk], 860, 560) is null, "The second monitor is gone: centred as at first");
        Check(new TaoWindowPlacement(new(1500, 700, 1120, 780), false).Fit([desk], 860, 560) is null, "Mostly off the screen counts as gone");
        Check(new TaoWindowPlacement(new(1200, 500, 1120, 780), false).Fit([desk], 860, 560) == new TaoScreenRect(800, 260, 1120, 780), "Partly off the screen comes back in");
        Check(new TaoWindowPlacement(new(0, 0, 3000, 2000), false).Fit([desk], 860, 560) == desk, "Never larger than the monitor");
        Check(new TaoWindowPlacement(new(10, 10, 300, 200), false).Fit([desk], 860, 560) == new TaoScreenRect(10, 10, 860, 560), "Never smaller than the minimum");
        Check(new TaoWindowPlacement(new(10, 10, 700, 400), false).Fit([new(0, 0, 800, 500)], 860, 560) == new TaoScreenRect(0, 0, 800, 500), "A small monitor beats the minimum");
        Check(kept.Fit([], 860, 560) is null, "No monitors");

        Check(TaoUnreadBadge.Label(0) == "" && TaoUnreadBadge.Label(-1) == "" && TaoUnreadBadge.Label(7) == "7" && TaoUnreadBadge.Label(99) == "99" && TaoUnreadBadge.Label(100) == "99+", "The mark's number");
        var circle = TaoUnreadBadge.Circle(16);
        Check(circle.Length == 256 && circle[0] == 0 && circle[8 * 16 + 8] == 255 && circle[15] == circle[240], "The mark is a circle");
        Console.WriteLine("The window's remembered place and the unread mark passed.");
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Window: " + message); }
}
