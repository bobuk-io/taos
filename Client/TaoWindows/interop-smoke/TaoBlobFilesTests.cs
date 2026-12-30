using System.Security.Cryptography;
using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace TaoWindows;

internal static class TaoBlobFilesTests
{
    internal static async Task RunAsync()
    {
        var combined = Convert.FromHexString("000000000000000000000000cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919");
        var vector = new TaoBlobDescriptor(new string('0', 32), TaoBlobCrypto.Encode(new byte[32]), TaoBlobCrypto.Hash(combined), 16);
        Check(TaoBlobCrypto.Decrypt(vector, combined).SequenceEqual(new byte[16]), "CryptoKit combined AES-256 vector");
        var (bytes, key) = TaoBlobCrypto.Encrypt("private file"u8.ToArray());
        var blob = new TaoBlobDescriptor(new string('a', 32), key, TaoBlobCrypto.Hash(bytes), bytes.Length - 28);
        Check(TaoBlobCrypto.Decrypt(blob, bytes).SequenceEqual("private file"u8.ToArray()), "AES round trip");
        Check(TaoBlobCrypto.Encrypt("private file"u8.ToArray()).KeyB64 != key, "Fresh key per upload");
        Fails(() => TaoBlobCrypto.Decrypt(blob with { SizeBytes = blob.SizeBytes + 1 }, bytes));
        Fails(() => TaoBlobCrypto.Decrypt(blob with { KeyB64 = TaoBlobCrypto.Encode(new byte[32]) }, bytes));
        var tampered = bytes.ToArray(); tampered[^1] ^= 1;
        Fails(() => TaoBlobCrypto.Decrypt(blob, tampered));
        Fails(() => TaoBlobCrypto.Decrypt(blob with { Sha256 = TaoBlobCrypto.Hash(tampered) }, tampered));
        Fails(() => (blob with { FileId = "../bad" }).Validate());
        Fails(() => (blob with { SizeBytes = long.MaxValue }).Validate());
        Fails(() => (blob with { KeyB64 = "bad" }).Validate());
        var (emptyCipher, emptyKey) = TaoBlobCrypto.Encrypt([]);
        Check(emptyCipher.Length == 28 && TaoBlobCrypto.Decrypt(blob with { KeyB64 = emptyKey, Sha256 = TaoBlobCrypto.Hash(emptyCipher), SizeBytes = 0 }, emptyCipher).Length == 0, "Zero-byte files use 28-byte GCM combined");

        var root = Path.Combine(Path.GetTempPath(), "tao-files-smoke-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            long now = 1000;
            var cache = new TaoBlobCache(root, "https://one/", "account", () => now);
            Check(cache.Settings == new TaoCacheSettings(), "Cache defaults");
            var (bBytes, bKey) = TaoBlobCrypto.Encrypt([2]);
            var b = new TaoBlobDescriptor(new string('b', 32), bKey, TaoBlobCrypto.Hash(bBytes), 1);
            var (cBytes, cKey) = TaoBlobCrypto.Encrypt([3]);
            var c = new TaoBlobDescriptor(new string('c', 32), cKey, TaoBlobCrypto.Hash(cBytes), 1);
            cache.Put(blob, bytes, pin: true);
            now++; cache.Put(b, bBytes);
            now++; cache.Put(c, cBytes);
            cache.SetSettings(new TaoCacheSettings(30, 29));
            Check(cache.Read(blob) is not null && cache.Read(b) is null && cache.Read(c) is not null, "LRU ignores pinned budget");
            Check(new TaoBlobCache(root, "https://two", "account", () => now).Read(blob) is null, "Server namespace");
            Check(new TaoBlobCache(root, "https://one", "other", () => now).Read(blob) is null, "Account namespace");
            var reopened = new TaoBlobCache(root, "https://one", "account", () => now);
            Check(reopened.IsPinned(blob) && reopened.Settings == new TaoCacheSettings(30, 29), "Persistent pin and settings");
            now += 31L * 86400000;
            reopened.Cleanup();
            Check(reopened.Read(blob) is not null && reopened.Read(c) is null, "Age eviction excludes pins");
            reopened.SetSettings(new TaoCacheSettings(0, 0));
            Check(reopened.Read(blob) is not null, "Pins survive zero budget");
            reopened.PinCached(blob, false);
            Check(reopened.Read(blob) is null, "Explicit unpin permits eviction");
            Fails(() => reopened.PinCached(b, true));
            Fails(() => reopened.Put(blob, tampered, pin: true));
            Check(!reopened.IsPinned(blob), "Invalid bytes never pinned");
            var legacyPath = Path.Combine(root, "only-legacy.bin");
            File.WriteAllBytes(legacyPath, [42]); reopened.Cleanup();
            Check(File.Exists(legacyPath), "Inline/unsent bytes untouched");
            reopened.SetSettings(new TaoCacheSettings());
            reopened.Put(blob, bytes);
            File.WriteAllBytes(Directory.GetFiles(root, "*.enc", SearchOption.AllDirectories).Single(), new byte[bytes.Length]);
            Check(reopened.Read(blob) is null, "Corrupt cache becomes retryable miss");
            await VerifyPersistenceAsync(Path.Combine(root, "attachments.db"), blob);
        }
        finally { SqliteConnection.ClearAllPools(); Directory.Delete(root, true); }
        Console.WriteLine("Portable blob AES-GCM/cache/pin/namespaces/descriptors/Saved persistence tests passed.");
    }

