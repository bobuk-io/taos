using System.Reflection;
using System.Text;
using System.Text.RegularExpressions;
using System.Xml.Linq;
using TaoWindows;

/**
 * docs/client.md "Strings": every word on a Windows screen comes from TaoText in English, Russian and Ukrainian. The client's own
 * sources, embedded in this check, are read for a literal that looks like words and for an id the table does not have.
 */
internal static partial class TaoStringsTests
{
    /** Not words of the interface: names, protocol codes, fonts, stored values, prompts, and errors only a broken build or server can raise. */
    private static readonly HashSet<string> Technical = new(StringComparer.Ordinal)
    {
        // Names.
        "We", "TaoS", "Tao Silence", "T", "Windows", "taos://invite?… or https://…/invite/…",
        // Values that are stored, compared or handed to Windows.
        "System", "Light", "Dark", "Default", "Assets", "Sounds", "Range", "Consolas", "Cascadia Mono, Consolas", "Segoe UI", "Data Source=:memory:", "TaoS portable check",
        "Not Found", "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store",
        "Ctrl+\0", "Bearer", "Accept", "Mozilla/5.0 (compatible; TaoS-LinkPreview)",
        // The broker's and the Rust core's own words, compared with.
        "account not found", "accepted subscription required", "device not found", "subscription not found", "invalid subscription transition", "replay detected",
        "invalid signature", "file not found", "this transfer QR has expired", "this transfer QR has no server address", "this transfer QR carries no key chain",
        // Why a signature or an order was refused: technical details after a translated line.
        "the signing key is not the one the account id names", "the signature does not verify under the signer's key", "a retired key, learned of more than 7 days ago",
        "a v1 envelope is read from history only", "the key bundle is malformed or does not verify under the signing key", "the order could not be checked",
        // Errors that mean a bug.
        "Account profile is not bound.", "The Rust core returned an empty message envelope.", "The Rust core returned an empty sync envelope.", "group not found",
        "A pending outgoing message has no text.", "The server omitted its message sequence.", "Unknown order question.", "Invalid queued We control.",
        "Invalid Mini App instance id.", "Missing event id.", "Unsupported Mini App bridge method.", "Could not open the TaoS main page.", "Unknown Rust core error.",
        // Prompts for the model.
        "Translate the supplied message into \0. Preserve its meaning, tone, names, and formatting. Return only the translation.",
        "Extract actionable tasks and any dates or deadlines from the supplied text. Reply in concise Markdown as a checklist. Do not invent tasks or dates. If there are no actionable tasks, say so.",
        // Translated by a table of its own next to it.
        TaoSystemClockLine, "Unpin Mini App", "Pin Mini App",
        "Files in Saved Messages become available to {0}: you can open them in the browser and show them to assistants. Your chats stay hidden from the server. Files already shared stay on the server when you turn this off.",
    };

    private const string TaoSystemClockLine = "This device's clock is off by \0 minutes. TaoS corrected for it; set the time in the system settings.";

    private static readonly HashSet<string> Attributes = new(StringComparer.Ordinal)
        { "Text", "Content", "Header", "PlaceholderText", "Title", "Description", "Label", "OnContent", "OffContent", "ToolTipService.ToolTip", "AutomationProperties.Name", "AutomationProperties.HelpText" };

    internal static void Run()
    {
        Table();
        Reader();
        var sources = Sources();
        Check(sources.Count > 100 && sources.ContainsKey("MainPage.xaml") && sources.ContainsKey("MainPage.xaml.cs"), "The client's sources are embedded");
        var ids = TaoText.Ids.ToHashSet(StringComparer.Ordinal);
        var problems = new List<string>();
        foreach (var (name, text) in sources)
        {
            if (name.EndsWith(".xaml", StringComparison.Ordinal)) Markup(name, text, ids, problems);
            else Code(name, text, ids, problems);
        }
        Check(problems.Count == 0, $"{problems.Count} words are not in TaoText:\n" + string.Join("\n", problems));
        Console.WriteLine($"Strings: {ids.Count} entries in three languages, and no other words in {sources.Count} client sources.");
    }

