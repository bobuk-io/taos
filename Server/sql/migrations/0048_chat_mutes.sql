-- Schema 48: chats an account muted (docs/protocol.md "Muted chats"). One row per account and chat —
-- a direct chat by the other account's id, `we`, or a group's `grp_…` — for every device of the
-- account; no row is a chat that announces itself as usual. New tables only, so the file runs on
-- every start; the push token columns of schema 48 are 0048_push_tags.sql and 0048_voip_push_tags.sql.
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
