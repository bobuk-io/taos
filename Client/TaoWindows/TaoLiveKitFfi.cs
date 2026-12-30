using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Threading.Channels;

namespace TaoWindows;

/** The four C functions of livekit-ffi, behind an interface so that the tests need no library. */
internal interface ITaoLiveKitNative
{
    /** Sends one FfiRequest and returns the bytes of its FfiResponse; throws when the library refused it. */
    byte[] Request(byte[] request);
    /** Gives a handle back; false when it was not there. */
    bool Drop(ulong handle);
}

/**
 * livekit_ffi.dll (docs/windows-calls.md "The library"). One for the process: the library keeps one server
 * and one callback. Its log stays off, because it could name rooms and people.
 */
internal sealed class TaoLiveKitNative : ITaoLiveKitNative
{
    private const string Library = "livekit_ffi";
    private static readonly string[] Exports = ["livekit_ffi_initialize", "livekit_ffi_request", "livekit_ffi_drop_handle", "livekit_ffi_dispose"];
    // Held here for good: the library calls it from its own threads as long as the process lives.
    private static readonly EventCallback Callback = OnEvent;
    private static Action<byte[]>? _events;

    private TaoLiveKitNative() { }

    /** Whether the file is there, loads and has the functions; nothing of it is started. */
    internal static bool Probe()
    {
        var path = Path.Combine(AppContext.BaseDirectory, Library + ".dll");
        return File.Exists(path) && NativeLibrary.TryLoad(path, out var module)
            && Exports.All(name => NativeLibrary.TryGetExport(module, name, out _)); // It stays loaded: DllImport finds it by its name.
    }

    /** Null without a library that works; then the client has no calls. <paramref name="events"/> is called on the library's threads. */
    internal static TaoLiveKitNative? Start(Action<byte[]> events)
    {
        if (_events is not null) throw new InvalidOperationException("LiveKit is started already.");
        try
        {
            if (!Probe()) return null;
            _events = events;
            livekit_ffi_initialize(Callback, false, "taos-windows", "1");
            return new TaoLiveKitNative();
        }
        catch (Exception error) when (error is DllNotFoundException or BadImageFormatException or EntryPointNotFoundException)
        {
            _events = null;
            return null;
        }
    }

    public byte[] Request(byte[] request)
    {
        var handle = livekit_ffi_request(request, (UIntPtr)(uint)request.Length, out var reply, out var length);
        // The library writes the reason to its own log only.
        if (handle == 0) throw new InvalidOperationException("LiveKit refused a request.");
        try
        {
            var bytes = new byte[checked((int)length.ToUInt64())];
            if (bytes.Length > 0) Marshal.Copy(reply, bytes, 0, bytes.Length);
            return bytes;
        }
        finally { livekit_ffi_drop_handle(handle); }
    }

    public bool Drop(ulong handle) => livekit_ffi_drop_handle(handle);

    /** At the end of the process: leaves every room, but does not hold up the end for longer than <paramref name="time"/>. */
    internal static void Stop(TimeSpan time)
    {
        if (_events is null) return;
        Task.Run(livekit_ffi_dispose).Wait(time);
    }

    /** The bytes are the library's only until this returns, and it must not be held up. */
    private static void OnEvent(IntPtr data, UIntPtr length)
    {
        try
        {
            var bytes = new byte[checked((int)length.ToUInt64())];
            if (bytes.Length > 0) Marshal.Copy(data, bytes, 0, bytes.Length);
            _events?.Invoke(bytes);
        }
        catch (Exception) { /* An exception must not pass into the library's thread. */ }
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void EventCallback(IntPtr data, UIntPtr length);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern void livekit_ffi_initialize(EventCallback callback, [MarshalAs(UnmanagedType.I1)] bool captureLogs,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string sdk, [MarshalAs(UnmanagedType.LPUTF8Str)] string sdkVersion);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern ulong livekit_ffi_request(byte[] data, UIntPtr length, out IntPtr reply, out UIntPtr replyLength);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    [return: MarshalAs(UnmanagedType.I1)]
    private static extern bool livekit_ffi_drop_handle(ulong handle);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern void livekit_ffi_dispose();
}

/** One object of the library that this side owns, given back exactly once. */
internal sealed class TaoLiveKitHandle(ITaoLiveKitNative native, ulong id) : IDisposable
{
    private int _dropped;

