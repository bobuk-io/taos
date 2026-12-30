using System.Text.Json;
using Microsoft.UI.Xaml;

namespace TaoWindows;

/**
 * docs/client.md "Inbox And Outgoing Messages" on Windows: what waits in the outbox goes chat by chat (TaoOutbox), and a
 * send that fails never keeps this PC from receiving. A message the server refused for good shows Not sent with Retry.
 */
public sealed partial class MainPage
{
    /** Sends what is queued. Throws only when nothing can go now (no network, or this account may not send). */
    private async Task FlushOutboxAsync()
    {
        await _outboxGate.WaitAsync();
        try { EnsureServerClient(); await FlushOutboxCoreAsync(); }
        finally { _outboxGate.Release(); }
    }

    /** The same before the inbox is read: the failure comes back as words for the status line, never as a stop. */
    private async Task<string?> TryFlushOutboxAsync()
    {
        try { await FlushOutboxAsync(); return null; }
        catch (Exception error) { return Queued(TaoText.Get("status_messages"), error, null); }
    }

    private async Task FlushOutboxCoreAsync()
    {
        // docs/client.md "Frozen accounts": the outbox keeps what it holds until this account is back.
        if (_identity is null || _publicIdentity is null || _frozen is not null || _stop is not null || _deviceKeyBound is not null)
        {
            return;
        }

        var contacts = (await _localStore.GetContactsAsync()).ToDictionary(contact => contact.AccountId);
        try { await FlushWeControlsAsync(); }
        catch (Exception error) { ConnectionStatus.Text = Queued(TaoText.Get("status_we_changes"), error, null); }
        // Deletions first and on their own: a message that cannot go out must not hold one back. They retry with
        // every flush; a failure is reported where the deletion was made, not as a failure to send a message.
        _ = await TaoMessageDeletion.FlushAsync(_localStore, _server!, _publicIdentity.AccountId, queueWe: QueueWeDeletionEnvelopeAsync,
            queueGroup: QueueGroupDeletionEnvelopeAsync);
        try { await FlushGroupControlsAsync(); }
        catch (Exception error) { ConnectionStatus.Text = Queued(TaoText.Get("status_group_changes"), error, null); }

        var refused = new HashSet<string>(StringComparer.Ordinal);
        string? blockedBy = null;
        string? frozenPeer = null;
        var pass = await TaoOutbox.RunAsync(
            async () => (await _localStore.GetPendingMessagesAsync()).Where(pending =>
                pending.IsSelfSync || !contacts.TryGetValue(pending.ContactId, out var pinned) || pinned.PendingKeys is null).ToList(),
            SendAsync,
            async (pending, _) =>
            {
                await _localStore.MarkMessageFailedAsync(pending.MessageId);
                refused.Add(pending.ContactId);
            });

        // Said where the send is reported (TakeBlockedNotice), not thrown: nothing else waits on it.
        if (blockedBy is not null)
        {
            _blockedNotice = TaoText.Get("blocked_by_peer", NameOf(blockedBy));
            refused.Add(blockedBy);
        }
        if (frozenPeer is not null)
        {
            _blockedNotice ??= TaoText.Get("frozen_peer");
            if (_frozenContacts.Add(frozenPeer)) ApplyFrozenMarks();
            refused.Add(frozenPeer);
        }
        if (pass.Refused.Count > 0)
        {
            var (chat, reason) = pass.Refused.First();
            _blockedNotice ??= TaoText.Get("outbox_refused", NameOf(chat), OutboxReason(reason));
        }
        if (pass.Waiting.Count > 0)
        {
            var (chat, reason) = pass.Waiting.First();
            _blockedNotice ??= TaoText.Get("outbox_waiting", NameOf(chat), OutboxReason(reason));
        }
        if (_selectedContact is { } open && refused.Contains(open.AccountId)) await LoadMessagesAsync(open);
        if (pass.Interrupted is not null) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Throw(pass.Interrupted);

        async Task SendAsync(PendingMessage pending)
        {
            if (pending.ContactId == TaoWe.ChatId) { await FlushWeMessageAsync(pending); return; }
            // docs/group-chats.md §6.2: one group's trouble holds back that group only.
            if (IsGroupChat(pending.ContactId)) { await FlushGroupMessageAsync(pending); return; }
            if (await TaoSavedMessages.TryFlushAsync(pending, _publicIdentity!.AccountId, _server!, _localStore,
                onSaved: OnLocalSavedForFileVault)) return;
            SendMessageResponse response;
            try
            {
                if (!pending.IsSelfSync)
                {
                    await _server!.RequestSubscriptionAsync(pending.ContactId);
                }
                response = await _server!.SendEnvelopeAsync(pending.EnvelopeJson);
            }
            catch (HttpRequestException error) when (!pending.IsSelfSync && TaoBrokerError.Of(error) == "blocked")
            {
                // docs/client.md "Being blocked": final — out of the outbox, shown as not sent, never retried.
                await _localStore.MarkMessageBlockedAsync(pending.MessageId);
                blockedBy ??= pending.ContactId;
                return;
            }
            catch (HttpRequestException error) when (!pending.IsSelfSync
                && TaoBrokerError.FrozenAccountOf(error) is { } frozen && TaoFreeze.FrozenContact(frozen, _publicIdentity.AccountId) is not null)
            {
                // docs/client.md "Frozen accounts": the contact is switched off — final like a block, never retried.
                // This account's own freeze is not caught: the entry stays and goes once the account is back.
                await _localStore.MarkMessageFrozenAsync(pending.MessageId);
                frozenPeer ??= pending.ContactId;
                return;
            }
            if (pending.IsSelfSync || !contacts.ContainsKey(pending.ContactId))
            {
                await _localStore.MarkMessageSentAsync(pending.MessageId, response.ServerSequence);
                return;
            }
            await MarkSentAndQueueSyncAsync(pending, response);
        }
    }

