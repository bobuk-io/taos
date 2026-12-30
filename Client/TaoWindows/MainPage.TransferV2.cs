using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace TaoWindows;

/**
 * docs/client.md "Moving the account with a code" and docs/client-ui.md §4.22.15 on Windows: on a broker
 * that lists transfer-v2, Settings › Transfer this account… shows the keyless link-device Baukode instead of the v1 QR,
 * compares the code and seals the payload to the new device; and every place that reads a
 * transfer link or code also joins a link-device one, then imports what it opens through the ordinary transfer path.
 */
public sealed partial class MainPage
{
    /**
     * Side A, after the owner check. False only when the broker is known not to offer v2 (the v1 QR follows); true when
     * the v2 screen ran or the broker could not be asked (no v1 QR then: it may well offer v2).
     */
    private async Task<bool> TryShowTransferV2Async()
    {
        try { EnsureServerClient(); } catch (Exception) { return false; }
        if (_server is not { } server || _identity is null) return false;
        try
        {
            if (!(await server.GetCapabilitiesAsync()).Contains(TaoTransferV2.Capability)) return false;
        }
        catch (Exception error)
        {
            ConnectionStatus.Text = TaoText.Get("transfer_v2_failed", error.Message);
            return true;
        }
        while (_identity is { } identity && ReferenceEquals(server, _server))
        {
            if (await OwnKeyChainForTransferAsync() is not { } keyChain)
            {
                ConnectionStatus.Text = TaoText.Get("transfer_key_chain_unknown");
                return true;
            }
            var serverUrl = TaoServerAddress.Normalize(_identityStore.ServerUrl) ?? _identityStore.ServerUrl;
            TaoTransferOfferSession session;
            try
            {
                var opened = await server.OpenTransferAsync();
                var label = DeviceLabelBox.Text;
                var deviceId = _identityStore.DeviceId;
                // The same payload a v1 QR carries, made on Add: created_at then, the server, a reissued account's chain.
                session = new TaoTransferOfferSession(opened, TaoCore.TransferOfferNew(), serverUrl, server,
                    () => Task.FromResult(TaoCore.TransferLink(identity, deviceId, label, serverUrl, DateTimeOffset.UtcNow, keyChain)));
            }
            catch (Exception error)
            {
                ConnectionStatus.Text = TaoText.Get("transfer_v2_failed", error.Message);
                return true;
            }
            if (!await ShowTransferOfferAsync(session)) return true;
        }
        return true;
    }

    /** The rendezvous's dialog; true when the person asked for a new code. */
    private async Task<bool> ShowTransferOfferAsync(TaoTransferOfferSession session)
    {
        var note = new TextBlock { TextWrapping = TextWrapping.Wrap, Opacity = 0.75, Text = TaoText.Get("transfer_v2_waiting") };
        var card = new Border
        {
            Background = new SolidColorBrush(Colors.White), CornerRadius = new CornerRadius(8), Padding = new Thickness(12),
            HorizontalAlignment = HorizontalAlignment.Center, Child = await CodeImageAsync(session.Link, LargeCodeSize)
        };
        var waiting = new StackPanel { Spacing = 12 };
        waiting.Children.Add(new TextBlock { Text = TaoText.Get("transfer_v2_scan_hint"), TextWrapping = TextWrapping.Wrap });
        waiting.Children.Add(card);
        waiting.Children.Add(note);
        var dialog = new ContentDialog
        {
            Title = TaoText.Get("transfer_v2_title"), Content = waiting,
            PrimaryButtonText = TaoText.Get("transfer_v2_copy_link"), CloseButtonText = TaoText.Get("transfer_v2_cancel"),
            DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
        };
        var showNew = false;
        void Show(TaoTransferOfferPhase phase)
        {
            switch (phase)
            {
                case TaoTransferOfferPhase.Asking asking:
                    dialog.Title = TaoText.Get("transfer_v2_add_title", asking.Label);
                    dialog.Content = new TextBlock { Text = TaoText.Get("transfer_v2_add_body", TaoTransferV2.CodeShown(asking.Code)), TextWrapping = TextWrapping.Wrap };
                    dialog.PrimaryButtonText = TaoText.Get("transfer_v2_add");
                    break;
                case TaoTransferOfferPhase.Sending:
                    dialog.Content = new TextBlock { Text = TaoText.Get("transfer_v2_sending"), TextWrapping = TextWrapping.Wrap };
                    dialog.PrimaryButtonText = "";
                    break;
                case TaoTransferOfferPhase.Delivered delivered:
                    dialog.Title = TaoText.Get("transfer_v2_title");
                    dialog.Content = new TextBlock { Text = TaoText.Get("transfer_v2_delivered", delivered.Label), TextWrapping = TextWrapping.Wrap };
                    dialog.PrimaryButtonText = "";
                    dialog.CloseButtonText = TaoText.Get("transfer_v2_close");
                    break;
                case TaoTransferOfferPhase.Ended { Failure: null }:
                    dialog.Hide();
                    break;
                case TaoTransferOfferPhase.Ended ended:
                    // The Baukode is hidden with the rendezvous; a new code is one click away.
                    dialog.Title = TaoText.Get("transfer_v2_title");
                    dialog.Content = new TextBlock { Text = ended.Failure!.Value.Message(), TextWrapping = TextWrapping.Wrap };
                    dialog.PrimaryButtonText = TaoText.Get("transfer_v2_show_new");
                    dialog.CloseButtonText = TaoText.Get("transfer_v2_close");
                    break;
            }
        }
        session.PhaseChanged += Show;
        dialog.PrimaryButtonClick += async (_, click) =>
        {
            switch (session.Phase)
            {
                case TaoTransferOfferPhase.Waiting:
                    click.Cancel = true;
                    if (TaoSecretClipboard.Copy(session.Link)) note.Text = TaoText.Get("transfer_v2_link_copied");
                    break;
                case TaoTransferOfferPhase.Asking:
                    click.Cancel = true;
                    var deferral = click.GetDeferral();
                    try { await session.AddAsync(); }
                    finally { deferral.Complete(); }
                    break;
                case TaoTransferOfferPhase.Ended { Failure: not null }:
                    showNew = true;
                    break;
                default:
                    click.Cancel = true;
                    break;
            }
        };
        using var polling = new CancellationTokenSource();
        var running = session.RunAsync(polling.Token);
        try { await dialog.ShowAsync(); }
        finally
        {
            session.PhaseChanged -= Show;
            polling.Cancel();
            try { await running; } catch (Exception) { /* Polling ends with the dialog. */ }
            // Cancel, closing the dialog or leaving: the rendezvous is cancelled unless it is over.
            if (!session.Finished) await session.CancelAsync();
        }
        return showNew;
    }

