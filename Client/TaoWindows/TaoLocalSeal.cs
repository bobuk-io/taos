using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;

namespace TaoWindows;

/// <summary>A sealed value did not open: the store key is not the one it was sealed with, or the bytes were changed.</summary>
internal sealed class TaoLocalSealException(string message) : CryptographicException(message);

/**
 * docs/client.md "Local store encryption", sealed format v1, byte-identical on all four clients:
 * "TSL1" ‖ 12-byte nonce ‖ AES-256-GCM ciphertext ‖ 16-byte tag, with AAD "taos-local:v1:&lt;purpose&gt;",
 * so a value sealed for one purpose does not open as another. A file holds the bytes; a database column
 * holds "TSL1." + base64url(nonce ‖ ciphertext ‖ tag) without padding. Every seal takes a new nonce.
 */
internal sealed class TaoLocalSeal
{
    internal const int KeyLength = 32;
    private const int NonceLength = 12;
    private const int TagLength = 16;
    private const string ColumnPrefix = "TSL1.";
    private static readonly byte[] Magic = "TSL1"u8.ToArray();
    private readonly byte[] _key;
    // A history page opens thousands of values: the cipher objects are reused, one per concurrent caller.
    private readonly ConcurrentBag<AesGcm> _ciphers = new();

    /** A key for stores made without one: the tests set it; the client gives every store its space's (TaoLocalStoreKey). */
    internal static TaoLocalSeal? Process { get; set; }

    internal TaoLocalSeal(ReadOnlySpan<byte> key)
    {
        if (key.Length != KeyLength) throw new ArgumentException("A local store key is 32 bytes.");
        _key = key.ToArray();
    }

    /** The same key, for comparing a key read back from where it is kept; never logged or shown. */
    internal bool HasKey(ReadOnlySpan<byte> key) => CryptographicOperations.FixedTimeEquals(_key, key);

    internal byte[] Seal(string purpose, ReadOnlySpan<byte> plaintext) =>
        Seal(purpose, plaintext, RandomNumberGenerator.GetBytes(NonceLength));

    /** With a chosen nonce: for the shared vector only. */
    internal byte[] Seal(string purpose, ReadOnlySpan<byte> plaintext, ReadOnlySpan<byte> nonce)
    {
        if (nonce.Length != NonceLength) throw new ArgumentException("A local store nonce is 12 bytes.");
        var sealedValue = new byte[Magic.Length + NonceLength + plaintext.Length + TagLength];
        Magic.CopyTo(sealedValue, 0);
        nonce.CopyTo(sealedValue.AsSpan(Magic.Length));
        var aes = Rent();
        try
        {
            aes.Encrypt(nonce, plaintext,
                sealedValue.AsSpan(Magic.Length + NonceLength, plaintext.Length),
                sealedValue.AsSpan(Magic.Length + NonceLength + plaintext.Length, TagLength),
                AssociatedData(purpose));
        }
        finally { _ciphers.Add(aes); }
        return sealedValue;
    }

    internal byte[] Open(string purpose, ReadOnlySpan<byte> sealedValue)
    {
        if (sealedValue.Length < Magic.Length + NonceLength + TagLength || !sealedValue[..Magic.Length].SequenceEqual(Magic))
            throw new TaoLocalSealException("Local data is not sealed.");
        var body = sealedValue[(Magic.Length + NonceLength)..];
        var plaintext = new byte[body.Length - TagLength];
        var aes = Rent();
        try
        {
            aes.Decrypt(sealedValue.Slice(Magic.Length, NonceLength), body[..^TagLength], body[^TagLength..], plaintext, AssociatedData(purpose));
        }
        catch (CryptographicException)
        {
            throw new TaoLocalSealException("Local data could not be opened with this device's store key.");
        }
        finally { _ciphers.Add(aes); }
        return plaintext;
    }

    private AesGcm Rent() => _ciphers.TryTake(out var aes) ? aes : new AesGcm(_key, TagLength);

    /** A database column: "TSL1." + base64url(nonce ‖ ciphertext ‖ tag); null stays null. */
    internal string? SealColumn(string purpose, string? plaintext)
    {
        if (plaintext is null) return null;
        var sealedValue = Seal(purpose, Encoding.UTF8.GetBytes(plaintext));
        return ColumnPrefix + Base64Url(sealedValue.AsSpan(Magic.Length));
    }

    internal string? OpenColumn(string purpose, string? column)
    {
        if (column is null) return null;
        if (!column.StartsWith(ColumnPrefix, StringComparison.Ordinal)) throw new TaoLocalSealException("Local data is not sealed.");
        byte[] body;
        try { body = FromBase64Url(column[ColumnPrefix.Length..]); }
        catch (FormatException) { throw new TaoLocalSealException("Local data is not sealed."); }
        var sealedValue = new byte[Magic.Length + body.Length];
        Magic.CopyTo(sealedValue, 0);
        body.CopyTo(sealedValue, Magic.Length);
        return Encoding.UTF8.GetString(Open(purpose, sealedValue));
    }

    private static byte[] AssociatedData(string purpose)
    {
        if (string.IsNullOrEmpty(purpose)) throw new ArgumentException("A sealed value needs its purpose.");
        return Encoding.UTF8.GetBytes("taos-local:v1:" + purpose);
    }

    internal static string Base64Url(ReadOnlySpan<byte> bytes) =>
        Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    internal static byte[] FromBase64Url(string value)
    {
        var base64 = value.Replace('-', '+').Replace('_', '/');
        return Convert.FromBase64String(base64.PadRight(base64.Length + (4 - base64.Length % 4) % 4, '='));
    }
}

/**
 * A file that holds one sealed value (extension .tsl): written to a temporary name and moved over the old one,
 * so a crash leaves the old value or the new one, never half of either.
 */
internal static class TaoSealedFile
{
    internal static void Write(TaoLocalSeal seal, string path, string purpose, ReadOnlySpan<byte> plaintext)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            using (var stream = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                stream.Write(seal.Seal(purpose, plaintext));
                stream.Flush(flushToDisk: true);
            }
            File.Move(temporary, path, overwrite: true);
        }
        finally { if (File.Exists(temporary)) File.Delete(temporary); }
    }

    internal static byte[] Read(TaoLocalSeal seal, string path, string purpose) => seal.Open(purpose, File.ReadAllBytes(path));

    /**
     * The plaintext of <paramref name="sealedPath"/>; a plaintext file still at <paramref name="legacyPath"/> is
     * sealed first, read back, and only then deleted (docs/client.md "Migration"). Null when there is neither.
     * A sealed file that does not open is deleted and read as absent: what it held is rebuilt by its owner.
     */
    internal static byte[]? ReadMigrating(TaoLocalSeal seal, string sealedPath, string legacyPath, string purpose)
    {
        if (File.Exists(legacyPath))
        {
            var plaintext = File.ReadAllBytes(legacyPath);
            Write(seal, sealedPath, purpose, plaintext);
            if (!Read(seal, sealedPath, purpose).AsSpan().SequenceEqual(plaintext))
                throw new InvalidDataException("The sealed copy did not read back; the plaintext was kept.");
            File.Delete(legacyPath);
            return plaintext;
        }
        if (!File.Exists(sealedPath)) return null;
        try { return Read(seal, sealedPath, purpose); }
        catch (TaoLocalSealException)
        {
            File.Delete(sealedPath);
            return null;
        }
    }
}
