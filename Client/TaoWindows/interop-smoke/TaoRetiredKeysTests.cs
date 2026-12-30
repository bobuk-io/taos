using System.Text.Json;
using System.Text.Json.Nodes;
using TaoWindows;

/// <summary>
/// docs/protocol.md "Retired keys" through the Windows code: the intake's verdict on the retired_keys
/// vectors with the learned_at marks TaoKeyChains keeps, the chain replacement (keep/replace/conflict) and accepting a
/// conflict, the marks kept and loaded, the outbox signed again after a reissue, a new leave only under the leaver's current
/// key (an applied one stays), and the admin's group signed again under its current key.
/// </summary>
internal static class TaoRetiredKeysTests
{
    internal static void Run()
    {
        using var vectors = Vectors();
        var set = vectors.RootElement.GetProperty("retired_keys");
        var intake = Intake(set);
        var replacement = Replacement(set);
        Marks();
        OutboxSignedAgain();
        Groups();
        Console.WriteLine($"Retired keys: {intake} intake vectors, {replacement} chain replacements and a conflict accepted, the learned_at marks, "
            + "the outbox signed again, a new leave under the current key and the admin's group signed again passed.");
    }

    private static int Intake(JsonElement set)
    {
        var account = set.GetProperty("account_id").GetString()!;
        var current = set.GetProperty("signing_public_key").GetString()!;
        var chain = set.GetProperty("key_chain").GetRawText();
        var count = 0;
        try
        {
            foreach (var item in set.GetProperty("envelopes").EnumerateArray())
            {
                var now = item.GetProperty("now").GetInt64();
                var marks = new Dictionary<string, long>();
                foreach (var record in set.GetProperty("key_chain").EnumerateArray())
                {
                    var generation = record.GetProperty("generation").GetInt64();
                    if (item.GetProperty("learned_at").TryGetProperty(generation.ToString(System.Globalization.CultureInfo.InvariantCulture), out var at))
                        marks[TaoKeyChains.MarkKey(account, generation, record.GetProperty("signing_public_key").GetString()!)] = at.GetInt64();
                }
                TaoKeyChains.Clear();
                TaoKeyChains.UseMarks(marks);
                Check(TaoKeyChains.Register(account, chain, now) == TaoKeyChains.Replace, "the vectors' chain is kept");
                var envelope = JsonSerializer.Deserialize<MessageEnvelope>(item.GetProperty("envelope").GetRawText())!;
                var outcome = TaoEnvelopeVerification.Check(envelope, current, fromHistory: item.GetProperty("from_history").GetBoolean(), nowMs: now);
                var verdict = item.GetProperty("verdict").GetString();
                var name = item.GetProperty("name").GetString();
                Check(outcome.Verdict == (item.GetProperty("accept").GetBoolean() ? TaoEnvelopeVerification.Verdict.Verified : TaoEnvelopeVerification.Verdict.Failed),
                    $"intake: {name} ({outcome.Verdict} {outcome.Reason})");
                if (verdict == "retired_window_closed") Check(outcome.Reason == TaoEnvelopeVerification.RetiredWindowClosed, $"intake: {name} says the window closed");
                Check(TaoEnvelopeVerification.DispositionFor(outcome) == (outcome.Verdict == TaoEnvelopeVerification.Verdict.Verified
                    ? TaoEnvelopeVerification.Disposition.Take : TaoEnvelopeVerification.Disposition.DropAcked), $"intake: {name} is taken or acked and dropped");
                count++;
            }
        }
        finally
        {
            TaoKeyChains.Clear();
            TaoKeyChains.UseMarks(new Dictionary<string, long>());
        }
        return count;
    }

