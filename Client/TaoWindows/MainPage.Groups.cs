using System.Net;
using System.Text.Json;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace TaoWindows;

/** A group send that can never go: this account is no longer in the group, or it is archived (docs/group-chats.md §6.2). */
internal sealed class TaoGroupClosedException(string message) : InvalidOperationException(message);

/**
 * Groups on Windows (docs/group-chats.md §6, docs/client.md "Groups"): We's code generalized to a signed member list.
 * The groups this PC holds live in the account's store (group_state); members' keys in the pin store We already keeps
 * (we_state "pin:", by account id, so a key accepted in one is accepted in the other).
 */
public sealed partial class MainPage
{
    private readonly Dictionary<string, TaoStoredGroup> _groups = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Dictionary<string, TaoGroupAuthor>> _groupAuthors = new(StringComparer.Ordinal);
    private bool _groupAuthorsLoaded;
    private bool _supportsGroups;
    private bool _groupsManager;
    private bool _groupCleanupRunning;
    private string? _groupServerAdmin;
    private HashSet<string> _formerServerAdmins = new(StringComparer.Ordinal);
    private List<string> _handOverGroups = [];
    private bool _weHandOver;
    private string? _handOverDeclined;
    private bool _handOverAsked;
    private long _groupsRevision;
    private TaoGroupMember? _groupsAdmin;
    /** The members picked in the composers' `@` suggestions: the token in the draft and the account it addresses. */
    private readonly List<(string Token, string AccountId)> _groupMentions = [];
    private readonly List<(string Token, string AccountId)> _groupThreadMentions = [];
    /** Whose mentions the thread reply being sealed carries: the panel's or the thread window's. */
    private List<(string Token, string AccountId)> _threadMentions = [];
    private bool _groupMentionOpen;

    private static string GroupKey(string groupId) => "group:" + groupId;
    private static readonly JsonSerializerOptions GroupJson = new();

    private void ResetGroups()
    {
        _groups.Clear(); _groupAuthors.Clear(); _groupAuthorsLoaded = false; _supportsGroups = false; _groupsManager = false;
        _groupServerAdmin = null; _formerServerAdmins.Clear(); _handOverGroups.Clear(); _weHandOver = false; _handOverDeclined = null; _handOverAsked = false;
        _groupsRevision = 0; _groupsAdmin = null; _groupMentions.Clear(); _groupThreadMentions.Clear();
        ResetSharedHold();
        NewGroupButton.Visibility = Visibility.Collapsed;
    }

    private bool IsGroupChat(string? chatId) => TaoGroups.IsGroupId(chatId);

    private TaoStoredGroup? GroupOf(string? chatId) => chatId is not null && _groups.TryGetValue(chatId, out var group) ? group : null;

    /** Whether this PC may write to the group now: a member, not archived, its admin accepted. */
    private bool GroupWritable(string chatId) => GroupOf(chatId) is { Member: true, Archived: false, ForeignAdmin: false, Left: false };

    /** The composer's rule for every chat (docs/client.md): a held key, We's state and a group's state pause it. */
    private bool CanSendTo(TaoContactViewModel? chat) => chat is { PendingKeys: null }
        && (chat.AccountId != TaoWe.ChatId || (_we.Member && !_weKeysBlocked))
        && (!IsGroupChat(chat.AccountId) || GroupWritable(chat.AccountId));

    private Dictionary<string, TaoGroupAuthor> GroupAuthors(string groupId)
    {
        if (!_groupAuthors.TryGetValue(groupId, out var authors)) _groupAuthors[groupId] = authors = new(StringComparer.Ordinal);
        return authors;
    }

    private async Task RememberGroupAuthorAsync(string groupId, string messageId, string author, IReadOnlyList<string> addressedTo)
    {
        var entry = new TaoGroupAuthor(author, addressedTo.Count == 0 ? null : addressedTo.ToList());
        GroupAuthors(groupId)[messageId] = entry;
        await _localStore.SetGroupDataAsync($"author:{groupId}:{messageId}", JsonSerializer.Serialize(entry, GroupJson));
    }

    private TaoGroupMessageRef? GroupRef(string groupId, string? messageId) =>
        messageId is not null && GroupAuthors(groupId).TryGetValue(messageId, out var entry) ? new(entry.Author, entry.Addressed.ToList()) : null;

    private string GroupMemberName(TaoStoredGroup group, string accountId) =>
        accountId == _publicIdentity?.AccountId ? TaoText.Get("group_you")
        : _contacts.FirstOrDefault(contact => contact.AccountId == accountId && contact.Kind != "group")?.DisplayName
            ?? (group.Names.TryGetValue(accountId, out var name) && !string.IsNullOrWhiteSpace(name) ? name
                : _wePins.GetValueOrDefault(accountId)?.DisplayName ?? _fetchedDisplayNames.GetValueOrDefault(accountId) ?? accountId);

    /** The author's name over a group message (docs/group-chats.md §6.3), with the Bot badge for the group's bot; null for one's own. */
    private string? GroupAuthorName(string groupId, string messageId)
    {
        if (GroupOf(groupId) is not { } group || !GroupAuthors(groupId).TryGetValue(messageId, out var entry)) return null;
        if (entry.Author == _publicIdentity?.AccountId) return null;
        var name = GroupMemberName(group, entry.Author);
        return entry.Author == group.Bot ? $"{name} · {TaoText.Get("group_bot")}" : name;
    }

    private static TaoContact GroupContact(TaoStoredGroup group) => new(group.GroupId, group.Title, "", "", "group");

    // ---- the store and the sync (docs/group-chats.md §6.2) ----

    private async Task LoadGroupsCachedAsync()
    {
        _groups.Clear();
        foreach (var (key, value) in await _localStore.GetGroupDataAsync("group:"))
        {
            try { if (JsonSerializer.Deserialize<TaoStoredGroup>(value, GroupJson) is { } group) _groups[group.GroupId] = group; }
            catch (JsonException) { /* A broken row is read again from the broker. */ }
        }
        var marks = await _localStore.GetGroupDataAsync("s:");
        _groupServerAdmin = marks.GetValueOrDefault("s:server-admin");
        _formerServerAdmins = marks.TryGetValue("s:former-admins", out var formerJson)
            ? new HashSet<string>(JsonSerializer.Deserialize<List<string>>(formerJson) ?? [], StringComparer.Ordinal)
            : new HashSet<string>(StringComparer.Ordinal);
        _handOverGroups = marks.TryGetValue("s:hand-over", out var handOverJson)
            ? (JsonSerializer.Deserialize<List<string>>(handOverJson) ?? [])
            : [];
        _groupsManager = marks.GetValueOrDefault("s:manager") == "true";
        _groupsRevision = long.TryParse(marks.GetValueOrDefault("s:revision"), out var revision) ? revision : 0;
        // The authors are read once per account; afterwards they are kept as copies come and go.
        if (!_groupAuthorsLoaded)
        {
            foreach (var (key, value) in await _localStore.GetGroupDataAsync("author:"))
            {
                var rest = key[7..];
                var colon = rest.IndexOf(':');
                if (colon <= 0) continue;
                try { if (JsonSerializer.Deserialize<TaoGroupAuthor>(value, GroupJson) is { } author) GroupAuthors(rest[..colon])[rest[(colon + 1)..]] = author; }
                catch (JsonException) { }
            }
        }
        _groupAuthorsLoaded = true;
        await SharedHoldAsync(); // docs/protocol.md: the held copies and their lines, read with the groups.
        NewGroupButton.Visibility = _groupsManager ? Visibility.Visible : Visibility.Collapsed;
        foreach (var group in _groups.Values.Where(group => !group.Left).OrderBy(group => group.Title, StringComparer.CurrentCultureIgnoreCase))
        {
            // The admin outside a group sees it in Settings › Groups, not among the chats; a former member keeps it read-only.
            if (!group.Member && !await _localStore.HasMessagesAsync(group.GroupId)) continue;
            if (_contacts.Any(contact => contact.AccountId == group.GroupId)) continue;
            _contacts.Add(new TaoContactViewModel(GroupContact(group)));
        }
    }

    /**
     * GET /v1/groups, each group checked by the shared code (rules 1–4, the leaves, the chain on a change), its members'
     * keys pinned, and the admin's own clean-up revisions issued. A transport failure throws: the history waits for it.
     */
    private async Task RefreshGroupsAsync(bool force = false)
    {
        if (!_supportsGroups || _server is null || _identity is null || _publicIdentity is null) return;
        var identity = _identity;
        var own = _publicIdentity.AccountId;
        var answer = await _server.GetGroupsAsync();
        if (!ReferenceEquals(identity, _identity)) return;
        _groupsAdmin = answer.Admin;
        await PinServerAdminAsync(answer.Admin); // docs/client.md "Signed orders": trust on first use.
        var changed = _groupsManager != answer.Manager;
        _groupsManager = answer.Manager;
        var contacts = (await _localStore.GetContactsAsync()).ToDictionary(contact => contact.AccountId, StringComparer.Ordinal);
        foreach (var wire in answer.Groups ?? [])
        {
            if (!TaoGroups.IsGroupId(wire.GroupId)) continue;
            try { changed |= await RefreshGroupAsync(wire, answer, contacts, force, own, identity); }
            catch (Exception error) when (error is not (HttpRequestException or TaskCanceledException or TimeoutException))
            {
                // One group the broker hands over that this client cannot take does not hold the others back.
                ConnectionStatus.Text = TaoText.Get("group_status_error", wire.Document?.Title, error.Message);
            }
            if (!ReferenceEquals(identity, _identity)) return;
        }
        await FinishGroupsRefreshAsync(answer, changed);
    }

