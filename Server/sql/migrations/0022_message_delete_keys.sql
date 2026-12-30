-- Deleting messages (docs/protocol.md "Deleting Messages"): the unsigned deletion keys a sender puts
-- beside an envelope, so the broker finds every stored copy of a message (client_message_id) and the
-- reactions, edits and stream chunks for it (target_client_message_id). NULL on every existing row.
-- Guarded by the encrypted_messages.client_message_id column; the indexes are in
-- 0022_message_delete_indexes.sql, which runs after the column migrations on every start.
ALTER TABLE encrypted_messages ADD COLUMN client_message_id TEXT;
ALTER TABLE encrypted_messages ADD COLUMN target_client_message_id TEXT;

PRAGMA user_version = 22;
