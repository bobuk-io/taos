using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

if (args is ["--ui-broker", var fixtureDirectory])
{
    await TaoUiBroker.RunAsync(fixtureDirectory);
    return;
}

// Every store the tests open is sealed (docs/client.md "Local store encryption") under this process's key.
TaoLocalSeal.Process = new TaoLocalSeal(System.Security.Cryptography.RandomNumberGenerator.GetBytes(TaoLocalSeal.KeyLength));
await TaoLocalStoreSealTests.RunAsync();
await TaoPortableSettingsTests.RunAsync();
await TaoStoreScopeTests.RunAsync();
await TaoHistorySearchTests.RunAsync();
await TaoReadStateTests.RunAsync();
await TaoChatListTests.RunAsync();
await TaoOutboxTests.RunAsync();
await TaoChatPageTests.RunAsync();
await TaoMuteAndToastTests.RunAsync();
await TaoLinkPreviewTests.RunAsync();
TaoAccountSpaceTests.Run();
await TaoUpdateNoticeTests.RunAsync();
await TaoCallTests.RunAsync();
await TaoCallTilesTests.RunAsync();
await TaoLiveKitTests.RunAsync();
await TaoDetailsTests.RunAsync();
TaoFullSyncTests.Run();
TaoMarkdownTests.Run();
TaoLongTextTests.Run();
TaoWindowTests.Run();
TaoStringsTests.Run();
TaoLinkTests.Run();
TaoThemeTests.Run();
TaoCustomColoursTests.Run();
await TaoTechnicalAndSoundTests.RunAsync();
await TaoReplyTests.RunAsync();
TaoAccountCleanupTests.Run();
await TaoBlobFilesTests.RunAsync();
TaoAlbumTests.Run();

var rawExport = JsonSerializer.Serialize(new
{
    version = "v1",
    signing_private_key = EncodeBase64Url(Enumerable.Range(1, 32).Reverse().Select(value => (byte)value).ToArray()),
    encryption_private_key = EncodeBase64Url(Enumerable.Range(1, 32).Select(value => (byte)value).ToArray())
});

using var identity = TaoCore.ImportRaw(rawExport);
var publicIdentity = TaoCore.ReadPublicIdentity(identity);
if (publicIdentity.AccountId != "AEdMLa1Yg4jfrbvWb5ql3OyCPRVwISKaF20kqsuxIfO")
{
    throw new InvalidOperationException("The Rust/.NET account identity vector did not match.");
}

TaoKeyPinningTests.Run(identity, publicIdentity);
TaoEnvelopeVerificationTests.Run(identity, publicIdentity);
TaoKeyRotationTests.Run();
TaoCoreSecurityTests.Run();
TaoRetiredKeysTests.Run();
await TaoOwnerCheckTests.RunAsync();
TaoW12DeviceTests.Run();
await TaoDeviceKeysTests.RunAsync();
TaoPushTextTests.Run(identity, publicIdentity);
await TaoKeyPinningTests.RunPersistenceAsync(identity, publicIdentity);
await TaoTrustAndTransferTests.RunAsync(identity, publicIdentity);
await TaoTransferV2Tests.RunAsync(identity);
using (var generated = TaoCore.Generate())
using (var imported = TaoCore.ImportTransfer(TaoCore.TransferLink(generated, "test-device", "Windows", "https://chat.example.org")))
    if (TaoCore.ReadPublicIdentity(imported) != TaoCore.ReadPublicIdentity(generated)) throw new InvalidOperationException("Generated identity transfer round-trip failed.");
