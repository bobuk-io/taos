using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/// <summary>
/// docs/client.md "Local store encryption" on Windows: the sealed format against the shared vector, the DPAPI store
/// key, the one-time conversion of a plaintext database, the files kept beyond their use, and every row of
/// "When a key is missing".
/// </summary>
internal static class TaoLocalStoreSealTests
{
    private const string Marker = "PLAIN-q7Zx";

    internal static async Task RunAsync()
    {
        var process = TaoLocalSeal.Process; // Erasing a key forgets the process's key; the other tests keep theirs.
        try { await RunCoreAsync(); }
        finally { TaoLocalSeal.Process = process; }
    }

    private static async Task RunCoreAsync()
    {
        SharedVector();
        NonceAndPurpose();
        var root = Path.Combine(Path.GetTempPath(), "taos-local-store-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            DpapiKey(Path.Combine(root, "key"));
            await ConvertsPlaintextDatabaseAsync(Path.Combine(root, "legacy.db"));
            await SealedColumnsWorkAsync(Path.Combine(root, "fresh.db"));
            await AnotherKeyRebuildsAsync(Path.Combine(root, "other-key.db"));
            await FailedTagRebuildsAsync(Path.Combine(root, "tampered.db"));
            FileVaultJournal(Path.Combine(root, "file-vault", "scope"));
            TemporaryFiles(Path.Combine(root, "temp"));
            await EraseWithoutAccountAsync(Path.Combine(root, "erase"));
            Console.WriteLine("Local store sealing: the shared vector, the DPAPI key, the plaintext conversion, every sealed write, "
                + "another key and a failed tag rebuilding, the sealed file-vault journal, temporary files and erasing without an account passed.");
        }
        finally
        {
            SqliteConnection.ClearAllPools();
            Directory.Delete(root, recursive: true);
        }
    }

    /** Bot/tests/envelope_vectors.json, local_store: the same bytes as Swift, Kotlin and the Python library. */
    private static void SharedVector()
    {
        using var stream = typeof(TaoLocalStoreSealTests).Assembly.GetManifestResourceStream("envelope_vectors.json")
            ?? throw new InvalidOperationException("The envelope vectors are not embedded.");
        using var vectors = JsonDocument.Parse(stream);
        var vector = vectors.RootElement.GetProperty("local_store");
        var seal = new TaoLocalSeal(TaoLocalSeal.FromBase64Url(vector.GetProperty("key").GetString()!));
        var cases = vector.GetProperty("cases").EnumerateArray().ToList();
        Check(cases.Count >= 3, "The local_store vector lost its cases");
        foreach (var item in cases)
        {
            var purpose = item.GetProperty("purpose").GetString()!;
            var plaintext = item.GetProperty("plaintext").GetString()!;
            var sealedBytes = TaoLocalSeal.FromBase64Url(item.GetProperty("sealed").GetString()!);
            var column = item.GetProperty("column").GetString()!;
            var made = seal.Seal(purpose, Encoding.UTF8.GetBytes(plaintext), TaoLocalSeal.FromBase64Url(item.GetProperty("nonce").GetString()!));
            Check(made.AsSpan().SequenceEqual(sealedBytes), $"{purpose}: the sealed bytes differ from the vector");
            Check("TSL1." + TaoLocalSeal.Base64Url(made.AsSpan(4)) == column, $"{purpose}: the column form differs from the vector");
            Check(Encoding.UTF8.GetString(seal.Open(purpose, sealedBytes)) == plaintext, $"{purpose}: the sealed bytes do not open");
            Check(seal.OpenColumn(purpose, column) == plaintext, $"{purpose}: the column does not open");
            Throws<TaoLocalSealException>(() => seal.Open(purpose + "x", sealedBytes), $"{purpose}: opened under another purpose");
            Throws<TaoLocalSealException>(() => seal.OpenColumn("db/other.column", column), $"{purpose}: the column opened under another purpose");
        }
    }

