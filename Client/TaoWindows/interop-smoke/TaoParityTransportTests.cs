using System.Net;
using System.Text.Json;
using TaoWindows;

internal static class TaoParityTransportTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        using var handler = new Handler(own);
        using var server = new TaoServerClient("https://parity.invalid", identity, "test-device", handler);
        var state = await server.GetReadStateAsync();
        Check(state.Revision == 7 && state.Chats.Single().Unread, "Read-state revision and manual marker decode");
        await server.ReportChatReadAsync("we", 42);
        await server.MarkChatUnreadAsync(own.AccountId);
        Check(await server.GetPresenceAsync(own.AccountId), "Signed presence binds its account id");
        var we = await server.GetWeAsync();
        Check(we.Member && we.Members.Single().AccountId == own.AccountId, "We list decode");
        var plan = TaoWe.Prepare(new(TaoWe.Payload("{\"version\":\"v1\",\"kind\":\"tao-silence-message\",\"client_message_id\":\"transport-test\"}"), [], [], true), we.Members, identity, "test-device", own.AccountId);
        Check((await server.SendWeCopiesAsync(plan.Copies)).Accepted.Single().ServerSequence == 8, "We copies are signed on the We route");
        var bytes = new byte[] { 1, 2, 3, 4 };
        var blob = await server.UploadFileAsync("we", bytes, raw: true);
        Check(TaoBlobCrypto.Decrypt(blob, handler.Uploaded!).SequenceEqual(bytes), "We file uses chat_id, even with raw upload advertised");
        Check(await server.RequiresInvitationAsync() && await server.CheckInvitationAsync("0123456789abcdefghij"), "Public invitation discovery");
        await server.RegisterAccountAsync("Parity fixture", "0123456789abcdefghij");
        Check((await server.GetPendingSubscriptionsAsync()).Requests.Single().AccountId == own.AccountId, "Pending contact requests decode");
        Check(await server.RequestSubscriptionAsync(own.AccountId, "fixture"), "A contact bundle's issuer is accepted immediately");
        Check((await server.GetContactBundleAsync("fixture")).Contacts.Single().AccountId == own.AccountId, "Unsigned bundle resolves its signed account keys");
        Check((await server.CreateContactBundleAsync([own.AccountId])).Code == "fixture", "Contact/family QR is created with selected accounts");
        await server.RevokeSubscriptionAsync(own.AccountId);
        await server.RemoveRosterContactAsync(own.AccountId);
        var deletions = 0;
        server.AccountDeleted += _ => deletions++;
        await server.DeleteAccountAsync();
        Check(deletions == 1, "A signed 410 triggers account removal and Delete Account treats it as already deleted");
        Console.WriteLine("Signed read-state reports, We list/fanout/upload and unsigned invitation/registration transport passed.");
    }

    private sealed class Handler(PublicIdentity own) : HttpMessageHandler
    {
        internal byte[]? Uploaded;
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath;
            var body = request.Content is null ? "" : await request.Content.ReadAsStringAsync(cancellationToken);
            if (path != "/v1/server-info" && !path.StartsWith("/v1/invites/") && !path.StartsWith("/v1/contact-bundles/") && path != "/v1/accounts")
                Check(request.Headers.Contains("x-tao-signature"), "Account read/We/file APIs are signed");
            object Bundle() => new { code = "fixture", contacts = new[] { new { account_id = own.AccountId, display_name = "Fixture", signing_public_key = own.SigningPublicKey, encryption_public_key = own.EncryptionPublicKey } }, qr_payload = "taos://contact-bundle/fixture" };
            object result;
            switch (path)
            {
                case var presence when presence == $"/v1/presence/{own.AccountId}": result = new { account_id = own.AccountId, online = true, online_device_ids = new[] { "test-device" } }; break;
                case "/v1/read-state": result = new { revision = 7, chats = new[] { new { peer_account_id = "we", server_sequence = 20, unread = true } } }; break;
                case "/v1/chats/we/read":
                    using (var json = JsonDocument.Parse(body)) Check(json.RootElement.GetProperty("server_sequence").GetInt64() == 42, "Read position wire value");
                    result = new { }; break;
                case "/v1/we": result = new { member = true, members = new[] { new { account_id = own.AccountId, display_name = "Self", signing_public_key = own.SigningPublicKey, encryption_public_key = own.EncryptionPublicKey } } }; break;
                case "/v1/we/messages":
                    using (var json = JsonDocument.Parse(body))
                    {
                        var copy = json.RootElement.GetProperty("copies").EnumerateArray().Single();
                        result = new { accepted = new[] { new { message_id = copy.GetProperty("message_id").GetString(), recipient_account_id = own.AccountId, server_sequence = 8 } }, rejected = Array.Empty<object>(), missing_account_ids = Array.Empty<string>() };
                    }
                    break;
                case "/v1/files":
                    using (var json = JsonDocument.Parse(body))
                    {
                        Check(json.RootElement.EnumerateObject().Count() == 2 && json.RootElement.GetProperty("chat_id").GetString() == "we", "We upload contains no DM recipient, filename or key");
                        Uploaded = TaoBlobCrypto.Decode(json.RootElement.GetProperty("ciphertext").GetString()!);
                    }
                    result = new { file_id = new string('a', 32), sha256 = TaoBlobCrypto.Hash(Uploaded), size_bytes = Uploaded.Length }; break;
                case "/v1/server-info": result = new { registration = "invite" }; break;
                case "/v1/invites/0123456789abcdefghij": result = new { valid = true }; break;
                case "/v1/subscriptions/pending": result = new { requests = new[] { new { requester_account_id = own.AccountId } } }; break;
                case "/v1/subscriptions/request":
                    using (var json = JsonDocument.Parse(body)) Check(json.RootElement.GetProperty("target_account_id").GetString() == own.AccountId && json.RootElement.GetProperty("bundle_code").GetString() == "fixture", "Scanned bundle code accompanies the subscription request");
                    result = new { state = "accepted" }; break;
                case "/v1/subscriptions/revoke":
                    using (var json = JsonDocument.Parse(body)) Check(json.RootElement.GetProperty("other_account_id").GetString() == own.AccountId, "Decline names the other account");
                    result = new { state = "revoked" }; break;
                case "/v1/contact-bundles/fixture": result = Bundle(); break;
                case "/v1/contact-bundles":
                    using (var json = JsonDocument.Parse(body)) Check(json.RootElement.GetProperty("account_ids").EnumerateArray().Single().GetString() == own.AccountId, "Family QR only names selected accounts");
                    result = Bundle(); break;
                case var roster when roster == $"/v1/roster/{own.AccountId}":
                    Check(request.Method == HttpMethod.Delete, "Removing a contact uses the roster tombstone route"); result = new { }; break;
                case "/v1/accounts/me":
                    Check(request.Method == HttpMethod.Delete, "Account deletion is an explicit signed DELETE");
                    return new HttpResponseMessage(HttpStatusCode.Gone) { Content = new StringContent("{}") };
                case "/v1/accounts":
                    using (var json = JsonDocument.Parse(body)) Check(json.RootElement.GetProperty("invite_code").GetString() == "0123456789abcdefghij" && json.RootElement.TryGetProperty("key_bundle_signature", out _), "Invitation accompanies core-signed registration");
                    result = new { }; break;
                default:
                    Check(path == $"/v1/chats/{own.AccountId}/read" && body.Contains("\"unread\":true"), "Only expected account read route is used");
                    result = new { }; break;
            }
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(JsonSerializer.Serialize(result)) };
        }
    }
    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
