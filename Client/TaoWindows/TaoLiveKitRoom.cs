using System.Runtime.InteropServices;

namespace TaoWindows;

/**
 * One LiveKit room through livekit-ffi (docs/windows-calls.md), by the rules of TaoCallRoom.cs. All of its
 * state lives on the thread that made it, the window's; the library's events are posted there. What it never does:
 *
 * - hear a track the engine did not take: nothing is subscribed by itself, a track that comes unasked is given back, and
 *   only a voice let into the mixer reaches the speaker;
 * - take or send anything without frame encryption: an open track is refused, and this side's frames start only after the
 *   library said that the track is published, which is after it put the encryption on the sender;
 * - keep a device open once it is disposed of.
 */
internal sealed class TaoLiveKitRoom : ITaoCallRoom
{
    internal static readonly TimeSpan ConnectWait = TimeSpan.FromSeconds(20);
    /** Somebody who is not back this long after this side's own reconnect has left. */
    internal static readonly TimeSpan ReturnWait = TimeSpan.FromSeconds(5);
    /** A track that sent this long without one frame that could be opened has another key. */
    internal static readonly TimeSpan DecryptionWait = TimeSpan.FromSeconds(10);
    private const ulong DecryptionPackets = 20;

    // RoomEvent's numbers that TaoLiveKitOwned does not have.
    private const int ParticipantDisconnected = 3, TrackUnpublished = 8, TrackUnsubscribed = 10, TrackMuted = 12, TrackUnmuted = 13, Quality = 20,
        Disconnected = 22, Reconnecting = 23, Reconnected = 24, EncryptionState = 25, EndOfEvents = 26, ParticipantsUpdated = 38, PermissionChanged = 41, Republished = 45;
    private const int RoomDeleted = 5, RoomClosed = 10;
    private const int EncryptionOk = 1, EncryptionFailed = 2;

    /** Somebody else's track. */
    private sealed class Remote(TaoLiveKitHandle publication, string sid, string identity, TaoCallSource source, bool isEncrypted)
    {
        internal TaoLiveKitHandle Publication => publication;
        internal string Sid => sid;
        internal string Identity => identity;
        internal TaoCallSource Source => source;
        internal bool IsEncrypted => isEncrypted;
        internal bool IsMuted { get; set; }
        /** The engine took it. */
        internal bool IsWanted { get; set; }
        internal TaoLiveKitHandle? Track { get; set; }
        internal TaoLiveKitHandle? Stream { get; set; }
        internal ITaoCallPictureSink? Picture { get; set; }
    }

    /** This side's microphone or camera as LiveKit has it. */
    private sealed class Own(TaoLiveKitHandle source, TaoLiveKitHandle track)
    {
        internal TaoLiveKitHandle Source => source;
        internal TaoLiveKitHandle Track => track;
        internal TaoLiveKitHandle? Publication { get; set; }
        internal bool IsMuted { get; set; }
    }

    private readonly TaoLiveKitClient _client;
    private readonly ITaoCallDevices _devices;
    private readonly ITaoCallRoomListener _listener;
    private readonly SynchronizationContext? _thread = SynchronizationContext.Current;
    private readonly CancellationTokenSource _closing = new();
    private readonly SemaphoreSlim _microphoneStep = new(1, 1);
    private readonly SemaphoreSlim _cameraStep = new(1, 1);
    private readonly List<TaoLiveKitHandle> _participants = [];
    private readonly List<string> _others = [];
    private readonly HashSet<string> _away = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Remote> _remotes = new(StringComparer.Ordinal);
    private readonly HashSet<string> _decrypted = new(StringComparer.Ordinal);
    private readonly TaoCallMixer _mixer;
    private readonly TaoCallFramer _heard;
    private readonly object _sending = new();

    private ITaoCallSound? _sound;
    private TaoLiveKitEcho? _echo;
    private TaoLiveKitHandle? _room;
    private TaoLiveKitHandle? _me;
    private Own? _microphone;
    private Own? _camera;
    private ITaoCallFrames? _cameraFrames;
    private string _microphoneId = "", _speakerId = "";
    private bool _recording;
    private bool _closed;
    private bool _over;
    private TaskCompletionSource _steady = Done();
    // Read on the devices' threads, under _sending: zero means that nothing may be sent.
    private ulong _microphoneSource, _cameraSource;