    private static void NonceAndPurpose()
    {
        var seal = new TaoLocalSeal(RandomNumberGenerator.GetBytes(32));
        var first = seal.SealColumn("db/messages.text", "same words")!;
        var second = seal.SealColumn("db/messages.text", "same words")!;
        Check(first != second, "Two seals of one value share a nonce");
        Check(seal.OpenColumn("db/messages.text", first) == "same words" && seal.OpenColumn("db/messages.text", second) == "same words",
            "A sealed column does not open");
        Check(seal.SealColumn("db/messages.text", null) is null && seal.OpenColumn("db/messages.text", null) is null, "Null must stay null");
        Throws<TaoLocalSealException>(() => new TaoLocalSeal(RandomNumberGenerator.GetBytes(32)).OpenColumn("db/messages.text", first),
            "Another key opened a sealed column");
        Throws<TaoLocalSealException>(() => seal.OpenColumn("db/messages.text", "same words"), "Plaintext passed for a sealed column");
        Throws<TaoLocalSealException>(() => seal.OpenColumn("db/messages.text", first[..9] + (first[9] == 'A' ? 'B' : 'A') + first[10..]),
            "A changed sealed column opened");
    }

    /** LocalState\local-store.key: made once, read back, the same on the next start; a blob DPAPI cannot open is replaced. */
    private static void DpapiKey(string folder)
    {
        var (made, state) = TaoLocalStoreKey.LoadOrCreate(folder);
        Check(state == TaoLocalStoreKeyState.Created, "The first start did not make a store key");
        var file = Path.Combine(folder, TaoLocalStoreKey.FileName);
        var blob = File.ReadAllBytes(file);
        Check(blob.Length > 32, "The store key is not under DPAPI");
        var column = made.SealColumn("db/messages.text", "kept across starts");
        var (loaded, again) = TaoLocalStoreKey.LoadOrCreate(folder);
        Check(again == TaoLocalStoreKeyState.Loaded && loaded.OpenColumn("db/messages.text", column) == "kept across starts",
            "The next start did not read the same key");
        var raw = TaoLocalStoreKey.Unprotect(blob);
        Check(raw.Length == 32 && loaded.HasKey(raw) && blob.AsSpan().IndexOf(raw) < 0, "The key file holds the raw key");
        File.WriteAllBytes(file, [1, 2, 3, 4]);
        var (replaced, replacedState) = TaoLocalStoreKey.LoadOrCreate(folder);
        Check(replacedState == TaoLocalStoreKeyState.Replaced, "A key DPAPI cannot open was not replaced");
        Throws<TaoLocalSealException>(() => replaced.OpenColumn("db/messages.text", column), "The replaced key opened the old data");
        TaoLocalStoreKey.Erase(folder);
        Check(!File.Exists(file), "Erase left the store key");
        Check(TaoLocalStoreKey.LoadOrCreate(folder).State == TaoLocalStoreKeyState.Created, "No key after erasing must mean a new one");
    }

