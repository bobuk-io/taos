using System.Runtime.InteropServices;
using System.Text;
using TaoWindows;

/**
 * The layer over livekit-ffi without the library, a device or a network: what is asked of it byte by byte, who gives which
 * object back, the encryption's numbers and what may be heard. That LiveKit, a microphone, a speaker or a camera works is
 * shown by none of this.
 */
internal static class TaoLiveKitTests
{
    private const string Me = "me:pc";
    private const string Anna = "anna:phone";
    private const string Key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";

    internal static async Task RunAsync()
    {
        Wire();
        Encryption();
        Handles();
        Sound();
        Pixels();
        await AnswersAsync();
        await RoomAsync();
        await GateAsync();
        await ReconnectAsync();
        await PublishAsync();
        await RefusedAsync();
        await LateJoinAsync();
        Check(!TaoCallMedia.IsSwitchedOn, "Calls stay switched off until a real one has passed");
        Console.WriteLine("LiveKit layer: wire, encryption parameters, handles, sound, track gate and reconnects passed (no library, no device).");
    }

    private static void Wire()
    {
        var bytes = new TaoProtoWriter().UInt(1, 150).Text(2, "testing").Int(4, -1).Bool(5, true).Double(6, 1).ToArray();
        // The examples of protobuf's own encoding guide: 150 and "testing"; -1 takes ten bytes.
        Check(Convert.ToHexString(bytes) == "089601" + "120774657374696E67" + "20FFFFFFFFFFFFFFFFFF01" + "2801" + "31000000000000F03F", "Protobuf's bytes");
        var read = TaoProtoMessage.Read(bytes);
        Check(read.UInt(1) == 150 && read.Text(2) == "testing" && read.Int(4) == -1 && read.Bool(5) && !read.Has(3) && read.Text(3) is null && read.Message(3) is null, "It reads its own");
        Check(TaoProtoMessage.Read(new byte[] { 0x4A, 0x02, 0x01, 0x02 }).Ints(9).SequenceEqual([1, 2])
            && TaoProtoMessage.Read(new byte[] { 0x48, 0x01, 0x48, 0x02 }).Ints(9).SequenceEqual([1, 2]), "A list, packed or not");
        foreach (var damaged in new byte[][] { [0x08], [0x12, 0x05, 0x01], [0x09, 0x00], [0x0B], [0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01] })
        {
            var refused = false;
            try { TaoProtoMessage.Read(damaged); }
            catch (InvalidDataException) { refused = true; }
            Check(refused, "Damaged bytes are refused");
        }

        var options = TaoProtoMessage.Read(TaoLiveKitRequests.PublishCamera(5, 6, 7)).Message(5)!;
        Check(options.UInt(1) == 6 && options.UInt(2) == 7 && options.UInt(4) == 5
            && options.Message(3) is { } camera && camera.Has(3) && camera.Int(3) == 0 && camera.Has(6) && !camera.Bool(6) && camera.Int(7) == 1
            && camera.Message(1)!.UInt(1) == 1_700_000 && BitConverter.UInt64BitsToDouble(camera.Message(1)!.UInt(2)) == 30, "The camera: VP8, one layer, 1.7 Mbit/s, 30 frames");
    }

    /** The values of Client/TaoS, Client/TaoAndroid and Bot/ (docs/windows-calls.md "Encryption"). */
    private static void Encryption()
    {
        var connect = TaoProtoMessage.Read(TaoLiveKitRequests.Connect(9, "wss://room.example", "token", Key)).Message(3)!;
        Check(connect.Text(1) == "wss://room.example" && connect.Text(2) == "token" && connect.UInt(4) == 9, "The way in");
        var room = connect.Message(3)!;
        Check(room.Has(1) && !room.Bool(1), "Nothing is subscribed by itself: the library's own default is on");
        Check(!room.Has(4) && room.Message(7) is not null, "The option that seals the data packets too");
        var encryption = room.Message(7)!;
        var provider = encryption.Message(2)!;
        Check(encryption.Int(1) == 1, "AES-GCM");
        Check(provider.Text(1) == Key && Encoding.UTF8.GetByteCount(Key) == 43, "The key's text, not the bytes it stands for");
        Check(provider.Text(3) == "LKFrameEncryptionKey" && provider.Int(2) == 16 && provider.Int(4) == -1 && provider.Int(5) == 16, "Salt, window, tolerance, ring");
        Check(provider.Has(6) && provider.Int(6) == 0, "PBKDF2");
        var refused = false;
        try { TaoLiveKitRequests.Connect(1, "wss://room.example", "token", ""); }
        catch (InvalidOperationException) { refused = true; }
        Check(refused, "Without a key there is no room, and no open one either");
    }

