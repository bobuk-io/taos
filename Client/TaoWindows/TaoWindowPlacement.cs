using System.Globalization;

namespace TaoWindows;

/** A rectangle on the desktop in physical pixels, as Windows counts them across all monitors. */
internal readonly record struct TaoScreenRect(int X, int Y, int Width, int Height);

/** Where the window was when TaoS was last closed (docs/client-ui.md §5.1): kept as text, used only where a monitor still is. */
internal sealed record TaoWindowPlacement(TaoScreenRect Bounds, bool Maximized)
{
    /** The Mac's own minimum, in effective pixels. */
    internal const int MinWidth = 860;
    internal const int MinHeight = 560;

    public override string ToString() => string.Create(CultureInfo.InvariantCulture,
        $"{Bounds.X},{Bounds.Y},{Bounds.Width},{Bounds.Height},{(Maximized ? 1 : 0)}");

    internal static TaoWindowPlacement? Parse(string? text)
    {
        var parts = (text ?? "").Split(',');
        if (parts.Length != 5) return null;
        var numbers = new int[5];
        for (var index = 0; index < 5; index++)
            if (!int.TryParse(parts[index], NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out numbers[index]) || Math.Abs((long)numbers[index]) > 100_000) return null;
        return numbers[2] > 0 && numbers[3] > 0 ? new(new(numbers[0], numbers[1], numbers[2], numbers[3]), numbers[4] == 1) : null;
    }

    /**
     * The bounds to open with on today's monitors (<paramref name="workAreas"/>, without taskbars): on the one the window was
     * mostly on, never larger than it and wholly inside; null when that monitor is gone, for the usual centred window.
     */
    internal TaoScreenRect? Fit(IEnumerable<TaoScreenRect> workAreas, int minWidth, int minHeight)
    {
        var best = default(TaoScreenRect);
        long most = 0;
        foreach (var area in workAreas)
        {
            var width = Math.Min((long)Bounds.X + Bounds.Width, (long)area.X + area.Width) - Math.Max(Bounds.X, area.X);
            var height = Math.Min((long)Bounds.Y + Bounds.Height, (long)area.Y + area.Height) - Math.Max(Bounds.Y, area.Y);
            if (width <= 0 || height <= 0 || width * height <= most) continue;
            most = width * height;
            best = area;
        }
        // A sliver on a neighbouring monitor is not where the window was.
        if (most * 4 < (long)Bounds.Width * Bounds.Height) return null;
        var fittedWidth = Math.Min(Math.Max(Bounds.Width, minWidth), best.Width);
        var fittedHeight = Math.Min(Math.Max(Bounds.Height, minHeight), best.Height);
        return new(Math.Clamp(Bounds.X, best.X, best.X + best.Width - fittedWidth), Math.Clamp(Bounds.Y, best.Y, best.Y + best.Height - fittedHeight), fittedWidth, fittedHeight);
    }
}
