ALTER TABLE encrypted_messages ADD COLUMN is_saved INTEGER NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS encrypted_files (
    file_id TEXT PRIMARY KEY,
    owner_account_id TEXT NOT NULL REFERENCES accounts(account_id),
    recipient_account_id TEXT NOT NULL REFERENCES accounts(account_id),
    sha256 TEXT NOT NULL,
    size_bytes INTEGER NOT NULL CHECK (size_bytes >= 28),
    created_at INTEGER NOT NULL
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

PRAGMA user_version = 16;
