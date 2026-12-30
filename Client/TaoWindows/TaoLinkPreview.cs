using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace TaoWindows;

/** docs/client.md "Link previews", "Which link". The shared vectors' `candidates`. */
internal static class TaoLinkCandidate
{
    private static readonly TimeSpan Patience = TimeSpan.FromMilliseconds(500);
    private static readonly Regex Fenced = new(@"```[\s\S]*?(?:```|$)", RegexOptions.CultureInvariant, Patience);
    private static readonly Regex InlineCode = new(@"(`+)[\s\S]*?\1", RegexOptions.CultureInvariant, Patience);
    private static readonly Regex MarkdownImage = new(@"!\[[^\]]*\]\([^)\s]*\)", RegexOptions.CultureInvariant, Patience);
    private static readonly Regex MarkdownLink = new(@"\[[^\]]*\]\(([^)\s]+)\)", RegexOptions.CultureInvariant, Patience);
    private static readonly Regex Bare = new("https://[^\\s<>\"]+", RegexOptions.CultureInvariant, Patience);
    private static readonly string[] LocalSuffixes = [".local", ".internal", ".lan", ".home.arpa"];

    /** The first qualifying link of <paramref name="text"/>, or null. */
    internal static string? First(string text)
    {
        if (!text.Contains("https://", StringComparison.Ordinal)) return null;
        try
        {
            var working = Mask(Mask(Mask(text, Fenced), InlineCode), MarkdownImage);
            var found = new List<(int At, string Url)>();
            foreach (Match match in MarkdownLink.Matches(working)) found.Add((match.Index, match.Groups[1].Value));
            working = Mask(working, MarkdownLink);
            foreach (Match match in Bare.Matches(working)) found.Add((match.Index, Trim(match.Value)));
            return found.OrderBy(link => link.At).Select(link => link.Url).FirstOrDefault(Qualifies);
        }
        catch (RegexMatchTimeoutException) { return null; } // A text made to be slow has no preview.
    }

    private static string Mask(string text, Regex pattern) => pattern.Replace(text, match => new string(' ', match.Length));

    private static string Trim(string url)
    {
        while (url.Length > 0)
        {
            var last = url[^1];
            if (".,:;!?'\"".Contains(last) || (last == ')' && url.Count(c => c == '(') < url.Count(c => c == ')'))) url = url[..^1];
            else break;
        }
        return url;
    }

    /** The host of an `https://` link that may be previewed, lower case without a trailing dot; null otherwise. */
    internal static string? PreviewHost(string url)
    {
        const string scheme = "https://";
        if (url.Length > 2048 || !url.StartsWith(scheme, StringComparison.Ordinal)) return null;
        var end = url.IndexOfAny(['/', '?', '#', '\\'], scheme.Length);
        var authority = end < 0 ? url[scheme.Length..] : url[scheme.Length..end];
        if (authority.Contains('@') || authority.StartsWith('[')) return null;
        var colon = authority.LastIndexOf(':');
        if (colon >= 0)
        {
            if (authority[(colon + 1)..] != "443") return null;
            authority = authority[..colon];
        }
        var host = authority.ToLowerInvariant().TrimEnd('.');
        if (host.Length == 0 || IPAddress.TryParse(host, out _)) return null;
        var labels = host.Split('.');
        if (labels.Length < 2 || labels.Any(label => label.Length == 0)) return null;
        return host == "localhost" || LocalSuffixes.Any(suffix => host.EndsWith(suffix, StringComparison.Ordinal)) ? null : host;
    }

    internal static bool Qualifies(string url) => PreviewHost(url) is not null;

    /** The domain line of a card: the link's own host, never what the page calls itself. */
    internal static string DisplayHost(string url)
    {
        var host = PreviewHost(url) ?? url;
        return host.StartsWith("www.", StringComparison.Ordinal) ? host[4..] : host;
    }
}

