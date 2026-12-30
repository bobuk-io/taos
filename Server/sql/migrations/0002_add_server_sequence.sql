ALTER TABLE encrypted_messages
ADD COLUMN server_sequence INTEGER NOT NULL DEFAULT 0;

UPDATE encrypted_messages
SET server_sequence = rowid
WHERE server_sequence = 0;
