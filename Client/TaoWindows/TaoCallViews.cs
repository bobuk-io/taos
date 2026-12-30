using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;

namespace TaoWindows;

/** docs/client-ui.md §4.19 on Windows: what the call card and the call window share — the buttons of a call under way. */
internal sealed partial class TaoCallControls : StackPanel
{
    private readonly TaoCallEngine _engine;
    private readonly ToggleButton _camera = Toggle();
    private readonly ToggleButton _mute = Toggle();
    private readonly Button _interrupt = new();

    internal TaoCallControls(TaoCallEngine engine)
    {
        _engine = engine;
        Orientation = Orientation.Horizontal;
        Spacing = 8;
        _camera.Click += async (_, _) =>
        {
            await _engine.SetCameraOnAsync(_engine.Session is { Camera: TaoCallCameraState.Off });
            Refresh();
        };
        _mute.Click += (_, _) =>
        {
            if (_engine.Session is { } session) _engine.SetMuted(!session.IsMuted);
            Refresh();
        };
        _interrupt.Content = TaoText.Get("agent_interrupt");
        _interrupt.Click += (_, _) => _engine.Interrupt();
        var devices = IconButton("\uE7F5", "call_devices");
        devices.Click += async (_, _) => await ShowDevicesAsync(devices);
        var hangUp = IconButton("\uE778", "call_hang_up");
        hangUp.Click += (_, _) => _engine.HangUp();
        hangUp.Background = new SolidColorBrush(Microsoft.UI.Colors.Firebrick);
        hangUp.Foreground = new SolidColorBrush(Microsoft.UI.Colors.White);
        Children.Add(_camera);
        Children.Add(_mute);
        Children.Add(_interrupt);
        Children.Add(devices);
        Children.Add(hangUp);
        Refresh();
    }

    /** The buttons follow the call; they are never built anew, so the focus stays where it is. */
    internal void Refresh()
    {
        if (_engine.Session is not { } session) return;
        var cameraOn = session.Camera != TaoCallCameraState.Off;
        _camera.Visibility = _engine.OffersCamera ? Visibility.Visible : Visibility.Collapsed;
        _camera.IsChecked = cameraOn;
        Label(_camera, "\uE714", cameraOn ? "camera_off" : "camera_on");
        _mute.IsChecked = !session.IsMuted;
        Label(_mute, "\uE720", session.IsMuted ? "call_unmute" : "call_mute");
        _interrupt.Visibility = session is { Phase: TaoCallPhase.Talking, Agent.CanInterrupt: true } ? Visibility.Visible : Visibility.Collapsed;
    }

    private static ToggleButton Toggle() => new() { Padding = new Thickness(12, 8, 12, 8) };

    private static void Label(ButtonBase button, string glyph, string words)
    {
        if (button.Content is not FontIcon) button.Content = new FontIcon { Glyph = glyph, FontSize = 16 };
        var text = TaoText.Get(words);
        if (AutomationProperties.GetName(button) == text) return;
        AutomationProperties.SetName(button, text);
        ToolTipService.SetToolTip(button, text);
    }

    internal static Button IconButton(string glyph, string words)
    {
        var button = new Button { Padding = new Thickness(12, 8, 12, 8) };
        Label(button, glyph, words);
        return button;
    }

    /** Microphone, speaker and camera, each with Windows' own first; a choice holds now and for the next calls. */
    private async Task ShowDevicesAsync(FrameworkElement anchor)
    {
        var menu = new MenuFlyout();
        try
        {
            menu.Items.Add(Devices("settings_microphone", "call-microphone", await TaoAudioDevices.ListAsync(capture: true, TaoClientPreferences.Microphone),
                TaoClientPreferences.Microphone, id => TaoClientPreferences.Microphone = id));
            menu.Items.Add(Devices("settings_speaker", "call-speaker", await TaoAudioDevices.ListAsync(capture: false, TaoClientPreferences.Speaker),
                TaoClientPreferences.Speaker, id => TaoClientPreferences.Speaker = id));
            if (TaoCallMedia.Current is { HasCamera: true } media)
            {
                var cameras = new List<TaoAudioDevice> { new("", TaoText.Get("audio_default")) };
                cameras.AddRange((await media.ListCamerasAsync()).Select(camera => new TaoAudioDevice(camera.Id, camera.Name)));
                menu.Items.Add(Devices("camera", "call-camera", cameras, TaoClientPreferences.Camera, id => TaoClientPreferences.Camera = id));
            }
        }
        catch (Exception) { /* What could be listed is shown. */ }
        if (menu.Items.Count > 0) menu.ShowAt(anchor);
    }