    private static void Handles()
    {
        var native = new Library();
        var handle = new TaoLiveKitHandle(native, 7);
        Check(handle.Id == 7, "It has its number");
        handle.Dispose();
        handle.Dispose();
        Check(native.Dropped.SequenceEqual([7UL]), "It is given back once");
        var gone = false;
        try { _ = handle.Id; }
        catch (ObjectDisposedException) { gone = true; }
        Check(gone, "And is not used after that");
        new TaoLiveKitHandle(native, 0).Dispose();
        Check(native.Dropped.Count == 1, "There is no object 0");
    }

    private static void Sound()
    {
        var frames = new List<short[]>();
        var framer = new TaoCallFramer(4, frames.Add);
        framer.Add([1, 2, 3]);
        framer.Add([4, 5, 6, 7, 8, 9]);
        Check(frames.Count == 2 && frames[0].SequenceEqual(new short[] { 1, 2, 3, 4 }) && frames[1].SequenceEqual(new short[] { 5, 6, 7, 8 }), "Frames of one length");

        var played = 0;
        var mixer = new TaoCallMixer(_ => played++);
        var output = new short[TaoLiveKitRequests.FrameSamples];
        var loud = Enumerable.Repeat((short)30000, TaoLiveKitRequests.FrameSamples).ToArray();
        for (var count = 0; count < 5; count++) mixer.Add(1, loud);
        mixer.Fill(output);
        Check(output.All(sample => sample == 0) && played == 1, "A voice that was not let in is silence, whatever comes");
        mixer.Allow(1);
        mixer.Allow(2);
        mixer.Add(1, loud);
        mixer.Fill(output);
        Check(output.All(sample => sample == 0), "It waits for a small reserve");
        for (var count = 0; count < 4; count++) { mixer.Add(1, loud); mixer.Add(2, loud); }
        mixer.Fill(output);
        Check(output.All(sample => sample == short.MaxValue), "Two loud voices do not wrap around");
        mixer.Remove(1);
        mixer.Remove(2);
        mixer.Fill(output);
        Check(output.All(sample => sample == 0), "Silent at once when it is taken out");

        var voice = new TaoCallVoice();
        for (var count = 0; count < 40; count++) voice.Add(loud);
        Check(voice.Count <= TaoCallVoice.Limit, "A voice that runs ahead does not pile up");
        for (var count = 0; count < 20; count++) voice.MixInto(new int[TaoLiveKitRequests.FrameSamples]);
        var mix = new int[TaoLiveKitRequests.FrameSamples];
        voice.Add(loud);
        voice.MixInto(mix);
        Check(mix.All(sample => sample == 0), "Run dry, it gathers its reserve again");
    }

    private static void Pixels()
    {
        // 1 2 3
        // 4 5 6
        int[] pixels = [1, 2, 3, 4, 5, 6];
        Check(Turned(0) == "3x2 1,2,3,4,5,6", "Upright already");
        Check(Turned(1) == "2x3 4,1,5,2,6,3", "A quarter clockwise");
        Check(Turned(2) == "3x2 6,5,4,3,2,1", "Upside down");
        Check(Turned(3) == "2x3 3,6,2,5,1,4", "A quarter back");

        string Turned(int quarters)
        {
            var (turned, width, height) = TaoCallPixels.Upright(pixels, 3, 2, quarters);
            return $"{width}x{height} {string.Join(",", turned)}";
        }
    }

