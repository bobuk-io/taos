namespace TaoWindows;

/// <summary>
/// docs/client.md "Key rotation": the key chains one account here has seen, by account id, as JSON arrays. Only a chain that holds
/// for its account — checked by the core — is kept, so nothing here is the broker's word alone. Memory only: after a launch a
/// contact whose stored key does not name its account is looked up again (<see cref="NeedsLookup"/>), which brings it back.
/// docs/protocol.md "Retired keys": a held chain is replaced only by one that continues it; another that holds
/// is a conflict, set aside (<see cref="Conflict"/>) for the person, like a changed key. Every record of a chain kept has its
/// <c>learned_at</c> mark (<see cref="LearnedAt"/>), kept with the account through <see cref="MarksAdded"/>.
/// </summary>
internal sealed class TaoKeyChainBook
{
    /// <summary>The capability of brokers with key rotation (docs/protocol.md "Key rotation and device keys").</summary>
    internal const string Capability = "key-rotation";

    internal const string Keep = "keep";
    internal const string Replace = "replace";
    internal const string Conflicting = "conflict";

    private readonly System.Collections.Concurrent.ConcurrentDictionary<string, (string Json, IReadOnlyList<string> Keys)> Chains = new();
    /// <summary>A chain that holds but does not continue the held one, by account id; waits for the person.</summary>
    private readonly System.Collections.Concurrent.ConcurrentDictionary<string, string> Conflicts = new();
    /// <summary>When this device first learned of each chain record (Unix ms), keyed <see cref="MarkKey"/>; set once, never moved.</summary>
    private readonly System.Collections.Concurrent.ConcurrentDictionary<string, long> Marks = new();
    private readonly object Gate = new();

    /// <summary>Told the marks added (key → ms) so the account's store keeps them; null keeps them in memory only.</summary>
    internal Action<IReadOnlyDictionary<string, long>>? MarksAdded { get; set; }

    /// <summary>Told once per chain set aside, with its account id.</summary>
    internal Action<string>? ConflictFound { get; set; }

    /// <summary>What <see cref="Register"/> decides between a held chain and an offered one: the core's chain_replacement, or a test's.</summary>
    internal Func<string, string, string> Replacement { get; set; } = TaoCore.ChainReplacement;

    internal static string MarkKey(string accountId, long generation, string signingPublicKey) => $"{accountId} {generation} {signingPublicKey}";

    /// <summary>
    /// The account's kept marks replace those in memory (an account opened); a mark made in memory before is kept when older.
    /// </summary>
    internal void UseMarks(IReadOnlyDictionary<string, long> kept)
    {
        lock (Gate)
        {
            Marks.Clear();
            foreach (var (key, at) in kept) if (at > 0) Marks[key] = at;
        }
    }

    /// <summary>
    /// Keeps <paramref name="chainJson"/> for <paramref name="accountId"/> when it holds for its own last key and continues the
    /// chain held here ("replace"); the same or a shorter one changes nothing ("keep"); any other is a "conflict", set aside.
    /// Null for an empty, malformed or failing chain. Every record of the chain kept is marked <paramref name="nowMs"/> unless it has a mark.
    /// </summary>
    internal string? Register(string accountId, string? chainJson, long? nowMs = null)
    {
        if (string.IsNullOrEmpty(accountId) || string.IsNullOrEmpty(chainJson)) return null;
        var now = nowMs ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        try
        {
            var last = LastKey(chainJson);
            if (string.IsNullOrEmpty(last) || !TaoCore.VerifyKeyChain(accountId, chainJson, last, null)) return null;
            var keys = TaoCore.KeyChainSigningKeys(chainJson, last);
            string outcome;
            lock (Gate)
            {
                outcome = Chains.TryGetValue(accountId, out var known) ? Replacement(known.Json, chainJson) : Replace;
                if (outcome == Replace) Chains[accountId] = (chainJson, keys);
            }
            switch (outcome)
            {
                case Replace:
                    Conflicts.TryRemove(accountId, out _);
                    Mark(accountId, chainJson, now);
                    break;
                case Conflicting:
                    var previous = Conflicts.TryGetValue(accountId, out var aside) ? aside : null;
                    Conflicts[accountId] = chainJson;
                    if (previous != chainJson) ConflictFound?.Invoke(accountId);
                    break;
                default:
                    if (Chains.TryGetValue(accountId, out var held)) Mark(accountId, held.Json, now);
                    break;
            }
            return outcome;
        }
        catch (Exception error) when (error is System.Text.Json.JsonException or InvalidOperationException or KeyNotFoundException
                                       or DllNotFoundException or EntryPointNotFoundException)
        {
            return null;
        }
    }

    /// <summary>The chain offered for <paramref name="accountId"/> that does not continue the held one, or null.</summary>
    internal string? Conflict(string accountId) => Conflicts.TryGetValue(accountId, out var chain) ? chain : null;

