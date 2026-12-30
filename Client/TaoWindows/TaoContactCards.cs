using System.Text.Json;
using System.Text.Json.Serialization;

namespace TaoWindows;

/** An account shared inside a message (docs/protocol.md "Contact Cards"); the recipient adds it with one click. */
internal sealed record TaoContactCard(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("display_name"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? DisplayName,
    [property: JsonPropertyName("kind"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Kind,
    [property: JsonPropertyName("signing_public_key")] string SigningPublicKey,
    [property: JsonPropertyName("encryption_public_key")] string EncryptionPublicKey)
{
    private const int MaxFieldLength = 512;

    internal string Name => string.IsNullOrWhiteSpace(DisplayName) ? AccountId : DisplayName.Trim();
    internal string KindLabel => Kind switch { "bot" => TaoText.Get("kind_bot"), "person" => TaoText.Get("kind_person"), _ => TaoText.Get("kind_contact") };
    /** What the pinned bar shows for a card without text; never sent (a push carries no text, docs/protocol.md). */
    internal string Summary => TaoText.Get("notif_contact", Name);

    /** Add adds nothing unless the broker serves the very keys the card carries. */
    internal bool KeysMatch(AccountProfile profile) => profile.AccountId == AccountId
        && profile.SigningPublicKey == SigningPublicKey && profile.EncryptionPublicKey == EncryptionPublicKey;

    internal JsonElement ToElement() => JsonSerializer.SerializeToElement(this);

    /** A card from a payload: the id and both keys are required; an unknown kind drops the kind, not the card. */
    internal static TaoContactCard? Read(JsonElement? contact)
    {
        if (contact is not { ValueKind: JsonValueKind.Object } value) return null;
        string? Text(string field) => value.TryGetProperty(field, out var property) && property.ValueKind == JsonValueKind.String
            && property.GetString() is { } text && text.Trim() is { Length: > 0 and <= MaxFieldLength } trimmed ? trimmed : null;
        if (Text("account_id") is not { } accountId || Text("signing_public_key") is not { } signing
            || Text("encryption_public_key") is not { } encryption) return null;
        return new TaoContactCard(accountId, Text("display_name"), Text("kind") is "person" or "bot" ? Text("kind") : null, signing, encryption);
    }
}
