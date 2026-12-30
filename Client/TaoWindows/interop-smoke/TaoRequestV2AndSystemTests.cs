using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/// <summary>
/// docs/protocol.md "Request canon v2", "The device's clock", "Server stats" and "System messages":
/// shared request_v2 vectors through tao-core, TaoServerClient clock_skew/request_v2_required handling,
/// signed stats, system-messages feed/words/clock-line, and sealed local store persistence.
/// </summary>
internal static class TaoRequestV2AndSystemTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        try
        {
            RunRequestV2Vectors();
            RunClockAndSystemMessages();
            await RunTransportAsync();
            await RunStorePersistenceAsync();
            Console.WriteLine("Request canon v2 vectors, device clock offset, signed stats, and system messages passed.");
        }
        finally
        {
            TaoClock.Load(0);
        }
    }

    private static void RunRequestV2Vectors()
    {
        using var stream = typeof(TaoRequestV2AndSystemTests).Assembly.GetManifestResourceStream("envelope_vectors.json")
            ?? throw new InvalidOperationException("envelope_vectors.json is not embedded.");
        using var document = JsonDocument.Parse(stream);
        var v2 = document.RootElement.GetProperty("request_v2");
        var device = v2.GetProperty("device_id").GetString()!;

        static string Seed(int start) =>
            TaoCore.EncodeBase64Url(Enumerable.Range(0, 32).Select(i => (byte)((start + i) % 256)).ToArray());

        using var alice = TaoCore.ImportRaw(JsonSerializer.Serialize(new
        {
            version = "v1",
            signing_private_key = Seed(1),
            encryption_private_key = Seed(101),
        }));
        var alicePublic = TaoCore.ReadPublicIdentity(alice);
        Check(alicePublic.AccountId == v2.GetProperty("account_id").GetString(), "Alice's account id matches request_v2 vectors");

        var valid = v2.GetProperty("valid").EnumerateArray().ToList();
        Check(valid.Count == 5, "Expected 5 valid request_v2 vectors");
        foreach (var item in valid)
        {
            var name = item.GetProperty("name").GetString()!;
            var method = item.GetProperty("method").GetString()!;
            var path = item.GetProperty("path").GetString()!;
            var query = item.GetProperty("query").GetString()!;
            var body = Encoding.UTF8.GetBytes(item.GetProperty("body").GetString()!);
            var timestamp = item.GetProperty("timestamp").GetInt64();
            var nonce = item.GetProperty("nonce").GetString()!;
            var expected = item.GetProperty("signature").GetString()!;

            var signed = TaoCore.SignRequestV2(alice, method, path, query, timestamp, nonce, body, device);
            Check(signed.Signature == expected, $"request_v2 valid vector '{name}' signature mismatch");
        }

        var invalid = v2.GetProperty("invalid").EnumerateArray().ToList();
        Check(invalid.Count == 4, "Expected 4 invalid request_v2 vectors");
        foreach (var item in invalid)
        {
            var name = item.GetProperty("name").GetString()!;
            var method = item.GetProperty("method").GetString()!;
            var path = item.GetProperty("path").GetString()!;
            var query = item.GetProperty("query").GetString()!;
            var body = Encoding.UTF8.GetBytes(item.GetProperty("body").GetString()!);
            var timestamp = item.GetProperty("timestamp").GetInt64();
            var nonce = item.GetProperty("nonce").GetString()!;
            var badSignature = item.GetProperty("signature").GetString()!;
            var version = item.TryGetProperty("signature_version", out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : "v1";

            var arrived = version == "v2"
                ? TaoCore.SignRequestV2(alice, method, path, query, timestamp, nonce, body, device)
                : TaoCore.SignRequest(alice, method, path, timestamp, nonce, body, device);
            Check(arrived.Signature != badSignature, $"request_v2 tampered vector '{name}' matched genuine signature");
        }

        // Envelopes and transfer links respect the corrected clock.
        var explicitEnvelope = TaoCore.CreateMessageEnvelopeJson(alice, device, alicePublic.AccountId, alicePublic.EncryptionPublicKey, "hello", sentAtMs: 1_790_000_000_000);
        using (var parsed = JsonDocument.Parse(explicitEnvelope))
            Check(parsed.RootElement.GetProperty("sent_at").GetInt64() == 1_790_000_000_000, "Explicit sent_at is preserved in envelope");

        TaoClock.Load(3_600);
        var offsetEnvelope = TaoCore.CreateMessageEnvelopeJson(alice, device, alicePublic.AccountId, alicePublic.EncryptionPublicKey, "shifted");
        using (var parsed = JsonDocument.Parse(offsetEnvelope))
        {
            var expectedMs = TaoClock.NowMillis();
            Check(Math.Abs(parsed.RootElement.GetProperty("sent_at").GetInt64() - expectedMs) < 5_000, "Envelope uses TaoClock offset");
        }
        TaoClock.Load(0);
    }

    private static void RunClockAndSystemMessages()
    {
        Check(TaoClock.ComputeOffset(1_000_029, 1_000_000) == 0, "Under +30s offset is 0");
        Check(TaoClock.ComputeOffset(999_971, 1_000_000) == 0, "Under -30s offset is 0");
        Check(TaoClock.ComputeOffset(1_000_030, 1_000_000) == 30, "+30s offset is kept");
        Check(TaoClock.ComputeOffset(996_400, 1_000_000) == -3_600, "-3600s offset is kept");

        var nowSec = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        long? persisted = null;
        Check(TaoClock.Adopt(nowSec + 900, nowSec, value => persisted = value) == 900, "Adopt applies offset");
        Check(TaoClock.OffsetSeconds == 900 && persisted == 900, "Adopt persists offset");
        Check(TaoClock.Adopt(nowSec + 10, nowSec, value => persisted = value) == 0, "Small offset resets to 0");
        Check(TaoClock.OffsetSeconds == 0 && persisted == 0, "Reset offset persists 0");

        var page = TaoSystemPage.FromJson("""
        {"messages":[
            {"id":41,"code":"device.added","severity":"security","params":{"device_id":"win-2","label":"Work PC"},
             "text":"A new device was connected to your account: Work PC.","created_at_ms":1795000000000},
            {"id":42,"code":"admin_token.failures","severity":"security","params":{"count":12},"text":"...","created_at_ms":1795000000100},
            {"id":43,"code":"announcement","severity":"info","params":{},"text":"Maintenance at 22:00","created_at_ms":1795000000200},
            {"code":"broken"}
        ],"has_more":true,"read_up_to_id":40}
        """);
        Check(page.Messages.Select(m => m.Id).SequenceEqual([41L, 42L, 43L]), "System page parses valid entries and drops broken ones");
        Check(page.HasMore && page.ReadUpToId == 40, "System page reads has_more and read_up_to_id");
        Check(page.Messages[0].Security && !page.Messages[2].Security, "System message severity flags");
        Check(page.Messages[1].Params["count"] == "12", "Numeric param coerces to string");
        // Broker schema 47: the inviter's account.joined says the newcomer is a contact already; the roster is pulled at once.
        var joined = TaoSystemPage.FromJson("""
        {"messages":[
            {"id":50,"code":"account.joined","severity":"info","params":{"account_id":"acct_new","display_name":"New","contact_added":true},"text":"","created_at_ms":1795000000000},
            {"id":51,"code":"account.joined","severity":"info","params":{"account_id":"acct_old","display_name":"Old"},"text":"","created_at_ms":1795000000001}
        ],"has_more":false,"read_up_to_id":0}
        """);
        Check(TaoSystemMessages.AddsContact(joined.Messages) && !TaoSystemMessages.AddsContact([joined.Messages[1]]) && !TaoSystemMessages.AddsContact(page.Messages),
            "account.joined with contact_added pulls the roster; without it, it does not");

        var local = TaoSystemMessages.ClockLine(600, 1_795_000_000_300);
        Check(local.Local && local.Params["minutes"] == "10", "Clock line is local with minutes");
        var merged = TaoSystemMessages.Merge([page.Messages[2], page.Messages[0], local], [page.Messages[1], page.Messages[2] with { Text = "updated" }]);
        Check(merged.Select(m => m.Id).SequenceEqual([41L, 42L, 43L, null]), "Merge deduplicates and sorts oldest-first");
        Check(merged.First(m => m.Id == 43).Text == "updated", "Merge keeps incoming copy on same id");
        Check(TaoSystemMessages.NewestId(merged) == 43, "NewestId ignores local lines");
        Check(TaoSystemMessages.Unread(merged, 41) == 2 && TaoSystemMessages.Unread(merged, 43) == 0, "Unread counts server messages above readUpToId");

        var many = TaoSystemMessages.Merge([], Enumerable.Range(1, 250).Select(i => new TaoSystemMessage(i, "announcement", "info", new Dictionary<string, string>(), $"m{i}", 1_795_000_000_000 + i)));
        Check(many.Count == TaoSystemMessages.Kept && many[0].Id == 51, "Merge retains newest 200 server messages");

        var t0 = 1_795_000_000_000;
        Check(!TaoSystemMessages.ClockLineDue(299, [], t0) && TaoSystemMessages.ClockLineDue(300, [], t0) && TaoSystemMessages.ClockLineDue(-300, [], t0), "ClockLineDue threshold is 300s");
        var said = new[] { TaoSystemMessages.ClockLine(600, t0) };
        Check(!TaoSystemMessages.ClockLineDue(600, said, t0 + TaoSystemMessages.ClockLineIntervalMs - 1), "ClockLineDue throttles within 24h");
        Check(TaoSystemMessages.ClockLineDue(600, said, t0 + TaoSystemMessages.ClockLineIntervalMs), "ClockLineDue allows after 24h");

        // Localization check (en/ru/uk)
        Check(TaoSystemMessages.Words(page.Messages[0]).Contains("Work PC"), "device.added uses label");
        Check(TaoSystemMessages.Words(page.Messages[0] with { Params = new Dictionary<string, string> { ["device_id"] = "win-2" } }).Contains("win-2"), "device.added falls back to device_id");
        Check(TaoSystemMessages.Words(page.Messages[2]) == "Maintenance at 22:00", "announcement renders verbatim text");
        Check(TaoText.In("ru", "system_feed_subtitle") == "Сервер" && TaoText.In("uk", "system_feed_subtitle") == "Сервер", "ru/uk system_feed_subtitle exist");
        Check(TaoText.In("ru", "system_clock_skew", "10").Contains("10") && TaoText.In("uk", "system_clock_skew", "10").Contains("10"), "ru/uk system_clock_skew format");
    }

    private static async Task RunTransportAsync()
    {
        static string Seed(int start) =>
            TaoCore.EncodeBase64Url(Enumerable.Range(0, 32).Select(i => (byte)((start + i) % 256)).ToArray());
        using var alice = TaoCore.ImportRaw(JsonSerializer.Serialize(new
        {
            version = "v1",
            signing_private_key = Seed(1),
            encryption_private_key = Seed(101),
        }));

        // 1. clock_skew retries once with corrected clock & new nonce
        TaoClock.Load(0);
        var serverTime = DateTimeOffset.UtcNow.ToUnixTimeSeconds() + 3_600;
        using (var handler = new ScriptedHandler([
            (HttpStatusCode.BadRequest, JsonSerializer.Serialize(new { error = "clock_skew", server_time = serverTime })),
            (HttpStatusCode.OK, """{"devices":[]}"""),
        ]))
        using (var client = new TaoServerClient("https://skew-once.invalid", alice, "win-test", handler))
        {
            _ = await client.GetDevicesJsonAsync();
            Check(handler.Requests.Count == 2, "clock_skew retries once");
            Check(handler.Requests[0].Nonce != handler.Requests[1].Nonce, "clock_skew retry uses a fresh nonce");
            Check(Math.Abs(handler.Requests[1].Timestamp - serverTime) < 5, "clock_skew retry signs with server clock");
            Check(Math.Abs(TaoClock.OffsetSeconds - 3_600) < 5, "TaoClock adopts offset from clock_skew");
        }

        // 2. second clock_skew fails without looping
        TaoClock.Load(0);
        var skewBody = JsonSerializer.Serialize(new { error = "clock_skew", server_time = DateTimeOffset.UtcNow.ToUnixTimeSeconds() - 7_200 });
        using (var handler = new ScriptedHandler([
            (HttpStatusCode.BadRequest, skewBody),
            (HttpStatusCode.BadRequest, skewBody),
            (HttpStatusCode.OK, "{}"),
        ]))
        using (var client = new TaoServerClient("https://skew-twice.invalid", alice, "win-test", handler))
        {
            var threw = false;
            try { _ = await client.GetDevicesJsonAsync(); }
            catch (HttpRequestException ex) { threw = TaoBrokerError.Of(ex) == "clock_skew"; }
            Check(threw && handler.Requests.Count == 2, "Second clock_skew surfaces error without looping");
        }

        // 3. request-v2 capability gating + query signing + fallback when capability removed
        TaoClock.Load(0);
        var now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        string InfoJson(string[] caps) => JsonSerializer.Serialize(new { name = "Test", server_time = now, capabilities = caps });
        using (var handler = new ScriptedHandler([
            (HttpStatusCode.OK, """{"messages":[],"has_more":false,"server_sequences":{}}"""),
            (HttpStatusCode.OK, InfoJson(["request-v2", "signed-stats", "system-messages"])),
            (HttpStatusCode.OK, """{"messages":[],"has_more":false,"server_sequences":{}}"""),
            (HttpStatusCode.OK, InfoJson([])),
            (HttpStatusCode.OK, """{"messages":[],"has_more":false,"server_sequences":{}}"""),
        ]))
        using (var client = new TaoServerClient("https://v2-cap.invalid", alice, "win-test", handler))
        {
            _ = await client.GetHistoryAsync(500);
            _ = await client.GetServerInfoAsync();
            _ = await client.GetHistoryAsync(500);
            _ = await client.GetServerInfoAsync();
            _ = await client.GetHistoryAsync(500);
            Check(handler.Requests[0].SigVersion is null, "Before server-info, signs v1");
            Check(handler.Requests[2].SigVersion == "v2", "After request-v2 capability, signs v2");
            Check(handler.Requests[4].SigVersion is null, "When capability is gone, falls back to v1");
            var req = handler.Requests[2];
            var expected = TaoCore.SignRequestV2(alice, "GET", req.Path, req.Query, req.Timestamp, req.Nonce, [], "win-test");
            Check(req.Signature == expected.Signature && req.Query == "limit=500&before_sequence=500", "v2 signature covers path and raw query");
        }

        // 4. 400 request_v2_required retries once with v2
        TaoClock.Load(0);
        using (var handler = new ScriptedHandler([
            (HttpStatusCode.BadRequest, """{"error":"request_v2_required"}"""),
            (HttpStatusCode.OK, """{"devices":[]}"""),
        ]))
        using (var client = new TaoServerClient("https://v2-req.invalid", alice, "win-test", handler))
        {
            _ = await client.GetDevicesJsonAsync();
            Check(handler.Requests.Count == 2 && handler.Requests[0].SigVersion is null && handler.Requests[1].SigVersion == "v2",
                "request_v2_required upgrades to v2 and retries once");
        }

        // 5. signed stats + system-messages endpoints + inbox system_revision
        TaoClock.Load(0);
        using (var handler = new ScriptedHandler([
            (HttpStatusCode.OK, """{"accounts":3,"messages":12}"""),
            (HttpStatusCode.OK, """{"messages":[{"id":7,"code":"announcement","severity":"info","params":{},"text":"Hi","created_at_ms":1795000000000}],"has_more":false,"read_up_to_id":0}"""),
            (HttpStatusCode.OK, """{"read_up_to_id":7}"""),
            (HttpStatusCode.OK, """{"messages":[],"system_revision":7}"""),
        ]))
        using (var client = new TaoServerClient("https://sys-routes.invalid", alice, "win-test", handler))
        {
            var stats = await client.GetServerStatsJsonAsync();
            Check(stats.Contains("\"accounts\":3") && handler.Requests[0].Path == "/v1/server-info/stats", "GET /v1/server-info/stats");
            var sysPage = await client.GetSystemMessagesAsync(after: 0, limit: 50);
            Check(sysPage.Messages.Single().Id == 7 && handler.Requests[1].Path == "/v1/system-messages" && handler.Requests[1].Query == "after=0&limit=50", "GET /v1/system-messages");
            var readUpTo = await client.MarkSystemMessagesReadAsync(7);
            Check(readUpTo == 7 && handler.Requests[2].Path == "/v1/system-messages/read", "PUT /v1/system-messages/read");
            var inbox = await client.GetInboxAsync();
            Check(inbox.SystemRevision == 7, "Inbox decodes system_revision");
        }
    }

    private static async Task RunStorePersistenceAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), $"tao-sysmsg-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            var m1 = new TaoSystemMessage(10, "device.added", "security", new Dictionary<string, string> { ["label"] = "Surface" }, "Added", 1_795_000_000_000);
            var local = TaoSystemMessages.ClockLine(600, 1_795_000_000_100);
            await store.SaveSystemMessagesAsync([m1, local]);
            await store.SetSystemReadUpToAsync(10);
            await store.SetSystemRevisionAsync(12);

            var reopened = new TaoLocalStore(path);
            var messages = await reopened.GetSystemMessagesAsync();
            var readUpTo = await reopened.GetSystemReadUpToAsync();
            var rev = await reopened.GetSystemRevisionAsync();
            Check(messages.Count == 2 && messages[0].Id == 10 && messages[0].Params["label"] == "Surface" && messages[1].Local,
                "System messages round-trip through sealed we_state");
            Check(readUpTo == 10 && rev == 12, "System read_up_to and revision round-trip");
        }
        finally
        {
            SqliteConnection.ClearAllPools();
            foreach (var suffix in new[] { "", "-shm", "-wal" })
            {
                if (File.Exists(path + suffix)) File.Delete(path + suffix);
            }
        }
    }

    private sealed record CapturedRequest(string Method, string Path, string Query, string Nonce, long Timestamp, string Signature, string? SigVersion);

    private sealed class ScriptedHandler(IReadOnlyList<(HttpStatusCode Status, string Body)> answers) : HttpMessageHandler
    {
        internal List<CapturedRequest> Requests { get; } = [];

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            string? Header(string name) => request.Headers.TryGetValues(name, out var values) ? values.FirstOrDefault() : null;
            var rawQuery = request.RequestUri!.Query.TrimStart('?');
            var ts = long.TryParse(Header("x-tao-timestamp"), out var parsed) ? parsed : 0;
            Requests.Add(new CapturedRequest(
                request.Method.Method,
                request.RequestUri.AbsolutePath,
                rawQuery,
                Header("x-tao-nonce") ?? "",
                ts,
                Header("x-tao-signature") ?? "",
                Header(TaoServerClient.SignatureVersionHeader)));
            var idx = Requests.Count - 1;
            var (status, body) = idx < answers.Count ? answers[idx] : (HttpStatusCode.InternalServerError, "{}");
            return Task.FromResult(new HttpResponseMessage(status)
            {
                Content = new StringContent(body, Encoding.UTF8, "application/json"),
            });
        }
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("RequestV2/System: " + message); }
}
