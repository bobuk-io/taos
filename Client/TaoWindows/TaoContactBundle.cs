using System.Text.Json.Serialization;

namespace TaoWindows;

internal sealed record TaoContactBundle(
    [property: JsonPropertyName("code")] string Code,
    [property: JsonPropertyName("contacts")] List<AccountProfile> Contacts,
    [property: JsonPropertyName("qr_payload")] string? QrPayload = null,
    [property: JsonPropertyName("title")] string? Title = null);
internal sealed record TaoPendingSubscription([property: JsonPropertyName("requester_account_id")] string AccountId);
internal sealed record TaoPendingSubscriptions([property: JsonPropertyName("requests")] List<TaoPendingSubscription> Requests);
