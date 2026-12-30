using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

public sealed partial class MainPage
{
    private sealed record ContactRequest(AccountProfile Profile)
    {
        public string Name => $"{Profile.DisplayName ?? Profile.AccountId}\n{Profile.AccountId}";
    }
    /** One person a contact link would add: "Ann (7Hq2Lm...Zk9P)" — the bundle's name with a short id. */
    private sealed record ContactBundleChoice(AccountProfile Profile)
    {
        public string Name => $"{Profile.DisplayName} ({TaoWe.Short(Profile.AccountId)})";
        public override string ToString() => Name;
    }
    private List<ContactRequest> _contactRequests = [];
    private DateTimeOffset _lastRequestRefresh;

    private void CheckContactKeys(AccountProfile profile)
    {
        if (TaoKeyPinning.Check(profile.AccountId, profile.SigningPublicKey, profile.EncryptionPublicKey, profile.KeyBundle, Facts)
            is TaoKeyPinning.Verdict.KeyNamesAnotherAccount or TaoKeyPinning.Verdict.BundleInvalid or TaoKeyPinning.Verdict.Conflict)
            throw new InvalidDataException(TaoText.Get("requests_bad_keys", profile.AccountId));
    }

    private async Task<TaoContact> StoreDiscoveredContactAsync(AccountProfile profile)
    {
        CheckContactKeys(profile);
        if (!(await _localStore.GetContactsAsync()).Any(contact => contact.AccountId == profile.AccountId)
            && _wePins.TryGetValue(profile.AccountId, out var pin))
        {
            // A member first met in We is not a new TOFU when later added as a direct contact.
            await _localStore.ReplaceRosterAsync([pin], []);
            if (pin.KeysVerifiedAt is not null) await _localStore.SetKeysVerifiedAsync(pin.AccountId, true);
            if (pin.PendingKeys is { } pending)
                await _localStore.ReplaceRosterAsync([pin with { EncryptionPublicKey = pending.EncryptionPublicKey, SigningPublicKey = pending.SigningPublicKey ?? pin.SigningPublicKey, KeyBundle = pending.KeyBundle }], []);
        }
        await _localStore.ReplaceRosterAsync([new TaoContact(profile.AccountId, profile.DisplayName ?? profile.AccountId,
            profile.EncryptionPublicKey, profile.SigningPublicKey, profile.Kind ?? "person", KeyBundle: profile.KeyBundle,
            Trust: TaoServerTrust.Normalize(profile.Trust), Technical: profile.Technical == true,
            NotificationSound: TaoNotificationSounds.Parse(profile.NotificationSound))], []);
        return (await _localStore.GetContactsAsync()).First(contact => contact.AccountId == profile.AccountId);
    }

    private async Task RefreshContactRequestsAsync(bool force = false)
    {
        if (_identity is null || _publicIdentity is null || (!force && (!InFront || DateTimeOffset.UtcNow - _lastRequestRefresh < TimeSpan.FromMinutes(5)))) return;
        _lastRequestRefresh = DateTimeOffset.UtcNow;
        var identity = _identity;
        try
        {
            EnsureServerClient();
            var response = await _server!.GetPendingSubscriptionsAsync();
            var contacts = (await _localStore.GetContactsAsync()).ToDictionary(contact => contact.AccountId);
            var requests = new List<ContactRequest>();
            foreach (var request in response.Requests.DistinctBy(request => request.AccountId).Take(500))
            {
                if (!ReferenceEquals(identity, _identity)) return;
                if (contacts.ContainsKey(request.AccountId))
                {
                    await _server.RequestSubscriptionAsync(request.AccountId); // The person chose this contact already.
                    continue;
                }
                try
                {
                    var profile = await _server.GetAccountAsync(request.AccountId);
                    CheckContactKeys(profile);
                    requests.Add(new(profile));
                }
                catch (Exception) { /* An unavailable/invalid account is omitted until a later refresh. */ }
            }
            if (!ReferenceEquals(identity, _identity)) return;
            _contactRequests = requests;
            ContactRequestsButton.Content = requests.Count > 0 ? TaoText.Get("requests_count", requests.Count) : TaoText.Get("requests");
        }
        catch (Exception) { /* Failed refreshes retain the last list and never interrupt chat. */ }
    }

