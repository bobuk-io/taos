using System.Text;
using System.Text.RegularExpressions;

namespace TaoWindows;

[Flags]
internal enum TaoTextStyle { None = 0, Bold = 1, Italic = 2, Strike = 4, Code = 8 }

/** A run of one paragraph's text: how it looks and, for a link, where it goes (an address TaoLinkPolicy lets out). */
internal sealed record TaoTextRun(string Text, TaoTextStyle Style = TaoTextStyle.None, string? Link = null);

/**
 * One block of a message's text (docs/client-ui.md §4.9 "Markdown"). Start is where its source begins; Source is that text,
 * so two parses can tell which blocks are unchanged.
 */
internal abstract record TaoMarkdownBlock(int Start, string Source)
{
    internal sealed record Paragraph(int Start, string Source, IReadOnlyList<TaoTextRun> Runs) : TaoMarkdownBlock(Start, Source);
    internal sealed record Heading(int Start, string Source, int Level, IReadOnlyList<TaoTextRun> Runs) : TaoMarkdownBlock(Start, Source);
    internal sealed record Quote(int Start, string Source, IReadOnlyList<TaoMarkdownBlock> Blocks) : TaoMarkdownBlock(Start, Source);
    internal sealed record ListItem(int Start, string Source, string Marker, int Depth, IReadOnlyList<TaoTextRun> Runs) : TaoMarkdownBlock(Start, Source);
    internal sealed record Code(int Start, string Source, string? Language, string Text) : TaoMarkdownBlock(Start, Source);
    internal sealed record Table(int Start, string Source, IReadOnlyList<IReadOnlyList<IReadOnlyList<TaoTextRun>>> Rows) : TaoMarkdownBlock(Start, Source);
    internal sealed record Image(int Start, string Source, TaoMarkdownImage Picture) : TaoMarkdownBlock(Start, Source);
    internal sealed record Rule(int Start, string Source) : TaoMarkdownBlock(Start, Source);

    internal bool SameAs(TaoMarkdownBlock other) => GetType() == other.GetType() && Source == other.Source;
}

/**
 * A message's text as Markdown: the blocks Android draws (TaoMarkdown.kt), by the same rules, so a bot's answer reads the
 * same on both. Line breaks inside a paragraph are kept, as chats write them. Anything malformed stays the text it was, and
 * no input takes more than bounded nesting. A text that only grew, as a streamed answer does, keeps its finished blocks:
 * only the last one is read again.
 */
internal sealed class TaoMarkdown
{
    /** Longer texts are drawn as they are (docs/client-ui.md §4.9, the Mac's large-text thresholds). */
    internal const int MaxLength = 24_000;
    internal const int MaxLineBreaks = 240;
    private const int MaxNesting = 6;
    /** Brackets inside brackets a link may have; an unclosed run of them must not be scanned again from each. */
    internal const int MaxBrackets = 16;
    private const string Escapable = "\\`*_{}[]()#+-.!|~>";

    private static readonly RegexOptions Options = RegexOptions.CultureInvariant;
    private static readonly Regex HeadingLine = new(@"^(#{1,6})\s+(.*)$", Options);
    private static readonly Regex ItemLine = new(@"^(\s*)([-*+•]|\d{1,9}[.)])\s+(.*)$", Options);
    private static readonly Regex TableSeparator = new(@"^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$", RegexOptions.NonBacktracking | Options);
    private static readonly Regex FenceLine = new(@"^\s{0,3}(```+|~~~+)\s*([^`\s]*)\s*$", Options);
    /** Bounded, so that a run of unopenable addresses is not read to its end again from each. */
    private static readonly Regex BareUrl = new("\\G(?:https?://|www\\.)[^\\s<>\"]{1,2048}", RegexOptions.IgnoreCase | Options);

    internal static readonly TaoMarkdown Empty = new("", [], 0);

    private TaoMarkdown(string text, IReadOnlyList<TaoMarkdownBlock> blocks, int reused)
    {
        Text = text;
        Blocks = blocks;
        Reused = reused;
    }

    internal string Text { get; }
    internal IReadOnlyList<TaoMarkdownBlock> Blocks { get; }
    /** How many leading blocks came unread from the parse before. */
    internal int Reused { get; }

