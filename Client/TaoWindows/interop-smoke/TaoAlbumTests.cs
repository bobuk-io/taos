using TaoWindows;

/** docs/client-ui.md §4.9 "Album": the row split every client shares. */
internal static class TaoAlbumTests
{
    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }

    internal static void Run()
    {
        var expected = new Dictionary<int, int[]>
        {
            [0] = [], [1] = [1], [2] = [2], [3] = [3], [4] = [2, 2], [5] = [2, 3],
            [6] = [3, 3], [7] = [2, 2, 3], [8] = [2, 3, 3], [9] = [3, 3, 3], [10] = [2, 2, 3, 3],
        };
        foreach (var (count, rows) in expected)
        {
            var actual = TaoAlbum.Rows(count);
            if (!actual.SequenceEqual(rows))
                throw new InvalidOperationException($"Album of {count}: expected [{string.Join(",", rows)}], got [{string.Join(",", actual)}].");
        }
        if (Math.Abs(TaoAlbum.TileSize(2) * 2 + TaoAlbum.Spacing - TaoAlbum.Width) > 0.001)
            throw new InvalidOperationException("Two tiles and their gap must fill the album's width.");
        // docs/client.md "Copy and paste of photos and videos": what a mixed clipboard pastes as.
        Check(TaoPasteRules.TextComesFirst(["HTML Format", "Text", "Bitmap"], "Text", "Bitmap"), "Spreadsheet cells list their text first");
        Check(!TaoPasteRules.TextComesFirst(["PNG", "Bitmap", "HTML Format"], "Text", "Bitmap"), "A browser's Copy Image has no text");
        Check(!TaoPasteRules.TextComesFirst(["Bitmap", "Text"], "Text", "Bitmap"), "A picture listed first stays a picture");
        Check(TaoPasteRules.TextWinsOverImage("a\tb\tc"), "Cells are text");
        Check(!TaoPasteRules.TextWinsOverImage("  https://example.com/a.png\n"), "A bare address does not hide the picture");
        Check(!TaoPasteRules.TextWinsOverImage("   "), "Blank text does not hide the picture");
        Check(TaoPasteRules.TextWinsOverImage("see https://example.com"), "A sentence with an address is text");
        Console.WriteLine("Album layout and paste rule tests passed.");
    }
}