var transferQr = TaoCore.TransferLink(identity, "test-device", "Windows", "https://chat.example.org");
var qrPixels = TaoQrCode.Encode(transferQr);
if (TaoQrCode.Decode(qrPixels.Pixels, qrPixels.Width, qrPixels.Height) != transferQr) throw new InvalidOperationException("Account QR encode/decode changed the transfer payload.");
var invitation = TaoInvitation.Parse("taos://invite?server=https%3A%2F%2Fexample.org&code=0123456789abcdefghij");
if (invitation != new TaoInvitation("https://example.org", "0123456789abcdefghij")) throw new InvalidOperationException("Invitation link did not set its server.");
try { TaoInvitation.Parse("http://untrusted.example/invite/0123456789abcdefghij"); throw new InvalidOperationException("Cleartext invitation accepted."); }
catch (ArgumentException) { }
await TaoServerAddressTests.RunAsync(identity, publicIdentity);
await TaoWipeTests.RunAsync(identity, publicIdentity);
await TaoSignedOrdersTests.RunAsync(identity, publicIdentity);
await TaoBlockReportTests.RunAsync(identity, publicIdentity);
await TaoFreezeTests.RunAsync(identity, publicIdentity);
await TaoParityTransportTests.RunAsync(identity, publicIdentity);
await TaoRequestV2AndSystemTests.RunAsync(identity, publicIdentity);
await TaoLiveConnectionTests.RunAsync(identity, publicIdentity);
await TaoWeTests.RunAsync(identity, publicIdentity);
await TaoGroupTests.RunAsync(identity, publicIdentity);
await TaoChatRevisionTests.RunAsync();
await TaoUpdateOrderTests.RunAsync();
await TaoGroupBrokerTests.RunAsync();
await TaoSignedOrdersBrokerTests.RunAsync();
await TaoDeviceKeysBrokerTests.RunAsync();
await TaoTransferV2Tests.RunBrokerAsync();
await TaoRetiredKeysBrokerTests.RunAsync();
await TaoResponseTransportTests.RunAsync(identity);
await TaoFileTransferTests.RunAsync(identity);
await TaoFilePartsTests.RunAsync(identity);
await TaoLocationTests.RunAsync(identity);
await TaoFileVaultTests.RunAsync(identity, publicIdentity);
await TaoHistoryHydratorTests.RunAsync(identity, publicIdentity);
await TaoMessageDeletionTests.RunAsync(identity, publicIdentity);
await TaoAccountProfileTests.RunAsync(identity, publicIdentity);
await TaoVideoTests.RunAsync(identity, publicIdentity);

