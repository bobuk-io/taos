using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using TaoWindows;

/// <summary>
/// docs/client.md "Signed orders" and "Key rotation" (Left out) on Windows, with stubbed broker
/// answers: the order, statement and chain the 403, 410, 401 and the wipe frame carry; the verdicts on the shared
/// <c>signed_orders</c> vectors through this client's own holder; a stopped account sends nothing but its recheck and the
/// acknowledgement; a 404 key package means left out (not an erase); the account signs its own orders and the admin's PC
/// signs the admin's; the stop flag and the keys marker survive a restart.
/// </summary>
internal static class TaoSignedOrdersTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        Vectors();
        Words();
        await BrokerAsync(identity, own);
        await AdminAsync(identity, own);
        Flags();
        Console.WriteLine("Signed orders: the broker's words, the verdicts on the vectors, the stopped account, left out without erasing, signing and the flags passed.");
    }

    private static void Vectors()
    {
        using var stream = typeof(TaoSignedOrdersTests).Assembly.GetManifestResourceStream("envelope_vectors.json")
            ?? throw new InvalidOperationException("The envelope vectors are not embedded.");
        using var vectors = JsonDocument.Parse(stream);
        var orders = vectors.RootElement.GetProperty("signed_orders");
        string Holder(JsonElement holder) => TaoSignedOrders.HolderJson(holder.GetProperty("account_id").GetString()!, holder.GetProperty("device_id").GetString()!,
            holder.GetProperty("signing_public_key").GetString()!, holder.GetProperty("key_generation").GetUInt32(), holder.GetProperty("held_chain").GetRawText(),
            holder.GetProperty("pinned_admin").ValueKind == JsonValueKind.String ? holder.GetProperty("pinned_admin").GetString() : null,
            holder.GetProperty("admin_held_chain").GetRawText());
        foreach (var item in orders.GetProperty("wipe_orders").EnumerateArray())
        {
            var name = item.GetProperty("name").GetString();
            var order = item.GetProperty("order");
            var signal = new TaoWipeSignal("admin", order.GetRawText(), item.GetProperty("signer").GetRawText());
            var verdict = TaoSignedOrders.WipeVerdict(signal, Holder(item.GetProperty("holder")));
            var valid = item.GetProperty("valid").GetBoolean();
            Check(verdict.Follow == valid, $"wipe order: {name}");
            if (valid) Check(verdict.By == order.GetProperty("ordered_by").GetString(), $"wipe order: {name} follows its own ordered_by");
            else Check(verdict.By == "admin", $"wipe order: {name} keeps the broker's by");
            var unsigned = TaoSignedOrders.WipeVerdict(new TaoWipeSignal("account"), Holder(item.GetProperty("holder")));
            Check(!unsigned.Follow && unsigned.By == "account", "an unsigned wipe never erases and keeps whom the broker named");
        }
        foreach (var item in orders.GetProperty("deletion_statements").EnumerateArray())
        {
            var signal = new TaoDeletionSignal(item.GetProperty("statement").GetRawText(), item.GetProperty("signer").GetRawText());
            Check(TaoSignedOrders.DeletionFollows(signal, Holder(item.GetProperty("holder"))) == item.GetProperty("valid").GetBoolean(),
                $"deletion: {item.GetProperty("name").GetString()}");
            Check(!TaoSignedOrders.DeletionFollows(new TaoDeletionSignal(), Holder(item.GetProperty("holder"))), "a 410 without a statement never leaves");
        }
        foreach (var item in orders.GetProperty("key_rotated").EnumerateArray())
        {
            var holder = item.GetProperty("holder");
            var chain = item.TryGetProperty("key_chain", out var offered) && offered.ValueKind == JsonValueKind.Array ? offered.GetRawText() : null;
            var account = holder.GetProperty("account_id").GetString()!;
            var key = holder.GetProperty("signing_public_key").GetString()!;
            var generation = holder.GetProperty("key_generation").GetUInt32();
            Check(TaoSignedOrders.TakesKeyRotation(true, account, key, generation, holder.GetProperty("held_chain").GetRawText(), chain)
                == item.GetProperty("proven").GetBoolean(), $"key_rotated: {item.GetProperty("name").GetString()}");
            if (chain is not null && generation > 0 && JsonNode.Parse(chain) is JsonArray { Count: > 1 })
                Check(JsonNode.DeepEquals(JsonNode.Parse(TaoSignedOrders.OwnHeldChain(chain, generation, key)), JsonNode.Parse(holder.GetProperty("held_chain").GetRawText()))
                    || item.GetProperty("name").GetString() == "a fork", $"the own held chain is the chain up to the device's generation ({item.GetProperty("name").GetString()})");
            Check(TaoSignedOrders.TakesKeyRotation(false, account, key, generation, null, null), "an old broker's key_rotated (no chain, no signed-orders) is taken as before");
            Check(!TaoSignedOrders.TakesKeyRotation(true, account, key, generation, null, null), "with signed-orders, no chain is no proof");
        }
        Check(TaoSignedOrders.OwnHeldChain("[]", 0, "k") == "[]" && TaoSignedOrders.OwnHeldChain("not json", 2, "k") == "[]",
            "nothing held at generation 0 or from a broken chain");
    }

    private static void Words()
    {
        var refusal = """{"error":"device_wiped","by":"admin","order":{"account_id":"a","device_id":"d"},"signer":{"account_id":"s","key_chain":[]}}"""u8;
        var words = TaoSignedOrders.Read(refusal);
        Check(words.OrderJson is not null && words.SignerJson is not null && words.StatementJson is null && words.KeyChainJson is null, "403 device_wiped carries its order and signer");
        Check(TaoSignedOrders.Read("""{"error":"device_wiped","by":"admin"}"""u8).OrderJson is null, "an unsigned 403 carries none");
        Check(TaoSignedOrders.Read("""{"error":"key_rotated","key_generation":2,"key_chain":[{"generation":1}]}"""u8).KeyChainJson == """[{"generation":1}]""", "401 key_rotated carries its chain");
        Check(TaoSignedOrders.Read("not json"u8) == TaoOrderWords.None && TaoSignedOrders.Read("""{"order":"x"}"""u8).OrderJson is null, "broken words are none");
        var frame = TaoLiveConnection.WipeSignal("""{"type":"wipe","by":"account","order":{"ordered_by":"account"},"signer":{"account_id":"s"}}"""u8);
        Check(frame is { By: "account", OrderJson: not null, SignerJson: not null }, "the wipe frame carries its order and signer");
        Check(TaoLiveConnection.WipeSignal("""{"type":"wipe"}"""u8) is { By: "admin", OrderJson: null }, "an unsigned frame names the admin and no order");
        Check(TaoLiveConnection.WipeSignal("""{"type":"message"}"""u8) is null, "other frames are no wipe");
        Check(TaoSignedOrders.DeletedBy(new TaoDeletionSignal("""{"deleted_by":"account"}""")) == "account"
            && TaoSignedOrders.DeletedBy(new TaoDeletionSignal("""{"deleted_by":"mallory"}""")) is null, "an unconfirmed deletion names only account or admin");
    }

    private static async Task BrokerAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        var handler = new Handler(own);
        using var server = new TaoServerClient("https://orders.invalid", identity, "this-device", handler);
        var wipes = new List<TaoWipeSignal>();
        var deletions = new List<TaoDeletionSignal>();
        var rotations = new List<string?>();
        server.DeviceWiped += wipes.Add;
        server.AccountDeleted += deletions.Add;
        server.KeyRotated += rotations.Add;

        handler.Answer = (HttpStatusCode.Forbidden, """{"error":"device_wiped","by":"account","order":{"account_id":"x"},"signer":{"account_id":"x","key_chain":[]}}""");
        try { await server.GetInboxAsync(); throw new Exception("A refused inbox read went through"); }
        catch (HttpRequestException error) { Check(TaoBrokerError.Of(error) == "device_wiped", "the 403 still reaches the caller"); }
        Check(wipes.Single() is { By: "account", OrderJson: not null, SignerJson: not null }, "403 device_wiped hands the order and its signer on");

        handler.Answer = (HttpStatusCode.Gone, """{"error":"account deleted","statement":{"account_id":"x"},"signer":{"account_id":"x","key_chain":[]}}""");
        try { await server.GetInboxAsync(); } catch (HttpRequestException) { }
        handler.Answer = (HttpStatusCode.Gone, """{"error":"account deleted"}""");
        try { await server.GetInboxAsync(); } catch (HttpRequestException) { }
        Check(deletions.Count == 2 && deletions[0].StatementJson is not null && deletions[0].SignerJson is not null && deletions[1].StatementJson is null,
            "410 hands the statement on, and says when there is none");

        handler.Answer = (HttpStatusCode.Unauthorized, """{"error":"key_rotated","key_generation":1,"key_chain":[{"generation":1}]}""");
        try { await server.GetInboxAsync(); } catch (HttpRequestException) { }
        handler.Answer = (HttpStatusCode.Unauthorized, """{"error":"key_rotated"}""");
        try { await server.GetInboxAsync(); } catch (HttpRequestException) { }
        Check(rotations.Count == 2 && rotations[0] == """[{"generation":1}]""" && rotations[1] is null, "401 key_rotated hands its chain on");

        // Left out: a 404 package is no package — the client stops and asks; nothing here erases.
        handler.Answer = (HttpStatusCode.NotFound, """{"error":"key_package_not_found"}""");
        Check(await server.GetKeyPackageJsonAsync() is null, "404 key_package_not_found is no package");
        Check(TaoSignedOrders.LeftOut(new HttpRequestException("x", null, HttpStatusCode.NotFound))
            && TaoSignedOrders.LeftOut(new InvalidOperationException("the package does not check"))
            && !TaoSignedOrders.LeftOut(new HttpRequestException("offline"))
            && !TaoSignedOrders.LeftOut(new HttpRequestException("x", null, HttpStatusCode.InternalServerError))
            && !TaoSignedOrders.LeftOut(new TaoAccountStoppedException()), "left out is a 404 or a refused package; a transport failure decides nothing");

        // A stopped account sends nothing — but its one recheck and the acknowledgement.
        handler.Answer = null;
        var stopped = true;
        server.Stopped = () => stopped;
        var before = handler.Requests.Count;
        try { await server.GetInboxAsync(); throw new Exception("A stopped account read its inbox"); }
        catch (TaoAccountStoppedException) { }
        try { await server.SendEnvelopeAsync("{}"); throw new Exception("A stopped account sent"); }
        catch (TaoAccountStoppedException) { }
        Check(handler.Requests.Count == before, "nothing left the stopped account");
        Check(await server.CheckOrderAsync() && handler.Requests[^1] == "GET /v1/devices", "the recheck goes, and a 200 lifts the stop");
        using (var acknowledgement = server.PrepareWipeAcknowledgement())
            Check(acknowledgement.RequestUri!.AbsolutePath == "/v1/devices/this-device/wiped", "the acknowledgement is signed while stopped");
        try { await server.GetInboxAsync(); throw new Exception("The recheck lifted the stop for others"); }
        catch (TaoAccountStoppedException) { }
        handler.Answer = (HttpStatusCode.Forbidden, """{"error":"device_wiped","by":"admin"}""");
        Check(!await server.CheckOrderAsync() && wipes.Count == 2 && wipes[^1].OrderJson is null, "a recheck still refused keeps the stop and says why");
        handler.Answer = null;
        stopped = false;

        // The account signs its own orders: Erase… and Delete Account.
        await server.WipeDeviceAsync("anna-iphone");
        await server.DeleteAccountAsync();
        using var target = TaoCore.Generate();
        Check(handler.SignedWipe && handler.SignedStatement, "Erase… sends {\"order\"} and Delete Account {\"statement\"}, signed by this account");
    }

    private static async Task AdminAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        using var petyaHandle = TaoCore.Generate();
        var petya = TaoCore.ReadPublicIdentity(petyaHandle);
        var handler = new Handler(own) { Petya = petya };
        using var server = new TaoServerClient("https://orders.invalid", identity, "this-device", handler);
        var list = await server.GetUnsignedOrdersAsync();
        Check(list.Wipes.Count == 1 && list.Deletions.Count == 1 && list.Wipes[0] is { DeviceId: "petya-phone", Label: "Petya's iPhone", OrderedAt: 1795000000000 }
            && list.Wipes[0].Key != new TaoUnsignedWipe(petya.AccountId, null, "petya-phone", null, 1795000000001).Key, "the admin's unsigned orders are read, malformed ones skipped");
        await server.SignWipeOrderAsync(list.Wipes[0]);
        await server.SignDeletionAsync(list.Deletions[0]);
        Check(handler.AdminSignedWipe && handler.AdminSignedStatement, "the admin's PC signs as the admin, at the stored time, and Petya's device would follow it");
    }

    private static void Flags()
    {
        var folder = Path.Combine(Path.GetTempPath(), "tao-orders-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        try
        {
            var settings = new TaoSettingValues(Path.Combine(folder, "settings.json"));
            foreach (var notice in new[]
            {
                new TaoStopNotice(5, TaoNoticeKind.LeftOut),
                new TaoStopNotice(6, TaoNoticeKind.UnconfirmedWipe, "account"),
                new TaoStopNotice(7, TaoNoticeKind.UnconfirmedDeletion, "admin"),
            })
            {
                TaoSignedOrders.WriteFlag(settings, "acct", notice with { NotMe = true, Kept = true });
                Check(TaoSignedOrders.ReadFlag(new TaoSettingValues(Path.Combine(folder, "settings.json")), "acct") == notice,
                    $"the {notice.Kind} flag survives a restart (without what lasts a launch)");
            }
            Check(TaoSignedOrders.ReadFlag(settings, "other") is null, "the flag is the account's own");
            TaoSignedOrders.ClearFlag(settings, "acct");
            Check(TaoSignedOrders.ReadFlag(settings, "acct") is null, "cleared, it is gone");
            Check(TaoStopNotice.Decode("""{"at":1,"kind":"wipe","by":"mallory"}""") is { By: null, Kind: TaoNoticeKind.UnconfirmedWipe } && TaoStopNotice.Decode("x") is null,
                "a flag names only account or admin; a broken one is none");
            TaoWipe.WriteMarker(settings, TaoWipe.ByKeys, 9);
            Check(TaoWipe.ReadMarker(settings) == new TaoWipe.Marker("keys", 9), "\"It was me\" erases with the keys marker (wiped_body_keys)");
        }
        finally { Directory.Delete(folder, recursive: true); }
    }

    private sealed class Handler(PublicIdentity own) : HttpMessageHandler
    {
        internal (HttpStatusCode, string)? Answer;
        internal readonly List<string> Requests = [];
        internal PublicIdentity? Petya;
        internal bool SignedWipe, SignedStatement, AdminSignedWipe, AdminSignedStatement;

        private string Signer() => new JsonObject { ["account_id"] = own.AccountId, ["signing_public_key"] = own.SigningPublicKey, ["key_chain"] = new JsonArray() }.ToJsonString();

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath;
            Requests.Add($"{request.Method} {path}");
            var body = request.Content is null ? "" : await request.Content.ReadAsStringAsync(cancellationToken);
            if (Answer is { } fixedAnswer) return Reply(fixedAnswer.Item1, fixedAnswer.Item2);
            switch (path)
            {
                case "/v1/devices" when request.Method == HttpMethod.Get:
                    return Reply(HttpStatusCode.OK, """{"devices":[],"wiped":[]}""");
                case "/v1/devices/anna-iphone/wipe":
                {
                    using var json = JsonDocument.Parse(body);
                    var holder = TaoSignedOrders.HolderJson(own.AccountId, "anna-iphone", own.SigningPublicKey, own.KeyGeneration, null, null, null);
                    SignedWipe = TaoCore.WipeOrderProblem(json.RootElement.GetProperty("order").GetRawText(), Signer(), holder) is null;
                    return Reply(HttpStatusCode.OK, """{"account_id":"a","device_id":"anna-iphone","wipe":{"state":"ordered","ordered_at":1,"by":"account","signed":true}}""");
                }
                case "/v1/accounts/me" when request.Method == HttpMethod.Delete:
                {
                    using var json = JsonDocument.Parse(body);
                    var holder = TaoSignedOrders.HolderJson(own.AccountId, "this-device", own.SigningPublicKey, own.KeyGeneration, null, null, null);
                    SignedStatement = TaoCore.DeletionStatementProblem(json.RootElement.GetProperty("statement").GetRawText(), Signer(), holder) is null;
                    return Reply(HttpStatusCode.OK, """{"account_id":"a","deleted":true}""");
                }
                case "/v1/server-admin/wipe-orders":
                    return Reply(HttpStatusCode.OK, $$"""
                        {"unsigned":[{"account_id":"{{Petya!.AccountId}}","display_name":"Petya","device_id":"petya-phone","label":"Petya's iPhone","ordered_at":1795000000000},
                                     {"account_id":"{{Petya.AccountId}}","device_id":"broken"}],
                         "unsigned_deletions":[{"account_id":"{{Petya.AccountId}}","display_name":"Petya","deleted_at":1795000000500}]}
                        """);
                default:
                    if (Petya is { } petya && path == $"/v1/server-admin/accounts/{petya.AccountId}/devices/petya-phone/wipe/order" && request.Method == HttpMethod.Put)
                    {
                        using var json = JsonDocument.Parse(body);
                        var order = json.RootElement.GetProperty("order");
                        // Petya's phone pinned this admin: the order checks there.
                        var holder = TaoSignedOrders.HolderJson(petya.AccountId, "petya-phone", petya.SigningPublicKey, 0, null, own.AccountId, null);
                        AdminSignedWipe = order.GetProperty("ordered_at").GetInt64() == 1795000000000
                            && TaoCore.WipeOrderProblem(order.GetRawText(), Signer(), holder) is null;
                        return Reply(HttpStatusCode.OK, "{}");
                    }
                    if (Petya is { } deleted && path == $"/v1/server-admin/accounts/{deleted.AccountId}/statement" && request.Method == HttpMethod.Put)
                    {
                        using var json = JsonDocument.Parse(body);
                        var holder = TaoSignedOrders.HolderJson(deleted.AccountId, "petya-phone", deleted.SigningPublicKey, 0, null, own.AccountId, null);
                        AdminSignedStatement = TaoCore.DeletionStatementProblem(json.RootElement.GetProperty("statement").GetRawText(), Signer(), holder) is null;
                        return Reply(HttpStatusCode.OK, """{"deleted":true,"signed":true}""");
                    }
                    return Reply(HttpStatusCode.NotFound, "{\"error\":\"unexpected " + path + "\"}");
            }
        }

        private static HttpResponseMessage Reply(HttpStatusCode status, string body) =>
            new(status) { Content = new StringContent(body, Encoding.UTF8, "application/json") };
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
