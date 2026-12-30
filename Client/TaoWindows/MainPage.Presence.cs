using Microsoft.UI.Xaml.Automation;

namespace TaoWindows;

public sealed partial class MainPage
{
    private readonly Dictionary<string, bool> _presence = [];
    private readonly Dictionary<string, DateTimeOffset> _presenceChecked = [];
    private bool _presenceInFlight;

    private void UpdateChatSubtitle()
    {
        if (_selectedContact is not { } contact) return;
        if (contact.AccountId == TaoWe.ChatId)
        {
            ChatSubtitle.Text = !_we.Member ? TaoText.Get("we_not_member") : _weKeysBlocked ? TaoText.Get("we_key_changed_open") : TaoText.Count("we_members", _we.Members.Count);
            return;
        }
        if (contact.AccountId == _publicIdentity?.AccountId) { ChatSubtitle.Text = TaoText.Get("saved_subtitle"); return; }
        if (IsGroupChat(contact.AccountId)) { UpdateGroupChatState(); return; }
        // docs/protocol.md "Account trust": a server-trusted bot's resting words wear 🤖 ("🤖 Bot · online"), said "Server bot".
        var text = contact.Kind == "bot" || contact.ServerReads ? TaoText.Get("kind_bot") : TaoText.Get("kind_person");
        if (_presence.GetValueOrDefault(contact.AccountId)) text += TaoText.Get("subtitle_online");
        if (contact.KeysVerifiedAt is not null) text += TaoText.Get("subtitle_verified");
        // No signed key yet says so; a changed key points at Contact Info.
        if (contact.PendingKeys is { Unsigned: true }) text += " · " + TaoText.Get("key_unsigned_footnote", contact.DisplayName);
        else if (contact.PendingKeys is not null) text += TaoText.Get("subtitle_key_changed");
        ChatSubtitle.Text = TaoServerTrust.Marked(text, contact.ServerReads);
        if (contact.ServerReads) AutomationProperties.SetName(ChatSubtitle, TaoServerTrust.SpokenMarked(text, serverReads: true));
    }

    private async Task RefreshSelectedPresenceAsync()
    {
        if (_presenceInFlight || !InFront || _selectedContact is not { } contact || _server is not { } server
            || contact.AccountId == _publicIdentity?.AccountId || TaoGroups.IsSharedChat(contact.AccountId)
            || (_presenceChecked.TryGetValue(contact.AccountId, out var checkedAt) && DateTimeOffset.UtcNow - checkedAt < TimeSpan.FromSeconds(15))) return;
        _presenceInFlight = true;
        var identity = _identity;
        _presenceChecked[contact.AccountId] = DateTimeOffset.UtcNow;
        try
        {
            var online = await server.GetPresenceAsync(contact.AccountId);
            if (!ReferenceEquals(identity, _identity)) return;
            _presence[contact.AccountId] = online;
            if (_selectedContact?.AccountId == contact.AccountId) UpdateChatSubtitle();
        }
        catch (Exception) { /* Presence is optional; a failed lookup is not an assertion that someone is offline. */ }
        finally { _presenceInFlight = false; }
    }
}
