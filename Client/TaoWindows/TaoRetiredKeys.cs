namespace TaoWindows;

/**
 * docs/protocol.md "Retired keys" and docs/client.md "Retired keys": what the admin's PC signs again
 * after its own keys changed. A latest revision of a group or We is applied by other devices only under its signer's
 * current key, so the admin signs the next revision — the same content — under its new key, without a question.
 */
internal static class TaoRetiredKeys
{
    /** Whether <paramref name="document"/> is signed by its admin's current key: the strict decision, as for a latest revision seen first. */
    internal static bool UnderCurrentKey(TaoGroupDocument document, TaoGroupSigner admin)
    {
        try { return TaoGroups.Decision(document, admin, null, null) == "apply"; }
        catch (InvalidOperationException) { return false; }
    }

    /** Whether this account administers <paramref name="document"/> and signed it with a key that is no longer its current one. */
    internal static bool Due(TaoGroupDocument? document, string ownAccountId, TaoGroupSigner own) =>
        document is not null && document.AdminAccountId == ownAccountId && !UnderCurrentKey(document, own);

    /**
     * The members a group signed again keeps: the latest revision's, less those who left against it and deleted accounts (as a
     * hand-over's preparation); null when that leaves no group (nobody in one that is not archived).
     */
    internal static IReadOnlyList<string>? GroupMembers(TaoStoredGroup group)
    {
        var membership = group.Membership;
        if (membership.Members.Count == 0 && !group.Document.Archived) return null;
        return membership.Members.Where(id => group.Document.People.Contains(id, StringComparer.Ordinal))
            .OrderBy(id => id, StringComparer.Ordinal).ToList();
    }

    /** We signed again: its people, less those the broker no longer names when this account is in We (the hand-over's rule). */
    internal static IReadOnlyList<string> WeMembers(TaoGroupDocument applied, TaoWeState state)
    {
        var named = state.Members.Select(member => member.AccountId).ToHashSet(StringComparer.Ordinal);
        return (state.Member ? applied.People.Where(named.Contains) : applied.People).OrderBy(id => id, StringComparer.Ordinal).ToList();
    }
}
