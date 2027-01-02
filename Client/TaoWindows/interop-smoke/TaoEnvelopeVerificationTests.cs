using System.Text.Json;
using TaoWindows;

/// <summary>
/// docs/client.md "Message authenticity": the envelopes the Python library signed
/// (<c>Bot/tests/envelope_vectors.json</c>) through the Rust core's math and this client's policy.
/// The policy is drop: the genuine envelopes are taken; every forgery, and a genuine one under a key
/// that does not name its signer, is acknowledged and dropped; one with no key waits in the inbox.
/// </summary>
internal static class TaoEnvelopeVerificationTests
{
    private static readonly JsonSerializerOptions Options = new() { PropertyNameCaseInsensitive = true };

    internal static void Run(TaoIdentityHandle identity, PublicIdentity own)
    {
        using var stream = typeof(TaoEnvelopeVerificationTests).Assembly.GetManifestResourceStream("envelope_vectors.json")
            ?? throw new InvalidOperationException("The envelope vectors are not embedded.");
        using var vectors = JsonDocument.Parse(stream);
        var root = vectors.RootElement;
        var aliceKey = root.GetProperty("alice").GetProperty("signing_public_key").GetString()!;
        var malloryKey = root.GetProperty("mallory").GetProperty("signing_public_key").GetString()!;
        Check(TaoCore.AccountIdForSigningKey(aliceKey) == root.GetProperty("alice").GetProperty("account_id").GetString(),
            "Alice's key names Alice's account");
        Check(TaoEnvelopeVerification.CurrentPolicy == TaoEnvelopeVerification.Policy.Drop, "The policy is drop");

        TaoEnvelopeVerification.Disposition Verdict(MessageEnvelope envelope, string? key) =>
            TaoEnvelopeVerification.DispositionFor(TaoEnvelopeVerification.Check(envelope, key));

        var valid = root.GetProperty("valid").EnumerateArray().Select(item => item.Deserialize<MessageEnvelope>(Options)!).ToList();
        Check(valid.Count == 3, "The vector file changed shape");
        foreach (var envelope in valid)
        {
            Check(Verdict(envelope, aliceKey) == TaoEnvelopeVerification.Disposition.Take, $"{envelope.MessageId} is taken");
            Check(Verdict(envelope with { ServerSequence = 4242, ChatId = "we" }, aliceKey) == TaoEnvelopeVerification.Disposition.Take,
                $"{envelope.MessageId}: the broker's unsigned fields do not take part");
            Check(Verdict(envelope, malloryKey) == TaoEnvelopeVerification.Disposition.DropAcked,
                $"{envelope.MessageId} under a key that does not name its signer is dropped");
            Check(Verdict(envelope, null) == TaoEnvelopeVerification.Disposition.RetryLater, $"{envelope.MessageId} with no key waits");
            Check(Verdict(envelope with { DelegatedBy = root.GetProperty("mallory").GetProperty("account_id").GetString() }, aliceKey)
                == TaoEnvelopeVerification.Disposition.DropAcked, $"{envelope.MessageId}: a delegated copy is the delegate's to sign");
        }
        var invalid = root.GetProperty("invalid").EnumerateArray().ToList();
        Check(invalid.Count == 5, "The vector file changed shape");
        foreach (var forged in invalid)
        {
            var envelope = forged.GetProperty("envelope").Deserialize<MessageEnvelope>(Options)!;
            Check(TaoEnvelopeVerification.Check(envelope, aliceKey)
                == new TaoEnvelopeVerification.Outcome(TaoEnvelopeVerification.Verdict.Failed, TaoEnvelopeVerification.SignatureDoesNotVerify),
                $"{forged.GetProperty("why").GetString()} does not verify");
            Check(Verdict(envelope, aliceKey) == TaoEnvelopeVerification.Disposition.DropAcked,
                $"{forged.GetProperty("why").GetString()} is dropped");
        }
        foreach (var verdict in Enum.GetValues<TaoEnvelopeVerification.Verdict>())
            Check(TaoEnvelopeVerification.DispositionFor(new(verdict), TaoEnvelopeVerification.Policy.Warn) == TaoEnvelopeVerification.Disposition.Take,
                "Warn took everything");

        // An envelope this PC signs verifies under its own key and under no other.
        var mine = JsonSerializer.Deserialize<MessageEnvelope>(
            TaoCore.CreateMessageEnvelopeJson(identity, "interop-smoke-device", own.AccountId, own.EncryptionPublicKey, "{}", "suppress"),
            Options)!;
        Check(Verdict(mine, own.SigningPublicKey) == TaoEnvelopeVerification.Disposition.Take, "Own envelope is taken");
        Check(Verdict(mine, malloryKey) == TaoEnvelopeVerification.Disposition.DropAcked, "Own envelope under another key is dropped");
        Check(mine.Version == "v2", "This PC seals envelope v2");
        EnvelopeV2(root, aliceKey);
        Console.WriteLine("Envelope verification: the Python vectors verify through the core, forgeries are dropped, unknown keys wait; envelope v2 opens, a changed header does not, a stored v1 envelope still does.");
    }

