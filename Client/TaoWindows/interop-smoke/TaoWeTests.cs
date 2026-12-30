using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

internal static class TaoWeTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        var peer = TaoTestIdentity.Public("we-peer");
        var stranger = TaoTestIdentity.Public("we-stranger");
        TaoWeMember Member(PublicIdentity p) => new(p.AccountId, p.AccountId, p.SigningPublicKey, p.EncryptionPublicKey);
        var members = new List<TaoWeMember> { Member(own), Member(peer) };
        Check(TaoWe.ValidMembers(new(true, members)).Count == 2, "Real members verify");
        Check(TaoWe.ValidMembers(new(true, [Member(peer) with { AccountId = own.AccountId }])).Count == 0, "A key must name its account");
        Check(TaoWe.ValidMembers(new(false, members)).Count == 0, "An outsider never gets a fanout");
        SignedMembers(identity, own, peer, stranger, Member);
        var payload = TaoWe.Payload(JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-message", client_message_id = "logical-id", text = "hello", sync_recipient_account_id = "wrong" }));
        Check(TaoWe.IsWe("we", payload, out var valid) && valid, "Both routes agree");
        Check(!TaoWe.IsWe(null, payload, out valid) && !valid, "Encrypted We cannot be moved to DM");
        Check(!TaoWe.IsWe("we", "plain text", out valid) && !valid, "A broker cannot move a DM to We");
        Check(!TaoWe.IsWe(null, "plain text", out valid) && valid, "Legacy DM preserved");
        var pending = TaoWe.Prepare(new(payload, [], [], true), members, identity, "test-device", own.AccountId);
        Check(pending.Copies.Count == 2 && pending.Copies.Select(copy => copy.GetProperty("message_id").GetString()).Distinct().Count() == 2, "Fresh transport id per member");
        var ownCopy = pending.Copies.Single(copy => copy.GetProperty("recipient_account_id").GetString() == own.AccountId);
        Check(ownCopy.GetProperty("push_behavior").GetString() == "suppress" && !ownCopy.TryGetProperty("push_preview", out _), "Self is quiet; preview absent");
        Check(pending.Copies.Single(copy => copy.GetProperty("recipient_account_id").GetString() == peer.AccountId).GetProperty("push_behavior").GetString() == "notify", "Peer copy notifies");
        // docs/protocol.md "Envelope v2": every copy names We, signed and bound to the ciphertext; taken off, it opens no more.
        Check(pending.Copies.All(copy => copy.GetProperty("chat_id").GetString() == "we" && copy.GetProperty("version").GetString() == "v2"),
            "Every copy is a v2 envelope that names We");
        var ownRecord = ownCopy.Deserialize<MessageEnvelope>()!;
        Check(TaoEnvelopeVerification.Check(ownRecord, own.SigningPublicKey).Verdict == TaoEnvelopeVerification.Verdict.Verified,
            "A We copy verifies with its chat");
        Check(TaoEnvelopeVerification.Check(ownRecord with { ChatId = null }, own.SigningPublicKey).Verdict != TaoEnvelopeVerification.Verdict.Verified,
            "A We copy without its chat does not verify");
        var movedOpened = true;
        try { TaoCore.DecryptText(identity, ownRecord with { ChatId = null }); } catch (InvalidOperationException) { movedOpened = false; }
        Check(!movedOpened, "A We copy moved out of We does not open");
        var decrypted = TaoCore.DecryptText(identity, ownCopy.GetRawText());
        using (var json = JsonDocument.Parse(decrypted))
            Check(json.RootElement.GetProperty("chat").GetString() == "we" && !json.RootElement.TryGetProperty("sync_recipient_account_id", out _), "Payload contains only We route");
        var reloaded = JsonSerializer.Deserialize<TaoWePending>(JsonSerializer.Serialize(pending))!;
        var retried = TaoWe.Prepare(reloaded, members, identity, "test-device", own.AccountId);
        Check(retried.Copies.Select(copy => copy.GetRawText()).SequenceEqual(pending.Copies.Select(copy => copy.GetRawText())), "Retry keeps EXACT signed copies");
        var changed = TaoWe.Prepare(reloaded, [Member(own), Member(stranger)], identity, "test-device", own.AccountId);
        Check(changed.Copies.Count == 2 && changed.Copies.Any(copy => copy.GetRawText() == ownCopy.GetRawText())
            && changed.Copies.All(copy => copy.GetProperty("recipient_account_id").GetString() != peer.AccountId), "Membership change drops refused recipient and seals only missing one");
        var quiet = TaoWe.Prepare(new(payload, [], [], false), members, identity, "test-device", own.AccountId);
        Check(quiet.Copies.All(copy => copy.GetProperty("push_behavior").GetString() == "suppress"), "Control copies never notify");

        var path = Path.Combine(Path.GetTempPath(), $"tao-we-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path); await store.InitializeAsync();
            var authors = new Dictionary<string, string> { ["target"] = peer.AccountId };
            await store.SaveIncomingAsync(new("target", "we", "incoming", "original", 1000, 1, "received"));
            MessageEnvelope Envelope(string id, string sender) => new(id, sender, "device", own.AccountId, 2000, "nonce", "ciphertext", "sig", 2, ChatId: "we");
            async Task Queue(string id, string sender, object body)
            {
                var control = new TaoWeControl(Envelope(id, sender), JsonSerializer.Serialize(body), 2);
                await store.SetWeDataAsync("control:" + id, JsonSerializer.Serialize(control));
                await TaoWeControls.ReplayAsync(store, own.AccountId, authors);
            }
            await Queue("bad-edit", stranger.AccountId, new { kind = "tao-silence-edit", target_client_message_id = "target", text = "forged" });
            Check((await store.GetMessagesAsync("we")).Single().Text == "original", "Another incoming author cannot edit a peer's message");
            await Queue("good-edit", peer.AccountId, new { kind = "tao-silence-edit", target_client_message_id = "target", text = "edited" });
            Check((await store.GetMessagesAsync("we")).Single().Text == "edited", "Author can edit");
            await Queue("reaction", stranger.AccountId, new { kind = "tao-silence-reaction", target_client_message_id = "target", emoji = "👍", action = "add" });
            Check((await store.GetMessagesAsync("we")).Single().Reactions!.Single().ReactorAccountId == stranger.AccountId, "Anyone can react, with their own author identity");
            await Queue("bad-delete", stranger.AccountId, new { kind = "tao-silence-delete", target_client_message_ids = new[] { "target" } });
            Check((await store.GetMessagesAsync("we")).Count == 1, "Another member cannot delete");
            await Queue("early-delete", peer.AccountId, new { kind = "tao-silence-delete", target_client_message_ids = new[] { "future" } });
            Check((await store.GetWeDataAsync("control:")).Count == 1, "Early tombstone is durable");
            await store.SaveIncomingAsync(new("future", "we", "incoming", "late", 1000, 1, "received"));
            authors["future"] = peer.AccountId;
            await TaoWeControls.ReplayAsync(new TaoLocalStore(path), own.AccountId, authors);
            Check((await store.GetMessagesAsync("we")).All(message => message.MessageId != "future"), "Tombstone before history survives restart");
            await Queue("good-delete", peer.AccountId, new { kind = "tao-silence-delete", target_client_message_ids = new[] { "target" } });
            await store.SaveIncomingAsync(new("target", "we", "incoming", "replayed", 1000, 1, "received"));
            Check((await store.GetMessagesAsync("we")).Count == 0, "Author deletion never resurrects");
            await store.SetWeDataAsync("message:pending", JsonSerializer.Serialize(pending));
            Check((await new TaoLocalStore(path).GetWeDataAsync("message:")).Count == 1, "Queued copies survive reopening");
        }
        finally { SqliteConnection.ClearAllPools(); File.Delete(path); }
        Console.WriteLine("We double-route guard, verified member fanout, exact-copy retry/membership change, quiet controls, author-only edits/deletes and early tombstones passed.");
    }
    /** docs/client.md "We's signed member list": the admin signs Server Admin's list; a member seals only to the signed list. */
    private static void SignedMembers(TaoIdentityHandle identity, PublicIdentity own, PublicIdentity peer, PublicIdentity stranger,
        Func<PublicIdentity, TaoWeMember> member)
    {
        TaoGroupSigner? Signers(string id) => id == own.AccountId ? new TaoGroupSigner(own.SigningPublicKey, null) : null;
        var ask = TaoWe.Plan([new(own.AccountId), new(peer.AccountId, "Peer")], null, own.AccountId, 1_000);
        Check(ask.Kind == "ask" && ask.Added.Count == 2, "The first list asks the admin");
        var first = TaoGroups.Sign(identity, ask.Document!);
        Check(first.GroupId == "we" && first.Revision == 1 && first.Title == "We" && TaoGroups.VerifyDocument(first, new(own.SigningPublicKey, null)),
            "The admin signs We's first list with the group code");
        var (applied, refused, decision) = TaoWe.Check(first, null, null, Signers);
        Check(ReferenceEquals(applied, first) && !refused && decision == "apply", "A member applies the admin's list");
        var listed = new TaoWeState(true, [member(own), member(peer), member(stranger)], applied);
        Check(TaoWe.Signed(listed, listed.Members).Select(item => item.AccountId).Order(StringComparer.Ordinal)
            .SequenceEqual(new[] { own.AccountId, peer.AccountId }.Order(StringComparer.Ordinal)), "A reader the admin never signed in gets no copy");
        Check(ReferenceEquals(TaoWe.Check(null, first, own.AccountId, Signers).Document, first), "No list from the broker keeps the applied one");
        Check(TaoWe.Plan([new(own.AccountId), new(peer.AccountId)], first, own.AccountId, 0).Kind == "none", "Agreeing lists sign nothing");
        var removal = TaoWe.Plan([new(own.AccountId)], first, own.AccountId, 0);
        Check(removal.Kind == "sign" && removal.Document!.Previous == TaoGroups.Hash(first) && removal.Document.IssuedAt > first.IssuedAt,
            "A removal is signed at once, chained to the list before");
        var second = TaoGroups.Sign(identity, removal.Document!);
        Check(TaoWe.Check(second, first, own.AccountId, Signers).Decision == "apply", "The next list applies");
        Check(TaoWe.Check(first, second, own.AccountId, Signers).Decision == "rollback", "An older list does not");
        var addition = TaoWe.Plan([new(own.AccountId), new(stranger.AccountId, "Stranger")], second, own.AccountId, 0);
        Check(addition.Kind == "ask" && addition.Added.Single().AccountId == stranger.AccountId
            && TaoWe.Names(addition.Added).Contains(TaoWe.Short(stranger.AccountId)), "An addition is asked first, with a short id");
        Check(TaoWe.Plan([new(own.AccountId)], second, peer.AccountId, 0).Kind == "none", "Another admin's chain is not signed over");
        using (var other = TaoTestIdentity.Handle("we-impostor"))
        {
            var impostor = TaoCore.ReadPublicIdentity(other);
            var forged = TaoGroups.Sign(other, first with { AdminAccountId = impostor.AccountId, Signature = null }) with { AdminAccountId = own.AccountId };
            var check = TaoWe.Check(forged, null, null, Signers);
            Check(check.Document is null && check.Refused, "A list in the admin's name under another key is refused");
            var stopped = new TaoWeState(true, listed.Members, check.Document, DocumentRefused: check.Refused);
            Check(stopped.SendingStopped && TaoWe.Signed(stopped, stopped.Members).Count == 0, "A refused list stops We's sending");
        }
        var wire = JsonSerializer.Deserialize<TaoWeState>(JsonSerializer.Serialize(new
        {
            chat_id = "we", member = false, members = Array.Empty<object>(), document = first, manager = true,
            list = new[] { new { account_id = peer.AccountId, display_name = "Peer" } },
        }))!;
        Check(wire.Manager && wire.List!.Single().AccountId == peer.AccountId && wire.Document!.Signature == first.Signature,
            "GET /v1/we carries the signed list and, for the admin, Server Admin's list");
        Check(TaoWe.ChangesList("we.add") && !TaoWe.ChangesList("files.scan"), "Server Admin's We commands read We again");

        // We revisions: author admission by signed lists, WeSystemLines, and admin hand-over.
        var weRev1 = new TaoGroupRevision(first, 10);
        var weRev2 = new TaoGroupRevision(second, 20);
        var weRevs = new List<TaoGroupRevision> { weRev1, weRev2 };
        Check(TaoWe.Admits(stranger.AccountId, own.AccountId, 5, weRevs), "Before the first list: the broker's word stands");
        Check(TaoWe.Admits(peer.AccountId, own.AccountId, 15, weRevs), "Peer was in revision 1");
        Check(!TaoWe.Admits(peer.AccountId, own.AccountId, 25, weRevs), "Peer was removed in revision 2");
        Check(!TaoWe.Admits(stranger.AccountId, own.AccountId, 15, weRevs), "Stranger was never in revision 1");
        Check(TaoWe.Admits(stranger.AccountId, own.AccountId, 15, [weRev2]), "Without revision 1, copies before revision 2 are not judged");
        var weLines = TaoGroups.WeSystemLines(weRevs, id => id == peer.AccountId ? "Peer" : id);
        Check(weLines.Single().Text == TaoText.Get("we_sys_removed", "Peer"), "WeSystemLines draws removals after the first list");
        var preparedWeHandOver = TaoGroups.PrepareWeHandOver(second, new TaoWeState(false, []), peer.AccountId, second.IssuedAt + 1);
        var handedWe = TaoGroups.SignHandOver(identity, preparedWeHandOver, second);
        TaoGroupSigner? BothSigners(string id) => id == own.AccountId ? new(own.SigningPublicKey, null) : id == peer.AccountId ? new(peer.SigningPublicKey, null) : null;
        var handedCheck = TaoWe.Check(handedWe, second, own.AccountId, BothSigners);
        Check(handedCheck.Decision == "hand_over" && handedCheck.Document == handedWe && !handedCheck.Refused, "We hand-over applies under the previous admin's key");
        var handedLines = TaoGroups.WeSystemLines([weRev1, weRev2, new(handedWe, 30)], id => id == peer.AccountId ? "Peer" : id);
        Check(handedLines.Any(line => line.Text == TaoText.Get("we_sys_handed_over", "Peer")), "WeSystemLines draws hand-over");
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
