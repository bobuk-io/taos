DELETE FROM delegations
WHERE owner_account_id = ?1
  AND delegate_account_id = ?2;
