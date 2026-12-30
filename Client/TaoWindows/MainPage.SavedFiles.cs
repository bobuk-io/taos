using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Storage;

namespace TaoWindows;

public sealed partial class MainPage
{
    private TaoAttachmentFiles AttachmentFiles
    {
        get
        {
            EnsureServerClient();
            return _attachmentFiles ??= new TaoAttachmentFiles(_server!,
                Path.Combine(_space.Folder, "encrypted-files"),
                _identityStore.ServerUrl, _publicIdentity!.AccountId);
        }
    }

    private string CreateChatEnvelope(string contactId, string encryptionKey, string payloadJson)
    {
        var current = _contacts.FirstOrDefault(contact => contact.AccountId == contactId);
        if (current?.PendingKeys is not null)
            throw new InvalidOperationException(TaoText.Get("key_changed_before_send"));
        if (current is not null && contactId != TaoWe.ChatId) encryptionKey = current.EncryptionPublicKey;
        if (IsGroupChat(contactId)) return GroupEnvelope(contactId, payloadJson);
        return contactId == TaoWe.ChatId ? WeEnvelope(payloadJson) : contactId == _publicIdentity!.AccountId
            ? TaoSavedMessages.CreateEnvelope(_identity!, _identityStore.DeviceId, payloadJson)
            : TaoCore.CreateMessageEnvelopeJson(_identity!, _identityStore.DeviceId, contactId, encryptionKey, payloadJson, "notify");
    }

    private async Task SendChatControlAsync(string contactId, string encryptionKey, string directPayload, string syncPayload)
    {
        var current = _contacts.FirstOrDefault(contact => contact.AccountId == contactId);
        if (current?.PendingKeys is not null) throw new InvalidOperationException(TaoText.Get("key_changed_before_send"));
        if (current is not null && contactId != TaoWe.ChatId) encryptionKey = current.EncryptionPublicKey;
        if (contactId == TaoWe.ChatId)
        {
            await QueueWeControlAsync(directPayload);
            await FlushOutboxAsync();
            return;
        }
        if (IsGroupChat(contactId))
        {
            await QueueGroupControlAsync(contactId, directPayload);
            await FlushOutboxAsync();
            return;
        }
        if (contactId == _publicIdentity!.AccountId)
        {
            await TaoSavedMessages.QueueControlAsync(_identity!, _identityStore.DeviceId, syncPayload, _localStore);
            await FlushOutboxAsync();
            return; // No self subscription or second self-copy; Saved controls need Saved retention too.
        }
        // A reaction goes to nobody blocked; the account's own devices still get theirs.
        if (!(IsBlocked(contactId) && TaoBlockRules.SkipsBlocked(directPayload)))
            await SendControlEnvelopeAsync(contactId, encryptionKey, directPayload, contactId);
        await SendControlEnvelopeAsync(_publicIdentity.AccountId, _publicIdentity.EncryptionPublicKey, syncPayload, null);
    }

    private async Task<TaoMessageAttachmentPayload> PrepareAttachmentAsync(string contactId, TaoMessageAttachmentPayload attachment)
    {
        var identity = _identity;
        var prepared = await AttachmentFiles.PrepareAsync(contactId, attachment);
        if (!ReferenceEquals(identity, _identity)) throw new InvalidOperationException(TaoText.Get("attachment_account_changed"));
        // docs/group-chats.md §5.7: a group's attachment is a group file, uploaded once; it never rides inline in every copy.
        if (IsGroupChat(contactId) && prepared.Blob is null) throw new InvalidOperationException(TaoText.Get("attachment_not_uploaded"));
        return prepared;
    }

    private async void SavedMessages_Click(object sender, RoutedEventArgs args)
    {
        if (_publicIdentity is null) return;
        try
        {
            await LoadCachedDataAsync();
            await SelectContactAsync(_contacts.Single(contact => contact.AccountId == _publicIdentity.AccountId));
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("saved_failed", error.Message); }
    }

    private void RefreshAttachmentPins(IEnumerable<TaoMessageViewModel> messages)
    {
        foreach (var attachment in messages.SelectMany(message => message.Attachments).Where(attachment => attachment.Payload.Blob is not null))
            attachment.UpdatePin(AttachmentFiles.IsPinned(attachment.Payload));
    }

    private async Task<byte[]> FetchAttachmentBytesAsync(TaoMessageAttachmentViewModel attachment)
    {
        if (!attachment.IsReady) throw new InvalidOperationException(TaoText.Get("attachment_loading"));
        attachment.IsReady = false;
        attachment.Status = TaoText.Get("attachment_opening");
        var identity = _identity;
        try
        {
            var bytes = await AttachmentFiles.FetchAsync(attachment.Payload);
            if (!ReferenceEquals(identity, _identity)) { Array.Clear(bytes); throw new InvalidOperationException(TaoText.Get("attachment_open_account_changed")); }
            attachment.UpdatePin(AttachmentFiles.IsPinned(attachment.Payload));
            attachment.Status = "";
            return bytes;
        }
        catch (Exception error) { attachment.Status = TaoText.Get("attachment_open_retry", error.Message); throw; }
        finally { attachment.IsReady = true; }
    }