    internal ulong Id => Volatile.Read(ref _dropped) == 0 ? id : throw new ObjectDisposedException(nameof(TaoLiveKitHandle));

    public void Dispose()
    {
        if (id != 0 && Interlocked.Exchange(ref _dropped, 1) == 0) native.Drop(id);
    }
}

/** A decoded picture: tightly packed Bgra8 that is there only during the call. */
internal delegate void TaoLiveKitPicture(IntPtr pixels, int width, int height, int quarterTurns);

/**
 * Requests, the answers that come later, and who gets which event. Events leave the library's threads at once and are read
 * one after another on a thread of this class, so that nothing here ever holds the library up.
 */
internal sealed class TaoLiveKitClient
{
    private readonly Channel<byte[]> _incoming = Channel.CreateUnbounded<byte[]>(new UnboundedChannelOptions { SingleReader = true });
    private readonly ConcurrentDictionary<ulong, TaskCompletionSource<TaoProtoMessage>> _waiting = new();
    private readonly ConcurrentDictionary<ulong, Action<TaoProtoMessage>> _rooms = new();
    private readonly ConcurrentDictionary<ulong, Action<short[]>> _sounds = new();
    private readonly ConcurrentDictionary<ulong, TaoLiveKitPicture> _pictures = new();
    private readonly ITaoLiveKitNative? _native;
    private long _lastId;

    internal TaoLiveKitClient(ITaoLiveKitNative native) => _native = native;

    private TaoLiveKitClient(Func<Action<byte[]>, ITaoLiveKitNative?> start)
    {
        _native = start(bytes => _incoming.Writer.TryWrite(bytes));
        if (_native is not null) _ = Task.Run(ReadAsync);
    }

    /** Null when the library does not start. */
    internal static TaoLiveKitClient? Start(Func<Action<byte[]>, ITaoLiveKitNative?> start)
    {
        var client = new TaoLiveKitClient(start);
        return client._native is null ? null : client;
    }

    internal ITaoLiveKitNative Native => _native!;
    /** The library said that something in it broke down: it is not used again in this process. */
    internal bool IsBroken { get; private set; }
    /** On this class's thread. */
    internal event Action? Broke;

    /** An answer, already the message of <paramref name="reply"/>'s number. */
    internal TaoProtoMessage Ask(byte[] request, int reply) =>
        TaoProtoMessage.Read(Send(request)).Message(reply) ?? throw new InvalidOperationException("LiveKit gave an unexpected answer.");

    internal byte[] Send(byte[] request)
    {
        if (IsBroken) throw new InvalidOperationException(TaoText.Get("call_library_broken"));
        return Native.Request(request);
    }

    /** What no answer is awaited for. */
    internal ulong NextId() => (ulong)Interlocked.Increment(ref _lastId);

    /** A request whose answer comes as an event. The id is this side's, so the answer cannot come before it is expected. */
    internal async Task<TaoProtoMessage> CallAsync(Func<ulong, byte[]> request)
    {
        var id = NextId();
        var done = new TaskCompletionSource<TaoProtoMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        _waiting[id] = done;
        try
        {
            var bytes = request(id);
            try { Send(bytes); }
            finally { Array.Clear(bytes); } // The way into a room has its token and key in it.
            if (IsBroken) throw new InvalidOperationException(TaoText.Get("call_library_broken"));
            return await done.Task;
        }
        finally { _waiting.TryRemove(id, out _); }
    }

    internal TaoLiveKitHandle Own(ulong handle) => new(Native, handle);

    internal void Listen(ulong room, Action<TaoProtoMessage> events) => _rooms[room] = events;
    internal void Forget(ulong room) => _rooms.TryRemove(room, out _);
    internal void ListenToSound(ulong stream, Action<short[]> frames) => _sounds[stream] = frames;
    internal void ListenToPicture(ulong stream, TaoLiveKitPicture frames) => _pictures[stream] = frames;
    internal void ForgetStream(ulong stream) { _sounds.TryRemove(stream, out _); _pictures.TryRemove(stream, out _); }

    private async Task ReadAsync()
    {
        await foreach (var bytes in _incoming.Reader.ReadAllAsync())
        {
            try { Dispatch(bytes); }
            catch (Exception) { /* One event that cannot be read or handled costs only itself. */ }
        }
    }