    private static async Task AnswersAsync()
    {
        var native = new Library();
        var client = new TaoLiveKitClient(native);
        byte[]? sent = null;
        var waiting = client.CallAsync(next => sent = TaoLiveKitRequests.Stats(next, 3));
        Check(!waiting.IsCompleted && sent!.All(value => value == 0), "What was sent is wiped");
        var id = native.Requests[^1].Message(19)!.UInt(2);
        client.Dispatch(Event(17, new TaoProtoWriter().UInt(1, id + 1)));
        client.Dispatch(Event(17, new TaoProtoWriter().UInt(1, id).Text(2, "no")));
        Check((await waiting).Text(2) == "no", "Each answer finds its own request");

        // Sound that nobody listens to any more is still given back.
        native.Dropped.Clear();
        client.Dispatch(SoundEvent(native, stream: 50, frame: 51));
        Check(native.Dropped.SequenceEqual([51UL]), "A late frame is given back");
        client.Dispatch(Event(1, new TaoProtoWriter().UInt(1, 99).Message(7, new TaoProtoWriter().Text(1, Anna).Message(2, Owned(52, new TaoProtoWriter())))));
        Check(native.Dropped.SequenceEqual([51UL, 52UL]), "And so is an event of a room that is gone");

        var broken = client.CallAsync(next => TaoLiveKitRequests.Stats(next, 3));
        client.Dispatch(Event(20, new TaoProtoWriter().Text(1, "panic")));
        var failed = false;
        try { await broken; }
        catch (InvalidOperationException) { failed = true; }
        try { client.Send([]); failed = false; }
        catch (InvalidOperationException) { }
        Check(failed && client.IsBroken, "A library that broke down is not used again");
    }

    private static async Task RoomAsync()
    {
        var call = await JoinAsync(microphone: true);
        Check(call.Room is { IsConnected: true, OwnIdentity: Me, HasOwnMicrophone: true, MayPublishCamera: false } && call.Room.Others.Single() == Anna, "Joined");
        Check(call.Native.Names.IndexOf(83) > call.Native.Names.IndexOf(3), "The library is told that events may come");
        Check(call.Room.Tracks.Count == 2 && call.Room.Tracks.All(track => !track.IsSubscribed) && !call.Native.Names.Contains(8), "What was there already is listed, and none of it asked for");

        call.Native.Clear();
        call.Sound.Speak();
        Check(call.Native.Names.SequenceEqual([51, 27]), "The echo is taken out, then the voice goes out");
        await call.Room.SetMicrophoneAsync(false);
        Check(!call.Sound.MicrophoneOpen && !call.Room.HasOwnMicrophone && call.Native.Names[^1] == 17, "Muted: the device is closed");
        call.Native.Clear();
        call.Sound.Speak();
        Check(!call.Native.Names.Contains(27), "And nothing goes out");
        await call.Room.SetMicrophoneAsync(true);
        Check(call.Room.HasOwnMicrophone && !call.Native.Names.Contains(5), "Unmuted without a second track");

        call.Native.KeepsQuiet = true; // The server does not answer any more.
        call.Room.Dispose();
        Check(call.Sound is { Disposed: true, MicrophoneOpen: false, SpeakerOpen: false }, "The devices are closed when Dispose returns, whatever the server does");
        call.Native.Clear();
        call.Sound.Speak();
        Check(!call.Native.Names.Contains(27), "Nothing goes out after the end");
        call.Room.Dispose();
    }

