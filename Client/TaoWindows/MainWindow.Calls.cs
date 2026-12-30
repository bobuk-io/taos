using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/**
 * docs/client.md "Calls" on Windows: one call on this PC, whichever account has it. The card stands over the chats, the
 * pictures have a window of their own (TaoCallViews.cs), and a call that rings while nobody looks at the window has a
 * notification with its buttons. Nothing here runs in a build without a media layer (TaoCallMedia).
 */
public sealed partial class MainWindow
{
    internal TaoCallLine CallLine { get; } = new();
    private readonly List<(MainPage Page, TaoCallEngine Engine)> _callAccounts = [];
    private TaoCallEngine? _callEngine;
    private TaoCallCard? _callCard;
    private TaoCallWindow? _callWindow;
    private DispatcherQueueTimer? _callClock;
    private (string Slot, string CallId)? _callToast;
    private bool _callAlertOpen;

    internal void AddCalls(MainPage page, TaoCallEngine engine)
    {
        _callAccounts.Add((page, engine));
        engine.Changed += ShowCall;
        engine.Rang += session => CallRang(page, engine, session);
    }

    internal void RemoveCalls(TaoCallEngine engine)
    {
        engine.Changed -= ShowCall;
        _callAccounts.RemoveAll(entry => ReferenceEquals(entry.Engine, engine));
        ShowCall();
    }

    private void CallRang(MainPage page, TaoCallEngine engine, TaoCallSession session)
    {
        HoldCamerasWhileLocked();
        if (!ReferenceEquals(engine.Session, session) && engine.Session?.Id != session.Id) return;
        if (TaoNotificationSound.WindowInFront) return; // The card is enough for someone at the window.
        _callToast = (page.Slot, session.Id);
        TaoDesktopNotifications.ShowCall(page.Slot, session.PeerAccountId, session.Id, session.PeerName,
            session.IsVideoInvite && TaoCallMedia.Current is { HasCamera: true }, TitleAmongSeveral(page));
    }

    /** Draws the one call there is: the card, or the window while there are pictures. */
    private void ShowCall()
    {
        var (page, engine) = _callAccounts.FirstOrDefault(entry => entry.Engine.IsBusy);
        if (engine is null) (page, engine) = _callAccounts.FirstOrDefault(entry => entry.Engine.Session is not null);
        var session = engine?.Session;
        foreach (var entry in _callAccounts.ToList()) entry.Page.CallsChanged();

        if (_callToast is { } toast && (session is not { Phase: TaoCallPhase.Ringing } || session.Id != toast.CallId))
        {
            _callToast = null;
            _ = TaoDesktopNotifications.ClearAsync(toast.Slot, "call:" + toast.CallId);
        }
        Ring(session);
        if (!ReferenceEquals(engine, _callEngine))
        {
            _callEngine = engine;
            _callCard = null;
            CallHost.Child = null;
            CloseCallWindow();
        }
        ShowCallAlert();
        if (page is null || engine is null || session is null)
        {
            CallHost.Visibility = Visibility.Collapsed;
            CloseCallWindow();
            _callClock?.Stop();
            return;
        }

        var account = TitleAmongSeveral(page);
        if (session.ShowsVideo)
        {
            CallHost.Visibility = Visibility.Collapsed;
            if (_callWindow is null)
            {
                _callWindow = new TaoCallWindow(engine);
                var opened = _callWindow;
                opened.Closed += (_, _) => { if (ReferenceEquals(_callWindow, opened)) _callWindow = null; };
                opened.Appear();
            }
            _callWindow?.Refresh(account);
        }
        else
        {
            CloseCallWindow();
            if (_callCard is null) CallHost.Child = _callCard = new TaoCallCard(engine, page);
            CallHost.Visibility = Visibility.Visible;
            _callCard.Refresh(account);
        }
        if (_callClock is null)
        {
            _callClock = DispatcherQueue.CreateTimer();
            _callClock.Interval = TimeSpan.FromSeconds(1);
            _callClock.Tick += (_, _) =>
            {
                if (_callAccounts.FirstOrDefault(entry => ReferenceEquals(entry.Engine, _callEngine)).Page is not { } calling) return;
                if (_callWindow is not null) _callWindow.Refresh(TitleAmongSeveral(calling));
                else _callCard?.Refresh(TitleAmongSeveral(calling));
            };
        }
        if (!_callClock.IsRunning) _callClock.Start();
    }

