-- Schema 43 (docs/protocol.md "Signed orders"): a wipe order the account or the server admin signed,
-- kept as `{"order": …, "signer": …}` JSON, null while unsigned. Guarded by its column: a database
-- that gained `device_wipes` from schema.sql has it already. The deletion statements are
-- 0043_deleted_account_statements.sql, guarded by their own column.
ALTER TABLE device_wipes ADD COLUMN signed_order TEXT;

PRAGMA user_version = 43;
