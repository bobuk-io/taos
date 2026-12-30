using System.Net;
using System.Reflection;
using System.Text.Json;
using TaoWindows;

/**
 * On Windows, waves 1–2 content checks: a file's part count bounded, the account settings merged
 * as the shared vectors say (settings_merge), a delegate only where granted, blocked senders dropped and members
 * collapsed, account ids from the wire checked and an unknown sender dropped, unsigned first keys held,
 * We sealing nothing before a signed list on a we-signed broker, unheld quotes and the Mini App rules.
 */
internal static class TaoContentSecurityTests
{
    private const string Own = "OwnAccount0123456789abcdefghijklmnopqrstuvwxy";
    private const string Peer = "PeerAccount0123456789abcdefghijklmnopqrstuvw";
    private const string Bot = "BotAccount0123456789abcdefghijklmnopqrstuvwx";

    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        Parts();
        SettingsVectors();
        Delegation();
        Blocking();
        AccountIds();
        UnsignedKeys(own);
        WeSigned();
        Quotes();
        MiniApps();
        await SecretRequestsAsync(identity);
        Check(TaoText.Get("quote_not_found") == "Not found in this chat"
            && TaoText.Get("secret_answer_goes_to", "Ann", "abc") == "Your answer goes to Ann (abc)", "The new words read in English");
        Console.WriteLine("Content security passed.");
    }

    private static void Parts()
    {
        static TaoBlobDescriptor File(int count)
        {
            var parts = Enumerable.Range(0, count).Select(index => new TaoBlobPart(index.ToString("x32"), new string('a', 64), 28 + 1)).ToList();
            return new TaoBlobDescriptor(parts[0].FileId, new string('A', 43), parts[0].Sha256, count, parts);
        }
        static bool Valid(TaoBlobDescriptor descriptor)
        {
            try { descriptor.Validate(); return true; } catch (InvalidDataException) { return false; }
        }
        Check(Valid(File(1)) && Valid(File(TaoBlobCrypto.MaxParts)), "Up to 500 parts are a file");
        Check(!Valid(File(TaoBlobCrypto.MaxParts + 1)) && !Valid(File(5000)), "501 parts and more are refused");
        var big = File(TaoBlobCrypto.MaxParts + 1);
        var json = JsonSerializer.Serialize(new
        {
            file_id = big.FileId, key = big.KeyB64, sha256 = big.Sha256, size_bytes = big.SizeBytes,
            parts = big.Parts!.Select(part => new { file_id = part.FileId, sha256 = part.Sha256, size_bytes = part.SizeBytes }),
        });
        var refused = false;
        try { JsonSerializer.Deserialize<TaoBlobDescriptor>(json); } catch (JsonException) { refused = true; } catch (InvalidDataException) { refused = true; }
        Check(refused, "A blob with 501 parts is refused as it is read");
        Check(TaoBlobCrypto.MaxFileBytes == (long)TaoBlobCrypto.MaxParts * TaoBlobCrypto.PartPlaintextBytes, "The biggest file is 500 full parts");

        var joiner = new TaoPartsJoiner(5);
        joiner.Append([1, 2]);
        joiner.Append([3, 4, 5]);
        Check(joiner.Result().SequenceEqual(new byte[] { 1, 2, 3, 4, 5 }), "Parts join to the whole file");
        var over = new TaoPartsJoiner(2);
        var threw = false;
        try { over.Append([1, 2, 3]); } catch (InvalidDataException) { threw = true; }
        Check(threw, "More bytes than the descriptor says are refused");
        var shortJoin = new TaoPartsJoiner(4);
        shortJoin.Append([1]);
        threw = false;
        try { shortJoin.Result(); } catch (InvalidDataException) { threw = true; }
        shortJoin.Discard();
        Check(threw, "Fewer bytes than the descriptor says are refused");
        threw = false;
        try { _ = new TaoPartsJoiner(long.MaxValue); } catch (InvalidDataException) { threw = true; }
        Check(threw, "Nothing is allocated from a size no array holds");
    }

    private static void SettingsVectors()
    {
        using var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("link_preview.json")
            ?? throw new InvalidOperationException("link_preview.json is not embedded");
        using var vectors = JsonDocument.Parse(stream);
        var merge = vectors.RootElement.GetProperty("settings_merge");
        var count = 0;
        foreach (var testCase in merge.GetProperty("cases").EnumerateArray())
        {
            var name = testCase.GetProperty("name").GetString();
            var ownAccount = testCase.GetProperty("own_account").GetString();
            var entries = new Dictionary<string, TaoSettingEntry>(StringComparer.Ordinal);
            foreach (var envelope in testCase.GetProperty("envelopes").EnumerateArray())
            {
                if (envelope.GetProperty("sender_account_id").GetString() != ownAccount) continue; // Only the account's own.
                entries = TaoAccountSettings.Merge(entries, envelope.GetProperty("settings"), envelope.GetProperty("sender_device_id").GetString()!);
            }
            var expect = testCase.GetProperty("expect");
            Check(expect.EnumerateObject().Count() == entries.Count, $"settings_merge '{name}': entry count");
            foreach (var expected in expect.EnumerateObject())
            {
                Check(entries.TryGetValue(expected.Name, out var entry), $"settings_merge '{name}': {expected.Name} kept");
                using var value = JsonDocument.Parse(entry!.ValueJson);
                Check(JsonElement.DeepEquals(value.RootElement, expected.Value.GetProperty("value"))
                    && entry.UpdatedAt == expected.Value.GetProperty("updated_at").GetInt64()
                    && entry.Device == expected.Value.GetProperty("device").GetString(), $"settings_merge '{name}': {expected.Name} as expected");
            }
            var round = TaoAccountSettings.Decode(TaoAccountSettings.Encode(entries));
            Check(round.Count == entries.Count && round.All(pair => entries[pair.Key] == pair.Value), $"settings_merge '{name}': kept as stored");
            count++;
        }
        Check(count >= 10, "Every settings_merge vector ran");
    }

    private static MessageEnvelope Envelope(string sender, string? delegatedBy = null, string? chatId = null) =>
        new("m-1", sender, "device-1", Own, 1, "n", "c", "s", null, DelegatedBy: delegatedBy, ChatId: chatId);

    private static void Delegation()
    {
        var granted = new HashSet<string> { Bot };
        var message = JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-message", text = "hi", sync_recipient_account_id = Bot });
        Check(TaoDelegatedSelfSync.Accepts(Envelope(Own, Bot), message, Own, granted), "A granted delegate writes its own chat");
        Check(!TaoDelegatedSelfSync.Accepts(Envelope(Own, Bot), message, Own, new HashSet<string>()), "A delegate nobody granted is refused");
        Check(!TaoDelegatedSelfSync.Accepts(Envelope(Peer, Bot), message, Own, granted), "A delegate writes only as this account");
        Check(!TaoDelegatedSelfSync.Accepts(Envelope(Own, Bot, "we"), message, Own, granted), "A delegate never writes a shared chat");
        var otherChat = JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-message", text = "hi", sync_recipient_account_id = Peer });
        Check(!TaoDelegatedSelfSync.Accepts(Envelope(Own, Bot), otherChat, Own, granted), "A delegate writes only its own chat");
        var inChat = JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-message", text = "hi", chat = "we", sync_recipient_account_id = Bot });
        Check(!TaoDelegatedSelfSync.Accepts(Envelope(Own, Bot), inChat, Own, granted), "A payload with a chat is refused");
        foreach (var kind in new[] { "tao-silence-settings", "tao-silence-delete", "tao-silence-read", "tao-silence-secret-response", "tao-silence-location" })
            Check(!TaoDelegatedSelfSync.Accepts(Envelope(Own, Bot), JsonSerializer.Serialize(new { version = "v1", kind, sync_recipient_account_id = Bot }), Own, granted),
                $"A delegate cannot send {kind}");
        foreach (var kind in new[] { "tao-silence-stream", "tao-silence-edit", "tao-silence-reaction" })
            Check(TaoDelegatedSelfSync.Accepts(Envelope(Own, Bot), JsonSerializer.Serialize(new { version = "v1", kind, sync_recipient_account_id = Bot }), Own, granted),
                $"A delegate may send {kind}");
        Check(TaoDelegatedSelfSync.Accepts(Envelope(Peer), "not json", Own, granted), "A plain envelope is not a delegation");

        var entries = TaoAccountSettings.Merge(new Dictionary<string, TaoSettingEntry>(),
            JsonDocument.Parse($$$"""{"self_sync_delegate:{{{Bot}}}":{"value":true,"updated_at":5},"self_sync_delegate:{{{Peer}}}":{"value":false,"updated_at":5},"self_sync_delegate:x":{"value":"yes","updated_at":5}}""").RootElement, "d");
        var delegates = TaoAccountSettings.Delegates(entries);
        Check(delegates.SetEquals([Bot]), "Only delegations set to true count, and a non-boolean one is malformed");
        Check(TaoAccountSettings.TryRead("""{"version":"v1","kind":"tao-silence-settings","settings":{}}""", out _)
            && !TaoAccountSettings.TryRead("""{"kind":"tao-silence-message"}""", out _), "A settings payload is told apart");
    }

    private static void Blocking()
    {
        var blocked = new[] { Peer };
        Check(TaoBlockRules.Drops(Envelope(Peer), Own, blocked), "A direct envelope a blocked account signed is dropped");
        Check(TaoBlockRules.Drops(Envelope(Own, Peer), Own, blocked), "A blocked delegate's envelope is dropped by its signer");
        Check(!TaoBlockRules.Drops(Envelope(Peer, chatId: "we"), Own, blocked), "A shared chat's copy is kept, to be collapsed");
        Check(!TaoBlockRules.Drops(Envelope(Bot), Own, blocked) && !TaoBlockRules.IsBlocked(Own, Own, [Own]), "Nobody else is dropped, never this account");
        Check(TaoBlockRules.Collapses("we", Peer, false, Own, blocked) && !TaoBlockRules.Collapses("we", Peer, true, Own, blocked)
            && !TaoBlockRules.Collapses("we", Bot, false, Own, blocked) && !TaoBlockRules.Collapses(Peer, Peer, false, Own, blocked),
            "A blocked member's message in We is collapsed; one's own and others' are not");
        var reaction = JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-reaction", chat = "we" });
        var text = JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-message", chat = "we" });
        var members = new[] { Own, Peer, Bot };
        Check(TaoBlockRules.WithoutBlocked(members, id => id, reaction, Own, blocked).SequenceEqual([Own, Bot]), "A reaction is sealed for no blocked member");
        Check(TaoBlockRules.WithoutBlocked(members, id => id, text, Own, blocked).SequenceEqual(members), "A message still goes to every member");
        var result = new TaoWeResult([], [], [Peer]);
        Check(!TaoWe.MembershipChanged(result, new HashSet<string> { Peer }) && TaoWe.MembershipChanged(result),
            "A member left out on purpose is no membership change");
    }

    private static void AccountIds()
    {
        Check(TaoAccountIds.IsValid(Peer) && !TaoAccountIds.IsValid("") && !TaoAccountIds.IsValid(null)
            && !TaoAccountIds.IsValid("../v1/admin") && !TaoAccountIds.IsValid("a b") && !TaoAccountIds.IsValid(new string('a', 201)),
            "Account ids are 1–200 base62 characters");
        var threw = false;
        try { TaoAccountIds.Require("x/y"); } catch (TaoInvalidAccountIdException) { threw = true; }
        Check(threw, "An id with another form never goes into a path");
        var gone = new HttpRequestException("gone", null, HttpStatusCode.NotFound);
        gone.Data["tao-error"] = "account not found";
        var otherNotFound = new HttpRequestException("nf", null, HttpStatusCode.NotFound);
        Check(TaoSenderGone.Is(gone) && TaoSenderGone.Is(new TaoInvalidAccountIdException("x/y")), "An unknown sender is gone for good");
        Check(!TaoSenderGone.Is(otherNotFound) && !TaoSenderGone.Is(new HttpRequestException("offline")), "Other failures are retried");
    }

    private static void UnsignedKeys(PublicIdentity own)
    {
        TaoKeyPinning.Verdict Unbound(string a, string b, string c, KeyBundle? d) => TaoKeyPinning.Verdict.Unbound;
        TaoKeyPinning.Verdict Verified(string a, string b, string c, KeyBundle? d) => TaoKeyPinning.Verdict.Verified;
        var first = TaoKeyPinning.Decide(null, own.AccountId, own.SigningPublicKey, own.EncryptionPublicKey, null, 7, Unbound, bundleRequired: true, chained: false);
        Check(first is TaoKeyPinning.Decision.Unsigned { Pending.Unsigned: true, Pending.SeenAt: 7 }, "First keys nobody signed are held on a key-bundle-v2 broker");
        Check(TaoKeyPinning.Decide(null, own.AccountId, own.SigningPublicKey, own.EncryptionPublicKey, null, 7, Unbound, bundleRequired: false, chained: false)
            is TaoKeyPinning.Decision.Apply, "On an older broker they are taken");
        Check(TaoKeyPinning.Decide(null, own.AccountId, own.SigningPublicKey, own.EncryptionPublicKey, null, 7, Verified, bundleRequired: true, chained: false)
            is TaoKeyPinning.Decision.Apply, "A signed bundle binds them");
        Check(TaoKeyPinning.Decide(null, own.AccountId, own.SigningPublicKey, own.EncryptionPublicKey, null, 7, Unbound, bundleRequired: true, chained: true)
            is TaoKeyPinning.Decision.Apply, "A chain that holds binds them");
        var unsignedPin = new TaoContact(own.AccountId, "Ann", own.EncryptionPublicKey, own.SigningPublicKey, "person",
            PendingKeys: ((TaoKeyPinning.Decision.Unsigned)first).Pending);
        var again = TaoKeyPinning.Decide(unsignedPin, own.AccountId, own.SigningPublicKey, own.EncryptionPublicKey, null, 9, Unbound, bundleRequired: true, chained: false);
        Check(again is TaoKeyPinning.Decision.Unsigned { Pending.SeenAt: 7 }, "Still unsigned: the same hold");
        Check(TaoKeyPinning.Decide(unsignedPin, own.AccountId, own.SigningPublicKey, own.EncryptionPublicKey, null, 9, Verified, bundleRequired: true, chained: false)
            is TaoKeyPinning.Decision.Apply, "A bundle that comes later lifts the hold");
        var pinned = unsignedPin with { PendingKeys = null };
        Check(TaoKeyPinning.Decide(pinned, own.AccountId, own.SigningPublicKey, own.EncryptionPublicKey, null, 9, Unbound, bundleRequired: true, chained: false)
            is not TaoKeyPinning.Decision.Unsigned, "An accepted pin is no longer held as unsigned");
        var json = JsonSerializer.Serialize(((TaoKeyPinning.Decision.Unsigned)first).Pending);
        Check(json.Contains("\"unsigned\":true") && PendingKeys.FromJson(json) is { Unsigned: true }
            && !JsonSerializer.Serialize(new PendingKeys(null, "k", null, 1)).Contains("unsigned"), "The unsigned mark is kept with the held keys");

        TaoContentRules.Learn(new HashSet<string> { "key-bundle-v2", "we-signed" });
        var learned = TaoKeyPinning.BundleRequired && TaoWe.SignedRequired;
        TaoContentRules.Learn(new HashSet<string>());
        Check(learned && !TaoKeyPinning.BundleRequired && !TaoWe.SignedRequired, "server-info decides both rules");
    }

    private static void WeSigned()
    {
        var members = new List<TaoWeMember> { new(Own, "Me", "s", "e"), new(Peer, "Ann", "s2", "e2") };
        var state = new TaoWeState(true, members);
        Check(TaoWe.Signed(state, members, signedRequired: false).Count == 2, "An older broker's list is taken");
        Check(TaoWe.Signed(state, members, signedRequired: true).Count == 0 && TaoWe.MembershipUnknown(state, signedRequired: true),
            "On a we-signed broker We seals nothing before a signed list");
        Check(!TaoWe.MembershipUnknown(state, signedRequired: false) && !TaoWe.MembershipUnknown(state with { DocumentRefused = true }, signedRequired: true),
            "Nothing waits on an older broker; a refused list says so itself");
    }

    private static void Quotes()
    {
        var original = new TaoStoredMessage("orig-1", Peer, "incoming", "Real", 1000, 1, "received", "orig-1");
        var reply = new TaoStoredMessage("rep-1", Peer, "incoming", "Yes", 2000, 2, "received", "rep-1");
        var chat = new List<TaoStoredMessage> { original, reply };
        var held = TaoReplies.ResolveQuote(reply, new TaoReplyTo("orig-1", Bot, "Forged"), chat, Own, _ => false, _ => false, knownAuthor: id => id == Peer);
        Check(held is { NotFound: false } && held.AuthorAccountId == Peer && TaoReplies.QuoteLine(held) == "Real", "A held original's author and text win");
        var peer = TaoReplies.ResolveQuote(reply, new TaoReplyTo("gone-1", Peer, "Said"), chat, Own, _ => false, _ => false, knownAuthor: id => id == Peer);
        Check(peer is { NotFound: true, AuthorAccountId: Peer }, "An unheld quote names the peer and says it is not here");
        var stranger = TaoReplies.ResolveQuote(reply, new TaoReplyTo("gone-2", Bot, "Said"), chat, Own, _ => false, _ => false, knownAuthor: id => id == Peer);
        Check(stranger is { NotFound: true, AuthorAccountId: null }, "An unheld quote never names a stranger");
        var mine = TaoReplies.ResolveQuote(reply, new TaoReplyTo("gone-3", Own, "Said"), chat, Own, _ => false, _ => false, knownAuthor: _ => true);
        Check(mine is { AuthorAccountId: null }, "An unheld quote never says \"You\"");
        var deleted = TaoReplies.ResolveQuote(reply, new TaoReplyTo("gone-4", Peer, "Said"), chat, Own, id => id == "gone-4", _ => false, knownAuthor: id => id == Peer);
        Check(deleted is { Deleted: true, NotFound: false }, "A deleted original is not \"not found\"");
        Check(TaoReplies.Heading(null, true, "NF") == "NF" && TaoReplies.Heading("Ann", true, "NF") == "Ann · NF" && TaoReplies.Heading("Ann", false, "NF") == "Ann",
            "The quote's heading");
    }

    private static void MiniApps()
    {
        Check(TaoMiniAppRules.AuthorBot(Bot, false, true, null, null) == Bot, "A bot's direct chat offers its Mini App");
        Check(TaoMiniAppRules.AuthorBot(Peer, false, false, null, null) is null, "A person's message never opens a Mini App");
        Check(TaoMiniAppRules.AuthorBot(Bot, true, true, null, null) is null, "Nor one's own");
        var group = TaoGroups.IdPrefix + new string('a', 22);
        if (TaoGroups.IsGroupId(group))
            Check(TaoMiniAppRules.AuthorBot(group, false, false, Bot, Bot) == Bot && TaoMiniAppRules.AuthorBot(group, false, false, Bot, Peer) is null,
                "In a group only the group's bot offers one");
        Check(TaoMiniAppRules.AuthorBot("we", false, false, null, Peer) is null, "We has no bot");
        Check(TaoMiniAppRules.Header("Shop", "ShopBot", "not end-to-end encrypted") == "Shop · ShopBot · not end-to-end encrypted"
            && TaoMiniAppRules.Subtitle(null, "x") == "x", "The header names the app and bot and says it is not end-to-end encrypted");
    }

    private static async Task SecretRequestsAsync(TaoIdentityHandle identity)
    {
        _ = identity;
        var path = Path.Combine(Path.GetTempPath(), $"tao-content-security-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            await store.SaveIncomingAsync(new TaoStoredMessage("ask-1", Bot, "outgoing", "Password?", 1, 1, "sent", "ask-1",
                SecretRequest: new TaoSecretRequestInfo("req-own", "Password?", null)));
            await store.SaveIncomingAsync(new TaoStoredMessage("ask-2", Bot, "incoming", "Password?", 2, 2, "received", "ask-2",
                SecretRequest: new TaoSecretRequestInfo("req-bot", "Password?", null)));
            Check(await store.IsOwnSecretRequestAsync(Bot, "req-own"), "An answer to this account's own request is shown");
            Check(!await store.IsOwnSecretRequestAsync(Bot, "req-bot") && !await store.IsOwnSecretRequestAsync(Peer, "req-own")
                && !await store.IsOwnSecretRequestAsync(Bot, "req-none"), "An answer to someone else's request, or from another chat, is not");

            var entries = TaoAccountSettings.Merge(new Dictionary<string, TaoSettingEntry>(),
                JsonDocument.Parse($$$"""{"self_sync_delegate:{{{Bot}}}":{"value":true,"updated_at":5}}""").RootElement, "d");
            await store.SetAccountSettingsAsync(entries);
            Check(TaoAccountSettings.Delegates(await new TaoLocalStore(path).GetAccountSettingsAsync()).SetEquals([Bot]), "The settings are kept by the store");
        }
        finally
        {
            Microsoft.Data.Sqlite.SqliteConnection.ClearAllPools();
            foreach (var file in new[] { path, path + "-wal", path + "-shm" }) if (File.Exists(file)) File.Delete(file);
        }
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