    private MenuFlyoutSubItem Devices(string words, string group, IReadOnlyList<TaoAudioDevice> devices, string selected, Action<string> keep)
    {
        var menu = new MenuFlyoutSubItem { Text = TaoText.Get(words) };
        foreach (var device in devices)
        {
            var item = new RadioMenuFlyoutItem { Text = device.Name, GroupName = group, IsChecked = device.Id == selected };
            item.Click += (_, _) =>
            {
                keep(device.Id);
                _engine.UseDevices(TaoClientPreferences.Microphone, TaoClientPreferences.Speaker);
                _engine.UseCamera(TaoClientPreferences.Camera);
                TaoRingback.SpeakerChanged();
            };
            menu.Items.Add(item);
        }
        return menu;
    }

    /** "3:24" while it talks, else the phase in words. */
    internal static string Line(TaoCallSession session, string? error) => session switch
    {
        { Phase: TaoCallPhase.Talking, TalkingSince: { } since, IsPeerAway: false } =>
            session.StatusText + " · " + TaoCallRecord.DurationText((long)(DateTimeOffset.UtcNow - since).TotalMilliseconds),
        { Phase: TaoCallPhase.Ended, Outcome: "failed" } when !string.IsNullOrWhiteSpace(error) => session.StatusText + " · " + error,
        _ => session.StatusText,
    };
}

/** The bar over the chats: a call that rings, is on without pictures, or has just ended. */
internal sealed partial class TaoCallCard : Grid
{
    private readonly TaoCallEngine _engine;
    private readonly TextBlock _title = new() { FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis };
    private readonly TextBlock _status = new() { FontSize = 12, Opacity = 0.8, TextTrimming = TextTrimming.CharacterEllipsis };
    private readonly TextBlock _notes = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap };
    private readonly PersonPicture _picture = new() { Width = 40, Height = 40, VerticalAlignment = VerticalAlignment.Center };
    private readonly StackPanel _ringing = new() { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
    private readonly Button _answerVideo;
    private readonly TaoCallControls _controls;
    private readonly TaoCallStrip _strip;

    /** <paramref name="page"/>: the account whose call it is; the tiles open there. */
    internal TaoCallCard(TaoCallEngine engine, MainPage page)
    {
        _engine = engine;
        _strip = new TaoCallStrip(page);
        RowSpacing = 8;
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        SetRow(_strip, 1);
        SetColumnSpan(_strip, 3);
        Padding = new Thickness(16, 10, 16, 10);
        ColumnSpacing = 12;
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var words = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Spacing = 2 };
        words.Children.Add(_title);
        words.Children.Add(_status);
        words.Children.Add(_notes);
        AutomationProperties.SetLiveSetting(_status, AutomationLiveSetting.Polite);

        var decline = new Button { Content = TaoText.Get("call_decline") };
        decline.Click += (_, _) => _engine.Decline();
        var answer = new Button { Content = TaoText.Get("call_answer") };
        answer.Click += async (_, _) => await _engine.AnswerAsync();
        _answerVideo = new Button { Content = TaoText.Get("answer_video") };
        _answerVideo.Click += async (_, _) => await _engine.AnswerAsync(withCamera: true);
        _ringing.Children.Add(decline);
        _ringing.Children.Add(answer);
        _ringing.Children.Add(_answerVideo);

        _controls = new TaoCallControls(engine) { VerticalAlignment = VerticalAlignment.Center };
        SetColumn(words, 1);
        SetColumn(_ringing, 2);
        SetColumn(_controls, 2);
        Children.Add(_picture);
        Children.Add(words);
        Children.Add(_ringing);
        Children.Add(_controls);
        Children.Add(_strip);
    }

    /** <paramref name="account"/>: whose call it is, with several accounts ("Anna · Work"). */
    internal void Refresh(string? account)
    {
        if (_engine.Session is not { } session) return;
        _title.Text = account is null ? session.PeerName : session.PeerName + " · " + account;
        _picture.DisplayName = session.PeerName;
        var status = TaoCallControls.Line(session, _engine.LastError);
        if (_status.Text != status) _status.Text = status;
        var notes = new List<string?> { session.MicrophoneNotice, session.VideoNotice };
        if (session is { Phase: TaoCallPhase.Talking, Agent: { } agent })
        {
            notes.Add(agent.WasInterrupted ? TaoText.Get("agent_interrupted") : agent.StateText);
            if (agent.Heard is { } heard) notes.Add(TaoText.Get("agent_you", heard));
            if (agent.Saying is { } saying) notes.Add(saying);
        }
        _notes.Text = string.Join("\n", notes.OfType<string>());
        _notes.Visibility = _notes.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        _ringing.Visibility = session.Phase == TaoCallPhase.Ringing ? Visibility.Visible : Visibility.Collapsed;
        _answerVideo.Visibility = session.IsVideoInvite && TaoCallMedia.Current is { HasCamera: true } ? Visibility.Visible : Visibility.Collapsed;
        _strip.Refresh(session.Artifacts);
        _controls.Visibility = session.IsLive ? Visibility.Visible : Visibility.Collapsed;
        _controls.Refresh();
    }
}

