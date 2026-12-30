using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace TaoWindows;

/** One part of a file that went in parts (docs/protocol.md "Big files in parts"): an ordinary encrypted file; `SizeBytes` counts its ciphertext. */
internal sealed record TaoBlobPart(
    [property: JsonPropertyName("file_id")] string FileId,
    [property: JsonPropertyName("sha256")] string Sha256,
    [property: JsonPropertyName("size_bytes")] long SizeBytes)
{
    internal bool IsValid => FileId is not null && Regex.IsMatch(FileId, "\\A[0-9a-f]{32}\\z")
        && Sha256 is not null && Regex.IsMatch(Sha256, "\\A[0-9a-f]{64}\\z")
        && SizeBytes >= 28 && SizeBytes <= TaoBlobCrypto.MaxEncryptedBytes;
}

/**
 * The `blob` of an attachment. A file whose ciphertext fits one upload is one encrypted file; a bigger one has
 * `Parts`, each an encrypted file under this one key with its own nonce, and then `FileId` and `Sha256` repeat the
 * first part's — for a client from before parts, and as the file's name in local bookkeeping. `SizeBytes` is the
 * whole plaintext either way (docs/protocol.md "Big files in parts").
 */
[JsonConverter(typeof(TaoBlobDescriptorConverter))]
internal sealed record TaoBlobDescriptor(string FileId, string KeyB64, string Sha256, long SizeBytes, IReadOnlyList<TaoBlobPart>? Parts = null)
{
    internal void Validate()
    {
        if (FileId is null || !Regex.IsMatch(FileId, "\\A[0-9a-f]{32}\\z") || Sha256 is null || !Regex.IsMatch(Sha256, "\\A[0-9a-f]{64}\\z")
            || KeyB64 is null || !Regex.IsMatch(KeyB64, "\\A[A-Za-z0-9_-]{43}\\z") || TaoBlobCrypto.Decode(KeyB64).Length != 32 || SizeBytes < 0)
            throw new InvalidDataException("Invalid encrypted file descriptor.");
        if (Parts is null)
        {
            if (SizeBytes > TaoBlobCrypto.PartPlaintextBytes) throw new InvalidDataException("Invalid encrypted file descriptor.");
            return;
        }
        // The sender names the count: at most MaxParts (docs/protocol.md "Big files in parts").
        if (Parts.Count is 0 or > TaoBlobCrypto.MaxParts || !Parts.All(part => part is { IsValid: true })
            || Parts.Select(part => part.FileId).Distinct(StringComparer.Ordinal).Count() != Parts.Count
            || Parts[0].FileId != FileId || Parts[0].Sha256 != Sha256
            || Parts.Sum(part => part.SizeBytes - 28) != SizeBytes)
            throw new InvalidDataException("Invalid encrypted file parts.");
    }

    /** Every encrypted file this descriptor stands for: its parts in order, or its one file. */
    internal IReadOnlyList<string> FileIds => Parts?.Select(part => part.FileId).ToList() ?? [FileId];

    /** All its ciphertext on the broker, parts together. */
    internal long CiphertextBytes => Parts?.Sum(part => part.SizeBytes) ?? SizeBytes + 28;

    /** Each part as the one-file descriptor it is (the file's key, the part's id, digest and plaintext length); a file not in parts is its own only part. */
    internal IReadOnlyList<TaoBlobDescriptor> PartDescriptors() =>
        Parts?.Select(part => new TaoBlobDescriptor(part.FileId, KeyB64, part.Sha256, part.SizeBytes - 28)).ToList() ?? [this];

    /** Value equality over the parts too, not the list's reference. */
    public bool Equals(TaoBlobDescriptor? other) => other is not null && FileId == other.FileId && KeyB64 == other.KeyB64
        && Sha256 == other.Sha256 && SizeBytes == other.SizeBytes
        && (Parts is null ? other.Parts is null : other.Parts is not null && Parts.SequenceEqual(other.Parts));
    public override int GetHashCode() => HashCode.Combine(FileId, KeyB64, Sha256, SizeBytes, Parts?.Count ?? -1);
}

