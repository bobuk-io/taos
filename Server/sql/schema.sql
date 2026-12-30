-- Schema 35: the sound a bot's messages knock with (docs/protocol.md "Notification sounds").
-- Schema 33: groups, chats whose members the server admin signs (docs/protocol.md "Groups").
-- Schema 28: a bot says it takes calls (docs/protocol.md "Registration", accepts_calls).
-- Schema 27: the security block — blocks, reports, remote wipe, file references, no stored
-- push previews (migrations/0027_security.sql).
-- Schema 26: key bundle v2, the checkable signature over an account's keys (docs/protocol.md "Key bundle v2").
-- Schema 25: invitations and account circles (docs/protocol.md "Invites", "Account circles").
-- Schema 24: how far each account has read each chat (docs/protocol.md "Read State").
-- Schema 21: a stored copy names its chat: NULL direct, 'we' a We copy (docs/protocol.md "We").
-- Schema 32: key rotation (docs/protocol.md "Key rotation and device keys"): accounts.key_generation
-- counts the account's rotations and accounts.key_rotation_due_at says since when they are due (a
-- device was wiped or removed); devices.device_public_key / device_key_signature are the device's own
-- X25519 key, certified by the account (NULL until it registers one).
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
    kind TEXT CHECK (kind IN ('person', 'bot')),
    -- Key bundle v2 (docs/protocol.md "Key bundle v2"): NULL until the account sends one.
    key_bundle_version INTEGER,
    key_bundle_issued_at INTEGER,
    key_bundle_signature TEXT,
    -- A bot that takes calls (docs/protocol.md "Registration"): clients show its call button.
    accepts_calls INTEGER NOT NULL DEFAULT 0,
    -- The notification sound a bot chose (docs/protocol.md "Notification sounds"); NULL: the default.
    notification_sound TEXT,
    -- Technical accounts (docs/protocol.md "Technical accounts"): when the admin marked it; NULL: not.
    technical_at INTEGER,
    -- Frozen accounts (docs/protocol.md "Frozen accounts"): set while the server admin has switched
    -- the account off. frozen_by is the admin account that froze it (NULL for the operator token).
    frozen_at INTEGER,
    frozen_by TEXT,
    key_generation INTEGER NOT NULL DEFAULT 0,
    key_rotation_due_at INTEGER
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
    device_public_key TEXT,
    device_key_signature TEXT,
    -- Schema 40: 1 while the server admin exempts the device from the phones' app lock.
    app_lock_exempt INTEGER NOT NULL DEFAULT 0,
    -- Schema 44 (docs/protocol.md "Device request keys"): the certificate v2 of a bound device;
    -- NULL for a v1 certificate or none. device_public_key is the package key for both versions.
    request_public_key TEXT,
    device_key_version INTEGER,
    device_key_generation INTEGER,
    device_key_issued_at INTEGER,
    request_signature TEXT,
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
    -- Schema 48 (docs/protocol.md "Push tags and extra pushes"): the device's own name for the
    -- account, sent back in every push, and the extra pushes it understands, separated by spaces.
    push_tag TEXT,
    accepts TEXT NOT NULL DEFAULT '',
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
    push_tag TEXT,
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
    thread_root_id TEXT,
    -- Envelope v2 (schema 30): v2 since the flag day; NULL is a v1 envelope stored before it.
    envelope_version TEXT,
    -- The sender's unsigned `supersede` hint (schema 31, docs/protocol.md "Messages"): 'location' on
    -- a live location's update, which replaced the earlier ones when it was stored. Never part of the
    -- signed envelope.
    supersede TEXT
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
    -- As encrypted_messages.envelope_version (schema 30).
    envelope_version TEXT,
    PRIMARY KEY (bot_account_id, viewer_account_id)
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
    chat_id TEXT,
    -- 1 for every file uploaded from schema 27 on: its references are recorded in
    -- encrypted_file_refs (docs/protocol.md "Orphan files").
    refs_tracked INTEGER NOT NULL DEFAULT 0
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
    deleted_at INTEGER NOT NULL,
    -- Schema 43 (docs/protocol.md "Signed orders"): the signed statement with its signer (JSON), who
    -- deleted it (`account`, `admin`; null before 41) and its name then.
    statement TEXT,
    deleted_by TEXT,
    display_name TEXT
);

