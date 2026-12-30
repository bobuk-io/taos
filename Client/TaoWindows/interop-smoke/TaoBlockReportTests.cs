using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/**
 * docs/client.md "Blocking and reporting" on Windows: the report's body with a key and without, which messages the
 * dialog offers, the words a message shows, the shared message_key vector through tao-core's C ABI, the block list and
 * a 403 blocked taking a message out of the outbox for good, and the routes.
 */
internal static class TaoBlockReportTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        MessageKeyVector();
        ReportBody();
        Candidates(own.AccountId);
        await StoreAsync();
        await RoutesAsync(identity, own);
        Console.WriteLine("Block and Report: the report body, the offered messages, the message_key vector, the block list, 403 blocked out of the outbox and the routes passed.");
    }

    /** Bot/tests/envelope_vectors.json, message_key: the key tao-core derives opens that envelope and nothing else. */
    private static void MessageKeyVector()
    {
        using var stream = typeof(TaoBlockReportTests).Assembly.GetManifestResourceStream("envelope_vectors.json")
            ?? throw new InvalidOperationException("The envelope vectors are not embedded.");
        using var vectors = JsonDocument.Parse(stream);
        var vector = vectors.RootElement.GetProperty("message_key");
        var envelope = vector.GetProperty("envelope");
        // Only the encryption key opens an envelope; any signing seed makes the identity.
        using var bob = TaoCore.ImportRaw(JsonSerializer.Serialize(new
        {
            version = "v1",
            signing_private_key = TaoCore.EncodeBase64Url(Enumerable.Range(7, 32).Select(value => (byte)value).ToArray()),
            encryption_private_key = vector.GetProperty("recipient_encryption_private_key").GetString(),
        }));
        var key = TaoCore.MessageKeyForEnvelope(bob, envelope.GetRawText());
        Check(key == vector.GetProperty("message_key").GetString(), "message_key matches the shared vector");
        Check(TaoCore.DecryptText(bob, envelope.GetRawText()) == vector.GetProperty("plaintext").GetString(),
            "The vector's envelope opens to its plaintext");
        using var someoneElse = TaoCore.Generate();
        try { TaoCore.MessageKeyForEnvelope(someoneElse, envelope.GetRawText()); throw new Exception("A key for someone else's envelope"); }
        catch (InvalidOperationException) { }
    }

    private static void ReportBody()
    {
        var image = new TaoMessageAttachmentPayload("image", "card.jpg", "image/jpeg", "bm90IHJlYWxseSBhIGpwZWc");
        var body = TaoReport.Body("spammer", "spam", "  bought nothing  ",
            [new("m1", "Buy cheap watches", [image], "a2V5"), new("m2", new string('x', 5000), [])], reportId: "11111111-1111-4111-8111-111111111111");
        using (var json = JsonDocument.Parse(body))
        {
            var root = json.RootElement;
            Check(root.GetProperty("report_id").GetString() == "11111111-1111-4111-8111-111111111111" && root.GetProperty("reported_account_id").GetString() == "spammer"
                && root.GetProperty("reason").GetString() == "spam" && root.GetProperty("comment").GetString() == "bought nothing", "The report's head");
            Check(!root.TryGetProperty("mini_app_instance_id", out _), "No Mini App unless one is reported");
            var messages = root.GetProperty("messages").EnumerateArray().ToList();
            Check(messages[0].GetProperty("message_key").GetString() == "a2V5" && !messages[1].TryGetProperty("message_key", out _), "A key when there is one, else none");
            var attachment = messages[0].GetProperty("attachments").EnumerateArray().Single();
            Check(attachment.EnumerateObject().Select(property => property.Name).Order().SequenceEqual(["filename", "kind", "mime_type"]), "Attachments carry kind, name and type, never bytes");
            Check(messages[1].GetProperty("text").GetString()!.Length == TaoReport.MaxText && messages[1].GetProperty("attachments").GetArrayLength() == 0, "Text at most 4000");
        }
        using (var json = JsonDocument.Parse(TaoReport.Body("bot", "other", new string('c', 2500), [], miniAppInstanceId: "instance-1")))
        {
            var root = json.RootElement;
            Check(root.GetProperty("comment").GetString()!.Length == TaoReport.MaxComment && root.GetProperty("mini_app_instance_id").GetString() == "instance-1"
                && root.GetProperty("messages").GetArrayLength() == 0, "A Mini App report: the instance, no messages, the comment at most 2000");
            var id = root.GetProperty("report_id").GetString()!;
            Check(Guid.TryParse(id, out _) && id == id.ToLowerInvariant(), "A new lowercase UUID");
        }
        try { TaoReport.Body("x", "rude", null, []); throw new Exception("An unknown reason was sent"); }
        catch (ArgumentOutOfRangeException) { }
        Check(TaoReport.Body("x", "spam", "   ", []).Contains("\"comment\"") == false, "A blank comment is left out");
    }

    private static void Candidates(string own)
    {
        var chat = Enumerable.Range(0, 25).Select(index => new TaoStoredMessage($"in{index}", "peer", "incoming", $"hello {index}", 1_793_000_000_000 + index * 1000, index, "received",
            TransportMessageId: $"t{index}")).ToList();
        chat.Add(new TaoStoredMessage("out", "peer", "outgoing", "mine", 1_793_100_000_000, 99, "sent"));
        var offered = TaoReport.Candidates(chat, "peer", own, _ => null);
        Check(offered.Count == 20 && offered[0].MessageId == "in24" && offered[^1].MessageId == "in5" && offered.All(message => message.Direction == "incoming"),
            "The last 20 the account sent, newest first, never one's own");
        var we = new[]
        {
            new TaoStoredMessage("w1", TaoWe.ChatId, "incoming", "from Bob", 1, 1, "received"),
            new TaoStoredMessage("w2", TaoWe.ChatId, "incoming", "from Carol", 2, 2, "received"),
        };
        var authors = new Dictionary<string, string> { ["w1"] = "bob", ["w2"] = "carol" };
        Check(TaoReport.Candidates(we, "bob", own, id => authors.GetValueOrDefault(id)).Single().MessageId == "w1", "In We, the ones the account wrote");
        Check(TaoReport.ReportedAccount(new TaoStoredMessage("s", own, "incoming", "note", 1, 1, "received"), own, _ => null) is null, "Saved Messages are not reported");
        Check(TaoReport.ReportedAccount(chat[^1], own, _ => null) is null, "One's own message is not reported");

        Check(TaoReport.ShownText(chat[0]) == "hello 0", "A message shows its text");
        Check(TaoReport.ShownText(new TaoStoredMessage("p", "peer", "incoming", "", 1, 1, "received",
            Attachments: [new TaoMessageAttachmentPayload("image", "a.jpg", "image/jpeg", "")])) == TaoText.Get("notif_photo"), "A photo without text: notif_photo");
        Check(TaoReport.ShownText(new TaoStoredMessage("c", "peer", "incoming", "", 1, 1, "received",
            ContactCard: new TaoContactCard("acc", "Anna", "person", "s", "e"))) == TaoText.Get("notif_contact", "Anna"), "A contact card: notif_contact");
    }

    private static async Task StoreAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), "tao-blocks-" + Guid.NewGuid().ToString("N") + ".db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            await store.ReplaceBlocksAsync([("a", 1), ("b", 2)]);
            await store.SetBlockedAsync("c", 3);
            await store.SetBlockedAsync("a", 99); // A second block keeps the first blocked_at.
            await store.SetBlockedAsync("b", null);
            var blocks = await store.GetBlocksAsync();
            Check(blocks.Count == 2 && blocks["a"] == 1 && blocks["c"] == 3, "The kept block list");
            await store.ReplaceBlocksAsync([("z", 9)]);
            Check((await store.GetBlocksAsync()).Keys.SequenceEqual(["z"]), "The broker's list replaces the kept one");

            await store.ReplaceRosterAsync([new TaoContact("blocker", "Blocker", "enc", "sign", "person")], []);
            await store.SaveOutgoingAsync("refused", "blocker", "hello?", 1000, "{\"envelope\":true}");
            Check((await store.GetPendingMessagesAsync()).Single().MessageId == "refused", "The message waits in the outbox");
            await store.MarkMessageBlockedAsync("refused");
            Check((await store.GetPendingMessagesAsync()).Count == 0, "403 blocked takes it out of the outbox: never retried");
            Check((await store.GetMessagesAsync("blocker")).Single().Status == "blocked", "It stays in the chat as not sent");
        }
        finally { SqliteConnection.ClearAllPools(); File.Delete(path); }
    }

    private static async Task RoutesAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        var handler = new Handler(own);
        using var server = new TaoServerClient("https://blocks.invalid", identity, "test-device", handler);
        Check((await server.GetBlocksAsync()).Select(block => block.AccountId).SequenceEqual(["spammer"]), "GET /v1/blocks");
        Check((await server.BlockAsync("spammer")).BlockedAt == 1_793_280_000_000, "PUT /v1/blocks/{id}");
        await server.UnblockAsync("spammer");
        await server.ReportAsync(TaoReport.Body("spammer", "abuse", null, []));
        Check(handler.Reported, "POST /v1/reports carries the body");
        Check((await server.GetEnvelopeAsync("kept"))?.MessageId == "kept", "The envelope while the broker holds it");
        Check(await server.GetEnvelopeAsync("gone") is null, "A message the broker no longer holds goes without a key");
        try { await server.ReportAsync(TaoReport.Body("spammer", "spam", null, [])); throw new Exception("A 21st report went"); }
        catch (HttpRequestException error) { Check((int?)error.StatusCode == 429 && TaoBrokerError.Of(error) == "too many reports", "429 is told apart"); }
    }

    private sealed class Handler(PublicIdentity own) : HttpMessageHandler
    {
        internal bool Reported;
        private int _reports;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Check(request.Headers.Contains("x-tao-signature"), "Block and report routes are signed");
            var path = request.RequestUri!.AbsolutePath;
            var body = request.Content is null ? "" : await request.Content.ReadAsStringAsync(cancellationToken);
            object? envelope(string id) => new { message_id = id, sender_account_id = "s", sender_device_id = "d", recipient_account_id = own.AccountId, sent_at = 1, nonce = "n", ciphertext = "c", envelope_signature = "x" };
            (HttpStatusCode Status, object Body) answer = (request.Method.Method, path) switch
            {
                ("GET", "/v1/blocks") => (HttpStatusCode.OK, new { blocks = new[] { new { account_id = "spammer", blocked_at = 1_793_280_000_000 } } }),
                ("PUT", "/v1/blocks/spammer") => (HttpStatusCode.OK, new { account_id = "spammer", blocked_at = 1_793_280_000_000 }),
                ("DELETE", "/v1/blocks/spammer") => (HttpStatusCode.OK, new { account_id = "spammer", unblocked = true }),
                ("POST", "/v1/reports") when ++_reports > 1 => ((HttpStatusCode)429, new { error = "too many reports" }),
                ("POST", "/v1/reports") => Report(body),
                ("GET", "/v1/history/test-device/around/kept") when request.RequestUri.Query == "?limit=1" =>
                    (HttpStatusCode.OK, new { target_message_id = "kept", messages = new[] { envelope("kept") }, has_more_before = false, has_more_after = false }),
                ("GET", "/v1/history/test-device/around/gone") => (HttpStatusCode.NotFound, new { error = "message not found" }),
                _ => (HttpStatusCode.NotFound, new { error = "unexpected " + path }),
            };
            return new HttpResponseMessage(answer.Status) { Content = new StringContent(JsonSerializer.Serialize(answer.Body), Encoding.UTF8, "application/json") };
        }

        private (HttpStatusCode, object) Report(string body)
        {
            using var json = JsonDocument.Parse(body);
            Reported = json.RootElement.GetProperty("reported_account_id").GetString() == "spammer" && json.RootElement.GetProperty("reason").GetString() == "abuse";
            return (HttpStatusCode.OK, new { report_id = json.RootElement.GetProperty("report_id").GetString(), created_at = 1, messages = Array.Empty<object>() });
        }
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
