using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;

namespace TaoWindows;

public sealed partial class MainPage
{
    private sealed record ContactQrTarget(string AccountId, string Name);

    private async Task ShowContactQrAsync()
    {
        if (_publicIdentity is null) return;
        var identity = _identity;
        var targets = _contacts.Where(contact => contact.AccountId != TaoWe.ChatId)
            .Select(contact => new ContactQrTarget(contact.AccountId, contact.AccountId == _publicIdentity.AccountId ? TaoText.Get("contact_me") : contact.DisplayName)).ToList();
        var picker = new ListView { ItemsSource = targets, DisplayMemberPath = nameof(ContactQrTarget.Name), SelectionMode = ListViewSelectionMode.Multiple, MaxHeight = 320, MinWidth = 320 };
        if (targets.FirstOrDefault(target => target.AccountId == _publicIdentity.AccountId) is { } own) picker.SelectedItems.Add(own);
        var dialog = new ContentDialog { Title = TaoText.Get("contact_qr_title"), Content = picker, PrimaryButtonText = TaoText.Get("contact_qr_create"), CloseButtonText = TaoText.Get("common_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot };
        picker.SelectionChanged += (_, _) => dialog.IsPrimaryButtonEnabled = picker.SelectedItems.Count is > 0 and <= 500;
        if (await dialog.ShowAsync() != ContentDialogResult.Primary || !ReferenceEquals(identity, _identity)) return;
        EnsureServerClient();
        var bundle = await _server!.CreateContactBundleAsync(picker.SelectedItems.Cast<ContactQrTarget>().Select(target => target.AccountId).ToList());
        var link = "taos://contact-bundle/" + bundle.Code;
        _ = TaoLink.Parse(link);
        var content = new StackPanel { Spacing = 12 };
        content.Children.Add(new TextBlock { Text = TaoText.Get("contact_qr_explain"), TextWrapping = TextWrapping.Wrap });
        content.Children.Add(await CodeImageAsync(link, SmallCodeSize, TaoCore.BaukodeMark(ServerUrl)));
        content.Children.Add(new TextBox { Text = link, IsReadOnly = true, TextWrapping = TextWrapping.Wrap });
        if (await new ContentDialog { Title = TaoText.Get("contact_qr_share"), Content = content, PrimaryButtonText = TaoText.Get("common_copy_link"), CloseButtonText = TaoText.Get("common_close"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot }.ShowAsync() == ContentDialogResult.Primary)
        {
            var package = new DataPackage(); package.SetText(link); Clipboard.SetContent(package);
        }
    }
}
