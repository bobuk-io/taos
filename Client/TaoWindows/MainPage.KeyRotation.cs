namespace TaoWindows;

/**
 * docs/client.md "Key rotation" on Windows: this PC registers its own device key; a 401 key_rotated — whose key_chain
 * proves the rotation, on a broker that gives proof ("Signed orders") — takes the package another device left it and
 * binds the new keys. A PC left out does not erase itself: it stops and asks (the keys-left-out
 * screen, MainPage.SignedOrders.cs). Erase… is followed by reissuing the keys, and so is key_rotation_due from the inbox;
 * Settings › Devices offers Reissue Keys…; the core names every device left out of a reissue in the body's leave_out.
 */
public sealed partial class MainPage
{
    private bool _supportsKeyRotation;
    private bool _deviceKeyRegistered;
    private bool _takingKeys;
    private DateTimeOffset _lastDueReissue;

    /** From the server client's 401, on any thread: only the identity that was refused acts, and only on a proven rotation. */
    private void KeyRotatedRemotely(TaoIdentityHandle identity, string? keyChainJson)
    {
        DispatcherQueue.TryEnqueue(async () =>
        {
            if (!ReferenceEquals(identity, _identity) || _publicIdentity is not { } own || _stop is not null) return;
            if (!TaoSignedOrders.TakesKeyRotation(_supportsSignedOrders, own.AccountId, own.SigningPublicKey, own.KeyGeneration,
                    Facts.KeyChains.Chain(own.AccountId)?.Json, keyChainJson))
            {
                NoteKeyRotationUnproven();
                return;
            }
            try { await TakeReissuedKeysAsync(); }
            catch (Exception error) { ConnectionStatus.Text = $"{TaoText.Get("keys_reissue_failed", error.Message)}"; }
        });
    }

    /**
     * The package the last rotation left this PC, opened and checked by the core. None (404), or one that does not check,
     * means this PC was left out: it stops and asks; nothing is erased. A transport failure decides nothing.
     */
    private async Task TakeReissuedKeysAsync()
    {
        if (_takingKeys || _identity is null || _server is null) return;
        _takingKeys = true;
        try
        {
            var identity = _identity;
            string? json;
            try { json = await _server.GetKeyPackageJsonAsync(); }
            catch (Exception error) when (TaoSignedOrders.LeftOut(error)) { json = null; }
            if (!ReferenceEquals(identity, _identity)) return;
            if (json is null) { EnterKeysLeftOut(); return; }
            TaoIdentityHandle installed;
            try { installed = TaoCore.InstallKeyPackage(identity, json, _identityStore.DeviceId); }
            catch (InvalidOperationException) { EnterKeysLeftOut(); return; }
            await BindNewKeysAsync(installed);
            ConnectionStatus.Text = TaoText.Get("keys_taken");
            // docs/client.md "Device request keys": the certificate under the new generation goes first.
            await RecertifyAsync(force: true);
            await SynchronizeAsync();
        }
        finally { _takingKeys = false; }
    }

    private void EnterKeysLeftOut() => EnterStopped(new TaoStopNotice(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));

    /** The identity this PC holds from now on: stored first, then bound, the server client and the live socket made anew. */
    private async Task BindNewKeysAsync(TaoIdentityHandle next)
    {
        await _accountGate.WaitAsync();
        try
        {
            _publicIdentity = _identityStore.SaveIdentity(next);
            StopLiveConnection();
            _server?.Dispose(); _server = null;
            _identity?.Dispose(); _identity = next;
            _deviceKeyRegistered = false;
        }
        finally { _accountGate.Release(); }
    }

    /**
     * Start-up, once the capabilities are known: this PC's own keys, made once and certified — with device-keys-v2 its
     * certificate v2 and the claim of its id (docs/client.md "Device request keys"); the own chain after a rotation. An id
     * another installation bound first stops the device.
     */
    private async Task RegisterDeviceKeyIfNeededAsync()
    {
        if (_deviceKeyRegistered || _identity is null || _server is null || !(_supportsKeyRotation || _server.SupportsDeviceKeysV2)) return;
        var own = TaoCore.ReadPublicIdentity(_identity);
        if (!TaoDeviceKeys.HasOwnKeys(_identity))
        {
            var withKey = TaoCore.WithRequestKey(_identity);
            _publicIdentity = _identityStore.SaveIdentity(withKey);
            StopLiveConnection();
            _server?.Dispose(); _server = null;
            _identity.Dispose(); _identity = withKey;
            EnsureServerClient();
        }
        try
        {
            if (await _server!.ClaimDeviceKeyAsync() == TaoDeviceClaim.Taken) { EnterDeviceKeyBound(); return; }
            _deviceKeyRegistered = true;
            if (own.KeyGeneration > 0 && Facts.KeyChains.Chain(own.AccountId) is null) await _server.GetAccountAsync(own.AccountId);
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("device_key_unregistered", error.Message); }
    }

    /** key_rotation_due from the inbox (the admin erased or removed a device): reissue, at most once a minute. */
    private void ReissueKeysWhenDue()
    {
        if (!_supportsKeyRotation || DateTimeOffset.UtcNow - _lastDueReissue < TimeSpan.FromMinutes(1)) return;
        _lastDueReissue = DateTimeOffset.UtcNow;
        DispatcherQueue.TryEnqueue(async () => await GuardAsync(ReissueKeysAsync));
    }

    /**
     * docs/client.md "Key rotation", reissuing: the core makes the new keys and a package for every other device with a
     * key; the broker takes them, or says another device was first (then its rotation reaches this PC as a key_rotated).
     */
    private async Task ReissueKeysAsync()
    {
        if (_identity is null) return;
        try
        {
            EnsureServerClient();
            var identity = _identity;
            var devices = await _server!.GetDevicesJsonAsync();
            var (rotated, body, _) = TaoCore.Rotate(identity, devices, _identityStore.DeviceId);
            bool taken;
            try { taken = await _server.RotateKeysAsync(body); }
            catch { rotated.Dispose(); throw; }
            if (!taken || !ReferenceEquals(identity, _identity)) { rotated.Dispose(); return; }
            await BindNewKeysAsync(rotated);
            ConnectionStatus.Text = TaoText.Get("keys_reissued");
            await SynchronizeAsync();
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("keys_reissue_failed", error.Message); }
    }
}