    private static async Task GateAsync()
    {
        var call = await JoinAsync(microphone: false);
        // A track that comes although nobody asked for it, as a hostile server could have it.
        call.Subscribed("mic", track: 70);
        Check(call.Native.Dropped.Contains(70) && !call.Native.Names.Contains(25), "It is given back and never decoded");
        Check(call.Native.Requests[^1].Message(8) is { } refusal && !refusal.Bool(1) && refusal.UInt(2) == 21, "And refused");

        var refused = false;
        try { await call.Room.SetSubscribedAsync("open", true); }
        catch (InvalidOperationException) { refused = true; }
        call.Subscribed("open", track: 71);
        Check(refused && call.Native.Dropped.Contains(71) && !call.Native.Names.Contains(25), "An open track is never taken, even when it is asked for");

        await call.Room.SetSubscribedAsync("mic", true);
        await call.Room.SetSubscribedAsync("mic", true);
        Check(call.Native.Names.Count(name => name == 8) == 3, "Asked for once"); // Two refusals before it.
        call.Subscribed("mic", track: 72);
        Check(call.Native.Names.Contains(25) && call.Room.Tracks.Single(track => track.Sid == "mic").IsSubscribed, "Taken");
        var stream = call.Native.LastHandle;
        for (var count = 0; count < 4; count++) call.Client.Dispatch(SoundEvent(call.Native, stream, 500 + (ulong)count));
        Check(call.Sound.Listen().Any(sample => sample != 0) && call.Native.Dropped.Contains(503), "It is heard, and each frame is given back");
        for (var count = 0; count < 4; count++) call.Client.Dispatch(SoundEvent(call.Native, stream, 600 + (ulong)count));
        await call.Room.SetSubscribedAsync("mic", false);
        Check(call.Sound.Listen().All(sample => sample == 0) && call.Native.Dropped.Contains(stream) && call.Native.Dropped.Contains(72), "Refused, it is silent at once");

        // The silent mismatch of the keys: packets come, nothing opens, the library says nothing.
        Check(!call.Room.CheckDecryption(Anna, Stats(3)) && call.Events.Encryption.Count == 0, "Too few packets to tell");
        Check(call.Room.CheckDecryption(Anna, Stats(400)) && call.Events.Encryption.Count == 1, "Many packets and not one that opened: said aloud");
        call.Event(25, new TaoProtoWriter().Text(1, Anna).Int(2, 1));
        Check(!call.Room.CheckDecryption(Anna, Stats(400)), "Once something opened the key fits");
        call.Event(25, new TaoProtoWriter().Text(1, Me).Int(2, 2));
        Check(call.Events.Encryption.Count == 2, "This side cannot encrypt: said at once");
        call.Room.Dispose();
    }

    private static async Task ReconnectAsync()
    {
        var call = await JoinAsync(microphone: true);
        call.Event(23, new TaoProtoWriter());
        call.Event(3, new TaoProtoWriter().Text(1, Anna).Int(2, 0));
        call.Native.Clear();
        call.Sound.Speak();
        Check(!call.Native.Names.Contains(27), "Nothing goes out while the connection is made again");
        Check(call.Events is { Left.Count: 0, Connected: false } && !call.Room.IsConnected && call.Room.Others.Single() == Anna && call.Room.Tracks.Count == 0, "Nobody has left yet, and their old tracks are gone");
        call.Event(2, new TaoProtoWriter().Message(1, Participant(80, Anna)));
        call.Event(7, new TaoProtoWriter().Text(1, Anna).Message(2, Publication(81, "mic2", 1, 2, 1)));
        call.Event(24, new TaoProtoWriter());
        call.Room.SayWhoIsGone();
        Check(call.Events is { Left.Count: 0, Connected: true } && call.Room.IsConnected && !call.Room.Tracks.Single().IsSubscribed, "Back, and the new track waits to be taken");
        call.Native.Clear();
        call.Sound.Speak();
        Check(call.Native.Names.Contains(27) && !call.Native.Names.Contains(5), "The voice goes on in the one track");

        call.Event(23, new TaoProtoWriter());
        call.Event(3, new TaoProtoWriter().Text(1, Anna).Int(2, 0));
        call.Event(24, new TaoProtoWriter());
        Check(call.Events.Left.Count == 0, "A moment to come back");
        call.Room.SayWhoIsGone();
        Check(call.Events.Left.Single() == Anna && call.Room.Others.Count == 0, "Not back: left");

        call.Event(22, new TaoProtoWriter().Int(1, 5));
        Check(call.Events.Ended == true && call.Sound.Disposed, "The server closed the room: the devices are closed too");
        call.Event(26, new TaoProtoWriter());
        Check(call.Events.Ends == 1, "It ends once");
        call.Room.Dispose();
    }

