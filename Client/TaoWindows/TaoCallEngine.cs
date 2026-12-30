using System.Net.Http;
using System.Security.Cryptography;
using System.Text;

namespace TaoWindows;

/** What became of an invite. <paramref name="IsKeyMissing"/>: its signature could not be checked yet, because the caller's key did not come. */
internal sealed record TaoCallOpened(TaoCallInvite? Invite, bool IsKeyMissing = false);

/** What the engine needs of its account. */
internal interface ITaoCallHost
{
    /** Null while there is no account that may call: none at all, a frozen, stopped or erased one. */
    string? AccountId { get; }
    string DeviceId { get; }
    TaoCallPeer? PeerOf(string accountId);
    bool IsBlocked(string accountId);
    /** Seals the invite to <paramref name="peer"/> and starts the call at the broker. */
    Task<TaoCallJoin> StartAsync(TaoCallPeer peer, TaoCallInvite invite);
    Task<TaoCallJoin> AnswerAsync(string callId);
    Task<TaoCallJoin> RequestVideoAsync(string callId);
    Task EndAsync(string callId, string reason);
    Task<IReadOnlyList<TaoCallInfo>> ListAsync();
    /** The invite of <paramref name="call"/>, when it is a verified envelope for this call from its caller. */
    Task<TaoCallOpened> OpenInviteAsync(TaoCallInfo call);
    /** The caller writes a finished call into the chat. */
    Task RecordAsync(TaoCallRecord record, string peerAccountId);
    /** A line for Connection &amp; Activity. */
    void Note(string line);
}

/** One call on this PC, whichever account has it (docs/client.md "Several accounts"). */
internal sealed class TaoCallLine
{
    private readonly List<TaoCallEngine> _engines = [];

    internal void Add(TaoCallEngine engine) => _engines.Add(engine);
    internal void Remove(TaoCallEngine engine) => _engines.Remove(engine);
    internal bool IsOnCall => _engines.Any(engine => engine.IsBusy);
}

/** The clock of the engine's waits; the tests have their own. */
internal interface ITaoCallTime
{
    DateTimeOffset Now { get; }
    Task DelayAsync(TimeSpan time, CancellationToken cancellationToken);
}

internal sealed class TaoCallSystemTime : ITaoCallTime
{
    public DateTimeOffset Now => DateTimeOffset.UtcNow;
    public Task DelayAsync(TimeSpan time, CancellationToken cancellationToken) => Task.Delay(time, cancellationToken);
}

/**
 * docs/client.md "Calls" on Windows, by the rules of the Apple clients' TaoCallEngine: one call at a time, that rings,
 * answers, talks and hangs up, and is written into the chat by the side that placed it. The pictures are in
 * TaoCallEngine.Video.cs. It lives on the window's thread and knows nothing of WinUI, of the store or of LiveKit.
 *
 * A microphone or a camera starts only from <see cref="CallAsync"/>, <see cref="AnswerAsync"/> and
 * <see cref="SetCameraOnAsync"/>, each of them a tap of the person. Nothing the broker, the room or the peer says leads there.
 */
internal sealed partial class TaoCallEngine
{
    /** An ended call stays on the screen this long. */
    internal static readonly TimeSpan EndedLinger = TimeSpan.FromSeconds(2);
    /** A call the broker no longer lists is over, but only once it had time to appear there. */
    internal static readonly TimeSpan MissingGrace = TimeSpan.FromSeconds(10);
    internal static readonly TimeSpan WatchInterval = TimeSpan.FromMilliseconds(1500);
    /** The other side in the room this long without a microphone track has none. */
    internal static readonly TimeSpan PeerMicrophoneGrace = TimeSpan.FromSeconds(3);
    /** A call whose caller's key is not there yet is looked at again this often, and no longer than anything rings. */
    internal static readonly TimeSpan KeyLook = TimeSpan.FromSeconds(3);
    internal static readonly TimeSpan KeyWindow = TimeSpan.FromSeconds(60);
    /** How long the line of a call that ended without a word waits for the broker's. */
    internal static readonly TimeSpan OutcomeWait = TimeSpan.FromSeconds(3);

