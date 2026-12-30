using Microsoft.UI.Xaml;

namespace TaoWindows;

public sealed partial class MainPage
{
    private bool _supportsSystemMessages;
    private List<TaoSystemMessage> _systemMessages = [];
    private long _systemReadUpTo;
    private long _systemRevision;

    private static bool IsSystemFeed(string? chatId) => chatId == TaoSystemMessages.FeedId;

    private string SystemWords(TaoSystemMessage message) => TaoSystemMessages.Words(message,
        chatName: id => _contacts.FirstOrDefault(contact => contact.AccountId == id)?.DisplayName);

    private bool SystemMovedOn(long? revision) =>
        _supportsSystemMessages && revision is { } value && value > 0 && value > _systemRevision;

    private async Task LoadSystemMessagesCachedAsync()
    {
        _systemMessages = await _localStore.GetSystemMessagesAsync();
        _systemReadUpTo = await _localStore.GetSystemReadUpToAsync();
        _systemRevision = await _localStore.GetSystemRevisionAsync();
        EnsureSystemFeedContact();
    }

    private void EnsureSystemFeedContact()
    {
        var existing = _contacts.FirstOrDefault(contact => IsSystemFeed(contact.AccountId));
        if (_systemMessages.Count == 0)
        {
            if (existing is not null) _contacts.Remove(existing);
            return;
        }
        var title = _identityStore.StoredServerUrl is { } url
            ? TaoServerAddress.Host(url)
            : TaoText.Get("system_feed_subtitle");
        if (existing is null)
        {
            _contacts.Add(new TaoContactViewModel(new TaoContact(TaoSystemMessages.FeedId, title, "", "", "system")));
        }
    }

    private void ApplySystemFeedPreview()
    {
        var row = _contacts.FirstOrDefault(contact => IsSystemFeed(contact.AccountId));
        if (row is null || _systemMessages.Count == 0) return;
        var last = _systemMessages[^1];
        row.SetChatPreview(SystemWords(last).Replace('\r', ' ').Replace('\n', ' '), last.CreatedAtMs, pinned: false);
        row.SetUnread(TaoSystemMessages.Unread(_systemMessages, _systemReadUpTo), null);
        ShowUnreadTotal();
    }

    private async Task RecordClockSkewNoticeIfDueAsync()
    {
        var nowMs = Facts.Clock.NowMillis();
        if (!TaoSystemMessages.ClockLineDue(Facts.Clock.OffsetSeconds, _systemMessages, nowMs)) return;
        var line = TaoSystemMessages.ClockLine(Facts.Clock.OffsetSeconds, nowMs);
        _systemMessages = TaoSystemMessages.Merge(_systemMessages, [line]);
        await _localStore.SaveSystemMessagesAsync(_systemMessages);
        EnsureSystemFeedContact();
        ApplySystemFeedPreview();
        ApplyChatFilter();
        if (IsSystemFeed(_selectedContact?.AccountId)) await LoadMessagesAsync(_selectedContact!);
    }

    private async Task RefreshSystemMessagesAsync(long? inboxRevision = null)
    {
        await RecordClockSkewNoticeIfDueAsync();
        if (!_supportsSystemMessages || _server is null) return;
        var cursor = TaoSystemMessages.NewestId(_systemMessages);
        var incoming = new List<TaoSystemMessage>();
        var readUpTo = _systemReadUpTo;
        for (var pageIndex = 0; pageIndex < 20; pageIndex++)
        {
            var page = await _server.GetSystemMessagesAsync(after: cursor);
            readUpTo = Math.Max(readUpTo, page.ReadUpToId);
            if (page.Messages.Count == 0) break;
            incoming.AddRange(page.Messages);
            var nextCursor = TaoSystemMessages.NewestId(page.Messages);
            if (!page.HasMore || nextCursor <= cursor) break;
            cursor = nextCursor;
        }
        if (incoming.Count > 0)
        {
            _systemMessages = TaoSystemMessages.Merge(_systemMessages, incoming);
            await _localStore.SaveSystemMessagesAsync(_systemMessages);
        }
        if (readUpTo != _systemReadUpTo)
        {
            _systemReadUpTo = readUpTo;
            await _localStore.SetSystemReadUpToAsync(_systemReadUpTo);
        }
        if (inboxRevision is { } rev && rev > _systemRevision)
        {
            _systemRevision = rev;
            await _localStore.SetSystemRevisionAsync(_systemRevision);
        }
        if (TaoSystemMessages.AddsContact(incoming))
        {
            // Someone joined through this account's invitation and is a contact already: show them without waiting a day.
            _lastRosterRefresh = DateTimeOffset.MinValue;
            await RefreshRosterPeriodicAsync();
        }
        EnsureSystemFeedContact();
        ApplySystemFeedPreview();
        ApplyChatFilter();
        if (IsSystemFeed(_selectedContact?.AccountId))
        {
            await LoadMessagesAsync(_selectedContact!);
            await MarkSystemFeedReadAsync();
        }
    }

    private List<TaoStoredMessage> SystemFeedRows() =>
        _systemMessages.Select(message => new TaoStoredMessage(
            message.Key,
            TaoSystemMessages.FeedId,
            "incoming",
            SystemWords(message),
            message.CreatedAtMs,
            message.Id,
            "received")).ToList();

    private async Task MarkSystemFeedReadAsync()
    {
        var newest = TaoSystemMessages.NewestId(_systemMessages);
        if (newest <= _systemReadUpTo) return;
        _systemReadUpTo = newest;
        await _localStore.SetSystemReadUpToAsync(_systemReadUpTo);
        ApplySystemFeedPreview();
        if (_supportsSystemMessages && _server is not null)
        {
            try
            {
                var acked = await _server.MarkSystemMessagesReadAsync(newest);
                if (acked > _systemReadUpTo)
                {
                    _systemReadUpTo = acked;
                    await _localStore.SetSystemReadUpToAsync(_systemReadUpTo);
                }
            }
            catch (Exception) { /* Best-effort; synced again on next poll. */ }
        }
    }
}