    internal static TaoMarkdown Parse(string source, TaoMarkdown? before = null)
    {
        var text = source.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n');
        if (before is not null && before.Text == text) return before;
        if (IsPlain(text) || IsLarge(text))
            return new(text, text.Length == 0 ? [] : [new TaoMarkdownBlock.Paragraph(0, text, [new(text)])], 0);
        // The last block may still change with what follows it; every block before it is closed.
        if (before is { Blocks.Count: > 1 } && before.Blocks[^1].Start is > 0 and var open
            && !IsPlain(before.Text) && !IsLarge(before.Text)
            && text.Length > open && text.AsSpan(0, open).SequenceEqual(before.Text.AsSpan(0, open)))
        {
            var kept = before.Blocks.TakeWhile(block => block.Start < open).ToList();
            var reused = kept.Count;
            kept.AddRange(ReadBlocks(text[open..], open, 0));
            return new(text, kept, reused);
        }
        return new(text, ReadBlocks(text, 0, 0), 0);
    }

    /** True when the text needs no Markdown at all: drawn as one plain run. */
    internal static bool IsPlain(string text)
    {
        if (text.AsSpan().IndexOfAny("*_`#>[|~+") >= 0 || text.Contains("://", StringComparison.Ordinal)
            || text.Contains("www.", StringComparison.OrdinalIgnoreCase)) return false;
        foreach (var line in text.AsSpan().EnumerateLines())
        {
            var trimmed = line.TrimStart();
            if (trimmed.Length > 0 && (char.IsAsciiDigit(trimmed[0]) || trimmed[0] is '-' or '•')) return false;
        }
        return true;
    }

    /** Over the thresholds, not counting the pictures written into the text. */
    internal static bool IsLarge(string text)
    {
        if (text.AsSpan().Count('\n') > MaxLineBreaks) return true;
        if (text.Length <= MaxLength / 4) return false;
        var pictures = text.Contains("](data:", StringComparison.OrdinalIgnoreCase) || text.Contains("](<data:", StringComparison.OrdinalIgnoreCase)
            ? TaoMarkdownImage.Split(text).Where(part => part.Image is not null).Sum(part => part.Source.Length)
            : 0;
        return text.Length - pictures > MaxLength / 4 && Encoding.UTF8.GetByteCount(text) - pictures > MaxLength;
    }

    /** The text of every fenced block, joined by an empty line; null when there is none ("Copy Code"). An open fence counts. */
    internal static string? FencedCode(string source)
    {
        var found = new List<string>();
        List<string>? open = null;
        var marker = "";
        foreach (var line in source.ReplaceLineEndings("\n").Split('\n'))
        {
            var trimmed = line.Trim();
            if (open is null)
            {
                if (!trimmed.StartsWith("```", StringComparison.Ordinal) && !trimmed.StartsWith("~~~", StringComparison.Ordinal)) continue;
                marker = trimmed[..3];
                open = [];
            }
            else if (trimmed.StartsWith(marker, StringComparison.Ordinal))
            {
                found.Add(string.Join('\n', open));
                open = null;
            }
            else open.Add(line);
        }
        if (open is not null) found.Add(string.Join('\n', open));
        found.RemoveAll(string.IsNullOrWhiteSpace);
        return found.Count == 0 ? null : string.Join("\n\n", found);
    }

    // ---- blocks ----

