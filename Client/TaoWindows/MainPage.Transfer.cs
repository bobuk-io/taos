using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/**
 * docs/protocol.md "Account Transfer QR" on Windows: the question before an import, and the key
 * chain the transfer QR of a reissued account carries.
 */
public sealed partial class MainPage
{
    /**
     * "Confirmation": the payload is read first, so a broken, expired or serverless one — or a reissued account's
     * without its key chain — fails at once. Then a transfer that would change the account, its keys or its server
     * here, or a link on a PC with no account, asks, naming the account and the server's host; the scanner (or a
     * picture of the code) on an empty PC, and the same keys on the same server, go on at once. Replacing the account here also
     * asks the device's owner (docs/client.md "Confirming the device's owner": the sign-out case).
     */
    private async Task<bool> ConfirmTransferAsync(string payload, bool scanned)
    {
        TaoTransferIncoming incoming;
        try
        {
            var info = TaoCore.ReadTransferInfo(payload, Facts.Clock);
            var server = TaoServerAddress.Normalize(info.ServerUrl) ?? throw new InvalidOperationException(TaoText.Get("transfer_no_server"));
            incoming = new TaoTransferIncoming(info.AccountId, info.SigningPublicKey, server);
        }
        catch (Exception exception)
        {
            OnboardingStatus.Text = TaoAccountTransfer.Describe(exception);
            return false;
        }
        var current = _identity is not null ? _publicIdentity : null;
        var here = current is null ? null : new TaoTransferHere(current.AccountId, current.SigningPublicKey, _identityStore.StoredServerUrl);
        if (TaoTransferConfirmation.Decide(here, incoming, viaLink: !scanned) is not { } kind) return true;
        var question = new TaoTransferQuestion(kind,
            current is null ? null : string.IsNullOrWhiteSpace(ProfileDisplayName) ? TaoTransferConfirmation.ShortAccount(current.AccountId) : ProfileDisplayName,
            incoming.AccountId, incoming.ServerUrl, here?.ServerUrl);
        var dialog = new ContentDialog
        {
            Title = question.Title,
            Content = new TextBlock { Text = question.Message, TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = question.ConfirmButton, CloseButtonText = TaoText.Get("owner_check_cancel"),
            DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
        };
        if (question.Replaces) dialog.Resources["AccentButtonBackground"] = Application.Current.Resources["SystemFillColorCriticalBrush"];
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return false;
        // The account here goes, or changes its keys or server: its owner says so first.
        return current is null || await ConfirmOwnerAsync(TaoOwnerCheck.Action.Replace);
    }

    /**
     * The key chain this account's transfer QR carries: "" for an account that never reissued its keys; else the chain
     * this process holds, or the account's own from the broker's account lookup, up to this PC's generation; null when
     * none ends at this PC's keys (and the QR is not made).
     */
    private async Task<string?> OwnKeyChainForTransferAsync()
    {
        if (_publicIdentity is not { } own) return null;
        string? Holding() => TaoTransferConfirmation.ChainForTransfer(own.AccountId, own.KeyGeneration, own.SigningPublicKey,
            own.EncryptionPublicKey, Facts.KeyChains.Chain(own.AccountId)?.Json);
        if (Holding() is { } held) return held;
        try
        {
            EnsureServerClient();
            if (_server is { } server) await server.GetAccountAsync(own.AccountId);
        }
        catch (Exception) { return null; }
        return Holding();
    }
}
