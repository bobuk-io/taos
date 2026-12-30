-- The encrypted files an account deletion takes with it: the ones it uploaded and the ones
-- addressed to it. Their rows go first (they do not cascade); their blobs once it commits.
-- chat_id 'we' puts a We file's blob under <owner>/we/ (schema 22).
SELECT file_id, owner_account_id, recipient_account_id, chat_id
FROM encrypted_files
WHERE owner_account_id = ?1 OR recipient_account_id = ?1;