    private static List<TaoMarkdownBlock> ReadBlocks(string text, int offset, int nesting)
    {
        var blocks = new List<TaoMarkdownBlock>();
        var lines = text.Split('\n');
        var starts = new int[lines.Length + 1];
        for (var line = 0; line < lines.Length; line++) starts[line + 1] = starts[line] + lines[line].Length + 1;
        var paragraph = -1;

        string Source(int from, int to) => string.Join('\n', lines[from..to]);
        void Flush(int to)
        {
            if (paragraph < 0) return;
            AddText(blocks, offset + starts[paragraph], Source(paragraph, to), runs: null);
            paragraph = -1;
        }

        var index = 0;
        while (index < lines.Length)
        {
            var line = lines[index];
            var first = index;
            if (string.IsNullOrWhiteSpace(line)) { Flush(index); index++; continue; }
            // A picture's address can be megabytes long and is no other block.
            if (line.Length > MaxLength) { if (paragraph < 0) paragraph = index; index++; continue; }
            if (FenceLine.Match(line) is { Success: true } fence)
            {
                Flush(index);
                var marker = fence.Groups[1].Value;
                index++;
                while (index < lines.Length && !lines[index].AsSpan().TrimStart().StartsWith(marker, StringComparison.Ordinal)) index++;
                var code = Source(first + 1, index);
                if (index < lines.Length) index++;
                blocks.Add(new TaoMarkdownBlock.Code(offset + starts[first], Source(first, index), fence.Groups[2].Length == 0 ? null : fence.Groups[2].Value, code));
                continue;
            }
            if (HeadingLine.Match(line) is { Success: true } heading)
            {
                Flush(index);
                var title = heading.Groups[2].Value.TrimEnd();
                var bare = title.TrimEnd('#');
                if (bare.Length == 0 || char.IsWhiteSpace(bare[^1])) title = bare.TrimEnd();
                blocks.Add(new TaoMarkdownBlock.Heading(offset + starts[first], line, heading.Groups[1].Length, Inline(title)));
                index++;
                continue;
            }
            if (paragraph < 0 && IsRule(line)) { blocks.Add(new TaoMarkdownBlock.Rule(offset + starts[first], line)); index++; continue; }
            if (nesting < MaxNesting && IsQuoted(line))
            {
                Flush(index);
                var quoted = new StringBuilder();
                while (index < lines.Length && IsQuoted(lines[index]))
                {
                    var inner = lines[index].AsSpan().TrimStart()[1..];
                    if (inner is [' ', ..]) inner = inner[1..];
                    if (index > first) quoted.Append('\n');
                    quoted.Append(inner);
                    index++;
                }
                blocks.Add(new TaoMarkdownBlock.Quote(offset + starts[first], Source(first, index), ReadBlocks(quoted.ToString(), 0, nesting + 1)));
                continue;
            }
            if (line.Contains('|') && index + 1 < lines.Length && lines[index + 1].Contains('-') && lines[index + 1].Length <= MaxLength
                && TableSeparator.IsMatch(lines[index + 1]))
            {
                Flush(index);
                var header = Cells(line);
                index += 2;
                var rows = new List<IReadOnlyList<IReadOnlyList<TaoTextRun>>> { header.Select(cell => Inline(cell)).ToList() };
                while (index < lines.Length && lines[index].Contains('|'))
                {
                    var cells = Cells(lines[index++]);
                    rows.Add(Enumerable.Range(0, header.Count).Select(column => Inline(column < cells.Count ? cells[column] : "")).ToList());
                }
                blocks.Add(new TaoMarkdownBlock.Table(offset + starts[first], Source(first, index), rows));
                continue;
            }
            if (ItemLine.Match(line) is { Success: true } item)
            {
                Flush(index);
                var depth = Math.Min(item.Groups[1].Value.Replace("\t", "    ", StringComparison.Ordinal).Length / 2, 4);
                var marker = char.IsAsciiDigit(item.Groups[2].Value[0]) ? item.Groups[2].Value[..^1] + "." : "•";
                var body = new StringBuilder(item.Groups[3].Value);
                index++;
                // An indented line that starts no item of its own continues this one.
                while (index < lines.Length && lines[index].StartsWith("  ", StringComparison.Ordinal) && !string.IsNullOrWhiteSpace(lines[index])
                    && lines[index].Length <= MaxLength && !ItemLine.IsMatch(lines[index]) && !FenceLine.IsMatch(lines[index]))
                    body.Append('\n').Append(lines[index++].Trim());
                AddText(blocks, offset + starts[first], body.ToString(),
                    runs => new TaoMarkdownBlock.ListItem(offset + starts[first], Source(first, index), marker, depth, runs));
                continue;
            }
            if (paragraph < 0) paragraph = index;
            index++;
        }
        Flush(lines.Length);
        return blocks;
    }

