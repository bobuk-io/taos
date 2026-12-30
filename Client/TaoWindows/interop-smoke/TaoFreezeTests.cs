using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/**
 * docs/client.md "Frozen accounts" on Windows: the live frame and the 403 that name who is frozen, the freeze check, the
 * flag kept with the account, the roster's marks, a refused message out of the outbox for good, We sealing no copy for a
 * frozen member, and the words in three languages.
 */
internal static class TaoFreezeTests
{
    private const string Peer = "PeerAccount0123456789abcdefghijklmnopqrstuvw";

    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        Check(TaoLiveConnection.IsAccountFrozen("{\"type\":\"account_frozen\"}"u8), "The live frame says this account is frozen");
        Check(!TaoLiveConnection.IsAccountFrozen("{\"type\":\"wipe\"}"u8) && !TaoLiveConnection.IsAccountFrozen("account_frozen"u8)
            && TaoLiveConnection.WipeOrderedBy("{\"type\":\"account_frozen\"}"u8) is null, "Other frames are not a freeze, and a freeze is no wipe");
        await LiveFrameAsync(identity);

        Check(TaoFreeze.FrozenContact(own.AccountId, own.AccountId) is null && TaoFreeze.FrozenContact("", own.AccountId) is null
            && TaoFreeze.FrozenContact(Peer, own.AccountId) == Peer, "This account's id is the notice, another the contact it reached");

        var frozen = new List<string>();
        var wiped = new List<string>();
        using (var server = new TaoServerClient("https://freeze.invalid", identity, "this-device", new Handler(own)))
        {
            server.AccountFrozen += frozen.Add;
            server.DeviceWiped += signal => wiped.Add(signal.By);
            try { await server.GetInboxAsync(); throw new Exception("A frozen account read its inbox"); }
            catch (HttpRequestException error)
            {
                Check(TaoBrokerError.Of(error) == TaoFreeze.ErrorCode && TaoBrokerError.FrozenAccountOf(error) == own.AccountId, "The 403 reaches the caller with its account");
            }
            try { await server.SendEnvelopeAsync("{}"); throw new Exception("A send to a frozen contact went through"); }
            catch (HttpRequestException error) { Check(TaoBrokerError.FrozenAccountOf(error) == Peer, "A send names the frozen contact"); }
            Check(frozen.SequenceEqual([own.AccountId, Peer]) && wiped.Count == 0, "Each 403 account_frozen is told, with its account, and is no wipe");
            var state = await server.GetFreezeStateAsync();
            Check(state.Frozen && state.FrozenAt == 1_793_280_000_000, "GET /v1/accounts/me/freeze");
            var roster = await server.GetRosterAsync();
            Check(TaoFreeze.FromRoster(roster.Contacts).SetEquals([Peer]), "The roster marks the frozen contact and nobody else");
            Check((await server.GetAccountAsync(Peer)).Frozen == true, "GET /v1/accounts/{id} carries frozen");
        }
        Check(TaoBrokerError.FrozenAccountOf(new InvalidOperationException()) is null, "Another failure names nobody");

        var settings = new TaoSettingValues(new Dictionary<string, object>());
        Check(TaoFreeze.ReadFlag(settings, own.AccountId) is null, "No flag at first");
        TaoFreeze.WriteFlag(settings, own.AccountId, null);
        Check(TaoFreeze.ReadFlag(settings, own.AccountId) == 0, "A freeze whose date is not known yet");
        TaoFreeze.WriteFlag(settings, own.AccountId, 1_793_280_000_000);
        Check(TaoFreeze.ReadFlag(settings, own.AccountId) == 1_793_280_000_000 && TaoFreeze.ReadFlag(settings, Peer) is null, "The flag is kept with its account");
        TaoFreeze.ClearFlag(settings, own.AccountId);
        Check(TaoFreeze.ReadFlag(settings, own.AccountId) is null, "frozen: false clears it");
        Check(TaoFreeze.Since(1_793_280_000_000) is { Length: > 0 } && TaoFreeze.Since(null) is null && TaoFreeze.Since(0) is null, "frozen_since's date");

        var members = new List<TaoWeMember> { new("a", "A", "s", "e"), new(Peer, "Peer", "s", "e", Frozen: true) };
        Check(TaoWe.SealedFor(members).Select(member => member.AccountId).SequenceEqual(["a"]), "A frozen We member gets no copy");
        Check(!TaoWe.MembershipChanged(new([], [new(Peer, TaoFreeze.ErrorCode)], [])) && TaoWe.MembershipChanged(new([], [new(Peer, "not_member")], []))
            && TaoWe.MembershipChanged(new([], [], ["x"])), "A frozen member's refusal does not move the list");

