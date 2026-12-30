-- The account's read-state revision: the highest of its rows, 0 without any.
SELECT COALESCE(MAX(revision), 0) AS revision
FROM chat_read_state
WHERE owner_account_id = ?1;
