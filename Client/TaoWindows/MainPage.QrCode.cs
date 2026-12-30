using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Graphics.Imaging;
using Windows.Storage;
using Windows.Storage.Pickers;

namespace TaoWindows;

public sealed partial class MainPage
{
    /** A contact's 9 × 9 cells; a transfer (20 × 20) and a safety code (19 × 19) need more room for a camera. */
    private const double SmallCodeSize = 240;
    private const double LargeCodeSize = 320;
    private bool _importingCode;

    /**
     * The Baukode of <paramref name="text"/>, <paramref name="size"/> wide and smaller where the dialog is narrower. Its cream field is
     * part of the figure and stays in every theme. A text without a figure (the v1 transfer link) is a QR code.
     */
    private async Task<Image> CodeImageAsync(string text, double size, int? mark = null)
    {
        // Drawn in the display's own pixels, so its edges are not scaled.
        var scale = XamlRoot?.RasterizationScale is { } known and > 0 ? known : 1;
        var (pixels, width, height, side, name) = TaoCore.DrawBaukode(text, (int)Math.Round(size * scale), mark) is { } figure
            ? (figure.Pixels, figure.Width, figure.Height, figure.Width / scale, "baukode_image_name")
            : QrPixels(text);
        var bitmap = new WriteableBitmap(width, height);
        using (var stream = bitmap.PixelBuffer.AsStream()) await stream.WriteAsync(pixels);
        bitmap.Invalidate();
        var image = new Image { Source = bitmap, MaxWidth = side, MaxHeight = side * height / width };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(image, TaoText.Get(name));
        return image;
    }

    private static (byte[] Pixels, int Width, int Height, double Side, string Name) QrPixels(string text)
    {
        var code = TaoQrCode.Encode(text);
        return (code.Pixels, code.Width, code.Height, SmallCodeSize, "qr_image_name");
    }

    private async void ImportQrImage_Click(object sender, RoutedEventArgs args)
    {
        if (_importingCode) return;
        _importingCode = true;
        try
        {
            var picker = new FileOpenPicker();
            foreach (var type in new[] { ".png", ".jpg", ".jpeg", ".bmp" }) picker.FileTypeFilter.Add(type);
            WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(App.MainWindowInstance!));
            if (await picker.PickSingleFileAsync() is not { } file) return;
            using var stream = await file.OpenReadAsync();
            var decoder = await BitmapDecoder.CreateAsync(stream);
            // Bound before requesting decoded pixels (a compressed file may be a decompression bomb).
            if ((long)decoder.PixelWidth * decoder.PixelHeight > 16_000_000) throw new InvalidOperationException(TaoText.Get("qr_megapixels"));
            var data = await decoder.GetPixelDataAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Ignore, new BitmapTransform(),
                ExifOrientationMode.RespectExifOrientation, ColorManagementMode.DoNotColorManage);
            var pixels = data.DetachPixelData();
            var (width, height) = ((int)decoder.OrientedPixelWidth, (int)decoder.OrientedPixelHeight);
            var code = await Task.Run(() => TaoCodeReader.ReadPicture(pixels, width, height));
            await HandleTaoLinkAsync(code.Text, scanned: true, mark: code.Mark);
        }
        catch (Exception error) { ReportLinkError(error.Message); }
        finally { _importingCode = false; }
    }
}
