using System.Text.Json;

namespace TaoWindows;

/**
 * docs/client.md "Blocking and reporting", docs/protocol.md "Reports": what a report carries — a new lowercase
 * report_id, the account, the reason, an optional comment of at most 2000 characters, a Mini App's instance, and each
 * checked message with its transport id, the text this PC shows for it (at most 4000), each attachment's kind, name and
 * type (never its bytes) and message_key whenever this PC could derive it — and which messages the sheet offers.
 */
internal static class TaoReport
{
    internal static readonly IReadOnlyList<string> Reasons = ["spam", "abuse", "illegal", "other"];
    internal const int MaxMessages = 20;
    internal const int MaxText = 4000;
    internal const int MaxComment = 2000;

    internal sealed record Message(string MessageId, string Text, IReadOnlyList<TaoMessageAttachmentPayload> Attachments, string? MessageKey = null);

    internal static string Body(string reportedAccountId, string reason, string? comment, IReadOnlyList<Message> messages,
        string? miniAppInstanceId = null, string? reportId = null)
    {
        if (!Reasons.Contains(reason)) throw new ArgumentOutOfRangeException(nameof(reason));
        var body = new Dictionary<string, object>
        {
            ["report_id"] = reportId ?? Guid.NewGuid().ToString("D").ToLowerInvariant(),
            ["reported_account_id"] = reportedAccountId,
            ["reason"] = reason,
            ["messages"] = messages.Take(MaxMessages).Select(message =>
            {
                var entry = new Dictionary<string, object>
                {
                    ["message_id"] = message.MessageId,
                    ["text"] = Clip(message.Text, MaxText),
                    ["attachments"] = message.Attachments.Select(attachment => new Dictionary<string, string>
                    {
                        ["kind"] = attachment.Kind, ["filename"] = attachment.Filename, ["mime_type"] = attachment.MimeType,
                    }).ToList(),
                };
                if (message.MessageKey is { Length: > 0 } key) entry["message_key"] = key;
                return entry;
            }).ToList(),
        };
        if (comment?.Trim() is { Length: > 0 } said) body["comment"] = Clip(said, MaxComment);
        if (miniAppInstanceId is { Length: > 0 }) body["mini_app_instance_id"] = miniAppInstanceId;
        return JsonSerializer.Serialize(body);
    }

    /**
     * Who a message's report names: its author in We, else the chat's contact; null for one's own messages and for
     * Saved Messages, which the menu does not offer to report.
     */
    internal static string? ReportedAccount(TaoStoredMessage message, string? ownAccountId, Func<string, string?> weAuthor)
    {
        if (message.Direction == "outgoing" || message.ContactId == ownAccountId) return null;
        // We and a group: the message's author (docs/group-chats.md §6.3), never this account.
        if (TaoGroups.IsSharedChat(message.ContactId)) return weAuthor(message.MessageId) is { } author && author != ownAccountId ? author : null;
        return message.ContactId;
    }

    /** The last 20 messages the reported account sent in this chat, newest first (in We, the ones it wrote). */
    internal static IReadOnlyList<TaoStoredMessage> Candidates(IEnumerable<TaoStoredMessage> chat, string reportedAccountId, string? ownAccountId,
        Func<string, string?> weAuthor) =>
        chat.Where(message => ReportedAccount(message, ownAccountId, weAuthor) == reportedAccountId && message.Status is not ("pending" or TaoOutbox.FailedStatus))
            .OrderByDescending(message => TaoTimestamp.Milliseconds(message.SentAt)).Take(MaxMessages).ToList();

    /** "what the client shows for it — the text, else the notification body" (docs/client.md's notification table). */
    internal static string ShownText(TaoStoredMessage message)
    {
        if (!string.IsNullOrWhiteSpace(message.Text) && message.Location is null) return message.Text;
        if (message.ContactCard is { } card) return TaoText.Get("notif_contact", card.Name);
        if (message.Location is { Live: not null }) return TaoText.Get("notif_live_location");
        if (message.Location is { } location) return string.IsNullOrWhiteSpace(location.Title) ? TaoText.Get("notif_location") : Clip(location.Title, 180);
        return message.Attachments?.FirstOrDefault()?.Kind switch
        {
            "image" => TaoText.Get("notif_photo"),
            "audio" or "voice" => TaoText.Get("notif_voice"),
            "video" => TaoText.Get("notif_video"),
            null => "",
            _ => TaoText.Get("notif_file"),
        };
    }

    /** One line for the sheet's checkbox: the time and the start of what it shows. */
    internal static string Preview(TaoStoredMessage message)
    {
        var text = string.Join(' ', ShownText(message).Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        var time = DateTimeOffset.FromUnixTimeMilliseconds(TaoTimestamp.Milliseconds(message.SentAt)).ToLocalTime().ToString("t");
        return $"{time}  {Clip(text, 80)}";
    }

    private static string Clip(string text, int limit)
    {
        if (text.Length <= limit) return text;
        return text[..(char.IsHighSurrogate(text[limit - 1]) ? limit - 1 : limit)];
    }
}