    /** docs/client.md "Migration": a database of the last version is sealed in place, checked back, and no plaintext stays in the file. */
    private static async Task ConvertsPlaintextDatabaseAsync(string path)
    {
        await using (var connection = new SqliteConnection($"Data Source={path};Pooling=False"))
        {
            await connection.OpenAsync();
            await using var command = connection.CreateCommand();
            command.CommandText = $"""
                CREATE TABLE messages (message_id TEXT PRIMARY KEY, contact_id TEXT NOT NULL, direction TEXT NOT NULL, text TEXT NOT NULL,
                    sent_at INTEGER NOT NULL, server_sequence INTEGER, status TEXT NOT NULL, envelope_json TEXT);
                CREATE TABLE message_attachments (message_id TEXT NOT NULL, position INTEGER NOT NULL, kind TEXT NOT NULL, filename TEXT NOT NULL,
                    mime_type TEXT NOT NULL, document_type TEXT, data TEXT NOT NULL, description TEXT, blob_json TEXT, media_json TEXT,
                    PRIMARY KEY(message_id, position));
                CREATE TABLE message_contact_cards (message_id TEXT PRIMARY KEY, account_id TEXT NOT NULL, display_name TEXT, kind TEXT,
                    signing_public_key TEXT NOT NULL, encryption_public_key TEXT NOT NULL);
                CREATE TABLE message_secret_requests (message_id TEXT PRIMARY KEY, request_id TEXT NOT NULL UNIQUE, prompt TEXT NOT NULL, placeholder TEXT);
                CREATE TABLE message_button_replies (message_id TEXT PRIMARY KEY, title TEXT NOT NULL, chat_text TEXT NOT NULL, message_text TEXT NOT NULL);
                CREATE TABLE message_forwards(message_id TEXT PRIMARY KEY, author_json TEXT NOT NULL);
                CREATE TABLE message_locations (message_id TEXT PRIMARY KEY, location_json TEXT NOT NULL);
                CREATE TABLE message_reactions (message_id TEXT NOT NULL, reactor_account_id TEXT NOT NULL, emoji TEXT NOT NULL,
                    PRIMARY KEY(message_id, reactor_account_id, emoji));
                CREATE TABLE retained_message_controls (control_id TEXT PRIMARY KEY, contact_id TEXT NOT NULL, target_id TEXT NOT NULL,
                    kind TEXT NOT NULL, direction TEXT NOT NULL, reactor TEXT NOT NULL, emoji TEXT NOT NULL, text TEXT NOT NULL,
                    active INTEGER NOT NULL, server_sequence INTEGER, sequence_floor INTEGER NOT NULL, sent_at INTEGER NOT NULL);
                CREATE TABLE chat_drafts(chat_id TEXT PRIMARY KEY, payload_json TEXT NOT NULL);
                CREATE TABLE we_state(key TEXT PRIMARY KEY, value TEXT NOT NULL);
                INSERT INTO messages VALUES
                    ('m1', 'peer', 'incoming', '{Marker} text', 1000, 1, 'received', NULL),
                    ('m2', 'peer', 'outgoing', '{Marker} pending', 2000, NULL, 'pending', '{"{"}"client_message_id":"m2","note":"{Marker} envelope"{"}"}');
                INSERT INTO message_attachments VALUES ('m1', 0, 'file', '{Marker}.txt', 'text/plain', NULL, '{TaoBlobCrypto.Encode(Encoding.UTF8.GetBytes(Marker + " bytes"))}', '{Marker} caption', NULL, NULL);
                INSERT INTO message_contact_cards VALUES ('m1', 'acct-{Marker}', '{Marker} Name', 'person', 'sign-{Marker}', 'enc-{Marker}');
                INSERT INTO message_secret_requests VALUES ('m1', 'request-1', '{Marker} prompt', '{Marker} hint');
                INSERT INTO message_button_replies VALUES ('m1', '{Marker} title', '{Marker} chat', '{Marker} message');
                INSERT INTO message_forwards VALUES ('m1', '{JsonSerializer.Serialize(new TaoForwardedFrom("author", Marker + " Author"))}');
                INSERT INTO message_locations VALUES ('m1', '{new TaoLocation(48.85, 2.35).ToJson()}');
                INSERT INTO message_reactions VALUES ('m1', 'peer', '+1');
                INSERT INTO retained_message_controls VALUES ('edit-1', 'peer', 'm1', 'edit', 'incoming', '', '', '{Marker} edited', 1, 5, 5, 3000);
                INSERT INTO chat_drafts VALUES ('peer', '{JsonSerializer.Serialize(new TaoChatDraft(Marker + " draft", []))}');
                INSERT INTO we_state VALUES ('outbox:1', '{Marker} we copy');
                """;
            await command.ExecuteNonQueryAsync();
        }
        var seal = new TaoLocalSeal(RandomNumberGenerator.GetBytes(32));
        var store = new TaoLocalStore(path, seal);
        await store.InitializeAsync();
        Check(await TaoLocalStore.IsSealedAsync(path), "The converted database is not at the sealed schema step");
        await RequireAllSealedAsync(path);

        var messages = await store.GetMessagesAsync("peer");
        var m1 = messages.Single(message => message.MessageId == "m1");
        Check(m1.Text == Marker + " text" && messages.Single(message => message.MessageId == "m2").Text == Marker + " pending",
            "Message text did not survive the conversion");
        var attachment = m1.Attachments!.Single();
        Check(attachment.Filename == Marker + ".txt" && attachment.Description == Marker + " caption"
            && Encoding.UTF8.GetString(TaoBlobCrypto.Decode(attachment.Data)) == Marker + " bytes", "The attachment did not survive the conversion");
        Check(m1.ContactCard == new TaoContactCard("acct-" + Marker, Marker + " Name", "person", "sign-" + Marker, "enc-" + Marker),
            "The contact card did not survive the conversion");
        Check(m1.SecretRequest is { RequestId: "request-1", Prompt: Marker + " prompt", Placeholder: Marker + " hint" }, "The secret request did not survive");
        Check(m1.ButtonReply == new TaoButtonReplyPayload(Marker + " title", Marker + " chat", Marker + " message"), "The button reply did not survive");
        Check(m1.Location is { Latitude: 48.85, Longitude: 2.35 }, "The location did not survive the conversion");
        Check((await store.GetForwardAsync("m1"))?.DisplayName == Marker + " Author", "The forwarded-from did not survive");
        Check((await store.GetDraftAsync("peer")).Text == Marker + " draft", "The draft did not survive");
        Check((await store.GetWeDataAsync("outbox:"))["outbox:1"] == Marker + " we copy", "The We queue did not survive");
        var pending = (await store.GetPendingMessagesAsync()).Single();
        Check(pending.MessageId == "m2" && pending.EnvelopeJson.Contains(Marker + " envelope"), "A pending message lost its outbox entry");

        // The retained edit (sealed) still projects onto the message (sealed) at the next write.
        await store.SaveIncomingAsync(new TaoStoredMessage("m3", "peer", "incoming", "later", 4000, 6, "received"));
        Check((await store.GetMessagesAsync("peer")).Single(message => message.MessageId == "m1").Text == Marker + " edited",
            "A sealed edit did not apply to a sealed message");
        await RequireAllSealedAsync(path);

        // The next start opens it as it is: nothing is sealed twice.
        var reopened = new TaoLocalStore(path, seal);
        await reopened.InitializeAsync();
        Check((await reopened.GetMessagesAsync("peer")).Single(message => message.MessageId == "m3").Text == "later",
            "The converted database did not open again");
        Check((await reopened.GetPendingMessagesAsync()).Count == 1, "Reopening duplicated or lost the outbox");
        await RequireAllSealedAsync(path);
    }

