using System.Runtime.InteropServices;

namespace TaoWindows;

/**
 * The microphone and the speaker of this PC, without a word of WinUI: ten milliseconds of 48 kHz mono at a time. The frames
 * come and are asked for on threads of the implementation, never on the window's.
 */
internal interface ITaoCallSound : IDisposable
{
    /** Opens <paramref name="deviceId"/> ("": Windows' own choice), in place of the one that is open; throws when it will not open. */
    Task OpenMicrophoneAsync(string deviceId, Action<short[]> frame);
    /** The device is closed when this returns, and no frame comes after it. */
    void CloseMicrophone();
    /** <paramref name="fill"/> fills what it is given, of any length. */
    Task OpenSpeakerAsync(string deviceId, Action<short[]> fill);
    void CloseSpeaker();
    /** From the speaker's queue to the microphone's, as Windows counts it: the echo canceller's first guess. */
    int DelayMilliseconds { get; }
    /** A device was unplugged or broke down; true: the microphone. On any thread. */
    Action<bool>? Lost { get; set; }
}

/** A picture this side fills itself. <see cref="Show"/> may be called on any thread. */
internal interface ITaoCallPictureSink : ITaoCallPicture
{
    void Show(IntPtr pixels, int width, int height, int quarterTurns);
    /** The first frame came, or its size changed. On the thread of <see cref="Show"/>. */
    Action? SizeChanged { get; set; }
}

/** A camera whose frames the room sends. */
internal interface ITaoCallFrames
{
    /** Bgra8 without padding, width, height; only during the call, on a thread of the camera. */
    Action<byte[], int, int>? Frame { get; set; }
}

/** What the room needs of Windows. */
internal interface ITaoCallDevices
{
    ITaoCallSound CreateSound();
    ITaoCallPictureSink CreatePicture();
}

/** Cuts samples of any length into frames of one length. */
internal sealed class TaoCallFramer(int length, Action<short[]> frame)
{
    private readonly short[] _held = new short[length];
    private int _count;

    internal void Add(ReadOnlySpan<short> samples)
    {
        while (samples.Length > 0)
        {
            var taken = Math.Min(samples.Length, length - _count);
            samples[..taken].CopyTo(_held.AsSpan(_count));
            samples = samples[taken..];
            _count += taken;
            if (_count < length) return;
            _count = 0;
            frame((short[])_held.Clone());
        }
    }

    internal void Clear() => _count = 0;
}

/**
 * One voice between the network and the speaker, whose clocks are not the same. It begins with a small reserve, begins again
 * when it ran dry, and throws the oldest away when it grew too long. LiveKit has done the real jitter buffering already.
 */
internal sealed class TaoCallVoice
{
    internal const int Reserve = 3 * TaoLiveKitRequests.FrameSamples;
    internal const int Limit = 15 * TaoLiveKitRequests.FrameSamples;
    private readonly short[] _ring = new short[Limit];
    private int _start, _count;
    private bool _flowing;

    internal int Count => _count;

    internal void Add(ReadOnlySpan<short> samples)
    {
        if (samples.Length > Limit) samples = samples[^Limit..];
        var tooMany = _count + samples.Length - Limit;
        if (tooMany > 0)
        {
            // Down to the reserve at once: one jump instead of a delay that stays.
            var dropped = Math.Min(_count, Math.Max(tooMany, _count - Reserve));
            _start = (_start + dropped) % Limit;
            _count -= dropped;
        }
        foreach (var sample in samples)
        {
            _ring[(_start + _count) % Limit] = sample;
            _count++;
        }
    }

    /** Adds this voice to <paramref name="mix"/>; what is not there is silence. */
    internal void MixInto(int[] mix)
    {
        if (!_flowing && _count < Reserve) return;
        _flowing = true;
        var taken = Math.Min(mix.Length, _count);
        for (var index = 0; index < taken; index++) mix[index] += _ring[(_start + index) % Limit];
        _start = (_start + taken) % Limit;
        _count -= taken;
        if (taken < mix.Length) _flowing = false;
    }
}

/**
 * The gate of what is heard: only a voice that was let in is ever mixed, and it is silent from the moment it is taken out.
 * What goes to the speaker goes to <paramref name="played"/> too, for the echo canceller.
 */
internal sealed class TaoCallMixer
{
    private readonly object _lock = new();
    private readonly Dictionary<ulong, TaoCallVoice> _voices = [];
    private readonly TaoCallFramer _played;

    internal TaoCallMixer(Action<short[]> played) => _played = new TaoCallFramer(TaoLiveKitRequests.FrameSamples, played);

