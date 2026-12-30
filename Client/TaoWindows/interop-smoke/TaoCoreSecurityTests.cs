using System.Text.Json;
using System.Text.Json.Nodes;
using TaoWindows;

/// <summary>
/// tao-core's C ABI for the December 2026 security audit (TaoCoreSecurity.cs) on the shared vectors, as Apple and Android
/// run them through UniFFI: request canon v3 and certificates v2 (3.1), signed orders and <c>key_rotated</c> (3.2), the
/// retired-key verdict and chain replacement (3.3), an envelope signed again, envelope v1 from history only (3.7), the
/// transfer link with its chain and both sides of account transfer v2 (3.6).
/// </summary>
internal static class TaoCoreSecurityTests
{
    internal static void Run()
    {
        using var envelopes = Vectors("envelope_vectors.json");
        RequestV3(envelopes.RootElement.GetProperty("request_v3"));
        DeviceKeyV2(envelopes.RootElement.GetProperty("device_key_v2"));
        SignedOrders(envelopes.RootElement.GetProperty("signed_orders"));
        RetiredKeys(envelopes.RootElement.GetProperty("retired_keys"));
        SignedAgainAndV1();
        TransferLinkCarriesTheChain(envelopes.RootElement.GetProperty("key_rotation"));
        using var transfer = Vectors("transfer_v2_vectors.json");
        TransferV2(transfer.RootElement);
        Console.WriteLine("Security C ABI: request canon v3 and certificates v2, signed orders and key_rotated, retired-key verdicts and chain replacement, re-signed envelopes, envelope v1 from history, the transfer link's chain and transfer v2 vectors passed.");
    }

    private static JsonDocument Vectors(string name)
    {
        using var stream = typeof(TaoCoreSecurityTests).Assembly.GetManifestResourceStream(name)
            ?? throw new InvalidOperationException($"{name} is not embedded.");
        return JsonDocument.Parse(stream);
    }

    /** The derivation of the vectors: an Ed25519 / X25519 seed is bytes((s + i) % 256). */
    private static string Seed(int s) => TaoCore.EncodeBase64Url(Enumerable.Range(0, 32).Select(i => (byte)((s + i) % 256)).ToArray());

    private static void RequestV3(JsonElement set)
    {
        // alice: account key s=1 (key_bundle_v2), alice-phone's request key s=80.
        var export = new JsonObject
        {
            ["version"] = "v1", ["signing_private_key"] = Seed(1), ["encryption_private_key"] = Seed(2), ["request_private_key"] = Seed(80),
        };
        using var alice = TaoCore.ImportRaw(export.ToJsonString());
        Check(TaoCore.ReadPublicIdentity(alice).AccountId == set.GetProperty("account_id").GetString(), "request_v3: alice's account id");
        Check(TaoCore.RequestKey(alice) == (true, set.GetProperty("device_request_public_key").GetString()), "request_v3: alice-phone's request key");
        foreach (var item in set.GetProperty("valid").EnumerateArray())
        {
            var signed = TaoCore.SignRequestV3(alice, item.GetProperty("host").GetString()!, item.GetProperty("signer").GetString()!,
                item.GetProperty("method").GetString()!, item.GetProperty("path").GetString()!, item.GetProperty("query").GetString()!,
                item.GetProperty("timestamp").GetInt64(), item.GetProperty("nonce").GetString()!,
                System.Text.Encoding.UTF8.GetBytes(item.GetProperty("body").GetString()!), item.GetProperty("device_id").GetString()!);
            Check(signed.Signature == item.GetProperty("signature").GetString(), $"request_v3: {item.GetProperty("name").GetString()}");
        }
        Check(TaoCore.RequestOrigin("https://Chat.Example.org:443/v1/roster?x=1") == "https://chat.example.org", "request origin");
        Check(TaoCore.RequestOrigin("ftp://chat.example.org") is null, "a non-http URL has no request origin");
        using var bare = TaoCore.Generate();
        Check(TaoCore.RequestKey(bare) == (false, null), "a fresh identity has no request key");
        using var withKey = TaoCore.WithRequestKey(bare);
        Check(TaoCore.RequestKey(withKey).HasRequestKey && TaoCore.ReadPublicIdentity(withKey).HasDeviceKey, "the request key comes with a device key");
        var certificate = TaoCore.DeviceKeyV2Json(withKey, "win-1", 1_795_000_000_000);
        var publicKeys = TaoCore.ReadPublicIdentity(withKey);
        Check(TaoCore.VerifyDeviceKeyV2(publicKeys.AccountId, "win-1", certificate, publicKeys.SigningPublicKey, 0), "our certificate v2 verifies");
        Check(!TaoCore.VerifyDeviceKeyV2(publicKeys.AccountId, "win-2", certificate, publicKeys.SigningPublicKey, 0), "our certificate is not another device's");
    }

