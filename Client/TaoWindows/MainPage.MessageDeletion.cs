using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/** Deleting messages, always for both sides (docs/protocol.md "Deleting Messages", docs/client-ui.md §4.14.8). */
public sealed partial class MainPage
{
    private async Task ConfirmDeleteMessageAsync(TaoContactViewModel contact, TaoMessageViewModel message)
    {
        if (TaoGroups.IsSharedChat(contact.AccountId) && !message.CanEdit) return; // In We and a group only the author deletes.
        // A thread goes with its root, so a root with replies asks about the whole thread.
        var replies = message.ThreadRootMessageId is null ? message.ThreadReplyCount : 0;
        var dialog = new ContentDialog
        {
            Title = replies == 0 ? TaoText.Get("delete_message_ask") : TaoText.Get("delete_thread_ask"),
            Content = new TextBlock
            {
                Text = IsGroupChat(contact.AccountId)
                    ? replies == 0 ? TaoText.Get("group_delete_message", contact.DisplayName) : TaoText.Get("group_delete_thread", replies, contact.DisplayName)
                    : contact.AccountId == TaoWe.ChatId
                    ? replies == 0 ? TaoText.Get("delete_we") : TaoText.Get("delete_we_thread", replies)
                    : contact.AccountId == _publicIdentity?.AccountId
                    ? replies == 0 ? TaoText.Get("delete_saved") : TaoText.Get("delete_saved_thread", replies)
                    : replies == 0 ? TaoText.Get("delete_chat", contact.DisplayName) : TaoText.Get("delete_chat_thread", replies, contact.DisplayName),
                TextWrapping = TextWrapping.Wrap
            },
            PrimaryButtonText = TaoText.Get("common_delete"),
            CloseButtonText = TaoText.Get("common_cancel"),
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = Content.XamlRoot
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        try
        {
            await DeleteMessagesAsync(contact, new[] { message.MessageId, message.ClientMessageId }.OfType<string>().ToList());
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("delete_failed", exception.Message);
        }
    }

    /**
     * The bubble goes at once; the tombstones and the broker call wait in the outbox until the broker accepts
     * them, and are never undone. A message the broker never accepted is only dropped here.
     */
    private async Task DeleteMessagesAsync(TaoContactViewModel contact, IReadOnlyCollection<string> targetIds)
    {
        if (_identity is not { } identity || _publicIdentity is not { } own) return;
        var deviceId = _identityStore.DeviceId;
        TaoDeletionResult deletion;
        // Under the outbox gate a queued message is either still pending (dropped) or already accepted (deleted).
        await _outboxGate.WaitAsync();
        try
        {
            deletion = await _localStore.ApplyDeletionAsync(contact.AccountId, targetIds, removed => TaoMessageDeletion.Plan(
                identity, deviceId, own, contact.AccountId, contact.EncryptionPublicKey, removed,
                DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));
        }
        finally { _outboxGate.Release(); }
        OnMessagesDeleted(deletion);
        await LoadMessagesAsync(contact);
        if (deletion.Removed.All(message => message.WasPending))
        {
            ConnectionStatus.Text = TaoText.Get("delete_done");
            return;
        }
        try
        {
            Exception? failure;
            await _outboxGate.WaitAsync();
            try
            {
                EnsureServerClient();
                failure = await TaoMessageDeletion.FlushAsync(_localStore, _server!, own.AccountId, queueWe: QueueWeDeletionEnvelopeAsync,
                    queueGroup: QueueGroupDeletionEnvelopeAsync);
                await FlushWeControlsAsync();
                await FlushGroupControlsAsync();
            }
            finally { _outboxGate.Release(); }
            ConnectionStatus.Text = failure is null ? TaoText.Get("delete_done") : TaoText.Get("delete_queued", failure.Message);
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("delete_queued", exception.Message);
        }
    }

    /** What a deletion leaves outside the store: cached file bytes, a player on it, and this account's pins on it. */
    private void OnMessagesDeleted(TaoDeletionResult deletion)
    {
        if (deletion.Removed.Count == 0 && !deletion.NewlyDeleted) return;
        var removedIds = deletion.Removed.Select(message => message.MessageId).ToHashSet(StringComparer.Ordinal);
        var shown = ShownMessages.Where(message => removedIds.Contains(message.MessageId))
            .SelectMany(message => message.Attachments).ToList();
        if (_activeAudioPlayer is not null && shown.Any(attachment => ReferenceEquals(attachment.AudioPlayer, _activeAudioPlayer)))
        {
            StopActiveAudio();
        }
        if (_videoViewerAttachment is not null && shown.Contains(_videoViewerAttachment)) CloseVideoViewer();
        foreach (var file in deletion.Removed.SelectMany(message => message.Files))
        {
            try { AttachmentFiles.Forget(file); }
            catch (Exception) { /* A cache entry that cannot be removed now expires with the cache. */ }
        }
        // Pins live per account on the broker: the chat on screen drops its own at once, others when next opened.
        if (deletion.NewlyDeleted && _pinsByContact.ContainsKey(deletion.ContactId)
            && _contacts.FirstOrDefault(contact => contact.AccountId == deletion.ContactId) is { } chat)
        {
            _ = LoadPinnedMessagesAsync(chat);
        }
    }

    /** Pins on a deleted message are this account's to remove; one that cannot be removed now is tried at the next load. */
    private async Task<List<PinnedMessage>> WithoutDeletedPinsAsync(string contactId, List<PinnedMessage> pins)
    {
        var deleted = await _localStore.GetDeletedMessageIdsAsync(contactId);
        var kept = new List<PinnedMessage>();
        foreach (var pin in pins)
        {
            if (!deleted.Contains(pin.MessageRef.ClientMessageId ?? "") && !deleted.Contains(pin.MessageRef.TransportMessageId ?? ""))
            {
                kept.Add(pin);
                continue;
            }
            try { await _server!.DeletePinnedMessageAsync(contactId, pin.PinId); }
            catch (Exception) { /* Gone already, or retried when the chat's pins load again. */ }
        }
        return kept;
    }
}
