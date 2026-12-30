using System.Text.Json.Nodes;

namespace TaoWindows;

internal static class TaoSavedMessages
{
    internal static TaoContact Contact(PublicIdentity own) => new(own.AccountId, TaoText.Get("saved_messages"), own.EncryptionPublicKey, own.SigningPublicKey, "system");

    internal static string RoutePayload(string payloadJson, string ownAccountId)
    {
        var payload = JsonNode.Parse(payloadJson)?.AsObject() ?? throw new InvalidDataException("Invalid Saved message payload.");
        if (payload["kind"]?.GetValue<string>() is not ("tao-silence-message" or "tao-silence-edit" or "tao-silence-reaction" or "tao-silence-delete")) throw new InvalidDataException("Invalid Saved message kind.");
        payload["sync_recipient_account_id"] = ownAccountId;
        return payload.ToJsonString();
    }

    internal static string CreateEnvelope(TaoIdentityHandle identity, string deviceId, string payloadJson)
    {
        var own = TaoCore.ReadPublicIdentity(identity);
        return TaoCore.CreateMessageEnvelopeJson(identity, deviceId, own.AccountId, own.EncryptionPublicKey,
            RoutePayload(payloadJson, own.AccountId), "suppress");
    }

    internal static async Task QueueControlAsync(TaoIdentityHandle identity, string deviceId, string payloadJson,
        TaoLocalStore store, CancellationToken cancellationToken = default)
    {
        var envelope = CreateEnvelope(identity, deviceId, payloadJson);
        using var json = System.Text.Json.JsonDocument.Parse(envelope);
        var root = json.RootElement;
        await store.EnqueueEnvelopeAsync(root.GetProperty("message_id").GetString()!, TaoCore.ReadPublicIdentity(identity).AccountId,
            envelope, root.GetProperty("sent_at").GetInt64(), cancellationToken, isSelfSync: false);
    }

    /** Call before subscription/ordinary outbox logic. True means sent once, with no second self-copy. */
    internal static async Task<bool> TryFlushAsync(PendingMessage pending, string ownAccountId, TaoServerClient server, TaoLocalStore store,
        CancellationToken cancellationToken = default, Action<PendingMessage>? onSaved = null)
    {
        if (pending.IsSelfSync || pending.ContactId != ownAccountId) return false;
        var response = await server.SendSavedEnvelopeAsync(pending.EnvelopeJson, cancellationToken);
        await store.MarkMessageSentAsync(pending.MessageId, response.ServerSequence ?? throw new InvalidDataException("Missing Saved message sequence."), cancellationToken);
        onSaved?.Invoke(pending);
        return true;
    }
}
