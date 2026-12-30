using System.Text.Json;
using Microsoft.UI.Xaml;

namespace TaoWindows;

/**
 * docs/client.md "Reply and Mark as Read in a notification" on Windows: both work with the window hidden and do not bring it
 * forward. There is no app lock on Windows, so they are done at once. A secret is neither answered nor read here.
 */
public sealed partial class MainPage
{
    private static readonly TimeSpan ReplyPatience = TimeSpan.FromSeconds(20);
    /** Set once the account is open (or known not to be): what a notification asks for waits for it. */
    private readonly TaskCompletionSource _opened = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly SemaphoreSlim _toastGate = new(1, 1);

    /** This account's place on this PC. */
    internal string Slot => _space.Slot;

    /** Someone is reading this account: its page is the one on screen and the window is in front. */
    private bool InFront => IsShown && TaoNotificationSound.WindowInFront;

    /** The notification of a chat's newest message, with the buttons it may have. */
    private async Task<TaoToast> MessageToastAsync(string chatId, string? messageId, long? sequence)
    {
        var contact = _contacts.FirstOrDefault(item => item.AccountId == chatId);
        var title = GroupOf(chatId)?.Title ?? (chatId == TaoWe.ChatId ? "We" : contact?.DisplayName ?? chatId);
        // A secret that waits here keeps the buttons off, even when a later message is the one shown.
        var secret = messageId is null || await _localStore.HasUnreadSecretAsync(chatId, sequence);
        var actions = TaoToastRules.ActionsFor(_mutes.Supported, contact is not null, secret, contact is not null && CanReplyFromToast(contact));
        return new TaoToast(Slot, chatId, title, Account: Host?.TitleAmongSeveral(this), MessageId: messageId, Sequence: sequence, Actions: actions);
    }

    private bool CanReplyFromToast(TaoContactViewModel contact) => CanSendTo(contact) && !contact.Technical && !IsSystemFeed(contact.AccountId)
        && contact.AccountId != _publicIdentity?.AccountId && !IsBlocked(contact.AccountId) && !IsFrozenContact(contact.AccountId);

    /** What the person did with one of this account's notifications. */
    internal async Task AnswerToastAsync(TaoToastAnswer answer)
    {
        await _opened.Task;
        if (answer.Action is null)
        {
            if (_contacts.FirstOrDefault(contact => contact.AccountId == answer.ChatId) is { } tapped) await GuardAsync(() => SelectContactAsync(tapped));
            return;
        }
        await _toastGate.WaitAsync();
        try { await ActOnToastAsync(answer); }
        catch (Exception error) { ConnectionStatus.Text = error.Message; }
        finally { _toastGate.Release(); }
    }

    private async Task ActOnToastAsync(TaoToastAnswer answer)
    {
        // A frozen, erased or departed account does nothing.
        if (_identity is null || _publicIdentity is null || _localStore is not { } store || _frozen is not null || _stop is not null || _deviceKeyBound is not null) return;
        if (_contacts.FirstOrDefault(item => item.AccountId == answer.ChatId) is not { } contact) return;
        var shown = answer.MessageId is { } id ? await store.GetMessageAsync(contact.AccountId, id) : null;
        var mayAct = shown is { SecretRequest: null } && !await store.HasUnreadSecretAsync(contact.AccountId, answer.Sequence);
        if (answer.Action == TaoToastAnswer.Reply)
        {
            var text = (answer.Text ?? "").Trim();
            if (text.Length == 0) return;
            if (mayAct && CanReplyFromToast(contact)) await ReplyFromToastAsync(contact, answer, text);
            else await HoldReplyAsync(contact, text);
            return;
        }
        if (!mayAct)
        {
            // Not read: the notification is put back as it was, without showing it again.
            TaoDesktopNotifications.Show(await MessageToastAsync(contact.AccountId, answer.MessageId, answer.Sequence), inFront: false, silent: true);
            return;
        }
        await MarkReadFromToastAsync(contact, answer.Sequence ?? shown!.ServerSequence);
    }

