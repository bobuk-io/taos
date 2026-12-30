using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using TaoWindows;

/**
 * docs/client.md "Remote wipe" on Windows: the live frame and the 403 that start it, the acknowledgement signed before
 * the keys go, what is erased (and what waits for the next launch), the marker, and Settings › Devices' routes.
 */
internal static class TaoWipeTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        // The live frame: who ordered it, and nothing else is a wipe.
        Check(TaoLiveConnection.WipeOrderedBy("{\"type\":\"wipe\",\"by\":\"account\"}"u8) == "account", "A wipe the account ordered");
        Check(TaoLiveConnection.WipeOrderedBy("{\"type\":\"wipe\"}"u8) == "admin", "A wipe that does not say is the admin's");
        Check(TaoLiveConnection.WipeOrderedBy("{\"type\":\"message\"}"u8) is null && TaoLiveConnection.WipeOrderedBy("wipe"u8) is null
            && TaoLiveConnection.WipeOrderedBy("[\"wipe\"]"u8) is null, "Other frames are not wipes");
        await LiveFrameAsync(identity);

        // A signed request answered 403 device_wiped says so, with who ordered it; 403 blocked is not a wipe.
        var wipes = new List<string>();
        using (var server = new TaoServerClient("https://wipe.invalid", identity, "this-device", new Handler(own)))
        {
            server.DeviceWiped += signal => wipes.Add(signal.By);
            try { await server.GetInboxAsync(); throw new Exception("A wiped device read its inbox"); }
            catch (HttpRequestException error) { Check(TaoBrokerError.Of(error) == "device_wiped" && error.StatusCode == HttpStatusCode.Forbidden, "The 403 still reaches the caller"); }
            Check(wipes.SequenceEqual(["account"]), "403 device_wiped starts the wipe, naming who ordered it");
            try { await server.SendEnvelopeAsync("{}"); throw new Exception("A blocked send went through"); }
            catch (HttpRequestException error) { Check(TaoBrokerError.Of(error) == "blocked", "403 blocked is told apart"); }
            Check(wipes.Count == 1, "403 blocked is not a wipe");

            var devices = await server.GetDevicesAsync();
            Check(devices.Devices.Count == 2 && devices.Devices.Single(device => device.ThisDevice).DeviceId == "this-device"
                && devices.Devices.Single(device => !device.ThisDevice).Wipe?.State == "ordered" && devices.Wiped!.Single().Label == "Old iPad",
                "GET /v1/devices: this device, the others with a waiting order, the erased ones");
            await server.WipeDeviceAsync("anna-iphone");

            // Signed with the keys still in memory, sent after they are gone.
            using var prepared = TaoCore.ImportRaw(TaoCore.ExportRaw(identity));
            using var signer = new TaoServerClient("https://wipe.invalid", prepared, "this-device");
            var acknowledgement = signer.PrepareWipeAcknowledgement();
            prepared.Dispose();
            var acknowledged = new Handler(own);
            Check(await TaoServerClient.SendPreparedAsync(acknowledgement, acknowledged) && acknowledged.Acknowledged, "The acknowledgement goes after the keys");
        }

        Erase();
        Console.WriteLine("Remote wipe: the live frame, 403 device_wiped, the acknowledgement signed before the keys go, the erase, the marker and Devices passed.");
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
            await socket.SendAsync("{\"type\":\"wipe\",\"by\":\"account\"}"u8.ToArray().AsMemory(), WebSocketMessageType.Text, true, timeout.Token);
            // http.sys resets the connection when the socket goes, dropping what the client has not read: wait for it.
            await read.Task.WaitAsync(timeout.Token);
            try { await socket.CloseOutputAsync(WebSocketCloseStatus.PolicyViolation, "wiped", timeout.Token); } catch (WebSocketException) { }
        });
        using var server = new TaoServerClient($"http://127.0.0.1:{port}", identity, "test-device");
        using var client = await server.OpenLiveSocketAsync(timeout.Token);
        var signals = 0;
        string? wipedBy = null;
        try { await TaoLiveConnection.ReceiveSignalsAsync(client, () => signals++, timeout.Token, wipe: signal => wipedBy = signal.By); }
        finally { read.TrySetResult(); }
        await peer;
        Check(signals == 1 && wipedBy == "account", "The wipe frame erases and is not an inbox wake-up");
    }

    private static void Erase()
    {
        var root = Path.Combine(Path.GetTempPath(), "tao-wipe-" + Guid.NewGuid().ToString("N"));
        var local = Directory.CreateDirectory(Path.Combine(root, "LocalState")).FullName;
        var temporary = Directory.CreateDirectory(Path.Combine(root, "TempState")).FullName;
        var webView = Directory.CreateDirectory(Path.Combine(root, "WebView2", "EBWebView", "Default")).Parent!.Parent!.FullName;
        var processSeal = TaoLocalSeal.Process; // The erase forgets the process's key, as it must; the other tests still need theirs.
        try
        {
            File.WriteAllText(Path.Combine(webView, "EBWebView", "Default", "Cookies"), "mini app storage");
            TaoLocalStoreKey.LoadOrCreate(local);
            File.WriteAllText(Path.Combine(local, "tao-0123.db"), "database");
            File.WriteAllText(Path.Combine(local, "tao.db"), "legacy");
            File.WriteAllText(Path.Combine(local, "profile-avatar.png"), "avatar");
            foreach (var folder in new[] { "account-profiles", "encrypted-files", "avatar-videos", "file-vault" })
                File.WriteAllText(Path.Combine(Directory.CreateDirectory(Path.Combine(local, folder, "scope")).FullName, "x"), "x");
            File.WriteAllText(Path.Combine(temporary, "opened.pdf"), "decrypted");
            var settings = new TaoSettingValues(Path.Combine(local, "settings.json"));
            settings["device-id"] = "windows-1"; settings["server-url"] = "https://chat.example.org"; settings["account-id"] = "A"; settings["appearance"] = "Dark";

            bool complete;
            using (new FileStream(Path.Combine(local, "tao-0123.db"), FileMode.Open, FileAccess.Read, FileShare.None))
                complete = TaoWipe.Erase(local, temporary, webView, settings);
            Check(!complete && File.Exists(Path.Combine(local, "tao-0123.db")), "A file still held open stays for the next launch");
            Check(!File.Exists(Path.Combine(local, TaoLocalStoreKey.FileName)), "The store key goes even then");
            TaoWipe.WriteMarker(settings, "account", 1_793_280_000_000);
            // The next launch: the marker is there, so it erases again and keeps the marker.
            var marker = TaoWipe.ReadMarker(settings)!;
            Check(TaoWipe.Erase(local, temporary, webView, settings), "Erasing again finishes the job");
            TaoWipe.WriteMarker(settings, marker.By, marker.At);

            Check(Directory.EnumerateFileSystemEntries(local).Select(Path.GetFileName).All(name => name!.StartsWith("settings.json", StringComparison.Ordinal)),
                "Nothing but the settings document is left in LocalState");
            Check(!Directory.EnumerateFileSystemEntries(temporary).Any(), "The decrypted temporary files are gone");
            Check(!Directory.Exists(webView), "The Mini Apps' WebView2 data is gone");
            Check(settings["device-id"] is null && settings["server-url"] is null && settings["account-id"] is null && settings["appearance"] is null,
                "LocalSettings go, the device id and the server address included");
            using (var json = JsonDocument.Parse((string)settings[TaoWipe.MarkerKey]!))
                Check(json.RootElement.GetProperty("by").GetString() == "account" && json.RootElement.GetProperty("at").GetInt64() == 1_793_280_000_000,
                    "The marker alone is written: {\"by\", \"at\"}");
            Check(TaoWipe.ReadMarker(new TaoSettingValues(Path.Combine(local, "settings.json"))) == new TaoWipe.Marker("account", 1_793_280_000_000), "The marker survives a restart");
            TaoWipe.WriteMarker(settings, "someone", 5);
            Check(TaoWipe.ReadMarker(settings)!.By == "admin", "Anything but the account reads as the admin");
            TaoWipe.ClearMarker(settings);
            Check(TaoWipe.ReadMarker(settings) is null, "Continue removes the marker: the screen shows once");
            Check(TaoLocalSeal.Process is null, "The process forgets the store key with the file");
        }
        finally { TaoLocalSeal.Process = processSeal; Directory.Delete(root, recursive: true); }
    }

    private sealed class Handler(PublicIdentity own) : HttpMessageHandler
    {
        internal bool Acknowledged;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath;
            var body = request.Content is null ? "" : await request.Content.ReadAsStringAsync(cancellationToken);
            Check(request.Headers.Contains("x-tao-signature") && request.Headers.GetValues("x-tao-account-id").Single() == own.AccountId, "Device routes are signed");
            (HttpStatusCode, string) answer = path switch
            {
                "/v1/inbox/this-device" => (HttpStatusCode.Forbidden, "{\"error\":\"device_wiped\",\"by\":\"account\"}"),
                "/v1/messages" => (HttpStatusCode.Forbidden, "{\"error\":\"blocked\"}"),
                "/v1/devices" => (HttpStatusCode.OK, """
                    {"devices":[{"device_id":"this-device","label":"Windows PC","last_seen_at":1793280000000,"this_device":true,"wipe":null},
                      {"device_id":"anna-iphone","label":"Anna's iPhone","last_seen_at":1793270000000,"this_device":false,
                       "wipe":{"state":"ordered","ordered_at":1793280000000,"by":"account"}}],
                     "wiped":[{"device_id":"old-ipad","label":"Old iPad","ordered_at":1793100000000,"acknowledged_at":1793100060000,"by":"admin"}]}
                    """),
                "/v1/devices/anna-iphone/wipe" when request.Method == HttpMethod.Post && SignedOrderFor(body, "anna-iphone") =>
                    (HttpStatusCode.OK, "{\"account_id\":\"a\",\"device_id\":\"anna-iphone\",\"wipe\":{\"state\":\"ordered\",\"ordered_at\":1,\"by\":\"account\"}}"),
                "/v1/devices/this-device/wiped" when request.Method == HttpMethod.Post && body == "{}" => Acknowledge(),
                _ => (HttpStatusCode.NotFound, "{\"error\":\"unexpected " + path + "\"}"),
            };
            return new HttpResponseMessage(answer.Item1) { Content = new StringContent(answer.Item2, Encoding.UTF8, "application/json") };
        }

        /** docs/protocol.md "Signed orders": Erase… sends {"order": …} this account signed, for that device. */
        private bool SignedOrderFor(string body, string deviceId)
        {
            using var json = JsonDocument.Parse(body);
            var order = json.RootElement.GetProperty("order");
            var signer = new System.Text.Json.Nodes.JsonObject { ["account_id"] = own.AccountId, ["signing_public_key"] = own.SigningPublicKey, ["key_chain"] = new System.Text.Json.Nodes.JsonArray() };
            var holder = TaoSignedOrders.HolderJson(own.AccountId, deviceId, own.SigningPublicKey, own.KeyGeneration, null, null, null);
            return order.GetProperty("ordered_by").GetString() == "account" && TaoCore.WipeOrderProblem(order.GetRawText(), signer.ToJsonString(), holder) is null;
        }

        private (HttpStatusCode, string) Acknowledge()
        {
            Acknowledged = true;
            return (HttpStatusCode.OK, "{\"device_id\":\"this-device\",\"wiped\":true}");
        }
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
