namespace TaoWindows;

/**
 * What a mixed clipboard pastes as (docs/client.md "Copy and paste of photos and videos"). Spreadsheet cells and rich text
 * carry a picture of themselves, after their text: they stay text. A browser's Copy Image may add the picture's address as
 * text, which does not count.
 */
internal static class TaoPasteRules
{
    /** Whether the clipboard lists plain text before its picture, which is when the text has to be read at all. */
    internal static bool TextComesFirst(IReadOnlyList<string> formats, string textFormat, string imageFormat)
    {
        var text = IndexOf(formats, textFormat);
        var image = IndexOf(formats, imageFormat);
        return text >= 0 && image >= 0 && text < image;
    }

    /** With the text in hand: it wins unless it is empty or one bare http(s) address. */
    internal static bool TextWinsOverImage(string? text)
    {
        var trimmed = text?.Trim() ?? "";
        return trimmed.Length > 0 && !IsBareWebAddress(trimmed);
    }

    internal static bool IsBareWebAddress(string text) =>
        !text.Any(char.IsWhiteSpace)
        && Uri.TryCreate(text, UriKind.Absolute, out var uri)
        && (uri.Scheme == Uri.UriSchemeHttp || uri.Scheme == Uri.UriSchemeHttps);

    private static int IndexOf(IReadOnlyList<string> formats, string format)
    {
        for (var index = 0; index < formats.Count; index++)
        {
            if (string.Equals(formats[index], format, StringComparison.OrdinalIgnoreCase)) return index;
        }
        return -1;
    }
}
