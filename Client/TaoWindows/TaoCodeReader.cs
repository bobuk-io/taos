namespace TaoWindows;

/** What a camera frame or a picture held: untrusted text, and the server mark of a contact's Baukode. */
internal sealed record TaoScannedCode(string Text, int? Mark = null);

/** docs/protocol.md "Baukode": every reader takes a Baukode and, for good, a QR code of an older client. Off the UI thread. */
internal static class TaoCodeReader
{
    internal const uint FrameBudgetMs = 80;
    internal const uint PictureBudgetMs = 4000;

    internal static TaoScannedCode? TryRead(byte[] bgra, int width, int height, uint budgetMs)
    {
        if (width <= 0 || height <= 0 || (long)width * height > 16_000_000 || bgra.LongLength != (long)width * height * 4)
            throw new ArgumentException(TaoText.Get("qr_too_large"));
        if (TaoCore.ReadBaukode(bgra, width, height, budgetMs) is { } figure) return new TaoScannedCode(figure.Text, figure.Mark);
        return TaoQrCode.TryDecode(bgra, width, height) is { } text ? new TaoScannedCode(text) : null;
    }

    internal static TaoScannedCode ReadPicture(byte[] bgra, int width, int height) =>
        TryRead(bgra, width, height, PictureBudgetMs) ?? throw new InvalidOperationException(TaoText.Get("qr_not_found"));
}
