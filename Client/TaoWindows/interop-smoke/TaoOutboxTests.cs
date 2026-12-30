using System.Net;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/**
 * docs/client.md "Inbox And Outgoing Messages" on Windows: what a failed send means for the rest of the outbox, one chat's
 * trouble kept to that chat with its order intact, the pass stopping when the server is out of reach, and a message refused
 * for good leaving the outbox as failed until Retry.
 */
internal static class TaoOutboxTests
{
    internal static async Task RunAsync()
    {
        Classification();
        await PassAsync();
        await StoreAsync();
        Console.WriteLine("The outbox: failures by kind, one chat's trouble kept to it, order, a pass stopped by the network, and Retry passed.");
    }

    private static HttpRequestException Refusal(HttpStatusCode? status, string? code = null)
    {
        var error = new HttpRequestException("refused", null, status);
        if (code is not null) error.Data["tao-error"] = code;
        return error;
    }

    private static void Classification()
    {
        void Is(TaoSendFailure expected, Exception error) =>
            Check(TaoOutbox.Classify(error) == expected, $"{(error as HttpRequestException)?.StatusCode} {TaoBrokerError.Of(error)} {error.GetType().Name} is {expected}");
        Is(TaoSendFailure.Permanent, Refusal(HttpStatusCode.NotFound, "account not found"));
        Is(TaoSendFailure.Permanent, Refusal(HttpStatusCode.BadRequest, "envelope_v2_required"));
        Is(TaoSendFailure.Permanent, Refusal(HttpStatusCode.Conflict, "message id already exists with a different envelope"));
        Is(TaoSendFailure.Permanent, Refusal(HttpStatusCode.RequestEntityTooLarge)); // nginx, without the broker's code.
        Is(TaoSendFailure.Permanent, new JsonException());
        Is(TaoSendFailure.Unreachable, Refusal(null));
        Is(TaoSendFailure.Unreachable, Refusal(HttpStatusCode.BadGateway));
        Is(TaoSendFailure.Unreachable, Refusal(HttpStatusCode.TooManyRequests, "slow down"));
        Is(TaoSendFailure.Unreachable, Refusal(HttpStatusCode.NotFound)); // A proxy's page, not the broker's word.
        Is(TaoSendFailure.Unreachable, new TaskCanceledException());
        Is(TaoSendFailure.Account, Refusal(HttpStatusCode.Unauthorized, "key_rotated"));
        Is(TaoSendFailure.Account, Refusal(HttpStatusCode.Gone, "account deleted"));
        Is(TaoSendFailure.Account, Refusal(HttpStatusCode.Forbidden, "account_frozen"));
        Is(TaoSendFailure.Account, Refusal(HttpStatusCode.Forbidden, "device_wiped"));
        Is(TaoSendFailure.ChatWaits, Refusal(HttpStatusCode.Forbidden, "accepted subscription required"));
        Is(TaoSendFailure.ChatWaits, Refusal(HttpStatusCode.InternalServerError, "storage error"));
        Is(TaoSendFailure.ChatWaits, new InvalidOperationException());
    }

    private static PendingMessage Pending(string id, string chat, bool selfSync = false) => new(id, chat, "{}", selfSync, id, null, null, []);