    /**
     * A photo or a video sent as a server file loads as soon as its row is realized
     * (docs/client.md "Attachments"): the photo shows in place, the video's file waits in the cache
     * so Play starts at once (or joins the download if it still runs). The message lists are
     * virtualized, so only rows on screen get here; building history never downloads anything.
     */
    private async void Attachment_DataContextChanged(FrameworkElement sender, DataContextChangedEventArgs args)
    {
        if (!TaoClientPreferences.AutoDownload || args.NewValue is not TaoMessageAttachmentViewModel { Payload.Blob: not null } attachment || _publicIdentity is null) return;
        if (!(attachment.IsImage || attachment.IsVideo) || attachment.PreviewImage is not null) return;
        var identity = _identity;
        TaoAttachmentFiles files;
        try { files = AttachmentFiles; } catch (Exception) { return; }
        if (attachment.IsVideo && files.IsCached(attachment.Payload)) return;
        if (!attachment.BeginAutoLoad()) return;
        var status = attachment.IsImage ? TaoText.Get("image_loading") : TaoText.Get("video_downloading");
        if (attachment.Status.Length == 0) attachment.Status = status;
        try
        {
            if (attachment.IsImage)
            {
                var bytes = await files.FetchAsync(attachment.Payload);
                try { if (ReferenceEquals(identity, _identity)) await attachment.ShowPreviewAsync(bytes); }
                finally { Array.Clear(bytes); }
            }
            else await files.PrefetchAsync(attachment.Payload);
            if (attachment.Status == status) attachment.Status = "";
        }
        catch (Exception error)
        {
            attachment.AutoLoadFailed();
            if (attachment.Status == status) attachment.Status = attachment.IsImage ? TaoText.Get("image_download_failed", error.Message) : "";
        }
    }

    private async void PinAttachment_Click(object sender, RoutedEventArgs args)
    {
        if (sender is not FrameworkElement { DataContext: TaoMessageAttachmentViewModel attachment } || !attachment.IsReady) return;
        attachment.IsReady = false;
        attachment.Status = TaoText.Get("offline_pin_updating");
        try
        {
            await AttachmentFiles.SetPinnedAsync(attachment.Payload, !attachment.IsPinned);
            attachment.UpdatePin(AttachmentFiles.IsPinned(attachment.Payload));
            attachment.Status = "";
            RefreshAttachmentPins(ShownMessages);
        }
        catch (Exception error) { attachment.Status = TaoText.Get("offline_pin_failed", error.Message); }
        finally { attachment.IsReady = true; }
    }

    private async void FileCacheSettings_Click(object sender, RoutedEventArgs args)
    {
        try
        {
            var files = AttachmentFiles;
            var days = new TextBox { Header = TaoText.Get("cache_age"), Text = files.Settings.MaxAgeDays.ToString() };
            var mib = new TextBox { Header = TaoText.Get("cache_budget"), Text = (files.Settings.MaxBytes / 1048576).ToString() };
            var error = new TextBlock { TextWrapping = TextWrapping.Wrap };
            var panel = new StackPanel { Spacing = 10 };
            AddFileVaultSettings(panel); // Synchronous placeholders only; no network before ShowAsync.
            panel.Children.Add(new TextBlock { Text = TaoFileVaultText.Get("File cache · this device"), TextWrapping = TextWrapping.Wrap });
            panel.Children.Add(new TextBlock { Text = TaoText.Get("cache_explain"), TextWrapping = TextWrapping.Wrap });
            panel.Children.Add(days); panel.Children.Add(mib); panel.Children.Add(error);
            var dialog = new ContentDialog
            {
                Title = TaoFileVaultText.Get("Files"), PrimaryButtonText = TaoText.Get("common_save"), CloseButtonText = TaoText.Get("common_cancel"), XamlRoot = Content.XamlRoot,
                Content = new ScrollViewer { Content = panel, MaxHeight = 500 }
            };
            dialog.Closed += (_, _) => { _fileVaultToggle = null; _fileVaultProgress = null; _fileVaultExplanation = null; };
            dialog.PrimaryButtonClick += (_, click) =>
            {
                try { files.SetSettings(new TaoCacheSettings(long.Parse(days.Text), checked(long.Parse(mib.Text) * 1048576))); }
                catch (Exception failure) { click.Cancel = true; error.Text = TaoText.Get("cache_limits", failure.Message); }
            };
            await TaoFileVaultSettingsDialog.ShowAsync(async () => { await dialog.ShowAsync(); }, FillFileVaultSettingsAsync);
            RefreshAttachmentPins(ShownMessages);
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("cache_failed", error.Message); }
    }
}