    /** Every write path seals: outgoing, incoming, a stream, the outbox and self-sync, drafts, We, forwards, previews. */
    private static async Task SealedColumnsWorkAsync(string path)
    {
        var store = new TaoLocalStore(path, new TaoLocalSeal(RandomNumberGenerator.GetBytes(32)));
        await store.InitializeAsync();
        await store.SaveOutgoingAsync("out-1", "peer", Marker + " sent", 1000, "{\"client_message_id\":\"out-1\",\"p\":\"" + Marker + "\"}",
            buttonReply: new TaoButtonReplyPayload(Marker + " t", Marker + " c", Marker + " m"),
            attachments: [new TaoMessageAttachmentPayload("file", Marker + ".pdf", "application/pdf", TaoBlobCrypto.Encode([1, 2, 3]), Description: Marker)],
            contactCard: new TaoContactCard("card-" + Marker, Marker, "bot", "sign", "enc"),
            location: new TaoLocation(1.5, 2.5));
        await store.EnqueueEnvelopeAsync("sync-1", "self", "{\"p\":\"" + Marker + " sync\"}", 1001);
        await store.MarkMessageSentAndQueueSyncAsync("out-1", 7, "self", "sync-2", "{\"p\":\"" + Marker + " sync 2\"}", 1002);
        await store.ApplyStreamUpdateAsync("chunk-1", "stream-1", "peer", "incoming", "append", Marker + " Hel", 2000, 8);
        await store.ApplyStreamUpdateAsync("chunk-2", "stream-1", "peer", "incoming", "append", "lo", 2000, 8);
        await store.ApplyEditAsync("edit-1", "peer", "out-1", "outgoing", Marker + " edited", serverSequence: 9, sentAt: 2100);
        await store.ApplyReactionAsync("reaction-1", "peer", "out-1", "peer", "+1", true, serverSequence: 10, sentAt: 2200);
        await store.SaveDraftAsync("peer", new TaoChatDraft(Marker + " draft", []));
        await store.SaveThreadDraftAsync("peer", "out-1", Marker + " thread draft");
        await store.SaveForwardAsync("out-1", new TaoForwardedFrom("someone", Marker));
        await store.SetWeDataAsync("message:1", Marker + " we");
        await store.SaveIncomingAsync(new TaoStoredMessage("in-1", "peer", "incoming", Marker + " secret", 3000, 11, "received",
            SecretRequest: new TaoSecretRequestInfo("request-2", Marker + " prompt", null))); // The request id is an id: plain.
        await RequireAllSealedAsync(path);

        var messages = await store.GetMessagesAsync("peer");
        Check(messages.Single(message => message.MessageId == "stream-1").Text == Marker + " Hello", "A sealed stream did not append");
        var sent = messages.Single(message => message.MessageId == "out-1");
        Check(sent.Text == Marker + " edited" && sent.Reactions!.Single().Emoji == "+1" && sent.ContactCard!.AccountId == "card-" + Marker
            && sent.Attachments!.Single().Filename == Marker + ".pdf" && sent.Location is { Latitude: 1.5 }, "An outgoing message did not read back");
        await store.ApplyStreamUpdateAsync("chunk-3", "stream-1", "peer", "incoming", "done", "Final", 2000, 8);
        Check((await store.GetMessagesAsync("peer")).Single(message => message.MessageId == "stream-1").Text == "Final", "A finished stream did not replace");
        Check((await store.GetPendingMessagesAsync()).Select(message => message.MessageId).Order().SequenceEqual(["sync-1", "sync-2"]),
            "The sealed outbox did not read back");
        var search = await store.GetHistorySearchMetadataAsync("peer");
        Check(TaoHistorySearch.Results(search, "secret").Count == 1 && TaoHistorySearch.Results(search, ".pdf").Count == 1,
            "Search did not run over the opened text");

        // A card with no text shows as Contact in the chat list: decided after opening, not by SQL over ciphertext.
        await store.SaveIncomingAsync(new TaoStoredMessage("card-only", "friend", "incoming", "", 5000, 12, "received",
            ContactCard: new TaoContactCard("someone", "Someone", "person", "sign", "enc")));
        var previews = await store.GetChatPreviewsAsync();
        Check(previews["friend"].Text == "Contact" && previews["peer"].Text == Marker + " secret", "The chat list previews are wrong");
        await RequireAllSealedAsync(path);
    }

