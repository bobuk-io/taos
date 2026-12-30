using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace TaoWindows;

public sealed partial class MainPage
{
    // Ephemeral replies never go into SQLite, drafts, notifications or a file. Closing the app discards them.
    private readonly Queue<(string Text, string Name)> _pendingSecretReplies = new();
    private bool _showingSecretReplies;
    private ContentDialog? _secretReplyDialog;
    /** Secret requests whose answer is on its way to the broker (docs/protocol.md "Secret Requests"): one send per request. */
    private readonly HashSet<string> _answeringSecrets = new(StringComparer.Ordinal);

    private void ShowPendingSecretReplies()
    {
        if (_showingSecretReplies || !InFront || _pendingSecretReplies.Count == 0) return;
        DispatcherQueue.TryEnqueue(async () =>
        {
            if (_showingSecretReplies || !InFront) return;
            _showingSecretReplies = true;
            try
            {
                while (_pendingSecretReplies.Count > 0 && InFront)
                {
                    if (VisualTreeHelper.GetOpenPopupsForXamlRoot(XamlRoot).Any(popup => popup.IsOpen)) return;
                    var reply = _pendingSecretReplies.Dequeue();
                    await ShowIncomingSecretAsync(reply.Text, reply.Name);
                }
            }
            catch (Exception error) { ConnectionStatus.Text = TaoText.Get("secret_reply_failed", error.Message); }
            finally { _showingSecretReplies = false; }
        });
    }

    private void DiscardSecretReplies()
    {
        _pendingSecretReplies.Clear();
        _secretReplyDialog?.Hide();
        _secretReplyDialog = null;
    }

    /**
     * Answers a bot's secret request (docs/protocol.md "Secret Requests"). The sheet names who
     * gets the answer — the chat's peer, with a short id, since a prompt is the requester's word. One send per request: not
     * again once answered, nor while one is on its way. Sent at once, never through the outbox (the secret is stored nowhere),
     * and the request is marked answered only once the broker took the answer — a failure leaves it unanswered, to try again.
     */
    private async Task AnswerSecretRequestAsync(TaoMessageViewModel message)
    {
        if (message.SecretRequest is not { IsAnswered: false } request || message.IsOutgoing || _identity is not { } identity) return;
        if (_answeringSecrets.Contains(request.RequestId)) return;
        var contact = _contacts.FirstOrDefault(item => item.AccountId == message.ContactId);
        if (contact is null || TaoGroups.IsSharedChat(contact.AccountId)) return;
        // docs/client.md "Key pinning": nothing is sealed to a key held aside.
        if (contact.PendingKeys is not null) { ConnectionStatus.Text = HeldKeysNotice(contact); return; }

        var secretField = new PasswordBox { PlaceholderText = request.Placeholder ?? string.Empty, MinWidth = 320 };
        var sheet = new StackPanel { Spacing = 8 };
        sheet.Children.Add(new TextBlock
        {
            Text = TaoText.Get("secret_answer_goes_to", contact.DisplayName, TaoWe.Short(contact.AccountId)),
            TextWrapping = TextWrapping.Wrap,
            Opacity = 0.8
        });
        sheet.Children.Add(secretField);
        var dialog = new ContentDialog
        {
            Title = request.Prompt,
            Content = sheet,
            PrimaryButtonText = TaoText.Get("common_send"),
            CloseButtonText = TaoText.Get("common_cancel"),
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = Content.XamlRoot
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary || string.IsNullOrWhiteSpace(secretField.Password))
        {
            secretField.Password = string.Empty;
            return;
        }

        // docs/protocol.md "Account trust": the server's operator reads what goes to a server-trusted bot, so it is asked first.
        if (contact.ServerReads && await new ContentDialog
        {
            Title = TaoServerTrust.SecretTitle, Content = new TextBlock { Text = TaoServerTrust.SecretQuestion, TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = TaoText.Get("common_send"), CloseButtonText = TaoText.Get("common_cancel"), DefaultButton = ContentDialogButton.Close, XamlRoot = Content.XamlRoot
        }.ShowAsync() != ContentDialogResult.Primary)
        {
            secretField.Password = string.Empty;
            return;
        }

        var secret = secretField.Password;
        secretField.Password = string.Empty;
        if (!_answeringSecrets.Add(request.RequestId)) return;
        try
        {
            EnsureServerClient();
            await EnsureDeviceRegisteredAsync();
            await _server!.RequestSubscriptionAsync(contact.AccountId);
            var plaintext = JsonSerializer.Serialize(new TaoSecretResponsePayload(
                "v1",
                "tao-silence-secret-response",
                request.RequestId,
                secret), MessageJsonOptions);
            var envelope = TaoCore.CreateMessageEnvelopeJson(
                identity,
                _identityStore.DeviceId,
                contact.AccountId,
                contact.EncryptionPublicKey,
                plaintext,
                "notify");
            await _server.SendEnvelopeAsync(envelope);
            if (!ReferenceEquals(identity, _identity)) return;
            await _localStore.MarkSecretRequestAnsweredAsync(request.RequestId);
            await LoadMessagesAsync(contact);
            ConnectionStatus.Text = TaoText.Get("secret_sent");
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("secret_failed", exception.Message);
        }
        finally
        {
            _answeringSecrets.Remove(request.RequestId);
        }
    }
}