    private static int Replacement(JsonElement set)
    {
        var account = set.GetProperty("account_id").GetString()!;
        var count = 0;
        var acceptedConflict = false;
        try
        {
            foreach (var item in set.GetProperty("chain_replacement").EnumerateArray())
            {
                var name = item.GetProperty("name").GetString();
                var held = item.GetProperty("held");
                var offered = item.GetProperty("offered");
                var expected = item.GetProperty("replacement").GetString();
                TaoKeyChains.Clear();
                if (held.GetArrayLength() > 0) Check(TaoKeyChains.Register(account, held.GetRawText()) == TaoKeyChains.Replace, $"{name}: the held chain is kept");
                var outcome = TaoKeyChains.Register(account, offered.GetRawText());
                var heldJson = held.GetArrayLength() > 0 ? held.GetRawText() : null;
                // An empty chain offered changes nothing (no decision at all), as "keep".
                Check((outcome ?? TaoKeyChains.Keep) == expected, $"replacement: {name} ({outcome})");
                var kept = TaoKeyChains.Chain(account)?.Json;
                Check(kept == (expected == TaoKeyChains.Replace ? offered.GetRawText() : heldJson), $"replacement: {name} keeps the right chain");
                if (expected == TaoKeyChains.Conflicting)
                {
                    Check(TaoKeyChains.Conflict(account) == offered.GetRawText(), $"replacement: {name} is set aside");
                    var last = offered[offered.GetArrayLength() - 1];
                    var signing = last.GetProperty("signing_public_key").GetString()!;
                    var encryption = last.GetProperty("encryption_public_key").GetString()!;
                    Check(TaoKeyPinning.Check(account, signing, encryption, null) == TaoKeyPinning.Verdict.Conflict, $"replacement: {name} is a changed key");
                    var pinned = new TaoContact(account, "Alice", "old-encryption", "old-signing", "person");
                    Check(TaoKeyPinning.Decide(pinned, account, signing, encryption, null, 1) is TaoKeyPinning.Decision.Hold, $"replacement: {name} is held aside");
                    if (!acceptedConflict)
                    {
                        TaoKeyChains.AcceptConflict(account, "another-key");
                        Check(TaoKeyChains.Chain(account)?.Json == heldJson, "a conflict stays aside for another key");
                        TaoKeyChains.AcceptConflict(account, signing);
                        Check(TaoKeyChains.Chain(account)?.Json == offered.GetRawText() && TaoKeyChains.Conflict(account) is null,
                            "accepting the changed key takes the chain set aside");
                        acceptedConflict = true;
                    }
                }
                count++;
            }
        }
        finally { TaoKeyChains.Clear(); }
        Check(acceptedConflict, "a conflict case was accepted");
        return count;
    }

    private static void Marks()
    {
        using var vectors = Vectors();
        var set = vectors.RootElement.GetProperty("retired_keys");
        var account = set.GetProperty("account_id").GetString()!;
        var chain = set.GetProperty("key_chain").GetRawText();
        var kept = new Dictionary<string, long>();
        TaoKeyChains.MarksAdded = marks => { foreach (var (key, at) in marks) kept[key] = at; };
        try
        {
            TaoKeyChains.Clear();
            TaoKeyChains.UseMarks(new Dictionary<string, long>());
            TaoKeyChains.Register(account, chain, 1_000);
            Check(kept.Count == set.GetProperty("key_chain").GetArrayLength() && kept.Values.All(at => at == 1_000), "every record is marked when first seen, and kept");
            kept.Clear();
            TaoKeyChains.Register(account, chain, 2_000);
            Check(kept.Count == 0, "a mark is never moved");
            Check(TaoKeyChains.LearnedAt(account, chain, 3_000).Values.All(at => at == 1_000), "learned_at gives the first sight");
            // An account opened: its kept marks are the ones in force.
            var earlier = TaoKeyChains.LearnedAt(account, chain, 3_000).Keys
                .ToDictionary(generation => MarkOf(account, chain, generation), _ => 500L);
            TaoKeyChains.UseMarks(earlier);
            Check(TaoKeyChains.LearnedAt(account, chain, 3_000).Values.All(at => at == 500), "the kept marks are loaded");
            TaoKeyChains.UseMarks(new Dictionary<string, long>());
            Check(TaoKeyChains.LearnedAt(account, chain, 4_000).Values.All(at => at == 4_000), "a store without marks marks them at first sight");
        }
        finally
        {
            TaoKeyChains.MarksAdded = null;
            TaoKeyChains.Clear();
            TaoKeyChains.UseMarks(new Dictionary<string, long>());
        }
    }

