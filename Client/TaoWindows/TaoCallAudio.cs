using System.Runtime.InteropServices;
using Windows.Devices.Enumeration;
using Windows.Foundation;
using Windows.Media;
using Windows.Media.Audio;
using Windows.Media.Capture;
using Windows.Media.MediaProperties;
using Windows.Media.Render;
using WinRT;

namespace TaoWindows;

/**
 * The call's devices through Windows' AudioGraph, which needs no package identity: one graph for the speaker and one for the
 * microphone, so that muting or changing the one never touches the other. Both work in 48 kHz mono floats; Windows converts
 * from and to what the device has. The echo is not taken out here but by TaoLiveKitEcho: the microphone is therefore opened
 * as MediaCategory.Media, for which Windows adds no voice processing of its own, and never as Communications.
 */
internal sealed class TaoCallAudio : ITaoCallSound
{
    private readonly object _lock = new();
    private Capture? _microphone;
    private Playback? _speaker;
    // Raised by every open and close: an open that is overtaken closes what it opened.
    private int _microphoneTurn, _speakerTurn;
    private bool _disposed;

    public Action<bool>? Lost { get; set; }

    public int DelayMilliseconds
    {
        get { lock (_lock) return (_microphone?.LatencyMilliseconds ?? 0) + (_speaker?.LatencyMilliseconds ?? 0); }
    }

    public async Task OpenMicrophoneAsync(string deviceId, Action<short[]> frame)
    {
        CloseMicrophone();
        int turn;
        lock (_lock) turn = _microphoneTurn;
        var opened = await Capture.OpenAsync(deviceId, frame, () => WasLost(capture: true, turn));
        lock (_lock)
        {
            if (!_disposed && turn == _microphoneTurn) { _microphone = opened; opened = null; }
        }
        if (opened is null) return;
        opened.Close();
        throw new OperationCanceledException();
    }

    public void CloseMicrophone()
    {
        Capture? closing;
        lock (_lock) { _microphoneTurn++; closing = _microphone; _microphone = null; }
        closing?.Close();
    }

    public async Task OpenSpeakerAsync(string deviceId, Action<short[]> fill)
    {
        CloseSpeaker();
        int turn;
        lock (_lock) turn = _speakerTurn;
        var opened = await Playback.OpenAsync(deviceId, fill, () => WasLost(capture: false, turn));
        lock (_lock)
        {
            if (!_disposed && turn == _speakerTurn) { _speaker = opened; opened = null; }
        }
        if (opened is null) return;
        opened.Close();
        throw new OperationCanceledException();
    }

    public void CloseSpeaker()
    {
        Playback? closing;
        lock (_lock) { _speakerTurn++; closing = _speaker; _speaker = null; }
        closing?.Close();
    }

    public void Dispose()
    {
        lock (_lock) _disposed = true;
        CloseMicrophone();
        CloseSpeaker();
    }

    private void WasLost(bool capture, int turn)
    {
        lock (_lock) if (_disposed || turn != (capture ? _microphoneTurn : _speakerTurn)) return;
        Lost?.Invoke(capture);
    }

    private static AudioEncodingProperties Format()
    {
        var format = AudioEncodingProperties.CreatePcm(TaoLiveKitRequests.SampleRate, 1, 32);
        format.Subtype = MediaEncodingSubtypes.Float;
        return format;
    }

    private static async Task<DeviceInformation?> FindAsync(string deviceId)
    {
        if (deviceId.Length == 0) return null;
        return await DeviceInformation.CreateFromIdAsync(deviceId) ?? throw new InvalidOperationException(TaoText.Get("call_device_missing"));
    }

    /** <paramref name="speaker"/> null: Windows' own; the graph then follows a change of it by itself. */
    private static async Task<AudioGraph> CreateGraphAsync(DeviceInformation? speaker)
    {
        var settings = new AudioGraphSettings(AudioRenderCategory.Communications) { EncodingProperties = Format() };
        if (speaker is not null) settings.PrimaryRenderDevice = speaker;
        var result = await AudioGraph.CreateAsync(settings);
        if (result.Status != AudioGraphCreationStatus.Success) throw new InvalidOperationException(TaoText.Get("call_speaker_failed", result.Status));
        return result.Graph;
    }

    private static int Latency(AudioGraph graph) => (int)((long)graph.LatencyInSamples * 1000 / TaoLiveKitRequests.SampleRate);

    /** The samples of a frame Windows gave. */
    private static float[] Read(AudioFrame frame)
    {
        using var buffer = frame.LockBuffer(AudioBufferAccessMode.Read);
        var samples = new float[buffer.Length / sizeof(float)];
        if (samples.Length == 0) return samples;
        using var reference = buffer.CreateReference();
        reference.As<IMemoryBufferByteAccess>().GetBuffer(out var bytes, out _);
        Marshal.Copy(bytes, samples, 0, samples.Length);
        return samples;
    }

    private static AudioFrame Write(float[] samples)
    {
        var frame = new AudioFrame((uint)(samples.Length * sizeof(float)));
        using var buffer = frame.LockBuffer(AudioBufferAccessMode.Write);
        using var reference = buffer.CreateReference();
        reference.As<IMemoryBufferByteAccess>().GetBuffer(out var bytes, out _);
        Marshal.Copy(samples, 0, bytes, samples.Length);
        return frame;
    }

