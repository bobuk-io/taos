-- The server admin's list of who is in We. A new table only: every existing account starts
-- outside We until the admin adds it.
CREATE TABLE IF NOT EXISTS we_members (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    added_at INTEGER NOT NULL
);

PRAGMA user_version = 18;
