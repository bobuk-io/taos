using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace TaoWindows;

/** docs/protocol.md "The call summary": what a bot sends once after a call it answered; its text is the message's own. */
internal sealed record TaoCallSummary(
    [property: JsonPropertyName("call_id")] string CallId,
    [property: JsonPropertyName("duration_ms")] long? DurationMs,
    [property: JsonPropertyName("artifacts")] IReadOnlyList<string> Artifacts)
{
    internal const int ArtifactLimit = 50;

    /** Read leniently: a wrong field costs only itself, and a wrong object only the summary, never the message. */
    internal static TaoCallSummary? Read(JsonElement? element)
    {
        if (element is not { ValueKind: JsonValueKind.Object } value) return null;
        var callId = value.TryGetProperty("call_id", out var id) && id.ValueKind == JsonValueKind.String ? id.GetString() ?? "" : "";
        long? duration = value.TryGetProperty("duration_ms", out var length) && length.ValueKind == JsonValueKind.Number
            && length.TryGetInt64(out var milliseconds) ? milliseconds : null;
        var artifacts = new List<string>();
        if (value.TryGetProperty("artifacts", out var list) && list.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in list.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.String || item.GetString() is not { Length: > 0 } artifact) continue;
                if (artifacts.Count == ArtifactLimit) break;
                artifacts.Add(artifact);
            }
        }
        return new TaoCallSummary(callId, duration, artifacts);
    }

    [JsonIgnore]
    internal string Title => DurationMs is { } duration ? TaoText.Get("call_summary_length", TaoCallRecord.DurationText(duration)) : TaoText.Get("call_summary");
}

/** docs/protocol.md "Messages in a call". */
internal static class TaoInCall
{
    /** The call this message was sent into; null next to a call's line or a summary, with which it never goes. */
    internal static string? CallId(JsonElement? inCall, JsonElement? call, JsonElement? summary)
    {
        if (call is not null || summary is not null || inCall is not { ValueKind: JsonValueKind.Object } value) return null;
        return value.TryGetProperty("call_id", out var id) && id.ValueKind == JsonValueKind.String && id.GetString() is { Length: > 0 } text ? text : null;
    }
}

internal enum TaoCallTileKind { Image, RemoteImage, File, Link, Card }

/** One thing the call's card shows of a message. <c>Attachment</c> is its place among the message's attachments. */
internal sealed record TaoCallTile(TaoCallTileKind Kind, string Label, string? Detail = null, int Attachment = -1, string? Address = null)
{
    /** Segoe Fluent Icons: a photo, a document, a link, a text. */
    internal string Glyph => Kind switch
    {
        TaoCallTileKind.Image or TaoCallTileKind.RemoteImage => "\uE91B",
        TaoCallTileKind.File => "\uE8A5",
        TaoCallTileKind.Link => "\uE71B",
        _ => "\uE8E4",
    };
}

/** The tiles of one message that came into the call. */
internal sealed record TaoCallArtifact(string MessageId, string ContactId, IReadOnlyList<TaoCallTile> Tiles, int Hidden,
    IReadOnlyList<TaoMessageAttachmentPayload> Attachments, string Text);

/** One chip of a call summary: the message it leads to, named like its first tile. */
internal sealed record TaoCallSummaryChip(string MessageId, string Label, string Glyph);

/** A summary as its message shows it. */
internal sealed record TaoCallSummaryView(string Title, IReadOnlyList<TaoCallSummaryChip> Chips);

/** docs/client-ui.md §4.19 "Tiles": each photo, each file, each picture and link of the text, then the rest of the text as a card. */
internal static class TaoCallTiles
{
    internal const int PerMessage = 6;

