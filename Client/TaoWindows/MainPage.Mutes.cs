using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/** docs/client.md "Muted chats" on Windows: the list read from the broker, the person's changes, the menu and the bell. */
public sealed partial class MainPage
{
    private const string MutesState = "chat-mutes";
    private readonly TaoChatMuteCenter _mutes = new();
    private readonly SemaphoreSlim _muteChanges = new(1, 1); // One after another: the last choice is the one that stays.
    private TaoLocalStore? _mutesStore;
    private DispatcherQueueTimer? _muteEndTimer;

    /** This account's kept mutes, before anything incoming may be announced; read once per opened store. */
    private async Task LoadMutesAsync()
    {
        var store = _localStore;
        if (store is null || ReferenceEquals(store, _mutesStore)) return;
        string? kept = null;
        try { kept = await Task.Run(() => store.GetStateAsync(MutesState)); }
        catch (Exception) { /* Read again from the broker. */ }
        if (!ReferenceEquals(store, _localStore) || ReferenceEquals(store, _mutesStore)) return;
        _mutesStore = store;
        _mutes.Load(kept);
        MutesChanged();
    }

    private async Task KeepMutesAsync()
    {
        if (_mutesStore is not { } store) return;
        var kept = _mutes.Encode();
        try { await Task.Run(() => store.SetStateAsync(MutesState, kept)); }
        catch (Exception) { /* In memory; the next start reads the list again. */ }
    }

    private async Task NoteMuteSupportAsync(bool supported)
    {
        await LoadMutesAsync();
        if (!_mutes.SetSupported(supported)) return;
        await KeepMutesAsync();
        MutesChanged();
    }

    /** The chat's mute in force right now, by the clock requests are signed with. */
    private TaoChatMute? MuteOf(string? chatId) => ReferenceEquals(_mutesStore, _localStore) ? _mutes.Of(chatId, Facts.Clock.NowMillis()) : null;

    /** Not Saved Messages, the server's feed or its machinery, and only a chat of the list. */
    private bool CanMute(string chatId) => _mutes.Supported && chatId != _publicIdentity?.AccountId && !IsSystemFeed(chatId)
        && _contacts.FirstOrDefault(contact => contact.AccountId == chatId) is { Technical: false };

    /** A failed read keeps the list and is tried with the next poll. */
    private async Task SyncMutesAsync(long? inboxRevision)
    {
        await LoadMutesAsync();
        if (_server is not { } server || !_mutes.NeedsFetch(inboxRevision)) return;
        var store = _mutesStore;
        var answers = _mutes.Answers;
        try
        {
            var list = await server.GetMutesAsync();
            if (!ReferenceEquals(store, _localStore) || !_mutes.Apply(list, answers)) return;
        }
        catch (Exception) { return; }
        await KeepMutesAsync();
        MutesChanged();
    }

    /** Null unmutes. Shown at once, taken back with the reason when the broker refuses or is not reached. */
    private async Task SetMuteAsync(string chatId, TaoMuteChoice? choice)
    {
        if (!CanMute(chatId) || _server is not { } server) return;
        var store = _mutesStore;
        var until = choice is { } chosen ? TaoMuteTimes.End(chosen, Facts.Clock.NowMillis()) : null;
        var change = _mutes.Begin(chatId, choice is null ? null : new TaoChatMute(chatId, until, until is null, "account"));
        MutesChanged();
        await _muteChanges.WaitAsync();
        try
        {
            if (!ReferenceEquals(store, _localStore)) return;
            var answer = choice is null ? await server.UnmuteChatAsync(chatId) : await server.MuteChatAsync(chatId, until);
            if (!ReferenceEquals(store, _localStore)) return;
            _mutes.Finish(chatId, change, answer);
            await KeepMutesAsync();
        }
        catch (Exception error)
        {
            if (!ReferenceEquals(store, _localStore)) return;
            _mutes.RollBack(chatId, change);
            ConnectionStatus.Text = TaoText.Get("mute_failed", error.Message);
        }
        finally { _muteChanges.Release(); }
        MutesChanged();
        await SyncMutesAsync(_mutes.Revision); // Read again when the answer showed another device's change is missing.
    }

