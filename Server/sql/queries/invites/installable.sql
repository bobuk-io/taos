-- An invitation the app may still be installed with (docs/protocol.md "Invites", downloads): neither
-- revoked nor expired, whether or not it has a use left (?2 is the time now, Unix ms). Its expiry,
-- and whether it is used up.
SELECT expires_at, use_count >= max_uses
FROM invites
WHERE code = ?1 AND revoked_at IS NULL AND expires_at > ?2;
