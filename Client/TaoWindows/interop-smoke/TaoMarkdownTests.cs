using TaoWindows;

/**
 * docs/client-ui.md §4.9 "Markdown" and docs/client.md "Inline images" on Windows: the blocks and runs a text becomes, which
 * links may open, pictures that are never fetched, text no input can break, and a streamed answer that keeps its finished blocks.
 */
internal static class TaoMarkdownTests
{
    internal static void Run()
    {
        Inline();
        Blocks();
        Links();
        Images();
        Streaming();
        Hostile();
        Code();
        Console.WriteLine("Message text: Markdown blocks and runs, safe links, pictures behind a click, streaming that keeps finished blocks, and hostile input passed.");
    }

    private static string Show(IEnumerable<TaoTextRun> runs) => string.Join("|", runs.Select(run =>
        (run.Style == TaoTextStyle.None ? "" : run.Style.ToString().Replace(", ", "+", StringComparison.Ordinal) + ":") + run.Text + (run.Link is null ? "" : "→" + run.Link)));

    private static void Inline()
    {
        void Is(string expected, string text) => Check(Show(TaoMarkdown.Inline(text)) == expected, $"{text} became {Show(TaoMarkdown.Inline(text))}");
        Is("a |Bold:b| |Italic:c| |Strike:d| |Code:e", "a **b** *c* ~~d~~ `e`");
        Is("Bold:b| |Italic:c", "__b__ _c_");
        Is("Bold+Italic:both", "***both***");
        Is("Bold:outer |Bold+Italic:inner", "**outer *inner***");
        Is("snake_case_name", "snake_case_name");
        Is("2*3*4", "2*3*4");
        Is("2 * 3 * 4", "2 * 3 * 4");
        Is("**open", "**open");
        Is("*not*", "\\*not\\*");
        Is("Code:a * b", "`a * b`");
        Is("Code:x ` y", "``x ` y``");
        Is("`open", "`open");
        Is("[text]", "[text]");
        Is("Привет |Bold:мир", "Привет **мир**");
    }

    private static void Blocks()
    {
        static string Kinds(string text) => string.Join(" ", TaoMarkdown.Parse(text).Blocks.Select(block => block.GetType().Name));
        Check(Kinds("just words") == "Paragraph" && Kinds("") == "", "Plain words are one paragraph");
        Check(Kinds("# Title\ntext\n\n- one\n- two\n  more\n1. first\n> quote\n---\n```py\nx = 1\n```\n| a | b |\n|---|---|\n| 1 | 2 |")
            == "Heading Paragraph ListItem ListItem ListItem Quote Rule Code Table", "Every kind of block");
        var blocks = TaoMarkdown.Parse("## C# notes ##\n  - deep\n3) three\n\n~~~\n# not a title\n~~~").Blocks;
        Check(blocks[0] is TaoMarkdownBlock.Heading { Level: 2 } title && Show(title.Runs) == "C# notes", "A title's closing marks go, its own # stays");
        Check(blocks[1] is TaoMarkdownBlock.ListItem { Marker: "•", Depth: 1 } && blocks[2] is TaoMarkdownBlock.ListItem { Marker: "3.", Depth: 0 }, "Markers and depth");
        Check(blocks[3] is TaoMarkdownBlock.Code { Language: null, Text: "# not a title" }, "Nothing is read inside code");
        Check(TaoMarkdown.Parse("one *line*\nsecond").Blocks.Single() is TaoMarkdownBlock.Paragraph lines && Show(lines.Runs) == "one |Italic:line|\nsecond", "Line breaks are kept");
        var table = (TaoMarkdownBlock.Table)TaoMarkdown.Parse("a | b\n--|--\n1 | x \\| y | extra\nonly |").Blocks.Single();
        Check(table.Rows.Count == 3 && table.Rows.All(row => row.Count == 2) && Show(table.Rows[1][1]) == "x | y" && table.Rows[2][1].Count == 0, "Rows are as wide as the header");
        Check(TaoMarkdown.Parse("> a\n> - b").Blocks.Single() is TaoMarkdownBlock.Quote { Blocks: [TaoMarkdownBlock.Paragraph, TaoMarkdownBlock.ListItem] }, "A quote has blocks of its own");
        Check(TaoMarkdown.Parse("a\r\n\r\n**b**").Blocks.Count == 2, "Windows line ends");
        var large = "**x**\n" + new string('y', TaoMarkdown.MaxLength);
        Check(TaoMarkdown.Parse(large).Blocks.Single() is TaoMarkdownBlock.Paragraph { Runs: [{ Style: TaoTextStyle.None }] } && TaoMarkdown.IsLarge(string.Concat(Enumerable.Repeat("a\n", 300))),
            "A very long text is drawn as it is");
    }

