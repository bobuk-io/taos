using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;

namespace TaoWindows;

/**
 * docs/client-ui.md §5.1: a thread in a window of its own, one for each account. It stays while other chats are read in the
 * main window; another thread taken out replaces what it shows. A dialog or a viewer that something in it asks for opens
 * over the main window, which then comes forward.
 */
public sealed partial class MainPage
{
    private readonly SemaphoreSlim _threadWindowGate = new(1, 1);
    private Window? _threadWindow;
    private TaoThreadView? _threadView;
    private DispatcherQueueTimer? _threadWindowTimer;
    private bool _threadWindowActive;
    private bool _mainAsked;
    private long _threadStatusToken;

    /** Every row a message menu or a button may be about: the chat's, the open thread's and the window's. */
    private IEnumerable<TaoMessageViewModel> ShownMessages =>
        _threadView is { } view ? Messages.Concat(ThreadMessages).Concat(view.Rows) : Messages.Concat(ThreadMessages);

    private bool ThreadWindowShows(string contactId, string rootMessageId) =>
        _threadView is { } view && view.ContactId == contactId && (view.RootId == rootMessageId || view.RootIds.Contains(rootMessageId));

    private async void DetachThread_Click(object sender, RoutedEventArgs args)
    {
        if (_selectedContact is { } contact && _selectedThreadRootMessageId is { } root)
            await GuardAsync(() => OpenThreadWindowAsync(contact.AccountId, root));
    }

    private async Task OpenThreadWindowAsync(string contactId, string rootMessageId)
    {
        if (_contacts.FirstOrDefault(item => item.AccountId == contactId) is not { } contact || IsSystemFeed(contactId)) return;
        if (ThreadWindowShows(contactId, rootMessageId)) { _threadWindow?.Activate(); return; }
        await SaveThreadWindowDraftAsync();
        var view = new TaoThreadView { ContactId = contactId, RootId = rootMessageId, RequestedTheme = RequestedTheme };
        view.List.ItemTemplate = ThreadMessagesList.ItemTemplate;
        view.TrayItems.ItemTemplate = StagedItems.ItemTemplate;
        if (_selectedContact?.AccountId == contactId && _selectedThreadRootMessageId == rootMessageId)
        {
            // What was being written in the panel goes along; the panel closes.
            view.Box.Text = ThreadComposerBox.Text;
            foreach (var staged in ThreadStagedAttachments) view.Staged.Add(staged);
            view.Mentions.AddRange(_groupThreadMentions);
            view.SetReply(_pendingThreadReply, ThreadReplyBarAuthor.Text, ThreadReplyBarText.Text);
            CloseThread();
        }
        else view.Box.Text = await _localStore.GetThreadDraftAsync(contactId, rootMessageId);
        view.Box.PreviewKeyDown += ThreadWindowBox_PreviewKeyDown;
        view.Box.KeyDown += ThreadWindowBox_KeyDown;
        view.Box.Paste += ThreadWindowBox_Paste;
        view.Box.TextChanged += (_, _) => OfferGroupMention(view.Box, view.Mentions, view.ContactId);
        view.SendButton.Click += async (_, _) => await GuardAsync(SendThreadWindowReplyAsync);
        view.QuoteCancelled += UpdateThreadWindowNotice;
        view.Area.DragOver += (_, drag) => OfferDrop(drag, view.Box.IsEnabled);
        view.Area.Drop += async (_, drop) => await TakeDropAsync(drop, view.Box, view.Staged);
        var escape = new KeyboardAccelerator { Key = Windows.System.VirtualKey.Escape };
        escape.Invoked += (_, key) => { key.Handled = true; CloseThreadWindow(); };
        view.KeyboardAccelerators.Add(escape);
        view.KeyboardAcceleratorPlacementMode = KeyboardAcceleratorPlacementMode.Hidden;

        _threadView = view;
        var window = _threadWindow ?? NewThreadWindow();
        window.Title = TaoText.Get("thread_window_title", contact.DisplayName);
        window.Content = view;
        window.Activate();
        await RefreshThreadWindowAsync(always: true);
        if (ReferenceEquals(view, _threadView)) view.Box.Focus(FocusState.Programmatic);
    }