    /** The message is with the server: marks it sent and queues the copy for this account's other devices. */
    private async Task MarkSentAndQueueSyncAsync(PendingMessage pending, SendMessageResponse response)
    {
        var stored = await _localStore.GetMessageAsync(pending.ContactId, pending.MessageId);
        var call = await _localStore.GetCallAsync(pending.MessageId);
        var syncPayload = new TaoSyncPayload(
            "v1",
            "tao-silence-message",
            call?.FallbackText
                ?? pending.ButtonReply?.MessageText
                ?? pending.Text
                ?? throw new InvalidDataException("A pending outgoing message has no text."),
            pending.Attachments,
            pending.ContactId,
            pending.MessageId,
            response.ServerSequence,
            pending.ThreadRootMessageId,
            pending.ButtonReply,
            Contact: pending.ContactCard?.ToElement(),
            Location: stored?.Location is null ? null : JsonSerializer.SerializeToElement(stored.Location),
            LinkPreview: _noPreview.Contains(pending.MessageId) ? TaoLinkPreviewPayload.No : null,
            ForwardedFrom: await _localStore.GetForwardAsync(pending.MessageId),
            ReplyTo: (await _localStore.GetReplyAsync(pending.MessageId))?.ToElement(),
            Call: call?.ToElement());
        var syncEnvelopeJson = TaoCore.CreateMessageEnvelopeJson(
            _identity!,
            _identityStore.DeviceId,
            _publicIdentity!.AccountId,
            _publicIdentity.EncryptionPublicKey,
            JsonSerializer.Serialize(syncPayload, MessageJsonOptions),
            "suppress");
        var syncEnvelope = JsonSerializer.Deserialize<MessageEnvelope>(syncEnvelopeJson, MessageJsonOptions)
            ?? throw new InvalidDataException("The Rust core returned an empty sync envelope.");
        await _localStore.MarkMessageSentAndQueueSyncAsync(
            pending.MessageId,
            response.ServerSequence ?? throw new InvalidDataException("The server omitted its message sequence."),
            pending.ContactId,
            syncEnvelope.MessageId,
            syncEnvelopeJson,
            syncEnvelope.SentAt);
    }

    /** Why the server would not take a message, in a person's words where there are any. */
    private static string OutboxReason(Exception error) => TaoBrokerError.Of(error) switch
    {
        "account not found" => TaoText.Get("outbox_account_gone"),
        "accepted subscription required" => TaoText.Get("outbox_not_accepted"),
        { } code => code,
        _ => error.Message,
    };

    private async void RetryMessage_Click(object sender, RoutedEventArgs args)
    {
        if (sender is not FrameworkElement { DataContext: TaoMessageViewModel message }) return;
        try
        {
            if (_contacts.FirstOrDefault(item => item.AccountId == message.ContactId) is { } contact) await RetryMessageAsync(contact, message);
        }
        catch (Exception error) { ConnectionStatus.Text = error.Message; }
    }

    private async Task RetryMessageAsync(TaoContactViewModel contact, TaoMessageViewModel message)
    {
        if (!await _localStore.RetryMessageAsync(message.MessageId, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds())) return;
        await LoadMessagesAsync(contact);
        var failure = await TryFlushOutboxAsync();
        await LoadMessagesAsync(contact);
        ConnectionStatus.Text = TakeBlockedNotice() ?? failure ?? TaoText.Get("status_connected");
    }
}
