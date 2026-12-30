-- We files (docs/protocol.md "Opaque file transport"): 'we' marks a file any current We member may
-- read; its recipient_account_id is the uploader. NULL is a file for one recipient (every existing row).
-- Guarded by the encrypted_files.chat_id column on its own: a database older than schema 16 gets
-- encrypted_files from schema.sql, chat_id included, while its encrypted_messages still needs the keys.
ALTER TABLE encrypted_files ADD COLUMN chat_id TEXT;

PRAGMA user_version = 22;
