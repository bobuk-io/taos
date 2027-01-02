namespace TaoWindows;

/// <summary>
/// docs/client.md "Message authenticity": who signed an envelope, whether the signature holds under
/// that account's key (the Rust core's math, the same vectors run there), and what the policy makes
/// of the answer.
/// </summary>
internal static class TaoEnvelopeVerification
{
    internal enum Policy
    {
        /// <summary>An envelope that fails is taken and reported.</summary>
        Warn,
        /// <summary>
        /// An envelope that fails is acknowledged and dropped: never shown, never stored. One whose
        /// signer's key nobody has waits in the inbox and is skipped in history.
        /// </summary>
        Drop,
    }

    /// <summary>Drop since 2026-11-10; warn was the first day.</summary>
    internal const Policy CurrentPolicy = Policy.Drop;

    internal enum Verdict
    {
        /// <summary>The envelope is its signer's.</summary>
        Verified,
        /// <summary>Nobody's envelope: the key is not the signer's, or the signature does not hold under it.</summary>
        Failed,
        /// <summary>The signer's key is not known here (yet): nothing could be checked.</summary>
        UnknownKey,
    }

    internal readonly record struct Outcome(Verdict Verdict, string? Reason = null);

    internal enum Disposition
    {
        /// <summary>Decrypt and store it.</summary>
        Take,
        /// <summary>Acknowledge it so the inbox moves on, and drop it.</summary>
        DropAcked,
        /// <summary>Leave it in the inbox for a poll that has the key.</summary>
        RetryLater,
    }

    internal const string KeyNamesAnotherAccount = "the signing key is not the one the account id names";
    internal const string SignatureDoesNotVerify = "the signature does not verify under the signer's key";
    /// <summary>docs/protocol.md "Retired keys": from the inbox, a retired key whose retirement this device learned of 7 days ago or more.</summary>
    internal const string RetiredWindowClosed = "a retired key, learned of more than 7 days ago";

    /// <summary>
    /// docs/protocol.md "Envelope v1, read only": null when the envelope may be read — a v2 one, or a v1
    /// one from a stored page (history, history/around, Saved Messages, a report, a bot's banner) signed before
    /// 2026-11-11 — and the reason otherwise. A v1 envelope from the inbox or the live socket fails like a bad signature,
    /// before any key is looked at. The rule is tao-core's envelope_v1_problem.
    /// </summary>
    internal static string? V1Problem(MessageEnvelope envelope, bool fromHistory)
    {
        if (envelope.Version is not null) return null;
        try { return TaoCore.EnvelopeV1Problem(System.Text.Json.JsonSerializer.Serialize(envelope), fromHistory); }
        catch (InvalidOperationException) { return "a v1 envelope is read from history only"; }
    }

    /// <summary>The account whose key signed the envelope: the delegate of a delegated copy, else the sender.</summary>
    internal static string Signer(MessageEnvelope envelope) => envelope.DelegatedBy ?? envelope.SenderAccountId;

    internal static Disposition DispositionFor(Outcome outcome, Policy policy = CurrentPolicy) => outcome.Verdict switch
    {
        Verdict.Verified => Disposition.Take,
        Verdict.Failed => policy == Policy.Drop ? Disposition.DropAcked : Disposition.Take,
        _ => policy == Policy.Drop ? Disposition.RetryLater : Disposition.Take,
    };

