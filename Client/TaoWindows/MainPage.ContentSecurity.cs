using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/**
 * Checks on Windows (1.2, 2.3, 2.4, 2.6): blocked senders dropped and blocked
 * members collapsed, senders the broker does not know dropped, the account settings merged (self-sync delegations), the
 * rules for unsigned first keys and We's unsigned list learned from server-info, and the Mini App rules.
 */
public sealed partial class MainPage
{
    /** Senders whose lookup said the broker does not know them: their envelopes are acknowledged and dropped. */
    private readonly HashSet<string> _goneSenders = new(StringComparer.Ordinal);
    /** Collapsed messages of blocked members the person chose to show, until the app closes. */
    private readonly HashSet<string> _revealedBlocked = new(StringComparer.Ordinal);
    private HashSet<string>? _selfSyncDelegates;
    private TaoServerClient? _contentRulesLearnedFrom;

    /**
     * Runs before any lookup or decryption of an incoming envelope: one whose sender or delegate is no account id is dropped
     * (it never goes into a request path), and a direct envelope a blocked account signed is dropped unopened (2.4) — unless
     * <paramref name="dropBlocked"/> is false, as when a blocked person's message is being reported. Null: go on.
     */
    private TaoEnvelopeVerification.Disposition? DropBeforeVerifying(MessageEnvelope envelope, bool dropBlocked)
    {
        if (!TaoAccountIds.IsValid(envelope.SenderAccountId) || (envelope.DelegatedBy is { } delegated && !TaoAccountIds.IsValid(delegated)))
        {
            ConnectionStatus.Text = TaoText.Get("activity_unknown_sender_dropped", TaoWe.Short(envelope.MessageId), "?");
            return TaoEnvelopeVerification.Disposition.DropAcked;
        }
        if (dropBlocked && TaoBlockRules.Drops(envelope, _publicIdentity?.AccountId, _blocked.Keys))
        {
            var signer = TaoEnvelopeVerification.Signer(envelope);
            ConnectionStatus.Text = TaoText.Get("activity_blocked_dropped", TaoWe.Short(envelope.MessageId), TaoWe.Short(signer));
            return TaoEnvelopeVerification.Disposition.DropAcked;
        }
        return null;
    }

    /** Notes a failed signing-key lookup: a sender the broker does not know is remembered as gone. */
    private void NoteSenderLookupFailure(string accountId, Exception error)
    {
        if (TaoSenderGone.Is(error)) _goneSenders.Add(accountId);
    }

    /** Whether the envelope's signer turned out unknown to the broker — then it is dropped, not retried forever. */
    private bool SenderIsGone(MessageEnvelope envelope)
    {
        var signer = TaoEnvelopeVerification.Signer(envelope);
        if (!_goneSenders.Contains(signer)) return false;
        ConnectionStatus.Text = TaoText.Get("activity_unknown_sender_dropped", TaoWe.Short(envelope.MessageId), TaoWe.Short(signer));
        return true;
    }

    /** Collapses a We or group message whose author this account blocked, unless the person chose to show it (2.4). */
    private void ApplyBlockedCollapse(string chatId, TaoMessageViewModel message)
    {
        string? author = null;
        if (IsGroupChat(chatId)) author = GroupAuthors(chatId).GetValueOrDefault(message.MessageId)?.Author;
        else if (chatId == TaoWe.ChatId) author = _weAuthors.GetValueOrDefault(message.MessageId);
        message.SetBlockedCollapsed(!_revealedBlocked.Contains(message.MessageId)
            && TaoBlockRules.Collapses(chatId, author, message.IsOutgoing, _publicIdentity?.AccountId, _blocked.Keys));
    }

