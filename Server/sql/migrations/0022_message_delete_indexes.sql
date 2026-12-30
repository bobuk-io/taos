-- The deletion keys' indexes (0022_message_delete_keys.sql, 0022_message_thread_key.sql). Idempotent:
-- run after the column migrations on every start, so a database made from schema.sql (which has the
-- columns already, and skips those migrations) gets them too.
CREATE INDEX IF NOT EXISTS encrypted_messages_client_message_id
    ON encrypted_messages(client_message_id) WHERE client_message_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS encrypted_messages_target_client_message_id
    ON encrypted_messages(target_client_message_id) WHERE target_client_message_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS encrypted_messages_thread_root_id
    ON encrypted_messages(thread_root_id) WHERE thread_root_id IS NOT NULL;
