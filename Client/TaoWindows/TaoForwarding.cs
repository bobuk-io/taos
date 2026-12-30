using System.Text.Json.Serialization;

namespace TaoWindows;

internal sealed record TaoForwardedFrom(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("display_name")] string DisplayName);
