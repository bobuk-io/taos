INSERT INTO delegations (owner_account_id, delegate_account_id, scope, created_at)
VALUES (?1, ?2, ?3, ?4)
ON CONFLICT (owner_account_id, delegate_account_id) DO UPDATE SET
    scope = excluded.scope;