    /// <summary>
    /// docs/client.md "Key rotation", Contacts: a check that failed asks the broker about the signer, once for the page, and
    /// only when a newer key could change it; no answer leaves the envelope in the inbox.
    /// </summary>
    internal static async Task RunSettleAsync()
    {
        using var stream = typeof(TaoEnvelopeVerificationTests).Assembly.GetManifestResourceStream("envelope_vectors.json")
            ?? throw new InvalidOperationException("The envelope vectors are not embedded.");
        using var vectors = JsonDocument.Parse(stream);
        var envelope = vectors.RootElement.GetProperty("valid")[0].Deserialize<MessageEnvelope>(Options)!;
        var failed = new TaoEnvelopeVerification.Outcome(TaoEnvelopeVerification.Verdict.Failed, TaoEnvelopeVerification.SignatureDoesNotVerify);
        var verified = new TaoEnvelopeVerification.Outcome(TaoEnvelopeVerification.Verdict.Verified);
        async Task<(TaoEnvelopeVerification.Outcome First, TaoEnvelopeVerification.Outcome Second, int Asked)> Settle(
            TaoEnvelopeVerification.Outcome outcome, TaoEnvelopeVerification.Lookup answer, string own = "someone-else")
        {
            var asked = 0;
            var lookups = new Dictionary<string, TaoEnvelopeVerification.Lookup>();
            Task<TaoEnvelopeVerification.Lookup> LookUp(string signer) { asked++; return Task.FromResult(answer); }
            var first = await TaoEnvelopeVerification.SettleAsync(envelope, outcome, own, lookups, LookUp, () => verified);
            var second = await TaoEnvelopeVerification.SettleAsync(envelope, outcome, own, lookups, LookUp, () => verified);
            return (first, second, asked);
        }
        Check(await Settle(failed, TaoEnvelopeVerification.Lookup.Answered) == (verified, verified, 1), "A newer key is asked for once and checked");
        Check(await Settle(failed, TaoEnvelopeVerification.Lookup.Gone) == (failed, failed, 1), "An account that is gone stays failed");
        var waiting = await Settle(failed, TaoEnvelopeVerification.Lookup.Unreachable);
        Check(waiting.Asked == 1 && TaoEnvelopeVerification.DispositionFor(waiting.First) == TaoEnvelopeVerification.Disposition.RetryLater
            && TaoEnvelopeVerification.DispositionFor(waiting.Second) == TaoEnvelopeVerification.Disposition.RetryLater, "No answer leaves it in the inbox");
        Check((await Settle(failed, TaoEnvelopeVerification.Lookup.Answered, envelope.SenderAccountId)).Asked == 0, "Nobody asks about the own account");
        var closed = new TaoEnvelopeVerification.Outcome(TaoEnvelopeVerification.Verdict.Failed, TaoEnvelopeVerification.RetiredWindowClosed);
        Check(await Settle(closed, TaoEnvelopeVerification.Lookup.Answered) == (closed, closed, 0), "A retired key past its window is not asked about");
        Console.WriteLine("Reissued contacts: a failed check asks about the signer once per page, and waits when nobody answers.");
    }

