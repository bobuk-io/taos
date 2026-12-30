-- A schema-24 database with data, for the schema 25 migration tests (Rust store_tests.rs and
-- tests/test_invites.py): sql/schema.sql as it was at schema 24 (commit 2cdc6e9), then a few rows in
-- the tables an invitation or a circle touches. The tests add accounts with real keys on top.
-- Schema 24: how far each account has read each chat (docs/protocol.md "Read State").
-- Schema 21: a stored copy names its chat: NULL direct, 'we' a We copy (docs/protocol.md "We").
-- Schema 20: deleted accounts stay deleted (docs/protocol.md "Deleting an account").
-- Schema 19: video avatars (docs/protocol.md "Video avatars").
-- Schema 18: the server admin's list of who is in We (docs/we-chat.md).
-- Schema 17: device push tokens may be FCM as well as APNs.
-- Schema 16: Saved retention and opaque encrypted files.
-- Schema 15: broker-owned epoch columns use Unix milliseconds. Exceptions:
-- signed sent_at (messages/banners) stays raw for verification; request_nonces.timestamp
-- stays Unix seconds for request-signature replay checks. See migration 0015.
CREATE TABLE IF NOT EXISTS accounts (
    account_id TEXT PRIMARY KEY,
    display_name TEXT,
    avatar_kind TEXT,
    avatar_filename TEXT,
    avatar_mime_type TEXT,
    avatar_data TEXT,
    signing_public_key TEXT NOT NULL,
    encryption_public_key TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    kind TEXT CHECK (kind IN ('person', 'bot'))
);

CREATE TABLE IF NOT EXISTS devices (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    label TEXT NOT NULL,
    active INTEGER NOT NULL DEFAULT 1,
    created_at INTEGER NOT NULL,
    -- Last signed request (minute resolution); a device unseen for TAO_DEVICE_DORMANT_DAYS sleeps:
    -- dormant_since is set, its pending copies are dropped and it gets no new ones until it is seen.
    last_seen_at INTEGER,
    dormant_since INTEGER,
    PRIMARY KEY (account_id, device_id)
);

CREATE TABLE IF NOT EXISTS device_push_tokens (
    account_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    platform TEXT NOT NULL CHECK (platform IN ('apns', 'fcm')),
    environment TEXT NOT NULL CHECK (environment IN ('development', 'production')),
    token TEXT NOT NULL,
    bundle_id TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, device_id),
    FOREIGN KEY (account_id, device_id) REFERENCES devices(account_id, device_id) ON DELETE CASCADE
);

