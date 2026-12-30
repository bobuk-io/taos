UPDATE devices
SET last_seen_at = ?3, dormant_since = NULL
WHERE account_id = ?1 AND device_id = ?2;