    internal TaoLiveKitRoom(TaoLiveKitClient client, ITaoCallDevices devices, ITaoCallRoomListener listener)
    {
        _client = client;
        _devices = devices;
        _listener = listener;
        _mixer = new TaoCallMixer(frame => _echo?.Played(frame));
        _heard = new TaoCallFramer(TaoLiveKitRequests.FrameSamples, SendSound);
        client.Broke += LibraryBroke;
    }

    public bool IsConnected => _room is not null && !_closed && !_over && _steady.Task.IsCompleted;
    public string? OwnIdentity { get; private set; }
    public IReadOnlyList<string> Others => _others;
    public IReadOnlyList<TaoCallTrack> Tracks => _remotes.Values
        .Select(remote => new TaoCallTrack(remote.Sid, remote.Identity, remote.Source, remote.IsEncrypted, remote.IsMuted, remote.IsWanted && remote.Stream is not null)).ToList();
    public bool MayPublishCamera { get; private set; }
    public bool HasOwnMicrophone => _microphone is { Publication: not null, IsMuted: false } && _recording;

    private static TaskCompletionSource Done()
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        done.SetResult();
        return done;
    }

    private void Post(Action work)
    {
        if (_thread is null) work();
        else _thread.Post(_ => work(), null);
    }

    private void CheckOpen()
    {
        if (_closed || _over) throw new OperationCanceledException("The room is closed.");
    }

    // ---- joining ----

    public async Task ConnectAsync(TaoCallRoomOptions options)
    {
        CheckOpen();
        if (_room is not null) throw new InvalidOperationException("The room was joined already.");
        (_microphoneId, _speakerId) = (options.MicrophoneId, options.SpeakerId);
        var joining = _client.CallAsync(id => TaoLiveKitRequests.Connect(id, options.Url, options.Token, options.SharedKey));
        if (await Task.WhenAny(joining, Task.Delay(ConnectWait, _closing.Token)) != joining)
        {
            LeaveWhenJoined(joining);
            CheckOpen();
            throw new TimeoutException(TaoText.Get("call_room_silent"));
        }
        var joined = await joining;
        if (_closed) LeaveJoined(joined);
        CheckOpen();
        if (joined.Message(3) is not { } result) throw new InvalidOperationException(joined.Text(2) ?? TaoText.Get("call_room_refused"));
        Adopt(result);

        var sound = _sound = _devices.CreateSound();
        sound.Lost = capture => Post(() => SoundLost(capture));
        _echo = new TaoLiveKitEcho(_client);
        await OpenSpeakerAsync();
        CheckOpen();
        if (!options.PublishMicrophone) return;
        // Allowed, yet it would not open: the engine sees it in HasOwnMicrophone and says so.
        try { await SetMicrophoneAsync(true); }
        catch (Exception) when (!_closed && !_over) { }
    }

    /** ConnectCallback.Result { room 1, local_participant 2, participants 3* { participant 1, publications 2* } }. */
    private void Adopt(TaoProtoMessage result)
    {
        _room = _client.Own(result.Message(1)?.Handle ?? 0);
        var me = result.Message(2);
        _me = _client.Own(me?.Handle ?? 0);
        OwnIdentity = me?.Message(2)?.Text(3);
        ReadPermission(me?.Message(2)?.Message(11));
        foreach (var entry in result.Messages(3))
        {
            var identity = Join(entry.Message(1));
            if (identity is null) continue;
            foreach (var publication in entry.Messages(2)) AddTrack(identity, publication);
        }
        _client.Listen(_room.Id, Receive);
        // Without it the library closes the room again after 15 seconds; no event comes before it.
        _client.Send(TaoLiveKitRequests.Ready(_room.Id));
    }

    /** OwnedParticipant { handle 1, info 2 { identity 3 } }. */
    private string? Join(TaoProtoMessage? participant)
    {
        if (participant is null) return null;
        _participants.Add(_client.Own(participant.Handle));
        if (participant.Message(2)?.Text(3) is not { Length: > 0 } identity) return null;
        _away.Remove(identity);
        if (!_others.Contains(identity)) _others.Add(identity);
        return identity;
    }

    private void LeaveWhenJoined(Task<TaoProtoMessage> joining) => _ = joining.ContinueWith(late => LeaveJoined(late.Result),
        CancellationToken.None, TaskContinuationOptions.OnlyOnRanToCompletion, TaskScheduler.Default);

    /** A room that came after nobody wanted it any more. */
    private void LeaveJoined(TaoProtoMessage joined)
    {
        if (joined.Message(3) is not { } result) return;
        var owned = new List<TaoLiveKitHandle> { _client.Own(result.Message(2)?.Handle ?? 0) };
        foreach (var entry in result.Messages(3))
        {
            owned.Add(_client.Own(entry.Message(1)?.Handle ?? 0));
            owned.AddRange(entry.Messages(2).Select(publication => _client.Own(publication.Handle)));
        }
        _ = LeaveAsync(_client, _client.Own(result.Message(1)?.Handle ?? 0), owned);
    }

    private static async Task LeaveAsync(TaoLiveKitClient client, TaoLiveKitHandle room, List<TaoLiveKitHandle> owned)
    {
        try { await client.CallAsync(id => TaoLiveKitRequests.Disconnect(id, room.Id)).WaitAsync(TimeSpan.FromSeconds(5)); }
        catch (Exception) { /* The server drops a client that is silent. */ }
        foreach (var handle in owned) handle.Dispose();
        room.Dispose();
    }

    // ---- what happens in the room ----

    /** On the client's thread: takes over what an event owns, then leaves the rest to the room's own thread. */
    private void Receive(TaoProtoMessage message)
    {
        if (message.Message(TaoLiveKitOwned.DataReceived) is { } data)
        {
            // DataPacketReceived { kind 1, identity 2, user 4 { data 1 { handle 1, data 2 { ptr 1, len 2 } }, topic 2 } }.
            if (data.Message(4) is not { } user || user.Message(1) is not { } buffer) return;
            using var owned = _client.Own(buffer.Handle);
            if (buffer.Message(2) is not { } info || info.UInt(2) is not (> 0 and <= TaoCallData.MaxPacketBytes)) return;
            var packet = new byte[info.Int(2)];
            Marshal.Copy(TaoLiveKitClient.Pointer(info.UInt(1)), packet, 0, packet.Length);
            var (identity, topic) = (data.Text(2) ?? "", user.Text(2) ?? "");
            Post(() => DataCame(identity, topic, packet));
            return;
        }
        Post(() =>
        {
            if (_closed) { TaoLiveKitOwned.DropAll(_client.Native, message); return; }
            try { Handle(message); }
            catch (InvalidOperationException) { /* The library refused: a track that could not be opened stays silent. */ }
        });
    }

    private void DataCame(string identity, string topic, byte[] packet)
    {
        if (_closed || _over) return;
        // A packet sealed by an Apple client names nobody. It opens under its sender's identity alone, so each is offered.
        foreach (var sender in identity.Length > 0 ? [identity] : _others.ToList()) _listener.Received(sender, topic, packet);
    }

    private void Handle(TaoProtoMessage message)
    {
        if (message.Message(TaoLiveKitOwned.ParticipantConnected) is { } came)
        {
            if (Join(came.Message(1)) is { } identity) _listener.Joined(identity);
        }
        else if (message.Message(ParticipantDisconnected) is { } gone) Leave(gone.Text(1) ?? "");
        else if (message.Message(TaoLiveKitOwned.TrackPublished) is { } published)
        {
            AddTrack(published.Text(1) ?? "", published.Message(2));
            _listener.TracksChanged();
        }
        else if (message.Message(TrackUnpublished) is { } unpublished)
        {
            if (_remotes.Remove(unpublished.Text(2) ?? "", out var remote)) Release(remote, publication: true);
            _listener.TracksChanged();
        }
        else if (message.Message(TaoLiveKitOwned.TrackSubscribed) is { } subscribed)
        {
            TrackCame(subscribed.Message(2));
            _listener.TracksChanged();
        }
        else if (message.Message(TrackUnsubscribed) is { } unsubscribed)
        {
            if (_remotes.TryGetValue(unsubscribed.Text(2) ?? "", out var remote)) Release(remote, publication: false);
            _listener.TracksChanged();
        }
        else if (message.Message(TrackMuted) is { } muted) SetMuted(muted.Text(2), true);
        else if (message.Message(TrackUnmuted) is { } unmuted) SetMuted(unmuted.Text(2), false);
        else if (message.Message(Quality) is { } quality)
        {
            var identity = quality.Text(1);
            _listener.QualityChanged(identity == OwnIdentity ? null : identity, quality.Int(2) == 3);
        }
        else if (message.Message(EncryptionState) is { } encryption) EncryptionChanged(encryption.Text(1) ?? "", encryption.Int(2));
        else if (message.Message(ParticipantsUpdated) is { } updated)
        {
            foreach (var info in updated.Messages(1))
                if (info.Text(3) == OwnIdentity && info.Message(11) is { } permission) ReadPermission(permission);
        }
        else if (message.Message(PermissionChanged) is { } changed)
        {
            if (changed.Text(1) == OwnIdentity) ReadPermission(changed.Message(2));
        }
        else if (message.Has(Reconnecting)) ConnectionLost();
        else if (message.Has(Reconnected)) ConnectionCameBack();
        else if (message.Message(Disconnected) is { } end) RoomEnded(end.Int(1));
        else if (message.Has(EndOfEvents)) RoomEnded(0);
        // Republished (45) needs nothing: the sender keeps its track and publication, and frames wait for Reconnected.
    }

    /** ParticipantPermission { can_publish 2, can_publish_sources 9* }: without a list every source is allowed. */
    private void ReadPermission(TaoProtoMessage? permission)
    {
        var sources = permission?.Ints(9) ?? [];
        MayPublishCamera = permission is not null && permission.Bool(2) && (sources.Count == 0 || sources.Contains(1));
    }

    private void Leave(string identity)
    {
        foreach (var remote in _remotes.Values.Where(remote => remote.Identity == identity).ToList())
        {
            _remotes.Remove(remote.Sid);
            Release(remote, publication: true);
        }
        _decrypted.Remove(identity);
        // On a full reconnect of this side everybody "leaves" first: that is not said until it is known who is not back.
        if (!_steady.Task.IsCompleted) { _away.Add(identity); return; }
        if (_others.Remove(identity)) _listener.Left(identity);
    }

    private void ConnectionLost()
    {
        if (!_steady.Task.IsCompleted) return;
        _steady = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        ShowSources();
        _listener.ConnectionChanged(false);
    }

    private void ConnectionCameBack()
    {
        if (_steady.Task.IsCompleted) return;
        _steady.SetResult();
        ShowSources();
        _listener.ConnectionChanged(true);
        if (_away.Count > 0) _ = SayWhoIsGoneAsync();
    }

    private async Task SayWhoIsGoneAsync()
    {
        try { await Task.Delay(ReturnWait, _closing.Token); }
        catch (OperationCanceledException) { return; }
        SayWhoIsGone();
    }

    internal void SayWhoIsGone()
    {
        if (_closed || _over || !_steady.Task.IsCompleted) return; // Away again: the next return looks.
        foreach (var identity in _away.ToList())
        {
            _away.Remove(identity);
            if (_others.Remove(identity)) _listener.Left(identity);
        }
    }

    private void RoomEnded(int reason)
    {
        if (_closed || _over) return;
        _over = true;
        CloseDevices();
        _listener.Disconnected(reason switch
        {
            RoomDeleted or RoomClosed => TaoText.Get("call_room_closed"),
            2 => TaoText.Get("call_room_duplicate"),
            4 => TaoText.Get("call_room_removed"),
            _ => TaoText.Get("call_room_lost"),
        }, reason is RoomDeleted or RoomClosed);
    }

    private void LibraryBroke() => Post(() => RoomEnded(0));

    // ---- the others' tracks ----

    /** OwnedTrackPublication { handle 1, info 2 { sid 1, kind 3, source 4, muted 9, encryption_type 11 } }. */
    private void AddTrack(string identity, TaoProtoMessage? publication)
    {
        if (publication is null) return;
        var handle = _client.Own(publication.Handle);
        if (publication.Message(2) is not { } info || info.Text(1) is not { Length: > 0 } sid || identity.Length == 0) { handle.Dispose(); return; }
        if (_remotes.Remove(sid, out var earlier)) Release(earlier, publication: true);
        var source = (info.Int(3), info.Int(4)) switch
        {
            (1, 2) => TaoCallSource.Microphone,
            (2, 1) => TaoCallSource.Camera,
            _ => TaoCallSource.Other,
        };
        _remotes[sid] = new Remote(handle, sid, identity, source, info.Int(11) == TaoCallEncryption.Gcm) { IsMuted = info.Bool(9) };
    }

    public Task SetSubscribedAsync(string sid, bool subscribed)
    {
        CheckOpen();
        if (!_remotes.TryGetValue(sid, out var remote)) return Task.CompletedTask;
        if (subscribed && (!remote.IsEncrypted || remote.Source == TaoCallSource.Other)) throw new InvalidOperationException("Only an encrypted microphone or camera is taken.");
        if (remote.IsWanted == subscribed) return Task.CompletedTask; // Nothing is subscribed before it is asked for.
        remote.IsWanted = subscribed;
        if (!subscribed) Release(remote, publication: false);
        _client.Send(TaoLiveKitRequests.SetSubscribed(remote.Publication.Id, subscribed));
        return Task.CompletedTask;
    }

    /** OwnedTrack { handle 1, info 2 { sid 1, kind 3 } }: only now is it decoded, and only when it was asked for. */
    private void TrackCame(TaoProtoMessage? track)
    {
        if (track is null) return;
        var handle = _client.Own(track.Handle);
        if (!_remotes.TryGetValue(track.Message(2)?.Text(1) ?? "", out var remote) || !remote.IsWanted || !remote.IsEncrypted)
        {
            handle.Dispose();
            if (remote is not null) _client.Send(TaoLiveKitRequests.SetSubscribed(remote.Publication.Id, false));
            return;
        }
        Release(remote, publication: false);
        remote.Track = handle;
        if (remote.Source == TaoCallSource.Microphone)
        {
            var stream = _client.Own(_client.Ask(TaoLiveKitRequests.NewAudioStream(handle.Id), TaoLiveKitRequests.AudioStreamReply).Message(1)?.Handle ?? 0);
            remote.Stream = stream;
            var voice = stream.Id;
            _mixer.Allow(voice);
            _client.ListenToSound(voice, samples => _mixer.Add(voice, samples));
        }
        else
        {
            var picture = _devices.CreatePicture();
            picture.SizeChanged = () => Post(() => { if (!_closed && !_over) _listener.TracksChanged(); });
            var stream = _client.Own(_client.Ask(TaoLiveKitRequests.NewVideoStream(handle.Id), TaoLiveKitRequests.VideoStreamReply).Message(1)?.Handle ?? 0);
            remote.Stream = stream;
            remote.Picture = picture;
            _client.ListenToPicture(stream.Id, picture.Show);
        }
        _ = WatchDecryptionAsync(remote, handle);
    }

    private void Release(Remote remote, bool publication)
    {
        if (remote.Stream is { } stream)
        {
            _mixer.Remove(stream.Id);
            _client.ForgetStream(stream.Id);
            stream.Dispose();
        }
        remote.Track?.Dispose();
        (remote.Stream, remote.Track, remote.Picture) = (null, null, null);
        if (publication) remote.Publication.Dispose();
    }

    private void SetMuted(string? sid, bool muted)
    {
        if (sid is null || !_remotes.TryGetValue(sid, out var remote)) return; // This side's own is known here already.
        remote.IsMuted = muted;
        _listener.TracksChanged();
    }

    public ITaoCallPicture? PictureOf(string sid) => _remotes.TryGetValue(sid, out var remote) && remote.IsWanted ? remote.Picture : null;

    // ---- the encryption ----

    private void EncryptionChanged(string identity, int state)
    {
        if (state == EncryptionOk) { _decrypted.Add(identity); return; }
        if (state == EncryptionFailed && identity == OwnIdentity) _listener.EncryptionFailed(TaoText.Get("call_encryption_own"));
    }

    /**
     * With the parameters all clients share (no failure tolerance) the library drops a frame that does not open and says
     * nothing. So a taken track that is not muted and brings packets, yet never one frame that opened, ends in an error here.
     */
    private async Task WatchDecryptionAsync(Remote remote, TaoLiveKitHandle track)
    {
        try
        {
            while (true)
            {
                await Task.Delay(DecryptionWait, _closing.Token);
                if (_closed || _over || !ReferenceEquals(remote.Track, track) || _decrypted.Contains(remote.Identity)) return;
                if (remote.IsMuted) continue;
                var stats = await _client.CallAsync(id => TaoLiveKitRequests.Stats(id, track.Id)).WaitAsync(_closing.Token);
                if (CheckDecryption(remote.Identity, stats)) return;
            }
        }
        catch (Exception) { /* The track or the room is gone. */ }
    }

    /** GetStatsCallback { stats 3* { inbound_rtp 4 { received 3 { packets_received 1 } } } }; true when it was reported. */
    internal bool CheckDecryption(string identity, TaoProtoMessage stats)
    {
        if (_closed || _over || _decrypted.Contains(identity)) return false;
        var packets = stats.Messages(3).Select(entry => entry.Message(4)?.Message(3)?.UInt(1) ?? 0).DefaultIfEmpty(0UL).Max();
        if (packets < DecryptionPackets) return false;
        _listener.EncryptionFailed(TaoText.Get("call_encryption_key"));
        return true;
    }

    // ---- this side's sound ----

    private async Task OpenSpeakerAsync()
    {
        if (_sound is not { } sound) return;
        try { await sound.OpenSpeakerAsync(_speakerId, _mixer.Fill); }
        catch (Exception) when (_speakerId.Length > 0 && !_closed) { await sound.OpenSpeakerAsync("", _mixer.Fill); } // It was unplugged.
        NoteDelay();
    }

    private async Task OpenMicrophoneAsync()
    {
        if (_sound is not { } sound) throw new InvalidOperationException("The room is not joined.");
        _recording = false;
        _heard.Clear();
        try { await sound.OpenMicrophoneAsync(_microphoneId, samples => _heard.Add(samples)); }
        catch (Exception) when (_microphoneId.Length > 0 && !_closed) { await sound.OpenMicrophoneAsync("", samples => _heard.Add(samples)); }
        if (_closed || _over) { sound.CloseMicrophone(); CheckOpen(); }
        _recording = true;
        NoteDelay();
    }

    private void NoteDelay()
    {
        if (_closed || _over || _sound is not { } sound) return;
        try { _echo?.SetDelay(sound.DelayMilliseconds); }
        catch (Exception) { /* A guess only: the canceller finds the delay itself. */ }
    }

    public async Task SetMicrophoneAsync(bool on)
    {
        // Off is at once: whatever is under way, nothing more is sent and the device closes.
        if (!on) StopRecording();
        await _microphoneStep.WaitAsync(_closing.Token);
        try
        {
            CheckOpen();
            if (!on)
            {
                StopRecording();
                if (_microphone is { IsMuted: false } own) { own.IsMuted = true; _client.Send(TaoLiveKitRequests.Mute(own.Track.Id, true)); }
                ShowSources();
                return;
            }
            if (!_recording) await OpenMicrophoneAsync();
            try
            {
                if (_microphone is { } known)
                {
                    if (known.IsMuted) { known.IsMuted = false; _client.Send(TaoLiveKitRequests.Mute(known.Track.Id, false)); }
                }
                else
                {
                    var source = _client.Own(_client.Ask(TaoLiveKitRequests.NewAudioSource(), TaoLiveKitRequests.AudioSourceReply).Message(1)?.Handle ?? 0);
                    var track = _client.Own(_client.Ask(TaoLiveKitRequests.NewAudioTrack("microphone", source.Id), TaoLiveKitRequests.AudioTrackReply).Message(1)?.Handle ?? 0);
                    _microphone = await PublishAsync(new Own(source, track), id => TaoLiveKitRequests.PublishMicrophone(id, Me, track.Id));
                }
                ShowSources();
            }
            catch (Exception) { StopRecording(); throw; }
        }
        finally { _microphoneStep.Release(); }
    }

    private void StopRecording()
    {
        lock (_sending) _microphoneSource = 0;
        _recording = false;
        _sound?.CloseMicrophone();
    }

    /** On the microphone's thread. */
    private void SendSound(short[] frame)
    {
        try
        {
            _echo?.Clean(frame);
            lock (_sending)
            {
                if (_microphoneSource == 0) return;
                var pinned = GCHandle.Alloc(frame, GCHandleType.Pinned);
                // The library has copied the samples when it answers; the event that follows is awaited by nobody.
                try { _client.Send(TaoLiveKitRequests.CaptureAudio(_client.NextId(), _microphoneSource, pinned.AddrOfPinnedObject(), frame.Length)); }
                finally { pinned.Free(); }
            }
        }
        catch (Exception) { /* One frame, or the room is going away. */ }
    }

    public async Task UseMicrophoneAsync(string deviceId)
    {
        _microphoneId = deviceId;
        await _microphoneStep.WaitAsync(_closing.Token);
        try { if (_recording) await OpenMicrophoneAsync(); }
        finally { _microphoneStep.Release(); }
    }

    public Task UseSpeakerAsync(string deviceId)
    {
        _speakerId = deviceId;
        return _closed || _over ? Task.CompletedTask : OpenSpeakerAsync();
    }

    /** A headset was pulled out: Windows' own device takes over, once. */
    private async void SoundLost(bool capture)
    {
        if (_closed || _over) return;
        try
        {
            if (capture) await UseMicrophoneAsync("");
            else await UseSpeakerAsync("");
        }
        catch (Exception)
        {
            if (!capture || _closed || _over) return;
            // The other side sees a microphone that is off instead of one that says nothing.
            try { await SetMicrophoneAsync(false); }
            catch (Exception) { }
        }
    }

    // ---- this side's camera ----

    private ulong Me => _me?.Id ?? throw new InvalidOperationException("The room is not joined.");

    public async Task PublishCameraAsync(ITaoCallCamera camera)
    {
        if (camera is not ITaoCallFrames frames) throw new ArgumentException("Not a camera of this media layer.", nameof(camera));
        await _cameraStep.WaitAsync(_closing.Token);
        try
        {
            await _steady.Task.WaitAsync(ConnectWait, _closing.Token);
            CheckOpen();
            if (!MayPublishCamera) throw new TaoCallCameraRefusedException();
            if (_camera is { } known)
            {
                if (known.IsMuted) { known.IsMuted = false; _client.Send(TaoLiveKitRequests.Mute(known.Track.Id, false)); }
            }
            else
            {
                var source = _client.Own(_client.Ask(TaoLiveKitRequests.NewVideoSource(1280, 720), TaoLiveKitRequests.VideoSourceReply).Message(1)?.Handle ?? 0);
                var track = _client.Own(_client.Ask(TaoLiveKitRequests.NewVideoTrack("camera", source.Id), TaoLiveKitRequests.VideoTrackReply).Message(1)?.Handle ?? 0);
                _camera = await PublishAsync(new Own(source, track), id => TaoLiveKitRequests.PublishCamera(id, Me, track.Id));
            }
            if (_cameraFrames is not null && !ReferenceEquals(_cameraFrames, frames)) _cameraFrames.Frame = null;
            _cameraFrames = frames;
            frames.Frame = SendPicture;
            ShowSources();
        }
        finally { _cameraStep.Release(); }
    }

    public async Task MuteCameraAsync()
    {
        lock (_sending) _cameraSource = 0;
        await _cameraStep.WaitAsync(_closing.Token);
        try
        {
            if (_cameraFrames is not null) _cameraFrames.Frame = null;
            _cameraFrames = null;
            if (_camera is { IsMuted: false } own) { own.IsMuted = true; _client.Send(TaoLiveKitRequests.Mute(own.Track.Id, true)); }
            ShowSources();
        }
        finally { _cameraStep.Release(); }
    }

    /** On the camera's thread. */
    private void SendPicture(byte[] pixels, int width, int height)
    {
        try
        {
            lock (_sending)
            {
                if (_cameraSource == 0) return;
                var pinned = GCHandle.Alloc(pixels, GCHandleType.Pinned);
                try
                {
                    var microseconds = System.Diagnostics.Stopwatch.GetTimestamp() / (System.Diagnostics.Stopwatch.Frequency / 1_000_000.0);
                    _client.Send(TaoLiveKitRequests.CaptureVideo(_cameraSource, pinned.AddrOfPinnedObject(), width, height, (long)microseconds, 0));
                }
                finally { pinned.Free(); }
            }
        }
        catch (Exception) { /* One frame, or the room is going away. */ }
    }

    // ---- both ----

    /**
     * Publishes once. It is not given up while the library is at it, because a track that came late would be a second sender;
     * only the end of the room ends the wait, and that takes the track with it.
     */
    private async Task<Own> PublishAsync(Own own, Func<ulong, byte[]> request)
    {
        try
        {
            await _steady.Task.WaitAsync(_closing.Token);
            var answer = await _client.CallAsync(request).WaitAsync(_closing.Token);
            // PublishTrackCallback { error 2 | publication 3 { handle 1, info 2 { encryption_type 11 } } }.
            if (answer.Message(3) is not { } publication)
            {
                var message = answer.Text(2) ?? TaoText.Get("call_track_refused");
                if (message.Contains("permission", StringComparison.OrdinalIgnoreCase)) throw new TaoCallCameraRefusedException();
                throw new InvalidOperationException(message);
            }
            own.Publication = _client.Own(publication.Handle);
            CheckOpen();
            if (publication.Message(2) is { } info && info.Int(11) == TaoCallEncryption.Gcm) return own;
            // Never sent a frame, and taken back: nothing of a call goes out open.
            var sid = publication.Message(2)?.Text(1) ?? "";
            await _client.CallAsync(id => TaoLiveKitRequests.Unpublish(id, Me, sid)).WaitAsync(_closing.Token);
            _listener.EncryptionFailed(TaoText.Get("call_encryption_open"));
            throw new InvalidOperationException(TaoText.Get("call_encryption_open"));
        }
        catch (Exception)
        {
            own.Publication?.Dispose();
            own.Track.Dispose();
            own.Source.Dispose();
            throw;
        }
    }

    /** What the devices' threads may send to now: nothing while the connection is being made again. */
    private void ShowSources()
    {
        var open = !_closed && !_over && _steady.Task.IsCompleted;
        lock (_sending)
        {
            _microphoneSource = open && _recording && _microphone is { Publication: not null, IsMuted: false } microphone ? microphone.Source.Id : 0;
            _cameraSource = open && _cameraFrames is not null && _camera is { Publication: not null, IsMuted: false } camera ? camera.Source.Id : 0;
        }
    }

    public async Task SendAsync(byte[] packet, string topic, string toIdentity)
    {
        CheckOpen();
        Task<TaoProtoMessage> sending;
        var pinned = GCHandle.Alloc(packet, GCHandleType.Pinned);
        // Copied when the request returns, which is before CallAsync first waits.
        try { sending = _client.CallAsync(id => TaoLiveKitRequests.PublishData(id, Me, pinned.AddrOfPinnedObject(), packet.Length, topic, toIdentity)); }
        finally { pinned.Free(); }
        var answer = await sending.WaitAsync(_closing.Token);
        if (answer.Text(2) is { } problem) throw new InvalidOperationException(problem);
    }

    // ---- the end ----

    /** The devices first, before anything that waits: when this returns the microphone is closed and nobody is heard. */
    private void CloseDevices()
    {
        lock (_sending) _microphoneSource = _cameraSource = 0;
        _recording = false;
        if (_cameraFrames is not null) _cameraFrames.Frame = null;
        _cameraFrames = null;
        _mixer.Clear();
        var sound = _sound;
        _sound = null;
        if (sound is not null) { sound.Lost = null; sound.Dispose(); }
        _echo?.Dispose();
        _echo = null;
    }

    public void Dispose()
    {
        if (_closed) return;
        _closed = true;
        try { CloseDevices(); }
        finally
        {
            _closing.Cancel();
            _client.Broke -= LibraryBroke;
            foreach (var remote in _remotes.Values.ToList()) Release(remote, publication: false);
            if (_room is { } room) _ = EndAsync(room);
        }
    }

    private async Task EndAsync(TaoLiveKitHandle room)
    {
        var id = room.Id;
        var owned = _remotes.Values.Select(remote => remote.Publication).Concat(_participants).ToList();
        foreach (var own in new[] { _microphone, _camera })
        {
            if (own is null) continue;
            if (own.Publication is not null) owned.Add(own.Publication);
            owned.Add(own.Track);
            owned.Add(own.Source);
        }
        if (_me is not null) owned.Add(_me);
        _remotes.Clear();
        _participants.Clear();
        await LeaveAsync(_client, room, owned);
        _client.Forget(id);
    }
}
