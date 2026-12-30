using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/** A send or a request the other side refused with 403 blocked: final, said in blocked_by_peer's words. */
internal sealed class TaoBlockedByPeerException(string message) : Exception(message);

/**
 * docs/client.md "Blocking and reporting" on Windows, where the broker lists blocks / reports: the account's block list
 * (read after the roster and when Contact info opens), Block… and Unblock in Contact info, on a contact request, in a
 * Mini App's ⋯ and in the bar that takes a blocked chat's composer, Settings › Blocked, the report dialog from Contact
 * info, a request, someone else's message or a Mini App, and 403 blocked taking a message out of the outbox for good.
 */
public sealed partial class MainPage
{
    private readonly Dictionary<string, long> _blocked = new(StringComparer.Ordinal);
    /** blocked_by_peer for the last flush that met a 403 blocked, shown where the send is reported. */
    private string? _blockedNotice;
    private bool _supportsBlocks;
    private bool _supportsReports;

    private bool IsBlocked(string accountId) => _blocked.ContainsKey(accountId);

    private string NameOf(string accountId) =>
        _contacts.FirstOrDefault(contact => contact.AccountId == accountId)?.DisplayName
        ?? _fetchedDisplayNames.GetValueOrDefault(accountId)
        ?? _contactRequests.FirstOrDefault(request => request.Profile.AccountId == accountId)?.Profile.DisplayName
        ?? (accountId.Length > 12 ? accountId[..12] + "…" : accountId);

    /** Startup step 4a, and when Contact info opens: the broker's list replaces the kept one. */
    private async Task RefreshBlocksAsync()
    {
        if (!_supportsBlocks || _server is not { } server || _localStore is not { } store) return;
        var blocks = await server.GetBlocksAsync();
        await store.ReplaceBlocksAsync(blocks.Select(block => (block.AccountId, block.BlockedAt)));
        _blocked.Clear();
        foreach (var block in blocks) _blocked[block.AccountId] = block.BlockedAt;
        UpdateBlockedComposer();
    }

    /** What this PC kept, at launch, before the broker answers. */
    private async Task LoadKeptBlocksAsync()
    {
        _blocked.Clear();
        foreach (var (accountId, at) in await _localStore.GetBlocksAsync()) _blocked[accountId] = at;
        UpdateBlockedComposer();
    }

