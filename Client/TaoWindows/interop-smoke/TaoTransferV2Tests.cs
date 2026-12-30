using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using TaoWindows;

/// <summary>
/// docs/protocol.md "Account transfer v2" on Windows: the link parse, labels and codes; both sides' rounds
/// against an in-memory rendezvous (a delivered account, somebody else's join, the ten minutes, the other side cancelling,
/// a taken code, a payload that does not open or names another server); and the signed routes over HTTP, whose 410 is the
/// rendezvous's and never "this account was deleted". <see cref="RunBrokerAsync"/> moves an account between two Windows
/// clients through a real broker when TAO_GROUP_E2E_URL names one.
/// </summary>
internal static class TaoTransferV2Tests
{
    private static readonly TimeSpan Fast = TimeSpan.FromMilliseconds(20);
    private const string Server = "https://chat.example.org";

    internal static async Task RunAsync(TaoIdentityHandle identity)
    {
        // Links, labels and codes.
        Check(TaoLink.Parse("taos://link-device?v=2&server=https%3A%2F%2Fchat.example.org&t=abc&s=x&k=y") is TaoLink.LinkDevice, "a link-device link is staged as v2");
        Check(TaoCore.IsTransferV2Link(" taos://link-device?v=2") && !TaoCore.IsTransferV2Link("taos://transfer-account?payload=x"), "v2 links are told from v1");
        Check(TaoTransferV2.CodeShown("090718") == "090 718", "the code shows as two groups");
        Check(TaoTransferV2.Label("  Work\u0007 PC ") == "Work PC" && TaoTransferV2.Label("\n") == "Windows"
            && TaoTransferV2.Label(new string('я', 70)).Length == 64, "a label is 1-64 code points without control characters");
        Expect(() => TaoCore.TransferJoinNew("taos://link-device?v=1&server=x"), "a broken link-device link is refused");

        // A delivered account.
        var payloadLink = TaoCore.TransferLink(identity, "tv2-old", "Old PC", Server);
        {
            var (broker, offer, join, offerSession, receive) = Pair(payloadLink);
            var run = offerSession.RunAsync();
            var code = await receive.JoinAsync("New PC");
            await Until(() => offerSession.Phase is TaoTransferOfferPhase.Asking);
            var asking = (TaoTransferOfferPhase.Asking)offerSession.Phase;
            Check(asking.Code == code && asking.Label == "New PC", "both sides show the same code and A names the new device");
            Check(await broker.FetchTransferPayloadAsync(broker.Id, join.FetchToken) is null, "nothing to fetch before Add");
            await offerSession.AddAsync();
            var opened = await receive.PayloadAsync();
            await run;
            Check(offerSession.Phase is TaoTransferOfferPhase.Delivered { Label: "New PC" } && !broker.Cancelled, "A says the account is on the new device");
            Check(TaoCore.ReadTransferInfo(opened).AccountId == TaoCore.ReadPublicIdentity(identity).AccountId, "N opens the account's payload");
            using (var moved = TaoCore.ImportTransfer(opened)) Check(TaoCore.ReadPublicIdentity(moved).AccountId == TaoCore.ReadPublicIdentity(identity).AccountId, "the payload imports");
            await Refused(() => receive.PayloadAsync(), TaoTransferV2Failure.NotOpened, "a second fetch: did not come through");
        }

        // Somebody else answered: a join whose proof is not made with the secret.
        {
            var (broker, _, _, offerSession, _) = Pair(payloadLink);
            var stranger = TaoCore.TransferJoinNew(TaoCore.TransferOfferLink(TaoCore.TransferOfferNew(), Server, broker.Id));
            await broker.JoinTransferAsync(broker.Id, TaoCore.TransferJoinBody(stranger, "Thief"));
            await offerSession.RunAsync();
            Check(offerSession.Phase is TaoTransferOfferPhase.Ended { Failure: TaoTransferV2Failure.BadProof } && broker.Cancelled && broker.Sealed is null,
                "a join that does not prove the secret cancels the rendezvous and sends nothing");
        }

        // The ten minutes, the other side, a code already used.
        {
            var (broker, _, _, _, _) = Pair(payloadLink);
            var late = new TaoTransferOfferSession(new TaoTransferOpened(broker.Id, 1_000), TaoCore.TransferOfferNew(), Server, broker,
                () => Task.FromResult(payloadLink), Fast, () => 1_000);
            await late.RunAsync();
            Check(late.Phase is TaoTransferOfferPhase.Ended { Failure: TaoTransferV2Failure.Expired } && broker.Cancelled, "past its ten minutes: expired and cancelled");
        }
        {
            var (broker, _, _, offerSession, receive) = Pair(payloadLink);
            broker.Refuse = ("transfer_cancelled", HttpStatusCode.Gone);
            await offerSession.RunAsync();
            Check(offerSession.Phase is TaoTransferOfferPhase.Ended { Failure: TaoTransferV2Failure.Cancelled } && !broker.Cancelled, "410 transfer_cancelled ends it as cancelled");
            await Refused(() => receive.JoinAsync("N"), TaoTransferV2Failure.Cancelled, "N: the other device cancelled");
            broker.Refuse = ("transfer_taken", HttpStatusCode.Conflict);
            await Refused(() => receive.JoinAsync("N"), TaoTransferV2Failure.Taken, "N: the code was already used");
            broker.Refuse = ("transfer_not_found", HttpStatusCode.NotFound);
            await Refused(() => receive.PayloadAsync(), TaoTransferV2Failure.Expired, "N: an unknown rendezvous reads as expired");
        }
        {
            var (broker, _, _, offerSession, receive) = Pair(payloadLink);
            var run = offerSession.RunAsync();
            await receive.JoinAsync("N");
            await Until(() => offerSession.Phase is TaoTransferOfferPhase.Asking);
            await offerSession.CancelAsync();
            await run;
            Check(offerSession.Phase is TaoTransferOfferPhase.Ended { Failure: null } && broker.Cancelled, "Cancel on A cancels the rendezvous");
        }

        // What N opens: garbage, and a payload naming another server.
        {
            var (broker, _, _, _, receive) = Pair(payloadLink);
            await receive.JoinAsync("N");
            broker.Sealed = Convert.ToBase64String(RandomNumberGenerator.GetBytes(64)).TrimEnd('=').Replace('+', '-').Replace('/', '_');
            await Refused(() => receive.PayloadAsync(), TaoTransferV2Failure.NotOpened, "a payload that does not open");
        }
        {
            var elsewhere = TaoCore.TransferLink(identity, "tv2-old", "Old PC", "https://other.example.org");
            var (broker, _, _, offerSession, receive) = Pair(elsewhere);
            var run = offerSession.RunAsync();
            await receive.JoinAsync("N");
            await Until(() => offerSession.Phase is TaoTransferOfferPhase.Asking);
            await offerSession.AddAsync();
            await Refused(() => receive.PayloadAsync(), TaoTransferV2Failure.NotOpened, "a payload for another server than the link's");
            await run;
        }

        // The signed routes over HTTP: paths, bodies, and a 410 that is the rendezvous's.
        var handler = new RouteHandler();
        using (var server = new TaoServerClient(Server, identity, "tv2-a", handler))
        {
            var deleted = 0;
            server.AccountDeleted += _ => deleted++;
            var opened = await server.OpenTransferAsync();
            Check(opened == new TaoTransferOpened("t-1", 1_795_000_600_000) && handler.Seen[^1] == "POST /v1/transfers {}", "POST /v1/transfers opens one");
            var status = await server.GetTransferAsync("t-1");
            Check(status == new TaoTransferStatus("joined", "MacBook", "pk", "pr"), "GET /v1/transfers/{t} reads the joiner");
            await server.PutTransferPayloadAsync("t-1", "abc");
            Check(handler.Seen[^1] == "PUT /v1/transfers/t-1/payload {\"sealed\":\"abc\"}", "PUT …/payload carries the sealed payload");
            await server.CancelTransferAsync("t-1");
            Check(handler.Seen[^1].StartsWith("DELETE /v1/transfers/t-1", StringComparison.Ordinal), "DELETE cancels");
            handler.Gone = true;
            try { await server.GetTransferAsync("t-1"); throw new InvalidOperationException("A 410 was taken."); }
            catch (HttpRequestException error) { Check(TaoTransferV2Failures.Of(error) == TaoTransferV2Failure.Expired, "410 transfer_expired is the rendezvous's"); }
            Check(deleted == 0, "a rendezvous's 410 never says the account was deleted");
            Check(handler.Seen.All(line => !line.Contains("transfer-account", StringComparison.Ordinal)), "nothing in the clear leaves through the routes");
        }
        using (var join = new TaoTransferJoinClient(Server, handler))
        {
            handler.Gone = false;
            await join.JoinTransferAsync("t-1", "{\"public_key\":\"k\"}");
            Check(handler.Seen[^1] == "POST /v1/transfers/t-1/join {\"public_key\":\"k\"}" && handler.Signed[^1] == false, "the join is unsigned");
            Check(await join.FetchTransferPayloadAsync("t-1", "tok+/") == "sealed-bytes" && handler.Seen[^1] == "GET /v1/transfers/t-1/payload?token=tok%2B%2F "
                && handler.Signed[^1] == false, "the fetch is unsigned and carries its token in the query");
        }
        Expect(() => new TaoTransferJoinClient("http://chat.example.org"), "a link's server without HTTPS is refused");
        Console.WriteLine("Transfer v2 (3.6): links, labels and codes, a delivered account, somebody else's join, the ten minutes, cancels, a taken code, payloads that do not open or name another server, and the routes passed.");
    }

