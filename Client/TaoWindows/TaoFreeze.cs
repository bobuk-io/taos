using System.Globalization;

namespace TaoWindows;

/**
 * docs/protocol.md "Frozen accounts" and docs/client.md "Frozen accounts": the server admin switched an account off. This
 * account's own freeze shows the frozen notice and stops everything but the freeze check; a contact's marks it and its
 * messages are not delivered. Nothing here touches the UI, so the interop tests read it as it is.
 */
internal static class TaoFreeze
{
    internal const string Capability = "account-freeze";
    internal const string ErrorCode = "account_frozen";
    /** A message the broker refused because its recipient is frozen: out of the outbox, Not sent, no Retry. */
    internal const string MessageStatus = "frozen";
    /** While the notice is up the check runs this often, and at launch, when the window comes forward and on Check Again. */
    internal static readonly TimeSpan CheckInterval = TimeSpan.FromMinutes(5);

    private const string FlagPrefix = "frozen:";

    /** Who a 403 account_frozen is about: null for this account (the notice), else the contact it reached. */
    internal static string? FrozenContact(string frozenAccountId, string ownAccountId) =>
        string.IsNullOrEmpty(frozenAccountId) || frozenAccountId == ownAccountId ? null : frozenAccountId;

    /**
     * The flag kept with the account while it is frozen, so a relaunch shows the notice before any network answer: its
     * frozen_at (0 when not known yet). Null when the account is not remembered as frozen.
     */
    internal static long? ReadFlag(TaoSettingValues settings, string accountId) => settings[FlagPrefix + accountId] switch
    {
        null => null,
        long at => at,
        int at => at,
        _ => 0L,
    };

    internal static void WriteFlag(TaoSettingValues settings, string accountId, long? frozenAt) =>
        settings[FlagPrefix + accountId] = frozenAt ?? 0L;

    internal static void ClearFlag(TaoSettingValues settings, string accountId) => settings.Remove(FlagPrefix + accountId);

    /** frozen_since's date, in the UI culture's general date and short time; null when it is not known. */
    internal static string? Since(long? frozenAt) =>
        frozenAt is > 0 ? DateTimeOffset.FromUnixTimeMilliseconds(frozenAt.Value).ToLocalTime().ToString("g", CultureInfo.CurrentCulture) : null;

    /** The contacts the roster says are frozen now; a mark it no longer gives goes. */
    internal static HashSet<string> FromRoster(IEnumerable<RosterContact> contacts) =>
        contacts.Where(contact => contact.Frozen == true).Select(contact => contact.AccountId).ToHashSet(StringComparer.Ordinal);
}
