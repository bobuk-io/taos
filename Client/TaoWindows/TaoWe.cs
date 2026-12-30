using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;

namespace TaoWindows;

internal sealed record TaoWeMember(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("display_name")] string? DisplayName,
    [property: JsonPropertyName("signing_public_key")] string SigningPublicKey,
    [property: JsonPropertyName("encryption_public_key")] string EncryptionPublicKey,
    [property: JsonPropertyName("key_bundle")] KeyBundle? KeyBundle = null,
    /// docs/protocol.md "Frozen accounts": listed while switched off, and sealed no copy (the broker would refuse it).
    [property: JsonPropertyName("frozen")] bool? Frozen = null,
    /// docs/protocol.md "Key rotation and device keys".
    [property: JsonPropertyName("key_chain")] JsonElement? KeyChain = null)
{
    [JsonIgnore] internal bool IsFrozen => Frozen == true;
}
/**
 * GET /v1/we: whether this account is in We and who is. As the broker sends it, <c>Document</c> is the list the admin signed
 * (unchecked), <c>Admin</c> the admin's keys, and for the server admin <c>Manager</c> and Server Admin's <c>List</c>; as this PC
 * keeps it, <c>Document</c> is the list it checked and applied and <c>DocumentRefused</c> says one it could not apply, with none
 * applied, stops We's sending (docs/client.md "We's signed member list").
 */
internal sealed record TaoWeState(
    [property: JsonPropertyName("member")] bool Member,
    [property: JsonPropertyName("members")] List<TaoWeMember> Members,
    [property: JsonPropertyName("document")] TaoGroupDocument? Document = null,
    [property: JsonPropertyName("admin")] TaoGroupMember? Admin = null,
    [property: JsonPropertyName("manager")] bool Manager = false,
    [property: JsonPropertyName("list")] List<TaoWeListEntry>? List = null,
    [property: JsonPropertyName("document_refused")] bool DocumentRefused = false,
    [property: JsonPropertyName("after_sequence")] long AfterSequence = 0,
    [property: JsonPropertyName("hand_over")] bool HandOver = false)
{
    /** A signed list was refused and none is applied: nothing goes to We on the broker's word. */
    [JsonIgnore] internal bool SendingStopped => DocumentRefused && Document is null;
}

/** An entry of Server Admin's list in GET /v1/we (only for the server admin): what its client signs. */
internal sealed record TaoWeListEntry(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("display_name")] string? DisplayName = null);

/** What the admin's client does with Server Admin's list: nothing, sign (only removals), or ask (additions). */
internal sealed record TaoWePlan(string Kind, TaoGroupDocument? Document, IReadOnlyList<TaoWeListEntry> Added, IReadOnlyList<string> Removed)
{
    internal static readonly TaoWePlan None = new("none", null, [], []);
    /** The question's identity: put off, it is not asked again until the list changes. */
    internal string Id => Document is null ? "" : $"{Document.Revision}:{string.Join(',', Document.People)}";
}
internal sealed record TaoWeAccepted(
    [property: JsonPropertyName("message_id")] string MessageId,
    [property: JsonPropertyName("recipient_account_id")] string RecipientAccountId,
    [property: JsonPropertyName("server_sequence")] long ServerSequence);
internal sealed record TaoWeRejected(
    [property: JsonPropertyName("recipient_account_id")] string RecipientAccountId,
    [property: JsonPropertyName("error")] string? Error = null);
internal sealed record TaoWeResult(
    [property: JsonPropertyName("accepted")] List<TaoWeAccepted> Accepted,
    [property: JsonPropertyName("rejected")] List<TaoWeRejected> Rejected,
    [property: JsonPropertyName("missing_account_ids")] List<string> MissingAccountIds);
internal sealed record TaoWePending(string Payload, List<JsonElement> Copies, List<TaoWeAccepted> Accepted, bool Notify);

internal static class TaoWe
{
    internal const string ChatId = "we";
    internal const string Capability = "we-chat";
    internal static string Payload(string json)
    {
        var root = JsonNode.Parse(json)?.AsObject() ?? throw new InvalidDataException("Invalid We payload.");
        root["chat"] = ChatId;
        root.Remove("sync_recipient_account_id");
        root.Remove("sync_server_sequence");
        return root.ToJsonString();
    }

