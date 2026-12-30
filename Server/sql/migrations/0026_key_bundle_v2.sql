-- Key bundle v2 (docs/protocol.md "Key bundle v2"): the signature that binds an account's encryption
-- key to its signing key, kept so clients can check it. NULL for every existing account until the
-- account sends one. Guarded by the accounts.key_bundle_version column: the three columns come together.
ALTER TABLE accounts ADD COLUMN key_bundle_version INTEGER;
ALTER TABLE accounts ADD COLUMN key_bundle_issued_at INTEGER;
ALTER TABLE accounts ADD COLUMN key_bundle_signature TEXT;

PRAGMA user_version = 26;
