using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/**
 * docs/client.md "Device request keys" on Windows. The request key itself is made with the identity (TaoIdentityStore,
 * TaoDeviceKeys.Equip) and signs through TaoServerClient; here: the claim at start and the recertifying after a rotation
 * (MainPage.KeyRotation.cs calls in), a 401 key_rotated that only says the certificate is stale, and the notice of a
 * device whose id another installation bound first — the device stops (no sync, no requests; nothing erased), the notice
 * fills the window, and Move to a New ID registers a new device id and starts again under it.
 */
public sealed partial class MainPage
{
    /** Another installation bound this device's id: since when, and whether a move is under way. */
    private sealed record TaoDeviceKeyBoundState(long At, bool Moving = false, string? Failure = null);

    private TaoDeviceKeyBoundState? _deviceKeyBound;
    private Grid? _deviceKeyBoundPanel;
    private TextBlock? _deviceKeyBoundTitle, _deviceKeyBoundBody, _deviceKeyBoundFailure;
    private Button? _deviceKeyBoundMove;
    private ProgressRing? _deviceKeyBoundProgress;
    private bool _recertifying;
    private DateTimeOffset _lastRecertify;

    /** At launch: a remembered taken id shows the notice before anything goes out. */
    private bool ResumeDeviceKeyBoundAtLaunch()
    {
        if (_publicIdentity is not { } own || TaoDeviceBindings.Taken(own.AccountId) is not { } at) return false;
        _deviceKeyBound = new TaoDeviceKeyBoundState(at);
        TaoDeviceBindings.Stop(own.AccountId, _identityStore.DeviceId, stopped: true);
        ShowDeviceKeyBound();
        return true;
    }

    /**
     * 409 device_key_bound, or a claim this device's request key cannot answer: as for a device left out, the flag is kept
     * with the account, every signed request of this device fails before it is sent, and the notice covers the window.
     */
    private void EnterDeviceKeyBound()
    {
        if (_publicIdentity is not { } own) return;
        if (_deviceKeyBound is null)
        {
            var at = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            _deviceKeyBound = new TaoDeviceKeyBoundState(at);
            EndCallForAccount();
            TaoDeviceBindings.SetTaken(own.AccountId, at);
            TaoDeviceBindings.Stop(own.AccountId, _identityStore.DeviceId, stopped: true);
            _inboxTimer?.Stop(); _inboxTimer = null;
            StopLiveConnection();
            CloseOpenDialogs();
        }
        ShowDeviceKeyBound();
    }

    private void ShowDeviceKeyBound()
    {
        Host?.ShowAccounts();
        if (_deviceKeyBound is not { } notice) return;
        if (_deviceKeyBoundPanel is null)
        {
            _deviceKeyBoundTitle = new TextBlock { FontSize = 24, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap, HorizontalAlignment = HorizontalAlignment.Center };
            _deviceKeyBoundBody = new TextBlock { TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap };
            _deviceKeyBoundFailure = new TextBlock { TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap, Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["SystemFillColorCriticalBrush"] };
            _deviceKeyBoundProgress = new ProgressRing { Width = 20, Height = 20, IsActive = false };
            _deviceKeyBoundMove = new Button { MinWidth = 200, HorizontalAlignment = HorizontalAlignment.Center, Style = (Style)Application.Current.Resources["AccentButtonStyle"] };
            _deviceKeyBoundMove.Click += async (_, _) => await GuardAsync(MoveToNewDeviceIdAsync);
            _deviceKeyBoundPanel = new Grid
            {
                Background = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["ApplicationPageBackgroundThemeBrush"],
                Children =
                {
                    new ScrollViewer
                    {
                        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                        Content = new StackPanel
                        {
                            MaxWidth = 480, Margin = new Thickness(24), Spacing = 16,
                            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
                            Children =
                            {
                                new FontIcon { Glyph = "", FontSize = 56, HorizontalAlignment = HorizontalAlignment.Center,
                                    Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["SystemFillColorCriticalBrush"] },
                                _deviceKeyBoundTitle, _deviceKeyBoundBody, _deviceKeyBoundMove, _deviceKeyBoundProgress, _deviceKeyBoundFailure,
                            },
                        },
                    },
                },
            };
            if (Content is Panel root) root.Children.Add(_deviceKeyBoundPanel);
        }
        WorkspacePanel.Visibility = Visibility.Collapsed;
        OnboardingPanel.Visibility = Visibility.Collapsed;
        _deviceKeyBoundTitle!.Text = TaoText.Get("device_key_bound_title");
        _deviceKeyBoundBody!.Text = TaoText.Get("device_key_bound_body");
        _deviceKeyBoundMove!.Content = TaoText.Get("device_key_bound_move");
        _deviceKeyBoundMove.IsEnabled = !notice.Moving;
        _deviceKeyBoundProgress!.IsActive = notice.Moving;
        _deviceKeyBoundProgress.Visibility = notice.Moving ? Visibility.Visible : Visibility.Collapsed;
        _deviceKeyBoundFailure!.Text = notice.Failure is null ? "" : TaoText.Get("device_key_bound_failed", notice.Failure);
        _deviceKeyBoundFailure.Visibility = notice.Failure is null ? Visibility.Collapsed : Visibility.Visible;
        _deviceKeyBoundPanel.Visibility = Visibility.Visible;
    }

