SELECT code, label, circle, created_at, expires_at, max_uses, use_count, revoked_at, created_by
FROM invites
WHERE code = ?1;
