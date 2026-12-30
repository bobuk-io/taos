-- Schema 27, the security block (docs/protocol.md "Blocking", "Reports", "Remote wipe", "Orphan
-- files", "What a push carries"). One migration, guarded by the encrypted_files.refs_tracked column:
-- sql/schema.sql has every table and column below, so a database made from it skips this file. All
-- times are Unix ms.

-- Files uploaded from schema 27 on have their references recorded (encrypted_file_refs); older ones
-- are counted in the orphan report as untracked.
ALTER TABLE encrypted_files ADD COLUMN refs_tracked INTEGER NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS account_blocks (
    blocker_account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    blocked_account_id TEXT NOT NULL,
    blocked_at INTEGER NOT NULL,
    PRIMARY KEY (blocker_account_id, blocked_account_id)
);
CREATE INDEX IF NOT EXISTS idx_account_blocks_blocked ON account_blocks (blocked_account_id);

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
    resolution_note TEXT
);
CREATE INDEX IF NOT EXISTS idx_reports_status_created ON reports (status, created_at);
CREATE INDEX IF NOT EXISTS idx_reports_reporter_created ON reports (reporter_account_id, created_at);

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

CREATE TABLE IF NOT EXISTS device_wipes (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    label TEXT,
    ordered_at INTEGER NOT NULL,
    ordered_by TEXT NOT NULL CHECK (ordered_by IN ('account', 'admin')),
    ordered_by_account_id TEXT,
    last_signal_at INTEGER,
    acknowledged_at INTEGER,
    PRIMARY KEY (account_id, device_id)
);

CREATE TABLE IF NOT EXISTS encrypted_file_refs (
    file_id TEXT NOT NULL REFERENCES encrypted_files(file_id) ON DELETE CASCADE,
    message_id TEXT NOT NULL REFERENCES encrypted_messages(message_id) ON DELETE CASCADE,
    PRIMARY KEY (file_id, message_id)
);
CREATE INDEX IF NOT EXISTS idx_encrypted_file_refs_message ON encrypted_file_refs (message_id);

-- push_preview is retired: the broker stores no message text in the clear any more.
UPDATE encrypted_messages SET push_preview = NULL WHERE push_preview IS NOT NULL;

PRAGMA user_version = 27;
