using System.Security.Cryptography;
using System.Text;

namespace TaoWindows;

internal enum TaoToastActions
{
    /** A tap opens the chat; nothing else (a secret, a chat this PC does not list, a broker without chat-mute). */
    None,
    /** A chat this account cannot write to. */
    ReadOnly,
    /** A reply box and Mark as Read. */
    ReplyAndRead,
}

/**
 * One message notification (docs/client.md "Reply and Mark as Read in a notification"). No text of the message is in it.
 * <c>Slot</c> is the account's place on this PC, <c>MessageId</c> and <c>Sequence</c> the message it is about.
 */
internal sealed record TaoToast(
    string Slot,
    string ChatId,
    string Title,
    string? Subtitle = null,
    string? Body = null,
    string? Account = null,
    string? MessageId = null,
    long? Sequence = null,
    TaoToastActions Actions = TaoToastActions.None);

/** What was done with a notification: its button and the words of its reply box, or a tap (no action). */
internal sealed record TaoToastAnswer(string Slot, string ChatId, string? Action, string? Text, string? MessageId, long? Sequence, string? CallId = null)
{
    internal const string Reply = "reply";
    internal const string Read = "read";
    internal const string ReplyBox = "reply";
    internal const string Answer = "call-answer";
    internal const string AnswerVideo = "call-answer-video";
    internal const string Decline = "call-decline";
    internal const string PrimarySlot = "primary";

    /** The arguments every way out of a notification carries: Windows gives a button its own only. */
    internal static IReadOnlyList<KeyValuePair<string, string>> Arguments(TaoToast toast, string? action)
    {
        var fields = new List<KeyValuePair<string, string>> { new("chat", toast.ChatId), new("slot", toast.Slot) };
        if (action is not null) fields.Add(new("action", action));
        if (toast.MessageId is { Length: > 0 } message) fields.Add(new("message", message));
        if (toast.Sequence is { } sequence) fields.Add(new("sequence", sequence.ToString(System.Globalization.CultureInfo.InvariantCulture)));
        return fields;
    }

    /** Null for arguments that name no chat. A notification from before there were slots is the first account's. */
    internal static TaoToastAnswer? Parse(IReadOnlyDictionary<string, string> fields, string? text)
    {
        if (!fields.TryGetValue("chat", out var chat) || chat.Length is < 1 or > 128) return null;
        var slot = fields.TryGetValue("slot", out var named) && named.Length is > 0 and <= 64 ? named : PrimarySlot;
        var action = fields.TryGetValue("action", out var asked) && asked is Reply or Read ? asked : null;
        // A call's buttons count only in a call's notification, which names it; and nothing else counts there.
        var call = fields.TryGetValue("call", out var ringing) && ringing.Length is > 0 and <= 64 ? ringing : null;
        if (call is not null) action = asked is Answer or AnswerVideo or Decline ? asked : null;
        var message = fields.TryGetValue("message", out var id) && id.Length is > 0 and <= 128 ? id : null;
        long? sequence = fields.TryGetValue("sequence", out var number)
            && long.TryParse(number, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out var parsed) ? parsed : null;
        return new(slot, chat, action, action == Reply ? text : null, message, sequence, call);
    }
}

internal static class TaoToastRules
{
    /** The buttons of a message's notification. */
    internal static TaoToastActions ActionsFor(bool supported, bool listedChat, bool secret, bool canWrite) =>
        !supported || !listedChat || secret ? TaoToastActions.None : canWrite ? TaoToastActions.ReplyAndRead : TaoToastActions.ReadOnly;

    /**
     * The id a reply's message goes under, made from the message it answers and its own words: an answer Windows hands over
     * twice — again after a restart, say — is one message.
     */
    internal static string ReplyMessageId(TaoToastAnswer answer, string text) =>
        Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(string.Join("\n",
            "taos-toast-reply", answer.Slot, answer.ChatId, answer.MessageId ?? "", text))))[..32];

    /** A reply that waits as a draft goes after what was there, on a new line. */
    internal static string JoinDraft(string existing, string reply) => string.IsNullOrWhiteSpace(existing) ? reply : existing + "\n" + reply;

    /** The first account's notifications keep the names they always had; another account's begin with its slot. */
    internal static string Tag(string slot, string chatId) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(slot == TaoToastAnswer.PrimarySlot ? chatId : slot + "\n" + chatId)))[..16].ToLowerInvariant();

    internal static string Group(string slot) => slot == TaoToastAnswer.PrimarySlot ? "taos-messages" : "taos-" + slot;
}
