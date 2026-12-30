using System.Text.Json;

namespace TaoWindows;

/**
 * The order of updates to one message (docs/protocol.md "The order of updates"), on the shared vectors
 * Bot/tests/update_order_vectors.json. An edit's or a reaction's key is `(t, message_id)`: `t` the payload's `edited_at` or
 * `reacted_at`, else the envelope's signed `sent_at`, in milliseconds; `message_id` the envelope's transport id — "" for a
 * change made on this PC, keyed by the time its payload carries. Keys compare `t` first, then the id byte for byte. The
 * store keeps them with each retained control (TaoLocalStore.UpdateOrder.cs) and a stream's progress per message.
 */
internal static class TaoUpdateOrder
{
    /** A received update's `t`: its payload time when it has a whole one, else the envelope's, in milliseconds. */
    internal static long At(long? payloadAt, long envelopeSentAt) => TaoTimestamp.Milliseconds(payloadAt ?? envelopeSentAt);

    /** A whole-number field of the payload (`edited_at`, `reacted_at`, `seq`), or null when it is missing or not one. */
    internal static long? Number(string plaintext, string field)
    {
        try
        {
            using var json = JsonDocument.Parse(plaintext);
            return json.RootElement.ValueKind == JsonValueKind.Object && json.RootElement.TryGetProperty(field, out var value)
                && value.ValueKind == JsonValueKind.Number && value.TryGetInt64(out var number) ? number : null;
        }
        catch (JsonException) { return null; }
    }

    /** A delta's `seq`: a whole number from 1; anything else is no number (an older sender's delta, applied as it arrives). */
    internal static long? Seq(string plaintext) => Number(plaintext, "seq") is { } seq && seq >= 1 ? seq : null;

    /** Byte-for-byte order of two ids, as the key compares them (UTF-8). */
    internal static int CompareIds(string left, string right)
    {
        var a = System.Text.Encoding.UTF8.GetBytes(left);
        var b = System.Text.Encoding.UTF8.GetBytes(right);
        return a.AsSpan().SequenceCompareTo(b);
    }

    /**
     * One delta of a numbered stream against where it stands: the text to append now (the delta and every waiting one it
     * lets through) and the stream after it; null when it changes nothing (a repeat — below the next `seq` or already
     * waiting).
     */
    internal static (string Appended, long NextSeq, SortedDictionary<long, string> Waiting)? Delta(long nextSeq, IReadOnlyDictionary<long, string> waiting, long seq, string delta)
    {
        if (seq < nextSeq || waiting.ContainsKey(seq)) return null;
        var pending = new SortedDictionary<long, string>(waiting.ToDictionary(pair => pair.Key, pair => pair.Value)) { [seq] = delta };
        var appended = new System.Text.StringBuilder();
        while (pending.TryGetValue(nextSeq, out var due))
        {
            pending.Remove(nextSeq);
            appended.Append(due);
            nextSeq++;
        }
        return (appended.ToString(), nextSeq, pending);
    }
}
