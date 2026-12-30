using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace TaoWindows;

/**
 * What the Mac has in Settings › Account and Advanced, in Contact Info and in its Chat menu, and Windows did not:
 * this account's ids and key fingerprint, Server Info, Clear Local History, the switch of a bot's other apps, the list of
 * pins, a message's link, and the keys of the chat window (docs/client-ui.md §4.14–§4.17, §5.3).
 */
public sealed partial class MainPage
{
    // ---- Settings ----

    private static TextBox DetailRow(string header, string value, bool code = false)
    {
        var row = new TextBox { Header = header, Text = value, IsReadOnly = true, TextWrapping = TextWrapping.Wrap, AcceptsReturn = value.Contains('\n') };
        if (code) row.FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas");
        return row;
    }

    private void AddAccountDetails(StackPanel panel)
    {
        if (_publicIdentity is not { } own) return;
        panel.Children.Add(DetailRow(TaoText.Get("account_id"), own.AccountId));
        panel.Children.Add(DetailRow(TaoText.Get("device_id"), _identityStore.DeviceId));
        if (TaoKeyFingerprint.Of(own.EncryptionPublicKey) is { } fingerprint) panel.Children.Add(DetailRow(TaoText.Get("your_key_fingerprint"), fingerprint, code: true));
    }

    private async Task ShowServerInfoAsync()
    {
        if (_identity is null) return;
        EnsureServerClient();
        var panel = new StackPanel { Spacing = 6, MinWidth = 360 };
        async Task LoadAsync()
        {
            panel.Children.Clear();
            panel.Children.Add(new ProgressRing { IsActive = true, HorizontalAlignment = HorizontalAlignment.Center });
            TaoServerDetails? details = null;
            var failure = "";
            try { details = _server is { } server ? await server.GetServerDetailsAsync() : null; }
            catch (Exception error) { failure = error.Message; }
            panel.Children.Clear();
            ServerInfoRow(panel, "server_url", _identityStore.StoredServerUrl ?? "");
            if (details is null) { panel.Children.Add(new TextBlock { Text = failure, TextWrapping = TextWrapping.Wrap }); return; }
            ServerInfoRow(panel, "server_name", details.Name);
            ServerInfoRow(panel, "server_version", details.Version);
            ServerInfoRow(panel, "server_protocol", details.Protocol);
            if (details.ServerTime is { } time) ServerInfoRow(panel, "server_time", DateTimeOffset.FromUnixTimeMilliseconds(TaoTimestamp.Milliseconds(time)).LocalDateTime.ToString("G"));
            ServerInfoCounts(panel, "server_accounts_devices", TaoServerDetails.AccountCounts, details);
            ServerInfoCounts(panel, "server_broker", TaoServerDetails.BrokerCounts, details);
        }
        var dialog = new ContentDialog
        {
            Title = TaoText.Get("server_info"), Content = new ScrollViewer { Content = panel, MaxHeight = 480 },
            PrimaryButtonText = TaoText.Get("server_refresh"), CloseButtonText = TaoText.Get("common_close"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot,
        };
        dialog.PrimaryButtonClick += async (_, click) =>
        {
            click.Cancel = true; // The window stays; only its rows are read again.
            dialog.IsPrimaryButtonEnabled = false;
            await LoadAsync();
            dialog.IsPrimaryButtonEnabled = true;
        };
        var loading = LoadAsync();
        await dialog.ShowAsync();
        await loading;
    }

    private static void ServerInfoCounts(StackPanel panel, string title, string[] names, TaoServerDetails details)
    {
        panel.Children.Add(new TextBlock { Text = TaoText.Get(title), FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 10, 0, 0) });
        foreach (var name in names) ServerInfoRow(panel, "stat_" + name, details.Counts[name]?.ToString("N0") ?? "—");
    }

