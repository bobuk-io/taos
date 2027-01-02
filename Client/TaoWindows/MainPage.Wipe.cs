using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace TaoWindows;

/**
 * docs/client.md "Remote wipe" on Windows: the live frame {"type":"wipe"} or a 403 device_wiped with an order that checks
 * ("Signed orders") erases TaoS here; the erased screen shows once and leads to the first run; Settings › Devices lists the
 * account's devices and erases another with an order this account signs. Windows has no push, so a PC that is off acts
 * when it next connects.
 */
public sealed partial class MainPage
{
    private bool _wiping;
    private bool _supportsDeviceWipe;

    /**
     * From the server client's 403 or the live frame, on any thread: only the account that was told acts, and it erases only
     * on an order signed by itself or by the pinned server admin (docs/client.md "Signed orders", MainPage.SignedOrders.cs).
     */
    private void DeviceWipedRemotely(TaoIdentityHandle identity, TaoWipeSignal signal)
    {
        DispatcherQueue.TryEnqueue(async () =>
        {
            if (!ReferenceEquals(identity, _identity)) return;
            try { await FollowWipeAsync(signal); }
            catch (Exception error) { ConnectionStatus.Text = TaoText.Get("wipe_erasing", error.Message); }
        });
    }

    /**
     * The same steps as the phones, in the process: the acknowledgement is signed with the keys still in memory, then
     * everything goes — sessions, windows, notifications, the Credential Vault, the files, the WebView2 data, the
     * settings — then the marker, then the acknowledgement is sent, then the erased screen.
     */
    private async Task WipeThisDeviceAsync(string by)
    {
        if (_wiping || _identity is null) return;
        _wiping = true;
        try
        {
            HttpRequestMessage? acknowledgement = null;
            try { acknowledgement = _server?.PrepareWipeAcknowledgement(); }
            catch (Exception) { /* Best effort: the broker refuses this device anyway. */ }
            CloseOpenDialogs();
            await _accountGate.WaitAsync();
            try
            {
                await _outboxGate.WaitAsync();
                try { await EraseThisDeviceAsync(by); }
                finally { _outboxGate.Release(); }
            }
            finally { _accountGate.Release(); }
            if (acknowledgement is not null) _ = TaoServerClient.SendPreparedAsync(acknowledgement);
        }
        finally { _wiping = false; }
    }

