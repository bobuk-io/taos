using System.Text.Json;
using System.Text.Json.Serialization;

namespace TaoWindows;

/// <summary>docs/protocol.md "Key bundle v2": an account's checkable signature over its two keys and when it was made (ms).</summary>
internal sealed record KeyBundle(
    [property: JsonPropertyName("version")] int Version,
    [property: JsonPropertyName("issued_at")] long IssuedAt,
    [property: JsonPropertyName("signature")] string Signature);

/// <summary>
/// Keys the broker offered that differ from the pinned ones, held aside with when they came (docs/client.md "Key pinning").
/// <c>Unsigned</c>: the first keys of an account with no signed bundle, on a broker that lists <c>key-bundle-v2</c> — stored,
/// but held like a change: nobody vouched for the encryption key, so nothing is sealed to it until the person decides.
/// </summary>
internal sealed record PendingKeys(
    [property: JsonPropertyName("signing_public_key")] string? SigningPublicKey,
    [property: JsonPropertyName("encryption_public_key")] string EncryptionPublicKey,
    [property: JsonPropertyName("key_bundle")] KeyBundle? KeyBundle,
    [property: JsonPropertyName("seen_at")] long SeenAt,
    [property: JsonPropertyName("unsigned"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] bool Unsigned = false)
{
    internal string ToJson() => JsonSerializer.Serialize(this);

    internal static PendingKeys? FromJson(string? json)
    {
        if (string.IsNullOrEmpty(json)) return null;
        try { return JsonSerializer.Deserialize<PendingKeys>(json); } catch (JsonException) { return null; }
    }
}

/// <summary>
/// docs/client.md "Key pinning and the safety code", step 2: what to do with the keys a payload offers for
/// a contact, given what is pinned. Pure, so the store's one write of a contact asks it.
/// </summary>
internal static class TaoKeyPinning
{
    /// <summary>
    /// <see cref="Verdict.Conflict"/>: the keys are bound only by a chain that holds but does not continue the one held here
    /// (docs/protocol.md "Retired keys", <see cref="TaoKeyChains.Conflict"/>) — the changed-key path, never taken as they are.
    /// </summary>
    internal enum Verdict { Verified, Unbound, KeyNamesAnotherAccount, BundleInvalid, Conflict }

    internal abstract record Decision
    {
        /// <summary>Store these: the first keys, the same keys (with a bundle not held before), or a rotation the account signed.</summary>
        internal sealed record Apply(string SigningPublicKey, string EncryptionPublicKey, KeyBundle? KeyBundle) : Decision;
        /// <summary>Keep the pinned keys, hold these aside and tell the person.</summary>
        internal sealed record Hold(PendingKeys Pending) : Decision;
        /// <summary>
        /// The first keys of an account with no signed bundle on a broker that lists <c>key-bundle-v2</c>: stored — the signing
        /// key names the account, so its messages are read — with <c>Pending</c> (unsigned) set, so sending waits until a
        /// signed bundle comes, the person accepts the key, or the safety code is compared.
        /// </summary>
        internal sealed record Unsigned(string SigningPublicKey, string EncryptionPublicKey, PendingKeys Pending) : Decision;
        /// <summary>Nobody's keys: store nothing of them.</summary>
        internal sealed record Refuse(string Reason) : Decision;
    }

    /// <summary>The capability of brokers that keep signed key bundles (docs/protocol.md "Key bundle v2").</summary>
    internal const string BundleV2Capability = "key-bundle-v2";

    /// <summary>The broker lists <c>key-bundle-v2</c> (set from server-info): unsigned first keys are held.</summary>
    internal static bool BundleRequired => TaoServerFacts.Shared.BundleRequired;

    internal const string KeyNamesAnotherAccount = "the signing key is not the one the account id names";
    internal const string BundleInvalid = "the key bundle is malformed or does not verify under the signing key";

    /// <summary>
    /// The Rust core's check: the id must be the hash of the signing key — or the account's chain (<see cref="TaoKeyChains"/>,
    /// docs/client.md "Key rotation") must hold for the id and both keys; the bundle, when there is one, must verify under it.
    /// </summary>
    internal static Verdict Check(string accountId, string signingPublicKey, string encryptionPublicKey, KeyBundle? bundle, TaoServerFacts? facts = null)
    {
        var chains = (facts ?? TaoServerFacts.Shared).KeyChains;
        var named = TaoCore.AccountIdForSigningKey(signingPublicKey) == accountId;
        if (!named)
        {
            var chain = chains.Chain(accountId);
            if (chain is null || !TaoCore.VerifyKeyChain(accountId, chain.Value.Json, signingPublicKey, encryptionPublicKey))
            {
                // docs/protocol.md "Retired keys": two chains for one account — the pin stays, the person decides.
                return chains.Conflict(accountId) is { } aside && TaoCore.VerifyKeyChain(accountId, aside, signingPublicKey, encryptionPublicKey)
                    ? Verdict.Conflict : Verdict.KeyNamesAnotherAccount;
            }
        }
        if (bundle is null) return Verdict.Unbound;
        var holds = named
            ? TaoCore.VerifyKeyBundle(accountId, signingPublicKey, encryptionPublicKey, bundle)
            : TaoCore.VerifyKeyBundleSignature(signingPublicKey, encryptionPublicKey, bundle);
        return holds ? Verdict.Verified : Verdict.BundleInvalid;
    }

    internal static Decision Decide(
        TaoContact? pinned,
        string accountId,
        string signingPublicKey,
        string encryptionPublicKey,
        KeyBundle? bundle,
        long now,
        Func<string, string, string, KeyBundle?, Verdict>? check = null,
        bool? bundleRequired = null,
        bool? chained = null,
        TaoServerFacts? facts = null)
    {
        facts ??= TaoServerFacts.Shared;
        var verified = false;
        if (!string.IsNullOrEmpty(signingPublicKey))
        {
            switch (check is null ? Check(accountId, signingPublicKey, encryptionPublicKey, bundle, facts) : check(accountId, signingPublicKey, encryptionPublicKey, bundle))
            {
                case Verdict.KeyNamesAnotherAccount: return new Decision.Refuse(KeyNamesAnotherAccount);
                case Verdict.BundleInvalid: return new Decision.Refuse(BundleInvalid);
                case Verdict.Conflict:
                    return new Decision.Hold(new PendingKeys(signingPublicKey, encryptionPublicKey, bundle, now));
                case Verdict.Verified: verified = true; break;
            }
        }
        var signing = string.IsNullOrEmpty(signingPublicKey) ? pinned?.SigningPublicKey ?? "" : signingPublicKey;
        // On a broker with `key-bundle-v2`, keys nobody signed are not taken on first sight —
        // stored with sending paused until a signed bundle (or a chain that holds) binds them. An unsigned pin is no pin.
        var unsignedPin = pinned?.PendingKeys?.Unsigned == true;
        if ((bundleRequired ?? facts.BundleRequired) && !verified && signing.Length > 0
            && (unsignedPin || (pinned is null && !string.IsNullOrEmpty(signingPublicKey)))
            && !((chained ?? facts.KeyChains.Chain(accountId) is not null) && !string.IsNullOrEmpty(signingPublicKey)))
        {
            var held = unsignedPin && pinned!.PendingKeys!.EncryptionPublicKey == encryptionPublicKey ? pinned.PendingKeys : null;
            return new Decision.Unsigned(signing, encryptionPublicKey, held ?? new PendingKeys(signing, encryptionPublicKey, null, now, Unsigned: true));
        }
        if (pinned is null || unsignedPin) return new Decision.Apply(signing, encryptionPublicKey, verified ? bundle : null);
        if (pinned.EncryptionPublicKey == encryptionPublicKey)
        {
            // The same keys; a verified bundle newer than the one held is worth keeping.
            var kept = verified && (pinned.KeyBundle?.IssuedAt ?? 0) < (bundle?.IssuedAt ?? 0) ? bundle : pinned.KeyBundle;
            return new Decision.Apply(signing, encryptionPublicKey, kept);
        }
        // Another encryption key: signed by the account itself and newer than what is pinned it is a rotation; anything else waits.
        if (verified && bundle is not null && (pinned.KeyBundle?.IssuedAt ?? 0) < bundle.IssuedAt)
        {
            return new Decision.Apply(signing, encryptionPublicKey, bundle);
        }
        return new Decision.Hold(new PendingKeys(string.IsNullOrEmpty(signingPublicKey) ? null : signingPublicKey, encryptionPublicKey, bundle, now));
    }

    /// <summary>`taos://safety-code/{own account id}/{contact account id}/{60 digits}`.</summary>
    internal static string Link(string ownAccountId, string contactAccountId, string digits) => $"taos://safety-code/{ownAccountId}/{contactAccountId}/{digits}";

    /// <summary>The 60 digits as three lines of four groups of five.</summary>
    internal static string Formatted(string digits)
    {
        var groups = Enumerable.Range(0, (digits.Length + 4) / 5).Select(i => digits.Substring(5 * i, Math.Min(5, digits.Length - 5 * i))).ToList();
        return string.Join("\n", Enumerable.Range(0, (groups.Count + 3) / 4).Select(row => string.Join(" ", groups.Skip(4 * row).Take(4))));
    }
}
