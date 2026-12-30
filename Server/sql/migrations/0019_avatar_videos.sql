-- Video avatars: a short looping MP4 next to an account's image avatar. A new table only: every
-- existing account starts without one.
CREATE TABLE IF NOT EXISTS account_avatar_videos (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    mime_type TEXT NOT NULL,
    data BLOB NOT NULL,
    sha256 TEXT NOT NULL,
    size_bytes INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);

PRAGMA user_version = 19;