    /// <summary>
    /// The verdict on <paramref name="envelope"/> under <paramref name="signingPublicKey"/>, the key this
    /// PC holds for its signer. The key must name the signer's account id (the id is the hash of the key)
    /// before any signature math; a null or empty key is no verdict at all.
    /// </summary>
    internal static Outcome Check(
        MessageEnvelope envelope,
        string? signingPublicKey,
        Func<string, string?>? accountIdFor = null,
        Func<MessageEnvelope, string, bool>? verify = null,
        bool fromHistory = false,
        long? nowMs = null,
        TaoServerFacts? facts = null)
    {
        var chains = (facts ?? TaoServerFacts.Shared).KeyChains;
        if (string.IsNullOrEmpty(signingPublicKey))
        {
            return new Outcome(Verdict.UnknownKey);
        }
        // docs/client.md "Key rotation": a signer that reissued its keys is named by its chain, and a retired key verifies
        // only what was sent before it was retired. docs/protocol.md "Retired keys": from the inbox or the live socket a
        // retired key also needs this device to have learned of its retirement less than 7 days ago; a stored page
        // (fromHistory) takes it by its sent_at.
        if (accountIdFor is null && verify is null && chains.Chain(Signer(envelope)) is { } chain)
        {
            if (!chain.Keys.Contains(signingPublicKey)) return new Outcome(Verdict.Failed, KeyNamesAnotherAccount);
            var now = nowMs ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            string verdict;
            try
            {
                verdict = TaoCore.EnvelopeKeyVerdict(System.Text.Json.JsonSerializer.Serialize(envelope, TaoCore.JsonOptions), Signer(envelope), chain.Keys[^1], chain.Json,
                    fromHistory, chains.LearnedAt(Signer(envelope), chain.Json, now), now);
            }
            catch (InvalidOperationException) { verdict = "invalid"; }
            return OutcomeOf(verdict);
        }
        Func<string, string?> accountId = accountIdFor ?? TaoCore.AccountIdForSigningKey;
        if (accountId(signingPublicKey) != Signer(envelope))
        {
            return new Outcome(Verdict.Failed, KeyNamesAnotherAccount);
        }
        Func<MessageEnvelope, string, bool> holds = verify ?? VerifyWithCore;
        return holds(envelope, signingPublicKey)
            ? new Outcome(Verdict.Verified)
            : new Outcome(Verdict.Failed, SignatureDoesNotVerify);
    }

    /// <summary>What asking the broker about a signer again came to.</summary>
    internal enum Lookup
    {
        /// <summary>Its keys came, and its chain with them.</summary>
        Answered,
        /// <summary>The broker knows no such account.</summary>
        Gone,
        /// <summary>No answer: nothing is known about the signer's keys yet.</summary>
        Unreachable,
    }

    /// <summary>
    /// <paramref name="outcome"/>, or for an envelope that failed under the key held here the outcome of checking it once more
    /// after asking the broker about its signer, who may have reissued the keys since (docs/client.md "Key rotation",
    /// Contacts). <paramref name="lookups"/> holds one answer per signer for the whole page, which was read before it. No
    /// answer leaves the envelope unchecked, so the inbox keeps it. Not for a retired key past its window, which no newer key
    /// changes, nor for the own account, whose new keys a <c>401 key_rotated</c> brings.
    /// </summary>
    internal static async Task<Outcome> SettleAsync(
        MessageEnvelope envelope, Outcome outcome, string? ownAccountId, IDictionary<string, Lookup> lookups,
        Func<string, Task<Lookup>> lookUp, Func<Outcome> recheck)
    {
        var signer = Signer(envelope);
        if (outcome.Verdict != Verdict.Failed || outcome.Reason == RetiredWindowClosed || signer == ownAccountId) return outcome;
        if (!lookups.TryGetValue(signer, out var lookup)) lookups[signer] = lookup = await lookUp(signer);
        return lookup switch
        {
            Lookup.Answered => recheck(),
            Lookup.Gone => outcome,
            _ => new Outcome(Verdict.UnknownKey),
        };
    }

    /// <summary>What the core's envelope_key_verdict on a signer with a chain comes to (docs/protocol.md "Retired keys").</summary>
    internal static Outcome OutcomeOf(string verdict) => verdict switch
    {
        "current" or "retired" => new Outcome(Verdict.Verified),
        "retired_window_closed" => new Outcome(Verdict.Failed, RetiredWindowClosed),
        _ => new Outcome(Verdict.Failed, SignatureDoesNotVerify),
    };

    private static bool VerifyWithCore(MessageEnvelope envelope, string signingPublicKey)
    {
        try
        {
            return TaoCore.VerifyEnvelopeSignature(envelope, signingPublicKey);
        }
        catch (InvalidOperationException)
        {
            return false;
        }
    }
}