    private readonly ITaoCallHost _host;
    private readonly ITaoCallMedia _media;
    private readonly TaoCallLine _line;
    private readonly ITaoCallTime _time;
    private readonly HashSet<string> _seen = new(StringComparer.Ordinal);
    private ITaoCallRoom? _room;
    private Listener? _listener;
    private string? _callAccount;
    private CancellationTokenSource? _linger;
    private CancellationTokenSource? _watch;
    private CancellationTokenSource? _peerMicrophoneWait;
    private TaoCallDataReceiver? _data;
    private int _dataSequence;
    private string? _agentIdentity;
    private bool _choosing;

    internal TaoCallEngine(ITaoCallHost host, ITaoCallMedia media, TaoCallLine line, ITaoCallTime? time = null)
    {
        _host = host;
        _media = media;
        _line = line;
        _time = time ?? new TaoCallSystemTime();
        line.Add(this);
    }

    /** The session, a picture or an alert changed. */
    internal event Action? Changed;
    /** A call for this account began to ring; the window plays, shows the notification and the card. */
    internal event Action<TaoCallSession>? Rang;

    internal TaoCallSession? Session { get; private set; }
    /** The last thing that went wrong, for the ended screen. */
    internal string? LastError { get; private set; }
    /** Nothing was placed for want of the microphone: the window says so, with the way to the settings. */
    internal bool MicrophoneAlert { get; private set; }

    internal bool IsBusy => _choosing || Session is { Phase: not TaoCallPhase.Ended };
    internal bool IsFreeToCall => !_line.IsOnCall;

    /** The devices of the person's choice (Settings and the devices menu); empty: Windows' own. */
    internal string MicrophoneId { get; private set; } = "";
    internal string SpeakerId { get; private set; } = "";

    internal void ClearMicrophoneAlert() { MicrophoneAlert = false; Changed?.Invoke(); }

    private void Set(Func<TaoCallSession, TaoCallSession> change)
    {
        if (Session is not { } current) return;
        var next = change(current);
        if (next == current) return;
        Session = next;
        Changed?.Invoke();
    }

    private bool IsCurrent(string callId) => Session is { } current && current.Id == callId && current.Phase != TaoCallPhase.Ended;
    private bool IsLive(string callId) => Session is { IsLive: true } current && current.Id == callId;

    /** Work nobody waits for; what goes wrong in it goes to the log. */
    private async void Forget(Func<Task> work)
    {
        try { await work(); }
        catch (OperationCanceledException) { }
        catch (Exception error) { _host.Note(error.Message); }
    }

    /** Runs <paramref name="then"/> after <paramref name="time"/> unless the returned source was cancelled. */
    private CancellationTokenSource After(TimeSpan time, Action then)
    {
        var source = new CancellationTokenSource();
        Forget(async () =>
        {
            await _time.DelayAsync(time, source.Token);
            if (!source.IsCancellationRequested) then();
        });
        return source;
    }

    // ---- placing a call ----

