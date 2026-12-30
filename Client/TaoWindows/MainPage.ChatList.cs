using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

public sealed partial class MainPage
{
    private HashSet<string> _pinnedChats = [];

    private void ChatFilter_TextChanged(object sender, TextChangedEventArgs args) => ApplyChatFilter();

    private void ApplyChatFilter()
    {
        if (ContactsList is null || ChatFilterBox is null) return;
        var query = ChatFilterBox.Text.Trim();
        bool Matches(string text) => CultureInfo.CurrentCulture.CompareInfo.IndexOf(text, query, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0;
        var rows = _contacts.Where(contact =>
                TaoTechnical.ChatListed(contact.Technical, contact.PreviewTime > 0)
                && (query.Length == 0 || Matches(contact.DisplayName) || Matches(contact.AccountId) || Matches(contact.PreviewText)))
            .OrderByDescending(contact => contact.IsPinned).ThenByDescending(contact => contact.PreviewTime).ThenBy(contact => contact.DisplayName, StringComparer.CurrentCultureIgnoreCase).ToList();
        // The same rows in the same order: the list keeps its scroll position and focus.
        if (ContactsList.ItemsSource is not List<TaoContactViewModel> shown || !shown.SequenceEqual(rows)) ContactsList.ItemsSource = rows;
        ContactsList.SelectedItem = _selectedContact;
    }

    private async Task RefreshChatPreviewsAsync()
    {
        var identity = _identity;
        var store = _localStore;
        var (previews, pinned) = await Task.Run(async () => (await store.GetChatPreviewsAsync(), await store.GetPinnedChatsAsync()));
        if (!ReferenceEquals(identity, _identity)) return;
        _pinnedChats = pinned;
        foreach (var contact in _contacts)
        {
            if (IsSystemFeed(contact.AccountId)) { ApplySystemFeedPreview(); continue; }
            previews.TryGetValue(contact.AccountId, out var preview);
            var text = preview?.Text.Replace('\r', ' ').Replace('\n', ' ') ?? contact.AccountId;
            if (contact.AccountId == TaoWe.ChatId && preview is not null && WeAuthorName(preview.MessageId) is { } author) text = author + ": " + text;
            // docs/group-chats.md §6.3: "Anna: text" / "You: …".
            if (IsGroupChat(contact.AccountId) && preview is not null && GroupOf(contact.AccountId) is { } group
                && GroupAuthors(contact.AccountId).TryGetValue(preview.MessageId, out var groupAuthor))
                text = GroupMemberName(group, groupAuthor.Author) + ": " + text;
            contact.SetMuted(MuteOf(contact.AccountId) is not null);
            contact.SetChatPreview(text, preview?.SentAt ?? 0, pinned.Contains(contact.AccountId));
        }
        ApplyChatFilter();
    }

    private async Task ToggleChatPinAsync(TaoContactViewModel contact)
    {
        await _localStore.SetChatPinnedAsync(contact.AccountId, !_pinnedChats.Contains(contact.AccountId));
        await RefreshChatPreviewsAsync();
    }

    private async Task ConfirmRemoveContactAsync(TaoContactViewModel contact)
    {
        if (contact.AccountId == _publicIdentity?.AccountId || TaoGroups.IsSharedChat(contact.AccountId) || IsSystemFeed(contact.AccountId)) return;
        if (await new ContentDialog
        {
            Title = TaoText.Get("contact_remove_ask", contact.DisplayName),
            Content = TaoText.Get("contact_remove_body"),
            PrimaryButtonText = TaoText.Get("common_remove"), CloseButtonText = TaoText.Get("common_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
        }.ShowAsync() != ContentDialogResult.Primary) return;
        await _accountGate.WaitAsync();
        try
        {
            await _outboxGate.WaitAsync();
            try
            {
                EnsureServerClient();
                await _server!.RemoveRosterContactAsync(contact.AccountId);
                await _localStore.ReplaceRosterAsync([], [contact.AccountId]);
                _pendingReadReports.Remove(contact.AccountId); _reportedReadPositions.Remove(contact.AccountId);
                _pinsByContact.Remove(contact.AccountId);
                if (_selectedContact?.AccountId == contact.AccountId)
                {
                    _selectedContact = null; CloseThread(); Messages.Clear(); StagedAttachments.Clear(); ComposerBox.Text = "";
                    EmptyChatPanel.Visibility = Visibility.Visible; ChatTitle.Text = ""; ChatSubtitle.Text = "";
                    ContactInfoButton.IsEnabled = SearchButton.IsEnabled = ComposerBox.IsEnabled = SendButton.IsEnabled = false;
                }
                await TaoDesktopNotifications.ClearAsync(Slot, contact.AccountId);
                await LoadCachedDataAsync();
            }
            finally { _outboxGate.Release(); }
            ConnectionStatus.Text = TaoText.Get("contact_removed", contact.DisplayName);
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("contact_remove_failed", contact.DisplayName, error.Message); }
        finally { _accountGate.Release(); }
    }
}
