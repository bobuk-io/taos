using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TaoWindows;

/** docs/protocol.md "Calls": the words and the times both sides of a call share with the Apple clients (TaoCalls.swift). */
internal static class TaoCalls
{
    internal const string Capability = "calls";
    /** Beside `calls`: this broker's calls can have video. */
    internal const string VideoCapability = "calls-video";
    internal const string InviteKind = "tao-silence-call";
    internal const string Audio = "audio";
    internal const string Video = "video";

    /** A person can always be called, a bot only when it said that it takes calls. */
    internal static bool OffersCall(bool isBot, bool? acceptsCalls) => !isBot || acceptsCalls == true;
}

/** The call object as the broker describes it. */
internal sealed record TaoCallInfo(
    [property: JsonPropertyName("call_id")] string CallId,
    [property: JsonPropertyName("media")] string Media,
    [property: JsonPropertyName("state")] string State,
    [property: JsonPropertyName("caller_account_id")] string CallerAccountId,
    [property: JsonPropertyName("caller_device_id")] string? CallerDeviceId,
    [property: JsonPropertyName("callee_account_id")] string CalleeAccountId,
    [property: JsonPropertyName("answered_device_id")] string? AnsweredDeviceId = null,
    [property: JsonPropertyName("end_reason")] string? EndReason = null,
    [property: JsonPropertyName("revision")] long Revision = 0,
    [property: JsonPropertyName("caller_video")] bool? CallerVideo = null,
    [property: JsonPropertyName("callee_video")] bool? CalleeVideo = null,
    [property: JsonPropertyName("invite")] MessageEnvelope? Invite = null)
{
    [JsonIgnore] internal bool IsRinging => State == "ringing";
    [JsonIgnore] internal bool IsActive => State == "active";
    [JsonIgnore] internal bool IsEnded => State == "ended";

    /** The calls of an array; one this client cannot read costs only itself, never the inbox it came with. */
    internal static IReadOnlyList<TaoCallInfo> List(JsonElement? calls)
    {
        var read = new List<TaoCallInfo>();
        if (calls is not { ValueKind: JsonValueKind.Array } rows) return read;
        foreach (var row in rows.EnumerateArray())
        {
            try
            {
                if (row.Deserialize<TaoCallInfo>() is { CallId.Length: > 0, State.Length: > 0, CallerAccountId.Length: > 0, CalleeAccountId.Length: > 0 } call) read.Add(call);
            }
            catch (JsonException) { }
        }
        return read;
    }
}

/** The way into a call's room. The token is a secret for a minute: it is never logged. */
internal sealed record TaoCallRoomPass(
    [property: JsonPropertyName("url")] string Url,
    [property: JsonPropertyName("room")] string Room,
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("token")] string Token)
{
    public override string ToString() => "TaoCallRoomPass " + Room;
}

/** What starting, answering and asking for video return; <c>CameraGranted</c> only the last one. */
internal sealed record TaoCallJoin(
    [property: JsonPropertyName("call")] TaoCallInfo Call,
    [property: JsonPropertyName("livekit")] TaoCallRoomPass Livekit,
    [property: JsonPropertyName("camera_granted")] bool CameraGranted = false);

/** The invite's plaintext: the call it belongs to, the caller's own word for what rings, and the key of its media. */
internal sealed record TaoCallInvite(
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("call_id")] string CallId,
    [property: JsonPropertyName("media")] string Media,
    [property: JsonPropertyName("key")] string Key)
{
    internal static TaoCallInvite Make(string callId, string media, string key) => new("v1", TaoCalls.InviteKind, callId, media, key);

    /** Whether <paramref name="call"/>'s envelope is from its caller to <paramref name="accountId"/>; the signature is checked apart. */
    internal static bool IsAddressed(TaoCallInfo call, string accountId) =>
        call.Invite is { } invite && invite.SenderAccountId == call.CallerAccountId && invite.RecipientAccountId == accountId && invite.DelegatedBy is null;

    /** The opened envelope of <paramref name="call"/>, or null when it is not an invite to this very call. */
    internal static TaoCallInvite? Read(string plaintext, TaoCallInfo call)
    {
        try
        {
            var invite = JsonSerializer.Deserialize<TaoCallInvite>(plaintext);
            return invite is { Version: "v1", Kind: TaoCalls.InviteKind, Key.Length: > 0 } && invite.CallId == call.CallId ? invite : null;
        }
        catch (JsonException) { return null; }
    }

    public override string ToString() => "TaoCallInvite " + CallId;
}