    private sealed class Capture
    {
        private readonly object _running = new();
        private readonly Action<short[]> _frame;
        private readonly Action _lost;
        private readonly AudioGraph _graph;
        private AudioFrameOutputNode? _output;
        private bool _closed;

        private Capture(AudioGraph graph, Action<short[]> frame, Action lost) { _graph = graph; _frame = frame; _lost = lost; }

        internal int LatencyMilliseconds { get; private set; }

        internal static async Task<Capture> OpenAsync(string deviceId, Action<short[]> frame, Action lost)
        {
            var device = await FindAsync(deviceId);
            var capture = new Capture(await CreateGraphAsync(null), frame, lost);
            try
            {
                await capture.StartAsync(device);
                return capture;
            }
            catch (Exception) { capture.Close(); throw; }
        }

        private async Task StartAsync(DeviceInformation? device)
        {
            var created = device is null
                ? await _graph.CreateDeviceInputNodeAsync(MediaCategory.Media, Format())
                : await _graph.CreateDeviceInputNodeAsync(MediaCategory.Media, Format(), device);
            if (created.Status == AudioDeviceNodeCreationStatus.AccessDenied) throw new UnauthorizedAccessException(TaoText.Get("voice_no_access"));
            if (created.Status != AudioDeviceNodeCreationStatus.Success) throw new InvalidOperationException(TaoText.Get("call_microphone_failed", created.Status));
            _output = _graph.CreateFrameOutputNode(Format());
            created.DeviceInputNode.AddOutgoingConnection(_output);
            _graph.QuantumStarted += Heard;
            _graph.UnrecoverableErrorOccurred += Failed;
            LatencyMilliseconds = Latency(_graph);
            _graph.Start();
        }

        private void Heard(AudioGraph sender, object args)
        {
            try
            {
                lock (_running)
                {
                    if (_closed || _output is not { } output) return;
                    using var frame = output.GetFrame();
                    var heard = Read(frame);
                    var samples = new short[heard.Length];
                    for (var index = 0; index < heard.Length; index++) samples[index] = (short)Math.Clamp(heard[index] * 32767f, -32768f, 32767f);
                    if (samples.Length > 0) _frame(samples);
                }
            }
            catch (Exception) { /* One quantum; nothing may pass into the graph's thread. */ }
        }

        private void Failed(AudioGraph sender, AudioGraphUnrecoverableErrorOccurredEventArgs args) => _lost();

        /** After the lock no frame goes out any more; the graph is closed outside of it, as it may wait for its own thread. */
        internal void Close()
        {
            lock (_running) { if (_closed) return; _closed = true; }
            _graph.QuantumStarted -= Heard;
            _graph.UnrecoverableErrorOccurred -= Failed;
            try { _graph.Stop(); }
            catch (Exception) { /* It broke down already. */ }
            _graph.Dispose();
        }
    }

    private sealed class Playback
    {
        private readonly object _running = new();
        private readonly Action<short[]> _fill;
        private readonly Action _lost;
        private readonly AudioGraph _graph;
        private AudioFrameInputNode? _input;
        private bool _closed;

        private Playback(AudioGraph graph, Action<short[]> fill, Action lost) { _graph = graph; _fill = fill; _lost = lost; }

        internal int LatencyMilliseconds { get; private set; }

        internal static async Task<Playback> OpenAsync(string deviceId, Action<short[]> fill, Action lost)
        {
            var playback = new Playback(await CreateGraphAsync(await FindAsync(deviceId)), fill, lost);
            try
            {
                await playback.StartAsync();
                return playback;
            }
            catch (Exception) { playback.Close(); throw; }
        }

        private async Task StartAsync()
        {
            var created = await _graph.CreateDeviceOutputNodeAsync();
            if (created.Status != AudioDeviceNodeCreationStatus.Success) throw new InvalidOperationException(TaoText.Get("call_speaker_failed", created.Status));
            _input = _graph.CreateFrameInputNode(Format());
            _input.AddOutgoingConnection(created.DeviceOutputNode);
            _input.QuantumStarted += Asked;
            _graph.UnrecoverableErrorOccurred += Failed;
            LatencyMilliseconds = Latency(_graph);
            _graph.Start();
        }

        private void Asked(AudioFrameInputNode sender, FrameInputNodeQuantumStartedEventArgs args)
        {
            try
            {
                lock (_running)
                {
                    if (_closed || args.RequiredSamples <= 0) return;
                    var samples = new short[args.RequiredSamples];
                    _fill(samples);
                    var played = new float[samples.Length];
                    for (var index = 0; index < samples.Length; index++) played[index] = samples[index] / 32768f;
                    sender.AddFrame(Write(played)); // The graph's from now on: closing it here could take it away.
                }
            }
            catch (Exception) { /* One quantum of silence. */ }
        }

        private void Failed(AudioGraph sender, AudioGraphUnrecoverableErrorOccurredEventArgs args) => _lost();

        internal void Close()
        {
            lock (_running) { if (_closed) return; _closed = true; }
            if (_input is not null) _input.QuantumStarted -= Asked;
            _graph.UnrecoverableErrorOccurred -= Failed;
            try { _graph.Stop(); }
            catch (Exception) { /* It broke down already. */ }
            _graph.Dispose();
        }
    }

    [ComImport, Guid("5B0D3235-4DBA-4D44-865E-8F1D0E4FD04D"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMemoryBufferByteAccess
    {
        void GetBuffer(out IntPtr buffer, out uint capacity);
    }
}
