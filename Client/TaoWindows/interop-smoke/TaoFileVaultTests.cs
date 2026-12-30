using System.Net;
using System.Text;
using System.Text.Json;
using TaoWindows;

internal static class TaoFileVaultTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        var root = Path.Combine(Path.GetTempPath(), "taos-vault-test-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            var path = Path.Combine(root, "jobs.json");
            var blob = new TaoBlobDescriptor(new string('a', 32), TaoBlobCrypto.Encode(new byte[32]), new string('b', 64), 3);
            var attachment = new TaoMessageAttachmentPayload("file", "private.pdf", "application/pdf", "", Blob: blob);
            var message = new TaoStoredMessage("local", own.AccountId, "outgoing", "NEVER SHARE THIS NOTE", 1792562866670, 1, "sent",
                ClientMessageId: "saved-client", Attachments: [attachment, attachment, new("file", "old.txt", "text/plain", "aW5saW5l")]);
            var journal = new TaoFileVaultJournal(path);
            journal.Enqueue([message], own.AccountId);
            var envelopes = new List<string>();
            var creations = 0;
            string Encrypt(string payload)
            {
                creations++;
                using var parsed = JsonDocument.Parse(payload);
                Require(parsed.RootElement.GetProperty("source_message_id").GetString() == "saved-client", "Saved client id lost");
                Require(parsed.RootElement.GetProperty("saved_at").GetInt64() == 1792562866670, "Saved timestamp must be ms");
                Require(!payload.Contains("NEVER SHARE THIS NOTE") && !payload.Contains("private_key"), "Grant leaked chat/account secret");
                return TaoCore.CreateMessageEnvelopeJson(identity, "device", own.AccountId, own.EncryptionPublicKey, payload, "suppress");
            }
            await journal.FlushAsync(() => Task.FromResult(false), _ => throw new Exception("Off added reader"), Encrypt,
                _ => throw new Exception("Off sent grant"), () => { });
            var fail = true;
            async Task Send(string envelope)
            {
                envelopes.Add(envelope);
                await Task.Yield();
                if (fail) throw new IOException("lost response after accept");
            }
            try { await journal.FlushAsync(() => Task.FromResult(true), _ => Task.FromResult(true), Encrypt, Send, () => { }); }
            catch (IOException) { }
            fail = false;
            journal = new TaoFileVaultJournal(path); // Real process-restart persistence.
            await journal.FlushAsync(() => Task.FromResult(true), _ => Task.FromResult(true), Encrypt, Send, () => { });
            journal.Enqueue([message], own.AccountId);
            await journal.FlushAsync(() => Task.FromResult(true), _ => throw new Exception("Duplicate reader"), Encrypt, Send, () => { });
            Require(journal.SharedCount == 1 && creations == 1 && envelopes.Count == 2 && envelopes[0] == envelopes[1], "Retry/backfill did not reuse the persisted envelope/file dedupe");
            using var envelopeJson = JsonDocument.Parse(envelopes[0]);
            var wire = envelopeJson.RootElement;
            Require(wire.GetProperty("push_behavior").GetString() == "suppress", "Grant must be suppressed");
            Require(TaoFileGrant.IsHidden(TaoCore.DecryptText(identity, wire.GetRawText())), "Grant parser must hide decrypted control");
            Require(TaoFileGrant.IsHidden("{\"kind\":\"tao-silence-file-grant\",\"attachment\":null}"), "Malformed grant rendered");
            using var missing = JsonDocument.Parse("{\"file_vault\":{\"account_id\":\"vault\",\"label\":\"server\"}}");
            Require(TaoFileGrant.Advertised(missing.RootElement) is null, "Setting exposed without capability");
            using var advertised = JsonDocument.Parse("{\"capabilities\":[\"file-vault\"],\"file_vault\":{\"account_id\":\"vault\",\"label\":\"household\"}}");
            Require(TaoFileGrant.Advertised(advertised.RootElement)?.Label == "household", "Configuration not exposed");
            var switched = false;
            var other = new TaoFileVaultJournal(Path.Combine(root, "changed.json")); other.Enqueue([message], own.AccountId);
            try
            {
                await other.FlushAsync(() => Task.FromResult(true), _ => { switched = true; return Task.FromResult(true); },
                    _ => throw new Exception("Encrypted after switch"), _ => throw new Exception("Sent after switch"),
                    () => { if (switched) throw new OperationCanceledException(); });
            }
            catch (OperationCanceledException) { }
            Require(other.SharedCount == 0, "Stale account work completed");
            using var client = new TaoServerClient("https://file-vault.invalid", identity, "device", new Handler());
            Require((await client.GetFileVaultConfigurationAsync())?.AccountId == "vault", "Discovery wire mismatch");
            Require(!await client.GetFileVaultEnabledAsync() && await client.SetFileVaultEnabledAsync(true), "Switch wire mismatch");
            Require(await client.AddFileReaderAsync(blob.FileId, "vault"), "Reader wire mismatch");
        }
        finally { Directory.Delete(root, recursive: true); }
        Console.WriteLine("File vault capability/off/backfill/durable retry/hidden grant/context guard/signed wire tests passed.");
        await TaoFileVaultRegressionTests.RunAsync(identity, own);
    }
    private sealed class Handler : HttpMessageHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            Require(request.Headers.Contains("x-tao-signature"), "Vault request not signed");
            var path = request.RequestUri!.AbsolutePath;
            var body = request.Content is null ? "" : await request.Content.ReadAsStringAsync(token);
            var result = path == "/v1/server-info" ? "{\"capabilities\":[\"file-vault\"],\"file_vault\":{\"account_id\":\"vault\",\"label\":\"server\"}}"
                : path.EndsWith("/readers") ? "{}" : request.Method == HttpMethod.Put ? body : "{\"enabled\":false}";
            if (path.EndsWith("/readers")) Require(body.Contains("\"account_id\":\"vault\""), "Wrong reader body");
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(result, Encoding.UTF8, "application/json") };
        }
    }
    private static void Require(bool condition, string message) { if (!condition) throw new Exception(message); }
}
