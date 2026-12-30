using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/**
 * docs/client-ui.md §4.22.11 on Windows: no screen of TaoS's own — Windows Hello comes up after the action's own
 * confirmation and the action runs only once it succeeds; cancelled, nothing happens and nothing is said. Without Windows
 * Hello a warning takes its place, with Show Anyway (the transfer QR) or Continue Anyway, and Cancel as the default.
 */
public sealed partial class MainPage
{
    private async Task<bool> ConfirmOwnerAsync(TaoOwnerCheck.Action action)
    {
        var window = App.MainWindowInstance is { } main ? WinRT.Interop.WindowNative.GetWindowHandle(main) : IntPtr.Zero;
        switch (await TaoOwnerCheck.AskAsync(action, window))
        {
            case TaoOwnerCheckResult.Verified:
                return true;
            case TaoOwnerCheckResult.CannotAsk:
                var warning = new ContentDialog
                {
                    Title = TaoText.Get("owner_check_no_passcode_title"),
                    Content = new TextBlock { Text = TaoText.Get("owner_check_no_passcode_body"), TextWrapping = TextWrapping.Wrap },
                    PrimaryButtonText = TaoText.Get(action == TaoOwnerCheck.Action.Transfer ? "owner_check_show_anyway" : "owner_check_continue_anyway"),
                    CloseButtonText = TaoText.Get("owner_check_cancel"),
                    DefaultButton = ContentDialogButton.Close,
                    XamlRoot = XamlRoot,
                };
                return await warning.ShowAsync() == ContentDialogResult.Primary;
            default:
                return false;
        }
    }
}
