using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/** Quote replies (docs/protocol.md "Replies", docs/client.md "Replies") on Windows. */
public sealed partial class MainPage
{
    private TaoReplyTo? _pendingReply;
    private TaoReplyTo? _pendingThreadReply;

    private string ReplyAuthorDisplayName(string chatId, string authorAccountId)
    {
        if (authorAccountId == _publicIdentity?.AccountId) return TaoText.Get("reply_you");
        if (IsGroupChat(chatId) && GroupOf(chatId) is { } group) return GroupMemberName(group, authorAccountId);
        if (chatId == TaoWe.ChatId) return WeMemberName(authorAccountId);
        return _contacts.FirstOrDefault(contact => contact.AccountId == authorAccountId)?.DisplayName
            ?? _fetchedDisplayNames.GetValueOrDefault(authorAccountId)
            ?? TaoWe.Short(authorAccountId);
    }

    private void BeginQuoteReply(TaoMessageViewModel target)
    {
        if (_publicIdentity is null || target.IsSystem) return;
        var stored = new TaoStoredMessage(
            target.MessageId,
            target.ContactId,
            target.IsOutgoing ? "outgoing" : "incoming",
            target.Text,
            0,
            null,
            "received",
            target.ClientMessageId,
            target.TransportMessageId,
            SecretRequest: target.SecretRequest,
            Attachments: target.Attachments.Select(item => item.Payload).ToList(),
            ContactCard: target.ContactCard,
            Location: target.Location);
        var sharedAuthor = TaoGroups.IsSharedChat(target.ContactId) ? SharedChatAuthor(target.ContactId, target.MessageId) : null;
        var authorId = TaoReplies.MessageAuthor(stored, _publicIdentity.AccountId, sharedAuthor);
        var snapshot = TaoReplies.Snapshot(stored, authorId);
        var previewQuote = new TaoResolvedQuote(snapshot, stored, Deleted: false, AuthorAccountId: authorId);
        var authorName = ReplyAuthorDisplayName(target.ContactId, authorId);
        var line = TaoReplies.QuoteLine(previewQuote);
        if (_threadView is { } window && window.Rows.Contains(target))
        {
            window.SetReply(snapshot, TaoText.Get("reply_to_name", authorName), line);
            UpdateThreadWindowNotice();
            window.Box.Focus(FocusState.Programmatic);
            return;
        }
        if (target.ThreadRootMessageId is not null && _selectedThreadRootMessageId is not null)
        {
            _pendingThreadReply = snapshot;
            ThreadReplyBarAuthor.Text = TaoText.Get("reply_to_name", authorName);
            ThreadReplyBarText.Text = line;
            ThreadReplyBar.Visibility = Visibility.Visible;
            ThreadComposerBox.Focus(FocusState.Programmatic);
        }
        else
        {
            _pendingReply = snapshot;
            ReplyBarAuthor.Text = TaoText.Get("reply_to_name", authorName);
            ReplyBarText.Text = line;
            ReplyBar.Visibility = Visibility.Visible;
            ComposerBox.Focus(FocusState.Programmatic);
        }
        UpdateGroupBotNotice();
    }

    private void ClearPendingReply(bool threadOnly = false)
    {
        if (!threadOnly)
        {
            _pendingReply = null;
            if (ReplyBar is not null) ReplyBar.Visibility = Visibility.Collapsed;
        }
        _pendingThreadReply = null;
        if (ThreadReplyBar is not null) ThreadReplyBar.Visibility = Visibility.Collapsed;
        UpdateGroupBotNotice();
    }

    private void CancelReply_Click(object sender, RoutedEventArgs args)
    {
        _pendingReply = null;
        ReplyBar.Visibility = Visibility.Collapsed;
        UpdateGroupBotNotice();
    }

    private void CancelThreadReply_Click(object sender, RoutedEventArgs args)
    {
        _pendingThreadReply = null;
        ThreadReplyBar.Visibility = Visibility.Collapsed;
        UpdateGroupBotNotice();
    }

    private void ApplyQuotes(string contactId, TaoChatPage page, IEnumerable<TaoMessageViewModel> rows)
    {
        if (_publicIdentity is null) return;
        if (page.Replies.Count == 0)
        {
            foreach (var row in rows) row.SetQuote(null, null, null);
            return;
        }
        var allStored = page.Messages.Concat(page.Quoted).ToList();
        var storedById = allStored.ToDictionary(m => m.MessageId, StringComparer.Ordinal);
        foreach (var row in rows)
        {
            if (!page.Replies.TryGetValue(row.MessageId, out var replyTo) || !storedById.TryGetValue(row.MessageId, out var storedReply))
            {
                row.SetQuote(null, null, null);
                continue;
            }
            var quote = TaoReplies.ResolveQuote(
                storedReply,
                replyTo,
                allStored,
                _publicIdentity.AccountId,
                page.Deleted.Contains,
                page.InOtherChat.Contains,
                item => TaoGroups.IsSharedChat(contactId) ? SharedChatAuthor(contactId, item.MessageId) : null,
                author => QuoteAuthorIsKnown(contactId, author));
            if (quote is null)
            {
                row.SetQuote(null, null, null);
                continue;
            }
            // An unheld quote names only the peer or a current member, and says it is not here.
            row.SetQuote(
                TaoReplies.Heading(quote.AuthorAccountId is { } author ? ReplyAuthorDisplayName(contactId, author) : null,
                    quote.NotFound, TaoText.Get("quote_not_found")),
                TaoReplies.QuoteLine(quote),
                quote.Original?.MessageId);
        }
    }

    private async void QuoteBlock_Click(object sender, RoutedEventArgs args)
    {
        if (sender is not FrameworkElement { DataContext: TaoMessageViewModel message }) return;
        var targetId = message.QuoteTargetMessageId;
        if (string.IsNullOrEmpty(targetId))
        {
            ConnectionStatus.Text = TaoText.Get("reply_not_found");
            return;
        }
        var inThread = ThreadMessages.FirstOrDefault(item => item.MessageId == targetId);
        if (inThread is not null && message.ThreadRootMessageId is not null)
        {
            JumpTo(ThreadMessagesList, inThread);
            return;
        }
        var fromWindow = _threadView is { } window && window.Rows.Contains(message);
        if (fromWindow && _threadView!.Rows.FirstOrDefault(item => item.MessageId == targetId) is { } inWindow)
        {
            JumpTo(_threadView.List, inWindow);
            return;
        }
        await GuardAsync(async () =>
        {
            if (fromWindow)
            {
                // The quoted message stands in the chat: the main window goes there.
                if (_contacts.FirstOrDefault(item => item.AccountId == message.ContactId) is not { } chat) return;
                if (_selectedContact?.AccountId != chat.AccountId) await SelectContactAsync(chat);
                if (!IsShown) Host?.Activate(this);
                Host?.ShowFromTray();
            }
            if (_selectedContact is { } contact && await ReachMessageAsync(contact, targetId) is { } inMain) JumpTo(MessagesList, inMain);
            else ConnectionStatus.Text = TaoText.Get("reply_not_found");
        });
    }
}