-- Invitations the server admin makes (docs/protocol.md "Invites"): a new account registers with a
-- code when TAO_REGISTRATION is `invite`, and the invitation's circle becomes the account's.
-- `use_count` only grows, and only while the invitation is unrevoked, unexpired and has a use
-- left; `invite_uses` names the accounts that used it. Unix ms.
CREATE TABLE IF NOT EXISTS invites (
    code TEXT PRIMARY KEY,
    label TEXT,
    circle TEXT NOT NULL CHECK (circle IN ('member', 'outer')),
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    max_uses INTEGER NOT NULL DEFAULT 1 CHECK (max_uses > 0),
    use_count INTEGER NOT NULL DEFAULT 0 CHECK (use_count >= 0),
    revoked_at INTEGER,
    -- Schema 47: the admin account that made it; whoever registers with it becomes its contact.
    created_by TEXT REFERENCES accounts(account_id) ON DELETE SET NULL
);

CREATE TABLE IF NOT EXISTS invite_uses (
    code TEXT NOT NULL REFERENCES invites(code) ON DELETE CASCADE,
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    used_at INTEGER NOT NULL,
    PRIMARY KEY (code, account_id)
);

CREATE INDEX IF NOT EXISTS idx_invite_uses_account ON invite_uses (account_id);

-- Each account's circle (docs/protocol.md "Account circles"): `member` or `outer`; no row is
-- `member`. Set only by an invitation or the server admin, never by the account itself. Unix ms.
CREATE TABLE IF NOT EXISTS account_circles (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    circle TEXT NOT NULL CHECK (circle IN ('member', 'outer')),
    set_at INTEGER NOT NULL
);

-- Schema 27 (docs/protocol.md "Blocking"): the accounts an account blocks. The blocked id has no
-- foreign key, so a block on an account deleted later is harmless.
CREATE TABLE IF NOT EXISTS account_blocks (
    blocker_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    blocked_account_id TEXT NOT NULL,
    blocked_at INTEGER NOT NULL,
    PRIMARY KEY (blocker_account_id, blocked_account_id)
);
CREATE INDEX IF NOT EXISTS idx_account_blocks_blocked ON account_blocks (blocked_account_id);

-- Schema 27 (docs/protocol.md "Reports"): reports to the server admin. No foreign keys to accounts:
-- a report outlives the accounts it names. `mini_app_id` and `mini_app_title` are copied when the
-- report is made, since the instance may go.
CREATE TABLE IF NOT EXISTS reports (
    report_id TEXT PRIMARY KEY,
    reporter_account_id TEXT NOT NULL,
    reported_account_id TEXT NOT NULL,
    reason TEXT NOT NULL CHECK (reason IN ('spam', 'abuse', 'illegal', 'other')),
    comment TEXT,
    mini_app_instance_id TEXT,
    mini_app_id TEXT,
    mini_app_title TEXT,
    request_sha256 TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'resolved')),
    resolved_at INTEGER,
    resolution_note TEXT,
    -- What resolving it did (docs/protocol.md "Frozen accounts"): 'frozen' or NULL for nothing.
    resolution_action TEXT CHECK (resolution_action IN ('frozen'))
);
CREATE INDEX IF NOT EXISTS idx_reports_status_created ON reports (status, created_at);
CREATE INDEX IF NOT EXISTS idx_reports_reporter_created ON reports (reporter_account_id, created_at);

-- The messages a report includes: what the broker decrypted with each one's own key (`verified`),
-- or what the reporter described. Never attachment bytes, file ids or keys.
CREATE TABLE IF NOT EXISTS report_messages (
    report_id TEXT NOT NULL REFERENCES reports(report_id) ON DELETE CASCADE,
    position INTEGER NOT NULL,
    message_id TEXT NOT NULL,
    sender_account_id TEXT,
    sent_at INTEGER,
    verified INTEGER NOT NULL DEFAULT 0 CHECK (verified IN (0, 1)),
    text TEXT,
    attachments_json TEXT NOT NULL DEFAULT '[]',
    PRIMARY KEY (report_id, message_id)
);

-- Schema 32 (docs/protocol.md "Key rotation and device keys"): an account's key chain, and the
-- packages that carry its new keys to its devices, one per device, until a newer rotation.
CREATE TABLE IF NOT EXISTS account_key_rotations (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    generation INTEGER NOT NULL,
    previous_signing_public_key TEXT NOT NULL,
    signing_public_key TEXT NOT NULL,
    encryption_public_key TEXT NOT NULL,
    issued_at INTEGER NOT NULL,
    previous_signature TEXT NOT NULL,
    signature TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, generation)
);
CREATE INDEX IF NOT EXISTS account_key_rotations_signing_key
    ON account_key_rotations (signing_public_key);

CREATE TABLE IF NOT EXISTS device_key_packages (
    account_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    key_generation INTEGER NOT NULL,
    package TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, device_id),
    FOREIGN KEY (account_id, device_id) REFERENCES devices(account_id, device_id) ON DELETE CASCADE
);