var savedEnvelopeJson = TaoSavedMessages.CreateEnvelope(identity, "interop-smoke-device",
    JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-message", text = "saved", attachments = Array.Empty<object>() }));
using (var savedEnvelope = JsonDocument.Parse(savedEnvelopeJson))
{
    var savedRoot = savedEnvelope.RootElement;
    if (savedRoot.GetProperty("sender_account_id").GetString() != publicIdentity.AccountId
        || savedRoot.GetProperty("recipient_account_id").GetString() != publicIdentity.AccountId
        || savedRoot.GetProperty("push_behavior").GetString() != "suppress")
        throw new InvalidOperationException("Saved envelope must be self-addressed and quiet.");
    using var savedPayload = JsonDocument.Parse(TaoCore.DecryptText(identity, savedRoot.GetRawText()));
    if (savedPayload.RootElement.GetProperty("sync_recipient_account_id").GetString() != publicIdentity.AccountId)
        throw new InvalidOperationException("Saved sibling route was not encrypted into payload.");
}
await TaoBlobTransportTests.RunAsync(identity, publicIdentity);
await TaoContentSecurityTests.RunAsync(identity, publicIdentity);

var registration = TaoCore.RegistrationJson(identity, "Interop Smoke Test");
if (!registration.Contains("key_bundle_signature", StringComparison.Ordinal))
{
    throw new InvalidOperationException("Account registration was not signed.");
}

var signedRequest = TaoCore.SignRequest(
    identity,
    "GET",
    "/v1/roster",
    1_790_000_000,
    "interop-smoke-nonce",
    ReadOnlySpan<byte>.Empty,
    "interop-smoke-device");
if (signedRequest.Signature.Length == 0 || signedRequest.AccountId != publicIdentity.AccountId)
{
    throw new InvalidOperationException("The Rust request-signing API did not return a valid signature.");
}

const string messageText = "WinUI interop smoke test";
var envelopeJson = TaoCore.CreateMessageEnvelopeJson(
    identity,
    "interop-smoke-device",
    publicIdentity.AccountId,
    publicIdentity.EncryptionPublicKey,
    messageText);
using var envelopeDocument = JsonDocument.Parse(envelopeJson);
var root = envelopeDocument.RootElement;
var decryptedText = TaoCore.DecryptText(identity, envelopeJson);
if (decryptedText != messageText)
{
    throw new InvalidOperationException("The Rust/.NET message encryption round-trip failed.");
}
// docs/protocol.md "Envelope v2": what the core seals says v2, and the record keeps it on the way back.
if (root.GetProperty("version").GetString() != "v2"
    || JsonSerializer.Deserialize<MessageEnvelope>(envelopeJson)!.Version != "v2")
{
    throw new InvalidOperationException("The core must seal envelope v2, and the record must keep its version.");
}

if (root.GetProperty("sent_at").GetInt64() < 100_000_000_000)
    throw new InvalidOperationException("New Windows envelopes must use milliseconds.");
VerifyMixedEpochOrdering();
await VerifyStreamPersistenceAsync();
Console.WriteLine("Windows .NET/Rust FFI and message persistence smoke tests passed.");

static void VerifyMixedEpochOrdering()
{
    var old = new TaoStoredMessage("old", "chat", "incoming", "old", 1_782_730_113, null, "received");
    var recent = new TaoStoredMessage("recent", "chat", "incoming", "new", 1_782_730_113_123, 10, "received");
    var later = recent with { MessageId = "later", SentAt = 1_782_730_114_123, ServerSequence = null };
    if (!TaoTimestamp.Order([later, recent, old]).Select(m => m.MessageId).SequenceEqual(["old", "recent", "later"]))
        throw new InvalidOperationException("Legacy timestamps must not sort after new messages.");
    if (DateTimeOffset.FromUnixTimeMilliseconds(TaoTimestamp.Milliseconds(old.SentAt)).ToString("u") != "2026-06-29 10:48:33Z")
        throw new InvalidOperationException("Legacy message display date is wrong.");
    if (old.SentAt != 1_782_730_113 || TaoTimestamp.Milliseconds(100_000_000_000) != 100_000_000_000)
        throw new InvalidOperationException("Epoch normalization changed the wire value or threshold.");
}

static async Task VerifyStreamPersistenceAsync()
{
    var databasePath = Path.Combine(Path.GetTempPath(), $"tao-stream-smoke-{Guid.NewGuid():N}.db");
    try
    {
        var store = new TaoLocalStore(databasePath);
        await store.InitializeAsync();
        await store.ReplaceRosterAsync(
            [TaoTestIdentity.Contact("stream-peer", "Roster Name")],
            []);
        var avatar = new TaoMessageAttachmentPayload(
            "image",
            "avatar.png",
            "image/png",
            EncodeBase64Url(new byte[] { 1, 2, 3 }));
        await store.SaveContactProfileAsync(TaoTestIdentity.Public("stream-peer").AccountId, "IAM Name", avatar);
        var savedContact = (await store.GetContactsAsync()).Single();
        if (savedContact.DisplayName != "IAM Name" || savedContact.Avatar != avatar)
        {
            throw new InvalidOperationException("IAM contact profile data was not persisted.");
        }

        await store.SaveIncomingAsync(new TaoStoredMessage(
            "stream-target",
            "peer-account",
            "incoming",
            "",
            1_000,
            1,
            "received"));

        await store.ApplyStreamUpdateAsync(
            "delta-envelope-1",
            "stream-target",
            "peer-account",
            "incoming",
            "append",
            "partial ",
            2_000,
            2);
        await store.ApplyStreamUpdateAsync(
            "delta-envelope-1",
            "stream-target",
            "peer-account",
            "incoming",
            "append",
            "partial ",
            2_000,
            2);
        var partial = await store.GetMessagesAsync("peer-account");
        if (partial.Single(message => message.MessageId == "stream-target").Text != "partial ")
        {
            throw new InvalidOperationException("A replayed stream delta was applied more than once.");
        }

        await store.ApplyStreamUpdateAsync(
            "done-envelope",
            "stream-target",
            "peer-account",
            "incoming",
            "done",
            "complete reply",
            3_000,
            3);
        await store.ApplyStreamUpdateAsync(
            "forged-envelope",
            "stream-target",
            "peer-account",
            "outgoing",
            "done",
            "forged reply",
            4_000,
            4);
        var messages = await store.GetMessagesAsync("peer-account");
        if (messages.Count != 1 || messages[0].Text != "complete reply")
        {
            throw new InvalidOperationException("A stream completion or author check failed.");
        }

        await store.SaveOutgoingAsync(
            "editable-message",
            "peer-account",
            "before edit",
            4_000,
            "{}");
        await store.ApplyReactionAsync(
            "reaction-envelope",
            "peer-account",
            "editable-message",
            "peer-account",
            "❤️",
            true);
        await store.ApplyReactionAsync(
            "reaction-envelope",
            "peer-account",
            "editable-message",
            "peer-account",
            "❤️",
            true);
        await store.ApplyEditAsync(
            "edit-envelope",
            "peer-account",
            "editable-message",
            "outgoing",
            "after edit");
        await store.ApplyEditAsync(
            "forged-edit-envelope",
            "peer-account",
            "editable-message",
            "incoming",
            "forged edit");
        await store.ApplyReadReceiptAsync(
            "read-envelope",
            "peer-account",
            "peer-account",
            ["editable-message"]);
        messages = await store.GetMessagesAsync("peer-account");
        var editedMessage = messages.Single(message => message.MessageId == "editable-message");
        if (editedMessage.Text != "after edit" || !editedMessage.IsEdited || !editedMessage.IsRead
            || editedMessage.Reactions?.Count != 1)
        {
            throw new InvalidOperationException("Reaction, edit, read receipt, or edit-author persistence failed.");
        }

        await store.SaveIncomingAsync(new TaoStoredMessage(
            "legacy-delta-envelope",
            "peer-account",
            "incoming",
            "{\"version\":\"v1\",\"kind\":\"tao-silence-stream\"}",
            5_000,
            5,
            "received"));
        await store.RemoveLegacyControlMessagesAsync(["legacy-delta-envelope"]);
        messages = await store.GetMessagesAsync("peer-account");
        if (messages.Count != 2 || messages.Any(message => message.MessageId == "legacy-delta-envelope"))
        {
            throw new InvalidOperationException("Legacy raw stream envelopes were not removed.");
        }

        await store.SaveOutgoingAsync(
            "thread-root",
            "peer-account",
            "Root message",
            6_000,
            "{}",
            "root-client-id",
            "root-transport-id");
        await store.SaveIncomingAsync(new TaoStoredMessage(
            "thread-reply",
            "peer-account",
            "incoming",
            "Reply",
            7_000,
            7,
            "received",
            "reply-client-id",
            "reply-transport-id",
            ThreadRootMessageId: "root-client-id"));
        await store.SaveOutgoingAsync(
            "pending-thread-reply",
            "peer-account",
            "Queued reply",
            8_000,
            "{}",
            "pending-client-id",
            "pending-transport-id",
            "root-client-id");
        var threadRoot = (await store.GetMessagesAsync("peer-account"))
            .Single(message => message.MessageId == "thread-root");
        if (threadRoot.ThreadReplyCount != 2)
        {
            throw new InvalidOperationException("Thread replies were not counted by stable client ID.");
        }
        var thread = await store.GetThreadMessagesAsync("peer-account", "root-transport-id");
        if (thread.Count != 3 || thread[0].MessageId != "thread-root")
        {
            throw new InvalidOperationException("Thread root aliases or replies were not loaded.");
        }
        var pendingThread = (await store.GetPendingMessagesAsync())
            .Single(message => message.MessageId == "pending-thread-reply");
        if (pendingThread.ThreadRootMessageId != "root-client-id")
        {
            throw new InvalidOperationException("The outbox did not preserve thread root metadata.");
        }

        var parsedButtons = TaoInlineBotParser.Parse("Choose\n:::[Run|Run task=>/run] [Stop=>/stop]");
        var miniAppButtons = TaoInlineBotParser.Parse(
            "Board\n:::[Open list|Open list=>tao-mini-app:instance_123]");
        if (parsedButtons.Text != "Choose"
            || parsedButtons.Buttons.Count != 2
            || parsedButtons.Buttons[0] != new TaoBotButton("Run", "Run task", "/run")
            || parsedButtons.Buttons[1] != new TaoBotButton("Stop", "Stop", "/stop")
            || miniAppButtons.Buttons.Single().MiniAppInstanceId != "instance_123")
        {
            throw new InvalidOperationException("Inline bot button markup parsing failed.");
        }

        var sourceMessageId = "bot-keyboard-source";
        await store.SaveIncomingAsync(new TaoStoredMessage(
            sourceMessageId,
            "peer-account",
            "incoming",
            "Choose",
            9_000,
            9,
            "received"));
        var buttonReply = new TaoButtonReplyPayload("Run", "Run task", "/run");
        await store.SaveOutgoingAsync(
            "button-reply",
            "peer-account",
            "Run task",
            10_000,
            "{}",
            buttonReply: buttonReply);
        await store.MarkBotButtonsAnsweredAsync(sourceMessageId);
        messages = await store.GetMessagesAsync("peer-account");
        var answeredSource = messages.Single(message => message.MessageId == sourceMessageId);
        var storedButtonReply = messages.Single(message => message.MessageId == "button-reply");
        var pendingButtonReply = (await store.GetPendingMessagesAsync())
            .Single(message => message.MessageId == "button-reply");
        if (!answeredSource.BotButtonsAnswered
            || storedButtonReply.ButtonReply != buttonReply
            || pendingButtonReply.ButtonReply != buttonReply)
        {
            throw new InvalidOperationException("Button one-shot state or outbox metadata was not persisted.");
        }

        await store.SaveIncomingAsync(new TaoStoredMessage(
            "secret-request-message",
            "peer-account",
            "incoming",
            "Enter the passcode",
            11_000,
            11,
            "received",
            SecretRequest: new TaoSecretRequestInfo("request-1", "Enter the passcode", "1234")));
        await store.MarkSecretRequestAnsweredAsync("request-1");
        var storedSecretRequest = (await store.GetMessagesAsync("peer-account"))
            .Single(message => message.MessageId == "secret-request-message");
        if (storedSecretRequest.SecretRequest is not { IsAnswered: true, Placeholder: "1234" })
        {
            throw new InvalidOperationException("Secret request metadata or answered state was not persisted.");
        }
        if (!await store.MarkSecretResponseShownAsync("secret-response-envelope")
            || await store.MarkSecretResponseShownAsync("secret-response-envelope"))
        {
            throw new InvalidOperationException("Transient secret response deduplication failed.");
        }
        if ((await store.GetMessagesAsync("peer-account")).Any(message => message.Text.Contains("secret value", StringComparison.Ordinal)))
        {
            throw new InvalidOperationException("Secret response plaintext was stored in the message history.");
        }

        var imageAttachment = new TaoMessageAttachmentPayload(
            "image",
            "photo.png",
            "image/png",
            TaoCore.EncodeBase64Url(new byte[] { 0x89, 0x50, 0x4E, 0x47 }),
            "public.png");
        await store.SaveOutgoingAsync(
            "attachment-message",
            "peer-account",
            "Caption",
            12_000,
            "{}",
            attachments: [imageAttachment]);
        var storedAttachmentMessage = (await store.GetMessagesAsync("peer-account"))
            .Single(message => message.MessageId == "attachment-message");
        var pendingAttachmentMessage = (await store.GetPendingMessagesAsync())
            .Single(message => message.MessageId == "attachment-message");
        if (storedAttachmentMessage.Attachments?.Count != 1
            || storedAttachmentMessage.Attachments[0] != imageAttachment
            || pendingAttachmentMessage.Attachments.Count != 1
            || pendingAttachmentMessage.Attachments[0] != imageAttachment)
        {
            throw new InvalidOperationException("Attachment order/data were not preserved through SQLite and outbox.");
        }
    }
    finally
    {
        SqliteConnection.ClearAllPools();
        foreach (var suffix in new[] { "", "-shm", "-wal" })
        {
            var path = databasePath + suffix;
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
    }
}

static string EncodeBase64Url(byte[] value) =>
    Convert.ToBase64String(value).TrimEnd('=').Replace('+', '-').Replace('/', '_');
