namespace TaoWindows;

internal static class TaoHistoryHydrator
{
    internal static async Task ReplayAsync(Func<long, Task<HistoryPage>> loadPage, Func<MessageEnvelope, long?, Task> apply)
    {
        var history = new Dictionary<string, (MessageEnvelope Envelope, long? Sequence)>();
        long cursor = long.MaxValue;
        while (true)
        {
            var page = await loadPage(cursor);
            foreach (var envelope in page.Messages)
            {
                var sequence = envelope.ServerSequence;
                if (!sequence.HasValue && page.ServerSequences?.TryGetValue(envelope.MessageId, out var mapped) == true)
                    sequence = mapped > 0 ? mapped : null;
                if (!history.TryGetValue(envelope.MessageId, out var existing) || existing.Sequence is null ||
                    (sequence.HasValue && sequence > existing.Sequence))
                    history[envelope.MessageId] = (envelope, sequence);
            }
            if (!page.HasMore || page.NextBeforeSequence is not long next || next >= cursor) break;
            cursor = next;
        }
        // Broker pages may be signed-clock ordered. Acceptance sequence, not clock/reversal, is causal.
        foreach (var item in history.Values.OrderBy(item => item.Sequence.HasValue ? 1 : 0)
            .ThenBy(item => item.Sequence).ThenBy(item => TaoTimestamp.Milliseconds(item.Envelope.SentAt))
            .ThenBy(item => item.Envelope.MessageId, StringComparer.Ordinal))
            await apply(item.Envelope, item.Sequence);
    }
}
