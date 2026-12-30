using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/**
 * This account's side of its calls (docs/client.md "Calls"): what the engine asks of the account, the two buttons of the
 * chat's header and the call's line in the chat. Without a media layer in the build (TaoCallMedia) there is no engine, and
 * then no button, no ringing and no `calls=1` on the live socket.
 */
public sealed partial class MainPage
{
    private TaoCallEngine? _calls;
    private bool _supportsCalls;
    /** The bots that said they take calls, as the last roster has them. */
    private readonly HashSet<string> _callableBots = new(StringComparer.Ordinal);

    internal TaoCallEngine? Calls => _calls;

    /** From server-info: whether this account can be in calls, and whether they can have video. */
    private void NoteCallSupport(IReadOnlySet<string> capabilities)
    {
        _supportsCalls = capabilities.Contains(TaoCalls.Capability);
        if (_supportsCalls && _calls is null && !_retired && TaoCallMedia.Current is { } media && Host is { } host)
        {
            _calls = new TaoCallEngine(new CallHost(this), media, host.CallLine);
            _calls.UseDevices(TaoClientPreferences.Microphone, TaoClientPreferences.Speaker);
            _calls.UseCamera(TaoClientPreferences.Camera);
            host.AddCalls(this, _calls);
        }
        if (_calls is { } calls) calls.ServerSupportsVideo = _supportsCalls && capabilities.Contains(TaoCalls.VideoCapability);
        UpdateCallButtons();
    }

    private void NoteCallableBots(IEnumerable<RosterContact> roster)
    {
        _callableBots.Clear();
        foreach (var contact in roster)
            if (contact.Kind == "bot" && TaoCalls.OffersCall(isBot: true, contact.AcceptsCalls)) _callableBots.Add(contact.AccountId);
        UpdateCallButtons();
    }

    /** The account left, was frozen or stopped: its call is over here, the camera first. */
    private void EndCallForAccount() => _calls?.EndForAccount();

    private bool CanCall(TaoContactViewModel? contact) => _calls is not null && _supportsCalls && contact is { Technical: false }
        && contact.AccountId != _publicIdentity?.AccountId && !TaoGroups.IsSharedChat(contact.AccountId) && !IsSystemFeed(contact.AccountId)
        && CanSendTo(contact) && !IsBlocked(contact.AccountId) && !IsFrozenContact(contact.AccountId)
        && TaoCalls.OffersCall(contact.Kind == "bot", _callableBots.Contains(contact.AccountId));

    private void UpdateCallButtons()
    {
        var voice = CanCall(_selectedContact);
        CallButton.Visibility = voice ? Visibility.Visible : Visibility.Collapsed;
        VideoCallButton.Visibility = voice && _calls is { ServerSupportsVideo: true } && _selectedContact is { Kind: not "bot" } ? Visibility.Visible : Visibility.Collapsed;
        CallButton.IsEnabled = VideoCallButton.IsEnabled = _calls is { IsFreeToCall: true };
    }

    /** The window's: a call began or ended somewhere on this PC. */
    internal void CallsChanged() => UpdateCallButtons();

    private async void Call_Click(object sender, RoutedEventArgs args) => await PlaceCallAsync(video: false);
    private async void VideoCall_Click(object sender, RoutedEventArgs args) => await PlaceCallAsync(video: true);

    private async Task PlaceCallAsync(bool video)
    {
        if (_selectedContact is not { } contact || !CanCall(contact) || _calls is not { } calls) return;
        await StopVoiceRecordingAsync(discard: true); // One user of the microphone at a time.
        StopActiveAudio();
        CloseYouTube();
        await GuardAsync(() => calls.CallAsync(contact.AccountId, video));
    }

    internal void ShowCallProblem(string words) => ConnectionStatus.Text = words;

