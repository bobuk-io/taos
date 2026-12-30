using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Data.Sqlite;

namespace TaoWindows;

internal sealed partial class TaoLocalStore
{
    private readonly string _connectionString;
    private readonly string _databasePath;
    private readonly TaoLocalSeal _seal;
    /** The account's key chains and server rules, by which offered keys are pinned. */
    internal TaoServerFacts Facts { get; init; } = TaoServerFacts.Shared;

    /** <paramref name="seal"/>: the store key (docs/client.md "Local store encryption"); the process's key when omitted. */
    internal TaoLocalStore(string databasePath, TaoLocalSeal? seal = null)
    {
        _databasePath = databasePath;
        _seal = seal ?? TaoLocalSeal.Process ?? throw new InvalidOperationException("The local store key is not loaded.");
        _connectionString = new SqliteConnectionStringBuilder
        {
            DataSource = databasePath,
            Mode = SqliteOpenMode.ReadWriteCreate
        }.ToString();
    }

    internal async Task InitializeAsync(CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            CREATE TABLE IF NOT EXISTS chat_preferences(chat_id TEXT PRIMARY KEY, pinned INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS chat_drafts(chat_id TEXT PRIMARY KEY, payload_json TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS thread_drafts(chat_id TEXT NOT NULL, thread_root_id TEXT NOT NULL, text TEXT NOT NULL,
                PRIMARY KEY(chat_id, thread_root_id));
            CREATE TABLE IF NOT EXISTS local_read_state(chat_id TEXT PRIMARY KEY, position INTEGER NOT NULL DEFAULT 0, unread INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS message_forwards(message_id TEXT PRIMARY KEY, author_json TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS message_calls(message_id TEXT PRIMARY KEY, call_json TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS message_call_summaries(message_id TEXT PRIMARY KEY, summary_json TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS message_replies(message_id TEXT PRIMARY KEY, reply_to_json TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS unread_messages(message_id TEXT PRIMARY KEY, quiet INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS contacts (
                account_id TEXT PRIMARY KEY,
                display_name TEXT NOT NULL,
                encryption_public_key TEXT NOT NULL,
                signing_public_key TEXT NOT NULL,
                kind TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS contact_profiles (
                account_id TEXT PRIMARY KEY,
                display_name TEXT NOT NULL,
                avatar_filename TEXT,
                avatar_mime_type TEXT,
                avatar_data TEXT,
                avatar_document_type TEXT,
                avatar_description TEXT,
                avatar_source TEXT,
                avatar_video_json TEXT
            );
            CREATE TABLE IF NOT EXISTS messages (
                message_id TEXT PRIMARY KEY,
                contact_id TEXT NOT NULL,
                direction TEXT NOT NULL,
                text TEXT NOT NULL,
                sent_at INTEGER NOT NULL,
                server_sequence INTEGER,
                status TEXT NOT NULL,
                envelope_json TEXT
            );
            CREATE INDEX IF NOT EXISTS messages_by_contact
                ON messages(contact_id, server_sequence, sent_at);
            CREATE TABLE IF NOT EXISTS processed_stream_updates (
                message_id TEXT PRIMARY KEY
            );
            CREATE TABLE IF NOT EXISTS message_aliases (
                message_id TEXT PRIMARY KEY,
                client_message_id TEXT,
                transport_message_id TEXT
            );
            CREATE INDEX IF NOT EXISTS message_aliases_by_client_id
                ON message_aliases(client_message_id);
            CREATE INDEX IF NOT EXISTS message_aliases_by_transport_id
                ON message_aliases(transport_message_id);
            CREATE TABLE IF NOT EXISTS message_threads (
                message_id TEXT PRIMARY KEY,
                thread_root_id TEXT
            );
            CREATE INDEX IF NOT EXISTS message_threads_by_root
                ON message_threads(thread_root_id);
            CREATE TABLE IF NOT EXISTS message_button_replies (
                message_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                chat_text TEXT NOT NULL,
                message_text TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS message_origins (
                message_id TEXT PRIMARY KEY,
                surface TEXT,
                label TEXT
            );
            CREATE TABLE IF NOT EXISTS message_attachments (
                message_id TEXT NOT NULL,
                position INTEGER NOT NULL,
                kind TEXT NOT NULL,
                filename TEXT NOT NULL,
                mime_type TEXT NOT NULL,
                document_type TEXT,
                data TEXT NOT NULL,
                description TEXT,
                blob_json TEXT,
                media_json TEXT,
                PRIMARY KEY(message_id, position)
            );
            CREATE TABLE IF NOT EXISTS message_contact_cards (
                message_id TEXT PRIMARY KEY,
                account_id TEXT NOT NULL,
                display_name TEXT,
                kind TEXT,
                signing_public_key TEXT NOT NULL,
                encryption_public_key TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS answered_bot_messages (
                message_id TEXT PRIMARY KEY
            );
            CREATE TABLE IF NOT EXISTS message_secret_requests (
                message_id TEXT PRIMARY KEY,
                request_id TEXT NOT NULL UNIQUE,
                prompt TEXT NOT NULL,
                placeholder TEXT
            );
            CREATE TABLE IF NOT EXISTS answered_secret_requests (
                request_id TEXT PRIMARY KEY
            );
            CREATE TABLE IF NOT EXISTS message_reactions (
                message_id TEXT NOT NULL,
                reactor_account_id TEXT NOT NULL,
                emoji TEXT NOT NULL,
                PRIMARY KEY(message_id, reactor_account_id, emoji)
            );
            CREATE TABLE IF NOT EXISTS message_edits (
                message_id TEXT PRIMARY KEY
            );
            CREATE TABLE IF NOT EXISTS message_read_receipts (
                message_id TEXT NOT NULL,
                reader_account_id TEXT NOT NULL,
                PRIMARY KEY(message_id, reader_account_id)
            );
            CREATE TABLE IF NOT EXISTS processed_message_controls (
                message_id TEXT PRIMARY KEY
            );
            CREATE TABLE IF NOT EXISTS sent_read_receipts (
                message_id TEXT PRIMARY KEY
            );
            CREATE TABLE IF NOT EXISTS outbox (
                message_id TEXT PRIMARY KEY,
                contact_id TEXT NOT NULL,
                envelope_json TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                is_self_sync INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS we_state(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            """ + "\n" + AccountStateTable + "\n" + PreviewTables;
        await command.ExecuteNonQueryAsync(cancellationToken);
        // Existing databases predate lazy attachment descriptors, video details and roster/video avatars.
        await AddColumnIfMissingAsync(connection, "message_attachments", "blob_json", cancellationToken);
        await AddColumnIfMissingAsync(connection, "message_attachments", "media_json", cancellationToken);
        await AddColumnIfMissingAsync(connection, "contact_profiles", "avatar_source", cancellationToken);
        await AddColumnIfMissingAsync(connection, "contact_profiles", "avatar_video_json", cancellationToken);
        // docs/client.md "Key pinning and the safety code": the verified bundle, the key held aside and the verified mark.
        await AddColumnIfMissingAsync(connection, "contacts", "key_bundle_json", cancellationToken);
        await AddColumnIfMissingAsync(connection, "contacts", "pending_keys_json", cancellationToken);
        await AddColumnIfMissingAsync(connection, "contacts", "keys_verified_at", cancellationToken);
        // docs/protocol.md "Account trust": whether the server reads what is sent to the contact.
        await AddColumnIfMissingAsync(connection, "contacts", "trust", cancellationToken);
        // docs/protocol.md "Technical accounts" & "Notification sounds".
        await AddColumnIfMissingAsync(connection, "contacts", "technical", cancellationToken, "INTEGER NOT NULL DEFAULT 0");
        await AddColumnIfMissingAsync(connection, "contacts", "notification_sound", cancellationToken);
        await InitializeRetainedControlsAsync(connection, cancellationToken);
        await InitializeLocationsAsync(connection, cancellationToken);
        await InitializeDeletionsAsync(connection, cancellationToken);
        await InitializeChatChangesAsync(connection, cancellationToken);
        await SealOrCheckAsync(connection, cancellationToken);
    }

    private static async Task AddColumnIfMissingAsync(SqliteConnection connection, string table, string column, CancellationToken cancellationToken, string definition = "TEXT")
    {
        await using var columns = connection.CreateCommand();
        columns.CommandText = $"PRAGMA table_info({table});";
        var exists = false;
        await using (var reader = await columns.ExecuteReaderAsync(cancellationToken))
            while (await reader.ReadAsync(cancellationToken)) exists |= reader.GetString(1) == column;
        if (exists) return;
        await using var migrate = connection.CreateCommand();
        migrate.CommandText = $"ALTER TABLE {table} ADD COLUMN {column} {definition};";
        await migrate.ExecuteNonQueryAsync(cancellationToken);
    }

    internal async Task<IReadOnlyList<TaoContact>> GetContactsAsync(CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT
                contacts.account_id,
                CASE WHEN contacts.kind = 'system' THEN contacts.display_name ELSE COALESCE(NULLIF(contact_profiles.display_name, ''), contacts.display_name) END,
                contacts.encryption_public_key,
                contacts.signing_public_key,
                contacts.kind,
                contact_profiles.avatar_filename,
                contact_profiles.avatar_mime_type,
                contact_profiles.avatar_data,
                contact_profiles.avatar_document_type,
                contact_profiles.avatar_description,
                contact_profiles.avatar_video_json,
                contacts.key_bundle_json,
                contacts.pending_keys_json,
                contacts.keys_verified_at,
                contacts.trust,
                contacts.technical,
                contacts.notification_sound
            FROM contacts
            LEFT JOIN contact_profiles ON contact_profiles.account_id = contacts.account_id
            ORDER BY CASE WHEN contacts.kind = 'system' THEN contacts.display_name ELSE COALESCE(NULLIF(contact_profiles.display_name, ''), contacts.display_name) END COLLATE NOCASE,
                contacts.account_id;
            """;
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        var contacts = new List<TaoContact>();
        while (await reader.ReadAsync(cancellationToken))
        {
            contacts.Add(new TaoContact(
                reader.GetString(0),
                reader.GetString(1),
                reader.GetString(2),
                reader.GetString(3),
                reader.GetString(4),
                reader.IsDBNull(7)
                    ? null
                    : new TaoMessageAttachmentPayload(
                        "image",
                        reader.IsDBNull(5) ? "avatar" : reader.GetString(5),
                        reader.IsDBNull(6) ? "image" : reader.GetString(6),
                        reader.GetString(7),
                        reader.IsDBNull(8) ? null : reader.GetString(8),
                        reader.IsDBNull(9) ? null : reader.GetString(9)),
                reader.IsDBNull(10) ? null : TaoAvatarVideo.Valid(JsonSerializer.Deserialize<TaoAvatarVideo>(reader.GetString(10))),
                reader.IsDBNull(11) ? null : DeserializeKeyBundle(reader.GetString(11)),
                reader.IsDBNull(12) ? null : PendingKeys.FromJson(reader.GetString(12)),
                reader.IsDBNull(13) || !long.TryParse(reader.GetString(13), out var verifiedAt) ? null : verifiedAt,
                reader.IsDBNull(14) ? null : TaoServerTrust.Normalize(reader.GetString(14)),
                !reader.IsDBNull(15) && reader.GetInt64(15) != 0,
                reader.IsDBNull(16) ? null : TaoNotificationSounds.Parse(reader.GetString(16))));
        }
        return contacts;
    }

    /**
     * An IAM: the name always, the avatar (with its video hint) only when the IAM has one. An IAM
     * without an avatar keeps the one the contact has; the roster is what clears it.
     */
    internal async Task SaveContactProfileAsync(
        string accountId,
        string displayName,
        TaoMessageAttachmentPayload? avatar,
        TaoAvatarVideo? avatarVideo = null,
        CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = avatar is null
            ? """
            INSERT INTO contact_profiles(account_id, display_name)
            VALUES($accountId, $displayName)
            ON CONFLICT(account_id) DO UPDATE SET display_name = excluded.display_name;
            """
            : """
            INSERT INTO contact_profiles(
                account_id, display_name, avatar_filename, avatar_mime_type, avatar_data,
                avatar_document_type, avatar_description, avatar_source, avatar_video_json)
            VALUES($accountId, $displayName, $avatarFilename, $avatarMimeType, $avatarData,
                $avatarDocumentType, $avatarDescription, NULL, $avatarVideo)
            ON CONFLICT(account_id) DO UPDATE SET
                display_name = excluded.display_name,
                avatar_filename = excluded.avatar_filename,
                avatar_mime_type = excluded.avatar_mime_type,
                avatar_data = excluded.avatar_data,
                avatar_document_type = excluded.avatar_document_type,
                avatar_description = excluded.avatar_description,
                -- The same picture the roster sent keeps its source, so the next sync need not decode it again.
                avatar_source = CASE WHEN contact_profiles.avatar_data IS excluded.avatar_data THEN contact_profiles.avatar_source END,
                avatar_video_json = excluded.avatar_video_json;
            """;
        command.Parameters.AddWithValue("$accountId", accountId);
        command.Parameters.AddWithValue("$displayName", displayName);
        AddAvatarParameters(command, avatar, TaoAvatarVideo.Valid(avatarVideo));
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    /** The digest of the roster avatar each contact's stored avatar was made from (absent after an IAM replaced it). */
    internal async Task<IReadOnlyDictionary<string, string>> GetContactAvatarSourcesAsync(CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT account_id, avatar_source FROM contact_profiles WHERE avatar_source IS NOT NULL;";
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        var sources = new Dictionary<string, string>(StringComparer.Ordinal);
        while (await reader.ReadAsync(cancellationToken)) sources[reader.GetString(0)] = reader.GetString(1);
        return sources;
    }

    /**
     * Roster/account avatars are the broker's current public profile: they set or clear the stored avatar
     * and video hint, without touching an IAM name. <see cref="TaoRosterAvatar.KeepImage"/> keeps an avatar
     * already made from the same roster picture.
     */
    internal async Task SaveRosterAvatarsAsync(IReadOnlyList<TaoRosterAvatar> avatars, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        foreach (var entry in avatars)
        {
            await using var command = connection.CreateCommand();
            command.Transaction = transaction;
            command.CommandText = entry.KeepImage
                ? """
                INSERT INTO contact_profiles(account_id, display_name, avatar_video_json)
                VALUES($accountId, '', $avatarVideo)
                ON CONFLICT(account_id) DO UPDATE SET avatar_video_json = excluded.avatar_video_json;
                """
                : """
                INSERT INTO contact_profiles(
                    account_id, display_name, avatar_filename, avatar_mime_type, avatar_data,
                    avatar_document_type, avatar_description, avatar_source, avatar_video_json)
                VALUES($accountId, '', $avatarFilename, $avatarMimeType, $avatarData,
                    $avatarDocumentType, $avatarDescription, $avatarSource, $avatarVideo)
                ON CONFLICT(account_id) DO UPDATE SET
                    avatar_filename = excluded.avatar_filename,
                    avatar_mime_type = excluded.avatar_mime_type,
                    avatar_data = excluded.avatar_data,
                    avatar_document_type = excluded.avatar_document_type,
                    avatar_description = excluded.avatar_description,
                    avatar_source = excluded.avatar_source,
                    avatar_video_json = excluded.avatar_video_json;
                """;
            command.Parameters.AddWithValue("$accountId", entry.AccountId);
            command.Parameters.AddWithValue("$avatarSource", (object?)entry.Source ?? DBNull.Value);
            AddAvatarParameters(command, entry.Avatar, TaoAvatarVideo.Valid(entry.AvatarVideo));
            await command.ExecuteNonQueryAsync(cancellationToken);
        }
        await transaction.CommitAsync(cancellationToken);
    }

    private static void AddAvatarParameters(SqliteCommand command, TaoMessageAttachmentPayload? avatar, TaoAvatarVideo? avatarVideo)
    {
        command.Parameters.AddWithValue("$avatarFilename", (object?)avatar?.Filename ?? DBNull.Value);
        command.Parameters.AddWithValue("$avatarMimeType", (object?)avatar?.MimeType ?? DBNull.Value);
        command.Parameters.AddWithValue("$avatarData", (object?)avatar?.Data ?? DBNull.Value);
        command.Parameters.AddWithValue("$avatarDocumentType", (object?)avatar?.DocumentType ?? DBNull.Value);
        command.Parameters.AddWithValue("$avatarDescription", (object?)avatar?.Description ?? DBNull.Value);
        command.Parameters.AddWithValue("$avatarVideo", avatarVideo is null ? DBNull.Value : JsonSerializer.Serialize(avatarVideo));
    }

    private static KeyBundle? DeserializeKeyBundle(string json)
    {
        try { return JsonSerializer.Deserialize<KeyBundle>(json); } catch (JsonException) { return null; }
    }

    /// <summary>
    /// The keys a roster row offers go through the pin (docs/client.md "Key pinning and the safety code"): the first
    /// keys are kept, the same keys pass, a rotation the account signed is taken, other keys are held aside, and keys
    /// that are not the account's leave the stored row alone. Returns the names of the contacts whose key was newly
    /// held aside, for the notice.
    /// </summary>
    internal async Task<IReadOnlyList<string>> ReplaceRosterAsync(
        IReadOnlyList<TaoContact> contacts,
        IReadOnlyList<string> removedAccountIds,
        CancellationToken cancellationToken = default)
    {
        var held = new List<string>();
        var existingById = (await GetContactsAsync(cancellationToken)).ToDictionary(contact => contact.AccountId, StringComparer.Ordinal);
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        foreach (var accountId in removedAccountIds)
        {
            await using var remove = connection.CreateCommand();
            remove.Transaction = transaction;
            remove.CommandText = """
                DELETE FROM message_reactions WHERE message_id IN
                    (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM message_edits WHERE message_id IN
                    (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM message_read_receipts WHERE message_id IN
                    (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM sent_read_receipts WHERE message_id IN
                    (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM message_aliases WHERE message_id IN
                    (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM message_threads WHERE message_id IN
                    (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM message_button_replies WHERE message_id IN
                    (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM message_origins WHERE message_id IN
                    (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM message_attachments WHERE message_id IN
                    (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM message_contact_cards WHERE message_id IN
                    (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM message_locations WHERE message_id IN
                    (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM answered_bot_messages WHERE message_id IN
                    (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM answered_secret_requests WHERE request_id IN
                    (SELECT request_id FROM message_secret_requests WHERE message_id IN
                        (SELECT message_id FROM messages WHERE contact_id = $accountId));
                DELETE FROM message_secret_requests WHERE message_id IN
                    (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM message_forwards WHERE message_id IN (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM message_calls WHERE message_id IN (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM message_call_summaries WHERE message_id IN (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM message_replies WHERE message_id IN (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM unread_messages WHERE message_id IN (SELECT message_id FROM messages WHERE contact_id = $accountId);
                DELETE FROM chat_drafts WHERE chat_id = $accountId;
                DELETE FROM thread_drafts WHERE chat_id = $accountId;
                DELETE FROM chat_preferences WHERE chat_id = $accountId;
                DELETE FROM local_read_state WHERE chat_id = $accountId;
                DELETE FROM retained_message_controls WHERE contact_id = $accountId;
                DELETE FROM contacts WHERE account_id = $accountId;
                DELETE FROM contact_profiles WHERE account_id = $accountId;
                DELETE FROM messages WHERE contact_id = $accountId;
                DELETE FROM outbox WHERE contact_id = $accountId;
                """;
            remove.Parameters.AddWithValue("$accountId", accountId);
            await remove.ExecuteNonQueryAsync(cancellationToken);
        }

        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        foreach (var offered in contacts)
        {
            existingById.TryGetValue(offered.AccountId, out var existing);
            var contact = offered;
            // The account's own Saved Messages pin (kind "system") is this device's own keys: never an unsigned hold.
            switch (TaoKeyPinning.Decide(existing, offered.AccountId, offered.SigningPublicKey, offered.EncryptionPublicKey, offered.KeyBundle, now,
                bundleRequired: offered.Kind == "system" ? false : null, facts: Facts))
            {
                case TaoKeyPinning.Decision.Apply apply:
                {
                    // docs/client.md "Key rotation" (Contacts): a reissue along the chain is taken, not silently — the verified
                    // mark goes and the chat gets a note.
                    var reissued = IsKeyReissue(existing, apply.SigningPublicKey);
                    var rotated = existing is not null && (existing.EncryptionPublicKey != apply.EncryptionPublicKey || reissued);
                    if (reissued) await NoteKeyReissueAsync(connection, transaction, offered.AccountId, now, cancellationToken);
                    var pending = existing?.PendingKeys;
                    if (rotated || pending?.EncryptionPublicKey == apply.EncryptionPublicKey) pending = null;
                    contact = offered with
                    {
                        SigningPublicKey = apply.SigningPublicKey,
                        EncryptionPublicKey = apply.EncryptionPublicKey,
                        KeyBundle = apply.KeyBundle,
                        PendingKeys = pending,
                        KeysVerifiedAt = existing is null || rotated ? null : existing.KeysVerifiedAt,
                    };
                    break;
                }
                case TaoKeyPinning.Decision.Hold hold:
                {
                    if (existing is null) continue;
                    if (existing.PendingKeys?.EncryptionPublicKey != hold.Pending.EncryptionPublicKey) held.Add(offered.DisplayName);
                    contact = offered with
                    {
                        SigningPublicKey = existing.SigningPublicKey,
                        EncryptionPublicKey = existing.EncryptionPublicKey,
                        KeyBundle = existing.KeyBundle,
                        PendingKeys = hold.Pending,
                        KeysVerifiedAt = existing.KeysVerifiedAt,
                    };
                    break;
                }
                case TaoKeyPinning.Decision.Unsigned unsigned:
                    // Stored (messages are read), sending paused until a bundle, Accept Key or the code.
                    contact = offered with
                    {
                        SigningPublicKey = unsigned.SigningPublicKey,
                        EncryptionPublicKey = unsigned.EncryptionPublicKey,
                        KeyBundle = null,
                        PendingKeys = unsigned.Pending,
                        KeysVerifiedAt = existing?.PendingKeys?.Unsigned == true ? existing.KeysVerifiedAt : null,
                    };
                    break;
                case TaoKeyPinning.Decision.Refuse:
                    continue; // Nothing of this payload is trusted; the stored row, if any, stays as it is.
            }
            await using var upsert = connection.CreateCommand();
            upsert.Transaction = transaction;
            upsert.CommandText = """
                INSERT INTO contacts(account_id, display_name, encryption_public_key, signing_public_key, kind,
                                     key_bundle_json, pending_keys_json, keys_verified_at, trust, technical, notification_sound)
                VALUES($accountId, $displayName, $encryptionPublicKey, $signingPublicKey, $kind,
                       $keyBundleJson, $pendingKeysJson, $keysVerifiedAt, $trust, $technical, $notificationSound)
                ON CONFLICT(account_id) DO UPDATE SET
                    display_name = excluded.display_name,
                    encryption_public_key = excluded.encryption_public_key,
                    signing_public_key = excluded.signing_public_key,
                    kind = excluded.kind,
                    key_bundle_json = excluded.key_bundle_json,
                    pending_keys_json = excluded.pending_keys_json,
                    keys_verified_at = excluded.keys_verified_at,
                    trust = COALESCE(excluded.trust, contacts.trust),
                    technical = excluded.technical,
                    notification_sound = excluded.notification_sound;
                """;
            upsert.Parameters.AddWithValue("$accountId", contact.AccountId);
            upsert.Parameters.AddWithValue("$displayName", contact.DisplayName);
            upsert.Parameters.AddWithValue("$encryptionPublicKey", contact.EncryptionPublicKey);
            upsert.Parameters.AddWithValue("$signingPublicKey", contact.SigningPublicKey);
            upsert.Parameters.AddWithValue("$kind", contact.Kind);
            upsert.Parameters.AddWithValue("$keyBundleJson", contact.KeyBundle is null ? DBNull.Value : JsonSerializer.Serialize(contact.KeyBundle));
            upsert.Parameters.AddWithValue("$pendingKeysJson", contact.PendingKeys is null ? DBNull.Value : contact.PendingKeys.ToJson());
            upsert.Parameters.AddWithValue("$keysVerifiedAt", contact.KeysVerifiedAt is null ? DBNull.Value : contact.KeysVerifiedAt.Value.ToString());
            // A source that does not say (an older broker, a We member) keeps what the roster said: COALESCE above.
            upsert.Parameters.AddWithValue("$trust", (object?)TaoServerTrust.Normalize(contact.Trust) ?? DBNull.Value);
            upsert.Parameters.AddWithValue("$technical", contact.Technical ? 1 : 0);
            upsert.Parameters.AddWithValue("$notificationSound", (object?)TaoNotificationSounds.Parse(contact.NotificationSound) ?? DBNull.Value);
            await upsert.ExecuteNonQueryAsync(cancellationToken);
        }
        await transaction.CommitAsync(cancellationToken);
        return held;
    }

    /// <summary>**Accept new key**: the held keys replace the pin; the verified mark goes with the old key.</summary>
    internal async Task AcceptPendingKeysAsync(string accountId, CancellationToken cancellationToken = default, PendingKeys? expected = null)
    {
        var contact = (await GetContactsAsync(cancellationToken)).FirstOrDefault(c => c.AccountId == accountId);
        if (contact?.PendingKeys is not { } pending) return;
        if (expected is not null && (pending.EncryptionPublicKey != expected.EncryptionPublicKey
            || pending.SigningPublicKey != expected.SigningPublicKey || pending.KeyBundle != expected.KeyBundle)) return;
        // docs/client.md "Retired keys": accepting a key a conflicting chain brought takes that chain.
        Facts.KeyChains.AcceptConflict(accountId, pending.SigningPublicKey);
        await using var connection = await OpenAsync(cancellationToken);
        await using var update = connection.CreateCommand();
        update.CommandText = """
            UPDATE contacts SET encryption_public_key = $encryptionPublicKey, signing_public_key = $signingPublicKey,
                key_bundle_json = $keyBundleJson, pending_keys_json = NULL, keys_verified_at = NULL
            WHERE account_id = $accountId AND pending_keys_json = $pending;
            """;
        update.Parameters.AddWithValue("$pending", JsonSerializer.Serialize(pending));
        update.Parameters.AddWithValue("$accountId", accountId);
        update.Parameters.AddWithValue("$encryptionPublicKey", pending.EncryptionPublicKey);
        update.Parameters.AddWithValue("$signingPublicKey", pending.SigningPublicKey ?? contact.SigningPublicKey);
        update.Parameters.AddWithValue("$keyBundleJson", pending.KeyBundle is null ? DBNull.Value : JsonSerializer.Serialize(pending.KeyBundle));
        await update.ExecuteNonQueryAsync(cancellationToken);
    }

    /// <summary>**Mark as verified** after comparing the safety code, or unmark; local to this PC.</summary>
    internal async Task SetKeysVerifiedAsync(string accountId, bool verified, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var update = connection.CreateCommand();
        update.CommandText = "UPDATE contacts SET keys_verified_at = $verifiedAt WHERE account_id = $accountId;";
        update.Parameters.AddWithValue("$accountId", accountId);
        update.Parameters.AddWithValue("$verifiedAt", verified ? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds().ToString() : DBNull.Value);
        await update.ExecuteNonQueryAsync(cancellationToken);
        if (verified) await DismissKeyReissueNoteAsync(accountId, cancellationToken); // Marking verified dismisses the note.
    }

    internal async Task<IReadOnlyList<TaoStoredMessage>> GetMessagesAsync(
        string contactId,
        CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        return await ReadMessagesAsync(connection, contactId, null, cancellationToken);
    }

    /** The chat's messages in their order; only those in <paramref name="messageIds"/> when it is given. */
    private static async Task<IReadOnlyList<TaoStoredMessage>> ReadMessagesAsync(
        SqliteConnection connection,
        string contactId,
        IReadOnlyCollection<string>? messageIds,
        CancellationToken cancellationToken)
    {
        var chosen = messageIds is null ? "" : " AND m.message_id IN (SELECT value FROM json_each($ids))";
        var ids = messageIds is null ? null : JsonSerializer.Serialize(messageIds);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT m.message_id, m.contact_id, m.direction, tsl_open('messages.text', m.text), m.sent_at,
                   m.server_sequence, m.status, a.client_message_id, a.transport_message_id,
                   EXISTS(SELECT 1 FROM message_edits e WHERE e.message_id = m.message_id),
                   EXISTS(SELECT 1 FROM message_read_receipts r WHERE r.message_id = m.message_id),
                   t.thread_root_id,
                   (SELECT count(*) FROM message_threads replies
                    WHERE replies.thread_root_id = m.message_id
                        OR replies.thread_root_id = a.client_message_id
                        OR replies.thread_root_id = a.transport_message_id),
                   EXISTS(SELECT 1 FROM answered_bot_messages b WHERE b.message_id = m.message_id),
                   tsl_open('message_button_replies.title', b.title), tsl_open('message_button_replies.chat_text', b.chat_text),
                   tsl_open('message_button_replies.message_text', b.message_text),
                   s.request_id, tsl_open('message_secret_requests.prompt', s.prompt), tsl_open('message_secret_requests.placeholder', s.placeholder),
                   EXISTS(SELECT 1 FROM answered_secret_requests a WHERE a.request_id = s.request_id),
                   o.surface, o.label,
                   tsl_open('message_contact_cards.account_id', c.account_id), tsl_open('message_contact_cards.display_name', c.display_name),
                   tsl_open('message_contact_cards.kind', c.kind), tsl_open('message_contact_cards.signing_public_key', c.signing_public_key),
                   tsl_open('message_contact_cards.encryption_public_key', c.encryption_public_key),
                   tsl_open('message_locations.location_json', l.location_json)
            FROM messages m
            LEFT JOIN message_aliases a ON a.message_id = m.message_id
            LEFT JOIN message_threads t ON t.message_id = m.message_id
            LEFT JOIN message_button_replies b ON b.message_id = m.message_id
            LEFT JOIN message_secret_requests s ON s.message_id = m.message_id
            LEFT JOIN message_origins o ON o.message_id = m.message_id
            LEFT JOIN message_contact_cards c ON c.message_id = m.message_id
            LEFT JOIN message_locations l ON l.message_id = m.message_id
            WHERE m.contact_id = $contactId
            """ + chosen + " ORDER BY CASE WHEN m.sent_at < 100000000000 THEN m.sent_at * 1000 ELSE m.sent_at END, m.message_id;";
        command.Parameters.AddWithValue("$contactId", contactId);
        if (ids is not null) command.Parameters.AddWithValue("$ids", ids);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        var messages = new List<TaoStoredMessage>();
        while (await reader.ReadAsync(cancellationToken))
        {
            messages.Add(new TaoStoredMessage(
                reader.GetString(0),
                reader.GetString(1),
                reader.GetString(2),
                reader.GetString(3),
                TaoTimestamp.Milliseconds(reader.GetInt64(4)),
                reader.IsDBNull(5) ? null : reader.GetInt64(5),
                reader.GetString(6),
                reader.IsDBNull(7) ? null : reader.GetString(7),
                reader.IsDBNull(8) ? null : reader.GetString(8),
                reader.GetBoolean(9),
                reader.GetBoolean(10),
                null,
                reader.IsDBNull(11) ? null : reader.GetString(11),
                reader.GetInt32(12),
                reader.GetBoolean(13),
                reader.IsDBNull(14) ? null : new TaoButtonReplyPayload(
                    reader.GetString(14),
                    reader.GetString(15),
                    reader.GetString(16)),
                reader.IsDBNull(17) ? null : new TaoSecretRequestInfo(
                    reader.GetString(17),
                    reader.GetString(18),
                    reader.IsDBNull(19) ? null : reader.GetString(19),
                    reader.GetBoolean(20)),
                Origin: reader.IsDBNull(21) && reader.IsDBNull(22) ? null : new TaoMessageOrigin(
                    reader.IsDBNull(21) ? null : reader.GetString(21),
                    reader.IsDBNull(22) ? null : reader.GetString(22)),
                ContactCard: ReadContactCard(reader, 23),
                Location: ReadLocation(reader, 28)));
        }

        await using var reactions = connection.CreateCommand();
        reactions.CommandText = """
            SELECT r.message_id, r.reactor_account_id, r.emoji
            FROM message_reactions r
            JOIN messages m ON m.message_id = r.message_id
            WHERE m.contact_id = $contactId
            """ + chosen + " ORDER BY r.emoji, r.reactor_account_id;";
        reactions.Parameters.AddWithValue("$contactId", contactId);
        if (ids is not null) reactions.Parameters.AddWithValue("$ids", ids);
        await using var reactionReader = await reactions.ExecuteReaderAsync(cancellationToken);
        var reactionsByMessage = new Dictionary<string, List<TaoStoredReaction>>();
        while (await reactionReader.ReadAsync(cancellationToken))
        {
            var messageId = reactionReader.GetString(0);
            if (!reactionsByMessage.TryGetValue(messageId, out var messageReactions))
            {
                messageReactions = [];
                reactionsByMessage.Add(messageId, messageReactions);
            }
            messageReactions.Add(new TaoStoredReaction(
                reactionReader.GetString(1),
                reactionReader.GetString(2)));
        }

        var attachmentsByMessage = new Dictionary<string, List<TaoMessageAttachmentPayload>>();
        await using var attachments = connection.CreateCommand();
        attachments.CommandText = """
            SELECT a.message_id, a.kind, tsl_open('message_attachments.filename', a.filename), a.mime_type,
                   tsl_open('message_attachments.data', a.data), a.document_type, tsl_open('message_attachments.description', a.description),
                   tsl_open('message_attachments.blob_json', a.blob_json), tsl_open('message_attachments.media_json', a.media_json)
            FROM message_attachments a
            JOIN messages m ON m.message_id = a.message_id
            WHERE m.contact_id = $contactId
            """ + chosen + " ORDER BY a.message_id, a.position;";
        attachments.Parameters.AddWithValue("$contactId", contactId);
        if (ids is not null) attachments.Parameters.AddWithValue("$ids", ids);
        await using var attachmentReader = await attachments.ExecuteReaderAsync(cancellationToken);
        while (await attachmentReader.ReadAsync(cancellationToken))
        {
            var messageId = attachmentReader.GetString(0);
            if (!attachmentsByMessage.TryGetValue(messageId, out var messageAttachments))
            {
                messageAttachments = [];
                attachmentsByMessage.Add(messageId, messageAttachments);
            }
            messageAttachments.Add(WithMedia(new TaoMessageAttachmentPayload(
                attachmentReader.GetString(1),
                attachmentReader.GetString(2),
                attachmentReader.GetString(3),
                attachmentReader.GetString(4),
                attachmentReader.IsDBNull(5) ? null : attachmentReader.GetString(5),
                attachmentReader.IsDBNull(6) ? null : attachmentReader.GetString(6),
                attachmentReader.IsDBNull(7) ? null : JsonSerializer.Deserialize<TaoBlobDescriptor>(attachmentReader.GetString(7))),
                attachmentReader.IsDBNull(8) ? null : attachmentReader.GetString(8)));
        }

        return TaoTimestamp.Order(messages).Select(message => message with
        {
            Reactions = reactionsByMessage.GetValueOrDefault(message.MessageId) ?? [],
            Attachments = attachmentsByMessage.GetValueOrDefault(message.MessageId) ?? []
        }).ToList();
    }

    internal async Task SaveOutgoingAsync(
        string messageId,
        string contactId,
        string text,
        long sentAt,
        string envelopeJson,
        string? clientMessageId = null,
        string? transportMessageId = null,
        string? threadRootMessageId = null,
        TaoButtonReplyPayload? buttonReply = null,
        IReadOnlyList<TaoMessageAttachmentPayload>? attachments = null,
        TaoContactCard? contactCard = null,
        CancellationToken cancellationToken = default,
        TaoLocation? location = null)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        await using var message = connection.CreateCommand();
        message.Transaction = transaction;
        message.CommandText = """
            INSERT INTO messages(message_id, contact_id, direction, text, sent_at, status, envelope_json)
            VALUES($messageId, $contactId, 'outgoing', tsl_seal('messages.text', $text), $sentAt, 'pending',
                tsl_seal('messages.envelope_json', $envelopeJson))
            ON CONFLICT(message_id) DO NOTHING;
            """;
        message.Parameters.AddWithValue("$messageId", messageId);
        message.Parameters.AddWithValue("$contactId", contactId);
        message.Parameters.AddWithValue("$text", text);
        message.Parameters.AddWithValue("$sentAt", TaoTimestamp.Milliseconds(sentAt));
        message.Parameters.AddWithValue("$envelopeJson", envelopeJson);
        await message.ExecuteNonQueryAsync(cancellationToken);

        await using var alias = connection.CreateCommand();
        alias.Transaction = transaction;
        alias.CommandText = """
            INSERT INTO message_aliases(message_id, client_message_id, transport_message_id)
            VALUES($messageId, $clientMessageId, $transportMessageId)
            ON CONFLICT(message_id) DO UPDATE SET
                client_message_id = COALESCE(excluded.client_message_id, message_aliases.client_message_id),
                transport_message_id = COALESCE(excluded.transport_message_id, message_aliases.transport_message_id);
            """;
        alias.Parameters.AddWithValue("$messageId", messageId);
        alias.Parameters.AddWithValue("$clientMessageId", clientMessageId ?? messageId);
        alias.Parameters.AddWithValue("$transportMessageId", transportMessageId ?? messageId);
        await alias.ExecuteNonQueryAsync(cancellationToken);

        await using var threading = connection.CreateCommand();
        threading.Transaction = transaction;
        threading.CommandText = """
            INSERT INTO message_threads(message_id, thread_root_id)
            VALUES($messageId, $threadRootId)
            ON CONFLICT(message_id) DO UPDATE SET thread_root_id = excluded.thread_root_id;
            """;
        threading.Parameters.AddWithValue("$messageId", messageId);
        threading.Parameters.AddWithValue("$threadRootId", (object?)threadRootMessageId ?? DBNull.Value);
        await threading.ExecuteNonQueryAsync(cancellationToken);

        if (buttonReply is not null)
        {
            await SaveButtonReplyAsync(connection, transaction, messageId, buttonReply, cancellationToken);
        }
        if (attachments is { Count: > 0 })
        {
            await SaveAttachmentsAsync(connection, transaction, messageId, attachments, cancellationToken);
        }
        if (contactCard is not null)
        {
            await SaveContactCardAsync(connection, transaction, messageId, contactCard, cancellationToken);
        }
        if (location is not null) await SaveLocationAsync(connection, transaction, messageId, location, cancellationToken);

        await using var pending = connection.CreateCommand();
        pending.Transaction = transaction;
        pending.CommandText = """
            INSERT OR IGNORE INTO outbox(message_id, contact_id, envelope_json, created_at, is_self_sync)
            VALUES($messageId, $contactId, tsl_seal('outbox.envelope_json', $envelopeJson), $createdAt, 0);
            """;
        pending.Parameters.AddWithValue("$messageId", messageId);
        pending.Parameters.AddWithValue("$contactId", contactId);
        pending.Parameters.AddWithValue("$envelopeJson", envelopeJson);
        pending.Parameters.AddWithValue("$createdAt", sentAt);
        await pending.ExecuteNonQueryAsync(cancellationToken);
        await ProjectRetainedControlsAsync(connection, transaction, contactId, cancellationToken);
        await transaction.CommitAsync(cancellationToken);
    }

    internal async Task MarkBotButtonsAnsweredAsync(
        string messageId,
        CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "INSERT OR IGNORE INTO answered_bot_messages(message_id) VALUES($messageId);";
        command.Parameters.AddWithValue("$messageId", messageId);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    internal async Task MarkSecretRequestAnsweredAsync(
        string requestId,
        CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "INSERT OR IGNORE INTO answered_secret_requests(request_id) VALUES($requestId);";
        command.Parameters.AddWithValue("$requestId", requestId);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    internal async Task<bool> MarkSecretResponseShownAsync(
        string transportMessageId,
        CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "INSERT OR IGNORE INTO processed_message_controls(message_id) VALUES($messageId);";
        command.Parameters.AddWithValue("$messageId", transportMessageId);
        return await command.ExecuteNonQueryAsync(cancellationToken) > 0;
    }

    internal async Task EnqueueEnvelopeAsync(
        string messageId,
        string contactId,
        string envelopeJson,
        long createdAt,
        CancellationToken cancellationToken = default,
        bool isSelfSync = true)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            INSERT OR IGNORE INTO outbox(message_id, contact_id, envelope_json, created_at, is_self_sync)
            VALUES($messageId, $contactId, tsl_seal('outbox.envelope_json', $envelopeJson), $createdAt, $isSelfSync);
            """;
        command.Parameters.AddWithValue("$messageId", messageId);
        command.Parameters.AddWithValue("$contactId", contactId);
        command.Parameters.AddWithValue("$envelopeJson", envelopeJson);
        command.Parameters.AddWithValue("$createdAt", createdAt);
        command.Parameters.AddWithValue("$isSelfSync", isSelfSync ? 1 : 0);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    internal async Task<IReadOnlyList<PendingMessage>> GetPendingMessagesAsync(
        CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT outbox.message_id, outbox.contact_id, tsl_open('outbox.envelope_json', outbox.envelope_json),
                   outbox.is_self_sync, tsl_open('messages.text', messages.text), threads.thread_root_id,
                   tsl_open('message_button_replies.title', button.title), tsl_open('message_button_replies.chat_text', button.chat_text),
                   tsl_open('message_button_replies.message_text', button.message_text),
                   tsl_open('message_contact_cards.account_id', card.account_id), tsl_open('message_contact_cards.display_name', card.display_name),
                   tsl_open('message_contact_cards.kind', card.kind), tsl_open('message_contact_cards.signing_public_key', card.signing_public_key),
                   tsl_open('message_contact_cards.encryption_public_key', card.encryption_public_key)
            FROM outbox
            LEFT JOIN messages ON messages.message_id = outbox.message_id
            LEFT JOIN message_threads threads ON threads.message_id = outbox.message_id
            LEFT JOIN message_button_replies button ON button.message_id = outbox.message_id
            LEFT JOIN message_contact_cards card ON card.message_id = outbox.message_id
            ORDER BY outbox.created_at, outbox.message_id;
            """;
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        var pending = new List<PendingMessage>();
        while (await reader.ReadAsync(cancellationToken))
        {
            pending.Add(new PendingMessage(
                reader.GetString(0),
                reader.GetString(1),
                reader.GetString(2),
                reader.GetInt64(3) != 0,
                reader.IsDBNull(4) ? null : reader.GetString(4),
                reader.IsDBNull(5) ? null : reader.GetString(5),
                reader.IsDBNull(6) ? null : new TaoButtonReplyPayload(
                    reader.GetString(6),
                    reader.GetString(7),
                    reader.GetString(8)),
                [],
                ReadContactCard(reader, 9)));
        }
        if (pending.Count == 0)
        {
            return pending;
        }

        var attachmentsByMessage = new Dictionary<string, List<TaoMessageAttachmentPayload>>();
        await using var attachments = connection.CreateCommand();
        attachments.CommandText = """
            SELECT a.message_id, a.kind, tsl_open('message_attachments.filename', a.filename), a.mime_type,
                   tsl_open('message_attachments.data', a.data), a.document_type, tsl_open('message_attachments.description', a.description),
                   tsl_open('message_attachments.blob_json', a.blob_json), tsl_open('message_attachments.media_json', a.media_json)
            FROM message_attachments a
            JOIN outbox o ON o.message_id = a.message_id
            ORDER BY a.message_id, a.position;
            """;
        await using var attachmentReader = await attachments.ExecuteReaderAsync(cancellationToken);
        while (await attachmentReader.ReadAsync(cancellationToken))
        {
            var messageId = attachmentReader.GetString(0);
            if (!attachmentsByMessage.TryGetValue(messageId, out var messageAttachments))
            {
                messageAttachments = [];
                attachmentsByMessage.Add(messageId, messageAttachments);
            }
            messageAttachments.Add(WithMedia(new TaoMessageAttachmentPayload(
                attachmentReader.GetString(1),
                attachmentReader.GetString(2),
                attachmentReader.GetString(3),
                attachmentReader.GetString(4),
                attachmentReader.IsDBNull(5) ? null : attachmentReader.GetString(5),
                attachmentReader.IsDBNull(6) ? null : attachmentReader.GetString(6),
                attachmentReader.IsDBNull(7) ? null : JsonSerializer.Deserialize<TaoBlobDescriptor>(attachmentReader.GetString(7))),
                attachmentReader.IsDBNull(8) ? null : attachmentReader.GetString(8)));
        }

        return pending.Select(message => message with
        {
            Attachments = attachmentsByMessage.GetValueOrDefault(message.MessageId) ?? []
        }).ToList();
    }

    internal async Task MarkMessageSentAsync(
        string messageId,
        long? serverSequence,
        CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        await using var update = connection.CreateCommand();
        update.Transaction = transaction;
        update.CommandText = """
            UPDATE messages
            SET status = 'sent',
                server_sequence = COALESCE($serverSequence, server_sequence),
                envelope_json = NULL
            WHERE message_id = $messageId;
            """;
        update.Parameters.AddWithValue("$messageId", messageId);
        update.Parameters.AddWithValue("$serverSequence", (object?)serverSequence ?? DBNull.Value);
        await update.ExecuteNonQueryAsync(cancellationToken);

        await using var remove = connection.CreateCommand();
        remove.Transaction = transaction;
        remove.CommandText = "DELETE FROM outbox WHERE message_id = $messageId;";
        remove.Parameters.AddWithValue("$messageId", messageId);
        await remove.ExecuteNonQueryAsync(cancellationToken);
        await transaction.CommitAsync(cancellationToken);
    }

    internal async Task MarkMessageSentAndQueueSyncAsync(
        string messageId,
        long serverSequence,
        string contactId,
        string syncMessageId,
        string syncEnvelopeJson,
        long createdAt,
        CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = """
            UPDATE messages
            SET status = 'sent', server_sequence = $serverSequence, envelope_json = NULL
            WHERE message_id = $messageId;
            DELETE FROM outbox WHERE message_id = $messageId;
            INSERT OR IGNORE INTO outbox(message_id, contact_id, envelope_json, created_at, is_self_sync)
            VALUES($syncMessageId, $contactId, tsl_seal('outbox.envelope_json', $syncEnvelopeJson), $createdAt, 1);
            """;
        command.Parameters.AddWithValue("$messageId", messageId);
        command.Parameters.AddWithValue("$serverSequence", serverSequence);
        command.Parameters.AddWithValue("$syncMessageId", syncMessageId);
        command.Parameters.AddWithValue("$contactId", contactId);
        command.Parameters.AddWithValue("$syncEnvelopeJson", syncEnvelopeJson);
        command.Parameters.AddWithValue("$createdAt", createdAt);
        await command.ExecuteNonQueryAsync(cancellationToken);
        await transaction.CommitAsync(cancellationToken);
    }

    /** <paramref name="orderAt"/>: the payload's `reacted_at` (docs/protocol.md "The order of updates"), else <paramref name="sentAt"/> stands in. */
    internal Task ApplyReactionAsync(string transportMessageId, string contactId, string targetMessageId,
        string reactorAccountId, string emoji, bool add, CancellationToken cancellationToken = default,
        long? serverSequence = null, long? sentAt = null, long? orderAt = null) =>
        RetainControlAsync(transportMessageId, contactId, targetMessageId, "reaction", "", reactorAccountId, emoji, "", add, serverSequence, sentAt, orderAt, cancellationToken);

    /** <paramref name="orderAt"/>: the payload's `edited_at`, else <paramref name="sentAt"/> stands in. */
    internal Task ApplyEditAsync(string transportMessageId, string contactId, string targetMessageId,
        string authorDirection, string text, CancellationToken cancellationToken = default,
        long? serverSequence = null, long? sentAt = null, long? orderAt = null) =>
        RetainControlAsync(transportMessageId, contactId, targetMessageId, "edit", authorDirection, "", "", text, true, serverSequence, sentAt, orderAt, cancellationToken);

    internal async Task ApplyReadReceiptAsync(
        string transportMessageId,
        string contactId,
        string readerAccountId,
        IReadOnlyList<string> targetMessageIds,
        CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        if (!await MarkControlProcessedAsync(connection, transaction, transportMessageId, cancellationToken))
        {
            await transaction.CommitAsync(cancellationToken);
            return;
        }

        foreach (var targetMessageId in targetMessageIds)
        {
            var messageId = await ResolveTargetMessageIdAsync(
                connection,
                transaction,
                contactId,
                targetMessageId,
                cancellationToken);
            if (messageId is null)
            {
                continue;
            }

            await using var receipt = connection.CreateCommand();
            receipt.Transaction = transaction;
            receipt.CommandText = """
                INSERT OR IGNORE INTO message_read_receipts(message_id, reader_account_id)
                SELECT message_id, $reader FROM messages
                WHERE message_id = $messageId AND contact_id = $contactId AND direction = 'outgoing';
                """;
            receipt.Parameters.AddWithValue("$reader", readerAccountId);
            receipt.Parameters.AddWithValue("$messageId", messageId);
            receipt.Parameters.AddWithValue("$contactId", contactId);
            await receipt.ExecuteNonQueryAsync(cancellationToken);
        }
        await transaction.CommitAsync(cancellationToken);
    }

    /** The highest broker sequence among a chat's messages: how far it has been read once it is on screen. */
    internal async Task<long?> GetLatestServerSequenceAsync(string contactId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT MAX(server_sequence) FROM messages WHERE contact_id = $contactId;";
        command.Parameters.AddWithValue("$contactId", contactId);
        var value = await command.ExecuteScalarAsync(cancellationToken);
        return value is null or DBNull ? null : Convert.ToInt64(value);
    }

    internal async Task<IReadOnlyList<TaoReadReceiptTarget>> GetPendingReadReceiptTargetsAsync(
        string contactId,
        CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT m.message_id, COALESCE(a.client_message_id, a.transport_message_id, m.message_id)
            FROM messages m
            LEFT JOIN message_aliases a ON a.message_id = m.message_id
            LEFT JOIN sent_read_receipts s ON s.message_id = m.message_id
            WHERE m.contact_id = $contactId AND m.direction = 'incoming' AND s.message_id IS NULL
            ORDER BY CASE WHEN m.sent_at < 100000000000 THEN m.sent_at * 1000 ELSE m.sent_at END, m.message_id
            LIMIT 100;
            """;
        command.Parameters.AddWithValue("$contactId", contactId);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        var targets = new List<TaoReadReceiptTarget>();
        while (await reader.ReadAsync(cancellationToken))
        {
            targets.Add(new TaoReadReceiptTarget(reader.GetString(0), reader.GetString(1)));
        }
        return targets;
    }

    internal async Task MarkReadReceiptTargetsSentAsync(
        IReadOnlyList<string> messageIds,
        CancellationToken cancellationToken = default)
    {
        if (messageIds.Count == 0)
        {
            return;
        }

        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        foreach (var messageId in messageIds)
        {
            await using var command = connection.CreateCommand();
            command.Transaction = transaction;
            command.CommandText = "INSERT OR IGNORE INTO sent_read_receipts(message_id) VALUES($messageId);";
            command.Parameters.AddWithValue("$messageId", messageId);
            await command.ExecuteNonQueryAsync(cancellationToken);
        }
        await transaction.CommitAsync(cancellationToken);
    }

    internal async Task RemoveLegacyControlMessagesAsync(
        IReadOnlyList<string> messageIds,
        CancellationToken cancellationToken = default)
    {
        if (messageIds.Count == 0)
        {
            return;
        }

        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        foreach (var messageId in messageIds)
        {
            await using var remove = connection.CreateCommand();
            remove.Transaction = transaction;
            remove.CommandText = """
                DELETE FROM message_reactions WHERE message_id = $messageId;
                DELETE FROM message_edits WHERE message_id = $messageId;
                DELETE FROM message_read_receipts WHERE message_id = $messageId;
                DELETE FROM message_aliases WHERE message_id = $messageId;
                DELETE FROM messages WHERE message_id = $messageId;
                """;
            remove.Parameters.AddWithValue("$messageId", messageId);
            await remove.ExecuteNonQueryAsync(cancellationToken);
        }
        await transaction.CommitAsync(cancellationToken);
    }

    internal async Task SaveIncomingAsync(
        TaoStoredMessage message,
        CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var transaction = connection.BeginTransaction();
        // A copy of a deleted message (a slow inbox, history replay) never brings it back, nor does a reply to a deleted root.
        if (await IsDeletedAsync(connection, transaction, message.ContactId,
            [message.MessageId, message.ClientMessageId, message.TransportMessageId, message.ThreadRootMessageId], cancellationToken))
        {
            await transaction.CommitAsync(cancellationToken);
            return;
        }
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = """
            INSERT INTO messages(message_id, contact_id, direction, text, sent_at, server_sequence, status)
            VALUES($messageId, $contactId, $direction, tsl_seal('messages.text', $text), $sentAt, $serverSequence, $status)
            ON CONFLICT(message_id) DO UPDATE SET
                server_sequence = COALESCE(excluded.server_sequence, messages.server_sequence),
                sent_at = excluded.sent_at;
            """;
        command.Parameters.AddWithValue("$messageId", message.MessageId);
        command.Parameters.AddWithValue("$contactId", message.ContactId);
        command.Parameters.AddWithValue("$direction", message.Direction);
        command.Parameters.AddWithValue("$status", message.Status);
        command.Parameters.AddWithValue("$text", message.Text);
        command.Parameters.AddWithValue("$sentAt", TaoTimestamp.Milliseconds(message.SentAt));
        command.Parameters.AddWithValue("$serverSequence", (object?)message.ServerSequence ?? DBNull.Value);
        await command.ExecuteNonQueryAsync(cancellationToken);

        await using var alias = connection.CreateCommand();
        alias.Transaction = transaction;
        alias.CommandText = """
            INSERT INTO message_aliases(message_id, client_message_id, transport_message_id)
            VALUES($messageId, $clientMessageId, $transportMessageId)
            ON CONFLICT(message_id) DO UPDATE SET
                client_message_id = COALESCE(excluded.client_message_id, message_aliases.client_message_id),
                transport_message_id = COALESCE(excluded.transport_message_id, message_aliases.transport_message_id);
            """;
        alias.Parameters.AddWithValue("$messageId", message.MessageId);
        alias.Parameters.AddWithValue("$clientMessageId", (object?)message.ClientMessageId ?? DBNull.Value);
        alias.Parameters.AddWithValue("$transportMessageId", (object?)message.TransportMessageId ?? DBNull.Value);
        await alias.ExecuteNonQueryAsync(cancellationToken);

        await using var threading = connection.CreateCommand();
        threading.Transaction = transaction;
        threading.CommandText = """
            INSERT INTO message_threads(message_id, thread_root_id)
            VALUES($messageId, $threadRootId)
            ON CONFLICT(message_id) DO UPDATE SET
                thread_root_id = COALESCE(excluded.thread_root_id, message_threads.thread_root_id);
            """;
        threading.Parameters.AddWithValue("$messageId", message.MessageId);
        threading.Parameters.AddWithValue("$threadRootId", (object?)message.ThreadRootMessageId ?? DBNull.Value);
        await threading.ExecuteNonQueryAsync(cancellationToken);

        if (message.ButtonReply is not null)
        {
            await SaveButtonReplyAsync(connection, transaction, message.MessageId, message.ButtonReply, cancellationToken);
        }
        if (message.SecretRequest is not null)
        {
            await SaveSecretRequestAsync(connection, transaction, message.MessageId, message.SecretRequest, cancellationToken);
        }
        if (message.Attachments is { Count: > 0 })
        {
            await SaveAttachmentsAsync(connection, transaction, message.MessageId, message.Attachments, cancellationToken);
        }
        if (message.Origin is not null)
        {
            await SaveOriginAsync(connection, transaction, message.MessageId, message.Origin, cancellationToken);
        }
        if (message.ContactCard is not null)
        {
            await SaveContactCardAsync(connection, transaction, message.MessageId, message.ContactCard, cancellationToken);
        }
        if (message.Location is not null)
        {
            await SaveLocationAsync(connection, transaction, message.MessageId, message.Location, cancellationToken);
        }
        await ProjectRetainedControlsAsync(connection, transaction, message.ContactId, cancellationToken);
        await transaction.CommitAsync(cancellationToken);
    }

    private static async Task<bool> MarkControlProcessedAsync(
        SqliteConnection connection,
        SqliteTransaction transaction,
        string transportMessageId,
        CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = "INSERT OR IGNORE INTO processed_message_controls(message_id) VALUES($messageId);";
        command.Parameters.AddWithValue("$messageId", transportMessageId);
        return await command.ExecuteNonQueryAsync(cancellationToken) > 0;
    }

    private static async Task<string?> ResolveTargetMessageIdAsync(
        SqliteConnection connection,
        SqliteTransaction transaction,
        string contactId,
        string targetMessageId,
        CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = """
            SELECT m.message_id FROM messages m
            LEFT JOIN message_aliases a ON a.message_id = m.message_id
            WHERE m.contact_id = $contactId
                AND (m.message_id = $target OR a.client_message_id = $target OR a.transport_message_id = $target)
            LIMIT 1;
            """;
        command.Parameters.AddWithValue("$contactId", contactId);
        command.Parameters.AddWithValue("$target", targetMessageId);
        return await command.ExecuteScalarAsync(cancellationToken) as string;
    }

    private static async Task SaveButtonReplyAsync(
        SqliteConnection connection,
        SqliteTransaction transaction,
        string messageId,
        TaoButtonReplyPayload buttonReply,
        CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = """
            INSERT INTO message_button_replies(message_id, title, chat_text, message_text)
            VALUES($messageId, tsl_seal('message_button_replies.title', $title), tsl_seal('message_button_replies.chat_text', $chatText),
                tsl_seal('message_button_replies.message_text', $messageText))
            ON CONFLICT(message_id) DO UPDATE SET
                title = excluded.title,
                chat_text = excluded.chat_text,
                message_text = excluded.message_text;
            """;
        command.Parameters.AddWithValue("$messageId", messageId);
        command.Parameters.AddWithValue("$title", buttonReply.Title);
        command.Parameters.AddWithValue("$chatText", buttonReply.ChatText);
        command.Parameters.AddWithValue("$messageText", buttonReply.MessageText);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    private static async Task SaveOriginAsync(
        SqliteConnection connection,
        SqliteTransaction transaction,
        string messageId,
        TaoMessageOrigin origin,
        CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = """
            INSERT INTO message_origins(message_id, surface, label)
            VALUES($messageId, $surface, $label)
            ON CONFLICT(message_id) DO UPDATE SET
                surface = excluded.surface,
                label = excluded.label;
            """;
        command.Parameters.AddWithValue("$messageId", messageId);
        command.Parameters.AddWithValue("$surface", (object?)origin.Surface ?? DBNull.Value);
        command.Parameters.AddWithValue("$label", (object?)origin.Label ?? DBNull.Value);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    private static async Task SaveContactCardAsync(
        SqliteConnection connection,
        SqliteTransaction transaction,
        string messageId,
        TaoContactCard card,
        CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = """
            INSERT INTO message_contact_cards(message_id, account_id, display_name, kind, signing_public_key, encryption_public_key)
            VALUES($messageId, tsl_seal('message_contact_cards.account_id', $accountId),
                tsl_seal('message_contact_cards.display_name', $displayName), tsl_seal('message_contact_cards.kind', $kind),
                tsl_seal('message_contact_cards.signing_public_key', $signingPublicKey),
                tsl_seal('message_contact_cards.encryption_public_key', $encryptionPublicKey))
            ON CONFLICT(message_id) DO UPDATE SET
                account_id = excluded.account_id,
                display_name = excluded.display_name,
                kind = excluded.kind,
                signing_public_key = excluded.signing_public_key,
                encryption_public_key = excluded.encryption_public_key;
            """;
        command.Parameters.AddWithValue("$messageId", messageId);
        command.Parameters.AddWithValue("$accountId", card.AccountId);
        command.Parameters.AddWithValue("$displayName", (object?)card.DisplayName ?? DBNull.Value);
        command.Parameters.AddWithValue("$kind", (object?)card.Kind ?? DBNull.Value);
        command.Parameters.AddWithValue("$signingPublicKey", card.SigningPublicKey);
        command.Parameters.AddWithValue("$encryptionPublicKey", card.EncryptionPublicKey);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    /** The five message_contact_cards columns from <paramref name="first"/> on; null when the message has no card. */
    private static TaoContactCard? ReadContactCard(SqliteDataReader reader, int first) => reader.IsDBNull(first) ? null : new TaoContactCard(
        reader.GetString(first),
        reader.IsDBNull(first + 1) ? null : reader.GetString(first + 1),
        reader.IsDBNull(first + 2) ? null : reader.GetString(first + 2),
        reader.GetString(first + 3),
        reader.GetString(first + 4));

    private static async Task SaveAttachmentsAsync(
        SqliteConnection connection,
        SqliteTransaction transaction,
        string messageId,
        IReadOnlyList<TaoMessageAttachmentPayload> attachments,
        CancellationToken cancellationToken)
    {
        await using var remove = connection.CreateCommand();
        remove.Transaction = transaction;
        remove.CommandText = "DELETE FROM message_attachments WHERE message_id = $messageId;";
        remove.Parameters.AddWithValue("$messageId", messageId);
        await remove.ExecuteNonQueryAsync(cancellationToken);

        for (var position = 0; position < attachments.Count; position++)
        {
            var attachment = attachments[position];
            attachment.Blob?.Validate();
            await using var insert = connection.CreateCommand();
            insert.Transaction = transaction;
            insert.CommandText = """
                INSERT INTO message_attachments(
                    message_id, position, kind, filename, mime_type, document_type, data, description, blob_json, media_json)
                VALUES($messageId, $position, $kind, tsl_seal('message_attachments.filename', $filename), $mimeType, $documentType,
                    tsl_seal('message_attachments.data', $data), tsl_seal('message_attachments.description', $description),
                    tsl_seal('message_attachments.blob_json', $blob), tsl_seal('message_attachments.media_json', $media));
                """;
            insert.Parameters.AddWithValue("$messageId", messageId);
            insert.Parameters.AddWithValue("$position", position);
            insert.Parameters.AddWithValue("$kind", attachment.Kind);
            insert.Parameters.AddWithValue("$filename", attachment.Filename);
            insert.Parameters.AddWithValue("$mimeType", attachment.MimeType);
            insert.Parameters.AddWithValue("$documentType", (object?)attachment.DocumentType ?? DBNull.Value);
            insert.Parameters.AddWithValue("$data", attachment.Data);
            insert.Parameters.AddWithValue("$blob", attachment.Blob is null ? DBNull.Value : (object)JsonSerializer.Serialize(attachment.Blob));
            insert.Parameters.AddWithValue("$description", (object?)attachment.Description ?? DBNull.Value);
            insert.Parameters.AddWithValue("$media", attachment.HasVideoDetails
                ? JsonSerializer.Serialize(new TaoAttachmentMedia(attachment.Poster, attachment.DurationMs, attachment.Width, attachment.Height))
                : DBNull.Value);
            await insert.ExecuteNonQueryAsync(cancellationToken);
        }
    }

    private static TaoMessageAttachmentPayload WithMedia(TaoMessageAttachmentPayload attachment, string? mediaJson)
    {
        if (mediaJson is null || JsonSerializer.Deserialize<TaoAttachmentMedia>(mediaJson) is not { } media) return attachment;
        return attachment with { Poster = media.Poster, DurationMs = media.DurationMs, Width = media.Width, Height = media.Height };
    }

    /** The video fields of one attachment, as stored in message_attachments.media_json. */
    private sealed record TaoAttachmentMedia(
        [property: JsonPropertyName("poster")] TaoAttachmentPoster? Poster,
        [property: JsonPropertyName("duration_ms")] long? DurationMs,
        [property: JsonPropertyName("width")] long? Width,
        [property: JsonPropertyName("height")] long? Height);

    private static async Task SaveSecretRequestAsync(
        SqliteConnection connection,
        SqliteTransaction transaction,
        string messageId,
        TaoSecretRequestInfo request,
        CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = """
            INSERT INTO message_secret_requests(message_id, request_id, prompt, placeholder)
            VALUES($messageId, $requestId, tsl_seal('message_secret_requests.prompt', $prompt),
                tsl_seal('message_secret_requests.placeholder', $placeholder))
            ON CONFLICT(message_id) DO UPDATE SET
                request_id = excluded.request_id,
                prompt = excluded.prompt,
                placeholder = excluded.placeholder;
            """;
        command.Parameters.AddWithValue("$messageId", messageId);
        command.Parameters.AddWithValue("$requestId", request.RequestId);
        command.Parameters.AddWithValue("$prompt", request.Prompt);
        command.Parameters.AddWithValue("$placeholder", (object?)request.Placeholder ?? DBNull.Value);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    private async Task<SqliteConnection> OpenAsync(CancellationToken cancellationToken)
    {
        var connection = new SqliteConnection(_connectionString);
        await connection.OpenAsync(cancellationToken);
        RegisterSealing(connection);
        return connection;
    }
}

internal sealed record TaoContact(
    string AccountId,
    string DisplayName,
    string EncryptionPublicKey,
    string SigningPublicKey,
    string Kind,
    TaoMessageAttachmentPayload? Avatar = null,
    TaoAvatarVideo? AvatarVideo = null,
    /// docs/client.md "Key pinning and the safety code": the bundle last verified for the pinned keys, the keys the
    /// broker offered that differ (sending is paused while set) and when the person marked the contact verified.
    KeyBundle? KeyBundle = null,
    PendingKeys? PendingKeys = null,
    long? KeysVerifiedAt = null,
    /// docs/protocol.md "Account trust": "server", "e2e", or null when the source did not say (what was known stands).
    string? Trust = null,
    /// docs/protocol.md "Technical accounts": true for server machinery accounts; decided again on every roster pull.
    bool Technical = false,
    /// docs/protocol.md "Notification sounds": one of docs/notification-sounds.json's ids, or null.
    string? NotificationSound = null)
{
    /** The server reads what is sent to this account: it wears 🤖 and a secret to it is asked about first. */
    [JsonIgnore] internal bool ServerReads => TaoServerTrust.IsServer(Trust);
}

/** One contact's avatar as the roster (or its account) has it; Source is the digest of the roster picture. */
internal sealed record TaoRosterAvatar(
    string AccountId,
    TaoMessageAttachmentPayload? Avatar,
    string? Source,
    TaoAvatarVideo? AvatarVideo,
    bool KeepImage = false)
{
    internal static string SourceOf(AccountAvatar avatar) =>
        TaoBlobCrypto.Hash(System.Text.Encoding.UTF8.GetBytes(avatar.MimeType + "\n" + avatar.Data));
}

internal sealed record TaoStoredMessage(
    string MessageId,
    string ContactId,
    string Direction,
    string Text,
    long SentAt,
    long? ServerSequence,
    string Status,
    string? ClientMessageId = null,
    string? TransportMessageId = null,
    bool IsEdited = false,
    bool IsRead = false,
    IReadOnlyList<TaoStoredReaction>? Reactions = null,
    string? ThreadRootMessageId = null,
    int ThreadReplyCount = 0,
    bool BotButtonsAnswered = false,
    TaoButtonReplyPayload? ButtonReply = null,
    TaoSecretRequestInfo? SecretRequest = null,
    IReadOnlyList<TaoMessageAttachmentPayload>? Attachments = null,
    TaoMessageOrigin? Origin = null,
    TaoContactCard? ContactCard = null,
    TaoLocation? Location = null);

internal sealed record TaoMessageOrigin(string? Surface, string? Label);

internal sealed record TaoStoredReaction(string ReactorAccountId, string Emoji);
internal sealed record TaoReadReceiptTarget(string MessageId, string ClientMessageId);

internal sealed record PendingMessage(
    string MessageId,
    string ContactId,
    string EnvelopeJson,
    bool IsSelfSync,
    string? Text,
    string? ThreadRootMessageId,
    TaoButtonReplyPayload? ButtonReply,
    IReadOnlyList<TaoMessageAttachmentPayload> Attachments,
    TaoContactCard? ContactCard = null);
