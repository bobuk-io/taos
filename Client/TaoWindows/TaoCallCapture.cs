using System.Runtime.InteropServices.WindowsRuntime;
using Windows.Devices.Enumeration;
using Windows.Graphics.Imaging;
using Windows.Media.Capture;
using Windows.Media.Capture.Frames;
using Windows.Media.MediaProperties;

namespace TaoWindows;

/**
 * One camera of this PC for a call, opened the way the QR scanner opens it (MainPage.CameraQr.cs). It runs only between
 * StartAsync and StopAsync; its frames go to its own picture and, once the room asks for them, to the room.
 */
internal sealed class TaoCallCapture(string deviceId, ITaoCallPictureSink picture) : ITaoCallCamera, ITaoCallFrames
{
    private readonly object _frames = new();
    private string _deviceId = deviceId;
    private MediaCapture? _capture;
    private MediaFrameReader? _reader;
    private Task _opening = Task.CompletedTask;
    // Raised by every stop: a start that is overtaken closes what it opened.
    private int _turn;
    private byte[] _pixels = [];

    public bool IsCapturing { get; private set; }
    public ITaoCallPicture? Picture => picture;
    public Action<byte[], int, int>? Frame { get; set; }

    public async Task StartAsync()
    {
        if (IsCapturing) return;
        var opening = OpenAsync(_turn);
        _opening = opening;
        await opening;
    }

    private async Task OpenAsync(int turn)
    {
        var capture = new MediaCapture();
        MediaFrameReader? reader = null;
        try
        {
            var settings = new MediaCaptureInitializationSettings
            {
                StreamingCaptureMode = StreamingCaptureMode.Video, MemoryPreference = MediaCaptureMemoryPreference.Cpu,
            };
            if (_deviceId.Length > 0) settings.VideoDeviceId = _deviceId;
            await capture.InitializeAsync(settings);
            CheckTurn(turn);
            var source = capture.FrameSources.Values.FirstOrDefault(source => source.Info.SourceKind == MediaFrameSourceKind.Color)
                ?? throw new InvalidOperationException(TaoText.Get("camera_no_colour"));
            var format = source.SupportedFormats.Where(format => format.VideoFormat is { } video && video.Width <= 1280 && video.Height <= 720)
                .OrderByDescending(format => format.VideoFormat.Width * format.VideoFormat.Height)
                .ThenBy(format => Math.Abs(Rate(format) - 30)).FirstOrDefault();
            if (format is not null) await source.SetFormatAsync(format);
            CheckTurn(turn);
            reader = await capture.CreateFrameReaderAsync(source, MediaEncodingSubtypes.Bgra8);
            reader.AcquisitionMode = MediaFrameReaderAcquisitionMode.Realtime;
            reader.FrameArrived += FrameCame;
            if (await reader.StartAsync() != MediaFrameReaderStartStatus.Success) throw new InvalidOperationException(TaoText.Get("camera_start_failed"));
            CheckTurn(turn);
            (_capture, _reader) = (capture, reader);
            IsCapturing = true;
        }
        catch (Exception)
        {
            await CloseAsync(capture, reader);
            throw;
        }
    }

    private static double Rate(MediaFrameFormat format) =>
        format.FrameRate is { Denominator: > 0 } rate ? (double)rate.Numerator / rate.Denominator : 0;

    private void CheckTurn(int turn)
    {
        if (turn != _turn) throw new OperationCanceledException();
    }

    public async Task StopAsync()
    {
        _turn++;
        IsCapturing = false;
        var (capture, reader) = (_capture, _reader);
        (_capture, _reader) = (null, null);
        if (capture is not null) await CloseAsync(capture, reader);
        // A start under way sees the turn, closes what it opened and ends.
        try { await _opening; }
        catch (Exception) { /* Its own caller heard of it. */ }
    }

    public async Task UseAsync(string deviceId)
    {
        if (_deviceId == deviceId) return;
        _deviceId = deviceId;
        if (!IsCapturing) return;
        await StopAsync();
        await StartAsync();
    }

    private async Task CloseAsync(MediaCapture capture, MediaFrameReader? reader)
    {
        if (reader is not null)
        {
            reader.FrameArrived -= FrameCame;
            try { await reader.StopAsync(); }
            catch (Exception) { /* The camera was pulled out. */ }
            reader.Dispose();
        }
        capture.Dispose();
    }

    private void FrameCame(MediaFrameReader sender, MediaFrameArrivedEventArgs args)
    {
        // A picture that comes while the last one is still under way is left out.
        if (!Monitor.TryEnter(_frames)) return;
        try
        {
            using var frame = sender.TryAcquireLatestFrame();
            using var bitmap = frame?.VideoMediaFrame?.SoftwareBitmap;
            if (bitmap is null) return;
            using var converted = bitmap.BitmapPixelFormat == BitmapPixelFormat.Bgra8 ? null : SoftwareBitmap.Convert(bitmap, BitmapPixelFormat.Bgra8, BitmapAlphaMode.Ignore);
            var shown = converted ?? bitmap;
            var size = checked(shown.PixelWidth * shown.PixelHeight * 4);
            if (_pixels.Length != size) _pixels = new byte[size];
            shown.CopyToBuffer(_pixels.AsBuffer());
            var pinned = System.Runtime.InteropServices.GCHandle.Alloc(_pixels, System.Runtime.InteropServices.GCHandleType.Pinned);
            try { picture.Show(pinned.AddrOfPinnedObject(), shown.PixelWidth, shown.PixelHeight, 0); }
            finally { pinned.Free(); }
            Frame?.Invoke(_pixels, shown.PixelWidth, shown.PixelHeight);
        }
        catch (Exception) { /* One frame. */ }
        finally { Monitor.Exit(_frames); }
    }
}

/** Which cameras there are, kept up to date without opening one. */
internal sealed class TaoCallCameras
{
    private readonly DeviceWatcher _watcher = DeviceInformation.CreateWatcher(DeviceClass.VideoCapture);
    private readonly HashSet<string> _known = new(StringComparer.Ordinal);

    internal TaoCallCameras()
    {
        _watcher.Added += (_, device) => { lock (_known) _known.Add(device.Id); };
        _watcher.Removed += (_, device) => { lock (_known) _known.Remove(device.Id); };
        _watcher.Updated += (_, _) => { }; // Without it Windows does not report removals.
        _watcher.Start();
    }

    internal bool Any { get { lock (_known) return _known.Count > 0; } }

    internal static async Task<IReadOnlyList<(string Id, string Name)>> ListAsync()
    {
        var result = new List<(string Id, string Name)>();
        foreach (var device in await DeviceInformation.FindAllAsync(DeviceClass.VideoCapture)) result.Add((device.Id, device.Name));
        return result;
    }
}
