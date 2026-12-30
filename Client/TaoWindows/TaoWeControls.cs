using System.Text.Json;

namespace TaoWindows;

internal sealed record TaoWeControl(MessageEnvelope Envelope, string Payload, long? Sequence);
internal static class TaoWeControls
{
    // Controls can precede their target in history. Hold them until the AUTHOR (not merely incoming/outgoing) is known.
    internal static Task ReplayAsync(TaoLocalStore store, string ownId, IReadOnlyDictionary<string, string> authors,
        Action<TaoDeletionResult>? onDeleted = null) =>
        ReplayAsync(store, ownId, authors, TaoWe.ChatId, () => store.GetWeDataAsync("control:"), store.SetWeDataAsync, onDeleted);

    /**
     * The same for a group (docs/group-chats.md §6.2, "as in We"): its held controls are read through <paramref name="held"/>
     * and dropped through <paramref name="drop"/>, and apply to <paramref name="chatId"/>'s messages only.
     */
    internal static async Task ReplayAsync(TaoLocalStore store, string ownId, IReadOnlyDictionary<string, string> authors, string chatId,
        Func<Task<Dictionary<string, string>>> held, Func<string, string?, Task> drop, Action<TaoDeletionResult>? onDeleted = null)
    {
        foreach (var (key, value) in await held())
        {
            var control = JsonSerializer.Deserialize<TaoWeControl>(value)!;
            using var json = JsonDocument.Parse(control.Payload);
            var p = json.RootElement;
            string? Text(string field) => p.TryGetProperty(field, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
            var sender = control.Envelope.SenderAccountId;
            var self = sender == ownId;
            var kind = Text("kind");
            if (kind == "tao-silence-delete" && p.TryGetProperty("target_client_message_ids", out var ids) && ids.ValueKind == JsonValueKind.Array)
            {
                var targets = ids.EnumerateArray().Where(id => id.ValueKind == JsonValueKind.String).Select(id => id.GetString()!)
                    .Where(id => authors.TryGetValue(id, out var owner) && owner == sender).Take(500).ToList();
                if (targets.Count > 0)
                {
                    var result = await store.ApplyDeletionAsync(chatId, targets);
                    onDeleted?.Invoke(result);
                }
                if (ids.EnumerateArray().Any(id => id.ValueKind == JsonValueKind.String && !authors.ContainsKey(id.GetString()!))) continue;
            }
            else if (Text("target_client_message_id") is { Length: > 0 } target)
            {
                if (!authors.TryGetValue(target, out var owner)) continue;
                // docs/protocol.md "The order of updates": keyed by edited_at / reacted_at, else the envelope's sent_at.
                if (kind == "tao-silence-edit" && sender == owner && Text("text") is { } text)
                    await store.ApplyEditAsync(control.Envelope.MessageId, chatId, target, self ? "outgoing" : "incoming", text,
                        serverSequence: control.Sequence, sentAt: control.Envelope.SentAt, orderAt: TaoUpdateOrder.Number(control.Payload, "edited_at"));
                else if (kind == "tao-silence-reaction" && Text("emoji") is { Length: > 0 } emoji && Text("action") is "add" or "remove")
                    await store.ApplyReactionAsync(control.Envelope.MessageId, chatId, target, sender, emoji, Text("action") == "add",
                        serverSequence: control.Sequence, sentAt: control.Envelope.SentAt, orderAt: TaoUpdateOrder.Number(control.Payload, "reacted_at"));
            }
            await drop(key, null);
        }
    }
}
