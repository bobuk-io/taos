ALTER TABLE encrypted_messages
ADD COLUMN accepted_at INTEGER NOT NULL DEFAULT 0;

UPDATE encrypted_messages
SET accepted_at = CASE
    WHEN sent_at > 100000000000 THEN sent_at / 1000
    ELSE sent_at
END
WHERE accepted_at = 0;