    /** Every entry has its three languages, with the same values in each. */
    private static void Table()
    {
        foreach (var id in TaoText.Ids)
        {
            var words = new[] { "en", "ru", "uk" }.Select(language => TaoText.In(language, id)).ToArray();
            Check(words.All(text => text.Trim().Length > 0), $"{id} lacks a language");
            var values = words.Select(text => string.Join(",", Placeholder().Matches(text).Select(match => match.Value).Distinct().Order(StringComparer.Ordinal))).Distinct().Count();
            Check(values == 1, $"{id} takes other values in another language");
            Check(!Cyrillic().IsMatch(words[0]), $"{id} is not English at its source");
        }
        foreach (var form in TaoText.Ids.Where(id => id.EndsWith("_few", StringComparison.Ordinal)))
            Check(TaoText.Ids.Contains(form[..^4] + "_one") && TaoText.Ids.Contains(form[..^4] + "_many"), $"{form} has all its plural forms");
        Check(TaoText.CountIn("ru", "tray_unread", 21) == "TaoS — 21 непрочитанное сообщение" && TaoText.CountIn("uk", "tray_unread", 3) == "TaoS — 3 непрочитані повідомлення"
            && TaoText.CountIn("en", "tray_unread", 1) == "TaoS — 1 unread message" && TaoText.CountIn("en", "tray_unread", 0) == "TaoS — 0 unread messages", "The tray counts");
        Check(string.Format(System.Globalization.CultureInfo.InvariantCulture, TaoText.In("ru", "voice_recording"), TimeSpan.FromSeconds(65)) == "Запись · 01:05", "The recording's clock");
    }

    /** The reader of C# literals this check stands on. */
    private static void Reader()
    {
        const string code = "// \"no\"\n/* \"no\" */ var a = \"one \\\"two\\\"\"; var b = $\"x {c.D(\"in ner\")} {e:g} y{{z}}\"; var d = '\"'; var f = @\"q \"\"r\"\"\"; var g = $@\"s {h}\"; var i = \"\";";
        var found = Literals(code).Select(literal => literal.Text).ToList();
        Check(found.SequenceEqual(["one \"two\"", "x \0 \0 y{z}", "in ner", "q \"r\"", "s \0", ""]), "Literals read: " + string.Join(" | ", found));
        var raw = "var a = \"\"\"\n  say \"hi\"\n  \"\"\"; var b = $$\"\"\"<{{c}}>{d}\"\"\"; var e = \"end\";";
        Check(Literals(raw).Select(literal => literal.Text).SequenceEqual(["\n  say \"hi\"\n  ", "<\0>{d}", "end"]), "Raw literals read");
        Check(LooksLikeWords("Save the file") && LooksLikeWords("Cancel") && LooksLikeWords("Retry…") && LooksLikeWords("\0 · not sent")
            && !LooksLikeWords("message_id") && !LooksLikeWords("SELECT a FROM b") && !LooksLikeWords("application/json") && !LooksLikeWords("\0 · \0"), "What looks like words");
        var problems = new List<string>();
        Code("MainPage.Test.cs", "x.Text = \"Try again\"; y.Text = TaoText.Get(\"no_such_id\");", TaoText.Ids.ToHashSet(StringComparer.Ordinal), problems);
        Markup("Test.xaml", "<Page xmlns='a' xmlns:local='b'><Button Content='Try again' /><Button Content='{local:TaoString Id=no_such_id}' /></Page>", [], problems);
        Check(problems.Count == 4, "A hard-coded word and an unknown id are both found");
    }

