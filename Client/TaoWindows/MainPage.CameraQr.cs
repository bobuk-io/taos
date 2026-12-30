using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Graphics.Imaging;
using Windows.Media.Capture;
using Windows.Media.Capture.Frames;
using Windows.Media.MediaProperties;

namespace TaoWindows;

public sealed partial class MainPage
{
    private bool _cameraScanning;
    private CancellationTokenSource? _cameraScanCancellation;
    private ContentDialog? _cameraScanDialog;

    internal void SuspendCameraScan()
    {
        _cameraScanCancellation?.Cancel();
        _cameraScanDialog?.Hide();
    }

    private async void ScanQr_Click(object sender, RoutedEventArgs args)
    {
        try { await ScanCameraQrAsync(); }
        catch (Exception error) { ReportLinkError(error.Message); }
    }

    private async Task ScanCameraQrAsync()
    {
        if (_cameraScanning) return;
        _cameraScanning = true;
        using var lifetime = new CancellationTokenSource();
        _cameraScanCancellation = lifetime;
        try
        {
            var code = await ReadCameraQrAsync(lifetime.Token);
            lifetime.Token.ThrowIfCancellationRequested();
            // Only this scanner may mark a safety code verified.
            if (code is not null) await HandleTaoLinkAsync(code.Text, scanned: true, fromCamera: true, mark: code.Mark);
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (lifetime.IsCancellationRequested) return;
            var fallback = _cameraScanDialog = new ContentDialog
            {
                Title = TaoText.Get("camera_unavailable"), Content = TaoText.Get("camera_unavailable_body", error.Message),
                PrimaryButtonText = TaoText.Get("camera_settings"), SecondaryButtonText = TaoText.Get("qr_import"), CloseButtonText = TaoText.Get("common_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
            };
            var result = await fallback.ShowAsync();
            if (lifetime.IsCancellationRequested) return;
            if (result == ContentDialogResult.Primary) await Windows.System.Launcher.LaunchUriAsync(new Uri("ms-settings:privacy-webcam"));
            else if (result == ContentDialogResult.Secondary) ImportQrImage_Click(this, new RoutedEventArgs());
        }
        finally
        {
            _cameraScanDialog = null;
            _cameraScanCancellation = null;
            _cameraScanning = false;
        }
    }

    private async Task<TaoScannedCode?> ReadCameraQrAsync(CancellationToken cancellationToken)
    {
        var groups = (await MediaFrameSourceGroup.FindAllAsync().AsTask(cancellationToken)).Where(group => group.SourceInfos.Any(info => info.SourceKind == MediaFrameSourceKind.Color)).ToList();
        if (groups.Count == 0) throw new InvalidOperationException(TaoText.Get("camera_none"));
        var group = groups[0];
        if (groups.Count > 1)
        {
            var picker = new ComboBox { Header = TaoText.Get("camera"), ItemsSource = groups, DisplayMemberPath = nameof(MediaFrameSourceGroup.DisplayName), SelectedIndex = 0, HorizontalAlignment = HorizontalAlignment.Stretch };
            _cameraScanDialog = new ContentDialog { Title = TaoText.Get("qr_scan"), Content = picker, PrimaryButtonText = TaoText.Get("camera_use"), CloseButtonText = TaoText.Get("common_cancel"), XamlRoot = XamlRoot };
            if (await _cameraScanDialog.ShowAsync() != ContentDialogResult.Primary) return null;
            cancellationToken.ThrowIfCancellationRequested();
            group = (MediaFrameSourceGroup)picker.SelectedItem;
        }
        using var capture = new MediaCapture();
        await capture.InitializeAsync(new MediaCaptureInitializationSettings
        {
            SourceGroup = group, StreamingCaptureMode = StreamingCaptureMode.Video, MemoryPreference = MediaCaptureMemoryPreference.Cpu
        }).AsTask(cancellationToken);
        var source = capture.FrameSources.Values.FirstOrDefault(source => source.Info.SourceKind == MediaFrameSourceKind.Color)
            ?? throw new InvalidOperationException(TaoText.Get("camera_no_colour"));
        var format = source.SupportedFormats.Where(format => format.VideoFormat is { } video && video.Width <= 1280 && video.Height <= 960)
            .OrderByDescending(format => format.VideoFormat.Width * format.VideoFormat.Height).FirstOrDefault();
        if (format is not null) await source.SetFormatAsync(format).AsTask(cancellationToken);
        using var reader = await capture.CreateFrameReaderAsync(source, MediaEncodingSubtypes.Bgra8).AsTask(cancellationToken);
        reader.AcquisitionMode = MediaFrameReaderAcquisitionMode.Realtime;
        var preview = new SoftwareBitmapSource();
        var image = new Image { Source = preview, Width = 480, Height = 320, Stretch = Microsoft.UI.Xaml.Media.Stretch.Uniform };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(image, TaoText.Get("camera_preview_name"));
        var status = new TextBlock { Text = TaoText.Get("camera_point"), TextWrapping = TextWrapping.Wrap, MaxWidth = 480 };
        var content = new StackPanel { Spacing = 12 }; content.Children.Add(image); content.Children.Add(status);
        var dialog = _cameraScanDialog = new ContentDialog { Title = TaoText.Get("qr_scan"), Content = content, CloseButtonText = TaoText.Get("common_cancel"), XamlRoot = XamlRoot };
        TaoScannedCode? found = null;
        var closed = false;
        var scanning = false;
        var busy = 0;
        long lastFrame = 0;
        void OnFrame(MediaFrameReader sender, MediaFrameArrivedEventArgs args)
        {
            if (Volatile.Read(ref closed) || !Volatile.Read(ref scanning) || Environment.TickCount64 - Interlocked.Read(ref lastFrame) < 120 || Interlocked.Exchange(ref busy, 1) != 0) return;
            Interlocked.Exchange(ref lastFrame, Environment.TickCount64);
            SoftwareBitmap? copy = null;
            try
            {
                using var frame = sender.TryAcquireLatestFrame();
                using var bitmap = frame?.VideoMediaFrame?.SoftwareBitmap;
                if (bitmap is null) { Interlocked.Exchange(ref busy, 0); return; }
                if ((long)bitmap.PixelWidth * bitmap.PixelHeight > 16_000_000) throw new InvalidOperationException(TaoText.Get("camera_frame_large"));
                copy = SoftwareBitmap.Convert(bitmap, BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied);
                var pixels = new byte[checked(copy.PixelWidth * copy.PixelHeight * 4)];
                copy.CopyToBuffer(pixels.AsBuffer());
                var value = TaoCodeReader.TryRead(pixels, copy.PixelWidth, copy.PixelHeight, TaoCodeReader.FrameBudgetMs);
                var owned = copy; copy = null;
                if (!DispatcherQueue.TryEnqueue(async () =>
                {
                    try
                    {
                        if (Volatile.Read(ref closed)) return;
                        await preview.SetBitmapAsync(owned);
                        if (value is not null)
                        {
                            try { _ = TaoLink.Parse(value.Text); }
                            catch (ArgumentException) { status.Text = TaoText.Get("camera_not_taos"); return; }
                            found = value; Volatile.Write(ref closed, true); dialog.Hide();
                        }
                    }
                    catch (Exception error) { status.Text = TaoText.Get("camera_preview_failed", error.Message); }
                    finally { owned.Dispose(); Interlocked.Exchange(ref busy, 0); }
                })) { owned.Dispose(); Interlocked.Exchange(ref busy, 0); }
            }
            catch (Exception)
            {
                copy?.Dispose(); Interlocked.Exchange(ref busy, 0);
                DispatcherQueue.TryEnqueue(() => { if (!Volatile.Read(ref closed)) status.Text = TaoText.Get("camera_frame_failed"); });
            }
        }
        reader.FrameArrived += OnFrame;
        dialog.Closed += (_, _) => Volatile.Write(ref closed, true);
        try
        {
            if (await reader.StartAsync().AsTask(cancellationToken) != MediaFrameReaderStartStatus.Success) throw new InvalidOperationException(TaoText.Get("camera_start_failed"));
            Volatile.Write(ref scanning, true);
            await dialog.ShowAsync();
        }
        finally
        {
            Volatile.Write(ref closed, true); Volatile.Write(ref scanning, false); reader.FrameArrived -= OnFrame;
            try { await reader.StopAsync(); } catch (Exception) { }
            image.Source = null;
        }
        return found;
    }
}
