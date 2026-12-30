namespace TaoWindows;

/** The initials gradient of an avatar without a picture, the same pair for an account as on the Apple clients. */
internal static class TaoAvatarPalette
{
    // SwiftUI's blue/teal, indigo/pink, green/mint, orange/red, purple/cyan, brown/orange (TaoUIAvatarPalette).
    internal static readonly (uint Start, uint End)[] Gradients =
    [
        (0xFF007AFF, 0xFF30B0C7),
        (0xFF5856D6, 0xFFFF2D55),
        (0xFF34C759, 0xFF00C7BE),
        (0xFFFF9500, 0xFFFF3B30),
        (0xFFAF52DE, 0xFF32ADE6),
        (0xFFA2845E, 0xFFFF9500),
    ];

    /** Wrapping `×31 + scalar` over the seed's Unicode scalars, modulo the palette (TaoUIAvatarPalette.index). */
    internal static int Index(string seed)
    {
        var value = 0u;
        foreach (var rune in seed.EnumerateRunes()) value = unchecked(value * 31 + (uint)rune.Value);
        return (int)(value % (uint)Gradients.Length);
    }
}

/**
 * Which chat-list avatar plays its video after a click: one at a time, a second click on it stops it,
 * and a playback that finished loading after it was stopped or replaced does not start.
 */
internal sealed class TaoAvatarTapState
{
    internal string? Active { get; private set; }
    internal int Generation { get; private set; }

    /** Stops whatever plays or loads; returns the generation to start <paramref name="accountId"/> with, or null when it was the one playing. */
    internal int? Toggle(string accountId)
    {
        var wasActive = Active == accountId;
        Stop();
        if (wasActive) return null;
        Active = accountId;
        return Generation;
    }

    internal void Stop()
    {
        Active = null;
        Generation++;
    }

    internal bool IsCurrent(string accountId, int generation) => Active == accountId && Generation == generation;
}