    private static async Task PassAsync()
    {
        async Task<(TaoOutbox.Result Result, List<string> Sent, List<string> Refused, List<PendingMessage> Left)> Run(
            IEnumerable<PendingMessage> queue, Func<string, Exception?> fails)
        {
            var left = queue.ToList();
            var sent = new List<string>();
            var refused = new List<string>();
            var result = await TaoOutbox.RunAsync(
                () => Task.FromResult<IReadOnlyList<PendingMessage>>(left.ToList()),
                message =>
                {
                    if (fails(message.MessageId) is { } error) throw error;
                    sent.Add(message.MessageId);
                    left.Remove(message);
                    if (message.MessageId == "b1") left.Add(Pending("b1-copy", "b", selfSync: true));
                    return Task.CompletedTask;
                },
                (message, _) => { refused.Add(message.MessageId); left.Remove(message); return Task.CompletedTask; });
            return (result, sent, refused, left);
        }

        PendingMessage[] queue = [Pending("a1", "a"), Pending("b1", "b"), Pending("a2", "a"), Pending("b2", "b")];

        var gone = await Run(queue, id => id == "a1" ? Refusal(HttpStatusCode.NotFound, "account not found") : null);
        Check(gone.Refused.SequenceEqual(["a1"]) && gone.Sent.SequenceEqual(["b1", "a2", "b2", "b1-copy"]) && gone.Left.Count == 0
            && gone.Result.Interrupted is null && gone.Result.Refused.ContainsKey("a"), "A deleted account's message leaves the outbox; everything else goes");

        var waits = await Run(queue, id => id == "a1" ? new InvalidOperationException("not now") : null);
        Check(waits.Sent.SequenceEqual(["b1", "b2", "b1-copy"]) && waits.Left.Select(message => message.MessageId).SequenceEqual(["a1", "a2"])
            && waits.Result.Waiting.Keys.SequenceEqual(["a"]) && waits.Result.Interrupted is null, "A chat that waits keeps its order and holds back nobody else");

        var offline = await Run(queue, id => id == "b1" ? Refusal(null) : null);
        Check(offline.Sent.SequenceEqual(["a1"]) && offline.Left.Count == 3 && offline.Result.Interrupted is HttpRequestException
            && offline.Refused.Count == 0, "No network stops the pass and loses nothing");

        var copy = await Run(queue, id => id == "b1-copy" ? Refusal(HttpStatusCode.BadRequest, "bad") : null);
        Check(copy.Left.Single().MessageId == "b1-copy" && copy.Refused.Count == 0 && copy.Result.Waiting.Count == 0, "A refused own copy waits quietly");

        // A send that leaves its message queued must not spin.
        var stuck = await TaoOutbox.RunAsync(() => Task.FromResult<IReadOnlyList<PendingMessage>>([Pending("s", "s")]), _ => Task.CompletedTask, (_, _) => Task.CompletedTask);
        Check(stuck.Waiting.ContainsKey("s"), "A message still queued after its send is held");
    }

    private static async Task StoreAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), "tao-outbox-" + Guid.NewGuid().ToString("N") + ".db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            await store.ReplaceRosterAsync([TaoTestIdentity.Contact("peer", "Peer")], []);
            await store.SaveOutgoingAsync("m1", "peer", "first", 1_793_000_000_000, """{"message_id":"t1"}""", "m1", "t1");
            await store.SaveOutgoingAsync("m2", "peer", "second", 1_793_000_001_000, """{"message_id":"t2"}""", "m2", "t2");
            await store.MarkMessageFailedAsync("m1");
            Check((await store.GetPendingMessagesAsync()).Single().MessageId == "m2", "A refused message leaves the outbox");
            Check((await store.GetMessagesAsync("peer")).Single(message => message.MessageId == "m1").Status == TaoOutbox.FailedStatus, "It shows as not sent");

            store = new TaoLocalStore(path);
            await store.InitializeAsync();
            Check((await store.GetPendingMessagesAsync()).Count == 1, "A restart does not queue it by itself");
            Check(!await store.RetryMessageAsync("m2", 1), "Only a refused message is retried");
            Check(await store.RetryMessageAsync("m1", 1_793_000_002_000), "Retry");
            var pending = await store.GetPendingMessagesAsync();
            Check(pending.Select(message => message.MessageId).SequenceEqual(["m2", "m1"]) && pending[1].EnvelopeJson == """{"message_id":"t1"}""",
                "Retry queues the same envelope behind what the chat queued since");
            await store.MarkMessageFailedAsync("m1");
            var deleted = await store.ApplyDeletionAsync("peer", ["m1"]);
            Check(deleted.Removed.Single().WasPending && !await store.RetryMessageAsync("m1", 3), "A refused message deleted here was never anywhere else");
        }
        finally { SqliteConnection.ClearAllPools(); File.Delete(path); }
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Outbox: " + message); }
}