    /** One group of GET /v1/groups: checked, pinned and stored; true when what this PC holds of it changed. */
    private async Task<bool> RefreshGroupAsync(TaoGroupWire wire, TaoGroupsAnswer answer, IDictionary<string, TaoContact> contacts, bool force,
        string own, TaoIdentityHandle identity)
    {
        var changed = false;
        _groups.TryGetValue(wire.GroupId, out var stored);
        var moved = stored is null || stored.Document.Revision != wire.Document.Revision || stored.Member != wire.Member
            || !stored.Leaves.Select(leave => leave.AccountId).Order(StringComparer.Ordinal)
                .SequenceEqual((wire.Leaves ?? []).Select(leave => leave.AccountId).Order(StringComparer.Ordinal));
        TaoGroupChain? chain = null;
        if (moved || force)
        {
            // A group seen for the first time, or changed: its chain tells who was a member when, and draws the changes.
            try { chain = await _server!.GetGroupRevisionsAsync(wire.GroupId); }
            catch (HttpRequestException) when (stored is not null) { }
        }
        var signers = await GroupSignersAsync(wire, chain, stored, answer.Admin, contacts);
        var known = await _localStore.GetLatestServerSequenceAsync(wire.GroupId) ?? 0;
        var (group, decision) = TaoGroups.Check(stored, wire, chain, id => signers.GetValueOrDefault(id), _groupServerAdmin, own, known, _formerServerAdmins);
        if (decision is not ("apply" or "foreign_admin" or "same" or "hand_over") || group is null)
        {
            ConnectionStatus.Text = TaoText.Get("group_status_not_applied", wire.Document.Title, decision);
            return false;
        }
        if (decision is "apply" or "hand_over" && !group.ForeignAdmin && string.IsNullOrEmpty(_groupServerAdmin))
        {
            // Rule 3: the admin of the first group this PC sees on this server is the one it trusts for the next.
            _groupServerAdmin = group.Revisions.FirstOrDefault()?.Document.AdminAccountId ?? group.Document.AdminAccountId;
            await _localStore.SetGroupDataAsync("s:server-admin", _groupServerAdmin);
        }
        var (followedAdmin, followedFormer) = TaoGroups.FollowPin(_groupServerAdmin, _formerServerAdmins, group.Revisions);
        if (followedAdmin != _groupServerAdmin || !followedFormer.SetEquals(_formerServerAdmins))
        {
            _groupServerAdmin = followedAdmin;
            _formerServerAdmins = followedFormer;
            await _localStore.SetGroupDataAsync("s:server-admin", _groupServerAdmin);
            await _localStore.SetGroupDataAsync("s:former-admins", JsonSerializer.Serialize(_formerServerAdmins.OrderBy(id => id, StringComparer.Ordinal).ToList()));
        }
        group = await PinGroupMembersAsync(group, wire, contacts);
        if (!ReferenceEquals(identity, _identity)) return false;
        var json = JsonSerializer.Serialize(group, GroupJson);
        if (stored is null || JsonSerializer.Serialize(stored, GroupJson) != json)
        {
            _groups[group.GroupId] = group;
            await _localStore.SetGroupDataAsync(GroupKey(group.GroupId), json);
            changed = true;
        }
        // docs/group-chats.md §6.2: this account's leave, seen here or on a sibling, takes the chat off this PC.
        if (group.Left && stored?.Left != true) await ForgetGroupChatAsync(group.GroupId);
        return changed;
    }

    private async Task FinishGroupsRefreshAsync(TaoGroupsAnswer answer, bool changed)
    {
        await _localStore.SetGroupDataAsync("s:manager", _groupsManager ? "true" : "false");
        _groupsRevision = Math.Max(_groupsRevision, answer.Revision);
        await _localStore.SetGroupDataAsync("s:revision", _groupsRevision.ToString());
        _handOverGroups = answer.HandOver ?? [];
        await _localStore.SetGroupDataAsync("s:hand-over", JsonSerializer.Serialize(_handOverGroups));
        if (_groupsManager) await IssueAdminCleanupAsync();
        if (changed)
        {
            await LoadCachedDataAsync();
            UpdateGroupChatState();
        }
        NewGroupButton.Visibility = _groupsManager ? Visibility.Visible : Visibility.Collapsed;
        PlanHandOver();
        _ = AskUnsignedOrdersAsync(answer); // docs/client.md "Signed orders": the admin signs its own orders.
        // docs/protocol.md "The chat's revision in a payload": the copies held for a revision judged anew.
        await ReleaseHeldCopiesAsync();
    }

    /** The signing keys and chains that check one group's documents and leaves: the hint, the admin, the roster, else the account. */
    private async Task<Dictionary<string, TaoGroupSigner>> GroupSignersAsync(TaoGroupWire wire, TaoGroupChain? chain, TaoStoredGroup? stored,
        TaoGroupMember? admin, IDictionary<string, TaoContact> contacts)
    {
        var signers = new Dictionary<string, TaoGroupSigner>(StringComparer.Ordinal);
        void Add(string accountId, string? key)
        {
            if (!string.IsNullOrEmpty(key) && !signers.ContainsKey(accountId)) signers[accountId] = new(key!, Facts.KeyChains.Chain(accountId)?.Json);
        }
        Add(_publicIdentity!.AccountId, _publicIdentity.SigningPublicKey);
        foreach (var member in wire.Members ?? []) Add(member.AccountId, member.SigningPublicKey);
        if (admin is not null) Add(admin.AccountId, admin.SigningPublicKey);
        var needed = (wire.Leaves ?? []).Select(leave => leave.AccountId)
            .Concat(chain?.Leaves.Select(leave => leave.Statement.AccountId) ?? [])
            .Concat(chain?.Revisions.Select(record => record.Document.AdminAccountId) ?? [])
            .Append(wire.Document.AdminAccountId);
        if (stored is not null) needed = needed.Append(stored.Document.AdminAccountId);
        foreach (var accountId in needed.Distinct(StringComparer.Ordinal).Where(id => !signers.ContainsKey(id)).ToList())
        {
            if (contacts.TryGetValue(accountId, out var contact) && !string.IsNullOrEmpty(contact.SigningPublicKey)
                && !Facts.KeyChains.NeedsLookup(accountId, contact.SigningPublicKey)) { Add(accountId, contact.SigningPublicKey); continue; }
            try
            {
                var profile = await _server!.GetAccountAsync(accountId);
                Facts.KeyChains.Register(accountId, profile.KeyChain?.GetRawText());
                Add(accountId, profile.SigningPublicKey);
                if (!string.IsNullOrWhiteSpace(profile.DisplayName)) _fetchedDisplayNames[accountId] = profile.DisplayName;
            }
            catch (Exception) { /* A leaver gone for good: its statement is not taken. */ }
        }
        return signers;
    }

    /**
     * docs/group-chats.md §4.2: every account the document names is pinned as a contact is — in the roster's pin when it is
     * a contact, else in the shared store — and a changed key is held aside: only that member's copy waits.
     */
    private async Task<TaoStoredGroup> PinGroupMembersAsync(TaoStoredGroup group, TaoGroupWire wire, IDictionary<string, TaoContact> contacts)
    {
        var own = _publicIdentity!.AccountId;
        var unsealable = new List<string>();
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        foreach (var member in wire.Members ?? [])
        {
            var accountId = member.AccountId;
            if (accountId == own || !group.Document.Lists(accountId) && accountId != group.Document.AdminAccountId) continue;
            if (string.IsNullOrEmpty(member.SigningPublicKey) || string.IsNullOrEmpty(member.EncryptionPublicKey)) { unsealable.Add(accountId); continue; }
            _wePins.TryGetValue(accountId, out var pinned);
            if (contacts.TryGetValue(accountId, out var rosterPin)) pinned = rosterPin;
            var name = string.IsNullOrWhiteSpace(member.DisplayName) ? pinned?.DisplayName ?? accountId : member.DisplayName!;
            switch (TaoKeyPinning.Decide(pinned, accountId, member.SigningPublicKey!, member.EncryptionPublicKey!, member.KeyBundle, now, facts: Facts))
            {
                case TaoKeyPinning.Decision.Apply apply:
                    pinned = new TaoContact(accountId, name, apply.EncryptionPublicKey, apply.SigningPublicKey, member.Kind ?? pinned?.Kind ?? "person",
                        KeyBundle: apply.KeyBundle, KeysVerifiedAt: pinned?.KeysVerifiedAt);
                    break;
                case TaoKeyPinning.Decision.Hold hold when pinned is not null:
                    pinned = pinned with { PendingKeys = hold.Pending };
                    break;
                case TaoKeyPinning.Decision.Unsigned unsigned:
                    // No signed key yet — pinned, and this member's copy waits like a held key's.
                    pinned = new TaoContact(accountId, name, unsigned.EncryptionPublicKey, unsigned.SigningPublicKey, member.Kind ?? pinned?.Kind ?? "person",
                        PendingKeys: unsigned.Pending, KeysVerifiedAt: pinned?.PendingKeys?.Unsigned == true ? pinned.KeysVerifiedAt : null);
                    break;
                default:
                    unsealable.Add(accountId);
                    continue;
            }
            _wePins[accountId] = pinned;
            await _localStore.SetWeDataAsync("pin:" + accountId, JsonSerializer.Serialize(pinned));
        }
        return group with { Unsealable = unsealable };
    }

    /** The pinned keys of a group member: the roster's for a contact, else the shared store's. */
    private (string? EncryptionKey, string? SigningKey, PendingKeys? Pending, long? VerifiedAt) GroupMemberKeys(string accountId)
    {
        if (_contacts.FirstOrDefault(contact => contact.AccountId == accountId && contact.Kind != "group") is { } roster && roster.EncryptionPublicKey.Length > 0)
            return (roster.EncryptionPublicKey, roster.SigningPublicKey, roster.PendingKeys, roster.KeysVerifiedAt);
        return _wePins.TryGetValue(accountId, out var pin) ? (pin.EncryptionPublicKey, pin.SigningPublicKey, pin.PendingKeys, pin.KeysVerifiedAt) : (null, null, null, null);
    }

    /** The members whose changed key holds their copies back (docs/group-chats.md §4.2). */
    private IReadOnlyList<string> GroupHeldMembers(TaoStoredGroup group) =>
        group.Membership.Members.Append(group.Membership.BotAccountId).OfType<string>()
            .Where(id => id != _publicIdentity?.AccountId && GroupMemberKeys(id).Pending is not null).ToList();