    // Either BOTH routing assertions say We, or NEITHER does. Never discover a direct contact from a We copy.
    internal static bool IsWe(string? brokerChat, string plaintext, out bool valid)
    {
        string? payloadChat = null;
        try
        {
            using var json = JsonDocument.Parse(plaintext);
            if (json.RootElement.ValueKind == JsonValueKind.Object && json.RootElement.TryGetProperty("chat", out var chat)
                && chat.ValueKind == JsonValueKind.String) payloadChat = chat.GetString();
        }
        catch (JsonException) { }
        var brokerWe = brokerChat == ChatId;
        var payloadWe = payloadChat == ChatId;
        valid = brokerWe == payloadWe && (brokerChat is null || brokerWe);
        return brokerWe && payloadWe;
    }

    internal static IReadOnlyList<TaoWeMember> ValidMembers(TaoWeState state, TaoServerFacts? facts = null) => !state.Member ? [] : state.Members
        .Where(member => TaoKeyPinning.Check(member.AccountId, member.SigningPublicKey, member.EncryptionPublicKey, member.KeyBundle, facts)
            is TaoKeyPinning.Verdict.Verified or TaoKeyPinning.Verdict.Unbound)
        .DistinctBy(member => member.AccountId).ToList();

    /**
     * docs/client.md "We's signed member list": the members a copy is sealed for are those the applied signed list names
     * (all of them before one was applied), and none while a list was refused.
     */
    internal static IReadOnlyList<TaoWeMember> Signed(TaoWeState state, IReadOnlyList<TaoWeMember> members, bool? signedRequired = null)
    {
        if (state.Document is { } document)
        {
            var signed = document.People.ToHashSet(StringComparer.Ordinal);
            return members.Where(member => signed.Contains(member.AccountId)).ToList();
        }
        // On a broker with `we-signed`, nobody before a signed list is applied.
        return state.DocumentRefused || (signedRequired ?? SignedRequired) ? [] : members;
    }

    /** The capability of brokers with We's signed member list (docs/protocol.md "We's signed member list"). */
    internal const string SignedCapability = "we-signed";

    /** The broker lists `we-signed` (set from server-info): We seals nothing on the broker's word alone. */
    internal static bool SignedRequired => TaoServerFacts.Shared.SignedRequired;

    /** On a broker with `we-signed`, no signed list applied yet: who is in We is unknown, and a send waits for the list. */
    internal static bool MembershipUnknown(TaoWeState state, bool? signedRequired = null) =>
        (signedRequired ?? SignedRequired) && state.Document is null && !state.DocumentRefused;

    /**
     * The We document the broker named, checked against the applied one by the group rules 1–4 and hand-over (the admin's
     * key bound to its account id, the server admin pinned with groups, revisions only growing, previous chaining, or a
     * hand-over under the previous admin's key or through the chain): applied when it holds, the applied one kept otherwise.
     */
    internal static (TaoGroupDocument? Document, bool Refused, string? Decision) Check(TaoGroupDocument? offered, TaoGroupDocument? applied,
        string? serverAdminAccountId, Func<string, TaoGroupSigner?> signerOf,
        IReadOnlyList<TaoGroupRevision>? chain = null, Func<string, bool>? knows = null)
    {
        if (offered is null) return (applied, false, null);
        if (offered.GroupId != ChatId || signerOf(offered.AdminAccountId) is not { } signer) return (applied, applied is null, "invalid");
        var previousAdmin = applied is not null && applied.AdminAccountId != offered.AdminAccountId ? signerOf(applied.AdminAccountId) : null;
        var decision = TaoGroups.Decision(offered, signer, applied, serverAdminAccountId, previousAdmin);
        if (decision is "apply" or "hand_over") return (offered, false, decision);
        if (decision == "same") return (applied, false, decision);
        if (chain is not null && decision is "other_group_admin" or "invalid" or "foreign_admin"
            && TaoGroups.ChainProves(ChatId, offered, chain, applied, signerOf))
        {
            var checkedChain = TaoGroups.CheckedChain(ChatId, offered, chain, signerOf);
            var isKnown = knows is null
                ? string.IsNullOrEmpty(serverAdminAccountId) || offered.AdminAccountId == serverAdminAccountId
                    || checkedChain.Any(record => record.Document.AdminAccountId == serverAdminAccountId)
                : knows(offered.AdminAccountId) || checkedChain.Any(record => knows(record.Document.AdminAccountId));
            if (applied is not null || isKnown) return (offered, false, "hand_over");
        }
        return (applied, applied is null, decision);
    }

    /**
     * docs/client.md "We's signed member list": whether the author of a We copy stored at <paramref name="serverSequence"/>
     * was in We by the signed lists this device checked. Own copies are outgoing; without lists the broker's word stands;
     * copies older than the earliest list held when that list is past revision 1 are not judged.
     */
    internal static bool Admits(string sender, string ownId, long? serverSequence, IReadOnlyList<TaoGroupRevision> revisions)
    {
        if (sender == ownId) return true;
        if (revisions.Count == 0) return true;
        var oldest = revisions.MinBy(record => record.Document.Revision)!;
        var sequence = serverSequence ?? long.MaxValue;
        if (oldest.Document.Revision > 1 && sequence <= oldest.AfterSequence) return true;
        return TaoGroups.WeMemberAt(sender, sequence, revisions);
    }

