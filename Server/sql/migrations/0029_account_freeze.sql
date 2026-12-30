-- Frozen accounts (docs/protocol.md "Frozen accounts"): the server admin switches an account off and
-- on again. While `frozen_at` is set the broker refuses whatever the account's devices sign (but
-- reading the freeze itself), delivers nothing to it and pushes nothing to its devices; its data stays.
-- `frozen_by` is the admin account that froze it, NULL for the operator's token. sql/schema.sql has
-- the columns, so a database made from it skips this file.
ALTER TABLE accounts ADD COLUMN frozen_at INTEGER;
ALTER TABLE accounts ADD COLUMN frozen_by TEXT;

PRAGMA user_version = 29;