    /**
     * Who a copy is sealed for now: the people of the effective membership (this account among them) and the bot when the
     * rule says so — less a frozen member, one whose keys were refused, and one whose changed key is held (returned apart).
     */
    private IReadOnlyList<TaoGroupRecipient> GroupRecipients(TaoStoredGroup group, bool sealForBot, out List<string> held)
    {
        held = [];
        var own = _publicIdentity!;
        var recipients = new List<TaoGroupRecipient>();
        foreach (var accountId in TaoGroups.Recipients(group.Membership, own.AccountId, sealForBot))
        {
            if (accountId == own.AccountId) { recipients.Add(new(accountId, own.EncryptionPublicKey)); continue; }
            if (group.Frozen.Contains(accountId) || group.Unsealable?.Contains(accountId) == true) continue;
            var keys = GroupMemberKeys(accountId);
            if (keys.Pending is not null) { held.Add(accountId); continue; }
            if (!string.IsNullOrEmpty(keys.EncryptionKey)) recipients.Add(new(accountId, keys.EncryptionKey!));
        }
        return recipients;
    }

    /** This account left (here or on a sibling): the chat, its drafts and what was queued for it leave this PC. */
    private async Task ForgetGroupChatAsync(string groupId)
    {
        await _localStore.RemoveGroupChatAsync(groupId);
        _groupAuthors.Remove(groupId);
        await ForgetSharedHoldAsync(groupId);
        await TaoDesktopNotifications.ClearAsync(Slot, groupId);
        _pendingReadReports.Remove(groupId); _reportedReadPositions.Remove(groupId);
        if (_selectedContact?.AccountId == groupId)
        {
            _selectedContact = null; CloseThread(); Messages.Clear(); StagedAttachments.Clear(); ComposerBox.Text = "";
            EmptyChatPanel.Visibility = Visibility.Visible; ChatTitle.Text = ""; ChatSubtitle.Text = "";
            ContactInfoButton.IsEnabled = SearchButton.IsEnabled = ComposerBox.IsEnabled = SendButton.IsEnabled = false;
        }
        var row = _contacts.FirstOrDefault(contact => contact.AccountId == groupId);
        if (row is not null) { _contacts.Remove(row); ShowUnreadTotal(); }
        ApplyChatFilter();
    }

    // ---- sending (docs/group-chats.md §6.2, §7.1) ----