    private static async Task VerifyPersistenceAsync(string path, TaoBlobDescriptor blob)
    {
        // Exercise migration of an existing inline-only attachment table.
        await using (var connection = new SqliteConnection($"Data Source={path}"))
        {
            await connection.OpenAsync();
            await using var command = connection.CreateCommand();
            command.CommandText = "CREATE TABLE message_attachments(message_id TEXT NOT NULL, position INTEGER NOT NULL, kind TEXT NOT NULL, filename TEXT NOT NULL, mime_type TEXT NOT NULL, document_type TEXT, data TEXT NOT NULL, description TEXT, PRIMARY KEY(message_id, position));";
            await command.ExecuteNonQueryAsync();
        }
        var store = new TaoLocalStore(path);
        await store.InitializeAsync();
        await store.InitializeAsync();
        var attachment = new TaoMessageAttachmentPayload("file", "private.txt", "text/plain", "", Blob: blob);
        var legacy = new TaoMessageAttachmentPayload("file", "old.txt", "text/plain", TaoBlobCrypto.Encode([42]));
        var own = TaoTestIdentity.Public("saved-persistence");
        var saved = TaoSavedMessages.Contact(own);
        Check(saved.AccountId == own.AccountId && saved.Kind == "system", "Saved system contact");
        await store.ReplaceRosterAsync([saved], []);
        await store.SaveContactProfileAsync(own.AccountId, "Personal profile name", null);
        Check((await store.GetContactsAsync()).Single().DisplayName == "Saved Messages", "System contact label cannot be overridden by own profile");
        var payload = TaoSavedMessages.RoutePayload(JsonSerializer.Serialize(new { version = "v1", kind = "tao-silence-message", text = "caption", attachments = new[] { attachment, legacy } }), own.AccountId);
        using var json = JsonDocument.Parse(payload);
        Check(json.RootElement.GetProperty("sync_recipient_account_id").GetString() == own.AccountId, "Saved sibling routing");
        var decoded = JsonSerializer.Deserialize<TaoMessageAttachmentPayload>(JsonSerializer.Serialize(attachment));
        Check(decoded == attachment && decoded.Data == "", "Descriptor decoding without download");
        await store.SaveOutgoingAsync("saved", own.AccountId, "caption", 1000, "{}", attachments: [attachment, legacy]);
        Check((await store.GetPendingMessagesAsync()).Single().Attachments.SequenceEqual([attachment, legacy]), "Outbox descriptor persistence");
        await store.MarkMessageSentAsync("saved", 10);
        Check((await store.GetPendingMessagesAsync()).Count == 0, "Saved success creates no second self-copy");
        Check((await store.GetMessagesAsync(own.AccountId)).Single().Attachments!.SequenceEqual([attachment, legacy]), "History descriptor and inline compatibility");
    }
    private static void Check(bool value, string label) { if (!value) throw new InvalidOperationException(label); }
    private static void Fails(Action action)
    {
        try { action(); } catch (Exception error) when (error is InvalidDataException or CryptographicException or ArgumentException or InvalidOperationException) { return; }
        throw new InvalidOperationException("Expected validation failure");
    }
}