    /** The bells and the grey counters as the mutes stand now, and the timer for the next one to end. */
    private void MutesChanged()
    {
        foreach (var contact in _contacts) contact.SetMuted(MuteOf(contact.AccountId) is not null);
        UpdateMutedTitle();
        _muteEndTimer?.Stop();
        var now = Facts.Clock.NowMillis();
        if (_mutes.NextEnd(now) is not { } end) return;
        if (_muteEndTimer is null)
        {
            _muteEndTimer = DispatcherQueue.CreateTimer();
            _muteEndTimer.IsRepeating = false;
            _muteEndTimer.Tick += (_, _) => MutesChanged();
        }
        // It looks again at least every hour: the PC's clock may be set meanwhile.
        _muteEndTimer.Interval = TimeSpan.FromMilliseconds(Math.Clamp(end - now + 50, 50, 3_600_000));
        _muteEndTimer.Start();
    }

    private void UpdateMutedTitle() =>
        ChatMutedBell.Visibility = MuteOf(_selectedContact?.AccountId) is null ? Visibility.Collapsed : Visibility.Visible;

    private string MuteWords(string chatId) => MuteOf(chatId) switch
    {
        null => TaoText.Get("notifications_on"),
        { Forever: true } or { UntilMs: null } => TaoText.Get("muted_forever"),
        { UntilMs: { } until } => TaoText.Get("mute_until", TaoMuteTimes.Words(until, Facts.Clock.NowMillis())),
    };

    /** The chat list's menu: Mute with its three ends, or Unmute, which acts at once. */
    private void AddMuteItems(IList<MenuFlyoutItemBase> items, string chatId)
    {
        if (!CanMute(chatId)) return;
        if (MuteOf(chatId) is not null) { items.Add(MuteItem("unmute", chatId, null, null)); return; }
        var mute = new MenuFlyoutSubItem { Text = TaoText.Get("mute") };
        AddMuteChoices(mute.Items, chatId, null);
        items.Add(mute);
    }

    private void AddMuteChoices(IList<MenuFlyoutItemBase> items, string chatId, Action? done)
    {
        items.Add(MuteItem("mute_hour", chatId, TaoMuteChoice.Hour, done));
        items.Add(MuteItem("mute_morning", chatId, TaoMuteChoice.Morning, done));
        items.Add(MuteItem("mute_forever", chatId, TaoMuteChoice.Forever, done));
    }

    private MenuFlyoutItem MuteItem(string words, string chatId, TaoMuteChoice? choice, Action? done)
    {
        var item = new MenuFlyoutItem { Text = TaoText.Get(words) };
        item.Click += async (_, _) => await GuardAsync(async () => { await SetMuteAsync(chatId, choice); done?.Invoke(); });
        return item;
    }

    /** Contact Info, We's page and the group page: Notifications with the state, the choices behind it and what the server sees. */
    private void AddNotificationsRow(StackPanel content, string chatId)
    {
        if (!CanMute(chatId)) return;
        var state = new Button { HorizontalAlignment = HorizontalAlignment.Left };
        var byAdmin = new TextBlock { Text = TaoText.Get("muted_by_admin"), TextWrapping = TextWrapping.Wrap, FontSize = 12, Opacity = 0.75 };
        void Refresh()
        {
            state.Content = TaoText.Get("chat_notifications") + ": " + MuteWords(chatId);
            byAdmin.Visibility = MuteOf(chatId) is { SetByAdmin: true } ? Visibility.Visible : Visibility.Collapsed;
            var menu = new MenuFlyout();
            AddMuteChoices(menu.Items, chatId, Refresh);
            if (MuteOf(chatId) is not null) menu.Items.Add(MuteItem("unmute", chatId, null, Refresh));
            state.Flyout = menu;
        }
        Refresh();
        content.Children.Add(state);
        content.Children.Add(byAdmin);
        content.Children.Add(new TextBlock { Text = TaoText.Get("mute_footer"), TextWrapping = TextWrapping.Wrap, FontSize = 12, Opacity = 0.75 });
    }
}
