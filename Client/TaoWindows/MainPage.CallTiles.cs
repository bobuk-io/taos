using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;

namespace TaoWindows;

/** docs/client-ui.md §4.19 "Tiles": what a peer shows during a call, and what its tiles and a summary's chips open. */
public sealed partial class MainPage
{
    /** True when the message now stands on the call's card too. */
    private bool ShowInCall(TaoSyncPayload? payload, string messageId, string senderAccountId, string text)
    {
        if (payload is null || _calls is not { } calls
            || !calls.TakesArtifact(TaoInCall.CallId(payload.InCall, payload.Call, payload.CallSummary), senderAccountId)) return false;
        var artifact = TaoCallTiles.Artifact(messageId, senderAccountId, text, payload.Attachments);
        calls.AddArtifact(artifact);
        return artifact is not null;
    }

    private static TaoMessageAttachmentViewModel? TileAttachment(TaoCallArtifact artifact, TaoCallTile tile) =>
        tile.Attachment >= 0 && tile.Attachment < artifact.Attachments.Count
            ? new TaoMessageAttachmentViewModel(artifact.MessageId, artifact.ContactId, artifact.Attachments[tile.Attachment]) : null;

    /** What the same thing does in the chat. */
    internal async Task OpenCallTileAsync(TaoCallArtifact artifact, TaoCallTile tile) => await GuardAsync(async () =>
    {
        if (TileAttachment(artifact, tile) is { } attachment)
        {
            if (attachment.IsVideo) await PlayVideoAsync(attachment);
            else await OpenAttachmentExternallyAsync(attachment);
        }
        else if (tile.Address is { } address) await Windows.System.Launcher.LaunchUriAsync(new Uri(address));
        else await ShowInChatAsync(artifact.ContactId, artifact.MessageId);
    });

    internal MenuFlyout CallTileMenu(TaoCallArtifact artifact, TaoCallTile tile)
    {
        var menu = new MenuFlyout();
        void Add(string words, Func<Task> action)
        {
            var item = new MenuFlyoutItem { Text = TaoText.Get(words) };
            item.Click += async (_, _) => await GuardAsync(action);
            menu.Items.Add(item);
        }
        if (TileAttachment(artifact, tile) is { } attachment)
        {
            Add("common_save", () => SaveAttachmentAsync(attachment));
            if (attachment.IsImage) Add("common_copy", () => CopyMediaAsync([attachment]));
        }
        else if (tile.Address is { } address) Add("common_copy_link", () => CopyTextAsync(address));
        else Add("common_copy", () => CopyTextAsync(artifact.Text));
        menu.Items.Add(new MenuFlyoutSeparator());
        Add("call_show_in_chat", () => ShowInChatAsync(artifact.ContactId, artifact.MessageId));
        return menu;
    }

    private static Task CopyTextAsync(string text)
    {
        var package = new DataPackage();
        package.SetText(text);
        Clipboard.SetContent(package);
        return Task.CompletedTask;
    }

    /** A photo's own bytes, or a linked picture through the previews' guarded way, and that only with previews on. */
    internal async Task<ImageSource?> CallTilePictureAsync(TaoCallArtifact artifact, TaoCallTile tile)
    {
        try
        {
            if (TileAttachment(artifact, tile) is { IsImage: true } attachment)
                return await TaoImageSources.FromBytesAsync(await FetchAttachmentBytesAsync(attachment));
            if (tile is not { Kind: TaoCallTileKind.RemoteImage, Address: { } address } || _previews is not { Allowed: true }) return null;
            var bytes = await Task.Run(() => PreviewFetcher.Value.PictureAsync(address, PreviewLanguage, default));
            return bytes is null ? null : await TaoImageSources.FromBytesAsync(bytes);
        }
        catch (Exception) { return null; } // The tile keeps its icon.
    }

    private async void CallSummaryChip_Click(object sender, RoutedEventArgs args)
    {
        if (sender is FrameworkElement { DataContext: TaoCallSummaryChipViewModel chip }) await GuardAsync(() => ShowInChatAsync(chip.ContactId, chip.MessageId));
    }

    /** The main window at this message of this chat, marked for a moment. */
    internal async Task ShowInChatAsync(string contactId, string messageId)
    {
        if (_contacts.FirstOrDefault(contact => contact.AccountId == contactId) is not { } chat) return;
        if (!IsShown) Host?.Activate(this);
        Host?.ShowFromTray();
        if (_selectedContact?.AccountId != contactId) await SelectContactAsync(chat);
        if (await ReachMessageAsync(chat, messageId) is not { } message)
        {
            ConnectionStatus.Text = TaoText.Get("reply_not_found");
            return;
        }
        JumpTo(MessagesList, message);
        MessagesList.UpdateLayout();
        if (MessagesList.ContainerFromItem(message) is not ListViewItem row) return;
        row.Background = (Brush)Application.Current.Resources["TaoSoftAccentBrush"];
        await Task.Delay(1500);
        row.ClearValue(Control.BackgroundProperty);
    }
}
