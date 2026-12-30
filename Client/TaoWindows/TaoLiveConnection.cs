using System.Net.WebSockets;
using System.Text.Json;

namespace TaoWindows;

internal static class TaoLiveConnection
{
    internal const int MaximumFrameBytes = 36 * 1024 * 1024;
    /**
     * A control frame such as {"type":"wipe","by":"admin"} is small — with a signed order and its signer's key chain
     * (docs/protocol.md "Signed orders") still far under this; a message is not read here at all.
     */
    private const int ControlFrameBytes = 256 * 1024;

    /**
     * The socket is a low-latency wake-up, not a second ingestion path: inbox + ACK remain authoritative. The frames it
     * acts on are docs/protocol.md "Remote wipe"'s {"type":"wipe","by":…} and "Frozen accounts"' {"type":"account_frozen"},
     * which the broker sends before it closes.
     */
    internal static async Task ReceiveSignalsAsync(ClientWebSocket socket, Action messageReady, CancellationToken cancellationToken,
        Action<TaoWipeSignal>? wipe = null, Action? accountFrozen = null)
    {
        var buffer = new byte[8192];
        var head = new byte[ControlFrameBytes];
        var length = 0;
        while (socket.State == WebSocketState.Open && !cancellationToken.IsCancellationRequested)
        {
            var frame = await socket.ReceiveAsync(buffer.AsMemory(), cancellationToken);
            if (frame.MessageType == WebSocketMessageType.Close)
            {
                if (socket.State == WebSocketState.CloseReceived)
                    await socket.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "", cancellationToken);
                return;
            }
            if (length < ControlFrameBytes) buffer.AsSpan(0, Math.Min(frame.Count, ControlFrameBytes - length)).CopyTo(head.AsSpan(length));
            length = checked(length + frame.Count);
            if (length > MaximumFrameBytes) throw new InvalidDataException("Live message exceeds the protocol size limit.");
            if (!frame.EndOfMessage) continue;
            if (frame.MessageType == WebSocketMessageType.Text)
            {
                if (length <= ControlFrameBytes && WipeSignal(head.AsSpan(0, length)) is { } signal)
                {
                    wipe?.Invoke(signal);
                    return;
                }
                if (length <= ControlFrameBytes && IsAccountFrozen(head.AsSpan(0, length)))
                {
                    accountFrozen?.Invoke();
                    return;
                }
                messageReady();
            }
            length = 0;
        }
    }

    /** The frame {"type":"account_frozen"}: this account was switched off (docs/protocol.md "Frozen accounts"). */
    internal static bool IsAccountFrozen(ReadOnlySpan<byte> frame)
    {
        try
        {
            var reader = new Utf8JsonReader(frame);
            using var json = JsonDocument.ParseValue(ref reader);
            var root = json.RootElement;
            return root.ValueKind == JsonValueKind.Object && root.TryGetProperty("type", out var type)
                && type.ValueKind == JsonValueKind.String && type.GetString() == "account_frozen";
        }
        catch (JsonException) { return false; }
    }

    /** A wipe frame's signal: who the broker names, and the signed order with its signer when it carries one; else null. */
    internal static TaoWipeSignal? WipeSignal(ReadOnlySpan<byte> frame)
    {
        if (WipeOrderedBy(frame) is not { } by) return null;
        var words = TaoSignedOrders.Read(frame);
        return new TaoWipeSignal(by, words.OrderJson, words.SignerJson);
    }

    /** "admin" or "account" for a wipe frame (who ordered it; "admin" when it does not say), else null. */
    internal static string? WipeOrderedBy(ReadOnlySpan<byte> frame)
    {
        try
        {
            var reader = new Utf8JsonReader(frame);
            using var json = JsonDocument.ParseValue(ref reader);
            var root = json.RootElement;
            if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("type", out var type) || type.ValueKind != JsonValueKind.String
                || type.GetString() != "wipe") return null;
            return root.TryGetProperty("by", out var by) && by.ValueKind == JsonValueKind.String && by.GetString() == "account" ? "account" : "admin";
        }
        catch (JsonException) { return null; }
    }
}