    internal static (IReadOnlyList<TaoCallTile> Tiles, int Hidden) Of(string text, IReadOnlyList<TaoMessageAttachmentPayload>? attachments)
    {
        var tiles = new List<TaoCallTile>();
        var held = attachments ?? [];
        for (var index = 0; index < held.Count; index++)
            if (held[index].Kind == "image")
                tiles.Add(new(TaoCallTileKind.Image, held[index].Filename.Length > 0 ? held[index].Filename : TaoText.Get("notif_photo"), Attachment: index));
        // The voice note first, then the other files.
        for (var index = 0; index < held.Count; index++)
            if (held[index].Kind == "audio") tiles.Add(File(held[index], index));
        for (var index = 0; index < held.Count; index++)
            if (held[index].Kind is not ("image" or "audio")) tiles.Add(File(held[index], index));

        var (visible, buttons) = TaoInlineBotParser.Parse(text);
        var titles = buttons.Where(button => button.MiniAppInstanceId is null).Select(button => button.Title).ToList();
        var markdown = TaoCallMarkdown.Read(visible);
        foreach (var image in markdown.Images)
            tiles.Add(new(TaoCallTileKind.RemoteImage, image.Text.Length > 0 ? image.Text : image.Address.Host, Address: image.Address.AbsoluteUri));
        foreach (var link in markdown.Links)
            tiles.Add(new(TaoCallTileKind.Link, link.Text.Length > 0 ? link.Text : link.Address.Host, link.Address.Host, Address: link.Address.AbsoluteUri));
        if (markdown.CardLines.Count > 0)
            tiles.Add(new(TaoCallTileKind.Card, markdown.CardLines[0], markdown.CardLines.Count > 1 ? markdown.CardLines[1] : titles.FirstOrDefault()));
        else if (titles.Count > 0)
            tiles.Add(new(TaoCallTileKind.Card, titles[0]));
        return (tiles.Take(PerMessage).ToList(), Math.Max(0, tiles.Count - PerMessage));
    }

    /** Null for a message with nothing to show. */
    internal static TaoCallArtifact? Artifact(string messageId, string contactId, string text, IReadOnlyList<TaoMessageAttachmentPayload>? attachments)
    {
        var (tiles, hidden) = Of(text, attachments);
        return tiles.Count == 0 ? null : new TaoCallArtifact(messageId, contactId, tiles, hidden, attachments ?? [], TaoInlineBotParser.Parse(text).Text);
    }

    /** One chip for each message of the call that <paramref name="held"/> still has, in the order they were sent. */
    internal static IReadOnlyList<TaoCallSummaryChip> Chips(TaoCallSummary summary, IReadOnlyList<TaoStoredMessage> held)
    {
        var chips = new List<TaoCallSummaryChip>();
        foreach (var id in summary.Artifacts)
        {
            var message = held.FirstOrDefault(item => item.MessageId == id || item.ClientMessageId == id);
            if (message is null || Of(message.Text, message.Attachments).Tiles is not [var first, ..]) continue;
            chips.Add(new TaoCallSummaryChip(message.MessageId, first.Label, first.Glyph));
        }
        return chips;
    }

    private static TaoCallTile File(TaoMessageAttachmentPayload file, int index)
    {
        var name = file.Filename.Length > 0 ? file.Filename : TaoText.Get(file.Kind == "audio" ? "voice_message" : "attachment");
        var detail = file is { Kind: "audio", DurationMs: { } duration } ? TaoCallRecord.DurationText(duration) : Size(file);
        return new TaoCallTile(TaoCallTileKind.File, name, detail, index);
    }

    private static string Size(TaoMessageAttachmentPayload file)
    {
        // Inline bytes are Base64URL: three bytes in four letters.
        var bytes = file.Blob?.SizeBytes ?? file.Data.Length * 3L / 4;
        return bytes < 1048576 ? TaoText.Get("size_kilobytes", Math.Max(1, bytes / 1024.0)) : TaoText.Get("size_megabytes", bytes / 1048576.0);
    }
}

