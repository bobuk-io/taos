using System.Text.Json;
using TaoWindows;

/**
 * P4.1 on the sending side (docs/protocol.md "What a push carries" and "Messages", `file_ids`, schema 27): no
 * envelope this client seals carries a push_preview, and every one whose payload is a message with encrypted
 * files names them in file_ids — the real message, its self-sync copy, a Saved message and every We copy.
 */
internal static class TaoPushTextTests
{
    private static readonly JsonSerializerOptions Options = new() { PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower };

    internal static void Run(TaoIdentityHandle identity, PublicIdentity own)
    {
        var peer = TaoTestIdentity.Public("push-text-peer");
        string Seal(string plaintext, string behavior = "notify") =>
            TaoCore.CreateMessageEnvelopeJson(identity, "push-text", peer.AccountId, peer.EncryptionPublicKey, plaintext, behavior);
        static string Json(object payload) => JsonSerializer.Serialize(payload, Options);
        static string Id(char digit) => new(digit, 32);
        static TaoMessageAttachmentPayload Encrypted(string fileId, string name = "f.bin") => new("file", name, "application/octet-stream", "",
            Blob: new TaoBlobDescriptor(fileId, TaoCore.EncodeBase64Url(new byte[32]), new string('0', 64), 3));
        static TaoMessageAttachmentPayload Inline() => new("image", "i.png", "image/png", TaoCore.EncodeBase64Url([1, 2, 3]));
        object Message(IReadOnlyList<TaoMessageAttachmentPayload> attachments, string? sync = null, object? contact = null) => new
        {
            version = "v1", kind = "tao-silence-message", text = "", attachments, client_message_id = "push-text-1",
            sync_recipient_account_id = sync, contact
        };

        // No push_preview anywhere: a plain message, a contact card, a secret answered, Saved, a self-sync copy, We.
        var card = new TaoContactCard(peer.AccountId, "Wika", "person", peer.SigningPublicKey, peer.EncryptionPublicKey);
        var sealedCopies = new List<string>
        {
            Seal(Json(new { version = "v1", kind = "tao-silence-message", text = "hello", client_message_id = "plain" })),
            Seal(Json(Message([], contact: card.ToElement()))),
            Seal(Json(new { version = "v1", kind = "tao-silence-secret-response", request_id = "r", text = "s3cret" })),
            TaoSavedMessages.CreateEnvelope(identity, "push-text", Json(Message([Encrypted(Id('a'))]))),
            TaoCore.CreateMessageEnvelopeJson(identity, "push-text", own.AccountId, own.EncryptionPublicKey,
                Json(Message([Encrypted(Id('a'))], sync: peer.AccountId)), "suppress")
        };
        TaoWeMember Member(PublicIdentity p) => new(p.AccountId, p.AccountId, p.SigningPublicKey, p.EncryptionPublicKey);
        var we = TaoWe.Prepare(new(TaoWe.Payload(Json(Message([Encrypted(Id('a')), Encrypted(Id('b'))]))), [], [], true),
            [Member(own), Member(peer)], identity, "push-text", own.AccountId);
        sealedCopies.AddRange(we.Copies.Select(copy => copy.GetRawText()));
        foreach (var envelope in sealedCopies)
        {
            using var json = JsonDocument.Parse(envelope);
            Check(!json.RootElement.TryGetProperty("push_preview", out _), "An envelope carried a push_preview");
        }

        // file_ids: the attachments' blob.file_id, in order, without repeats, skipping inline and invalid ones.
        var mixed = Json(Message([Encrypted(Id('b')), Inline(), Encrypted(Id('a')), Encrypted(Id('b')), Encrypted("NOT-HEX-" + Id('c')[8..]),
            Encrypted(Id('A'))]));
        var envelopeJson = Seal(mixed);
        Check(FileIds(envelopeJson) is [var first, var second] && first == Id('b') && second == Id('a'),
            "A message must name its encrypted files in file_ids, in order and once each");
        var opened = JsonSerializer.Deserialize<MessageEnvelope>(envelopeJson)!;
        Check(TaoCore.VerifyEnvelopeSignature(opened, own.SigningPublicKey), "file_ids must stay outside the signed envelope");
        Check(FileIds(sealedCopies[3]) is [var saved] && saved == Id('a'), "A Saved message must carry file_ids");
        Check(FileIds(sealedCopies[4]) is [var sync] && sync == Id('a'), "A self-sync copy must carry file_ids");
        Check(we.Copies.Count == 2 && we.Copies.All(copy => FileIds(copy.GetRawText()) is [var a, var b] && a == Id('a') && b == Id('b')),
            "Every We copy must carry file_ids");
        Check(FileIds(sealedCopies[0]) is null && FileIds(sealedCopies[1]) is null && FileIds(sealedCopies[2]) is null
            && FileIds(Seal(Json(Message([Inline()])))) is null,
            "A message without encrypted files must not carry file_ids");
        var many = Enumerable.Range(0, 40).Select(index => Encrypted(index.ToString("x32"))).ToList();
        Check(FileIds(Seal(Json(Message(many)))) is { Count: TaoDeletionKeys.MaxFileIds } capped
            && capped.SequenceEqual(many.Take(TaoDeletionKeys.MaxFileIds).Select(attachment => attachment.Blob!.FileId)),
            "file_ids must stop at 32");

        // Nothing but a message carries them: not a reaction, an edit, a tombstone or a file-vault grant.
        var attachments = new[] { Encrypted(Id('a')) };
        foreach (var plaintext in new[]
        {
            Json(new { version = "v1", kind = "tao-silence-reaction", target_client_message_id = "push-text-1", emoji = "👍", attachments }),
            Json(new { version = "v1", kind = "tao-silence-edit", target_client_message_id = "push-text-1", text = "x", attachments }),
            TaoMessageDeletion.TombstonePayload(["push-text-1"], 1, null),
            new TaoFileVaultJournal.Job(Encrypted(Id('a')), "push-text-1", 1).Payload(),
            "legacy raw text"
        })
            Check(FileIds(Seal(plaintext)) is null, "Only a message's envelope may carry file_ids");

        // Spliced as valid JSON next to the deletion keys, into any envelope object.
        var spliced = TaoDeletionKeys.Attach("{}", Json(Message([Encrypted(Id('a'))])));
        Check(spliced == $$"""{"client_message_id":"push-text-1","file_ids":["{{Id('a')}}"]}""",
            "file_ids must be spliced in as valid JSON");
        var onlyFiles = TaoDeletionKeys.Attach("""{"message_id":"m"}""",
            Json(new { version = "v1", kind = "tao-silence-message", attachments = new[] { Encrypted(Id('f')) } }));
        Check(FileIds(onlyFiles) is [var only] && only == Id('f') && Key(onlyFiles, "message_id") == "m",
            "file_ids must be added even without a deletion key");
        Check(TaoDeletionKeys.FileIds(mixed).SequenceEqual(new[] { Id('b'), Id('a') }) && TaoDeletionKeys.FileIds("[1]").Count == 0,
            "TaoDeletionKeys.FileIds must read the same ids");
        Console.WriteLine("Push without text (no push_preview) and file_ids tests passed.");
    }

    private static IReadOnlyList<string>? FileIds(string envelopeJson)
    {
        using var json = JsonDocument.Parse(envelopeJson);
        if (!json.RootElement.TryGetProperty("file_ids", out var ids)) return null;
        Check(ids.ValueKind == JsonValueKind.Array && ids.GetArrayLength() is >= 1 and <= TaoDeletionKeys.MaxFileIds,
            "file_ids must be 1 to 32 ids");
        return ids.EnumerateArray().Select(id => id.GetString()!).ToList();
    }

    private static string? Key(string envelopeJson, string field)
    {
        using var json = JsonDocument.Parse(envelopeJson);
        return json.RootElement.TryGetProperty(field, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
    }

    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
