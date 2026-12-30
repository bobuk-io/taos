using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace TaoWindows;

/**
 * docs/client.md "Signed orders" and "Key rotation" (Left out) on Windows.
 *
 * The account stops on this PC — no request leaves (the server client refuses before it signs), the inbox timer and the
 * live socket stop, nothing is erased, the outbox and the history stay — and the stop screen (docs/client-ui.md §4.22.8,
 * §4.22.13) fills the window when:
 * - another device reissued the keys and left this one out (404 key_package_not_found, or a package the core refuses):
 *   "It was me — erase this device" erases as a remote wipe does (wiped_body_keys); "It wasn't me" says what to do;
 * - the broker says erase (403 device_wiped, the live frame) or the account was deleted (410) without an order or a
 *   statement signed by this account or by the pinned server admin: Erase This Device / Remove from This Device asks the
 *   owner check and then does what a signed order would; Keep hides the screen until the next launch. While it stands the
 *   broker is asked again at launch and once a day (one GET /v1/devices): a signed order is followed, a 200 resumes.
 * A flag kept with the account brings the screen back at the next launch before any network answer.
 *
 * A 401 key_rotated is acted on only when its key_chain proves the rotation (on a broker that lists signed-orders, or
 * whose answer carries a chain); otherwise only the status line says key_rotated_unproven, at most once a minute.
 *
 * The server admin's PC signs the admin's own orders (docs/client-ui.md §4.22.14): GET /v1/server-admin/wipe-orders at
 * launch and whenever the groups revision changes, one native dialog per order, the owner check, then PUT. Never inside
 * the Server Admin Mini App, whose page is the broker's.
 */
public sealed partial class MainPage
{
    private TaoStopNotice? _stop;
    private bool _supportsSignedOrders;
    private DispatcherQueueTimer? _orderRecheckTimer;
    private DateTimeOffset _orderCheckedAt;
    private bool _orderChecking;
    private DateTimeOffset _unprovenNotedAt;
    private readonly HashSet<string> _askedOrders = new(StringComparer.Ordinal);
    private readonly Queue<object> _orderQuestions = new();
    private bool _askingOrder;
    private long _unsignedOrdersRevision = -1;

    // The stop screen, made in code over the page's root (docs/client-ui.md §4.22.8, §4.22.13).
    private Grid? _stopPanel;
    private FontIcon? _stopGlyph;
    private TextBlock? _stopTitle, _stopBody, _stopNamed, _stopNotMeBody;
    private Button? _stopDangerButton, _stopSecondButton;

    /** Asked by the server client before every signed request. */
    private bool AccountStopped => _stop is not null;

    // ---- the holder the checks run against ----

    /** This PC as docs/protocol.md "Signed orders" checks against: its account, device, key, generation, own chain and pinned admin. */
    private string? OrderHolder()
    {
        if (_publicIdentity is not { } own) return null;
        var pinned = !string.IsNullOrEmpty(_groupServerAdmin) ? _groupServerAdmin : _weServerAdmin;
        return TaoSignedOrders.HolderJson(own.AccountId, _identityStore.DeviceId, own.SigningPublicKey, own.KeyGeneration,
            Facts.KeyChains.Chain(own.AccountId)?.Json, pinned, string.IsNullOrEmpty(pinned) ? null : Facts.KeyChains.Chain(pinned!)?.Json);
    }

    /** docs/client.md "Signed orders": a device with no pin yet pins the admin its first GET /v1/groups names (trust on first use). */
    private async Task PinServerAdminAsync(TaoGroupMember? admin)
    {
        if (admin is null || string.IsNullOrEmpty(admin.AccountId) || !string.IsNullOrEmpty(_groupServerAdmin)) return;
        _groupServerAdmin = admin.AccountId;
        await _localStore.SetGroupDataAsync("s:server-admin", _groupServerAdmin);
        if (admin.KeyChain is { } chain) Facts.KeyChains.Register(admin.AccountId, chain.GetRawText());
    }

    // ---- the broker's words ----

