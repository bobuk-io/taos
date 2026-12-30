using System.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using Windows.ApplicationModel.DataTransfer;

namespace TaoWindows;

/** Locations (docs/protocol.md "Locations" and "Maps", docs/client-ui.md): a card's Open map. Windows only shows them. */
public sealed partial class MainPage
{
    /** With the server's map styles a dialog draws the point; without them the point opens on openstreetmap.org. */
    private async void LocationOpenMap_Click(object sender, RoutedEventArgs args)
    {
        if (sender is not Button { DataContext: TaoMessageViewModel { Location: { } location } } button) return;
        button.IsEnabled = false;
        try
        {
            if (await MapConfigAsync() is { } config)
            {
                await ShowLocationMapAsync(location, config);
                return;
            }
        }
        catch (Exception exception)
        {
            // No WebView2, or the dialog could not open: the browser still shows the point.
            ConnectionStatus.Text = TaoText.Get("map_unavailable", exception.Message);
        }
        finally
        {
            button.IsEnabled = true;
        }
        await OpenLocationInBrowserAsync(location);
    }

    /**
     * **Stop Sharing** on the card of this account's own live location, which a phone runs (docs/client.md "Live
     * locations"): a `stopped` to the peer and to the account's other devices — the sharing phone ends it when it reads
     * its copy. Windows starts no live location itself.
     */
    private async void LocationStopLive_Click(object sender, RoutedEventArgs args)
    {
        if (sender is not Button { DataContext: TaoMessageViewModel { Location: { Live: { } live } location } message } button
            || _publicIdentity is null || !message.IsOutgoing
            || !location.IsLive(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds())) return;
        var contact = _contacts.FirstOrDefault(item => item.AccountId == message.ContactId);
        if (contact is null || TaoGroups.IsSharedChat(contact.AccountId)) return; // No live locations in We or a group.
        button.IsEnabled = false;
        var seq = live.Seq + 1;
        var target = message.ClientMessageId ?? message.MessageId;
        try
        {
            await SendChatControlAsync(contact.AccountId, contact.EncryptionPublicKey,
                TaoLocationUpdate.StopPayload(target, seq, null),
                TaoLocationUpdate.StopPayload(target, seq, contact.AccountId));
            await _localStore.ApplyLiveLocationAsync(contact.AccountId, "outgoing", new TaoLocationUpdate(target, seq, true, null));
            await LoadMessagesAsync(contact);
        }
        catch (Exception)
        {
            ConnectionStatus.Text = TaoText.Get("live_stop_failed");
            button.IsEnabled = true;
        }
    }

    /** Offline, or a server that draws no maps: no configuration. */
    private async Task<TaoMapConfig?> MapConfigAsync()
    {
        try
        {
            EnsureServerClient();
            return await _server!.GetMapConfigAsync();
        }
        catch (Exception)
        {
            return null;
        }
    }

    private async Task OpenLocationInBrowserAsync(TaoLocation location)
    {
        try
        {
            if (!await Windows.System.Launcher.LaunchUriAsync(location.OpenStreetMapUri))
                ConnectionStatus.Text = TaoText.Get("browser_failed");
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("browser_failed_why", exception.Message);
        }
    }

    /**
     * A WebView2 set up like a Mini App's, showing the page TaoMapPage makes: MapLibre with the server's style (the
     * dark one in a dark theme) and a pin. The page itself is served from memory, so the style URL, which may carry
     * the map provider's key, is never written anywhere.
     */
    private async Task ShowLocationMapAsync(TaoLocation location, TaoMapConfig config)
    {
        var dark = ActualTheme == ElementTheme.Dark;
        var page = Encoding.UTF8.GetBytes(TaoMapPage.Html(location, config.Style(dark), dark));
        var webView = new Microsoft.UI.Xaml.Controls.WebView2
        {
            Width = 500,
            Height = 360,
            DefaultBackgroundColor = ToColor(CurrentThemeTokens(dark).ChatBackground)
        };
        await webView.EnsureCoreWebView2Async();
        var core = webView.CoreWebView2;
        core.Settings.AreDefaultContextMenusEnabled = false;
        core.Settings.AreDevToolsEnabled = false;
        core.Settings.AreHostObjectsAllowed = false;
        core.Settings.IsStatusBarEnabled = false;
        core.Settings.IsWebMessageEnabled = false;
        core.Settings.IsZoomControlEnabled = false;
        core.AddWebResourceRequestedFilter(TaoMapPage.Origin + "*", CoreWebView2WebResourceContext.All);
        core.WebResourceRequested += (_, request) =>
        {
            request.Response = request.Request.Uri == TaoMapPage.Origin
                ? core.Environment.CreateWebResourceResponse(new MemoryStream(page).AsRandomAccessStream(), 200, "OK",
                    "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store")
                : core.Environment.CreateWebResourceResponse(null, 404, "Not Found", "");
        };
        core.NavigationStarting += (_, navigation) =>
        {
            if (navigation.Uri != TaoMapPage.Origin) navigation.Cancel = true;
        };
        // The map's attribution links open in the browser, on a click only.
        core.NewWindowRequested += async (_, window) =>
        {
            window.Handled = true;
            if (!Uri.TryCreate(window.Uri, UriKind.Absolute, out var uri) || uri.Scheme != Uri.UriSchemeHttps) return;
            try { await Windows.System.Launcher.LaunchUriAsync(uri); }
            catch (Exception) { /* Nothing else to do with an attribution link. */ }
        };

        var openInBrowser = new HyperlinkButton { Content = TaoText.Get("map_open_browser") };
        openInBrowser.Click += async (_, _) => await GuardAsync(() => OpenLocationInBrowserAsync(location));
        var copyCoordinates = new HyperlinkButton { Content = TaoText.Get("map_copy_coordinates") };
        copyCoordinates.Click += (_, _) =>
        {
            var package = new DataPackage();
            package.SetText(location.Coordinates);
            Clipboard.SetContent(package);
        };
        var dialog = new ContentDialog
        {
            Title = location.Preview,
            Content = new StackPanel
            {
                Spacing = 8,
                Children =
                {
                    webView,
                    new TextBlock
                    {
                        Text = location.Address is { } address ? $"{address}\n{location.Details}" : location.Details,
                        TextWrapping = TextWrapping.Wrap,
                        IsTextSelectionEnabled = true
                    },
                    new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, Children = { openInBrowser, copyCoordinates } }
                }
            },
            CloseButtonText = TaoText.Get("common_close"),
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = Content.XamlRoot
        };
        core.Navigate(TaoMapPage.Origin);
        try
        {
            await dialog.ShowAsync();
        }
        finally
        {
            webView.Close();
        }
    }
}
