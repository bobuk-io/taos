namespace TaoWindows;

/** The pictures of a call (docs/protocol.md "Video", docs/client.md "Video calls"), by the rules of TaoCallVideo.swift. */
internal sealed partial class TaoCallEngine
{
    /** In a call that can have video the other side may leave the room only to join it again. */
    internal static readonly TimeSpan PeerReturnWindow = TimeSpan.FromSeconds(8);
    private static readonly TimeSpan PeerReturnLook = TimeSpan.FromMilliseconds(500);
    internal static readonly TimeSpan CameraPermissionWait = TimeSpan.FromSeconds(3);
    private static readonly TimeSpan CameraPermissionLook = TimeSpan.FromMilliseconds(50);
    internal static readonly TimeSpan PictureLostGrace = TimeSpan.FromSeconds(5);
    internal static readonly TimeSpan NoticeTime = TimeSpan.FromSeconds(5);
    /** With no call screen for this long the camera is held: a screen that failed leaves no camera on behind it. */
    internal static readonly TimeSpan NoScreenGrace = TimeSpan.FromMilliseconds(700);

    private readonly Dictionary<TaoCallSource, string> _held = [];
    private readonly HashSet<string> _refused = new(StringComparer.Ordinal);
    private readonly HashSet<string> _strangers = new(StringComparer.Ordinal);
    private readonly HashSet<TaoCallPause> _pauses = [];
    private readonly HashSet<bool> _lost = [];
    private TaoCallCameraOwner? _camera;
    /** The person has the camera on, held or not. */
    private bool _wanted;
    /** The token or LiveKit's permission change lets this device publish its camera. */
    private bool _granted;
    private bool _asking;
    private bool _askedAgain;
    private bool _hadPeerPicture;
    private bool _saidUnsupported;
    private bool _refreshing;
    private int _screens;
    private string _cameraId = "";
    private Task _subscriptions = Task.CompletedTask;
    private CancellationTokenSource? _away;
    private CancellationTokenSource? _lostWait;
    private CancellationTokenSource? _noticeWait;
    private CancellationTokenSource? _screenWait;

    /** `server-info` lists `calls-video`. */
    internal bool ServerSupportsVideo { get; set; }
    internal TaoCallCameraAlert? CameraAlert { get; private set; }
    internal ITaoCallPicture? PeerPicture { get; private set; }
    internal ITaoCallPicture? OwnPicture { get; private set; }
    internal bool OffersCamera => Session is { OffersCamera: true } && _media.HasCamera;

    internal void ClearCameraAlert() { CameraAlert = null; Changed?.Invoke(); }

    // ---- the person's camera ----

    /** The camera button. The first time in a voice call it asks the broker, which makes the call a video call. */
    internal async Task SetCameraOnAsync(bool on)
    {
        if (Session is not { IsLive: true } current) return;
        if (!on) { TurnCameraOff(); return; }
        if (!OffersCamera || _wanted) return;
        if (!await _media.RequestCameraAsync())
        {
            CameraAlert = new(null);
            Changed?.Invoke();
            return;
        }
        if (Session is not { OffersCamera: true } now || now.Id != current.Id || _wanted) return;
        _askedAgain = false;
        if (_granted || now.Phase == TaoCallPhase.Calling) { BeginCamera(current.Id); return; }
        _wanted = true;
        Set(session => session with { Camera = TaoCallCameraState.Starting });
        if (!await AskForVideoAsync(current.Id))
        {
            if (IsLive(current.Id)) TurnCameraOff();
            return;
        }
        // Turned off again while the broker answered.
        if (IsLive(current.Id) && _wanted) BeginCamera(current.Id);
    }

    /** The devices menu's camera: now, and for the next calls. */
    internal void UseCamera(string deviceId)
    {
        _cameraId = deviceId;
        if (Session is not { } current || _camera is not { } camera) return;
        Forget(async () =>
        {
            try { await camera.UseAsync(deviceId); }
            catch (Exception error) { CameraFailed(current.Id, camera, error); }
        });
    }

    /** Holds the camera or lets it go on; it comes back only when the person had it on. */
    internal void PauseCamera(bool paused, TaoCallPause reason)
    {
        if (!(paused ? _pauses.Add(reason) : _pauses.Remove(reason))) return;
        if (Session is { IsLive: true }) Set(session => session with { IsCameraPaused = _wanted && _pauses.Count > 0 });
        SettleCamera();
    }

    /** A call screen came or went. */
    internal void ScreenChanged(bool shown)
    {
        _screens = Math.Max(0, _screens + (shown ? 1 : -1));
        _screenWait?.Cancel(); _screenWait = null;
        if (_screens > 0) { PauseCamera(false, TaoCallPause.NoScreen); return; }
        if (Session is not { IsLive: true }) return;
        _screenWait = After(NoScreenGrace, () => { if (_screens == 0) PauseCamera(true, TaoCallPause.NoScreen); });
    }