    private async Task AddAccountContactAsync(AccountProfile profile, string? bundleCode = null, bool synchronize = true)
    {
        CheckContactKeys(profile);
        var identity = _identity;
        var accepted = false;
        await _accountGate.WaitAsync();
        try
        {
            if (identity is null || !ReferenceEquals(identity, _identity)) throw new InvalidOperationException(TaoText.Get("requests_account_changed"));
            EnsureServerClient();
            try { accepted = await _server!.RequestSubscriptionAsync(profile.AccountId, bundleCode); }
            catch (HttpRequestException error) when (TaoBrokerError.Of(error) == "blocked")
            {
                // docs/client.md "Being blocked": a refused contact request says blocked_by_peer.
                throw new TaoBlockedByPeerException(TaoText.Get("blocked_by_peer", profile.DisplayName ?? profile.AccountId));
            }
            await _server.AddRosterContactAsync(profile.AccountId); // Don't overwrite a bot's kind.
            await StoreDiscoveredContactAsync(profile);
            await ApplyRosterAvatarsAsync([(profile.AccountId, profile.Avatar, profile.AvatarVideo)]);
            await LoadCachedDataAsync();
            if (accepted && _contacts.FirstOrDefault(contact => contact.AccountId == profile.AccountId) is { PendingKeys: null } added)
                await SendOwnIAMToContactAsync(added);
            _contactRequests.RemoveAll(request => request.Profile.AccountId == profile.AccountId);
            ContactRequestsButton.Content = _contactRequests.Count > 0 ? TaoText.Get("requests_count", _contactRequests.Count) : TaoText.Get("requests");
        }
        finally { _accountGate.Release(); }
        if (synchronize) await SynchronizeAsync();
        if (!ReferenceEquals(identity, _identity)) return;
        ConnectionStatus.Text = accepted ? TaoText.Get("contact_added_name", profile.DisplayName ?? profile.AccountId) : TaoText.Get("contact_added_waiting");
    }

    private async void ContactRequests_Click(object sender, RoutedEventArgs args)
    {
        try
        {
            await RefreshContactRequestsAsync(force: true);
            var list = new ListView { ItemsSource = _contactRequests, DisplayMemberPath = nameof(ContactRequest.Name), SelectionMode = ListViewSelectionMode.Single, MaxHeight = 360, MinWidth = 320 };
            var content = new StackPanel { Spacing = 12 };
            content.Children.Add(new TextBlock { Text = _contactRequests.Count == 0 ? TaoText.Get("requests_none") : TaoText.Get("requests_explain"), TextWrapping = TextWrapping.Wrap });
            content.Children.Add(list);
            var dialog = new ContentDialog { Title = TaoText.Get("requests_title"), Content = content, PrimaryButtonText = TaoText.Get("requests_accept"), SecondaryButtonText = TaoText.Get("requests_decline"), CloseButtonText = TaoText.Get("common_close"),
                IsPrimaryButtonEnabled = false, IsSecondaryButtonEnabled = false, DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot };
            // docs/client-ui.md §4.22.4: Block beside Accept and Decline (it declines too), and Report in the request's menu.
            string? safetyAction = null;
            var block = new Button { Content = TaoText.Get("block_button"), IsEnabled = false };
            var more = new DropDownButton { Content = "…", IsEnabled = false };
            var moreMenu = new MenuFlyout();
            var report = new MenuFlyoutItem();
            report.Click += (_, _) => { safetyAction = "report"; dialog.Hide(); };
            moreMenu.Items.Add(report);
            more.Flyout = moreMenu;
            block.Click += (_, _) => { safetyAction = "block"; dialog.Hide(); };
            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            if (_supportsBlocks) actions.Children.Add(block);
            if (_supportsReports) actions.Children.Add(more);
            if (actions.Children.Count > 0) content.Children.Add(actions);
            list.SelectionChanged += (_, _) =>
            {
                dialog.IsPrimaryButtonEnabled = dialog.IsSecondaryButtonEnabled = block.IsEnabled = more.IsEnabled = list.SelectedItem is ContactRequest;
                if (list.SelectedItem is ContactRequest chosen) report.Text = TaoText.Get("report_contact", chosen.Profile.DisplayName ?? chosen.Profile.AccountId);
            };
            var result = await dialog.ShowAsync();
            if (list.SelectedItem is not ContactRequest selected) return;
            if (safetyAction == "block")
            {
                if (await ConfirmBlockAsync(selected.Profile.AccountId, declineRequest: true)) await RefreshContactRequestsAsync(force: true);
                return;
            }
            if (safetyAction == "report")
            {
                _fetchedDisplayNames.TryAdd(selected.Profile.AccountId, selected.Profile.DisplayName ?? selected.Profile.AccountId);
                await ShowReportAsync(selected.Profile.AccountId, chatId: null);
                return;
            }
            if (result == ContentDialogResult.Primary)
            {
                await AddAccountContactAsync(selected.Profile);
                if (_contacts.FirstOrDefault(contact => contact.AccountId == selected.Profile.AccountId) is { } added) await SelectContactAsync(added);
            }
            else if (result == ContentDialogResult.Secondary)
            {
                EnsureServerClient(); await _server!.RevokeSubscriptionAsync(selected.Profile.AccountId);
                _contactRequests.Remove(selected);
                await RefreshContactRequestsAsync(force: true);
            }
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("requests_failed", Describe(error, null)); }
    }

