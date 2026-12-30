using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/**
 * docs/client.md "The server's address" on Windows: what an address is, server_url in the transfer QR through tao-core,
 * invitations that name their server, the strings table, public_url in server-info and moving the account's local
 * data to a new address's names (database, profile, caches, the file vault sealed anew), with its rollback.
 */
internal static class TaoServerAddressTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        // An https origin, normalized; plain http only on this machine.
        Check(TaoServerAddress.Normalize("HTTPS://Chat.Example.ORG:443/") == "https://chat.example.org", "Scheme and host lowercase, default port and / go");
        Check(TaoServerAddress.Normalize("https://chat.example.org:8443") == "https://chat.example.org:8443", "Another port stays");
        Check(TaoServerAddress.Normalize("http://127.0.0.1:8787") == "http://127.0.0.1:8787", "Loopback http is the development stack");
        Check(TaoServerAddress.Normalize("http://localhost:8787/") == "http://localhost:8787", "localhost http too");
        Check(TaoServerAddress.Normalize("http://[::1]:8787") == "http://[::1]:8787", "[::1] http too");
        foreach (var bad in new[] { "http://chat.example.org", "http://10.0.2.2:8787", "https://chat.example.org/taos", "https://chat.example.org/?q=1",
            "https://user@chat.example.org", "ftp://chat.example.org", "chat.example.org", "", "   " })
            Check(TaoServerAddress.Normalize(bad) is null, "Not a server address: " + bad);
        Check(TaoServerAddress.Same("https://Chat.example.org/", "https://chat.example.org:443"), "Addresses compare normalized");
        Check(!TaoServerAddress.Same("https://a.example.org", "https://b.example.org"), "Different hosts differ");
        Check(TaoServerAddress.Host("https://chat.example.org:8443") == "chat.example.org:8443", "Server: <host> keeps a port");

        // The transfer QR carries its server; tao-core reads it back without the keys.
        var link = TaoCore.TransferLink(identity, "test-device", "Windows", "HTTPS://Chat.Example.ORG/");
        var info = TaoCore.ReadTransferInfo(link);
        Check(info.AccountId == own.AccountId && info.ServerUrl == "https://chat.example.org" && info.DeviceId == "test-device" && info.Label == "Windows",
            "The transfer payload names the account and its normalized server");
        try { TaoCore.TransferLink(identity, "test-device", "Windows", "https://chat.example.org/path"); throw new Exception("A server with a path went into a transfer QR"); }
        catch (InvalidOperationException error) { Check(error.Message == TaoText.Get("transfer_no_server"), "A server that is no origin is refused when the QR is made"); }
        using (var raw = JsonDocument.Parse(TaoCore.ExportRaw(identity)))
        {
            var older = "taos://transfer-account?payload=" + TaoCore.EncodeBase64Url(JsonSerializer.SerializeToUtf8Bytes(new
            {
                version = "v1", kind = "tao-account-transfer", created_at = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
                device_id = "old", label = "Old", account_id = own.AccountId, account = raw.RootElement
            }));
            foreach (var read in new Action[] { () => TaoCore.ReadTransferInfo(older), () => TaoCore.ImportTransfer(older).Dispose() })
            {
                try { read(); throw new Exception("A transfer QR without server_url was taken"); }
                catch (InvalidOperationException error) { Check(TaoAccountTransfer.Describe(error) == TaoText.Get("transfer_no_server"), "An older QR says transfer_no_server: " + error.Message); }
            }
        }

        // An invitation names its server; a bare code or a server in the clear does not do.
        Check(TaoInvitation.Parse("taos://invite?server=https%3A%2F%2FChat.example.org%2F&code=0123456789abcdefghij").Server == "https://chat.example.org", "taos://invite normalizes its server");
        Check(TaoInvitation.Parse("https://chat.example.org/invite/0123456789abcdefghij") == new TaoInvitation("https://chat.example.org", "0123456789abcdefghij"), "The landing page's link");
        Expect(() => TaoInvitation.Parse("0123456789abcdefghij"), TaoText.Get("invite_need_link"), "A bare code needs the link");
        Expect(() => TaoInvitation.Parse("taos://invite?server=http%3A%2F%2Fchat.example.org&code=0123456789abcdefghij"), TaoText.Get("invite_https_only"), "http off this machine");
        Expect(() => TaoInvitation.Parse("http://chat.example.org/invite/0123456789abcdefghij"), TaoText.Get("invite_https_only"), "A cleartext landing page");

        // Every id in English, Russian and Ukrainian, with the same placeholders.
        foreach (var id in TaoText.Ids)
        {
            var words = new[] { "en", "ru", "uk" }.Select(language => TaoText.In(language, id)).ToArray();
            Check(words.All(text => text.Length > 0), "Empty string " + id);
            foreach (var slot in new[] { "{0}", "{1}" })
                Check(words.All(text => text.Contains(slot)) || words.All(text => !text.Contains(slot)), "Placeholders differ in " + id);
        }
        Check(TaoText.In("ru", "server_moved", "chat.example.org") == "Сервер переехал на chat.example.org.", "Russian with its value");

        // public_url in server-info.
        using (var server = new TaoServerClient("https://old.example.org", identity, "test-device", new InfoHandler("https://New.example.org/")))
        {
            var serverInfo = await server.GetServerInfoAsync();
            Check(serverInfo.PublicUrl == "https://New.example.org/" && serverInfo.Capabilities.Contains("device-wipe"), "server-info's public_url and capabilities are read");
            Check(TaoServerAddress.Normalize(serverInfo.PublicUrl) == "https://new.example.org", "public_url is followed normalized");
        }
        using (var server = new TaoServerClient("https://old.example.org", identity, "test-device", new InfoHandler(null)))
            Check((await server.GetServerInfoAsync()).PublicUrl is null, "A broker without public_url is never followed");

        await MoveScopeAsync(own.AccountId, legacy: false);
        await MoveScopeAsync(own.AccountId, legacy: true);
        await MoveScopeRollsBackAsync(own.AccountId);
        Console.WriteLine("Server address: origins, server_url in transfer QRs, invitations, strings, public_url and the scope move passed.");
    }

    private static async Task MoveScopeAsync(string accountId, bool legacy)
    {
        var root = Path.Combine(Path.GetTempPath(), "tao-move-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        const string oldServer = "https://Taos.Example.org/", newServer = "https://chat.example.org", device = "windows-test";
        var legacyDatabase = Path.Combine(root, "tao.db");
        var seal = TaoLocalSeal.Process!;
        try
        {
            var database = legacy ? legacyDatabase : TaoStoreScope.Database(legacyDatabase, oldServer, accountId);
            var store = new TaoLocalStore(database);
            await store.InitializeAsync();
            await store.ReplaceRosterAsync([new TaoContact("peer", "Peer", "enc", "sign", "person")], []);
            await store.SaveOutgoingAsync("kept", "peer", "history that must not be lost", 1000, "{}");
            if (legacy) TaoStoreScope.ClaimLegacy(legacyDatabase, oldServer, accountId);
            Check(TaoStoreScope.Database(legacyDatabase, oldServer, accountId) == database, "The fixture's database is the old scope's");
            var oldKey = TaoStoreScope.Key(oldServer, accountId);
            var newKey = TaoStoreScope.Key(newServer, accountId);
            Directory.CreateDirectory(Path.Combine(root, "account-profiles"));
            File.WriteAllText(Path.Combine(root, "account-profiles", oldKey + ".json"), "{\"DisplayName\":\"Anna\"}");
            Directory.CreateDirectory(Path.Combine(root, "encrypted-files", oldKey));
            File.WriteAllText(Path.Combine(root, "encrypted-files", oldKey, "file-sha.enc"), "ciphertext");
            Directory.CreateDirectory(Path.Combine(root, "avatar-videos", oldKey));
            File.WriteAllText(Path.Combine(root, "avatar-videos", oldKey, "video.mp4"), "mp4");
            var oldVaultName = TaoStoreScope.Key(oldServer, accountId + "|" + device);
            var oldVault = Path.Combine(root, "file-vault", oldVaultName);
            TaoSealedFile.Write(seal, Path.Combine(oldVault, "preference.tsl"), $"file-vault/{oldVaultName}/preference", Encoding.UTF8.GetBytes("{\"Enabled\":true}"));
            var journal = TaoStoreScope.Key("vault", "vault-account");
            TaoSealedFile.Write(seal, Path.Combine(oldVault, journal + ".tsl"), $"file-vault/{oldVaultName}/{journal}", Encoding.UTF8.GetBytes("journal"));
            File.WriteAllText(Path.Combine(oldVault, "desired.json"), "true");

            TaoServerMove.MoveScope(root, legacyDatabase, oldServer, newServer, accountId, device, seal);

            var moved = TaoStoreScope.Database(legacyDatabase, newServer, accountId);
            Check(moved == Path.Combine(root, "tao-" + newKey + ".db") && File.Exists(moved) && !File.Exists(database), "The database moved to the new address's name");
            var reopened = new TaoLocalStore(moved);
            await reopened.InitializeAsync();
            Check((await reopened.GetMessagesAsync("peer")).Single().Text == "history that must not be lost", "History survives the move");
            Check(File.ReadAllText(Path.Combine(root, "account-profiles", newKey + ".json")).Contains("Anna") && !File.Exists(Path.Combine(root, "account-profiles", oldKey + ".json")), "The profile moved");
            Check(File.Exists(Path.Combine(root, "encrypted-files", newKey, "file-sha.enc")) && !Directory.Exists(Path.Combine(root, "encrypted-files", oldKey)), "The file cache moved: nothing downloads again");
            Check(File.Exists(Path.Combine(root, "avatar-videos", newKey, "video.mp4")), "The avatar videos moved");
            var newVaultName = TaoStoreScope.Key(newServer, accountId + "|" + device);
            var newVault = Path.Combine(root, "file-vault", newVaultName);
            Check(Encoding.UTF8.GetString(TaoSealedFile.Read(seal, Path.Combine(newVault, "preference.tsl"), $"file-vault/{newVaultName}/preference")) == "{\"Enabled\":true}",
                "The vault preference is sealed anew under its new folder's name");
            Check(Encoding.UTF8.GetString(TaoSealedFile.Read(seal, Path.Combine(newVault, journal + ".tsl"), $"file-vault/{newVaultName}/{journal}")) == "journal", "So is each journal");
            Check(File.ReadAllText(Path.Combine(newVault, "desired.json")) == "true" && !Directory.Exists(oldVault), "The plain intent comes along and the old folder goes");
        }
        finally { SqliteConnection.ClearAllPools(); Directory.Delete(root, true); }
    }

    private static async Task MoveScopeRollsBackAsync(string accountId)
    {
        var root = Path.Combine(Path.GetTempPath(), "tao-move-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        const string oldServer = "https://old.example.org", newServer = "https://new.example.org";
        var legacyDatabase = Path.Combine(root, "tao.db");
        try
        {
            var database = TaoStoreScope.Database(legacyDatabase, oldServer, accountId);
            var store = new TaoLocalStore(database);
            await store.InitializeAsync();
            var oldKey = TaoStoreScope.Key(oldServer, accountId);
            Directory.CreateDirectory(Path.Combine(root, "avatar-videos", oldKey));
            // A player holding a file stops the move half-way: what had moved goes back.
            using (new FileStream(Path.Combine(root, "avatar-videos", oldKey, "playing.mp4"), FileMode.Create, FileAccess.ReadWrite, FileShare.None))
            {
                try { TaoServerMove.MoveScope(root, legacyDatabase, oldServer, newServer, accountId, "device", TaoLocalSeal.Process!); throw new Exception("A move with a busy file completed"); }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
            Check(File.Exists(database) && !File.Exists(TaoStoreScope.Database(legacyDatabase, newServer, accountId)), "A failed move leaves the database where it was");
        }
        finally { SqliteConnection.ClearAllPools(); Directory.Delete(root, true); }
    }

    private sealed class InfoHandler(string? publicUrl) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Check(request.RequestUri!.AbsolutePath == "/v1/server-info" && !request.Headers.Contains("x-tao-signature"), "server-info is asked unsigned");
            var body = JsonSerializer.Serialize(new Dictionary<string, object?>
            {
                ["capabilities"] = new[] { "device-wipe", "blocks", "reports" },
                ["public_url"] = publicUrl,
            }.Where(pair => pair.Value is not null).ToDictionary());
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(body, Encoding.UTF8, "application/json") });
        }
    }

    private static void Expect(Action action, string message, string what)
    {
        try { action(); }
        catch (ArgumentException error) { Check(error.Message == message, $"{what}: {error.Message}"); return; }
        throw new Exception(what + ": accepted");
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
