using System.Buffers.Binary;
using System.Text;

namespace TaoWindows;

/**
 * The little of protobuf that livekit-ffi's requests and events need (docs/windows-calls.md "The wire").
 * The numbers in TaoLiveKitRequests are those of livekit-ffi/protocol/*.proto at the pinned release: a new release of the
 * library means reading them again.
 */
internal sealed class TaoProtoWriter
{
    private readonly MemoryStream _bytes = new();

    internal TaoProtoWriter UInt(int field, ulong value) { Varint((ulong)field << 3); Varint(value); return this; }
    /** int32 and int64: a negative one is sign-extended to ten bytes. */
    internal TaoProtoWriter Int(int field, long value) => UInt(field, unchecked((ulong)value));
    internal TaoProtoWriter Bool(int field, bool value) => UInt(field, value ? 1UL : 0UL);

    internal TaoProtoWriter Double(int field, double value)
    {
        Varint(((ulong)field << 3) | 1);
        Span<byte> bytes = stackalloc byte[8];
        BinaryPrimitives.WriteDoubleLittleEndian(bytes, value);
        _bytes.Write(bytes);
        return this;
    }

    internal TaoProtoWriter Bytes(int field, byte[] value)
    {
        Varint(((ulong)field << 3) | 2);
        Varint((ulong)value.Length);
        _bytes.Write(value, 0, value.Length);
        return this;
    }

    internal TaoProtoWriter Text(int field, string value) => Bytes(field, Encoding.UTF8.GetBytes(value));
    internal TaoProtoWriter Message(int field, TaoProtoWriter value) => Bytes(field, value.ToArray());
    internal byte[] ToArray() => _bytes.ToArray();

    private void Varint(ulong value)
    {
        while (value >= 0x80)
        {
            _bytes.WriteByte((byte)(value | 0x80));
            value >>= 7;
        }
        _bytes.WriteByte((byte)value);
    }
}

/** A read message: its fields by number, whatever they are. Fields that are not known are kept and never matter. */
internal sealed class TaoProtoMessage
{
    private readonly List<(int Number, ulong Value, ReadOnlyMemory<byte> Bytes)> _fields = [];

    /** Throws InvalidDataException for bytes that are not a message. */
    internal static TaoProtoMessage Read(ReadOnlyMemory<byte> data)
    {
        var message = new TaoProtoMessage();
        var at = 0;
        while (at < data.Length)
        {
            var tag = Varint(data.Span, ref at);
            var number = (int)(tag >> 3);
            switch ((int)(tag & 7))
            {
                case 0:
                    message._fields.Add((number, Varint(data.Span, ref at), default));
                    break;
                case 1:
                    Need(data, at, 8);
                    message._fields.Add((number, BinaryPrimitives.ReadUInt64LittleEndian(data.Span.Slice(at, 8)), default));
                    at += 8;
                    break;
                case 2:
                    var length = Varint(data.Span, ref at);
                    if (length > int.MaxValue) throw new InvalidDataException("A LiveKit message is damaged.");
                    Need(data, at, (int)length);
                    message._fields.Add((number, 0, data.Slice(at, (int)length)));
                    at += (int)length;
                    break;
                case 5:
                    Need(data, at, 4);
                    message._fields.Add((number, BinaryPrimitives.ReadUInt32LittleEndian(data.Span.Slice(at, 4)), default));
                    at += 4;
                    break;
                default:
                    throw new InvalidDataException("A LiveKit message is damaged.");
            }
        }
        return message;
    }

    internal bool Has(int number) => _fields.Any(field => field.Number == number);
    /** The last one counts, as protobuf has it. */
    internal ulong UInt(int number) => _fields.LastOrDefault(field => field.Number == number).Value;
    internal int Int(int number) => unchecked((int)UInt(number));
    internal bool Bool(int number) => UInt(number) != 0;
    internal string? Text(int number) => Has(number) ? Encoding.UTF8.GetString(_fields.Last(field => field.Number == number).Bytes.Span) : null;
    internal TaoProtoMessage? Message(int number) => Has(number) ? Read(_fields.Last(field => field.Number == number).Bytes) : null;
    internal List<TaoProtoMessage> Messages(int number) => _fields.Where(field => field.Number == number).Select(field => Read(field.Bytes)).ToList();

    /** A repeated number, packed or not. */
    internal List<int> Ints(int number)
    {
        var result = new List<int>();
        foreach (var field in _fields.Where(field => field.Number == number))
        {
            if (field.Bytes.Length == 0) { result.Add(unchecked((int)field.Value)); continue; }
            var at = 0;
            while (at < field.Bytes.Length) result.Add(unchecked((int)Varint(field.Bytes.Span, ref at)));
        }
        return result;
    }

    /** The id of an owned object: `{ handle = 1 { id = 1 }, … }`. */
    internal ulong Handle => Message(1)?.UInt(1) ?? 0;

