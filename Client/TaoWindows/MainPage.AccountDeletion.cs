using System.Text.Json;
using Microsoft.Data.Sqlite;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

public sealed partial class MainPage
{
    private async Task ConfirmDeleteAccountAsync()
    {
        if (_publicIdentity is null) return;
        if (await new ContentDialog
        {
            Title = TaoText.Get("delete_account_ask"), Content = TaoText.Get("delete_account_body"),
            PrimaryButtonText = TaoText.Get("delete_account_button"), CloseButtonText = TaoText.Get("common_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
        }.ShowAsync() != ContentDialogResult.Primary) return;
        // docs/client.md "Confirming the device's owner": after Delete's own confirmation.
        if (!await ConfirmOwnerAsync(TaoOwnerCheck.Action.Delete)) return;
        await _accountGate.WaitAsync();
        try
        {
            await _outboxGate.WaitAsync();
            try
            {
                EnsureServerClient();
                _deletingAccount = true;
                // Signed with this account's statement (docs/protocol.md "Signed orders"). Any failure except 410 leaves everything untouched.
                await _server!.DeleteAccountAsync();
                await LeaveDeletedAccountAsync();
            }
            finally { _outboxGate.Release(); }
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("delete_account_failed", error.Message); }
        finally { _deletingAccount = false; _accountGate.Release(); }
    }

    /**
     * A 410 for this account, on any thread (docs/client.md "Signed orders"): only the account that was told acts on it, and
     * it leaves this PC only on a deletion statement signed by itself or by the pinned server admin; anything else stops
     * the account and asks (MainPage.SignedOrders.cs).
     */
    private void AccountDeletedRemotely(TaoIdentityHandle identity, TaoDeletionSignal signal)
    {
        DispatcherQueue.TryEnqueue(async () =>
        {
            if (!ReferenceEquals(identity, _identity) || _deletingAccount) return;
            try { await FollowDeletionAsync(signal); }
            catch (Exception error) { OnboardingStatus.Text = TaoText.Get("delete_account_leftovers", error.Message); }
        });
    }

    /** This PC's own Delete Account is under way: its own 410 needs no statement. */
    private bool _deletingAccount;

    /** Leaving the deleted account, behind the account and outbox gates. */
    private async Task LeaveDeletedAccountGuardedAsync()
    {
        var identity = _identity;
        await _accountGate.WaitAsync();
        try
        {
            if (identity is null || !ReferenceEquals(identity, _identity)) return;
            await _outboxGate.WaitAsync();
            try { await LeaveDeletedAccountAsync(); }
            finally { _outboxGate.Release(); }
        }
        catch (Exception error) { OnboardingStatus.Text = TaoText.Get("delete_account_leftovers", error.Message); }
        finally { _accountGate.Release(); }
    }

    /**
     * Behind the gates. The primary space loses this account's files by name, as it always did — an earlier account's kept
     * history stays — and any other space goes whole. No other account's file, key or registry entry is touched.
     */
    private async Task LeaveDeletedAccountAsync()
    {
        if (_publicIdentity is not { } own) return;
        var notice = Host is { HasSeveral: true } ? TaoText.Get("account_gone_named", SpaceTitle) : TaoText.Get("delete_account_gone");
        if (!_space.IsPrimary)
        {
            await LeaveSpaceAsync(notice);
            return;
        }
        var keepingOthers = _space.MayHaveOthers(); // Before anything is deleted.
        var root = _space.Folder;
        var server = _identityStore.ServerUrl;
        var scope = TaoStoreScope.Key(server, own.AccountId);
        var database = TaoStoreScope.Database(LegacyDatabasePath, server, own.AccountId);
        // Keep a retry marker until next launch, when no old file download/player can still hold a file open.
        var currentPaths = new[] { database, database + "-wal", database + "-shm", database + "-journal", database + ".unreadable", database + ".owner",
            Path.Combine(root, "account-profiles", scope + ".json"), Path.Combine(root, "encrypted-files", scope),
            Path.Combine(root, "avatar-videos", scope),
            Path.Combine(root, "file-vault", TaoStoreScope.Key(server, own.AccountId + "|" + _identityStore.DeviceId)) };
        var previous = _space.Settings["deleted-account-cleanup"] is string retained
            ? JsonSerializer.Deserialize<string[]>(retained) ?? [] : [];
        var paths = previous.Concat(currentPaths).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        TaoAccountCleanup.Validate(root, paths);
        _space.Settings["deleted-account-cleanup"] = JsonSerializer.Serialize(paths);
        _space.Registry.Remove(Slot, keepingOthers);
        _identityStore.ClearIdentity();
        await CloseAccountHereAsync();
        SqliteConnection.ClearAllPools();
        _ = TaoAccountCleanup.TryDelete(root, paths);
        ShowOnboarding();
        OnboardingStatus.Text = notice;
        Host?.DidLeave(this, notice);
    }
}
