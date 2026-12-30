using Microsoft.UI.Xaml;

namespace TaoWindows;

public sealed partial class MainPage
{
    internal async Task SaveBeforeQuitAsync()
    {
        SuspendCameraScan();
        await StopVoiceRecordingAsync(discard: true);
        await SaveComposerDraftAsync();
        await SaveThreadWindowDraftAsync();
    }

    internal async Task SuspendForTrayAsync()
    {
        SuspendCameraScan();
        VideoViewerPlayer.MediaPlayer?.Pause();
        await StopVoiceRecordingAsync(discard: true);
        await WindowActivationChangedAsync(false);
    }

    private async Task SaveComposerDraftAsync()
    {
        if (_selectedContact is not { } contact || _localStore is null) return;
        await _localStore.SaveDraftAsync(contact.AccountId, new(ComposerBox.Text, StagedAttachments.Select(item => item.Payload).ToArray()));
        await SaveThreadDraftAsync();
    }

    /** The open thread's unsent text, kept with its chat across launches like the chat's own draft. */
    private async Task SaveThreadDraftAsync()
    {
        if (_selectedContact is not { } contact || _selectedThreadRootMessageId is not { } root || _localStore is not { } store) return;
        var text = ThreadComposerBox.Text;
        try { await store.SaveThreadDraftAsync(contact.AccountId, root, text); }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("status_local_chat", error.Message); }
    }

    private async Task RestoreThreadDraftAsync(string contactId)
    {
        if (_selectedThreadRootMessageId is not { } root) return;
        var draft = await _localStore.GetThreadDraftAsync(contactId, root);
        // What was typed while it loaded wins.
        if (_selectedContact?.AccountId == contactId && _selectedThreadRootMessageId == root && ThreadComposerBox.Text.Length == 0) ThreadComposerBox.Text = draft;
    }

    private async Task RestoreComposerDraftAsync(TaoContactViewModel contact)
    {
        var identity = _identity;
        var draft = await _localStore.GetDraftAsync(contact.AccountId);
        if (!ReferenceEquals(identity, _identity) || _selectedContact?.AccountId != contact.AccountId) return;
        ComposerBox.Text = draft.Text;
        StagedAttachments.Clear();
        foreach (var attachment in draft.Attachments) StagedAttachments.Add(new(attachment));
    }

    internal async Task WindowActivationChangedAsync(bool active)
    {
        // docs/client.md "Frozen accounts": the window coming forward asks whether the account is back.
        if (active && _frozen is not null) { await GuardAsync(() => CheckFreezeAsync(userInitiated: false)); return; }
        if (_publicIdentity is null || _localStore is null) return;
        try
        {
            if (!active) await SaveComposerDraftAsync();
            else
            {
                if (_selectedContact is { } contact) await ReportChatReadAsync(contact);
                await RefreshContactRequestsAsync(force: true);
                ShowPendingSecretReplies();
            }
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("status_local_chat", error.Message); }
    }
}