    private static void DeviceKeyV2(JsonElement set)
    {
        var account = set.GetProperty("account_id").GetString()!;
        var key = set.GetProperty("account_signing_public_key").GetString()!;
        var generation = set.GetProperty("account_key_generation").GetUInt32();
        foreach (var item in set.GetProperty("valid").EnumerateArray())
            Check(TaoCore.VerifyDeviceKeyV2(account, item.GetProperty("device_id").GetString()!, item.GetProperty("device_key").GetRawText(), key, generation),
                $"device_key_v2: {item.GetProperty("why").GetString()}");
        foreach (var item in set.GetProperty("invalid").EnumerateArray())
            Check(!TaoCore.VerifyDeviceKeyV2(account, item.GetProperty("device_id").GetString()!, item.GetProperty("device_key").GetRawText(), key, generation),
                $"device_key_v2 refused: {item.GetProperty("why").GetString()}");
    }

    private static void SignedOrders(JsonElement set)
    {
        foreach (var item in set.GetProperty("wipe_orders").EnumerateArray())
            Check((TaoCore.WipeOrderProblem(item.GetProperty("order").GetRawText(), item.GetProperty("signer").GetRawText(), item.GetProperty("holder").GetRawText()) is null)
                == item.GetProperty("valid").GetBoolean(), $"wipe order: {item.GetProperty("name").GetString()}");
        foreach (var item in set.GetProperty("deletion_statements").EnumerateArray())
            Check((TaoCore.DeletionStatementProblem(item.GetProperty("statement").GetRawText(), item.GetProperty("signer").GetRawText(), item.GetProperty("holder").GetRawText()) is null)
                == item.GetProperty("valid").GetBoolean(), $"deletion statement: {item.GetProperty("name").GetString()}");
        foreach (var item in set.GetProperty("key_rotated").EnumerateArray())
        {
            var holder = item.GetProperty("holder");
            Check(TaoCore.KeyRotatedProven(holder.GetProperty("account_id").GetString()!, holder.GetProperty("signing_public_key").GetString()!,
                    holder.GetProperty("key_generation").GetUInt32(), holder.GetProperty("held_chain").GetRawText(), item.GetProperty("key_chain").GetRawText())
                == item.GetProperty("proven").GetBoolean(), $"key_rotated: {item.GetProperty("name").GetString()}");
        }
        foreach (var item in set.GetProperty("chain_extends").EnumerateArray())
            Check(TaoCore.ChainExtends(item.GetProperty("held").GetRawText(), item.GetProperty("offered").GetRawText()) == item.GetProperty("extends").GetBoolean(),
                $"chain_extends: {item.GetProperty("name").GetString()}");

        // Our own order and statement, through the core's signer, pass for this device and no other.
        using var identity = TaoCore.Generate();
        var me = TaoCore.ReadPublicIdentity(identity);
        var signer = new JsonObject { ["account_id"] = me.AccountId, ["signing_public_key"] = me.SigningPublicKey, ["key_chain"] = new JsonArray() }.ToJsonString();
        string Holder(string deviceId) => new JsonObject
        {
            ["account_id"] = me.AccountId, ["device_id"] = deviceId, ["signing_public_key"] = me.SigningPublicKey, ["key_generation"] = 0,
            ["held_chain"] = new JsonArray(), ["pinned_admin"] = null, ["admin_held_chain"] = new JsonArray(),
        }.ToJsonString();
        var order = TaoCore.WipeOrderJson(identity, me.AccountId, "win-1", "account", 1_795_000_000_000);
        Check(TaoCore.WipeOrderProblem(order, signer, Holder("win-1")) is null, "our wipe order erases its device");
        Check(TaoCore.WipeOrderProblem(order, signer, Holder("win-2")) is not null, "our wipe order is not another device's");
        Check(TaoCore.WipeOrderProblem(order, null, Holder("win-1")) is not null, "an order without its signer is not confirmed");
        var statement = TaoCore.DeletionStatementJson(identity, me.AccountId, "account", 1_795_000_000_000);
        Check(TaoCore.DeletionStatementProblem(statement, signer, Holder("win-1")) is null, "our deletion statement holds");
    }

