using Windows.Storage;

namespace TaoWindows;

public sealed partial class MainPage
{
    private TaoAccountProfileStore? _accountProfile;
    private string ProfileRoot => Path.Combine(_space.Folder, "account-profiles");
    private TaoAccountProfileStore AccountProfileState => _accountProfile ?? throw new InvalidOperationException("Account profile is not bound.");

    // Legacy globals are preserved as unclaimed evidence only, never current-owner defaults.
    private async Task PreserveLegacyProfileAsync()
    {
        var legacy = File.Exists(Path.Combine(ProfileRoot, "legacy-profile.json"))
            ? new TaoLocalProfile("", null)
            : new TaoLocalProfile(_identityStore.DisplayName, await _identityStore.LoadAvatarAsync());
        TaoAccountProfileStore.PreserveLegacy(ProfileRoot, legacy);
    }
    private async Task BindProfileAsync(string accountId, string serverUrl, bool claimLegacy)
    {
        _accountProfile = null; // A failed bind must not leave another owner's defaults usable.
        if (claimLegacy) await PreserveLegacyProfileAsync();
        _accountProfile = TaoAccountProfileStore.Bind(ProfileRoot, serverUrl, accountId);
    }
    private string ProfileDisplayName => AccountProfileState.Current.DisplayName;
    private Task<TaoMessageAttachmentPayload?> LoadProfileAvatarAsync() => Task.FromResult(AccountProfileState.Current.Avatar);
    private void ApplyServerProfile(AccountProfile profile) => AccountProfileState.ApplyServer(profile);
}
