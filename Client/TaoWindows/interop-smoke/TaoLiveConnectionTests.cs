using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using TaoWindows;

internal static class TaoLiveConnectionTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        using var reservation = new TcpListener(IPAddress.Loopback, 0); reservation.Start();
        var port = ((IPEndPoint)reservation.LocalEndpoint).Port; reservation.Stop();
        using var listener = new HttpListener(); listener.Prefixes.Add($"http://127.0.0.1:{port}/"); listener.Start();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        var peer = Task.Run(async () =>
        {
            var request = await listener.GetContextAsync().WaitAsync(timeout.Token);
            if (request.Request.Url!.AbsolutePath != "/v1/live/test-device" || request.Request.Url.Query.Length > 0
                || request.Request.Headers["x-tao-account-id"] != own.AccountId || string.IsNullOrEmpty(request.Request.Headers["x-tao-signature"]))
                throw new Exception("Windows live socket must use a fresh signed, call-free device handshake.");
            using var socket = (await request.AcceptWebSocketAsync(null)).WebSocket;
            await socket.SendAsync(Encoding.UTF8.GetBytes("{\"message\":").AsMemory(), WebSocketMessageType.Text, false, timeout.Token);
            await socket.SendAsync(Encoding.UTF8.GetBytes("true}").AsMemory(), WebSocketMessageType.Text, true, timeout.Token);
            await socket.SendAsync(new byte[] { 1, 2 }.AsMemory(), WebSocketMessageType.Binary, true, timeout.Token);
            await socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "done", timeout.Token);
        });
        using var server = new TaoServerClient($"http://127.0.0.1:{port}", identity, "test-device");
        using var client = await server.OpenLiveSocketAsync(timeout.Token);
        var signals = 0;
        await TaoLiveConnection.ReceiveSignalsAsync(client, () => signals++, timeout.Token);
        await peer;
        if (signals != 1) throw new Exception("Fragmented live messages must coalesce once; binary data is not an inbox wake-up.");
        Console.WriteLine("Signed call-free WebSocket, fragmented-message coalescing, binary skip and graceful close passed.");
    }
}