/** A YouTube video a link points at (the vectors' `youtube`); `http://` counts for the player, never for a card. */
internal sealed record TaoYouTubeLink(string Id, int? Start)
{
    /** A day: a longer start, or one too large to count, is no start. */
    private const long MostSeconds = 24 * 3600;
    private static readonly HashSet<string> Hosts = new(StringComparer.Ordinal)
        { "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtube-nocookie.com", "www.youtube-nocookie.com" };

    internal string WatchAddress => "https://www.youtube.com/watch?v=" + Id + (Start is { } start ? $"&t={start}s" : "");

    /** "1:30", "1:02:03"; null without a start. */
    internal string? StartLabel => Start is not > 0 ? null
        : Start >= 3600 ? $"{Start / 3600}:{Start % 3600 / 60:00}:{Start % 60:00}" : $"{Start / 60}:{Start % 60:00}";

    internal static TaoYouTubeLink? Parse(string url)
    {
        var schemeEnd = url.IndexOf("://", StringComparison.Ordinal);
        if (schemeEnd < 0 || url.Length > 4096 || url[..schemeEnd].ToLowerInvariant() is not ("http" or "https")) return null;
        var rest = url[(schemeEnd + 3)..];
        var fragment = rest.IndexOf('#');
        if (fragment >= 0) rest = rest[..fragment];
        var question = rest.IndexOf('?');
        var query = question < 0 ? "" : rest[(question + 1)..];
        if (question >= 0) rest = rest[..question];
        var slash = rest.IndexOf('/');
        var path = slash < 0 ? "" : rest[slash..];
        var host = (slash < 0 ? rest : rest[..slash]).ToLowerInvariant();
        host = host[(host.LastIndexOf('@') + 1)..];
        var colon = host.LastIndexOf(':');
        if (colon >= 0) host = host[..colon];
        var items = Query(query);
        var segments = path.Split('/', StringSplitOptions.RemoveEmptyEntries);
        string? video = null;
        if (host == "youtu.be") video = segments.Length == 1 ? segments[0] : null;
        else if (Hosts.Contains(host))
            video = path == "/watch" ? items.GetValueOrDefault("v")
                : segments.Length == 2 && segments[0] is "shorts" or "live" or "embed" ? segments[1] : null;
        if (video is not { Length: 11 } || !video.All(c => char.IsAsciiLetterOrDigit(c) || c is '_' or '-')) return null;
        return new(video, StartSeconds(items.GetValueOrDefault("t") ?? items.GetValueOrDefault("start")));
    }

    private static Dictionary<string, string> Query(string query)
    {
        var items = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var pair in query.Split('&'))
        {
            var equals = pair.IndexOf('=');
            if (equals < 0 || equals == pair.Length - 1) continue;
            items.TryAdd(Uri.UnescapeDataString(pair[..equals].Replace('+', ' ')), Uri.UnescapeDataString(pair[(equals + 1)..].Replace('+', ' ')));
        }
        return items;
    }

    /** `90`, `90s`, `1m30s`, `1h2m3s`: hours, minutes and seconds, each at most once and in this order. */
    private static int? StartSeconds(string? value)
    {
        if (string.IsNullOrEmpty(value)) return null;
        if (value.All(char.IsAsciiDigit)) return Number(value) is { } plain && plain <= MostSeconds ? (int)plain : null;
        long total = 0;
        var from = 0;
        var rank = 0;
        for (var index = 0; index < value.Length; index++)
        {
            if (char.IsAsciiDigit(value[index])) continue;
            var (unit, seconds) = value[index] switch { 'h' => (1, 3600L), 'm' => (2, 60L), 's' => (3, 1L), _ => (0, 0L) };
            if (unit <= rank || index == from || Number(value[from..index]) is not { } number) return null;
            total += number * seconds; // At most a day times an hour each: no overflow.
            rank = unit;
            from = index + 1;
        }
        return from == value.Length && total <= MostSeconds ? (int)total : null;
    }

    /** Null for a number past a day of seconds, however long it is written. */
    private static long? Number(string digits) =>
        long.TryParse(digits, NumberStyles.None, CultureInfo.InvariantCulture, out var number) && number <= MostSeconds ? number : null;
}

