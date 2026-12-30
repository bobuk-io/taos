INSERT INTO device_voip_tokens (
    account_id,
    device_id,
    environment,
    token,
    bundle_id,
    updated_at,
    push_tag
) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
ON CONFLICT(account_id, device_id) DO UPDATE SET
    environment = excluded.environment,
    token = excluded.token,
    bundle_id = excluded.bundle_id,
    updated_at = excluded.updated_at,
    push_tag = excluded.push_tag;
