-- Schema 29 (docs/protocol.md "Frozen accounts"): what resolving a report did, 'frozen' or NULL. Its
-- own file, guarded by its own column: a database older than schema 27 gets `reports` from
-- sql/schema.sql with the column already in it.
ALTER TABLE reports ADD COLUMN resolution_action TEXT CHECK (resolution_action IN ('frozen'));