-- An iPhone's PushKit token, which rings it for incoming calls (docs/protocol.md "Calls"). Apart
-- from device_push_tokens: a device has both, an alert token and a VoIP one.
CREATE TABLE IF NOT EXISTS device_voip_tokens (
    account_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    environment TEXT NOT NULL CHECK (environment IN ('development', 'production')),
    token TEXT NOT NULL,
    bundle_id TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, device_id),
    FOREIGN KEY (account_id, device_id) REFERENCES devices(account_id, device_id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS subscriptions (
    account_a TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    account_b TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    requested_by TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    state TEXT NOT NULL CHECK (state IN ('requested', 'accepted', 'revoked')),
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (account_a, account_b)
);

-- A roster entry with a non-null `deleted_at` is a tombstone: the contact was removed on one
-- device, and the row survives so sibling devices stop re-uploading it. Re-adding the contact
-- clears `deleted_at`.
CREATE TABLE IF NOT EXISTS roster_entries (
    owner_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    contact_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    display_name TEXT,
    kind TEXT NOT NULL CHECK (kind IN ('person', 'bot')),
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    deleted_at INTEGER,
    PRIMARY KEY (owner_account_id, contact_account_id)
);

-- An owner lets a delegate (a bot) write the owner's own side of their chat. `self-sync` is the
-- only scope; revoking deletes the row, and copies already delivered stay in history.
CREATE TABLE IF NOT EXISTS delegations (
    owner_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    delegate_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    scope TEXT NOT NULL CHECK (scope IN ('self-sync')),
    created_at INTEGER NOT NULL,
    PRIMARY KEY (owner_account_id, delegate_account_id)
);

CREATE TABLE IF NOT EXISTS encrypted_messages (
    message_id TEXT PRIMARY KEY,
    sender_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    sender_device_id TEXT NOT NULL,
    recipient_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    sent_at INTEGER NOT NULL,
    server_sequence INTEGER NOT NULL,
    nonce TEXT NOT NULL,
    ciphertext TEXT NOT NULL,
    envelope_signature TEXT NOT NULL,
    push_behavior TEXT CHECK (push_behavior IS NULL OR push_behavior IN ('notify', 'suppress')),
    push_preview TEXT,
    push_image_url TEXT,
    accepted_at INTEGER NOT NULL DEFAULT 0,
    -- Broker-attested: the account that wrote this self-sync copy on the owner's behalf
    -- (Delegated Self-Sync). Never part of the signed envelope.
    delegated_by TEXT,
    is_saved INTEGER NOT NULL DEFAULT 0,
    -- Broker-attested: the chat this copy belongs to. NULL is a direct message; 'we' a copy of a
    -- message in We, the server's shared chat. Never part of the signed envelope.
    chat_id TEXT,
    -- The sender's unsigned deletion keys (docs/protocol.md "Deleting Messages"): the logical message
    -- this envelope is a copy of, the one a reaction, edit or stream chunk targets, and the root of the
    -- thread a reply is in. Indexed by migrations/0022_message_delete_indexes.sql. Never part of the
    -- signed envelope.
    client_message_id TEXT,
    target_client_message_id TEXT,
    thread_root_id TEXT
);

-- Server-readable Mini App documents and per-recipient instances. HTML is intentionally
-- non-E2E; the client must present it only in a sandboxed WebView.
CREATE TABLE IF NOT EXISTS mini_apps (
    app_id TEXT PRIMARY KEY,
    bot_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    title TEXT NOT NULL,
    html TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    icon_mime_type TEXT,
    icon_data BLOB,
    icon_sha256 TEXT
);

CREATE TABLE IF NOT EXISTS mini_app_instances (
    instance_id TEXT PRIMARY KEY,
    app_id TEXT NOT NULL REFERENCES mini_apps(app_id) ON DELETE CASCADE,
    recipient_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    state_json TEXT NOT NULL DEFAULT '{}',
    state_version INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    pinned_at INTEGER,
    position INTEGER NOT NULL DEFAULT 0,
    UNIQUE (app_id, recipient_account_id, instance_id)
);
CREATE INDEX IF NOT EXISTS idx_mini_app_instances_recipient
    ON mini_app_instances (recipient_account_id, app_id);

CREATE TABLE IF NOT EXISTS mini_app_events (
    event_id TEXT PRIMARY KEY,
    instance_id TEXT NOT NULL REFERENCES mini_app_instances(instance_id) ON DELETE CASCADE,
    bot_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    sender_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    event_json TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    acked_at INTEGER
);
CREATE INDEX IF NOT EXISTS idx_mini_app_events_pending
    ON mini_app_events (bot_account_id, instance_id, acked_at, created_at);
-- One read for the pending events of every instance a bot owns, oldest first
-- (queries/bots/pending_mini_app_events.sql). Only unacknowledged rows are in it, so it stays the
-- size of the backlog however many events were acknowledged before. Its columns are as old as the
-- table, so this file creates it on start in an existing database too: no migration, no new version.
CREATE INDEX IF NOT EXISTS idx_mini_app_events_bot_pending
    ON mini_app_events (bot_account_id, created_at, instance_id, event_id) WHERE acked_at IS NULL;

CREATE TABLE IF NOT EXISTS device_deliveries (
    delivery_id TEXT PRIMARY KEY,
    message_id TEXT NOT NULL REFERENCES encrypted_messages(message_id) ON DELETE CASCADE,
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('pending', 'acked')),
    created_at INTEGER NOT NULL,
    acked_at INTEGER
);

-- Messages are retained after delivery so accounts can fetch durable history. These indexes keep
-- both the history scan (by recipient, newest first) and the pending-inbox scan fast.
CREATE INDEX IF NOT EXISTS idx_messages_recipient_sent
    ON encrypted_messages (recipient_account_id, sent_at);
CREATE INDEX IF NOT EXISTS idx_deliveries_device_state
    ON device_deliveries (device_id, state);

CREATE TABLE IF NOT EXISTS request_nonces (
    account_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    nonce TEXT NOT NULL,
    timestamp INTEGER NOT NULL,
    PRIMARY KEY (account_id, device_id, nonce)
);

CREATE TABLE IF NOT EXISTS contact_bundles (
    code TEXT PRIMARY KEY,
    title TEXT,
    issuer_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    created_at INTEGER NOT NULL,
    expires_at INTEGER
);

