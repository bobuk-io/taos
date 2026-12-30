using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

public sealed partial class MainPage
{
    private readonly SemaphoreSlim _linkGate = new(1, 1);

    internal void ReportLinkError(string message)
    {
        if (OnboardingPanel.Visibility == Visibility.Visible) OnboardingStatus.Text = message;
        else ConnectionStatus.Text = message;
    }

    /** A link the person opened, pasted or scanned here goes to the account it is for (MainWindow.Accounts.cs). */
    private Task HandleTaoLinkAsync(string value, bool scanned = false, bool fromCamera = false, int? mark = null) =>
        Host is { } host ? host.OpenLinkAsync(value, scanned, fromCamera, mark) : OpenTaoLinkAsync(value, scanned, fromCamera);

    /**
     * A `taos://` link for this account, from outside, a pasted one, or one read from a picture of a code or the camera. <paramref name="scanned"/>:
     * read by the camera scanner or from a picture of a code, which a transfer treats as the scanner. <paramref name="fromCamera"/>
     * is true only for this PC's own camera scanner (MainPage.CameraQr.cs): only it may mark a safety code verified. A contact link asks before it adds anyone.
     */
    internal async Task OpenTaoLinkAsync(string value, bool scanned = false, bool fromCamera = false)
    {
        try
        {
            switch (TaoLink.Parse(value))
            {
                case TaoLink.Transfer transfer:
                    await SaveComposerDraftAsync();
                    ShowOnboarding();
                    ShowTransferSection();
                    TransferPayloadBox.Text = transfer.Value;
                    OnboardingStatus.Text = TaoText.Get("link_transfer_check");
                    // docs/protocol.md "Account Transfer QR", "Confirmation": a scanned code goes on at once (asking only
                    // when it would change the account, its keys or its server here); a link waits for Connect account.
                    if (scanned) await ConnectAccountAsync(scanned: true);
                    break;
                case TaoLink.LinkDevice linkDevice:
                    // docs/client.md "Moving the account with a code": the link carries no keys; the code decides.
                    await SaveComposerDraftAsync();
                    ShowOnboarding();
                    ShowTransferSection();
                    TransferPayloadBox.Text = linkDevice.Value;
                    OnboardingStatus.Text = TaoText.Get("transfer_v2_link_ready");
                    if (scanned) await ConnectAccountAsync(scanned: true);
                    break;
                case TaoLink.Invite:
                    if (_identity is not null)
                    {
                        ReportLinkError(TaoText.Get("link_already_account"));
                        break;
                    }
                    _incomingInvitation = value.Trim();
                    ShowOnboarding();
                    await ShowInvitationAsync();
                    break;
                case TaoLink.Bundle bundle:
                    if (_identity is null) { ReportLinkError(TaoText.Get("link_need_account")); break; }
                    await ImportContactBundleAsync(bundle.Code);
                    break;
                case TaoLink.Safety safety:
                    await CompareSafetyLinkAsync(safety, fromCamera);
                    break;
            }
        }
        catch (Exception error) { ReportLinkError(error.Message); }
    }

    /**
     * A safety-code link opened from outside, pasted, or read from a picture only compares —
     * it says whether the digits match and marks nothing. Only the camera scanner offers Mark as verified.
     */
    private async Task CompareSafetyLinkAsync(TaoLink.Safety link, bool fromCamera)
    {
        if (_publicIdentity is not { } own) throw new InvalidOperationException(TaoText.Get("link_need_account_safety"));
        var other = link.FirstAccount == own.AccountId ? link.SecondAccount : link.SecondAccount == own.AccountId ? link.FirstAccount : null;
        if (other is null) throw new InvalidOperationException(TaoText.Get("safety_other_accounts"));
        var contact = (await _localStore.GetContactsAsync()).FirstOrDefault(contact => contact.AccountId == other)
            ?? _wePins.GetValueOrDefault(other) ?? throw new InvalidOperationException(TaoText.Get("safety_unknown"));
        var digits = TaoCore.SafetyCode(own.SigningPublicKey, own.EncryptionPublicKey, contact.SigningPublicKey, contact.EncryptionPublicKey);
        var matches = digits == link.Digits;
        var content = new StackPanel { Spacing = 8, MaxWidth = 460 };
        content.Children.Add(new TextBlock
        {
            Text = matches ? TaoText.Get("safety_matches", contact.DisplayName) : TaoText.Get("safety_differs", contact.DisplayName),
            TextWrapping = TextWrapping.Wrap
        });
        if (matches && !fromCamera)
            content.Children.Add(new TextBlock { Text = TaoText.Get("safety_link_compare_only", contact.DisplayName), TextWrapping = TextWrapping.Wrap, Opacity = 0.8 });
        var result = await new ContentDialog
        {
            Title = matches ? TaoText.Get("safety_match_title") : TaoText.Get("safety_differ_title"),
            Content = content,
            PrimaryButtonText = matches && fromCamera ? TaoText.Get("safety_mark") : "", CloseButtonText = TaoText.Get("common_close"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
        }.ShowAsync();
        if (fromCamera && matches && result == ContentDialogResult.Primary) await MarkKeysVerifiedAsync(other);
    }

    /**
     * The safety code was compared and matches: the contact (or We/group member) is marked verified here. A first key nobody
     * signed is accepted by it too, so sending resumes.
     */
    private async Task MarkKeysVerifiedAsync(string accountId, bool memberPin = true)
    {
        if (memberPin && _wePins.TryGetValue(accountId, out var pin))
        {
            pin = pin with { KeysVerifiedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), PendingKeys = pin.PendingKeys is { Unsigned: true } ? null : pin.PendingKeys };
            _wePins[accountId] = pin;
            await _localStore.SetWeDataAsync("pin:" + accountId, JsonSerializer.Serialize(pin));
        }
        if ((await _localStore.GetContactsAsync()).FirstOrDefault(contact => contact.AccountId == accountId) is { } held)
        {
            if (held.PendingKeys is { Unsigned: true } unsigned) await _localStore.AcceptPendingKeysAsync(accountId, expected: unsigned);
            await _localStore.SetKeysVerifiedAsync(accountId, true);
        }
        await LoadCachedDataAsync();
    }
}