    /** Calls a contact. <paramref name="video"/>: the person tapped Video call; the camera starts at once, as their own preview. */
    internal async Task CallAsync(string accountId, bool video = false)
    {
        if (!IsFreeToCall || _host.AccountId is not { } account || accountId == account || _host.PeerOf(accountId) is not { } peer) return;
        var isVideo = video && ServerSupportsVideo;
        // From here to the ringing nothing else takes the line: a permission question can stand for long.
        _choosing = true;
        try
        {
            // Nobody would hear this side: say so, and place nothing.
            if (!await _media.RequestMicrophoneAsync()) { MicrophoneAlert = true; return; }
            // A device without a camera places a video call too: it watches.
            if (isVideo && _media.HasCamera && !await _media.RequestCameraAsync()) { CameraAlert = new(accountId); return; }
            if (_host.AccountId != account) return;
        }
        finally { _choosing = false; Changed?.Invoke(); }
        if (!IsFreeToCall) return;

        var callId = Guid.NewGuid().ToString("D");
        var media = isVideo ? TaoCalls.Video : TaoCalls.Audio;
        var key = TaoCore.EncodeBase64Url(RandomNumberGenerator.GetBytes(32));
        ClearEnded();
        LastError = null;
        _callAccount = account;
        Session = new TaoCallSession(callId, peer.AccountId, peer.Name, IsOutgoing: true, TaoCallPhase.Calling, key)
        {
            StartedAt = _time.Now, IsVideoInvite = isVideo, Media = media,
        };
        Changed?.Invoke();
        if (isVideo && _media.HasCamera) BeginCamera(callId);
        Watch();
        try
        {
            var join = await _host.StartAsync(peer, TaoCallInvite.Make(callId, media, key));
            if (!IsCurrent(callId))
            {
                TellBroker(callId, "cancelled"); // Hung up while the broker was still starting it.
                return;
            }
            Set(session => session with { Revision = join.Call.Revision });
            AdoptVideo(join.Call, grantsCamera: true);
            await JoinRoomAsync(join, recording: true);
        }
        catch (Exception error)
        {
            Fail(callId, TaoBrokerError.Of(error) switch
            {
                "call_already_ringing" => TaoText.Get("call_already_ringing", peer.Name),
                "blocked" => TaoText.Get("blocked_by_peer", peer.Name),
                "account_frozen" => TaoText.Get("frozen_peer"),
                _ => error.Message,
            });
        }
    }

    // ---- answering ----

    /** <paramref name="withCamera"/>: the person tapped Answer with video. Any other answer leaves the camera off. */
    internal async Task AnswerAsync(bool withCamera = false)
    {
        if (Session is not { IsOutgoing: false, Phase: TaoCallPhase.Ringing } current) return;
        // Without the microphone the call is still taken, listening only, and the screen says why.
        var recording = await _media.RequestMicrophoneAsync();
        var startsCamera = withCamera && current.IsVideoInvite && _media.HasCamera;
        if (startsCamera && !await _media.RequestCameraAsync())
        {
            startsCamera = false;
            CameraAlert = new(null);
        }
        if (Session is not { Phase: TaoCallPhase.Ringing } still || still.Id != current.Id) return;
        Set(session => session with { IsMicrophoneUnavailable = !recording, Phase = TaoCallPhase.Connecting, WasAnswered = true });
        try
        {
            var join = await _host.AnswerAsync(current.Id);
            if (!IsCurrent(current.Id)) return;
            Set(session => session with { Revision = join.Call.Revision });
            AdoptVideo(join.Call, grantsCamera: true);
            if (startsCamera && Session is { CanVideo: true }) BeginCamera(current.Id);
            await JoinRoomAsync(join, recording);
        }
        catch (Exception error)
        {
            switch (TaoBrokerError.Of(error))
            {
                case "call_answered": Finish(current.Id, "answered_elsewhere", tellBroker: null); break;
                case "call_ended": Finish(current.Id, "missed", tellBroker: null); break;
                default: Fail(current.Id, error.Message); break;
            }
        }
    }

    internal void Decline()
    {
        if (Session is { Phase: TaoCallPhase.Ringing } current) Finish(current.Id, "declined", tellBroker: "declined");
    }

    /** Ends the call from this side, whatever its phase. */
    internal void HangUp()
    {
        if (Session is not { Phase: not TaoCallPhase.Ended } current) return;
        var reason = current.Phase switch { TaoCallPhase.Calling => "cancelled", TaoCallPhase.Ringing => "declined", _ => "hangup" };
        Finish(current.Id, reason, tellBroker: reason);
    }

    internal void SetMuted(bool muted)
    {
        if (Session is not { Phase: not TaoCallPhase.Ended }) return;
        Set(session => session with { IsMuted = muted });
        if (_room is { } room && Session is { IsMicrophoneUnavailable: false }) Forget(() => room.SetMicrophoneAsync(!muted));
    }

