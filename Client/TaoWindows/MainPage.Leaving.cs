using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/**
 * docs/client.md "Account spaces", "Signing out": the ways an account leaves this PC that are not an order — its sign-out,
 * and the removal of a space whose keys do not open. Each erases its own space only.
 */
public sealed partial class MainPage
{
    private bool _supportsSignOut;

    /** What the switcher and the questions call this account. */
    internal string SpaceTitle => Host?.TitleOf(this) ?? (_publicIdentity is null ? "" : string.IsNullOrWhiteSpace(ProfileDisplayName) ? TaoWe.Short(_publicIdentity.AccountId) : ProfileDisplayName);

    /** This account in the registry as it is now; without a registry that opens the account goes on as it did before there was one. */
    private void RecordSpace()
    {
        if (_retired || _publicIdentity is not { } own || _identityStore.StoredServerUrl is not { } server) return;
        var name = string.IsNullOrWhiteSpace(_accountProfile?.Current.DisplayName) ? null : _accountProfile.Current.DisplayName;
        _space.Registry.Update(registry => registry.Recording(Slot, server, own.AccountId, _identityStore.DeviceId, name), create: true);
        Host?.DidRecord(this);
    }

    /** Everything of the account that is in memory or on the screen; its files and keys are the caller's. Behind the account and outbox gates. */
    private async Task CloseAccountHereAsync()
    {
        EndCallForAccount(); // The camera and the microphone first.
        _inboxTimer?.Stop(); _inboxTimer = null; // The next account starts its own timer.
        StopLiveConnection(); SuspendCameraScan(); DiscardSecretReplies(); _readReportTimer?.Stop();
        await StopVoiceRecordingAsync(discard: true);
        ResetFileVault(); CloseVideoViewer(); CloseYouTube(); StopRosterAvatar(); StopActiveAudio();
        _selectedContact = null; CloseThread(); CloseThreadWindow(keepDraft: false);
        _server?.Dispose(); _server = null; _attachmentFiles = null; _avatarVideos = null;
        var accountId = _publicIdentity?.AccountId;
        _identity?.Dispose(); _identity = null; _publicIdentity = null; _accountProfile = null; _registeredScope = null;
        _contacts.Clear(); Messages.Clear(); ThreadMessages.Clear(); _longTexts.Clear(); StagedAttachments.Clear(); _pinsByContact.Clear();
        _presence.Clear(); _presenceChecked.Clear(); _pinnedChats.Clear(); ChatFilterBox.Text = "";
        _contactRequests.Clear(); _lastRequestRefresh = default; ContactRequestsButton.Content = TaoText.Get("requests");
        _pendingReadReports.Clear(); _reportedReadPositions.Clear(); _readStateRevision = null;
        _we = new(false, []); _weAuthors.Clear(); _wePins.Clear(); _weKeysBlocked = false; _supportsWe = false; ResetGroups();
        _fetchedSigningKeys.Clear(); _fetchedDisplayNames.Clear(); _contactCardAvatars.Clear(); _miniApps.Clear(); BotBannerButtons.Clear();
        _blocked.Clear(); _supportsBlocks = _supportsReports = _supportsDeviceWipe = _supportsKeyRotation = _supportsSignOut = _deviceKeyRegistered = false;
        ForgetFrozenState(accountId);
        ComposerBox.Text = ""; ThreadComposerBox.Text = ""; TransferPayloadBox.Text = "";
        OwnAvatarImage.Source = null; ChatTitle.Text = ""; ChatSubtitle.Text = "";
        EmptyChatPanel.Visibility = Visibility.Visible;
        ShowUnreadTotal();
        await TaoDesktopNotifications.ClearAllAsync(Slot);
    }