/** One picture in its place: fills it when that cuts off at most a third, else with bars; a double tap turns that over. */
internal sealed partial class TaoCallPictureView : Grid
{
    private ITaoCallPicture? _picture;
    private FrameworkElement? _view;
    private bool _turned;

    internal TaoCallPictureView()
    {
        SizeChanged += (_, _) => Arrange();
        DoubleTapped += (_, _) => { _turned = !_turned; Arrange(); };
    }

    internal void Show(ITaoCallPicture? picture)
    {
        if (!ReferenceEquals(picture, _picture))
        {
            _picture = picture;
            Children.Clear();
            _view = picture?.CreateView() as FrameworkElement;
            if (_view is not null) Children.Add(_view);
        }
        Arrange();
    }

    private void Arrange()
    {
        Clip = new RectangleGeometry { Rect = new Windows.Foundation.Rect(0, 0, ActualWidth, ActualHeight) };
        if (_view is not { } view) return;
        if (ActualWidth < 1 || ActualHeight < 1 || TaoCallPictureFit.Of(ActualWidth, ActualHeight, _picture?.Size, _turned) is not { } size) return;
        view.Width = size.Width;
        view.Height = size.Height;
        // Larger than its place, it still stands in the middle of it.
        view.HorizontalAlignment = HorizontalAlignment.Left;
        view.VerticalAlignment = VerticalAlignment.Top;
        view.Margin = new Thickness((ActualWidth - size.Width) / 2, (ActualHeight - size.Height) / 2, (ActualWidth - size.Width) / 2, (ActualHeight - size.Height) / 2);
    }
}

