using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace TaoWindows;

/**
 * docs/client.md "Local data": the account's keys are recorded here but did not open (TaoAccountUnreadable.cs). The
 * whole account is this screen — title, body, what Windows said, Try Again, Remove Account from This PC… — over everything; no onboarding, no
 * workspace, links held until the account opens. Try Again runs the launch again.
 */
public sealed partial class MainPage
{
    private Grid? _accountUnreadable;

    private void ShowAccountUnreadable(string? detail)
    {
        WorkspacePanel.Visibility = Visibility.Collapsed;
        OnboardingPanel.Visibility = Visibility.Collapsed;
        if (Content is not Panel root) return;
        if (_accountUnreadable is { } previous) root.Children.Remove(previous);
        var retry = new Button { Content = TaoText.Get("account_unreadable_retry"), MinWidth = 200, HorizontalAlignment = HorizontalAlignment.Center };
        retry.Click += (_, _) => RetryAccountUnreadable();
        var panel = new StackPanel
        {
            MaxWidth = 480, Margin = new Thickness(24), Spacing = 16,
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center
        };
        panel.Children.Add(new FontIcon { Glyph = "", FontSize = 56, HorizontalAlignment = HorizontalAlignment.Center,
            Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] });
        panel.Children.Add(new TextBlock { Text = TaoText.Get("account_unreadable_title"), FontSize = 24, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap, HorizontalAlignment = HorizontalAlignment.Center });
        panel.Children.Add(new TextBlock { Text = TaoText.Get("account_unreadable_body"), TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap });
        if (!string.IsNullOrWhiteSpace(detail))
            panel.Children.Add(new TextBlock { Text = detail, FontSize = 12, TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap,
                IsTextSelectionEnabled = true, Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] });
        panel.Children.Add(retry);
        var remove = new Button { Content = TaoText.Get("space_remove"), MinWidth = 200, HorizontalAlignment = HorizontalAlignment.Center };
        remove.Click += async (_, _) => await GuardAsync(RemoveUnreadableAsync);
        panel.Children.Add(remove);
        _accountUnreadable = new Grid { Background = (Brush)Application.Current.Resources["ApplicationPageBackgroundThemeBrush"] };
        _accountUnreadable.Children.Add(panel);
        root.Children.Add(_accountUnreadable); // Last child: drawn over the other panels.
        retry.Focus(FocusState.Programmatic);
    }

    private void CloseUnreadableScreen()
    {
        if (Content is Panel root && _accountUnreadable is { } screen) root.Children.Remove(screen);
        _accountUnreadable = null;
    }

    private void RetryAccountUnreadable()
    {
        CloseUnreadableScreen();
        _ = StartAsync();
    }
}
