-- Schema 43 (docs/protocol.md "Signed orders"): a deletion statement the account or the server admin
-- signed, kept as `{"statement": …, "signer": …}` JSON, null while unsigned; who deleted the account
-- (`account`, `admin`, null before schema 43) and its name, for the admin's question.
ALTER TABLE deleted_accounts ADD COLUMN statement TEXT;
ALTER TABLE deleted_accounts ADD COLUMN deleted_by TEXT;
ALTER TABLE deleted_accounts ADD COLUMN display_name TEXT;
