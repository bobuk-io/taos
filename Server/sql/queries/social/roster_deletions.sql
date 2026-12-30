SELECT
    contact_account_id,
    deleted_at
FROM roster_entries
WHERE owner_account_id = ?1 AND deleted_at IS NOT NULL
ORDER BY deleted_at DESC, contact_account_id;