    /** The window came to the front: a microphone that Windows did not allow may be allowed now. */
    internal async Task RetryMicrophoneAsync()
    {
        if (Session is not { IsMicrophoneUnavailable: true, Phase: TaoCallPhase.Connecting or TaoCallPhase.Talking } current || _room is not { } room || !_media.IsMicrophoneAllowed) return;
        try
        {
            if (!current.IsMuted) await room.SetMicrophoneAsync(true);
            if (IsCurrent(current.Id)) Set(session => session with { IsMicrophoneUnavailable = !session.IsMuted && !room.HasOwnMicrophone });
            // Muted or unmuted while it opened.
            if (IsCurrent(current.Id) && Session is { IsMuted: true }) await room.SetMicrophoneAsync(false);
        }
        catch (Exception error) { _host.Note(error.Message); }
    }

    /** The person's devices: at once in a call, else with the next one. */
    internal void UseDevices(string microphoneId, string speakerId)
    {
        var microphoneChanged = MicrophoneId != microphoneId;
        var speakerChanged = SpeakerId != speakerId;
        (MicrophoneId, SpeakerId) = (microphoneId, speakerId);
        if (_room is not { } room) return;
        if (microphoneChanged) Forget(() => room.UseMicrophoneAsync(microphoneId));
        if (speakerChanged) Forget(() => room.UseSpeakerAsync(speakerId));
    }

    internal void DismissEnded()
    {
        if (Session is { Phase: TaoCallPhase.Ended }) ClearEnded();
    }

    // ---- what the broker says ----

    /** The account's calls, as an inbox poll or this engine's own look lists them. */
    internal void Apply(IReadOnlyList<TaoCallInfo> calls)
    {
        if (_host.AccountId is not { } account) return;
        var listed = false;
        foreach (var call in calls)
        {
            if (Session is { } current && current.Id == call.CallId)
            {
                listed = true;
                Update(current, call);
            }
            else if (call.CalleeAccountId == account && call.IsRinging && _seen.Add(call.CallId)) Forget(() => RingAsync(call));
        }
        if (!listed && Session is { Phase: not TaoCallPhase.Ended } gone && _time.Now - gone.StartedAt > MissingGrace)
            Finish(gone.Id, gone.WasAnswered ? "hangup" : "missed", tellBroker: null); // The broker restarted, or forgot it.
    }

    /** An incoming call this PC learnt about. */
    private async Task RingAsync(TaoCallInfo call)
    {
        // docs/client.md "Blocking and reporting": it never rings, and the broker is told nothing of it: no busy, no decline.
        if (_host.IsBlocked(call.CallerAccountId))
        {
            _host.Note(TaoText.Get("call_note_blocked"));
            return;
        }
        var account = _host.AccountId;
        if (!TaoCallInvite.IsAddressed(call, account ?? "") || await OpenInviteAsync(call, account) is not { } invite || _host.AccountId != account) return;
        if (_host.IsBlocked(call.CallerAccountId)) return;
        if (!IsFreeToCall)
        {
            TellBroker(call.CallId, "busy");
            return;
        }
        ClearEnded();
        LastError = null;
        _callAccount = account;
        var name = _host.PeerOf(call.CallerAccountId)?.Name ?? (call.CallerAccountId.Length > 12 ? call.CallerAccountId[..12] + "…" : call.CallerAccountId);
        var session = new TaoCallSession(call.CallId, call.CallerAccountId, name, IsOutgoing: false, TaoCallPhase.Ringing, invite.Key)
        {
            PeerDeviceId = string.IsNullOrEmpty(call.CallerDeviceId) ? null : call.CallerDeviceId,
            StartedAt = _time.Now,
            Revision = call.Revision,
            // The sealed word of the caller decides what rings, not the broker's (docs/protocol.md "Video").
            IsVideoInvite = invite.Media == TaoCalls.Video,
            Media = call.Media == TaoCalls.Video ? TaoCalls.Video : TaoCalls.Audio,
            CallerVideo = call.CallerVideo == true,
        };
        Session = session;
        Changed?.Invoke();
        Rang?.Invoke(session);
        Watch();
    }

