using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/**
 * docs/client.md "Frozen accounts" on Windows. This account frozen (a 403 account_frozen naming it, from any signed request,
 * or the live frame {"type":"account_frozen"}): the frozen notice fills the window, the inbox timer and the live socket
 * stop, nothing is erased and the outbox keeps what it holds; GET /v1/accounts/me/freeze runs at launch while the flag is
 * kept, when the window comes forward, every 5 minutes and on Check Again, and frozen: false brings the session back from
 * step 1. A frozen contact (the roster, Contact info's lookup or a 403 naming it) wears frozen_contact_badge, Contact info
 * says frozen_contact_info, its composer gives way to frozen_composer, and a send refused for it is not delivered.
 */
public sealed partial class MainPage
{
    /** The notice's state while this account is frozen; null otherwise. */
    private sealed record TaoFrozenState(long? FrozenAt, bool StillFrozen = false);

    private TaoFrozenState? _frozen;
    private readonly HashSet<string> _frozenContacts = new(StringComparer.Ordinal);
    private DispatcherQueueTimer? _freezeTimer;
    private bool _freezeChecking;
    private bool _supportsAccountFreeze;

    private bool IsFrozenContact(string accountId) => _frozenContacts.Contains(accountId);

    /** From the server client's 403 or the live frame, on any thread: only the account that was told acts on it. */
    private void AccountFrozenRemotely(TaoIdentityHandle identity, string frozenAccountId)
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (!ReferenceEquals(identity, _identity) || _publicIdentity is not { } own) return;
            if (TaoFreeze.FrozenContact(frozenAccountId, own.AccountId) is { } contact)
            {
                if (_frozenContacts.Add(contact)) ApplyFrozenMarks();
                return;
            }
            EnterFrozen(frozenAt: null);
        });
    }

    /** At launch, after the cached chats are on screen: a remembered freeze shows before any network answer. */
    private bool ResumeFrozenAtLaunch()
    {
        if (_publicIdentity is not { } own || TaoFreeze.ReadFlag(_space.Settings, own.AccountId) is not { } at) return false;
        EnterFrozen(at > 0 ? at : null);
        return true;
    }

    /** Everything stops but the check; nothing is erased. */
    private void EnterFrozen(long? frozenAt)
    {
        if (_publicIdentity is not { } own) return;
        if (_frozen is null)
        {
            _frozen = new TaoFrozenState(frozenAt);
            EndCallForAccount();
            TaoFreeze.WriteFlag(_space.Settings, own.AccountId, frozenAt);
            _inboxTimer?.Stop(); _inboxTimer = null;
            StopLiveConnection();
            CloseOpenDialogs();
        }
        ShowFrozen();
        StartFreezeWatch();
    }

    private void ShowFrozen()
    {
        Host?.ShowAccounts();
        if (_frozen is not { } frozen) return;
        WorkspacePanel.Visibility = Visibility.Collapsed;
        OnboardingPanel.Visibility = Visibility.Collapsed;
        FrozenTitle.Text = TaoText.Get("frozen_title");
        FrozenBody.Text = TaoText.Get("frozen_body");
        var since = TaoFreeze.Since(frozen.FrozenAt);
        FrozenSince.Text = since is null ? "" : TaoText.Get("frozen_since", since);
        FrozenSince.Visibility = since is null ? Visibility.Collapsed : Visibility.Visible;
        FrozenCheckText.Text = TaoText.Get("frozen_check");
        FrozenStill.Text = TaoText.Get("frozen_still");
        FrozenStill.Visibility = frozen.StillFrozen && !_freezeChecking ? Visibility.Visible : Visibility.Collapsed;
        FrozenCheckButton.IsEnabled = !_freezeChecking;
        FrozenCheckProgress.IsActive = _freezeChecking;
        FrozenCheckProgress.Visibility = _freezeChecking ? Visibility.Visible : Visibility.Collapsed;
        FrozenCheckText.Visibility = _freezeChecking ? Visibility.Collapsed : Visibility.Visible;
        FrozenPanel.Visibility = Visibility.Visible;
    }

    /** The check now, then every 5 minutes while the notice is up. */
    private void StartFreezeWatch()
    {
        if (_freezeTimer is null)
        {
            _freezeTimer = DispatcherQueue.GetForCurrentThread().CreateTimer();
            _freezeTimer.Interval = TaoFreeze.CheckInterval;
            _freezeTimer.IsRepeating = true;
            _freezeTimer.Tick += async (_, _) => await GuardAsync(() => CheckFreezeAsync(userInitiated: false));
            _freezeTimer.Start();
        }
        _ = CheckFreezeAsync(userInitiated: false);
    }

    private void StopFreezeWatch()
    {
        _freezeTimer?.Stop();
        _freezeTimer = null;
    }

    private async void FrozenCheck_Click(object sender, RoutedEventArgs args) => await GuardAsync(() => CheckFreezeAsync(userInitiated: true));

    /** GET /v1/accounts/me/freeze: frozen: true keeps the notice (frozen_still after Check Again); frozen: false resumes. */
    private async Task CheckFreezeAsync(bool userInitiated)
    {
        if (_frozen is null || _freezeChecking || _identity is not { } identity) return;
        _freezeChecking = true;
        if (userInitiated) _frozen = _frozen with { StillFrozen = false };
        ShowFrozen();
        TaoFreezeState? answer = null;
        try
        {
            EnsureServerClient();
            answer = await _server!.GetFreezeStateAsync();
        }
        catch (Exception) { /* Offline, or the account went (410 says so on its own): the notice stays for the next check. */ }
        finally { _freezeChecking = false; }
        if (!ReferenceEquals(identity, _identity) || _frozen is null || _publicIdentity is not { } own) return;
        if (answer is { Frozen: false })
        {
            await ResumeAfterFreezeAsync(own.AccountId);
            return;
        }
        _frozen = _frozen with { FrozenAt = answer?.FrozenAt ?? _frozen.FrozenAt, StillFrozen = _frozen.StillFrozen || userInitiated };
        if (answer is not null) TaoFreeze.WriteFlag(_space.Settings, own.AccountId, _frozen.FrozenAt);
        ShowFrozen();
    }

    /** frozen: false: the notice goes, the flag is cleared, and the startup sequence runs again from step 1. */
    private async Task ResumeAfterFreezeAsync(string accountId)
    {
        _frozen = null;
        StopFreezeWatch();
        TaoFreeze.ClearFlag(_space.Settings, accountId);
        FrozenPanel.Visibility = Visibility.Collapsed;
        WorkspacePanel.Visibility = Visibility.Visible;
        _registeredScope = null; // POST /v1/devices, the live socket and the rest of the sequence again.
        StartInboxTimer();
        await SynchronizeAsync();
    }

    /** A wipe or a deleted account: the notice and its flag go with everything else. */
    private void ForgetFrozenState(string? accountId)
    {
        _frozen = null;
        StopFreezeWatch();
        _frozenContacts.Clear();
        _supportsAccountFreeze = false;
        if (accountId is not null) TaoFreeze.ClearFlag(_space.Settings, accountId);
        FrozenPanel.Visibility = Visibility.Collapsed;
        ForgetStopState(accountId); // docs/client.md "Signed orders": the stop screen and its flag go too.
    }

    /** Startup step 4: the roster says who is frozen now; a mark it no longer gives goes. */
    private void ReplaceFrozenMarks(HashSet<string> frozen)
    {
        if (_frozenContacts.SetEquals(frozen)) return;
        _frozenContacts.Clear();
        _frozenContacts.UnionWith(frozen);
        ApplyFrozenMarks();
    }

    /** Contact info's GET /v1/accounts/{id}: whether the contact is switched off now. */
    private void NoteFrozenMark(AccountProfile profile)
    {
        if (profile.AccountId == _publicIdentity?.AccountId) return;
        var changed = profile.Frozen == true ? _frozenContacts.Add(profile.AccountId) : _frozenContacts.Remove(profile.AccountId);
        if (changed) ApplyFrozenMarks();
    }

    /** The marks onto the chat list's rows and the open chat's composer. */
    private void ApplyFrozenMarks()
    {
        foreach (var contact in _contacts) contact.SetFrozen(contact.AccountId != TaoWe.ChatId && IsFrozenContact(contact.AccountId));
        UpdateBlockedComposer();
    }
}
