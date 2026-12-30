using System.Text.Json;
using System.Text.Json.Nodes;

namespace TaoWindows;

/**
 * docs/client.md "Retired keys": an envelope of this account's that waited in the outbox while the device
 * took new keys (its own reissue, or a package) is signed again with the current key before it goes — the same envelope
 * and message_id, a new envelope_signature; the broker answers such a retry with the server_sequence it gave the first.
 * Anything else — another account's envelope, one that verifies, a body that is no envelope — goes as it is.
 */
internal sealed partial class TaoServerClient
{
    /** <paramref name="envelopeJson"/> as it should go now: signed again when this account's current key does not verify it. */
    internal string SignedNow(string envelopeJson)
    {
        try
        {
            var node = JsonNode.Parse(envelopeJson);
            return node is JsonObject envelope && SignAgainIfStale(envelope) ? envelope.ToJsonString() : envelopeJson;
        }
        catch (JsonException) { return envelopeJson; }
    }

    /** The copies of a group or We message, each as <see cref="SignedNow(string)"/> would send it. */
    internal IReadOnlyList<JsonElement> SignedNow(IEnumerable<JsonElement> copies)
    {
        var list = copies.ToList();
        if (!OwnKeyReissued()) return list;
        return list.Select(copy =>
        {
            if (copy.ValueKind != JsonValueKind.Object) return copy;
            var envelope = JsonNode.Parse(copy.GetRawText())!.AsObject();
            return SignAgainIfStale(envelope) ? JsonSerializer.SerializeToElement(envelope) : copy;
        }).ToList();
    }

    /** Only an account that reissued its keys at least once can hold an envelope under a retired key. */
    private bool OwnKeyReissued()
    {
        try { return TaoCore.ReadPublicIdentity(_identity).KeyGeneration > 0; }
        catch (InvalidOperationException) { return false; }
    }

    private bool SignAgainIfStale(JsonObject envelope)
    {
        if (!OwnKeyReissued()) return false;
        try
        {
            var own = TaoCore.ReadPublicIdentity(_identity);
            if (envelope["sender_account_id"] is not JsonValue sender || !sender.TryGetValue<string>(out var senderId) || senderId != own.AccountId) return false;
            var parsed = envelope.Deserialize<MessageEnvelope>();
            if (parsed is null || TaoCore.VerifyEnvelopeSignature(parsed, own.SigningPublicKey)) return false;
            using var again = JsonDocument.Parse(TaoCore.ResignEnvelope(_identity, envelope.ToJsonString()));
            if (!again.RootElement.TryGetProperty("envelope_signature", out var signature) || signature.ValueKind != JsonValueKind.String) return false;
            // Only the signature changes: every other field, the unsigned ones too, stays as it was queued.
            envelope["envelope_signature"] = signature.GetString();
            return true;
        }
        catch (Exception error) when (error is JsonException or InvalidOperationException or FormatException or NotSupportedException)
        {
            return false;
        }
    }
}
