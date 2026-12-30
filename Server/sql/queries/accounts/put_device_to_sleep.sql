UPDATE devices
SET dormant_since = ?3
WHERE account_id = ?1 AND device_id = ?2 AND dormant_since IS NULL;