CREATE TABLE IF NOT EXISTS contact_bundle_accounts (
    code TEXT NOT NULL REFERENCES contact_bundles(code) ON DELETE CASCADE,
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    position INTEGER NOT NULL,
    PRIMARY KEY (code, account_id)
);

CREATE TABLE IF NOT EXISTS chat_pins (
    owner_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    peer_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    pin_id TEXT NOT NULL,
    client_message_id TEXT,
    transport_message_id TEXT,
    pinned_by_device_id TEXT NOT NULL,
    pinned_at INTEGER NOT NULL,
    PRIMARY KEY (owner_account_id, peer_account_id, pin_id)
);

CREATE INDEX IF NOT EXISTS idx_chat_pins_owner_peer_time
    ON chat_pins (owner_account_id, peer_account_id, pinned_at);

-- How far an account has read each of its chats (docs/protocol.md "Read State"), so every device of
-- the account counts the same unread messages. `peer_account_id` is the other account, the owner's
-- own for Saved Messages, or `we`; it has no foreign key, so a removed contact keeps its row.
-- `server_sequence` only grows; `unread` is the manual Mark as Unread. `revision` is the account's
-- counter at the row's last change: the account's revision is the highest of its rows, and as rows
-- go only with their account it never falls. `updated_at` is Unix ms.
CREATE TABLE IF NOT EXISTS chat_read_state (
    owner_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    peer_account_id TEXT NOT NULL,
    server_sequence INTEGER NOT NULL CHECK (server_sequence >= 0),
    unread INTEGER NOT NULL DEFAULT 0 CHECK (unread IN (0, 1)),
    updated_at INTEGER NOT NULL,
    updated_by_device_id TEXT NOT NULL,
    revision INTEGER NOT NULL CHECK (revision > 0),
    PRIMARY KEY (owner_account_id, peer_account_id)
);

CREATE INDEX IF NOT EXISTS idx_chat_read_state_owner_revision
    ON chat_read_state (owner_account_id, revision);

CREATE TABLE IF NOT EXISTS chat_banners (
    bot_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    viewer_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    message_id TEXT NOT NULL,
    sender_device_id TEXT NOT NULL,
    sent_at INTEGER NOT NULL,
    nonce TEXT NOT NULL,
    ciphertext TEXT NOT NULL,
    envelope_signature TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (bot_account_id, viewer_account_id)
);

CREATE TABLE IF NOT EXISTS thread_summaries (
    owner_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    peer_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    thread_root_id TEXT NOT NULL,
    summary TEXT NOT NULL,
    updated_by_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    updated_by_device_id TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (owner_account_id, peer_account_id, thread_root_id)
);

-- Server-trusted bots: an ordinary `accounts` row whose private keys the server holds and uses on
-- the bot's behalf. These chats are deliberately NOT end-to-end encrypted. Private key material is
-- encrypted at rest under TAO_BOT_MASTER_KEY, so a DB-only leak (without the env master key) does
-- not expose bot keys.
CREATE TABLE IF NOT EXISTS bots (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    bot_device_id TEXT NOT NULL,
    ed_seed_ciphertext TEXT NOT NULL,
    ed_seed_nonce TEXT NOT NULL,
    x_secret_ciphertext TEXT NOT NULL,
    x_secret_nonce TEXT NOT NULL,
    key_version INTEGER NOT NULL,
    created_at INTEGER NOT NULL
);

-- Bearer tokens for the Bot API. Only the sha256 of a token is stored; the raw token is shown once
-- at creation. Multiple active tokens per bot allow zero-downtime rotation; `revoked_at` disables a
-- token without deleting its audit row.
CREATE TABLE IF NOT EXISTS bot_tokens (
    account_id TEXT NOT NULL REFERENCES bots(account_id) ON DELETE CASCADE,
    token_sha256 TEXT NOT NULL,
    label TEXT,
    created_at INTEGER NOT NULL,
    revoked_at INTEGER,
    PRIMARY KEY (account_id, token_sha256)
);

CREATE TABLE IF NOT EXISTS encrypted_files (
    file_id TEXT PRIMARY KEY,
    owner_account_id TEXT NOT NULL REFERENCES accounts(account_id),
    recipient_account_id TEXT NOT NULL REFERENCES accounts(account_id),
    sha256 TEXT NOT NULL,
    size_bytes INTEGER NOT NULL CHECK (size_bytes >= 28),
    created_at INTEGER NOT NULL,
    -- 'we': a We file, readable by the current We members (recipient_account_id is the uploader).
    chat_id TEXT
);
CREATE INDEX IF NOT EXISTS encrypted_files_owner ON encrypted_files(owner_account_id);

