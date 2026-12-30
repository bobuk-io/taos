using System.Net;
using System.Text.Json;

namespace TaoWindows;

/** What a failed send means for the rest of the outbox (docs/client.md "Inbox And Outgoing Messages"). */
internal enum TaoSendFailure
{
    /** The server cannot be reached, or cannot serve anyone now: the pass stops and everything stays queued. */
    Unreachable,
    /** The server refused this account or device, not the message: the pass stops and everything stays queued. */
    Account,
    /** This chat cannot go now: its messages wait in their order, the other chats go on. */
    ChatWaits,
    /** The server will never take this message: it leaves the outbox as Not sent and waits for Retry. */
    Permanent,
}

/**
 * One pass over the outbox: each chat's messages in their order, one chat's trouble kept to that chat. Nothing here
 * touches the UI or the network, so the interop tests run it as it is.
 */
internal static class TaoOutbox
{
    /** The status of a message the server refused for good; Retry queues it again. */
    internal const string FailedStatus = "failed";

    /**
     * Interrupted: why the pass stopped before the end (the network, or this account). Waiting: the chats held back, with
     * the reason. Refused: the chats that lost a message to a permanent refusal, with the reason.
     */
    internal sealed record Result(
        Exception? Interrupted,
        IReadOnlyDictionary<string, Exception> Waiting,
        IReadOnlyDictionary<string, Exception> Refused);

    /** The server gave no answer of its own: no network, a timeout, or something in between that answers for it. */
    internal static bool IsUnreachable(Exception error) => Classify(error) == TaoSendFailure.Unreachable;

    internal static TaoSendFailure Classify(Exception error)
    {
        if (error is HttpRequestException refused)
        {
            var code = TaoBrokerError.Of(error);
            return refused.StatusCode switch
            {
                null => TaoSendFailure.Unreachable,
                HttpStatusCode.RequestTimeout or HttpStatusCode.TooManyRequests or HttpStatusCode.BadGateway
                    or HttpStatusCode.ServiceUnavailable or HttpStatusCode.GatewayTimeout => TaoSendFailure.Unreachable,
                // 410 only ever means that the signing account is deleted; another account that is gone is 404.
                HttpStatusCode.Unauthorized or HttpStatusCode.Gone => TaoSendFailure.Account,
                _ when code is "device_wiped" or "account_frozen" or "device not found" or "device_key_bound" or "key_rotation_due" or "clock_skew"
                    => TaoSendFailure.Account,
                // Too big for the server or for what stands before it (nginx answers without a code): it never gets smaller.
                HttpStatusCode.RequestEntityTooLarge => TaoSendFailure.Permanent,
                // The other side has not accepted the chat yet, or the state it depends on is about to be read again.
                _ when code is "accepted subscription required" or "subscription not found" or "invalid subscription transition"
                    or "replay detected" or "key_bundle_stale" => TaoSendFailure.ChatWaits,
                // The broker says why in every refusal; one without a code came from something in between (a proxy, a portal).
                >= HttpStatusCode.BadRequest and < HttpStatusCode.InternalServerError =>
                    code is null ? TaoSendFailure.Unreachable : TaoSendFailure.Permanent,
                _ => TaoSendFailure.ChatWaits,
            };
        }
        return error switch
        {
            OperationCanceledException or TimeoutException or System.Net.Sockets.SocketException => TaoSendFailure.Unreachable,
            // What was queued cannot be read as an envelope: sending it again changes nothing.
            JsonException => TaoSendFailure.Permanent,
            _ => TaoSendFailure.ChatWaits,
        };
    }

    /**
     * Sends what <paramref name="pending"/> lists until nothing sendable is left. The list is read again after each round, so
     * what a send queues (its self-sync copy) goes in the same pass. <paramref name="send"/> takes the message out of the
     * outbox; <paramref name="refuse"/> does so for one the server refused for good.
     */
    internal static async Task<Result> RunAsync(
        Func<Task<IReadOnlyList<PendingMessage>>> pending,
        Func<PendingMessage, Task> send,
        Func<PendingMessage, Exception, Task> refuse)
    {
        var waiting = new Dictionary<string, Exception>(StringComparer.Ordinal);
        var refused = new Dictionary<string, Exception>(StringComparer.Ordinal);
        var heldCopies = new HashSet<string>(StringComparer.Ordinal);
        var tried = new HashSet<string>(StringComparer.Ordinal);
        while (true)
        {
            var round = (await pending()).Where(message => !Held(message)).ToList();
            if (round.Count == 0) return new(null, waiting, refused);
            foreach (var message in round)
            {
                if (Held(message)) continue; // Held since the round was read: the chat's order is kept.
                try
                {
                    if (!tried.Add(message.MessageId)) throw new InvalidOperationException("The message is still in the outbox after it was sent.");
                    await send(message);
                }
                catch (Exception error)
                {
                    switch (Classify(error))
                    {
                        case TaoSendFailure.Unreachable:
                        case TaoSendFailure.Account:
                            return new(error, waiting, refused);
                        // A copy for this account's own devices belongs to a message that was delivered: it has no row to
                        // mark and holds back nothing but the chat's other copies.
                        case TaoSendFailure.Permanent when !message.IsSelfSync:
                            refused.TryAdd(message.ContactId, error);
                            await refuse(message, error);
                            break;
                        default:
                            if (message.IsSelfSync) heldCopies.Add(message.ContactId);
                            else waiting.TryAdd(message.ContactId, error);
                            break;
                    }
                }
            }
        }

        bool Held(PendingMessage message) =>
            message.IsSelfSync ? heldCopies.Contains(message.ContactId) : waiting.ContainsKey(message.ContactId);
    }
}