    /** Opens the camera for a call the person has just asked it for. */
    private void BeginCamera(string callId)
    {
        if (!IsLive(callId)) return;
        _wanted = true;
        _camera ??= new TaoCallCameraOwner(_media, _cameraId);
        Set(session => session with { Camera = TaoCallCameraState.Starting, IsCameraPaused = _pauses.Count > 0 });
        SettleCamera();
    }

    private void TurnCameraOff()
    {
        _wanted = false;
        OwnPicture = null;
        Set(session => session with { Camera = TaoCallCameraState.Off, IsCameraPaused = false });
        SettleCamera();
    }

    /** Brings the camera to what the call wants now: published once the other side is in the room and can show it. */
    private void SettleCamera()
    {
        if (Session is not { IsLive: true } current || _camera is not { } camera) return;
        var capturing = _wanted && _pauses.Count == 0;
        var ready = _granted && current.CanVideo && PeerInRoom is not null && _room is { IsConnected: true };
        var room = capturing && ready ? _room : null;
        Forget(async () =>
        {
            try
            {
                await camera.ApplyAsync(capturing, room);
                CameraSettled(current.Id, camera);
            }
            catch (Exception error) { CameraFailed(current.Id, camera, error); }
        });
    }

    private void CameraSettled(string callId, TaoCallCameraOwner camera)
    {
        if (!IsLive(callId) || !ReferenceEquals(_camera, camera) || !_wanted) return;
        var changed = !ReferenceEquals(OwnPicture, camera.Picture);
        OwnPicture = camera.Picture;
        Set(session => session with { Camera = TaoCallCameraState.On });
        if (changed) Changed?.Invoke();
    }

    private void CameraFailed(string callId, TaoCallCameraOwner camera, Exception error)
    {
        if (!IsLive(callId) || !ReferenceEquals(_camera, camera) || camera.IsStopped) return;
        if (error is TaoCallCameraRefusedException && !_askedAgain)
        {
            // A reconnect came back with a token without the camera: asking again is allowed.
            _askedAgain = true;
            _granted = false;
            Forget(async () =>
            {
                if (await AskForVideoAsync(callId)) SettleCamera();
                else GiveUpOnCamera(callId);
            });
            return;
        }
        _host.Note(TaoText.Get("call_note_camera", error.Message));
        GiveUpOnCamera(callId);
        Say(TaoCallNotice.VideoFailed);
    }

    private void GiveUpOnCamera(string callId)
    {
        if (!IsLive(callId)) return;
        TurnCameraOff();
        Release(TakeCameraAway());
    }

    /** Takes the camera out of the call; the caller stops it. */
    private TaoCallCameraOwner? TakeCameraAway()
    {
        var camera = _camera;
        _camera = null;
        _wanted = false;
        OwnPicture = null;
        return camera;
    }

    private void Release(TaoCallCameraOwner? camera)
    {
        if (camera is null) return;
        Forget(async () =>
        {
            try { await camera.StopAsync(); }
            finally { await camera.FinishAsync(); }
        });
    }

    /** The end of a call: Finish has taken the camera already. */
    private void ResetVideo()
    {
        foreach (var wait in new[] { _away, _lostWait, _noticeWait, _screenWait }) wait?.Cancel();
        _away = _lostWait = _noticeWait = _screenWait = null;
        _wanted = _granted = _asking = _askedAgain = _hadPeerPicture = _saidUnsupported = false;
        _pauses.Remove(TaoCallPause.NoScreen); // A locked PC outlives a call; a missing screen does not.
        _held.Clear(); _refused.Clear(); _strangers.Clear(); _lost.Clear();
        OwnPicture = null;
        PeerPicture = null;
        CameraAlert = null;
    }

    // ---- what the broker says about video ----

    /** <paramref name="grantsCamera"/>: it came with a token for this device, which allows the camera in a video call. */
    private void AdoptVideo(TaoCallInfo call, bool grantsCamera = false)
    {
        if (Session is not { } current || current.Id != call.CallId) return;
        var couldVideo = current.CanVideo;
        Set(session => session with
        {
            CallerVideo = session.CallerVideo || call.CallerVideo == true,
            CalleeVideo = session.CalleeVideo || call.CalleeVideo == true,
            Media = call.Media == TaoCalls.Video ? TaoCalls.Video : session.Media,
        });
        if (Session is not { } now) return;
        if (grantsCamera && now.Media == TaoCalls.Video && (now.IsOutgoing ? now.CallerVideo : now.CalleeVideo)) _granted = true;
        if (couldVideo || !now.CanVideo) return;
        ReviewTracks();
        SettleCamera();
    }