    private static async Task PublishAsync()
    {
        var call = await JoinAsync(microphone: false);
        var camera = new Camera();
        var refused = false;
        try { await call.Room.PublishCameraAsync(camera); }
        catch (TaoCallCameraRefusedException) { refused = true; }
        Check(refused && !call.Native.Names.Contains(21), "The room does not take a camera yet");
        call.Event(41, new TaoProtoWriter().Text(1, Me).Message(2, new TaoProtoWriter().Bool(2, true).Int(9, 2).Int(9, 1)));
        Check(call.Room.MayPublishCamera, "Now it does");

        call.Native.KeepsQuiet = true;
        var publishing = call.Room.PublishCameraAsync(camera);
        camera.Film();
        Check(!publishing.IsCompleted && !call.Native.Names.Contains(22), "No frame before the library says that the track is published: only then is it encrypted");
        call.Native.KeepsQuiet = false;
        call.Client.Dispatch(Event(9, new TaoProtoWriter().UInt(1, call.Native.Requests[^1].Message(5)!.UInt(4)).Message(3, Publication(90, "cam", 2, 1, 1))));
        await publishing;
        camera.Film();
        Check(call.Native.Names[^1] == 22, "Then they go out");
        await call.Room.MuteCameraAsync();
        call.Native.Clear();
        camera.Film();
        Check(call.Native.Names.Count == 0, "Muted, nothing goes out");
        await call.Room.PublishCameraAsync(new Camera());
        Check(!call.Native.Names.Contains(5) && call.Native.Names.Contains(17), "The other camera takes the same track: there is one sender");
        call.Room.Dispose();
        camera.Film();
        Check(!call.Native.Names.Contains(22), "Nothing after the end");
    }

    /** The library publishes, but says that the track is open. */
    private static async Task RefusedAsync()
    {
        var call = await JoinAsync(microphone: false);
        call.Native.PublishedEncryption = 0;
        var refused = false;
        try { await call.Room.SetMicrophoneAsync(true); }
        catch (InvalidOperationException) { refused = true; }
        call.Native.Clear();
        call.Sound.Speak();
        Check(refused && call.Events.Encryption.Count == 1 && !call.Sound.MicrophoneOpen && !call.Native.Names.Contains(27), "An open track is taken back before a word was sent in it");
        call.Room.Dispose();
    }

    /** Hung up while the room was still being joined. */
    private static async Task LateJoinAsync()
    {
        var native = new Library { KeepsQuiet = true };
        var client = new TaoLiveKitClient(native);
        native.Client = client;
        var devices = new Devices();
        var room = new TaoLiveKitRoom(client, devices, new Events());
        var joining = room.ConnectAsync(new("wss://room.example", "token", Key, true, "", ""));
        room.Dispose();
        var cancelled = false;
        try { await joining; }
        catch (OperationCanceledException) { cancelled = true; }
        Check(cancelled && devices.Sound is null, "No device opens for a call that is over");
        native.KeepsQuiet = false;
        client.Dispatch(Event(5, Joined(native.Requests[0].Message(3)!.UInt(4))));
        for (var count = 0; count < 200 && !native.Dropped.Contains(10); count++) await Task.Delay(10); // It leaves on a pool thread.
        Check(native.Names.Contains(4) && native.Dropped.Contains(10), "The room that came too late is left again");
    }

    // ---- what is pretended ----

    private static byte[] Event(int number, TaoProtoWriter message) => new TaoProtoWriter().Message(number, message).ToArray();
    private static TaoProtoWriter Owned(ulong handle, TaoProtoWriter info) => new TaoProtoWriter().Message(1, new TaoProtoWriter().UInt(1, handle)).Message(2, info);
    private static TaoProtoWriter Participant(ulong handle, string identity) => Owned(handle, new TaoProtoWriter().Text(1, "PA_" + identity).Text(3, identity));
    private static TaoProtoWriter Publication(ulong handle, string sid, int kind, int source, int encryption) =>
        Owned(handle, new TaoProtoWriter().Text(1, sid).Int(3, kind).Int(4, source).Bool(9, false).Int(11, encryption));