    /** A paragraph's or a list item's text, its pictures taken out as blocks of their own. */
    private static void AddText(List<TaoMarkdownBlock> blocks, int start, string text, Func<IReadOnlyList<TaoTextRun>, TaoMarkdownBlock>? runs)
    {
        foreach (var part in TaoMarkdownImage.Split(text))
        {
            if (part.Image is not null) { blocks.Add(new TaoMarkdownBlock.Image(start, part.Source, part.Image)); continue; }
            var words = part.Source.Trim('\n');
            if (string.IsNullOrWhiteSpace(words)) continue;
            blocks.Add(runs is null ? new TaoMarkdownBlock.Paragraph(start, words, Inline(words)) : runs(Inline(words)));
            runs = null; // What follows a picture inside an item is a paragraph under it.
        }
    }

    private static bool IsQuoted(string line) => line.AsSpan().TrimStart() is ['>', ..];

    private static bool IsRule(string line)
    {
        var mark = line.AsSpan().Trim();
        if (mark.Length < 3 || mark[0] is not ('-' or '*' or '_')) return false;
        var count = 0;
        foreach (var character in mark)
        {
            if (character == mark[0]) count++;
            else if (!char.IsWhiteSpace(character)) return false;
        }
        return count >= 3;
    }

    private static List<string> Cells(string line)
    {
        var row = line.Trim();
        if (row.StartsWith('|')) row = row[1..];
        if (row.EndsWith('|') && !row.EndsWith("\\|", StringComparison.Ordinal)) row = row[..^1];
        var cells = new List<string>();
        var cell = new StringBuilder();
        for (var index = 0; index < row.Length; index++)
        {
            if (row[index] == '\\' && index + 1 < row.Length && row[index + 1] == '|') { cell.Append('|'); index++; }
            else if (row[index] == '|') { cells.Add(cell.ToString().Trim()); cell.Clear(); }
            else cell.Append(row[index]);
        }
        cells.Add(cell.ToString().Trim());
        return cells;
    }

    // ---- inline ----

    /** Bold, italic, strikethrough, code, links and bare addresses; anything unfinished stays as typed. */
    internal static IReadOnlyList<TaoTextRun> Inline(string text)
    {
        var runs = new List<TaoTextRun>();
        AppendInline(runs, text, TaoTextStyle.None, null, 0);
        return runs;
    }

    private static void AppendInline(List<TaoTextRun> runs, string text, TaoTextStyle style, string? link, int nesting)
    {
        var plain = new StringBuilder();
        void Flush()
        {
            if (plain.Length == 0) return;
            runs.Add(new(plain.ToString(), style, link));
            plain.Clear();
        }

        var index = 0;
        while (index < text.Length)
        {
            var character = text[index];
            if (character == '\\' && index + 1 < text.Length && Escapable.Contains(text[index + 1]))
            {
                plain.Append(text[index + 1]);
                index += 2;
                continue;
            }
            if (character == '`')
            {
                var run = 1;
                while (index + run < text.Length && text[index + run] == '`') run++;
                var end = ClosingBackticks(text, run, index + run);
                if (end > index + run)
                {
                    Flush();
                    var code = text[(index + run)..end];
                    runs.Add(new(string.IsNullOrWhiteSpace(code) ? code : code.Trim(), style | TaoTextStyle.Code, link));
                    index = end + run;
                    continue;
                }
                plain.Append('`', run);
                index += run;
                continue;
            }
            if (nesting < MaxNesting && index + 2 < text.Length && character is '*' or '_' or '~' && text[index + 1] == character
                && !char.IsWhiteSpace(text[index + 2]) && (character != '_' || !WordBefore(text, index)))
            {
                var end = text.IndexOf(new string(character, 2), index + 3, StringComparison.Ordinal);
                // "***both***": the run closes at its last two marks.
                while (end >= 0 && end + 2 < text.Length && text[end + 2] == character) end++;
                if (end > 0)
                {
                    Flush();
                    AppendInline(runs, text[(index + 2)..end], style | (character == '~' ? TaoTextStyle.Strike : TaoTextStyle.Bold), link, nesting + 1);
                    index = end + 2;
                    continue;
                }
            }
            if (nesting < MaxNesting && character is '*' or '_' && index + 1 < text.Length && !char.IsWhiteSpace(text[index + 1])
                && text[index + 1] != character && !WordBefore(text, index))
            {
                var end = text.IndexOf(character, index + 1);
                while (end > 0 && (char.IsWhiteSpace(text[end - 1]) || (character == '_' && end + 1 < text.Length && char.IsLetterOrDigit(text[end + 1]))))
                    end = text.IndexOf(character, end + 1);
                if (end > index + 1)
                {
                    Flush();
                    AppendInline(runs, text[(index + 1)..end], style | TaoTextStyle.Italic, link, nesting + 1);
                    index = end + 1;
                    continue;
                }
            }
            if (link is null && nesting < MaxNesting && character == '[' && ReadLink(text, index) is { } found)
            {
                Flush();
                AppendInline(runs, found.Label, style, found.Target, nesting + 1);
                index = found.After;
                continue;
            }
            if (link is null && character == '<' && text.IndexOf('>', index + 1) is var close and > 0 && close - index <= 2048
                && TaoLinkPolicy.Of(text[(index + 1)..close]) != TaoLinkKind.Blocked)
            {
                Flush();
                runs.Add(new(text[(index + 1)..close], style, text[(index + 1)..close]));
                index = close + 1;
                continue;
            }
            if (link is null && character is 'h' or 'H' or 'w' or 'W' && !WordBefore(text, index)
                && BareUrl.Match(text, index) is { Success: true } bare && WithoutTrailingMarks(bare.Value) is { Length: > 7 } address)
            {
                var full = address.StartsWith("www.", StringComparison.OrdinalIgnoreCase) ? "https://" + address : address;
                if (TaoLinkPolicy.Of(full) == TaoLinkKind.Outside)
                {
                    Flush();
                    runs.Add(new(address, style, full));
                    index += address.Length;
                    continue;
                }
            }
            plain.Append(character);
            index++;
        }
        Flush();
    }