    /**
     * The verified invite, or null for a call that never rings. A key that could not be fetched is waited for as long as the
     * broker says that the call rings: the call is known by then, so no poll would bring it here again.
     */
    private async Task<TaoCallInvite?> OpenInviteAsync(TaoCallInfo call, string? account)
    {
        var deadline = _time.Now + KeyWindow;
        while (true)
        {
            var opened = await _host.OpenInviteAsync(call);
            if (!opened.IsKeyMissing) return opened.Invite;
            await _time.DelayAsync(KeyLook, CancellationToken.None);
            if (_time.Now >= deadline || _host.AccountId != account || _host.IsBlocked(call.CallerAccountId)) return null;
            try
            {
                if (!(await _host.ListAsync()).Any(listed => listed.CallId == call.CallId && listed.IsRinging)) return null;
            }
            catch (Exception) { /* The broker does not answer; the next look may. */ }
        }
    }

    private void Update(TaoCallSession current, TaoCallInfo call)
    {
        if (call.Revision <= current.Revision || current.Phase == TaoCallPhase.Ended) return;
        Set(session => session with { Revision = call.Revision });
        AdoptVideo(call);
        if (call.IsEnded)
        {
            var reason = call.EndReason ?? "hangup";
            Finish(current.Id, current.WasAnswered && reason != "failed" ? "hangup" : reason, tellBroker: null);
            return;
        }
        if (!call.IsActive) return;
        if (!current.IsOutgoing && call.AnsweredDeviceId != _host.DeviceId)
        {
            Finish(current.Id, "answered_elsewhere", tellBroker: null);
            return;
        }
        // The callee's answering device is the one whose sound this side takes from now on.
        Set(session => session with
        {
            WasAnswered = true,
            PeerDeviceId = session.IsOutgoing && !string.IsNullOrEmpty(call.AnsweredDeviceId) ? call.AnsweredDeviceId : session.PeerDeviceId,
            Phase = session.Phase == TaoCallPhase.Calling ? TaoCallPhase.Connecting : session.Phase,
        });
        VideoAnswerIsKnown(current.Id);
        LookIntoRoom(current.Id);
    }

    /** Reads the account's calls until the current one ends. */
    private void Watch()
    {
        _watch?.Cancel();
        var watch = _watch = new CancellationTokenSource();
        Forget(async () =>
        {
            while (!watch.IsCancellationRequested)
            {
                await _time.DelayAsync(WatchInterval, watch.Token);
                AccountMayHaveChanged();
                if (watch.IsCancellationRequested) return;
                await RefreshAsync();
            }
        });
    }

    /** One look at the account's calls; a broker that does not answer changes nothing. */
    internal async Task RefreshAsync()
    {
        if (Session is not { Phase: not TaoCallPhase.Ended }) return;
        IReadOnlyList<TaoCallInfo> calls;
        try { calls = await _host.ListAsync(); }
        catch (Exception) { return; }
        Apply(calls);
    }

    /** The account this call belongs to left, was frozen, or another came: the call is over here, the camera first. */
    internal void AccountMayHaveChanged()
    {
        if (_callAccount is { } account && _host.AccountId != account) EndForAccount();
    }

    /** The account cannot call any more: the broker ended its calls itself, and no line is written. */
    internal void EndForAccount()
    {
        if (Session is { } current) Finish(current.Id, "hangup", tellBroker: null, writesRecord: false);
    }

    /** The account's page goes away. */
    internal void Retire()
    {
        EndForAccount();
        ClearEnded();
        _line.Remove(this);
    }

    // ---- the room ----