    /** The callee answered: a video call to an app without video goes on with voice. */
    private void VideoAnswerIsKnown(string callId)
    {
        if (_saidUnsupported || Session is not { IsOutgoing: true, IsVideoInvite: true, IsLive: true, CanVideo: false } current || current.Id != callId) return;
        _saidUnsupported = true;
        TurnCameraOff();
        Release(TakeCameraAway());
        Say(TaoCallNotice.PeerUnsupported);
    }

    /** Asks the broker for the camera, then waits for LiveKit's word in the room, or joins again with the answer's token. */
    private async Task<bool> AskForVideoAsync(string callId)
    {
        if (_asking) return false;
        _asking = true;
        var leftRoom = false;
        try
        {
            var answer = await _host.RequestVideoAsync(callId);
            if (!IsLive(callId)) return false;
            Set(session => session with { Revision = Math.Max(session.Revision, answer.Call.Revision) });
            AdoptVideo(answer.Call);
            if (answer.CameraGranted && await CameraPermissionCameAsync(callId)) return _granted = true;
            if (!IsLive(callId)) return false;
            leftRoom = true;
            try { await RejoinAsync(answer); }
            catch (Exception) when (IsLive(callId))
            {
                // The token lives a minute and the way to the room may have failed for a moment: once more.
                answer = await _host.RequestVideoAsync(callId);
                if (!IsLive(callId)) return false;
                await RejoinAsync(answer);
            }
            if (!IsLive(callId)) return false;
            return _granted = true;
        }
        catch (Exception error)
        {
            if (!IsLive(callId)) return false;
            if (leftRoom) Fail(callId, error.Message); // Out of the room for good: there is no call without one.
            else VideoRefused(callId, error);
            return false;
        }
        finally { _asking = false; }
    }

    private void VideoRefused(string callId, Exception error)
    {
        switch (TaoBrokerError.Of(error))
        {
            case "call_answered": Finish(callId, "answered_elsewhere", tellBroker: null); break;
            case "call_ended": Finish(callId, "hangup", tellBroker: null); break;
            case "video_unsupported": Say(TaoCallNotice.PeerUnsupported); break;
            default:
                _host.Note(TaoText.Get("call_note_video", error.Message));
                Say(TaoCallNotice.VideoFailed);
                break;
        }
    }

    private async Task<bool> CameraPermissionCameAsync(string callId)
    {
        var deadline = _time.Now + CameraPermissionWait;
        while (IsLive(callId))
        {
            if (_room is { MayPublishCamera: true }) return true;
            if (_time.Now >= deadline) return false;
            await _time.DelayAsync(CameraPermissionLook, CancellationToken.None);
        }
        return false;
    }

    /** Leaves the room and joins it again: the microphone goes first; a camera that runs starts anew in the new room. */
    private async Task RejoinAsync(TaoCallJoin join)
    {
        if (Session is not { } current) return;
        var camera = _camera;
        _camera = null;
        OwnPicture = null;
        if (camera is not null) await camera.StopAsync();
        LeaveRoom();
        if (camera is not null) await camera.FinishAsync();
        if (!IsLive(current.Id)) return;
        await JoinRoomAsync(join, recording: !current.IsMicrophoneUnavailable);
        if (IsLive(current.Id) && _wanted && _camera is null) BeginCamera(current.Id);
    }

    // ---- the peer's tracks ----

    /** Subscribes to what the rule takes and to nothing else; the refusal is said to LiveKit too. */
    private void ReviewTracks()
    {
        if (_room is not { } room || Session is not { IsLive: true } current) return;
        var tracks = room.Tracks.OrderBy(track => track.Sid, StringComparer.Ordinal).ToList();
        var present = tracks.Where(track => IsPeer(track.Identity)).Select(track => track.Sid).ToHashSet(StringComparer.Ordinal);
        foreach (var source in _held.Where(held => !present.Contains(held.Value)).Select(held => held.Key).ToList()) _held.Remove(source);
        var wishes = new List<(string Sid, bool Taken)>();
        foreach (var track in tracks)
        {
            var verdict = TaoCallRoomPolicy.Judge(track, IsPeer(track.Identity), _held, current.CanVideo);
            if (verdict == TaoCallVerdict.Take) _held[track.Source] = track.Sid;
            else if (verdict != TaoCallVerdict.NotYet && _refused.Add(track.Sid)) _host.Note(TaoText.Get(verdict switch
            {
                TaoCallVerdict.NotPeer => "call_note_track_stranger",
                TaoCallVerdict.NotEncrypted => "call_note_track_open",
                TaoCallVerdict.Second => "call_note_track_second",
                _ => "call_note_track_other",
            }));
            wishes.Add((track.Sid, verdict == TaoCallVerdict.Take));
        }
        var previous = _subscriptions;
        // In order: "not yet" must not overtake the "take" that follows it.
        _subscriptions = SubscribeAsync();

        async Task SubscribeAsync()
        {
            await previous;
            foreach (var (sid, taken) in wishes)
            {
                try { await room.SetSubscribedAsync(sid, taken); }
                catch (Exception) { /* The track or the room is gone; the next look says it again. */ }
            }
        }
    }