    private static void ServerInfoRow(StackPanel panel, string title, string value)
    {
        var row = new Grid { ColumnSpacing = 16 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.Children.Add(new TextBlock { Text = TaoText.Get(title), Opacity = 0.72 });
        var text = new TextBlock { Text = value, IsTextSelectionEnabled = true };
        Grid.SetColumn(text, 1);
        row.Children.Add(text);
        panel.Children.Add(row);
    }

    private async Task ClearLocalHistoryAsync()
    {
        if (_identity is not { } identity || _localStore is not { } store) return;
        var kept = await Task.Run(() => store.CountMessagesAsync());
        var dialog = new ContentDialog
        {
            Title = TaoText.Get("clear_history_title"),
            Content = new TextBlock { Text = TaoText.Count("clear_history_count", kept) + "\n\n" + TaoText.Get("clear_history_body"), TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = TaoText.Get("clear_history_button"), CloseButtonText = TaoText.Get("common_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot,
        };
        dialog.Resources["AccentButtonBackground"] = Application.Current.Resources["SystemFillColorCriticalBrush"];
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        await _accountGate.WaitAsync();
        try
        {
            if (!ReferenceEquals(identity, _identity) || !ReferenceEquals(store, _localStore)) return;
            StopActiveAudio(); CloseThread();
            await Task.Run(() => store.ClearHistoryAsync());
            await LoadCachedDataAsync();
            if (_selectedContact is { } open) await LoadMessagesAsync(open);
            ConnectionStatus.Text = TaoText.Get("clear_history_done");
        }
        finally { _accountGate.Release(); }
    }

    // ---- Contact Info ----

    private static void AddFingerprint(StackPanel content, TaoContactViewModel contact)
    {
        if (TaoKeyFingerprint.Of(contact.EncryptionPublicKey) is not { } fingerprint) return;
        content.Children.Add(DetailRow(TaoText.Get("key_fingerprint"), fingerprint, code: true));
        content.Children.Add(new TextBlock { Text = TaoText.Get("fingerprint_compare", contact.DisplayName), FontSize = 12, Opacity = 0.72, TextWrapping = TextWrapping.Wrap });
    }

    /**
     * docs/client.md "Delegated Self-Sync": on only when the broker lists the grant and the account's own record has it; a
     * recorded grant the broker no longer lists was revoked, and the record says so too.
     */
    private void AddOtherApps(StackPanel content, TaoContactViewModel contact)
    {
        if (contact.Kind != "bot" || _identity is not { } identity) return;
        var toggle = new ToggleSwitch { Header = TaoText.Get("other_apps_switch"), IsEnabled = false, IsOn = _selfSyncDelegates?.Contains(contact.AccountId) == true };
        var status = new TextBlock { TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
        content.Children.Add(toggle);
        content.Children.Add(new TextBlock { Text = TaoText.Get("other_apps_footnote", contact.DisplayName), FontSize = 12, Opacity = 0.72, TextWrapping = TextWrapping.Wrap });
        content.Children.Add(status);
        var showing = false; // Set here, not by the person.
        void Show(bool on) { showing = true; toggle.IsOn = on; showing = false; }
        void Failed(Exception error) { status.Text = TaoText.Get("other_apps_failed", error.Message); status.Visibility = Visibility.Visible; }
        var key = TaoAccountSettings.DelegatePrefix + contact.AccountId;
        async Task ReadAsync()
        {
            try
            {
                EnsureServerClient();
                var listed = (await _server!.GetDelegationsAsync()).Contains(contact.AccountId);
                if (!ReferenceEquals(identity, _identity)) return;
                var recorded = (await SelfSyncDelegatesAsync()).Contains(contact.AccountId);
                if (!listed && recorded) await ChangeAccountSettingsAsync((key, false));
                Show(listed && recorded);
                toggle.IsEnabled = true;
            }
            catch (Exception error) { Failed(error); }
        }
        toggle.Toggled += async (_, _) =>
        {
            if (showing || !ReferenceEquals(identity, _identity) || _server is not { } server) return;
            var on = toggle.IsOn;
            toggle.IsEnabled = false;
            status.Visibility = Visibility.Collapsed;
            try
            {
                await server.SetDelegationAsync(contact.AccountId, on);
                if (ReferenceEquals(identity, _identity)) await ChangeAccountSettingsAsync((key, on));
            }
            catch (Exception error) { Show(!on); Failed(error); }
            toggle.IsEnabled = true;
        };
        _ = ReadAsync();
    }

    /** The chat's pins, newest first; a click goes to the message. */
    private async Task AddPinsAsync(StackPanel content, TaoContactViewModel contact, Action<PinnedMessage> open)
    {
        if (!_pinsByContact.TryGetValue(contact.AccountId, out var pins) || pins.Count == 0) return;
        content.Children.Add(new TextBlock { Text = TaoText.Get("pinned_messages", pins.Count), FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        foreach (var pin in pins.OrderByDescending(pin => pin.PinnedAt))
        {
            TaoStoredMessage? message = null;
            foreach (var id in new[] { pin.MessageRef.ClientMessageId, pin.MessageRef.TransportMessageId })
                if (message is null && !string.IsNullOrWhiteSpace(id)) message = await _localStore.GetMessageAsync(contact.AccountId, id);
            var button = new Button
            {
                HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left,
                Content = new TextBlock
                {
                    Text = string.IsNullOrWhiteSpace(message?.Text)
                        ? DateTimeOffset.FromUnixTimeMilliseconds(TaoTimestamp.Milliseconds(pin.PinnedAt)).LocalDateTime.ToString("g") : TaoInlineBotParser.Parse(message.Text).Text,
                    MaxLines = 2, TextTrimming = TextTrimming.CharacterEllipsis, TextWrapping = TextWrapping.Wrap,
                },
            };
            button.Click += (_, _) => open(pin);
            content.Children.Add(button);
        }
    }

    private async Task GoToPinAsync(TaoContactViewModel contact, PinnedMessage pin)
    {
        if (_selectedContact?.AccountId != contact.AccountId) await SelectContactAsync(contact);
        TaoMessageViewModel? message = null;
        foreach (var id in new[] { pin.MessageRef.ClientMessageId, pin.MessageRef.TransportMessageId })
            if (message is null && !string.IsNullOrWhiteSpace(id)) message = await ReachMessageAsync(contact, id);
        if (message is null) ConnectionStatus.Text = TaoText.Get("pinned_not_loaded");
        else JumpTo(MessagesList, message);
    }

    // ---- a message's link ----

    /** Copy Link, Open in Browser and, for YouTube with the player on, Watch in TaoS; in every chat. */
    private IEnumerable<MenuFlyoutItem> LinkMenuItems(TaoMessageViewModel message)
    {
        if (string.IsNullOrWhiteSpace(message.Text) || TaoLinkCandidate.First(message.Text) is not { } url) yield break;
        yield return new MenuFlyoutItem { Text = TaoText.Get("link_copy"), Icon = new SymbolIcon(Symbol.Link), Tag = new TaoMessageAction("link-copy", message.ContactId, message.MessageId, null) };
        yield return new MenuFlyoutItem { Text = TaoText.Get("link_open_browser"), Icon = new SymbolIcon(Symbol.Globe), Tag = new TaoMessageAction("link-open", message.ContactId, message.MessageId, null) };
        if (_youTubeInApp && TaoYouTubeLink.Parse(url) is not null)
            yield return new MenuFlyoutItem { Text = TaoText.Get("youtube_watch"), Icon = new SymbolIcon(Symbol.Play), Tag = new TaoMessageAction("link-watch", message.ContactId, message.MessageId, null) };
    }

    private async Task RunLinkActionAsync(string kind, string text)
    {
        if (TaoLinkCandidate.First(text) is not { } url) return;
        if (kind == "link-copy") { CopyText(url); return; }
        if (kind == "link-watch" && await TryPlayYouTubeAsync(url)) return;
        await Windows.System.Launcher.LaunchUriAsync(new Uri(url));
    }

    // ---- who reacted ----

    /** A right click on a reaction chip: who put it, and the person's own change. */
    private void ReactionChip_RightTapped(object sender, RightTappedRoutedEventArgs args)
    {
        if (sender is not FrameworkElement { DataContext: TaoReactionViewModel reaction } chip) return;
        args.Handled = true;
        var menu = new MenuFlyout();
        foreach (var account in reaction.Reactors)
            menu.Items.Add(new MenuFlyoutItem { Text = account == _publicIdentity?.AccountId ? TaoText.Get("group_you") : NameOf(account), IsEnabled = false });
        menu.Items.Add(new MenuFlyoutSeparator());
        var change = new MenuFlyoutItem { Text = reaction.IsMine ? TaoText.Get("reaction_remove_mine") : TaoText.Get("reaction_add", reaction.Emoji) };
        change.Click += async (_, _) => await GuardAsync(() => ToggleReactionAsync(reaction.ContactId, reaction.MessageId, reaction.Emoji, reaction.IsMine));
        menu.Items.Add(change);
        menu.ShowAt(chip);
    }

    // ---- what a chat shares ----

    /** Contact Info › Media, Files and Voice: every attachment this PC knows of in the chat, newest first; a click goes to its message. */
    private async Task ShowSharedFilesAsync(TaoContactViewModel contact)
    {
        var store = _localStore;
        var shared = await Task.Run(() => store.GetSharedFilesAsync(contact.AccountId));
        TaoSharedFile? chosen = null;
        ContentDialog? dialog = null;
        var rows = new StackPanel { Spacing = 4, MinWidth = 360 };
        void Fill(TaoSharedKind kind)
        {
            rows.Children.Clear();
            foreach (var file in shared.Where(file => file.Kind == kind).Take(500))
            {
                var row = new Button { HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left };
                var words = new StackPanel();
                words.Children.Add(new TextBlock { Text = file.Name, TextTrimming = TextTrimming.CharacterEllipsis });
                words.Children.Add(new TextBlock { Text = DateTimeOffset.FromUnixTimeMilliseconds(TaoTimestamp.Milliseconds(file.SentAt)).LocalDateTime.ToString("g"), FontSize = 12, Opacity = 0.72 });
                row.Content = words;
                row.Click += (_, _) => { chosen = file; dialog?.Hide(); };
                rows.Children.Add(row);
            }
            if (rows.Children.Count == 0) rows.Children.Add(new TextBlock { Text = TaoText.Get("shared_none"), Opacity = 0.72 });
        }
        TaoSharedKind[] kinds = [TaoSharedKind.Media, TaoSharedKind.File, TaoSharedKind.Voice];
        var choice = new ComboBox { ItemsSource = new[] { TaoText.Get("shared_media"), TaoText.Get("shared_files"), TaoText.Get("shared_voice") }, SelectedIndex = 0 };
        choice.SelectionChanged += (_, _) => Fill(kinds[Math.Max(0, choice.SelectedIndex)]);
        Fill(TaoSharedKind.Media);
        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(choice);
        panel.Children.Add(rows);
        dialog = new ContentDialog { Title = TaoText.Get("shared_title"), Content = new ScrollViewer { Content = panel, MaxHeight = 480 }, CloseButtonText = TaoText.Get("common_close"), XamlRoot = XamlRoot };
        await dialog.ShowAsync();
        if (chosen is null) return;
        if (_selectedContact?.AccountId != contact.AccountId) await SelectContactAsync(contact);
        // A file of a thread is shown at the message the thread hangs on.
        if (await ReachMessageAsync(contact, chosen.ThreadRootId ?? chosen.MessageId) is { } message) JumpTo(MessagesList, message);
        else ConnectionStatus.Text = TaoText.Get("pinned_not_loaded");
    }

    // ---- the activity log ----

    private const int ActivityLimit = 200;
    private readonly List<(DateTime At, string Text)> _activity = [];

    /** Settings › Connection & Activity…: what the status line said since the launch, in memory only. */
    private void KeepActivity() => ConnectionStatus.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) => LogActivity(ConnectionStatus.Text));

    private void LogActivity(string text)
    {
        if (string.IsNullOrWhiteSpace(text) || (_activity.Count > 0 && _activity[^1].Text == text)) return;
        _activity.Add((DateTime.Now, text));
        if (_activity.Count > ActivityLimit) _activity.RemoveAt(0);
    }

    private async Task ShowActivityAsync()
    {
        var log = string.Join("\n", _activity.AsEnumerable().Reverse().Select(entry => entry.At.ToString("T") + "  " + entry.Text));
        await new ContentDialog
        {
            Title = TaoText.Get("activity_title"),
            Content = new ScrollViewer { MaxHeight = 480, Content = new TextBlock { Text = log.Length == 0 ? TaoText.Get("activity_none") : log, IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap } },
            CloseButtonText = TaoText.Get("common_close"), XamlRoot = XamlRoot,
        }.ShowAsync();
    }

    // ---- days ----

    /** The day over the first message of each day in the open chat; a system line starts none. */
    private void ShowDays()
    {
        DateTime? shown = null;
        var today = DateTime.Today;
        foreach (var message in Messages)
        {
            var day = message.IsSystem ? shown : message.Day;
            message.SetDayLabel(day is { } date && day != shown ? TaoDayLabel.Of(date, today, System.Globalization.CultureInfo.CurrentCulture) : null);
            shown = day;
        }
    }

    // ---- keys ----

    /** Ctrl+J, Ctrl+K, Ctrl+L and Ctrl+; of the chat window; a dialog and the start screens have none of them. */
    private void ChatKey_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (!IsShown || CoversAccount || WorkspacePanel.Visibility != Visibility.Visible || YouTubeOverlay.Visibility == Visibility.Visible) return;
        args.Handled = true;
        switch (sender.Key)
        {
            case Windows.System.VirtualKey.J:
                ContactsList.Focus(FocusState.Keyboard);
                break;
            case Windows.System.VirtualKey.K:
                ChatFilterBox.Focus(FocusState.Keyboard);
                ChatFilterBox.SelectAll();
                break;
            case Windows.System.VirtualKey.L:
                if (ComposerBox.IsEnabled) ComposerBox.Focus(FocusState.Keyboard);
                break;
            default: // Ctrl+; — the open thread's field.
                if (_selectedThreadRootMessageId is not null) ThreadComposerBox.Focus(FocusState.Keyboard);
                break;
        }
    }
}