    private async Task JoinRoomAsync(TaoCallJoin join, bool recording)
    {
        var callId = join.Call.CallId;
        if (Session is not { } joining || joining.Id != callId) return;
        // A muted person who joins again for the camera is not heard, not even for a moment.
        var publishes = recording && !joining.IsMuted;
        var listener = new Listener(this, callId);
        var room = _media.CreateRoom(listener);
        _listener = listener;
        _room = room;
        _held.Clear();
        await room.ConnectAsync(new(join.Livekit.Url, join.Livekit.Token, joining.Key, publishes, MicrophoneId, SpeakerId));
        if (!IsCurrent(callId) || !ReferenceEquals(_room, room))
        {
            room.Dispose();
            return;
        }
        if (recording && Session is { } now)
        {
            if (publishes == now.IsMuted) await room.SetMicrophoneAsync(!now.IsMuted); // Muted or unmuted while it connected.
            else if (publishes && !room.HasOwnMicrophone) Set(session => session with { IsMicrophoneUnavailable = true }); // Allowed, yet it would not open.
        }
        if (!IsCurrent(callId) || !ReferenceEquals(_room, room)) return;
        // The other side may have been in the room first: then no event says that it joined.
        LookIntoRoom(callId);
        SettleCamera();
    }

    /** Leaves the room without ending the call, to join it again with another token. */
    private void LeaveRoom()
    {
        var room = _room;
        _room = null;
        _listener = null;
        _held.Clear();
        room?.Dispose();
    }

    internal bool IsPeer(string? identity) => Session is { } current && TaoCallRoomPolicy.IsPeer(identity, current.PeerAccountId, current.PeerDeviceId);
    private string? PeerInRoom => _room?.Others.FirstOrDefault(IsPeer);

    private void LookIntoRoom(string callId)
    {
        if (_room is not { } room) return;
        foreach (var identity in room.Others.ToList()) OtherJoined(callId, identity);
    }

    private void OtherJoined(string callId, string identity)
    {
        if (!IsLive(callId)) return;
        if (IsPeer(identity)) PeerJoined(callId);
        else if (_strangers.Add(identity)) _host.Note(TaoText.Get("call_note_stranger"));
    }

    /** The other side is in the room: the call is on, whether or not its microphone works. */
    private void PeerJoined(string callId)
    {
        PeerIsBack();
        if (Session is { Phase: TaoCallPhase.Calling or TaoCallPhase.Connecting })
            Set(session => session with { Phase = TaoCallPhase.Talking, WasAnswered = true, TalkingSince = _time.Now });
        ReviewTracks();
        SettleCamera();
        ShowPeerMicrophone(afterGrace: false);
        // "Off" only after a grace: an ordinary track is published a moment after the join.
        _peerMicrophoneWait?.Cancel();
        _peerMicrophoneWait = After(PeerMicrophoneGrace, () => { if (IsLive(callId)) ShowPeerMicrophone(afterGrace: true); });
    }

    /** Only the peer's encrypted microphone counts as its microphone. */
    private void ShowPeerMicrophone(bool afterGrace)
    {
        if (PeerInRoom is null || _room is not { } room) return;
        var track = _held.TryGetValue(TaoCallSource.Microphone, out var sid) ? room.Tracks.FirstOrDefault(track => track.Sid == sid) : null;
        var state = track is null ? TaoCallMicrophone.Off : track.IsMuted ? TaoCallMicrophone.Muted : TaoCallMicrophone.On;
        if (state == TaoCallMicrophone.Off && !afterGrace && Session is { PeerMicrophone: TaoCallMicrophone.Unknown }) return;
        Set(session => session with { PeerMicrophone = state });
    }

    private void OtherLeft(string callId, string identity)
    {
        if (Session is not { Phase: TaoCallPhase.Talking } current || current.Id != callId || !IsPeer(identity)) return;
        // In a call that can have video the peer may only be joining again, for its camera.
        if (current.CanVideo) WaitForPeer(callId);
        else Finish(callId, "hangup", tellBroker: "hangup");
    }

    /** Nothing of a call is ever sent or played open, so there is nothing left to go on with. */
    private void EncryptionFailed(string callId, string state)
    {
        if (!IsCurrent(callId)) return;
        var message = TaoText.Get("call_encryption_failed", state);
        _host.Note(message);
        LastError = message;
        Finish(callId, "failed", tellBroker: "failed");
    }

    private void RoomDisconnected(string callId, string? message, bool closed)
    {
        if (!IsCurrent(callId)) return;
        if (closed && Session is { WasAnswered: true }) Finish(callId, "hangup", tellBroker: "hangup");
        else Fail(callId, message);
    }