    /**
     * One of several accounts: its space only, no marker (to a launch the marker says that all may go) and no erased
     * screen; the next account is shown and says which one went. The last one: everything of TaoS on this PC.
     */
    private async Task EraseThisDeviceAsync(string by)
    {
        var keepingOthers = _space.MayHaveOthers(); // Once, before anything is deleted.
        var title = SpaceTitle;
        await CloseAccountHereAsync();
        if (keepingOthers)
        {
            await Task.Run(() => _space.Erase(keepingOthers: true));
            _space.Registry.Update(registry => registry with { Erased = [.. registry.Erased ?? [], title] });
            ShowOnboarding();
            Host?.DidLeave(this, TaoText.Get("space_erased", title));
            return;
        }
        var storage = TaoAppData.Current;
        await Task.Run(() =>
        {
            TaoLocalStoreKey.Erase(_space.Folder);
            _space.Vault.RemoveAll(Slot);
            _space.Vault.RemoveAll(TaoAccountSlot.Primary); // An entry an earlier account left behind holds keys too.
            TaoWipe.Erase(storage.LocalFolder.Path, storage.TemporaryFolder.Path, TaoWipe.WebViewFolder(), storage.LocalSettings.Values);
        });
        TaoWipe.WriteMarker(storage.LocalSettings.Values, by, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        if (_space.IsPrimary) ShowWiped(TaoWipe.ReadMarker(storage.LocalSettings.Values) ?? new TaoWipe.Marker(by, 0));
        Host?.DidLeave(this, ""); // Another space's page gives way to the primary one, which finds the marker.
    }

    /** The Mini Apps' WebView2 and any other open dialog go first, so nothing holds what is erased. */
    private void CloseOpenDialogs()
    {
        if (XamlRoot is null) return;
        foreach (var popup in VisualTreeHelper.GetOpenPopupsForXamlRoot(XamlRoot))
            if (popup.Child is ContentDialog dialog) dialog.Hide();
    }

    /**
     * At launch, before anything else: a marker means this PC was erased — finish whatever could not be deleted then
     * (with every Credential Vault entry), and show the erased screen. False when there is no marker.
     */
    private bool FinishWipeAtLaunch()
    {
        var storage = TaoAppData.Current;
        if (!_space.IsPrimary || TaoWipe.ReadMarker(storage.LocalSettings.Values) is not { } marker) return false;
        if (_space.MayHaveOthers())
        {
            // An earlier build, which knows nothing of the other accounts, wrote it: only its own account goes.
            _space.Erase(keepingOthers: true);
            TaoWipe.ClearMarker(storage.LocalSettings.Values);
            return false;
        }
        _space.Vault.RemoveAll(Slot);
        TaoWipe.Erase(storage.LocalFolder.Path, storage.TemporaryFolder.Path, TaoWipe.WebViewFolder(), storage.LocalSettings.Values);
        TaoWipe.WriteMarker(storage.LocalSettings.Values, marker.By, marker.At);
        ShowWiped(marker);
        return true;
    }

    private void ShowWiped(TaoWipe.Marker marker)
    {
        WorkspacePanel.Visibility = Visibility.Collapsed;
        OnboardingPanel.Visibility = Visibility.Collapsed;
        WipedTitle.Text = TaoText.Get("wiped_title");
        WipedBody.Text = TaoText.Get(marker.By switch { "account" => "wiped_body_account", "keys" => "wiped_body_keys", _ => "wiped_body_admin" });
        WipedNext.Text = TaoText.Get("wiped_next");
        WipedContinueButton.Content = TaoText.Get("wiped_continue");
        WipedPanel.Visibility = Visibility.Visible;
        WipedContinueButton.Focus(FocusState.Programmatic);
    }

    private void WipedContinue_Click(object sender, RoutedEventArgs args)
    {
        LeaveWipedScreen();
        TransferSection.Visibility = Visibility.Collapsed;
        OnboardingStatus.Text = "";
        ShowOnboarding();
    }

    /** The screen shows once: Continue, or anything that leads away from it (a link, an account coming here), removes the marker. */
    private void LeaveWipedScreen()
    {
        if (WipedPanel.Visibility == Visibility.Visible) WipedPanel.Visibility = Visibility.Collapsed;
        TaoWipe.ClearMarker(TaoAppData.Current.LocalSettings.Values);
    }

    /** Settings › Devices (docs/client-ui.md §4.22.5): this PC, the other devices with Erase…, the erased ones. */
    private async Task ShowDevicesAsync()
    {
        while (_server is { } server && _identity is not null)
        {
            TaoDevices devices;
            try { devices = await server.GetDevicesAsync(); }
            catch (Exception error) { ConnectionStatus.Text = $"{TaoText.Get("devices_title")} · {error.Message}"; return; }
            TaoDevice? erase = null;
            var reissue = false;
            ContentDialog? dialog = null;
            var content = new StackPanel { Spacing = 8, MinWidth = 380 };
            void Header(string id) => content.Children.Add(new TextBlock { Text = TaoText.Get(id).ToUpperInvariant(), Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"], Opacity = 0.7, Margin = new Thickness(0, 8, 0, 0) });
            static string Label(string? label, string id) => string.IsNullOrWhiteSpace(label) ? id : label;
            static string When(long ms) => DateTimeOffset.FromUnixTimeMilliseconds(ms).ToLocalTime().ToString("g");
            var mine = devices.Devices.Where(device => device.ThisDevice).ToList();
            var others = devices.Devices.Where(device => !device.ThisDevice).ToList();
            // The paragraph a confirmation gains when a reissue would leave devices without the account's keys.
            string LeftBehind(TaoDevice? erasing)
            {
                var names = others.Where(device => device.DeviceId != erasing?.DeviceId && devices.LeftOut.Contains(device.DeviceId))
                    .Select(device => Label(device.Label, device.DeviceId)).ToList();
                return names.Count == 0 ? "" : "\n\n" + TaoText.Get("keys_left_behind", string.Join(", ", names));
            }
            if (mine.Count > 0)
            {
                Header("devices_this");
                foreach (var device in mine) content.Children.Add(Row(Label(device.Label, device.DeviceId), TaoText.Get("devices_this"), null, null));
            }
            if (others.Count > 0)
            {
                Header("devices_others");
                foreach (var device in others)
                {
                    Button? button = null;
                    if (device.Wipe is null)
                    {
                        button = new Button { Content = TaoText.Get("devices_erase") };
                        var target = device;
                        button.Click += (_, _) => { erase = target; dialog?.Hide(); };
                    }
                    var detail = device.Wipe is not null ? TaoText.Get("devices_erasing")
                        : device.LastSeenAt is { } seen ? TaoText.Get("devices_last_seen", When(seen)) : "";
                    content.Children.Add(Row(Label(device.Label, device.DeviceId), detail, device.Wipe is null ? null : new SolidColorBrush(Microsoft.UI.Colors.DarkOrange), button));
                }
            }
            if (devices.Wiped is { Count: > 0 } wiped)
            {
                Header("devices_erased_header");
                foreach (var device in wiped)
                    content.Children.Add(Row(Label(device.Label, device.DeviceId), device.AcknowledgedAt is { } at ? TaoText.Get("devices_erased", When(at)) : "", null, null));
            }
            content.Children.Add(new TextBlock { Text = TaoText.Get("devices_footer"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7, Margin = new Thickness(0, 8, 0, 0) });
            if (_supportsKeyRotation)
            {
                // docs/client.md "Key rotation": Reissue Keys… under the list.
                var reissueButton = new Button { Content = TaoText.Get("keys_reissue"), Margin = new Thickness(0, 8, 0, 0) };
                reissueButton.Click += (_, _) => { reissue = true; dialog?.Hide(); };
                content.Children.Add(reissueButton);
                content.Children.Add(new TextBlock { Text = TaoText.Get("keys_reissue_footer"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 });
            }
            dialog = new ContentDialog
            {
                Title = TaoText.Get("devices_title"), Content = new ScrollViewer { Content = content, MaxHeight = 480 },
                CloseButtonText = TaoText.Get("common_done"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
            };
            await dialog.ShowAsync();
            if (reissue)
            {
                var recipients = string.Join(", ", new[] { TaoText.Get("devices_this") }
                    .Concat(others.Where(device => device.Wipe is null && !devices.LeftOut.Contains(device.DeviceId)).Select(device => Label(device.Label, device.DeviceId))));
                var ask = new ContentDialog
                {
                    Title = TaoText.Get("keys_reissue_confirm_title"),
                    Content = new TextBlock { Text = TaoText.Get("keys_reissue_confirm_body", recipients) + LeftBehind(null), TextWrapping = TextWrapping.Wrap },
                    PrimaryButtonText = TaoText.Get("keys_reissue_button"), CloseButtonText = TaoText.Get("common_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
                };
                ask.Resources["AccentButtonBackground"] = Application.Current.Resources["SystemFillColorCriticalBrush"];
                // docs/client.md "Confirming the device's owner": after Reissue's own confirmation.
                if (await ask.ShowAsync() == ContentDialogResult.Primary && await ConfirmOwnerAsync(TaoOwnerCheck.Action.Reissue)) await ReissueKeysAsync();
                continue;
            }
            if (erase is null) return;
            var name = Label(erase.Label, erase.DeviceId);
            var confirm = new ContentDialog
            {
                Title = TaoText.Get("devices_erase_confirm_title", name),
                Content = new TextBlock { Text = TaoText.Get("devices_erase_confirm_body") + "\n\n" + TaoText.Get("erase_one_account_note")
                    // docs/client.md "Key rotation": erasing reissues the keys at once.
                    + (_supportsKeyRotation ? LeftBehind(erase) : ""), TextWrapping = TextWrapping.Wrap },
                PrimaryButtonText = TaoText.Get("devices_erase_button"), CloseButtonText = TaoText.Get("common_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
            };
            confirm.Resources["AccentButtonBackground"] = Application.Current.Resources["SystemFillColorCriticalBrush"];
            if (await confirm.ShowAsync() != ContentDialogResult.Primary) continue;
            // After Erase's confirmation; the reissue that follows does not ask again.
            if (!await ConfirmOwnerAsync(TaoOwnerCheck.Action.Erase)) continue;
            try
            {
                await server.WipeDeviceAsync(erase.DeviceId);
                // docs/client.md "Key rotation": the erased device is left without the account's keys.
                if (_supportsKeyRotation) await ReissueKeysAsync();
            }
            catch (Exception error) { ConnectionStatus.Text = $"{TaoText.Get("devices_erase_button")} “{name}” · {error.Message}"; }
        }
    }

    private static Grid Row(string title, string detail, Brush? detailBrush, Button? action)
    {
        var row = new Grid { ColumnSpacing = 12 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var text = new StackPanel { Spacing = 2 };
        text.Children.Add(new TextBlock { Text = title, TextWrapping = TextWrapping.Wrap });
        if (detail.Length > 0)
        {
            var line = new TextBlock { Text = detail, TextWrapping = TextWrapping.Wrap, Opacity = detailBrush is null ? 0.7 : 1 };
            if (detailBrush is not null) line.Foreground = detailBrush;
            text.Children.Add(line);
        }
        row.Children.Add(text);
        if (action is not null)
        {
            Grid.SetColumn(action, 1);
            action.VerticalAlignment = VerticalAlignment.Center;
            row.Children.Add(action);
        }
        return row;
    }
}