    private Window NewThreadWindow()
    {
        var window = new Window();
        _threadWindow = window;
        window.AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"));
        var scale = XamlRoot?.RasterizationScale ?? 1;
        window.AppWindow.Resize(new Windows.Graphics.SizeInt32((int)(440 * scale), (int)(680 * scale)));
        window.Activated += (_, args) =>
        {
            _threadWindowActive = args.WindowActivationState != WindowActivationState.Deactivated;
            _mainAsked = MainWindowAsks(); // What was open before is not what this window asked for.
            Host?.ThreadWindowActivated(_threadWindowActive);
        };
        window.Closed += (_, _) => ThreadWindowClosed();
        _threadStatusToken = ConnectionStatus.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) =>
        {
            if (_threadView is { } view) view.Status = ConnectionStatus.Text;
        });
        var timer = DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromMilliseconds(400);
        timer.Tick += (_, _) => BringForwardWhatWasAsked();
        timer.Start();
        _threadWindowTimer = timer;
        return window;
    }

    private void ThreadWindowClosed()
    {
        _ = SaveThreadWindowDraftAsync(); // Reads the field before the view is let go.
        ConnectionStatus.UnregisterPropertyChangedCallback(TextBlock.TextProperty, _threadStatusToken);
        _threadWindowTimer?.Stop();
        _threadWindowTimer = null;
        _threadView = null;
        _threadWindow = null;
        if (!_threadWindowActive) return;
        _threadWindowActive = false;
        Host?.ThreadWindowActivated(false);
    }

    /** Without <paramref name="keepDraft"/> nothing is written any more: the account is leaving, or the thread is gone. */
    internal void CloseThreadWindow(bool keepDraft = true)
    {
        if (!keepDraft) _threadView = null;
        _threadWindow?.Close();
    }

    /** The window's unsent text is the thread's draft, as the panel's is. */
    private async Task SaveThreadWindowDraftAsync()
    {
        if (_threadView is not { } view || _localStore is not { } store || _identity is null) return;
        var text = view.Box.Text;
        try { await store.SaveThreadDraftAsync(view.ContactId, view.RootId, text); }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("status_local_chat", error.Message); }
    }

    // ---- the main window, when it is needed ----

    private bool MainWindowAsks() =>
        VideoViewerOverlay.Visibility == Visibility.Visible || YouTubeOverlay.Visibility == Visibility.Visible
        || (XamlRoot is { } root && VisualTreeHelper.GetOpenPopupsForXamlRoot(root).Any(popup => popup.Child is ContentDialog));

    private void BringForwardWhatWasAsked()
    {
        var asks = MainWindowAsks();
        if (asks && !_mainAsked && _threadWindowActive)
        {
            if (!IsShown) Host?.Activate(this);
            Host?.ShowFromTray();
        }
        _mainAsked = asks;
    }

    // ---- the rows ----

    /** Reads the window's thread again when its chat changed, or always when what is drawn around it did. */
    private async Task RefreshThreadWindowAsync(bool always = false)
    {
        if (_threadView is null) return;
        await _threadWindowGate.WaitAsync();
        try
        {
            var store = _localStore;
            if (_threadView is not { } view || _identity is null || store is null) return;
            var version = await store.GetChatVersionAsync(view.ContactId);
            if (!always && view.Version == version) return;
            var page = await Task.Run(() => store.GetThreadPageAsync(view.ContactId, view.RootId));
            if (!ReferenceEquals(view, _threadView) || !ReferenceEquals(store, _localStore)) return;
            if (RootOf(page, view.RootId) is not { } root)
            {
                view.Box.Text = ""; // Deleted, with its replies: what was being written goes too.
                CloseThreadWindow();
                return;
            }
            view.RootId = root.MessageId;
            foreach (var id in new[] { root.MessageId, root.ClientMessageId, root.TransportMessageId })
                if (!string.IsNullOrEmpty(id)) view.RootIds.Add(id);
            view.Version = page.Version;
            view.ShowRoot(root.Text);
            ShowThreadRows(view.ContactId, root, page, view.Rows, view.List);
            var canSend = CanSendInThread(view.ContactId);
            view.Box.IsEnabled = view.SendButton.IsEnabled = canSend;
            UpdateThreadWindowNotice();
        }
        finally { _threadWindowGate.Release(); }
    }

    private bool CanSendInThread(string contactId) =>
        CanSendTo(_contacts.FirstOrDefault(item => item.AccountId == contactId)) && !IsBlocked(contactId) && !IsFrozenContact(contactId);

    /** docs/group-chats.md §6.3: whenever the bot will read what is being written. */
    private void UpdateThreadWindowNotice()
    {
        if (_threadView is { } view) view.Box.Header = ThreadBotNotice(view.ContactId, view.RootId, view.Reply, view.Mentions, view.Box.Text);
    }

    // ---- writing ----

    private async void ThreadWindowBox_KeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (args.Key != Windows.System.VirtualKey.Enter || IsShiftPressed()) return;
        args.Handled = true;
        await GuardAsync(SendThreadWindowReplyAsync);
    }

    private async void ThreadWindowBox_Paste(object sender, TextControlPasteEventArgs args)
    {
        if (_threadView is { } view) await PasteAsync(args, view.Box, view.Staged);
    }

    private async Task SendThreadWindowReplyAsync()
    {
        if (_threadView is not { } view || !view.SendButton.IsEnabled) return;
        var text = view.Box.Text.Trim();
        if (text.Length == 0 && view.Staged.Count == 0) return;
        if (_contacts.FirstOrDefault(item => item.AccountId == view.ContactId) is not { } contact) return;
        view.Box.IsEnabled = view.SendButton.IsEnabled = false;
        try
        {
            await SaveThreadReplyAsync(contact, view.RootId, text, view.Reply, view.Staged.Select(item => item.Payload).ToList(), view.Mentions);
            view.Box.Text = "";
            view.Staged.Clear();
            view.SetReply(null);
            await SaveThreadWindowDraftAsync();
            await LoadMessagesAsync(contact); // The count under the root, and the window's rows with it.
            await SendThreadOutboxAsync(contact);
        }
        catch (Exception error) { ConnectionStatus.Text = error.Message; }
        finally
        {
            view.Box.IsEnabled = view.SendButton.IsEnabled = CanSendInThread(view.ContactId);
            if (ReferenceEquals(view, _threadView)) view.Box.Focus(FocusState.Programmatic);
        }
    }
}
