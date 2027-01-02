namespace TaoWindows;

/** The account of one space (docs/client.md "Account spaces"): its settings, and its identity in the Credential Vault. */
internal sealed class TaoIdentityStore(TaoSpace space)
{
    private const string AccountIdKey = "account-id";
    private const string DeviceIdKey = "device-id";
    private const string ServerUrlKey = "server-url";
    private const string DisplayNameKey = "display-name";
    private const string AvatarFileNameKey = "avatar-file-name";
    private const string AvatarMimeTypeKey = "avatar-mime-type";
    private TaoSettingValues Values => space.Settings;

    /**
     * docs/client.md "The server's address": the server this account lives on. Nothing is built in — an invitation or a
     * transfer brings it and public_url moves it — so an account here always has one, and asking for it without an
     * account is a mistake. An address an older build stored is kept as it was: the account's local data is keyed by it.
     */
    internal string ServerUrl
    {
        get => StoredServerUrl ?? throw new InvalidOperationException(TaoText.Get("server_not_set"));
        set => Values[ServerUrlKey] = value.TrimEnd('/');
    }

    internal string? StoredServerUrl => Values[ServerUrlKey] as string is { Length: > 0 } stored ? stored : null;

    /**
     * "Existing installs", once at launch: an account stored by a build that relied on the built-in default, without
     * an address of its own, gets that default written; an install without an account stores nothing.
     */
    internal bool AdoptFormerDefaultServer()
    {
        if (TaoServerAddress.FormerDefault is not { } former) return false;
        if (Values[AccountIdKey] is not string || StoredServerUrl is not null) return false;
        Values[ServerUrlKey] = former;
        return true;
    }

    internal string DisplayName
    {
        get => Values[DisplayNameKey] as string ?? string.Empty;
        set => Values[DisplayNameKey] = value.Trim();
    }

    /** The avatar a build before the account profiles kept here (TaoAccountProfileStore has it now). */
    internal async Task<TaoMessageAttachmentPayload?> LoadAvatarAsync()
    {
        if (Values[AvatarFileNameKey] is not string filename || Values[AvatarMimeTypeKey] is not string mimeType) return null;
        try
        {
            var bytes = await File.ReadAllBytesAsync(Path.Combine(space.Folder, Path.GetFileName(filename)));
            return new TaoMessageAttachmentPayload("image", filename, mimeType, TaoCore.EncodeBase64Url(bytes));
        }
        catch (FileNotFoundException)
        {
            Values.Remove(AvatarFileNameKey);
            Values.Remove(AvatarMimeTypeKey);
            return null;
        }
    }

    internal bool DeviceRegistered
    {
        get => Values["device-registered"] is bool registered && registered;
    }

    internal void MarkDeviceRegistered() => Values["device-registered"] = true;

    internal string DeviceId
    {
        get
        {
            if (Values[DeviceIdKey] is string deviceId)
            {
                return deviceId;
            }

            var newDeviceId = NewDeviceId();
            Values[DeviceIdKey] = newDeviceId;
            return newDeviceId;
        }
    }

    internal static string NewDeviceId() => $"windows-{Guid.NewGuid():N}";

    /**
     * docs/client.md "Device request keys", Move to a New ID: this installation takes a new device id; the old one stays
     * one of the account's devices on the server, for the person to erase.
     */
    internal void ReplaceDeviceId(string deviceId) => Values[DeviceIdKey] = deviceId;

    /** The settings name an account of this space. */
    internal string? RecordedAccountId => Values[AccountIdKey] as string;

    internal TaoIdentityHandle? LoadIdentity()
    {
        if (RecordedAccountId is not { } accountId) return null;
        var identity = TaoCore.ImportRaw(space.Vault.Read(space.Slot, accountId));
        identity.Facts = space.Facts;
        TaoDeviceBindings.Attach(accountId, Values);
        // docs/client.md "Key rotation", "Device request keys": an identity an older build stored gets this device's own
        // keys — its device key and its request key — once.
        if (TaoDeviceKeys.HasOwnKeys(identity)) return identity;
        var equipped = TaoDeviceKeys.Equip(identity);
        try { SaveIdentity(equipped); }
        catch { equipped.Dispose(); throw; }
        return equipped;
    }

    /** The new keys are in the vault, and named by the settings, before the ones they replace go. */
    internal PublicIdentity SaveIdentity(TaoIdentityHandle identity)
    {
        identity.Facts = space.Facts;
        var publicIdentity = TaoCore.ReadPublicIdentity(identity);
        var previous = RecordedAccountId;
        SaveExport(publicIdentity.AccountId, TaoCore.ExportRaw(identity)); // The same account's entry is replaced.
        Values[AccountIdKey] = publicIdentity.AccountId;
        TaoDeviceBindings.Attach(publicIdentity.AccountId, Values);
        if (previous is not null && previous != publicIdentity.AccountId) space.Vault.Remove(space.Slot, previous);
        return publicIdentity;
    }

    /**
     * The Credential Vault bounds an entry's size, and the devices the last rotation packaged (docs/protocol.md "Late
     * devices") make it longer. The keys matter more: an entry it refuses is saved without that list, and a rotation
     * from here then leaves a late device out, as before.
     */
    private void SaveExport(string accountId, string export)
    {
        try { space.Vault.Save(space.Slot, accountId, export); }
        catch (Exception)
        {
            var fields = System.Text.Json.Nodes.JsonNode.Parse(export)!.AsObject();
            if (!fields.Remove("packaged_devices")) throw;
            space.Vault.Save(space.Slot, accountId, fields.ToJsonString());
        }
    }

    internal void ClearIdentity()
    {
        if (RecordedAccountId is not { } accountId) return;
        space.Vault.Remove(space.Slot, accountId);
        Values.Remove(AccountIdKey);
    }

    /** The account's Credential Vault entry is gone and nothing says it is damage: its record goes too, and the launch is a first run. */
    internal void ForgetLostIdentity() => Values.Remove(AccountIdKey);
}
