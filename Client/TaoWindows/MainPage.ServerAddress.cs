namespace TaoWindows;

/** docs/client.md "The server's address": following the broker's public_url (startup step 1a). */
public sealed partial class MainPage
{
    /** A failed move is said once and tried again at the next start, not at every sync of this one. */
    private bool _serverMoveFailed;
    /** server_moved (or why the move waits), shown once the sync that tried it has finished. */
    private string? _serverMovedNotice;

    /**
     * When the broker names a valid address other than the stored one: the new address must answer naming itself, and a
     * signed GET /v1/accounts/{own} must answer there (the same broker, knowing this account); then the account's local
     * data moves to the new address's names, the address is stored and the client reconnects there. A broker without
     * public_url is never followed. Runs inside the sync, under the account gate.
     */
    private async Task FollowPublicUrlAsync()
    {
        if (_serverMoveFailed || _server is not { } server || _identity is not { } identity || _publicIdentity is not { } own) return;
        var current = _identityStore.ServerUrl;
        string? target;
        try { target = TaoServerAddress.Normalize((await server.GetServerInfoAsync()).PublicUrl); }
        catch (Exception error) when (error is HttpRequestException or System.Text.Json.JsonException or InvalidDataException) { return; }
        if (target is null || TaoServerAddress.Same(target, current)) return;
        try
        {
            using (var probe = new TaoServerClient(target, identity, _identityStore.DeviceId))
            {
                if (TaoServerAddress.Normalize((await probe.GetServerInfoAsync()).PublicUrl) != target)
                    throw new InvalidDataException(TaoText.Get("server_not_named", TaoServerAddress.Host(target)));
                _ = await probe.GetAccountAsync(own.AccountId);
            }
            await _outboxGate.WaitAsync();
            try { await MoveToServerAsync(current, target); }
            finally { _outboxGate.Release(); }
            _serverMovedNotice = TaoText.Get("server_moved", TaoServerAddress.Host(target));
        }
        catch (Exception error) when (error is not OperationCanceledException)
        {
            _serverMoveFailed = true;
            _serverMovedNotice = TaoText.Get("server_move_postponed", TaoServerAddress.Host(target), error.Message);
            EnsureServerClient(); // Still here: the old address goes on serving.
            return;
        }
        // The device registers at the new address, and the live socket reconnects there; a failure is the sync's.
        await EnsureDeviceRegisteredAsync();
    }

    /** Step 3 and 4: close what holds the old names, move them, store the address, open everything again there. */
    private async Task MoveToServerAsync(string current, string target)
    {
        var own = _publicIdentity!;
        StopLiveConnection();
        ResetFileVault();
        CloseVideoViewer(); CloseYouTube();
        _attachmentFiles = null; _avatarVideos = null;
        _server?.Dispose(); _server = null;
        var folder = _space.Folder;
        await Task.Run(() => TaoServerMove.MoveScope(folder, LegacyDatabasePath, current, target, own.AccountId, _identityStore.DeviceId,
            TaoLocalStoreKey.ForProcess(folder)));
        _identityStore.ServerUrl = target;
        _registeredScope = null;
        _localStore = await OpenScopedStoreAsync(own.AccountId, target, claimLegacy: false);
        await BindProfileAsync(own.AccountId, target, claimLegacy: false);
        RecordSpace();
        EnsureServerClient();
    }

    private string? TakeServerMovedNotice()
    {
        var notice = _serverMovedNotice;
        _serverMovedNotice = null;
        return notice;
    }
}
