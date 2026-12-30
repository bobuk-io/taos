namespace TaoWindows;

internal static class TaoProfileSharing
{
    internal static bool IsRecipient(string accountId, string kind, string ownAccountId) =>
        accountId != ownAccountId && kind != "system";

    internal static async Task<IReadOnlyList<string>> ShareAsync(IEnumerable<TaoContact> contacts, string ownAccountId, Func<TaoContact, Task> send)
    {
        var failed = new List<string>();
        foreach (var contact in contacts.Where(contact => IsRecipient(contact.AccountId, contact.Kind, ownAccountId)))
        {
            try { await send(contact); }
            catch { failed.Add(contact.DisplayName); }
        }
        return failed;
    }
}