/** The call with its pictures: a window of its own over a black stage. Closing it hangs up. */
internal sealed partial class TaoCallWindow : Window
{
    private readonly TaoCallEngine _engine;
    private readonly TaoCallPictureView _big = new();
    private readonly TaoCallPictureView _small = new();
    private readonly Border _preview;
    private readonly TextBlock _title = new() { FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
    private readonly TextBlock _notes = new() { TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center };
    private readonly TextBlock _middle = new() { FontSize = 16, TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    /** Over the last picture of a lost connection: acrylic blurs what is under it; where Windows draws no acrylic it is dark. */
    private readonly Border _shade = new()
    {
        Background = new AcrylicBrush { TintColor = Microsoft.UI.Colors.Black, TintOpacity = 0.3, FallbackColor = Windows.UI.Color.FromArgb(0xD8, 0, 0, 0) },
    };
    private readonly TaoCallControls _controls;
    private readonly Grid _stage;
    private readonly StackPanel _top;
    private readonly StackPanel _bottom;
    private readonly TranslateTransform _dragged = new();
    private readonly DispatcherQueueTimer _idle;
    private Windows.Foundation.Point _pointer;
    private bool _onControls;
    private bool _controlsShown = true;
    /** The corner the own preview stands in; it was dragged there, or it is the top right. */
    private (bool Left, bool Top) _corner = (false, true);
    private bool _swapped;
    private bool _closing;

    internal TaoCallWindow(TaoCallEngine engine)
    {
        _engine = engine;
        _stage = new Grid { Background = new SolidColorBrush(Microsoft.UI.Colors.Black), RequestedTheme = ElementTheme.Dark };
        _preview = new Border
        {
            Width = 160, Height = 90, CornerRadius = new CornerRadius(12), Child = _small,
            Background = new SolidColorBrush(Microsoft.UI.Colors.Black),
            RenderTransform = _dragged, ManipulationMode = ManipulationModes.TranslateX | ManipulationModes.TranslateY,
        };
        _preview.ManipulationDelta += (_, args) =>
        {
            _dragged.X += args.Delta.Translation.X;
            _dragged.Y += args.Delta.Translation.Y;
        };
        _preview.ManipulationCompleted += (_, _) =>
        {
            var middle = _preview.TransformToVisual(_stage).TransformPoint(new Windows.Foundation.Point(_preview.ActualWidth / 2, _preview.ActualHeight / 2));
            _corner = TaoCallScreen.Corner(middle.X, middle.Y, _stage.ActualWidth, _stage.ActualHeight);
            _dragged.X = _dragged.Y = 0;
            PlacePreview();
        };
        _preview.Tapped += (_, _) => { _swapped = !_swapped; Refresh(null); };
        _controls = new TaoCallControls(engine) { HorizontalAlignment = HorizontalAlignment.Center };
        var pin = new ToggleButton { Content = new FontIcon { Glyph = "\uE718", FontSize = 16 }, Padding = new Thickness(12, 8, 12, 8) };
        AutomationProperties.SetName(pin, TaoText.Get("call_keep_on_top"));
        ToolTipService.SetToolTip(pin, TaoText.Get("call_keep_on_top"));
        pin.Click += (_, _) => { if (AppWindow.Presenter is OverlappedPresenter presenter) presenter.IsAlwaysOnTop = pin.IsChecked == true; };
        _controls.Children.Insert(_controls.Children.Count - 1, pin); // Before Hang Up.
        _bottom = new StackPanel { Spacing = 8, Padding = new Thickness(16), VerticalAlignment = VerticalAlignment.Bottom, OpacityTransition = new ScalarTransition() };
        _bottom.Children.Add(_notes);
        _bottom.Children.Add(_controls);
        _top = new StackPanel { Padding = new Thickness(16), HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top, OpacityTransition = new ScalarTransition() };
        _top.Children.Add(_title);
        _bottom.SizeChanged += (_, _) => PlacePreview();
        _top.SizeChanged += (_, _) => PlacePreview();
        _controls.PointerEntered += (_, _) => _onControls = true;
        _controls.PointerExited += (_, _) => _onControls = false;
        _stage.Children.Add(_big);
        _stage.Children.Add(_shade);
        _stage.Children.Add(_middle);
        _stage.Children.Add(_preview);
        _stage.Children.Add(_top);
        _stage.Children.Add(_bottom);
        Content = _stage;

        _idle = DispatcherQueue.CreateTimer();
        _idle.Interval = TaoCallScreen.ControlsLinger;
        _idle.IsRepeating = false;
        _idle.Tick += (_, _) =>
        {
            if (MayHideControls()) ShowControls(false);
            else _idle.Start(); // Looked at again when they have stood four seconds more.
        };
        _stage.PointerMoved += (_, args) =>
        {
            // It also comes when something moves under a pointer at rest.
            var position = args.GetCurrentPoint(_stage).Position;
            if (Math.Abs(position.X - _pointer.X) < 1 && Math.Abs(position.Y - _pointer.Y) < 1) return;
            _pointer = position;
            WakeControls();
        };
        _stage.PointerPressed += (_, _) => WakeControls();
        _stage.PreviewKeyDown += (_, _) => WakeControls();
        _stage.GotFocus += (_, _) => WakeControls(); // The Tab key reached one of them.
        PlacePreview();
        WakeControls();

        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"));
        var scale = Math.Max(96u, GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this))) / 96.0;
        AppWindow.Resize(new Windows.Graphics.SizeInt32((int)(960 * scale), (int)(540 * scale)));
        if (AppWindow.Presenter is OverlappedPresenter overlapped)
        {
            overlapped.PreferredMinimumWidth = (int)(480 * scale);
            overlapped.PreferredMinimumHeight = (int)(270 * scale);
        }
        Closed += (_, _) =>
        {
            _idle.Stop();
            _engine.ScreenChanged(false);
            if (_closing) return;
            _closing = true;
            _engine.HangUp(); // The person closed it.
        };
        Refresh(null);
    }

