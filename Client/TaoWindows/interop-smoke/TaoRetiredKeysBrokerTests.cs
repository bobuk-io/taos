using TaoWindows;

/// <summary>
/// docs/client.md "Retired keys" against a real broker, when TAO_GROUP_E2E_URL names one (scripts/windows-broker-e2e.sh): an
/// envelope sent before a reissue and sent again after it goes signed again under the current key, and the broker answers it
/// with the server_sequence it gave the first; one queued before the reissue and sent after it is taken signed again.
/// </summary>
internal static class TaoRetiredKeysBrokerTests
{
    internal static async Task RunAsync()
    {
        var url = Environment.GetEnvironmentVariable("TAO_GROUP_E2E_URL");
        if (string.IsNullOrEmpty(url))
        {
            Console.WriteLine("Retired keys against a real broker: skipped (TAO_GROUP_E2E_URL is not set).");
            return;
        }
        var invite = Environment.GetEnvironmentVariable("TAO_GROUP_E2E_INVITE");
        using var generated = TaoCore.Generate();
        using var pc = TaoDeviceKeys.Equip(TaoCore.ImportRaw(TaoCore.ExportRaw(generated)));
        var own = TaoCore.ReadPublicIdentity(pc);
        using var pcServer = new TaoServerClient(url, pc, "rk-pc");
        await pcServer.RegisterAccountAsync("Retired Keys", invite);
        await pcServer.RegisterDeviceAsync("Windows PC");

        // Two notes to this account's other devices: one goes before the reissue, the other waits in the outbox.
        var sentBefore = TaoCore.CreateMessageEnvelopeJson(pc, "rk-pc", own.AccountId, own.EncryptionPublicKey, "sent before the reissue");
        var queued = TaoCore.CreateMessageEnvelopeJson(pc, "rk-pc", own.AccountId, own.EncryptionPublicKey, "queued before the reissue");
        var first = await pcServer.SendEnvelopeAsync(sentBefore);
        Check(first.ServerSequence is > 0, "the first send is taken");

        var (rotated, body, _) = TaoCore.Rotate(pc, await pcServer.GetDevicesJsonAsync(), "rk-pc");
        using (rotated)
        {
            Check(await pcServer.RotateKeysAsync(body), "the broker takes the rotation");
            using var after = new TaoServerClient(url, rotated, "rk-pc");
            Check(after.SignedNow(sentBefore) != sentBefore, "the old envelope is signed again after the reissue");
            var again = await after.SendEnvelopeAsync(sentBefore);
            Check(again.ServerSequence == first.ServerSequence, $"a retry signed again gets the first server_sequence ({again.ServerSequence} vs {first.ServerSequence})");
            var late = await after.SendEnvelopeAsync(queued);
            Check(late.ServerSequence is { } sequence && sequence > first.ServerSequence, "the queued envelope goes signed again under the current key");
        }
        Console.WriteLine("Retired keys against a real broker: a retry signed again after a reissue keeps its server_sequence and a queued envelope goes under the current key passed.");
    }

    private static void Check(bool condition, string what)
    {
        if (!condition) throw new InvalidOperationException($"Retired keys against a real broker failed: {what}.");
    }
}
