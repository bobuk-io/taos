namespace TaoWindows;

internal enum TaoCallPhase
{
    /** This side is calling and the other one rings. */
    Calling,
    /** The other side is calling and this one rings. */
    Ringing,
    /** Answered; the sound is on its way. */
    Connecting,
    Talking,
    Ended,
}

/** The other side's microphone as the room shows it. */
internal enum TaoCallMicrophone { Unknown, On, Muted, Off }

internal enum TaoCallCameraState { Off, Starting, On }

/** The other side's camera: never turned on or taken back, off for now, on. */
internal enum TaoCallPeerCamera { None, Off, On }

internal enum TaoCallNotice { None, PeerStarted, PeerUnsupported, VideoFailed }

/** Why the camera is held although the person has it on. */
internal enum TaoCallPause { Locked, NoScreen }

/** The camera permission is off: nothing was placed (a voice call is offered), or the call goes on without it. */
internal sealed record TaoCallCameraAlert(string? PlacingTo);

internal sealed record TaoCallPeer(string AccountId, string Name, string EncryptionPublicKey);

/** Everything the screen knows about the one call; the engine replaces it, nobody changes it. */
internal sealed record TaoCallSession(string Id, string PeerAccountId, string PeerName, bool IsOutgoing, TaoCallPhase Phase, string Key)
{
    /** The peer's device, once known. Until then any device of the peer's account counts. */
    internal string? PeerDeviceId { get; init; }
    internal DateTimeOffset StartedAt { get; init; }
    internal DateTimeOffset? TalkingSince { get; init; }
    internal bool IsMuted { get; init; }
    /** How it ended: an `end_reason`, `answered_elsewhere`, or `answered` for a finished talk. */
    internal string? Outcome { get; init; }
    internal long Revision { get; init; }
    internal bool WasAnswered { get; init; }
    internal bool IsMicrophoneUnavailable { get; init; }
    internal TaoCallMicrophone PeerMicrophone { get; init; }
    internal TaoCallAgent? Agent { get; init; }
    /** What the peer showed during the call, oldest first; a changed list is a new list. */
    internal IReadOnlyList<TaoCallArtifact> Artifacts { get; init; } = [];

    /** The invite said "video": what rings, and what the words say. Never a reason to start a camera. */
    internal bool IsVideoInvite { get; init; }
    /** The call object's `media`: `audio` becomes `video` with the first camera, and stays so. */
    internal string Media { get; init; } = TaoCalls.Audio;
    internal bool CallerVideo { get; init; }
    internal bool CalleeVideo { get; init; }
    internal TaoCallCameraState Camera { get; init; }
    internal bool IsCameraPaused { get; init; }
    internal TaoCallPeerCamera PeerCamera { get; init; }
    /** The other side left the room of a call that can have video, and may come back. */
    internal bool IsPeerAway { get; init; }
    /** The connection is lost for more than a moment: the last picture is blurred. */
    internal bool IsPicturePaused { get; init; }
    internal TaoCallNotice Notice { get; init; }

    internal bool CanVideo => CallerVideo && CalleeVideo;
    internal bool IsLive => Phase is TaoCallPhase.Calling or TaoCallPhase.Connecting or TaoCallPhase.Talking;
    /** Both can do video, or this side placed a video call that still rings. */
    internal bool OffersCamera => IsLive && (CanVideo || Camera != TaoCallCameraState.Off || (Phase == TaoCallPhase.Calling && IsVideoInvite));
    /** The window with the pictures stands instead of the card. */
    internal bool ShowsVideo => IsLive && (Camera != TaoCallCameraState.Off || PeerCamera != TaoCallPeerCamera.None);

    internal string StatusText => Phase switch
    {
        TaoCallPhase.Calling => TaoText.Get("call_calling"),
        TaoCallPhase.Ringing => TaoText.Get(IsVideoInvite ? "incoming_video_call" : "incoming_call"),
        TaoCallPhase.Connecting => TaoText.Get("call_connecting"),
        TaoCallPhase.Talking => TaoText.Get(IsPeerAway ? "call_connecting" : "call_encrypted"),
        _ => EndedText(Outcome),
    };

    /** What the screen says about the microphones, this side's first; null when both work. */
    internal string? MicrophoneNotice => Phase is TaoCallPhase.Ended or TaoCallPhase.Ringing ? null
        : IsMicrophoneUnavailable ? TaoText.Get("call_microphone_own_off", PeerName)
        : PeerMicrophone switch
        {
            TaoCallMicrophone.Off => TaoText.Get("call_microphone_peer_off", PeerName),
            TaoCallMicrophone.Muted => TaoText.Get("call_microphone_peer_muted", PeerName),
            _ => null,
        };

    internal string? VideoNotice => Notice switch
    {
        TaoCallNotice.PeerStarted => TaoText.Get("peer_started_video", PeerName),
        TaoCallNotice.PeerUnsupported => TaoText.Get("video_peer_unsupported", PeerName),
        TaoCallNotice.VideoFailed => TaoText.Get("call_video_failed"),
        _ => null,
    };

    internal static string EndedText(string? outcome) => TaoText.Get(outcome switch
    {
        "declined" => "call_declined",
        "busy" => "call_busy",
        "missed" => "call_no_answer",
        "failed" => "call_failed",
        "answered_elsewhere" => "call_answered_elsewhere",
        _ => "call_ended",
    });

    // The key of the call's media never reaches a log.
    public override string ToString() => $"TaoCallSession {Id} {Phase}";
}

/** How large a picture is drawn in its place. */
internal static class TaoCallPictureFit
{
    /** Filling may cut off this much of the picture; more is shown whole, with bars. */
    internal const double MostCropped = 1.0 / 3;

    /** Null size (no frame yet) takes the place as it is. */
    internal static (double Width, double Height)? Of(double width, double height, (int Width, int Height)? picture, bool turned)
    {
        if (width <= 0 || height <= 0) return null;
        if (picture is not { } size || size.Width <= 0 || size.Height <= 0) return (width, height);
        double across = width / size.Width, down = height / size.Height;
        var fill = Math.Max(across, down);
        var whole = Math.Min(across, down);
        var fills = 1 - whole / fill <= MostCropped + 1e-9;
        var scale = fills != turned ? fill : whole;
        return (size.Width * scale, size.Height * scale);
    }
}
