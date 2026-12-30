namespace TaoWindows;

/**
 * What a call needs of its media, behind interfaces: the LiveKit room, this PC's microphone and camera, and the pictures.
 *
 * TaoLiveKitMedia.cs implements it over livekit-ffi (docs/windows-calls.md) and is switched off. Until
 * `TaoCallMedia.Current` is set, no call is offered, placed, rung or asked for. An implementation keeps to these rules, which
 * the engine relies on:
 *
 * - every method is called, and every listener method must be called, on the engine's (the window's) thread;
 * - the room is joined with automatic subscription OFF, before any reconnect and after it: a track is decoded or played only
 *   after `SetSubscribedAsync(sid, true)`, and the engine's `false` is passed on to the server as well;
 * - frame encryption is on for everything sent and received, with the shared key as it is given (its UTF-8 bytes), LiveKit's
 *   default PBKDF2 derivation and ratchet salt; a track that arrives without it is never decoded;
 * - there is never more than one sender of the camera, also after a full reconnect, and it always has the frame encryption;
 * - `Dispose` and `StopAsync` release the devices before they return, and may be called twice and in any state;
 * - tokens, keys and room contents are never logged.
 */
internal interface ITaoCallMedia
{
    /** Whether Windows lets this app record; asks when the person was never asked. */
    Task<bool> RequestMicrophoneAsync();
    bool IsMicrophoneAllowed { get; }
    /** Looks at the devices only: it neither opens one nor asks for the permission. */
    bool HasCamera { get; }
    Task<bool> RequestCameraAsync();
    ITaoCallRoom CreateRoom(ITaoCallRoomListener listener);
    /** A camera that has not started: nothing is opened before its StartAsync. */
    ITaoCallCamera CreateCamera(string deviceId);
    /** The cameras of this PC, for the devices menu. */
    Task<IReadOnlyList<(string Id, string Name)>> ListCamerasAsync();
}

internal static class TaoCallMedia
{
    /**
     * THE SWITCH OF CALLS ON WINDOWS. Off until a real call with the Mac and with Android has passed
     * (docs/windows-calls.md "The first calls") and Windows gets calls.
     */
    internal static readonly bool IsSwitchedOn = false;

    /** The media layer of this build, or null: then the client has no calls at all. */
    internal static ITaoCallMedia? Current { get; set; }
}

internal enum TaoCallSource { Microphone, Camera, Other }

/** A track somebody else in the room published. */
internal sealed record TaoCallTrack(string Sid, string Identity, TaoCallSource Source, bool IsEncrypted, bool IsMuted, bool IsSubscribed);

/** A picture that is drawn as it comes: the implementation makes the XAML element for it. */
internal interface ITaoCallPicture
{
    /** A new Microsoft.UI.Xaml.UIElement that shows the picture until it leaves the tree. */
    object CreateView();
    /** Upright, in pixels; null before the first frame. */
    (int Width, int Height)? Size { get; }
}

/** One camera of this PC. It captures only between StartAsync and StopAsync. */
internal interface ITaoCallCamera
{
    bool IsCapturing { get; }
    ITaoCallPicture? Picture { get; }
    Task StartAsync();
    /** Returns once the capture is closed and the camera's light can go out. */
    Task StopAsync();
    /** Another camera, at once while it captures, else with the next start. */
    Task UseAsync(string deviceId);
}

internal sealed record TaoCallRoomOptions(string Url, string Token, string SharedKey, bool PublishMicrophone, string MicrophoneId, string SpeakerId)
{
    public override string ToString() => "TaoCallRoomOptions";
}

/** The room takes no camera of this device yet (LiveKit's insufficient permissions). The camera itself is fine. */
internal sealed class TaoCallCameraRefusedException() : InvalidOperationException("The room does not take this device's camera yet.");

internal interface ITaoCallRoom : IDisposable
{
    bool IsConnected { get; }
    string? OwnIdentity { get; }
    /** The identities of the others in the room. */
    IReadOnlyList<string> Others { get; }
    /** The tracks of the others, subscribed or not. */
    IReadOnlyList<TaoCallTrack> Tracks { get; }
    /** Whether LiveKit lets this device publish a camera now (`canPublishSources`). */
    bool MayPublishCamera { get; }
    /** This side's microphone is published. */
    bool HasOwnMicrophone { get; }

    Task ConnectAsync(TaoCallRoomOptions options);
    /** Publishes, unmutes or mutes this side's microphone. */
    Task SetMicrophoneAsync(bool on);
    Task SetSubscribedAsync(string sid, bool subscribed);
    /** Publishes the camera, or unmutes the one that is published; VP8, 720p, 30 frames, at most 1.7 Mbit/s, one layer. */
    Task PublishCameraAsync(ITaoCallCamera camera);
    /** Mutes the published camera, which the other side sees; nothing without one. */
    Task MuteCameraAsync();
    Task UseMicrophoneAsync(string deviceId);
    Task UseSpeakerAsync(string deviceId);
    Task SendAsync(byte[] packet, string topic, string toIdentity);
    /** The picture of a subscribed camera track, once it is there. */
    ITaoCallPicture? PictureOf(string sid);
}

