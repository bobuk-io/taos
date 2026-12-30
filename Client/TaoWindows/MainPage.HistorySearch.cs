using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

public sealed partial class MainPage
{
    private void GlobalHistorySearch_Click(object sender, RoutedEventArgs args) => ShowHistorySearch(null);
    private void SearchMessages_Click(object sender, RoutedEventArgs args) => ShowHistorySearch(_selectedContact?.AccountId);

    private async void ShowHistorySearch(string? initialContactId)
    {
        var identity = _identity;
        if (identity is null) return;
        try
        {
            var store = _localStore;
            var contacts = _contacts.ToList();
            var chatIds = contacts.Select(contact => contact.AccountId).ToList();
            IReadOnlyList<TaoStoredMessage> messages = [];
            long? searchedVersion = null;
            // Opened off the UI thread, and only when some chat changed since the last reading.
            async Task<bool> RefreshSnapshotAsync()
            {
                var known = searchedVersion;
                var (version, snapshot) = await Task.Run(async () =>
                {
                    var now = await store.GetChangesAsync();
                    var read = new List<TaoStoredMessage>();
                    if (now == known) return (now, read);
                    foreach (var chatId in chatIds)
                        read.AddRange((await store.GetHistorySearchMetadataAsync(chatId))
                            .Where(message => !TryGetControlKind(message.Text, out _)));
                    return (now, read);
                });
                if (version == known || !ReferenceEquals(identity, _identity)) return false;
                messages = snapshot;
                searchedVersion = version;
                return true;
            }
            await RefreshSnapshotAsync();
            if (!ReferenceEquals(identity, _identity)) return;
            var scopes = new[] { new HistorySearchScope(null, TaoHistorySearchText.Get("All chats")) }
                .Concat(contacts.Where(contact => !IsSystemFeed(contact.AccountId) && TaoTechnical.ChatListed(contact.Technical, contact.PreviewTime > 0))
                    .Select(contact => new HistorySearchScope(contact.AccountId, contact.DisplayName))).ToList();
            var scope = new ComboBox { ItemsSource = scopes, SelectedIndex = Math.Max(0, scopes.FindIndex(item => item.ContactId == initialContactId)) };
            var query = new TextBox { PlaceholderText = TaoHistorySearchText.Get("Search messages") };
            var results = new ListView { IsItemClickEnabled = true, MaxHeight = 360 };
            var status = new TextBlock { TextWrapping = TextWrapping.Wrap };
            var names = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var contact in contacts) names[contact.AccountId] = contact.DisplayName;
            var asked = 0;
            async Task UpdateResultsAsync()
            {
                var turn = ++asked;
                var (among, text, chat) = (messages, query.Text, (scope.SelectedItem as HistorySearchScope)?.ContactId);
                var rows = await Task.Run(() => TaoHistorySearch.Results(among, text, chat)
                    .Select(message => new HistorySearchRow(message, names.GetValueOrDefault(message.ContactId) ?? message.ContactId)).ToList());
                if (turn != asked) return; // Another word was typed meanwhile; its answer is on the way.
                results.ItemsSource = rows;
                status.Text = text.Trim().Length > 0 && rows.Count == 0 ? TaoHistorySearchText.Get("No messages found") : "";
            }
            // The search waits for a pause in the typing (docs/client.md "Windows").
            var typing = DispatcherQueue.CreateTimer();
            typing.Interval = TimeSpan.FromMilliseconds(250);
            typing.IsRepeating = false;
            typing.Tick += async (_, _) => await GuardAsync(UpdateResultsAsync);
            query.TextChanged += (_, _) => { typing.Stop(); typing.Start(); };
            scope.SelectionChanged += async (_, _) => await GuardAsync(UpdateResultsAsync);
            HistorySearchRow? selected = null;
            var dialog = new ContentDialog
            {
                Title = TaoHistorySearchText.Get("Search messages"),
                Content = new StackPanel
                {
                    Spacing = 10,
                    Children = { query, scope, new TextBlock
                    {
                        Text = TaoHistorySearchText.Get("Searches decrypted history on this device only. Older messages not retained here cannot be recovered by search."),
                        TextWrapping = TextWrapping.Wrap
                    }, status, results }
                },
                CloseButtonText = TaoHistorySearchText.Get("Done"),
                XamlRoot = Content.XamlRoot
            };
            results.ItemClick += (_, args) => { selected = args.ClickedItem as HistorySearchRow; dialog.Hide(); };
            var refreshTimer = DispatcherQueue.CreateTimer();
            refreshTimer.Interval = TimeSpan.FromSeconds(2);
            var refreshing = false;
            var dialogOpen = true;
            refreshTimer.Tick += async (_, _) =>
            {
                if (refreshing || !dialogOpen || !ReferenceEquals(identity, _identity)) return;
                refreshing = true;
                try { if (await RefreshSnapshotAsync() && dialogOpen) await UpdateResultsAsync(); }
                catch (Exception) { if (dialogOpen) status.Text = TaoHistorySearchText.Get("Could not search local history"); }
                finally { refreshing = false; }
            };
            refreshTimer.Start();
            try { await dialog.ShowAsync(); }
            finally { dialogOpen = false; refreshTimer.Stop(); typing.Stop(); }
            if (selected is null || !ReferenceEquals(identity, _identity)) return;
            // A result may be edited/deleted after display or even during selection. Resolve it again.
            var chosen = selected.Message;
            var retained = await Task.Run(() => store.GetHistorySearchMetadataAsync(chosen.ContactId));
            if (!ReferenceEquals(identity, _identity)) return;
            var target = TaoHistorySearch.RetainedMatch(retained, selected.Message.MessageId, query.Text, (scope.SelectedItem as HistorySearchScope)?.ContactId);
            if (target is null) { ConnectionStatus.Text = TaoText.Get("search_result_gone"); return; }
            var selectedContact = _contacts.FirstOrDefault(contact => contact.AccountId == target.ContactId);
            if (selectedContact is null) return;
            await SelectContactAsync(selectedContact);
            if (!ReferenceEquals(identity, _identity) || _selectedContact?.AccountId != selectedContact.AccountId) return;
            if (target.ThreadRootMessageId is { } rootId)
            {
                await OpenThreadAsync(target.ContactId, rootId);
                if (!ReferenceEquals(identity, _identity) || _selectedContact?.AccountId != selectedContact.AccountId) return;
                var reply = ThreadMessages.FirstOrDefault(message => message.MessageId == target.MessageId);
                if (reply is not null) JumpTo(ThreadMessagesList, reply);
            }
            else
            {
                var row = await ReachMessageAsync(selectedContact, target.MessageId);
                if (row is not null) JumpTo(MessagesList, row);
            }
        }
        catch (Exception)
        {
            if (ReferenceEquals(identity, _identity)) ConnectionStatus.Text = TaoHistorySearchText.Get("Could not search local history");
        }
    }

    private sealed record HistorySearchScope(string? ContactId, string Name)
    {
        public override string ToString() => Name;
    }

    private sealed record HistorySearchRow(TaoStoredMessage Message, string ContactName)
    {
        public override string ToString() => $"{ContactName} · {DateTimeOffset.FromUnixTimeMilliseconds(TaoTimestamp.Milliseconds(Message.SentAt)).ToLocalTime():g}\n{TaoHistorySearch.SearchText(Message)}";
    }
}
