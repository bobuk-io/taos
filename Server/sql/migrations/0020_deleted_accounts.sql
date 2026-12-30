-- Deleted accounts stay deleted: the ids of accounts deleted by themselves or by the server admin.
-- A new table only: no existing account is deleted.
CREATE TABLE IF NOT EXISTS deleted_accounts (
    account_id TEXT PRIMARY KEY,
    deleted_at INTEGER NOT NULL
);

PRAGMA user_version = 20;