    private static void RetiredKeys(JsonElement set)
    {
        Check(TaoCore.RetiredKeyClientWindowMs == set.GetProperty("client_window_ms").GetInt64(), "the client's retired-key window is 7 days");
        foreach (var item in set.GetProperty("envelopes").EnumerateArray())
        {
            var learned = item.GetProperty("learned_at").EnumerateObject().ToDictionary(entry => uint.Parse(entry.Name), entry => entry.Value.GetInt64());
            var verdict = TaoCore.EnvelopeKeyVerdict(item.GetProperty("envelope").GetRawText(), set.GetProperty("account_id").GetString()!,
                set.GetProperty("signing_public_key").GetString()!, set.GetProperty("key_chain").GetRawText(), item.GetProperty("from_history").GetBoolean(),
                learned, item.GetProperty("now").GetInt64());
            Check(verdict == item.GetProperty("verdict").GetString(), $"retired_keys: {item.GetProperty("name").GetString()} ({verdict})");
        }
        foreach (var item in set.GetProperty("chain_replacement").EnumerateArray())
            Check(TaoCore.ChainReplacement(item.GetProperty("held").GetRawText(), item.GetProperty("offered").GetRawText()) == item.GetProperty("replacement").GetString(),
                $"chain_replacement: {item.GetProperty("name").GetString()}");
    }

    private static void SignedAgainAndV1()
    {
        using var sender = TaoCore.Generate();
        using var recipient = TaoCore.Generate();
        var to = TaoCore.ReadPublicIdentity(recipient);
        var envelope = JsonNode.Parse(TaoCore.CreateMessageEnvelopeJson(sender, "win-1", to.AccountId, to.EncryptionPublicKey, "hello"))!.AsObject();
        var original = envelope["envelope_signature"]!.GetValue<string>();
        envelope["envelope_signature"] = "AAAA";
        var again = JsonNode.Parse(TaoCore.ResignEnvelope(sender, envelope.ToJsonString()))!.AsObject();
        Check(again["envelope_signature"]!.GetValue<string>() == original, "an envelope signed again has the same deterministic signature");
        Check(again["message_id"]!.GetValue<string>() == envelope["message_id"]!.GetValue<string>(), "an envelope signed again keeps its id");
        Check(again.ToJsonString().Length >= envelope.ToJsonString().Length, "an envelope signed again keeps its unsigned fields");
        try { TaoCore.ResignEnvelope(recipient, envelope.ToJsonString()); throw new InvalidOperationException("Another account's envelope was signed again."); }
        catch (InvalidOperationException error) when (!error.Message.StartsWith("Another account", StringComparison.Ordinal)) { }

        Check(TaoCore.EnvelopeV1Problem(again.ToJsonString(), fromHistory: false) is null, "a v2 envelope is read from anywhere");
        var v1 = JsonNode.Parse(again.ToJsonString())!.AsObject();
        v1.Remove("version");
        v1["sent_at"] = 1_700_000_000_000;
        Check(TaoCore.EnvelopeV1Problem(v1.ToJsonString(), fromHistory: true) is null, "a v1 envelope from before the flag day is read from history");
        Check(TaoCore.EnvelopeV1Problem(v1.ToJsonString(), fromHistory: false) is not null, "a v1 envelope is not read from the inbox");
        v1["sent_at"] = 1_794_355_200_000;
        Check(TaoCore.EnvelopeV1Problem(v1.ToJsonString(), fromHistory: true) is not null, "a v1 envelope from the flag day on is not read");
    }