/** Just enough markdown for the tiles: pictures, links and bare addresses, and the text left over as plain lines. */
internal sealed record TaoCallMarkdown(IReadOnlyList<TaoCallMarkdown.Target> Images, IReadOnlyList<TaoCallMarkdown.Target> Links, IReadOnlyList<string> CardLines)
{
    internal sealed record Target(string Text, Uri Address);

    private static readonly TimeSpan Limit = TimeSpan.FromSeconds(1);
    private static readonly Regex Image = new("!\\[([^\\]]*)\\]\\(\\s*<?(https?://[^\\s)>]+)>?(?:\\s+\"[^\"]*\")?\\s*\\)", RegexOptions.None, Limit);
    private static readonly Regex Link = new("\\[([^\\]]+)\\]\\(\\s*<?(https?://[^\\s)>]+)>?(?:\\s+\"[^\"]*\")?\\s*\\)", RegexOptions.None, Limit);
    private static readonly Regex Bare = new("https?://[^\\s<>()\\[\\]\"]+", RegexOptions.None, Limit);
    private static readonly char[] Trailing = ['.', ',', ';', ':', '!', '?', '\'', '”', '’', '»'];

    internal static TaoCallMarkdown Read(string source)
    {
        try { return Parse(source); }
        catch (RegexMatchTimeoutException) { return new([], [], []); }
    }

    private static TaoCallMarkdown Parse(string source)
    {
        var images = new List<Target>();
        var links = new List<Target>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        void AddLink(string text, string address)
        {
            if (Uri.TryCreate(address, UriKind.Absolute, out var uri) && uri.Host.Length > 0 && seen.Add(uri.AbsoluteUri)) links.Add(new(text, uri));
        }
        foreach (Match match in Image.Matches(source))
        {
            var address = match.Groups[2].Value;
            // Only an https picture is shown; one from a plain http address is a link to it.
            if (Uri.TryCreate(address, UriKind.Absolute, out var uri) && uri.Scheme == Uri.UriSchemeHttps) images.Add(new(match.Groups[1].Value, uri));
            else AddLink(Plain(match.Groups[1].Value), address);
        }
        var text = Image.Replace(source, "");
        foreach (Match match in Link.Matches(text)) AddLink(Plain(match.Groups[1].Value), match.Groups[2].Value);
        var bareText = Link.Replace(text, "");
        foreach (Match match in Bare.Matches(bareText)) AddLink("", match.Value.TrimEnd(Trailing));

        // A text that is nothing but its links has no card; a link's own words stay in it, its address does not.
        var lines = Bare.Replace(bareText, "").Any(char.IsLetterOrDigit)
            ? Link.Replace(text, "$1").Split('\n').Select(Plain).Where(line => line.Length > 0).ToList()
            : [];
        return new(images, links, lines);
    }

    /** One line without its marks: headings, quotes, emphasis, inline code. */
    internal static string Plain(string line)
    {
        var text = line.Trim().TrimStart('#');
        if (text.StartsWith('>')) text = text[1..];
        if (text.StartsWith("```", StringComparison.Ordinal)) return "";
        foreach (var mark in new[] { "**", "__", "`", "~~" }) text = text.Replace(mark, "", StringComparison.Ordinal);
        return text.Trim();
    }
}

/** What the call window decides without WinUI. */
internal static class TaoCallScreen
{
    internal static readonly TimeSpan ControlsLinger = TimeSpan.FromSeconds(4);
    internal const double Edge = 16;

    /** The buttons leave a moving picture alone, but never under the pointer nor for a person with a screen reader. */
    internal static bool MayHideControls(bool talking, bool pictureMoves, bool pointerOnControls, bool screenReader) =>
        talking && pictureMoves && !pointerOnControls && !screenReader;

    /** The corner nearest to a preview let go with its middle at (<paramref name="x"/>, <paramref name="y"/>). */
    internal static (bool Left, bool Top) Corner(double x, double y, double width, double height) => (x < width / 2, y < height / 2);
}
