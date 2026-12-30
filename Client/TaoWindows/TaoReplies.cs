using System.Text.Json;
using System.Text.Json.Serialization;

namespace TaoWindows;

/// <summary>
/// A reply's `reply_to` (docs/protocol.md "Replies", docs/client.md "Replies"): the quoted message id,
/// its author, and a snapshot for devices that do not hold the original (text ≤ 200 chars, media kind).
/// </summary>
internal sealed record TaoReplyTo(
    [property: JsonPropertyName("message_id")] string MessageId,
    [property: JsonPropertyName("author_account_id")] string AuthorAccountId,
    [property: JsonPropertyName("text"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Text = null,
    [property: JsonPropertyName("media"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Media = null)
{
    internal const int MaxText = 200;

    internal static readonly HashSet<string> AllowedMedia = new(StringComparer.Ordinal)
    {
        "image", "video", "audio", "file", "location", "contact"
    };

    internal JsonElement ToElement() => JsonSerializer.SerializeToElement(this);

    /** Lenient parser: requires non-empty message_id and author_account_id; clips text and drops unknown media kinds. */
    internal static TaoReplyTo? Read(JsonElement? element)
    {
        if (element is not { ValueKind: JsonValueKind.Object } obj) return null;
        string? Str(string name) => obj.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        var id = Str("message_id");
        var author = Str("author_account_id");
        if (string.IsNullOrEmpty(id) || string.IsNullOrEmpty(author)) return null;
        var compact = TaoReplies.CompactText(Str("text") ?? "");
        var text = compact.Length == 0 ? null : TaoReplies.Clip(compact);
        var media = Str("media");
        if (media is not null && !AllowedMedia.Contains(media)) media = null;
        return new TaoReplyTo(id, author, text, media);
    }
}

internal enum TaoReplyMode { Quote, Thread }

internal enum TaoQuickReply { Auto, Thread, Chat }

/**
 * What a reply's quote shows (docs/client.md "Replies"). <c>AuthorAccountId</c> heads it: the held original's author,
 * whatever the snapshot claims; without the original the snapshot's only when that is the chat's peer or a current member —
 * never this account, whose own words a snapshot cannot vouch for — else null.
 * <c>NotFound</c>: the original is neither here nor known deleted — the quote says "Not found in this chat".
 */
internal sealed record TaoResolvedQuote(
    TaoReplyTo ReplyTo,
    TaoStoredMessage? Original,
    bool Deleted,
    string? AuthorAccountId,
    bool NotFound = false)
{
    /** Prefers the live original (so edits show), else the incoming snapshot. */
    internal TaoReplyTo Shown => Original is not null ? TaoReplies.Snapshot(Original, AuthorAccountId ?? ReplyTo.AuthorAccountId) : ReplyTo;
}

internal static class TaoReplies
{
    internal static string CompactText(string text)
    {
        if (string.IsNullOrWhiteSpace(text)) return "";
        return string.Join(' ', text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
    }

    /** At most 200 characters: 197 + "..." for a longer one (docs/protocol.md "Replies"). */
    internal static string Clip(string text) =>
        text.Length <= TaoReplyTo.MaxText ? text : text[..(TaoReplyTo.MaxText - 3)] + "...";

    internal static string QuickReplyKey(TaoQuickReply mode) => mode switch
    {
        TaoQuickReply.Thread => "thread",
        TaoQuickReply.Chat => "chat",
        _ => "auto",
    };

    internal static TaoQuickReply ParseQuickReply(string? key) => key switch
    {
        "thread" => TaoQuickReply.Thread,
        "chat" => TaoQuickReply.Chat,
        _ => TaoQuickReply.Auto,
    };

    /** Who wrote <paramref name="message"/>: this account for outgoing, shared author in We/groups, else the chat peer. */
    internal static string MessageAuthor(TaoStoredMessage message, string ownAccountId, string? sharedAuthorId = null) =>
        message.Direction == "outgoing" ? ownAccountId : !string.IsNullOrEmpty(sharedAuthorId) ? sharedAuthorId! : message.ContactId;

    /** The snapshot a reply sends of <paramref name="message"/> (docs/client.md "Replies"). */
    internal static TaoReplyTo Snapshot(TaoStoredMessage message, string authorAccountId)
    {
        string? media = null;
        if (message.Location is not null) media = "location";
        else if (message.ContactCard is not null) media = "contact";
        else if (message.Attachments is { Count: > 0 } attachments)
        {
            var first = attachments[0];
            if (first.Kind == "file" && first.MimeType.StartsWith("video/", StringComparison.OrdinalIgnoreCase)) media = "video";
            else if (TaoReplyTo.AllowedMedia.Contains(first.Kind)) media = first.Kind;
            else media = "file";
        }
        var rawText = message.Location is not null
            ? CompactText(message.Location.Title ?? "")
            : CompactText(message.Text) is { Length: > 0 } t ? t : CompactText(message.SecretRequest?.Prompt ?? "");
        var text = rawText.Length == 0 ? null : Clip(rawText);
        var targetId = !string.IsNullOrEmpty(message.ClientMessageId) ? message.ClientMessageId! : message.MessageId;
        return new TaoReplyTo(targetId, authorAccountId, text, media);
    }

    /** Default reply mode for one message by the Quick reply setting and chat kind. */
    internal static TaoReplyMode DefaultReply(string chatKind, bool canThread, TaoQuickReply mode = TaoQuickReply.Auto)
    {
        if (!canThread) return TaoReplyMode.Quote;
        return mode switch
        {
            TaoQuickReply.Auto => chatKind == "bot" ? TaoReplyMode.Thread : TaoReplyMode.Quote,
            TaoQuickReply.Thread => TaoReplyMode.Thread,
            TaoQuickReply.Chat => TaoReplyMode.Quote,
            _ => TaoReplyMode.Quote,
        };
    }

    private static bool MatchesId(TaoStoredMessage message, string id) =>
        message.MessageId == id || message.ClientMessageId == id || message.TransportMessageId == id;

    private static bool InThread(TaoStoredMessage message, string rootId, IReadOnlyList<TaoStoredMessage> chat)
    {
        if (message.ThreadRootMessageId is null) return MatchesId(message, rootId);
        if (message.ThreadRootMessageId == rootId) return true;
        var root = chat.FirstOrDefault(item => MatchesId(item, message.ThreadRootMessageId));
        return root is not null && MatchesId(root, rootId);
    }

    /**
     * Resolves a reply's quote within <paramref name="chat"/>: rejects self-quotes, cross-chat quotes,
     * and quotes outside the reply's thread; prefers the live original over the incoming snapshot.
     */
    internal static TaoResolvedQuote? ResolveQuote(
        TaoStoredMessage reply,
        TaoReplyTo? replyTo,
        IReadOnlyList<TaoStoredMessage> chat,
        string ownAccountId,
        Func<string, bool> isDeleted,
        Func<string, bool> inOtherChat,
        Func<TaoStoredMessage, string?>? sharedAuthorOf = null,
        Func<string, bool>? knownAuthor = null)
    {
        if (replyTo is null) return null;
        var id = replyTo.MessageId;
        if (MatchesId(reply, id)) return null;
        var original = chat.FirstOrDefault(item => MatchesId(item, id));
        if (original is null && inOtherChat(id)) return null;
        if (original is not null && reply.ThreadRootMessageId is { } replyRoot)
        {
            var root = chat.FirstOrDefault(item => MatchesId(item, replyRoot));
            var inThread = root is not null
                ? InThread(original, root.MessageId, chat) || InThread(original, replyRoot, chat)
                : InThread(original, replyRoot, chat);
            if (!inThread) return null;
        }
        if (original is not null)
            return new TaoResolvedQuote(replyTo, original, Deleted: false, AuthorAccountId: MessageAuthor(original, ownAccountId, sharedAuthorOf?.Invoke(original)));
        var gone = isDeleted(id);
        var claimed = replyTo.AuthorAccountId;
        return new TaoResolvedQuote(replyTo, null, Deleted: gone,
            AuthorAccountId: claimed != ownAccountId && knownAuthor?.Invoke(claimed) == true ? claimed : null, NotFound: !gone);
    }

    /** The quote's heading: its author, "Not found in this chat" after it when the original is not here, or that alone. */
    internal static string Heading(string? name, bool notFound, string notFoundWord) =>
        name is null ? notFoundWord : notFound ? $"{name} · {notFoundWord}" : name;

    /** One-line preview text for a resolved quote, localized through TaoText. */
    internal static string QuoteLine(TaoResolvedQuote quote)
    {
        if (quote.Deleted) return TaoText.Get("reply_deleted");
        var shown = quote.Shown;
        if (!string.IsNullOrEmpty(shown.Text)) return shown.Text!;
        if (quote.Original?.ContactCard is { } card)
            return TaoText.Get("notif_contact", string.IsNullOrWhiteSpace(card.Name) ? TaoWe.Short(card.AccountId) : card.Name);
        return shown.Media switch
        {
            "image" => TaoText.Get("notif_photo"),
            "video" => TaoText.Get("notif_video"),
            "audio" => TaoText.Get("notif_voice"),
            "file" => TaoText.Get("notif_file"),
            "location" => TaoText.Get("notif_location"),
            "contact" => TaoText.Get("notif_contact", "").TrimEnd(' ', ':', '\u00A0'),
            _ => TaoText.Get("reply_message"),
        };
    }

    /** docs/group-chats.md §5.4 rule 3: quoting the group's bot addresses the bot. */
    internal static List<string> GroupReplyMentions(IEnumerable<string> mentioned, TaoReplyTo? replyTo, string? botAccountId)
    {
        var list = mentioned.ToList();
        if (!string.IsNullOrEmpty(botAccountId) && replyTo?.AuthorAccountId == botAccountId && !list.Contains(botAccountId, StringComparer.Ordinal))
            list.Add(botAccountId);
        return list;
    }
}