    /**
     * Side N: a link-device link from the scanner, a picture of a code (<paramref name="scanned"/>), a pasted or an opened link.
     * Joins once with this PC's label, shows the code until the payload comes, and imports it through ConnectAccountAsync,
     * where the confirmation rules of a v1 payload apply (a link on an empty PC still asks).
     */
    private async Task JoinTransferV2Async(string link, bool scanned)
    {
        TaoCore.TransferJoin join;
        TaoTransferJoinClient client;
        try
        {
            join = TaoCore.TransferJoinNew(link);
            client = new TaoTransferJoinClient(join.Server);
        }
        catch (Exception) { ReportLinkError(TaoTransferV2Failure.NotLink.Message()); return; }
        string? payload = null;
        string? failure = null;
        using (client)
        {
            var session = new TaoTransferReceiveSession(join, client);
            string code;
            try { code = await session.JoinAsync(DeviceLabelBox.Text); }
            catch (TaoTransferV2Exception error) { ReportLinkError(error.Message); return; }
            catch (Exception error) { ReportLinkError(TaoText.Get("transfer_v2_failed", error.Message)); return; }
            var content = new StackPanel { Spacing = 8 };
            content.Children.Add(new TextBlock { Text = TaoText.Get("transfer_v2_code_body"), TextWrapping = TextWrapping.Wrap });
            content.Children.Add(new TextBlock { Text = TaoText.Get("transfer_v2_server_line", TaoServerAddress.Host(join.Server)), Opacity = 0.75 });
            var dialog = new ContentDialog
            {
                Title = TaoText.Get("transfer_v2_code_title", TaoTransferV2.CodeShown(code)), Content = content,
                CloseButtonText = TaoText.Get("transfer_v2_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
            };
            using var waiting = new CancellationTokenSource();
            async Task WaitAsync()
            {
                try { payload = await session.PayloadAsync(waiting.Token); }
                catch (OperationCanceledException) { return; }
                catch (TaoTransferV2Exception error) { failure = error.Message; }
                catch (Exception error) { failure = TaoText.Get("transfer_v2_failed", error.Message); }
                dialog.Hide();
            }
            var wait = WaitAsync();
            await dialog.ShowAsync();
            waiting.Cancel();
            await wait;
        }
        if (failure is not null) { ReportLinkError(failure); return; }
        if (payload is null) return; // Cancel: this side only stops waiting.
        TransferPayloadBox.Text = string.Empty; // The link has served; the payload never shows in the box.
        await ConnectAccountAsync(scanned, payload: payload);
    }
}