    /** Settings › Sign Out…; offered only where the broker lists device-sign-out. */
    private async Task SignOutAsync()
    {
        if (!_supportsSignOut || _identity is not { } identity || !await ConfirmOwnerAsync(TaoOwnerCheck.Action.SignOut)) return;
        TaoSignOut.Step step;
        var failure = "";
        try
        {
            EnsureServerClient();
            // The route takes only the device's own request key: a device that is not bound claims its id first.
            if (await _server!.ClaimDeviceKeyAsync() == TaoDeviceClaim.Taken) { EnterDeviceKeyBound(); return; }
            step = TaoSignOut.First(await _server.GetDevicesAsync());
        }
        catch (Exception error)
        {
            step = TaoSignOut.After(error, WasSigningOut);
            failure = error.Message;
        }
        while (ReferenceEquals(identity, _identity))
        {
            if (step == TaoSignOut.Step.Elsewhere) return;
            if (step == TaoSignOut.Step.Finished) { await FinishSignOutAsync(identity); return; }
            if (!await AskSignOutAsync(step, failure)) return;
            if (step == TaoSignOut.Step.Offline) { await FinishSignOutAsync(identity); return; }
            if (!ReferenceEquals(identity, _identity) || _server is not { } server) return;
            _space.Settings[TaoSignOut.FlagKey] = true;
            try
            {
                await server.SignOutAsync(lastDevice: step == TaoSignOut.Step.AskLast);
                step = TaoSignOut.Step.Finished;
            }
            catch (Exception error)
            {
                step = TaoSignOut.After(error, sent: true);
                failure = error.Message;
                // An answer that says no. Without an answer it may have arrived all the same, and the flag stays.
                if (step is not (TaoSignOut.Step.Offline or TaoSignOut.Step.Finished)) _space.Settings.Remove(TaoSignOut.FlagKey);
            }
        }
    }

    private bool WasSigningOut => _space.Settings[TaoSignOut.FlagKey] is true;

    private async Task<bool> AskSignOutAsync(TaoSignOut.Step step, string failure)
    {
        var body = step switch
        {
            TaoSignOut.Step.AskLast => TaoText.Get("sign_out_last_device"),
            TaoSignOut.Step.Offline => TaoText.Get("sign_out_text") + "\n\n" + TaoText.Get("sign_out_offline"),
            TaoSignOut.Step.Failed => failure,
            _ => TaoText.Get("sign_out_text"),
        };
        var dialog = new ContentDialog
        {
            Title = step == TaoSignOut.Step.Failed ? TaoText.Get("sign_out_failed") : TaoText.Get("sign_out_title", SpaceTitle),
            Content = new TextBlock { Text = body, TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = step switch
            {
                TaoSignOut.Step.AskLast => TaoText.Get("sign_out_lose"),
                TaoSignOut.Step.Offline => TaoText.Get("sign_out_anyway"),
                TaoSignOut.Step.Failed => "",
                _ => TaoText.Get("sign_out_button"),
            },
            CloseButtonText = TaoText.Get(step == TaoSignOut.Step.Failed ? "common_close" : "common_cancel"),
            DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot,
        };
        dialog.Resources["AccentButtonBackground"] = Application.Current.Resources["SystemFillColorCriticalBrush"];
        return await dialog.ShowAsync() == ContentDialogResult.Primary;
    }

    /** The server forgot this device, or the person did not wait for it: the space goes. */
    private async Task FinishSignOutAsync(TaoIdentityHandle identity)
    {
        await _accountGate.WaitAsync();
        try
        {
            if (!ReferenceEquals(identity, _identity)) return;
            await _outboxGate.WaitAsync();
            try { await LeaveSpaceAsync(TaoText.Get("signed_out_notice", SpaceTitle)); }
            finally { _outboxGate.Release(); }
        }
        catch (Exception error) { OnboardingStatus.Text = TaoText.Get("delete_account_leftovers", error.Message); }
        finally { _accountGate.Release(); }
    }

    /** Behind the gates: this space is erased, and the next account is shown, or the first run. */
    private async Task LeaveSpaceAsync(string notice)
    {
        var keepingOthers = _space.MayHaveOthers(); // Before anything is deleted.
        await CloseAccountHereAsync();
        await Task.Run(() => _space.Erase(keepingOthers));
        ShowOnboarding();
        OnboardingStatus.Text = notice;
        Host?.DidLeave(this, notice);
    }

    /** The account_unreadable screen: Remove Account from This PC… */
    private async Task RemoveUnreadableAsync()
    {
        var dialog = new ContentDialog
        {
            Title = TaoText.Get("space_remove_title"),
            Content = new TextBlock { Text = TaoText.Get("space_remove_body"), TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = TaoText.Get("space_remove_button"), CloseButtonText = TaoText.Get("common_cancel"),
            DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot,
        };
        dialog.Resources["AccentButtonBackground"] = Application.Current.Resources["SystemFillColorCriticalBrush"];
        if (await dialog.ShowAsync() != ContentDialogResult.Primary || _accountUnreadable is null) return;
        CloseUnreadableScreen();
        await LeaveSpaceAsync("");
    }
}