    internal void Allow(ulong voice) { lock (_lock) _voices.TryAdd(voice, new TaoCallVoice()); }
    internal void Remove(ulong voice) { lock (_lock) _voices.Remove(voice); }
    internal void Clear() { lock (_lock) _voices.Clear(); }

    /** Samples of a voice nobody let in are thrown away. */
    internal void Add(ulong voice, short[] samples)
    {
        lock (_lock) if (_voices.TryGetValue(voice, out var known)) known.Add(samples);
    }

    internal void Fill(short[] output)
    {
        var mix = new int[output.Length];
        lock (_lock) foreach (var voice in _voices.Values) voice.MixInto(mix);
        for (var index = 0; index < mix.Length; index++) output[index] = (short)Math.Clamp(mix[index], short.MinValue, short.MaxValue);
        _played.Add(output);
    }
}

/**
 * WebRTC's audio processing inside livekit-ffi: it takes what the speaker plays out of what the microphone hears, and evens
 * and cleans the voice. Two threads use it, the speaker's and the microphone's; the library has its own lock.
 */
internal sealed class TaoLiveKitEcho : IDisposable
{
    private const int FrameBytes = TaoLiveKitRequests.FrameSamples * sizeof(short);
    private readonly TaoLiveKitClient _client;
    private readonly TaoLiveKitHandle _apm;
    private readonly object _playedLock = new(), _heardLock = new();
    private IntPtr _playedBuffer = Marshal.AllocHGlobal(FrameBytes);
    private IntPtr _heardBuffer = Marshal.AllocHGlobal(FrameBytes);

    internal TaoLiveKitEcho(TaoLiveKitClient client)
    {
        _client = client;
        try { _apm = client.Own(client.Ask(TaoLiveKitRequests.NewApm(), TaoLiveKitRequests.ApmReply).Message(1)?.Handle ?? 0); }
        catch (Exception)
        {
            Marshal.FreeHGlobal(_playedBuffer);
            Marshal.FreeHGlobal(_heardBuffer);
            throw;
        }
    }

    internal void SetDelay(int milliseconds) => _client.Send(TaoLiveKitRequests.ApmDelay(_apm.Id, Math.Clamp(milliseconds, 0, 500)));

    /** One frame that goes to the speaker. */
    internal void Played(short[] frame)
    {
        lock (_playedLock)
        {
            if (_playedBuffer == IntPtr.Zero || frame.Length != TaoLiveKitRequests.FrameSamples) return;
            Marshal.Copy(frame, 0, _playedBuffer, frame.Length);
            _client.Send(TaoLiveKitRequests.ApmReverse(_apm.Id, _playedBuffer, frame.Length));
        }
    }

    /** One frame of the microphone, cleaned in place. A frame that could not be cleaned is silence, not an echo. */
    internal void Clean(short[] frame)
    {
        lock (_heardLock)
        {
            if (_heardBuffer == IntPtr.Zero || frame.Length != TaoLiveKitRequests.FrameSamples) { Array.Clear(frame); return; }
            Marshal.Copy(frame, 0, _heardBuffer, frame.Length);
            var answer = _client.Ask(TaoLiveKitRequests.ApmStream(_apm.Id, _heardBuffer, frame.Length), TaoLiveKitRequests.ApmStreamReply);
            if (answer.Has(1)) Array.Clear(frame);
            else Marshal.Copy(_heardBuffer, frame, 0, frame.Length);
        }
    }

    public void Dispose()
    {
        lock (_playedLock)
        lock (_heardLock)
        {
            if (_playedBuffer == IntPtr.Zero) return;
            Marshal.FreeHGlobal(_playedBuffer);
            Marshal.FreeHGlobal(_heardBuffer);
            _playedBuffer = _heardBuffer = IntPtr.Zero;
            _apm.Dispose();
        }
    }
}

/** Turns a picture that came lying on its side; the phones send theirs so. */
internal static class TaoCallPixels
{
    /** <paramref name="quarterTurns"/> clockwise. Bgra8 without padding, in and out. */
    internal static (int[] Pixels, int Width, int Height) Upright(int[] pixels, int width, int height, int quarterTurns)
    {
        if ((quarterTurns & 3) == 0) return (pixels, width, height);
        var turned = new int[width * height];
        var (newWidth, newHeight) = (quarterTurns & 1) == 1 ? (height, width) : (width, height);
        for (var y = 0; y < height; y++)
        {
            for (var x = 0; x < width; x++)
            {
                var (toX, toY) = (quarterTurns & 3) switch
                {
                    1 => (height - 1 - y, x),
                    2 => (width - 1 - x, height - 1 - y),
                    _ => (y, width - 1 - x),
                };
                turned[toY * newWidth + toX] = pixels[y * width + x];
            }
        }
        return (turned, newWidth, newHeight);
    }
}