    // ---- a call with an agent (docs/protocol.md "Call data packets") ----

    private void Receive(string callId, string identity, byte[] packet)
    {
        if (!IsCurrent(callId) || Session is not { } current || !IsPeer(identity)) return;
        _data ??= new TaoCallDataReceiver(current.Key, callId, current.PeerAccountId);
        if (_data.Open(packet, identity) is not { } read || TaoCallAgent.Applying(read, current.Agent) is not { } agent) return;
        _agentIdentity = identity;
        Set(session => session with { Agent = agent });
    }

    /** The person cut the agent off while it thought or spoke. */
    internal void Interrupt()
    {
        if (Session is not { Phase: TaoCallPhase.Talking, Agent: { CanInterrupt: true } agent } current || _room is not { } room || room.OwnIdentity is not { } own
            || (_agentIdentity ?? PeerInRoom) is not { } peer) return;
        _dataSequence++;
        var plaintext = Encoding.UTF8.GetBytes(FormattableString.Invariant($"{{\"seq\":{_dataSequence},\"type\":\"interrupt\",\"turn\":{agent.Turn}}}"));
        var packet = TaoCallData.Seal(plaintext, current.Key, current.Id, own);
        Forget(() => room.SendAsync(packet, TaoCallData.Topic, peer));
    }

    /**
     * Whether a message sent into <paramref name="callId"/> is shown on the call's card: only in this call, from its peer, and
     * once somebody picked up, because a tile may load the peer's picture. Anywhere else it is an ordinary message only.
     */
    internal bool TakesArtifact(string? callId, string senderAccountId) =>
        callId is not null && Session is { Phase: TaoCallPhase.Connecting or TaoCallPhase.Talking } current
        && current.Id == callId && current.PeerAccountId == senderAccountId;

    /** Shows it next to the chat; a second copy takes the place of the first. */
    internal void AddArtifact(TaoCallArtifact? artifact)
    {
        if (artifact is null || Session is not { Phase: TaoCallPhase.Connecting or TaoCallPhase.Talking }) return;
        Set(session =>
        {
            var shown = session.Artifacts.ToList();
            var index = shown.FindIndex(item => item.MessageId == artifact.MessageId);
            if (index < 0) shown.Add(artifact); else shown[index] = artifact;
            return session with { Artifacts = shown };
        });
    }

    // ---- ending ----

    private void Fail(string callId, string? message)
    {
        if (!IsCurrent(callId) || Session is not { } current) return;
        // The broker has the call and nobody answered: a decline, a busy callee or the end of the ringing deletes the room,
        // and this side may see that before it hears why.
        if (current is { IsOutgoing: true, WasAnswered: false, Revision: > 0 })
        {
            Finish(callId, null, tellBroker: null, writesRecord: false);
            Forget(() => LearnOutcomeAsync(current, message));
            return;
        }
        LastError = message;
        Finish(callId, "failed", tellBroker: "failed");
    }

    /**
     * Why a call that is over here ended, from the broker. Everything of the call is released already: only its line and the
     * words on the ended screen wait, and no longer than <see cref="OutcomeWait"/>.
     */
    private async Task LearnOutcomeAsync(TaoCallSession call, string? message)
    {
        var owner = _host.AccountId;
        if (owner is null) return;
        using var limit = new CancellationTokenSource();
        var asking = AskAsync();
        await Task.WhenAny(asking, _time.DelayAsync(OutcomeWait, limit.Token));
        limit.Cancel();
        // The account may have left meanwhile: nothing is written or sent for it.
        if (_host.AccountId != owner) return;
        var reason = asking.IsCompletedSuccessfully ? await asking : null;
        if (reason is null) TellBroker(call.Id, "failed");
        var outcome = reason ?? "failed";
        if (Session is { } shown && shown.Id == call.Id)
        {
            if (outcome == "failed") LastError = message;
            Set(session => session with { Outcome = outcome });
        }
        await _host.RecordAsync(new TaoCallRecord(call.Id, call.Media, TaoCallRecord.OutcomeOf(outcome)), call.PeerAccountId);

        async Task<string?> AskAsync()
        {
            try { return (await _host.ListAsync()).FirstOrDefault(listed => listed.CallId == call.Id) is { IsEnded: true } ended ? ended.EndReason : null; }
            catch (Exception) { return null; }
        }
    }

