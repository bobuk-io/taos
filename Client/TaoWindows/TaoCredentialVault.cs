using Windows.Security.Credentials;

namespace TaoWindows;

/**
 * docs/client.md "Account spaces" on Windows: the identities in the Credential Vault. The primary space's entry is the one
 * every earlier build made (resource "TaoSilence", user name the account id); another space's resource is
 * "TaoSilence.slot", so an earlier build, which erases "TaoSilence", never reaches it.
 */
internal sealed class TaoCredentialVault : ITaoKeyVault
{
    private const string Resource = "TaoSilence";
    private readonly PasswordVault _vault = new();

    private static string ResourceOf(string slot) => slot == TaoAccountSlot.Primary ? Resource : Resource + "." + slot;

    public string Read(string slot, string accountId)
    {
        var credential = _vault.Retrieve(ResourceOf(slot), accountId);
        credential.RetrievePassword();
        return credential.Password;
    }

    public void Save(string slot, string accountId, string export) => _vault.Add(new PasswordCredential(ResourceOf(slot), accountId, export));

    public void Remove(string slot, string accountId)
    {
        try { _vault.Remove(_vault.Retrieve(ResourceOf(slot), accountId)); }
        catch (Exception error) when (error.HResult == TaoIdentityLaunch.ElementNotFound) { }
    }

    public void RemoveAll(string slot)
    {
        IReadOnlyList<PasswordCredential> entries;
        try { entries = _vault.FindAllByResource(ResourceOf(slot)); }
        catch (Exception error) when (error.HResult == TaoIdentityLaunch.ElementNotFound) { return; }
        foreach (var entry in entries)
        {
            try { _vault.Remove(entry); }
            catch (Exception error) when (error.HResult == TaoIdentityLaunch.ElementNotFound) { }
        }
    }

    public IReadOnlySet<string>? Slots()
    {
        try
        {
            var slots = new HashSet<string>(StringComparer.Ordinal);
            foreach (var entry in _vault.RetrieveAll())
            {
                if (entry.Resource == Resource) slots.Add(TaoAccountSlot.Primary);
                else if (entry.Resource.StartsWith(Resource + ".", StringComparison.Ordinal) && entry.Resource[(Resource.Length + 1)..] is var slot
                    && slot != TaoAccountSlot.Primary && TaoAccountSlot.IsValid(slot)) slots.Add(slot);
            }
            return slots;
        }
        catch (Exception error) when (error.HResult == TaoIdentityLaunch.ElementNotFound) { return new HashSet<string>(); }
        catch (Exception) { return null; } // No answer: nobody is ruled out.
    }
}
