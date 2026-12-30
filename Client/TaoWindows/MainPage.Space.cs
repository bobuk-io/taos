using Microsoft.UI.Xaml;

namespace TaoWindows;

/**
 * docs/client.md "Several accounts" on Windows: this page is one account of the window (MainWindow.Accounts.cs). While
 * another is shown it goes on receiving, as an app in the background does: nothing it receives counts as read, and no
 * dialog of it opens.
 */
public sealed partial class MainPage
{
    private readonly TaoSpace _space;
    private readonly bool _isNewSpace;
    /** The space is erased, or about to be: nothing that still runs for it writes it back. */
    private bool _retired;
    private Task? _started;
    private TaskCompletionSource _shownNow = new(TaskCreationOptions.RunContinuationsAsynchronously);

    internal MainWindow? Host { get; init; }
    internal TaoSpace Space => _space;
    private TaoServerFacts Facts => _space.Facts;

    internal bool IsShown { get; private set; }
    /** The account is open, or known not to be. */
    internal Task Opened => _opened.Task;
    internal string? AccountId => _publicIdentity?.AccountId;
    internal string? ServerUrl => _identityStore.StoredServerUrl;
    internal bool IsDamaged => _accountUnreadable is not null;
    /** No account, and nothing that says there was one: the next account may come here. */
    internal bool IsEmpty => _opened.Task.IsCompleted ? _identity is null && !IsDamaged : _isNewSpace;
    internal bool IsConnecting { get; private set; }
    /** A screen stands over the account: frozen, stopped, its device id taken, its keys unreadable. */
    internal bool CoversAccount => IsDamaged || _frozen is not null || _stop is { Kept: false } || _deviceKeyBound is not null;

    /** The launch, once: a hidden page may not raise Loaded, so the window asks for it too. */
    internal Task StartOnceAsync() => _started ??= StartAsync();

    internal void SetShown(bool shown)
    {
        IsShown = shown;
        Visibility = shown ? Visibility.Visible : Visibility.Collapsed;
        IsEnabled = shown; // Its accelerators and focus belong to nobody while it is hidden.
        // The rows of every page raise this one event: only the page on the screen answers it.
        TaoMarkdownView.LinkOpened -= MessageLink_Opened;
        if (!shown)
        {
            if (_shownNow.Task.IsCompleted) _shownNow = new(TaskCreationOptions.RunContinuationsAsynchronously);
            CloseYouTube();
            _ = GuardAsync(SuspendForTrayAsync);
            return;
        }
        _shownNow.TrySetResult();
        TaoMarkdownView.LinkOpened += MessageLink_Opened;
        TaoMarkdownView.Pictures = _previews;
        if (_opened.Task.IsCompleted) _ = GuardAsync(() => WindowActivationChangedAsync(InFront));
    }

    /** A question that nobody asked for waits until its account is the one on the screen. */
    private Task ShownAsync() => _shownNow.Task;

    internal void Retire()
    {
        _retired = true;
        CloseThreadWindow(keepDraft: false);
        if (_calls is { } calls) { _calls = null; calls.Retire(); Host?.RemoveCalls(calls); }
        _inboxTimer?.Stop(); _inboxTimer = null;
        StopLiveConnection();
        TaoMarkdownView.LinkOpened -= MessageLink_Opened;
    }

    /** With several accounts the composer says whose message it is; the dot is about the others. */
    internal void ShowAmongAccounts(string? title, bool unreadElsewhere)
    {
        ComposerBox.PlaceholderText = title is null ? TaoText.Get("xaml_write") : TaoText.Get("composer_as", title);
        AccountsDot.Visibility = unreadElsewhere ? Visibility.Visible : Visibility.Collapsed;
    }

    private void Accounts_Click(object sender, RoutedEventArgs args) => Host?.OpenAccountMenu((FrameworkElement)sender);

    /** The account's folder for decrypted copies other apps open. */
    private Task<Windows.Storage.StorageFolder> TemporaryFolderAsync()
    {
        Directory.CreateDirectory(_space.TemporaryFolder);
        return Windows.Storage.StorageFolder.GetFolderFromPathAsync(_space.TemporaryFolder).AsTask();
    }
}