    /** Server Admin's list against the latest list applied here: nothing when they agree (or the chain is another admin's), else the next revision. */
    internal static TaoWePlan Plan(IReadOnlyList<TaoWeListEntry> list, TaoGroupDocument? applied, string adminAccountId, long now)
    {
        if (applied is not null && applied.AdminAccountId != adminAccountId) return TaoWePlan.None;
        var wanted = list.Select(entry => entry.AccountId).ToHashSet(StringComparer.Ordinal);
        var have = (applied?.People ?? []).ToHashSet(StringComparer.Ordinal);
        if ((applied is null && wanted.Count == 0) || (applied is not null && wanted.SetEquals(have))) return TaoWePlan.None;
        var document = new TaoGroupDocument(ChatId, (applied?.Revision ?? 0) + 1, applied is null ? "" : TaoGroups.Hash(applied), adminAccountId, "We",
            false, wanted.OrderBy(id => id, StringComparer.Ordinal).ToList(), null, Math.Max(now, (applied?.IssuedAt ?? 0) + 1), null);
        var added = list.Where(entry => !have.Contains(entry.AccountId))
            .OrderBy(entry => entry.DisplayName ?? entry.AccountId, StringComparer.CurrentCultureIgnoreCase).ToList();
        var removed = have.Where(id => !wanted.Contains(id)).OrderBy(id => id, StringComparer.Ordinal).ToList();
        return new(added.Count == 0 ? "sign" : "ask", document, added, removed);
    }

    /** "Anna (a1b2c3…d4e5f6), Boris (…)": each added person with a short id, since a name is the broker's word. */
    internal static string Names(IEnumerable<TaoWeListEntry> entries) => string.Join(", ", entries.Select(entry =>
        string.IsNullOrWhiteSpace(entry.DisplayName) ? Short(entry.AccountId) : $"{entry.DisplayName.Trim()} ({Short(entry.AccountId)})"));

    internal static string Short(string accountId) => accountId.Length <= 12 ? accountId : $"{accountId[..6]}...{accountId[^6..]}";

    /** A Server Admin command that may change the admin's list: the admin's client reads We again after it. */
    internal static bool ChangesList(string? type) => type is "we.add" or "we.remove" or "we.set" or "circle.set" or "account.delete";

    /** The members a We message is sealed for: all but the frozen ones (docs/client.md "Frozen accounts"). */
    internal static IReadOnlyList<TaoWeMember> SealedFor(IReadOnlyList<TaoWeMember> members) => members.Where(member => !member.IsFrozen).ToList();

    /** The list moved under the sender: a copy refused for another reason than a frozen member, or a member that got none. */
    /// <paramref name="leftOut"/>: members left out on purpose (blocked, for a reaction — docs/client.md "Blocking and
    /// reporting"); the broker naming them missing changes nothing.
    internal static bool MembershipChanged(TaoWeResult result, IReadOnlySet<string>? leftOut = null) =>
        result.Rejected.Any(rejected => rejected.Error != TaoFreeze.ErrorCode)
        || result.MissingAccountIds.Any(id => leftOut?.Contains(id) != true);

    // Seal only missing copies. The caller persists the returned plan before sending any of it.
    internal static TaoWePending Prepare(TaoWePending pending, IReadOnlyList<TaoWeMember> members,
        TaoIdentityHandle identity, string deviceId, string ownId)
    {
        var copies = pending.Copies.ToDictionary(copy => copy.GetProperty("recipient_account_id").GetString()!, StringComparer.Ordinal);
        foreach (var member in members)
        {
            if (copies.ContainsKey(member.AccountId) || pending.Accepted.Any(item => item.RecipientAccountId == member.AccountId)) continue;
            var envelope = TaoCore.CreateMessageEnvelopeJson(identity, deviceId, member.AccountId, member.EncryptionPublicKey,
                pending.Payload, !pending.Notify || member.AccountId == ownId ? "suppress" : "notify", ChatId);
            using var json = JsonDocument.Parse(envelope);
            copies[member.AccountId] = json.RootElement.Clone();
        }
        var ids = members.Select(member => member.AccountId).ToHashSet(StringComparer.Ordinal);
        return pending with { Copies = copies.Where(pair => ids.Contains(pair.Key)).Select(pair => pair.Value).ToList() };
    }
}