    /// <summary>One account moved between two Windows clients through a real broker, with a wrong fetch token refused.</summary>
    internal static async Task RunBrokerAsync()
    {
        var url = Environment.GetEnvironmentVariable("TAO_GROUP_E2E_URL");
        if (string.IsNullOrEmpty(url))
        {
            Console.WriteLine("Transfer v2 against a real broker: skipped (TAO_GROUP_E2E_URL is not set).");
            return;
        }
        using var old = TaoDeviceKeys.Equip(TaoCore.Generate());
        var own = TaoCore.ReadPublicIdentity(old);
        using var server = new TaoServerClient(url, old, "tv2-old");
        Check((await server.GetServerInfoAsync()).Capabilities.Contains(TaoTransferV2.Capability), "the broker lists transfer-v2");
        await server.RegisterAccountAsync("Transfer V2", Environment.GetEnvironmentVariable("TAO_GROUP_E2E_INVITE"));
        await server.RegisterDeviceAsync("Old PC");
        var serverUrl = TaoServerAddress.Normalize(url) ?? url;

        var opened = await server.OpenTransferAsync();
        var offer = TaoCore.TransferOfferNew();
        var session = new TaoTransferOfferSession(opened, offer, serverUrl, server,
            () => Task.FromResult(TaoCore.TransferLink(old, "tv2-old", "Old PC", serverUrl, DateTimeOffset.UtcNow, "")), TimeSpan.FromMilliseconds(200));
        var join = TaoCore.TransferJoinNew(session.Link);
        Check(TaoServerAddress.Same(join.Server, serverUrl) && join.TransferId == opened.TransferId, "the link names the broker and the rendezvous");
        using var joinClient = new TaoTransferJoinClient(join.Server);
        var receive = new TaoTransferReceiveSession(join, joinClient, TimeSpan.FromMilliseconds(200));
        var run = session.RunAsync();
        var code = await receive.JoinAsync("New PC");
        await Until(() => session.Phase is TaoTransferOfferPhase.Asking, TimeSpan.FromSeconds(20));
        Check(((TaoTransferOfferPhase.Asking)session.Phase).Code == code, "both clients show the same code");
        try
        {
            await joinClient.FetchTransferPayloadAsync(join.TransferId, "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA");
            throw new InvalidOperationException("Transfer v2 failed: a wrong fetch token was answered.");
        }
        catch (HttpRequestException error)
        {
            Check(error.StatusCode == HttpStatusCode.Forbidden && TaoTransferV2Failures.Of(error) == TaoTransferV2Failure.NotOpened, "a wrong fetch token: 403 transfer_token_invalid");
        }
        await session.AddAsync();
        var payload = await receive.PayloadAsync();
        await run;
        Check(session.Phase is TaoTransferOfferPhase.Delivered { Label: "New PC" }, "the old client sees it delivered");
        using var moved = TaoDeviceKeys.Equip(TaoCore.ImportTransfer(payload));
        Check(TaoCore.ReadPublicIdentity(moved).AccountId == own.AccountId, "the new client opens the account");
        using (var newServer = new TaoServerClient(TaoServerAddress.Normalize(TaoCore.ReadTransferInfo(payload).ServerUrl) ?? url, moved, "tv2-new"))
        {
            await newServer.GetServerInfoAsync();
            await newServer.RegisterDeviceAsync("New PC");
            await newServer.GetRosterAsync();
        }
        await Refused(() => receive.PayloadAsync(), TaoTransferV2Failure.NotOpened, "after delivery the payload is gone (410 transfer_delivered)");

        // A rendezvous A cancels: N's join is refused as cancelled.
        var second = await server.OpenTransferAsync();
        var secondOffer = new TaoTransferOfferSession(second, TaoCore.TransferOfferNew(), serverUrl, server, () => Task.FromResult(""));
        await secondOffer.CancelAsync();
        var late = new TaoTransferReceiveSession(TaoCore.TransferJoinNew(secondOffer.Link), joinClient);
        await Refused(() => late.JoinAsync("Late PC"), TaoTransferV2Failure.Cancelled, "a cancelled rendezvous refuses the join");
        Console.WriteLine("Transfer v2 against a real broker: the offer, the join and the same code, a wrong fetch token, the sealed payload, the new device, delivery and a cancelled rendezvous passed.");
    }

