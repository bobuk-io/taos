using System.Reflection;
using System.Text.Json;
using TaoWindows;

/** docs/client-ui.md §4.9.2 "Long messages start folded": the shared vectors, what a folded text reads, and what stays open. */
internal static class TaoLongTextTests
{
    internal static void Run()
    {
        var cases = Vectors();
        Beginnings();
        State();
        Console.WriteLine($"Long messages: {cases} shared vectors, the beginning a folded text reads, and what stays open passed.");
    }

    private static int Vectors()
    {
        using var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("long_text.json") ?? throw new InvalidOperationException("long_text.json is not embedded");
        using var document = JsonDocument.Parse(stream);
        var root = document.RootElement;
        Check(root.GetProperty("max_rows").GetInt32() == TaoLongText.MaxRows && root.GetProperty("folded_lines").GetInt32() == TaoLongText.FoldedLines, "The limits");
        // Line breaks are kept on Windows, so `rows` counts here and `joined` does not.
        Check(TaoMarkdown.Parse("one\ntwo **b**").Blocks is [TaoMarkdownBlock.Paragraph { Runs: [{ Text: "one\ntwo " }, ..] }], "A paragraph keeps its line breaks");
        foreach (var row in root.GetProperty("cases").EnumerateArray())
        {
            var (name, text, columns) = (row.GetProperty("name").GetString(), row.GetProperty("text").GetString()!, row.GetProperty("columns").GetInt32());
            Check(TaoLongText.Rows(text, columns) == row.GetProperty("rows").GetInt32(), $"rows: {name} became {TaoLongText.Rows(text, columns)}");
            Check(TaoLongText.IsLong(text, columns) == row.GetProperty("long").GetBoolean(), "long: " + name);
        }
        Check(TaoLongText.Columns(280, 14) == 40 && TaoLongText.Columns(656, 14) == 93 && TaoLongText.Columns(280, 28) == 20
            && TaoLongText.Columns(0, 14) == 1 && TaoLongText.Columns(double.PositiveInfinity, 14) > 1_000, "Columns follow the width and the font size");
        return root.GetProperty("cases").GetArrayLength();
    }

    private static void Beginnings()
    {
        var lines = string.Join('\n', Enumerable.Range(1, 200).Select(line => $"- item {line}"));
        Check(TaoLongText.Beginning(lines, 40) == string.Join('\n', Enumerable.Range(1, 10).Select(line => $"- item {line}")), "Whole lines, and few of them");
        Check(TaoLongText.Beginning(lines.Replace("\n", "\r\n", StringComparison.Ordinal), 40).EndsWith("- item 10", StringComparison.Ordinal), "The same with CRLF");
        var links = string.Join('\n', Enumerable.Repeat("[a](https://example.org/" + new string('x', 380) + ")", 20));
        Check(TaoLongText.Beginning(links, 40).Split('\n').Length == TaoLongText.FoldedLines + 1, "Lines that are mostly an address still fill five");
        var paragraph = string.Concat(Enumerable.Repeat("word ", 20_000));
        Check(TaoLongText.Beginning(paragraph, 40).Length == TaoLongText.MaxBeginning && TaoLongText.Beginning(paragraph, 1_000).Length == 10_000, "One huge line is cut");
        Check(!char.IsHighSurrogate(TaoLongText.Beginning("a" + string.Concat(Enumerable.Repeat("😀", 5_000)), 40)[^1]), "No character is cut in two");
        Check(TaoLongText.Beginning("short", 40) == "short", "A short text is its own beginning");
        var picture = lines + "\n![a](data:image/png;base64,AAAA)";
        Check(!TaoLongText.IsLong(picture, 40) && TaoLongText.IsLong(lines + "\n![a]", 40), "A text with a picture never folds");
    }

    private static void State()
    {
        var state = new TaoLongTextState();
        Check(!state.Draw("a"), "Folded at first");
        state.Set("a", true);
        Check(state.Draw("a") && !state.Draw("b") && !new TaoLongTextState().Draw("a"), "Open by message id, and for this account only");
        state.Set("a", false);
        Check(!state.Draw("a"), "Folded again");

        state.SetStreaming("s", true);
        Check(state.Draw("s"), "Open while it is written");
        state.SetStreaming("s", false);
        Check(state.Draw("s"), "Seen being written: stays open");
        state.Set("s", false);
        Check(!state.Draw("s"), "Until it is folded by hand");
        state.SetStreaming("unseen", true);
        state.SetStreaming("unseen", false);
        Check(!state.Draw("unseen"), "Written where nobody saw it: folded");
        state.Set("a", true);
        state.SetStreaming("t", true);
        state.Clear();
        Check(!state.Draw("a") && !state.Draw("t"), "Nothing is left for the next account");
    }

    private static void Check(bool condition, string what)
    {
        if (!condition) throw new InvalidOperationException("Long messages: " + what);
    }
}
