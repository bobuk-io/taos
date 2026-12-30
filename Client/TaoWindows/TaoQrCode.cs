using ZXing;
using ZXing.Common;
using ZXing.Rendering;

namespace TaoWindows;

/** QR codes: older clients' are read for good, and the v1 transfer link, too long for a Baukode, is still shown as one. */
internal static class TaoQrCode
{
    internal static string? TryDecode(byte[] bgra, int width, int height)
    {
        var reader = new BarcodeReaderGeneric { Options = new DecodingOptions { TryHarder = true, PossibleFormats = [BarcodeFormat.QR_CODE] } };
        return reader.Decode(new RGBLuminanceSource(bgra, width, height, RGBLuminanceSource.BitmapFormat.BGRA32))?.Text;
    }

    internal static PixelData Encode(string text) => new BarcodeWriterPixelData
    {
        Format = BarcodeFormat.QR_CODE,
        Options = new EncodingOptions { Width = 320, Height = 320, Margin = 4 }
    }.Write(text);
}