    private static void Need(ReadOnlyMemory<byte> data, int at, int count)
    {
        if (data.Length - at < count) throw new InvalidDataException("A LiveKit message is damaged.");
    }

    private static ulong Varint(ReadOnlySpan<byte> data, ref int at)
    {
        ulong value = 0;
        for (var shift = 0; shift < 70; shift += 7)
        {
            if (at >= data.Length) break;
            var next = data[at++];
            value |= (ulong)(next & 0x7F) << shift;
            if ((next & 0x80) == 0) return value;
        }
        throw new InvalidDataException("A LiveKit message is damaged.");
    }
}

/**
 * The frame encryption every client of a call has to have in common: read from the Apple and Android clients and Bot/
 * (docs/windows-calls.md "Encryption"). There is no other place where Windows sets one of these.
 */
internal static class TaoCallEncryption
{
    internal const string RatchetSalt = "LKFrameEncryptionKey";
    /** Local to this side: nobody ratchets a key. Android's and the bots' value; the Apple clients have 0. */
    internal const int RatchetWindow = 16;
    internal const int FailureTolerance = -1;
    internal const int KeyRingSize = 16;
    /** EncryptionType.GCM; the library derives AES-128 keys and has no setting for the length. */
    internal const int Gcm = 1;
    /** KeyDerivationFunction.PBKDF2. */
    internal const int Pbkdf2 = 0;

    /** The bytes of the call's key: its text, as the invite has it. */
    internal static byte[] KeyBytes(string sharedKey) => sharedKey.Length == 0
        ? throw new InvalidOperationException("A call without a key is not joined.") : Encoding.UTF8.GetBytes(sharedKey);

    internal static TaoProtoWriter Options(string sharedKey) => new TaoProtoWriter()
        .Int(1, Gcm)
        .Message(2, new TaoProtoWriter()
            .Bytes(1, KeyBytes(sharedKey))
            .Int(2, RatchetWindow)
            .Text(3, RatchetSalt)
            .Int(4, FailureTolerance)
            .Int(5, KeyRingSize)
            .Int(6, Pbkdf2));
}

/** The numbers of FfiRequest's fields, and of FfiResponse's where the answer is read (they differ). */
internal static class TaoLiveKitRequests
{
    internal const int SampleRate = 48_000;
    /** Ten milliseconds: what the echo canceller and the fast path of the audio source take. */
    internal const int FrameSamples = SampleRate / 100;

    // FfiEvent.
    internal const int RoomEvent = 1, VideoStreamEvent = 3, AudioStreamEvent = 4, ConnectEvent = 5, DisconnectEvent = 7, PublishTrackEvent = 9,
        UnpublishTrackEvent = 10, PublishDataEvent = 11, CaptureAudioEvent = 13, StatsEvent = 17, PanicEvent = 20;

    // FfiResponse.
    internal const int VideoTrackReply = 15, AudioTrackReply = 16, VideoStreamReply = 20, VideoSourceReply = 21, AudioStreamReply = 25,
        AudioSourceReply = 26, ApmReply = 49, ApmStreamReply = 50, ApmReverseReply = 51;

    private static byte[] Request(int number, TaoProtoWriter message) => new TaoProtoWriter().Message(number, message).ToArray();

    /** Automatic subscription off, encryption on: `encryption` (7), not the older `e2ee` (4), which leaves data packets open. */
    internal static byte[] Connect(ulong asyncId, string url, string token, string sharedKey) => Request(3, new TaoProtoWriter()
        .Text(1, url)
        .Text(2, token)
        .Message(3, new TaoProtoWriter()
            .Bool(1, false) // auto_subscribe
            .Bool(2, false) // adaptive_stream
            .Bool(3, false) // dynacast
            .Message(7, TaoCallEncryption.Options(sharedKey)))
        .UInt(4, asyncId));

    internal static byte[] Ready(ulong room) => Request(83, new TaoProtoWriter().UInt(1, room));
    internal static byte[] Disconnect(ulong asyncId, ulong room) => Request(4, new TaoProtoWriter().UInt(1, room).UInt(2, asyncId));
    internal static byte[] SetSubscribed(ulong publication, bool subscribed) => Request(8, new TaoProtoWriter().Bool(1, subscribed).UInt(2, publication));
    internal static byte[] Stats(ulong asyncId, ulong track) => Request(19, new TaoProtoWriter().UInt(1, track).UInt(2, asyncId));

    internal static byte[] PublishMicrophone(ulong asyncId, ulong participant, ulong track) => Request(5, new TaoProtoWriter()
        .UInt(1, participant).UInt(2, track)
        .Message(3, new TaoProtoWriter().Int(7, 2)) // SOURCE_MICROPHONE
        .UInt(4, asyncId));