/** What a page says about itself (the vectors' `html`). */
internal sealed record TaoPageFields(string? Title, string? Description, string? SiteName, string? Image);

internal static class TaoLinkPreviewHtml
{
    private static readonly TimeSpan Patience = TimeSpan.FromSeconds(1);
    private static readonly Regex Meta = new(@"<meta\b([^>]*)>", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, Patience);
    private static readonly Regex Attribute = new("([a-zA-Z_:-]+)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'>]+))", RegexOptions.CultureInvariant, Patience);
    private static readonly Regex TitleTag = new(@"<title\b[^>]*>([\s\S]*?)</title>", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, Patience);
    private static readonly Regex Entity = new("&(#[0-9]+|#[xX][0-9a-fA-F]+|amp|lt|gt|quot|apos|nbsp);", RegexOptions.CultureInvariant, Patience);
    private static readonly Regex Spaces = new(@"\s+", RegexOptions.CultureInvariant, Patience);

    internal static TaoPageFields Parse(string html, Uri page)
    {
        try
        {
            var end = html.IndexOf("</head>", StringComparison.OrdinalIgnoreCase);
            var head = end < 0 ? html : html[..end];
            var metas = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (Match match in Meta.Matches(head))
            {
                var values = new Dictionary<string, string>(StringComparer.Ordinal);
                foreach (Match attribute in Attribute.Matches(match.Groups[1].Value))
                    values[attribute.Groups[1].Value.ToLowerInvariant()] =
                        attribute.Groups.Cast<Group>().Skip(2).FirstOrDefault(group => group.Success)?.Value ?? "";
                var key = (values.GetValueOrDefault("property") ?? values.GetValueOrDefault("name") ?? "").ToLowerInvariant();
                if (key.Length > 0 && values.TryGetValue("content", out var content) && !string.IsNullOrWhiteSpace(content)) metas.TryAdd(key, content);
            }
            string? First(params string[] keys) => keys.Select(key => metas.GetValueOrDefault(key)).FirstOrDefault(value => value is not null);
            var title = First("og:title", "twitter:title");
            if (title is null && TitleTag.Match(head) is { Success: true } tag && !string.IsNullOrWhiteSpace(tag.Groups[1].Value)) title = tag.Groups[1].Value;
            string? image = null;
            if (First("og:image:secure_url", "og:image", "twitter:image") is { } raw
                && Uri.TryCreate(page, Decode(raw).Trim(), out var address) && address.Scheme == Uri.UriSchemeHttps) image = address.AbsoluteUri;
            return new(Clean(title, 200), Clean(First("og:description", "twitter:description", "description"), 300), Clean(First("og:site_name"), 100), image);
        }
        catch (RegexMatchTimeoutException) { return new(null, null, null, null); }
    }

    private static string Decode(string value) => Entity.Replace(value, match =>
    {
        var name = match.Groups[1].Value;
        if (name[0] != '#') return name switch { "amp" => "&", "lt" => "<", "gt" => ">", "quot" => "\"", "apos" => "'", _ => "\u00A0" };
        var hex = name[1] is 'x' or 'X';
        return uint.TryParse(hex ? name.AsSpan(2) : name.AsSpan(1), hex ? NumberStyles.AllowHexSpecifier : NumberStyles.None, CultureInfo.InvariantCulture, out var number)
            && Rune.IsValid(number) ? new Rune(number).ToString() : match.Value;
    });

    /** Entities decoded, spaces folded, cut to <paramref name="limit"/> code points with an ellipsis; null for nothing. */
    internal static string? Clean(string? value, int limit)
    {
        if (value is null) return null;
        var text = Spaces.Replace(Decode(value), " ").Trim();
        if (text.Length == 0) return null;
        var runes = text.EnumerateRunes().ToList();
        return runes.Count <= limit ? text : string.Concat(runes.Take(limit - 1)).TrimEnd() + "…";
    }
}

