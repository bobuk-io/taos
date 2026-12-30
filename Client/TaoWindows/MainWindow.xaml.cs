using Microsoft.UI.Xaml;

// To learn more about WinUI, the WinUI project structure,
// and more about our project templates, see: http://aka.ms/winui-project-info.

namespace TaoWindows;

/// <summary>
/// The application window: its place, the tray, and the pages of the accounts (MainWindow.Accounts.cs).
/// </summary>
public sealed partial class MainWindow : Window
{
    private TaoTrayIcon? _tray;
    private bool _quitting;
    private bool _hiddenToTray;
    private bool _lastInFront = true;
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer _presenceTimer;
    internal static string? TrayError { get; private set; }
    internal static bool IsUiCheck => Environment.GetCommandLineArgs().Contains("--ui-check", StringComparer.Ordinal);

    internal void ShowFromTray()
    {
        _hiddenToTray = false;
        AppWindow.Show();
        Activate();
        SetForegroundWindow(WinRT.Interop.WindowNative.GetWindowHandle(this));
    }

    private bool _active = true;
    private bool _threadWindowActive;
    private bool _closed;

    /** A thread's own window is the app's too: with it in front, the chat on screen is being read. */
    internal void ThreadWindowActivated(bool active)
    {
        _threadWindowActive = active;
        ActivationChanged();
    }

    private async void ActivationChanged()
    {
        if (_closed) return;
        var minimized = AppWindow.Presenter is Microsoft.UI.Windowing.OverlappedPresenter { State: Microsoft.UI.Windowing.OverlappedPresenterState.Minimized };
        TaoNotificationSound.WindowActive = !_hiddenToTray && AppWindow.IsVisible && (_active || (_threadWindowActive && !minimized));
        _lastInFront = TaoNotificationSound.WindowInFront;
        if (TaoNotificationSound.WindowActive) RetryCallMicrophones();
        if (_shown is { } page) await page.WindowActivationChangedAsync(_lastInFront);
    }

    internal void ShowUnread(int total) => _tray?.SetUnread(total);

    // ---- where the window was (docs/client-ui.md §5.1) ----

    private TaoScreenRect _restoredBounds;
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer _placementTimer;