/** The wire form of a `blob`: with `parts`, they decide — the first one's id and digest whatever the top says. */
internal sealed class TaoBlobDescriptorConverter : JsonConverter<TaoBlobDescriptor>
{
    public override TaoBlobDescriptor? Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType == JsonTokenType.Null) return null;
        using var document = JsonDocument.ParseValue(ref reader);
        var root = document.RootElement;
        if (root.ValueKind != JsonValueKind.Object) throw new JsonException("A blob is an object.");
        string? Text(JsonElement element, string name) =>
            element.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
        long Number(JsonElement element, string name) =>
            element.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetInt64(out var number)
                ? number : throw new JsonException($"A blob's {name} is a whole number.");
        var key = Text(root, "key_b64") ?? throw new JsonException("A blob has a key_b64.");
        var size = Number(root, "size_bytes");
        if (root.TryGetProperty("parts", out var array) && array.ValueKind != JsonValueKind.Null)
        {
            if (array.ValueKind != JsonValueKind.Array) throw new JsonException("A blob's parts are a list.");
            // Refused before a list of the sender's length is built.
            if (array.GetArrayLength() > TaoBlobCrypto.MaxParts) throw new JsonException("A blob has too many parts.");
            var parts = array.EnumerateArray().Select(part => part.ValueKind == JsonValueKind.Object
                ? new TaoBlobPart(Text(part, "file_id")!, Text(part, "sha256")!, Number(part, "size_bytes"))
                : throw new JsonException("A blob's part is an object.")).ToList();
            if (parts.Count == 0) throw new JsonException("A blob's parts are not empty.");
            return new TaoBlobDescriptor(parts[0].FileId, key, parts[0].Sha256, size, parts);
        }
        return new TaoBlobDescriptor(Text(root, "file_id") ?? throw new JsonException("A blob has a file_id."), key,
            Text(root, "sha256") ?? throw new JsonException("A blob has a sha256."), size);
    }

    public override void Write(Utf8JsonWriter writer, TaoBlobDescriptor value, JsonSerializerOptions options)
    {
        writer.WriteStartObject();
        writer.WriteString("file_id", value.FileId);
        writer.WriteString("key_b64", value.KeyB64);
        writer.WriteString("sha256", value.Sha256);
        writer.WriteNumber("size_bytes", value.SizeBytes);
        if (value.Parts is { } parts)
        {
            writer.WriteStartArray("parts");
            foreach (var part in parts)
            {
                writer.WriteStartObject();
                writer.WriteString("file_id", part.FileId);
                writer.WriteString("sha256", part.Sha256);
                writer.WriteNumber("size_bytes", part.SizeBytes);
                writer.WriteEndObject();
            }
            writer.WriteEndArray();
        }
        writer.WriteEndObject();
    }
}

