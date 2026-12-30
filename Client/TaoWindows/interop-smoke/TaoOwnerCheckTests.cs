using TaoWindows;

/// <summary>
/// docs/client.md "Confirming the device's owner" on Windows: the check gives what its authenticator says, an
/// authenticator that throws is a refusal, and a second check while one is up is refused.
/// </summary>
internal static class TaoOwnerCheckTests
{
    internal static async Task RunAsync()
    {
        try
        {
            foreach (var expected in new[] { TaoOwnerCheckResult.Verified, TaoOwnerCheckResult.Refused, TaoOwnerCheckResult.CannotAsk })
            {
                TaoOwnerCheck.Authenticator = _ => Task.FromResult(expected);
                Check(await TaoOwnerCheck.AskAsync(TaoOwnerCheck.Action.Transfer, IntPtr.Zero) == expected, $"the check gives {expected}");
            }
            string? prompt = null;
            TaoOwnerCheck.Authenticator = message => { prompt = message; return Task.FromResult(TaoOwnerCheckResult.Verified); };
            await TaoOwnerCheck.AskAsync(TaoOwnerCheck.Action.Erase, IntPtr.Zero);
            Check(prompt?.Contains(TaoText.Get("owner_check_reason_erase"), StringComparison.Ordinal) == true, "the prompt names the action");
            TaoOwnerCheck.Authenticator = _ => throw new InvalidOperationException("no Hello");
            Check(await TaoOwnerCheck.AskAsync(TaoOwnerCheck.Action.Delete, IntPtr.Zero) == TaoOwnerCheckResult.Refused, "an error is a refusal");
            var gate = new TaskCompletionSource<TaoOwnerCheckResult>();
            TaoOwnerCheck.Authenticator = _ => gate.Task;
            var first = TaoOwnerCheck.AskAsync(TaoOwnerCheck.Action.Reissue, IntPtr.Zero);
            Check(await TaoOwnerCheck.AskAsync(TaoOwnerCheck.Action.Reissue, IntPtr.Zero) == TaoOwnerCheckResult.Refused, "a second check while one is up is refused");
            gate.SetResult(TaoOwnerCheckResult.Verified);
            Check(await first == TaoOwnerCheckResult.Verified, "the first check goes on");
        }
        finally
        {
            TaoOwnerCheck.Authenticator = null;
        }
        Console.WriteLine("Owner check: the authenticator's answer, errors refused and one check at a time passed.");
    }

    private static void Check(bool condition, string what)
    {
        if (!condition) throw new InvalidOperationException($"Owner check failed: {what}.");
    }
}