-- Schema 27 (docs/protocol.md "Remote wipe"): a wipe order stays after the device acknowledges it,
-- so the device id stays refused for good. `label` is copied from the device when ordered.
CREATE TABLE IF NOT EXISTS device_wipes (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    label TEXT,
    ordered_at INTEGER NOT NULL,
    ordered_by TEXT NOT NULL CHECK (ordered_by IN ('account', 'admin')),
    ordered_by_account_id TEXT,
    last_signal_at INTEGER,
    acknowledged_at INTEGER,
    -- Schema 43 (docs/protocol.md "Signed orders"): the signed order with its signer (JSON).
    signed_order TEXT,
    PRIMARY KEY (account_id, device_id)
);

-- Schema 27 (docs/protocol.md "Orphan files"): which stored envelope points at which file, from
-- the envelopes' unsigned `file_ids`.
CREATE TABLE IF NOT EXISTS encrypted_file_refs (
    file_id TEXT NOT NULL REFERENCES encrypted_files(file_id) ON DELETE CASCADE,
    message_id TEXT NOT NULL REFERENCES encrypted_messages(message_id) ON DELETE CASCADE,
    PRIMARY KEY (file_id, message_id)
);
CREATE INDEX IF NOT EXISTS idx_encrypted_file_refs_message ON encrypted_file_refs (message_id);

-- Schema 33 (docs/protocol.md "Groups"): chats whose members the server admin signs.
-- The latest revision of each group, for quick checks on delivery.
CREATE TABLE IF NOT EXISTS groups (
    group_id TEXT PRIMARY KEY,
    admin_account_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    title TEXT NOT NULL,
    archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
    bot_account_id TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);

-- Every revision as the admin signed it (its JSON form, signature included).
CREATE TABLE IF NOT EXISTS group_revisions (
    group_id TEXT NOT NULL REFERENCES groups(group_id) ON DELETE CASCADE,
    revision INTEGER NOT NULL,
    document_json TEXT NOT NULL,
    accepted_at INTEGER NOT NULL,
    after_sequence INTEGER NOT NULL,
    PRIMARY KEY (group_id, revision)
);

-- Everyone a revision of the group listed, people and the bot. `removed_revision` is NULL while
-- the latest revision lists the account, else the revision that stopped listing it: what a former
-- member still sees. No foreign key to accounts: a deleted account stays in the signed documents,
-- the broker leaves it out of the group's members.
CREATE TABLE IF NOT EXISTS group_members (
    group_id TEXT NOT NULL REFERENCES groups(group_id) ON DELETE CASCADE,
    account_id TEXT NOT NULL,
    is_bot INTEGER NOT NULL DEFAULT 0 CHECK (is_bot IN (0, 1)),
    removed_revision INTEGER,
    PRIMARY KEY (group_id, account_id)
);
CREATE INDEX IF NOT EXISTS idx_group_members_account ON group_members (account_id);

-- Leave statements, each signed by the account that left, against the revision it names.
CREATE TABLE IF NOT EXISTS group_leaves (
    group_id TEXT NOT NULL REFERENCES groups(group_id) ON DELETE CASCADE,
    account_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    statement_json TEXT NOT NULL,
    accepted_at INTEGER NOT NULL,
    after_sequence INTEGER NOT NULL,
    PRIMARY KEY (group_id, account_id, revision)
);

-- How many times an account's groups changed, like the revision of its read state; the inbox
-- shows it as `groups_revision`.
CREATE TABLE IF NOT EXISTS account_group_state (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    revision INTEGER NOT NULL
);

-- Who is in each group now: listed by its latest revision, without a leave statement against that
-- revision, and not deleted. People and the bot (is_bot).
CREATE VIEW IF NOT EXISTS group_participants AS
SELECT member.group_id, member.account_id, member.is_bot
FROM group_members AS member
JOIN groups AS chat ON chat.group_id = member.group_id
JOIN accounts AS account ON account.account_id = member.account_id
WHERE member.removed_revision IS NULL
  AND NOT EXISTS (
      SELECT 1 FROM group_leaves AS leave
      WHERE leave.group_id = member.group_id
        AND leave.account_id = member.account_id
        AND leave.revision = chat.revision
  );

-- Schema 34: We's signed member list (docs/protocol.md "We's signed member list").
-- Every revision of the We document as the admin signed it (its JSON form, signature included).
CREATE TABLE IF NOT EXISTS we_documents (
    revision INTEGER PRIMARY KEY,
    admin_account_id TEXT NOT NULL,
    document_json TEXT NOT NULL,
    accepted_at INTEGER NOT NULL,
    after_sequence INTEGER NOT NULL
);

