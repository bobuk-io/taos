SELECT delegate_account_id, scope, created_at
FROM delegations
WHERE owner_account_id = ?1
ORDER BY created_at, delegate_account_id;