    /**
     * The one way a call ends here: the camera goes first, then the room; the broker hears of it when this side ended it; the
     * side that placed the call writes it into the chat; and it stays on the screen a moment.
     */
    private void Finish(string callId, string? outcome, string? tellBroker, bool writesRecord = true)
    {
        if (!IsCurrent(callId) || Session is not { } current) return;
        var camera = TakeCameraAway();
        long? talked = current.TalkingSince is { } since ? Math.Max(0, (long)(_time.Now - since).TotalMilliseconds) : null;
        var ended = current with
        {
            Phase = TaoCallPhase.Ended, Outcome = talked is null ? outcome : "answered",
            Camera = TaoCallCameraState.Off, IsCameraPaused = false, PeerCamera = TaoCallPeerCamera.None, IsPeerAway = false, IsPicturePaused = false, Notice = TaoCallNotice.None,
        };
        Session = ended;
        var room = _room;
        _room = null;
        _listener = null;
        Forget(async () =>
        {
            // Both at once: a camera that is slow to close keeps no microphone open.
            var closing = camera?.StopAsync() ?? Task.CompletedTask;
            room?.Dispose();
            try { await closing; }
            finally { if (camera is not null) await camera.FinishAsync(); }
        });
        if (tellBroker is not null) TellBroker(callId, tellBroker);
        _callAccount = null;
        ResetVideo();
        _watch?.Cancel(); _watch = null;
        _peerMicrophoneWait?.Cancel(); _peerMicrophoneWait = null;
        _data = null; _dataSequence = 0; _agentIdentity = null;
        if (writesRecord && outcome is not null and not "answered_elsewhere" && ended.IsOutgoing)
        {
            var record = new TaoCallRecord(callId, ended.Media, talked is null ? TaoCallRecord.OutcomeOf(outcome) : "answered", talked);
            Forget(() => _host.RecordAsync(record, ended.PeerAccountId));
        }
        _linger?.Cancel();
        _linger = After(EndedLinger, () =>
        {
            if (Session is not { Phase: TaoCallPhase.Ended } shown || shown.Id != callId) return;
            Session = null;
            Changed?.Invoke();
        });
        Changed?.Invoke();
    }

    private void TellBroker(string callId, string reason) => Forget(async () =>
    {
        try { await _host.EndAsync(callId, reason); }
        catch (Exception) { /* The ring window and the closed room end it there. */ }
    });

    private void ClearEnded()
    {
        _linger?.Cancel(); _linger = null;
        if (Session is not { Phase: TaoCallPhase.Ended }) return;
        Session = null;
        Changed?.Invoke();
    }

    /** One room's events. The room left before a rejoin still reports its own end: only the current one's count. */
    private sealed class Listener(TaoCallEngine engine, string callId) : ITaoCallRoomListener
    {
        private bool Counts => ReferenceEquals(engine._listener, this);

        public void Joined(string identity) { if (Counts) engine.OtherJoined(callId, identity); }
        public void Left(string identity) { if (Counts) engine.OtherLeft(callId, identity); }
        public void TracksChanged() { if (Counts) engine.TracksChanged(callId); }
        public void ConnectionChanged(bool connected) { if (Counts) engine.ConnectionChanged(callId, connected); }
        public void QualityChanged(string? identity, bool lost) { if (Counts) engine.QualityChanged(callId, identity, lost); }
        public void Received(string identity, string topic, byte[] packet) { if (Counts && topic == TaoCallData.Topic) engine.Receive(callId, identity, packet); }
        public void EncryptionFailed(string state) { if (Counts) engine.EncryptionFailed(callId, state); }
        public void Disconnected(string? message, bool closed) { if (Counts) engine.RoomDisconnected(callId, message, closed); }
    }
}
