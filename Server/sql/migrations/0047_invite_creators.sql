-- Schema 47: who made each invitation (docs/protocol.md "Invites", "Invites and circles"). An account
-- that registers with an invitation becomes its creator's contact at once: an accepted subscription
-- and a roster entry on both sides, in the registration's own transaction. The admin account whose
-- signed request made the invitation, or for one made with the operator's token the server admin
-- (TAO_ADMIN_ACCOUNT_ID) when there is one; NULL otherwise and for every invitation made before this,
-- which keeps working with no contact. Deleting the creator's account leaves the invitation, without
-- a creator. sql/schema.sql has the column, so a database made from it skips this file.
ALTER TABLE invites ADD COLUMN created_by TEXT REFERENCES accounts(account_id) ON DELETE SET NULL;

PRAGMA user_version = 47;
