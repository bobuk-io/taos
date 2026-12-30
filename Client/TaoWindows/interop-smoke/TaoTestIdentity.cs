using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using TaoWindows;

/// <summary>Real, deterministic Rust identities for persistence fixtures; never bypass key validation.</summary>
internal static class TaoTestIdentity
{
    internal static PublicIdentity Public(string name)
    {
        static string Seed(string value) => Convert.ToBase64String(SHA256.HashData(Encoding.UTF8.GetBytes(value)))
            .TrimEnd('=').Replace('+', '-').Replace('/', '_');
        using var identity = TaoCore.ImportRaw(JsonSerializer.Serialize(new
        {
            version = "v1",
            signing_private_key = Seed(name + ":signing"),
            encryption_private_key = Seed(name + ":encryption")
        }));
        return TaoCore.ReadPublicIdentity(identity);
    }

    /// <summary>The deterministic identity itself, to sign with; the caller disposes of it.</summary>
    internal static TaoIdentityHandle Handle(string name)
    {
        static string Seed(string value) => Convert.ToBase64String(SHA256.HashData(Encoding.UTF8.GetBytes(value)))
            .TrimEnd('=').Replace('+', '-').Replace('/', '_');
        return TaoCore.ImportRaw(JsonSerializer.Serialize(new
        {
            version = "v1",
            signing_private_key = Seed(name + ":signing"),
            encryption_private_key = Seed(name + ":encryption")
        }));
    }

    internal static TaoContact Contact(string name, string displayName) => Contact(Public(name), displayName);
    internal static TaoContact Contact(PublicIdentity identity, string displayName) =>
        new(identity.AccountId, displayName, identity.EncryptionPublicKey, identity.SigningPublicKey, "person");
}
