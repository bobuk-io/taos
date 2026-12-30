-- Count one use of an invitation, only while it is unrevoked, unexpired and has a use left: a
-- registration that changes no row has no invitation (?2 is the time now, Unix ms).
UPDATE invites
SET use_count = use_count + 1
WHERE code = ?1 AND revoked_at IS NULL AND expires_at > ?2 AND use_count < max_uses;
