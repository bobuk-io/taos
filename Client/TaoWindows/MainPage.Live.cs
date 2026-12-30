namespace TaoWindows;

public sealed partial class MainPage
{
    private CancellationTokenSource? _liveCancellation;
    private int _livePollQueued;

    private void StartLiveConnection()
    {
        if (_liveCancellation is not null || _server is not { } server || _identity is not { } identity) return;
        var lifetime = _liveCancellation = new CancellationTokenSource();
        var token = lifetime.Token;
        _ = Task.Run(async () =>
        {
            var retrySeconds = 1;
            try
            {
                while (!token.IsCancellationRequested)
                {
                    try
                    {
                        using var socket = await server.OpenLiveSocketAsync(token);
                        retrySeconds = 1;
                        WakeInbox(refreshRequests: true);
                        await TaoLiveConnection.ReceiveSignalsAsync(socket, () => WakeInbox(), token,
                            wipe: signal => DeviceWipedRemotely(identity, signal), // docs/protocol.md "Remote wipe": the live frame.
                            accountFrozen: () => AccountFrozenRemotely(identity, "")); // "Frozen accounts": this account's frame.
                    }
                    catch (OperationCanceledException) when (token.IsCancellationRequested) { break; }
                    // A refused handshake (403) is answered by the next signed request: a wipe says so there at once.
                    catch (System.Net.WebSockets.WebSocketException) when (server.LastLiveRefused) { WakeInbox(); }
                    catch (Exception) { /* HTTP polling stays alive while the socket reconnects. */ }
                    await Task.Delay(TimeSpan.FromSeconds(retrySeconds) + TimeSpan.FromMilliseconds(Random.Shared.Next(250)), token);
                    retrySeconds = Math.Min(retrySeconds * 2, 30);
                }
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { }
            finally { lifetime.Dispose(); }
        });

        void WakeInbox(bool refreshRequests = false)
        {
            if (token.IsCancellationRequested || Interlocked.Exchange(ref _livePollQueued, 1) != 0) return;
            if (!DispatcherQueue.TryEnqueue(async () =>
            {
                try
                {
                    if (token.IsCancellationRequested || !ReferenceEquals(identity, _identity)) return;
                    if (refreshRequests) await RefreshContactRequestsAsync(force: true);
                    await PollInboxAsync();
                }
                catch (Exception error) { if (ReferenceEquals(identity, _identity)) ConnectionStatus.Text = TaoText.Get("live_sync_failed", error.Message); }
                finally { Interlocked.Exchange(ref _livePollQueued, 0); }
            })) Interlocked.Exchange(ref _livePollQueued, 0);
        }
    }

    private void StopLiveConnection()
    {
        var lifetime = _liveCancellation;
        _liveCancellation = null;
        try { lifetime?.Cancel(); } catch (ObjectDisposedException) { }
    }
}
