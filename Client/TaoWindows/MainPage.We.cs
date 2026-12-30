using System.Net;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

public sealed partial class MainPage
{
    private TaoWeState _we = new(false, []);
    private bool _supportsWe;
    private bool _weKeysBlocked;
    private readonly Dictionary<string, TaoContact> _wePins = [];
    private readonly Dictionary<string, string> _weAuthors = [];
    private static readonly TaoContact WeContact = new(TaoWe.ChatId, "We", "", "", "system");
    // docs/client.md "We's signed member list": the admin's question put off (asked again when the list changes), one open at
    // a time, one signing at a time, and the refusals already said.
    private string? _weSigningDeclined;
    private bool _weSigningAsked;
    private bool _weSigning;
    private readonly HashSet<string> _weRefusals = new(StringComparer.Ordinal);
    private List<TaoGroupRevision> _weRevisions = [];
    private string? _weServerAdmin;

    private async Task RefreshWeAsync() => await RefreshWeAsync(signs: true);

    private async Task RefreshWeAsync(bool signs)
    {
        if (!_supportsWe) { _we = new(false, []); return; }
        var wasMember = _we.Member;
        var offered = await _server!.GetWeAsync();
        var (document, refused) = await CheckWeDocumentAsync(offered);
        _weKeysBlocked = false;
        var effective = new List<TaoWeMember>();
        var contacts = (await _localStore.GetContactsAsync()).ToDictionary(contact => contact.AccountId);
        foreach (var member in offered.Members)
        {
            if (member.AccountId == _publicIdentity?.AccountId && (member.EncryptionPublicKey != _publicIdentity.EncryptionPublicKey
                || member.SigningPublicKey != _publicIdentity.SigningPublicKey)) { _weKeysBlocked = true; continue; }
            _wePins.TryGetValue(member.AccountId, out var pinned);
            if (contacts.TryGetValue(member.AccountId, out var rosterPin)) pinned = rosterPin;
            var decision = TaoKeyPinning.Decide(pinned, member.AccountId, member.SigningPublicKey, member.EncryptionPublicKey, member.KeyBundle,
                DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), bundleRequired: member.AccountId == _publicIdentity?.AccountId ? false : null, facts: Facts);
            if (decision is TaoKeyPinning.Decision.Apply apply)
                pinned = new TaoContact(member.AccountId, string.IsNullOrWhiteSpace(member.DisplayName) ? member.AccountId : member.DisplayName, apply.EncryptionPublicKey,
                    apply.SigningPublicKey, "person", KeyBundle: apply.KeyBundle, KeysVerifiedAt: pinned?.KeysVerifiedAt);
            else if (decision is TaoKeyPinning.Decision.Hold hold && pinned is not null)
                pinned = pinned with { PendingKeys = hold.Pending };
            // No signed key yet — pinned with sending paused, as a held key is.
            else if (decision is TaoKeyPinning.Decision.Unsigned unsigned)
                pinned = new TaoContact(member.AccountId, string.IsNullOrWhiteSpace(member.DisplayName) ? member.AccountId : member.DisplayName, unsigned.EncryptionPublicKey,
                    unsigned.SigningPublicKey, "person", PendingKeys: unsigned.Pending, KeysVerifiedAt: pinned?.PendingKeys?.Unsigned == true ? pinned.KeysVerifiedAt : null);
            else { _weKeysBlocked = true; continue; }
            _weKeysBlocked |= pinned.PendingKeys is not null;
            _wePins[member.AccountId] = pinned;
            await _localStore.SetWeDataAsync("pin:" + member.AccountId, JsonSerializer.Serialize(pinned));
            effective.Add(member with { DisplayName = pinned.DisplayName, SigningPublicKey = pinned.SigningPublicKey, EncryptionPublicKey = pinned.EncryptionPublicKey, KeyBundle = pinned.KeyBundle });
        }
        _we = offered with { Members = effective, Document = document, DocumentRefused = refused, Admin = null, List = null };
        await _localStore.SetWeDataAsync("keys-blocked", _weKeysBlocked ? "true" : "false");
        await _localStore.SetWeDataAsync("members", JsonSerializer.Serialize(_we));
        if (_selectedContact?.AccountId == TaoWe.ChatId)
        {
            ChatSubtitle.Text = _we.Member ? (_weKeysBlocked ? TaoText.Get("we_member_key_changed") : TaoText.Count("we_members", _we.Members.Count)) : TaoText.Get("we_not_member");
            if (!_we.Member || _weKeysBlocked)
                ComposerBox.IsEnabled = SendButton.IsEnabled = RecordVoiceButton.IsEnabled = ThreadComposerBox.IsEnabled = ThreadSendButton.IsEnabled = false;
        }
        if (wasMember != _we.Member) await LoadCachedDataAsync();
        if (signs && offered.Manager && offered.List is { } list) PlanWeSigning(list);
        _weHandOver = offered.HandOver;
        PlanHandOver();
        // docs/protocol.md "The chat's revision in a payload": the copies held for a list judged anew.
        await ReleaseHeldCopiesAsync();
    }

    /**
     * The list the admin signed (docs/client.md "We's signed member list", docs/protocol.md "Handing over to a new admin"),
     * checked by the group rules and hand-over against the one applied here, with the server admin pinned as groups pin it;
     * reads GET /v1/we/revisions when the list is new or the chain is missing.
     */
    private async Task<(TaoGroupDocument? Document, bool Refused)> CheckWeDocumentAsync(TaoWeState offered)
    {
        if (offered.Admin is { } admin) Facts.KeyChains.Register(admin.AccountId, admin.KeyChain?.GetRawText());
        IReadOnlyList<TaoGroupRevision>? chain = null;
        if (offered.Document is { GroupId: TaoWe.ChatId } offeredDoc
            && (offeredDoc != _we.Document || !_weRevisions.Any(record => record.Document.Revision == offeredDoc.Revision)))
        {
            try { chain = await _server!.GetWeRevisionsAsync(); }
            catch (Exception) { /* Without the chain, the single document is still checked against what is applied. */ }
        }
        var signers = new Dictionary<string, TaoGroupSigner>(StringComparer.Ordinal)
        {
            [_publicIdentity!.AccountId] = new(_publicIdentity.SigningPublicKey, Facts.KeyChains.Chain(_publicIdentity.AccountId)?.Json),
        };
        if (offered.Admin is { SigningPublicKey: { Length: > 0 } key }) signers[offered.Admin.AccountId] = new(key, Facts.KeyChains.Chain(offered.Admin.AccountId)?.Json);
        var needed = new HashSet<string>(StringComparer.Ordinal);
        if (offered.Document?.AdminAccountId is { Length: > 0 } docAdmin) needed.Add(docAdmin);
        if (_we.Document?.AdminAccountId is { Length: > 0 } prevAdmin) needed.Add(prevAdmin);
        foreach (var record in chain ?? []) needed.Add(record.Document.AdminAccountId);
        foreach (var signer in needed.Where(id => !signers.ContainsKey(id)))
        {
            try
            {
                var profile = await _server!.GetAccountAsync(signer);
                Facts.KeyChains.Register(signer, profile.KeyChain?.GetRawText());
                if (!string.IsNullOrEmpty(profile.SigningPublicKey)) signers[signer] = new(profile.SigningPublicKey, Facts.KeyChains.Chain(signer)?.Json);
                if (!string.IsNullOrWhiteSpace(profile.DisplayName)) _fetchedDisplayNames[signer] = profile.DisplayName;
            }
            catch (Exception) { /* Without the admin's key the list is not taken. */ }
        }
        TaoGroupDocument? document;
        bool refused;
        string? decision;
        var pinFor = offered.Document?.AdminAccountId is { } offeredAdmin && _formerServerAdmins.Contains(offeredAdmin)
            ? offeredAdmin : _groupServerAdmin;
        bool Knows(string id) => string.IsNullOrEmpty(_groupServerAdmin) || id == _groupServerAdmin || _formerServerAdmins.Contains(id);
        // A document the core cannot even read is refused like one that does not verify; the poll goes on.
        try { (document, refused, decision) = TaoWe.Check(offered.Document, _we.Document, pinFor, id => signers.GetValueOrDefault(id), chain, Knows); }
        catch (InvalidOperationException) { (document, refused, decision) = (_we.Document, _we.Document is null, "invalid"); }
        if (decision is not (null or "apply" or "same" or "hand_over") && _weRefusals.Add($"{offered.Document?.Revision}:{decision}"))
            ConnectionStatus.Text = TaoText.Get("we_list_refused", offered.Document?.Revision ?? 0, decision);
        if (document is not null)
        {
            List<TaoGroupRevision>? fresh = null;
            if (chain is not null)
            {
                var normalized = chain.Select(record => record.Document == document && record.AfterSequence == 0
                    ? new TaoGroupRevision(record.Document, offered.AfterSequence) : record).ToList();
                if (normalized.Count == 0) normalized.Add(new TaoGroupRevision(document, offered.AfterSequence));
                fresh = TaoGroups.CheckedChain(TaoWe.ChatId, document, normalized, id => signers.GetValueOrDefault(id));
            }
            var merged = _weRevisions.Concat(fresh ?? [new TaoGroupRevision(document, offered.AfterSequence)])
                .Where(record => record.Document.Revision <= document.Revision)
                .GroupBy(record => record.Document.Revision)
                .Select(group => group.Last())
                .OrderBy(record => record.Document.Revision)
                .ToList();
            _weRevisions = merged;
            await _localStore.SetWeDataAsync("revisions", JsonSerializer.Serialize(_weRevisions));
            if (string.IsNullOrEmpty(_groupServerAdmin))
            {
                _groupServerAdmin = (fresh?.FirstOrDefault()?.Document ?? document).AdminAccountId;
                await _localStore.SetGroupDataAsync("s:server-admin", _groupServerAdmin);
            }
            if (decision == "hand_over")
            {
                (_groupServerAdmin, _formerServerAdmins) = TaoGroups.FollowPin(_groupServerAdmin, _formerServerAdmins, _weRevisions);
                await _localStore.SetGroupDataAsync("s:server-admin", _groupServerAdmin);
                await _localStore.SetGroupDataAsync("s:former-admins", JsonSerializer.Serialize(_formerServerAdmins.OrderBy(id => id, StringComparer.Ordinal).ToList()));
            }
        }
        if (offered.Admin?.AccountId is { Length: > 0 } serverAdmin)
        {
            _weServerAdmin = serverAdmin;
            await _localStore.SetWeDataAsync("server-admin", _weServerAdmin);
            if (!string.IsNullOrWhiteSpace(offered.Admin.DisplayName)) _fetchedDisplayNames[serverAdmin] = offered.Admin.DisplayName!;
        }
        return (document, refused);
    }

    /** The server admin's PC: removals from Server Admin's list are signed at once, additions after the admin's yes. */
    private void PlanWeSigning(IReadOnlyList<TaoWeListEntry> list)
    {
        var plan = TaoWe.Plan(list, _we.Document, _publicIdentity!.AccountId, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        if (plan.Kind == "sign") _ = SignWeAsync(plan.Document!);
        else if (plan.Kind == "ask" && plan.Id != _weSigningDeclined && !_weSigningAsked) _ = AskWeSigningAsync(plan);
    }

    private async Task AskWeSigningAsync(TaoWePlan plan)
    {
        _weSigningAsked = true;
        try
        {
            await ShownAsync();
            var text = TaoText.Get("we_sign_message", TaoWe.Names(plan.Added));
            if (plan.Removed.Count > 0)
                text += "\n" + TaoText.Get("we_sign_removed", string.Join(", ", plan.Removed.Select(id =>
                    _we.Members.FirstOrDefault(member => member.AccountId == id)?.DisplayName ?? _fetchedDisplayNames.GetValueOrDefault(id) ?? TaoWe.Short(id))));
            var answer = await new ContentDialog
            {
                Title = TaoText.Get("we_sign_title"), Content = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap },
                PrimaryButtonText = TaoText.Get("we_sign_confirm"), CloseButtonText = TaoText.Get("we_sign_not_now"),
                DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
            }.ShowAsync();
            if (answer == ContentDialogResult.Primary) await SignWeAsync(plan.Document!);
            else _weSigningDeclined = plan.Id;
        }
        catch (Exception) { /* Another dialog is open: the next poll asks again. */ }
        finally { _weSigningAsked = false; }
    }

    /**
     * Signs and sends the next list of We. When another device of the admin signed first (409), We is read again and what is
     * still owed is signed — unless that now adds someone the admin was not asked about, which the next poll asks.
     */
    private async Task SignWeAsync(TaoGroupDocument document)
    {
        if (_weSigning) return;
        _weSigning = true;
        try
        {
            EnsureServerClient();
            var next = document;
            for (var attempt = 0; ; attempt++)
            {
                try
                {
                    var signed = TaoGroups.Sign(_identity!, next);
                    await _server!.PutWeDocumentAsync(signed);
                    ConnectionStatus.Text = TaoText.Get("we_signed", signed.Revision);
                    break;
                }
                catch (HttpRequestException error) when (error.StatusCode == HttpStatusCode.Conflict && attempt == 0)
                {
                    var offered = await _server!.GetWeAsync();
                    await RefreshWeAsync(signs: false);
                    var plan = TaoWe.Plan(offered.List ?? [], _we.Document, _publicIdentity!.AccountId, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                    if (plan.Kind == "none" || (plan.Kind == "ask" && !plan.Document!.People.SequenceEqual(next.People))) return;
                    next = plan.Document!;
                }
            }
            await RefreshWeAsync(signs: false);
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("we_sign_failed", error.Message); }
        finally { _weSigning = false; }
    }

    private async Task LoadWeCachedAsync()
    {
        var data = await _localStore.GetWeDataAsync("");
        _we = data.TryGetValue("members", out var members) ? JsonSerializer.Deserialize<TaoWeState>(members) ?? new(false, []) : new(false, []);
        _weKeysBlocked = data.GetValueOrDefault("keys-blocked") == "true";
        _weRevisions = data.TryGetValue("revisions", out var revJson)
            ? (JsonSerializer.Deserialize<List<TaoGroupRevision>>(revJson) ?? [])
            : [];
        _weServerAdmin = data.GetValueOrDefault("server-admin");
        _wePins.Clear();
        foreach (var (key, value) in data.Where(pair => pair.Key.StartsWith("pin:", StringComparison.Ordinal)))
            if (JsonSerializer.Deserialize<TaoContact>(value) is { } pin) _wePins[key[4..]] = pin;
        _weAuthors.Clear();
        foreach (var pair in data.Where(pair => pair.Key.StartsWith("author:", StringComparison.Ordinal)))
            _weAuthors[pair.Key[7..]] = pair.Value;
        if (_we.Member || await _localStore.HasMessagesAsync(TaoWe.ChatId))
            _contacts.Insert(0, new TaoContactViewModel(WeContact));
    }

    private string WeEnvelope(string payload)
    {
        if (!_we.Member) throw new InvalidOperationException(TaoText.Get("we_not_member"));
        if (_weKeysBlocked) throw new InvalidOperationException(TaoText.Get("we_key_blocked"));
        return TaoCore.CreateMessageEnvelopeJson(_identity!, _identityStore.DeviceId, _publicIdentity!.AccountId,
            _publicIdentity.EncryptionPublicKey, TaoWe.Payload(payload), "suppress", TaoWe.ChatId);
    }

    private async Task QueueWeDeletionEnvelopeAsync(string json)
    {
        var envelope = JsonSerializer.Deserialize<MessageEnvelope>(json, MessageJsonOptions)!;
        var payload = TaoCore.DecryptText(_identity!, envelope);
        var key = "outbox:" + envelope.MessageId;
        if (!(await _localStore.GetWeDataAsync(key)).ContainsKey(key))
            await _localStore.SetWeDataAsync(key, JsonSerializer.Serialize(new TaoWePending(payload, [], [], false)));
    }

    private async Task QueueWeControlAsync(string payload)
    {
        if (!_we.Member) throw new InvalidOperationException(TaoText.Get("we_not_member"));
        var pending = new TaoWePending(TaoWe.Payload(payload), [], [], false);
        await _localStore.SetWeDataAsync("outbox:" + Guid.NewGuid().ToString("N"), JsonSerializer.Serialize(pending));
    }

    private async Task<long?> FlushWePlanAsync(string key, TaoWePending plan)
    {
        // Read current membership even when a previous attempt failed with 403 (removed from We).
        await RefreshWeAsync();
        // Bounded membership races; plans and exact transport copies survive a failure/restart.
        for (var attempt = 0; attempt < 3; attempt++)
        {
            if (!_we.Member) throw new InvalidOperationException(TaoText.Get("we_not_member_pending"));
            if (_weKeysBlocked) throw new InvalidOperationException(TaoText.Get("we_paused"));
            // docs/client.md "We's signed member list": never on the broker's word once a signed list was refused.
            if (_we.SendingStopped) throw new InvalidOperationException(TaoText.Get("we_not_signed"));
            // On a broker with `we-signed`, before a signed list is applied who is in We is unknown: the plan waits (2.3).
            if (TaoWe.MembershipUnknown(_we, Facts.SignedRequired)) throw new InvalidOperationException(TaoText.Get("we_membership_unknown"));
            var members = TaoWe.ValidMembers(_we, Facts);
            if (members.Count != _we.Members.DistinctBy(member => member.AccountId).Count()
                || !members.Any(member => member.AccountId == _publicIdentity!.AccountId))
                throw new InvalidDataException(TaoText.Get("we_invalid_keys"));
            // Only the people of the list the admin signed; a frozen member stays listed but gets no copy (docs/client.md
            // "Frozen accounts").
            members = TaoWe.SealedFor(TaoWe.Signed(_we, members, Facts.SignedRequired));
            // docs/protocol.md "The chat's revision in a payload": the applied signed list, none before the first.
            plan = TaoChatRevisions.Stamp(plan, TaoChatRevisions.Of(_we.Document));
            // A reaction or receipt is sealed for nobody this account blocked.
            var sealable = members;
            members = TaoBlockRules.WithoutBlocked(members, member => member.AccountId, plan.Payload, _publicIdentity!.AccountId, _blocked.Keys);
            var leftOut = sealable.Select(item => item.AccountId).Except(members.Select(item => item.AccountId)).ToHashSet(StringComparer.Ordinal);
            plan = TaoWe.Prepare(plan, members, _identity!, _identityStore.DeviceId, _publicIdentity!.AccountId);
            await _localStore.SetWeDataAsync(key, JsonSerializer.Serialize(plan));
            var refresh = false;
            foreach (var batch in plan.Copies.Where(copy => !plan.Accepted.Any(accepted => accepted.MessageId == copy.GetProperty("message_id").GetString())).Chunk(1000))
            {
                var response = await _server!.SendWeCopiesAsync(batch);
                plan = plan with { Accepted = plan.Accepted.Concat(response.Accepted).DistinctBy(item => item.MessageId).ToList() };
                await _localStore.SetWeDataAsync(key, JsonSerializer.Serialize(plan));
                refresh |= TaoWe.MembershipChanged(response, leftOut);
            }
            if (refresh) { await RefreshWeAsync(); continue; }
            if (members.All(member => plan.Accepted.Any(item => item.RecipientAccountId == member.AccountId)))
                return plan.Accepted.FirstOrDefault(item => item.RecipientAccountId == _publicIdentity.AccountId)?.ServerSequence;
            await RefreshWeAsync();
        }
        throw new InvalidOperationException(TaoText.Get("we_members_moved"));
    }

    private async Task FlushWeControlsAsync()
    {
        foreach (var (key, json) in await _localStore.GetWeDataAsync("outbox:"))
        {
            var plan = JsonSerializer.Deserialize<TaoWePending>(json) ?? throw new InvalidDataException("Invalid queued We control.");
            await FlushWePlanAsync(key, plan);
            await _localStore.SetWeDataAsync(key, null);
        }
    }

    private async Task FlushWeMessageAsync(PendingMessage pending)
    {
        var key = "message:" + pending.MessageId;
        var stored = await _localStore.GetWeDataAsync(key);
        TaoWePending plan;
        if (stored.TryGetValue(key, out var json)) plan = JsonSerializer.Deserialize<TaoWePending>(json)!;
        else
        {
            var envelope = JsonSerializer.Deserialize<MessageEnvelope>(pending.EnvelopeJson, MessageJsonOptions)!;
            plan = new(TaoCore.DecryptText(_identity!, envelope), [], [], true);
            await _localStore.SetWeDataAsync("author:" + pending.MessageId, _publicIdentity!.AccountId);
            _weAuthors[pending.MessageId] = _publicIdentity.AccountId;
        }
        var sequence = await FlushWePlanAsync(key, plan);
        await _localStore.MarkMessageSentAsync(pending.MessageId, sequence);
        await _localStore.SetWeDataAsync(key, null);
    }

    private async Task<bool> StoreWeEnvelopeAsync(MessageEnvelope envelope, string plaintext, long? sequence)
    {
        if (envelope.DelegatedBy is not null) return true;
        if (!await AdmitsWeCopyAsync(envelope, plaintext, sequence)) return true;
        using var json = JsonDocument.Parse(plaintext);
        var p = json.RootElement;
        string? Text(string field) => p.TryGetProperty(field, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
        if (Text("version") != "v1") return true;
        if (Text("kind") is "tao-silence-edit" or "tao-silence-reaction" or "tao-silence-delete")
        {
            await _localStore.SetWeDataAsync("control:" + envelope.MessageId, JsonSerializer.Serialize(new TaoWeControl(envelope, plaintext, sequence)));
            await ReplayWeControlsAsync();
            return true;
        }
        if (Text("kind") != "tao-silence-message" || Text("client_message_id") is not { Length: > 0 } id
            || !TaoDeletionKeys.IsValid(id)) return true;
        var payload = DeserializeMessagePayload(plaintext);
        if (payload is null) return true;
        // A member cannot re-use another author's client id to replace the message or its ownership.
        if (_weAuthors.TryGetValue(id, out var author) && author != envelope.SenderAccountId) return true;
        await _localStore.SetWeDataAsync("author:" + id, envelope.SenderAccountId);
        _weAuthors[id] = envelope.SenderAccountId;
        var self = envelope.SenderAccountId == _publicIdentity!.AccountId;
        await _localStore.SaveIncomingAsync(new TaoStoredMessage(id, TaoWe.ChatId, self ? "outgoing" : "incoming", payload.Text ?? "",
            envelope.SentAt, sequence, self ? "sent" : "received", id, envelope.MessageId,
            ThreadRootMessageId: payload.ThreadRootMessageId, Attachments: payload.Attachments ?? [],
            ContactCard: TaoContactCard.Read(payload.Contact), Location: TaoLocation.Read(payload.Location)));
        await _localStore.SaveForwardAsync(id, payload.ForwardedFrom);
        await _localStore.SaveReplyAsync(id, TaoReplyTo.Read(payload.ReplyTo));
        await _localStore.TrackUnreadAsync(id, IsQuiet(plaintext));
        await ReplayWeControlsAsync();
        return false;
    }

    private Task ReplayWeControlsAsync() => TaoWeControls.ReplayAsync(_localStore, _publicIdentity!.AccountId, _weAuthors, OnMessagesDeleted);

    private async Task ShowWeInfoAsync()
    {
        var picker = new ComboBox { Header = TaoText.Get("we_member"), ItemsSource = _we.Members, DisplayMemberPath = nameof(TaoWeMember.DisplayName), HorizontalAlignment = HorizontalAlignment.Stretch };
        var code = new TextBox { Header = TaoText.Get("safety_code"), IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap };
        var baukode = new ContentControl();
        var note = new TextBlock { Text = !_we.Member ? TaoText.Get("we_not_member") : TaoText.Get("we_member_pick"), TextWrapping = TextWrapping.Wrap };
        var accept = new Button { Content = TaoText.Get("key_accept_new"), Visibility = Visibility.Collapsed };
        var verify = new Button { Content = TaoText.Get("safety_mark"), Visibility = Visibility.Collapsed };
        var panel = new StackPanel { Spacing = 12, MinWidth = 320 };
        AddNotificationsRow(panel, TaoWe.ChatId);
        panel.Children.Add(note); panel.Children.Add(picker); panel.Children.Add(code); panel.Children.Add(baukode); panel.Children.Add(accept); panel.Children.Add(verify);
        async void ShowMember()
        {
            try
            {
            if (picker.SelectedItem is not TaoWeMember member || !_wePins.TryGetValue(member.AccountId, out var pin) || _publicIdentity is null) return;
            var digits = TaoCore.SafetyCode(_publicIdentity.SigningPublicKey, _publicIdentity.EncryptionPublicKey, pin.SigningPublicKey, pin.EncryptionPublicKey);
            code.Text = digits is null ? "" : TaoKeyPinning.Formatted(digits);
            note.Text = pin.PendingKeys is null ? TaoText.Get("we_compare") : TaoText.Get("we_pin_changed", pin.DisplayName);
            // docs/client.md "Frozen accounts": a frozen member stays listed, marked.
            if (member.IsFrozen) note.Text = $"{TaoText.Get("frozen_contact_badge")} · {note.Text}";
            accept.Visibility = pin.PendingKeys is null ? Visibility.Collapsed : Visibility.Visible;
            verify.Visibility = Visibility.Visible;
            verify.Content = pin.KeysVerifiedAt is null ? TaoText.Get("safety_mark") : TaoText.Get("safety_unmark");
            baukode.Content = null;
            if (digits is not null)
            {
                var image = await CodeImageAsync(TaoKeyPinning.Link(_publicIdentity.AccountId, member.AccountId, digits), LargeCodeSize);
                if (picker.SelectedItem is TaoWeMember selected && selected.AccountId == member.AccountId) baukode.Content = image;
            }
            }
            catch (Exception error) { note.Text = error.Message; }
        }
        picker.SelectionChanged += (_, _) => ShowMember();
        var dialog = new ContentDialog { Title = "We", Content = new ScrollViewer { Content = panel, MaxHeight = 480 }, CloseButtonText = TaoText.Get("common_close"), XamlRoot = XamlRoot };
        accept.Click += async (_, _) =>
        {
            try
            {
            if (picker.SelectedItem is not TaoWeMember member || !_wePins.TryGetValue(member.AccountId, out var pin) || pin.PendingKeys is not { } pending) return;
            Facts.KeyChains.AcceptConflict(member.AccountId, pending.SigningPublicKey); // docs/client.md "Retired keys".
            pin = pin with { SigningPublicKey = pending.SigningPublicKey ?? pin.SigningPublicKey, EncryptionPublicKey = pending.EncryptionPublicKey,
                KeyBundle = pending.KeyBundle, PendingKeys = null, KeysVerifiedAt = null };
            _wePins[member.AccountId] = pin;
            await _localStore.SetWeDataAsync("pin:" + member.AccountId, JsonSerializer.Serialize(pin));
            if ((await _localStore.GetContactsAsync()).FirstOrDefault(contact => contact.AccountId == member.AccountId) is { } roster)
            {
                await _localStore.ReplaceRosterAsync([roster with { EncryptionPublicKey = pin.EncryptionPublicKey, SigningPublicKey = pin.SigningPublicKey, KeyBundle = pin.KeyBundle }], []);
                await _localStore.AcceptPendingKeysAsync(member.AccountId, expected: pending);
            }
            await RefreshWeAsync();
            ShowMember();
            }
            catch (Exception error) { note.Text = error.Message; }
        };
        verify.Click += async (_, _) =>
        {
            try
            {
            if (picker.SelectedItem is not TaoWeMember member || !_wePins.TryGetValue(member.AccountId, out var pin)) return;
            pin = pin with { KeysVerifiedAt = pin.KeysVerifiedAt is null ? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() : null };
            _wePins[member.AccountId] = pin;
            await _localStore.SetWeDataAsync("pin:" + member.AccountId, JsonSerializer.Serialize(pin));
            if ((await _localStore.GetContactsAsync()).Any(contact => contact.AccountId == member.AccountId))
                await _localStore.SetKeysVerifiedAsync(member.AccountId, pin.KeysVerifiedAt is not null);
            ShowMember();
            }
            catch (Exception error) { note.Text = error.Message; }
        };
        await dialog.ShowAsync();
        if (_selectedContact?.AccountId == TaoWe.ChatId) await SelectContactAsync(_selectedContact);
    }

    private string? WeAuthorName(string messageId) => _weAuthors.TryGetValue(messageId, out var author)
        ? WeMemberName(author) : null;

    private string WeMemberName(string accountId) =>
        _we.Members.FirstOrDefault(member => member.AccountId == accountId)?.DisplayName
        ?? _contacts.FirstOrDefault(contact => contact.AccountId == accountId && contact.Kind != "group")?.DisplayName
        ?? _wePins.GetValueOrDefault(accountId)?.DisplayName
        ?? _fetchedDisplayNames.GetValueOrDefault(accountId)
        ?? TaoWe.Short(accountId);

    /** System lines for We (docs/client.md "We's signed member list", docs/protocol.md "Handing over to a new admin"). */
    private IReadOnlyList<TaoStoredMessage> WeSystemRows()
    {
        var lines = TaoGroups.WeSystemLines(_weRevisions, WeMemberName)
            .Select(line => new TaoStoredMessage(line.Id, TaoWe.ChatId, "system", line.Text, line.IssuedAt, line.AfterSequence, "system"))
            .Concat(SharedHoldRows(TaoWe.ChatId, WeMemberName)).ToList();
        if (_weServerAdmin is { Length: > 0 } serverAdmin && _we.Document is { } doc && doc.AdminAccountId != serverAdmin)
        {
            var serverAdminName = _groupsAdmin?.AccountId == serverAdmin && !string.IsNullOrWhiteSpace(_groupsAdmin.DisplayName)
                ? _groupsAdmin.DisplayName! : WeMemberName(serverAdmin);
            lines.Add(new TaoStoredMessage("sys:we:frozen", TaoWe.ChatId, "system",
                TaoText.Get("we_frozen", serverAdminName, WeMemberName(doc.AdminAccountId)), long.MaxValue, long.MaxValue, "system"));
        }
        return lines;
    }
}