    private async Task ImportContactBundleAsync(string code)
    {
        EnsureServerClient();
        var identity = _identity;
        var bundle = await _server!.GetContactBundleAsync(code);
        if (!ReferenceEquals(identity, _identity)) return;
        if (bundle.Code != code || bundle.Contacts.Count is < 1 or > 500) throw new InvalidDataException(TaoText.Get("contact_bundle_invalid"));
        var contacts = bundle.Contacts.Where(contact => contact.AccountId != _publicIdentity?.AccountId).DistinctBy(contact => contact.AccountId).ToList();
        foreach (var contact in contacts) CheckContactKeys(contact);
        if (contacts.Count == 0) { ConnectionStatus.Text = TaoText.Get("contact_bundle_own"); return; }
        // Nobody is added before Add, and each person is named with a short id, since a name
        // (and the bundle's title) is the bundle's word.
        var choices = contacts.Select(contact => new ContactBundleChoice(
            contact with { DisplayName = string.IsNullOrWhiteSpace(contact.DisplayName) ? contact.AccountId : contact.DisplayName })).ToList();
        var picker = new ListView { ItemsSource = choices, DisplayMemberPath = nameof(ContactBundleChoice.Name), SelectionMode = ListViewSelectionMode.Multiple, MaxHeight = 360, MinWidth = 320 };
        foreach (var contact in choices) picker.SelectedItems.Add(contact);
        var question = new StackPanel { Spacing = 8 };
        if (!string.IsNullOrWhiteSpace(bundle.Title)) question.Children.Add(new TextBlock { Text = bundle.Title, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap });
        question.Children.Add(new TextBlock { Text = TaoText.Get("contact_bundle_question_message", string.Join(", ", choices)), TextWrapping = TextWrapping.Wrap, MaxWidth = 460 });
        question.Children.Add(picker);
        var dialog = new ContentDialog { Title = TaoText.Get("contact_bundle_question_title"), Content = question,
            PrimaryButtonText = TaoText.Count("contacts_add", contacts.Count), CloseButtonText = TaoText.Get("common_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot };
        picker.SelectionChanged += (_, _) =>
        {
            dialog.IsPrimaryButtonEnabled = picker.SelectedItems.Count > 0;
            dialog.PrimaryButtonText = TaoText.Count("contacts_add", picker.SelectedItems.Count);
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary || !ReferenceEquals(identity, _identity)) return;
        var selected = picker.SelectedItems.Cast<ContactBundleChoice>().Select(choice => choice.Profile).ToList();
        foreach (var contact in selected) await AddAccountContactAsync(contact, code, synchronize: false);
        await SynchronizeAsync();
        if (_contacts.FirstOrDefault(contact => contact.AccountId == selected[0].AccountId) is { } first) await SelectContactAsync(first);
    }
}
