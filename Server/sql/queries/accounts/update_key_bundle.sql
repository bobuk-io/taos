UPDATE accounts
SET key_bundle_version = ?2,
    key_bundle_issued_at = ?3,
    key_bundle_signature = ?4
WHERE account_id = ?1;
