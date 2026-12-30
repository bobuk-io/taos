using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.ApplicationModel.DataTransfer;

namespace TaoWindows;

/**
 * What a message's text can do (docs/client-ui.md §4.9, §4.14): its links, its menu on a right click, Copy and Copy Code —
 * and where the keyboard is once a message is sent or a chat opened.
 */
public sealed partial class MainPage
{
    /** Runs what a click started: an error goes to the status line; without this it would end the app (an async void handler). */
    private async Task GuardAsync(Func<Task> action)
    {
        try { await action(); }
        catch (Exception error) { ConnectionStatus.Text = error.Message; }
    }

    // ---- links ----

    /** docs/client.md "`taos://` links in message text": outside only for http(s) and mailto, TaoS's own through the app's link handling. */
    private async void MessageLink_Opened(string address)
    {
        await GuardAsync(async () =>
        {
            switch (TaoLinkPolicy.Of(address))
            {
                case TaoLinkKind.Outside:
                    if (await TryPlayYouTubeAsync(address)) break;
                    await Windows.System.Launcher.LaunchUriAsync(new Uri(address));
                    break;
                case TaoLinkKind.App:
                    await _linkGate.WaitAsync();
                    // Neither scanned nor from the camera: a contact asks first, a safety code only compares, a transfer waits.
                    try { await HandleTaoLinkAsync(address); }
                    finally { _linkGate.Release(); }
                    break;
            }
        });
    }

    // ---- the menu ----

    private bool _messageMenuOpen;

    /** A right click on text without a selection opens the message's menu; with one, the text's own Copy does. */
    private void MessageText_MenuRequested(object? sender, object args)
    {
        if (sender is FrameworkElement { DataContext: TaoMessageViewModel message } element) ShowMessageActions(element, message);
    }

    /** Copy and, for a message with fenced code, Copy Code (docs/client-ui.md §4.14). */
    private IEnumerable<MenuFlyoutItem> CopyTextMenuItems(TaoMessageViewModel message)
    {
        if (message.Attachments.FirstOrDefault(attachment => attachment.HasTranscript)?.Description is { } transcript)
        {
            var copy = new MenuFlyoutItem { Text = TaoText.Get("copy_transcript"), Icon = new SymbolIcon(Symbol.Copy) };
            copy.Click += (_, _) => CopyText(transcript);
            yield return copy;
        }
        if (message.TextVisibility != Visibility.Visible || string.IsNullOrWhiteSpace(message.Text)) yield break;
        yield return new MenuFlyoutItem
        {
            Text = TaoText.Get("message_copy"),
            Icon = new SymbolIcon(Symbol.Copy),
            Tag = new TaoMessageAction("copy", message.ContactId, message.MessageId, null)
        };
        if (TaoMarkdown.FencedCode(message.Text) is null) yield break;
        yield return new MenuFlyoutItem
        {
            Text = TaoText.Get("message_copy_code"),
            Icon = new FontIcon { Glyph = "\uE943" },
            Tag = new TaoMessageAction("copy-code", message.ContactId, message.MessageId, null)
        };
    }

    private void TranscriptMore_Click(object sender, RoutedEventArgs args)
    {
        if (sender is FrameworkElement { DataContext: TaoMessageAttachmentViewModel attachment }) attachment.ToggleTranscript();
    }

    private static void CopyText(string text)
    {
        var package = new DataPackage { RequestedOperation = DataPackageOperation.Copy };
        package.SetText(text);
        Clipboard.SetContent(package);
    }

    // ---- the keyboard ----

    /**
     * Puts the keyboard into a composer once the click or key that led here is over. A text box the person has moved to
     * meanwhile keeps it, and so does an open dialog.
     */
    private void FocusComposer(TextBox composer)
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (!composer.IsEnabled || XamlRoot is null) return;
            if (Microsoft.UI.Xaml.Media.VisualTreeHelper.GetOpenPopupsForXamlRoot(XamlRoot).Any(popup => popup.IsOpen)) return;
            if (FocusManager.GetFocusedElement(XamlRoot) is TextBox { IsEnabled: true } other && !ReferenceEquals(other, composer)
                && !ReferenceEquals(other, ComposerBox) && !ReferenceEquals(other, ThreadComposerBox)) return;
            composer.Focus(FocusState.Programmatic);
        });
    }
}
