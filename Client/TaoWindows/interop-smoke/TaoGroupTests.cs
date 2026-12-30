using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Data.Sqlite;
using TaoWindows;

/// <summary>
/// docs/group-chats.md §6.1 and §6.7 on Windows: the shared vectors (Bot/tests/group_vectors.json, as tao-core keeps it)
/// through the C ABI, and the client model — checking what the broker hands over, the route and author of a copy, the
/// copies of a send (the bot's only by the rule, with its history), a held key, the system lines and the store.
/// </summary>
internal static class TaoGroupTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        RunVectors();
        await RunModelAsync(identity, own);
        await RunTransportAsync(identity, own);
        Console.WriteLine("Group vectors (ids, titles, canon, documents, leaves, decisions, effective, routes, member_at, seals_for_bot, recipients, addressed_to, bot_history, signing), the group model and the group routes passed.");
    }

    private static void RunVectors()
    {
        using var stream = typeof(TaoGroupTests).Assembly.GetManifestResourceStream("group_vectors.json")
            ?? throw new InvalidOperationException("group_vectors.json is not embedded");
        var vectors = JsonNode.Parse(stream)!.AsObject();
        static TaoGroupDocument Doc(JsonNode? node) => node.Deserialize<TaoGroupDocument>()!;
        static TaoGroupSigner Signer(JsonNode? key, JsonNode? chain) =>
            new(key!.GetValue<string>(), chain is null || chain.GetValueKind() == JsonValueKind.Null ? null : chain.ToJsonString());
        static List<string> Ids(JsonNode? node) => node is JsonArray array ? array.Select(item => item!.GetValue<string>()).ToList() : [];
        static string? Text(JsonNode? node) => node is null || node.GetValueKind() == JsonValueKind.Null ? null : node.GetValue<string>();

        foreach (var id in Ids(vectors["group_ids"]!["valid"])) Check(TaoGroups.IsGroupId(id), $"group id {id} is valid");
        foreach (var id in Ids(vectors["group_ids"]!["invalid"])) Check(!TaoGroups.IsGroupId(id), $"group id {id} is not valid");
        foreach (var title in Ids(vectors["titles"]!["valid"])) Check(TaoGroups.IsValidTitle(title), $"title {title} is valid");
        foreach (var title in Ids(vectors["titles"]!["invalid"])) Check(!TaoGroups.IsValidTitle(title), $"title {title.Length} chars is not valid");
        foreach (var item in vectors["canon"]!.AsArray())
        {
            Check(TaoGroups.Canonical(Doc(item!["document"])) == item["canonical"]!.GetValue<string>(), "canon: " + item["name"]);
            Check(TaoGroups.Hash(Doc(item["document"])) == item["hash"]!.GetValue<string>(), "hash: " + item["name"]);
        }
        foreach (var item in vectors["documents"]!.AsArray())
            Check(TaoGroups.VerifyDocument(Doc(item!["document"]), Signer(item["signing_public_key"], item["key_chain"])) == item["valid"]!.GetValue<bool>(),
                "document: " + item["name"]);
        foreach (var item in vectors["leaves"]!.AsArray())
        {
            Check(TaoGroups.VerifyLeave(item!["group_id"]!.GetValue<string>(), item["statement"].Deserialize<TaoGroupLeave>()!,
                Signer(item["signing_public_key"], item["key_chain"])) == item["valid"]!.GetValue<bool>(), "leave: " + item["name"]);
            // docs/protocol.md "Retired keys": a statement not applied yet holds only under the leaver's current key.
            Check(TaoGroups.VerifyLeaveCurrent(item["group_id"]!.GetValue<string>(), item["statement"].Deserialize<TaoGroupLeave>()!,
                Signer(item["signing_public_key"], item["key_chain"])) == item["current"]!.GetValue<bool>(), "leave (current key): " + item["name"]);
        }
        foreach (var item in vectors["decisions"]!.AsArray())
        {
            var applied = item!["applied"] is { } node && node.GetValueKind() != JsonValueKind.Null ? Doc(node) : null;
            TaoGroupSigner? previousAdmin = Text(item["previous_admin_signing_public_key"]) is { Length: > 0 }
                ? Signer(item["previous_admin_signing_public_key"], item["previous_admin_key_chain"]) : null;
            var decision = TaoGroups.Decision(Doc(item["document"]), Signer(item["signing_public_key"], item["admin_key_chain"]), applied, Text(item["server_admin_account_id"]), previousAdmin);
            Check(decision == item["decision"]!.GetValue<string>(), $"decision: {item["name"]} gave {decision}");
        }
        foreach (var item in vectors["hand_overs"]!.AsArray())
        {
            var verified = TaoGroups.VerifyHandOver(Doc(item!["document"]), Doc(item["previous"]), Signer(item["signing_public_key"], item["key_chain"]));
            Check(verified == item["valid"]!.GetValue<bool>(), "hand_over: " + item["name"]);
        }
        foreach (var chain in vectors["we_member_at"]!.AsArray())
        {
            var revisions = chain!["revisions"]!.AsArray().Select(record => TaoGroups.ReadRevision(JsonSerializer.SerializeToElement(record))).ToList();
            foreach (var item in chain["cases"]!.AsArray())
                Check(TaoGroups.WeMemberAt(item!["account_id"]!.GetValue<string>(), item["server_sequence"]!.GetValue<long>(), revisions) == item["member"]!.GetValue<bool>(),
                    $"we_member_at ({chain["name"]}): {item["name"]}");
        }
        foreach (var item in vectors["effective"]!.AsArray())
        {
            var membership = TaoGroups.Effective(Doc(item!["document"]), item["leaves"].Deserialize<List<TaoGroupLeave>>() ?? [], Ids(item["deleted"]));
            Check(membership.Members.SequenceEqual(Ids(item["members"])) && membership.BotAccountId == Text(item["bot_account_id"]), "effective: " + item["name"]);
        }
        foreach (var item in vectors["routes"]!.AsArray())
        {
            var (route, groupId) = TaoGroups.Route(Text(item!["envelope_chat_id"]), Text(item["payload_chat"]));
            Check(route == item["route"]!.GetValue<string>() && groupId == Text(item["group_id"]), $"route {item["envelope_chat_id"]}/{item["payload_chat"]}");
        }
        foreach (var chain in vectors["member_at"]!.AsArray())
        {
            var revisions = chain!["revisions"]!.AsArray().Select(record => TaoGroups.ReadRevision(JsonSerializer.SerializeToElement(record))).ToList();
            var leaves = chain["leaves"]!.AsArray().Select(record => TaoGroups.ReadLeave(JsonSerializer.SerializeToElement(record))).ToList();
            foreach (var item in chain["cases"]!.AsArray())
                Check(TaoGroups.MemberAt(item!["account_id"]!.GetValue<string>(), item["server_sequence"]!.GetValue<long>(), revisions, leaves) == item["member"]!.GetValue<bool>(),
                    $"member_at ({chain["name"]}): {item["name"]}");
        }
        foreach (var item in vectors["seals_for_bot"]!.AsArray())
        {
            var target = item!["target"] is { } node && node.GetValueKind() != JsonValueKind.Null ? node.Deserialize<TaoGroupMessageRef>() : null;
            Check(TaoGroups.SealsForBot(item["kind"]!.GetValue<string>(), Ids(item["addressed_to"]), Text(item["bot_account_id"]), target) == item["seals"]!.GetValue<bool>(),
                "seals_for_bot: " + item["name"]);
        }
        foreach (var item in vectors["recipients"]!.AsArray())
            Check(TaoGroups.Recipients(item!["membership"].Deserialize<TaoGroupMembership>()!, item["own_account_id"]!.GetValue<string>(), item["seal_for_bot"]!.GetValue<bool>())
                .SequenceEqual(Ids(item["recipients"])), "recipients: " + item["name"]);
        foreach (var item in vectors["addressed_to"]!.AsArray())
        {
            var root = item!["thread_root"] is { } node && node.GetValueKind() != JsonValueKind.Null ? node.Deserialize<TaoGroupMessageRef>() : null;
            Check(TaoGroups.AddressedTo(item["sender_account_id"]!.GetValue<string>(), Ids(item["mentioned"]), Text(item["bot_account_id"]), root)
                .SequenceEqual(Ids(item["addressed_to"])), "addressed_to: " + item["name"]);
        }
        foreach (var item in vectors["bot_history"]!.AsArray())
        {
            var timeline = item!["timeline"]!.AsArray().Select(entry => new TaoGroupTimelineItem(
                entry!["client_message_id"]!.GetValue<string>(), entry["author_account_id"]!.GetValue<string>(), entry["sent_at"]!.GetValue<long>(),
                entry["text"]?.GetValue<string>() ?? "", Text(entry["thread_root_id"]), entry["attachments"]?.ToJsonString(),
                Ids(entry["addressed_to"]), entry["deleted"]?.GetValue<bool>() ?? false)).ToList();
            var history = TaoGroups.BotHistory(timeline, Text(item["bot_account_id"]));
            Check(JsonNode.DeepEquals(history, item["history"]), $"bot_history: {item["name"]}: {history.ToJsonString()}");
        }
        var sign = vectors["sign"]!;
        using (var admin = TaoCore.ImportRaw(JsonSerializer.Serialize(new
        {
            version = "v1", signing_private_key = sign["signing_private_key"]!.GetValue<string>(), encryption_private_key = sign["encryption_private_key"]!.GetValue<string>(),
        })))
        {
            var signed = TaoGroups.Sign(admin, Doc(sign["document"]));
            var expected = Doc(sign["signed"]);
            Check(TaoGroups.Canonical(signed) == TaoGroups.Canonical(expected) && signed.Signature == expected.Signature, "sign: the admin's document, trimmed and sorted");
            var leave = sign["leave"]!;
            var statement = TaoGroups.SignLeave(admin, leave["group_id"]!.GetValue<string>(), leave["revision"]!.GetValue<long>(), leave["issued_at"]!.GetValue<long>());
            Check(statement.Signature == sign["signed_leave"]!["signature"]!.GetValue<string>() && statement.AccountId == sign["signed_leave"]!["account_id"]!.GetValue<string>(),
                "sign: a leave statement");
            var handOver = sign["hand_over"]!;
            var previousDoc = Doc(handOver["previous"]);
            var preparedHandOver = previousDoc with
            {
                Revision = previousDoc.Revision + 1,
                Previous = TaoGroups.Hash(previousDoc),
                AdminAccountId = handOver["new_admin_account_id"]!.GetValue<string>(),
                IssuedAt = handOver["issued_at"]!.GetValue<long>(),
                Signature = null,
            };
            var signedHandOver = TaoGroups.SignHandOver(admin, preparedHandOver, previousDoc);
            var expectedHandOver = Doc(sign["signed_hand_over"]);
            Check(TaoGroups.IsHandOver(signedHandOver, previousDoc)
                && TaoGroups.Canonical(signedHandOver) == TaoGroups.Canonical(expectedHandOver)
                && signedHandOver.Signature == expectedHandOver.Signature, "sign: a hand-over document");
            // docs/protocol.md "Retired keys": the admin signs its group again, the same content one revision up.
            var again = TaoGroups.SignAgain(admin, previousDoc, handOver["issued_at"]!.GetValue<long>());
            Check(again.Revision == previousDoc.Revision + 1 && again.Previous == TaoGroups.Hash(previousDoc) && again.People.SequenceEqual(previousDoc.People)
                && again.AdminAccountId == previousDoc.AdminAccountId && again.Title == previousDoc.Title, "sign again: the same group one revision up");
            Check(TaoGroups.Decision(again, new(TaoCore.ReadPublicIdentity(admin).SigningPublicKey, null), previousDoc, previousDoc.AdminAccountId) == "apply",
                "sign again: members apply it");
        }
    }

    private static TaoIdentityHandle Handle(string name)
    {
        static string Seed(string value) => TaoCore.EncodeBase64Url(SHA256.HashData(Encoding.UTF8.GetBytes(value)));
        return TaoCore.ImportRaw(JsonSerializer.Serialize(new { version = "v1", signing_private_key = Seed(name + ":signing"), encryption_private_key = Seed(name + ":encryption") }));
    }

    private static TaoGroupMember Hint(PublicIdentity account, string name, string kind = "person") =>
        new(account.AccountId, name, kind, account.SigningPublicKey, account.EncryptionPublicKey);

    private static async Task RunModelAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        using var adminHandle = Handle("group-admin");
        using var annaHandle = Handle("group-anna");
        using var botHandle = Handle("group-bot");
        using var strangerHandle = Handle("group-stranger");
        var admin = TaoCore.ReadPublicIdentity(adminHandle);
        var anna = TaoCore.ReadPublicIdentity(annaHandle);
        var bot = TaoCore.ReadPublicIdentity(botHandle);
        var stranger = TaoCore.ReadPublicIdentity(strangerHandle);
        var keys = new[] { own, admin, anna, bot, stranger }.ToDictionary(account => account.AccountId, account => new TaoGroupSigner(account.SigningPublicKey, null));
        TaoGroupSigner? SignerOf(string id) => keys.GetValueOrDefault(id);
        var hints = new List<TaoGroupMember> { Hint(own, "Me"), Hint(admin, "Admin"), Hint(anna, "Anna"), Hint(bot, "Wika", "bot"), Hint(stranger, "Vera") };
        List<TaoGroupMember> HintsFor(TaoGroupDocument document) =>
            hints.Where(hint => document.Lists(hint.AccountId) || hint.AccountId == document.AdminAccountId).ToList();
        TaoGroupWire Wire(TaoGroupDocument document, long after, bool member = true, List<TaoGroupLeave>? leaves = null) =>
            new(document.GroupId, member, document.Archived, document, leaves ?? [], HintsFor(document), after);

        // Revision 1 by the admin: applied, and its admin is the server admin this PC pins.
        var doc1 = TaoGroups.Sign(adminHandle, TaoGroups.First(admin.AccountId, "  Family ", [own.AccountId, anna.AccountId, admin.AccountId], bot.AccountId, 1794000000000));
        Check(TaoGroups.IsGroupId(doc1.GroupId) && doc1.Title == "Family" && doc1.People.SequenceEqual(doc1.People.Order(StringComparer.Ordinal)), "Revision 1 is signed trimmed and sorted");
        var (group1, decision1) = TaoGroups.Check(null, Wire(doc1, 100), new([new(doc1, 100)], []), SignerOf, null, own.AccountId);
        Check(decision1 == "apply" && group1 is { Member: true, ForeignAdmin: false, Left: false } && group1.Bot == bot.AccountId, "A first group applies");
        Check(group1!.Names[anna.AccountId] == "Anna" && group1.Deleted.Count == 0, "Names come from the hint; nobody is deleted");
        var (foreign, foreignDecision) = TaoGroups.Check(null, Wire(doc1, 100), null, SignerOf, stranger.AccountId, own.AccountId);
        Check(foreignDecision == "foreign_admin" && foreign!.ForeignAdmin, "Rule 3: a new group from another admin waits for Accept Admin");
        var forged = doc1 with { Title = "Not family" };
        var (kept, forgedDecision) = TaoGroups.Check(group1, Wire(forged, 100), null, SignerOf, admin.AccountId, own.AccountId);
        Check(forgedDecision == "invalid" && ReferenceEquals(kept, group1), "A document the admin did not sign is not applied");
        var impostor = TaoGroups.Sign(strangerHandle, doc1 with { AdminAccountId = stranger.AccountId });
        var (_, impostorDecision) = TaoGroups.Check(group1, Wire(impostor, 100), null, SignerOf, admin.AccountId, own.AccountId);
        Check(impostorDecision == "other_group_admin", "Rule 2: the group stays pinned to its admin");

        // Revision 2: Anna out, Vera in. A copy is judged by the revision in force when the broker stored it.
        var doc2 = TaoGroups.Sign(adminHandle, TaoGroups.Next(doc1, 1794000100000) with { Members = [own.AccountId, admin.AccountId, stranger.AccountId] });
        var (group2, decision2) = TaoGroups.Check(group1, Wire(doc2, 200), null, SignerOf, admin.AccountId, own.AccountId);
        Check(decision2 == "apply" && group2!.Revisions.Count == 2 && group2.Document.Revision == 2, "The next revision applies and joins the chain");
        Check(TaoGroups.Admits(group2!, anna.AccountId, own.AccountId, 150) && !TaoGroups.Admits(group2!, anna.AccountId, own.AccountId, 250),
            "Anna's copy counts before revision 2, not after");
        Check(!TaoGroups.Admits(group2!, stranger.AccountId, own.AccountId, 150) && TaoGroups.Admits(group2!, stranger.AccountId, own.AccountId, 250),
            "Vera's copy counts only after revision 2");
        Check(TaoGroups.Admits(group2!, own.AccountId, own.AccountId, 1), "This account's own copy is outgoing, never judged");
        Check(TaoGroups.Check(group2, Wire(doc1, 100), null, SignerOf, admin.AccountId, own.AccountId).Decision == "rollback", "Rule 4: no rollback");
        var crooked = TaoGroups.Sign(adminHandle, TaoGroups.Next(doc1, 1794000100000) with { Previous = new string('0', 64) });
        Check(TaoGroups.Check(group1, Wire(crooked, 200), null, SignerOf, admin.AccountId, own.AccountId).Decision == "previous_mismatch", "Rule 4: previous must match");

        // A leave: Vera leaves revision 2; her copies after it are dropped, and the admin's client drops her next.
        var veraLeave = TaoGroups.SignLeave(strangerHandle, doc2.GroupId, 2, 1794000150000);
        var forgedLeave = TaoGroups.SignLeave(annaHandle, doc2.GroupId, 2, 1794000150000) with { AccountId = stranger.AccountId };
        var (group3, _) = TaoGroups.Check(group2, Wire(doc2, 200, leaves: [veraLeave, forgedLeave]),
            new([new(doc1, 100), new(doc2, 200)], [new(veraLeave, 250), new(forgedLeave, 250)]), SignerOf, admin.AccountId, own.AccountId);
        Check(group3!.Leaves.Count == 1 && group3.LeaveRecords.Count == 1 && !group3.Membership.Members.Contains(stranger.AccountId),
            "Only the leaver's own statement takes it out");
        Check(TaoGroups.Admits(group3, stranger.AccountId, own.AccountId, 250) && !TaoGroups.Admits(group3, stranger.AccountId, own.AccountId, 251),
            "A leaver's copy counts up to its leave's after_sequence");
        var (unchained, _) = TaoGroups.Check(group2, Wire(doc2, 200, leaves: [veraLeave]), null, SignerOf, admin.AccountId, own.AccountId, knownSequence: 260);
        Check(TaoGroups.Admits(unchained!, stranger.AccountId, own.AccountId, 260) && !TaoGroups.Admits(unchained!, stranger.AccountId, own.AccountId, 261),
            "Without the chain, a leave holds from what this device already has");
        var cleanup = TaoGroups.Cleanup(group3, 1794000200000);
        Check(cleanup is not null && cleanup.Revision == 3 && !cleanup.People.Contains(stranger.AccountId) && cleanup.Previous == TaoGroups.Hash(doc2),
            "The admin's client issues the next revision without the leaver");
        Check(TaoGroups.Cleanup(group2!, 1794000200000) is null, "Nothing to clean up without leaves");

        // This account leaves (seen on a sibling): Left, the chat goes.
        var ownLeave = TaoGroups.SignLeave(identity, doc2.GroupId, 2, 1794000160000);
        var doc3 = TaoGroups.Sign(adminHandle, TaoGroups.Next(doc2, 1794000300000) with { Members = [admin.AccountId, stranger.AccountId] });
        var (gone, _) = TaoGroups.Check(group2, Wire(doc3, 300, member: false), new([new(doc1, 100), new(doc2, 200), new(doc3, 300)], [new(ownLeave, 250)]),
            SignerOf, admin.AccountId, own.AccountId);
        Check(gone!.Left && !gone.Member, "This account's leave, seen in the chain, takes the chat off this device");
        var (removed, _) = TaoGroups.Check(group2, Wire(doc3, 300, member: false), new([new(doc1, 100), new(doc2, 200), new(doc3, 300)], []),
            SignerOf, admin.AccountId, own.AccountId);
        Check(!removed!.Left && !removed.Member && removed.ReadOnly, "Removed by the admin: read-only, not left");

        // Routes: both marks must name the group.
        var payload = TaoGroups.Payload(JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-message", client_message_id = "m1", text = "@Wika hi", sync_recipient_account_id = "x" }),
            doc1.GroupId, [bot.AccountId]);
        Check(TaoGroups.RouteOf(doc1.GroupId, payload) == ("group", doc1.GroupId), "A group copy routes to its group");
        Check(TaoGroups.RouteOf(null, payload).Route == "drop" && TaoGroups.RouteOf(doc1.GroupId, "{\"kind\":\"tao-silence-message\"}").Route == "drop"
            && TaoGroups.RouteOf("we", payload).Route == "drop", "A copy whose marks disagree is dropped");
        var described = TaoGroups.Describe(payload);
        Check(described.Kind == "tao-silence-message" && described.AddressedTo.SequenceEqual([bot.AccountId]) && TaoGroups.PayloadChat(payload) == doc1.GroupId
            && !payload.Contains("sync_recipient_account_id"), "The payload names the group and whom it is addressed to");
        var reaction = TaoGroups.Payload(JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-reaction", target_client_message_id = "m1", emoji = "👍", action = "add" }),
            doc1.GroupId, [bot.AccountId]);
        Check(!reaction.Contains("addressed_to"), "A reaction is addressed by its target, never by addressed_to");

        // Sending: people + self; the bot only by the rule and with its own payload; exact copies on a retry.
        var recipients = TaoGroups.Recipients(group1.Membership, own.AccountId, sealForBot: true)
            .Select(id => new TaoGroupRecipient(id, new[] { own, admin, anna, bot }.Single(account => account.AccountId == id).EncryptionPublicKey)).ToList();
        Check(recipients.Select(recipient => recipient.AccountId).Order(StringComparer.Ordinal)
            .SequenceEqual(new[] { own.AccountId, admin.AccountId, anna.AccountId, bot.AccountId }.Order(StringComparer.Ordinal)), "People, self and the bot");
        Check(!TaoGroups.Recipients(group1.Membership, own.AccountId, sealForBot: false).Contains(bot.AccountId), "No copy to the bot unless the rule says so");
        var history = TaoGroups.BotHistory([new("m0", anna.AccountId, 1794000000500, "Earlier", null, null, [])], bot.AccountId);
        var plan = new TaoGroupPending(doc1.GroupId, payload, TaoGroups.WithHistory(payload, history), true, [], [], true);
        var held = TaoGroups.Prepare(plan, recipients.Where(recipient => recipient.AccountId != anna.AccountId).ToList(), bot.AccountId, identity, "test-device", own.AccountId);
        Check(held.Copies.Count == 3 && held.Copies.All(copy => copy.GetProperty("chat_id").GetString() == doc1.GroupId && copy.GetProperty("version").GetString() == "v2"),
            "A held member gets no copy; every copy names the group, signed");
        string Copy(TaoGroupPending pending, string id) => pending.Copies.Single(copy => copy.GetProperty("recipient_account_id").GetString() == id).GetRawText();
        Check(JsonDocument.Parse(Copy(held, own.AccountId)).RootElement.GetProperty("push_behavior").GetString() == "suppress"
            && JsonDocument.Parse(Copy(held, admin.AccountId)).RootElement.GetProperty("push_behavior").GetString() == "notify", "Self is quiet, members are notified");
        var botText = TaoCore.DecryptText(botHandle, Copy(held, bot.AccountId));
        var ownText = TaoCore.DecryptText(identity, Copy(held, own.AccountId));
        Check(botText.Contains("\"history\"") && botText.Contains("Earlier") && !ownText.Contains("\"history\""), "Only the bot's copy carries the history package");
        var accepted = held with { Accepted = held.Copies.Select(copy => new TaoWeAccepted(copy.GetProperty("message_id").GetString()!, copy.GetProperty("recipient_account_id").GetString()!, 7)).ToList() };
        var reloaded = JsonSerializer.Deserialize<TaoGroupPending>(JsonSerializer.Serialize(accepted))!;
        var resumed = TaoGroups.Prepare(reloaded, recipients, bot.AccountId, identity, "test-device", own.AccountId);
        Check(resumed.Copies.Count == 4 && Copy(resumed, own.AccountId) == Copy(held, own.AccountId) && TaoCore.DecryptText(annaHandle, Copy(resumed, anna.AccountId)) == payload,
            "Accepting the key seals the held member's copy only, under the same message");
        var outsider = TaoGroups.Prepare(reloaded, recipients.Append(new TaoGroupRecipient(stranger.AccountId, stranger.EncryptionPublicKey)).Where(r => r.AccountId != admin.AccountId).ToList(),
            bot.AccountId, identity, "test-device", own.AccountId);
        Check(outsider.Copies.Any(copy => copy.GetProperty("recipient_account_id").GetString() == stranger.AccountId), "Recipients come only from the caller's checked list");

        // System lines from the chain, at their after_sequence.
        var doc4 = TaoGroups.Sign(adminHandle, TaoGroups.Next(doc2, 1794000400000) with { Title = "Family 2", Archived = true });
        var (group4, _) = TaoGroups.Check(group3, Wire(doc4, 400), new([new(doc1, 100), new(doc2, 200), new(doc4, 400)], [new(veraLeave, 250)]), SignerOf, admin.AccountId, own.AccountId);
        var lines = TaoGroups.SystemLines(group4!, id => group4!.NameOf(id));
        string En(string id, params object[] values) => TaoText.Get(id, values);
        Check(lines.Any(line => line.Text == En("group_sys_created") && line.AfterSequence == 100), "Group created, at revision 1");
        Check(lines.Any(line => line.Text == En("group_sys_added", "Vera") && line.AfterSequence == 200)
            && lines.Any(line => line.Text == En("group_sys_removed", "Anna") && line.AfterSequence == 200), "Who came and went, at revision 2");
        Check(lines.Any(line => line.Text == En("group_sys_left", "Vera") && line.AfterSequence == 250), "A leave, at its after_sequence");
        Check(lines.Any(line => line.Text == En("group_sys_renamed", "Family 2")) && lines.Any(line => line.Text == En("group_sys_archived")), "Renamed and archived");
        Check(!lines.Any(line => line.Text == En("group_sys_removed", "Vera")), "A leaver is not said to be removed again");
        Check(lines.Select(line => line.AfterSequence).SequenceEqual(lines.Select(line => line.AfterSequence).Order()), "Lines in after_sequence order");
        Check(group4!.ReadOnly, "An archived group is read-only");

        // Admin hand-over: direct (against applied), via chain (fresh device), FollowPin, and system line.
        var preparedHandOver = TaoGroups.PrepareGroupHandOver(group1, stranger.AccountId, 1794000050000)!;
        var handedDoc = TaoGroups.SignHandOver(adminHandle, preparedHandOver, doc1);
        var handOverChain = new TaoGroupChain([new(doc1, 100), new(handedDoc, 150)], []);
        var (handedGroup, handOverDecision) = TaoGroups.Check(group1, Wire(handedDoc, 150), handOverChain, SignerOf, admin.AccountId, own.AccountId);
        Check(handOverDecision == "hand_over" && handedGroup is { ForeignAdmin: false } && handedGroup.Document.AdminAccountId == stranger.AccountId,
            "Hand-over from the group's admin applies");
        var (followedAdmin, followedFormer) = TaoGroups.FollowPin(admin.AccountId, new HashSet<string>(StringComparer.Ordinal), handedGroup!.Revisions);
        Check(followedAdmin == stranger.AccountId && followedFormer.Contains(admin.AccountId), "FollowPin moves server admin pin and keeps former admin");
        Check(TaoGroups.SystemLines(handedGroup, id => handedGroup.NameOf(id)).Any(line => line.Text == En("group_sys_handed_over", "Vera")),
            "Hand-over draws its system line");
        var (freshHanded, freshDecision) = TaoGroups.Check(null, Wire(handedDoc, 150), handOverChain, SignerOf, admin.AccountId, own.AccountId);
        Check(freshDecision == "hand_over" && freshHanded is { ForeignAdmin: false } && freshHanded.Document.AdminAccountId == stranger.AccountId,
            "A fresh device accepts a hand-over proven by the chain");
        var forgedHandOver = TaoGroups.Sign(strangerHandle, TaoGroups.Next(doc1, 1794000050000) with { AdminAccountId = stranger.AccountId });
        Check(TaoGroups.Check(group1, Wire(forgedHandOver, 150), new([new(doc1, 100), new(forgedHandOver, 150)], []), SignerOf, admin.AccountId, own.AccountId).Decision == "other_group_admin",
            "A would-be admin cannot sign a hand-over itself");

        // Words: Russian and Ukrainian plurals, English one/other.
        Check(TaoText.CountIn("en", "group_members", 1) == "Group · 1 member" && TaoText.CountIn("en", "group_members", 5) == "Group · 5 members", "English plural");
        Check(TaoText.CountIn("ru", "group_members", 1) == "Группа · 1 участник" && TaoText.CountIn("ru", "group_members", 3) == "Группа · 3 участника"
            && TaoText.CountIn("ru", "group_members", 11) == "Группа · 11 участников" && TaoText.CountIn("ru", "group_members", 21) == "Группа · 21 участник"
            && TaoText.CountIn("uk", "group_members", 2) == "Група · 2 учасники" && TaoText.CountIn("uk", "group_members", 25) == "Група · 25 учасників", "Slavic plurals");

        // A report names the author of a group message; a deletion goes as a group control with the group's route.
        var groupMessage = new TaoStoredMessage("m1", doc1.GroupId, "incoming", "hi", 1, 1, "received");
        Check(TaoReport.ReportedAccount(groupMessage, own.AccountId, id => id == "m1" ? anna.AccountId : null) == anna.AccountId, "A report names the group message's author");
        var deletion = TaoMessageDeletion.Plan(identity, "test-device", own, doc1.GroupId, "", [new TaoDeletedMessage("m1", "m1", "t1", false, [])], 5).Single();
        Check(JsonDocument.Parse(deletion.RouteJson!).RootElement.GetProperty("chat_id").GetString() == doc1.GroupId
            && TaoGroups.PayloadChat(TaoCore.DecryptText(identity, deletion.SyncEnvelopeJson!)) == doc1.GroupId, "A deletion goes to the group");

        // The store: a group, its authors and its queued copies survive reopening; leaving takes them and the chat.
        var path = Path.Combine(Path.GetTempPath(), $"tao-groups-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path); await store.InitializeAsync();
            Check((await store.GetGroupDataAsync("")).Count == 0, "A store without groups reads");
            await store.SetGroupDataAsync("group:" + doc1.GroupId, JsonSerializer.Serialize(group2));
            await store.SetGroupDataAsync($"author:{doc1.GroupId}:m1", JsonSerializer.Serialize(new TaoGroupAuthor(anna.AccountId, [bot.AccountId])));
            await store.SetGroupDataAsync($"message:{doc1.GroupId}:m2", JsonSerializer.Serialize(held));
            await store.SaveIncomingAsync(new TaoStoredMessage("m1", doc1.GroupId, "incoming", "original", 1000, 150, "received"));
            await store.SaveDraftAsync(doc1.GroupId, new("draft", []));
            await store.SetChatPinnedAsync(doc1.GroupId, true);
            var reopened = new TaoLocalStore(path);
            var stored = JsonSerializer.Deserialize<TaoStoredGroup>((await reopened.GetGroupDataAsync("group:"))["group:" + doc1.GroupId])!;
            Check(stored.Document.Revision == 2 && stored.Revisions.Count == 2 && stored.Names[anna.AccountId] == "Anna"
                && TaoGroups.Admits(stored, anna.AccountId, own.AccountId, 150), "A stored group survives a restart with its chain");
            Check(JsonSerializer.Deserialize<TaoGroupPending>((await reopened.GetGroupDataAsync("message:")).Values.Single())!.Copies.Count == 3, "Queued copies survive a restart");
            Check((await reopened.GetDraftAsync(doc1.GroupId)).Text == "draft" && (await reopened.GetPinnedChatsAsync()).Contains(doc1.GroupId),
                "A group's draft and chat pin survive a restart");

            // Held controls: only the author edits; anyone reacts.
            async Task Control(string id, string sender, object body)
            {
                var control = new TaoWeControl(new MessageEnvelope(id, sender, "device", own.AccountId, 2000, "n", "c", "s", 300, ChatId: doc1.GroupId), JsonSerializer.Serialize(body), 300);
                await store.SetGroupDataAsync($"control:{doc1.GroupId}:{id}", JsonSerializer.Serialize(control));
                await TaoWeControls.ReplayAsync(store, own.AccountId, new Dictionary<string, string> { ["m1"] = anna.AccountId }, doc1.GroupId,
                    () => store.GetGroupDataAsync($"control:{doc1.GroupId}:"), store.SetGroupDataAsync);
            }
            await Control("e1", stranger.AccountId, new { kind = "tao-silence-edit", target_client_message_id = "m1", text = "forged" });
            Check((await store.GetMessagesAsync(doc1.GroupId)).Single().Text == "original", "Another member cannot edit");
            await Control("e2", anna.AccountId, new { kind = "tao-silence-edit", target_client_message_id = "m1", text = "edited" });
            Check((await store.GetMessagesAsync(doc1.GroupId)).Single().Text == "edited", "The author edits");

            await store.RemoveGroupChatAsync(doc1.GroupId);
            var left = await store.GetGroupDataAsync("");
            Check(left.Keys.All(key => key.StartsWith("group:", StringComparison.Ordinal)) && (await store.GetMessagesAsync(doc1.GroupId)).Count == 0
                && (await store.GetDraftAsync(doc1.GroupId)).Text == "", "Leaving takes the chat, its authors, its queue and its draft");
        }
        finally { SqliteConnection.ClearAllPools(); File.Delete(path); }
    }

    /** The group routes of docs/protocol.md "Groups" as TaoServerClient signs and reads them. */
    private static async Task RunTransportAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        using var adminHandle = Handle("group-admin");
        var admin = TaoCore.ReadPublicIdentity(adminHandle);
        var doc1 = TaoGroups.Sign(adminHandle, TaoGroups.First(admin.AccountId, "Family", [own.AccountId, admin.AccountId], null, 1794000000000));
        using var handler = new GroupHandler(own, admin, doc1);
        using var server = new TaoServerClient("https://groups.invalid", identity, "test-device", handler);
        var answer = await server.GetGroupsAsync();
        var wire = answer.Groups!.Single();
        Check(answer.Revision == 4 && answer.Manager && answer.Admin?.AccountId == admin.AccountId && wire.Member && wire.AfterSequence == 10
            && wire.Document.Signature == doc1.Signature && wire.Members!.Count == 2, "GET /v1/groups decodes");
        var chain = await server.GetGroupRevisionsAsync(doc1.GroupId);
        Check(chain.Revisions.Single().AfterSequence == 10 && chain.Revisions.Single().Document.Revision == 1 && chain.Leaves.Count == 0, "GET …/revisions decodes with after_sequence");
        var keys = new Dictionary<string, TaoGroupSigner> { [own.AccountId] = new(own.SigningPublicKey, null), [admin.AccountId] = new(admin.SigningPublicKey, null) };
        Check(TaoGroups.Check(null, wire, chain, id => keys.GetValueOrDefault(id), null, own.AccountId).Decision == "apply", "What the broker answers checks");
        var doc2 = TaoGroups.Sign(adminHandle, TaoGroups.Next(doc1, 1794000100000));
        Check((await server.PutGroupAsync(doc2, ["someone"])).Document.Revision == 2, "PUT /v1/groups/{id} carries the document and readd");
        await server.LeaveGroupAsync(TaoGroups.SignLeave(identity, doc1.GroupId, 2, 1794000200000));
        Check(handler.Left, "POST …/leave carries the signed statement");
        var plan = TaoGroups.Prepare(new(doc1.GroupId, TaoGroups.Payload("{\"version\":\"v1\",\"kind\":\"tao-silence-message\",\"client_message_id\":\"g1\"}", doc1.GroupId), null, false, [], [], true),
            [new(own.AccountId, own.EncryptionPublicKey)], null, identity, "test-device", own.AccountId);
        var sent = await server.SendGroupCopiesAsync(doc1.GroupId, plan.Copies);
        Check(sent.Accepted.Single().ServerSequence == 11 && sent.MissingAccountIds.Single() == admin.AccountId && TaoWe.MembershipChanged(sent),
            "POST …/messages answers as We, a missing member asks for the group again");
        var bytes = new byte[] { 5, 6, 7 };
        var blob = await server.UploadFileAsync(doc1.GroupId, bytes, raw: true);
        Check(TaoBlobCrypto.Decrypt(blob, handler.Uploaded!).SequenceEqual(bytes), "A group file goes raw to /v1/files/raw/{group_id}");
        var json = await server.UploadFileAsync(doc1.GroupId, bytes, raw: false);
        Check(TaoBlobCrypto.Decrypt(json, handler.Uploaded!).SequenceEqual(bytes), "Without raw, a group file goes with chat_id");
        Check((await server.GetGroupBotAsync())?.AccountId == "wika", "server-info's group_bot");
        var people = await server.GetServerPeopleAsync();
        Check(people.Count == 2 && people.Single(person => person.Circle == "outer").Name == "Guest", "The admin's people with their circle");
    }

    private sealed class GroupHandler(PublicIdentity own, PublicIdentity admin, TaoGroupDocument document) : HttpMessageHandler
    {
        internal byte[]? Uploaded;
        internal bool Left;
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath;
            var body = request.Content is null ? [] : await request.Content.ReadAsByteArrayAsync(cancellationToken);
            Check(request.Headers.Contains("x-tao-signature"), "Group routes are signed: " + path);
            object Member(PublicIdentity account, string name) => new
            {
                account_id = account.AccountId, display_name = name, kind = "person", signing_public_key = account.SigningPublicKey, encryption_public_key = account.EncryptionPublicKey,
            };
            object Group(TaoGroupDocument doc) => new { group_id = doc.GroupId, member = true, archived = false, document = doc, leaves = Array.Empty<object>(),
                members = new[] { Member(own, "Me"), Member(admin, "Admin") }, after_sequence = 10 };
            object result;
            var group = $"/v1/groups/{document.GroupId}";
            switch (path)
            {
                case "/v1/groups": result = new { revision = 4, admin = Member(admin, "Admin"), manager = true, groups = new[] { Group(document) } }; break;
                case var revisions when revisions == group + "/revisions":
                    var record = JsonSerializer.SerializeToNode(document)!.AsObject();
                    record["after_sequence"] = 10;
                    result = new { revisions = new[] { record }, leaves = Array.Empty<object>() }; break;
                case var put when put == group && request.Method == HttpMethod.Put:
                    using (var json = JsonDocument.Parse(body))
                    {
                        var sent = json.RootElement.GetProperty("document").Deserialize<TaoGroupDocument>()!;
                        Check(sent.Revision == 2 && TaoGroups.VerifyDocument(sent, new(admin.SigningPublicKey, null))
                            && json.RootElement.GetProperty("readd").EnumerateArray().Single().GetString() == "someone", "PUT body");
                        result = Group(sent);
                    }
                    break;
                case var leave when leave == group + "/leave":
                    using (var json = JsonDocument.Parse(body))
                    {
                        var statement = json.RootElement.GetProperty("statement").Deserialize<TaoGroupLeave>()!;
                        Left = statement.AccountId == own.AccountId && statement.GroupId == document.GroupId
                            && TaoGroups.VerifyLeave(document.GroupId, statement, new(own.SigningPublicKey, null));
                        result = Group(document);
                    }
                    break;
                case var messages when messages == group + "/messages":
                    using (var json = JsonDocument.Parse(body))
                    {
                        var copy = json.RootElement.GetProperty("copies").EnumerateArray().Single();
                        Check(copy.GetProperty("chat_id").GetString() == document.GroupId, "A group copy names its group");
                        result = new { accepted = new[] { new { message_id = copy.GetProperty("message_id").GetString(), recipient_account_id = own.AccountId, server_sequence = 11 } },
                            rejected = Array.Empty<object>(), missing_account_ids = new[] { admin.AccountId } };
                    }
                    break;
                case var raw when raw == $"/v1/files/raw/{document.GroupId}":
                    Uploaded = body;
                    result = new { file_id = new string('b', 32), sha256 = TaoBlobCrypto.Hash(Uploaded), size_bytes = Uploaded.Length }; break;
                case "/v1/files":
                    using (var json = JsonDocument.Parse(body))
                    {
                        Check(json.RootElement.EnumerateObject().Count() == 2 && json.RootElement.GetProperty("chat_id").GetString() == document.GroupId, "A group upload names only the group");
                        Uploaded = TaoBlobCrypto.Decode(json.RootElement.GetProperty("ciphertext").GetString()!);
                    }
                    result = new { file_id = new string('c', 32), sha256 = TaoBlobCrypto.Hash(Uploaded), size_bytes = Uploaded.Length }; break;
                case "/v1/server-info": result = new { capabilities = new[] { "groups" }, group_bot = new { account_id = "wika", display_name = "Wika" } }; break;
                case "/v1/server-admin":
                    result = new { people = new object[] { new { account_id = own.AccountId, display_name = "Me", circle = "member" }, new { account_id = "guest", display_name = "Guest", circle = "outer" } } }; break;
                default: throw new InvalidOperationException("Groups: unexpected route " + path);
            }
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(JsonSerializer.Serialize(result)) };
        }
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Groups: " + message); }
}
