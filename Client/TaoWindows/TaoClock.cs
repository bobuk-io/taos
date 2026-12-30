namespace TaoWindows;

/// <summary>
/// The device's clock corrected by one account's broker (docs/protocol.md "The device's clock"):
/// <c>OffsetSeconds</c> is <c>server_time - now</c> in seconds, kept in memory and local preferences.
/// Under <see cref="NegligibleSeconds"/> either way it is 0.
/// </summary>
internal sealed class TaoServerClock
{
    internal const long NegligibleSeconds = 30;
    internal const long TellSeconds = 300;

    private long _offsetSeconds;
    internal long OffsetSeconds => Interlocked.Read(ref _offsetSeconds);

    internal void Load(long? storedOffset) =>
        Interlocked.Exchange(ref _offsetSeconds, storedOffset ?? 0L);

    internal long NowSeconds() => DateTimeOffset.UtcNow.ToUnixTimeSeconds() + OffsetSeconds;
    internal long NowMillis() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() + OffsetSeconds * 1000L;
    internal DateTimeOffset UtcNow => DateTimeOffset.FromUnixTimeMilliseconds(NowMillis());

    internal static long ComputeOffset(long serverTime, long nowSeconds)
    {
        var diff = serverTime - nowSeconds;
        return Math.Abs(diff) >= NegligibleSeconds ? diff : 0L;
    }

    internal long Adopt(long serverTime, long? nowSeconds = null, Action<long>? persist = null)
    {
        var offset = ComputeOffset(serverTime, nowSeconds ?? DateTimeOffset.UtcNow.ToUnixTimeSeconds());
        var previous = Interlocked.Exchange(ref _offsetSeconds, offset);
        if (offset != previous)
        {
            persist?.Invoke(offset);
        }
        return offset;
    }
}

/// <summary>The clock of the process's one account (<see cref="TaoServerFacts.Shared"/>): for code that has no account at hand, and the tests.</summary>
internal static class TaoClock
{
    internal const long TellSeconds = TaoServerClock.TellSeconds;
    private static TaoServerClock Clock => TaoServerFacts.Shared.Clock;

    internal static long OffsetSeconds => Clock.OffsetSeconds;
    internal static void Load(long? storedOffset) => Clock.Load(storedOffset);
    internal static long NowMillis() => Clock.NowMillis();
    internal static long NowSeconds() => Clock.NowSeconds();
    internal static DateTimeOffset UtcNow => Clock.UtcNow;
    internal static long ComputeOffset(long serverTime, long nowSeconds) => TaoServerClock.ComputeOffset(serverTime, nowSeconds);
    internal static long Adopt(long serverTime, long? nowSeconds = null, Action<long>? persist = null) => Clock.Adopt(serverTime, nowSeconds, persist);
}