    private void BlockedMessageShow_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement { DataContext: TaoMessageViewModel message }) return;
        _revealedBlocked.Add(message.MessageId);
        message.SetBlockedCollapsed(false);
    }

    /**
     * docs/client.md "Account settings": a `tao-silence-settings` payload is merged — only from this account's own direct
     * self-sync (never a delegate's, never a shared chat's) — and never shown. True when the payload was one.
     */
    private async Task<bool> MergeAccountSettingsAsync(MessageEnvelope envelope, string plaintext)
    {
        if (!TaoAccountSettings.TryRead(plaintext, out var settings)) return false;
        if (_publicIdentity is null || envelope.SenderAccountId != _publicIdentity.AccountId
            || envelope.DelegatedBy is not null || !string.IsNullOrEmpty(envelope.ChatId)) return true;
        var held = await _localStore.GetAccountSettingsAsync();
        var merged = TaoAccountSettings.Merge(held, settings, envelope.SenderDeviceId ?? "");
        await _localStore.SetAccountSettingsAsync(merged);
        _selfSyncDelegates = TaoAccountSettings.Delegates(merged);
        await ApplyAccountSettingsAsync(merged);
        return true;
    }

    /** The bots this account lets write its own side of their chat (`self_sync_delegate:<id>`). */
    private async Task<IReadOnlySet<string>> SelfSyncDelegatesAsync() =>
        _selfSyncDelegates ??= TaoAccountSettings.Delegates(await _localStore.GetAccountSettingsAsync());

    /** server-info's rules for first keys and We (2.3), learned once per broker client before the roster pins anything. */
    private async Task LearnContentRulesAsync()
    {
        if (_server is null || ReferenceEquals(_contentRulesLearnedFrom, _server)) return;
        try
        {
            await _server.GetCapabilitiesAsync(); // TaoContentRules.Learn runs inside.
            _contentRulesLearnedFrom = _server;
        }
        catch (Exception) { } // Offline: the rules stay as last learned; the next sync asks again.
    }

    /** The status line for a send to a contact whose keys are held aside (docs/client.md "Key pinning", 2.3). */
    private static string HeldKeysNotice(TaoContactViewModel contact) => HeldKeysNotice(contact.DisplayName, contact.PendingKeys);

    private static string HeldKeysNotice(string name, PendingKeys? pending) => pending is { Unsigned: true }
        ? TaoText.Get("key_unsigned_footnote", name)
        : TaoText.Get("key_changed_compose", name);

    /** Whether an unheld quote may name <paramref name="author"/>: the direct chat's peer, or a current member. */
    private bool QuoteAuthorIsKnown(string chatId, string author)
    {
        if (IsGroupChat(chatId))
            return GroupOf(chatId) is { } group && (group.Membership.Members.Contains(author, StringComparer.Ordinal) || group.Membership.BotAccountId == author);
        if (chatId == TaoWe.ChatId) return _we.Members.Any(member => member.AccountId == author);
        return author == chatId;
    }

    /** The bot that offers a `tao-mini-app:` button, or null when no bot does: a person's message opens no Mini App. */
    private string? MiniAppButtonBot(TaoBotButtonViewModel button)
    {
        var message = ShownMessages.FirstOrDefault(item => item.MessageId == button.SourceMessageId);
        if (message is null) return null;
        var chat = _contacts.FirstOrDefault(item => item.AccountId == button.ContactId);
        var author = IsGroupChat(button.ContactId) ? GroupAuthors(button.ContactId).GetValueOrDefault(message.MessageId)?.Author : null;
        return TaoMiniAppRules.AuthorBot(button.ContactId, message.IsOutgoing, chat?.Kind == "bot", GroupOf(button.ContactId)?.Bot, author);
    }

    /** The Mini App header's title, drawn by the app: "<app>" over "<bot> · not end-to-end encrypted". */
    private FrameworkElement MiniAppHeaderTitle(string title, string? botAccountId)
    {
        var botName = botAccountId is null ? null
            : _contacts.FirstOrDefault(item => item.AccountId == botAccountId)?.DisplayName ?? TaoWe.Short(botAccountId);
        var notEncrypted = TaoText.Get("mini_app_not_e2e");
        var panel = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        panel.Children.Add(new TextBlock { Text = title, TextTrimming = TextTrimming.CharacterEllipsis });
        panel.Children.Add(new TextBlock
        {
            Text = TaoMiniAppRules.Subtitle(botName, notEncrypted),
            Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
            Opacity = 0.7,
            TextTrimming = TextTrimming.CharacterEllipsis
        });
        AutomationProperties.SetName(panel, TaoMiniAppRules.Header(title, botName, notEncrypted));
        return panel;
    }
}