    /** A wipe from the broker (403, frame): erased only on an order that checks; anything else stops the account and asks. */
    private async Task FollowWipeAsync(TaoWipeSignal signal)
    {
        if (OrderHolder() is not { } holder) return;
        var verdict = TaoSignedOrders.WipeVerdict(signal, holder);
        if (verdict.Follow) { await WipeThisDeviceAsync(verdict.By); return; }
        EnterStopped(new TaoStopNotice(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), TaoNoticeKind.UnconfirmedWipe, verdict.By));
    }

    /** A 410 for this account: it leaves this PC on a signed deletion; anything else stops it and asks. */
    private async Task FollowDeletionAsync(TaoDeletionSignal signal)
    {
        if (OrderHolder() is not { } holder) return;
        if (TaoSignedOrders.DeletionFollows(signal, holder)) { await LeaveDeletedAccountGuardedAsync(); return; }
        EnterStopped(new TaoStopNotice(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), TaoNoticeKind.UnconfirmedDeletion, TaoSignedOrders.DeletedBy(signal)));
    }

    /** key_rotated whose chain proves nothing: the status line says so, at most once a minute; nothing else changes. */
    private void NoteKeyRotationUnproven()
    {
        var now = DateTimeOffset.UtcNow;
        if (now - _unprovenNotedAt < TaoSignedOrders.UnprovenNoteInterval) return;
        _unprovenNotedAt = now;
        ConnectionStatus.Text = TaoText.Get("key_rotated_unproven");
        System.Diagnostics.Trace.WriteLine("TaoS: " + TaoText.Get("key_rotated_unproven"));
    }

    // ---- the stopped account ----

    /**
     * The account stops here: the flag is kept, the timers and the socket stop, open dialogs close, and the screen covers
     * the window. The same notice again changes nothing (Keep included); a left-out device outranks an unconfirmed order.
     */
    private void EnterStopped(TaoStopNotice notice)
    {
        if (_publicIdentity is not { } own || _wiping) return;
        if (_stop is { } shown && (shown.Kind == notice.Kind || shown.Kind == TaoNoticeKind.LeftOut)) return;
        _stop = notice;
        EndCallForAccount();
        TaoSignedOrders.WriteFlag(_space.Settings, own.AccountId, notice);
        _inboxTimer?.Stop(); _inboxTimer = null;
        StopLiveConnection();
        CloseOpenDialogs();
        if (notice.Unconfirmed) { _orderCheckedAt = DateTimeOffset.UtcNow; StartOrderRecheck(); }
        else StopOrderRecheck();
        System.Diagnostics.Trace.WriteLine("TaoS: " + StopTitle(notice));
        ShowStopped();
    }

    /** At launch, after the cached chats are on screen: a remembered stop shows before any network answer. */
    private bool ResumeStoppedAtLaunch()
    {
        if (_publicIdentity is not { } own || TaoSignedOrders.ReadFlag(_space.Settings, own.AccountId) is not { } notice) return false;
        _stop = notice;
        ShowStopped();
        if (notice.Unconfirmed) { StartOrderRecheck(); _ = RecheckOrderAsync(); }
        return true;
    }

    /** The account goes (erased, deleted) or another comes: the screen and its flag go with it. */
    private void ForgetStopState(string? accountId)
    {
        _stop = null;
        StopOrderRecheck();
        _askedOrders.Clear(); _orderQuestions.Clear(); _unsignedOrdersRevision = -1; _supportsSignedOrders = false;
        if (accountId is not null) TaoSignedOrders.ClearFlag(_space.Settings, accountId);
        if (_stopPanel is not null) _stopPanel.Visibility = Visibility.Collapsed;
    }

    private void StartOrderRecheck()
    {
        if (_orderRecheckTimer is not null) return;
        _orderRecheckTimer = DispatcherQueue.GetForCurrentThread().CreateTimer();
        _orderRecheckTimer.Interval = TimeSpan.FromHours(1); // Looks every hour; asks once a day.
        _orderRecheckTimer.IsRepeating = true;
        _orderRecheckTimer.Tick += async (_, _) =>
        {
            if (DateTimeOffset.UtcNow - _orderCheckedAt >= TaoSignedOrders.RecheckInterval) await GuardAsync(RecheckOrderAsync);
        };
        _orderRecheckTimer.Start();
    }

    private void StopOrderRecheck()
    {
        _orderRecheckTimer?.Stop();
        _orderRecheckTimer = null;
    }

    /**
     * While an order waits unconfirmed, at launch and once a day: one GET /v1/devices. A signed order that came meanwhile
     * is followed (its 403 or 410 reaches the server client's events); a 200 clears the flag and starts the account again.
     */
    private async Task RecheckOrderAsync()
    {
        if (_stop is not { Unconfirmed: true } || _orderChecking || _identity is not { } identity || _publicIdentity is not { } own) return;
        _orderChecking = true;
        _orderCheckedAt = DateTimeOffset.UtcNow;
        bool lifted;
        try
        {
            EnsureServerClient();
            lifted = await _server!.CheckOrderAsync();
        }
        catch (Exception) { return; } // Offline: the next day, or the next launch, asks again.
        finally { _orderChecking = false; }
        if (!lifted || !ReferenceEquals(identity, _identity) || _stop is not { Unconfirmed: true }) return;
        await ResumeAfterStopAsync(own.AccountId);
    }

    /** The broker lifted the refusal: the screen goes, the flag is cleared, and the startup sequence runs from step 1. */
    private async Task ResumeAfterStopAsync(string accountId)
    {
        _stop = null;
        StopOrderRecheck();
        TaoSignedOrders.ClearFlag(_space.Settings, accountId);
        if (_stopPanel is not null) _stopPanel.Visibility = Visibility.Collapsed;
        WorkspacePanel.Visibility = Visibility.Visible;
        ConnectionStatus.Text = "";
        _registeredScope = null;
        StartInboxTimer();
        await SynchronizeAsync();
    }

    // ---- the screen's answers ----

    private async Task StopDangerAsync()
    {
        if (_stop is not { } notice || _identity is null) return;
        switch (notice.Kind)
        {
            case TaoNoticeKind.LeftOut:
                // §4.22.8: the person has just said yes; the erase runs at once, with the keys marker (wiped_body_keys).
                await WipeThisDeviceAsync(TaoWipe.ByKeys);
                return;
            case TaoNoticeKind.UnconfirmedWipe:
                if (!await ConfirmOwnerAsync(TaoOwnerCheck.Action.Erase) || !ReferenceEquals(notice, _stop)) return;
                await WipeThisDeviceAsync(TaoSignedOrders.By(notice.By));
                return;
            case TaoNoticeKind.UnconfirmedDeletion:
                if (!await ConfirmOwnerAsync(TaoOwnerCheck.Action.Delete) || !ReferenceEquals(notice, _stop)) return;
                await LeaveDeletedAccountGuardedAsync();
                return;
        }
    }

    private void StopSecond()
    {
        if (_stop is not { } notice) return;
        if (notice.Unconfirmed)
        {
            // Keep: hidden until the next launch; the history reads, nothing reaches the server, the status says why.
            _stop = notice with { Kept = true };
            Host?.ShowAccounts();
            if (_stopPanel is not null) _stopPanel.Visibility = Visibility.Collapsed;
            WorkspacePanel.Visibility = Visibility.Visible;
            ConnectionStatus.Text = TaoText.Get("order_unconfirmed_status");
            return;
        }
        _stop = notice with { NotMe = true };
        ShowStopped();
    }

    // ---- the screen ----

    private static string StopTitle(TaoStopNotice notice) => TaoText.Get(notice.Kind switch
    {
        TaoNoticeKind.UnconfirmedWipe => "order_unconfirmed_wipe_title",
        TaoNoticeKind.UnconfirmedDeletion => "order_unconfirmed_delete_title",
        _ => "keys_left_out_title",
    });

    private void ShowStopped()
    {
        Host?.ShowAccounts();
        if (_stop is not { } notice) return;
        if (notice.Kept)
        {
            ConnectionStatus.Text = TaoText.Get("order_unconfirmed_status");
            return;
        }
        EnsureStopPanel();
        WorkspacePanel.Visibility = Visibility.Collapsed;
        OnboardingPanel.Visibility = Visibility.Collapsed;
        FrozenPanel.Visibility = Visibility.Collapsed;
        var unconfirmed = notice.Unconfirmed;
        _stopGlyph!.Glyph = unconfirmed ? "" : ""; // Shield; Permissions (a key).
        _stopTitle!.Text = StopTitle(notice);
        _stopBody!.Text = TaoText.Get(notice.Kind switch
        {
            TaoNoticeKind.UnconfirmedWipe => "order_unconfirmed_wipe_body",
            TaoNoticeKind.UnconfirmedDeletion => "order_unconfirmed_delete_body",
            _ => "keys_left_out_body",
        });
        var named = notice.Kind == TaoNoticeKind.UnconfirmedWipe ? notice.By switch
        {
            TaoSignedOrders.ByAdmin => TaoText.Get("order_unconfirmed_by_admin"),
            TaoSignedOrders.ByAccount => TaoText.Get("order_unconfirmed_by_account"),
            _ => null,
        } : null;
        _stopNamed!.Text = named ?? "";
        _stopNamed.Visibility = named is null ? Visibility.Collapsed : Visibility.Visible;
        _stopDangerButton!.Content = TaoText.Get(notice.Kind switch
        {
            TaoNoticeKind.UnconfirmedWipe => "order_unconfirmed_erase",
            TaoNoticeKind.UnconfirmedDeletion => "order_unconfirmed_remove",
            _ => "keys_left_out_erase",
        });
        _stopSecondButton!.Content = TaoText.Get(unconfirmed ? "order_unconfirmed_keep" : "keys_left_out_not_me");
        _stopNotMeBody!.Text = TaoText.Get("keys_left_out_not_me_body");
        _stopNotMeBody.Visibility = !unconfirmed && notice.NotMe ? Visibility.Visible : Visibility.Collapsed;
        AutomationProperties.SetAutomationId(_stopPanel!, unconfirmed ? "order-unconfirmed" : "keys-left-out");
        AutomationProperties.SetAutomationId(_stopDangerButton, unconfirmed ? "order-unconfirmed-erase" : "keys-left-out-erase");
        AutomationProperties.SetAutomationId(_stopSecondButton, unconfirmed ? "order-unconfirmed-keep" : "keys-left-out-not-me");
        _stopPanel!.Visibility = Visibility.Visible;
    }

    /** The frozen notice's layout: glyph, title, body, then a destructive button and a plain one. */
    private void EnsureStopPanel()
    {
        if (_stopPanel is not null) return;
        _stopGlyph = new FontIcon
        {
            FontSize = 56, HorizontalAlignment = HorizontalAlignment.Center,
            Foreground = (Brush)Application.Current.Resources["SystemFillColorCriticalBrush"],
        };
        _stopTitle = new TextBlock { FontSize = 24, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap, HorizontalAlignment = HorizontalAlignment.Center };
        AutomationProperties.SetHeadingLevel(_stopTitle, Microsoft.UI.Xaml.Automation.Peers.AutomationHeadingLevel.Level1);
        AutomationProperties.SetLiveSetting(_stopTitle, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        _stopBody = new TextBlock { TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap };
        _stopNamed = new TextBlock { TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap, Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] };
        _stopDangerButton = new Button
        {
            MinWidth = 260, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 8, 0, 0),
            Style = (Style)Application.Current.Resources["AccentButtonStyle"],
        };
        // Destructive, as the erase confirmations elsewhere are.
        _stopDangerButton.Resources["AccentButtonBackground"] = Application.Current.Resources["SystemFillColorCriticalBrush"];
        _stopDangerButton.Resources["AccentButtonBackgroundPointerOver"] = Application.Current.Resources["SystemFillColorCriticalBrush"];
        _stopDangerButton.Click += async (_, _) =>
        {
            try { await StopDangerAsync(); }
            catch (Exception error) { ConnectionStatus.Text = $"{_stopTitle.Text} · {error.Message}"; }
        };
        _stopSecondButton = new Button { MinWidth = 260, HorizontalAlignment = HorizontalAlignment.Center };
        _stopSecondButton.Click += (_, _) => StopSecond();
        _stopNotMeBody = new TextBlock { TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap, Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] };
        AutomationProperties.SetAutomationId(_stopNotMeBody, "keys-left-out-not-me-body");
        AutomationProperties.SetLiveSetting(_stopNotMeBody, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        var stack = new StackPanel { MaxWidth = 480, Margin = new Thickness(24), Spacing = 16, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        foreach (var child in new UIElement[] { _stopGlyph, _stopTitle, _stopBody, _stopNamed, _stopDangerButton, _stopSecondButton, _stopNotMeBody }) stack.Children.Add(child);
        _stopPanel = new Grid { Visibility = Visibility.Collapsed, Background = (Brush)Application.Current.Resources["ApplicationPageBackgroundThemeBrush"] };
        _stopPanel.Children.Add(new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Content = stack });
        if (Content is Panel root) root.Children.Add(_stopPanel); // Last child: over everything the page holds.
    }

    // ---- the server admin signs its own orders (docs/client-ui.md §4.22.14) ----

    /** At launch and whenever the groups revision changes: the admin's unsigned orders and deletions, each asked once a launch. */
    private async Task AskUnsignedOrdersAsync(TaoGroupsAnswer answer)
    {
        if (!_supportsSignedOrders || _server is not { } server || _publicIdentity is not { } own || _stop is not null) return;
        if (_unsignedOrdersRevision == answer.Revision) return;
        if (answer.Admin?.AccountId != own.AccountId) { _unsignedOrdersRevision = answer.Revision; return; }
        TaoUnsignedOrders list;
        try { list = await server.GetUnsignedOrdersAsync(); }
        catch (Exception) { return; } // Asked again with the next revision or launch.
        _unsignedOrdersRevision = answer.Revision;
        foreach (var wipe in list.Wipes.Where(item => _askedOrders.Add(item.Key))) _orderQuestions.Enqueue(wipe);
        foreach (var deletion in list.Deletions.Where(item => _askedOrders.Add(item.Key))) _orderQuestions.Enqueue(deletion);
        await AskNextOrderAsync();
    }

    /** One native dialog at a time, over whatever is open; Sign asks the owner check, then signs and sends. */
    private async Task AskNextOrderAsync()
    {
        if (_askingOrder || XamlRoot is null) return;
        _askingOrder = true;
        try
        {
            await ShownAsync(); // Never over another account.
            while (_orderQuestions.TryDequeue(out var question))
            {
                if (_server is not { } server || _stop is not null) return;
                static string Short(string id) => id.Length > 8 ? $"{id[..4]}…{id[^3..]}" : id;
                var (title, body, action) = question switch
                {
                    TaoUnsignedWipe wipe => ("order_sign_wipe_title",
                        TaoText.Get("order_sign_wipe_body", wipe.Label ?? wipe.DeviceId, wipe.DisplayName ?? Short(wipe.AccountId), Short(wipe.AccountId)), TaoOwnerCheck.Action.Erase),
                    TaoUnsignedDeletion deletion => ("order_sign_delete_title",
                        TaoText.Get("order_sign_delete_body", deletion.DisplayName ?? Short(deletion.AccountId), Short(deletion.AccountId)), TaoOwnerCheck.Action.Delete),
                    _ => throw new InvalidOperationException("Unknown order question."),
                };
                var dialog = new ContentDialog
                {
                    Title = TaoText.Get(title), Content = new TextBlock { Text = body, TextWrapping = TextWrapping.Wrap },
                    PrimaryButtonText = TaoText.Get("order_sign_button"), CloseButtonText = TaoText.Get("order_sign_later"),
                    DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot,
                };
                ContentDialogResult answer;
                try { answer = await dialog.ShowAsync(); }
                catch (Exception) { _orderQuestions.Enqueue(question); return; } // Another dialog is open: asked with the next revision.
                if (answer != ContentDialogResult.Primary) continue; // Not Now: asked again at the next launch.
                if (!await ConfirmOwnerAsync(action)) continue;
                try
                {
                    if (question is TaoUnsignedWipe wipe) await server.SignWipeOrderAsync(wipe);
                    else if (question is TaoUnsignedDeletion deletion) await server.SignDeletionAsync(deletion);
                }
                catch (Exception error) { ConnectionStatus.Text = $"{TaoText.Get(title)} · {error.Message}"; }
            }
        }
        finally { _askingOrder = false; }
    }
}