/** What happens in the room. */
internal interface ITaoCallRoomListener
{
    void Joined(string identity);
    void Left(string identity);
    /** A track was published, taken away, subscribed, muted, or its picture came. */
    void TracksChanged();
    /** Connected, or trying to be again. */
    void ConnectionChanged(bool connected);
    /** <paramref name="identity"/> null: this side's own connection. */
    void QualityChanged(string? identity, bool lost);
    void Received(string identity, string topic, byte[] packet);
    /** This side cannot encrypt, or a taken track cannot be decrypted: the call ends, it never goes on without. */
    void EncryptionFailed(string state);
    /** <paramref name="closed"/>: the server deleted the room, which the broker does when the call is over. */
    void Disconnected(string? message, bool closed);
}

internal enum TaoCallVerdict
{
    Take,
    /** The peer's camera before both devices said they can do video: left alone, not reported. */
    NotYet,
    NotPeer,
    NotEncrypted,
    OtherSource,
    Second,
}

/**
 * docs/client.md "Who counts in the room": the broker mints every identity as `account:device` and could put anyone
 * into the room, so only the call's peer — its known device once there is one — moves the call, and only one microphone and
 * one camera of it, both with frame encryption, are ever taken.
 */
internal static class TaoCallRoomPolicy
{
    internal static bool IsPeer(string? identity, string peerAccountId, string? peerDeviceId)
    {
        if (identity is null || !identity.StartsWith(peerAccountId + ":", StringComparison.Ordinal)) return false;
        var device = identity[(peerAccountId.Length + 1)..];
        return device.Length > 0 && (peerDeviceId is null || device == peerDeviceId);
    }

    /** <paramref name="held"/>: the sids already taken, by source. */
    internal static TaoCallVerdict Judge(TaoCallTrack track, bool isPeer, IReadOnlyDictionary<TaoCallSource, string> held, bool canVideo)
    {
        if (!isPeer) return TaoCallVerdict.NotPeer;
        if (!track.IsEncrypted) return TaoCallVerdict.NotEncrypted;
        if (track.Source == TaoCallSource.Other) return TaoCallVerdict.OtherSource;
        if (held.TryGetValue(track.Source, out var sid) && sid != track.Sid) return TaoCallVerdict.Second;
        return track.Source == TaoCallSource.Camera && !canVideo ? TaoCallVerdict.NotYet : TaoCallVerdict.Take;
    }
}

/**
 * One owner of one camera, from the tap that starts it to its release. Its steps run one after another; `StopAsync` does not
 * wait for them, and `FinishAsync` closes the capture once more after the last of them, so that a step that was under way
 * cannot leave the camera running.
 */
internal sealed class TaoCallCameraOwner(ITaoCallMedia media, string deviceId)
{
    private ITaoCallCamera? _camera;
    private ITaoCallRoom? _published;
    private string _deviceId = deviceId;
    private Task _last = Task.CompletedTask;

    internal bool IsStopped { get; private set; }
    internal ITaoCallPicture? Picture => _camera?.Picture;

    /** Starts or holds the capture, and publishes it to <paramref name="room"/> when there is one. */
    internal Task ApplyAsync(bool capturing, ITaoCallRoom? room) => StepAsync(async () =>
    {
        if (!capturing)
        {
            if (_camera is null) return;
            // The light goes out first: muting asks the network.
            await _camera.StopAsync();
            if (_published is not null) await _published.MuteCameraAsync();
            return;
        }
        _camera ??= media.CreateCamera(_deviceId);
        try
        {
            await _camera.StartAsync();
            CheckStopped();
            if (room is null) return;
            await room.PublishCameraAsync(_camera);
            _published = room;
            CheckStopped();
        }
        catch (TaoCallCameraRefusedException) { throw; } // Only the room says no.
        catch (Exception)
        {
            await _camera.StopAsync();
            throw;
        }
    });

    internal Task UseAsync(string deviceId)
    {
        _deviceId = deviceId;
        return StepAsync(async () => { if (_camera is not null) await _camera.UseAsync(deviceId); });
    }

    /** Releases the camera now, whatever else is under way. */
    internal async Task StopAsync()
    {
        IsStopped = true;
        if (_camera is not null) await _camera.StopAsync();
    }

    /** After <see cref="StopAsync"/> and the end of the room: waits for the step under way and closes what it opened. */
    internal async Task FinishAsync()
    {
        IsStopped = true;
        try { await _last; }
        catch (Exception) { /* Its own caller heard of it. */ }
        if (_camera is not null) await _camera.StopAsync();
        _camera = null;
    }

    private Task StepAsync(Func<Task> work)
    {
        var previous = _last;
        var step = RunAsync();
        _last = step;
        return step;

        async Task RunAsync()
        {
            try { await previous; }
            catch (Exception) { /* Its own caller heard of it. */ }
            CheckStopped();
            try { await work(); }
            finally { if (IsStopped && _camera is not null) await _camera.StopAsync(); }
        }
    }

    private void CheckStopped()
    {
        if (IsStopped) throw new OperationCanceledException();
    }
}
