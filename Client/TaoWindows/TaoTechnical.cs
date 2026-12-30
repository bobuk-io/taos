using System.Text.Json;

namespace TaoWindows;

/// <summary>
/// Technical accounts (docs/protocol.md "Technical accounts", docs/client.md "Technical accounts"):
/// the server's own machinery — e.g. a bot that carries the operator's Mini Apps. Kept as a contact
/// with its keys, subscription and Mini Apps in the launchpad, but never listed as somebody to talk to
/// unless its chat holds at least one message. Every roster pull decides the flag again.
/// </summary>
internal static class TaoTechnical
{
    /** Contacts shown in directories and pickers (Forward, Share Contact, etc.): every contact except technical ones. */
    internal static IReadOnlyList<TaoContact> ListedContacts(IEnumerable<TaoContact> contacts) =>
        contacts.Where(contact => !contact.Technical).ToList();

    /** Contacts counted as people/bots: listed contacts excluding this account and We. */
    internal static int ContactCount(IEnumerable<TaoContact> contacts, string? ownAccountId) =>
        ListedContacts(contacts).Count(contact => contact.AccountId != ownAccountId && contact.AccountId != TaoWe.ChatId && contact.Kind != "system");

    /** Whether a chat is listed in the Chats pane: a technical account only while it holds at least one message. */
    internal static bool ChatListed(bool technical, bool holdsMessages) => !technical || holdsMessages;

    internal static bool ChatListed(TaoContact contact, bool holdsMessages) => ChatListed(contact.Technical, holdsMessages);

    /** Known contacts the roster marks technical, by account id. */
    internal static HashSet<string> TechnicalIds(IEnumerable<TaoContact> contacts) =>
        contacts.Where(contact => contact.Technical).Select(contact => contact.AccountId).ToHashSet(StringComparer.Ordinal);

    /** Whether a server-admin snapshot's account row carries "technical": true (schema 36+). */
    internal static bool IsTechnicalRow(JsonElement row) =>
        row.ValueKind == JsonValueKind.Object
        && row.TryGetProperty("technical", out var value)
        && value.ValueKind == JsonValueKind.True;
}
