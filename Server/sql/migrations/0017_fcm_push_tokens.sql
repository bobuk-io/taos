-- SQLite cannot widen a CHECK constraint in place, so device_push_tokens is rebuilt to accept
-- 'fcm' next to 'apns'. Every existing (APNs) row is copied unchanged.
BEGIN IMMEDIATE;
CREATE TABLE device_push_tokens_v17 (
    account_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    platform TEXT NOT NULL CHECK (platform IN ('apns', 'fcm')),
    environment TEXT NOT NULL CHECK (environment IN ('development', 'production')),
    token TEXT NOT NULL,
    bundle_id TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, device_id),
    FOREIGN KEY (account_id, device_id) REFERENCES devices(account_id, device_id) ON DELETE CASCADE
);
INSERT INTO device_push_tokens_v17 (
    account_id, device_id, platform, environment, token, bundle_id, updated_at
)
SELECT account_id, device_id, platform, environment, token, bundle_id, updated_at
FROM device_push_tokens;
DROP TABLE device_push_tokens;
ALTER TABLE device_push_tokens_v17 RENAME TO device_push_tokens;
PRAGMA user_version = 17;
COMMIT;