/** The `call` object of the message a caller writes into the chat once a call is over (docs/protocol.md "The call in the chat"). */
internal sealed record TaoCallRecord(
    [property: JsonPropertyName("call_id")] string CallId,
    [property: JsonPropertyName("media")] string Media,
    [property: JsonPropertyName("outcome")] string Outcome,
    [property: JsonPropertyName("duration_ms"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] long? DurationMs = null)
{
    [JsonIgnore] internal bool IsVideo => Media == TaoCalls.Video;
    /** The callee did not pick up: the message to them is the missed-call notification. */
    [JsonIgnore] internal bool IsMissedByCallee => Outcome is "missed" or "cancelled";

    internal static TaoCallRecord? Read(JsonElement? call)
    {
        if (call is not { ValueKind: JsonValueKind.Object } value) return null;
        try { return value.Deserialize<TaoCallRecord>() is { CallId.Length: > 0, Outcome.Length: > 0 } record ? record : null; }
        catch (JsonException) { return null; }
    }

    internal JsonElement ToElement() => JsonSerializer.SerializeToElement(this);

    /** "3:24", or "1:02:03" past an hour. */
    internal static string DurationText(long milliseconds)
    {
        var seconds = Math.Max(0, milliseconds / 1000);
        return seconds >= 3600 ? $"{seconds / 3600}:{seconds / 60 % 60:00}:{seconds % 60:00}" : $"{seconds / 60}:{seconds % 60:00}";
    }

    private string Sign => IsVideo ? "📹 " : "📞 ";
    private string Length => DurationText(DurationMs ?? 0);

    /** The message's text for clients that do not draw calls. */
    [JsonIgnore] internal string FallbackText => Sign + (IsVideo ? VideoText(outgoing: false) : Outcome switch
    {
        "answered" => TaoText.Get("call_line", Length),
        "missed" or "cancelled" => TaoText.Get("call_line_missed"),
        "declined" => TaoText.Get("call_line_declined"),
        "busy" => TaoText.Get("call_busy"),
        _ => TaoText.Get("call_failed"),
    });

    /** Outcomes without words of their own read as a voice call's. */
    private string VideoText(bool outgoing) => Outcome switch
    {
        "answered" => TaoText.Get("call_line_video", Length),
        "missed" when outgoing => TaoText.Get("call_no_answer"),
        "cancelled" when outgoing => TaoText.Get("call_line_cancelled"),
        "declined" when outgoing => TaoText.Get("call_declined"),
        "missed" or "cancelled" => TaoText.Get("call_line_video_missed"),
        "declined" => TaoText.Get("call_line_video_declined"),
        "busy" => TaoText.Get("call_busy"),
        _ => TaoText.Get("call_line_video_failed"),
    };

    /** The line a chat shows for this call, from this side of it. */
    internal string Label(bool outgoing)
    {
        // A device in another call refused it: missed, from its own side.
        if (Outcome == "busy" && !outgoing) return Sign + TaoText.Get(IsVideo ? "call_line_video_missed" : "call_line_missed");
        if (IsVideo) return Sign + VideoText(outgoing);
        return Sign + (Outcome switch
        {
            "answered" => TaoText.Get(outgoing ? "call_line_outgoing" : "call_line_incoming", Length),
            "missed" when outgoing => TaoText.Get("call_no_answer"),
            "cancelled" when outgoing => TaoText.Get("call_line_cancelled"),
            "missed" or "cancelled" => TaoText.Get("call_line_missed"),
            "declined" => TaoText.Get(outgoing ? "call_declined" : "call_line_declined"),
            "busy" => TaoText.Get("call_busy"),
            _ => TaoText.Get("call_failed"),
        });
    }

    /** The broker's end reasons are the outcomes; a hang-up of a call that nobody had answered reads as `cancelled`. */
    internal static string OutcomeOf(string reason) => reason switch
    {
        "declined" or "busy" or "cancelled" or "missed" => reason,
        "hangup" => "cancelled",
        _ => "failed",
    };
}

/**
 * docs/protocol.md "Call data packets": small JSON objects beside the sound, sealed with a key both parties derive from the
 * call's, so the media server passes them on without being able to read them.
 */
internal static class TaoCallData
{
    internal const string Topic = "tao.call";
    internal const int MaxPacketBytes = 4096;
    private const byte Version = 0x01;
    private const string Label = "tao-silence:call-data:v1";
    private const int NonceBytes = 12;
    private const int TagBytes = 16;

    internal static byte[] DataKey(string callKey, string callId) =>
        HKDF.DeriveKey(HashAlgorithmName.SHA256, TaoCore.DecodeBase64Url(callKey), 32, Encoding.UTF8.GetBytes(callId), Encoding.UTF8.GetBytes(Label));

    /** The sender's room identity is authenticated: a packet cannot pass as another participant's. */
    private static byte[] AdditionalData(string callId, string senderIdentity) => Encoding.UTF8.GetBytes(Label + "\n" + callId + "\n" + senderIdentity);

    /** `0x01 || nonce || ciphertext || tag`. <paramref name="nonce"/> is for the test vector only. */
    internal static byte[] Seal(byte[] plaintext, string callKey, string callId, string senderIdentity, byte[]? nonce = null)
    {
        nonce ??= RandomNumberGenerator.GetBytes(NonceBytes);
        var packet = new byte[1 + NonceBytes + plaintext.Length + TagBytes];
        packet[0] = Version;
        nonce.CopyTo(packet, 1);
        using var aes = new AesGcm(DataKey(callKey, callId), TagBytes);
        aes.Encrypt(nonce, plaintext, packet.AsSpan(1 + NonceBytes, plaintext.Length), packet.AsSpan(1 + NonceBytes + plaintext.Length), AdditionalData(callId, senderIdentity));
        return packet;
    }

    /** Null for another version, call or sender, a wrong key or a damaged packet: they all fail the same way. */
    internal static byte[]? Open(byte[] packet, string callKey, string callId, string senderIdentity)
    {
        if (packet.Length < 1 + NonceBytes + TagBytes || packet.Length > MaxPacketBytes || packet[0] != Version) return null;
        var plaintext = new byte[packet.Length - 1 - NonceBytes - TagBytes];
        try
        {
            using var aes = new AesGcm(DataKey(callKey, callId), TagBytes);
            aes.Decrypt(packet.AsSpan(1, NonceBytes), packet.AsSpan(1 + NonceBytes, plaintext.Length), packet.AsSpan(packet.Length - TagBytes), plaintext, AdditionalData(callId, senderIdentity));
            return plaintext;
        }
        catch (Exception error) when (error is CryptographicException or FormatException) { return null; }
    }
}

/** One opened packet. A field of the wrong type reads as absent; an unknown type changes nothing. */
internal sealed record TaoCallDataEvent(long Seq, string Type, string? State = null, int? Turn = null, string? Role = null, string? Text = null, bool Interrupted = false)
{
    internal static TaoCallDataEvent? Read(byte[] plaintext)
    {
        try
        {
            using var json = JsonDocument.Parse(plaintext);
            var root = json.RootElement;
            if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("seq", out var seq) || seq.ValueKind != JsonValueKind.Number || !seq.TryGetInt64(out var number)) return null;
            string? Words(string name) => root.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
            if (Words("type") is not { } type) return null;
            int? turn = root.TryGetProperty("turn", out var at) && at.ValueKind == JsonValueKind.Number && at.TryGetInt32(out var whole) ? whole : null;
            var interrupted = root.TryGetProperty("interrupted", out var cut) && cut.ValueKind == JsonValueKind.True;
            return new(number, type, Words("state"), turn, Words("role"), Words("text"), interrupted);
        }
        catch (JsonException) { return null; }
    }
}