    /** Block… asks first (block_confirm_title / block_confirm_body, Block as the destructive button), then PUT /v1/blocks/{id}. */
    private async Task<bool> ConfirmBlockAsync(string accountId, bool declineRequest = false)
    {
        var name = NameOf(accountId);
        var confirm = new ContentDialog
        {
            Title = TaoText.Get("block_confirm_title", name),
            Content = new TextBlock { Text = TaoText.Get("block_confirm_body", name), TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = TaoText.Get("block_button"), CloseButtonText = TaoText.Get("common_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
        };
        if (await confirm.ShowAsync() != ContentDialogResult.Primary) return false;
        return await BlockAsync(accountId, declineRequest);
    }

    private async Task<bool> BlockAsync(string accountId, bool declineRequest = false)
    {
        try
        {
            EnsureServerClient();
            var block = await _server!.BlockAsync(accountId);
            _blocked[accountId] = block.BlockedAt;
            await _localStore.SetBlockedAsync(accountId, block.BlockedAt);
            if (declineRequest)
            {
                // Blocking from a contact request declines it too (the broker drops a pending one; revoke covers older brokers).
                try { await _server.RevokeSubscriptionAsync(accountId); } catch (HttpRequestException) { }
                _contactRequests.RemoveAll(request => request.Profile.AccountId == accountId);
                ContactRequestsButton.Content = _contactRequests.Count > 0 ? TaoText.Get("requests_count", _contactRequests.Count) : TaoText.Get("requests");
            }
            UpdateBlockedComposer();
            return true;
        }
        catch (Exception error)
        {
            ConnectionStatus.Text = TaoText.Get("blocks_failed", error.Message);
            return false;
        }
    }

    /** Unblocking asks nothing. */
    private async Task UnblockAsync(string accountId)
    {
        try
        {
            EnsureServerClient();
            await _server!.UnblockAsync(accountId);
            _blocked.Remove(accountId);
            await _localStore.SetBlockedAsync(accountId, null);
            UpdateBlockedComposer();
        }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("blocks_failed", error.Message); }
    }

    /**
     * A blocked contact's chat: the composer gives way to blocked_composer with Unblock; a frozen one's to frozen_composer,
     * with nothing to press (docs/client.md "Frozen accounts"). Nothing changes in We.
     */
    private void UpdateBlockedComposer()
    {
        var other = _selectedContact is { } chat && !TaoGroups.IsSharedChat(chat.AccountId) && chat.AccountId != _publicIdentity?.AccountId;
        var blocked = other && IsBlocked(_selectedContact!.AccountId);
        var frozen = other && !blocked && IsFrozenContact(_selectedContact!.AccountId);
        BlockedComposerBar.Visibility = blocked ? Visibility.Visible : Visibility.Collapsed;
        FrozenComposerBar.Visibility = frozen ? Visibility.Visible : Visibility.Collapsed;
        ComposerArea.Visibility = blocked || frozen ? Visibility.Collapsed : Visibility.Visible;
        if (frozen) FrozenComposerText.Text = TaoText.Get("frozen_composer");
        UpdateCallButtons();
        UpdateGroupChatState(); // A group gives the composer's place to its own bar (docs/group-chats.md §6.3).
        if (!blocked) return;
        BlockedComposerText.Text = TaoText.Get("blocked_composer", _selectedContact!.DisplayName);
        BlockedUnblockButton.Content = TaoText.Get("unblock_button");
    }

    private async void BlockedUnblock_Click(object sender, RoutedEventArgs args)
    {
        if (_selectedContact is { } chat) await GuardAsync(() => UnblockAsync(chat.AccountId));
    }

    /** Settings › Blocked: each blocked account with Unblock, or blocked_list_empty. */
    private async Task ShowBlockedListAsync()
    {
        try { await RefreshBlocksAsync(); } catch (Exception) { /* The kept list is shown. */ }
        var content = new StackPanel { Spacing = 8, MinWidth = 340 };
        ContentDialog? dialog = null;
        string? unblock = null;
        if (_blocked.Count == 0) content.Children.Add(new TextBlock { Text = TaoText.Get("blocked_list_empty"), Opacity = 0.7 });
        foreach (var (accountId, _) in _blocked.OrderByDescending(pair => pair.Value))
        {
            var button = new Button { Content = TaoText.Get("unblock_button") };
            button.Click += (_, _) => { unblock = accountId; dialog?.Hide(); };
            content.Children.Add(Row(NameOf(accountId), "", null, button));
        }
        dialog = new ContentDialog
        {
            Title = TaoText.Get("blocked_list_title"), Content = new ScrollViewer { Content = content, MaxHeight = 480 },
            CloseButtonText = TaoText.Get("common_done"), DefaultButton = ContentDialogButton.Close, XamlRoot = XamlRoot
        };
        await dialog.ShowAsync();
        if (unblock is null) return;
        await UnblockAsync(unblock);
        await ShowBlockedListAsync();
    }

    /** Who wrote a message of We or of a group. */
    private string? SharedChatAuthor(string chatId, string messageId) => chatId == TaoWe.ChatId
        ? _weAuthors.GetValueOrDefault(messageId) : GroupAuthors(chatId).GetValueOrDefault(messageId)?.Author;

    /** report_message in a message's menu: someone else's message, not one's own, not Saved Messages. */
    private string? ReportableAuthor(TaoMessageViewModel message) =>
        !_supportsReports || message.IsOutgoing || message.ContactId == _publicIdentity?.AccountId ? null
        : TaoGroups.IsSharedChat(message.ContactId) ? SharedChatAuthor(message.ContactId, message.MessageId) is { } author && author != _publicIdentity?.AccountId ? author : null
        : message.ContactId;

    /**
     * The report dialog (docs/client-ui.md §4.22.3): a reason, a comment, the last 20 messages the account sent in this
     * chat newest first (the one whose menu opened it checked) and Also block, on. Send Report posts POST /v1/reports with
     * each checked message's key whenever the broker still holds its envelope and it verifies, then blocks when asked.
     */
    private async Task ShowReportAsync(string reportedAccountId, string? chatId, string? checkedMessageId = null, string? miniAppInstanceId = null)
    {
        if (_publicIdentity is not { } own || _identity is not { } identity) return;
        var name = NameOf(reportedAccountId);
        IReadOnlyList<TaoStoredMessage> candidates = chatId is null ? [] : TaoReport.Candidates(await _localStore.GetMessagesAsync(chatId), reportedAccountId, own.AccountId,
            id => SharedChatAuthor(chatId, id));
        var reasons = new RadioButtons { Header = TaoText.Get("report_reason_header"), MaxColumns = 2 };
        foreach (var reason in TaoReport.Reasons) reasons.Items.Add(new RadioButton { Content = TaoText.Get("report_reason_" + reason), Tag = reason });
        var comment = new TextBox { Header = TaoText.Get("report_comment"), AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MaxLength = TaoReport.MaxComment, MinHeight = 64 };
        var boxes = candidates.Select(message => new CheckBox
        {
            Content = TaoReport.Preview(message), Tag = message,
            IsChecked = checkedMessageId is not null && (message.MessageId == checkedMessageId || message.TransportMessageId == checkedMessageId),
        }).ToList();
        var alsoBlock = new ToggleSwitch { Header = TaoText.Get("report_also_block", name), IsOn = true };
        var error = new TextBlock { TextWrapping = TextWrapping.Wrap, Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["SystemFillColorCriticalBrush"] };
        var content = new StackPanel { Spacing = 12, MinWidth = 380 };
        content.Children.Add(reasons);
        content.Children.Add(comment);
        if (boxes.Count > 0)
        {
            content.Children.Add(new TextBlock { Text = TaoText.Get("report_messages_header").ToUpperInvariant(), Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"], Opacity = 0.7 });
            foreach (var box in boxes) content.Children.Add(box);
            content.Children.Add(new TextBlock { Text = TaoText.Get("report_messages_footer"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 });
        }
        if (_supportsBlocks && !IsBlocked(reportedAccountId) && reportedAccountId != own.AccountId) content.Children.Add(alsoBlock);
        content.Children.Add(error);
        var dialog = new ContentDialog
        {
            Title = TaoText.Get("report_title"), Content = new ScrollViewer { Content = content, MaxHeight = 520 },
            PrimaryButtonText = TaoText.Get("report_send"), CloseButtonText = TaoText.Get("common_cancel"), DefaultButton = ContentDialogButton.Primary,
            IsPrimaryButtonEnabled = false, XamlRoot = XamlRoot
        };
        reasons.SelectionChanged += (_, _) => dialog.IsPrimaryButtonEnabled = reasons.SelectedItem is RadioButton;
        var sent = false;
        dialog.PrimaryButtonClick += async (_, click) =>
        {
            var deferral = click.GetDeferral();
            click.Cancel = true;
            dialog.IsPrimaryButtonEnabled = false;
            error.Text = "";
            try
            {
                EnsureServerClient();
                var server = _server!;
                var reason = (string)((RadioButton)reasons.SelectedItem).Tag;
                var messages = new List<TaoReport.Message>();
                foreach (var box in boxes.Where(box => box.IsChecked == true))
                {
                    var message = (TaoStoredMessage)box.Tag;
                    var transportId = message.TransportMessageId ?? message.MessageId;
                    messages.Add(new(transportId, TaoReport.ShownText(message), message.Attachments ?? [], await MessageKeyAsync(server, identity, transportId)));
                }
                await server.ReportAsync(TaoReport.Body(reportedAccountId, reason, comment.Text, messages, miniAppInstanceId));
                sent = true;
                if (content.Children.Contains(alsoBlock) && alsoBlock.IsOn) await BlockAsync(reportedAccountId);
                click.Cancel = false;
            }
            catch (HttpRequestException failure) when ((int?)failure.StatusCode == 429) { error.Text = TaoText.Get("report_too_many"); }
            catch (Exception failure) { error.Text = TaoText.Get("report_failed", failure.Message); }
            finally { dialog.IsPrimaryButtonEnabled = !sent && reasons.SelectedItem is RadioButton; deferral.Complete(); }
        };
        await dialog.ShowAsync();
        if (sent) ConnectionStatus.Text = TaoText.Get("report_sent");
    }

    /**
     * message_key for one reported message: the envelope while the broker holds it, its signature checked under the
     * signer's key as decryption would, the key derived by tao-core. Null when it is gone or does not verify: the
     * message then goes as the reporter describes it, unverified.
     */
    private async Task<string?> MessageKeyAsync(TaoServerClient server, TaoIdentityHandle identity, string transportMessageId)
    {
        try
        {
            if (await server.GetEnvelopeAsync(transportMessageId) is not { } envelope) return null;
            var contacts = (await _localStore.GetContactsAsync()).ToDictionary(contact => contact.AccountId);
            // A blocked person's message can still be reported: its key is checked, not dropped.
            if (await VerifyIncomingAsync(envelope, contacts, fromHistory: true, dropBlocked: false) != TaoEnvelopeVerification.Disposition.Take) return null;
            return TaoCore.MessageKeyForEnvelope(identity, envelope);
        }
        catch (Exception error) when (error is HttpRequestException or InvalidOperationException or InvalidDataException) { return null; }
    }

    private string? TakeBlockedNotice()
    {
        var notice = _blockedNotice;
        _blockedNotice = null;
        return notice;
    }

    /** "Being blocked": the words for a send, a contact request or an upload the other side refused. */
    private string Describe(Exception error, string? accountId)
    {
        if (error is TaoBlockedByPeerException) return error.Message;
        if (TaoBrokerError.Of(error) == "blocked" && accountId is not null) return TaoText.Get("blocked_by_peer", NameOf(accountId));
        return error.Message;
    }

    /** A queued send's failure: blocked_by_peer alone (nothing is queued then), anything else as "… queued · reason". */
    private string Queued(string what, Exception error, string? accountId) =>
        error is TaoBlockedByPeerException || TaoBrokerError.Of(error) == "blocked" ? Describe(error, accountId) : TaoText.Get("status_queued", what, error.Message);
}
