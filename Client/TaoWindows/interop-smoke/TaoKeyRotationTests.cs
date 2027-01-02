using System.Text.Json;
using System.Text.Json.Nodes;
using TaoWindows;

/// <summary>
/// docs/protocol.md "Key rotation and device keys" through the core's C ABI and this client's checks, on the shared
/// vectors (<c>key_rotation</c>): the chain holds and the broken ones do not, the chain registry makes the envelope
/// check accept a retired key only for what it signed in time, the vector package moves its device to the new keys,
/// two devices reissue in turn, and a transfer link never carries the device key.
/// </summary>
internal static class TaoKeyRotationTests
{
    private static readonly JsonSerializerOptions Options = new() { PropertyNameCaseInsensitive = true };

    internal static void Run()
    {
        using var stream = typeof(TaoKeyRotationTests).Assembly.GetManifestResourceStream("envelope_vectors.json")
            ?? throw new InvalidOperationException("The envelope vectors are not embedded.");
        using var vectors = JsonDocument.Parse(stream);
        var rotation = vectors.RootElement.GetProperty("key_rotation");
        var account = rotation.GetProperty("account_id").GetString()!;
        var chain = rotation.GetProperty("key_chain").GetRawText();
        var current = rotation.GetProperty("signing_public_key").GetString()!;
        Check(TaoCore.VerifyKeyChain(account, chain, current, rotation.GetProperty("encryption_public_key").GetString()), "The vector chain holds");
        foreach (var broken in rotation.GetProperty("invalid_chains").EnumerateArray())
            Check(!TaoCore.VerifyKeyChain(broken.GetProperty("account_id").GetString()!, broken.GetProperty("key_chain").GetRawText(),
                    broken.GetProperty("signing_public_key").GetString()!, broken.GetProperty("encryption_public_key").GetString()),
                $"{broken.GetProperty("why").GetString()} does not hold");
        Check(TaoCore.KeyChainSigningKeys(chain, current).SequenceEqual(rotation.GetProperty("signing_keys").EnumerateArray()
            .Select(item => item.GetProperty("key").GetString()!)), "The chain's signing keys match");

        TaoKeyChains.Clear();
        TaoKeyChains.Register(account, chain);
        Check(TaoKeyChains.Chain(account) is not null, "A chain that holds is kept");
        var first = rotation.GetProperty("keys").GetProperty("first").GetProperty("signing_public_key").GetString()!;
        Check(!TaoKeyChains.NeedsLookup(account, current) && !TaoKeyChains.NeedsLookup(account, first), "The chain names its keys");
        foreach (var item in rotation.GetProperty("envelopes").EnumerateArray())
        {
            var envelope = item.GetProperty("envelope").Deserialize<MessageEnvelope>(Options)!;
            var verified = TaoEnvelopeVerification.Check(envelope, current).Verdict == TaoEnvelopeVerification.Verdict.Verified;
            Check(verified == item.GetProperty("valid").GetBoolean(), $"{item.GetProperty("why").GetString()}");
        }
        TaoKeyChains.Clear();

        // The vector package, taken by the device it was sealed for.
        var package = rotation.GetProperty("package");
        var holder = package.GetProperty("holder");
        var export = new JsonObject
        {
            ["version"] = "v1",
            ["signing_private_key"] = holder.GetProperty("signing_private_key").GetString(),
            ["encryption_private_key"] = holder.GetProperty("encryption_private_key").GetString(),
            ["account_id"] = account,
            ["key_generation"] = 1,
            ["previous_encryption_private_keys"] = JsonNode.Parse(holder.GetProperty("previous_encryption_private_keys").GetRawText()),
            ["device_private_key"] = package.GetProperty("device_private_key").GetString(),
        };
        using (var mac = TaoCore.ImportRaw(export.ToJsonString()))
        using (var installed = TaoCore.InstallKeyPackage(mac, package.GetProperty("response").GetRawText(), "alice-mac"))
        {
            var own = TaoCore.ReadPublicIdentity(installed);
            Check(own.AccountId == account && own.SigningPublicKey == current && own.KeyGeneration == 2 && own.HasDeviceKey,
                "The package moves alice-mac to the second generation");
            var thrown = false;
            try { TaoCore.InstallKeyPackage(mac, package.GetProperty("response").GetRawText(), "alice-phone").Dispose(); }
            catch (InvalidOperationException) { thrown = true; }
            Check(thrown, "Another device's id does not open the package");
        }

        // Two devices of one new account: the first reissues, the other takes the package.
        using var generated = TaoCore.Generate();
        using var macKeyed = TaoCore.WithDeviceKey(generated);
        using var phoneKeyed = TaoCore.WithDeviceKey(generated);
        var devices = new JsonObject
        {
            ["devices"] = new JsonArray(
                new JsonObject { ["device_id"] = "phone", ["wipe"] = null, ["device_key"] = JsonNode.Parse(TaoCore.DeviceKeyJson(phoneKeyed, "phone")) },
                new JsonObject { ["device_id"] = "old", ["wipe"] = null, ["device_key"] = null }),
            ["key_chain"] = new JsonArray(),
        };
        Check(TaoCore.RotationLeavesOut(macKeyed, devices.ToJsonString(), "mac").SequenceEqual(["old"]), "The device left out is named before the keys change");
        var (rotated, body, leftOut) = TaoCore.Rotate(macKeyed, devices.ToJsonString(), "mac");
        using (rotated)
        {
            Check(leftOut.SequenceEqual(["old"]), "A device without a key is left out");
            using var parsed = JsonDocument.Parse(body);
            var response = new JsonObject
            {
                ["key_generation"] = 1,
                ["package"] = parsed.RootElement.GetProperty("packages")[0].GetProperty("package").GetString(),
                ["key_chain"] = new JsonArray(JsonNode.Parse(parsed.RootElement.GetProperty("rotation").GetRawText())),
            };
            using var phoneNow = TaoCore.InstallKeyPackage(phoneKeyed, response.ToJsonString(), "phone");
            Check(TaoCore.ReadPublicIdentity(phoneNow).SigningPublicKey == TaoCore.ReadPublicIdentity(rotated).SigningPublicKey,
                "The phone takes the mac's new keys");
            Check(TaoCore.ReadPublicIdentity(phoneNow).AccountId == TaoCore.ReadPublicIdentity(generated).AccountId, "The account id stays");
        }

        // A transfer link carries the account, never this PC's device key.
        var link = TaoCore.TransferLink(macKeyed, "new", "Windows", "https://chat.example.org");
        var payload = DecodeText(link["taos://transfer-account?payload=".Length..]);
        Check(!payload.Contains("device_private_key"), "A transfer link carries no device key");
        using var moved = TaoCore.ImportTransfer(link);
        Check(!TaoCore.ReadPublicIdentity(moved).HasDeviceKey, "The importer has no device key of the sender's");
        Console.WriteLine("Key rotation: the chain and its forgeries, retired keys in time only, the vector package, two devices reissuing and a transfer without the device key passed.");
    }

    private static string DecodeText(string base64Url) => System.Text.Encoding.UTF8.GetString(TaoCore.DecodeBase64Url(base64Url));

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
