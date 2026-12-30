using ZXing;
using ZXing.Common;
using ZXing.Rendering;

namespace TaoWindows;

internal static class TaoQrCode
{
    internal static string Decode(byte[] bgra, int width, int height) => TryDecode(bgra, width, height)
        ?? throw new InvalidOperationException(TaoText.Get("qr_not_found"));

    internal static string? TryDecode(byte[] bgra, int width, int height)
    {
        if (width <= 0 || height <= 0 || (long)width * height > 16_000_000 || bgra.LongLength != (long)width * height * 4)
            throw new ArgumentException(TaoText.Get("qr_too_large"));
        var reader = new BarcodeReaderGeneric { Options = new DecodingOptions { TryHarder = true, PossibleFormats = [BarcodeFormat.QR_CODE] } };
        return reader.Decode(new RGBLuminanceSource(bgra, width, height, RGBLuminanceSource.BitmapFormat.BGRA32))?.Text;
    }

    internal static PixelData Encode(string text) => new BarcodeWriterPixelData
    {
        Format = BarcodeFormat.QR_CODE,
        Options = new EncodingOptions { Width = 320, Height = 320, Margin = 4 }
    }.Write(text);
}