    /** A sealed database under a key that is not this one is deleted and made again empty (the sync rebuilds it). */
    private static async Task AnotherKeyRebuildsAsync(string path)
    {
        var lost = new TaoLocalSeal(RandomNumberGenerator.GetBytes(32));
        var (store, rebuilt) = await TaoLocalStoreOpening.OpenAsync(path, lost);
        Check(!rebuilt, "A new database was reported rebuilt");
        await store.SaveOutgoingAsync("pending", "peer", "only here", 1000, "{}");
        await store.SaveDraftAsync("peer", new TaoChatDraft("only here", []));
        var current = new TaoLocalSeal(RandomNumberGenerator.GetBytes(32));
        await ThrowsAsync<TaoLocalStoreUnreadableException>(() => new TaoLocalStore(path, current).InitializeAsync(),
            "A database sealed under another key opened");
        (store, rebuilt) = await TaoLocalStoreOpening.OpenAsync(path, current);
        Check(rebuilt, "A database under another key was not rebuilt");
        Check((await store.GetMessagesAsync("peer")).Count == 0 && (await store.GetPendingMessagesAsync()).Count == 0
            && (await store.GetDraftAsync("peer")).Text == "", "The rebuilt database kept rows");
        Check(await TaoLocalStore.IsSealedAsync(path), "The rebuilt database is not sealed");
        (_, rebuilt) = await TaoLocalStoreOpening.OpenAsync(path, current);
        Check(!rebuilt, "The rebuilt database did not open the next time");
    }