    private void Place()
    {
        var scale = Math.Max(96u, GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this))) / 96.0;
        var primary = Area(Microsoft.UI.Windowing.DisplayArea.GetFromWindowId(AppWindow.Id, Microsoft.UI.Windowing.DisplayAreaFallback.Primary));
        var minWidth = (int)(TaoWindowPlacement.MinWidth * scale);
        var minHeight = (int)(TaoWindowPlacement.MinHeight * scale);
        TaoWindowPlacement? kept = null;
        TaoScreenRect? bounds = null;
        if (!IsUiCheck)
        {
            try
            {
                kept = TaoWindowPlacement.Parse(TaoClientPreferences.WindowPlacement);
                // By index: the projected list of display areas does not survive foreach in every Windows App SDK release.
                var displays = Microsoft.UI.Windowing.DisplayArea.FindAll();
                var areas = new List<TaoScreenRect>();
                for (var index = 0; index < displays.Count; index++) areas.Add(Area(displays[index]));
                bounds = kept?.Fit(areas, minWidth, minHeight);
            }
            catch (Exception) { /* Unreadable settings or displays: the usual centred window. */ }
        }
        if (bounds is null)
        {
            var margin = (int)(16 * scale);
            var width = Math.Min((int)(1120 * scale), Math.Max(320, primary.Width - 2 * margin));
            var height = Math.Min((int)(780 * scale), Math.Max(240, primary.Height - 2 * margin));
            bounds = new(primary.X + (primary.Width - width) / 2, primary.Y + (primary.Height - height) / 2, width, height);
        }
        _restoredBounds = bounds.Value;
        AppWindow.MoveAndResize(new Windows.Graphics.RectInt32(_restoredBounds.X, _restoredBounds.Y, _restoredBounds.Width, _restoredBounds.Height));
        if (AppWindow.Presenter is not Microsoft.UI.Windowing.OverlappedPresenter presenter) return;
        presenter.PreferredMinimumWidth = Math.Min(minWidth, primary.Width);
        presenter.PreferredMinimumHeight = Math.Min(minHeight, primary.Height);
        if (kept is { Maximized: true } && !TaoActivation.StartInBackground) presenter.Maximize();
    }

    private static TaoScreenRect Area(Microsoft.UI.Windowing.DisplayArea display) =>
        new(display.WorkArea.X, display.WorkArea.Y, display.WorkArea.Width, display.WorkArea.Height);

    private void AppWindow_Changed(Microsoft.UI.Windowing.AppWindow sender, Microsoft.UI.Windowing.AppWindowChangedEventArgs args)
    {
        if (!args.DidPositionChange && !args.DidSizeChange && !args.DidPresenterChange) return;
        if (sender.Presenter is Microsoft.UI.Windowing.OverlappedPresenter { State: Microsoft.UI.Windowing.OverlappedPresenterState.Restored })
            _restoredBounds = new(sender.Position.X, sender.Position.Y, sender.Size.Width, sender.Size.Height);
        _placementTimer.Start(); // Restarts: written once the dragging is over.
    }

    private void SavePlacement()
    {
        _placementTimer.Stop();
        if (IsUiCheck || AppWindow.Presenter is not Microsoft.UI.Windowing.OverlappedPresenter { State: not Microsoft.UI.Windowing.OverlappedPresenterState.Minimized } presenter) return;
        try { TaoClientPreferences.WindowPlacement = new TaoWindowPlacement(_restoredBounds, presenter.State == Microsoft.UI.Windowing.OverlappedPresenterState.Maximized).ToString(); }
        catch (Exception) { /* The next move tries again. */ }
    }

    internal void HideToTray()
    {
        if (_tray is null) return;
        _hiddenToTray = true;
        TaoNotificationSound.WindowActive = false;
        _lastInFront = false;
        AppWindow.Hide();
        _ = _shown.SuspendForTrayAsync();
    }

    internal async Task QuitAsync()
    {
        try
        {
            foreach (var page in _pages.ToList()) await page.SaveBeforeQuitAsync();
            await HangUpBeforeQuitAsync();
            _quitting = true;
            Close();
        }
        catch (Exception error) { TrayError = TaoText.Get("tray_quit_failed", error.Message); ShowFromTray(); }
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr window);
    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr window);
    public MainWindow()
    {
        InitializeComponent();

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);

        Title = "TaoS";
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"));
        _placementTimer = DispatcherQueue.CreateTimer();
        _placementTimer.Interval = TimeSpan.FromSeconds(1);
        _placementTimer.IsRepeating = false;
        _placementTimer.Tick += (_, _) => SavePlacement();
        Place();
        AppWindow.Changed += AppWindow_Changed;
        // A new message sounds only while the window is behind others (TaoNotificationSound).
        Activated += (_, args) =>
        {
            _active = args.WindowActivationState != WindowActivationState.Deactivated;
            ActivationChanged();
        };
        // docs/client.md "Someone at the device": the lock screen and the idle clock raise no window event, so the
        // window looks again every few seconds; a person coming back reads the chat on screen as activation does.
        _presenceTimer = DispatcherQueue.CreateTimer();
        _presenceTimer.Interval = TaoUserPresence.PollInterval;
        _presenceTimer.Tick += async (_, _) =>
        {
            HoldCamerasWhileLocked();
            var inFront = TaoNotificationSound.WindowInFront;
            if (inFront == _lastInFront) return;
            _lastInFront = inFront;
            if (_shown is { } page) await page.WindowActivationChangedAsync(inFront);
        };
        _presenceTimer.Start();

        try { _tray = new TaoTrayIcon(WinRT.Interop.WindowNative.GetWindowHandle(this), ShowFromTray, () => _ = QuitAsync()); }
        catch (Exception error) { TrayError = error.Message; }
        AppWindow.Closing += (_, args) =>
        {
            if (!_quitting && !IsUiCheck && _tray is not null && TaoClientPreferences.KeepInTray)
            {
                args.Cancel = true;
                HideToTray();
                return;
            }
            SavePlacement();
        };
        Closed += (_, _) =>
        {
            _closed = true;
            _presenceTimer.Stop();
            _placementTimer.Stop();
            StopUpdateChecks();
            CloseCalls();
            TaoLiveKitMedia.Stop();
            foreach (var page in _pages.ToList()) page.CloseThreadWindow(); // The process ends with its last window.
            _tray?.Dispose();
            // docs/client.md "Local data": the decrypted copies go at quit too; one another app still
            // holds open stays for the next launch's sweep.
            try { TaoTemporaryFiles.Sweep(TaoAppData.Current.TemporaryFolder.Path, TimeSpan.Zero); }
            catch (Exception) { }
        };

        TaoDesktopNotifications.Answered += Notifications_Answered;

        TaoActivation.Ready += Links_Ready;
        OpenAccounts();
        Notifications_Answered(); // The one that started this process.
        Links_Ready(); // And the link that did.
        StartUpdateChecks();
    }
}
