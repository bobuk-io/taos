namespace TaoWindows;

/**
 * docs/protocol.md "The chat's revision in a payload", docs/client.md "Groups": another author's group or We copy is
 * judged by the member list its payload names (TaoChatRevisions), not by the broker's server_sequence; a copy naming a list
 * this PC has not applied waits aside (TaoSharedHold) until the groups or We are read again, and a message not shown draws a
 * line in its chat. What a send seals is stamped in TaoChatRevisions.Stamp, in FlushGroupPlanAsync and FlushWePlanAsync.
 */
public sealed partial class MainPage
{
    private TaoSharedHold _sharedHold = TaoSharedHold.Empty;
    private bool _sharedHoldLoaded;
    /** A copy named a member list this PC has not applied, or contradicted the one it has: the groups and We are read again. */
    private bool _sharedMembersDue;
    private bool _releasingHeld;

    private void ResetSharedHold()
    {
        _sharedHold = TaoSharedHold.Empty;
        _sharedHoldLoaded = false;
        _sharedMembersDue = false;
    }

    private async Task<TaoSharedHold> SharedHoldAsync()
    {
        if (_sharedHoldLoaded) return _sharedHold;
        var data = await _localStore.GetGroupDataAsync(TaoSharedHold.StoreKey);
        _sharedHold = TaoSharedHold.FromJson(data.GetValueOrDefault(TaoSharedHold.StoreKey));
        _sharedHoldLoaded = true;
        return _sharedHold;
    }

    private async Task SaveSharedHoldAsync(TaoSharedHold next)
    {
        if (_sharedHoldLoaded && next.SameAs(_sharedHold)) { _sharedHold = next; return; }
        _sharedHold = next;
        _sharedHoldLoaded = true;
        await _localStore.SetGroupDataAsync(TaoSharedHold.StoreKey, next.Held.Count == 0 && next.Notices.Count == 0 ? null : next.ToJson());
    }

    /** Whether another author's group copy goes on into the group, by the revision it names (the own copy is outgoing). */
    private async Task<bool> AdmitsGroupCopyAsync(TaoStoredGroup group, MessageEnvelope envelope, string plaintext, long? sequence)
    {
        var own = _publicIdentity!.AccountId;
        if (envelope.SenderAccountId == own) return true;
        var verdict = TaoChatRevisions.Verdict(group, envelope.SenderAccountId, TaoChatRevisions.Read(plaintext), envelope.SentAt);
        return await JudgeSharedCopyAsync(group.GroupId, verdict, () => TaoGroups.Admits(group, envelope.SenderAccountId, own, sequence), envelope, plaintext, sequence);
    }

    /** The same for We, by its signed lists. */
    private async Task<bool> AdmitsWeCopyAsync(MessageEnvelope envelope, string plaintext, long? sequence)
    {
        var own = _publicIdentity!.AccountId;
        if (envelope.SenderAccountId == own) return true;
        var verdict = TaoChatRevisions.WeVerdict(_weRevisions, _we.Document, envelope.SenderAccountId, TaoChatRevisions.Read(plaintext), envelope.SentAt);
        return await JudgeSharedCopyAsync(TaoWe.ChatId, verdict, () => TaoWe.Admits(envelope.SenderAccountId, own, sequence, _weRevisions), envelope, plaintext, sequence);
    }

    private async Task<bool> JudgeSharedCopyAsync(string chatId, string verdict, Func<bool> legacyHolds, MessageEnvelope envelope, string plaintext, long? sequence)
    {
        var judgement = TaoChatRevisions.Judge(await SharedHoldAsync(), chatId, verdict, legacyHolds, envelope, plaintext, sequence,
            DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        _sharedMembersDue |= judgement.MembersDue;
        await SaveSharedHoldAsync(judgement.Hold);
        return judgement.Admit;
    }

    /**
     * After the groups or We were read: the held copies judged again — one whose revision came goes on into its chat (or is
     * dropped by what it is now), one still waiting stays until a week after it came. The open chat is drawn again.
     */
    private async Task ReleaseHeldCopiesAsync()
    {
        if (_releasingHeld || _publicIdentity is null || _identity is null) return;
        var hold = await SharedHoldAsync();
        if (hold.Held.Count == 0) return;
        _releasingHeld = true;
        try
        {
            string? VerdictOf(TaoHeldCopy copy)
            {
                var named = TaoChatRevisions.Read(copy.Plaintext);
                if (copy.ChatId == TaoWe.ChatId)
                    return TaoChatRevisions.WeVerdict(_weRevisions, _we.Document, copy.Envelope.SenderAccountId, named, copy.Envelope.SentAt);
                return GroupOf(copy.ChatId) is { Left: false } group
                    ? TaoChatRevisions.Verdict(group, copy.Envelope.SenderAccountId, named, copy.Envelope.SentAt) : null;
            }
            var (next, released) = hold.Recheck(VerdictOf, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
            var touched = !next.SameAs(hold);
            await SaveSharedHoldAsync(next);
            var chats = new HashSet<string>(StringComparer.Ordinal);
            foreach (var copy in released)
            {
                chats.Add(copy.ChatId);
                try
                {
                    if (copy.ChatId == TaoWe.ChatId) await StoreWeEnvelopeAsync(copy.Envelope, copy.Plaintext, copy.Sequence);
                    else await StoreGroupEnvelopeAsync(copy.Envelope, copy.Plaintext, copy.Sequence, copy.ChatId);
                }
                catch (Exception error) when (error is System.Text.Json.JsonException or InvalidDataException or InvalidOperationException or FormatException)
                {
                    /* A copy this client cannot read is dropped, as the inbox drops it. */
                }
            }
            if (!touched) return;
            await RefreshUnreadAsync();
            await RefreshChatPreviewsAsync();
            if (_selectedContact is { } open && (chats.Contains(open.AccountId) || TaoGroups.IsSharedChat(open.AccountId))) await LoadMessagesAsync(open);
        }
        finally { _releasingHeld = false; }
    }

    /**
     * After an inbox poll: when a copy named a member list this PC has not applied (or contradicted the one it has), the
     * groups and We are read again — which judges the held copies anew. A failure waits for the next poll.
     */
    private async Task SettleSharedCopiesAsync()
    {
        if (!_sharedMembersDue) return;
        _sharedMembersDue = false;
        try { await RefreshGroupsAsync(); } catch (Exception) { }
        try { await RefreshWeAsync(signs: false); } catch (Exception) { }
    }

    /** The lines of copies not shown in <paramref name="chatId"/>, and the one while a message waits, as system rows. */
    private IReadOnlyList<TaoStoredMessage> SharedHoldRows(string chatId, Func<string, string> nameOf) =>
        !_sharedHoldLoaded ? [] : _sharedHold.Lines(chatId, nameOf)
            .Select(line => new TaoStoredMessage(line.Id, chatId, "system", line.Text, line.At, line.AfterSequence, "system")).ToList();

    /** A chat this PC no longer holds takes its held copies and lines with it. */
    private async Task ForgetSharedHoldAsync(string chatId) => await SaveSharedHoldAsync((await SharedHoldAsync()).Without(chatId));
}
