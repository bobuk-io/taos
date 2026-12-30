namespace TaoWindows;

/// <summary>Display/local ordering only; never rewrite a signed envelope's SentAt.</summary>
internal static class TaoTimestamp
{
    internal static long Milliseconds(long value) => value < 100_000_000_000L ? value * 1000 : value;

    // Resolve missing sequences into time slots, rather than comparing sequence numbers to epochs.
    internal static IEnumerable<TaoStoredMessage> Order(IEnumerable<TaoStoredMessage> messages)
    {
        var timed = messages.OrderBy(m => Milliseconds(m.SentAt)).ThenBy(m => m.MessageId, StringComparer.Ordinal).ToList();
        long sequence = timed.FirstOrDefault()?.ServerSequence ?? 0;
        var tie = 0;
        return timed.Select(message => {
            if (message.ServerSequence is { } own) { sequence = own; tie = 0; }
            else tie++;
            return (message, sequence, tie);
        }).OrderBy(item => item.sequence).ThenBy(item => item.tie)
            .ThenBy(item => Milliseconds(item.message.SentAt)).ThenBy(item => item.message.MessageId, StringComparer.Ordinal)
            .Select(item => item.message).ToList();
    }
}
