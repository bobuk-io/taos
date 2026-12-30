using System.Security.Cryptography;
using System.Text;
using Windows.ApplicationModel.DataTransfer;

namespace TaoWindows;

/**
 * A secret on the clipboard (docs/client.md "Moving the account with a code": a secret's Copy and
 * the transfer link): local only — kept out of the clipboard history (Win+V) and Cloud Clipboard — and taken off again
 * after <see cref="Lifetime"/> if it is still the one TaoS put there. Only the secret's digest is remembered. Called on
 * the UI thread; the check after the minute resumes there.
 */
internal static class TaoSecretClipboard
{
    internal static readonly TimeSpan Lifetime = TimeSpan.FromSeconds(60);

    /** The checks a clipboard that cannot be read waits for before the secret is forgotten. */
    private const int Attempts = 5;

    private static string? _pending;

    internal enum Check { Wait, Clear, Forget }

    /** Never in the clipboard history, never roaming to the person's other PCs. */
    internal static ClipboardContentOptions Options => new() { IsAllowedInHistory = false, IsRoamable = false };

    /**
     * After the minute: the secret goes when the clipboard still holds it; what it holds otherwise is someone else's,
     * left alone. A clipboard that cannot be read now waits for the next check.
     */
    internal static Check Decide(string ours, string? currentDigest, bool readable) =>
        !readable ? Check.Wait : currentDigest == ours ? Check.Clear : Check.Forget;

    internal static string Digest(string text) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(text)));

    /** Copies <paramref name="text"/> as a secret; false when Windows did not take it (nothing was copied then). */
    internal static bool Copy(string text)
    {
        var package = new DataPackage { RequestedOperation = DataPackageOperation.Copy };
        package.SetText(text);
        bool taken;
        try { taken = Clipboard.SetContentWithOptions(package, Options); }
        catch (Exception) { taken = false; }
        if (!taken) return false;
        var digest = _pending = Digest(text);
        _ = ExpireAsync(digest);
        return true;
    }

    private static async Task ExpireAsync(string digest)
    {
        await Task.Delay(Lifetime);
        for (var attempt = 0; attempt < Attempts && _pending == digest; attempt++)
        {
            string? current = null;
            var readable = true;
            try
            {
                var content = Clipboard.GetContent();
                if (content.Contains(StandardDataFormats.Text)) current = Digest(await content.GetTextAsync());
            }
            catch (Exception) { readable = false; }
            switch (Decide(digest, current, readable))
            {
                case Check.Clear:
                    try { Clipboard.Clear(); } catch (Exception) { }
                    if (_pending == digest) _pending = null;
                    return;
                case Check.Forget:
                    if (_pending == digest) _pending = null;
                    return;
                default:
                    await Task.Delay(Lifetime);
                    break;
            }
        }
        if (_pending == digest) _pending = null;
    }
}
