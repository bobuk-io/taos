-- Technical accounts (docs/protocol.md "Technical accounts"): set while the admin marks the account as
-- the server's own machinery, which clients do not list as a contact. NULL: an ordinary account.
ALTER TABLE accounts ADD COLUMN technical_at INTEGER;

PRAGMA user_version = 36;
