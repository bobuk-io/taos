namespace TaoWindows;

/**
 * docs/client.md "Local data": the account's keys are recorded on this PC but did not open — a
 * Credential Vault that failed for now, a damaged entry. Never "no account": that would lead to onboarding and set a
 * new account up over the old one. The launch stops on the account_unreadable screen with Try Again; nothing is erased.
 */
internal sealed class TaoAccountUnreadableException(Exception inner) : Exception(inner.Message, inner);

internal static class TaoIdentityLaunch
{
    /** HRESULT_FROM_WIN32(ERROR_NOT_FOUND): the Credential Vault has no entry for the recorded account. */
    internal const int ElementNotFound = unchecked((int)0x80070490);

    /**
     * The identity <paramref name="load"/> reads (null with no account recorded). An entry that is gone means there are
     * no keys: <paramref name="forgetLost"/> drops the record and the launch is a first run. Any other failure — the
     * entry is there but does not read or does not decode — is <see cref="TaoAccountUnreadableException"/>.
     */
    internal static TaoIdentityHandle? Load(Func<TaoIdentityHandle?> load, Action forgetLost)
    {
        try { return load(); }
        catch (Exception error) when (error.HResult == ElementNotFound)
        {
            forgetLost();
            return null;
        }
        catch (Exception error) { throw new TaoAccountUnreadableException(error); }
    }
}