    private static void Links()
    {
        Check(TaoLinkPolicy.Of("https://example.org/a") == TaoLinkKind.Outside && TaoLinkPolicy.Of("mailto:a@example.org") == TaoLinkKind.Outside, "The web and mail open outside");
        Check(TaoLinkPolicy.Of("taos://contact-bundle/abc") == TaoLinkKind.App && TaoLinkPolicy.Of("TAOS://invite?code=1") == TaoLinkKind.App, "TaoS's own links stay in TaoS");
        foreach (var address in new[] { "file:///c:/windows/system32/cmd.exe", "javascript:alert(1)", "smb://host/share", "ms-settings:privacy", "search-ms:query", "\\\\host\\share", "C:\\a.exe", "data:text/html,x", "nonsense", "" })
            Check(TaoLinkPolicy.Of(address) == TaoLinkKind.Blocked, $"{address} opened");

        void Is(string expected, string text) => Check(Show(TaoMarkdown.Inline(text)) == expected, $"{text} became {Show(TaoMarkdown.Inline(text))}");
        Is("see |here→https://example.org/a_(b)| now", "see [here](https://example.org/a_(b) \"title\") now");
        Is("Bold:go→https://example.org", "[**go**](https://example.org)");
        Is("[run](file:///c:/x.exe)", "[run](file:///c:/x.exe)");
        Is("(|https://example.org/x→https://example.org/x|).", "(https://example.org/x).");
        Is("https://en.wikipedia.org/wiki/A_(b)→https://en.wikipedia.org/wiki/A_(b)|, ok", "https://en.wikipedia.org/wiki/A_(b), ok");
        Is("www.example.org→https://www.example.org", "www.example.org");
        Is("taos://contact-bundle/abc→taos://contact-bundle/abc", "<taos://contact-bundle/abc>");
        Is("https://", "https://");
        Is("Code:https://example.org", "`https://example.org`");
    }

    private static void Images()
    {
        var parsed = TaoMarkdown.Parse("before ![a cat](https://pics.example.org/cat.png \"t\") after\n\n![dot](data:image/png;base64,AQID)").Blocks;
        Check(parsed is [TaoMarkdownBlock.Paragraph, TaoMarkdownBlock.Image, TaoMarkdownBlock.Paragraph, TaoMarkdownBlock.Image], "Pictures stand between the words");
        var remote = ((TaoMarkdownBlock.Image)parsed[1]).Picture;
        Check(remote.RemoteHost == "pics.example.org" && remote.Bytes() is null, "A remote picture is only an address");
        var written = ((TaoMarkdownBlock.Image)parsed[3]).Picture;
        Check(written.RemoteHost is null && written.Bytes()!.SequenceEqual(new byte[] { 1, 2, 3 }), "A picture in the text decodes in place");
        foreach (var address in new[] { "file:///c:/a.png", "data:image/png,plain", "data:image/png;base64,%%%", "\\\\host\\share\\a.png" })
            Check(new TaoMarkdownImage("", address) is { RemoteHost: null } picture && picture.Bytes() is null, $"{address} is unavailable");
        Check(TaoMarkdown.Parse("```\n![x](https://example.org/a.png)\n```").Blocks.Single() is TaoMarkdownBlock.Code, "Code keeps its text");
        Check(TaoMarkdown.Parse("\\![x] ![y]( ![z").Blocks.Single() is TaoMarkdownBlock.Paragraph, "An unfinished picture is text");
        var heavy = "![p](data:image/png;base64," + Convert.ToBase64String(new byte[300_000]) + ")\n\n**bold**";
        Check(TaoMarkdown.Parse(heavy).Blocks is [TaoMarkdownBlock.Image, TaoMarkdownBlock.Paragraph { Runs: [{ Style: TaoTextStyle.Bold }] }], "A picture's bytes do not make a text long");
    }

