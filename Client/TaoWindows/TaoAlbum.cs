namespace TaoWindows;

/**
 * Several attachments in one message (docs/protocol.md "Several attachments"): how many the composer takes, and how
 * a message's photos and videos are laid out as an album (docs/client-ui.md §4.9 "Album"). Every client splits them
 * the same way: rows of two or three square tiles, the rows of three last, never a row of one.
 */
internal static class TaoAlbum
{
    /** The composer refuses the attachment past this; a message that arrives with more still shows them all. */
    internal const int PerMessage = 10;

    /** The album's width in the bubble, and the gap between its tiles. */
    internal const double Width = 320;
    internal const double Spacing = 2;

    internal static string LimitMessage => TaoText.Get("album_limit", PerMessage);

    /** How many tiles each row holds: 4 → 2 + 2, 5 → 2 + 3, 7 → 2 + 2 + 3, 10 → 2 + 2 + 3 + 3. */
    internal static int[] Rows(int count)
    {
        if (count <= 1) return count == 1 ? [1] : [];
        var rowCount = (count + 2) / 3;
        // Every row holds two; each tile left over turns one row, from the end, into a three.
        var threes = count - 2 * rowCount;
        return [.. Enumerable.Repeat(2, rowCount - threes), .. Enumerable.Repeat(3, threes)];
    }

    /** The side of one square tile in a row of `tiles`. */
    internal static double TileSize(int tiles) => (Width - Spacing * (tiles - 1)) / tiles;
}