    private static (MemoryRendezvous Broker, TaoCore.TransferOffer Offer, TaoCore.TransferJoin Join, TaoTransferOfferSession Offering, TaoTransferReceiveSession Receiving)
        Pair(string payloadLink)
    {
        var broker = new MemoryRendezvous();
        var offer = TaoCore.TransferOfferNew();
        var offering = new TaoTransferOfferSession(new TaoTransferOpened(broker.Id, long.MaxValue), offer, Server, broker,
            () => Task.FromResult(payloadLink), Fast);
        var join = TaoCore.TransferJoinNew(offering.Link);
        return (broker, offer, join, offering, new TaoTransferReceiveSession(join, broker, Fast));
    }

    /** The rendezvous as the broker keeps it, in memory; Refuse answers every route with that error. */
    private sealed class MemoryRendezvous : ITaoTransferOfferApi, ITaoTransferJoinApi
    {
        internal string Id { get; } = "t" + Guid.NewGuid().ToString("N")[..10];
        internal JsonObject? Joiner;
        internal string? TokenHash;
        internal string? Sealed;
        internal bool Delivered;
        internal bool Cancelled;
        internal (string Code, HttpStatusCode Status)? Refuse;

        private void Check()
        {
            if (Refuse is { } refusal)
            {
                var failure = new HttpRequestException(refusal.Code, null, refusal.Status);
                failure.Data["tao-error"] = refusal.Code;
                throw failure;
            }
        }