    private static bool WordBefore(string text, int index) => index > 0 && char.IsLetterOrDigit(text[index - 1]);

    private static int ClosingBackticks(string text, int run, int from)
    {
        for (var index = text.IndexOf('`', from); index >= 0; index = text.IndexOf('`', index))
        {
            var length = 1;
            while (index + length < text.Length && text[index + length] == '`') length++;
            if (length == run) return index;
            index += length;
            if (index >= text.Length) break;
        }
        return -1;
    }

    /** `[label](address "title")` at <paramref name="index"/> when the address may be opened; null leaves it as typed. */
    private static (string Label, string Target, int After)? ReadLink(string text, int index)
    {
        var depth = 0;
        var close = -1;
        for (var at = index; at < text.Length; at++)
        {
            if (text[at] == '\\') { at++; continue; }
            if (text[at] == '[') { if (++depth > MaxBrackets) return null; }
            else if (text[at] == ']' && --depth == 0) { close = at; break; }
        }
        if (close <= index + 1 || close + 1 >= text.Length || text[close + 1] != '(') return null;
        var end = TaoMarkdownImage.ClosingParenthesis(text, close + 2);
        if (end < 0 || TaoMarkdownImage.Destination(text[(close + 2)..end]) is not { } target) return null;
        return TaoLinkPolicy.Of(target) == TaoLinkKind.Blocked ? null : (text[(index + 1)..close], target, end + 1);
    }

    /** A sentence's punctuation after an address is not the address; a closing bracket is, when it was opened inside. */
    private static string WithoutTrailingMarks(string address)
    {
        var end = address.Length;
        while (end > 0)
        {
            var last = address[end - 1];
            if (last is '.' or ',' or ';' or ':' or '!' or '?' or '\'' or '’' or '”' or '»' or '*' or '_' or '~' or '`' or '|') end--;
            else if (last is ')' or ']' && address.AsSpan(0, end).Count(last) > address.AsSpan(0, end).Count(last == ')' ? '(' : '[')) end--;
            else break;
        }
        return address[..end];
    }
}

internal enum TaoLinkKind
{
    /** Does nothing: file:, smb:, ssh:, javascript: and everything else a message could try. */
    Blocked,
    /** http(s) with a host, or mailto: opens with the system. */
    Outside,
    /** taos: goes to this app's own link handling, which asks or only shows (docs/client.md "Links"). */
    App,
}

