using System.Net;

namespace TaoWindows;

/**
 * docs/client.md "Retired keys" on Windows: the learned_at marks of the key chains this account's PC
 * holds, kept in its local store; a chain for this account that does not continue the held one said on the status line;
 * and, after this account's keys changed, the groups and We it administers signed again under the current key, without a
 * question. Envelopes in the outbox are signed again when they go (TaoServerClient.SignedNow).
 */
public sealed partial class MainPage
{
    /** "account generation" this launch signed the groups and We again for (or found nothing to sign). */
    private string? _signedAgainFor;

    /** The account's kept marks become the ones in force; new marks go to its store. */
    private async Task LoadKeyChainMarksAsync()
    {
        var store = _localStore;
        try { Facts.KeyChains.UseMarks(await store.GetKeyChainMarksAsync()); }
        catch (Exception) { Facts.KeyChains.UseMarks(new Dictionary<string, long>()); /* Marked anew when first seen. */ }
        Facts.KeyChains.MarksAdded = marks => _ = KeepKeyChainMarksAsync(store, marks);
        var ownId = _publicIdentity?.AccountId;
        Facts.KeyChains.ConflictFound = accountId =>
        {
            if (accountId != ownId) return;
            DispatcherQueue.TryEnqueue(() => ConnectionStatus.Text = TaoText.Get("own_chain_conflict"));
        };
        _signedAgainFor = null;
    }

    private static async Task KeepKeyChainMarksAsync(TaoLocalStore store, IReadOnlyDictionary<string, long> marks)
    {
        try { await store.AddKeyChainMarksAsync(marks); }
        catch (Exception) { /* Kept in memory; the next launch marks them when it sees them. */ }
    }

    /**
     * Once per launch and key generation: each group and We whose latest revision this account administers but signed with
     * a key that is no longer its current one gets the next revision with the same content — members less those who left
     * against it and deleted accounts — signed with the current key. A 409 reads it again and tries once more; any other
     * failure waits for the next launch or key change.
     */
    private async Task SignGroupsAgainIfDueAsync()
    {
        if (_identity is null || _server is null) return;
        PublicIdentity own;
        try { own = TaoCore.ReadPublicIdentity(_identity); }
        catch (InvalidOperationException) { return; }
        var due = $"{own.AccountId} {own.KeyGeneration}";
        if (own.KeyGeneration == 0 || _signedAgainFor == due) return;
        _signedAgainFor = due;
        var signer = new TaoGroupSigner(own.SigningPublicKey, Facts.KeyChains.Chain(own.AccountId)?.Json);
        try
        {
            var sent = false;
            if (_supportsGroups)
            {
                foreach (var groupId in _groups.Values.Where(group => TaoRetiredKeys.Due(group.Document, own.AccountId, signer)).Select(group => group.GroupId).ToList())
                {
                    for (var attempt = 0; attempt < 2; attempt++)
                    {
                        if (GroupOf(groupId) is not { } group || !TaoRetiredKeys.Due(group.Document, own.AccountId, signer)) break;
                        if (TaoRetiredKeys.GroupMembers(group) is not { } members) break;
                        try
                        {
                            var signed = TaoGroups.SignAgain(_identity, group.Document, Math.Max(Facts.Clock.NowMillis(), group.Document.IssuedAt + 1), members);
                            await _server.PutGroupAsync(signed);
                            sent = true;
                            ConnectionStatus.Text = TaoText.Get("group_signed_again", group.Title);
                            break;
                        }
                        catch (HttpRequestException error) when (error.StatusCode == HttpStatusCode.Conflict && attempt == 0)
                        {
                            await RefreshGroupsAsync(force: true);
                        }
                    }
                }
                if (sent) await RefreshGroupsAsync(force: true);
            }
            if (!_supportsWe) return;
            for (var attempt = 0; attempt < 2; attempt++)
            {
                if (_we.Document is not { } applied || !TaoRetiredKeys.Due(applied, own.AccountId, signer)) return;
                try
                {
                    var signed = TaoGroups.SignAgain(_identity, applied, Math.Max(Facts.Clock.NowMillis(), applied.IssuedAt + 1), TaoRetiredKeys.WeMembers(applied, _we));
                    await _server.PutWeDocumentAsync(signed);
                    ConnectionStatus.Text = TaoText.Get("we_signed", signed.Revision);
                    await RefreshWeAsync(signs: false);
                    return;
                }
                catch (HttpRequestException error) when (error.StatusCode == HttpStatusCode.Conflict && attempt == 0)
                {
                    await RefreshWeAsync(signs: false);
                }
            }
        }
        catch (Exception error)
        {
            _signedAgainFor = null; // The next sync tries again.
            ConnectionStatus.Text = TaoText.Get("group_sign_again_failed", TaoBrokerError.Of(error) ?? error.Message);
        }
    }
}
