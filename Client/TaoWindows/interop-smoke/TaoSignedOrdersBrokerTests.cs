using System.Net;
using TaoWindows;

/// <summary>
/// docs/protocol.md "Signed orders" against a real broker, when TAO_GROUP_E2E_URL names one (scripts/windows-broker-e2e.sh):
/// an account erases another of its devices with an order it signs, and that device's 403 carries an order Windows
/// follows; the operator orders an erase unsigned, the device cuts off but does not follow it, the server admin's PC
/// reads and signs it, and then the device follows; an account deleted with its statement is left by its other device;
/// a key reissue that leaves a device out reaches it as a 401 whose chain proves the rotation, and its package is 404
/// (left out, nothing erased). Skipped otherwise.
/// </summary>
internal static class TaoSignedOrdersBrokerTests
{
    internal static async Task RunAsync()
    {
        var url = Environment.GetEnvironmentVariable("TAO_GROUP_E2E_URL");
        var adminExport = Environment.GetEnvironmentVariable("TAO_GROUP_E2E_ADMIN");
        var invite = Environment.GetEnvironmentVariable("TAO_GROUP_E2E_INVITE");
        if (string.IsNullOrEmpty(url) || string.IsNullOrEmpty(adminExport))
        {
            Console.WriteLine("Signed orders against a real broker: skipped (TAO_GROUP_E2E_URL is not set).");
            return;
        }
        using var adminHandle = TaoCore.ImportRaw(adminExport);
        var admin = TaoCore.ReadPublicIdentity(adminHandle);
        using var adminServer = new TaoServerClient(url, adminHandle, "admin-orders-pc");
        try { await adminServer.RegisterAccountAsync("Admin", invite); } catch (HttpRequestException) { /* Registered by the group test. */ }
        await adminServer.RegisterDeviceAsync("Admin's orders PC");
        var capabilities = await adminServer.GetCapabilitiesAsync();
        Check(capabilities.Contains(TaoSignedOrders.Capability), "the broker lists signed-orders");

        // 1. The account erases another of its devices with an order it signs; that device follows it.
        using var alice = TaoCore.Generate();
        var aliceId = TaoCore.ReadPublicIdentity(alice);
        using var alicePc = new TaoServerClient(url, alice, "alice-pc");
        using var aliceLaptop = new TaoServerClient(url, alice, "alice-laptop");
        await alicePc.RegisterAccountAsync("Alice", invite);
        await alicePc.RegisterDeviceAsync("Alice's PC");
        await aliceLaptop.RegisterDeviceAsync("Alice's laptop");
        await alicePc.WipeDeviceAsync("alice-laptop");
        var laptopSignal = await RefusedWipeAsync(aliceLaptop);
        var laptopHolder = TaoSignedOrders.HolderJson(aliceId.AccountId, "alice-laptop", aliceId.SigningPublicKey, aliceId.KeyGeneration, null, admin.AccountId, null);
        Check(laptopSignal.OrderJson is not null && TaoSignedOrders.WipeVerdict(laptopSignal, laptopHolder) == new TaoOrderVerdict(true, "account"),
            "the device erased by its own account follows the order it signed");

        // 2. The operator orders an erase: unsigned, the device is cut off but follows nothing until the admin's PC signs.
        using var bob = TaoCore.Generate();
        var bobId = TaoCore.ReadPublicIdentity(bob);
        using var bobPc = new TaoServerClient(url, bob, "bob-pc");
        await bobPc.RegisterAccountAsync("Bob", invite);
        await bobPc.RegisterDeviceAsync("Bob's PC");
        var token = Environment.GetEnvironmentVariable("TAO_GROUP_E2E_TOKEN");
        if (string.IsNullOrEmpty(token))
        {
            Console.WriteLine("Signed orders against a real broker: the admin's signing skipped (TAO_GROUP_E2E_TOKEN is not set).");
        }
        else
        {
            using (var http = new HttpClient())
            using (var order = new HttpRequestMessage(HttpMethod.Post, new Uri(new Uri(url), $"/v1/server-admin/accounts/{Uri.EscapeDataString(bobId.AccountId)}/devices/bob-pc/wipe"))
                   { Content = new StringContent("{}", System.Text.Encoding.UTF8, "application/json") })
            {
                order.Headers.Add("x-tao-admin-token", token);
                using var ordered = await http.SendAsync(order);
                Check(ordered.IsSuccessStatusCode, $"the operator orders the erase ({(int)ordered.StatusCode})");
            }
            var bobHolder = TaoSignedOrders.HolderJson(bobId.AccountId, "bob-pc", bobId.SigningPublicKey, bobId.KeyGeneration, null, admin.AccountId, null);
            var unsigned = await RefusedWipeAsync(bobPc);
            Check(unsigned.OrderJson is null && TaoSignedOrders.WipeVerdict(unsigned, bobHolder) == new TaoOrderVerdict(false, "admin"),
                "an unsigned admin order cuts the device off and is not followed");
            Check(!await bobPc.CheckOrderAsync(), "the recheck still finds the device refused");
            var waiting = await adminServer.GetUnsignedOrdersAsync();
            var bobOrder = waiting.Wipes.SingleOrDefault(item => item.AccountId == bobId.AccountId && item.DeviceId == "bob-pc");
            Check(bobOrder is not null, "the admin's PC reads the order that waits for its signature");
            await adminServer.SignWipeOrderAsync(bobOrder!);
            Check(!(await adminServer.GetUnsignedOrdersAsync()).Wipes.Any(item => item.AccountId == bobId.AccountId), "signed, it waits no more");
            var signed = await RefusedWipeAsync(bobPc);
            Check(signed.OrderJson is not null && TaoSignedOrders.WipeVerdict(signed, bobHolder) == new TaoOrderVerdict(true, "admin"),
                "the admin's signed order is followed by a device that pinned that admin");
            var otherPin = TaoSignedOrders.HolderJson(bobId.AccountId, "bob-pc", bobId.SigningPublicKey, bobId.KeyGeneration, null, aliceId.AccountId, null);
            Check(!TaoSignedOrders.WipeVerdict(signed, otherPin).Follow, "and not by one that pinned another admin");
        }

        // 3. An account deleted with its statement: its other device leaves it.
        using var carol = TaoCore.Generate();
        var carolId = TaoCore.ReadPublicIdentity(carol);
        using var carolPc = new TaoServerClient(url, carol, "carol-pc");
        using var carolLaptop = new TaoServerClient(url, carol, "carol-laptop");
        await carolPc.RegisterAccountAsync("Carol", invite);
        await carolPc.RegisterDeviceAsync("Carol's PC");
        await carolLaptop.RegisterDeviceAsync("Carol's laptop");
        await carolPc.DeleteAccountAsync();
        var deletions = new List<TaoDeletionSignal>();
        carolLaptop.AccountDeleted += deletions.Add;
        try { await carolLaptop.GetInboxAsync(); throw new Exception("A deleted account read its inbox"); }
        catch (HttpRequestException error) { Check(error.StatusCode == HttpStatusCode.Gone, "the deleted account's other device is answered 410"); }
        var carolHolder = TaoSignedOrders.HolderJson(carolId.AccountId, "carol-laptop", carolId.SigningPublicKey, carolId.KeyGeneration, null, admin.AccountId, null);
        Check(deletions.Count == 1 && deletions[0].StatementJson is not null && TaoSignedOrders.DeletionFollows(deletions[0], carolHolder),
            "the 410 carries the statement the account signed, and the other device leaves");

        // 4. A reissue that leaves a device out: a 401 whose chain proves it, then no package — left out, nothing erased.
        if (capabilities.Contains(TaoKeyChains.Capability))
        {
            using var daveFirst = TaoCore.Generate();
            using var dave = TaoCore.WithDeviceKey(daveFirst);
            var daveId = TaoCore.ReadPublicIdentity(dave);
            using var davePc = new TaoServerClient(url, dave, "dave-pc");
            using var daveOld = new TaoServerClient(url, dave, "dave-old");
            await davePc.RegisterAccountAsync("Dave", invite);
            await davePc.RegisterDeviceAsync("Dave's PC");
            await daveOld.RegisterDeviceAsync("Dave's old PC");
            await davePc.RegisterDeviceKeyAsync();
            var (rotated, body, leftOut) = TaoCore.Rotate(dave, await davePc.GetDevicesJsonAsync(), "dave-pc");
            using (rotated)
            {
                Check(leftOut.Contains("dave-old") && body.Contains("\"leave_out\"") && body.Contains("dave-old"), "the reissue names the device it leaves out");
                Check(await davePc.RotateKeysAsync(body), "the broker takes the reissue");
            }
            var rotations = new List<string?>();
            daveOld.KeyRotated += rotations.Add;
            try { await daveOld.GetInboxAsync(); throw new Exception("A device left out read its inbox"); }
            catch (HttpRequestException error) { Check(error.StatusCode == HttpStatusCode.Unauthorized, "the device left out is answered 401"); }
            Check(rotations.Count == 1 && rotations[0] is not null, "the 401 key_rotated carries the account's chain");
            Check(TaoSignedOrders.TakesKeyRotation(true, daveId.AccountId, daveId.SigningPublicKey, daveId.KeyGeneration, null, rotations[0]),
                "the chain proves the rotation past the keys the device holds");
            Check(!TaoSignedOrders.TakesKeyRotation(true, aliceId.AccountId, aliceId.SigningPublicKey, aliceId.KeyGeneration, null, rotations[0]),
                "the same chain proves nothing for another account");
            string? package;
            try { package = await daveOld.GetKeyPackageJsonAsync(); }
            catch (Exception error) when (TaoSignedOrders.LeftOut(error)) { package = null; }
            Check(package is null, "the device left out finds no package (404): it stops and asks, and erases nothing");
        }
        else Console.WriteLine("Signed orders against a real broker: the reissue skipped (no key-rotation).");

        Console.WriteLine("Signed orders against a real broker: the account's own order, the admin's order signed on its PC, the signed deletion and a device left out passed.");
    }

    /** One signed request of a refused device: the 403 device_wiped's signal. */
    private static async Task<TaoWipeSignal> RefusedWipeAsync(TaoServerClient server)
    {
        var signals = new List<TaoWipeSignal>();
        void Add(TaoWipeSignal signal) => signals.Add(signal);
        server.DeviceWiped += Add;
        try { await server.GetInboxAsync(); throw new Exception("An erased device read its inbox"); }
        catch (HttpRequestException error) { Check(error.StatusCode == HttpStatusCode.Forbidden && TaoBrokerError.Of(error) == "device_wiped", "the erased device is answered 403 device_wiped"); }
        finally { server.DeviceWiped -= Add; }
        Check(signals.Count == 1, "the 403 hands its signal on once");
        return signals[0];
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Signed orders against a real broker: " + message); }
}