    /** Anna is there with an encrypted microphone (21) and an open camera (22); this side may publish a microphone only. */
    private static TaoProtoWriter Joined(ulong id) => new TaoProtoWriter().UInt(1, id).Message(3, new TaoProtoWriter()
        .Message(1, Owned(10, new TaoProtoWriter()))
        .Message(2, Owned(11, new TaoProtoWriter().Text(3, Me).Message(11, new TaoProtoWriter().Bool(2, true).Int(9, 2))))
        .Message(3, new TaoProtoWriter().Message(1, Participant(20, Anna)).Message(2, Publication(21, "mic", 1, 2, 1)).Message(2, Publication(22, "open", 2, 1, 0))));

    private static TaoProtoMessage Stats(ulong packets) => TaoProtoMessage.Read(new TaoProtoWriter()
        .Message(3, new TaoProtoWriter().Message(4, new TaoProtoWriter().Message(3, new TaoProtoWriter().UInt(1, packets)))).ToArray());

    /** Ten milliseconds of a voice in memory that stays, as the library's does until its handle is dropped. */
    private static byte[] SoundEvent(Library native, ulong stream, ulong frame) => Event(4, new TaoProtoWriter().UInt(1, stream).Message(2, new TaoProtoWriter()
        .Message(1, Owned(frame, new TaoProtoWriter().UInt(1, (ulong)native.Voice.ToInt64()).UInt(2, 1).UInt(3, 48_000).UInt(4, 480)))));

    private static async Task<Call> JoinAsync(bool microphone)
    {
        var call = new Call();
        await call.Room.ConnectAsync(new("wss://room.example", "token", Key, microphone, "", ""));
        return call;
    }

    private sealed class Call
    {
        internal readonly Library Native = new();
        internal readonly TaoLiveKitClient Client;
        internal readonly Events Events = new();
        internal readonly TaoLiveKitRoom Room;
        private readonly Devices _devices = new();
        internal Speech Sound => _devices.Sound!;

        internal Call()
        {
            Client = new TaoLiveKitClient(Native);
            Native.Client = Client;
            Room = new TaoLiveKitRoom(Client, _devices, Events);
        }

        internal void Event(int number, TaoProtoWriter message) => Client.Dispatch(TaoLiveKitTests.Event(1, new TaoProtoWriter().UInt(1, 10).Message(number, message)));
        internal void Subscribed(string sid, ulong track) =>
            Event(9, new TaoProtoWriter().Text(1, Anna).Message(2, Owned(track, new TaoProtoWriter().Text(1, sid).Int(3, 1))));
    }

    /** Answers like livekit-ffi: each object gets a number, each asynchronous request its event at once. */
    private sealed class Library : ITaoLiveKitNative
    {
        internal readonly List<TaoProtoMessage> Requests = [];
        /** FfiRequest's numbers, in order. */
        internal readonly List<int> Names = [];
        internal readonly List<ulong> Dropped = [];
        internal readonly IntPtr Voice = Marshal.AllocHGlobal(960);
        internal TaoLiveKitClient? Client;
        internal bool KeepsQuiet;
        internal int PublishedEncryption = 1;
        internal ulong LastHandle = 1000;

        internal Library() => Marshal.Copy(Enumerable.Repeat((short)1000, 480).ToArray(), 0, Voice, 480);

        internal void Clear() { Requests.Clear(); Names.Clear(); }
        public bool Drop(ulong handle) { Dropped.Add(handle); return true; }

        public byte[] Request(byte[] bytes)
        {
            var request = TaoProtoMessage.Read(bytes.ToArray()); // A copy: the caller wipes its own.
            var name = Enumerable.Range(2, 95).First(request.Has);
            Requests.Add(request);
            Names.Add(name);
            var body = request.Message(name)!;
            switch (name)
            {
                case 3: Answer(5, Joined(body.UInt(4))); break;
                case 4: Answer(7, new TaoProtoWriter().UInt(1, body.UInt(2))); break;
                case 5: Answer(9, new TaoProtoWriter().UInt(1, body.UInt(4)).Message(3, Publication(++LastHandle, "own" + LastHandle, 1, 2, PublishedEncryption))); break;
                case 6: Answer(10, new TaoProtoWriter().UInt(1, body.UInt(4))); break;
                case 15 or 16 or 20 or 21 or 25 or 26: return Made(name);
                case 50: return Made(49);
                case 51: return new TaoProtoWriter().Message(50, new TaoProtoWriter()).ToArray();
            }
            return new TaoProtoWriter().Message(name, new TaoProtoWriter()).ToArray();
        }

