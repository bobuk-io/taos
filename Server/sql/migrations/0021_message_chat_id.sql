-- We, the server's shared chat: a stored copy names the chat it belongs to. NULL is a direct
-- message (every existing row); 'we' is a copy of a We message (docs/protocol.md "We").
ALTER TABLE encrypted_messages ADD COLUMN chat_id TEXT;

PRAGMA user_version = 21;
