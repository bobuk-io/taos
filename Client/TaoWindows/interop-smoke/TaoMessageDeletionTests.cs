using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/** docs/protocol.md "Deleting Messages" and "Contact Cards" as the Windows client implements them. */
internal static class TaoMessageDeletionTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        using var peerIdentity = TaoCore.ImportRaw(JsonSerializer.Serialize(new
        {
            version = "v1",
            signing_private_key = TaoCore.EncodeBase64Url(Enumerable.Range(33, 32).Select(value => (byte)value).ToArray()),
            encryption_private_key = TaoCore.EncodeBase64Url(Enumerable.Range(65, 32).Select(value => (byte)value).ToArray())
        }));
        var peer = TaoCore.ReadPublicIdentity(peerIdentity);
        VerifyDeletionKeys(identity, own);
        VerifyContactCards(own, peer);
        var root = Path.Combine(Path.GetTempPath(), "tao-deletion-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            await VerifyTombstonesAsync(Path.Combine(root, "tombstones.db"), identity, own, peer);
            await VerifyLocalDeletionAsync(Path.Combine(root, "local.db"), identity, own, peer, peerIdentity);
            await VerifyContactCardStorageAsync(Path.Combine(root, "cards.db"), peer);
        }
        finally { SqliteConnection.ClearAllPools(); Directory.Delete(root, true); }
        Console.WriteLine("Deletion keys, tombstones, deleted-id memory, the deletion outbox and contact cards tests passed.");
    }

    private static void VerifyDeletionKeys(TaoIdentityHandle identity, PublicIdentity own)
    {
        string Seal(string plaintext) =>
            TaoCore.CreateMessageEnvelopeJson(identity, "keys", own.AccountId, own.EncryptionPublicKey, plaintext, "suppress");
        static string Json(object payload) => JsonSerializer.Serialize(payload);

        var message = Seal(Json(new { version = "v1", kind = "tao-silence-message", text = "hi", client_message_id = "client-1" }));
        Check(Key(message, "client_message_id") == "client-1" && Key(message, "target_client_message_id") is null
            && Key(message, "thread_root_id") is null, "A message envelope must carry its client_message_id as a deletion key");
        var replyPayload = Json(new { version = "v1", kind = "tao-silence-message", text = "re", client_message_id = "reply-1", thread_root_id = "client-1" });
        var reply = Seal(replyPayload);
        Check(Key(reply, "client_message_id") == "reply-1" && Key(reply, "thread_root_id") == "client-1"
            && Key(TaoDeletionKeys.Attach("{}", replyPayload), "thread_root_id") == "client-1"
            && Key(Seal(Json(new { version = "v1", kind = "tao-silence-message", client_message_id = "c", thread_root_id = (string?)null })), "thread_root_id") is null,
            "A thread reply must carry its root as a deletion key, and only a reply");
        var opened = JsonSerializer.Deserialize<MessageEnvelope>(message)!;
        Check(TaoCore.DecryptText(identity, opened).Contains("client-1", StringComparison.Ordinal),
            "Adding the deletion key changed the sealed envelope");
        foreach (var kind in new[] { "tao-silence-reaction", "tao-silence-edit", "tao-silence-stream" })
        {
            var control = Seal(Json(new { version = "v1", kind, target_client_message_id = "client-1", client_message_id = "not-a-key", thread_root_id = "not-a-key" }));
            Check(Key(control, "target_client_message_id") == "client-1" && Key(control, "client_message_id") is null
                && Key(control, "thread_root_id") is null,
                $"A {kind} envelope must carry only target_client_message_id");
        }
        foreach (var plaintext in new[]
        {
            TaoMessageDeletion.TombstonePayload(["client-1"], 1, null),
            Json(new { version = "v1", kind = "tao-silence-read", client_message_ids = new[] { "client-1" } }),
            Json(new { version = "v1", kind = "tao-silence-secret-request", request_id = "r", client_message_id = "client-1", prompt = "p" }),
            Json(new { version = "v1", kind = "tao-silence-message", text = "bad id", client_message_id = "not valid!" }),
            "legacy raw text"
        })
        {
            var envelope = Seal(plaintext);
            Check(Key(envelope, "client_message_id") is null && Key(envelope, "target_client_message_id") is null,
                "Only messages, reactions, edits and stream chunks with a valid id carry deletion keys");
        }
        var keyed = Json(new { version = "v1", kind = "tao-silence-message", client_message_id = "a.b:c-d_1" });
        Check(TaoDeletionKeys.Attach("{}", keyed) == """{"client_message_id":"a.b:c-d_1"}"""
            && Key(TaoDeletionKeys.Attach(""" { "message_id" : "m" }""", keyed), "message_id") == "m"
            && TaoDeletionKeys.Attach("""{"message_id":"m"}""", "[1]") == """{"message_id":"m"}""",
            "The deletion key must be spliced into any envelope object as valid JSON");
        var saved = TaoSavedMessages.CreateEnvelope(identity, "keys",
            Json(new { version = "v1", kind = "tao-silence-message", text = "saved", client_message_id = "saved-1" }));
        Check(Key(saved, "client_message_id") == "saved-1", "A Saved message must carry its deletion key");
        var savedTombstone = JsonSerializer.Deserialize<MessageEnvelope>(
            TaoSavedMessages.CreateEnvelope(identity, "keys", TaoMessageDeletion.TombstonePayload(["saved-1"], 1, null)))!;
        using var tombstone = JsonDocument.Parse(TaoCore.DecryptText(identity, savedTombstone));
        Check(tombstone.RootElement.GetProperty("sync_recipient_account_id").GetString() == own.AccountId
            && tombstone.RootElement.GetProperty("target_client_message_ids")[0].GetString() == "saved-1",
            "A Saved tombstone must be routed to Saved Messages");
    }

    private static void VerifyContactCards(PublicIdentity own, PublicIdentity peer)
    {
        static JsonElement Element(string json) { using var document = JsonDocument.Parse(json); return document.RootElement.Clone(); }
        var card = TaoContactCard.Read(Element($$"""
            {"account_id":"{{peer.AccountId}}","display_name":"  Wika  ","kind":"robot",
             "signing_public_key":"{{peer.SigningPublicKey}}","encryption_public_key":"{{peer.EncryptionPublicKey}}"}
            """));
        Check(card is { DisplayName: "Wika", Kind: null, Name: "Wika", KindLabel: "Contact", Summary: "Contact: Wika" },
            "A contact card's name or unknown kind was not read leniently");
        Check(TaoContactCard.Read(card!.ToElement()) == card && !card.ToElement().TryGetProperty("kind", out _),
            "A contact card must round-trip and omit what it does not know");
        Check(TaoContactCard.Read(Element("""{"account_id":"a","signing_public_key":"s"}""")) is null
            && TaoContactCard.Read(Element("\"Wika\"")) is null && TaoContactCard.Read(null) is null,
            "A card without its id and both keys must be ignored");
        Check(card.KeysMatch(new AccountProfile(peer.AccountId, "Wika", null, peer.SigningPublicKey, peer.EncryptionPublicKey))
            && !card.KeysMatch(new AccountProfile(peer.AccountId, "Wika", null, peer.SigningPublicKey, own.EncryptionPublicKey)),
            "Add must compare both keys with the broker's");
    }

    private static async Task VerifyTombstonesAsync(string databasePath, TaoIdentityHandle identity, PublicIdentity own, PublicIdentity peer)
    {
        const string other = "other-account";
        var store = new TaoLocalStore(databasePath);
        await store.InitializeAsync();
        await store.ReplaceRosterAsync([new TaoContact(peer.AccountId, "Peer", peer.EncryptionPublicKey, peer.SigningPublicKey, "person"),
            new TaoContact(other, "Other", "encryption", "signing", "person"), TaoSavedMessages.Contact(own)], []);
        var contacts = new HashSet<string>(StringComparer.Ordinal) { peer.AccountId, other, own.AccountId };
        Task<TaoDeletionResult?> Apply(string sender, string envelopeId, string plaintext) => TaoRetainedControlIngestion.ApplyAsync(store,
            new MessageEnvelope(envelopeId, sender, "device", own.AccountId, 1_790_000_000_000, "", "", "", null),
            plaintext, sender == own.AccountId, own.AccountId, contacts, null);
        async Task<List<string>> Ids(string chat) => (await store.GetMessagesAsync(chat)).Select(message => message.MessageId).Order().ToList();

        var blob = new TaoBlobDescriptor(new string('a', 32), TaoBlobCrypto.Encode(new byte[32]), new string('b', 64), 4);
        await store.SaveIncomingAsync(new TaoStoredMessage("m1", peer.AccountId, "incoming", "first words", 1000, 1, "received", "m1", "t1",
            Attachments: [new TaoMessageAttachmentPayload("file", "a.bin", "application/octet-stream", "", Blob: blob)]));
        await store.SaveIncomingAsync(new TaoStoredMessage("m2", peer.AccountId, "outgoing", "mine", 2000, 2, "sent", "m2", "t2"));
        await store.SaveIncomingAsync(new TaoStoredMessage("r1", peer.AccountId, "incoming", "reply", 3000, 3, "received", "r1", "tr1",
            ThreadRootMessageId: "m1"));
        await store.SaveIncomingAsync(new TaoStoredMessage("x1", other, "incoming", "elsewhere", 4000, 4, "received", "x1", "tx1"));
        await store.ApplyReactionAsync("reaction-1", peer.AccountId, "m1", peer.AccountId, "👍", true);

        Check(await Apply(other, "tomb-other", TaoMessageDeletion.TombstonePayload(["m1", "r1"], 1, null)) is { Removed.Count: 0 }
            && (await Ids(peer.AccountId)).SequenceEqual(["m1", "m2", "r1"]), "A tombstone removed messages of another chat");
        Check(await Apply(peer.AccountId, "tomb-we", JsonSerializer.Serialize(new
            {
                version = "v1", kind = "tao-silence-delete", target_client_message_ids = new[] { "m1" }, deleted_at = 1, chat = "we"
            })) is null && await Apply("stranger", "tomb-stranger", TaoMessageDeletion.TombstonePayload(["m1"], 1, null)) is null,
            "A We tombstone or one from outside the roster must change nothing");

        // A thread goes with its root: the peer's tombstone names only m1, and its reply r1 goes too.
        var deletion = await Apply(peer.AccountId, "tomb-1", TaoMessageDeletion.TombstonePayload(["m1"], 1, null));
        Check(deletion is { NewlyDeleted: true } && deletion.Removed.Select(message => message.MessageId).Order().SequenceEqual(["m1", "r1"])
            && deletion.Removed.Single(message => message.MessageId == "m1") is { TransportMessageId: "t1", WasPending: false } rootMessage
            && rootMessage.Files.Single().FileId == blob.FileId, "The peer's tombstone did not remove the thread and report the root's file");
        Check((await Ids(peer.AccountId)).SequenceEqual(["m2"]), "Deleting a thread root must take its replies too");
        Check(TaoHistorySearch.Results(await store.GetHistorySearchMetadataAsync(peer.AccountId), "first words").Count == 0,
            "A deleted message is still searchable");
        Check(await Apply(peer.AccountId, "tomb-1", TaoMessageDeletion.TombstonePayload(["m1"], 1, null)) is { NewlyDeleted: false, Removed.Count: 0 },
            "A replayed tombstone must change nothing");

        // Later copies (under either id), reactions, edits, stream chunks and replies to the deleted root are dropped.
        await store.SaveIncomingAsync(new TaoStoredMessage("m1", peer.AccountId, "incoming", "first again", 1000, 1, "received", "m1", "t1"));
        await store.SaveIncomingAsync(new TaoStoredMessage("t1", peer.AccountId, "incoming", "legacy copy", 1000, 1, "received", null, "t1"));
        await store.SaveIncomingAsync(new TaoStoredMessage("r1", peer.AccountId, "incoming", "reply again", 3000, 3, "received", "r1", "tr1",
            ThreadRootMessageId: "m1"));
        await store.SaveIncomingAsync(new TaoStoredMessage("r2", peer.AccountId, "incoming", "late reply", 3500, 4, "received", "r2", "tr2",
            ThreadRootMessageId: "t1"));
        await store.ApplyReactionAsync("reaction-late", peer.AccountId, "m1", peer.AccountId, "❤️", true);
        await store.ApplyEditAsync("edit-late", peer.AccountId, "t1", "incoming", "edited");
        await store.ApplyStreamUpdateAsync("stream-late", "m1", peer.AccountId, "incoming", "append", "chunk", 5000, 5);
        Check((await Ids(peer.AccountId)).SequenceEqual(["m2"]) && await RetainedControlsAsync(databasePath, peer.AccountId) == 0,
            "A late copy, reaction, edit, stream chunk or reply brought a deleted thread back");

        // A tombstone for a message this device never had is remembered all the same.
        Check(await Apply(peer.AccountId, "tomb-early", TaoMessageDeletion.TombstonePayload(["future"], 1, null)) is { NewlyDeleted: true, Removed.Count: 0 },
            "A tombstone for an unknown message must still be remembered");
        await store.SaveIncomingAsync(new TaoStoredMessage("future", peer.AccountId, "incoming", "late", 6000, 6, "received", "future", "tf"));
        Check(!(await Ids(peer.AccountId)).Contains("future"), "A message that arrived after its tombstone was shown");

        // Deleting a reply deletes that reply only; a root this device never had still takes the replies it has.
        await store.SaveIncomingAsync(new TaoStoredMessage("m3", peer.AccountId, "incoming", "root kept", 7000, 7, "received", "m3", "t3"));
        await store.SaveIncomingAsync(new TaoStoredMessage("r4", peer.AccountId, "incoming", "reply gone", 7100, 8, "received", "r4", "tr4",
            ThreadRootMessageId: "m3"));
        await store.SaveIncomingAsync(new TaoStoredMessage("orphan", peer.AccountId, "incoming", "reply to an unseen root", 7200, 9,
            "received", "orphan", "to", ThreadRootMessageId: "ghost-root"));
        Check(await Apply(peer.AccountId, "tomb-reply", TaoMessageDeletion.TombstonePayload(["r4"], 1, null)) is { Removed.Count: 1 }
            && await Apply(peer.AccountId, "tomb-ghost", TaoMessageDeletion.TombstonePayload(["ghost-root"], 1, null)) is { Removed.Count: 1 } ghost
            && ghost.Removed[0].MessageId == "orphan" && (await Ids(peer.AccountId)).SequenceEqual(["m2", "m3"]),
            "A deleted reply must take only itself, and an unseen root the replies this device has");

        // A self-sync tombstone removes from the chat it names.
        Check(await Apply(own.AccountId, "tomb-sync", TaoMessageDeletion.TombstonePayload(["m2"], 1, peer.AccountId)) is { ContactId: var chat } && chat == peer.AccountId
            && (await Ids(peer.AccountId)).SequenceEqual(["m3"]) && (await Ids(other)).SequenceEqual(["x1"]),
            "A self-sync tombstone must remove from its own chat only");

        // History replay of a Saved message and its tombstone, twice: the message stays away.
        // docs/protocol.md "Envelope v2" binds the id to the ciphertext, so a relabelled fixture opens as it was sealed.
        var savedAs = new Dictionary<string, MessageEnvelope>();
        MessageEnvelope Saved(string id, string payload, long sequence)
        {
            savedAs[id] = JsonSerializer.Deserialize<MessageEnvelope>(TaoSavedMessages.CreateEnvelope(identity, "replay", payload))!;
            return savedAs[id] with { MessageId = id, ServerSequence = sequence };
        }
        var note = Saved("note-envelope", JsonSerializer.Serialize(new
        {
            version = "v1", kind = "tao-silence-message", text = "note", client_message_id = "note", attachments = Array.Empty<object>()
        }), 10);
        var noteTombstone = Saved("note-tombstone", TaoMessageDeletion.TombstonePayload(["note"], 1, null), 11);
        async Task Replay(MessageEnvelope envelope, long? sequence)
        {
            var plaintext = TaoCore.DecryptText(identity, savedAs[envelope.MessageId]);
            using var json = JsonDocument.Parse(plaintext);
            var payload = json.RootElement;
            if (payload.GetProperty("kind").GetString() == "tao-silence-delete")
                await TaoRetainedControlIngestion.ApplyAsync(store, envelope, plaintext, true, own.AccountId, contacts, sequence);
            else await store.SaveIncomingAsync(new TaoStoredMessage(payload.GetProperty("client_message_id").GetString()!, own.AccountId,
                "outgoing", payload.GetProperty("text").GetString()!, envelope.SentAt, sequence, "sent", "note", envelope.MessageId));
        }
        Task<HistoryPage> Page(long _) => Task.FromResult(new HistoryPage([noteTombstone, note], false, null, null));
        await TaoHistoryHydrator.ReplayAsync(Page, Replay);
        await TaoHistoryHydrator.ReplayAsync(Page, Replay);
        Check((await store.GetMessagesAsync(own.AccountId)).Count == 0, "History replay brought a deleted Saved message back");
    }

    private static async Task VerifyLocalDeletionAsync(string databasePath, TaoIdentityHandle identity, PublicIdentity own,
        PublicIdentity peer, TaoIdentityHandle peerIdentity)
    {
        var store = new TaoLocalStore(databasePath);
        await store.InitializeAsync();
        await store.ReplaceRosterAsync([new TaoContact(peer.AccountId, "Peer", peer.EncryptionPublicKey, peer.SigningPublicKey, "person"),
            TaoSavedMessages.Contact(own)], []);
        IReadOnlyList<TaoPendingDeletion> Plan(IReadOnlyList<TaoDeletedMessage> removed) =>
            TaoMessageDeletion.Plan(identity, "local", own, peer.AccountId, peer.EncryptionPublicKey, removed, 7000);

        // A message the broker never accepted is only dropped.
        await store.SaveOutgoingAsync("pending-1", peer.AccountId, "unsent", 1000, "{}", "pending-1", "pending-transport");
        var dropped = await store.ApplyDeletionAsync(peer.AccountId, ["pending-1"], Plan);
        Check(dropped.Removed.Single().WasPending && (await store.GetPendingMessagesAsync()).Count == 0
            && (await store.GetPendingDeletionsAsync()).Count == 0, "A pending message must be dropped locally, with nothing to send");

        // An accepted one takes its queued self-sync copy along and leaves two tombstones and the broker call owed.
        var blob = new TaoBlobDescriptor(new string('c', 32), TaoBlobCrypto.Encode(new byte[32]), new string('d', 64), 4);
        await store.SaveOutgoingAsync("sent-1", peer.AccountId, "sent", 2000, "{}", "sent-1", "sent-transport",
            attachments: [new TaoMessageAttachmentPayload("file", "f.bin", "application/octet-stream", "", Blob: blob)]);
        await store.MarkMessageSentAndQueueSyncAsync("sent-1", 5, peer.AccountId, "sync-copy",
            """{"message_id":"sync-copy","client_message_id":"sent-1"}""", 2001);
        await store.EnqueueEnvelopeAsync("unrelated", peer.AccountId, """{"message_id":"unrelated","client_message_id":"other"}""", 2002);
        var deletion = await store.ApplyDeletionAsync(peer.AccountId, ["sent-1"], Plan);
        Check(deletion.Removed.Single() is { WasPending: false, TransportMessageId: "sent-transport" }
            && (await store.GetPendingMessagesAsync()).Select(message => message.MessageId).SequenceEqual(["unrelated"]),
            "Deleting must drop the queued self-sync copy of the message and nothing else");
        var planned = (await store.GetPendingDeletionsAsync()).Single();
        using (var route = JsonDocument.Parse(planned.RouteJson!))
        {
            static List<string> Strings(JsonElement list) => list.EnumerateArray().Select(item => item.GetString()!).ToList();
            var body = route.RootElement;
            Check(body.GetProperty("peer_account_id").GetString() == peer.AccountId
                && Strings(body.GetProperty("client_message_ids")).SequenceEqual(["sent-1"])
                && Strings(body.GetProperty("message_ids")).SequenceEqual(["sent-transport"])
                && Strings(body.GetProperty("file_ids")).SequenceEqual([blob.FileId]), "The broker deletion names the wrong ids");
        }
        var peerTombstone = JsonSerializer.Deserialize<MessageEnvelope>(planned.PeerEnvelopeJson!)!;
        using (var payload = JsonDocument.Parse(TaoCore.DecryptText(peerIdentity, peerTombstone)))
        {
            Check(peerTombstone.RecipientAccountId == peer.AccountId && Key(planned.PeerEnvelopeJson!, "push_behavior") == "suppress"
                && Key(planned.PeerEnvelopeJson!, "client_message_id") is null
                && payload.RootElement.GetProperty("kind").GetString() == "tao-silence-delete"
                && payload.RootElement.GetProperty("target_client_message_ids")[0].GetString() == "sent-1"
                && !payload.RootElement.TryGetProperty("sync_recipient_account_id", out _), "The peer's tombstone is wrong");
        }
        var syncTombstone = JsonSerializer.Deserialize<MessageEnvelope>(planned.SyncEnvelopeJson!)!;
        using (var payload = JsonDocument.Parse(TaoCore.DecryptText(identity, syncTombstone)))
        {
            Check(syncTombstone.RecipientAccountId == own.AccountId
                && payload.RootElement.GetProperty("sync_recipient_account_id").GetString() == peer.AccountId,
                "The self-sync tombstone must name the chat");
        }

        var broker = new Broker { Status = path => path == "/v1/messages/delete" ? HttpStatusCode.ServiceUnavailable : HttpStatusCode.OK };
        using var server = new TaoServerClient("https://broker.invalid", identity, "local", broker);
        Check(await TaoMessageDeletion.FlushAsync(store, server, own.AccountId) is HttpRequestException
            && broker.Paths.SequenceEqual(["/v1/subscriptions/request", "/v1/messages", "/v1/messages", "/v1/messages/delete"]),
            "The deletion outbox must send both tombstones, then call the broker");
        Check((await store.GetPendingDeletionsAsync()).Single() is { PeerEnvelopeJson: null, SyncEnvelopeJson: null, RouteJson: not null },
            "Accepted tombstones must not be sent again");
        broker.Reset(_ => HttpStatusCode.OK);
        Check(await TaoMessageDeletion.FlushAsync(store, server, own.AccountId) is null && broker.Paths.SequenceEqual(["/v1/messages/delete"])
            && broker.Bodies.Single() == planned.RouteJson && (await store.GetPendingDeletionsAsync()).Count == 0,
            "The broker call must be retried until accepted, then the deletion is done");

        // What the broker refuses for good is dropped rather than retried forever.
        await store.SaveIncomingAsync(new TaoStoredMessage("refused", peer.AccountId, "incoming", "x", 3000, 6, "received", "refused", "refused-transport"));
        await store.ApplyDeletionAsync(peer.AccountId, ["refused"], Plan);
        broker.Reset(_ => HttpStatusCode.BadRequest);
        Check(await TaoMessageDeletion.FlushAsync(store, server, own.AccountId) is null && (await store.GetPendingDeletionsAsync()).Count == 0,
            "A permanently refused deletion step must not stay in the outbox");

        // Saved Messages: only the Saved copy, through /v1/saved-messages, and the broker call names one's own account.
        await store.SaveIncomingAsync(new TaoStoredMessage("saved-note", own.AccountId, "outgoing", "note", 4000, 7, "sent", "saved-note", "saved-transport"));
        await store.ApplyDeletionAsync(own.AccountId, ["saved-note"],
            removed => TaoMessageDeletion.Plan(identity, "local", own, own.AccountId, own.EncryptionPublicKey, removed, 8000));
        broker.Reset(_ => HttpStatusCode.OK);
        Check(await TaoMessageDeletion.FlushAsync(store, server, own.AccountId) is null
            && broker.Paths.SequenceEqual(["/v1/saved-messages", "/v1/messages/delete"])
            && JsonDocument.Parse(broker.Bodies[1]).RootElement.GetProperty("peer_account_id").GetString() == own.AccountId,
            "A Saved deletion must send only the Saved tombstone and name the own account");

        // A thread root: the tombstone and the broker call list the root and every reply this device knows; a
        // queued reply the broker never accepted is only dropped.
        await store.SaveIncomingAsync(new TaoStoredMessage("thread-root", peer.AccountId, "outgoing", "root", 5000, 8, "sent",
            "thread-root", "thread-root-transport"));
        await store.SaveIncomingAsync(new TaoStoredMessage("thread-reply", peer.AccountId, "incoming", "reply", 5100, 9, "received",
            "thread-reply", "thread-reply-transport", ThreadRootMessageId: "thread-root"));
        await store.SaveOutgoingAsync("thread-pending", peer.AccountId, "queued reply", 5200, "{}", "thread-pending",
            "thread-pending-transport", "thread-root");
        var thread = await store.ApplyDeletionAsync(peer.AccountId, ["thread-root"], Plan);
        Check(thread.Removed.Select(message => message.MessageId).Order().SequenceEqual(["thread-pending", "thread-reply", "thread-root"])
            && (await store.GetPendingMessagesAsync()).Select(message => message.MessageId).SequenceEqual(["unrelated"]),
            "Deleting a thread root must remove the whole thread, queued replies included");
        var threadDeletion = (await store.GetPendingDeletionsAsync()).Single();
        using (var route = JsonDocument.Parse(threadDeletion.RouteJson!))
        {
            Check(route.RootElement.GetProperty("client_message_ids").EnumerateArray().Select(id => id.GetString()).Order()
                .SequenceEqual(["thread-reply", "thread-root"]), "The broker call must list the root and its known replies");
        }
        var threadTombstone = JsonSerializer.Deserialize<MessageEnvelope>(threadDeletion.PeerEnvelopeJson!)!;
        using (var payload = JsonDocument.Parse(TaoCore.DecryptText(peerIdentity, threadTombstone)))
        {
            Check(payload.RootElement.GetProperty("target_client_message_ids").EnumerateArray().Select(id => id.GetString()).Order()
                .SequenceEqual(["thread-reply", "thread-root"]), "The tombstone must name the root and its known replies");
        }
    }

    private static async Task VerifyContactCardStorageAsync(string databasePath, PublicIdentity peer)
    {
        var store = new TaoLocalStore(databasePath);
        await store.InitializeAsync();
        await store.ReplaceRosterAsync([new TaoContact("friend", "Friend", "encryption", "signing", "person")], []);
        var card = new TaoContactCard(peer.AccountId, "Wika", "bot", peer.SigningPublicKey, peer.EncryptionPublicKey);
        await store.SaveIncomingAsync(new TaoStoredMessage("card-in", "friend", "incoming", "", 1000, 1, "received", "card-in", "t-in", ContactCard: card));
        await store.SaveOutgoingAsync("card-out", "friend", "meet Wika", 2000, "{}", "card-out", "t-out", contactCard: card);
        var messages = await store.GetMessagesAsync("friend");
        Check(messages.All(message => message.ContactCard == card) && (await store.GetPendingMessagesAsync()).Single().ContactCard == card,
            "A contact card was not kept with its message and its outbox entry");
        await store.ApplyDeletionAsync("friend", ["card-in"]);
        Check((await store.GetMessagesAsync("friend")).Single().MessageId == "card-out", "Deleting a card message failed");
    }

    private static async Task<long> RetainedControlsAsync(string databasePath, string contactId)
    {
        await using var connection = new SqliteConnection($"Data Source={databasePath}");
        await connection.OpenAsync();
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT count(*) FROM retained_message_controls WHERE contact_id = $contactId;";
        command.Parameters.AddWithValue("$contactId", contactId);
        return (long)(await command.ExecuteScalarAsync())!;
    }

    private static string? Key(string envelopeJson, string field)
    {
        using var json = JsonDocument.Parse(envelopeJson);
        return json.RootElement.TryGetProperty(field, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
    }

    private sealed class Broker : HttpMessageHandler
    {
        internal Func<string, HttpStatusCode> Status { get; set; } = _ => HttpStatusCode.OK;
        internal List<string> Paths { get; } = [];
        internal List<string> Bodies { get; } = [];

        internal void Reset(Func<string, HttpStatusCode> status)
        {
            Status = status;
            Paths.Clear();
            Bodies.Clear();
        }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            if (!request.Headers.Contains("x-tao-signature")) throw new InvalidOperationException("Deletion requests must be signed.");
            var path = request.RequestUri!.AbsolutePath;
            Paths.Add(path);
            Bodies.Add(request.Content is null ? "" : await request.Content.ReadAsStringAsync(cancellationToken));
            var body = path == "/v1/messages/delete"
                ? """{"deleted_message_ids":[],"deleted_file_ids":[],"refused_client_message_ids":[]}"""
                : """{"server_sequence":1}""";
            return new HttpResponseMessage(Status(path)) { Content = new StringContent(body, Encoding.UTF8, "application/json") };
        }
    }

    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
