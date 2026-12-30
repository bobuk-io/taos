using System.Text.Json;
using System.Text.Json.Nodes;
using TaoWindows;

internal static class TaoKeyPinningTests
{
    internal static void Run(TaoIdentityHandle identity, PublicIdentity own)
    {
        var bundle = TaoCore.KeyBundle(identity, 1000);
        Check(TaoKeyPinning.Check(own.AccountId, own.SigningPublicKey, own.EncryptionPublicKey, bundle) == TaoKeyPinning.Verdict.Verified, "Rust signed bundle verifies");
        Check(TaoKeyPinning.Decide(null, "forged-account", own.SigningPublicKey, own.EncryptionPublicKey, null, 1)
            is TaoKeyPinning.Decision.Refuse, "First use cannot accept a key naming another account");
        var pinned = new TaoContact(own.AccountId, "Peer", own.EncryptionPublicKey, own.SigningPublicKey, "person", KeyBundle: bundle);
        var raw = JsonNode.Parse(TaoCore.ExportRaw(identity))!.AsObject();
        raw["encryption_private_key"] = Convert.ToBase64String(Enumerable.Repeat((byte)42, 32).ToArray()).TrimEnd('=').Replace('+', '-').Replace('/', '_');
        using var rotated = TaoCore.ImportRaw(raw.ToJsonString());
        var next = TaoCore.ReadPublicIdentity(rotated);
        Check(next.AccountId == own.AccountId && next.EncryptionPublicKey != own.EncryptionPublicKey, "Rotation keeps signing account");
        Check(TaoKeyPinning.Decide(pinned, next.AccountId, next.SigningPublicKey, next.EncryptionPublicKey, null, 2)
            is TaoKeyPinning.Decision.Hold, "Unsigned encryption change pauses sending");
        Check(TaoKeyPinning.Decide(pinned, next.AccountId, next.SigningPublicKey, next.EncryptionPublicKey, TaoCore.KeyBundle(rotated, 2000), 2)
            is TaoKeyPinning.Decision.Apply, "Signed newer rotation applies");
        Check(TaoKeyPinning.Decide(pinned, next.AccountId, next.SigningPublicKey, next.EncryptionPublicKey, TaoCore.KeyBundle(rotated, 500), 2)
            is TaoKeyPinning.Decision.Hold, "Older signed rotation stays aside");
        Check(TaoKeyPinning.Decide(pinned, next.AccountId, next.SigningPublicKey, next.EncryptionPublicKey, bundle, 2)
            is TaoKeyPinning.Decision.Refuse, "Bundle cannot authenticate a different encryption key");
        Console.WriteLine("Native key binding, bundle signature, unsigned change pause and monotonic signed key rotation passed.");
    }
    internal static async Task RunPersistenceAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        PublicIdentity Alternate(byte value)
        {
            var raw = JsonNode.Parse(TaoCore.ExportRaw(identity))!.AsObject();
            raw["encryption_private_key"] = Convert.ToBase64String(Enumerable.Repeat(value, 32).ToArray()).TrimEnd('=').Replace('+', '-').Replace('/', '_');
            using var alternate = TaoCore.ImportRaw(raw.ToJsonString());
            return TaoCore.ReadPublicIdentity(alternate);
        }
        var path = Path.Combine(Path.GetTempPath(), "tao-pin-race-" + Guid.NewGuid().ToString("N") + ".db");
        try
        {
            var store = new TaoLocalStore(path); await store.InitializeAsync();
            var contact = new TaoContact(own.AccountId, "Peer", own.EncryptionPublicKey, own.SigningPublicKey, "person", KeyBundle: TaoCore.KeyBundle(identity, 1000));
            await store.ReplaceRosterAsync([contact], []); await store.SetKeysVerifiedAsync(own.AccountId, true);
            var first = Alternate(42); var second = Alternate(43);
            await store.ReplaceRosterAsync([contact with { EncryptionPublicKey = first.EncryptionPublicKey, KeyBundle = null }], []);
            var expected = (await store.GetContactsAsync()).Single().PendingKeys!;
            await store.ReplaceRosterAsync([contact with { EncryptionPublicKey = second.EncryptionPublicKey, KeyBundle = null }], []);
            await store.AcceptPendingKeysAsync(own.AccountId, expected: expected);
            Check((await store.GetContactsAsync()).Single().EncryptionPublicKey == own.EncryptionPublicKey, "Accept cannot silently approve a newer offered key than the person saw");
            var current = (await store.GetContactsAsync()).Single().PendingKeys!;
            await store.ReplaceRosterAsync([contact with { EncryptionPublicKey = second.EncryptionPublicKey, KeyBundle = null }], []);
            await store.AcceptPendingKeysAsync(own.AccountId, expected: current);
            var accepted = (await store.GetContactsAsync()).Single();
            Check(accepted.EncryptionPublicKey == second.EncryptionPublicKey && accepted.PendingKeys is null && accepted.KeysVerifiedAt is null,
                "An explicitly accepted key clears the pending/verified flags, even if a refresh only changed seen_at");
        }
        finally { Microsoft.Data.Sqlite.SqliteConnection.ClearAllPools(); File.Delete(path); }
        Console.WriteLine("Persisted key pin acceptance is bound to the displayed offer and clears verification atomically.");
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
