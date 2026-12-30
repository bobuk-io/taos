using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace TaoWindows;

public sealed partial class MainPage
{
    internal static Windows.UI.Color ToColor(uint argb) =>
        Windows.UI.Color.FromArgb((byte)(argb >> 24), (byte)(argb >> 16), (byte)(argb >> 8), (byte)argb);

    private static string? _customJson;
    private static TaoCustomColours? _custom;

    /** §2.10 "Custom colours", null while they are off. Every bubble asks, so the stored text is parsed once. */
    private static TaoCustomColours? CurrentCustomColours()
    {
        var json = TaoClientPreferences.CustomColoursJson;
        if (json != _customJson)
        {
            _custom = TaoCustomColours.Parse(json);
            _customJson = json;
        }
        return _custom is { IsOn: true } ? _custom : null;
    }

    internal static TaoThemeTokens CurrentThemeTokens(bool dark)
    {
        if (CurrentCustomColours() is { } custom) return custom.Tokens(TaoThemeCatalog.Bundled, dark);
        var themeId = TaoClientPreferences.ColourTheme;
        return TaoThemeTokens.Resolve(TaoThemeCatalog.Bundled, themeId, dark, TaoClientPreferences.GetDarkVariant(themeId));
    }

    internal static string CurrentThemeCacheKey(bool dark)
    {
        if (CurrentCustomColours() is { } custom) return custom.CacheKey(dark);
        var themeId = TaoClientPreferences.ColourTheme;
        return TaoThemeTokens.CacheKey(TaoThemeCatalog.Bundled, themeId, dark, TaoClientPreferences.GetDarkVariant(themeId));
    }

    internal void ApplyAppearance()
    {
        RequestedTheme = TaoClientPreferences.Theme switch { "Light" => ElementTheme.Light, "Dark" => ElementTheme.Dark, _ => ElementTheme.Default };
        if (_threadView is { } threadView) threadView.RequestedTheme = RequestedTheme;
        var light = CurrentThemeTokens(dark: false);
        var dark = CurrentThemeTokens(dark: true);
        ApplyThemeDictionary("Light", light);
        ApplyThemeDictionary("Default", light);
        ApplyThemeDictionary("Dark", dark);
    }

    private static void ApplyThemeDictionary(string key, TaoThemeTokens tokens)
    {
        if (Application.Current?.Resources?.ThemeDictionaries is not { } dictionaries) return;
        if (!dictionaries.TryGetValue(key, out var raw) || raw is not ResourceDictionary dictionary) return;
        SetBrushColor(dictionary, "TaoChatBackgroundBrush", tokens.ChatBackground);
        SetBrushColor(dictionary, "TaoIncomingBubbleBrush", tokens.IncomingBubble);
        SetBrushColor(dictionary, "TaoOutgoingBubbleBrush", tokens.OutgoingBubble);
        SetBrushColor(dictionary, "TaoIncomingTextBrush", tokens.IncomingText);
        SetBrushColor(dictionary, "TaoIncomingSecondaryBrush", tokens.IncomingSecondary);
        SetBrushColor(dictionary, "TaoOutgoingTextBrush", tokens.OutgoingText);
        SetBrushColor(dictionary, "TaoIncomingStrokeBrush", tokens.IncomingStroke);
        SetBrushColor(dictionary, "TaoOutgoingStrokeBrush", tokens.OutgoingStroke);
        SetBrushColor(dictionary, "TaoOutgoingSecondaryBrush", tokens.OutgoingSecondary);
        SetBrushColor(dictionary, "TaoAccentBrush", tokens.AccentFill);
        SetBrushColor(dictionary, "TaoOnAccentBrush", tokens.OnAccent);
        SetBrushColor(dictionary, "TaoSoftAccentBrush", tokens.SoftAccent);
        SetBrushColor(dictionary, "TaoBadgeBrush", tokens.BadgeFill);
        SetBrushColor(dictionary, "TaoOnBadgeBrush", tokens.OnBadge);
        SetBrushColor(dictionary, "TaoSurfaceBrush", tokens.Surface);
        SetBrushColor(dictionary, "TaoBorderBrush", tokens.Border);
    }

