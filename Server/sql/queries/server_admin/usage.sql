-- What the server keeps for each account, which a deletion takes with it: its contacts, the other
-- accounts that keep it as a contact, the stored envelopes it sent or that are addressed to it,
-- and the encrypted files it uploaded.
SELECT
    account.account_id,
    (SELECT COUNT(*) FROM roster_entries AS entry
     WHERE entry.owner_account_id = account.account_id
       AND entry.deleted_at IS NULL) AS contact_count,
    (SELECT COUNT(*) FROM roster_entries AS entry
     WHERE entry.contact_account_id = account.account_id
       AND entry.owner_account_id != account.account_id
       AND entry.deleted_at IS NULL) AS contact_of_count,
    COALESCE(messages.message_count, 0) AS message_count,
    COALESCE(files.file_count, 0) AS file_count,
    COALESCE(files.file_bytes, 0) AS file_bytes
FROM accounts AS account
LEFT JOIN (
    SELECT account_id, SUM(count) AS message_count
    FROM (
        SELECT sender_account_id AS account_id, COUNT(*) AS count
        FROM encrypted_messages
        GROUP BY sender_account_id
        UNION ALL
        SELECT recipient_account_id AS account_id, COUNT(*) AS count
        FROM encrypted_messages
        WHERE recipient_account_id != sender_account_id
        GROUP BY recipient_account_id
    )
    GROUP BY account_id
) AS messages ON messages.account_id = account.account_id
LEFT JOIN (
    SELECT owner_account_id AS account_id, COUNT(*) AS file_count, SUM(size_bytes) AS file_bytes
    FROM encrypted_files
    GROUP BY owner_account_id
) AS files ON files.account_id = account.account_id;