        private byte[] Made(int reply) => new TaoProtoWriter().Message(reply, new TaoProtoWriter().Message(1, Owned(++LastHandle, new TaoProtoWriter()))).ToArray();
        private void Answer(int number, TaoProtoWriter message) { if (!KeepsQuiet) Client!.Dispatch(Event(number, message)); }
    }

    private sealed class Speech : ITaoCallSound
    {
        private Action<short[]>? _frame, _fill;
        internal bool MicrophoneOpen { get; private set; }
        internal bool SpeakerOpen { get; private set; }
        internal bool Disposed { get; private set; }
        public int DelayMilliseconds => 40;
        public Action<bool>? Lost { get; set; }
        public Task OpenMicrophoneAsync(string deviceId, Action<short[]> frame) { MicrophoneOpen = true; _frame = frame; return Task.CompletedTask; }
        public void CloseMicrophone() => MicrophoneOpen = false;
        public Task OpenSpeakerAsync(string deviceId, Action<short[]> fill) { SpeakerOpen = true; _fill = fill; return Task.CompletedTask; }
        public void CloseSpeaker() => SpeakerOpen = false;
        public void Dispose() { Disposed = true; MicrophoneOpen = SpeakerOpen = false; }

        /** A frame that was on its way comes even after the device was closed. */
        internal void Speak() => _frame?.Invoke(new short[480]);
        internal short[] Listen() { var output = new short[480]; _fill?.Invoke(output); return output; }
    }

    private sealed class Devices : ITaoCallDevices
    {
        internal Speech? Sound;
        public ITaoCallSound CreateSound() => Sound = new Speech();
        public ITaoCallPictureSink CreatePicture() => new Picture();
    }

    private sealed class Picture : ITaoCallPictureSink
    {
        public object CreateView() => new();
        public (int Width, int Height)? Size => null;
        public Action? SizeChanged { get; set; }
        public void Show(IntPtr pixels, int width, int height, int quarterTurns) { }
    }

    private sealed class Camera : ITaoCallCamera, ITaoCallFrames
    {
        public bool IsCapturing => true;
        public ITaoCallPicture? Picture => null;
        public Action<byte[], int, int>? Frame { get; set; }
        public Task StartAsync() => Task.CompletedTask;
        public Task StopAsync() => Task.CompletedTask;
        public Task UseAsync(string deviceId) => Task.CompletedTask;
        internal void Film() => Frame?.Invoke(new byte[16], 2, 2);
    }

    private sealed class Events : ITaoCallRoomListener
    {
        internal readonly List<string> Left = [];
        internal readonly List<string> Encryption = [];
        internal bool Connected = true;
        internal bool? Ended;
        internal int Ends;
        void ITaoCallRoomListener.Joined(string identity) { }
        void ITaoCallRoomListener.Left(string identity) => Left.Add(identity);
        void ITaoCallRoomListener.TracksChanged() { }
        void ITaoCallRoomListener.ConnectionChanged(bool connected) => Connected = connected;
        void ITaoCallRoomListener.QualityChanged(string? identity, bool lost) { }
        void ITaoCallRoomListener.Received(string identity, string topic, byte[] packet) { }
        void ITaoCallRoomListener.EncryptionFailed(string state) => Encryption.Add(state);
        void ITaoCallRoomListener.Disconnected(string? message, bool closed) { Ended = closed; Ends++; }
    }

    private static void Check(bool condition, string what)
    {
        if (!condition) throw new InvalidOperationException("LiveKit layer: " + what);
    }
}
