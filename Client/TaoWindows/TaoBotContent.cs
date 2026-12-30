using System.Text.Json;
using System.Text.Json.Serialization;

namespace TaoWindows;

internal sealed record TaoBotButton(string Title, string ChatText, string MessageText)
{
    internal string? MiniAppInstanceId => MessageText.StartsWith("tao-mini-app:", StringComparison.Ordinal)
        ? MessageText["tao-mini-app:".Length..].Trim()
        : null;
}

internal sealed record TaoButtonReplyPayload(
    [property: JsonPropertyName("title")] string Title,
    [property: JsonPropertyName("chat_text")] string ChatText,
    [property: JsonPropertyName("message_text")] string MessageText);

internal sealed record TaoMessageAttachmentPayload(
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("filename")] string Filename,
    [property: JsonPropertyName("mime_type")] string MimeType,
    [property: JsonPropertyName("data")] string Data,
    [property: JsonPropertyName("document_type")] string? DocumentType = null,
    [property: JsonPropertyName("description")] string? Description = null,
    [property: JsonPropertyName("blob")] TaoBlobDescriptor? Blob = null,
    // Video fields (docs/protocol.md "Video attachments"): all optional and never written as null.
    [property: JsonPropertyName("poster"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    TaoAttachmentPoster? Poster = null,
    [property: JsonPropertyName("duration_ms"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull), JsonConverter(typeof(TaoOptionalCountConverter))]
    long? DurationMs = null,
    [property: JsonPropertyName("width"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull), JsonConverter(typeof(TaoOptionalCountConverter))]
    long? Width = null,
    [property: JsonPropertyName("height"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull), JsonConverter(typeof(TaoOptionalCountConverter))]
    long? Height = null)
{
    internal bool HasVideoDetails => Poster is not null || DurationMs is not null || Width is not null || Height is not null;
}

/** A video's first frame, inline so the bubble has a picture before the blob is downloaded. */
internal sealed record TaoAttachmentPoster(
    [property: JsonPropertyName("mime_type")] string MimeType,
    [property: JsonPropertyName("data")] string Data);

/** Optional sizes and lengths: a fractional number is rounded and anything else drops the field, never the message. */
internal sealed class TaoOptionalCountConverter : JsonConverter<long?>
{
    public override long? Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType == JsonTokenType.Number && reader.TryGetDouble(out var value)
            && double.IsFinite(value) && value > 0 && value < int.MaxValue)
            return (long)Math.Round(value);
        reader.Skip();
        return null;
    }

    public override void Write(Utf8JsonWriter writer, long? value, JsonSerializerOptions options)
    {
        if (value is { } count) writer.WriteNumberValue(count);
        else writer.WriteNullValue();
    }
}

internal sealed record TaoSecretRequestInfo(
    string RequestId,
    string Prompt,
    string? Placeholder,
    bool IsAnswered = false);

internal sealed record TaoSecretRequestPayload(
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("request_id")] string RequestId,
    [property: JsonPropertyName("client_message_id")] string? ClientMessageId,
    [property: JsonPropertyName("prompt")] string Prompt,
    [property: JsonPropertyName("placeholder")] string? Placeholder,
    [property: JsonPropertyName("sync_recipient_account_id")] string? SyncRecipientAccountId);

internal sealed record TaoSecretResponsePayload(
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("request_id")] string RequestId,
    [property: JsonPropertyName("text")] string Text);

internal sealed record TaoIAMPayload(
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("display_name")] string DisplayName,
    [property: JsonPropertyName("avatar")] TaoMessageAttachmentPayload? Avatar,
    // A hint only: the receiver fetches the video itself from the broker by account id.
    [property: JsonPropertyName("avatar_video"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    TaoAvatarVideo? AvatarVideo = null);

internal static class TaoInlineBotParser
{
    internal static (string Text, IReadOnlyList<TaoBotButton> Buttons) Parse(string source)
    {
        var remaining = source;
        var visibleParts = new List<string>();
        var buttons = new List<TaoBotButton>();
        while (true)
        {
            var marker = remaining.IndexOf(":::", StringComparison.Ordinal);
            if (marker < 0)
            {
                visibleParts.Add(remaining);
                break;
            }

            visibleParts.Add(remaining[..marker]);
            var tail = remaining[(marker + 3)..];
            var parsed = ParseButtonRun(tail);
            if (parsed.Buttons.Count == 0)
            {
                visibleParts.Add(":::");
                remaining = tail;
                continue;
            }

            buttons.AddRange(parsed.Buttons);
            remaining = tail[parsed.Consumed..];
        }

        var text = string.Join(string.Empty, visibleParts);
        while (text.Contains("\n\n\n", StringComparison.Ordinal))
        {
            text = text.Replace("\n\n\n", "\n\n", StringComparison.Ordinal);
        }
        return (text.Trim(), buttons);
    }

    private static (IReadOnlyList<TaoBotButton> Buttons, int Consumed) ParseButtonRun(string source)
    {
        var index = 0;
        var buttons = new List<TaoBotButton>();
        while (index < source.Length)
        {
            while (index < source.Length && char.IsWhiteSpace(source[index]))
            {
                index++;
            }
            if (index >= source.Length || source[index] != '[')
            {
                break;
            }

            var close = source.IndexOf(']', index + 1);
            if (close < 0)
            {
                break;
            }
            if (ParseButtonSpec(source[(index + 1)..close]) is { } button)
            {
                buttons.Add(button);
            }
            index = close + 1;
        }
        return (buttons, index);
    }

    private static TaoBotButton? ParseButtonSpec(string source)
    {
        var trimmed = source.Trim();
        if (trimmed.Length == 0)
        {
            return null;
        }

        var separator = trimmed.IndexOf('|');
        var titleSource = separator < 0 ? trimmed : trimmed[..separator];
        var textSource = separator < 0 ? null : trimmed[(separator + 1)..];
        var titlePayloadSplit = titleSource.IndexOf("=>", StringComparison.Ordinal);
        var title = (titlePayloadSplit < 0 ? titleSource : titleSource[..titlePayloadSplit]).Trim();
        if (title.Length == 0)
        {
            return null;
        }

        if (textSource is not null)
        {
            var chatMessageSplit = textSource.IndexOf("=>", StringComparison.Ordinal);
            var chatText = (chatMessageSplit < 0 ? textSource : textSource[..chatMessageSplit]).Trim();
            var messageText = (chatMessageSplit < 0 ? chatText : textSource[(chatMessageSplit + 2)..]).Trim();
            return new TaoBotButton(title, chatText, messageText);
        }

        var payload = titlePayloadSplit < 0 ? title : titleSource[(titlePayloadSplit + 2)..].Trim();
        return new TaoBotButton(title, title, payload);
    }
}
