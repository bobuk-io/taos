UPDATE invites SET revoked_at = ?2 WHERE code = ?1 AND revoked_at IS NULL;
