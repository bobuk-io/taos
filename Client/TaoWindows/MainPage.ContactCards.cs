using System.Text.Json;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace TaoWindows;

/** Contact cards (docs/protocol.md "Contact Cards", docs/client-ui.md §4.9 and §4.15). */
public sealed partial class MainPage
{
    private bool IsInRoster(TaoStoredMessage message) =>
        message.ContactCard is { } card && _contacts.Any(contact => contact.AccountId == card.AccountId);

    private bool IsContactCardTechnical(TaoStoredMessage message) =>
        message.ContactCard is { } card && _contacts.Any(contact => contact.AccountId == card.AccountId && contact.Technical);

    /** Share Contact…: the card goes to the chosen chat (Saved Messages included) at once. */
    private async Task ShareContactAsync(TaoContactViewModel contact)
    {
        var card = new TaoContactCard(contact.AccountId, contact.DisplayName, contact.Kind is "person" or "bot" ? contact.Kind : null,
            contact.SigningPublicKey, contact.EncryptionPublicKey);
        var chats = _contacts.Where(chat => !chat.Technical && !IsSystemFeed(chat.AccountId) && chat.AccountId != contact.AccountId && (!IsGroupChat(chat.AccountId) || GroupWritable(chat.AccountId)))
            .OrderBy(chat => IsGroupChat(chat.AccountId)).Select(chat => new ShareTarget(chat)).ToList();
        var list = new ListView { ItemsSource = chats, IsItemClickEnabled = true, SelectionMode = ListViewSelectionMode.None, MaxHeight = 420 };
        ShareTarget? chosen = null;
        var dialog = new ContentDialog
        {
            Title = TaoText.Get("contact_share_title"),
            Content = new StackPanel
            {
                Spacing = 10,
                Children = { new TextBlock { Text = TaoText.Get("contact_share_to", card.Name), TextWrapping = TextWrapping.Wrap }, list }
            },
            CloseButtonText = TaoText.Get("common_cancel"),
            XamlRoot = Content.XamlRoot
        };
        list.ItemClick += (_, args) => { chosen = args.ClickedItem as ShareTarget; dialog.Hide(); };
        await dialog.ShowAsync();
        if (chosen?.Chat is not { } chat || _identity is null) return;
        try
        {
            await QueueContactCardAsync(chat, card);
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("contact_share_failed", card.Name, exception.Message);
            return;
        }
        try
        {
            await FlushOutboxAsync();
            if (_selectedContact?.AccountId == chat.AccountId) await LoadMessagesAsync(chat);
            ConnectionStatus.Text = TaoText.Get("contact_shared", card.Name, chat.DisplayName);
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("contact_share_queued", exception.Message);
        }
    }

    private async Task QueueContactCardAsync(TaoContactViewModel chat, TaoContactCard card)
    {
        var clientMessageId = Guid.NewGuid().ToString("N");
        var payloadJson = JsonSerializer.Serialize(
            new TaoSyncPayload("v1", "tao-silence-message", "", [], null, clientMessageId, null, Contact: card.ToElement()),
            MessageJsonOptions);
        var envelopeJson = CreateChatEnvelope(chat.AccountId, chat.EncryptionPublicKey, payloadJson);
        var envelope = JsonSerializer.Deserialize<MessageEnvelope>(envelopeJson, MessageJsonOptions)
            ?? throw new InvalidDataException("The Rust core returned an empty message envelope.");
        await _localStore.SaveOutgoingAsync(clientMessageId, chat.AccountId, "", envelope.SentAt, envelopeJson,
            clientMessageId, envelope.MessageId, contactCard: card);
        if (_selectedContact?.AccountId == chat.AccountId)
        {
            await LoadMessagesAsync(chat);
            ClearUnreadBand();
            ScrollMainChatToLatest();
        }
    }

    /** Message opens the chat; Add first checks the card's keys against the broker, then adds as Add Contact does. */
    private async void ContactCardAction_Click(object sender, RoutedEventArgs args)
    {
        if (sender is not Button { DataContext: TaoMessageViewModel { ContactCard: { } card } } button) return;
        if (_contacts.FirstOrDefault(contact => contact.AccountId == card.AccountId) is { } existing)
        {
            await SelectContactAsync(existing);
            return;
        }
        button.IsEnabled = false;
        try
        {
            EnsureServerClient();
            var profile = await _server!.GetAccountAsync(card.AccountId);
            if (!card.KeysMatch(profile))
            {
                ConnectionStatus.Text = TaoText.Get("contact_card_mismatch", card.Name);
                return;
            }
            await _server.AddRosterContactAsync(profile.AccountId, card.Kind);
            await _server.RequestSubscriptionAsync(profile.AccountId);
            await SynchronizeAsync();
            if (ProfileDisplayName.Length > 0
                && _contacts.FirstOrDefault(contact => contact.AccountId == profile.AccountId) is { } added)
            {
                await SendOwnIAMToContactAsync(added);
            }
            ConnectionStatus.Text = TaoText.Get("contact_added_name", card.Name);
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("contact_add_failed", exception.Message);
        }
        finally { button.IsEnabled = true; }
    }

    /** The card's 40 px avatar: the roster's picture, else the account's public one, initials until then. */
    private async void ContactCardAvatar_DataContextChanged(FrameworkElement sender, DataContextChangedEventArgs args)
    {
        if (sender is not ContentControl host) return;
        if (args.NewValue is not TaoMessageViewModel { ContactCard: { } card })
        {
            host.Content = null;
            return;
        }
        var circle = new Border
        {
            Width = 40,
            Height = 40,
            CornerRadius = new CornerRadius(20),
            Background = InitialsGradient(card.AccountId),
            Child = new TextBlock
            {
                Text = TaoContactViewModel.CreateInitials(card.Name) is { Length: > 0 } initials ? initials : "?",
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(Microsoft.UI.Colors.White),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            }
        };
        host.Content = circle;
        var image = _contacts.FirstOrDefault(contact => contact.AccountId == card.AccountId)?.AvatarImage;
        if (image is null)
        {
            if (!_contactCardAvatars.TryGetValue(card.AccountId, out var loading))
                _contactCardAvatars[card.AccountId] = loading = LoadPublicAvatarAsync(card.AccountId);
            image = await loading;
        }
        if (image is null || !ReferenceEquals(host.Content, circle)) return;
        circle.Child = null;
        circle.Background = new ImageBrush { ImageSource = image, Stretch = Stretch.UniformToFill };
    }

    private async Task<ImageSource?> LoadPublicAvatarAsync(string accountId)
    {
        try
        {
            EnsureServerClient();
            return await _server!.GetAccountAvatarAsync(accountId) is { Length: > 0 } bytes
                ? await TaoImageSources.FromBase64UrlAsync(TaoCore.EncodeBase64Url(bytes))
                : null;
        }
        catch (Exception)
        {
            _contactCardAvatars.Remove(accountId); // Offline: try again the next time a card shows it.
            return null;
        }
    }

    private sealed record ShareTarget(TaoContactViewModel Chat)
    {
        // docs/group-chats.md §6.3: a group stands under "Groups" in the pickers.
        public override string ToString() => TaoGroups.IsGroupId(Chat.AccountId) ? $"{TaoText.Get("group_picker_section")} · {Chat.DisplayName}" : Chat.DisplayName;
    }
}