    /** The caller's line, sent as an ordinary message: "notify" only when the callee did not pick up. */
    private async Task RecordCallAsync(TaoCallRecord record, string peerAccountId)
    {
        if (_identity is not { } identity || _localStore is not { } store
            || _contacts.FirstOrDefault(contact => contact.AccountId == peerAccountId) is not { } peer || !CanSendTo(peer)) return;
        var clientMessageId = Guid.NewGuid().ToString("N");
        var payloadJson = JsonSerializer.Serialize(
            new TaoSyncPayload("v1", "tao-silence-message", record.FallbackText, [], null, clientMessageId, null, Call: record.ToElement()), MessageJsonOptions);
        var envelopeJson = TaoCore.CreateMessageEnvelopeJson(identity, _identityStore.DeviceId, peer.AccountId, peer.EncryptionPublicKey, payloadJson,
            record.IsMissedByCallee ? "notify" : "suppress");
        var envelope = JsonSerializer.Deserialize<MessageEnvelope>(envelopeJson, MessageJsonOptions)
            ?? throw new InvalidDataException("The Rust core returned an empty message envelope.");
        await store.SaveCallAsync(clientMessageId, record);
        await store.SaveOutgoingAsync(clientMessageId, peer.AccountId, record.Label(outgoing: true), envelope.SentAt, envelopeJson, clientMessageId, envelope.MessageId);
        if (!ReferenceEquals(identity, _identity)) return;
        if (_selectedContact?.AccountId == peer.AccountId) await LoadMessagesAsync(_selectedContact);
        var failure = await TryFlushOutboxAsync();
        if (!ReferenceEquals(identity, _identity)) return;
        if (_selectedContact?.AccountId == peer.AccountId) await LoadMessagesAsync(_selectedContact);
        if (failure is not null) ConnectionStatus.Text = failure;
    }

    /** Without an invite unless it is one to this very call, signed by the caller's own key. */
    private async Task<TaoCallOpened> OpenCallInviteAsync(TaoCallInfo call)
    {
        if (_identity is not { } identity || call.Invite is not { } envelope || _localStore is not { } store) return new(null);
        try
        {
            var contacts = (await store.GetContactsAsync()).ToDictionary(contact => contact.AccountId);
            var disposition = await VerifyIncomingAsync(envelope, contacts);
            if (!ReferenceEquals(identity, _identity)) return new(null);
            if (disposition == TaoEnvelopeVerification.Disposition.RetryLater) return new(null, IsKeyMissing: true);
            if (disposition != TaoEnvelopeVerification.Disposition.Take) return new(null);
            return new(TaoCallInvite.Read(TaoCore.DecryptText(identity, envelope), call));
        }
        catch (Exception error)
        {
            LogActivity(TaoText.Get("call_note_invite", error.Message));
            return new(null);
        }
    }

    private sealed class CallHost(MainPage page) : ITaoCallHost
    {
        public string? AccountId => page._retired || page._frozen is not null || page._deviceKeyBound is not null || page.AccountStopped || page._identity is null
            ? null : page._publicIdentity?.AccountId;
        public string DeviceId => page._identityStore.DeviceId;

        public TaoCallPeer? PeerOf(string accountId) =>
            page._contacts.FirstOrDefault(contact => contact.AccountId == accountId) is { } contact && page.CanSendTo(contact)
                ? new(contact.AccountId, contact.DisplayName, contact.EncryptionPublicKey) : null;

        public bool IsBlocked(string accountId) => page.IsBlocked(accountId);

        public async Task<TaoCallJoin> StartAsync(TaoCallPeer peer, TaoCallInvite invite)
        {
            page.EnsureServerClient();
            var envelopeJson = TaoCore.CreateMessageEnvelopeJson(page._identity!, page._identityStore.DeviceId, peer.AccountId, peer.EncryptionPublicKey,
                JsonSerializer.Serialize(invite), "notify");
            return await page._server!.StartCallAsync(invite.CallId, invite.Media, envelopeJson);
        }

        public Task<TaoCallJoin> AnswerAsync(string callId) { page.EnsureServerClient(); return page._server!.AnswerCallAsync(callId); }
        public Task<TaoCallJoin> RequestVideoAsync(string callId) { page.EnsureServerClient(); return page._server!.RequestCallVideoAsync(callId); }
        public Task EndAsync(string callId, string reason) { page.EnsureServerClient(); return page._server!.EndCallAsync(callId, reason); }
        public Task<IReadOnlyList<TaoCallInfo>> ListAsync() { page.EnsureServerClient(); return page._server!.GetCallsAsync(); }
        public Task<TaoCallOpened> OpenInviteAsync(TaoCallInfo call) => page.OpenCallInviteAsync(call);
        public Task RecordAsync(TaoCallRecord record, string peerAccountId) => page.RecordCallAsync(record, peerAccountId);
        public void Note(string line) => page.LogActivity(line);
    }
}
