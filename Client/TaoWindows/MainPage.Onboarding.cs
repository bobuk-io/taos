using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/**
 * docs/client-ui.md §4.22.1, docs/client.md "The server's address": the first run offers two ways and nothing else —
 * I Have an Invitation and Transfer from Another Device. No server field: the invitation's link or Baukode names the server,
 * a transfer brings it with the account.
 */
public sealed partial class MainPage
{
    /** An invitation link that arrived (taos://invite, a scanned or imported code) for the invitation dialog to show. */
    private string? _incomingInvitation;

    private void InitializeOnboardingText()
    {
        WelcomeBody.Text = TaoText.Get("welcome_body");
        InvitationButton.Content = TaoText.Get("welcome_invitation");
        TransferButton.Content = TaoText.Get("welcome_transfer");
    }

    private async void Invitation_Click(object sender, RoutedEventArgs args)
    {
        try { await ShowInvitationAsync(); }
        catch (Exception error) { ReportLinkError(error.Message); }
    }

    private void ShowTransfer_Click(object sender, RoutedEventArgs args) => ShowTransferSection();

    private void ShowTransferSection()
    {
        TransferSection.Visibility = Visibility.Visible;
        TransferPayloadBox.Focus(FocusState.Programmatic);
    }

    /**
     * Invitation (docs/client.md "Registration by invitation", Windows): a pasted link or the camera's Baukode, the server it
     * names ("Server: host"), the profile name; Continue checks the code on that server, and only then are the keys made
     * and the account registered with the code. The account then comes in as a transfer would, server included.
     */
    private async Task ShowInvitationAsync()
    {
        var link = new TextBox { Header = TaoText.Get("invite_field"), PlaceholderText = "taos://invite?… or https://…/invite/…", Text = _incomingInvitation ?? "",
            IsSpellCheckEnabled = false, IsTextPredictionEnabled = false, MinWidth = 340 };
        _incomingInvitation = null;
        var paste = new Button { Content = TaoText.Get("paste") };
        var scan = new Button { Content = TaoText.Get("invite_scan") };
        var serverLine = new TextBlock { TextWrapping = TextWrapping.Wrap, Opacity = 0.8 };
        var name = new TextBox { Header = TaoText.Get("onboarding_name"), MaxLength = 200 };
        var error = new TextBlock { TextWrapping = TextWrapping.Wrap, Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["SystemFillColorCriticalBrush"] };
        var panel = new StackPanel { Spacing = 12, MinWidth = 340 };
        panel.Children.Add(new TextBlock { Text = TaoText.Get("invite_body"), TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(link);
        panel.Children.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { paste, scan } });
        panel.Children.Add(serverLine);
        panel.Children.Add(name);
        panel.Children.Add(error);
        var dialog = new ContentDialog
        {
            Title = TaoText.Get("invite_title"), Content = new ScrollViewer { Content = panel, MaxHeight = 480 },
            PrimaryButtonText = TaoText.Get("onboarding_continue"), CloseButtonText = TaoText.Get("common_cancel"), DefaultButton = ContentDialogButton.Primary, XamlRoot = XamlRoot
        };
        void Read()
        {
            error.Text = "";
            serverLine.Text = "";
            dialog.IsPrimaryButtonEnabled = false;
            if (string.IsNullOrWhiteSpace(link.Text)) return;
            try
            {
                var invite = TaoInvitation.Parse(link.Text);
                serverLine.Text = TaoText.Get("server_line", TaoServerAddress.Host(invite.Server));
                dialog.IsPrimaryButtonEnabled = true;
            }
            catch (ArgumentException failure) { error.Text = failure.Message; }
        }
        link.TextChanged += (_, _) => Read();
        Read();
        paste.Click += async (_, _) =>
        {
            try
            {
                var content = Windows.ApplicationModel.DataTransfer.Clipboard.GetContent();
                if (content.Contains(Windows.ApplicationModel.DataTransfer.StandardDataFormats.Text)) link.Text = (await content.GetTextAsync()).Trim();
            }
            catch (Exception failure) { error.Text = failure.Message; }
        };
        var scanInstead = false;
        scan.Click += (_, _) => { scanInstead = true; dialog.Hide(); };
        TaoIdentityHandle? created = null;
        dialog.PrimaryButtonClick += async (_, click) =>
        {
            var deferral = click.GetDeferral();
            click.Cancel = true;
            dialog.IsPrimaryButtonEnabled = false;
            try
            {
                var invite = TaoInvitation.Parse(link.Text);
                if (string.IsNullOrWhiteSpace(name.Text)) throw new ArgumentException(TaoText.Get("onboarding_name_missing"));
                var identity = TaoCore.Generate();
                identity.Facts = Facts;
                try
                {
                    using var client = new TaoServerClient(invite.Server, identity, _identityStore.DeviceId);
                    if (!await client.CheckInvitationAsync(invite.Code))
                        throw new InvalidOperationException(TaoText.Get("invite_invalid"));
                    await client.RegisterAccountAsync(name.Text.Trim(), invite.Code);
                    // The new account comes in as any transfer does, with the server the invitation named.
                    TransferPayloadBox.Text = TaoCore.TransferLink(identity, _identityStore.DeviceId, DeviceLabelBox.Text, invite.Server);
                    created = identity;
                    click.Cancel = false;
                }
                finally { if (created is null) identity.Dispose(); }
            }
            catch (HttpRequestException failure) when ((int?)failure.StatusCode == 429) { error.Text = TaoText.Get("invite_too_many"); }
            catch (HttpRequestException failure) when ((int?)failure.StatusCode == 403 && failure.Message.Contains("invite_required", StringComparison.Ordinal))
            { error.Text = TaoText.Get("invite_required"); }
            catch (HttpRequestException failure) when ((int?)failure.StatusCode == 403 && failure.Message.Contains("invite_invalid", StringComparison.Ordinal))
            { error.Text = TaoText.Get("invite_invalid"); }
            catch (Exception failure) { error.Text = failure.Message; }
            finally { dialog.IsPrimaryButtonEnabled = created is null && !string.IsNullOrWhiteSpace(link.Text); deferral.Complete(); }
        };
        var result = await dialog.ShowAsync();
        if (scanInstead) { await ScanCameraQrAsync(); return; }
        if (result != ContentDialogResult.Primary || created is null) return;
        created.Dispose();
        await ConnectAccountAsync(madeHere: true);
    }
}
