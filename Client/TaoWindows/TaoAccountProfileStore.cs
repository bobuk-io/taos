using System.Text.Json;

namespace TaoWindows;

internal sealed record TaoLocalProfile(string DisplayName, TaoMessageAttachmentPayload? Avatar, TaoAvatarVideo? AvatarVideo = null);

/** Profile defaults/publication inputs belong to an account+server, including explicit absent fields. */
internal sealed class TaoAccountProfileStore
{
    private readonly string _path;
    private readonly string _accountId;
    internal TaoLocalProfile Current { get; private set; }
    private TaoAccountProfileStore(string path, string accountId)
    {
        _path = path; _accountId = accountId;
        Current = File.Exists(path) ? Read(path) : new TaoLocalProfile("", null);
    }
    private static TaoLocalProfile Read(string path) => JsonSerializer.Deserialize<TaoLocalProfile>(File.ReadAllBytes(path))
        ?? throw new InvalidDataException("Invalid retained account profile.");

    internal static void PreserveLegacy(string root, TaoLocalProfile legacy)
    {
        Directory.CreateDirectory(root);
        var archive = Path.Combine(root, "legacy-profile.json");
        try
        {
            using var file = new FileStream(archive, FileMode.CreateNew, FileAccess.Write, FileShare.None);
            file.Write(JsonSerializer.SerializeToUtf8Bytes(legacy)); file.Flush(true);
        }
        catch (IOException) when (File.Exists(archive)) { }
        // Global fields cannot prove their owner, even when a credential is currently saved.
        TaoStoreScope.PreserveUnclaimedLegacy(archive);
    }
    internal static TaoAccountProfileStore Bind(string root, string serverUrl, string accountId)
    {
        Directory.CreateDirectory(root);
        var path = Path.Combine(root, TaoStoreScope.Key(serverUrl, accountId) + ".json");
        return new TaoAccountProfileStore(path, accountId);
    }
    internal void Save(TaoLocalProfile profile)
    {
        var temp = _path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            using (var file = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            { file.Write(JsonSerializer.SerializeToUtf8Bytes(profile)); file.Flush(true); }
            File.Move(temp, _path, true);
            Current = profile;
        }
        finally { if (File.Exists(temp)) File.Delete(temp); }
    }
    internal void ApplyServer(AccountProfile profile)
    {
        if (profile.AccountId != _accountId) throw new InvalidDataException("Profile response belongs to another account.");
        var avatar = profile.Avatar is { } a ? new TaoMessageAttachmentPayload(a.Kind, a.Filename, a.MimeType, a.Data) : null;
        Save(new TaoLocalProfile(profile.DisplayName?.Trim() ?? "", avatar, TaoAvatarVideo.Valid(profile.AvatarVideo)));
    }
    /**
     * <paramref name="editedAvatarVideo"/> goes out after its still (the caller checks the broker lists `avatar-video`).
     * Returns why the video was not published; the still and the name are published either way.
     */
    internal async Task<string?> PublishAsync(TaoServerClient server, string displayName, bool avatarEdited, TaoMessageAttachmentPayload? editedAvatar,
        byte[]? editedAvatarVideo = null)
    {
        if (string.IsNullOrWhiteSpace(displayName)) throw new ArgumentException(TaoText.Get("profile_enter_name"));
        // An unchanged photo is not a clear/replace intent: resolve it canonically at explicit save time,
        // and leave it out of the PUT, which would otherwise drop a video avatar made on another device.
        if (!avatarEdited) ApplyServer(await server.GetAccountAsync(_accountId));
        var avatar = avatarEdited ? editedAvatar : Current.Avatar;
        var published = await server.UpdateOwnProfileAsync(displayName.Trim(), avatarEdited, avatar);
        var video = avatarEdited ? null : TaoAvatarVideo.Valid(published.AvatarVideo) ?? Current.AvatarVideo;
        string? videoError = null;
        if (avatarEdited && avatar is not null && editedAvatarVideo is not null)
        {
            try
            {
                video = TaoAvatarVideo.Valid((await server.UploadOwnAvatarVideoAsync(editedAvatarVideo)).AvatarVideo)
                    ?? throw new InvalidDataException(TaoText.Get("avatar_video_not_kept"));
            }
            catch (Exception error) when (error is HttpRequestException or InvalidDataException or JsonException or TaskCanceledException)
            {
                videoError = error.Message;
            }
        }
        Save(new TaoLocalProfile(displayName.Trim(), avatar, video));
        return videoError;
    }

}