        public Task<TaoTransferStatus> GetTransferAsync(string transferId, CancellationToken cancellationToken = default)
        {
            Check();
            var state = Cancelled ? "cancelled" : Delivered ? "delivered" : Sealed is not null ? "sealed" : Joiner is not null ? "joined" : "waiting";
            return Task.FromResult(new TaoTransferStatus(state, Joiner?["label"]?.GetValue<string>(),
                Delivered ? null : Joiner?["public_key"]?.GetValue<string>(), Delivered ? null : Joiner?["proof"]?.GetValue<string>()));
        }

        public Task PutTransferPayloadAsync(string transferId, string @sealed, CancellationToken cancellationToken = default)
        {
            Check();
            Sealed = @sealed;
            return Task.CompletedTask;
        }

        public Task CancelTransferAsync(string transferId, CancellationToken cancellationToken = default)
        {
            Cancelled = true;
            return Task.CompletedTask;
        }

        public Task JoinTransferAsync(string transferId, string bodyJson, CancellationToken cancellationToken = default)
        {
            Check();
            Joiner = JsonNode.Parse(bodyJson)!.AsObject();
            TokenHash = Joiner["fetch_token_hash"]!.GetValue<string>();
            return Task.CompletedTask;
        }

        public Task<string?> FetchTransferPayloadAsync(string transferId, string fetchToken, CancellationToken cancellationToken = default)
        {
            Check();
            if (Delivered) Refuse = ("transfer_delivered", HttpStatusCode.Gone);
            Check();
            if (Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(fetchToken))).ToLowerInvariant() != TokenHash)
                Refuse = ("transfer_token_invalid", HttpStatusCode.Forbidden);
            Check();
            if (Sealed is null) return Task.FromResult<string?>(null);
            Delivered = true;
            var answer = Sealed;
            Sealed = null;
            return Task.FromResult<string?>(answer);
        }
    }

    private sealed class RouteHandler : HttpMessageHandler
    {
        internal readonly List<string> Seen = [];
        internal readonly List<bool> Signed = [];
        internal bool Gone;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var body = request.Content is null ? "" : await request.Content.ReadAsStringAsync(cancellationToken);
            Seen.Add($"{request.Method} {request.RequestUri!.PathAndQuery} {body}");
            Signed.Add(request.Headers.Contains("x-tao-signature"));
            if (Gone) return Json(HttpStatusCode.Gone, "{\"error\":\"transfer_expired\"}");
            var path = request.RequestUri.AbsolutePath;
            return (request.Method.Method, path) switch
            {
                ("POST", "/v1/transfers") => Json(HttpStatusCode.OK, "{\"transfer_id\":\"t-1\",\"expires_at\":1795000600000}"),
                ("GET", "/v1/transfers/t-1") => Json(HttpStatusCode.OK,
                    "{\"transfer_id\":\"t-1\",\"state\":\"joined\",\"joiner\":{\"public_key\":\"pk\",\"label\":\"MacBook\",\"proof\":\"pr\",\"joined_at\":1}}"),
                ("GET", "/v1/transfers/t-1/payload") => Json(HttpStatusCode.OK, "{\"state\":\"sealed\",\"sealed\":\"sealed-bytes\"}"),
                ("PUT", _) => Json(HttpStatusCode.OK, "{\"state\":\"sealed\"}"),
                ("DELETE", _) => Json(HttpStatusCode.OK, "{\"state\":\"cancelled\"}"),
                _ => Json(HttpStatusCode.OK, "{\"transfer_id\":\"t-1\",\"expires_at\":1}"),
            };
        }

        private static HttpResponseMessage Json(HttpStatusCode status, string json) =>
            new(status) { Content = new StringContent(json, Encoding.UTF8, "application/json") };
    }

    private static async Task Until(Func<bool> condition, TimeSpan? limit = null)
    {
        var until = DateTime.UtcNow + (limit ?? TimeSpan.FromSeconds(5));
        while (!condition())
        {
            if (DateTime.UtcNow > until) throw new InvalidOperationException("Transfer v2 failed: timed out waiting.");
            await Task.Delay(10);
        }
    }

    private static async Task Refused(Func<Task> action, TaoTransferV2Failure expected, string what)
    {
        try { await action(); }
        catch (TaoTransferV2Exception error) when (error.Failure == expected) { return; }
        catch (Exception error) { throw new InvalidOperationException($"Transfer v2 failed: {what} ({error.GetType().Name}: {error.Message})."); }
        throw new InvalidOperationException($"Transfer v2 failed: {what} (no refusal).");
    }

    private static void Expect(Action action, string what)
    {
        try { action(); }
        catch (Exception error) when (error is InvalidOperationException or ArgumentException or TaoTransferV2Exception) { return; }
        throw new InvalidOperationException($"Transfer v2 failed: {what} (accepted).");
    }

    private static void Check(bool condition, string what)
    {
        if (!condition) throw new InvalidOperationException($"Transfer v2 failed: {what}.");
    }
}