    private static void Ring(TaoCallSession? session)
    {
        switch (session?.Phase)
        {
            case TaoCallPhase.Ringing when TaoClientPreferences.Sound: TaoNotificationSound.Ring(ringback: false); break;
            case TaoCallPhase.Calling when session.Revision > 0: TaoNotificationSound.Ring(ringback: true); break; // Only once the other side rings.
            default: TaoNotificationSound.StopRing(); break;
        }
    }

    private void CloseCallWindow()
    {
        var window = _callWindow;
        _callWindow = null;
        window?.Leave();
    }

    /** A button of a ringing call's notification: the person's own tap, as one on the card is. */
    private async void AnswerCall(MainPage? page, string callId, string action)
    {
        try
        {
            if (page?.Calls is not { Session: { Phase: TaoCallPhase.Ringing } session } calls || session.Id != callId) return; // Over, or taken elsewhere.
            if (action == TaoToastAnswer.Decline) { calls.Decline(); return; }
            HoldCamerasWhileLocked();
            ShowFromTray();
            await calls.AnswerAsync(withCamera: action == TaoToastAnswer.AnswerVideo);
        }
        catch (Exception error) { Tell(error.Message); }
    }

    // ---- microphone and camera access ----

    private async void ShowCallAlert()
    {
        if (_callAlertOpen) return;
        var (page, engine) = _callAccounts.FirstOrDefault(entry => entry.Engine.MicrophoneAlert || entry.Engine.CameraAlert is not null);
        if (page is null || engine is null) return;
        _callAlertOpen = true;
        try
        {
            var microphone = engine.MicrophoneAlert;
            var placingTo = microphone ? null : engine.CameraAlert?.PlacingTo;
            if (microphone) engine.ClearMicrophoneAlert(); else engine.ClearCameraAlert();
            await WithoutDialogAsync();
            var dialog = new ContentDialog
            {
                Title = TaoText.Get(microphone ? "microphone_denied_title" : "camera_denied_title"),
                Content = new TextBlock { Text = TaoText.Get(microphone ? "microphone_denied" : "camera_denied"), TextWrapping = TextWrapping.Wrap },
                PrimaryButtonText = TaoText.Get("call_open_settings"),
                SecondaryButtonText = placingTo is null ? "" : TaoText.Get("voice_call"),
                CloseButtonText = TaoText.Get("common_cancel"),
                DefaultButton = ContentDialogButton.Primary,
                XamlRoot = Content.XamlRoot,
            };
            switch (await dialog.ShowAsync())
            {
                case ContentDialogResult.Primary:
                    await Windows.System.Launcher.LaunchUriAsync(new Uri(microphone ? "ms-settings:privacy-microphone" : "ms-settings:privacy-webcam"));
                    break;
                case ContentDialogResult.Secondary when placingTo is not null:
                    await engine.CallAsync(placingTo);
                    break;
            }
        }
        catch (Exception error) { page.ShowCallProblem(error.Message); }
        finally { _callAlertOpen = false; }
        ShowCallAlert(); // One that came up meanwhile.
    }

    private void RetryCallMicrophones()
    {
        foreach (var entry in _callAccounts.ToList()) _ = entry.Engine.RetryMicrophoneAsync();
    }

    /** Nobody is filmed by a locked PC; the camera comes back with the person, if it was on. */
    private void HoldCamerasWhileLocked()
    {
        if (_callAccounts.Count == 0) return;
        var locked = TaoUserPresence.IsWorkstationLocked();
        foreach (var entry in _callAccounts.ToList()) entry.Engine.PauseCamera(locked, TaoCallPause.Locked);
    }

    /** Settings chose other devices. */
    internal void UseCallDevices()
    {
        foreach (var entry in _callAccounts) entry.Engine.UseDevices(TaoClientPreferences.Microphone, TaoClientPreferences.Speaker);
        TaoRingback.SpeakerChanged();
    }

    private async Task HangUpBeforeQuitAsync()
    {
        if (!CallLine.IsOnCall) return;
        foreach (var entry in _callAccounts.ToList()) entry.Engine.HangUp();
        await Task.Delay(TimeSpan.FromSeconds(1)); // The other side hears of it, and the devices close.
    }

    private void CloseCalls()
    {
        foreach (var entry in _callAccounts.ToList()) entry.Engine.HangUp();
        _callClock?.Stop();
        CloseCallWindow();
        TaoNotificationSound.StopRing();
    }
}
