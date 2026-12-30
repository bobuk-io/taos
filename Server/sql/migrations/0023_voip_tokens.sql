-- Calls: an iPhone's PushKit VoIP token next to its alert token (docs/protocol.md "Calls"). A new
-- table only: every existing device starts without one.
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

PRAGMA user_version = 23;