    private static string MarkOf(string account, string chain, uint generation)
    {
        using var records = JsonDocument.Parse(chain);
        var record = records.RootElement.EnumerateArray().First(item => item.GetProperty("generation").GetInt64() == generation);
        return TaoKeyChains.MarkKey(account, generation, record.GetProperty("signing_public_key").GetString()!);
    }

    private static void OutboxSignedAgain()
    {
        using var generated = TaoCore.Generate();
        using var recipient = TaoCore.Generate();
        var to = TaoCore.ReadPublicIdentity(recipient);
        var (rotated, _) = Reissue(generated);
        using (rotated)
        {
            var queued = TaoCore.CreateMessageEnvelopeJson(generated, "win-1", to.AccountId, to.EncryptionPublicKey, "queued before the reissue");
            using var server = new TaoServerClient("https://chat.example.org", rotated, "win-1");
            var sent = JsonNode.Parse(server.SignedNow(queued))!.AsObject();
            var before = JsonNode.Parse(queued)!.AsObject();
            var now = TaoCore.ReadPublicIdentity(rotated);
            Check(sent["envelope_signature"]!.GetValue<string>() != before["envelope_signature"]!.GetValue<string>(), "a queued envelope is signed again");
            Check(TaoCore.VerifyEnvelopeSignature(JsonSerializer.Deserialize<MessageEnvelope>(sent.ToJsonString())!, now.SigningPublicKey),
                "it verifies under the current key");
            foreach (var field in before.Select(pair => pair.Key).Where(key => key != "envelope_signature"))
                Check(JsonNode.DeepEquals(before[field], sent[field]), $"signing again keeps {field}");
            var fresh = TaoCore.CreateMessageEnvelopeJson(rotated, "win-1", to.AccountId, to.EncryptionPublicKey, "sealed under the current key");
            Check(server.SignedNow(fresh) == fresh, "an envelope under the current key goes as it is");
            var foreign = TaoCore.CreateMessageEnvelopeJson(recipient, "win-9", now.AccountId, now.EncryptionPublicKey, "another account's");
            Check(server.SignedNow(foreign) == foreign, "another account's envelope goes as it is");
            Check(server.SignedNow("not json") == "not json", "a body that is no envelope goes as it is");
            var copies = server.SignedNow([JsonSerializer.SerializeToElement(before), JsonSerializer.SerializeToElement(JsonNode.Parse(fresh))]);
            Check(copies[0].GetProperty("envelope_signature").GetString() == sent["envelope_signature"]!.GetValue<string>()
                && copies[1].GetRawText() == JsonSerializer.SerializeToElement(JsonNode.Parse(fresh)).GetRawText(), "a group's copies are signed again one by one");
        }
        using var neverReissued = new TaoServerClient("https://chat.example.org", generated, "win-1");
        var own = TaoCore.CreateMessageEnvelopeJson(generated, "win-1", to.AccountId, to.EncryptionPublicKey, "generation 0");
        Check(neverReissued.SignedNow(own) == own, "an account that never reissued its keys signs nothing again");
    }

