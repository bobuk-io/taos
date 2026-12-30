using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/**
 * The open chat's timeline (docs/client.md "Windows"): read in pages off the UI thread, read again only when the chat
 * changed, older pages as the person scrolls up. The view model rows are touched on the UI thread only.
 */
public sealed partial class MainPage
{
    private const int MessagesPage = 80;
    private const int OlderMessagesPage = 120;
    private readonly SemaphoreSlim _messagesGate = new(1, 1);
    private string? _messagesChat;
    private int _messagesLimit = MessagesPage;
    private long? _messagesVersion;
    private bool _messagesHaveOlder;
    private bool _loadingOlder;
    /** Where reading stopped in the open chat (docs/client-ui.md §4.7.6): it stays through the reading, until another chat opens or a message is sent. */
    private UnreadBand? _unreadBand;
    private sealed record UnreadBand(string RootId, bool IsReply);

    /** Reads the open chat only when its stored messages changed since they were last shown (the inbox poll, a sync). */
    private Task RefreshOpenChatAsync(TaoContactViewModel contact) => LoadMessagesAsync(contact, onlyIfChanged: true);

    /**
     * Shows <paramref name="contact"/>'s newest messages if it is still the open chat. Without
     * <paramref name="onlyIfChanged"/> the rows are always made anew: names, blocks, the theme or the roster may have changed
     * around them. <paramref name="reach"/> grows the page until that message is on it.
     */
    private async Task LoadMessagesAsync(TaoContactViewModel contact, bool onlyIfChanged = false, string? reach = null)
    {
        var shown = false;
        await _messagesGate.WaitAsync();
        try { shown = await LoadMessagesCoreAsync(contact, onlyIfChanged, reach); }
        finally { _messagesGate.Release(); }
        await RefreshThreadWindowAsync(always: !onlyIfChanged);
        if (shown) await RefreshChatPreviewsAsync();
    }

    private async Task<bool> LoadMessagesCoreAsync(TaoContactViewModel contact, bool onlyIfChanged, string? reach)
    {
        var identity = _identity;
        var store = _localStore;
        bool Current() => ReferenceEquals(identity, _identity) && ReferenceEquals(store, _localStore) && _selectedContact?.AccountId == contact.AccountId;
        if (!Current()) return false;
        await UpdateKeyReissueBannerAsync(contact); // docs/client.md "Key rotation" (Contacts): the reissue note.
        if (!Current()) return false;
        if (IsSystemFeed(contact.AccountId))
        {
            _messagesChat = contact.AccountId;
            _messagesHaveOlder = false;
            _messagesVersion = null;
            ReconcileMessages(Messages, SystemFeedRows(), MessagesList, IsListAtBottom(MessagesList, Messages.Count));
            return false;
        }
        var opening = _messagesChat != contact.AccountId;
        if (opening)
        {
            _messagesChat = contact.AccountId;
            _messagesLimit = MessagesPage;
            _messagesVersion = null;
            _messagesHaveOlder = false;
        }
        var limit = _messagesLimit;
        var known = onlyIfChanged ? _messagesVersion : null;
        var page = await Task.Run(() => store.GetChatPageAsync(contact.AccountId, limit, known, toUnread: opening, reach));
        if (page is null || !Current()) return false;
        // Not made smaller by a page that holds less: the messages the person scrolled up to stay.
        _messagesLimit = Math.Max(limit, page.Messages.Count);
        _messagesHaveOlder = page.HasOlder;
        ShowMessages(contact, page, opening);
        // Known only once shown: a chat left half drawn by an error is read again.
        _messagesVersion = page.Version;
        if (_selectedThreadRootMessageId is { } thread) await RefreshThreadAsync(contact, thread);
        return true;
    }