    /**
     * Move to a New ID: a new device id is registered (POST /v1/devices with a certificate v2, signed by the account's
     * key) and the account starts again under it with everything kept here — its store is the account's, not the id's.
     * The old id stays one of the account's devices, for the person to erase in Settings › Devices (which reissues the
     * keys). A failure says so, and the notice stays.
     */
    private async Task MoveToNewDeviceIdAsync()
    {
        if (_deviceKeyBound is not { Moving: false } notice || _identity is not { } identity || _publicIdentity is not { } own) return;
        _deviceKeyBound = notice with { Moving = true, Failure = null };
        ShowDeviceKeyBound();
        try
        {
            var newId = TaoIdentityStore.NewDeviceId();
            using (var client = new TaoServerClient(_identityStore.ServerUrl, identity, newId))
            {
                client.PersistClockOffset = offset => _space.ClockOffsetSeconds = offset;
                await client.RegisterNewDeviceAsync(DeviceLabelBox.Text);
            }
            if (!ReferenceEquals(identity, _identity)) return;
            var oldId = _identityStore.DeviceId;
            _identityStore.ReplaceDeviceId(newId);
            RecordSpace();
            TaoDeviceBindings.SetTaken(own.AccountId, null);
            TaoDeviceBindings.Stop(own.AccountId, oldId, stopped: false);
            _deviceKeyBound = null;
            _deviceKeyBoundPanel!.Visibility = Visibility.Collapsed;
            WorkspacePanel.Visibility = Visibility.Visible;
            StopLiveConnection();
            _server?.Dispose(); _server = null;
            _registeredScope = null; _deviceKeyRegistered = false;
            StartInboxTimer();
            await SynchronizeAsync();
            ConnectionStatus.Text = TaoText.Get("device_key_bound_moved");
        }
        catch (Exception error)
        {
            if (_deviceKeyBound is { } still) _deviceKeyBound = still with { Moving = false, Failure = error.Message };
            ShowDeviceKeyBound();
        }
    }

    /** From the server client's 401 key_rotated naming the generation held here, on any thread: recertify, then sync. */
    private void CertificateStaleRemotely(TaoIdentityHandle identity)
    {
        DispatcherQueue.TryEnqueue(async () =>
        {
            if (!ReferenceEquals(identity, _identity)) return;
            await GuardAsync(async () => { if (await RecertifyAsync(force: false)) await SynchronizeAsync(); });
        });
    }

    /**
     * PUT /v1/devices/{own}/key with a certificate under the generation held now (docs/client.md "Device request keys"),
     * signed with the request key once bound: after taking a package, before what was refused goes again, and when a
     * 401 key_rotated says only the certificate is stale (then at most once in 30 seconds, so it never loops).
     */
    private async Task<bool> RecertifyAsync(bool force)
    {
        if (_recertifying || _identity is null || _deviceKeyBound is not null) return false;
        if (!force && DateTimeOffset.UtcNow - _lastRecertify < TimeSpan.FromSeconds(30)) return false;
        _recertifying = true;
        _lastRecertify = DateTimeOffset.UtcNow;
        try
        {
            EnsureServerClient();
            if (await _server!.ClaimDeviceKeyAsync() == TaoDeviceClaim.Taken)
            {
                EnterDeviceKeyBound();
                return false;
            }
            _deviceKeyRegistered = true;
            return true;
        }
        catch (Exception error)
        {
            ConnectionStatus.Text = TaoText.Get("device_key_not_certified", error.Message);
            return false;
        }
        finally { _recertifying = false; }
    }
}