    private static void Groups()
    {
        using var adminGenerated = TaoCore.Generate();
        using var member = TaoCore.Generate();
        var admin = TaoCore.ReadPublicIdentity(adminGenerated);
        var memberId = TaoCore.ReadPublicIdentity(member);
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - 60_000; // Before every reissue below.
        var first = TaoGroups.Sign(adminGenerated, TaoGroups.First(admin.AccountId, "Retired keys", [admin.AccountId, memberId.AccountId], null, now));
        var adminBefore = new TaoGroupSigner(admin.SigningPublicKey, null);
        Check(TaoRetiredKeys.UnderCurrentKey(first, adminBefore) && !TaoRetiredKeys.Due(first, admin.AccountId, adminBefore), "a revision under the current key is not signed again");

        // The member leaves, then reissues its keys: a leave applied before stays, a new one needs the current key.
        var leave = TaoGroups.SignLeave(member, first.GroupId, first.Revision, now + 1);
        var (memberRotated, memberChain) = Reissue(member);
        using (memberRotated)
        {
            var memberNow = new TaoGroupSigner(TaoCore.ReadPublicIdentity(memberRotated).SigningPublicKey, memberChain);
            TaoGroupSigner? SignerOf(string id) => id == admin.AccountId ? adminBefore : id == memberId.AccountId ? memberNow : null;
            var wire = new TaoGroupWire(first.GroupId, true, false, first, [leave], null, 10);
            var (fresh, decision) = TaoGroups.Check(null, wire, null, SignerOf, null, admin.AccountId);
            Check(decision == "apply" && fresh is not null && fresh.Leaves.Count == 0, "a new leave under a retired key is not taken");
            var stored = fresh! with { Leaves = [leave] };
            var (again, _) = TaoGroups.Check(stored, wire, null, SignerOf, null, admin.AccountId);
            Check(again?.Leaves.Count == 1, "a leave applied before stays without a check");
            Check(!TaoGroups.VerifyLeaveCurrent(first.GroupId, leave, memberNow) && TaoGroups.VerifyLeave(first.GroupId, leave, memberNow),
                "the leave holds as history, not as new");
        }

        // The admin reissues its keys: its group's latest revision is due, and signed again it holds under the current key.
        var (adminRotated, adminChain) = Reissue(adminGenerated);
        using (adminRotated)
        {
            var adminNow = new TaoGroupSigner(TaoCore.ReadPublicIdentity(adminRotated).SigningPublicKey, adminChain);
            Check(TaoRetiredKeys.Due(first, admin.AccountId, adminNow), "the admin's revision under a retired key is due");
            Check(!TaoRetiredKeys.Due(first, "someone-else", adminNow), "only the admin signs its group again");
            var group = new TaoStoredGroup(first.GroupId, first, [], [new TaoGroupRevision(first, 1)], [], new(), [], [], true);
            var members = TaoRetiredKeys.GroupMembers(group)!;
            var signed = TaoGroups.SignAgain(adminRotated, first, now + 2, members);
            Check(signed.Revision == first.Revision + 1 && signed.Previous == TaoGroups.Hash(first) && signed.People.SequenceEqual(first.People)
                && signed.Title == first.Title, "signed again: the next revision with the same content");
            Check(TaoRetiredKeys.UnderCurrentKey(signed, adminNow) && !TaoRetiredKeys.Due(signed, admin.AccountId, adminNow), "signed again it holds under the current key");
            TaoGroupSigner? AdminOf(string id) => id == admin.AccountId ? adminNow : null;
            var (taken, takenDecision) = TaoGroups.Check(null, new TaoGroupWire(first.GroupId, true, false, signed, [], null, 20),
                new TaoGroupChain([new TaoGroupRevision(first, 1), new TaoGroupRevision(signed, 20)], []), AdminOf, null, memberId.AccountId);
            Check(takenDecision == "apply" && taken?.Document.Revision == 2, "a new device takes the group signed again");
            var (refused, refusedDecision) = TaoGroups.Check(null, new TaoGroupWire(first.GroupId, true, false, first, [], null, 1), null, AdminOf, null, memberId.AccountId);
            Check(refused is null && refusedDecision == "invalid", "a latest revision under a retired key is not taken as new");
        }
    }

    private static JsonDocument Vectors()
    {
        using var stream = typeof(TaoRetiredKeysTests).Assembly.GetManifestResourceStream("envelope_vectors.json")
            ?? throw new InvalidOperationException("envelope_vectors.json is not embedded.");
        return JsonDocument.Parse(stream);
    }

    /** <paramref name="generated"/> reissued: the new identity and the account's chain (one record). */
    private static (TaoIdentityHandle Identity, string Chain) Reissue(TaoIdentityHandle generated)
    {
        using var keyed = TaoCore.WithDeviceKey(generated);
        var devices = new JsonObject { ["devices"] = new JsonArray(), ["key_chain"] = new JsonArray() };
        var (rotated, body, _) = TaoCore.Rotate(keyed, devices.ToJsonString(), "win-1");
        using var parsed = JsonDocument.Parse(body);
        return (rotated, "[" + parsed.RootElement.GetProperty("rotation").GetRawText() + "]");
    }

    private static void Check(bool condition, string what)
    {
        if (!condition) throw new InvalidOperationException($"Retired keys failed: {what}.");
    }
}