    private void ShowMessages(TaoContactViewModel contact, TaoChatPage page, bool opening)
    {
        // A message that comes while the person reads is no gap in the reading; one that comes behind another window is.
        if (opening) _unreadBand = null;
        if (_unreadBand is null && page.UnreadRootId is { } unread && (opening || !InFront)) _unreadBand = new UnreadBand(unread, page.UnreadIsReply);
        var messages = page.Messages.Where(message => !TryGetControlKind(message.Text, out _)).ToList();
        // docs/group-chats.md §6.2: a group's system lines, at their after_sequence among its messages.
        if (IsGroupChat(contact.AccountId)) messages = MergeGroupSystemRows(messages, LinesOnPage(GroupSystemRows(contact.AccountId), page));
        else if (contact.AccountId == TaoWe.ChatId) messages = MergeGroupSystemRows(messages, LinesOnPage(WeSystemRows(), page));
        var follow = IsListAtBottom(MessagesList, Messages.Count);
        var lastShown = Messages.LastOrDefault()?.MessageId;
        ReconcileMessages(Messages, messages, MessagesList, follow);
        string? previousAuthor = null;
        foreach (var message in Messages)
        {
            message.SetUnreadMarker(_unreadBand?.RootId == message.MessageId, _unreadBand?.IsReply == true);
            if (message.IsSystem) { previousAuthor = null; continue; }
            if (IsGroupChat(contact.AccountId))
            {
                // docs/group-chats.md §6.3: the author's name over the first bubble of each of its series.
                var author = GroupAuthors(contact.AccountId).GetValueOrDefault(message.MessageId)?.Author;
                message.SetAuthorName(author is not null && author != previousAuthor ? GroupAuthorName(contact.AccountId, message.MessageId) : null);
                previousAuthor = author;
            }
            else message.SetAuthorName(contact.AccountId == TaoWe.ChatId ? WeAuthorName(message.MessageId) : null);
            ApplyBlockedCollapse(contact.AccountId, message);
            message.SetForwarded(page.Forwards.GetValueOrDefault(message.MessageId));
            if (page.Calls.ContainsKey(message.MessageId)) message.BecomeCall();
            message.SetCallSummary(page.Summaries.GetValueOrDefault(message.MessageId));
            ShowPreview(contact.AccountId, message);
        }
        ShowDays();
        ApplyQuotes(contact.AccountId, page, Messages);
        if (follow || opening) _newMessagesBelowViewport = 0;
        else _newMessagesBelowViewport += AddedBelow(lastShown);
        UpdateJumpToLatestButton();
        UpdatePinnedMessageBar();
    }

    /** The rows after the one that was the last before; an older page added above counts nothing. */
    private int AddedBelow(string? lastShown)
    {
        if (lastShown is null) return 0;
        for (var index = Messages.Count - 1; index >= 0; index--)
            if (Messages[index].MessageId == lastShown) return Messages.Count - 1 - index;
        return 0; // It was deleted.
    }

    /** With older messages still unread from the store, the lines that belong among those wait with them. */
    private static IReadOnlyList<TaoStoredMessage> LinesOnPage(IReadOnlyList<TaoStoredMessage> lines, TaoChatPage page)
    {
        if (!page.HasOlder) return lines;
        var first = page.Messages.FirstOrDefault(message => message.ServerSequence is not null)?.ServerSequence;
        return first is null ? lines : lines.Where(line => line.ServerSequence is null || line.ServerSequence >= first).ToList();
    }

    /** The person answered: the band has done its work. */
    private void ClearUnreadBand()
    {
        if (_unreadBand is null) return;
        _unreadBand = null;
        foreach (var message in Messages) message.SetUnreadMarker(false, false);
        UpdateJumpToUnreadButton();
    }

    /** Shown while the band is above what is on screen, or further back than the page reaches. */
    private void UpdateJumpToUnreadButton()
    {
        var above = false;
        if (_unreadBand is { } band && _selectedContact is { } contact && _messagesChat == contact.AccountId)
        {
            var index = -1;
            for (var row = 0; row < Messages.Count && index < 0; row++)
                if (Messages[row].MessageId == band.RootId) index = row;
            if (index < 0) above = _messagesHaveOlder;
            else if (MessagesList.ItemsPanelRoot is ItemsStackPanel panel) above = index < panel.FirstVisibleIndex;
        }
        JumpToUnreadButton.Visibility = above ? Visibility.Visible : Visibility.Collapsed;
    }

    /** Goes to the band however far back it is: the page grows to it, past the limit an opening chat keeps to. */
    private async Task JumpToFirstUnreadAsync()
    {
        if (_unreadBand is not { } band || _selectedContact is not { } contact) return;
        if (await ReachMessageAsync(contact, band.RootId) is { } message) MessagesList.ScrollIntoView(message, ScrollIntoViewAlignment.Leading);
        else ClearUnreadBand(); // It was deleted meanwhile.
    }

    private async void JumpToUnread_Click(object sender, RoutedEventArgs eventArgs) => await GuardAsync(JumpToFirstUnreadAsync);

    /** The next older page, when the top of the list comes near; the list keeps the row in view where it is. */
    private async Task LoadOlderMessagesAsync()
    {
        if (_loadingOlder || !_messagesHaveOlder || _selectedContact is not { } contact || _messagesChat != contact.AccountId) return;
        _loadingOlder = true;
        try
        {
            _messagesLimit += OlderMessagesPage;
            await LoadMessagesAsync(contact);
        }
        catch (Exception error) { ConnectionStatus.Text = error.Message; }
        finally { _loadingOlder = false; }
    }

    /** The row of <paramref name="messageId"/> (any of its ids) in the open chat's timeline, read from further back when it is there. */
    private async Task<TaoMessageViewModel?> ReachMessageAsync(TaoContactViewModel contact, string messageId)
    {
        TaoMessageViewModel? Row() => Messages.FirstOrDefault(item =>
            item.MessageId == messageId || item.ClientMessageId == messageId || item.TransportMessageId == messageId);
        if (Row() is { } row) return row;
        if (_selectedContact?.AccountId != contact.AccountId) return null;
        await LoadMessagesAsync(contact, reach: messageId);
        return _selectedContact?.AccountId == contact.AccountId ? Row() : null;
    }
}
