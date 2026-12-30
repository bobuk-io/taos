using System.Security.Cryptography;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

public sealed partial class MainPage
{
    private async Task ForwardMessageAsync(TaoMessageViewModel message)
    {
        if (_publicIdentity is null) return;
        var identity = _identity;
        var source = await _localStore.GetMessageAsync(message.ContactId, message.MessageId);
        if (source is null) return;
        // docs/group-chats.md §6.3: the groups one may write to, after the other chats, under "Groups".
        var candidates = _contacts.Where(chat => !chat.Technical && CanSendTo(chat)).OrderBy(chat => IsGroupChat(chat.AccountId)).Select(chat => new ShareTarget(chat)).ToList();
        var picker = new ListView { ItemsSource = candidates, SelectionMode = ListViewSelectionMode.Multiple, MaxHeight = 320 };
        var filter = new TextBox { PlaceholderText = TaoText.Get("forward_search") };
        filter.TextChanged += (_, _) => picker.ItemsSource = candidates.Where(target => target.Chat.DisplayName.Contains(filter.Text, StringComparison.CurrentCultureIgnoreCase)
            || target.Chat.AccountId.Contains(filter.Text, StringComparison.OrdinalIgnoreCase)).ToList();
        var content = new StackPanel { Spacing = 12, MinWidth = 320 };
        content.Children.Add(filter); content.Children.Add(picker);
        var dialog = new ContentDialog { Title = TaoText.Get("forward_to"), Content = content, PrimaryButtonText = TaoText.Get("forward_button"),
            CloseButtonText = TaoText.Get("common_cancel"), IsPrimaryButtonEnabled = false, DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot };
        picker.SelectionChanged += (_, _) => dialog.IsPrimaryButtonEnabled = picker.SelectedItems.Count > 0;
        if (await dialog.ShowAsync() != ContentDialogResult.Primary || !ReferenceEquals(identity, _identity)) return;
        var targets = picker.SelectedItems.Cast<ShareTarget>().Select(target => target.Chat).ToArray();
        var firstAuthor = await _localStore.GetForwardAsync(message.MessageId)
            ?? new TaoForwardedFrom(source.Direction == "outgoing" ? _publicIdentity.AccountId
                : TaoGroups.IsSharedChat(source.ContactId) ? SharedChatAuthor(source.ContactId, source.MessageId) ?? "" : source.ContactId,
                source.Direction == "outgoing" ? (string.IsNullOrWhiteSpace(ProfileDisplayName) ? _publicIdentity.AccountId : ProfileDisplayName)
                : source.ContactId == TaoWe.ChatId ? WeAuthorName(source.MessageId) ?? "We"
                : GroupOf(source.ContactId) is { } sourceGroup ? GroupMemberName(sourceGroup, SharedChatAuthor(source.ContactId, source.MessageId) ?? "")
                : _contacts.FirstOrDefault(chat => chat.AccountId == source.ContactId)?.DisplayName ?? source.ContactId);
        try
        {
            // Never give another chat the old file descriptor: access is scoped to the original recipient.
            var bytes = new List<(TaoMessageAttachmentPayload Payload, byte[] Bytes)>();
            try
            {
                foreach (var attachment in source.Attachments ?? []) bytes.Add((attachment, await AttachmentFiles.FetchAsync(attachment)));
                foreach (var target in targets)
                {
                    if (!ReferenceEquals(identity, _identity)) throw new InvalidOperationException(TaoText.Get("forward_account_changed"));
                    var attachments = new List<TaoMessageAttachmentPayload>();
                    foreach (var (attachment, data) in bytes)
                        attachments.Add(await PrepareAttachmentAsync(target.AccountId, attachment with { Blob = null, Data = TaoBlobCrypto.Encode(data) }));
                    var id = Guid.NewGuid().ToString("N");
                    var payload = JsonSerializer.Serialize(new TaoSyncPayload("v1", "tao-silence-message", source.Text, attachments, null, id, null,
                        Contact: source.ContactCard?.ToElement(), Location: source.Location is null ? null : JsonSerializer.SerializeToElement(source.Location.Forwarded()), ForwardedFrom: firstAuthor), MessageJsonOptions);
                    var envelopeJson = CreateChatEnvelope(target.AccountId, target.EncryptionPublicKey, payload);
                    var envelope = JsonSerializer.Deserialize<MessageEnvelope>(envelopeJson, MessageJsonOptions)!;
                    await _localStore.SaveOutgoingAsync(id, target.AccountId, source.Text, envelope.SentAt, envelopeJson, id, envelope.MessageId,
                        attachments: attachments, contactCard: source.ContactCard, location: source.Location?.Forwarded());
                    await _localStore.SaveForwardAsync(id, firstAuthor);
                }
            }
            finally { foreach (var item in bytes) CryptographicOperations.ZeroMemory(item.Bytes); }
            try { await FlushOutboxAsync(); ConnectionStatus.Text = TaoText.Get("forward_done"); }
            catch (Exception error) { ConnectionStatus.Text = TaoText.Get("forward_queued", error.Message); }
            if (_selectedContact is not null) await LoadMessagesAsync(_selectedContact);
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("forward_failed", error.Message); }
    }
}