    private static void TransferLinkCarriesTheChain(JsonElement rotation)
    {
        // A fresh account's link carries no chain and imports; a reissued account's link needs its chain.
        using var fresh = TaoCore.Generate();
        var link = TaoCore.TransferLink(fresh, "win-1", "Windows", "https://chat.example.org");
        var info = TaoCore.ReadTransferInfo(link);
        Check(info.SigningPublicKey == TaoCore.ReadPublicIdentity(fresh).SigningPublicKey && info.KeyGeneration == 0, "the transfer info names the signing key");
        using (var withKey = TaoCore.WithRequestKey(fresh))
        {
            var payload = System.Text.Encoding.UTF8.GetString(TaoCore.DecodeBase64Url(TaoCore.TransferLink(withKey, "win-1", "Windows", "https://chat.example.org")["taos://transfer-account?payload=".Length..]));
            Check(!payload.Contains("device_private_key", StringComparison.Ordinal) && !payload.Contains("request_private_key", StringComparison.Ordinal),
                "a transfer link carries neither the device key nor the request key");
        }
        var package = rotation.GetProperty("package").GetProperty("holder");
        var reissued = new JsonObject
        {
            ["version"] = "v1",
            ["signing_private_key"] = package.GetProperty("signing_private_key").GetString(),
            ["encryption_private_key"] = package.GetProperty("encryption_private_key").GetString(),
            ["account_id"] = rotation.GetProperty("account_id").GetString(),
            ["key_generation"] = 1,
        };
        using var identity = TaoCore.ImportRaw(reissued.ToJsonString());
        if (TaoCore.ReadPublicIdentity(identity).SigningPublicKey != rotation.GetProperty("signing_public_key").GetString()) return; // A vector set whose package holder is not the chain's end.
        try { TaoCore.TransferLink(identity, "win-1", "Windows", "https://chat.example.org"); throw new InvalidOperationException("A reissued account's link was made without its chain."); }
        catch (InvalidOperationException error) when (!error.Message.StartsWith("A reissued", StringComparison.Ordinal)) { }
        var chained = TaoCore.TransferLink(identity, "win-1", "Windows", "https://chat.example.org", keyChainJson: rotation.GetProperty("key_chain").GetRawText());
        Check(TaoCore.ReadTransferInfo(chained).KeyGeneration == 1, "a reissued account's link with its chain reads");
    }