CREATE TABLE IF NOT EXISTS account_file_vault_settings (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    enabled INTEGER NOT NULL DEFAULT 0 CHECK (enabled IN (0, 1))
);
CREATE TABLE IF NOT EXISTS encrypted_file_readers (
    file_id TEXT NOT NULL REFERENCES encrypted_files(file_id) ON DELETE CASCADE,
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (file_id, account_id)
);

-- Who is in We, the server's shared chat: exactly the people the server admin listed
-- (TAO_ADMIN_ACCOUNT_ID, docs/protocol.md "Server Admin"); everyone else is not. Only person
-- accounts are listed. `added_at` is Unix ms.
CREATE TABLE IF NOT EXISTS we_members (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    added_at INTEGER NOT NULL
);

-- An account's video avatar: a short looping MP4 next to its image avatar, which stays its still
-- frame. Public profile data like the image; the bytes are served only by
-- GET /v1/accounts/{account_id}/avatar-video, and account JSON carries only the metadata.
-- `sha256` is lowercase hex of `data`; `updated_at` is Unix ms.
CREATE TABLE IF NOT EXISTS account_avatar_videos (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    mime_type TEXT NOT NULL,
    data BLOB NOT NULL,
    sha256 TEXT NOT NULL,
    size_bytes INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);

-- Accounts that were deleted, by themselves or by the server admin. Everything else about them is
-- gone; the id stays so that the same keys cannot register again and what they sign gets 410
-- (docs/protocol.md "Deleting an account"). No foreign key: the account row is gone. Unix ms.
CREATE TABLE IF NOT EXISTS deleted_accounts (
    account_id TEXT PRIMARY KEY,
    deleted_at INTEGER NOT NULL
);

INSERT INTO accounts (account_id, display_name, signing_public_key, encryption_public_key, created_at, kind)
VALUES ('FixtureAnna0000000000000000000000000000000', 'Anna', 'anna-signing', 'anna-encryption', 1792562866670, NULL),
       ('FixtureBoris000000000000000000000000000000', 'Boris', 'boris-signing', 'boris-encryption', 1792562866671, 'person'),
       ('FixtureRobot000000000000000000000000000000', 'Robot', 'robot-signing', 'robot-encryption', 1792562866672, 'bot');
INSERT INTO devices (account_id, device_id, label, active, created_at, last_seen_at)
VALUES ('FixtureAnna0000000000000000000000000000000', 'anna-phone', 'Anna''s phone', 1, 1792562866670, 1792562900000),
       ('FixtureBoris000000000000000000000000000000', 'boris-mac', 'Boris''s Mac', 1, 1792562866671, NULL);
INSERT INTO subscriptions (account_a, account_b, requested_by, state, updated_at)
VALUES ('FixtureAnna0000000000000000000000000000000', 'FixtureBoris000000000000000000000000000000',
        'FixtureAnna0000000000000000000000000000000', 'accepted', 1792562870000);
INSERT INTO encrypted_messages (message_id, sender_account_id, sender_device_id, recipient_account_id,
    sent_at, server_sequence, nonce, ciphertext, envelope_signature, accepted_at, chat_id)
VALUES ('fixture-message-1', 'FixtureAnna0000000000000000000000000000000', 'anna-phone',
        'FixtureBoris000000000000000000000000000000', 1792562880000, 1, 'nonce', 'ciphertext', 'signature',
        1792562880001, 'we');
INSERT INTO device_deliveries (delivery_id, message_id, account_id, device_id, state, created_at)
VALUES ('fixture-delivery-1', 'fixture-message-1', 'FixtureBoris000000000000000000000000000000', 'boris-mac',
        'pending', 1792562880001);
INSERT INTO we_members (account_id, added_at)
VALUES ('FixtureAnna0000000000000000000000000000000', 1792562870000),
       ('FixtureBoris000000000000000000000000000000', 1792562870001);
INSERT INTO account_file_vault_settings (account_id, enabled)
VALUES ('FixtureBoris000000000000000000000000000000', 1);
INSERT INTO chat_read_state (owner_account_id, peer_account_id, server_sequence, unread, updated_at,
    updated_by_device_id, revision)
VALUES ('FixtureBoris000000000000000000000000000000', 'FixtureAnna0000000000000000000000000000000', 1, 0,
        1792562890000, 'boris-mac', 1);
INSERT INTO deleted_accounts (account_id, deleted_at) VALUES ('FixtureGone0000000000000000000000000000000', 1792562860000);

PRAGMA user_version = 24;