/** docs/client.md "`taos://` links in message text": what a link in a message may do. */
internal static class TaoLinkPolicy
{
    internal static TaoLinkKind Of(string address)
    {
        if (address.Length > 8192 || !Uri.TryCreate(address, UriKind.Absolute, out var uri)) return TaoLinkKind.Blocked;
        return uri.Scheme.ToLowerInvariant() switch
        {
            "http" or "https" => uri.Host.Length > 0 ? TaoLinkKind.Outside : TaoLinkKind.Blocked,
            "mailto" => TaoLinkKind.Outside,
            "taos" => TaoLinkKind.App,
            _ => TaoLinkKind.Blocked,
        };
    }
}

/**
 * One `![alt](source)` of a message (docs/client.md "Inline images"): a `data:…;base64` picture is in the message and
 * draws in place; an http(s) one is never fetched and stands behind "Show image · host", which opens the browser; anything
 * else is unavailable.
 */
internal sealed record TaoMarkdownImage(string AltText, string Address)
{
    internal const int MaxDataLength = 16 * 1024 * 1024;
    private const int MaxAltLength = 1024;

    internal bool IsData => Address.StartsWith("data:", StringComparison.OrdinalIgnoreCase);

    /** The host of a remote picture this app never fetches by itself; null for any other source. */
    internal string? RemoteHost =>
        !IsData && Uri.TryCreate(Address, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https" && uri.Host.Length > 0 ? uri.Host : null;

    internal byte[]? Bytes()
    {
        var comma = Address.IndexOf(',');
        if (!IsData || comma < 0 || Address.Length > MaxDataLength
            || !Address.AsSpan(0, comma).Contains(";base64", StringComparison.OrdinalIgnoreCase)) return null;
        try { return Convert.FromBase64String(Address[(comma + 1)..]); }
        catch (FormatException) { return null; }
    }

    /** The text cut into words and pictures, in order; Source is each part as it was written. */
    internal static IReadOnlyList<(string Source, TaoMarkdownImage? Image)> Split(string source)
    {
        var parts = new List<(string, TaoMarkdownImage?)>();
        var words = 0;
        for (var marker = source.IndexOf("![", StringComparison.Ordinal); marker >= 0; marker = source.IndexOf("![", marker, StringComparison.Ordinal))
        {
            var altEnd = Escaped(source, marker) ? -1 : AltEnd(source, marker + 2);
            if (altEnd > 0 && altEnd + 1 < source.Length && source[altEnd + 1] == '('
                && ClosingParenthesis(source, altEnd + 2) is var end and > 0
                && Destination(source[(altEnd + 2)..end]) is { } address)
            {
                if (marker > words) parts.Add((source[words..marker], null));
                parts.Add((source[marker..(end + 1)], new(source[(marker + 2)..altEnd], address)));
                marker = words = end + 1;
            }
            else marker += 2;
            if (marker >= source.Length) break;
        }
        if (words < source.Length) parts.Add((source[words..], null));
        return parts;
    }

    private static int AltEnd(string source, int from)
    {
        var limit = Math.Min(source.Length, from + MaxAltLength);
        for (var index = from; index < limit; index++)
        {
            if (source[index] == '\\') index++;
            else if (source[index] == ']') return index;
        }
        return -1;
    }

    /** The bracket that closes the one opened just before <paramref name="from"/>, or -1. */
    internal static int ClosingParenthesis(string source, int from)
    {
        var depth = 0;
        for (var index = from; index < source.Length; index++)
        {
            switch (source[index])
            {
                case '\\': index++; break;
                case '(':
                    if (++depth > TaoMarkdown.MaxBrackets) return -1;
                    break;
                case ')' when depth == 0: return index;
                case ')': depth--; break;
            }
        }
        return -1;
    }

    /** The address in `address "title"` or `<address>`; null when there is none. */
    internal static string? Destination(string inside)
    {
        var trimmed = inside.Trim();
        if (trimmed.StartsWith('<') && trimmed.IndexOf('>') is var close and > 0) return close == 1 ? null : trimmed[1..close];
        var end = trimmed.AsSpan().IndexOfAny(" \t\n");
        if (end >= 0) trimmed = trimmed[..end];
        return trimmed.Length == 0 ? null : trimmed;
    }

    private static bool Escaped(string source, int index)
    {
        var slashes = 0;
        while (index - slashes > 0 && source[index - slashes - 1] == '\\') slashes++;
        return slashes % 2 == 1;
    }
}