/** docs/client.md "Public addresses only" (the vectors' `addresses`). */
internal static class TaoPublicAddress
{
    internal static bool IsPublic(IPAddress address)
    {
        var bytes = address.GetAddressBytes();
        return address.AddressFamily switch
        {
            AddressFamily.InterNetwork => IsPublicV4(bytes),
            AddressFamily.InterNetworkV6 => IsPublicV6(bytes),
            _ => false,
        };
    }

    private static bool IsPublicV4(ReadOnlySpan<byte> b)
    {
        if (b[0] is 0 or 10 or 127 or >= 224) return false;
        if (b[0] == 100 && b[1] is >= 64 and <= 127) return false;
        if (b[0] == 169 && b[1] == 254) return false;
        if (b[0] == 172 && b[1] is >= 16 and <= 31) return false;
        if (b[0] == 192 && (b[1] == 168 || (b[1] == 0 && b[2] == 0))) return false;
        return !(b[0] == 198 && b[1] is 18 or 19);
    }

    private static bool IsPublicV6(ReadOnlySpan<byte> b)
    {
        if ((b[0] & 0xFE) == 0xFC || b[0] == 0xFF) return false;
        if (b[0] == 0xFE && (b[1] & 0xC0) is 0x80 or 0xC0) return false;
        // An IPv4 address inside goes by the IPv4 rules; "::" and "::1" fall out there as 0.0.0.0/8.
        if (Zero(b[..12]) || (Zero(b[..10]) && b[10] == 0xFF && b[11] == 0xFF)) return IsPublicV4(b[12..]);
        if (b[0] == 0 && b[1] == 0x64 && b[2] == 0xFF && b[3] == 0x9B && Zero(b[4..12])) return IsPublicV4(b[12..]);
        return !(b[0] == 0x20 && b[1] == 0x02) || IsPublicV4(b[2..6]);
    }

    private static bool Zero(ReadOnlySpan<byte> bytes) => bytes.IndexOfAnyExcept((byte)0) < 0;
}

/** One link's card, as it is kept. Times are Unix milliseconds. */
internal sealed record TaoLinkPreview(string Url, long FetchedAt)
{
    public string? Title { get; init; }
    public string? Description { get; init; }
    /** A JPEG of at most 600 px, made here from what the site sent. */
    public byte[]? Image { get; init; }
    public int ImageWidth { get; init; }
    public int ImageHeight { get; init; }
    public string? Author { get; init; }
    public string? YouTubeId { get; init; }
    public bool Unavailable { get; init; }
    public bool DomainOnly { get; init; }
    public bool Failed { get; init; }

    internal bool IsYouTube => YouTubeId is not null;
    internal bool Showable => !Failed && (IsYouTube || DomainOnly || Title is not null || Image is not null);
    internal bool WideImage => ImageHeight > 0 && ImageWidth >= 1.5 * ImageHeight;
    /** A week; a failure is tried again after an hour. A clock set back makes nothing fresh for longer. */
    internal bool IsFresh(long nowMs) => nowMs >= FetchedAt && nowMs - FetchedAt < (Failed ? 3_600_000L : 7 * 86_400_000L);

    internal string Encode() => JsonSerializer.Serialize(this);
    internal static TaoLinkPreview? Decode(string? json)
    {
        if (json is null) return null;
        try { return JsonSerializer.Deserialize<TaoLinkPreview>(json); }
        catch (JsonException) { return null; }
    }
}

/** `"link_preview": false` in a message (docs/protocol.md "Link Previews"). */
internal static class TaoLinkPreviewPayload
{
    internal static readonly JsonElement No = JsonSerializer.SerializeToElement(false);

    internal static bool AsksNone(string plaintext)
    {
        if (!plaintext.Contains("link_preview", StringComparison.Ordinal)) return false;
        try
        {
            return JsonNode.Parse(plaintext) is JsonObject payload && payload["kind"] is JsonValue kind && kind.GetValueKind() == JsonValueKind.String
                && kind.GetValue<string>() == "tao-silence-message" && payload["link_preview"]?.GetValueKind() == JsonValueKind.False;
        }
        catch (JsonException) { return false; }
    }
}
