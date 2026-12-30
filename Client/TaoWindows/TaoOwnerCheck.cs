namespace TaoWindows;

/** What asking the device's owner came to (docs/client.md "Confirming the device's owner"). */
internal enum TaoOwnerCheckResult
{
    /** Windows Hello (face, fingerprint or the PIN) confirmed the person. */
    Verified,
    /** Cancelled, failed, busy, disabled by policy or any other error: nothing happens. */
    Refused,
    /** This device cannot ask (Windows Hello is not set up, or there is no Hello device): warn, go on only on the explicit button. */
    CannotAsk,
}

/**
 * docs/client.md "Confirming the device's owner" on Windows, which has no app lock: right
 * before showing the transfer QR, erasing another device, reissuing the keys, deleting the account and replacing the
 * account on this PC, Windows Hello asks who is at the keyboard (<c>UserConsentVerifier</c>, owned by the main window).
 * <see cref="Authenticator"/> is the seam the tests replace.
 */
internal static class TaoOwnerCheck
{
    /** The action's words in the prompt ("TaoS wants to …"); the strings of client.md's table. */
    internal enum Action { Transfer, Erase, Reissue, Delete, Replace, SignOut }

    /** Replaces Windows Hello (tests); null asks Windows Hello. */
    internal static Func<string, Task<TaoOwnerCheckResult>>? Authenticator { get; set; }

    private static int _asking;

    internal static string Reason(Action action) => action switch
    {
        Action.Transfer => TaoText.Get("owner_check_reason_transfer"),
        Action.Erase => TaoText.Get("owner_check_reason_erase"),
        Action.Reissue => TaoText.Get("owner_check_reason_reissue"),
        Action.Delete => TaoText.Get("owner_check_reason_delete"),
        Action.SignOut => TaoText.Get("owner_check_reason_sign_out"),
        _ => TaoText.Get("owner_check_reason"),
    };

    /** Asks once; a second check while one is up is refused. */
    internal static async Task<TaoOwnerCheckResult> AskAsync(Action action, IntPtr window)
    {
        if (Interlocked.Exchange(ref _asking, 1) == 1) return TaoOwnerCheckResult.Refused;
        try
        {
            var message = TaoText.Get("owner_check_title") + " — " + Reason(action);
            if (Authenticator is { } authenticator) return await authenticator(message);
            return await WindowsHelloAsync(message, window);
        }
        catch (Exception)
        {
            return TaoOwnerCheckResult.Refused;
        }
        finally
        {
            Interlocked.Exchange(ref _asking, 0);
        }
    }

    private static async Task<TaoOwnerCheckResult> WindowsHelloAsync(string message, IntPtr window)
    {
        var availability = await Windows.Security.Credentials.UI.UserConsentVerifier.CheckAvailabilityAsync();
        switch (availability)
        {
            case Windows.Security.Credentials.UI.UserConsentVerifierAvailability.Available:
                break;
            case Windows.Security.Credentials.UI.UserConsentVerifierAvailability.NotConfiguredForUser:
            case Windows.Security.Credentials.UI.UserConsentVerifierAvailability.DeviceNotPresent:
                return TaoOwnerCheckResult.CannotAsk;
            default:
                return TaoOwnerCheckResult.Refused;
        }
        var result = await Windows.Security.Credentials.UI.UserConsentVerifierInterop.RequestVerificationForWindowAsync(window, message);
        return result == Windows.Security.Credentials.UI.UserConsentVerificationResult.Verified
            ? TaoOwnerCheckResult.Verified
            : result is Windows.Security.Credentials.UI.UserConsentVerificationResult.NotConfiguredForUser
                or Windows.Security.Credentials.UI.UserConsentVerificationResult.DeviceNotPresent
                ? TaoOwnerCheckResult.CannotAsk
                : TaoOwnerCheckResult.Refused;
    }
}