    /// <summary>
    /// The person accepted the account's changed keys, <paramref name="signingPublicKey"/>: the chain set aside, when it ends in
    /// that key, replaces the held one.
    /// </summary>
    internal void AcceptConflict(string accountId, string? signingPublicKey, long? nowMs = null)
    {
        if (string.IsNullOrEmpty(signingPublicKey) || !Conflicts.TryGetValue(accountId, out var offered)) return;
        try
        {
            if (LastKey(offered) != signingPublicKey) return;
            var keys = TaoCore.KeyChainSigningKeys(offered, signingPublicKey);
            lock (Gate)
            {
                if (!Conflicts.TryRemove(new KeyValuePair<string, string>(accountId, offered))) return;
                Chains[accountId] = (offered, keys);
            }
            Mark(accountId, offered, nowMs ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        }
        catch (Exception error) when (error is System.Text.Json.JsonException or InvalidOperationException or KeyNotFoundException
                                       or DllNotFoundException or EntryPointNotFoundException) { }
    }

    /// <summary>
    /// The <c>learned_at</c> marks of <paramref name="chainJson"/>'s records, by generation, as the core's envelope_key_verdict
    /// takes them; a record without one is marked <paramref name="nowMs"/> first.
    /// </summary>
    internal IReadOnlyDictionary<uint, long> LearnedAt(string accountId, string chainJson, long nowMs)
    {
        Mark(accountId, chainJson, nowMs);
        var learned = new Dictionary<uint, long>();
        foreach (var (generation, key) in Records(chainJson))
            if (Marks.TryGetValue(MarkKey(accountId, generation, key), out var at) && generation <= uint.MaxValue) learned[(uint)generation] = at;
        return learned;
    }

    private void Mark(string accountId, string chainJson, long now)
    {
        Dictionary<string, long>? added = null;
        foreach (var (generation, key) in Records(chainJson))
        {
            var markKey = MarkKey(accountId, generation, key);
            if (Marks.TryAdd(markKey, now)) (added ??= [])[markKey] = now;
        }
        if (added is not null)
        {
            try { MarksAdded?.Invoke(added); } catch (Exception) { /* Kept in memory; the next launch marks them anew. */ }
        }
    }

    private static List<(long Generation, string Key)> Records(string chainJson)
    {
        var records = new List<(long, string)>();
        try
        {
            using var chain = System.Text.Json.JsonDocument.Parse(chainJson);
            if (chain.RootElement.ValueKind != System.Text.Json.JsonValueKind.Array) return records;
            foreach (var record in chain.RootElement.EnumerateArray())
            {
                if (record.ValueKind != System.Text.Json.JsonValueKind.Object
                    || !record.TryGetProperty("generation", out var generation) || !generation.TryGetInt64(out var number) || number < 0) continue;
                var key = record.TryGetProperty("signing_public_key", out var signing) && signing.ValueKind == System.Text.Json.JsonValueKind.String
                    ? signing.GetString() ?? "" : "";
                records.Add((number, key));
            }
        }
        catch (System.Text.Json.JsonException) { }
        return records;
    }

    private static string? LastKey(string chainJson)
    {
        using var chain = System.Text.Json.JsonDocument.Parse(chainJson);
        if (chain.RootElement.ValueKind != System.Text.Json.JsonValueKind.Array || chain.RootElement.GetArrayLength() == 0) return null;
        return chain.RootElement[chain.RootElement.GetArrayLength() - 1].GetProperty("signing_public_key").GetString();
    }

    internal (string Json, IReadOnlyList<string> Keys)? Chain(string accountId) =>
        Chains.TryGetValue(accountId, out var chain) ? chain : null;

    /// <summary>Whether <paramref name="signingKey"/> cannot be checked for <paramref name="accountId"/> without asking the broker.</summary>
    internal bool NeedsLookup(string accountId, string signingKey)
    {
        if (TaoCore.AccountIdForSigningKey(signingKey) == accountId) return false;
        return Chain(accountId) is not { } chain || !chain.Keys.Contains(signingKey);
    }

    /// <summary>The chains and the conflicts go; the marks stay until <see cref="UseMarks"/>.</summary>
    internal void Clear()
    {
        Chains.Clear();
        Conflicts.Clear();
    }
}

/// <summary>The key chains of the process's one account (<see cref="TaoServerFacts.Shared"/>): for code that has no account at hand, and the tests.</summary>
internal static class TaoKeyChains
{
    internal const string Capability = TaoKeyChainBook.Capability;
    internal const string Keep = TaoKeyChainBook.Keep;
    internal const string Replace = TaoKeyChainBook.Replace;
    internal const string Conflicting = TaoKeyChainBook.Conflicting;
    private static TaoKeyChainBook Book => TaoServerFacts.Shared.KeyChains;

    internal static Action<IReadOnlyDictionary<string, long>>? MarksAdded { get => Book.MarksAdded; set => Book.MarksAdded = value; }
    internal static string MarkKey(string accountId, long generation, string signingPublicKey) => TaoKeyChainBook.MarkKey(accountId, generation, signingPublicKey);
    internal static void UseMarks(IReadOnlyDictionary<string, long> kept) => Book.UseMarks(kept);
    internal static string? Register(string accountId, string? chainJson, long? nowMs = null) => Book.Register(accountId, chainJson, nowMs);
    internal static string? Conflict(string accountId) => Book.Conflict(accountId);
    internal static void AcceptConflict(string accountId, string? signingPublicKey, long? nowMs = null) => Book.AcceptConflict(accountId, signingPublicKey, nowMs);
    internal static IReadOnlyDictionary<uint, long> LearnedAt(string accountId, string chainJson, long nowMs) => Book.LearnedAt(accountId, chainJson, nowMs);
    internal static (string Json, IReadOnlyList<string> Keys)? Chain(string accountId) => Book.Chain(accountId);
    internal static bool NeedsLookup(string accountId, string signingKey) => Book.NeedsLookup(accountId, signingKey);
    internal static void Clear() => Book.Clear();
}