    private static void Markup(string name, string text, HashSet<string> ids, List<string> problems)
    {
        foreach (var element in XDocument.Parse(text).Descendants())
        {
            foreach (var attribute in element.Attributes())
            {
                var id = MarkupId().Match(attribute.Value);
                if (id.Success && !ids.Contains(id.Groups[1].Value)) problems.Add($"{name}: no entry {id.Groups[1].Value}");
                if (Attributes.Contains(attribute.Name.LocalName) && !attribute.Value.StartsWith('{') && Letters().IsMatch(attribute.Value) && !Technical.Contains(attribute.Value))
                    problems.Add($"{name}: {attribute.Name.LocalName}=\"{attribute.Value}\"");
            }
            foreach (var words in element.Nodes().OfType<XText>())
                if (Letters().IsMatch(words.Value)) problems.Add($"{name}: <{element.Name.LocalName}>{words.Value.Trim()}");
        }
    }

    private static void Code(string name, string text, HashSet<string> ids, List<string> problems)
    {
        foreach (Match use in Lookup().Matches(text))
        {
            var id = use.Groups[2].Value;
            foreach (var form in use.Groups[1].Value == "Count" ? new[] { id + "_one", id + "_few", id + "_many" } : [id])
                if (!ids.Contains(form)) problems.Add($"{name}: no entry {form}");
        }
        foreach (var (start, words) in Literals(text))
        {
            if (!LooksLikeWords(words) || Technical.Contains(words)) continue;
            var line = text[(text.LastIndexOf('\n', Math.Max(0, start - 1)) + 1)..start];
            // A table's own rows, and the English its lookups are written with.
            if (LocalTable().IsMatch(line) || TableRow().IsMatch(line)) continue;
            // An exception of the layers under the screen is a technical detail behind a translated line; the page's own are shown as they are.
            if (name.StartsWith("Tao", StringComparison.Ordinal) && Thrown().IsMatch(text[Math.Max(0, start - 160)..start])) continue;
            // The bridge script and the map page are documents, not words.
            if (words.Contains("=> {", StringComparison.Ordinal) || words.Contains("<!doctype", StringComparison.Ordinal) || words.StartsWith("<ItemsPanelTemplate", StringComparison.Ordinal)) continue;
            problems.Add($"{name}:{text.AsSpan(0, start).Count('\n') + 1}: \"{words}\"");
        }
    }

    private static bool LooksLikeWords(string text) => !Sql().IsMatch(text) && (TwoWords().IsMatch(text) || OneWord().IsMatch(text));

