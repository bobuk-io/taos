-- Invitations and account circles (docs/protocol.md "Invites", "Account circles"). New tables
-- only: nothing that exists changes, and every existing account is a `member` (no circle row).
-- All times are Unix ms.
CREATE TABLE IF NOT EXISTS invites (
    code TEXT PRIMARY KEY,
    label TEXT,
    circle TEXT NOT NULL CHECK (circle IN ('member', 'outer')),
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    max_uses INTEGER NOT NULL DEFAULT 1 CHECK (max_uses > 0),
    use_count INTEGER NOT NULL DEFAULT 0 CHECK (use_count >= 0),
    revoked_at INTEGER
);

CREATE TABLE IF NOT EXISTS invite_uses (
    code TEXT NOT NULL REFERENCES invites(code) ON DELETE CASCADE,
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    used_at INTEGER NOT NULL,
    PRIMARY KEY (code, account_id)
);

CREATE INDEX IF NOT EXISTS idx_invite_uses_account ON invite_uses (account_id);

CREATE TABLE IF NOT EXISTS account_circles (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    circle TEXT NOT NULL CHECK (circle IN ('member', 'outer')),
    set_at INTEGER NOT NULL
);

PRAGMA user_version = 25;
