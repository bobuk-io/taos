-- Every invitation, newest first (docs/protocol.md "Invites and circles").
SELECT code, label, circle, created_at, expires_at, max_uses, use_count, revoked_at, created_by
FROM invites
ORDER BY created_at DESC, code;