    private static void SetBrushColor(ResourceDictionary dictionary, string key, uint argb)
    {
        if (dictionary.TryGetValue(key, out var raw) && raw is SolidColorBrush brush)
        {
            brush.Color = ToColor(argb);
        }
    }

    private async void MainPage_ActualThemeChanged(FrameworkElement sender, object args)
    {
        try
        {
            if (_selectedContact is not null) await LoadMessagesAsync(_selectedContact);
            if (_selectedContact is not null && _selectedThreadRootMessageId is not null)
                await RefreshThreadAsync(_selectedContact, _selectedThreadRootMessageId);
        }
        catch (Exception) { }
    }

    private async void Settings_Click(object sender, RoutedEventArgs args)
    {
        try { await ShowSettingsAsync(sender, args); }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("settings_failed", error.Message); }
    }

    private async Task ShowSettingsAsync(object sender, RoutedEventArgs args)
    {
        // What is stored stays English; only its label follows the language.
        (string Stored, string Label)[] appearances = [("System", TaoText.Get("appearance_system")), ("Light", TaoText.Get("appearance_light")), ("Dark", TaoText.Get("appearance_dark"))];
        var appearance = new ComboBox { Header = TaoText.Get("settings_appearance"), ItemsSource = appearances.Select(choice => choice.Label).ToList(),
            SelectedIndex = Math.Max(0, Array.FindIndex(appearances, choice => choice.Stored == TaoClientPreferences.Theme)),
            HorizontalAlignment = HorizontalAlignment.Stretch };
        var catalog = TaoThemeCatalog.Bundled;
        var selectedThemeId = catalog.Find(TaoClientPreferences.ColourTheme).Id;
        var selectedDarkVariants = TaoThemePreferences.ParseDarkVariants(TaoClientPreferences.DarkVariantsJson);
        var themeHeader = new TextBlock { Text = TaoText.Get("appearance_theme"), FontSize = 14 };
        var themeGridHost = new StackPanel { Spacing = 8 };
        var darkVariantBox = new ComboBox
        {
            Header = TaoText.Get("appearance_dark_variant"),
            DisplayMemberPath = nameof(TaoThemeVariant.Name),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            Visibility = Visibility.Collapsed
        };
        var updatingVariantBox = false;
        // docs/client-ui.md §2.10 "Custom colours": the group between the appearance and the themes, which dim while it is on.
        TaoCustomColoursView? customColours = null;
        var customOnNote = new TextBlock { Text = TaoText.Get("custom_on_note"), FontSize = 12, Opacity = 0.72, TextWrapping = TextWrapping.Wrap };

        bool PreviewIsDark() => appearances[Math.Max(0, appearance.SelectedIndex)].Stored switch
        {
            "Dark" => true,
            "Light" => false,
            _ => ActualTheme == ElementTheme.Dark
        };

        void RefreshThemePicker()
        {
            var dark = PreviewIsDark();
            var activeTheme = catalog.Find(selectedThemeId);
            selectedDarkVariants.TryGetValue(activeTheme.Id, out var activeDarkId);
            var appTokens = TaoThemeTokens.Resolve(catalog, activeTheme.Id, dark, activeDarkId);

            themeGridHost.Children.Clear();
            var grid = new Grid { ColumnSpacing = 8, RowSpacing = 8 };
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var rows = (catalog.Themes.Count + 1) / 2;
            for (var r = 0; r < rows; r++) grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            for (var index = 0; index < catalog.Themes.Count; index++)
            {
                var theme = catalog.Themes[index];
                var chosen = theme.Id == activeTheme.Id && customColours is not { IsOn: true };
                selectedDarkVariants.TryGetValue(theme.Id, out var themeDarkId);
                var preview = TaoThemeTokens.Resolve(catalog, theme.Id, dark, themeDarkId);
                var card = BuildThemeCard(theme, preview, appTokens, chosen);
                card.Click += (_, _) =>
                {
                    selectedThemeId = theme.Id;
                    customColours?.TurnOff();
                    RefreshThemePicker();
                };
                Grid.SetRow(card, index / 2);
                Grid.SetColumn(card, index % 2);
                grid.Children.Add(card);
            }
            themeGridHost.Children.Add(grid);

            updatingVariantBox = true;
            try
            {
                if (activeTheme.Dark.Count > 1)
                {
                    darkVariantBox.ItemsSource = activeTheme.Dark;
                    darkVariantBox.SelectedItem = activeTheme.Variant(dark: true, activeDarkId);
                    darkVariantBox.Visibility = Visibility.Visible;
                }
                else
                {
                    darkVariantBox.ItemsSource = null;
                    darkVariantBox.Visibility = Visibility.Collapsed;
                }
            }
            finally { updatingVariantBox = false; }
            var customOn = customColours is { IsOn: true };
            customOnNote.Visibility = customOn ? Visibility.Visible : Visibility.Collapsed;
            themeGridHost.Opacity = customOn ? 0.55 : 1;
        }

        customColours = new TaoCustomColoursView(TaoCustomColours.Parse(TaoClientPreferences.CustomColoursJson), PreviewIsDark(),
            () => TaoCustomColours.From(catalog.Find(selectedThemeId), selectedDarkVariants.GetValueOrDefault(selectedThemeId)));
        customColours.Changed += RefreshThemePicker;
        appearance.SelectionChanged += (_, _) =>
        {
            customColours.ShowLook(PreviewIsDark());
            RefreshThemePicker();
        };
        darkVariantBox.SelectionChanged += (_, _) =>
        {
            if (updatingVariantBox || darkVariantBox.SelectedItem is not TaoThemeVariant chosenVariant) return;
            selectedDarkVariants[selectedThemeId] = chosenVariant.Id;
            customColours.TurnOff();
            RefreshThemePicker();
        };
        RefreshThemePicker();
        var themeFootnote = new TextBlock { Text = TaoText.Get("appearance_footnote"), FontSize = 12, Opacity = 0.72, TextWrapping = TextWrapping.Wrap };
        var themeSection = new StackPanel { Spacing = 8 };
        themeSection.Children.Add(customColours.View);
        themeSection.Children.Add(themeHeader);
        themeSection.Children.Add(customOnNote);
        themeSection.Children.Add(themeGridHost);
        themeSection.Children.Add(darkVariantBox);
        themeSection.Children.Add(themeFootnote);
        var microphones = await TaoAudioDevices.ListAsync(capture: true, TaoClientPreferences.Microphone);
        var speakers = await TaoAudioDevices.ListAsync(capture: false, TaoClientPreferences.Speaker);
        var microphone = new ComboBox { Header = TaoText.Get("settings_microphone"), ItemsSource = microphones, DisplayMemberPath = nameof(TaoAudioDevice.Name), SelectedItem = microphones.First(device => device.Id == TaoClientPreferences.Microphone), HorizontalAlignment = HorizontalAlignment.Stretch };
        var speaker = new ComboBox { Header = TaoText.Get("settings_speaker"), ItemsSource = speakers, DisplayMemberPath = nameof(TaoAudioDevice.Name), SelectedItem = speakers.First(device => device.Id == TaoClientPreferences.Speaker), HorizontalAlignment = HorizontalAlignment.Stretch };
        var microphonePrivacy = new Button { Content = TaoText.Get("settings_microphone_privacy") };
        microphonePrivacy.Click += async (_, _) =>
        {
            try { await Windows.System.Launcher.LaunchUriAsync(new Uri("ms-settings:privacy-microphone")); }
            catch (Exception failure) { ConnectionStatus.Text = failure.Message; }
        };
        var sound = new ToggleSwitch { Header = TaoText.Get("settings_sound"), IsOn = TaoClientPreferences.Sound };
        var notifications = new ToggleSwitch { Header = TaoText.Get("settings_notifications"), IsOn = TaoClientPreferences.Notifications };
        var media = new ToggleSwitch { Header = TaoText.Get("settings_media"), IsOn = TaoClientPreferences.AutoDownload };
        var keepInTray = new ToggleSwitch { Header = TaoText.Get("settings_tray"), IsOn = TaoClientPreferences.KeepInTray, IsEnabled = MainWindow.TrayError is null };
        var startup = new ToggleSwitch { Header = TaoText.Get("settings_startup"), IsOn = TaoClientPreferences.StartWithWindows };
        // docs/client.md "Account settings": these two belong to the account and go to all its devices.
        var linkPreviews = new ToggleSwitch { Header = TaoText.Get("settings_link_previews"), IsOn = _linkPreviewsOn, IsEnabled = _publicIdentity is not null };
        var youTubeInApp = new ToggleSwitch { Header = TaoText.Get("settings_youtube"), IsOn = _youTubeInApp, IsEnabled = _publicIdentity is not null };
        var previewsNote = new TextBlock { Text = TaoText.Get("settings_link_previews_note"), FontSize = 12, Opacity = 0.72, TextWrapping = TextWrapping.Wrap };
        var youTubeNote = new TextBlock { Text = TaoText.Get("settings_youtube_note"), FontSize = 12, Opacity = 0.72, TextWrapping = TextWrapping.Wrap };
        var links = new ToggleSwitch { Header = TaoText.Get("settings_links"), IsOn = TaoClientPreferences.HandleLinks };
        var cache = new Button { Content = TaoText.Get("settings_files") };
        var contactQr = new Button { Content = TaoText.Get("settings_qr") };
        var quit = new Button { Content = TaoText.Get("tray_quit") };
        var transfer = new Button { Content = TaoText.Get("settings_transfer") };
        var import = new Button { Content = TaoText.Get("account_add") + "…" };
        // docs/client-ui.md §4.22.17: the person's own name for this account, and leaving it.
        var localName = new TextBox { Header = TaoText.Get("account_local_name"), MaxLength = TaoAccountSpace.LocalNameLimit, Text = Host?.LocalNameOf(this) ?? "", PlaceholderText = _accountProfile?.Current.DisplayName ?? "",
            Visibility = _publicIdentity is null ? Visibility.Collapsed : Visibility.Visible };
        var accountsNote = new TextBlock { Text = TaoText.Get("accounts_footer"), FontSize = 12, Opacity = 0.72, TextWrapping = TextWrapping.Wrap };
        var signOut = new Button { Content = TaoText.Get("sign_out"), Visibility = _supportsSignOut ? Visibility.Visible : Visibility.Collapsed };
        // docs/client.md "Replies": Quick reply setting (auto / thread / chat), kept on this PC only.
        var quickReplyOptions = new[]
        {
            (Key: "auto", Label: TaoText.Get("reply_mode_auto")),
            (Key: "thread", Label: TaoText.Get("reply_mode_thread")),
            (Key: "chat", Label: TaoText.Get("reply_mode_chat")),
        };
        var quickReply = new ComboBox
        {
            Header = TaoText.Get("reply_mode_title"),
            ItemsSource = quickReplyOptions.Select(o => o.Label).ToList(),
            SelectedIndex = Math.Max(0, Array.FindIndex(quickReplyOptions, o => o.Key == TaoClientPreferences.QuickReply)),
            HorizontalAlignment = HorizontalAlignment.Stretch,
        };
        var delete = new Button { Content = TaoText.Get("delete_account_menu") };
        // docs/client-ui.md §4.22.6: Windows' Settings gains Devices and Blocked, each where the broker offers it.
        var devices = new Button { Content = TaoText.Get("devices_title") + "…", Visibility = _supportsDeviceWipe ? Visibility.Visible : Visibility.Collapsed };
        var blockedList = new Button { Content = TaoText.Get("blocked_list_title") + "…", Visibility = _supportsBlocks ? Visibility.Visible : Visibility.Collapsed };
        // docs/group-chats.md §6.4: Settings › Groups, for the server's admin.
        var groupsList = new Button { Content = TaoText.Get("group_settings") + "…", Visibility = _supportsGroups && _groupsManager ? Visibility.Visible : Visibility.Collapsed };
        var panel = new StackPanel { Spacing = 16, MinWidth = 340 };
        // docs/client.md "The server's address": shown, never edited — an invitation or a transfer sets it, public_url moves it.
        if (_identityStore.StoredServerUrl is { } storedServer)
            panel.Children.Add(new TextBlock { Text = TaoText.Get("server_line", TaoServerAddress.Host(storedServer)), IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(appearance); panel.Children.Add(themeSection); panel.Children.Add(quickReply); panel.Children.Add(microphone); panel.Children.Add(speaker); panel.Children.Add(microphonePrivacy);
        if (_calls is not null) panel.Children.Add(new TextBlock { Text = TaoText.Get("calls_windows_running"), FontSize = 12, Opacity = 0.72, TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(sound); panel.Children.Add(notifications); panel.Children.Add(media); panel.Children.Add(linkPreviews); panel.Children.Add(previewsNote); panel.Children.Add(youTubeInApp); panel.Children.Add(youTubeNote); panel.Children.Add(keepInTray); panel.Children.Add(startup); panel.Children.Add(links); panel.Children.Add(cache); panel.Children.Add(contactQr); panel.Children.Add(transfer); panel.Children.Add(localName); panel.Children.Add(import); panel.Children.Add(accountsNote); panel.Children.Add(devices); panel.Children.Add(blockedList); panel.Children.Add(groupsList); panel.Children.Add(signOut); panel.Children.Add(delete); panel.Children.Add(quit);
        panel.Children.Add(new TextBlock { Text = TaoText.Get("settings_tray_explain"), TextWrapping = TextWrapping.Wrap });
        var notificationStatus = new TextBlock { Text = TaoText.Get("settings_notification_status", TaoDesktopNotifications.Permission, TaoDesktopNotifications.LastDelivery), TextWrapping = TextWrapping.Wrap };
        panel.Children.Add(notificationStatus);
        if (TaoDesktopNotifications.Error is { } error) panel.Children.Add(new TextBlock { Text = TaoText.Get("settings_notification_error", error), TextWrapping = TextWrapping.Wrap });
        var notificationSettings = new Button { Content = TaoText.Get("settings_notification_open") };
        notificationSettings.Click += async (_, _) =>
        {
            try { await Windows.System.Launcher.LaunchUriAsync(new Uri("ms-settings:notifications")); }
            catch (Exception failure) { notificationStatus.Text = failure.Message; }
        };
        var retryNotifications = new Button { Content = TaoText.Get("settings_notification_retry") };
        retryNotifications.Click += (_, _) =>
        {
            TaoDesktopNotifications.Register(force: true);
            notificationStatus.Text = TaoText.Get("settings_notification_retried", TaoDesktopNotifications.Permission, TaoDesktopNotifications.Error ?? TaoDesktopNotifications.LastDelivery);
        };
        panel.Children.Add(notificationSettings); panel.Children.Add(retryNotifications);
        if (MainWindow.TrayError is { } trayError) panel.Children.Add(new TextBlock { Text = trayError, TextWrapping = TextWrapping.Wrap });
        if (App.PlatformRegistrationError is { } registrationError) panel.Children.Add(new TextBlock { Text = registrationError, TextWrapping = TextWrapping.Wrap });
        // docs/client.md "The new-version notice (Windows)": this build, and where it can ask, the check.
        panel.Children.Add(new TextBlock { Text = TaoText.Get("update_version", TaoAppVersion.Current.Display), IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap });
        var autoUpdate = new ToggleSwitch { Header = TaoText.Get("update_auto"), IsOn = TaoClientPreferences.CheckForUpdates };
        if (MainWindow.UpdateSource is not null && Host is { } updating)
        {
            var updateStatus = new TextBlock { VerticalAlignment = VerticalAlignment.Center };
            var checkUpdate = new Button { Content = TaoText.Get("update_check") };
            checkUpdate.Click += async (_, _) =>
            {
                checkUpdate.IsEnabled = false;
                updateStatus.Text = TaoText.Get("update_checking");
                var newer = await updating.CheckForUpdateAsync();
                updateStatus.Text = TaoText.Get(newer switch { true => "update_ready_title", false => "update_current", _ => "update_failed" });
                checkUpdate.IsEnabled = true;
            };
            var updateRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12 };
            updateRow.Children.Add(checkUpdate); updateRow.Children.Add(updateStatus);
            panel.Children.Add(autoUpdate); panel.Children.Add(updateRow);
            panel.Children.Add(new TextBlock { Text = TaoText.Get("update_footer"), FontSize = 12, Opacity = 0.72, TextWrapping = TextWrapping.Wrap });
        }
        AddAccountDetails(panel);
        var serverInfo = new Button { Content = TaoText.Get("server_info") + "…" };
        var activity = new Button { Content = TaoText.Get("activity_title") + "…" };
        var clearHistory = new Button { Content = TaoText.Get("clear_history_button") + "…" };
        if (_publicIdentity is not null)
        {
            panel.Children.Add(serverInfo); panel.Children.Add(activity); panel.Children.Add(clearHistory);
        }
        var openServerInfo = false;
        var openActivity = false;
        var openClearHistory = false;
        var openCache = false;
        var openContactQr = false;
        var quitApp = false;
        var openTransfer = false;
        var openImport = false;
        var deleteAccount = false;
        var leaveAccount = false;
        var openDevices = false;
        var openBlocked = false;
        var openGroups = false;
        var dialog = new ContentDialog { Title = TaoText.Get("settings_title"), Content = new ScrollViewer { Content = panel, MaxHeight = 480 }, PrimaryButtonText = TaoText.Get("common_save"), CloseButtonText = TaoText.Get("common_cancel"), XamlRoot = XamlRoot };
        cache.Click += (_, _) => { openCache = true; dialog.Hide(); };
        serverInfo.Click += (_, _) => { openServerInfo = true; dialog.Hide(); };
        activity.Click += (_, _) => { openActivity = true; dialog.Hide(); };
        clearHistory.Click += (_, _) => { openClearHistory = true; dialog.Hide(); };
        contactQr.Click += (_, _) => { openContactQr = true; dialog.Hide(); };
        quit.Click += (_, _) => { quitApp = true; dialog.Hide(); };
        transfer.Click += (_, _) => { openTransfer = true; dialog.Hide(); };
        import.Click += (_, _) => { openImport = true; dialog.Hide(); };
        delete.Click += (_, _) => { deleteAccount = true; dialog.Hide(); };
        signOut.Click += (_, _) => { leaveAccount = true; dialog.Hide(); };
        devices.Click += (_, _) => { openDevices = true; dialog.Hide(); };
        blockedList.Click += (_, _) => { openBlocked = true; dialog.Hide(); };
        groupsList.Click += (_, _) => { openGroups = true; dialog.Hide(); };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary)
        {
            TaoClientPreferences.Theme = appearances[Math.Max(0, appearance.SelectedIndex)].Stored;
            TaoClientPreferences.ColourTheme = selectedThemeId;
            TaoClientPreferences.DarkVariantsJson = TaoThemePreferences.SerializeDarkVariants(selectedDarkVariants);
            if (customColours.Value is { } custom) TaoClientPreferences.CustomColoursJson = custom.ToJson();
            if (quickReply.SelectedIndex >= 0 && quickReply.SelectedIndex < quickReplyOptions.Length)
                TaoClientPreferences.QuickReply = quickReplyOptions[quickReply.SelectedIndex].Key;
            TaoClientPreferences.Microphone = ((TaoAudioDevice)microphone.SelectedItem).Id;
            TaoClientPreferences.Speaker = ((TaoAudioDevice)speaker.SelectedItem).Id;
            Host?.UseCallDevices();
            if (_activeAudioPlayer?.MediaPlayer is { } active) await TaoAudioDevices.ApplySpeakerAsync(active);
            TaoClientPreferences.Sound = sound.IsOn;
            TaoClientPreferences.Notifications = notifications.IsOn;
            TaoClientPreferences.AutoDownload = media.IsOn;
            TaoClientPreferences.KeepInTray = keepInTray.IsOn;
            TaoClientPreferences.StartWithWindows = startup.IsOn;
            TaoClientPreferences.HandleLinks = links.IsOn;
            TaoClientPreferences.CheckForUpdates = autoUpdate.IsOn;
            TaoActivation.RegisterProtocol();
            TaoStartup.Configure();
            Host?.ApplyAppearance();
            if (Host is { } named && _publicIdentity is not null) named.SetLocalName(this, localName.Text);
            await ChangeAccountSettingsAsync((TaoAccountSettings.LinkPreviews, linkPreviews.IsOn), (TaoAccountSettings.YouTubeInApp, youTubeInApp.IsOn));
            if (_selectedContact is not null) await LoadMessagesAsync(_selectedContact);
            if (_selectedContact is not null && _selectedThreadRootMessageId is not null)
                await RefreshThreadAsync(_selectedContact, _selectedThreadRootMessageId);
        }
        if (openCache) FileCacheSettings_Click(sender, args);
        if (openServerInfo) await GuardAsync(ShowServerInfoAsync);
        if (openActivity) await ShowActivityAsync();
        if (openClearHistory) await GuardAsync(ClearLocalHistoryAsync);
        if (openTransfer) await ShowTransferQrAsync();
        if (openImport) Host?.AddAccountPage();
        if (leaveAccount) await SignOutAsync();
        if (deleteAccount) await ConfirmDeleteAccountAsync();
        if (openDevices) { EnsureServerClient(); await ShowDevicesAsync(); }
        if (openBlocked) await ShowBlockedListAsync();
        if (openGroups) await ShowGroupsSettingsAsync();
        if (openContactQr) await ShowContactQrAsync();
        if (quitApp && App.MainWindowInstance is MainWindow window) await window.QuitAsync();
    }

    /**
     * Settings › Transfer this account… (docs/client-ui.md §4.18): the QR and link carry the private keys and move
     * the account for ten minutes (docs/protocol.md "Account Transfer QR"). Ten minutes after it was made the QR is
     * hidden — checked every second against the wall clock, so a PC that slept does not show a dead one — and
     * Show New QR makes another. The device's owner confirms first (docs/client.md "Confirming the device's owner"), a
     * reissued account's QR carries its key chain, and the copied link is a secret on the clipboard (60 s, not
     * in the clipboard history or the cloud). No file of the QR is made.
     */
    private async Task ShowTransferQrAsync()
    {
        if (_identity is null || !await ConfirmOwnerAsync(TaoOwnerCheck.Action.Transfer)) return;
        // docs/client.md "Moving the account with a code": a broker with transfer-v2 gets only the keyless Baukode (decision 3.6-1).
        if (await TryShowTransferV2Async()) return;
        while (_identity is { } identity)
        {
            if (await OwnKeyChainForTransferAsync() is not { } keyChain)
            {
                ConnectionStatus.Text = TaoText.Get("transfer_key_chain_unknown");
                return;
            }
            if (!ReferenceEquals(identity, _identity)) return;
            var madeAt = DateTimeOffset.UtcNow;
            var link = TaoCore.TransferLink(identity, _identityStore.DeviceId, DeviceLabelBox.Text, _identityStore.ServerUrl, madeAt, keyChain);
            var content = new StackPanel { Spacing = 12 };
            content.Children.Add(new TextBlock { Text = TaoText.Get("transfer_warning"), TextWrapping = TextWrapping.Wrap });
            content.Children.Add(await CodeImageAsync(link, LargeCodeSize));
            content.Children.Add(new TextBox { Text = link, IsReadOnly = true, TextWrapping = TextWrapping.Wrap, MaxHeight = 90 });
            content.Children.Add(new TextBlock { Text = TaoAccountTransfer.LifetimeNote, TextWrapping = TextWrapping.Wrap, Opacity = 0.75 });
            var dialog = new ContentDialog { Title = TaoText.Get("transfer_title"), Content = content, PrimaryButtonText = TaoText.Get("common_copy_link"), CloseButtonText = TaoText.Get("common_close"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot };
            var hidden = false;
            var timer = DispatcherQueue.CreateTimer();
            timer.Interval = TimeSpan.FromSeconds(1);
            timer.Tick += (_, _) =>
            {
                if (hidden || !TaoAccountTransfer.IsHidden(madeAt, DateTimeOffset.UtcNow)) return;
                hidden = true;
                timer.Stop();
                link = string.Empty;
                dialog.Content = new TextBlock { Text = TaoAccountTransfer.Hidden, TextWrapping = TextWrapping.Wrap };
                dialog.PrimaryButtonText = TaoText.Get("transfer_new_qr");
            };
            timer.Start();
            ContentDialogResult result;
            try { result = await dialog.ShowAsync(); }
            finally { timer.Stop(); }
            if (result != ContentDialogResult.Primary) return;
            if (!hidden && !TaoAccountTransfer.IsHidden(madeAt, DateTimeOffset.UtcNow))
            {
                TaoSecretClipboard.Copy(link);
                return;
            }
        }
    }

    private static Button BuildThemeCard(TaoColourTheme theme, TaoThemeTokens preview, TaoThemeTokens appTokens, bool chosen)
    {
        var incoming = new Border
        {
            Height = 12,
            Width = 86,
            HorizontalAlignment = HorizontalAlignment.Left,
            CornerRadius = new CornerRadius(5),
            Background = new SolidColorBrush(ToColor(preview.MessageFill)),
            BorderBrush = new SolidColorBrush(ToColor(preview.IncomingStroke)),
            BorderThickness = new Thickness(0.5),
            Padding = new Thickness(4, 0, 4, 0),
            Child = new Border { Height = 3, Width = 54, HorizontalAlignment = HorizontalAlignment.Left, CornerRadius = new CornerRadius(1.5), Background = new SolidColorBrush(ToColor(preview.IncomingText)) }
        };
        var outgoing = new Border
        {
            Height = 12,
            Width = 74,
            HorizontalAlignment = HorizontalAlignment.Right,
            CornerRadius = new CornerRadius(5),
            Background = new SolidColorBrush(ToColor(preview.OutgoingBubble)),
            Padding = new Thickness(4, 0, 4, 0),
            Child = new Border { Height = 3, Width = 44, HorizontalAlignment = HorizontalAlignment.Left, CornerRadius = new CornerRadius(1.5), Background = new SolidColorBrush(ToColor(preview.OutgoingText)) }
        };
        var hues = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4, Margin = new Thickness(0, 2, 0, 0) };
        hues.Children.Add(new Border { Width = 10, Height = 10, CornerRadius = new CornerRadius(5), Background = new SolidColorBrush(ToColor(preview.AccentFill)) });
        foreach (var hue in new[] { preview.Danger, preview.Warning, preview.Success })
        {
            hues.Children.Add(new Border { Width = 7, Height = 7, CornerRadius = new CornerRadius(3.5), Background = new SolidColorBrush(ToColor(hue)) });
        }
        var previewStack = new StackPanel { Spacing = 4 };
        previewStack.Children.Add(incoming);
        previewStack.Children.Add(outgoing);
        previewStack.Children.Add(hues);

        var swatch = new Border
        {
            CornerRadius = new CornerRadius(6),
            Background = new SolidColorBrush(ToColor(preview.ChatBackground)),
            BorderBrush = new SolidColorBrush(ToColor(chosen ? appTokens.AccentText : preview.Border)),
            BorderThickness = new Thickness(chosen ? 2 : 1),
            Padding = new Thickness(7, 6, 7, 6),
            Child = previewStack
        };

        var label = new TextBlock
        {
            Text = chosen ? $"{theme.Name} ✓" : theme.Name,
            FontSize = 12,
            FontWeight = chosen ? FontWeights.SemiBold : FontWeights.Normal,
            TextTrimming = TextTrimming.CharacterEllipsis
        };

        var content = new StackPanel { Spacing = 4 };
        content.Children.Add(swatch);
        content.Children.Add(label);

        return new Button
        {
            Content = content,
            Padding = new Thickness(4),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            BorderThickness = new Thickness(0)
        };
    }
}