/** Takes packets only from the call's peer, and from each sender only a `seq` above the last one it took. */
internal sealed class TaoCallDataReceiver(string callKey, string callId, string peerAccountId)
{
    private readonly Dictionary<string, long> _last = new(StringComparer.Ordinal);

    internal TaoCallDataEvent? Open(byte[] packet, string senderIdentity)
    {
        if (!senderIdentity.StartsWith(peerAccountId + ":", StringComparison.Ordinal)
            || TaoCallData.Open(packet, callKey, callId, senderIdentity) is not { } plaintext
            || TaoCallDataEvent.Read(plaintext) is not { } read
            || read.Seq <= _last.GetValueOrDefault(senderIdentity)) return null;
        _last[senderIdentity] = read.Seq;
        return read;
    }
}

internal enum TaoCallAgentState { Listening, Thinking, Speaking }

/** The peer is a bot that talks: what it says it is doing, and the last lines heard and spoken. A person never has one. */
internal sealed record TaoCallAgent(TaoCallAgentState State = TaoCallAgentState.Listening, int Turn = 0, string? Heard = null, string? Saying = null, bool WasInterrupted = false)
{
    internal const int CaptionLimit = 500;

    internal bool CanInterrupt => State is TaoCallAgentState.Thinking or TaoCallAgentState.Speaking;
    internal string StateText => TaoText.Get(State switch { TaoCallAgentState.Thinking => "agent_thinking", TaoCallAgentState.Speaking => "agent_speaking", _ => "agent_listening" });

    /** The peer is an agent from its first `hello` or `state`; anything else before that changes nothing. */
    internal static TaoCallAgent? Applying(TaoCallDataEvent read, TaoCallAgent? agent)
    {
        agent ??= read.Type is "hello" or "state" ? new TaoCallAgent() : null;
        return agent?.Apply(read);
    }

    private TaoCallAgent Apply(TaoCallDataEvent read)
    {
        if (read.Type == "state")
            return this with
            {
                State = read.State switch { "listening" => TaoCallAgentState.Listening, "thinking" => TaoCallAgentState.Thinking, "speaking" => TaoCallAgentState.Speaking, _ => State },
                Turn = read.Turn ?? Turn,
            };
        if (read.Type != "caption") return this;
        var text = (read.Text ?? "").Trim();
        if (text.Length == 0) return this;
        if (text.Length > CaptionLimit) text = text[..CaptionLimit];
        return read.Role switch
        {
            // A new utterance: what the agent said before it is over.
            "user" => this with { Heard = text, Saying = null, WasInterrupted = false, Turn = Math.Max(Turn, read.Turn ?? 0) },
            "agent" => this with { Saying = text, WasInterrupted = read.Interrupted },
            _ => this,
        };
    }
}
