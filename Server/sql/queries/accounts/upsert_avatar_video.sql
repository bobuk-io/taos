-- One video per account: a new one replaces the old.
INSERT INTO account_avatar_videos (account_id, mime_type, data, sha256, size_bytes, updated_at)
VALUES (?1, ?2, ?3, ?4, ?5, ?6)
ON CONFLICT (account_id) DO UPDATE SET
    mime_type = excluded.mime_type,
    data = excluded.data,
    sha256 = excluded.sha256,
    size_bytes = excluded.size_bytes,
    updated_at = excluded.updated_at;