    /** A sealed value that fails its tag while the app runs marks the database; the next open rebuilds it. */
    private static async Task FailedTagRebuildsAsync(string path)
    {
        var seal = new TaoLocalSeal(RandomNumberGenerator.GetBytes(32));
        var (store, _) = await TaoLocalStoreOpening.OpenAsync(path, seal);
        await store.SaveIncomingAsync(new TaoStoredMessage("m", "peer", "incoming", "words", 1000, 1, "received"));
        await using (var connection = new SqliteConnection($"Data Source={path};Pooling=False"))
        {
            await connection.OpenAsync();
            await using var command = connection.CreateCommand();
            // A character of the nonce, so the change is never in base64 padding bits.
            command.CommandText = "UPDATE messages SET text = substr(text, 1, 9) || CASE WHEN substr(text, 10, 1) = 'A' THEN 'B' ELSE 'A' END || substr(text, 11);";
            await command.ExecuteNonQueryAsync();
        }
        await ThrowsAsync<SqliteException>(() => store.GetMessagesAsync("peer"), "A changed sealed value was read");
        Check(File.Exists(path + ".unreadable"), "A failed tag did not mark the database");
        var (rebuiltStore, rebuilt) = await TaoLocalStoreOpening.OpenAsync(path, seal);
        Check(rebuilt && !File.Exists(path + ".unreadable") && (await rebuiltStore.GetMessagesAsync("peer")).Count == 0,
            "A database with a failed tag was not rebuilt");
    }

    /** The file-vault journal holds file keys: sealed as .tsl, a .json of the last version converted, another key starts it empty. */
    private static void FileVaultJournal(string root)
    {
        Directory.CreateDirectory(root);
        var blob = new TaoBlobDescriptor(new string('a', 32), TaoBlobCrypto.Encode(new byte[32]), new string('b', 64), 3);
        var message = new TaoStoredMessage("saved", "own", "outgoing", "", 1792562866670, 1, "sent", ClientMessageId: "saved",
            Attachments: [new TaoMessageAttachmentPayload("file", Marker + ".pdf", "application/pdf", "", Blob: blob)]);
        var legacy = Path.Combine(root, "vault.json");
        new TaoFileVaultJournal(legacy).Enqueue([message], "own");
        Check(File.ReadAllText(legacy).Contains(Marker), "The plaintext journal fixture is wrong");
        var seal = new TaoLocalSeal(RandomNumberGenerator.GetBytes(32));
        var sealedPath = Path.Combine(root, "vault.tsl");
        var journal = new TaoFileVaultJournal(sealedPath, seal, "file-vault/scope/vault");
        Check(journal.PendingCount == 1 && !File.Exists(legacy) && File.Exists(sealedPath), "The plaintext journal was not converted");
        var bytes = File.ReadAllBytes(sealedPath);
        Check(bytes.AsSpan(0, 4).SequenceEqual("TSL1"u8) && Encoding.UTF8.GetString(bytes).IndexOf(Marker, StringComparison.Ordinal) < 0,
            "The journal file is not sealed");
        Check(new TaoFileVaultJournal(sealedPath, seal, "file-vault/scope/vault").PendingCount == 1, "The sealed journal did not read back");
        Check(new TaoFileVaultJournal(sealedPath, seal, "file-vault/scope/other").PendingCount == 0 && !File.Exists(sealedPath),
            "A journal opened under another purpose");
        new TaoFileVaultJournal(sealedPath, seal, "file-vault/scope/vault").Enqueue([message], "own");
        Check(new TaoFileVaultJournal(sealedPath, new TaoLocalSeal(RandomNumberGenerator.GetBytes(32)), "file-vault/scope/vault").PendingCount == 0,
            "A journal under another key did not start empty");

        // The intake beside it (preference): written sealed by the session, the ON/OFF intent plain.
        var preference = Path.Combine(root, "preference.json");
        File.WriteAllText(preference, "{\"Known\":true,\"Enabled\":true,\"Intake\":{}}");
        var converted = TaoSealedFile.ReadMigrating(seal, Path.Combine(root, "preference.tsl"), preference, "file-vault/scope/preference");
        Check(converted is not null && Encoding.UTF8.GetString(converted).Contains("\"Known\":true") && !File.Exists(preference),
            "The plaintext preference was not converted");
    }

