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
    private static async Task<Image> QrImageAsync(string text)
    {
        var pixels = TaoQrCode.Encode(text);
        var bitmap = new WriteableBitmap(pixels.Width, pixels.Height);
        using (var stream = bitmap.PixelBuffer.AsStream()) await stream.WriteAsync(pixels.Pixels);
        bitmap.Invalidate();
        var image = new Image { Source = bitmap, Width = 240, Height = 240 };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(image, TaoText.Get("qr_image_name"));
        return image;
    }

    private async void ImportQrImage_Click(object sender, RoutedEventArgs args)
    {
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
            var payload = TaoQrCode.Decode(data.DetachPixelData(), (int)decoder.OrientedPixelWidth, (int)decoder.OrientedPixelHeight);
            await HandleTaoLinkAsync(payload, scanned: true);
        }
        catch (Exception error) { ReportLinkError(error.Message); }
    }
}