    private static Dictionary<string, string> Sources()
    {
        var assembly = Assembly.GetExecutingAssembly();
        var result = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var resource in assembly.GetManifestResourceNames().Where(resource => resource.StartsWith("source/", StringComparison.Ordinal)))
        {
            using var reader = new StreamReader(assembly.GetManifestResourceStream(resource)!, Encoding.UTF8);
            result[resource["source/".Length..]] = reader.ReadToEnd().Replace("\r\n", "\n", StringComparison.Ordinal);
        }
        return result;
    }

    /** Every string literal outside comments, with \0 for each value put into it; the literals inside those values follow it. */
    private static List<(int Start, string Text)> Literals(string code)
    {
        var found = new List<(int, string)>();
        var at = 0;
        while (at < code.Length)
        {
            if (Starts(code, at, "//")) { at = code.IndexOf('\n', at); if (at < 0) break; }
            else if (Starts(code, at, "/*")) at = code.IndexOf("*/", at, StringComparison.Ordinal) + 2;
            else if (code[at] == '\'') at = AfterCharacter(code, at);
            else if (IsLiteral(code, at)) at = Literal(code, at, found);
            else at++;
        }
        return found;
    }

    private static bool Starts(string code, int at, string text) => string.CompareOrdinal(code, at, text, 0, text.Length) == 0;

    private static int AfterCharacter(string code, int at)
    {
        var end = at + 1;
        while (end < code.Length && code[end] != '\'' && code[end] != '\n') end += code[end] == '\\' ? 2 : 1;
        return end + 1;
    }

    private static bool IsLiteral(string code, int at)
    {
        while (at < code.Length && code[at] is '$' or '@') at++;
        return at < code.Length && code[at] == '"';
    }

    private static int Literal(string code, int start, List<(int, string)> found)
    {
        var at = start;
        var dollars = 0;
        var verbatim = false;
        for (; code[at] is '$' or '@'; at++) { if (code[at] == '$') dollars++; else verbatim = true; }
        var quotes = 0;
        while (at + quotes < code.Length && code[at + quotes] == '"') quotes++;
        var slot = found.Count;
        found.Add((start, ""));
        if (quotes == 2 || (quotes > 2 && verbatim && quotes % 2 == 0)) return at + quotes; // Empty.
        var raw = quotes >= 3 && !verbatim;
        at += raw ? quotes : 1;
        var text = new StringBuilder();
        while (at < code.Length)
        {
            var next = code[at];
            if (raw && next == '"' && Starts(code, at, new string('"', quotes))) { at += quotes; break; }
            if (!raw && next == '"')
            {
                if (!verbatim || at + 1 >= code.Length || code[at + 1] != '"') { at++; break; }
                text.Append('"');
                at += 2;
            }
            else if (!raw && !verbatim && next == '\\')
            {
                text.Append(code[at + 1] switch { 'n' => '\n', 'r' => '\r', 't' => '\t', var other => other });
                at += 2;
            }
            else if (dollars > 0 && next is '{' or '}')
            {
                var run = 0;
                while (at + run < code.Length && code[at + run] == next) run++;
                if (raw ? run < dollars : run >= 2) { var kept = raw ? run : 2; text.Append(next, raw ? run : 1); at += kept; continue; }
                if (next == '}') { at += run; continue; }
                text.Append('\0');
                at = AfterValue(code, at + (raw ? run : 1), found) + (raw ? dollars : 1) - 1;
            }
            else { text.Append(next); at++; }
        }
        found[slot] = (start, text.ToString());
        return at;
    }

    /** Past the first brace that closes a value; the value's own braces, characters and literals are its own. */
    private static int AfterValue(string code, int at, List<(int, string)> found)
    {
        for (var depth = 1; at < code.Length;)
        {
            if (code[at] == '\'') at = AfterCharacter(code, at);
            else if (IsLiteral(code, at)) at = Literal(code, at, found);
            else
            {
                if (code[at] == '{') depth++;
                else if (code[at] == '}' && --depth == 0) return at + 1;
                at++;
            }
        }
        return at;
    }

    [GeneratedRegex(@"[A-Za-z]{2,}[^A-Za-z]* [^A-Za-z]*[A-Za-z]{2,}")] private static partial Regex TwoWords();
    [GeneratedRegex(@"^\W*[A-Z][a-z]+[^A-Za-z]*$")] private static partial Regex OneWord();
    [GeneratedRegex(@"^\W*(SELECT|INSERT|UPDATE|DELETE|CREATE|DROP|ALTER|PRAGMA|BEGIN|WITH|FROM|ON CONFLICT|INTEGER|WHERE|AND|ORDER BY|AS)\b|^tsl_\w+\(|^\.\w+ AS id$")] private static partial Regex Sql();
    [GeneratedRegex(@"\bTao(MiniApp|HistorySearch|FileVault)Text\.Get\([^;)]*$")] private static partial Regex LocalTable();
    [GeneratedRegex("^\\s*\\(\"(ru|uk)\", $|^\\s*\\(\"\\w+\", _\\) => $")] private static partial Regex TableRow();
    [GeneratedRegex("Exception\\(\\s*(\\w+ \\?\\? |[^\"\\n;]*\\? [^\"\\n;]*: )?$")] private static partial Regex Thrown();
    [GeneratedRegex("\\bTaoText\\.(Get|Count)\\(\"(\\w+)\"\\s*[,)]")] private static partial Regex Lookup();
    [GeneratedRegex(@"\{local:TaoString Id=(\w+)\}")] private static partial Regex MarkupId();
    [GeneratedRegex("[A-Za-z]{2}")] private static partial Regex Letters();
    [GeneratedRegex(@"\{\d[^}]*\}")] private static partial Regex Placeholder();
    [GeneratedRegex(@"\p{IsCyrillic}")] private static partial Regex Cyrillic();

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Strings: " + message); }
}