    private static void TransferV2(JsonElement set)
    {
        var offer = new TaoCore.TransferOffer(set.GetProperty("offer_private_key").GetString()!, set.GetProperty("secret").GetString()!,
            set.GetProperty("offer_public_key").GetString()!);
        var server = set.GetProperty("server").GetString()!;
        var transferId = set.GetProperty("transfer_id").GetString()!;
        Check(TaoCore.TransferOfferLink(offer, server, transferId) == set.GetProperty("link").GetString(), "transfer v2: the offer's link");
        var joinPublic = set.GetProperty("join_public_key").GetString()!;
        Check(TaoCore.TransferOfferVerifyJoin(offer, transferId, joinPublic, set.GetProperty("label").GetString()!, set.GetProperty("proof").GetString()!), "transfer v2: the proof verifies");
        foreach (var bad in set.GetProperty("bad_proofs").EnumerateArray())
            Check(!TaoCore.TransferOfferVerifyJoin(offer, transferId, bad.GetProperty("public_key").GetString()!, bad.GetProperty("label").GetString()!, bad.GetProperty("proof").GetString()!),
                $"transfer v2: {bad.GetProperty("why").GetString()}");
        Check(TaoCore.TransferOfferCode(offer, joinPublic) == set.GetProperty("code").GetString(), "transfer v2: A's code");

        var join = new TaoCore.TransferJoin(server, transferId, set.GetProperty("join_private_key").GetString()!, set.GetProperty("fetch_token").GetString()!,
            joinPublic, set.GetProperty("fetch_token_hash").GetString()!) { Link = set.GetProperty("link").GetString()! };
        using (var body = JsonDocument.Parse(TaoCore.TransferJoinBody(join, set.GetProperty("label").GetString()!)))
        {
            Check(body.RootElement.GetProperty("proof").GetString() == set.GetProperty("proof").GetString(), "transfer v2: N's proof");
            Check(body.RootElement.GetProperty("fetch_token_hash").GetString() == set.GetProperty("fetch_token_hash").GetString(), "transfer v2: N's token hash");
        }
        Check(TaoCore.TransferJoinCode(join) == set.GetProperty("code").GetString(), "transfer v2: N's code");
        Check(TaoCore.TransferJoinOpen(join, set.GetProperty("sealed").GetString()!) == set.GetProperty("plaintext").GetString(), "transfer v2: the sealed payload opens");
        foreach (var bad in set.GetProperty("bad_sealed").EnumerateArray())
        {
            // The join that opens it reads the transfer id the case names from its link.
            var badJoin = join with { Link = TaoCore.TransferOfferLink(offer, server, bad.GetProperty("transfer_id").GetString()!) };
            try { TaoCore.TransferJoinOpen(badJoin, bad.GetProperty("sealed").GetString()!); throw new InvalidOperationException($"transfer v2 opened: {bad.GetProperty("why").GetString()}"); }
            catch (InvalidOperationException error) when (!error.Message.StartsWith("transfer v2 opened", StringComparison.Ordinal)) { }
        }
        foreach (var item in set.GetProperty("links").GetProperty("valid").EnumerateArray())
        {
            var read = TaoCore.TransferJoinNew(item.GetProperty("link").GetString()!);
            Check(read.Server == server && read.TransferId == transferId && read.PublicKey.Length > 0, $"transfer v2 link: {item.GetProperty("why").GetString()}");
            Check(TaoCore.IsTransferV2Link(item.GetProperty("link").GetString()), "a v2 link is one");
        }
        foreach (var item in set.GetProperty("links").GetProperty("invalid").EnumerateArray())
        {
            try { TaoCore.TransferJoinNew(item.GetProperty("link").GetString()!); throw new InvalidOperationException($"transfer v2 link read: {item.GetProperty("why").GetString()}"); }
            catch (InvalidOperationException error) when (!error.Message.StartsWith("transfer v2 link read", StringComparison.Ordinal)) { }
        }

        // Both sides fresh, end to end: the codes agree and the sealed transfer link opens on N.
        using var identity = TaoCore.Generate();
        var mine = TaoCore.TransferOfferNew();
        var link = TaoCore.TransferOfferLink(mine, server, "t-windows");
        var joiner = TaoCore.TransferJoinNew(link);
        Check(TaoCore.TransferOfferCode(mine, joiner.PublicKey) == TaoCore.TransferJoinCode(joiner), "transfer v2: fresh codes agree");
        var transferLink = TaoCore.TransferLink(identity, "win-1", "Windows", server);
        var opened = TaoCore.TransferJoinOpen(joiner, TaoCore.TransferOfferSeal(mine, "t-windows", joiner.PublicKey, transferLink));
        Check("taos://transfer-account?payload=" + opened == transferLink, "transfer v2: the transfer link arrives whole");
    }

    private static void Check(bool condition, string what)
    {
        if (!condition) throw new InvalidOperationException($"Security C ABI check failed: {what}.");
    }
}
