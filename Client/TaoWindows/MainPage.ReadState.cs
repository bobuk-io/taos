using System.Text.Json;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace TaoWindows;

public sealed partial class MainPage
{
    private long? _readStateRevision;
    private readonly Dictionary<string, (long Position, bool Unread)> _pendingReadReports = [];
    private DispatcherQueueTimer? _readReportTimer;

    private static bool IsQuiet(string plaintext)
    {
        try
        {
            using var json = JsonDocument.Parse(plaintext);
            return json.RootElement.ValueKind == JsonValueKind.Object
                && json.RootElement.TryGetProperty("quiet", out var quiet) && quiet.ValueKind == JsonValueKind.True;
        }
        catch (JsonException) { return false; }
    }

    private void ScheduleReadReport()
    {
        _readReportTimer ??= DispatcherQueue.CreateTimer();
        _readReportTimer.Interval = TimeSpan.FromSeconds(1);
        _readReportTimer.IsRepeating = false;
        _readReportTimer.Tick -= ReadReportTimer_Tick;
        _readReportTimer.Tick += ReadReportTimer_Tick;
        _readReportTimer.Stop();
        _readReportTimer.Start();
    }

    private async void ReadReportTimer_Tick(Microsoft.UI.Dispatching.DispatcherQueueTimer sender, object args)
    {
        await _accountGate.WaitAsync();
        try { await FlushReadReportsAsync(); }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("read_state_queued", error.Message); }
        finally { _accountGate.Release(); }
    }

    private async Task FlushReadReportsAsync()
    {
        if (!_supportsReadState || _server is null) return;
        foreach (var (chat, report) in _pendingReadReports.ToArray())
        {
            try
            {
                if (report.Unread) await _server.MarkChatUnreadAsync(chat);
                else await _server.ReportChatReadAsync(chat, report.Position);
                if (!report.Unread) _reportedReadPositions[chat] = report.Position;
                if (_pendingReadReports.TryGetValue(chat, out var current) && current == report) _pendingReadReports.Remove(chat);
            }
            catch (HttpRequestException error) when (error.StatusCode is not null)
            {
                _pendingReadReports.Remove(chat); // A refused report must not hold up other chats.
            }
            catch (Exception) { /* A transport failure retries on the next inbox poll. */ }
        }
    }

    private async Task ApplyRemoteReadStateAsync(long? revision)
    {
        if (!_supportsReadState || _server is null || (_readStateRevision is not null && revision == _readStateRevision)) return;
        var state = await _server.GetReadStateAsync();
        foreach (var row in state.Chats)
        {
            if (_pendingReadReports.TryGetValue(row.ChatId, out var pending))
            {
                // Even with a local report in flight, a higher remote position is authoritative.
                // Only the local manual/read intent wins over the remote unread flag.
                await _localStore.ApplyReadPositionAsync(row.ChatId, row.Position, pending.Unread);
                continue;
            }
            await _localStore.ApplyReadPositionAsync(row.ChatId, row.Position, row.Unread);
            _reportedReadPositions[row.ChatId] = row.Unread ? -1 : row.Position;
        }
        _readStateRevision = state.Revision;
    }

    private async Task RefreshUnreadAsync()
    {
        var identity = _identity;
        var store = _localStore;
        var chats = _contacts.Select(contact => contact.AccountId).ToList();
        var counts = await Task.Run(async () =>
        {
            var read = new Dictionary<string, (int Count, string? Anchor)>(StringComparer.Ordinal);
            foreach (var chat in chats) read[chat] = await store.GetUnreadAsync(chat);
            return read;
        });
        if (!ReferenceEquals(identity, _identity)) return;
        foreach (var contact in _contacts.ToList()) // The list may change while a notification is being taken away.
        {
            if (!counts.TryGetValue(contact.AccountId, out var unread) || contact.AccountId == _publicIdentity?.AccountId) unread = (0, null);
            contact.SetUnread(unread.Count, unread.Anchor);
            if (unread.Count == 0) await TaoDesktopNotifications.ClearAsync(Slot, contact.AccountId);
        }
        ShowUnreadTotal();
        await RefreshThreadWindowAsync(); // Every poll that brought something comes through here.
    }

    /** Every chat's unread and the system feed's, on the taskbar and in the tray. */
    private void ShowUnreadTotal() => Host?.ShowAccounts();

    /** What this account adds to the badge; a frozen, stopped or damaged one adds nothing. */
    internal int UnreadTotal => CoversAccount ? 0 : _contacts.Sum(contact => contact.UnreadCount);

    private void Contact_ContextRequested(UIElement sender, ContextRequestedEventArgs args)
    {
        if (sender is not FrameworkElement { DataContext: TaoContactViewModel contact } element) return;
        var menu = new MenuFlyout();
        var mark = new MenuFlyoutItem { Text = contact.UnreadCount > 0 ? TaoText.Get("chat_mark_read") : TaoText.Get("chat_mark_unread") };
        mark.Click += async (_, _) =>
        {
            try
            {
                var unread = contact.UnreadCount == 0;
                var position = await _localStore.GetLatestServerSequenceAsync(contact.AccountId) ?? 0;
                await _localStore.ApplyReadPositionAsync(contact.AccountId, position, unread);
                _pendingReadReports[contact.AccountId] = (position, unread);
                ScheduleReadReport();
                await RefreshUnreadAsync();
            }
            catch (Exception error) { ConnectionStatus.Text = TaoText.Get("read_state_failed", error.Message); }
        };
        if (contact.AccountId != _publicIdentity?.AccountId) menu.Items.Add(mark);
        AddMuteItems(menu.Items, contact.AccountId);
        var pin = new MenuFlyoutItem { Text = contact.IsPinned ? TaoText.Get("chat_unpin") : TaoText.Get("chat_pin") };
        pin.Click += async (_, _) => { try { await ToggleChatPinAsync(contact); } catch (Exception error) { ConnectionStatus.Text = error.Message; } };
        menu.Items.Add(pin);
        var info = new MenuFlyoutItem { Text = IsGroupChat(contact.AccountId) ? TaoText.Get("group_info") : TaoText.Get("contact_info") };
        info.Click += async (_, _) => { try { await ShowContactInfoAsync(contact); } catch (Exception error) { ConnectionStatus.Text = error.Message; } };
        menu.Items.Add(info);
        // docs/group-chats.md §6.3: a group's row has Leave Group… where a contact's has Remove.
        if (GroupOf(contact.AccountId) is { Member: true } menuGroup && menuGroup.Document.AdminAccountId != _publicIdentity?.AccountId)
        {
            menu.Items.Add(new MenuFlyoutSeparator());
            var leave = new MenuFlyoutItem { Text = TaoText.Get("group_leave") };
            leave.Click += async (_, _) => { try { await ConfirmLeaveGroupAsync(menuGroup); } catch (Exception error) { ConnectionStatus.Text = error.Message; } };
            menu.Items.Add(leave);
        }
        if (contact.AccountId != _publicIdentity?.AccountId && !TaoGroups.IsSharedChat(contact.AccountId))
        {
            menu.Items.Add(new MenuFlyoutSeparator());
            var remove = new MenuFlyoutItem { Text = TaoText.Get("contact_remove_menu") };
            remove.Click += async (_, _) => await GuardAsync(() => ConfirmRemoveContactAsync(contact));
            menu.Items.Add(remove);
        }
        menu.ShowAt(element);
        args.Handled = true;
    }
}
