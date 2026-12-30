SELECT contact_account_id
FROM roster_entries
WHERE owner_account_id = ?1 AND contact_account_id = ?2 AND deleted_at IS NULL;
