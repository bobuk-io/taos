-- Read state: how far each account has read each chat (docs/protocol.md "Read State"). A new table
-- only: every existing account starts with no rows, revision 0.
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

PRAGMA user_version = 24;