/** CryptoKit combined format: nonce12 + ciphertext + tag16; key belongs only in the E2E payload. */
internal static class TaoBlobCrypto
{
    internal const int MaxEncryptedBytes = 64 * 1024 * 1024;
    /** The plaintext of one encrypted file at most, and of every part of a bigger one but the last. */
    internal const int PartPlaintextBytes = MaxEncryptedBytes - 28;
    /**
     * The most parts a file may have (docs/protocol.md "Big files in parts"): deleting a message lists at most 500 file ids,
     * and a reader never takes a count a sender picked without a bound.
     */
    internal const int MaxParts = 500;
    /** The largest file there is: <see cref="MaxParts"/> full parts, about 31.25 GiB. */
    internal const long MaxFileBytes = (long)MaxParts * PartPlaintextBytes;
    internal static string Encode(ReadOnlySpan<byte> bytes) => Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');
    internal static byte[] Decode(string value)
    {
        var text = value.Replace('-', '+').Replace('_', '/');
        return Convert.FromBase64String(text.PadRight(text.Length + (4 - text.Length % 4) % 4, '='));
    }
    internal static string Hash(byte[] bytes) => Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();
    internal static (byte[] Ciphertext, string KeyB64) Encrypt(byte[] plaintext)
    {
        if (plaintext.Length > PartPlaintextBytes) throw new InvalidDataException("File size out of range.");
        var key = RandomNumberGenerator.GetBytes(32);
        try { return (Seal(plaintext, key), Encode(key)); }
        finally { CryptographicOperations.ZeroMemory(key); }
    }
    /** `plaintext` as one encrypted file under `key` with a fresh nonce: a whole small file, or one part of a big one. */
    internal static byte[] Seal(ReadOnlySpan<byte> plaintext, byte[] key)
    {
        if (plaintext.Length > PartPlaintextBytes) throw new InvalidDataException("File size out of range.");
        var combined = new byte[plaintext.Length + 28];
        RandomNumberGenerator.Fill(combined.AsSpan(0, 12));
        using var aes = new AesGcm(key, 16);
        aes.Encrypt(combined.AsSpan(0, 12), plaintext, combined.AsSpan(12, plaintext.Length), combined.AsSpan(12 + plaintext.Length, 16));
        return combined;
    }
    /** Opens one encrypted file — a whole one, or one of <see cref="TaoBlobDescriptor.PartDescriptors"/>. */
    internal static byte[] Decrypt(TaoBlobDescriptor blob, byte[] combined)
    {
        blob.Validate();
        if (blob.Parts is not null) throw new InvalidDataException("A file in parts is opened part by part.");
        if (combined.LongLength != blob.SizeBytes + 28 || combined.Length > MaxEncryptedBytes || Hash(combined) != blob.Sha256)
            throw new InvalidDataException("Encrypted file digest or size mismatch.");
        var key = Decode(blob.KeyB64);
        var plaintext = new byte[(int)blob.SizeBytes];
        try
        {
            using var aes = new AesGcm(key, 16);
            aes.Decrypt(combined.AsSpan(0, 12), combined.AsSpan(12, plaintext.Length), combined.AsSpan(12 + plaintext.Length, 16), plaintext);
            return plaintext;
        }
        catch { CryptographicOperations.ZeroMemory(plaintext); throw; }
        finally { CryptographicOperations.ZeroMemory(key); }
    }
}

/**
 * A file in parts joined in memory as its parts arrive. The room grows with the bytes that
 * came, never with the size a descriptor claims: a sender's `size_bytes` alone allocates nothing. An outgrown buffer is wiped.
 */
internal sealed class TaoPartsJoiner
{
    private readonly long _total;
    private byte[] _buffer = [];

    internal TaoPartsJoiner(long total)
    {
        if (total < 0 || total > Array.MaxLength) throw new InvalidDataException("File too large to open in memory.");
        _total = total;
    }

    internal int Size { get; private set; }

    internal void Append(ReadOnlySpan<byte> part)
    {
        var needed = (long)Size + part.Length;
        if (needed > _total) throw new InvalidDataException("File plaintext size mismatch.");
        if (needed > _buffer.Length)
        {
            var grown = new byte[(int)Math.Min(_total, Math.Max(needed, _buffer.Length * 2L))];
            _buffer.AsSpan(0, Size).CopyTo(grown);
            CryptographicOperations.ZeroMemory(_buffer);
            _buffer = grown;
        }
        part.CopyTo(_buffer.AsSpan(Size));
        Size = (int)needed;
    }

    /** The whole file, once every byte of it is here. */
    internal byte[] Result()
    {
        if (Size != _total) throw new InvalidDataException("File plaintext size mismatch.");
        if (_buffer.Length == Size) return _buffer;
        var exact = _buffer.AsSpan(0, Size).ToArray();
        CryptographicOperations.ZeroMemory(_buffer);
        return exact;
    }

    /** Wipes what came, for a join that failed. */
    internal void Discard()
    {
        CryptographicOperations.ZeroMemory(_buffer);
        Size = 0;
    }
}
