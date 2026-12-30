-- The thread deletion key (docs/protocol.md "Deleting Messages"): a thread reply's unsigned
-- thread_root_id, so deleting a root takes the whole thread with it. NULL on every existing row.
-- Guarded by its own column (a database that already ran 0022_message_delete_keys.sql lacks it);
-- indexed in 0022_message_delete_indexes.sql.
ALTER TABLE encrypted_messages ADD COLUMN thread_root_id TEXT;

PRAGMA user_version = 22;
