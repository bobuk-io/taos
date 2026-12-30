using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text.Json;
using TaoWindows;

// Hermetic desktop smoke fixture: loopback only, freshly generated identities, no production account/server.
internal static class TaoUiBroker
{

    internal static async Task RunAsync(string directory)
    {
        Directory.CreateDirectory(directory);
        using var own = TaoCore.Generate(); using var peer = TaoCore.Generate();
        var me = TaoCore.ReadPublicIdentity(own); var alice = TaoCore.ReadPublicIdentity(peer);
        using var reservation = new TcpListener(IPAddress.Loopback, 0); reservation.Start();
        var port = ((IPEndPoint)reservation.LocalEndpoint).Port; reservation.Stop();
        var url = $"http://127.0.0.1:{port}";
        var profile = new AccountProfile(me.AccountId, "UI Fixture", null, me.SigningPublicKey, me.EncryptionPublicKey, KeyBundle: TaoCore.KeyBundle(own));
        var friend = new AccountProfile(alice.AccountId, "Alice", null, alice.SigningPublicKey, alice.EncryptionPublicKey, KeyBundle: TaoCore.KeyBundle(peer), Kind: "person");
        await File.WriteAllTextAsync(Path.Combine(directory, "fixture.json"), JsonSerializer.Serialize(new
        {
            server = url, account_id = me.AccountId, peer_id = alice.AccountId,
            transfer = TaoCore.TransferLink(own, "fixture-source", "Hermetic UI test", url)
        }));
        using var listener = new HttpListener(); listener.Prefixes.Add(url + "/"); listener.Start();
        var pending = new Dictionary<string, JsonElement>();
        var history = new List<JsonElement>();
        var sockets = new ConcurrentBag<WebSocket>();
        var reads = new Dictionary<string, object>();
        var sequence = 0L; var revision = 0L; var inboxPolls = 0; var stopped = false;
        try
        {
            while (!stopped)
            {
                var context = await listener.GetContextAsync();
                var path = context.Request.Url!.AbsolutePath;
                if (context.Request.IsWebSocketRequest)
                {
                    var socket = (await context.AcceptWebSocketAsync(null)).WebSocket;
                    sockets.Add(socket);
                    _ = Task.Run(async () =>
                    {
                        try
                        {
                            var buffer = new byte[1024];
                            while (socket.State == WebSocketState.Open)
                            {
                                var frame = await socket.ReceiveAsync(buffer.AsMemory(), CancellationToken.None);
                                if (frame.MessageType == WebSocketMessageType.Close) break;
                            }
                        }
                        catch (Exception) { }
                    });
                    continue;
                }
                object response = new { };
                using var http = context.Response;
                string body = "";
                if (context.Request.HasEntityBody) using (var reader = new StreamReader(context.Request.InputStream)) body = await reader.ReadToEndAsync();
                if (path == "/test/stop") stopped = true;
                else if (path == "/test/state") response = new { pending = pending.Count, sockets = sockets.Count(socket => socket.State == WebSocketState.Open), inbox_polls = inboxPolls, history = history.Count };
                else if (path == "/test/publish")
                {
                    var logical = Guid.NewGuid().ToString("N");
                    var group = context.Request.QueryString["chat"] == "we";
                    var payload = JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-message", client_message_id = logical, text = group ? "Hermetic We delivery" : "Hermetic tray delivery", chat = group ? "we" : null });
                    var envelope = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(TaoCore.CreateMessageEnvelopeJson(peer, "fixture-peer", me.AccountId, me.EncryptionPublicKey, payload, chatId: group ? "we" : null))!; // The chat mark is signed with the copy.
                    envelope["server_sequence"] = JsonSerializer.SerializeToElement(++sequence);
                    var element = JsonSerializer.SerializeToElement(envelope);
                    var id = element.GetProperty("message_id").GetString()!;
                    pending[id] = element; history.Add(element);
                    foreach (var socket in sockets.Where(socket => socket.State == WebSocketState.Open))
                        try { await socket.SendAsync("{}"u8.ToArray().AsMemory(), WebSocketMessageType.Text, true, CancellationToken.None); } catch (WebSocketException) { }
                    response = new { message_id = id };
                }
                else if (path == "/v1/server-info") response = new { capabilities = new[] { "read-state", "we-chat", "key-bundle-v2", "message-delete" }, registration = "open" };
                else if (path == "/v1/roster") response = new { contacts = new[] { friend }, removed = Array.Empty<object>() };
                else if (path == "/v1/we") response = new { member = true, members = new[] { profile, friend } };
                else if (path == $"/v1/accounts/{me.AccountId}" || path.StartsWith("/v1/accounts/me/")) response = profile;
                else if (path == $"/v1/accounts/{alice.AccountId}") response = friend;
                else if (path.StartsWith("/v1/history/")) response = new { messages = history, has_more = false };
                else if (path.StartsWith("/v1/inbox/") && path.EndsWith("/ack"))
                {
                    using var json = JsonDocument.Parse(body);
                    foreach (var id in json.RootElement.GetProperty("message_ids").EnumerateArray()) pending.Remove(id.GetString()!);
                }
                else if (path.StartsWith("/v1/inbox/")) { inboxPolls++; response = new { messages = pending.Values.Select(envelope => new { envelope }).ToArray(), read_state_revision = revision }; }
                else if (path == "/v1/read-state") response = new { revision, chats = reads.Values };
                else if (path.StartsWith("/v1/chats/") && path.EndsWith("/read"))
                {
                    using var json = JsonDocument.Parse(body);
                    var id = path.Split('/')[3];
                    var position = json.RootElement.TryGetProperty("server_sequence", out var pos) ? pos.GetInt64() : 0;
                    var unread = json.RootElement.TryGetProperty("unread", out var mark) && mark.ValueKind == JsonValueKind.True;
                    reads[id] = new { peer_account_id = id, server_sequence = position, unread }; revision++;
                    response = reads[id];
                }
                else if (path.EndsWith("/pins")) response = new { pins = Array.Empty<object>() };
                else if (path == "/v1/subscriptions/pending") response = new { requests = Array.Empty<object>() };
                else if (path == "/v1/subscriptions/request") response = new { state = "accepted" };
                else if (path.StartsWith("/v1/presence/")) response = new { account_id = path.Split('/')[3], online = true, online_device_ids = new[] { "fixture-peer" } };
                else if (path.StartsWith("/v1/accounts/") && path.EndsWith("/avatar")) http.StatusCode = 404;
                else if (path == "/v1/mini-apps") response = new { instances = Array.Empty<object>() };
                var output = JsonSerializer.SerializeToUtf8Bytes(response);
                http.ContentType = "application/json"; http.ContentLength64 = output.Length;
                await http.OutputStream.WriteAsync(output);
            }
        }
        finally { foreach (var socket in sockets) socket.Dispose(); }
    }
}
