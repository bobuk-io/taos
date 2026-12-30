using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace TaoWindows;

/**
 * docs/client.md "Key rotation" (Contacts) and docs/client-ui.md §4.22.8 on Windows: a contact's keys
 * reissued along its chain are taken, but its chat shows a dismissible note over the timeline — key_reissued_footnote
 * with its name and OK — in the place of the group key banner, until OK or until the contact is marked verified again.
 */
public sealed partial class MainPage
{
    private Border? _keyReissueBanner;
    private TextBlock? _keyReissueText;

    /** For the open direct chat: the note when the store holds one, else nothing. */
    private async Task UpdateKeyReissueBannerAsync(TaoContactViewModel contact)
    {
        long? at = null;
        if (!IsGroupChat(contact.AccountId) && contact.AccountId != TaoWe.ChatId && contact.AccountId != _publicIdentity?.AccountId)
        {
            try { at = await _localStore.GetKeyReissueNoteAsync(contact.AccountId); }
            catch (Exception) { /* No note is shown rather than none kept. */ }
        }
        if (_selectedContact?.AccountId != contact.AccountId) return;
        if (at is null) { if (_keyReissueBanner is not null) _keyReissueBanner.Visibility = Visibility.Collapsed; return; }
        EnsureKeyReissueBanner();
        _keyReissueText!.Text = TaoText.Get("key_reissued_footnote", contact.DisplayName);
        _keyReissueBanner!.Tag = contact.AccountId;
        _keyReissueBanner.Visibility = Visibility.Visible;
    }

    private void EnsureKeyReissueBanner()
    {
        if (_keyReissueBanner is not null) return;
        _keyReissueText = new TextBlock { TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
        var ok = new Button { Content = TaoText.Get("key_reissued_ok"), VerticalAlignment = VerticalAlignment.Center };
        AutomationProperties.SetAutomationId(ok, "key-reissued-ok");
        ok.Click += async (_, _) =>
        {
            if (_keyReissueBanner?.Tag is not string accountId) return;
            _keyReissueBanner.Visibility = Visibility.Collapsed;
            try { await _localStore.DismissKeyReissueNoteAsync(accountId); }
            catch (Exception error) { ConnectionStatus.Text = error.Message; }
        };
        var row = new Grid { ColumnSpacing = 10 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var glyph = new FontIcon { Glyph = "", FontSize = 16, VerticalAlignment = VerticalAlignment.Center }; // A key.
        Grid.SetColumn(_keyReissueText, 1);
        Grid.SetColumn(ok, 2);
        row.Children.Add(glyph); row.Children.Add(_keyReissueText); row.Children.Add(ok);
        _keyReissueBanner = new Border
        {
            Margin = new Thickness(16, 0, 16, 10), Padding = new Thickness(10), CornerRadius = new CornerRadius(8),
            Background = (Brush)Application.Current.Resources["SystemFillColorCautionBackgroundBrush"],
            Visibility = Visibility.Collapsed, Child = row,
        };
        AutomationProperties.SetAutomationId(_keyReissueBanner, "key-reissued");
        // Where the group key banner sits: just below it, above the timeline.
        if (GroupKeyBanner.Parent is Panel parent)
        {
            var index = parent.Children.IndexOf(GroupKeyBanner);
            parent.Children.Insert(index + 1, _keyReissueBanner);
            if (parent is Grid) Grid.SetRow(_keyReissueBanner, Grid.GetRow(GroupKeyBanner));
        }
    }
}