    /** The words are never lost: they wait in the chat's field, after what was there. */
    private async Task HoldReplyAsync(TaoContactViewModel contact, string text)
    {
        if (_selectedContact?.AccountId == contact.AccountId) ComposerBox.Text = TaoToastRules.JoinDraft(ComposerBox.Text, text);
        else
        {
            var draft = await _localStore.GetDraftAsync(contact.AccountId);
            await _localStore.SaveDraftAsync(contact.AccountId, draft with { Text = TaoToastRules.JoinDraft(draft.Text, text) });
        }
        ReplyNotSent(contact);
    }

    private void ReplyNotSent(TaoContactViewModel contact) =>
        TaoDesktopNotifications.ShowNotice(new TaoToast(Slot, contact.AccountId, contact.DisplayName, Body: TaoText.Get("reply_not_sent")));

    /** An ordinary message of the chat, through the outbox: never a thread reply and never a quote. */
    private async Task ReplyFromToastAsync(TaoContactViewModel contact, TaoToastAnswer answer, string text)
    {
        var store = _localStore;
        var clientMessageId = TaoToastRules.ReplyMessageId(answer, text);
        // The same answer handed over twice: it is a message already.
        if (await store.GetMessageAsync(contact.AccountId, clientMessageId) is not null) return;
        var payloadJson = JsonSerializer.Serialize(
            new TaoSyncPayload("v1", "tao-silence-message", text, [], null, clientMessageId, null), MessageJsonOptions);
        var envelopeJson = CreateChatEnvelope(contact.AccountId, contact.EncryptionPublicKey, payloadJson);
        var envelope = JsonSerializer.Deserialize<MessageEnvelope>(envelopeJson, MessageJsonOptions)
            ?? throw new InvalidDataException("The Rust core returned an empty message envelope.");
        // On disk before anything is waited for.
        await store.SaveOutgoingAsync(clientMessageId, contact.AccountId, text, envelope.SentAt, envelopeJson, clientMessageId, envelope.MessageId);
        if (_selectedContact is { } open && open.AccountId == contact.AccountId) await LoadMessagesAsync(open);
        var flush = FlushQuietlyAsync();
        await MarkReadFromToastAsync(contact, null);
        await Task.WhenAny(flush, Task.Delay(ReplyPatience));
        if (ReferenceEquals(store, _localStore) && await store.GetMessageAsync(contact.AccountId, clientMessageId) is { Status: "pending" or "blocked" or TaoFreeze.MessageStatus or TaoOutbox.FailedStatus })
            ReplyNotSent(contact); // Refused for good, or still on its way: the row in the chat says which.
        if (_selectedContact is { } still && still.AccountId == contact.AccountId) await LoadMessagesAsync(still);
    }

    private async Task FlushQuietlyAsync()
    {
        try { await FlushOutboxAsync(); }
        catch (Exception error) { ConnectionStatus.Text = Queued(TaoText.Get("status_message"), error, null); }
    }

    /** Read up to <paramref name="upTo"/>, or the whole chat when it is null. */
    private async Task MarkReadFromToastAsync(TaoContactViewModel contact, long? upTo)
    {
        var latest = await _localStore.GetLatestServerSequenceAsync(contact.AccountId) ?? 0;
        var position = Math.Min(upTo ?? latest, latest);
        await _localStore.ApplyReadPositionAsync(contact.AccountId, position);
        if (_supportsReadState)
        {
            _pendingReadReports[contact.AccountId] = (position, false);
            ScheduleReadReport();
        }
        await TaoDesktopNotifications.ClearAsync(Slot, contact.AccountId);
        await RefreshUnreadAsync();
        // The receipts name every message still owed one, so they go only when nothing newer is left unread.
        if (position >= latest) await SendPendingReadReceiptsAsync(contact, fromNotification: true);
    }
}