    private static void Streaming()
    {
        const string answer = "# Plan\n\nFirst **step** with a [link](https://example.org).\n\n- one\n- two\n\n```cs\nvar x = 1;\nvar y = 2;\n```\n\n> a quote\n\nThe *end* of it.";
        var stream = TaoMarkdown.Empty;
        for (var length = 1; length <= answer.Length; length++)
        {
            var before = stream;
            stream = TaoMarkdown.Parse(answer[..length], before);
            var whole = TaoMarkdown.Parse(answer[..length]);
            Check(stream.Blocks.Count == whole.Blocks.Count && stream.Blocks.Zip(whole.Blocks).All(pair => pair.First.SameAs(pair.Second) && pair.First.Start == pair.Second.Start),
                $"The first {length} characters read the same in pieces");
            for (var index = 0; index < stream.Reused; index++) Check(ReferenceEquals(before.Blocks[index], stream.Blocks[index]), "A finished block is read once");
        }
        Check(stream.Reused >= 6, "Only the last block is read again");
        Check(TaoMarkdown.Parse("Other *text*", stream).Reused == 0, "A replaced text starts over");
        Check(ReferenceEquals(TaoMarkdown.Parse(answer, stream), stream), "The same text is not read at all");
    }

    private static void Hostile()
    {
        var clock = System.Diagnostics.Stopwatch.StartNew();
        foreach (var piece in new[] { "*", "**", "***a", "_", "~~", "`", "``a", "[", "[a](", "![", "![a](", "![a](b", "<", "> ", ">", "|", "|-", "# ", "- ", "\\", "https://", "www.", "1. ", "\t", "(", ")", "~~~", "```\n", "a|b\n-|-\n", "\ud83d", "\0" })
            foreach (var count in new[] { 1, 2, 3, 200, 5000 })
                _ = TaoMarkdown.Parse(string.Concat(Enumerable.Repeat(piece, count)));
        _ = TaoMarkdown.Parse(string.Concat(Enumerable.Repeat("![a](", 400_000)));
        var random = new Random(7);
        const string alphabet = "*_`~[]()!<>|#-+\\ \n\ta1.:/hw";
        for (var round = 0; round < 3000; round++)
        {
            var text = new string(Enumerable.Range(0, random.Next(1, 120)).Select(_ => alphabet[random.Next(alphabet.Length)]).ToArray());
            var parsed = TaoMarkdown.Parse(text);
            _ = TaoMarkdown.Parse(text + "x", parsed);
        }
        Check(clock.Elapsed < TimeSpan.FromSeconds(30), $"Hostile text took {clock.Elapsed}");
    }

    private static void Code()
    {
        Check(TaoMarkdown.FencedCode("no code `here`") is null, "Inline code is not a block");
        Check(TaoMarkdown.FencedCode("a\n```py\nx = 1\n  y\n```\nb\n~~~\nz\n~~~") == "x = 1\n  y\n\nz", "Every block, an empty line between");
        Check(TaoMarkdown.FencedCode("```\nstill open") == "still open" && TaoMarkdown.FencedCode("```\n```") is null, "An open block counts, an empty one does not");
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Markdown: " + message); }
}