    internal void Dispatch(byte[] bytes)
    {
        var read = TaoProtoMessage.Read(bytes);
        if (read.Message(TaoLiveKitRequests.AudioStreamEvent) is { } sound) { Sound(sound); return; }
        if (read.Message(TaoLiveKitRequests.VideoStreamEvent) is { } picture) { Picture(picture); return; }
        if (read.Message(TaoLiveKitRequests.RoomEvent) is { } room)
        {
            if (_rooms.TryGetValue(room.UInt(1), out var events)) events(room);
            else TaoLiveKitOwned.DropAll(Native, room);
            return;
        }
        if (read.Has(TaoLiveKitRequests.PanicEvent)) { BreakDown(); return; }
        foreach (var number in Answers)
        {
            if (read.Message(number) is not { } answer) continue;
            if (_waiting.TryRemove(answer.UInt(1), out var waiting)) waiting.TrySetResult(answer);
            return;
        }
    }

    private static readonly int[] Answers =
    [
        TaoLiveKitRequests.ConnectEvent, TaoLiveKitRequests.DisconnectEvent, TaoLiveKitRequests.PublishTrackEvent,
        TaoLiveKitRequests.UnpublishTrackEvent, TaoLiveKitRequests.PublishDataEvent, TaoLiveKitRequests.CaptureAudioEvent, TaoLiveKitRequests.StatsEvent,
    ];

    /** AudioStreamEvent { stream_handle 1, frame_received 2 { frame 1 { handle 1, info 2 { ptr 1, channels 2, rate 3, samples 4 } } } }. */
    private void Sound(TaoProtoMessage message)
    {
        if (message.Message(2)?.Message(1) is not { } frame) return;
        using var owned = Own(frame.Handle);
        if (frame.Message(2) is not { } info || !_sounds.TryGetValue(message.UInt(1), out var frames)) return;
        // It was asked for in this form; anything else would only be noise.
        if (info.Int(2) != 1 || info.Int(3) != TaoLiveKitRequests.SampleRate || info.Int(4) is not (> 0 and <= TaoLiveKitRequests.SampleRate)) return;
        var samples = new short[info.Int(4)];
        Marshal.Copy(Pointer(info.UInt(1)), samples, 0, samples.Length);
        frames(samples);
    }

    /** VideoStreamEvent { stream_handle 1, frame_received 2 { buffer 1 { handle 1, info 2 { type 1, width 2, height 3, ptr 4, stride 6 } }, rotation 3 } }. */
    private void Picture(TaoProtoMessage message)
    {
        if (message.Message(2) is not { } received || received.Message(1) is not { } buffer) return;
        using var owned = Own(buffer.Handle);
        if (buffer.Message(2) is not { } info || !_pictures.TryGetValue(message.UInt(1), out var frames)) return;
        var (width, height) = (info.Int(2), info.Int(3));
        if (width is <= 0 or > 8192 || height is <= 0 or > 8192 || (info.Has(6) && info.Int(6) != width * 4)) return;
        frames(Pointer(info.UInt(4)), width, height, received.Int(3) & 3);
    }

    private void BreakDown()
    {
        IsBroken = true;
        foreach (var id in _waiting.Keys.ToList())
            if (_waiting.TryRemove(id, out var waiting)) waiting.TrySetException(new InvalidOperationException(TaoText.Get("call_library_broken")));
        Broke?.Invoke();
    }

    internal static IntPtr Pointer(ulong address) => new(unchecked((long)address));
}

/** The objects that come with a room's events and belong to this side from then on. */
internal static class TaoLiveKitOwned
{
    /** RoomEvent's numbers: participant_connected, track_published, track_subscribed, data_packet_received. */
    internal const int ParticipantConnected = 2, TrackPublished = 7, TrackSubscribed = 9, DataReceived = 27;

    internal static void DropAll(ITaoLiveKitNative native, TaoProtoMessage roomEvent)
    {
        foreach (var handle in new[]
        {
            roomEvent.Message(ParticipantConnected)?.Message(1)?.Handle,
            roomEvent.Message(TrackPublished)?.Message(2)?.Handle,
            roomEvent.Message(TrackSubscribed)?.Message(2)?.Handle,
            roomEvent.Message(DataReceived)?.Message(4)?.Message(1)?.Handle,
        })
            if (handle is > 0) native.Drop(handle.Value);
    }
}
