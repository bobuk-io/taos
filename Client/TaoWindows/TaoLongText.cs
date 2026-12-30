namespace TaoWindows;

/**
 * docs/client-ui.md §4.9.2 "Long messages start folded": which texts are long, and how much of one is read while it is folded.
 * Line breaks inside a paragraph are kept here (TaoMarkdown), so every line of the text counts by itself: the shared vectors' `rows`.
 */
internal static class TaoLongText
{
    internal const int MaxRows = 10;
    internal const int FoldedLines = 5;
    /** What a folded text reads at most, unless ten rows of a very wide bubble are more. */
    internal const int MaxBeginning = 4_000;
    private const int MaxColumns = 10_000;

    /** Characters in a row: a letter is taken for half the font size wide. */
    internal static int Columns(double width, double fontSize) => (int)Math.Clamp(width / (fontSize / 2), 1, MaxColumns);

    /** An estimate, on purpose: known before the text is drawn. A blank line counts nothing. */
    internal static int Rows(string text, int columns)
    {
        var rows = 0;
        for (var at = 0; at < text.Length;)
        {
            var end = LineEnd(text, at);
            rows += RowsOf(text.AsSpan(at, end - at), columns);
            at = end + 1;
        }
        return rows;
    }

    /** Over ten rows, and without a picture written into it: such a text is never folded. */
    internal static bool IsLong(string text, int columns) =>
        Rows(text, columns) > MaxRows
        && !(text.Contains("![", StringComparison.Ordinal) && TaoMarkdownImage.Split(text).Any(part => part.Image is not null));

    /**
     * The beginning a folded text is drawn from: whole lines, so that no Markdown is cut in what is seen, and more than the
     * five lines on screen, because letters may be narrower than the estimate and marks are not drawn.
     */
    internal static string Beginning(string text, int columns)
    {
        var limit = Math.Max(MaxBeginning, columns * MaxRows);
        var rows = 0;
        var lines = 0;
        for (var at = 0; at < text.Length;)
        {
            var end = LineEnd(text, at);
            if (end > limit) return text[..(char.IsHighSurrogate(text[limit - 1]) ? limit - 1 : limit)];
            var more = RowsOf(text.AsSpan(at, end - at), columns);
            rows += more;
            if (more > 0) lines++;
            if (rows >= MaxRows && lines > FoldedLines) return text[..end];
            at = end + 1;
        }
        return text;
    }

    /** The '\r' of a "\r\n" ends the line; the empty one after it counts nothing. */
    private static int LineEnd(string text, int from) => text.AsSpan(from).IndexOfAny('\r', '\n') is var end and >= 0 ? from + end : text.Length;

    private static int RowsOf(ReadOnlySpan<char> line, int columns) => line.IsWhiteSpace() ? 0 : (line.Length + columns - 1) / columns;
}

/**
 * Which long texts are open, by message id, for a chat and its threads alike. One for each account's page, in memory only.
 * A message drawn while it was being streamed stays open when it is finished, as if opened by hand.
 */
internal sealed class TaoLongTextState
{
    private readonly HashSet<string> _open = new(StringComparer.Ordinal);
    private readonly HashSet<string> _streaming = new(StringComparer.Ordinal);

    internal void Set(string messageId, bool open)
    {
        if (open) _open.Add(messageId);
        else _open.Remove(messageId);
    }

    internal void SetStreaming(string messageId, bool streaming)
    {
        if (streaming) _streaming.Add(messageId);
        else _streaming.Remove(messageId);
    }

    /** Whether the message about to be drawn is open; one being streamed is from now on. */
    internal bool Draw(string messageId)
    {
        if (_streaming.Contains(messageId)) _open.Add(messageId);
        return _open.Contains(messageId);
    }

    internal void Clear()
    {
        _open.Clear();
        _streaming.Clear();
    }
}