-- The people the latest revision lists. No foreign key to accounts: a deleted account stays in the
-- signed document.
CREATE TABLE IF NOT EXISTS we_signed_members (
    account_id TEXT PRIMARY KEY
);

-- Who is in We now: on the admin's list (we_members, which Server Admin edits) and, once the admin
-- signed a list, also on the latest one. Before the first signed list, the list alone.
CREATE VIEW IF NOT EXISTS we_participants AS
SELECT member.account_id, member.added_at
FROM we_members AS member
WHERE NOT EXISTS (SELECT 1 FROM we_documents)
   OR EXISTS (SELECT 1 FROM we_signed_members AS signed WHERE signed.account_id = member.account_id);

-- account. Every statement `IF NOT EXISTS`, so it runs on every start and needs no guard.
CREATE TABLE IF NOT EXISTS system_messages (
    -- One counter for the whole server; it is also the cursor and an account's revision.
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    code TEXT NOT NULL,
    -- 'security' | 'info'
    severity TEXT NOT NULL,
    -- A JSON object, may be {}.
    params TEXT NOT NULL,
    -- English, for a client that does not know the code.
    text TEXT NOT NULL,
    -- NULL, or a key under which the account gets the message once.
    dedupe_key TEXT,
    -- Unix ms.
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS system_messages_account ON system_messages (account_id, id);
CREATE UNIQUE INDEX IF NOT EXISTS system_messages_dedupe ON system_messages (account_id, dedupe_key)
    WHERE dedupe_key IS NOT NULL;

-- How far the account has read them, shared by its devices.
CREATE TABLE IF NOT EXISTS system_message_reads (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    up_to_id INTEGER NOT NULL
);

-- Requests per device and request canon (schema 41, docs/protocol.md "Request canon floor").
CREATE TABLE IF NOT EXISTS request_canons (
    account_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    -- 'v1' | 'v2' | 'v3'
    canon TEXT NOT NULL,
    request_count INTEGER NOT NULL,
    -- Unix ms: the first and the latest verified request with this canon.
    first_at INTEGER NOT NULL,
    last_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, device_id, canon),
    FOREIGN KEY (account_id, device_id) REFERENCES devices(account_id, device_id) ON DELETE CASCADE
);

-- Account transfer v2 rendezvous (schema 46, docs/protocol.md "Account transfer v2").
CREATE TABLE IF NOT EXISTS account_transfers (
    transfer_id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    -- Unix ms.
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    -- 'waiting' | 'joined' | 'sealed' | 'delivered' | 'cancelled'
    state TEXT NOT NULL,
    -- N's one-time X25519 key, its label and A's proof that N holds the secret (base64url).
    joiner_public_key TEXT,
    joiner_label TEXT,
    joiner_proof TEXT,
    -- Lowercase hex SHA-256 of the token N fetches the payload with.
    fetch_token_hash TEXT,
    joined_at INTEGER,
    -- The payload A sealed to N's key (base64url), until N fetches it.
    sealed TEXT,
    wrong_tokens INTEGER NOT NULL DEFAULT 0,
    FOREIGN KEY (account_id, device_id) REFERENCES devices(account_id, device_id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS account_transfers_device ON account_transfers (account_id, device_id);
CREATE INDEX IF NOT EXISTS account_transfers_expiry ON account_transfers (expires_at);

-- Chats an account muted, for all its devices (schema 48, docs/protocol.md "Muted chats"): the other
-- account's id, `we` or a group's `grp_…`.
CREATE TABLE IF NOT EXISTS chat_mutes (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    chat_id TEXT NOT NULL,
    -- Unix ms when it ends by itself; NULL is forever.
    until_ms INTEGER,
    -- 'account' | 'admin'
    set_by TEXT NOT NULL CHECK (set_by IN ('account', 'admin')),
    -- The account's device that set it; NULL when the admin did.
    set_by_device_id TEXT,
    -- Unix ms.
    set_at_ms INTEGER NOT NULL,
    PRIMARY KEY (account_id, chat_id)
);
CREATE INDEX IF NOT EXISTS chat_mutes_chat ON chat_mutes (chat_id);

-- How many times an account's mutes changed; the inbox shows it as `mutes_revision`. Apart from the
-- rows, since unmuting deletes one.
CREATE TABLE IF NOT EXISTS account_mute_state (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    revision INTEGER NOT NULL
);

-- Schema 49 (docs/protocol.md "Signing out"): devices that signed themselves out; the row stays, so the
-- device id stays refused for good.
CREATE TABLE IF NOT EXISTS device_sign_outs (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    -- The device's Ed25519 request key (base64url): the sign-out sent again verifies under it.
    request_public_key TEXT NOT NULL,
    -- Unix ms.
    signed_out_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, device_id)
);
