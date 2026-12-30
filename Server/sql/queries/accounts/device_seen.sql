SELECT last_seen_at, dormant_since, created_at
FROM devices
WHERE account_id = ?1 AND device_id = ?2;