    /** Decrypted copies handed to other apps: all go at start, the ones older than an hour while running. */
    private static void TemporaryFiles(string folder)
    {
        Directory.CreateDirectory(Path.Combine(folder, "nested"));
        var old = Path.Combine(folder, "old.pdf");
        var recent = Path.Combine(folder, "recent.m4a");
        File.WriteAllText(old, Marker);
        File.WriteAllText(recent, Marker);
        File.WriteAllText(Path.Combine(folder, "nested", "x"), Marker);
        File.SetLastWriteTimeUtc(old, DateTime.UtcNow.AddHours(-2));
        Directory.SetLastWriteTimeUtc(Path.Combine(folder, "nested"), DateTime.UtcNow.AddHours(-2));
        Check(TaoTemporaryFiles.Sweep(folder, TaoTemporaryFiles.MaxAge) == 2 && !File.Exists(old) && File.Exists(recent),
            "The hourly sweep took the wrong files");
        Check(TaoTemporaryFiles.Sweep(folder, TimeSpan.Zero) == 1 && Directory.GetFileSystemEntries(folder).Length == 0,
            "The start did not empty the temporary folder");
    }

    /** No account keys: the databases, sealed and cached files and the store key go; device preferences stay. */
    private static async Task EraseWithoutAccountAsync(string root)
    {
        var local = Path.Combine(root, "LocalState");
        var temporary = Path.Combine(root, "TempState");
        Directory.CreateDirectory(local);
        Directory.CreateDirectory(temporary);
        var (seal, _) = TaoLocalStoreKey.LoadOrCreate(local);
        var (store, _) = await TaoLocalStoreOpening.OpenAsync(Path.Combine(local, "tao-" + new string('c', 64) + ".db"), seal);
        await store.SaveDraftAsync("peer", new TaoChatDraft("draft", []));
        File.WriteAllText(Path.Combine(local, "tao.db"), "legacy");
        File.WriteAllText(Path.Combine(local, "tao.db.owner"), "unclaimed");
        File.WriteAllText(Path.Combine(local, "settings.json"), "{}");
        File.WriteAllText(Path.Combine(local, "profile-avatar.png"), "png");
        foreach (var directory in new[] { "account-profiles", "encrypted-files", "avatar-videos", "file-vault" })
        {
            Directory.CreateDirectory(Path.Combine(local, directory, "scope"));
            File.WriteAllText(Path.Combine(local, directory, "scope", "x"), "x");
        }
        File.WriteAllText(Path.Combine(temporary, "opened.pdf"), Marker);
        Check(TaoLocalStoreOpening.EraseWithoutAccount(local, temporary), "Nothing was erased");
        Check(Directory.GetFileSystemEntries(local).Select(Path.GetFileName).SequenceEqual(["settings.json"])
            && Directory.GetFileSystemEntries(temporary).Length == 0, "Erasing without an account left data or took the preferences");
        Check(!TaoLocalStoreOpening.EraseWithoutAccount(local, temporary), "A second erase found something");
    }

    /** No sealed column holds a value that is not "TSL1.", and the file holds none of the plaintext. */
    private static async Task RequireAllSealedAsync(string path)
    {
        SqliteConnection.ClearAllPools();
        await using (var connection = new SqliteConnection($"Data Source={path};Mode=ReadOnly;Pooling=False"))
        {
            await connection.OpenAsync();
            foreach (var (table, column) in TaoLocalStore.SealedColumns)
            {
                await using var command = connection.CreateCommand();
                command.CommandText = $"SELECT count(*) FROM {table} WHERE {column} IS NOT NULL AND substr({column}, 1, 5) != 'TSL1.';";
                Check(Convert.ToInt64(await command.ExecuteScalarAsync()) == 0, $"{table}.{column} holds a value that is not sealed");
            }
        }
        var bytes = File.ReadAllBytes(path);
        Check(bytes.AsSpan().IndexOf(Encoding.UTF8.GetBytes(Marker)) < 0, $"{Path.GetFileName(path)} still holds plaintext");
    }

    private static void Throws<T>(Action action, string message) where T : Exception
    {
        try { action(); }
        catch (T) { return; }
        throw new InvalidOperationException(message);
    }

    private static async Task ThrowsAsync<T>(Func<Task> action, string message) where T : Exception
    {
        try { await action(); }
        catch (T) { return; }
        throw new InvalidOperationException(message);
    }

    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