    private bool MayHideControls() => _engine.Session is { } session && TaoCallScreen.MayHideControls(
        session.Phase == TaoCallPhase.Talking,
        session is { PeerCamera: TaoCallPeerCamera.On, IsPicturePaused: false, IsPeerAway: false },
        _onControls || _notes.Text.Length > 0,
        AutomationPeer.ListenerExists(AutomationEvents.AutomationFocusChanged));

    private void WakeControls()
    {
        ShowControls(true);
        _idle.Stop();
        _idle.Start();
    }

    private void ShowControls(bool shown)
    {
        if (shown == _controlsShown) return;
        _controlsShown = shown;
        _top.Opacity = _bottom.Opacity = shown ? 1 : 0;
        _top.IsHitTestVisible = _bottom.IsHitTestVisible = shown;
        PlacePreview();
    }

    /** The own preview in its corner, clear of the title and the buttons while they are there. */
    private void PlacePreview()
    {
        _preview.HorizontalAlignment = _corner.Left ? HorizontalAlignment.Left : HorizontalAlignment.Right;
        _preview.VerticalAlignment = _corner.Top ? VerticalAlignment.Top : VerticalAlignment.Bottom;
        var above = _corner.Left && _corner.Top && _controlsShown ? _top.ActualHeight : 0;
        var below = !_corner.Top && _controlsShown ? _bottom.ActualHeight : 0;
        _preview.Margin = new Thickness(TaoCallScreen.Edge, Math.Max(TaoCallScreen.Edge, above), TaoCallScreen.Edge, Math.Max(TaoCallScreen.Edge, below));
    }

    /** Shows the window. Apart from the constructor: the engine answers at once, and must find the window already kept. */
    internal void Appear()
    {
        Activate();
        _engine.ScreenChanged(true);
    }

    /** The pictures or the call are over: closes without hanging up. */
    internal void Leave()
    {
        if (_closing) return;
        _closing = true;
        Close();
    }

    internal void Refresh(string? account)
    {
        if (_closing || _engine.Session is not { } session) return;
        if (account is not null || _title.Text.Length == 0) Title = account is null ? session.PeerName : session.PeerName + " · " + account;
        _title.Text = session.PeerName + "  " + TaoCallControls.Line(session, _engine.LastError);
        // While nobody else is seen, the own picture is the big one.
        var alone = session.PeerCamera == TaoCallPeerCamera.None;
        var ownBig = alone || _swapped;
        var own = session.Camera == TaoCallCameraState.On && !session.IsCameraPaused ? _engine.OwnPicture : null;
        _big.Show(ownBig ? own : _engine.PeerPicture);
        _small.Show(alone ? null : ownBig ? _engine.PeerPicture : own);
        _preview.Visibility = alone || (ownBig ? _engine.PeerPicture : own) is null ? Visibility.Collapsed : Visibility.Visible;
        _shade.Visibility = session.IsPicturePaused ? Visibility.Visible : Visibility.Collapsed;
        _middle.Text = session.IsPicturePaused ? TaoText.Get("video_paused")
            : session.PeerCamera == TaoCallPeerCamera.Off && !ownBig ? TaoText.Get("peer_camera_off", session.PeerName) : "";
        _notes.Text = string.Join("\n", new[] { session.VideoNotice, session.MicrophoneNotice }.OfType<string>());
        _controls.Refresh();
        if (!_controlsShown && !MayHideControls()) WakeControls(); // Something to read, or nothing to look at.
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr window);
}