    /**
     * docs/protocol.md "Envelope v2" through the core's C ABI: each case verifies on its version's canon and opens to its
     * plaintext; a signed envelope whose header changed (or v1 sealing inside v2, or no padding marker) is taken by the
     * signature check and refused by the core; a removed or unknown version never verifies; the stored v1 envelope of
     * message_key still opens.
     */
    private static void EnvelopeV2(JsonElement root, string aliceKey)
    {
        var v2 = root.GetProperty("envelope_v2");
        using var bob = TaoCore.ImportRaw(JsonSerializer.Serialize(new
        {
            version = "v1",
            signing_private_key = TaoCore.EncodeBase64Url(Enumerable.Range(3, 32).Select(value => (byte)value).ToArray()),
            encryption_private_key = v2.GetProperty("recipient_encryption_private_key").GetString(),
        }));
        foreach (var item in v2.GetProperty("cases").EnumerateArray())
        {
            var name = item.GetProperty("name").GetString();
            var envelope = item.GetProperty("envelope").Deserialize<MessageEnvelope>(Options)!;
            Check(envelope.Version == "v2", $"{name}: the record keeps the version");
            Check(TaoEnvelopeVerification.DispositionFor(TaoEnvelopeVerification.Check(envelope, aliceKey)) == TaoEnvelopeVerification.Disposition.Take,
                $"{name} verifies");
            var plaintext = System.Text.Encoding.UTF8.GetString(TaoCore.DecodeBase64Url(item.GetProperty("plaintext").GetString()!));
            Check(TaoCore.DecryptText(bob, envelope) == plaintext, $"{name} opens through the record");
            Check(TaoCore.DecryptText(bob, item.GetProperty("envelope").GetRawText()) == plaintext, $"{name} opens through its JSON");
            Check(TaoCore.MessageKeyForEnvelope(bob, envelope) == item.GetProperty("message_key").GetString(), $"{name}: its message_key");
        }
        foreach (var bad in v2.GetProperty("must_not_open").EnumerateArray())
        {
            var why = bad.GetProperty("why").GetString();
            var envelope = bad.GetProperty("envelope").Deserialize<MessageEnvelope>(Options)!;
            Check(TaoEnvelopeVerification.DispositionFor(TaoEnvelopeVerification.Check(envelope, aliceKey)) == TaoEnvelopeVerification.Disposition.Take,
                $"{why}: still alice's signature");
            var opened = true;
            try { TaoCore.DecryptText(bob, envelope); } catch (InvalidOperationException) { opened = false; }
            Check(!opened, $"{why} does not open");
        }
        foreach (var forged in v2.GetProperty("invalid").EnumerateArray())
        {
            var envelope = forged.GetProperty("envelope").Deserialize<MessageEnvelope>(Options)!;
            Check(TaoEnvelopeVerification.DispositionFor(TaoEnvelopeVerification.Check(envelope, aliceKey)) == TaoEnvelopeVerification.Disposition.DropAcked,
                $"{forged.GetProperty("why").GetString()} is dropped");
        }
        var legacy = root.GetProperty("message_key").GetProperty("envelope").Deserialize<MessageEnvelope>(Options)!;
        Check(legacy.Version is null, "The message_key vector is a v1 envelope");
        Check(TaoEnvelopeVerification.DispositionFor(TaoEnvelopeVerification.Check(legacy, aliceKey)) == TaoEnvelopeVerification.Disposition.Take,
            "A stored v1 envelope verifies on the v1 canon");
        Check(TaoCore.DecryptText(bob, legacy) == root.GetProperty("message_key").GetProperty("plaintext").GetString(),
            "A stored v1 envelope still opens");
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