    /** VP8, one layer, at most 1.7 Mbit/s and 30 frames a second, as the other clients send it. */
    internal static byte[] PublishCamera(ulong asyncId, ulong participant, ulong track) => Request(5, new TaoProtoWriter()
        .UInt(1, participant).UInt(2, track)
        .Message(3, new TaoProtoWriter()
            .Message(1, new TaoProtoWriter().UInt(1, 1_700_000).Double(2, 30))
            .Int(3, 0) // VP8
            .Bool(6, false) // simulcast
            .Int(7, 1)) // SOURCE_CAMERA
        .UInt(4, asyncId));

    internal static byte[] Unpublish(ulong asyncId, ulong participant, string sid) =>
        Request(6, new TaoProtoWriter().UInt(1, participant).Text(2, sid).Bool(3, true).UInt(4, asyncId));

    internal static byte[] PublishData(ulong asyncId, ulong participant, IntPtr data, int length, string topic, string toIdentity) => Request(7, new TaoProtoWriter()
        .UInt(1, participant).UInt(2, Address(data)).UInt(3, (ulong)length).Bool(4, true).Text(6, topic).Text(7, toIdentity).UInt(8, asyncId));

    internal static byte[] NewAudioTrack(string name, ulong source) => Request(16, new TaoProtoWriter().Text(1, name).UInt(2, source));
    internal static byte[] NewVideoTrack(string name, ulong source) => Request(15, new TaoProtoWriter().Text(1, name).UInt(2, source));
    internal static byte[] Mute(ulong track, bool muted) => Request(17, new TaoProtoWriter().UInt(1, track).Bool(2, muted));

    /** queue_size_ms 0: exactly ten milliseconds at a time, and nothing is sent when nothing is given. */
    internal static byte[] NewAudioSource() => Request(26, new TaoProtoWriter()
        .Int(1, 0)
        .Message(2, new TaoProtoWriter().Bool(1, false).Bool(2, false).Bool(3, false))
        .UInt(3, SampleRate).UInt(4, 1).UInt(5, 0));

    internal static byte[] CaptureAudio(ulong asyncId, ulong source, IntPtr samples, int count) => Request(27, new TaoProtoWriter()
        .UInt(1, source)
        .Message(2, new TaoProtoWriter().UInt(1, Address(samples)).UInt(2, 1).UInt(3, SampleRate).UInt(4, (ulong)count))
        .UInt(3, asyncId));

    internal static byte[] NewAudioStream(ulong track) => Request(25, new TaoProtoWriter()
        .UInt(1, track).Int(2, 0).UInt(3, SampleRate).UInt(4, 1).UInt(7, 10));

    internal static byte[] NewVideoSource(int width, int height) => Request(21, new TaoProtoWriter()
        .Int(1, 0).Message(2, new TaoProtoWriter().UInt(1, (ulong)width).UInt(2, (ulong)height)).Bool(3, false));

    /** Bgra8, tightly packed. */
    internal static byte[] CaptureVideo(ulong source, IntPtr pixels, int width, int height, long timestamp, int quarterTurns) => Request(22, new TaoProtoWriter()
        .UInt(1, source)
        .Message(2, new TaoProtoWriter().Int(1, Bgra).UInt(2, (ulong)width).UInt(3, (ulong)height).UInt(4, Address(pixels)).UInt(6, (ulong)width * 4))
        .Int(3, timestamp).Int(4, quarterTurns));

    internal static byte[] NewVideoStream(ulong track) => Request(20, new TaoProtoWriter().UInt(1, track).Int(2, 0).Int(3, Bgra).Bool(4, true).UInt(5, 1));

    /** The echo canceller, the gain control, the high-pass filter and the noise suppression of WebRTC. */
    internal static byte[] NewApm() => Request(50, new TaoProtoWriter().Bool(1, true).Bool(2, true).Bool(3, true).Bool(4, true));
    internal static byte[] ApmStream(ulong apm, IntPtr samples, int count) => Request(51, Processed(apm, samples, count));
    internal static byte[] ApmReverse(ulong apm, IntPtr samples, int count) => Request(52, Processed(apm, samples, count));
    internal static byte[] ApmDelay(ulong apm, int milliseconds) => Request(53, new TaoProtoWriter().UInt(1, apm).Int(2, milliseconds));

    private static TaoProtoWriter Processed(ulong apm, IntPtr samples, int count) => new TaoProtoWriter()
        .UInt(1, apm).UInt(2, Address(samples)).UInt(3, (ulong)count * sizeof(short)).UInt(4, SampleRate).UInt(5, 1);

    /** VideoBufferType.BGRA: the library hands it to libyuv's ARGB, whose bytes are B, G, R, A in memory, as Windows' Bgra8. */
    private const int Bgra = 3;
    private static ulong Address(IntPtr pointer) => unchecked((ulong)pointer.ToInt64());
}
