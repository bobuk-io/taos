using System.Text.Json;
using TaoWindows;

/// <summary>
/// docs/group-chats.md §6.7 against a real broker, when TAO_GROUP_E2E_URL names one (a loopback address, e.g. through an SSH
/// tunnel to a broker started with TAO_ADMIN_ACCOUNT_ID set to TAO_GROUP_E2E_ADMIN's account): the admin makes a group,
/// a member reads and checks it and writes to it, another receives the copy, checks its signature, route and author and
/// reads its group file, leaves, its copy is then refused, and the admin's clean-up revision drops it. Skipped otherwise.
/// </summary>
internal static class TaoGroupBrokerTests
{
    internal static async Task RunAsync()
    {
        var url = Environment.GetEnvironmentVariable("TAO_GROUP_E2E_URL");
        var adminExport = Environment.GetEnvironmentVariable("TAO_GROUP_E2E_ADMIN");
        if (string.IsNullOrEmpty(url) || string.IsNullOrEmpty(adminExport))
        {
            Console.WriteLine("Groups against a real broker: skipped (TAO_GROUP_E2E_URL is not set).");
            return;
        }
        using var adminHandle = TaoCore.ImportRaw(adminExport);
        using var annaHandle = TaoCore.Generate();
        using var borisHandle = TaoCore.Generate();
        var admin = TaoCore.ReadPublicIdentity(adminHandle);
        var anna = TaoCore.ReadPublicIdentity(annaHandle);
        var boris = TaoCore.ReadPublicIdentity(borisHandle);
        using var adminServer = new TaoServerClient(url, adminHandle, "admin-pc", new BrokerClock(adminHandle, "admin-pc"));
        using var annaServer = new TaoServerClient(url, annaHandle, "anna-pc", new BrokerClock(annaHandle, "anna-pc"));
        using var borisServer = new TaoServerClient(url, borisHandle, "boris-pc", new BrokerClock(borisHandle, "boris-pc"));
        foreach (var (server, name) in new[] { (adminServer, "Admin"), (annaServer, "Anna"), (borisServer, "Boris") })
        {
            // The broker is invite-only: whoever runs this makes one invitation for every account.
            await server.RegisterAccountAsync(name, Environment.GetEnvironmentVariable("TAO_GROUP_E2E_INVITE"));
            await server.RegisterDeviceAsync(name + "'s PC");
        }
        Check((await annaServer.GetCapabilitiesAsync()).Contains(TaoGroups.Capability), "the broker lists groups");
        long Now() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

        // The admin makes the group; every member reads and checks it with the shared code.
        var first = TaoGroups.Sign(adminHandle, TaoGroups.First(admin.AccountId, "Windows e2e", [admin.AccountId, anna.AccountId, boris.AccountId], null, Now()));
        var created = await adminServer.PutGroupAsync(first);
        Check(created.Document.Revision == 1 && created.Member && created.Document.Signature == first.Signature, "PUT makes the group");
        var groupId = first.GroupId;
        async Task<(TaoStoredGroup Group, TaoGroupsAnswer Answer)> ReadAsync(TaoServerClient server, PublicIdentity own, TaoStoredGroup? stored)
        {
            var answer = await server.GetGroupsAsync();
            var wire = (answer.Groups ?? []).Single(group => group.GroupId == groupId);
            var chain = await server.GetGroupRevisionsAsync(groupId);
            var signers = (wire.Members ?? []).Where(member => member.SigningPublicKey is not null)
                .ToDictionary(member => member.AccountId, member => new TaoGroupSigner(member.SigningPublicKey!, null));
            if (answer.Admin is { SigningPublicKey: { } adminKey }) signers[answer.Admin.AccountId] = new(adminKey, null);
            signers[own.AccountId] = new(own.SigningPublicKey, null);
            signers.TryAdd(boris.AccountId, new(boris.SigningPublicKey, null)); // A leaver the hint no longer names: its account.
            var (group, decision) = TaoGroups.Check(stored, wire, chain, id => signers.GetValueOrDefault(id), admin.AccountId, own.AccountId);
            Check(group is not null && decision is "apply" or "same", $"the broker's group checks ({decision})");
            return (group!, answer);
        }
        var (annaGroup, annaAnswer) = await ReadAsync(annaServer, anna, null);
        Check(!annaAnswer.Manager && annaAnswer.Admin?.AccountId == admin.AccountId && annaGroup.Member && annaGroup.Revisions.Count == 1, "a member reads its group");
        var (adminGroup, adminAnswer) = await ReadAsync(adminServer, admin, null);
        Check(adminAnswer.Manager, "the admin manages groups");

        // Anna writes: a copy for every person of the checked document, herself included.
        IReadOnlyList<TaoGroupRecipient> Recipients(TaoStoredGroup group, PublicIdentity own) => TaoGroups.Recipients(group.Membership, own.AccountId, false)
            .Select(id => new TaoGroupRecipient(id, new[] { admin, anna, boris }.Single(account => account.AccountId == id).EncryptionPublicKey)).ToList();
        string Message(string id, string text) => TaoGroups.Payload(JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-message", client_message_id = id, text }), groupId);
        // docs/protocol.md "The chat's revision in a payload": the copies name the revision Anna applied.
        var stamped = TaoChatRevisions.Stamp(new TaoGroupPending(groupId, Message("w1", "Hello from Windows"), null, false, [], [], true), TaoChatRevisions.Of(annaGroup.Document));
        var plan = TaoGroups.Prepare(stamped, Recipients(annaGroup, anna), null, annaHandle, "anna-pc", anna.AccountId);
        var sent = await annaServer.SendGroupCopiesAsync(groupId, plan.Copies);
        Check(sent.Accepted.Count == 3 && sent.Rejected.Count == 0 && sent.MissingAccountIds.Count == 0, "every member's copy is accepted");
        Check((await annaServer.SendGroupCopiesAsync(groupId, plan.Copies)).Accepted.Count == 3, "the same copies again are idempotent");

        // Boris receives it: signed by Anna, routed to the group by both marks, its author a member at its sequence.
        var (borisGroup, _) = await ReadAsync(borisServer, boris, null);
        var copy = (await borisServer.GetInboxAsync()).Messages.Select(item => item.Envelope).Single(envelope => envelope.ChatId == groupId);
        Check(TaoEnvelopeVerification.Check(copy, anna.SigningPublicKey).Verdict == TaoEnvelopeVerification.Verdict.Verified, "the copy verifies under its author's key");
        var text = TaoCore.DecryptText(borisHandle, copy);
        Check(TaoGroups.RouteOf(copy.ChatId, text) == ("group", groupId) && text.Contains("Hello from Windows"), "the copy routes to the group");
        Check(copy.ServerSequence is { } sequence && TaoGroups.Admits(borisGroup, anna.AccountId, boris.AccountId, sequence), "its author was a member when it was stored");
        Check(TaoChatRevisions.Read(text) == TaoChatRevisions.Of(borisGroup.Document) && TaoChatRevisions.Of(borisGroup.Document)!.Revision == 1
            && TaoChatRevisions.Verdict(borisGroup, anna.AccountId, TaoChatRevisions.Read(text), copy.SentAt) == TaoChatRevisions.Accept,
            "the copy names revision 1, and the receiver accepts its author by it");
        await borisServer.AcknowledgeMessagesAsync([copy.MessageId]);

        // A group file, once for everyone.
        var bytes = System.Security.Cryptography.RandomNumberGenerator.GetBytes(4096);
        var blob = await annaServer.UploadFileAsync(groupId, bytes, raw: true);
        Check(TaoBlobCrypto.Decrypt(blob, await borisServer.FetchFileAsync(blob)).SequenceEqual(bytes), "a member reads the group file");

        // Boris leaves: Anna sees the statement, a copy sealed for him is refused, the admin's client drops him.
        await borisServer.LeaveGroupAsync(TaoGroups.SignLeave(borisHandle, groupId, 1, Now()));
        (annaGroup, _) = await ReadAsync(annaServer, anna, annaGroup);
        Check(annaGroup.Leaves.Any(leave => leave.AccountId == boris.AccountId) && !annaGroup.Membership.Members.Contains(boris.AccountId)
            && annaGroup.LeaveRecords.Single().AfterSequence >= copy.ServerSequence, "the leave is checked and in force after his copies");
        var stale = TaoGroups.Prepare(new(groupId, Message("w2", "Still there?"), null, false, [], [], true), Recipients(adminGroup, anna), null, annaHandle, "anna-pc", anna.AccountId);
        var refused = await annaServer.SendGroupCopiesAsync(groupId, stale.Copies);
        Check(refused.Rejected.Any(rejected => rejected.RecipientAccountId == boris.AccountId) && TaoWe.MembershipChanged(refused) && refused.Accepted.Count == 2,
            "a copy for the leaver is refused, the others go");
        (adminGroup, _) = await ReadAsync(adminServer, admin, adminGroup);
        var annaAtFirst = annaGroup;
        var cleanup = TaoGroups.Cleanup(adminGroup, Now());
        Check(cleanup is not null, "the admin's client has a revision to issue");
        var second = await adminServer.PutGroupAsync(TaoGroups.Sign(adminHandle, cleanup!));
        Check(second.Document.Revision == 2 && !second.Document.People.Contains(boris.AccountId), "the clean-up revision drops the leaver");
        (annaGroup, _) = await ReadAsync(annaServer, anna, annaGroup);
        Check(annaGroup.Document.Revision == 2 && TaoGroups.SystemLines(annaGroup, annaGroup.NameOf).Any(line => line.Text == TaoText.Get("group_sys_left", "Boris")),
            "the member sees revision 2 and Boris's leave as a system line");
        (borisGroup, _) = await ReadAsync(borisServer, boris, borisGroup);
        Check(!borisGroup.Member && borisGroup.Left, "the leaver's own devices see it left");

        // docs/protocol.md "The chat's revision in a payload": Anna writes under revision 2; the admin takes it by that
        // revision; a copy from Boris naming revision 1, which he left, is a removed member's; a device still at revision 1
        // keeps a copy naming 2 aside.
        var third = TaoChatRevisions.Stamp(new TaoGroupPending(groupId, Message("w3", "Under revision 2"), null, false, [], [], true), TaoChatRevisions.Of(annaGroup.Document));
        var sentThird = await annaServer.SendGroupCopiesAsync(groupId, TaoGroups.Prepare(third, Recipients(annaGroup, anna), null, annaHandle, "anna-pc", anna.AccountId).Copies);
        Check(sentThird.Accepted.Count == 2 && sentThird.Rejected.Count == 0, "revision 2's copies go to its two people");
        (adminGroup, _) = await ReadAsync(adminServer, admin, adminGroup);
        var underTwo = (await adminServer.GetInboxAsync()).Messages.Select(item => item.Envelope).Where(envelope => envelope.ChatId == groupId)
            .Select(envelope => (Envelope: envelope, Text: TaoCore.DecryptText(adminHandle, envelope))).Single(item => item.Text.Contains("Under revision 2"));
        Check(TaoChatRevisions.Read(underTwo.Text)?.Revision == 2
            && TaoChatRevisions.Verdict(adminGroup, anna.AccountId, TaoChatRevisions.Read(underTwo.Text), underTwo.Envelope.SentAt) == TaoChatRevisions.Accept,
            "the admin accepts Anna's copy by revision 2");
        Check(TaoChatRevisions.Verdict(adminGroup, boris.AccountId, TaoChatRevisions.Of(first), Now()) == TaoChatRevisions.Removed, "a leaver's copy from revision 1 is a removed member's");
        Check(TaoChatRevisions.Verdict(annaAtFirst, anna.AccountId, TaoChatRevisions.Read(underTwo.Text), Now()) == TaoChatRevisions.Hold, "a device still at revision 1 holds it");
        Console.WriteLine("Groups against a real broker: the admin's group, a member's copies, the author check, chat_revision on the copies (accept, removed, hold), a group file, leaving and the admin's clean-up passed.");
    }

    /**
     * The build host's clock may be hours off the broker's (a VM keeping local time); the broker takes a request signed
     * within five minutes of its own clock. This test-only handler signs every request again at the broker's time, read
     * from the Date header of the first answer. The client's code is unchanged.
     */
    private sealed class BrokerClock(TaoIdentityHandle identity, string deviceId) : DelegatingHandler(new HttpClientHandler())
    {
        private static TimeSpan? _offset;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            if (_offset is null)
            {
                using var probe = await base.SendAsync(new HttpRequestMessage(HttpMethod.Get, new Uri(request.RequestUri!, "/v1/server-info")), cancellationToken);
                _offset = (probe.Headers.Date ?? DateTimeOffset.UtcNow) - DateTimeOffset.UtcNow;
            }
            if (request.Headers.TryGetValues("x-tao-nonce", out var nonces) && Math.Abs(_offset.Value.TotalSeconds) > 60)
            {
                var body = request.Content is null ? [] : await request.Content.ReadAsByteArrayAsync(cancellationToken);
                var timestamp = (DateTimeOffset.UtcNow + _offset.Value).ToUnixTimeSeconds();
                var signed = TaoCore.SignRequest(identity, request.Method.Method, request.RequestUri!.AbsolutePath, timestamp, nonces.Single(), body, deviceId);
                request.Headers.Remove("x-tao-timestamp");
                request.Headers.Remove("x-tao-signature");
                // Re-signed v1 (the account's, as these devices are not bound): the v2/v3 canon headers go.
                request.Headers.Remove("x-tao-signature-version");
                request.Headers.Remove("x-tao-signer");
                request.Headers.Remove("x-tao-host");
                request.Headers.TryAddWithoutValidation("x-tao-timestamp", signed.Timestamp.ToString());
                request.Headers.TryAddWithoutValidation("x-tao-signature", signed.Signature);
            }
            return await base.SendAsync(request, cancellationToken);
        }
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Groups against a real broker: " + message); }
}