    private void TracksChanged(string callId)
    {
        if (!IsLive(callId)) return;
        ReviewTracks();
        ShowPeerMicrophone(afterGrace: false);
        ShowPeerCamera();
    }

    private void ShowPeerCamera()
    {
        // A peer that is away for a moment keeps its place on the screen.
        if (_room is not { } room || Session is not { IsLive: true, IsPeerAway: false } current) return;
        var track = _held.TryGetValue(TaoCallSource.Camera, out var sid) ? room.Tracks.FirstOrDefault(track => track.Sid == sid) : null;
        var picture = track is { IsMuted: false } ? room.PictureOf(track.Sid) : null;
        var state = track is null ? TaoCallPeerCamera.None
            : track.IsMuted ? TaoCallPeerCamera.Off
            : picture is not null ? TaoCallPeerCamera.On
            // Published and not here yet: what shows stays.
            : current.PeerCamera == TaoCallPeerCamera.On ? TaoCallPeerCamera.Off : current.PeerCamera;
        var changed = !ReferenceEquals(PeerPicture, picture);
        PeerPicture = picture;
        Set(session => session with { PeerCamera = state });
        if (changed) Changed?.Invoke();
        if (state != TaoCallPeerCamera.On || _hadPeerPicture) return;
        _hadPeerPicture = true;
        if (!current.IsVideoInvite && current.Camera == TaoCallCameraState.Off) Say(TaoCallNotice.PeerStarted);
    }

    // ---- the connection ----

    /** The peer is in the room: it is back, if it was away. A video call's caller asks at once whether it can do video. */
    private void PeerIsBack()
    {
        _away?.Cancel(); _away = null;
        Set(session => session with { IsPeerAway = false });
        if (_saidUnsupported || _refreshing || Session is not { IsOutgoing: true, IsVideoInvite: true, CanVideo: false }) return;
        _refreshing = true;
        Forget(async () =>
        {
            try { await RefreshAsync(); }
            finally { _refreshing = false; }
        });
    }

    /** The peer left the room of a call that can have video: the broker is asked, since a peer that hung up leaves the same way. */
    private void WaitForPeer(string callId)
    {
        if (Session is not { IsPeerAway: false }) return;
        PeerPicture = null;
        Set(session => session with { IsPeerAway = true, PeerCamera = session.PeerCamera == TaoCallPeerCamera.On ? TaoCallPeerCamera.Off : session.PeerCamera });
        _away?.Cancel();
        var away = _away = new CancellationTokenSource();
        var deadline = _time.Now + PeerReturnWindow;
        Forget(async () =>
        {
            while (_time.Now < deadline)
            {
                await RefreshAsync();
                if (away.IsCancellationRequested || !IsLive(callId)) return;
                await _time.DelayAsync(PeerReturnLook, away.Token);
            }
            if (IsLive(callId) && Session is { IsPeerAway: true }) Finish(callId, "hangup", tellBroker: "hangup");
        });
    }

    private void ConnectionChanged(string callId, bool connected)
    {
        if (!IsLive(callId)) return;
        NoteLost(callId, own: true, !connected);
        if (!connected) return;
        // A full reconnect names the participants and their tracks anew, without an event for each.
        LookIntoRoom(callId);
        TracksChanged(callId);
        SettleCamera();
    }

    private void QualityChanged(string callId, string? identity, bool lost)
    {
        if (IsLive(callId) && (identity is null || IsPeer(identity))) NoteLost(callId, own: identity is null, lost);
    }

    private void NoteLost(string callId, bool own, bool lost)
    {
        if (lost) _lost.Add(own); else _lost.Remove(own);
        if (_lost.Count == 0)
        {
            _lostWait?.Cancel(); _lostWait = null;
            Set(session => session with { IsPicturePaused = false });
            return;
        }
        _lostWait ??= After(PictureLostGrace, () => { if (IsLive(callId)) Set(session => session with { IsPicturePaused = true }); });
    }

    private void Say(TaoCallNotice notice)
    {
        if (Session is not { IsLive: true }) return;
        Set(session => session with { Notice = notice });
        _noticeWait?.Cancel();
        _noticeWait = After(NoticeTime, () => Set(session => session with { Notice = TaoCallNotice.None }));
    }
}
