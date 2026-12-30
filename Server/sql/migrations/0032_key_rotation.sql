-- Key rotation and device keys (docs/protocol.md "Key rotation and device keys", schema 32): an
-- account counts its rotations and may be due for one; a device keeps its own key, certified by the
-- account; the account's rotation records are its key chain; the packages that carry the new keys
-- wait, one per device, until that device fetches them. Every account already here has generation 0
-- and every device no key yet. sql/schema.sql has all of it, so a database made from it skips this
-- file.
ALTER TABLE accounts ADD COLUMN key_generation INTEGER NOT NULL DEFAULT 0;
ALTER TABLE accounts ADD COLUMN key_rotation_due_at INTEGER;
ALTER TABLE devices ADD COLUMN device_public_key TEXT;
ALTER TABLE devices ADD COLUMN device_key_signature TEXT;

CREATE TABLE IF NOT EXISTS account_key_rotations (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    generation INTEGER NOT NULL,
    previous_signing_public_key TEXT NOT NULL,
    signing_public_key TEXT NOT NULL,
    encryption_public_key TEXT NOT NULL,
    issued_at INTEGER NOT NULL,
    previous_signature TEXT NOT NULL,
    signature TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, generation)
);
CREATE INDEX IF NOT EXISTS account_key_rotations_signing_key
    ON account_key_rotations (signing_public_key);

CREATE TABLE IF NOT EXISTS device_key_packages (
    account_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    key_generation INTEGER NOT NULL,
    package TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, device_id),
    FOREIGN KEY (account_id, device_id) REFERENCES devices(account_id, device_id) ON DELETE CASCADE
);