    /** The self-sealed envelope a group message waits in the outbox as; the copies are sealed when it is flushed. */
    private string GroupEnvelope(string groupId, string payloadJson)
    {
        if (GroupOf(groupId) is not { } group) throw new InvalidOperationException(TaoText.Get("group_readonly_removed"));
        if (group.ForeignAdmin) throw new InvalidOperationException(TaoText.Get("group_paused_admin"));
        if (!group.Member || group.Left) throw new InvalidOperationException(TaoText.Get("group_readonly_removed"));
        if (group.Archived) throw new InvalidOperationException(TaoText.Get("group_readonly_archived"));
        var (_, _, _, _, threadRoot) = TaoGroups.Describe(payloadJson);
        string text;
        TaoReplyTo? replyTo = null;
        using (var parsed = JsonDocument.Parse(payloadJson))
        {
            text = parsed.RootElement.TryGetProperty("text", out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() ?? "" : "";
            if (parsed.RootElement.TryGetProperty("reply_to", out var replyEl)) replyTo = TaoReplyTo.Read(replyEl);
        }
        var mentions = threadRoot is null ? _groupMentions : _threadMentions;
        var picked = TaoReplies.GroupReplyMentions(
            mentions.Where(mention => text.Contains(mention.Token, StringComparison.Ordinal)).Select(mention => mention.AccountId),
            replyTo, group.Bot);
        var addressed = TaoGroups.AddressedTo(_publicIdentity!.AccountId, picked, group.Bot, GroupRef(groupId, threadRoot));
        mentions.Clear();
        return TaoCore.CreateMessageEnvelopeJson(_identity!, _identityStore.DeviceId, _publicIdentity.AccountId,
            _publicIdentity.EncryptionPublicKey, TaoGroups.Payload(payloadJson, groupId, addressed), "suppress", groupId);
    }

    /** A plan for one payload: whether the bot gets it (§7.1) and, for a message addressed to it, its history package. */
    private async Task<TaoGroupPending> NewGroupPlanAsync(string groupId, string payload, bool notify)
    {
        var group = GroupOf(groupId) ?? throw new InvalidOperationException(TaoText.Get("group_readonly_removed"));
        var (kind, clientId, addressed, target, _) = TaoGroups.Describe(payload);
        var seal = TaoGroups.SealsForBot(kind ?? "", addressed, group.Bot, GroupRef(groupId, target));
        string? botPayload = null;
        if (seal && kind == TaoGroups.MessageKind && group.Bot is { } bot)
            botPayload = TaoGroups.WithHistory(payload, TaoGroups.BotHistory(await GroupTimelineAsync(groupId, clientId), bot));
        return new TaoGroupPending(groupId, payload, botPayload, seal, [], [], notify);
    }

    /** The group as this PC holds it, in order, up to (not including) <paramref name="beforeMessageId"/>. */
    private async Task<IReadOnlyList<TaoGroupTimelineItem>> GroupTimelineAsync(string groupId, string? beforeMessageId)
    {
        var authors = GroupAuthors(groupId);
        var items = new List<TaoGroupTimelineItem>();
        var store = _localStore;
        foreach (var message in (await Task.Run(() => store.GetMessagesAsync(groupId))).OrderBy(message => message.ServerSequence ?? long.MaxValue).ThenBy(message => message.SentAt))
        {
            if (message.MessageId == beforeMessageId) break;
            if (!authors.TryGetValue(message.MessageId, out var author) || message.Status is "pending" or "blocked" or TaoOutbox.FailedStatus) continue;
            var attachments = message.Attachments is { Count: > 0 } list ? JsonSerializer.Serialize(list, MessageJsonOptions) : null;
            items.Add(new(message.ClientMessageId ?? message.MessageId, author.Author, message.SentAt, message.Text, message.ThreadRootMessageId, attachments, author.Addressed));
        }
        return items;
    }

    /**
     * Sends one plan (as FlushWePlanAsync): seal the missing copies, send them by 1,000, and on missing_account_ids or
     * rejected read the group again and seal for whoever the checked document still lists, under the same ids. Returns the
     * own copy's server_sequence, whether a held member still waits for its copy, and the plan as it stands.
     */
    private async Task<(long? Sequence, bool Held, TaoGroupPending Plan)> FlushGroupPlanAsync(string key, TaoGroupPending plan)
    {
        var own = _publicIdentity!.AccountId;
        for (var attempt = 0; attempt < 3; attempt++)
        {
            var group = GroupOf(plan.GroupId) ?? throw new TaoGroupClosedException(TaoText.Get("group_readonly_removed"));
            if (group.Left || !group.Member) throw new TaoGroupClosedException(TaoText.Get("group_readonly_removed"));
            if (group.Archived) throw new TaoGroupClosedException(TaoText.Get("group_readonly_archived"));
            if (group.ForeignAdmin) throw new InvalidOperationException(TaoText.Get("group_paused_admin"));
            var recipients = GroupRecipients(group, plan.SealForBot, out var held);
            // docs/protocol.md "The chat's revision in a payload": every round seals under the revision applied now.
            plan = TaoChatRevisions.Stamp(plan, TaoChatRevisions.Of(group.Document));
            // A reaction or receipt is sealed for nobody this account blocked.
            var sealable = recipients;
            recipients = TaoBlockRules.WithoutBlocked(recipients, recipient => recipient.AccountId, plan.Payload, own, _blocked.Keys);
            var leftOut = sealable.Select(item => item.AccountId).Except(recipients.Select(item => item.AccountId)).ToHashSet(StringComparer.Ordinal);
            plan = TaoGroups.Prepare(plan, recipients, group.Bot, _identity!, _identityStore.DeviceId, own);
            await _localStore.SetGroupDataAsync(key, JsonSerializer.Serialize(plan, GroupJson));
            var refresh = false;
            foreach (var batch in plan.Copies.Where(copy => !plan.Accepted.Any(accepted => accepted.MessageId == copy.GetProperty("message_id").GetString())).Chunk(1000))
            {
                TaoWeResult response;
                try { response = await _server!.SendGroupCopiesAsync(plan.GroupId, batch); }
                catch (HttpRequestException error) when (error.StatusCode is HttpStatusCode.Forbidden or HttpStatusCode.NotFound)
                {
                    // Not a member any more, or archived: read the group so the chat says so; what was queued cannot go.
                    try { await RefreshGroupsAsync(); } catch (Exception) { }
                    throw new TaoGroupClosedException(error.Message);
                }
                plan = plan with { Accepted = plan.Accepted.Concat(response.Accepted).DistinctBy(item => item.MessageId).ToList() };
                await _localStore.SetGroupDataAsync(key, JsonSerializer.Serialize(plan, GroupJson));
                refresh |= TaoWe.MembershipChanged(response, leftOut);
            }
            if (refresh) { await RefreshGroupsAsync(); continue; }
            if (recipients.All(recipient => plan.Accepted.Any(item => item.RecipientAccountId == recipient.AccountId)))
                return (plan.Accepted.FirstOrDefault(item => item.RecipientAccountId == own)?.ServerSequence, held.Count > 0, plan);
            await RefreshGroupsAsync();
        }
        throw new InvalidOperationException(TaoText.Get("group_members_moved"));
    }

    private async Task FlushGroupMessageAsync(PendingMessage pending)
    {
        var groupId = pending.ContactId;
        var key = $"message:{groupId}:{pending.MessageId}";
        var stored = await _localStore.GetGroupDataAsync(key);
        TaoGroupPending plan;
        if (stored.TryGetValue(key, out var json)) plan = JsonSerializer.Deserialize<TaoGroupPending>(json, GroupJson)!;
        else
        {
            var envelope = JsonSerializer.Deserialize<MessageEnvelope>(pending.EnvelopeJson, MessageJsonOptions)!;
            var payload = TaoCore.DecryptText(_identity!, envelope);
            await RememberGroupAuthorAsync(groupId, pending.MessageId, _publicIdentity!.AccountId, TaoGroups.Describe(payload).AddressedTo);
            plan = await NewGroupPlanAsync(groupId, payload, notify: true);
        }
        try
        {
            var (sequence, held, final) = await FlushGroupPlanAsync(key, plan);
            await _localStore.MarkMessageSentAsync(pending.MessageId, sequence);
            // A held member's copy goes once its key is accepted, under the same id (docs/group-chats.md §4.2).
            if (held) await _localStore.SetGroupDataAsync($"held:{groupId}:{pending.MessageId}", JsonSerializer.Serialize(final, GroupJson));
            await _localStore.SetGroupDataAsync(key, null);
        }
        catch (TaoGroupClosedException)
        {
            await _localStore.MarkMessageBlockedAsync(pending.MessageId);
            await _localStore.SetGroupDataAsync(key, null);
        }
    }

    private async Task QueueGroupControlAsync(string groupId, string payload)
    {
        if (!GroupWritable(groupId)) throw new InvalidOperationException(TaoText.Get(GroupOf(groupId)?.Archived == true ? "group_readonly_archived" : "group_readonly_removed"));
        var plan = await NewGroupPlanAsync(groupId, TaoGroups.Payload(payload, groupId), notify: false);
        await _localStore.SetGroupDataAsync($"outbox:{groupId}:{Guid.NewGuid():N}", JsonSerializer.Serialize(plan, GroupJson));
    }

    /** A deletion's tombstone (TaoMessageDeletion) goes to the group as a control: its sync envelope carries the payload. */
    private async Task QueueGroupDeletionEnvelopeAsync(string groupId, string json)
    {
        var envelope = JsonSerializer.Deserialize<MessageEnvelope>(json, MessageJsonOptions)!;
        var payload = TaoCore.DecryptText(_identity!, envelope);
        var key = $"outbox:{groupId}:{envelope.MessageId}";
        if ((await _localStore.GetGroupDataAsync(key)).ContainsKey(key)) return;
        await _localStore.SetGroupDataAsync(key, JsonSerializer.Serialize(await NewGroupPlanAsync(groupId, payload, notify: false), GroupJson));
    }

    /** Queued controls, then the copies held for a member whose key changed. */
    private async Task FlushGroupControlsAsync()
    {
        Exception? failure = null;
        foreach (var prefix in new[] { "outbox:", "held:" })
        {
            foreach (var (key, json) in await _localStore.GetGroupDataAsync(prefix))
            {
                var plan = JsonSerializer.Deserialize<TaoGroupPending>(json, GroupJson);
                if (plan is null) { await _localStore.SetGroupDataAsync(key, null); continue; }
                if (GroupOf(plan.GroupId) is null) continue; // Kept until the group is known again or this account leaves it.
                try
                {
                    var (_, held, final) = await FlushGroupPlanAsync(key, plan);
                    if (prefix == "outbox:" && held)
                        await _localStore.SetGroupDataAsync($"held:{plan.GroupId}:{key[(prefix.Length + plan.GroupId.Length + 1)..]}", JsonSerializer.Serialize(final, GroupJson));
                    if (prefix == "outbox:" || !held) await _localStore.SetGroupDataAsync(key, null);
                }
                catch (TaoGroupClosedException) { await _localStore.SetGroupDataAsync(key, null); }
                catch (Exception error) { failure ??= error; }
            }
        }
        if (failure is not null) throw failure;
    }

    // ---- receiving (docs/group-chats.md §4.3, §6.2) ----

    /**
     * One copy routed to a group: dropped unless the group is known and the revision its payload names lets its author in
     * (docs/protocol.md "The chat's revision in a payload"; this account's own copy is outgoing); a message, reaction, edit
     * or delete as in We; anything else is acknowledged and dropped. True when nothing reached the timeline.
     */
    private async Task<bool> StoreGroupEnvelopeAsync(MessageEnvelope envelope, string plaintext, long? sequence, string groupId)
    {
        if (envelope.DelegatedBy is not null || GroupOf(groupId) is not { Left: false } group) return true;
        var own = _publicIdentity!.AccountId;
        if (!await AdmitsGroupCopyAsync(group, envelope, plaintext, sequence)) return true;
        using var json = JsonDocument.Parse(plaintext);
        var p = json.RootElement;
        string? Text(string field) => p.TryGetProperty(field, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
        if (Text("version") != "v1") return true;
        if (Text("kind") is TaoGroups.EditKind or TaoGroups.ReactionKind or TaoGroups.DeleteKind)
        {
            await _localStore.SetGroupDataAsync($"control:{groupId}:{envelope.MessageId}", JsonSerializer.Serialize(new TaoWeControl(envelope, plaintext, sequence)));
            await ReplayGroupControlsAsync(groupId);
            return true;
        }
        if (Text("kind") != TaoGroups.MessageKind || Text("client_message_id") is not { Length: > 0 } id || !TaoDeletionKeys.IsValid(id)) return true;
        // No buttons, Mini App actions or secret requests in a group (docs/group-chats.md §8).
        if (p.TryGetProperty("button", out _) || p.TryGetProperty("mini_app_action", out _) || p.TryGetProperty("secret_request", out _)) return true;
        var payload = DeserializeMessagePayload(plaintext);
        if (payload is null) return true;
        // A member cannot re-use another author's client id to replace the message or its ownership.
        if (GroupAuthors(groupId).TryGetValue(id, out var known) && known.Author != envelope.SenderAccountId) return true;
        await RememberGroupAuthorAsync(groupId, id, envelope.SenderAccountId, TaoGroups.Describe(plaintext).AddressedTo);
        var self = envelope.SenderAccountId == own;
        await _localStore.SaveIncomingAsync(new TaoStoredMessage(id, groupId, self ? "outgoing" : "incoming", payload.Text ?? "",
            envelope.SentAt, sequence, self ? "sent" : "received", id, envelope.MessageId,
            ThreadRootMessageId: payload.ThreadRootMessageId, Attachments: payload.Attachments ?? [],
            ContactCard: TaoContactCard.Read(payload.Contact), Location: TaoLocation.Read(payload.Location)));
        await _localStore.SaveForwardAsync(id, payload.ForwardedFrom);
        await _localStore.SaveReplyAsync(id, TaoReplyTo.Read(payload.ReplyTo));
        await _localStore.TrackUnreadAsync(id, IsQuiet(plaintext));
        await ReplayGroupControlsAsync(groupId);
        return false;
    }

    private Task ReplayGroupControlsAsync(string groupId)
    {
        var authors = GroupAuthors(groupId).ToDictionary(pair => pair.Key, pair => pair.Value.Author, StringComparer.Ordinal);
        return TaoWeControls.ReplayAsync(_localStore, _publicIdentity!.AccountId, authors, groupId,
            () => _localStore.GetGroupDataAsync($"control:{groupId}:"), _localStore.SetGroupDataAsync, OnMessagesDeleted);
    }

    /** The system lines of the open group as timeline rows: drawn, never stored, never unread. */
    private IReadOnlyList<TaoStoredMessage> GroupSystemRows(string groupId)
    {
        if (GroupOf(groupId) is not { } group) return [];
        var rows = TaoGroups.SystemLines(group, id => GroupMemberName(group, id))
            .Select(line => new TaoStoredMessage(line.Id, groupId, "system", line.Text, line.IssuedAt, line.AfterSequence, "system"))
            .Concat(SharedHoldRows(groupId, id => GroupMemberName(group, id))).ToList();
        if (_groupsAdmin is { } serverAdmin && serverAdmin.AccountId != group.Document.AdminAccountId)
        {
            var serverAdminName = !string.IsNullOrWhiteSpace(serverAdmin.DisplayName) ? serverAdmin.DisplayName! : GroupMemberName(group, serverAdmin.AccountId);
            rows.Add(new TaoStoredMessage($"sys:{groupId}:frozen", groupId, "system",
                TaoText.Get("group_frozen", serverAdminName, GroupMemberName(group, group.Document.AdminAccountId)), long.MaxValue, long.MaxValue, "system"));
        }
        return rows;
    }

    /** Messages and system lines in the order the broker stored them: a line after the copy at its after_sequence. */
    private static List<TaoStoredMessage> MergeGroupSystemRows(IReadOnlyList<TaoStoredMessage> messages, IReadOnlyList<TaoStoredMessage> lines)
    {
        if (lines.Count == 0) return messages.ToList();
        var merged = new List<TaoStoredMessage>(messages.Count + lines.Count);
        var pending = new Queue<TaoStoredMessage>(lines.OrderBy(line => line.ServerSequence).ThenBy(line => line.SentAt));
        foreach (var message in messages)
        {
            // A line goes before the first message the broker stored after it (one not stored yet: written after it).
            while (pending.Count > 0 && (message.ServerSequence is { } sequence ? pending.Peek().ServerSequence < sequence : pending.Peek().SentAt <= message.SentAt))
                merged.Add(pending.Dequeue());
            merged.Add(message);
        }
        merged.AddRange(pending);
        return merged;
    }

    // ---- the chat on screen (docs/group-chats.md §6.3) ----

    /** The subtitle, the composer's place and the banners of the open group; hides them for any other chat. */
    private void UpdateGroupChatState()
    {
        var group = GroupOf(_selectedContact?.AccountId);
        GroupKeyBanner.Visibility = Visibility.Collapsed;
        GroupComposerBar.Visibility = Visibility.Collapsed;
        GroupBotNotice.Visibility = Visibility.Collapsed;
        ThreadComposerBox.Header = null;
        if (group is null) return;
        ChatSubtitle.Text = group.Member ? TaoText.Count("group_members", group.Membership.Members.Count + (group.Membership.BotAccountId is null ? 0 : 1))
            : TaoText.Get("group_readonly_removed");
        string? bar = !group.Member ? TaoText.Get("group_readonly_removed") : group.Archived ? TaoText.Get("group_readonly_archived") : null;
        if (bar is null && group.ForeignAdmin)
        {
            var pinned = _groupServerAdmin is { } admin ? GroupMemberName(group, admin) : "—";
            bar = TaoText.Get("group_admin_banner", GroupMemberName(group, group.Document.AdminAccountId), pinned);
        }
        var canWrite = bar is null;
        ComposerArea.Visibility = canWrite ? Visibility.Visible : Visibility.Collapsed;
        ComposerBox.IsEnabled = SendButton.IsEnabled = RecordVoiceButton.IsEnabled = canWrite;
        ThreadComposerBox.IsEnabled = ThreadSendButton.IsEnabled = canWrite;
        if (!canWrite)
        {
            GroupComposerBar.Visibility = Visibility.Visible;
            GroupComposerText.Text = bar!;
            var foreign = group.Member && !group.Archived && group.ForeignAdmin;
            GroupCompareAdminButton.Visibility = GroupAcceptAdminButton.Visibility = foreign ? Visibility.Visible : Visibility.Collapsed;
            GroupCompareAdminButton.Content = TaoText.Get("group_compare_code");
            GroupAcceptAdminButton.Content = TaoText.Get("group_accept_admin");
        }
        if (canWrite && GroupHeldMembers(group) is { Count: > 0 } held)
        {
            GroupKeyBanner.Visibility = Visibility.Visible;
            GroupKeyBannerText.Text = TaoText.Get("group_key_banner", string.Join(", ", held.Select(id => GroupMemberName(group, id))));
            GroupKeyCompareButton.Content = TaoText.Get("group_compare_code");
            GroupKeyAcceptButton.Content = TaoText.Get("group_accept_key");
            GroupKeyBanner.Tag = held[0];
        }
        UpdateGroupBotNotice();
    }

    /** "{bot} will read this and the group's conversation" while the draft is addressed to the bot, and in its thread. */
    private void UpdateGroupBotNotice()
    {
        GroupBotNotice.Visibility = Visibility.Collapsed;
        ThreadComposerBox.Header = null;
        if (GroupOf(_selectedContact?.AccountId) is not { Bot: { } bot } group || !GroupWritable(group.GroupId)) return;
        var notice = TaoText.Get("group_bot_reads", GroupMemberName(group, bot));
        if (_pendingReply?.AuthorAccountId == bot
            || _groupMentions.Any(mention => mention.AccountId == bot && ComposerBox.Text.Contains(mention.Token, StringComparison.Ordinal)))
        {
            GroupBotNotice.Text = notice;
            GroupBotNotice.Visibility = Visibility.Visible;
        }
        ThreadComposerBox.Header = ThreadBotNotice(group.GroupId, _selectedThreadRootMessageId, _pendingThreadReply, _groupThreadMentions, ThreadComposerBox.Text);
    }

    /** The same line over a thread's field, or null when the bot will not read what is written there. */
    private string? ThreadBotNotice(string chatId, string? root, TaoReplyTo? reply, List<(string Token, string AccountId)> mentions, string text)
    {
        if (GroupOf(chatId) is not { Bot: { } bot } group || !GroupWritable(chatId)) return null;
        var inBotThread = root is not null && GroupRef(chatId, root) is { } reference
            && (reference.AuthorAccountId == bot || reference.AddressedTo.Contains(bot));
        return inBotThread || reply?.AuthorAccountId == bot
            || mentions.Any(mention => mention.AccountId == bot && text.Contains(mention.Token, StringComparison.Ordinal))
            ? TaoText.Get("group_bot_reads", GroupMemberName(group, bot)) : null;
    }

    private void ComposerBox_TextChanged(object sender, TextChangedEventArgs args)
    {
        OfferGroupMention(ComposerBox, _groupMentions, _selectedContact?.AccountId);
        UpdateDraftPreview();
    }

    private void ThreadComposerBox_TextChanged(object sender, TextChangedEventArgs args) => OfferGroupMention(ThreadComposerBox, _groupThreadMentions, _selectedContact?.AccountId);

    /**
     * docs/group-chats.md §6.3: an `@` typed at a word's start offers the group's members (the bot first, then people by
     * name); a pick writes `@Name ` and addresses the message to that account while the token stays in the draft.
     */
    private void OfferGroupMention(TextBox box, List<(string Token, string AccountId)> mentions, string? chatId)
    {
        if (GroupOf(chatId) is not { } group || !GroupWritable(group.GroupId)) return;
        UpdateGroupBotNotice();
        UpdateThreadWindowNotice();
        var caret = box.SelectionStart;
        if (_groupMentionOpen || caret < 1 || caret > box.Text.Length || box.Text[caret - 1] != '@' || (caret > 1 && !char.IsWhiteSpace(box.Text[caret - 2]))) return;
        var own = _publicIdentity?.AccountId;
        var candidates = group.Membership.BotAccountId is { } bot ? new List<string> { bot } : [];
        candidates.AddRange(group.Membership.Members.Where(id => id != own).OrderBy(id => GroupMemberName(group, id), StringComparer.CurrentCultureIgnoreCase));
        if (candidates.Count == 0) return;
        var menu = new MenuFlyout();
        foreach (var accountId in candidates)
        {
            var name = GroupMemberName(group, accountId);
            var item = new MenuFlyoutItem { Text = accountId == group.Bot ? $"{name} · {TaoText.Get("group_bot")}" : name };
            item.Click += (_, _) =>
            {
                var at = Math.Min(caret, box.Text.Length);
                if (at < 1 || box.Text[at - 1] != '@') return;
                var token = "@" + name;
                box.Text = box.Text[..(at - 1)] + token + " " + box.Text[at..];
                box.SelectionStart = at - 1 + token.Length + 1;
                mentions.RemoveAll(mention => mention.AccountId == accountId);
                mentions.Add((token, accountId));
                UpdateGroupBotNotice();
                UpdateThreadWindowNotice();
            };
            menu.Items.Add(item);
        }
        _groupMentionOpen = true;
        menu.Closed += (_, _) => _groupMentionOpen = false;
        menu.ShowAt(box, new Microsoft.UI.Xaml.Controls.Primitives.FlyoutShowOptions { Placement = Microsoft.UI.Xaml.Controls.Primitives.FlyoutPlacementMode.TopEdgeAlignedLeft });
    }

    private async void GroupKeyCompare_Click(object sender, RoutedEventArgs args)
    {
        try { if (_selectedContact is { } chat && IsGroupChat(chat.AccountId)) await ShowGroupInfoAsync(chat.AccountId, GroupKeyBanner.Tag as string); }
        catch (Exception error) { ConnectionStatus.Text = error.Message; }
    }

    private async void GroupKeyAccept_Click(object sender, RoutedEventArgs args)
    {
        try { if (GroupKeyBanner.Tag is string accountId) await AcceptGroupMemberKeyAsync(accountId); }
        catch (Exception error) { ConnectionStatus.Text = error.Message; }
    }

    private async void GroupCompareAdmin_Click(object sender, RoutedEventArgs args)
    {
        try { if (GroupOf(_selectedContact?.AccountId) is { } group) await ShowGroupInfoAsync(group.GroupId, group.Document.AdminAccountId); }
        catch (Exception error) { ConnectionStatus.Text = error.Message; }
    }

    /** Rule 3: the person compared the codes and takes this group's admin; sending to it resumes. */
    private async void GroupAcceptAdmin_Click(object sender, RoutedEventArgs args)
    {
        try
        {
            if (GroupOf(_selectedContact?.AccountId) is not { } group) return;
            var accepted = group with { ForeignAdmin = false };
            _groups[group.GroupId] = accepted;
            await _localStore.SetGroupDataAsync(GroupKey(group.GroupId), JsonSerializer.Serialize(accepted, GroupJson));
            UpdateGroupChatState();
            await FlushOutboxAsync();
        }
        catch (Exception error) { ConnectionStatus.Text = error.Message; }
    }

    /** Accept New Key: the held keys become the pin, and the copies held for this member go (docs/group-chats.md §4.2). */
    private async Task AcceptGroupMemberKeyAsync(string accountId)
    {
        if (_contacts.FirstOrDefault(contact => contact.AccountId == accountId && contact.Kind != "group") is { PendingKeys: { } rosterPending })
            await _localStore.AcceptPendingKeysAsync(accountId, expected: rosterPending);
        if (_wePins.TryGetValue(accountId, out var pin) && pin.PendingKeys is { } pending)
        {
            Facts.KeyChains.AcceptConflict(accountId, pending.SigningPublicKey); // docs/client.md "Retired keys": the chain set aside comes with it.
            pin = pin with { SigningPublicKey = pending.SigningPublicKey ?? pin.SigningPublicKey, EncryptionPublicKey = pending.EncryptionPublicKey,
                KeyBundle = pending.KeyBundle, PendingKeys = null, KeysVerifiedAt = null };
            _wePins[accountId] = pin;
            await _localStore.SetWeDataAsync("pin:" + accountId, JsonSerializer.Serialize(pin));
        }
        await LoadCachedDataAsync();
        UpdateGroupChatState();
        await FlushOutboxAsync();
    }

    // ---- Group Info, the member card and leaving (docs/group-chats.md §6.3) ----

    private async Task ShowGroupInfoAsync(string groupId, string? memberAccountId = null)
    {
        while (GroupOf(groupId) is { } group)
        {
            var action = await GroupInfoDialogAsync(group, memberAccountId);
            memberAccountId = null;
            switch (action.Kind)
            {
                case "leave": await ConfirmLeaveGroupAsync(group); return;
                case "message":
                    if (_contacts.FirstOrDefault(contact => contact.AccountId == action.AccountId) is { } chat) await SelectContactAsync(chat);
                    return;
                case "rename": await RenameGroupAsync(group); break;
                case "add": await ShowGroupPickerAsync(group); break;
                case "remove": await ConfirmRemoveFromGroupAsync(group, action.AccountId!); break;
                case "archive": await ConfirmArchiveGroupAsync(group, archive: true); break;
                case "unarchive": await ConfirmArchiveGroupAsync(group, archive: false); break;
                default:
                    if (_selectedContact?.AccountId == groupId) UpdateGroupChatState();
                    return;
            }
        }
    }

    /** The Group Info dialog; a member card opens inside it. Returns what was chosen that needs a dialog of its own. */
    private async Task<(string? Kind, string? AccountId)> GroupInfoDialogAsync(TaoStoredGroup group, string? openMember)
    {
        var own = _publicIdentity!.AccountId;
        var manages = _groupsManager && group.Document.AdminAccountId == own;
        (string? Kind, string? AccountId) result = (null, null);
        ContentDialog? dialog = null;
        var root = new StackPanel { Spacing = 10, MinWidth = 360 };
        var scroller = new ScrollViewer { Content = root, MaxHeight = 520 };

        void Choose(string kind, string? accountId = null) { result = (kind, accountId); dialog?.Hide(); }

        StackPanel MainView()
        {
            var panel = new StackPanel { Spacing = 10 };
            var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12 };
            header.Children.Add(new Border
            {
                Width = 56, Height = 56, CornerRadius = new CornerRadius(28), Background = TaoContactViewModel.GroupBrush(group.GroupId),
                Child = new FontIcon { Glyph = "", FontSize = 24, Foreground = new SolidColorBrush(Colors.White) },
            });
            var titles = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Spacing = 2 };
            titles.Children.Add(new TextBlock { Text = group.Title, FontSize = 18, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap });
            var count = group.Membership.Members.Count + (group.Membership.BotAccountId is null ? 0 : 1);
            titles.Children.Add(new TextBlock { Text = TaoText.Count("group_members", count) + (group.Archived ? " · " + TaoText.Get("group_archived_mark") : ""), Opacity = 0.7 });
            header.Children.Add(titles);
            panel.Children.Add(header);
            AddNotificationsRow(panel, group.GroupId);
            if (_contacts.FirstOrDefault(contact => contact.AccountId == group.GroupId) is { } row)
            {
                var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
                var pin = new Button { Content = TaoText.Get(row.IsPinned ? "group_unpin_chat" : "group_pin_chat") };
                pin.Click += async (_, _) => { try { await ToggleChatPinAsync(row); pin.Content = TaoText.Get(row.IsPinned ? "group_unpin_chat" : "group_pin_chat"); } catch (Exception error) { ConnectionStatus.Text = error.Message; } };
                var unread = new Button { Content = TaoText.Get(row.UnreadCount > 0 ? "group_mark_read" : "group_mark_unread") };
                unread.Click += async (_, _) => { try { await ToggleGroupUnreadAsync(row); unread.Content = TaoText.Get(row.UnreadCount > 0 ? "group_mark_read" : "group_mark_unread"); } catch (Exception error) { ConnectionStatus.Text = error.Message; } };
                buttons.Children.Add(pin); buttons.Children.Add(unread);
                panel.Children.Add(buttons);
            }
            panel.Children.Add(new TextBlock { Text = TaoText.Get("group_managed_by", GroupMemberName(group, group.Document.AdminAccountId)), TextWrapping = TextWrapping.Wrap });
            if (_groupsAdmin is { } serverAdmin && serverAdmin.AccountId != group.Document.AdminAccountId)
            {
                var serverAdminName = !string.IsNullOrWhiteSpace(serverAdmin.DisplayName) ? serverAdmin.DisplayName! : GroupMemberName(group, serverAdmin.AccountId);
                panel.Children.Add(new TextBlock { Text = TaoText.Get("group_frozen", serverAdminName, GroupMemberName(group, group.Document.AdminAccountId)), Opacity = 0.85, TextWrapping = TextWrapping.Wrap });
            }
            if (manages && !group.Document.People.Contains(own)) panel.Children.Add(new TextBlock { Text = TaoText.Get("group_not_in_it"), Opacity = 0.7, TextWrapping = TextWrapping.Wrap });
            if (manages)
            {
                var rename = new Button { Content = TaoText.Get("group_rename") };
                rename.Click += (_, _) => Choose("rename");
                panel.Children.Add(rename);
            }
            panel.Children.Add(new TextBlock { Text = TaoText.Get("group_members_section"), FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 6, 0, 0) });
            var accounts = group.Membership.BotAccountId is { } bot ? new List<string> { bot } : [];
            accounts.AddRange(group.Membership.Members.OrderBy(id => id == own ? 0 : 1).ThenBy(id => GroupMemberName(group, id), StringComparer.CurrentCultureIgnoreCase));
            foreach (var accountId in accounts)
            {
                var line = new Grid { ColumnSpacing = 8 };
                line.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                line.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                var open = new Button { HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left, Background = new SolidColorBrush(Colors.Transparent) };
                var text = new StackPanel { Spacing = 1 };
                var isBot = accountId == group.Bot;
                var name = GroupMemberName(group, accountId);
                var badges = new List<string>();
                if (isBot) badges.Add(TaoText.Get("group_bot"));
                if (group.Frozen.Contains(accountId)) badges.Add(TaoText.Get("frozen_contact_badge"));
                if (accountId != own && GroupMemberKeys(accountId).VerifiedAt is not null) badges.Add("✓");
                if (accountId != own && GroupMemberKeys(accountId).Pending is not null) badges.Add("⚠"); // A held key (docs/client-ui.md §4.17.2).
                text.Children.Add(new TextBlock { Text = badges.Count == 0 ? name : $"{name} · {string.Join(" · ", badges)}", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
                text.Children.Add(new TextBlock { Text = accountId.Length > 12 ? accountId[..12] + "…" : accountId, FontSize = 11, Opacity = 0.6 });
                if (isBot) text.Children.Add(new TextBlock { Text = TaoText.Get("group_bot_caption"), FontSize = 11, Opacity = 0.7, TextWrapping = TextWrapping.Wrap });
                open.Content = text;
                open.Click += (_, _) => { ShowMember(accountId); };
                line.Children.Add(open);
                if (manages && accountId != own) // The admin does not take itself out (docs/group-chats.md §6.3).
                {
                    var remove = new Button { Content = TaoText.Get("group_remove") };
                    remove.Click += (_, _) => Choose("remove", accountId);
                    Grid.SetColumn(remove, 1);
                    line.Children.Add(remove);
                }
                panel.Children.Add(line);
            }
            if (manages && !group.Archived)
            {
                var add = new Button { Content = TaoText.Get("group_add_members") };
                add.Click += (_, _) => Choose("add");
                panel.Children.Add(add);
            }
            if (manages)
            {
                var archive = new Button { Content = TaoText.Get(group.Archived ? "group_unarchive" : "group_archive") };
                archive.Click += (_, _) => Choose(group.Archived ? "unarchive" : "archive");
                panel.Children.Add(archive);
            }
            if (group.Member && group.Document.AdminAccountId != own)
            {
                var leave = new Button { Content = TaoText.Get("group_leave"), Margin = new Thickness(0, 8, 0, 0) };
                leave.Click += (_, _) => Choose("leave");
                panel.Children.Add(leave);
            }
            return panel;
        }

        void ShowMain() { root.Children.Clear(); root.Children.Add(MainView()); }

        // The member card (docs/group-chats.md §4.2): name, account id, safety code and Baukode, verified, a held key, Message.
        bool ShowMember(string accountId)
        {
            root.Children.Clear();
            var back = new Button { Content = TaoText.Get("group_back") };
            back.Click += (_, _) => ShowMain();
            root.Children.Add(back);
            root.Children.Add(new TextBlock { Text = GroupMemberName(group, accountId), FontSize = 18, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap });
            root.Children.Add(new TextBox { Header = TaoText.Get("account_id"), Text = accountId, IsReadOnly = true, TextWrapping = TextWrapping.Wrap });
            if (accountId == group.Bot) root.Children.Add(new TextBlock { Text = TaoText.Get("group_bot_caption"), Opacity = 0.7, TextWrapping = TextWrapping.Wrap });
            if (accountId == own) return true;
            var keys = GroupMemberKeys(accountId);
            if (keys.SigningKey is { Length: > 0 } signing && keys.EncryptionKey is { Length: > 0 } encryption
                && TaoCore.SafetyCode(_publicIdentity.SigningPublicKey, _publicIdentity.EncryptionPublicKey, signing, encryption) is { } digits)
            {
                root.Children.Add(new TextBox { Header = TaoText.Get("group_safety_code"), Text = TaoKeyPinning.Formatted(digits), IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap });
                root.Children.Add(new TextBlock { Text = TaoText.Get("group_safety_hint"), Opacity = 0.7, TextWrapping = TextWrapping.Wrap });
                var baukode = new ContentControl();
                root.Children.Add(baukode);
                _ = LoadBaukodeAsync();
                async Task LoadBaukodeAsync()
                {
                    try { baukode.Content = await CodeImageAsync(TaoKeyPinning.Link(own, accountId, digits), LargeCodeSize); } catch (Exception) { }
                }
                var verify = new Button { Content = TaoText.Get(keys.VerifiedAt is null ? "group_mark_verified" : "group_unmark_verified") };
                verify.Click += async (_, _) =>
                {
                    try { await ToggleGroupMemberVerifiedAsync(accountId); ShowMember(accountId); }
                    catch (Exception error) { ConnectionStatus.Text = error.Message; }
                };
                root.Children.Add(verify);
            }
            if (keys.Pending is not null)
            {
                root.Children.Add(new TextBlock { Text = TaoText.Get("group_key_banner", GroupMemberName(group, accountId)), TextWrapping = TextWrapping.Wrap });
                var accept = new Button { Content = TaoText.Get("group_accept_key") };
                accept.Click += async (_, _) =>
                {
                    try { await AcceptGroupMemberKeyAsync(accountId); ShowMember(accountId); }
                    catch (Exception error) { ConnectionStatus.Text = error.Message; }
                };
                root.Children.Add(accept);
            }
            if (_contacts.Any(contact => contact.AccountId == accountId && contact.Kind != "group"))
            {
                var message = new Button { Content = TaoText.Get("group_write_member") };
                message.Click += (_, _) => Choose("message", accountId);
                root.Children.Add(message);
            }
            if (manages && accountId != own)
            {
                var remove = new Button { Content = TaoText.Get("group_remove") };
                remove.Click += (_, _) => Choose("remove", accountId);
                root.Children.Add(remove);
            }
            return true;
        }

        if (openMember is not null && (group.Document.Lists(openMember) || openMember == group.Document.AdminAccountId)) ShowMember(openMember);
        else ShowMain();
        dialog = new ContentDialog { Title = TaoText.Get("group_info"), Content = scroller, CloseButtonText = TaoText.Get("group_close"), XamlRoot = XamlRoot };
        await dialog.ShowAsync();
        return result;
    }

    private async Task ToggleGroupMemberVerifiedAsync(string accountId)
    {
        var verifiedAt = GroupMemberKeys(accountId).VerifiedAt is null ? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() : (long?)null;
        if (_wePins.TryGetValue(accountId, out var pin))
        {
            _wePins[accountId] = pin with { KeysVerifiedAt = verifiedAt };
            await _localStore.SetWeDataAsync("pin:" + accountId, JsonSerializer.Serialize(_wePins[accountId]));
        }
        if (_contacts.Any(contact => contact.AccountId == accountId && contact.Kind != "group"))
        {
            await _localStore.SetKeysVerifiedAsync(accountId, verifiedAt is not null);
            await LoadCachedDataAsync();
        }
    }

    private async Task ToggleGroupUnreadAsync(TaoContactViewModel row)
    {
        var unread = row.UnreadCount == 0;
        var position = await _localStore.GetLatestServerSequenceAsync(row.AccountId) ?? 0;
        await _localStore.ApplyReadPositionAsync(row.AccountId, position, unread);
        _pendingReadReports[row.AccountId] = (position, unread);
        ScheduleReadReport();
        await RefreshUnreadAsync();
    }

    /** Leave Group…: sign the statement, POST it, and take the chat off this PC (siblings see it in GET /v1/groups). */
    private async Task ConfirmLeaveGroupAsync(TaoStoredGroup group)
    {
        if (await new ContentDialog
        {
            Title = TaoText.Get("group_leave_title", group.Title), Content = new TextBlock { Text = TaoText.Get("group_leave_body"), TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = TaoText.Get("group_leave_button"), CloseButtonText = TaoText.Get("group_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
        }.ShowAsync() != ContentDialogResult.Primary) return;
        try
        {
            EnsureServerClient();
            for (var attempt = 0; ; attempt++)
            {
                var current = GroupOf(group.GroupId) ?? group;
                var statement = TaoGroups.SignLeave(_identity!, current.GroupId, current.Document.Revision, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                try { await _server!.LeaveGroupAsync(statement); break; }
                catch (HttpRequestException error) when (error.StatusCode == HttpStatusCode.Conflict && attempt < 2) { await RefreshGroupsAsync(force: true); }
            }
            var left = (GroupOf(group.GroupId) ?? group) with { Left = true, Member = false };
            _groups[group.GroupId] = left;
            await _localStore.SetGroupDataAsync(GroupKey(group.GroupId), JsonSerializer.Serialize(left, GroupJson));
            await ForgetGroupChatAsync(group.GroupId);
            ConnectionStatus.Text = TaoText.Get("group_left", group.Title);
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("group_leave_failed", error.Message); }
    }

    // ---- the admin (docs/group-chats.md §6.4) ----

    /**
     * Issues the next revision of a group this account administers: <paramref name="change"/> over the latest one, without
     * the accounts that left against it or were deleted; a 409 reads the group again and retries.
     */
    private async Task IssueGroupRevisionAsync(string groupId, Func<TaoGroupDocument, TaoGroupDocument> change, IReadOnlyList<string>? readd = null)
    {
        EnsureServerClient();
        for (var attempt = 0; ; attempt++)
        {
            var group = GroupOf(groupId) ?? throw new InvalidOperationException("group not found");
            var gone = group.Leaves.Where(leave => leave.Revision == group.Document.Revision).Select(leave => leave.AccountId)
                .Concat(group.Deleted).Where(id => readd?.Contains(id) != true).ToHashSet(StringComparer.Ordinal);
            var next = TaoGroups.Next(group.Document, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
            next = next with { Members = next.People.Where(id => !gone.Contains(id)).ToList(), BotAccountId = next.Bot is { } bot && !gone.Contains(bot) ? bot : null };
            var signed = TaoGroups.Sign(_identity!, change(next));
            try
            {
                await _server!.PutGroupAsync(signed, readd);
                break;
            }
            catch (HttpRequestException error) when (error.StatusCode == HttpStatusCode.Conflict && attempt < 2)
            {
                await RefreshGroupsAsync(force: true);
            }
        }
        await RefreshGroupsAsync(force: true);
    }

    /** The admin's client drops leavers and deleted accounts by itself (docs/group-chats.md §6.2). */
    private async Task IssueAdminCleanupAsync()
    {
        if (_groupCleanupRunning || _publicIdentity is null) return;
        _groupCleanupRunning = true;
        try
        {
            foreach (var group in _groups.Values.Where(group => group.Document.AdminAccountId == _publicIdentity.AccountId).ToList())
            {
                if (TaoGroups.Cleanup(group, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()) is null) continue;
                try { await IssueGroupRevisionAsync(group.GroupId, document => document); }
                catch (Exception error) { ConnectionStatus.Text = TaoText.Get("group_change_failed", error.Message); }
            }
        }
        finally { _groupCleanupRunning = false; }
    }

    private async Task RenameGroupAsync(TaoStoredGroup group)
    {
        var box = new TextBox { Header = TaoText.Get("group_name"), Text = group.Title, MaxLength = 120 };
        var dialog = new ContentDialog
        {
            Title = TaoText.Get("group_rename_title"), Content = box, PrimaryButtonText = TaoText.Get("group_save"), CloseButtonText = TaoText.Get("group_cancel"),
            DefaultButton = ContentDialogButton.Primary, XamlRoot = XamlRoot
        };
        box.TextChanged += (_, _) => dialog.IsPrimaryButtonEnabled = TaoGroups.IsValidTitle(box.Text) && box.Text.Trim() != group.Title;
        dialog.IsPrimaryButtonEnabled = false;
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        try { await IssueGroupRevisionAsync(group.GroupId, document => document with { Title = box.Text.Trim() }); }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("group_change_failed", error.Message); }
    }

    private async Task ConfirmRemoveFromGroupAsync(TaoStoredGroup group, string accountId)
    {
        if (await new ContentDialog
        {
            Title = TaoText.Get("group_remove_title", GroupMemberName(group, accountId), group.Title),
            Content = new TextBlock { Text = TaoText.Get("group_remove_body"), TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = TaoText.Get("group_remove_button"), CloseButtonText = TaoText.Get("group_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
        }.ShowAsync() != ContentDialogResult.Primary) return;
        try
        {
            await IssueGroupRevisionAsync(group.GroupId, document => document with
            {
                Members = document.People.Where(id => id != accountId).ToList(),
                BotAccountId = document.Bot == accountId ? null : document.Bot,
                // A group that is not archived keeps a person: removing the last one archives it.
                Archived = document.Archived || document.People.All(id => id == accountId),
            });
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("group_change_failed", error.Message); }
    }

    private async Task ConfirmArchiveGroupAsync(TaoStoredGroup group, bool archive)
    {
        if (archive && await new ContentDialog
        {
            Title = TaoText.Get("group_archive_title", group.Title), Content = new TextBlock { Text = TaoText.Get("group_archive_body"), TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = TaoText.Get("group_archive_button"), CloseButtonText = TaoText.Get("group_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
        }.ShowAsync() != ContentDialogResult.Primary) return;
        try { await IssueGroupRevisionAsync(group.GroupId, document => document with { Archived = archive }); }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("group_change_failed", error.Message); }
    }

    private async void NewGroup_Click(object sender, RoutedEventArgs args)
    {
        try { await ShowGroupPickerAsync(null); }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("group_create_failed", error.Message); }
    }

    /**
     * New Group (and Add Members… with <paramref name="group"/>): the server's people, You first, the guests of the outer
     * circle marked, the group bot when the server names one; Create needs a title and a person.
     */
    private async Task ShowGroupPickerAsync(TaoStoredGroup? group)
    {
        EnsureServerClient();
        var own = _publicIdentity!.AccountId;
        var technicalIds = _contacts.Where(contact => contact.Technical).Select(contact => contact.AccountId).ToHashSet(StringComparer.Ordinal);
        var people = (await _server!.GetServerPeopleAsync()).Where(person => !technicalIds.Contains(person.AccountId)).ToList();
        TaoGroupMember? bot = null;
        try { bot = await _server.GetGroupBotAsync(); } catch (Exception) { }
        var current = group?.Document.People.ToHashSet(StringComparer.Ordinal) ?? [];
        var title = new TextBox { Header = TaoText.Get("group_name"), MaxLength = 120, Visibility = group is null ? Visibility.Visible : Visibility.Collapsed };
        var search = new TextBox { PlaceholderText = TaoText.Get("group_search") };
        var footer = new TextBlock { Opacity = 0.7 };
        var list = new StackPanel { Spacing = 2 };
        var boxes = new List<(CheckBox Box, string AccountId, string Name)>();
        CheckBox? botBox = null;
        ContentDialog? dialog = null;

        void Update()
        {
            var selected = boxes.Count(entry => entry.Box.IsChecked == true && !current.Contains(entry.AccountId)) + (botBox?.IsChecked == true && group?.Bot is null ? 1 : 0);
            footer.Text = TaoText.Get("group_selected", group is null ? boxes.Count(entry => entry.Box.IsChecked == true) + (botBox?.IsChecked == true ? 1 : 0) : selected);
            if (dialog is null) return;
            dialog.IsPrimaryButtonEnabled = group is null
                ? TaoGroups.IsValidTitle(title.Text) && boxes.Any(entry => entry.Box.IsChecked == true)
                : selected > 0;
        }

        void Section(string header, IEnumerable<(string AccountId, string Name, string? Badge)> accounts)
        {
            var entries = accounts.ToList();
            if (entries.Count == 0) return;
            list.Children.Add(new TextBlock { Text = header, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 8, 0, 2) });
            foreach (var (accountId, name, badge) in entries)
            {
                var already = current.Contains(accountId);
                var box = new CheckBox { Content = badge is null ? name : $"{name} · {badge}", IsChecked = already || (group is null && accountId == own), IsEnabled = !already };
                box.Checked += (_, _) => Update();
                box.Unchecked += (_, _) => Update();
                boxes.Add((box, accountId, name));
                list.Children.Add(box);
            }
        }

        var me = people.FirstOrDefault(person => person.AccountId == own);
        Section(TaoText.Get("group_you"), [(own, me.Name ?? TaoText.Get("group_you"), null)]);
        Section(TaoText.Get("group_people"), people.Where(person => person.AccountId != own && person.Circle != "outer").OrderBy(person => person.Name, StringComparer.CurrentCultureIgnoreCase)
            .Select(person => (person.AccountId, person.Name, (string?)null)));
        Section(TaoText.Get("group_guests"), people.Where(person => person.AccountId != own && person.Circle == "outer").OrderBy(person => person.Name, StringComparer.CurrentCultureIgnoreCase)
            .Select(person => (person.AccountId, person.Name, (string?)TaoText.Get("group_guest_badge"))));
        if (bot is not null)
        {
            list.Children.Add(new TextBlock { Text = TaoText.Get("group_bot"), FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 8, 0, 2) });
            var already = group?.Bot == bot.AccountId;
            botBox = new CheckBox { Content = string.IsNullOrWhiteSpace(bot.DisplayName) ? bot.AccountId : bot.DisplayName, IsChecked = already, IsEnabled = !already };
            botBox.Checked += (_, _) => Update();
            botBox.Unchecked += (_, _) => Update();
            list.Children.Add(botBox);
            list.Children.Add(new TextBlock { Text = TaoText.Get("group_bot_caption"), FontSize = 11, Opacity = 0.7, TextWrapping = TextWrapping.Wrap });
        }
        search.TextChanged += (_, _) =>
        {
            var query = search.Text.Trim();
            foreach (var (box, accountId, name) in boxes)
                box.Visibility = query.Length == 0 || name.Contains(query, StringComparison.CurrentCultureIgnoreCase) || accountId.Contains(query, StringComparison.Ordinal)
                    ? Visibility.Visible : Visibility.Collapsed;
        };
        title.TextChanged += (_, _) => Update();
        var panel = new StackPanel { Spacing = 8, MinWidth = 400 };
        panel.Children.Add(title); panel.Children.Add(search);
        panel.Children.Add(new ScrollViewer { Content = list, MaxHeight = 360 });
        panel.Children.Add(footer);
        dialog = new ContentDialog
        {
            Title = group is null ? TaoText.Get("group_new") : TaoText.Get("group_add_members").TrimEnd('…'),
            Content = panel, PrimaryButtonText = TaoText.Get(group is null ? "group_create" : "group_add"), CloseButtonText = TaoText.Get("group_cancel"),
            DefaultButton = ContentDialogButton.Primary, XamlRoot = XamlRoot
        };
        Update();
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        var picked = boxes.Where(entry => entry.Box.IsChecked == true).Select(entry => entry.AccountId).ToList();
        var withBot = botBox?.IsChecked == true ? bot!.AccountId : null;
        if (group is null)
        {
            try
            {
                var document = TaoGroups.Sign(_identity!, TaoGroups.First(own, title.Text, picked, withBot, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));
                await _server.PutGroupAsync(document);
                await RefreshGroupsAsync(force: true);
                if (_contacts.FirstOrDefault(contact => contact.AccountId == document.GroupId) is { } chat) await SelectContactAsync(chat);
                else await ShowGroupInfoAsync(document.GroupId);
            }
            catch (Exception error) { ConnectionStatus.Text = TaoText.Get("group_create_failed", error.Message); }
            return;
        }
        var added = picked.Where(id => !current.Contains(id)).ToList();
        // A member who left against the latest revision comes back only when named in readd (docs/protocol.md "Changing a group").
        var readd = added.Where(id => group.Leaves.Any(leave => leave.AccountId == id)).ToList();
        try
        {
            await IssueGroupRevisionAsync(group.GroupId, document => document with
            {
                Members = document.People.Concat(added).Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal).ToList(),
                BotAccountId = withBot ?? document.Bot,
            }, readd);
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("group_change_failed", error.Message); }
    }

    /** Settings › Groups (the admin): every group of the server, archived ones and those it is not in among them. */
    private async Task ShowGroupsSettingsAsync()
    {
        try { await RefreshGroupsAsync(); } catch (Exception) { /* The kept list is shown. */ }
        var panel = new StackPanel { Spacing = 6, MinWidth = 360 };
        string? open = null;
        ContentDialog? dialog = null;
        if (_groups.Count == 0) panel.Children.Add(new TextBlock { Text = TaoText.Get("group_settings_empty"), Opacity = 0.7 });
        foreach (var group in _groups.Values.Where(group => !group.Left).OrderBy(group => group.Title, StringComparer.CurrentCultureIgnoreCase))
        {
            var count = group.Membership.Members.Count + (group.Membership.BotAccountId is null ? 0 : 1);
            var waiting = _groupsAdmin is { } sa && sa.AccountId != group.Document.AdminAccountId;
            var marks = (group.Archived ? " · " + TaoText.Get("group_archived_mark") : "")
                + (waiting ? " · " + TaoText.Get("group_waiting_for_hand_over") : "");
            var button = new Button
            {
                HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left,
                Content = $"{group.Title}\n{TaoText.Count("group_members", count)}{marks}",
            };
            button.Click += (_, _) => { open = group.GroupId; dialog?.Hide(); };
            panel.Children.Add(button);
        }
        var create = new Button { Content = TaoText.Get("group_new") };
        var createNew = false;
        create.Click += (_, _) => { createNew = true; dialog?.Hide(); };
        panel.Children.Add(create);
        dialog = new ContentDialog { Title = TaoText.Get("group_settings"), Content = new ScrollViewer { Content = panel, MaxHeight = 480 }, CloseButtonText = TaoText.Get("group_close"), XamlRoot = XamlRoot };
        await dialog.ShowAsync();
        if (open is not null) await ShowGroupInfoAsync(open);
        if (createNew) await ShowGroupPickerAsync(null);
    }

    /** Whether the inbox's groups_revision says the groups changed since they were read. */
    private bool GroupsMovedOn(long? revision) => _supportsGroups && revision is { } value && value > _groupsRevision;

    // ---- Handing over to a new admin (docs/protocol.md "Handing over to a new admin") ----

    private void PlanHandOver()
    {
        if (_handOverAsked || _publicIdentity is null || _identity is null) return;
        var own = _publicIdentity.AccountId;
        var newAdmin = _groupsAdmin?.AccountId ?? _weServerAdmin;
        if (string.IsNullOrEmpty(newAdmin) || newAdmin == own) return;
        var now = Facts.Clock.NowMillis();
        var pendingGroups = _handOverGroups
            .Select(GroupOf).OfType<TaoStoredGroup>()
            .Where(group => group.Document.AdminAccountId == own && TaoGroups.PrepareGroupHandOver(group, newAdmin, now) is not null)
            .OrderBy(group => group.Title, StringComparer.CurrentCultureIgnoreCase)
            .ToList();
        var we = _weHandOver && _we.Document?.AdminAccountId == own;
        if (pendingGroups.Count == 0 && !we) return;
        var questionId = $"{newAdmin}:{string.Join(",", pendingGroups.Select(g => g.GroupId))}:{we}";
        if (questionId == _handOverDeclined) return;
        var newAdminName = !string.IsNullOrWhiteSpace(_groupsAdmin?.DisplayName)
            ? _groupsAdmin.DisplayName!
            : _fetchedDisplayNames.GetValueOrDefault(newAdmin);
        var adminLine = string.IsNullOrWhiteSpace(newAdminName) ? TaoWe.Short(newAdmin) : $"{newAdminName} ({TaoWe.Short(newAdmin)})";
        var chatParts = new List<string>();
        if (we) chatParts.Add("We");
        chatParts.AddRange(pendingGroups.Select(g => $"“{g.Title}”"));
        _ = AskHandOverAsync(questionId, newAdmin, adminLine, string.Join(", ", chatParts), pendingGroups.Select(g => g.GroupId).ToList(), we);
    }

    private async Task AskHandOverAsync(string questionId, string newAdmin, string adminLine, string chats, List<string> groupIds, bool we)
    {
        _handOverAsked = true;
        try
        {
            await ShownAsync();
            var answer = await new ContentDialog
            {
                Title = TaoText.Get("hand_over_title"),
                Content = new TextBlock { Text = TaoText.Get("hand_over_message", adminLine, chats), TextWrapping = TextWrapping.Wrap },
                PrimaryButtonText = TaoText.Get("hand_over_confirm"),
                CloseButtonText = TaoText.Get("we_sign_not_now"),
                DefaultButton = ContentDialogButton.Close,
                XamlRoot = XamlRoot,
            }.ShowAsync();
            if (answer == ContentDialogResult.Primary) await ExecuteHandOverAsync(newAdmin, adminLine, groupIds, we);
            else _handOverDeclined = questionId;
        }
        catch (Exception) { /* Another dialog is open: the next poll asks again. */ }
        finally { _handOverAsked = false; }
    }

    private async Task ExecuteHandOverAsync(string newAdmin, string adminLine, IReadOnlyList<string> groupIds, bool we)
    {
        string? failure = null;
        EnsureServerClient();
        var now = Facts.Clock.NowMillis();
        foreach (var groupId in groupIds)
        {
            if (GroupOf(groupId) is not { } group) continue;
            if (TaoGroups.PrepareGroupHandOver(group, newAdmin, now) is not { } prepared) continue;
            try
            {
                var signed = TaoGroups.SignHandOver(_identity!, prepared, group.Document);
                await _server!.PutGroupAsync(signed);
            }
            catch (Exception error) { failure = TaoBrokerError.Of(error) ?? error.Message; }
        }
        if (we && _we.Document is { } applied)
        {
            try
            {
                var prepared = TaoGroups.PrepareWeHandOver(applied, _we, newAdmin, now);
                var signed = TaoGroups.SignHandOver(_identity!, prepared, applied);
                await _server!.PutWeDocumentAsync(signed);
                await RefreshWeAsync(signs: false);
            }
            catch (Exception error) { failure = TaoBrokerError.Of(error) ?? error.Message; }
        }
        try { await RefreshGroupsAsync(force: true); } catch (Exception) { }
        ConnectionStatus.Text = failure is not null
            ? TaoText.Get("hand_over_failed", failure)
            : TaoText.Get("activity_handed_over", adminLine);
    }
}