        foreach (var id in new[] { "frozen_title", "frozen_body", "frozen_since", "frozen_check", "frozen_still", "frozen_contact_badge", "frozen_contact_info", "frozen_composer", "frozen_peer" })
            Check(TaoText.In("en", id, "x") != TaoText.In("ru", id, "x") && TaoText.In("ru", id, "x") != "" && TaoText.In("uk", id, "x") != "", $"{id} in three languages");
        Check(TaoText.In("uk", "frozen_since", "3 лист.") == "Вимкнено 3 лист.", "frozen_since takes its date");

        await StoreAsync();
        Console.WriteLine("Frozen accounts: the live frame, the 403 with its account, the freeze check, the flag, the roster's marks, We and a refused message out of the outbox passed.");
    }

    private static async Task StoreAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), "tao-freeze-" + Guid.NewGuid().ToString("N") + ".db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            await store.ReplaceRosterAsync([new TaoContact(Peer, "Peer", "enc", "sign", "person")], []);
            await store.SaveOutgoingAsync("refused", Peer, "hello?", 1000, "{\"envelope\":true}");
            Check((await store.GetPendingMessagesAsync()).Single().MessageId == "refused", "The message waits in the outbox");
            await store.MarkMessageFrozenAsync("refused");
            Check((await store.GetPendingMessagesAsync()).Count == 0, "403 account_frozen for the contact takes it out of the outbox: never retried");
            Check((await store.GetMessagesAsync(Peer)).Single().Status == TaoFreeze.MessageStatus, "It stays in the chat as not sent");
        }
        finally { SqliteConnection.ClearAllPools(); File.Delete(path); }
    }

    private static async Task LiveFrameAsync(TaoIdentityHandle identity)
    {
        using var reservation = new TcpListener(IPAddress.Loopback, 0); reservation.Start();
        var port = ((IPEndPoint)reservation.LocalEndpoint).Port; reservation.Stop();
        using var listener = new HttpListener(); listener.Prefixes.Add($"http://127.0.0.1:{port}/"); listener.Start();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        var read = new TaskCompletionSource();
        var peer = Task.Run(async () =>
        {
            var request = await listener.GetContextAsync().WaitAsync(timeout.Token);
            using var socket = (await request.AcceptWebSocketAsync(null)).WebSocket;
            await socket.SendAsync("{\"type\":\"message\"}"u8.ToArray().AsMemory(), WebSocketMessageType.Text, true, timeout.Token);
            await socket.SendAsync("{\"type\":\"account_frozen\"}"u8.ToArray().AsMemory(), WebSocketMessageType.Text, true, timeout.Token);
            await read.Task.WaitAsync(timeout.Token);
            try { await socket.CloseOutputAsync(WebSocketCloseStatus.PolicyViolation, "frozen", timeout.Token); } catch (WebSocketException) { }
        });
        using var server = new TaoServerClient($"http://127.0.0.1:{port}", identity, "test-device");
        using var client = await server.OpenLiveSocketAsync(timeout.Token);
        var signals = 0;
        var frozen = false;
        try { await TaoLiveConnection.ReceiveSignalsAsync(client, () => signals++, timeout.Token, accountFrozen: () => frozen = true); }
        finally { read.TrySetResult(); }
        await peer;
        Check(signals == 1 && frozen, "The frozen frame shows the notice and is not an inbox wake-up");
    }

    private sealed class Handler(PublicIdentity own) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath;
            Check(request.Headers.Contains("x-tao-signature"), "Every route here is signed");
            (HttpStatusCode, string) answer = path switch
            {
                "/v1/inbox/this-device" => (HttpStatusCode.Forbidden, $"{{\"error\":\"account_frozen\",\"account_id\":\"{own.AccountId}\"}}"),
                "/v1/messages" => (HttpStatusCode.Forbidden, $"{{\"error\":\"account_frozen\",\"account_id\":\"{Peer}\"}}"),
                "/v1/accounts/me/freeze" => (HttpStatusCode.OK, $"{{\"account_id\":\"{own.AccountId}\",\"frozen\":true,\"frozen_at\":1793280000000}}"),
                "/v1/roster" => (HttpStatusCode.OK, $$"""
                    {"contacts":[{"account_id":"{{Peer}}","display_name":"Peer","signing_public_key":"s","encryption_public_key":"e","kind":"person","frozen":true},
                      {"account_id":"other","display_name":"Other","signing_public_key":"s","encryption_public_key":"e","kind":"person"}],"removed":[]}
                    """),
                _ when path == $"/v1/accounts/{Peer}" => (HttpStatusCode.OK, $$"""
                    {"account_id":"{{Peer}}","display_name":"Peer","avatar":null,"signing_public_key":"s","encryption_public_key":"e","frozen":true}
                    """),
                _ => (HttpStatusCode.NotFound, "{\"error\":\"unexpected " + path + "\"}"),
            };
            return Task.FromResult(new HttpResponseMessage(answer.Item1) { Content = new StringContent(answer.Item2, Encoding.UTF8, "application/json") });
        }
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
